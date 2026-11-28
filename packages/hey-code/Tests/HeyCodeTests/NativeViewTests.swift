import AppKit
import XCTest
@testable import HeyCode

final class NativeViewTests: XCTestCase {
    @MainActor func testNativeTablesReuseVisibleRowsAndKeepWindowRounded() async throws {
        _ = NSApplication.shared
        let store = try HistoryStore(path: ":memory:")
        try await store.write(["projects": [["id": "p", "title": "Native project"]], "threads": [["id": "t", "projectId": "p", "title": "Long chat", "provider": "codex", "status": "running"]], "messages": (0..<1000).map { ["threadId": "t", "id": "m\($0)", "kind": "assistant", "text": "A native message with enough text to occupy a full row.\n\nSecond paragraph."] }])
        let navigation = NavigationModel(store: store), conversation = ConversationModel(store: store)
        await navigation.refresh(); await conversation.open("t")
        let window = HeyCodeWindow(navigation: navigation, conversation: conversation)
        window.orderFront(nil)
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(250))
        window.contentView?.layoutSubtreeIfNeeded()
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        let views = descendants(try XCTUnwrap(window.contentView))
        let outline = try XCTUnwrap(views.compactMap { $0 as? NSOutlineView }.first)
        let transcript = try XCTUnwrap(views.compactMap { $0 as? NSTableView }.first { !($0 is NSOutlineView) })
        XCTAssertGreaterThan(outline.numberOfRows, 0)
        XCTAssertEqual(transcript.numberOfRows, 80)
        let visible = transcript.rows(in: transcript.visibleRect)
        XCTAssertLessThan(visible.length, 30)
        let liveRows = descendants(transcript).filter { $0 is NSTableRowView }.count
        XCTAssertLessThan(liveRows, 35, "AppKit instantiated nonvisible transcript rows")
        XCTAssertEqual(window.contentView?.layer?.cornerRadius, 16)
        XCTAssertEqual(window.contentView?.layer?.masksToBounds, true)
        XCTAssertFalse(window.isOpaque)
        XCTAssertFalse(views.contains { String(describing: type(of: $0)).contains("WebView") })
        transcript.scrollRowToVisible(0)
        await conversation.page(older: true)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertLessThanOrEqual(conversation.items.count, 160)
    }
}
