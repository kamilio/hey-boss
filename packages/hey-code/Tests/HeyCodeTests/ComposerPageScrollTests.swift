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
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            XCTAssertEqual(chat.offset(of: before.row), before.offset, accuracy: 1, "A page tap starts an animation instead of jumping immediately")
        }
        try await chat.settle()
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
        try chat.key(up: false); try await chat.settle()
        XCTAssertEqual(beforeDown.offset - chat.offset(of: beforeDown.row), min(distance, remaining), accuracy: 1)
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
            try chat.key(up: up); try await chat.settle()
            XCTAssertEqual(chat.offset(of: before.row) - before.offset, (up ? 1 : -1) * (chat.scroll.contentView.bounds.height - 36), accuracy: 1)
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
        let before = try chat.anchor()
        try chat.key(up: true); try await chat.settle()
        let reading = try chat.anchor()
        XCTAssertGreaterThan(chat.offset(of: before.row) - before.offset, chat.scroll.contentView.bounds.height / 2, "Pending resize restoration must keep the user's page navigation")
        XCTAssertFalse(chat.model.followsLatest)
        try await chat.store.write(["messages": [["threadId": "t", "id": "new", "kind": "assistant", "text": "A later reply"]]])
        await chat.model.refreshLatest(); try await chat.settle()
        XCTAssertTrue(chat.model.hasNewer)
        XCTAssertFalse(chat.model.followsLatest)
        XCTAssertEqual(chat.offset(of: reading.row), reading.offset, accuracy: 1, "Incoming content must not pull a reader back to the end")
    }

    @MainActor func testHeldPageRepeatsContinueAndReleaseStopsMotion() async throws {
        let chat = try await Chat.make()
        defer { chat.window.close() }
        let start = try chat.anchor(), distance = chat.scroll.contentView.bounds.height - 36
        try chat.pageEvent(up: true, type: .keyDown)
        try await chat.settle(milliseconds: 250)
        XCTAssertGreaterThan(chat.offset(of: start.row) - start.offset, distance * 1.2, "Holding continues beyond the initial page")
        let beforeRepeat = chat.offset(of: start.row)
        for _ in 0..<4 {
            try chat.pageEvent(up: true, type: .keyDown, repeating: true)
            try await chat.settle(milliseconds: 25)
        }
        XCTAssertGreaterThan(chat.offset(of: start.row) - beforeRepeat, distance * 0.45, "Native repeat events must not restart the slow beginning of the page animation")
        try chat.pageEvent(up: true, type: .keyUp)
        let released = try chat.anchor()
        try await chat.settle()
        XCTAssertEqual(chat.offset(of: released.row), released.offset, accuracy: 1, "Keyup stops held motion")

        try chat.pageEvent(up: true, type: .keyDown); try await chat.settle(milliseconds: 280)
        let modifier = try XCTUnwrap(NSEvent.keyEvent(with: .flagsChanged, location: .zero, modifierFlags: .shift, timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: chat.window.windowNumber, context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: 56))
        chat.window.sendEvent(modifier)
        let modified = try chat.anchor()
        try await chat.settle()
        XCTAssertEqual(chat.offset(of: modified.row), modified.offset, accuracy: 1, "A modifier stops held navigation")
        try chat.pageEvent(up: true, type: .keyUp)

        try chat.pageEvent(up: true, type: .keyDown); try await chat.settle(milliseconds: 280)
        XCTAssertTrue(chat.window.makeFirstResponder(chat.table))
        let blurred = try chat.anchor()
        try await chat.settle()
        XCTAssertEqual(chat.offset(of: blurred.row), blurred.offset, accuracy: 1, "Leaving the composer stops held navigation")
    }

    @MainActor func testThreadSwitchCancelsHeldNavigation() async throws {
        let chat = try await Chat.make()
        defer { chat.window.close() }
        try await chat.store.write(["threads": [["id": "other", "projectId": "p", "title": "Other conversation", "provider": "claude"]], "messages": [["threadId": "other", "id": "other-message", "kind": "assistant", "text": String(repeating: "Other reply.\n\n", count: 300)]]])
        try chat.pageEvent(up: true, type: .keyDown); try await chat.settle(milliseconds: 250)
        await chat.model.open("other"); try await chat.settle()
        let switched = try chat.anchor()
        try await chat.settle()
        XCTAssertEqual(chat.offset(of: switched.row), switched.offset, accuracy: 1, "The old conversation's held key must not scroll the new conversation")
        XCTAssertEqual(chat.scroll.contentView.bounds.maxY, chat.table.bounds.maxY, accuracy: 1)
        XCTAssertTrue(chat.model.followsLatest)
        try chat.pageEvent(up: true, type: .keyUp)
    }

    @MainActor func testWheelTakesOverFromHeldMotion() async throws {
        let chat = try await Chat.make()
        defer { chat.window.close() }
        try chat.pageEvent(up: true, type: .keyDown); try await chat.settle(milliseconds: 250)
        let wheel = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: 120, wheel2: 0, wheel3: 0))
        chat.scroll.scrollWheel(with: try XCTUnwrap(NSEvent(cgEvent: wheel)))
        try await chat.settle() // Let AppKit finish the wheel gesture's own scrolling.
        let wheeled = try chat.anchor()
        try await chat.settle()
        XCTAssertEqual(chat.offset(of: wheeled.row), wheeled.offset, accuracy: 1, "A real wheel gesture takes over from held-key motion")

    }

    @MainActor func testDetachingTheTranscriptReleasesItsActiveDisplayLink() async throws {
        let chat = try await Chat.make()
        defer { chat.window.close() }
        try chat.pageEvent(up: true, type: .keyDown); try await chat.settle(milliseconds: 250)
        weak var coordinator = chat.table.delegate as AnyObject?
        XCTAssertNotNil(coordinator)
        chat.window.contentView = nil
        try await chat.settle()
        XCTAssertNil(coordinator, "An active display link must not retain a detached transcript coordinator")
    }

    @MainActor func testUpwardMotionReleasesFollowBeforeAStreamRefresh() async throws {
        let chat = try await Chat.make()
        defer { chat.window.close() }
        try await chat.store.write(["messages": [["threadId": "t", "id": "streamed", "kind": "assistant", "text": "A newly streamed reply"]]])
        XCTAssertTrue(chat.model.followsLatest)
        try chat.pageEvent(up: true, type: .keyDown)
        XCTAssertFalse(chat.model.followsLatest, "Release follow before the first eased frame can be mistaken for still being at the bottom")
        try chat.pageEvent(up: true, type: .keyUp)
        await chat.model.refreshLatest(); try await chat.settle()
        XCTAssertTrue(chat.model.hasNewer)
        XCTAssertFalse(chat.model.items.contains { $0.id == "streamed" })
        XCTAssertFalse(chat.model.followsLatest)
        XCTAssertLessThan(chat.scroll.contentView.bounds.maxY, chat.table.bounds.maxY - 100)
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
            // Each page stays inside a measured message, so exact motion checks do not
            // depend on estimates for newly visible rows elsewhere in the transcript.
            try await store.write(["projects": [["id": "p", "title": "Project"]], "threads": [["id": "t", "projectId": "p", "title": "Long conversation", "provider": "codex", "status": "running"]], "messages": (0..<10).map { ["threadId": "t", "id": "m\($0)", "kind": "assistant", "text": String(repeating: "Reply.\n\n", count: 300)] }])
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
                let scroll = try XCTUnwrap(table.enclosingScrollView)
                for _ in 0..<20 {
                    window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded()
                    if table.rect(ofRow: table.numberOfRows - 1).height > 8 * table.visibleRect.height,
                       scroll.contentView.bounds.maxY >= table.bounds.maxY - 1 { break }
                    try await Task.sleep(for: .milliseconds(20))
                }
                XCTAssertGreaterThan(table.rect(ofRow: table.numberOfRows - 1).height, 8 * table.visibleRect.height, "Page-motion checks need a measured reply taller than all tested scroll distances")
                XCTAssertTrue(window.makeFirstResponder(editor))
                return Chat(store: store, model: model, window: window, editor: editor, table: table, scroll: scroll)
            } catch { window.close(); throw error }
        }

        func settle(milliseconds: Int = 230) async throws {
            try await Task.sleep(for: .milliseconds(milliseconds))
            window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded()
        }
        func key(up: Bool, modifiers: NSEvent.ModifierFlags = []) throws {
            try pageEvent(up: up, type: .keyDown, modifiers: modifiers)
            try pageEvent(up: up, type: .keyUp, modifiers: modifiers)
        }
        func pageEvent(up: Bool, type: NSEvent.EventType, modifiers: NSEvent.ModifierFlags = [], repeating: Bool = false) throws {
            let character = up ? "\u{f72c}" : "\u{f72d}"
            let event = try XCTUnwrap(NSEvent.keyEvent(with: type, location: .zero, modifierFlags: modifiers, timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, characters: character, charactersIgnoringModifiers: character, isARepeat: repeating, keyCode: up ? 116 : 121))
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
