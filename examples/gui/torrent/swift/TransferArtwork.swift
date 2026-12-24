import AppKit
import UniformTypeIdentifiers

/// Never ask Finder for an icon at a path supplied by a peer. Resolve a
/// small fixed set of types and cache their local system artwork.
enum TransferArtwork: Hashable {
    case disk, archive, film, audio, photo, pdf, document, folder, magnet, package

    init(_ record: Torrent) {
        if record.awaitingMetadata { self = .magnet; return }
        if record.seedSource == "folder" { self = .folder; return }
        // A name without a recognized extension can describe a collection.
        self.init(name: record.name, fallback: (record.name as NSString).pathExtension.isEmpty ? .package : .document)
    }

    init(name: String, fallback: TransferArtwork = .document) {
        switch fileIcon(name) {
        case "opticaldisc": self = .disk
        case "archivebox": self = .archive
        case "film": self = .film
        case "music.note": self = .audio
        case "photo": self = .photo
        case "doc.richtext": self = .pdf
        case "doc.text": self = .document
        default: self = fallback
        }
    }

    // NSWorkspace can return a blank document for public.disk-image.
    // Draw the same small, scalable disc even without a registered app.
    private static func disc() -> NSImage {
        NSImage(size: NSSize(width: 32, height: 32), flipped: false) { _ in
            guard let cg = NSGraphicsContext.current?.cgContext else { return false }
            let outer = CGRect(x: 1.5, y: 1.5, width: 29, height: 29)
            let hub = outer.insetBy(dx: 10, dy: 10)
            let hole = outer.insetBy(dx: 12, dy: 12)
            cg.saveGState()
            cg.addEllipse(in: outer)
            cg.addEllipse(in: hole)
            cg.clip(using: .evenOdd)
            let tints: [UInt32] = [0xA3B4D3, 0xD6DAEC, 0xFFF9FC, 0xB9E6EC, 0xC2C5E5,
                                  0xA2AEC5, 0xE2E5F1, 0xFFFFFF, 0xE6DCEF, 0xA9BAD9]
            let gradient = NSGradient(colors: tints.map { color in
                NSColor(srgbRed: CGFloat(color >> 16) / 255,
                        green: CGFloat((color >> 8) & 255) / 255,
                        blue: CGFloat(color & 255) / 255, alpha: 1)
            })
            gradient?.draw(in: outer, angle: -36)
            cg.setStrokeColor(NSColor.white.withAlphaComponent(0.65).cgColor)
            cg.setLineWidth(0.6)
            cg.strokeEllipse(in: outer.insetBy(dx: 1, dy: 1))
            cg.setFillColor(NSColor.white.withAlphaComponent(0.65).cgColor)
            cg.fillEllipse(in: hub)
            cg.restoreGState()
            cg.setLineWidth(0.6)
            cg.setStrokeColor(NSColor.black.withAlphaComponent(0.29).cgColor)
            for rect in [outer, hub, hole] { cg.strokeEllipse(in: rect) }
            return true
        }
    }


    @MainActor private static func symbol(_ name: String, _ tint: NSColor) -> NSImage {
        let config = NSImage.SymbolConfiguration(pointSize: 24, weight: .regular)
            .applying(.init(paletteColors: [tint]))
        return NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(config) ?? NSWorkspace.shared.icon(for: .data)
    }

    @MainActor private static var icons: [TransferArtwork: NSImage] = [:]
    @MainActor var image: NSImage {
        if let icon = Self.icons[self] { return icon }
        let icon: NSImage
        switch self {
        case .disk: icon = Self.disc()
        case .archive: icon = Self.symbol("archivebox.fill", .systemBrown)
        case .film: icon = Self.symbol("play.rectangle", .systemIndigo)
        case .audio: icon = Self.symbol("music.note", .systemPink)
        case .photo: icon = Self.symbol("photo.fill", .systemTeal)
        case .pdf: icon = Self.symbol("doc.richtext.fill", .systemRed)
        case .document: icon = NSWorkspace.shared.icon(for: .plainText)
        case .folder, .package: icon = NSWorkspace.shared.icon(for: .folder)
        case .magnet: icon = Self.symbol("link", .controlAccentColor)
        }
        Self.icons[self] = icon
        return icon
    }
}
