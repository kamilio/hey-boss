import AppKit
import SwiftUI
import ImageIO
import CoreText
import os

// File discovery and rasterization stay off the UI executor. The serial actor also
// coalesces simultaneous requests: the first fills the cache before the next reads it.
actor ProjectIconCache {
    static let shared = ProjectIconCache()
    struct Key: Hashable {
        let path: String
        let iconPath: String?
        init(_ project: Project) { path = project.path; iconPath = project.iconPath }
    }
    struct Entry { let image: CGImage?; let grayscale: CGImage?; let expires: TimeInterval; var used: TimeInterval }
    nonisolated private let entries = OSAllocatedUnfairLock(initialState: [Key: Entry]())
    nonisolated func cached(for key: Key) -> Entry? {
        entries.withLock { entries in
            let now = ProcessInfo.processInfo.systemUptime
            guard var entry = entries[key], entry.expires > now else { return nil }
            entry.used = now; entries[key] = entry; return entry
        }
    }
    func entry(for key: Key) -> Entry? {
        guard !Task.isCancelled else { return nil }
        if let entry = cached(for: key) { return entry }
        let image = Self.candidates(key).lazy.compactMap(Self.load).first
        let grayscale = image.flatMap(Self.grayscale)
        return entries.withLock { entries in
            let now = ProcessInfo.processInfo.systemUptime
            let entry = Entry(image: image, grayscale: grayscale, expires: now + 60, used: now)
            entries[key] = entry
            if entries.count > 512, let oldest = entries.min(by: { $0.value.used < $1.value.used })?.key { entries.removeValue(forKey: oldest) }
            return entry
        }
    }
    private static func grayscale(_ image: CGImage) -> CGImage? {
        guard let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let pixels = context.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
        context.setBlendMode(.copy)
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        // CSS grayscale weights sRGB channels; ColorSync gray conversion changes their brightness.
        for offset in stride(from: 0, to: image.width * image.height * 4, by: 4) {
            let red = Double(pixels[offset]), green = Double(pixels[offset + 1]), blue = Double(pixels[offset + 2])
            let gray = UInt8((red * 0.2126 + green * 0.7152 + blue * 0.0722).rounded())
            pixels[offset] = gray; pixels[offset + 1] = gray; pixels[offset + 2] = gray
        }
        return context.makeImage()
    }
    private static func candidates(_ key: Key) -> [URL] {
        let root = (key.path as NSString).expandingTildeInPath
        let localRoot = root.hasPrefix("/") ? URL(fileURLWithPath: root, isDirectory: true) : nil
        var urls: [URL] = []
        if let path = key.iconPath, !path.isEmpty {
            let expanded = (path as NSString).expandingTildeInPath
            if expanded.hasPrefix("/") { urls.append(URL(fileURLWithPath: expanded)) }
            else if let localRoot, !expanded.contains("://") { urls.append(localRoot.appendingPathComponent(expanded)) }
        }
        if let localRoot {
            for path in [
                "favicon.svg", "favicon.ico", "favicon.png",
                "public/favicon.svg", "public/favicon.ico", "public/favicon.png",
                "app/favicon.ico", "app/favicon.png", "app/icon.svg", "app/icon.png", "app/icon.ico",
                "src/favicon.ico", "src/favicon.svg",
                "src/app/favicon.ico", "src/app/icon.svg", "src/app/icon.png",
                "assets/icon.svg", "assets/icon.png", "assets/logo.svg", "assets/logo.png",
                ".idea/icon.svg", "Resources/AppIcon.icns", "AppIcon.icns",
                // Preserve previously supported locations after T3's ordered candidates.
                "static/favicon.svg", "static/favicon.ico", "static/favicon.png",
                "app/favicon.svg", "src/app/favicon.svg", "src/app/favicon.png",
                "web/favicon.png"
            ] {
                urls.append(localRoot.appendingPathComponent(path))
            }
        }
        return urls
    }
    private static func load(_ url: URL) -> CGImage? {
        let fd = open(url.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var info = stat()
        let limit = 2 * 1024 * 1024
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size > 0, info.st_size <= limit else { return nil }
        var data = Data(count: Int(info.st_size))
        let count = data.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
        guard count == data.count else { return nil }
        let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary)
        let options: CFDictionary = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: 48, kCGImageSourceShouldCacheImmediately: true] as CFDictionary
        if let source, let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options) { return thumbnail }
        // An explicit pixel bitmap avoids NSImage's ambient Retina backing scale.
        guard url.pathExtension.lowercased() == "svg", let vector = NSImage(data: data),
              vector.size.width.isFinite, vector.size.height.isFinite,
              vector.size.width > 0, vector.size.height > 0 else { return nil }
        let scale = 48 / max(vector.size.width, vector.size.height)
        let width = min(48, max(1, Int(ceil(vector.size.width * scale)))), height = min(48, max(1, Int(ceil(vector.size.height * scale))))
        guard let bitmap = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                     space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: bitmap, flipped: false)
        vector.draw(in: NSRect(x: 0, y: 0, width: width, height: height), from: .zero, operation: .copy, fraction: 1)
        NSGraphicsContext.restoreGraphicsState()
        return bitmap.makeImage()
    }
}

struct ProjectIcon: NSViewRepresentable {
    let project: Project
    func makeNSView(context: Context) -> ProjectIconView { ProjectIconView() }
    func updateNSView(_ view: ProjectIconView, context: Context) { view.configure(project) }
    static func dismantleNSView(_ view: ProjectIconView, coordinator: ()) { view.reset() }
}

final class ProjectIconView: NSImageView {
    var isGrayscale = false {
        didSet { if isGrayscale != oldValue { image = isGrayscale ? grayscaleImage : colorImage; needsDisplay = true } }
    }
    private var key: ProjectIconCache.Key?
    private var task: Task<Void, Never>?
    private var colorImage: NSImage?
    private var grayscaleImage: NSImage?
    private var requestedAt: TimeInterval = 0
    private var monogram = "PR"
    private var colorIndex = 11
    override init(frame: NSRect) {
        super.init(frame: frame)
        imageScaling = .scaleProportionallyUpOrDown
        wantsLayer = true; layer?.cornerRadius = 4; layer?.masksToBounds = true
        setAccessibilityElement(false)
    }
    convenience init() { self.init(frame: .zero) }
    required init?(coder: NSCoder) { fatalError() }
    override var intrinsicContentSize: NSSize { NSSize(width: 16, height: 16) }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    func configure(_ project: Project) {
        let next = ProjectIconCache.Key(project), now = ProcessInfo.processInfo.systemUptime
        let fallback = Self.fallback(project.title)
        if monogram != fallback.text || colorIndex != fallback.color {
            monogram = fallback.text; colorIndex = fallback.color; needsDisplay = true
        }
        guard key != next || now - requestedAt >= 60 else { return }
        task?.cancel(); task = nil
        if key != next { apply(nil) }
        key = next; requestedAt = now; contentTintColor = nil; needsDisplay = true
        if let cached = ProjectIconCache.shared.cached(for: next) {
            apply(cached)
            return
        }
        task = Task { [weak self] in
            let entry = await ProjectIconCache.shared.entry(for: next)
            guard !Task.isCancelled, let self, self.key == next else { return }
            self.apply(entry)
        }
    }
    private func apply(_ entry: ProjectIconCache.Entry?) {
        colorImage = entry?.image.map { NSImage(cgImage: $0, size: .zero) }
        grayscaleImage = entry?.grayscale.map { NSImage(cgImage: $0, size: .zero) }
        image = isGrayscale ? grayscaleImage : colorImage
        needsDisplay = true
    }
    func reset() {
        task?.cancel(); task = nil; key = nil; apply(nil)
    }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
    override func draw(_ dirtyRect: NSRect) {
        if image != nil || key == nil { super.draw(dirtyRect); return }
        let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        let hex = (dark ? Self.darkColors : Self.lightColors)[colorIndex]
        let red = CGFloat((hex >> 16) & 255) / 255, green = CGFloat((hex >> 8) & 255) / 255, blue = CGFloat(hex & 255) / 255
        let gray = red * 0.2126 + green * 0.7152 + blue * 0.0722
        let color = NSColor(srgbRed: isGrayscale ? gray : red, green: isGrayscale ? gray : green, blue: isGrayscale ? gray : blue, alpha: 1)
        color.withAlphaComponent(0.14).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: bounds.width / 4, yRadius: bounds.height / 4).fill()
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let text = NSAttributedString(string: monogram, attributes: [.font: NSFont.monospacedSystemFont(ofSize: 8.25, weight: .bold), .foregroundColor: color])
        let line = CTLineCreateWithAttributedString(text)
        let width = CTLineGetTypographicBounds(line, nil, nil, nil)
        context.saveGState()
        context.translateBy(x: bounds.minX, y: bounds.minY)
        context.scaleBy(x: bounds.width / 16, y: bounds.height / 16)
        context.translateBy(x: 2, y: 5.2)
        context.scaleBy(x: width > 0 ? 12 / width : 1, y: 1)
        context.textMatrix = .identity
        context.textPosition = .zero; CTLineDraw(line, context)
        context.restoreGState()
    }
    // T3's NFKC initials and stable 31-based color hash, including digits in names.
    static func fallback(_ title: String) -> (text: String, color: Int) {
        let normalized = title.precomposedStringWithCompatibilityMapping.trimmingCharacters(in: .whitespacesAndNewlines)
        let words = normalized.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
        let first = words.first.map { Array($0.unicodeScalars) } ?? []
        let initial = first.first ?? "P"
        let second = first.dropFirst().first(where: { CharacterSet.decimalDigits.contains($0) }) ?? (words.count > 1 ? words.last?.unicodeScalars.first : first.last) ?? initial
        let text = first.isEmpty ? "PR" : String((String(initial) + String(second)).uppercased().unicodeScalars.prefix(2))
        let value = normalized.isEmpty ? "project" : normalized.lowercased(with: Locale(identifier: "en_US"))
        let hash = value.unicodeScalars.reduce(0) { ($0 * 31 + Int($1.value)) % lightColors.count }
        return (text, hash)
    }
    private static let lightColors = [0x4b5563,0xdc2626,0xea580c,0xd97706,0xca8a04,0x65a30d,0x16a34a,0x059669,0x0d9488,0x0891b2,0x0284c7,0x2563eb,0x4f46e5,0x7c3aed,0x9333ea,0xc026d3,0xdb2777,0xe11d48]
    private static let darkColors = [0x9ca3af,0xf87171,0xfb923c,0xfbbf24,0xfacc15,0xa3e635,0x4ade80,0x34d399,0x2dd4bf,0x22d3ee,0x38bdf8,0x60a5fa,0x818cf8,0xa78bfa,0xc084fc,0xe879f9,0xf472b6,0xfb7185]
}
