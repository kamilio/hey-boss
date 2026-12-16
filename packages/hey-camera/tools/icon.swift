import AppKit

let directory = URL(fileURLWithPath: CommandLine.arguments[1])
try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
for size in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let pixels = size * scale
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        let context = NSGraphicsContext.current!.cgContext
        context.scaleBy(x: CGFloat(pixels) / 1024, y: CGFloat(pixels) / 1024)
        let rect = NSRect(x: 80, y: 80, width: 864, height: 864)
        let surface = NSBezierPath(roundedRect: rect, xRadius: 190, yRadius: 190)
        surface.addClip()
        NSGradient(starting: NSColor(srgbRed: 0.64, green: 0.72, blue: 1, alpha: 1),
                   ending: NSColor(srgbRed: 0.23, green: 0.29, blue: 0.66, alpha: 1))!.draw(in: surface, angle: -60)
        let lens = NSBezierPath(ovalIn: NSRect(x: 225, y: 225, width: 574, height: 574))
        NSColor.white.withAlphaComponent(0.14).setFill(); lens.fill()
        NSColor.white.withAlphaComponent(0.4).setStroke(); lens.lineWidth = 4; lens.stroke()
        let symbol = NSImage(systemSymbolName: "camera.aperture", accessibilityDescription: nil)!
            .withSymbolConfiguration(.init(pointSize: 440, weight: .ultraLight))!
            .withSymbolConfiguration(.init(paletteColors: [.white]))!
        symbol.draw(in: NSRect(x: 300, y: 300, width: 424, height: 424))
        NSGraphicsContext.restoreGraphicsState()
        let suffix = scale == 2 ? "@2x" : ""
        try bitmap.representation(using: .png, properties: [:])!.write(to: directory.appendingPathComponent("icon_\(size)x\(size)\(suffix).png"))
    }
}
