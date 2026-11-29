import AppKit
import ImageIO
import SwiftUI
import XCTest
@testable import HeyCode

final class ProjectIconTests: XCTestCase {
    private func directory() throws -> URL {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(".build/icon-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }
    private func png(_ url: URL, red: CGFloat, green: CGFloat, size: Int = 128, height: Int? = nil) throws {
        let height = height ?? size
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let context = try XCTUnwrap(CGContext(data: nil, width: size, height: height, bitsPerComponent: 8, bytesPerRow: size * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(red: red, green: green, blue: 0, alpha: 1)); context.fill(CGRect(x: 0, y: 0, width: size, height: height))
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
    }
    private func project(_ root: URL, icon: String? = nil) -> Project {
        Project(id: root.lastPathComponent, title: "Native project", path: root.path, environment: "", iconPath: icon)
    }
    private func pixel(_ image: CGImage) throws -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: 4)
        try bytes.withUnsafeMutableBytes { data in
            let context = try XCTUnwrap(CGContext(data: data.baseAddress, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        }
        return bytes
    }
    func testExplicitIconPrecedesFaviconAndMissingOverrideFallsBack() async throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        try png(root.appendingPathComponent("custom.png"), red: 1, green: 0, height: 64)
        try png(root.appendingPathComponent("public/favicon.png"), red: 0, green: 1)
        let cache = ProjectIconCache()
        for path in ["custom.png", root.appendingPathComponent("custom.png").path] {
            let image = await cache.image(for: .init(project(root, icon: path)))
            let bitmap = try XCTUnwrap(image)
            XCTAssertEqual(bitmap.width, 48); XCTAssertEqual(bitmap.height, 24)
            XCTAssertGreaterThan(try pixel(bitmap)[0], 240)
        }
        let image = await cache.image(for: .init(project(root, icon: "missing.png")))
        XCTAssertGreaterThan(try pixel(XCTUnwrap(image))[1], 240)
        let empty = await cache.image(for: .init(project(root.appendingPathComponent("missing"))))
        XCTAssertNil(empty)
    }
    func testNativeSVGAndInvalidOrOversizedIcons() async throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let svg = "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 512 256\"><rect width=\"512\" height=\"256\" fill=\"#00ff00\"/></svg>"
        try Data(svg.utf8).write(to: root.appendingPathComponent("favicon.svg"))
        let image = await ProjectIconCache().image(for: .init(project(root)))
        let bitmap = try XCTUnwrap(image)
        XCTAssertEqual(bitmap.width, 48); XCTAssertEqual(bitmap.height, 24)
        XCTAssertGreaterThan(try pixel(bitmap)[1], 240)
        try Data("not an image".utf8).write(to: root.appendingPathComponent("invalid.png"))
        try Data(repeating: 0, count: 2 * 1024 * 1024 + 1).write(to: root.appendingPathComponent("oversized.png"))
        for name in ["invalid.png", "oversized.png"] {
            let fallback = await ProjectIconCache().image(for: .init(project(root, icon: name)))
            XCTAssertGreaterThan(try pixel(XCTUnwrap(fallback))[1], 240)
        }
    }
    func testNextAndAssetIconsPrecedeLegacyAndWebFallbacks() async throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let candidates = [
            ("app/icon.png", true),
            ("src/app/icon.png", false),
            ("assets/logo.png", true),
            ("static/favicon.png", false),
            ("web/favicon.png", true)
        ]
        for (path, green) in candidates {
            try png(root.appendingPathComponent(path), red: green ? 0 : 1, green: green ? 1 : 0)
        }
        try Data("not an SVG".utf8).write(to: root.appendingPathComponent("app/icon.svg"))
        for (path, green) in candidates {
            let image = await ProjectIconCache().image(for: .init(project(root)))
            let sample = try pixel(XCTUnwrap(image))
            XCTAssertGreaterThan(sample[green ? 1 : 0], 240, "Expected \(path) before later fallback locations")
            XCTAssertGreaterThan(Int(sample[green ? 1 : 0]) - Int(sample[green ? 0 : 1]), 200)
            try FileManager.default.removeItem(at: root.appendingPathComponent(path))
        }
    }
    func testAppFaviconPrecedesAppIconAndAssetsIconPrecedesLogo() async throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        for (preferred, fallback) in [("app/favicon.png", "app/icon.png"), ("assets/icon.png", "assets/logo.png")] {
            try png(root.appendingPathComponent(preferred), red: 1, green: 0)
            try png(root.appendingPathComponent(fallback), red: 0, green: 1)
            let image = await ProjectIconCache().image(for: .init(project(root)))
            XCTAssertGreaterThan(try pixel(XCTUnwrap(image))[0], 240, "Expected \(preferred) to win")
            try FileManager.default.removeItem(at: root.appendingPathComponent(preferred))
            try FileManager.default.removeItem(at: root.appendingPathComponent(fallback))
        }
    }
    func testNativeMacAppIconDiscovery() async throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let fixture = repository.appendingPathComponent("assets/hey-boss.icns")
        for path in ["Resources/AppIcon.icns", "AppIcon.icns"] {
            let target = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: fixture, to: target)
            let image = await ProjectIconCache().image(for: .init(project(root)))
            let bitmap = try XCTUnwrap(image, "Expected native ICNS decoding from \(path)")
            XCTAssertLessThanOrEqual(max(bitmap.width, bitmap.height), 48)
            try FileManager.default.removeItem(at: target)
        }
    }
    func testConcurrentRequestsAndMissingFilesUseBoundedCache() async throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let cache = ProjectIconCache(), key = ProjectIconCache.Key(project(root))
        try png(root.appendingPathComponent("favicon.png"), red: 1, green: 0)
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await cache.image(for: key)
        }
        let cancelledImage = await cancelled.value; XCTAssertNil(cancelledImage)
        let images = await withTaskGroup(of: CGImage?.self, returning: [CGImage?].self) { group in
            for _ in 0..<20 { group.addTask { await cache.image(for: key) } }
            var values: [CGImage?] = []; for await image in group { values.append(image) }; return values
        }
        let first = try XCTUnwrap(images.first ?? nil)
        XCTAssertTrue(images.allSatisfy { $0 === first }, "Concurrent consumers should share a decoded thumbnail")
        try FileManager.default.removeItem(at: root.appendingPathComponent("favicon.png"))
        let cached = await cache.image(for: key)
        XCTAssertTrue(cached === first, "Hot scrolling must not reopen icon files")
        let missingRoot = root.appendingPathComponent("missing0"), missingKey = ProjectIconCache.Key(project(missingRoot))
        let missing = await cache.image(for: missingKey); XCTAssertNil(missing)
        try png(missingRoot.appendingPathComponent("favicon.png"), red: 0, green: 1)
        let negativeHit = await cache.image(for: missingKey); XCTAssertNil(negativeHit, "Missing files should also be cached")
        for index in 1...512 { _ = await cache.image(for: .init(project(root.appendingPathComponent("missing\(index)")))) }
        let evicted = await cache.image(for: missingKey)
        XCTAssertNotNil(evicted, "The oldest miss must be evicted once the cache reaches its bound")
    }
    @MainActor func testMonogramsAndReusedViewsRejectStaleIconLoads() async throws {
        _ = NSApplication.shared
        for (name, text, color) in [("hey-boss", "HB", 6), ("poe2", "P2", 2), ("Design system", "DS", 11), ("Orchestrator", "OR", 4), ("Ｔ３", "T3", 11), ("🦀", "PR", 6)] {
            XCTAssertEqual(ProjectIconView.fallback(name).text, text)
            XCTAssertEqual(ProjectIconView.fallback(name).color, color)
        }
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        try png(root.appendingPathComponent("red.png"), red: 1, green: 0)
        try png(root.appendingPathComponent("green.png"), red: 0, green: 1, height: 64)
        let view = ProjectIconView(frame: NSRect(x: 0, y: 0, width: 16, height: 16))
        XCTAssertEqual(view.intrinsicContentSize, NSSize(width: 16, height: 16))
        view.configure(project(root, icon: "red.png")); view.configure(project(root, icon: "green.png"))
        for _ in 0..<40 { if view.image != nil { break }; try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(view.intrinsicContentSize, NSSize(width: 16, height: 16), "Loading a 48px bitmap must not expand a 16pt control")
        XCTAssertEqual(try XCTUnwrap(view.image).size.width, try XCTUnwrap(view.image).size.height * 2, accuracy: 0.01)
        var rect = view.bounds
        let image = try XCTUnwrap(view.image?.cgImage(forProposedRect: &rect, context: nil, hints: nil))
        XCTAssertGreaterThan(try pixel(image)[1], 240)
        view.configure(project(root, icon: "red.png")); view.reset()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertNil(view.image, "A recycled conversation row must not inherit its previous project's icon")
    }
    @MainActor func testMonogramDrawingIgnoresInheritedTextMatrix() throws {
        _ = NSApplication.shared
        let view = ProjectIconView(frame: NSRect(x: 0, y: 0, width: 16, height: 16))
        view.appearance = NSAppearance(named: .aqua)
        view.configure(Project(id: "monogram", title: "Personal tools", path: "", environment: ""))
        defer { view.reset() }
        func render(_ matrix: CGAffineTransform) throws -> [UInt8] {
            var bytes = [UInt8](repeating: 0, count: 64 * 64 * 4)
            try bytes.withUnsafeMutableBytes { raw in
                let context = try XCTUnwrap(CGContext(data: raw.baseAddress, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 64 * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                context.scaleBy(x: 4, y: 4); context.textMatrix = matrix
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
                view.draw(view.bounds)
                NSGraphicsContext.restoreGraphicsState()
            }
            return bytes
        }
        let expected = try render(.identity)
        let contaminated = try render(CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 7, ty: 11))
        XCTAssertEqual(expected, contaminated, "Neighboring AppKit drawing must not flip, translate, or clip the initials")
        let textRows = (0..<64).filter { y in (0..<64).contains { x in expected[(y * 64 + x) * 4 + 3] > 128 } }
        XCTAssertGreaterThan(textRows.count, 15, "Both initials must draw fully inside the icon")
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(textRows.first), 16)
        XCTAssertLessThanOrEqual(try XCTUnwrap(textRows.last), 48)
    }

    @MainActor func testSVGIconDrawsAtOneAndTwoBackingScales() async throws {
        _ = NSApplication.shared
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        try Data("<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 32 32\"><rect width=\"32\" height=\"32\" fill=\"#00ff00\"/></svg>".utf8).write(to: root.appendingPathComponent("favicon.svg"))
        let view = ProjectIconView(frame: NSRect(x: 0, y: 0, width: 16, height: 16))
        view.configure(project(root)); defer { view.reset() }
        for _ in 0..<40 { if view.image != nil { break }; try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNotNil(view.image, "A Retina display must not cause SVG loading to fall back to a monogram")
        for scale in [1, 2] {
            let size = 16 * scale
            let context = try XCTUnwrap(CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
            view.draw(view.bounds)
            NSGraphicsContext.restoreGraphicsState()
            let rendered = try XCTUnwrap(context.makeImage())
            let sample = try pixel(rendered)
            XCTAssertGreaterThan(sample[1], 240)
            XCTAssertLessThan(sample[0], 10); XCTAssertLessThan(sample[2], 10)
            XCTAssertEqual(view.bounds.size, NSSize(width: 16, height: 16))
        }
    }

    @MainActor func testNewThreadSheetShowsCachedProjectIcons() async throws {
        _ = NSApplication.shared
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        try png(root.appendingPathComponent("custom.png"), red: 0, green: 1)
        let project = project(root, icon: "custom.png")
        let cached = await ProjectIconCache.shared.image(for: .init(project))
        XCTAssertNotNil(cached)
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": [
            ["id": project.id, "title": project.title, "path": project.path, "iconPath": project.iconPath!],
            ["id": "fallback", "title": "Other project"]
        ]])
        let navigation = NavigationModel(store: store), conversation = ConversationModel(store: store)
        await navigation.refresh()
        let window = HeyCodeWindow(navigation: navigation, conversation: conversation)
        window.makeKeyAndOrderFront(nil); defer { window.close() }
        try await Task.sleep(for: .milliseconds(200))
        let command = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "n", charactersIgnoringModifiers: "n", isARepeat: false, keyCode: 45))
        XCTAssertTrue(window.performKeyEquivalent(with: command))
        try await Task.sleep(for: .milliseconds(400))
        let sheet = try XCTUnwrap(window.attachedSheet)
        func icons(_ view: NSView) -> [ProjectIconView] { (view as? ProjectIconView).map { [$0] } ?? view.subviews.flatMap(icons) }
        let content = try XCTUnwrap(sheet.contentView)
        content.layoutSubtreeIfNeeded(); sheet.displayIfNeeded()
        XCTAssertEqual(icons(content).count, 2)
        XCTAssertEqual(icons(content).filter { $0.image != nil }.count, 1, "The first layout must use the cached thumbnail without flashing a monogram")
    }

}
