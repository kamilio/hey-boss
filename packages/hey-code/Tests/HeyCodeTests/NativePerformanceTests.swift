import AppKit
import XCTest
@testable import HeyCode

final class NativePerformanceTests: XCTestCase {
    @MainActor private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
    @MainActor private func waitForPaint(_ window: NSWindow, containing text: String) async throws -> NSTableView {
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded()
            let views = descendants(try XCTUnwrap(window.contentView))
            if let table = views.compactMap({ $0 as? NSTableView }).first(where: { !($0 is NSOutlineView) }),
               let body = descendants(table).compactMap({ $0 as? NSTextView }).first(where: { $0.string.contains(text) }),
               let container = body.textContainer, let layout = body.layoutManager {
                layout.ensureLayout(for: container)
                if layout.usedRect(for: container).height <= body.bounds.height + 1 { return table }
            }
            try await Task.sleep(for: .milliseconds(1))
        }
        throw CodeError(message: "Native transcript did not paint the expected message")
    }
    @MainActor func testNativeTranscriptAtExcerptLimit() async throws {
        _ = NSApplication.shared
        let store = try HistoryStore(path: ":memory:")
        try await store.write(["projects": [["id": "p", "title": "Native stress"]], "threads": [["id": "t", "projectId": "p", "title": "Long native transcript", "provider": "codex", "status": "running"]]])
        let text = String(repeating: "**Native history** with `code` and selectable text. A paragraph that wraps across the window.\n\n", count: 100)
        for batch in 0..<2 {
            try await store.write(["messages": (0..<1000).map { ["threadId": "t", "id": "m\(batch * 1000 + $0)", "kind": "assistant", "text": "Message \(batch * 1000 + $0)\n" + text] }])
        }
        try await store.write(["threads": [["id": "other", "projectId": "p", "title": "Other conversation", "provider": "claude"]], "messages": (1920..<2000).map { ["threadId": "other", "id": "m\($0)", "kind": "assistant", "text": "Other \($0)\n" + text] }])
        let navigation = NavigationModel(store: store), conversation = ConversationModel(store: store)
        await navigation.refresh(); await conversation.open("t")
        let start = ContinuousClock.now
        let window = HeyCodeWindow(navigation: navigation, conversation: conversation)
        window.orderFront(nil); defer { window.close() }
        let table = try await waitForPaint(window, containing: "Message 1999")
        let firstPaint = milliseconds(start.duration(to: .now))
        var refresh: [Double] = [], resize: [Double] = [], scroll: [Double] = [], switching: [Double] = []
        for sample in 0..<20 {
            try await store.write(["messages": [["threadId": "t", "id": "m1999", "kind": "assistant", "text": "Update \(sample)\n" + text]]])
            let start = ContinuousClock.now
            await conversation.refreshLatest()
            _ = try await waitForPaint(window, containing: "Update \(sample)\n")
            refresh.append(milliseconds(start.duration(to: .now)))
        }
        var visibleText = "Update 19\n"
        for sample in 0..<20 {
            let start = ContinuousClock.now
            window.setContentSize(NSSize(width: sample % 2 == 0 ? 1000 : 1260, height: 880))
            _ = try await waitForPaint(window, containing: visibleText)
            resize.append(milliseconds(start.duration(to: .now)))
            let scrollStart = ContinuousClock.now
            table.scrollRowToVisible(sample % 2 == 0 ? 0 : table.numberOfRows - 1)
            visibleText = sample % 2 == 0 ? "Message 1920\n" : "Update 19\n"
            _ = try await waitForPaint(window, containing: visibleText)
            scroll.append(milliseconds(scrollStart.duration(to: .now)))
        }
        for sample in 0..<20 {
            let start = ContinuousClock.now
            await conversation.open(sample % 2 == 0 ? "other" : "t")
            _ = try await waitForPaint(window, containing: sample % 2 == 0 ? "Other 1999\n" : "Update 19\n")
            switching.append(milliseconds(start.duration(to: .now)))
        }
        XCTAssertEqual(table.numberOfRows, 80)
        let liveRows = descendants(table).filter { $0 is NSTableRowView }.count
        XCTAssertLessThan(liveRows, 35)
        XCTAssertLessThanOrEqual(conversation.items.count, 160)
        func p95(_ values: [Double]) -> Double { values.sorted()[values.count * 95 / 100] }
        #if DEBUG
        let configuration = "debug"
        #else
        let configuration = "release"
        #endif
        let metrics: [String: Any] = ["configuration": configuration, "measurement": "AppKit layout/display completion, excluding GPU presentation; refresh includes 16 ms coalescing", "samplesPerOperation": 20, "initialNativePaintMs": firstPaint, "refreshToNativePaintP95Ms": p95(refresh), "resizeLayoutP95Ms": p95(resize), "scrollLayoutP95Ms": p95(scroll), "switchToNativePaintP95Ms": p95(switching), "storedMessages": 2080, "retainedMessages": conversation.items.count, "liveNativeRows": liveRows, "excerptCharacters": 8192]
        print("NATIVE_PERFORMANCE " + String(decoding: try JSONSerialization.data(withJSONObject: metrics, options: [.sortedKeys]), as: UTF8.self))
    }
    private func milliseconds(_ duration: Duration) -> Double { Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15 }
}
