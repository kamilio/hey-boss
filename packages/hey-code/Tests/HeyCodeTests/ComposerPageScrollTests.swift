import AppKit
import XCTest
@testable import HeyCode

final class ComposerPageScrollTests: XCTestCase {
    @MainActor func testPageKeysMoveTranscriptAndPreserveTheDraft() async throws {
        let chat = try await Chat.make()
        defer { chat.window.close() }
        chat.model.draft = "Keep this draft"; try await chat.settle()
        let selection = NSRange(location: 5, length: 4)
        chat.editor.setSelectedRange(selection)
        let before = try chat.anchor()
        let distance = chat.scroll.contentView.bounds.height - 36
        try chat.key(up: true)
        XCTAssertEqual(chat.offset(of: before.row) - before.offset, distance, accuracy: 1)
        let reading = try chat.anchor()
        try await chat.settle()
        XCTAssertEqual(chat.offset(of: reading.row), reading.offset, accuracy: 1, "Deferred row measurement preserves the new reading position")
        XCTAssertFalse(chat.model.followsLatest)
        XCTAssertTrue(chat.window.firstResponder === chat.editor)
        XCTAssertEqual(chat.editor.selectedRange(), selection)
        XCTAssertEqual(chat.editor.string, "Keep this draft")
        XCTAssertEqual(chat.model.draft, "Keep this draft")

        let beforeDown = try chat.anchor()
        let remaining = max(0, chat.table.bounds.maxY - chat.scroll.contentView.bounds.maxY)
        try chat.key(up: false)
        XCTAssertEqual(beforeDown.offset - chat.offset(of: beforeDown.row), min(distance, remaining), accuracy: 1)
        try await chat.settle()
        for _ in 0..<5 where chat.scroll.contentView.bounds.maxY < chat.table.bounds.maxY - 1 {
            try chat.key(up: false); try await chat.settle()
        }
        XCTAssertEqual(chat.scroll.contentView.bounds.maxY, chat.table.bounds.maxY, accuracy: 1)
        XCTAssertTrue(chat.model.followsLatest, "Reaching the actual latest message resumes following")

        try chat.key(up: true); try await chat.settle()
        for modifier in [NSEvent.ModifierFlags.shift, .command, .option, .control] {
            for up in [true, false] {
                XCTAssertTrue(chat.window.makeFirstResponder(chat.editor))
                let anchor = try chat.anchor()
                try chat.key(up: up, modifiers: modifier); try await chat.settle()
                XCTAssertEqual(chat.offset(of: anchor.row), anchor.offset, accuracy: 1, "Modified page keys retain native editor handling")
            }
        }
        XCTAssertTrue(chat.window.makeFirstResponder(chat.editor))
        chat.editor.setSelectedRange(NSRange(location: 0, length: 0))
        chat.editor.setMarkedText("候", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        let composing = try chat.anchor()
        try chat.key(up: true); try chat.key(up: false); try await chat.settle()
        XCTAssertEqual(chat.offset(of: composing.row), composing.offset, accuracy: 1, "Input-method composition must not navigate the transcript")
        chat.editor.unmarkText()
    }

    @MainActor func testLongDraftScrollsInternallyBeforeHandingOffAtEitherEdge() async throws {
        let chat = try await Chat.make()
        defer { chat.window.close() }
        try chat.key(up: true); try await chat.settle()
        try chat.key(up: true); try await chat.settle()
        let draft = (1...24).map { "Draft line \($0)" }.joined(separator: "\n")
        chat.model.draft = draft; try await chat.settle()
        let inputScroll = try XCTUnwrap(chat.editor.enclosingScrollView)
        XCTAssertGreaterThan(chat.editor.bounds.height, inputScroll.contentSize.height)
        chat.editor.setSelectedRange(NSRange(location: 0, length: 0))
        inputScroll.contentView.scroll(to: .zero)
        inputScroll.reflectScrolledClipView(inputScroll.contentView)
        for up in [false, true] {
            for _ in 0..<12 {
                let bounds = inputScroll.contentView.bounds
                let canScroll = up ? bounds.minY > 1 : bounds.maxY < chat.editor.bounds.maxY - 1
                if !canScroll { break }
                let anchor = try chat.anchor()
                try chat.key(up: up); try await chat.settle()
                XCTAssertEqual(chat.offset(of: anchor.row), anchor.offset, accuracy: 1, "A scrollable draft consumes page navigation")
                if up { XCTAssertLessThan(inputScroll.contentView.bounds.minY, bounds.minY) }
                else { XCTAssertGreaterThan(inputScroll.contentView.bounds.minY, bounds.minY) }
            }
            if up { XCTAssertLessThanOrEqual(inputScroll.contentView.bounds.minY, 1) }
            else { XCTAssertGreaterThanOrEqual(inputScroll.contentView.bounds.maxY, chat.editor.bounds.maxY - 1) }
            let before = try chat.anchor(), selection = chat.editor.selectedRange()
            try chat.key(up: up)
            XCTAssertEqual(chat.offset(of: before.row) - before.offset, (up ? 1 : -1) * (chat.scroll.contentView.bounds.height - 36), accuracy: 1)
            try await chat.settle()
            XCTAssertEqual(chat.editor.selectedRange(), selection)
            XCTAssertEqual(chat.model.draft, draft)
            XCTAssertTrue(chat.window.firstResponder === chat.editor)
        }
    }

    @MainActor func testPageNavigationOverridesPendingResizeAndSurvivesNewMessages() async throws {
        let chat = try await Chat.make()
        defer { chat.window.close() }
        chat.window.setContentSize(NSSize(width: 1260, height: 760))
        chat.window.contentView?.layoutSubtreeIfNeeded()
        try chat.key(up: true)
        let reading = try chat.anchor()
        try await chat.settle()
        XCTAssertEqual(chat.offset(of: reading.row), reading.offset, accuracy: 1, "Pending resize restoration must keep the user's page navigation")
        XCTAssertFalse(chat.model.followsLatest)
        try await chat.store.write(["messages": [["threadId": "t", "id": "new", "kind": "assistant", "text": "A later reply"]]])
        await chat.model.refreshLatest(); try await chat.settle()
        XCTAssertTrue(chat.model.hasNewer)
        XCTAssertFalse(chat.model.followsLatest)
        XCTAssertEqual(chat.offset(of: reading.row), reading.offset, accuracy: 1, "Incoming content must not pull a reader back to the end")
    }

    @MainActor private struct Chat {
        let store: HistoryStore
        let model: ConversationModel
        let window: HeyCodeWindow
        let editor: NSTextView
        let table: NSTableView
        let scroll: NSScrollView

        static func make() async throws -> Chat {
            _ = NSApplication.shared
            let store = try await HistoryStore(path: ":memory:")
            try await store.write(["projects": [["id": "p", "title": "Project"]], "threads": [["id": "t", "projectId": "p", "title": "Long conversation", "provider": "codex", "status": "running"]], "messages": (0..<100).map { ["threadId": "t", "id": "m\($0)", "kind": "assistant", "text": "A uniform reply in a long conversation."] }])
            let navigation = NavigationModel(store: store), model = ConversationModel(store: store)
            model.actions.send = { _, _, _ in XCTFail("Page navigation must not send the draft") }
            await navigation.refresh(); await model.open("t")
            let window = HeyCodeWindow(navigation: navigation, conversation: model)
            window.makeKeyAndOrderFront(nil)
            do {
                try await Task.sleep(for: .milliseconds(100))
                window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded()
                func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
                let views = descendants(try XCTUnwrap(window.contentView))
                let editor = try XCTUnwrap(views.compactMap { $0 as? NSTextView }.first { $0.accessibilityIdentifier() == "message-composer" })
                let table = try XCTUnwrap(views.compactMap { $0 as? NSTableView }.first { $0.accessibilityIdentifier() == "conversation-transcript" })
                XCTAssertTrue(window.makeFirstResponder(editor))
                return Chat(store: store, model: model, window: window, editor: editor, table: table, scroll: try XCTUnwrap(table.enclosingScrollView))
            } catch { window.close(); throw error }
        }

        func settle() async throws {
            try await Task.sleep(for: .milliseconds(100))
            window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded()
        }
        func key(up: Bool, modifiers: NSEvent.ModifierFlags = []) throws {
            let character = up ? "\u{f72c}" : "\u{f72d}"
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: character, charactersIgnoringModifiers: character, isARepeat: false, keyCode: up ? 116 : 121))
            window.sendEvent(event)
        }
        func anchor() throws -> (row: Int, offset: CGFloat) {
            let visible = table.rows(in: scroll.contentView.bounds)
            let row = try XCTUnwrap((visible.location..<min(table.numberOfRows, NSMaxRange(visible))).first { table.rect(ofRow: $0).maxY > scroll.contentView.bounds.minY + table.intercellSpacing.height + 15 })
            return (row, offset(of: row))
        }
        func offset(of row: Int) -> CGFloat { table.rect(ofRow: row).minY - scroll.contentView.bounds.minY }
    }
}
