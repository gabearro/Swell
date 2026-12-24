import SwiftUI

/// A snapshot is either one state per piece or 768 consecutive density triples.
/// The verified fraction includes pieces verified after peer agreement.
enum PieceStrip {
    static let bucketCount = 768

    struct Column: Equatable {
        var verified = 0.0
        var optimistic = 0.0
        var partial = 0.0
        var pending = false
        var failed = false
        var recent = false

        mutating func add(_ sample: Column, weight: Double) {
            verified += sample.verified * weight
            optimistic += sample.optimistic * weight
            partial += sample.partial * weight
            pending = pending || sample.pending
            failed = failed || sample.failed
        }
    }

    private static let digits: [Int] = {
        var table = [Int](repeating: -1, count: 256)
        let alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
        for (value, character) in alphabet.utf8.enumerated() { table[Int(character)] = value }
        return table
    }()

    static func columns(_ encoded: String, pieceCount: Int, recentChecks: String = "",
                        pixelWidth: Int) -> [Column] {
        let count = min(pieceCount, bucketCount)
        let width = min(count, pixelWidth)
        let compact = pieceCount > bucketCount
        guard width > 0, encoded.utf8.count == count * (compact ? 3 : 1) else { return [] }
        var result = [Column](repeating: Column(), count: width)
        var bytes = encoded.utf8.makeIterator()
        for index in 0..<count {
            guard let first = bytes.next() else { return [] }
            var sample = Column()
            if compact {
                guard let second = bytes.next(), let third = bytes.next() else { return [] }
                let verified = digits[Int(first)]
                let optimistic = digits[Int(second)]
                let flags = digits[Int(third)]
                guard optimistic >= 0, optimistic <= verified, flags >= 0 else { return [] }
                sample.verified = Double(verified) / 63
                sample.optimistic = Double(optimistic) / 63
                sample.partial = Double(flags & 15) / 15
                sample.pending = flags & 16 != 0
                sample.failed = flags & 32 != 0
            } else {
                switch first {
                case 0x30: break
                case 0x31, 0x32: sample.partial = 1
                case 0x33: sample.verified = 1
                case 0x34: sample.failed = true
                case 0x35: sample.pending = true
                case 0x36:
                    sample.verified = 1
                    sample.optimistic = 1
                default: return []
                }
            }

            if width == count {
                result[index] = sample
            } else {
                // A bin spans at most two physical pixels. Weight both by
                // exact overlap to preserve thin runs at fractional widths.
                let start = index * width
                let x = start / count
                let spill = max(0, start + width - (x + 1) * count)
                result[x].add(sample, weight: Double(width - spill))
                if spill > 0 {
                    result[x + 1].add(sample, weight: Double(spill))
                }
            }
        }

        // Divide once so a pixel containing only verified pieces stays exactly full.
        if width < count {
            for x in result.indices {
                result[x].verified /= Double(count)
                result[x].optimistic /= Double(count)
                result[x].partial /= Double(count)
            }
        }

        if !recentChecks.isEmpty {
            for piece in recentCheckIndices(recentChecks, pieceCount: pieceCount) {
                let bin = min(count - 1, Int(Double(piece) * Double(count) / Double(pieceCount)))
                result[(2 * bin + 1) * width / (2 * count)].recent = true
            }
        }
        return result
    }
}

/// One canvas per row. Only the small strip and fallback values participate
/// in equality, so rate, ETA and peer changes need no redraw.
struct TorrentProgressBar: View, Equatable {
    let pieceStrip: String
    let recentChecks: String
    let pieceCount: Int
    let pctVerified: Double
    let pctOptimistic: Double
    let pctPartial: Double
    let metadata: Bool
    let selection: Bool
    let isDark: Bool

    let height: CGFloat

    init(torrent: Torrent, isDark: Bool, height: CGFloat = 7) {
        self.height = max(5, height)
        self.isDark = isDark
        metadata = torrent.awaitingMetadata
        selection = torrent.sidebarShowsSelection
        pieceStrip = metadata ? "" : torrent.pieceStrip
        recentChecks = pieceStrip.isEmpty ? "" : torrent.recentChecks
        pieceCount = torrent.pieceCount
        pctVerified = metadata ? 0 : (selection ? torrent.wantedProgress : torrent.pctVerified)
        pctOptimistic = metadata || selection ? 0 : torrent.pctOptimistic
        pctPartial = metadata ? torrent.metadataProgress : (selection ? 0 : torrent.pctPartial)
    }

    var help: String {
        if metadata { return "Torrent metadata received" }
        if pieceStrip.isEmpty { return selection ? "Selected files" : "Overall progress" }
        let scope = selection
            ? "Pieces across the whole torrent. The percentage and ETA apply to selected files."
            : "Pieces across the whole torrent, in order."
        return scope + "\nGreen and teal show standard and optimistic verification. Purple shows partial pieces, red shows failures and amber marks pending or recent checks."
    }

    var body: some View {
        Canvas { context, size in
            let scale = context.environment.displayScale
            let width = Int((size.width * scale).rounded())
            guard width > 0, size.height > 0 else { return }
            let columns = PieceStrip.columns(pieceStrip, pieceCount: pieceCount,
                                             recentChecks: recentChecks, pixelWidth: width)
            if columns.isEmpty {
                drawFallback(in: &context, size: size)
            } else {
                draw(columns, in: &context, size: size, width: width, scale: scale)
            }
        }
        .frame(height: height)
        .background(isDark ? Color.white.opacity(0.08) : Color.black.opacity(0.06))
        // A larger radius clips a one-pixel signal in the first or last bin.
        .clipShape(RoundedRectangle(cornerRadius: pieceStrip.isEmpty || (pctVerified >= 1 && recentChecks.isEmpty && !selection) ? height / 2 : 0.5))
        .help(help)
        .accessibilityLabel(help)
    }

    private func drawFallback(in context: inout GraphicsContext, size: CGSize) {
        var x: CGFloat = 0
        for (amount, color) in [(pctVerified, PiecePalette.verified), (pctOptimistic, PiecePalette.pending),
                                (pctPartial, PiecePalette.partial)] where amount > 0 {
            let width = min(size.width - x, max(1, amount * size.width))
            context.fill(Path(CGRect(x: x, y: 0, width: width, height: size.height)), with: .color(color))
            x += width
        }
    }

    private func draw(_ columns: [PieceStrip.Column], in context: inout GraphicsContext,
                      size: CGSize, width: Int, scale: CGFloat) {
        // Batch all rectangles of a color into a single path. Heights encode
        // density; only a one-piece column can be entirely failed or pending.
        var standard = Path(), optimistic = Path(), partial = Path(), failed = Path(), pending = Path()
        let height = (size.height * scale).rounded()
        let line = max(1, scale.rounded())
        let flagHeight = pieceCount == columns.count ? height : line
        let count = columns.count
        var i = 0
        while i < count {
            let value = columns[i]
            var end = i + 1
            if !value.recent {
                while end < count && columns[end] == value { end += 1 }
            }
            let left = CGFloat((i * width + count / 2) / count)
            let right = CGFloat((end * width + count / 2) / count)
            let x = left / scale
            let span = (right - left) / scale

            // Reserve a visible band for each state present in a mixed bin.
            let red = value.failed ? flagHeight : 0
            let amber = value.pending ? flagHeight : 0
            // The producer reserves 63/63 for complete bins. Preserve that
            // distinction even when a nearly full fraction rounds up.
            let gap: CGFloat = value.verified < 1 && value.partial == 0 && red + amber == 0 ? 1 : 0
            let room = height - red - amber - gap
            let greenMin: CGFloat = value.verified > value.optimistic ? 1 : 0
            let tealMin = value.optimistic > 0 ? line : 0
            let purple = value.partial > 0
                ? min(room - greenMin - tealMin, max(line, (value.partial * height).rounded())) : 0
            let teal = min(room - purple - greenMin, max(tealMin, (value.optimistic * height).rounded()))
            let green = min(room - purple - teal, max(greenMin, ((value.verified - value.optimistic) * height).rounded()))
            var y = height
            func band(_ path: inout Path, _ pixels: CGFloat) {
                guard pixels > 0 else { return }
                y -= pixels
                path.addRect(CGRect(x: x, y: y / scale, width: span, height: pixels / scale))
            }
            band(&failed, red)
            band(&standard, green)
            band(&optimistic, teal)
            band(&partial, purple)
            if amber > 0 {
                pending.addRect(CGRect(x: x, y: 0, width: span, height: amber / scale))
            }
            if value.recent {
                let center = ((left + right) / 2).rounded()
                let radius = min(2 * line, max(line, ((right - left) / 2).rounded()))
                pending.addRect(CGRect(x: (center - radius) / scale, y: 0,
                                       width: 2 * radius / scale, height: line / scale))
            }
            i = end
        }
        let fill = FillStyle(antialiased: false)
        context.fill(standard, with: .color(PiecePalette.verified), style: fill)
        context.fill(optimistic, with: .color(PiecePalette.optimistic), style: fill)
        context.fill(partial, with: .color(PiecePalette.partial), style: fill)
        context.fill(failed, with: .color(PiecePalette.failed), style: fill)
        context.fill(pending, with: .color(PiecePalette.pending), style: fill)
    }
}
