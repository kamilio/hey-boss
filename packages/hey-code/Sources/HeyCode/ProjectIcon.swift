import AppKit
import SwiftUI
import ImageIO
import UniformTypeIdentifiers
import CoreText
import os

// Discovery and rasterization stay off the UI executor. One shared owner task
// limits CLI reads; waiting rows recheck cancellation and cache before proceeding.
actor ProjectIconCache {
    static let shared = ProjectIconCache()
    private var execution: NativeAgentExecution?
    private var ownerLoad: Task<Entry?, Never>?
    private var failedOwners: [String: TimeInterval] = [:]
    init(execution: NativeAgentExecution? = nil) { self.execution = execution }
    func connect(_ execution: NativeAgentExecution) { self.execution = execution }
    func disconnect(_ execution: NativeAgentExecution) async {
        guard self.execution === execution else { return }
        self.execution = nil
        let task = ownerLoad
        task?.cancel()
        _ = await task?.value
    }
    struct Key: Hashable {
        let path: String
        let iconPath: String?
        let source: ProjectIconSource?
        let localSource: Bool
        init(_ project: Project) {
            path = project.localFilesAvailable == false || project.iconSource != nil && project.localFilesAvailable != true ? "" : project.path
            iconPath = project.iconPath; source = project.iconSource
            localSource = project.iconSource != nil && project.localFilesAvailable == true
        }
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
    func entry(for key: Key) async -> Entry? {
        guard !Task.isCancelled else { return nil }
        if let entry = cached(for: key) { return entry }
        // LazyCollection.first evaluates the winning transform twice; consume it once.
        let localDiscovery = key.source == nil || key.localSource
        var images = Self.candidates(key, includeFallback: localDiscovery).lazy.compactMap(Self.load).makeIterator()
        let local = images.next() ?? (localDiscovery ? Self.sourceIcon(key) : nil)
        if local != nil || localDiscovery { return save(key, image: local) }
        while let task = ownerLoad {
            _ = await task.value
            guard !Task.isCancelled else { return nil }
            if let entry = cached(for: key) { return entry }
        }
        guard !Task.isCancelled, execution != nil else { return nil }
        let task = Task {
            let entry = await loadOwner(key)
            ownerLoad = nil
            return entry
        }
        ownerLoad = task
        return await task.value
    }
    private func loadOwner(_ key: Key) async -> Entry? {
        var image: CGImage?
        var unavailable = false
        if let source = key.source, let execution {
            if failedOwners[source.nodeId, default: 0] > ProcessInfo.processInfo.systemUptime {
                return save(key, image: entries.withLock { $0[key]?.image }, lifetime: 10)
            }
            var after = 0
            // The owner has a finite candidate list. Invalid images advance without
            // ever interpreting the returned extension or owner path as a local URL.
            for _ in 0..<64 {
                do {
                    try Task.checkCancellation()
                    guard let icon = try await execution.projectIcon(source, after: after), icon.next > after else { break }
                    image = Self.decode(icon.data)
                    if image != nil { break }
                    after = icon.next
                } catch is CancellationError { return nil }
                catch {
                    let now = ProcessInfo.processInfo.systemUptime
                    failedOwners = failedOwners.filter { $0.value > now }
                    failedOwners[source.nodeId] = now + 10
                    unavailable = true
                    break
                }
            }
        } else {
            unavailable = true
        }
        if unavailable { image = entries.withLock { $0[key]?.image } }
        return save(key, image: image, lifetime: unavailable || image == nil ? 10 : 60)
    }
    private func save(_ key: Key, image: CGImage?, lifetime: TimeInterval? = nil) -> Entry {
        let grayscale = image.flatMap(Self.grayscale)
        return entries.withLock { entries in
            let now = ProcessInfo.processInfo.systemUptime
            let entry = Entry(image: image, grayscale: grayscale, expires: now + (lifetime ?? (image == nil ? 10 : 60)), used: now)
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
    private static func candidates(_ key: Key, includeFallback: Bool = true) -> [URL] {
        let root = (key.path as NSString).expandingTildeInPath
        var localRoot = root.hasPrefix("/") ? URL(fileURLWithPath: root, isDirectory: true) : nil
        var urls: [URL] = []
        if let path = key.iconPath, !path.isEmpty {
            let expanded = (path as NSString).expandingTildeInPath
            if expanded.hasPrefix("/") { urls.append(URL(fileURLWithPath: expanded)) }
            else if let localRoot, !expanded.contains("://") { urls.append(localRoot.appendingPathComponent(expanded)) }
        }
        if key.localSource, let cwd = key.source?.cwd {
            let root = (cwd as NSString).expandingTildeInPath
            localRoot = root.hasPrefix("/") ? URL(fileURLWithPath: root, isDirectory: true) : nil
        }
        if key.localSource, let path = key.source?.icon, !path.isEmpty {
            let expanded = (path as NSString).expandingTildeInPath
            if expanded.hasPrefix("/") { urls.append(URL(fileURLWithPath: expanded)) }
            else if let localRoot, !expanded.contains("://") { urls.append(localRoot.appendingPathComponent(expanded)) }
        }
        if includeFallback, let localRoot {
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
                "app/favicon.svg", "src/app/favicon.svg", "src/app/favicon.png"
            ] {
                urls.append(localRoot.appendingPathComponent(path))
            }
        }
        return urls
    }
    // T3 checks source-declared local icons after standard filenames. Read only a
    // bounded prefix, once per cache fill; no source parsing occurs during drawing.
    private static func sourceIcon(_ key: Key) -> CGImage? {
        let path = ((key.localSource ? key.source?.cwd ?? key.path : key.path) as NSString).expandingTildeInPath
        guard path.hasPrefix("/") else { return nil }
        let root = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
        let prefix = root.path.hasSuffix("/") ? root.path : root.path + "/"
        for source in ["index.html", "public/index.html", "app/routes/__root.tsx", "src/routes/__root.tsx", "app/root.tsx", "src/root.tsx", "src/index.html"] {
            guard let text = sourcePrefix(root.appendingPathComponent(source)), let href = iconHref(text) else { continue }
            let trimmed = href.trimmingCharacters(in: .whitespacesAndNewlines)
            let relative = trimmed.hasPrefix("/") ? String(trimmed.dropFirst()) : trimmed
            for candidate in ["public/" + relative, relative] {
                let url = root.appendingPathComponent(candidate).standardizedFileURL
                guard url.path.hasPrefix(prefix) else { continue }
                if let image = load(url) { return image }
            }
        }
        return load(root.appendingPathComponent("web/favicon.png"))
    }
    private static func sourcePrefix(_ url: URL) -> String? {
        let fd = open(url.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size > 0 else { return nil }
        var data = Data(count: Int(min(info.st_size, 131_072)))
        let count = data.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
        guard count > 0 else { return nil }
        return String(decoding: data.prefix(count), as: UTF8.self)
    }
    private static let linkPattern = try! NSRegularExpression(pattern: #"<link\b[^<>]*>"#, options: .caseInsensitive)
    private static let attributePattern = try! NSRegularExpression(pattern: #"([^\t\n\f\r "'<>/=]+)(?:[\t\n\f\r ]*=[\t\n\f\r ]*(?:"([^"]*)"|'([^']*)'|([^\t\n\f\r >]+)))?"#)
    private static let relPattern = try! NSRegularExpression(pattern: #"\brel\s*:\s*(?:"(?:[^"]*[\t\n\f\r ])?icon(?=[\t\n\f\r "])|'(?:[^']*[\t\n\f\r ])?icon(?=[\t\n\f\r ']))"#, options: .caseInsensitive)
    private static let hrefPattern = try! NSRegularExpression(pattern: #"\bhref\s*:\s*["']([^"'?]+)"#, options: .caseInsensitive)
    private static func iconHref(_ source: String) -> String? {
        let text = source as NSString
        for link in linkPattern.matches(in: source, range: NSRange(location: 0, length: text.length)) {
            let tag = text.substring(with: NSRange(location: link.range.location + 5, length: link.range.length - 5))
            let attributes = tag as NSString
            var values: [String: (value: String, quoted: Bool)] = [:]
            for match in attributePattern.matches(in: tag, range: NSRange(location: 0, length: attributes.length)) {
                let name = attributes.substring(with: match.range(at: 1)).lowercased()
                guard values[name] == nil else { continue }
                let group = (2...4).first { match.range(at: $0).location != NSNotFound }
                values[name] = (group.map { attributes.substring(with: match.range(at: $0)) } ?? "", group == 2 || group == 3)
            }
            guard values["rel"]?.value.lowercased().split(whereSeparator: { "\t\n\u{c}\r ".contains($0) }).contains("icon") == true,
                  let href = values["href"], href.quoted || !href.value.hasPrefix("{") else { continue }
            let path = href.value.components(separatedBy: "?")[0]
            if !path.isEmpty { return path }
        }
        for fragment in source.split(separator: "}") {
            let run = String(fragment)
            let text = run as NSString
            let range = NSRange(location: 0, length: text.length)
            guard relPattern.firstMatch(in: run, range: range) != nil,
                  let match = hrefPattern.firstMatch(in: run, range: range) else { continue }
            return text.substring(with: match.range(at: 1))
        }
        return nil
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
        return decode(data)
    }
    // Match the owner's SVG signature. Atomic comments and possessive whitespace
    // keep malformed prefixes from causing repeated regex backtracking.
    private static let svgPattern = try! NSRegularExpression(pattern: #"\A\uFEFF*+\s*+(?:<\?xml[^>]*\?>\s*+)?(?>(?:<!--.*?-->|<!DOCTYPE\s++svg\b[^\[>]*+(?:\[[^\]]*+\])?\s*+>)\s*+)*+<svg(?:\s|/?>)"#, options: [.caseInsensitive, .dotMatchesLineSeparators])
    private static func decode(_ data: Data) -> CGImage? {
        guard !data.isEmpty, data.count <= 2 * 1024 * 1024 else { return nil }
        let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary)
        let options: CFDictionary = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: 48, kCGImageSourceShouldCacheImmediately: true] as CFDictionary
        // ImageIO returns an empty source for SVG; requesting index zero logs a decode error.
        if let source, let type = CGImageSourceGetType(source), UTType(type as String)?.conforms(to: .image) == true,
           CGImageSourceGetCount(source) > 0, let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options) { return thumbnail }
        // An explicit pixel bitmap avoids NSImage's ambient Retina backing scale.
        guard let text = String(data: data, encoding: .utf8),
              svgPattern.firstMatch(in: text, range: NSRange(location: 0, length: (text as NSString).length)) != nil,
              let vector = NSImage(data: data),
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
    private var expiresAt: TimeInterval = 0
    private var monogram = "PR"
    private var colorIndex = 11
    override init(frame: NSRect) {
        super.init(frame: frame)
        imageScaling = .scaleProportionallyUpOrDown
        wantsLayer = true; layer?.masksToBounds = true
        setAccessibilityElement(false)
    }
    convenience init() { self.init(frame: .zero) }
    required init?(coder: NSCoder) { fatalError() }
    override var intrinsicContentSize: NSSize { NSSize(width: 16, height: 16) }
    override func layout() {
        super.layout()
        layer?.cornerRadius = bounds.width / 4
    }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    func configure(_ project: Project) {
        let next = ProjectIconCache.Key(project), now = ProcessInfo.processInfo.systemUptime
        let fallback = Self.fallback(project.title)
        if monogram != fallback.text || colorIndex != fallback.color {
            monogram = fallback.text; colorIndex = fallback.color; needsDisplay = true
        }
        guard key != next || now >= expiresAt else { return }
        task?.cancel(); task = nil
        if key != next { apply(nil) }
        key = next; expiresAt = now + 60; contentTintColor = nil; needsDisplay = true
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
        expiresAt = entry?.expires ?? 0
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
        let textWidth: CGFloat = monogram.count == 1 ? 6 : 12
        context.translateBy(x: (16 - textWidth) / 2, y: 5.2)
        context.scaleBy(x: width > 0 ? textWidth / width : 1, y: 1)
        context.textMatrix = .identity
        context.textPosition = .zero; CTLineDraw(line, context)
        context.restoreGState()
    }
    // T3's NFKC initials and stable 31-based color hash, including digits in names.
    static func fallback(_ title: String) -> (text: String, color: Int) {
        let normalized = title.precomposedStringWithCompatibilityMapping.trimmingCharacters(in: whitespace)
        let words = normalized.unicodeScalars.split {
            switch $0.properties.generalCategory {
            case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter, .decimalNumber, .letterNumber, .otherNumber: false
            default: true
            }
        }
        let first = words.first.map(Array.init) ?? []
        let initial = first.first ?? "P"
        let number = first.dropFirst().first {
            switch $0.properties.generalCategory {
            case .decimalNumber, .letterNumber, .otherNumber: true
            default: false
            }
        }
        let second = number ?? (words.count > 1 ? words.last?.first : first.last) ?? initial
        let text = first.isEmpty ? "PR" : String((String(initial) + String(second)).uppercased().unicodeScalars.prefix(2))
        let value = normalized.isEmpty ? "project" : normalized.lowercased(with: Locale(identifier: "en_US"))
        let hash = value.unicodeScalars.reduce(0) { ($0 * 31 + Int($1.value)) % lightColors.count }
        return (text, hash)
    }
    private static let whitespace: CharacterSet = {
        // JavaScript trim includes BOM, but not NEL or zero-width space.
        var value = CharacterSet.whitespacesAndNewlines
        value.remove(charactersIn: "\u{85}\u{200B}"); value.insert(charactersIn: "\u{FEFF}")
        return value
    }()
    // T3's current 600/400 palette tokens converted to 8-bit sRGB.
    private static let lightColors = [0x4a5565,0xe7000b,0xf54900,0xe17100,0xd08700,0x5ea500,0x00a63e,0x009966,0x009689,0x0092b8,0x0084d1,0x155dfc,0x4f39f6,0x7f22fe,0x9810fa,0xc800de,0xe60076,0xec003f]
    private static let darkColors = [0x99a1af,0xff6467,0xff8904,0xffb900,0xfdc700,0x9ae600,0x05df72,0x00d492,0x00d5be,0x00d3f2,0x00bcff,0x51a2ff,0x7c86ff,0xa684ff,0xc27aff,0xed6aff,0xfb64b6,0xff637e]
}
