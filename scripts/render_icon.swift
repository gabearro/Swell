// Lay the supplied graphite tile out on the macOS icon grid. The PNG already
// includes a bezel and transparent space around it. Keep the master untouched.
import CoreGraphics
import Foundation
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

func fail(_ reason: String) -> Never {
    FileHandle.standardError.write(Data("Swell icon build failed. \(reason)\n".utf8))
    exit(1)
}

guard CommandLine.arguments.count == 3 else { fail("Pass a source PNG and an iconset directory.") }
let source = URL(fileURLWithPath: CommandLine.arguments[1])
let directory = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
guard let file = CGImageSourceCreateWithURL(source as CFURL, nil),
      let image = CGImageSourceCreateImageAtIndex(file, 0, nil),
      let space = CGColorSpace(name: CGColorSpace.sRGB) else { fail("Cannot load the wave artwork.") }
guard image.width == 1254, image.height == 1254 else {
    fail("Measure the tile in the new master and update its placement.")
}

// Bounds at half opacity, measured from the top left of AppIcon.png. Preserve
// the aspect ratio of the artwork while aligning the tile with the mask.
let tile = CGRect(x: 121, y: 120, width: 1011, height: 1012)

func writeIcon(points: Int, scale: Int) {
    let pixels = points * scale
    let size = CGFloat(pixels)
    let side = size * 824 / 1024
    let margin = (size - side) / 2
    let bounds = CGRect(x: margin, y: margin, width: side, height: side)
    let ratio = side / min(tile.width, tile.height)
    let artwork = CGRect(x: size / 2 - tile.midX * ratio,
                         y: size / 2 - (CGFloat(image.height) - tile.midY) * ratio,
                         width: CGFloat(image.width) * ratio, height: CGFloat(image.height) * ratio)
    guard let canvas = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8,
                                 bytesPerRow: 0, space: space,
                                 bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
        fail("Cannot allocate the \(pixels) px canvas.")
    }
    let mask = RoundedRectangle(cornerRadius: side * 0.224, style: .continuous).path(in: bounds)
    canvas.addPath(mask.cgPath)
    canvas.clip()
    // Give the tile a continuous, opaque edge. Partial transparency through
    // the tile can make macOS put the whole drawing on a second background.
    canvas.setFillColor(red: 0.105, green: 0.101, blue: 0.110, alpha: 1)
    canvas.fill(bounds.insetBy(dx: -1, dy: -1))
    canvas.interpolationQuality = .high
    canvas.draw(image, in: artwork)

    let suffix = scale == 2 ? "@2x" : ""
    let url = directory.appendingPathComponent("icon_\(points)x\(points)\(suffix).png")
    guard let rendered = canvas.makeImage(),
          let output = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)
    else { fail("Cannot create \(url.lastPathComponent).") }
    CGImageDestinationAddImage(output, rendered, nil)
    guard CGImageDestinationFinalize(output) else { fail("Cannot write \(url.lastPathComponent).") }
}

// On macOS 27 the legacy 16 and 32 point 1x slots acquire a second plate.
// Icon Services scales their high-resolution representations for 1x displays.
for points in [16, 32, 128, 256, 512] {
    if points >= 128 { writeIcon(points: points, scale: 1) }
    writeIcon(points: points, scale: 2)
}
