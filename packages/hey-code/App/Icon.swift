import AppKit

// Vector master, rendered at each Dock/Finder size without external design tools.
let directory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
for size in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let pixels = size * scale
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        let context = NSGraphicsContext(bitmapImageRep: bitmap)!
        NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = context
        context.cgContext.scaleBy(x: CGFloat(pixels) / 1024, y: CGFloat(pixels) / 1024)
        let plate = NSBezierPath(roundedRect: NSRect(x: 100, y: 100, width: 824, height: 824), xRadius: 182, yRadius: 182)
        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow(); shadow.shadowColor = NSColor.black.withAlphaComponent(0.28)
        shadow.shadowBlurRadius = 26 * CGFloat(pixels) / 1024
        shadow.shadowOffset = NSSize(width: 0, height: -12 * CGFloat(pixels) / 1024); shadow.set()
        NSColor(srgbRed: 0.14, green: 0.15, blue: 0.30, alpha: 1).setFill(); plate.fill()
        NSGraphicsContext.restoreGraphicsState()
        NSGradient(starting: NSColor(srgbRed: 0.12, green: 0.15, blue: 0.29, alpha: 1),
                   ending: NSColor(srgbRed: 0.39, green: 0.35, blue: 0.76, alpha: 1))!.draw(in: plate, angle: 90)
        NSColor.white.withAlphaComponent(0.16).setStroke(); plate.lineWidth = 2; plate.stroke()

        let bubble = NSBezierPath(roundedRect: NSRect(x: 220, y: 316, width: 584, height: 424), xRadius: 88, yRadius: 88)
        let tail = NSBezierPath()
        tail.move(to: NSPoint(x: 286, y: 346)); tail.line(to: NSPoint(x: 286, y: 236))
        tail.curve(to: NSPoint(x: 313, y: 224), controlPoint1: NSPoint(x: 286, y: 224), controlPoint2: NSPoint(x: 300, y: 216))
        tail.line(to: NSPoint(x: 432, y: 324)); tail.close()
        NSColor(srgbRed: 0.94, green: 0.95, blue: 1, alpha: 1).setFill(); tail.fill(); bubble.fill()

        let prompt = NSBezierPath(); prompt.lineWidth = 38; prompt.lineCapStyle = .round; prompt.lineJoinStyle = .round
        prompt.move(to: NSPoint(x: 342, y: 612)); prompt.line(to: NSPoint(x: 440, y: 528)); prompt.line(to: NSPoint(x: 342, y: 444))
        prompt.move(to: NSPoint(x: 518, y: 444)); prompt.line(to: NSPoint(x: 662, y: 444))
        NSColor(srgbRed: 0.23, green: 0.24, blue: 0.47, alpha: 1).setStroke(); prompt.stroke()
        NSGraphicsContext.restoreGraphicsState()
        let name = "icon_\(size)x\(size)\(scale == 2 ? "@2x" : "").png"
        try bitmap.representation(using: .png, properties: [:])!.write(to: directory.appendingPathComponent(name))
    }
}
