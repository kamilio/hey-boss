import AppKit
import XCTest
@testable import HeyCode

final class FirstLaunchTests: XCTestCase {
    @MainActor func testEmptyWorkspaceFillsWindowInBothAppearancesAndAfterResize() async throws {
        _ = NSApplication.shared
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": [["id": "native", "title": "Hey Code", "path": "/workspace/hey-code"]]])
        let navigation = NavigationModel(store: store), conversation = ConversationModel(store: store)
        await navigation.restoreProjectSelection()
        navigation.historyError = "Codex: one external history record could not be read."
        let window = HeyCodeWindow(navigation: navigation, conversation: conversation)
        window.makeKeyAndOrderFront(nil); defer { window.close() }
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let output = root.appendingPathComponent("out/hey-code-native/first-launch")
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        for name in [NSAppearance.Name.aqua, .darkAqua] {
            window.appearance = NSAppearance(named: name)
            for width: CGFloat in [1260, 800] {
                window.setContentSize(NSSize(width: width, height: 880))
                try await Task.sleep(for: .milliseconds(200))
                let frame = try XCTUnwrap(window.contentView?.superview)
                frame.layoutSubtreeIfNeeded(); window.displayIfNeeded()
                let bitmap = try XCTUnwrap(frame.bitmapImageRepForCachingDisplay(in: frame.bounds))
                frame.cacheDisplay(in: frame.bounds, to: bitmap)
                let scale = CGFloat(bitmap.pixelsWide) / frame.bounds.width
                for x in [0, bitmap.pixelsWide - 1] {
                    for y in [0, bitmap.pixelsHigh - 1] {
                        XCTAssertLessThan(try XCTUnwrap(bitmap.colorAt(x: x, y: y)).alphaComponent, 0.1, "Rounded corners must have no square backing")
                    }
                }
                // The old layout left the entire upper/lower detail pane transparent.
                for x in stride(from: 360, to: Int(width) - 20, by: 100) {
                    for y in [80, 180, 650, 820] {
                        let color = try XCTUnwrap(bitmap.colorAt(x: Int(CGFloat(x) * scale), y: Int(CGFloat(y) * scale))?.usingColorSpace(.sRGB))
                        XCTAssertGreaterThan(color.alphaComponent, 0.99, "Empty detail must fill (\(x), \(y))")
                        if name == .darkAqua { XCTAssertLessThan(color.redComponent, 0.2) }
                        else { XCTAssertGreaterThan(color.redComponent, 0.9) }
                    }
                }
                let theme = name == .darkAqua ? "dark" : "light"
                try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: output.appendingPathComponent("native-empty-\(theme)-\(Int(width)).png"))
                XCTAssertNil(conversation.thread)
                XCTAssertTrue(navigation.groups.allSatisfy { $0.threads.isEmpty })
            }
        }
    }
}
