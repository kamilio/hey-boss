import AppKit
import XCTest
@testable import HeyCode

final class ComposerNavigationTests: XCTestCase {
    @MainActor func testHomeAndEndFollowMacVisualLineSelection() async throws {
        _ = NSApplication.shared
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": [["id": "p", "title": "Project"]], "threads": [["id": "t", "projectId": "p", "title": "Chat", "provider": "codex"]]])
        let navigation = NavigationModel(store: store), conversation = ConversationModel(store: store)
        conversation.actions.send = { _, _, _ in XCTFail("Navigation must not send the draft") }
        await navigation.refresh(); await conversation.open("t")
        let window = HeyCodeWindow(navigation: navigation, conversation: conversation)
        window.makeKeyAndOrderFront(nil); defer { window.close() }
        func settle() async throws {
            try await Task.sleep(for: .milliseconds(80))
            window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded()
        }
        try await settle()
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        let editor = try XCTUnwrap(descendants(try XCTUnwrap(window.contentView)).compactMap { $0 as? NSTextView }.first { $0.accessibilityIdentifier() == "message-composer" })
        XCTAssertTrue(window.makeFirstResponder(editor))
        func key(_ home: Bool, modifiers: NSEvent.ModifierFlags = []) throws {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: home ? "\u{f729}" : "\u{f72b}", charactersIgnoringModifiers: home ? "\u{f729}" : "\u{f72b}", isARepeat: false, keyCode: home ? 115 : 119))
            window.sendEvent(event)
        }
        let draft = "First line\nSecond line\nLast line"
        conversation.draft = draft; try await settle()
        editor.setSelectedRange(NSRange(location: 15, length: 0))
        try key(true)
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 11, length: 0))
        try key(false)
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 22, length: 0))
        editor.setSelectedRange(NSRange(location: 15, length: 0))
        try key(true, modifiers: .shift)
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 11, length: 4))
        try key(false, modifiers: .shift)
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 11, length: 11), "T3 follows Mac boundary selection: reversing direction grows the selection")
        XCTAssertEqual(conversation.draft, draft)
        for affinity: NSSelectionAffinity in [.downstream, .upstream] {
            editor.setSelectedRange(NSRange(location: 5, length: 22), affinity: affinity, stillSelecting: false)
            try key(true)
            XCTAssertEqual(editor.selectedRange(), NSRange(location: 0, length: 0), "Home uses the start of an existing selection")
            editor.setSelectedRange(NSRange(location: 5, length: 22), affinity: affinity, stillSelecting: false)
            try key(false)
            XCTAssertEqual(editor.selectedRange(), NSRange(location: 32, length: 0), "End uses the end of an existing selection")
        }
        editor.setSelectedRange(NSRange(location: 5, length: 22), affinity: .downstream, stillSelecting: false)
        try key(true, modifiers: .shift)
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 0, length: 27), "Shift-Home extends from the selection's start")
        editor.setSelectedRange(NSRange(location: 5, length: 22), affinity: .upstream, stillSelecting: false)
        try key(false, modifiers: .shift)
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 5, length: 27), "Shift-End extends from the selection's end")

        conversation.draft = String(repeating: "漢字🙂", count: 120); try await settle()
        let layout = try XCTUnwrap(editor.layoutManager), container = try XCTUnwrap(editor.textContainer)
        layout.ensureLayout(for: container)
        var first = NSRange(), second = NSRange()
        _ = layout.lineFragmentRect(forGlyphAt: 0, effectiveRange: &first)
        _ = layout.lineFragmentRect(forGlyphAt: NSMaxRange(first), effectiveRange: &second)
        let characters = layout.characterRange(forGlyphRange: second, actualGlyphRange: nil)
        XCTAssertGreaterThan(characters.location, 0)
        XCTAssertGreaterThan(characters.length, 8)
        editor.setSelectedRange(NSRange(location: characters.location + 4, length: 0))
        try key(true)
        XCTAssertEqual(editor.selectedRange(), NSRange(location: characters.location, length: 0), "Home uses the wrapped visual line")
        try key(false)
        XCTAssertEqual(editor.selectedRange(), NSRange(location: NSMaxRange(characters), length: 0), "End uses the wrapped visual line")
        try key(true, modifiers: .shift)
        XCTAssertEqual(editor.selectedRange(), characters, "Shift-Home at an upstream wrap boundary selects the same line")
        XCTAssertEqual(editor.string, conversation.draft)
        let scroll = try XCTUnwrap(editor.enclosingScrollView)
        for width: CGFloat in [800, 1260] {
            window.setContentSize(NSSize(width: width, height: 880)); try await settle()
            XCTAssertEqual(editor.frame.width, scroll.contentSize.width - scroll.contentInsets.left - scroll.contentInsets.right, accuracy: 1, "The editor follows the padded viewport after window resizing")
            XCTAssertEqual(container.containerSize.width, editor.frame.width, accuracy: 1)
            XCTAssertLessThanOrEqual(scroll.frame.height - scroll.contentInsets.top - scroll.contentInsets.bottom, 200)
        }

        conversation.draft = draft; try await settle()
        editor.setSelectedRange(NSRange(location: 15, length: 0))
        editor.setMarkedText("候", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        let composition = editor.markedRange(), selection = editor.selectedRange()
        try key(true); try key(false)
        XCTAssertTrue(editor.hasMarkedText(), "Input-method composition retains native key handling")
        XCTAssertEqual(editor.markedRange(), composition)
        XCTAssertEqual(editor.selectedRange(), selection)
        editor.unmarkText()
    }
}
