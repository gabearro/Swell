// Check the packaged representations and the image macOS actually presents.
// Icon Services can add a light backing even when the PNG itself looks right.
import AppKit
import Foundation

func fail(_ reason: String) -> Never {
    FileHandle.standardError.write(Data("Swell icon check failed. \(reason)\n".utf8))
    exit(1)
}

guard CommandLine.arguments.count == 3 else { fail("Pass the app and unpacked iconset paths.") }
let bundle = URL(fileURLWithPath: CommandLine.arguments[1]).standardizedFileURL
let directory = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
let family = [
    "icon_16x16@2x.png": 32, "icon_32x32@2x.png": 64,
    "icon_128x128.png": 128, "icon_128x128@2x.png": 256,
    "icon_256x256.png": 256, "icon_256x256@2x.png": 512,
    "icon_512x512.png": 512, "icon_512x512@2x.png": 1024
]
let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
guard Set(names.filter { $0.hasSuffix(".png") }) == Set(family.keys) else {
    fail("Unexpected icon slots. The 16 and 32 point legacy 1x slots add an outer plate on macOS 27.")
}

for (name, pixels) in family {
    let data = try Data(contentsOf: directory.appendingPathComponent(name))
    guard let rep = NSBitmapImageRep(data: data), rep.hasAlpha,
          rep.pixelsWide == pixels, rep.pixelsHigh == pixels else { fail("Invalid \(name).") }
    // At 128 px the margin is 12.5 px. The half-covered pixel counts as inside.
    let inset = Int(ceil(Double(pixels) * 100 / 1024 - 0.5))
    let middle = pixels / 2
    for i in [inset - 1, inset, pixels - inset - 1, pixels - inset] {
        let inside = i >= inset && i < pixels - inset
        for (x, y) in [(i, middle), (middle, i)] {
            guard let color = rep.colorAt(x: x, y: y), (color.alphaComponent >= 0.5) == inside
            else { fail("\(name) is off the macOS icon grid.") }
        }
    }
}

func hasSingleTile(_ representation: NSImageRep) -> Bool {
    let side = representation.pixelsWide
    guard let image = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side,
                                       bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                       isPlanar: false, colorSpaceName: .deviceRGB,
                                       bytesPerRow: 0, bitsPerPixel: 0),
          let context = NSGraphicsContext(bitmapImageRep: image) else { return false }
    NSGraphicsContext.saveGraphicsState()
    defer { NSGraphicsContext.restoreGraphicsState() }
    NSGraphicsContext.current = context
    guard representation.draw(in: NSRect(x: 0, y: 0, width: side, height: side)) else { return false }
    // A second plate occupies the region between the native edge (~10%)
    // and the shrunken artwork (~23%). The wave does not reach this band.
    let inset = side * 15 / 100
    for x in [inset, side - 1 - inset] {
        guard let c = image.colorAt(x: x, y: side / 2)?.usingColorSpace(.sRGB),
              c.alphaComponent > 0.85, c.greenComponent < 0.45 else { return false }
    }
    return true
}

let icon = NSWorkspace.shared.icon(forFile: bundle.path)
let layers = icon.representations.filter { (16...2048).contains($0.pixelsWide) && $0.pixelsHigh == $0.pixelsWide }
guard !layers.isEmpty else { fail("macOS did not supply a bundle icon.") }
for layer in layers {
    // A first draw can be a placeholder while Icon Services renders a new bundle.
    var valid = false
    for _ in 0..<3 {
        valid = autoreleasepool { hasSingleTile(layer) }
        if valid { break }
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.1))
    }
    if !valid { fail("Check for a missing or nested tile at \(layer.pixelsWide) pixels.") }
}
let sizes = Set(layers.map(\.pixelsWide)).sorted()
print("PASS: Swell icon grid and a single graphite tile at system sizes \(sizes)")
