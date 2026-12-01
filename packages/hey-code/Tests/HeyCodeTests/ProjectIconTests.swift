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
    private func png(_ url: URL, red: CGFloat, green: CGFloat, alpha: CGFloat = 1, size: Int = 128, height: Int? = nil) throws {
        let height = height ?? size
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try XCTUnwrap(CGContext(data: nil, width: size, height: height, bitsPerComponent: 8, bytesPerRow: size * 4, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(try XCTUnwrap(CGColor(colorSpace: space, components: [red, green, 0, alpha]))); context.fill(CGRect(x: 0, y: 0, width: size, height: height))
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
            let context = try XCTUnwrap(CGContext(data: data.baseAddress, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        }
        return bytes
    }
    private func owner(_ root: URL, icons: [String: Any]) async throws -> NativeAgentExecution {
        let executable = root.appendingPathComponent("owner")
        let script = #"""
        #!/usr/bin/ruby
        require 'json'
        input = JSON.parse(STDIN.read)
        File.open(File.join(__dir__, 'calls.jsonl'), 'a') { |f| f.puts(JSON.generate({'args'=>ARGV, 'input'=>input, 'pid'=>Process.pid})) }
        active = File.join(__dir__, 'active')
        begin
          Dir.mkdir(active)
        rescue Errno::EEXIST
          File.write(File.join(__dir__, 'overlap'), 'parallel icon process')
        end
        begin
          sleep 0.01 while File.exist?(File.join(__dir__, 'hold'))
          sleep 0.05
          icons = JSON.parse(File.read(File.join(__dir__, 'icons.json')))[input['project']]
          if icons == 'unavailable'
            STDERR.puts('Owner unavailable'); exit 7
          end
          puts JSON.generate({'ok'=>true, 'icon'=>icons && icons[input.fetch('after', 0)]})
        ensure
          Dir.rmdir(active) rescue nil
        end
        """#
        try Data(script.utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        try JSONSerialization.data(withJSONObject: icons).write(to: root.appendingPathComponent("icons.json"))
        return NativeAgentExecution(store: try await HistoryStore(path: ":memory:"), executable: executable)
    }
    private func ownerCalls(_ root: URL) throws -> [[String: Any]] {
        try String(contentsOf: root.appendingPathComponent("calls.jsonl"), encoding: .utf8).split(separator: "\n").map {
            try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any])
        }
    }
    func testLocalOwnerUsesConfiguredIconAndRemoteOwnerUsesTransportWithSameThumbnail() async throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        try png(root.appendingPathComponent("favicon.png"), red: 1, green: 0)
        try png(root.appendingPathComponent("owner.png"), red: 0, green: 1, height: 64)
        let icon: [String: Any] = ["data": try Data(contentsOf: root.appendingPathComponent("owner.png")).base64EncodedString(), "extension": "png", "next": 1]
        let execution = try await owner(root, icons: ["owner/local": [icon], "owner/remote": [icon]])
        let cache = ProjectIconCache(execution: execution)
        for local in [true, false] {
            var project = project(root)
            project.localFilesAvailable = local
            if local { project.path = root.appendingPathComponent("different-viewer-path").path }
            project.iconSource = ProjectIconSource(nodeId: local ? "local-node" : "remote-node", repository: local ? "owner/local" : "owner/remote", cwd: root.path, icon: local ? "owner.png" : root.appendingPathComponent("favicon.png").path)
            let entry = await cache.entry(for: .init(project))
            let image = try XCTUnwrap(entry?.image), gray = try XCTUnwrap(entry?.grayscale)
            XCTAssertEqual(image.width, 48); XCTAssertEqual(image.height, 24)
            XCTAssertGreaterThan(try pixel(image)[1], 240, "The owning machine supplies the icon, even when its configured path exists on this Mac")
            let sample = try pixel(gray)
            XCTAssertLessThanOrEqual(abs(Int(sample[0]) - Int(sample[1])), 1)
            _ = await cache.entry(for: .init(project))
        }
        let calls = try ownerCalls(root)
        XCTAssertEqual(calls.count, 1, "Local owner discovery does not launch a CLI")
        XCTAssertEqual(calls[0]["args"] as? [String], ["agent", "icon", "--host", "remote-node"])
        let input = try XCTUnwrap(calls[0]["input"] as? [String: Any])
        XCTAssertEqual(input["cwd"] as? String, root.path)
        XCTAssertNil(input["icon"], "Configured paths are resolved against owner configuration, not accepted as arbitrary read requests")
        var override = project(root, icon: root.appendingPathComponent("favicon.png").path)
        override.localFilesAvailable = false
        override.iconSource = ProjectIconSource(nodeId: "remote-node", repository: "owner/remote", cwd: root.path, icon: "remote.png")
        let image = await cache.entry(for: .init(override))?.image
        XCTAssertGreaterThan(try pixel(XCTUnwrap(image))[0], 240)
        XCTAssertEqual(try ownerCalls(root).count, 1, "An explicit viewer-local override needs no owner process")
    }
    func testSVGContentsRenderIdenticallyForLocalAndRemoteOwnersRegardlessOfFilename() async throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let svg = Data(##"<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 32 16"><rect width="32" height="16" fill="#00ff00"/></svg>"##.utf8)
        let names = ["brand.svg", "brand", "brand.png"]
        let execution = try await owner(root, icons: Dictionary(uniqueKeysWithValues: names.map {
            ("owner/" + $0, [["data": svg.base64EncodedString(), "extension": "svg", "next": 1]])
        }))
        let cache = ProjectIconCache(execution: execution)
        for name in names {
            try svg.write(to: root.appendingPathComponent(name))
            for local in [true, false] {
                var project = project(root)
                project.localFilesAvailable = local
                project.iconSource = ProjectIconSource(nodeId: local ? "local" : "remote", repository: "owner/" + name, cwd: root.path, icon: name)
                let entry = await cache.entry(for: .init(project))
                let image = try XCTUnwrap(entry?.image, "SVG contents must render for \(local ? "local" : "remote") \(name)")
                XCTAssertEqual(image.width, 48); XCTAssertEqual(image.height, 24)
                XCTAssertGreaterThan(try pixel(image)[1], 240)
                XCTAssertNotNil(entry?.grayscale)
            }
        }
        XCTAssertEqual(try ownerCalls(root).count, names.count, "Local icons never launch owner processes")
    }
    func testOwnerLoadsCoalesceSerializeAndInvalidateWithMetadata() async throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        try png(root.appendingPathComponent("icon.png"), red: 0, green: 1)
        let icon: [String: Any] = ["data": try Data(contentsOf: root.appendingPathComponent("icon.png")).base64EncodedString(), "extension": "png", "next": 1]
        let execution = try await owner(root, icons: ["owner/one": [icon], "owner/two": [icon]])
        let cache = ProjectIconCache(execution: execution)
        var first = project(root); first.localFilesAvailable = false
        first.iconSource = ProjectIconSource(nodeId: "remote-node", repository: "owner/one", cwd: root.path, icon: nil)
        var second = first; second.iconSource?.repository = "owner/two"
        let firstKey = ProjectIconCache.Key(first), secondKey = ProjectIconCache.Key(second)
        async let one = cache.entry(for: firstKey)
        async let duplicate = cache.entry(for: firstKey)
        async let two = cache.entry(for: secondKey)
        let images = await [one, duplicate, two]
        XCTAssertTrue(images.allSatisfy { $0?.image != nil })
        XCTAssertEqual(try ownerCalls(root).count, 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("overlap").path), "Actor reentrancy must not launch simultaneous icon processes")
        first.iconSource?.icon = "brand/new.png"
        XCTAssertNotEqual(firstKey, ProjectIconCache.Key(first))
        _ = await cache.entry(for: .init(first))
        XCTAssertEqual(try ownerCalls(root).count, 3, "Owner icon metadata changes invalidate the cached thumbnail")
        var moved = first; moved.iconSource?.cwd = "/different/checkout"
        XCTAssertNotEqual(ProjectIconCache.Key(first), ProjectIconCache.Key(moved))
        moved = first; moved.iconSource?.nodeId = "other-node"
        XCTAssertNotEqual(ProjectIconCache.Key(first), ProjectIconCache.Key(moved))
    }
    func testMalformedOwnerIconAdvancesAndUnavailableOwnerNeverUsesMacCheckout() async throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        try png(root.appendingPathComponent("favicon.png"), red: 1, green: 0)
        let svg = Data(##"<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 32 16"><rect width="32" height="16" fill="#00ff00"/></svg>"##.utf8)
        let execution = try await owner(root, icons: [
            "owner/fallback": [["data": Data("invalid PNG".utf8).base64EncodedString(), "extension": "png", "next": 1], ["data": svg.base64EncodedString(), "extension": "svg", "next": 2]],
            "owner/offline": "unavailable", "owner/offline-other": "unavailable"
        ])
        let cache = ProjectIconCache(execution: execution)
        var project = project(root); project.localFilesAvailable = false
        project.iconSource = ProjectIconSource(nodeId: "remote-node", repository: "owner/fallback", cwd: root.path, icon: "favicon.png")
        let image = await cache.entry(for: .init(project))?.image
        let bitmap = try XCTUnwrap(image)
        XCTAssertEqual(bitmap.width, 48); XCTAssertEqual(bitmap.height, 24)
        XCTAssertGreaterThan(try pixel(bitmap)[1], 240)
        XCTAssertEqual(try ownerCalls(root).compactMap { ($0["input"] as? [String: Any])?["after"] as? Int }, [0, 1])
        project.iconSource?.repository = "owner/offline"
        let failed = await cache.entry(for: .init(project))
        XCTAssertNil(failed?.image)
        XCTAssertLessThanOrEqual(try XCTUnwrap(failed).expires - ProcessInfo.processInfo.systemUptime, 10)
        _ = await cache.entry(for: .init(project))
        XCTAssertEqual(try ownerCalls(root).count, 3, "Failures are briefly cached rather than relaunched for every visible row")
        project.iconSource?.repository = "owner/offline-other"
        let otherOffline = await cache.entry(for: .init(project))
        XCTAssertNil(otherOffline?.image)
        XCTAssertEqual(try ownerCalls(root).count, 3, "Other projects on the same offline owner share its short transport cooldown")
        project.iconSource?.repository = "owner/fallback"; project.iconSource?.nodeId = "healthy-node"
        let healthy = await cache.entry(for: .init(project))
        XCTAssertNotNil(healthy?.image)
        XCTAssertEqual(try ownerCalls(root).count, 5, "One unavailable node must not block another owner")
    }
    func testCancelledWaitingRowsDoNotFetchAndLocalIconsBypassRemoteWait() async throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        try png(root.appendingPathComponent("favicon.png"), red: 0, green: 1)
        let icon: [String: Any] = ["data": try Data(contentsOf: root.appendingPathComponent("favicon.png")).base64EncodedString(), "extension": "png", "next": 1]
        let execution = try await owner(root, icons: ["owner/first": [icon], "owner/cancelled": [icon]])
        let cache = ProjectIconCache(execution: execution)
        var remote = project(root); remote.localFilesAvailable = false
        remote.iconSource = ProjectIconSource(nodeId: "remote-node", repository: "owner/first", cwd: root.path, icon: nil)
        let hold = root.appendingPathComponent("hold")
        try Data().write(to: hold)
        defer { try? FileManager.default.removeItem(at: hold) }
        let firstKey = ProjectIconCache.Key(remote)
        let first = Task { await cache.entry(for: firstKey) }
        for _ in 0..<500 {
            if FileManager.default.fileExists(atPath: root.appendingPathComponent("calls.jsonl").path) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        _ = try XCTUnwrap(try ownerCalls(root).first, "Wait for the shared CLI to start before recycling its row")
        first.cancel()
        remote.iconSource?.repository = "owner/cancelled"
        let secondKey = ProjectIconCache.Key(remote)
        let cancelled = Task { await cache.entry(for: secondKey) }
        try await Task.sleep(for: .milliseconds(20)); cancelled.cancel()
        let local = await cache.entry(for: .init(project(root)))
        XCTAssertNotNil(local?.image, "Local discovery must finish before the held remote process")
        XCTAssertEqual(try ownerCalls(root).count, 1)
        try FileManager.default.removeItem(at: hold)
        let loaded = await first.value, skipped = await cancelled.value
        XCTAssertNotNil(loaded?.image, "Recycling the initiating row must preserve the shared owner load"); XCTAssertNil(skipped)
        XCTAssertEqual(try ownerCalls(root).count, 1, "A cancelled recycled row must not launch a queued owner request")
    }
    func testDisconnectReapsSharedIconReadAndSkipsQueuedRowsWithoutPoisoningReconnect() async throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        try png(root.appendingPathComponent("favicon.png"), red: 0, green: 1)
        let icon: [String: Any] = ["data": try Data(contentsOf: root.appendingPathComponent("favicon.png")).base64EncodedString(), "extension": "png", "next": 1]
        let execution = try await owner(root, icons: ["owner/first": [icon], "owner/queued": [icon]])
        let cache = ProjectIconCache(execution: execution)
        var remote = project(root); remote.localFilesAvailable = false
        remote.iconSource = ProjectIconSource(nodeId: "remote-node", repository: "owner/first", cwd: root.path, icon: nil)
        let firstKey = ProjectIconCache.Key(remote)
        try Data().write(to: root.appendingPathComponent("hold"))
        let first = Task { await cache.entry(for: firstKey) }
        for _ in 0..<500 where !FileManager.default.fileExists(atPath: root.appendingPathComponent("calls.jsonl").path) { try await Task.sleep(for: .milliseconds(10)) }
        let pid = try XCTUnwrap(try ownerCalls(root).first?["pid"] as? Int32)
        remote.iconSource?.repository = "owner/queued"
        let queuedKey = ProjectIconCache.Key(remote)
        let queued = Task { await cache.entry(for: queuedKey) }
        try await Task.sleep(for: .milliseconds(50))
        let start = ContinuousClock.now
        await cache.disconnect(execution)
        XCTAssertLessThan(start.duration(to: .now), .milliseconds(500))
        let firstResult = await first.value, queuedResult = await queued.value
        XCTAssertNil(firstResult); XCTAssertNil(queuedResult)
        let alive = kill(pid, 0), failure = errno
        XCTAssertEqual(alive, -1); XCTAssertEqual(failure, ESRCH)
        let disconnected = await cache.entry(for: queuedKey)
        XCTAssertNil(disconnected); XCTAssertEqual(try ownerCalls(root).count, 1)
        let local = await cache.entry(for: .init(project(root)))
        XCTAssertNotNil(local?.image)
        try FileManager.default.removeItem(at: root.appendingPathComponent("hold"))
        try? FileManager.default.removeItem(at: root.appendingPathComponent("active"))
        await cache.connect(execution)
        let reconnected = await cache.entry(for: firstKey)
        XCTAssertNotNil(reconnected?.image, "Shutdown must not cache a transport failure for a healthy owner")
        XCTAssertEqual(try ownerCalls(root).count, 2)
    }
    func testExplicitIconPrecedesFaviconAndMissingOverrideFallsBack() async throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        try png(root.appendingPathComponent("custom.png"), red: 1, green: 0, height: 64)
        try png(root.appendingPathComponent("public/favicon.png"), red: 0, green: 1)
        let cache = ProjectIconCache()
        for path in ["custom.png", root.appendingPathComponent("custom.png").path] {
            let image = await cache.entry(for: .init(project(root, icon: path)))?.image
            let bitmap = try XCTUnwrap(image)
            XCTAssertEqual(bitmap.width, 48); XCTAssertEqual(bitmap.height, 24)
            XCTAssertGreaterThan(try pixel(bitmap)[0], 240)
        }
        let image = await cache.entry(for: .init(project(root, icon: "missing.png")))?.image
        XCTAssertGreaterThan(try pixel(XCTUnwrap(image))[1], 240)
        let empty = await cache.entry(for: .init(project(root.appendingPathComponent("missing"))))?.image
        XCTAssertNil(empty)
    }
    func testRemoteProjectCannotReadMatchingLocalCheckoutFavicon() async throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        try png(root.appendingPathComponent("favicon.png"), red: 1, green: 0)
        var remote = project(root, icon: "favicon.png"); remote.localFilesAvailable = false
        let remoteImage = await ProjectIconCache().entry(for: .init(remote))?.image
        XCTAssertNil(remoteImage)
        remote.iconPath = root.appendingPathComponent("favicon.png").path
        let cached = await ProjectIconCache().entry(for: .init(remote))?.image
        XCTAssertNotNil(cached, "An explicit locally cached icon remains usable")
        remote.iconPath = nil; remote.localFilesAvailable = true
        let local = await ProjectIconCache().entry(for: .init(remote))?.image
        XCTAssertNotNil(local)
    }
    func testNativeSVGAndInvalidOrOversizedIcons() async throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let svg = "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 512 256\"><rect width=\"512\" height=\"256\" fill=\"#00ff00\"/></svg>"
        try Data(svg.utf8).write(to: root.appendingPathComponent("favicon.svg"))
        let image = await ProjectIconCache().entry(for: .init(project(root)))?.image
        let bitmap = try XCTUnwrap(image)
        XCTAssertEqual(bitmap.width, 48); XCTAssertEqual(bitmap.height, 24)
        XCTAssertGreaterThan(try pixel(bitmap)[1], 240)
        try Data("not an image".utf8).write(to: root.appendingPathComponent("invalid.png"))
        try Data(repeating: 0, count: 2 * 1024 * 1024 + 1).write(to: root.appendingPathComponent("oversized.png"))
        for name in ["invalid.png", "oversized.png"] {
            let fallback = await ProjectIconCache().entry(for: .init(project(root, icon: name)))?.image
            XCTAssertGreaterThan(try pixel(XCTUnwrap(fallback))[1], 240)
        }
    }
    func testRasterPayloadKeepsThumbnailSizingWithSVGExtension() async throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        try png(root.appendingPathComponent("small.png"), red: 1, green: 0, size: 16, height: 8)
        let data = try Data(contentsOf: root.appendingPathComponent("small.png"))
        for name in ["small.svg", "small.SVG"] {
            try data.write(to: root.appendingPathComponent(name))
            let image = await ProjectIconCache().entry(for: .init(project(root, icon: name)))?.image
            let bitmap = try XCTUnwrap(image)
            XCTAssertEqual(bitmap.width, 16); XCTAssertEqual(bitmap.height, 8)
            XCTAssertGreaterThan(try pixel(bitmap)[0], 240)
        }
    }
    func testExtensionlessSVGDeclarationAndXMLPrefixes() async throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root.appendingPathComponent("public"), withIntermediateDirectories: true)
        try Data(#"<link rel="icon" href="/brand">"#.utf8).write(to: root.appendingPathComponent("index.html"))
        let svg = ##"<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 32 16"><rect width="32" height="16" fill="#00ff00"/></svg>"##
        for prefix in ["", "\u{feff}<?xml version=\"1.0\"?>\n<!-- Brand -->\n", "<!DOCTYPE svg>\n", "<!DOCTYPE svg [<!ENTITY label \"Icon\">]>\n"] {
            try Data((prefix + svg).utf8).write(to: root.appendingPathComponent("public/brand"))
            let entry = await ProjectIconCache().entry(for: .init(project(root)))
            let image = try XCTUnwrap(entry?.image, "Declared SVG with prefix \(prefix)")
            XCTAssertEqual(image.width, 48); XCTAssertEqual(image.height, 24)
            XCTAssertGreaterThan(try pixel(image)[1], 240)
        }
    }
    func testSVGDetectionRejectsDocumentsAndMalformedPrefixesWithoutBacktracking() async throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let pdf = NSMutableData(), consumer = try XCTUnwrap(CGDataConsumer(data: pdf))
        var bounds = CGRect(x: 0, y: 0, width: 32, height: 16)
        let context = try XCTUnwrap(CGContext(consumer: consumer, mediaBox: &bounds, nil))
        context.beginPDFPage(nil); context.fill(bounds); context.endPDFPage(); context.closePDF()
        let provider = try XCTUnwrap(CGDataProvider(data: pdf as CFData))
        XCTAssertEqual(CGPDFDocument(provider)?.numberOfPages, 1, "The fixture must be a valid document")
        let payloads = [pdf as Data, Data("%!PS-Adobe-3.0 EPSF-3.0\n%%BoundingBox: 0 0 32 16\n0 0 32 16 rectfill\nshowpage\n".utf8),
                        Data((String(repeating: "<!-- brand -->", count: 30_000) + "<html/>").utf8),
                        Data(("<!DOCTYPE svg " + String(repeating: " ", count: 300_000)).utf8)]
        let start = ContinuousClock.now
        for payload in payloads {
            for name in ["brand", "brand.svg"] {
                try payload.write(to: root.appendingPathComponent(name))
                let entry = await ProjectIconCache().entry(for: .init(project(root, icon: name)))
                XCTAssertNil(entry?.image, "Only SVG contents reach the vector renderer")
            }
        }
        XCTAssertLessThan(start.duration(to: .now), .seconds(3), "Malformed prefixes must not stall icon discovery")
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
            let image = await ProjectIconCache().entry(for: .init(project(root)))?.image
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
            let image = await ProjectIconCache().entry(for: .init(project(root)))?.image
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
            let image = await ProjectIconCache().entry(for: .init(project(root)))?.image
            let bitmap = try XCTUnwrap(image, "Expected native ICNS decoding from \(path)")
            XCTAssertLessThanOrEqual(max(bitmap.width, bitmap.height), 48)
            try FileManager.default.removeItem(at: target)
        }
    }
    func testDeclaredLocalIconsPrecedeWebFallbackAndFollowT3AttributeRules() async throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        try png(root.appendingPathComponent("public/brand.png"), red: 0, green: 1)
        try png(root.appendingPathComponent("web/favicon.png"), red: 1, green: 0)
        let source = root.appendingPathComponent("index.html")
        for (html, declared) in [
            (#"<link href='/brand.png?v=2' rel="shortcut ICON">"#, true),
            (#"<link rel=icon href=/brand.png>"#, true),
            (#"<link rel="icon" href="/brand.png" href="/missing.png">"#, true),
            (#"<link rel="stylesheet" rel="icon" href="/brand.png">"#, false),
            (#"<link rel="apple-touch-icon" href="/brand.png">"#, false),
            (#"<link rel="icon" href={brand}>"#, false),
            (#"<link rel="icon" href="/missing.png"><link rel="icon" href="/brand.png">"#, false),
            (#"<link rel="icon" href="https://example.com/brand.png">"#, false),
            (#"{ rel: "shortcut icon", href: "/brand.png?v=2" }"#, true)
        ] {
            try Data(html.utf8).write(to: source)
            let image = await ProjectIconCache().entry(for: .init(project(root)))?.image
            XCTAssertGreaterThan(try pixel(XCTUnwrap(image))[declared ? 1 : 0], 240, html)
        }
        try png(root.appendingPathComponent("favicon.png"), red: 1, green: 0)
        let known = await ProjectIconCache().entry(for: .init(project(root)))?.image
        XCTAssertGreaterThan(try pixel(XCTUnwrap(known))[0], 240, "Known filenames must still win over declarations")
    }
    func testDeclaredIconSourcesAreOrderedBoundedAndStayInsideTheProject() async throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        try png(root.appendingPathComponent("public/brand.png"), red: 0, green: 1)
        try png(root.appendingPathComponent("public/other.png"), red: 1, green: 0)
        try png(root.appendingPathComponent("brand.png"), red: 1, green: 0)
        let sources = ["index.html", "public/index.html", "app/routes/__root.tsx", "src/routes/__root.tsx", "app/root.tsx", "src/root.tsx", "src/index.html"]
        for (index, path) in sources.enumerated() {
            let target = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            let href = index % 2 == 0 ? "/brand.png" : "/other.png"
            try Data("{ rel: 'icon', href: '\(href)' }".utf8).write(to: target)
        }
        for (index, path) in sources.enumerated() {
            let image = await ProjectIconCache().entry(for: .init(project(root)))?.image
            XCTAssertGreaterThan(try pixel(XCTUnwrap(image))[index % 2 == 0 ? 1 : 0], 240, "Expected declared icon from \(path), with public/ preferred")
            try FileManager.default.removeItem(at: root.appendingPathComponent(path))
        }
        let source = root.appendingPathComponent("index.html")
        try Data(#"<link rel="icon" href="/public/brand.png">"#.utf8).write(to: source)
        let rootRelative = await ProjectIconCache().entry(for: .init(project(root)))?.image
        XCTAssertGreaterThan(try pixel(XCTUnwrap(rootRelative))[1], 240, "A path absent from public/ must also be tried from the project root")
        let declaration = #"<link rel="icon" href="/brand.png">"#
        try Data((declaration + String(repeating: " ", count: 131_072)).utf8).write(to: source)
        let prefix = await ProjectIconCache().entry(for: .init(project(root)))?.image
        XCTAssertGreaterThan(try pixel(XCTUnwrap(prefix))[1], 240, "Large source files are read only up to the scan limit")
        try Data((String(repeating: " ", count: 131_072) + declaration).utf8).write(to: source)
        let beyond = await ProjectIconCache().entry(for: .init(project(root)))?.image
        XCTAssertNil(beyond, "Declarations outside the bounded prefix must not be scanned")
        let outside = try directory(); defer { try? FileManager.default.removeItem(at: outside) }
        try png(outside.appendingPathComponent("brand.png"), red: 0, green: 1)
        try Data("<link rel='icon' href='../../\(outside.lastPathComponent)/brand.png'>".utf8).write(to: source)
        let escaped = await ProjectIconCache().entry(for: .init(project(root)))?.image
        XCTAssertNil(escaped, "A source declaration must not resolve outside its project")
        try FileManager.default.removeItem(at: source)
        XCTAssertEqual(mkfifo(source.path, mode_t(0o600)), 0)
        let pipe = await ProjectIconCache().entry(for: .init(project(root)))?.image
        XCTAssertNil(pipe, "A named pipe must be skipped without waiting for a writer")
    }
    func testConcurrentRequestsAndMissingFilesUseBoundedCache() async throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let cache = ProjectIconCache(), key = ProjectIconCache.Key(project(root))
        try png(root.appendingPathComponent("favicon.png"), red: 1, green: 0)
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await cache.entry(for: key)?.image
        }
        let cancelledImage = await cancelled.value; XCTAssertNil(cancelledImage)
        let images = await withTaskGroup(of: CGImage?.self, returning: [CGImage?].self) { group in
            for _ in 0..<20 { group.addTask { await cache.entry(for: key)?.image } }
            var values: [CGImage?] = []; for await image in group { values.append(image) }; return values
        }
        let first = try XCTUnwrap(images.first ?? nil)
        XCTAssertTrue(images.allSatisfy { $0 === first }, "Concurrent consumers should share a decoded thumbnail")
        try FileManager.default.removeItem(at: root.appendingPathComponent("favicon.png"))
        let cached = await cache.entry(for: key)?.image
        XCTAssertTrue(cached === first, "Hot scrolling must not reopen icon files")
        let missingRoot = root.appendingPathComponent("missing0"), missingKey = ProjectIconCache.Key(project(missingRoot))
        let missing = await cache.entry(for: missingKey)?.image; XCTAssertNil(missing)
        try png(missingRoot.appendingPathComponent("favicon.png"), red: 0, green: 1)
        let negativeHit = await cache.entry(for: missingKey)?.image; XCTAssertNil(negativeHit, "Missing files should also be cached")
        for index in 1...512 { _ = await cache.entry(for: .init(project(root.appendingPathComponent("missing\(index)"))))?.image }
        let evicted = await cache.entry(for: missingKey)?.image
        XCTAssertNotNil(evicted, "The oldest miss must be evicted once the cache reaches its bound")
    }
    func testGrayscaleThumbnailsPreserveAlphaAndShareTheCacheEntry() async throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let cache = ProjectIconCache()
        for (name, alpha) in [("partial.png", CGFloat(0.5)), ("transparent.png", CGFloat(0))] {
            try png(root.appendingPathComponent(name), red: 1, green: 0, alpha: alpha, height: 64)
            let key = ProjectIconCache.Key(project(root, icon: name))
            let loaded = await cache.entry(for: key)
            let entry = try XCTUnwrap(loaded), image = try XCTUnwrap(entry.image), grayscale = try XCTUnwrap(entry.grayscale)
            XCTAssertEqual(grayscale.width, 48); XCTAssertEqual(grayscale.height, 24)
            let original = try pixel(image), gray = try pixel(grayscale)
            XCTAssertLessThanOrEqual(abs(Int(gray[0]) - Int(gray[1])), 1)
            XCTAssertLessThanOrEqual(abs(Int(gray[1]) - Int(gray[2])), 1)
            XCTAssertLessThanOrEqual(abs(Int(gray[3]) - Int(original[3])), 1, "Grayscale must preserve icon transparency")
            if alpha > 0 {
                XCTAssertGreaterThan(Int(original[0]) - Int(original[1]), 100)
                XCTAssertGreaterThan(gray[0], 0); XCTAssertLessThan(gray[0], gray[3])
                XCTAssertEqual(Int(gray[0]), 27, accuracy: 1, "Half-transparent red must use CSS grayscale brightness (0.2126 × 128)")
            } else { XCTAssertEqual(gray[3], 0) }
            try FileManager.default.removeItem(at: root.appendingPathComponent(name))
            let reused = await cache.entry(for: key)
            XCTAssertTrue(reused?.image === image)
            XCTAssertTrue(reused?.grayscale === grayscale, "Hover consumers must reuse the same decoded grayscale thumbnail")
        }
    }
    @MainActor func testReusedViewHonorsTheSharedCacheExpiry() async throws {
        _ = NSApplication.shared
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("favicon.png"), project = project(root)
        try png(path, red: 1, green: 0)
        let loaded = await ProjectIconCache.shared.entry(for: .init(project))
        let entry = try XCTUnwrap(loaded)
        // Consume a nearly expired thumbnail, as a row would after scrolling it into view.
        let delay = max(0, entry.expires - ProcessInfo.processInfo.systemUptime - 10)
        try await Task.sleep(for: .seconds(delay))
        let view = ProjectIconView(frame: NSRect(x: 0, y: 0, width: 16, height: 16))
        view.configure(project); defer { view.reset() }
        func pixels(_ icon: ProjectIconView) throws -> [UInt8] {
            var rect = icon.bounds
            return try pixel(XCTUnwrap(icon.image?.cgImage(forProposedRect: &rect, context: nil, hints: nil)))
        }
        XCTAssertGreaterThan(try pixels(view)[0], 240)
        try png(path, red: 0, green: 1)
        try await Task.sleep(for: .seconds(max(0, entry.expires - ProcessInfo.processInfo.systemUptime) + 0.05))
        // Another row refreshes the shared entry; an existing row must use that same image.
        let refreshed = await ProjectIconCache.shared.entry(for: .init(project))
        XCTAssertGreaterThan(try pixel(XCTUnwrap(refreshed?.image))[1], 240)
        view.configure(project)
        XCTAssertGreaterThan(try pixels(view)[1], 240, "A view must not extend the lifetime of an already cached icon by another minute")
    }
    @MainActor func testGrayscaleSwitchingAndReuseDoNotReloadOrRestoreOldImages() async throws {
        _ = NSApplication.shared
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        try png(root.appendingPathComponent("red.png"), red: 1, green: 0)
        try png(root.appendingPathComponent("green.png"), red: 0, green: 1, height: 64)
        for name in ["red.png", "green.png"] {
            _ = await ProjectIconCache.shared.entry(for: .init(project(root, icon: name)))
            try FileManager.default.removeItem(at: root.appendingPathComponent(name))
        }
        let view = ProjectIconView(frame: NSRect(x: 0, y: 0, width: 16, height: 16))
        defer { view.reset() }
        XCTAssertFalse(view.isGrayscale)
        view.configure(project(root, icon: "red.png"))
        let red = try XCTUnwrap(view.image)
        view.isGrayscale = true
        let gray = try XCTUnwrap(view.image)
        XCTAssertFalse(gray === red)
        var rect = view.bounds
        let sample = try pixel(XCTUnwrap(gray.cgImage(forProposedRect: &rect, context: nil, hints: nil)))
        XCTAssertLessThanOrEqual(abs(Int(sample[0]) - Int(sample[1])), 1)
        XCTAssertLessThanOrEqual(abs(Int(sample[1]) - Int(sample[2])), 1)
        for _ in 0..<5 {
            view.isGrayscale = false; XCTAssertTrue(view.image === red)
            view.isGrayscale = true; XCTAssertTrue(view.image === gray)
        }
        view.configure(project(root, icon: "green.png"))
        let greenGray = try XCTUnwrap(view.image)
        XCTAssertEqual(greenGray.size.width, greenGray.size.height * 2, accuracy: 0.01)
        view.isGrayscale = false
        let green = try XCTUnwrap(view.image?.cgImage(forProposedRect: &rect, context: nil, hints: nil))
        XCTAssertGreaterThan(try pixel(green)[1], 240)
        view.reset()
        view.isGrayscale = true; XCTAssertNil(view.image)
        view.isGrayscale = false; XCTAssertNil(view.image, "Reset must clear both image variants")
        view.configure(project(root, icon: "missing.png"))
        view.isGrayscale = true
        XCTAssertNil(view.image, "A reused missing-icon row must not reveal either previous thumbnail")
    }
    @MainActor func testMonogramsAndReusedViewsRejectStaleIconLoads() async throws {
        _ = NSApplication.shared
        for (name, text, color) in [
            ("hey-boss", "HB", 6), ("poe2", "P2", 2), ("Design system", "DS", 11), ("Orchestrator", "OR", 4), ("Ｔ３", "T3", 11), ("🦀", "PR", 6),
            ("नमस्ते", "नत", 14), ("Aↁz", "Aↁ", 0), ("A৴z", "A৴", 13), ("A𐄇z", "A𐄇", 0), ("A⃝Z", "AZ", 10),
            ("ᄀ ᅡ", "가", 13), ("Cafe\u{301}", "CÉ", 15), ("  \u{FEFF}Project\u{FEFF}  ", "PT", 15),
            ("\u{85}Project\u{85}", "PT", 17), ("\u{200B}Project\u{200B}", "PT", 11),
        ] {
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
        view.isGrayscale = true
        let gray = try render(.identity)
        for offset in stride(from: 0, to: gray.count, by: 4) where gray[offset + 3] > 0 {
            XCTAssertLessThanOrEqual(abs(Int(gray[offset]) - Int(gray[offset + 1])), 1)
            XCTAssertLessThanOrEqual(abs(Int(gray[offset + 1]) - Int(gray[offset + 2])), 1)
        }
        XCTAssertTrue(stride(from: 3, to: gray.count, by: 4).contains { gray[$0] > 128 }, "Grayscale must retain visible initials")
        view.isGrayscale = false
        XCTAssertEqual(try render(.identity), expected, "Leaving grayscale must restore the original monogram colors")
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
        let cached = await ProjectIconCache.shared.entry(for: .init(project))?.image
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
        let sheet = try XCTUnwrap(window.commandPalette)
        func icons(_ view: NSView) -> [ProjectIconView] { (view as? ProjectIconView).map { [$0] } ?? view.subviews.flatMap(icons) }
        let content = try XCTUnwrap(sheet.contentView)
        content.layoutSubtreeIfNeeded(); sheet.displayIfNeeded()
        XCTAssertEqual(icons(content).filter { !$0.isHiddenOrHasHiddenAncestor }.count, 2)
        XCTAssertEqual(icons(content).filter { $0.image != nil }.count, 1, "The first layout must use the cached thumbnail without flashing a monogram")
    }

}
