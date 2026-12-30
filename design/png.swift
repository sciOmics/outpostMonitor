// SPDX-License-Identifier: GPL-3.0-or-later
// png <svg> <folder>: writes the icon sizes. 16 and 32 are left out on purpose: macOS puts
// a gray frame around them, but scales the larger ones down cleanly.
import AppKit
let image = NSImage(contentsOfFile: CommandLine.arguments[1])!
for points in [128, 256, 512] {
    for scale in [1, 2] {
        let px = points * scale
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4,
                                      hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        image.draw(in: NSRect(x: 0, y: 0, width: px, height: px))
        let name = "icon_\(points)x\(points)\(scale == 2 ? "@2x" : "").png"
        try! bitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[2]).appendingPathComponent(name))
    }
}
