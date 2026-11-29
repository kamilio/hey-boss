import AppKit
import XCTest
@testable import HeyCode

final class TranscriptViewportTests: XCTestCase {
    @MainActor func testComposerResizingKeepsLatestVisibleAndPreservesAnOlderAnchor() async throws {
        _ = NSApplication.shared
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": [["id": "p", "title": "Project"]], "threads": [["id": "t", "projectId": "p", "title": "Long conversation", "provider": "codex", "status": "running"]], "messages": (0..<200).map { ["threadId": "t", "id": "m\($0)", "kind": "assistant", "text": "Message \($0)\n\nA reply in a long conversation."] }])
        let navigation = NavigationModel(store: store), conversation = ConversationModel(store: store)
        conversation.actions.send = { _, _, _ in }
        await navigation.refresh(); await conversation.open("t")
        let window = HeyCodeWindow(navigation: navigation, conversation: conversation)
        window.makeKeyAndOrderFront(nil); defer { window.close() }
        func settle() async throws {
            try await Task.sleep(for: .milliseconds(100))
            window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded()
        }
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        try await settle()
        let table = try XCTUnwrap(descendants(try XCTUnwrap(window.contentView)).compactMap { $0 as? NSTableView }.first { $0.accessibilityIdentifier() == "conversation-transcript" })
        let scroll = try XCTUnwrap(table.enclosingScrollView)
        let draft = (1...20).map { "Draft line \($0)" }.joined(separator: "\n")
        func checkLatest(_ reason: String, file: StaticString = #filePath, line: UInt = #line) {
            XCTAssertTrue(conversation.followsLatest, reason, file: file, line: line)
            XCTAssertGreaterThanOrEqual(scroll.contentView.bounds.maxY, table.bounds.maxY - 1, reason, file: file, line: line)
        }
        checkLatest("Opening the chat shows its latest message")
        for text in [draft, "", draft] {
            conversation.draft = text; try await settle()
            checkLatest("Changing composer height keeps the latest reply visible")
        }
        try await store.write(["messages": [["threadId": "t", "id": "new", "kind": "assistant", "text": "A reply while composing"]]])
        await conversation.refreshLatest(); try await settle()
        XCTAssertEqual(conversation.items.last?.id, "new")
        checkLatest("New replies remain visible after composer growth")

        table.scrollRowToVisible(15); try await settle()
        XCTAssertFalse(conversation.followsLatest)
        let row = table.rows(in: scroll.contentView.bounds).location
        let anchor = conversation.items[row].id
        let offset = table.rect(ofRow: row).minY - scroll.contentView.bounds.minY
        for text in ["", draft, ""] {
            conversation.draft = text; try await settle()
            let current = try XCTUnwrap(conversation.items.firstIndex { $0.id == anchor })
            XCTAssertEqual(table.rect(ofRow: current).minY - scroll.contentView.bounds.minY, offset, accuracy: 1, "Resizing the composer keeps an older reading position")
            XCTAssertFalse(conversation.followsLatest)
        }
        try await store.write(["messages": [["threadId": "t", "id": "offscreen", "kind": "assistant", "text": "Wait until the reader returns"]]])
        await conversation.refreshLatest(); try await settle()
        XCTAssertTrue(conversation.hasNewer)
        XCTAssertFalse(conversation.items.contains { $0.id == "offscreen" })

        try await store.write(["messages": [["threadId": "t", "id": "tall", "kind": "assistant", "text": String(repeating: "A long live reply needs to keep its final line visible.\n", count: 90)]]])
        await conversation.open("t"); try await settle()
        XCTAssertGreaterThan(table.rect(ofRow: table.numberOfRows - 1).height, scroll.contentSize.height)
        checkLatest("Latest reaches the end of a reply taller than the viewport")
        conversation.draft = draft; try await settle()
        checkLatest("Composer growth also follows the end of a tall reply")

        window.setContentSize(NSSize(width: 1260, height: 760))
        window.contentView?.layoutSubtreeIfNeeded()
        let event = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: 360, wheel2: 0, wheel3: 0))
        scroll.scrollWheel(with: try XCTUnwrap(NSEvent(cgEvent: event)))
        try await settle()
        XCTAssertFalse(conversation.followsLatest, "A real scroll gesture can interrupt pending resize restoration")
        XCTAssertLessThan(scroll.contentView.bounds.maxY, table.bounds.maxY - 100)
        let readingOffset = scroll.contentView.bounds.minY
        try await store.write(["messages": [["threadId": "t", "id": "after-scroll", "kind": "assistant", "text": "A later reply must not pull the reader down"]]])
        await conversation.refreshLatest(); try await settle()
        XCTAssertEqual(scroll.contentView.bounds.minY, readingOffset, accuracy: 1)
        XCTAssertTrue(conversation.hasNewer)
    }
}
