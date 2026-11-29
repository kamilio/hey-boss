import AppKit
import XCTest
@testable import HeyCode

final class ComposerLayoutTests: XCTestCase {
    @MainActor func testTrailingBlankLinesGrowBeforeScrollingAndClearToOriginalPosition() async throws {
        _ = NSApplication.shared
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": [["id": "p", "title": "Project"]], "threads": [["id": "t", "projectId": "p", "title": "Chat", "provider": "codex"]]])
        let navigation = NavigationModel(store: store), conversation = ConversationModel(store: store)
        conversation.actions.send = { _, _, _ in }
        await navigation.refresh(); await conversation.open("t")
        let window = HeyCodeWindow(navigation: navigation, conversation: conversation)
        window.makeKeyAndOrderFront(nil); defer { window.close() }
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        func settle() async throws {
            try await Task.sleep(for: .milliseconds(100))
            window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded()
        }
        try await settle()
        let editor = try XCTUnwrap(descendants(try XCTUnwrap(window.contentView)).compactMap { $0 as? NSTextView }.first { $0.accessibilityIdentifier() == "message-composer" })
        let scroll = try XCTUnwrap(editor.enclosingScrollView), layout = try XCTUnwrap(editor.layoutManager)
        let initialHeight = scroll.frame.height, initialOrigin = editor.convert(editor.textContainerOrigin, to: scroll)
        XCTAssertTrue(window.makeFirstResponder(editor))
        editor.insertText("First line", replacementRange: NSRange(location: NSNotFound, length: 0))
        for line in 2...8 {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .shift, timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
            window.sendEvent(event); try await settle()
            XCTAssertEqual(conversation.draft, "First line" + String(repeating: "\n", count: line - 1))
            XCTAssertGreaterThanOrEqual(scroll.contentSize.height, CGFloat(line) * 22.75 - 1, "The empty line needs room before the first character is typed")
            XCTAssertEqual(scroll.contentView.bounds.minY, -4, accuracy: 1, "Short drafts keep their internal padding without scrolling their first line away")
            let lastLine = layout.extraLineFragmentRect.offsetBy(dx: editor.textContainerOrigin.x, dy: editor.textContainerOrigin.y)
            let visible = editor.convert(scroll.contentView.bounds, from: scroll.contentView)
            XCTAssertLessThanOrEqual(lastLine.maxY, visible.maxY + 1, "The trailing blank line must stay visible")
        }
        editor.insertText(String(repeating: "\n", count: 30), replacementRange: NSRange(location: NSNotFound, length: 0))
        try await settle()
        XCTAssertEqual(scroll.frame.height, 208, accuracy: 1)
        XCTAssertGreaterThan(editor.frame.height, scroll.contentSize.height)
        XCTAssertGreaterThan(scroll.contentView.bounds.minY, 0)
        conversation.draft = ""; try await settle()
        XCTAssertEqual(scroll.frame.height, initialHeight, accuracy: 1)
        XCTAssertEqual(editor.convert(editor.textContainerOrigin, to: scroll).y, initialOrigin.y, accuracy: 1)
    }
}
