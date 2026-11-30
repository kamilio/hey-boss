import AppKit
import XCTest
@testable import HeyCode

final class ComposerListNodeSelectionTests: XCTestCase {
    private let list = "- **bold** `call`\n  - child\n- last"

    @MainActor func testCodeJoinsUseVisibleTextAndPreserveRemainingListStructure() async throws {
        let (window, model, editor, _) = try await chat(); defer { window.close() }
        for (before, after) in [
            ("```swift\ncode|\n```\n## **bold** `call`", "```swift\ncode|bold call\n```"),
            ("```swift\ncode|\n```\n🦀 **b**", "```swift\ncode|🦀 b\n```"),
            ("```swift\ncode|\n```\n- first\n  - child\n- second", "```swift\ncode|first\n```\n- \n  - child\n- second"),
            ("```swift\ncode|\n```\n- **bold** `call`\n- second", "```swift\ncode|\n```\n**bold** `call`\n- second"),
            ("~~~js\n|~~~\n## **bold**", "## **|bold**"),
        ] {
            try await open(before, model: model, editor: editor, window: window)
            try await key(117, window: window)
            assertSource(after, model: model, editor: editor)
            editor.undoManager?.undo(); try await settle(window)
            assertSource(before, model: model, editor: editor)
        }
    }

    @MainActor func testDeletingSelectedListPreservesAdjacentBlocksAndVisibleCaret() async throws {
        let (window, model, editor, markdown) = try await chat(); defer { window.close() }
        let before = "```swift\ncode|\n```\n"
        for keyCode in [UInt16(51), 117] {
            for (suffix, expected) in [
                ("", "```swift\ncode|\n```"),
                ("\n\nafter", "```swift\ncode\n```\n|after"),
                ("\n```rust\nnext\n```", "```swift\ncode\n```\n```rust\n|next\n```"),
                ("\n- [ ] next", "```swift\ncode\n```\n- [ ] |next"),
                ("\n## next", "```swift\ncode\n```\n## |next"),
                ("\n", "```swift\ncode\n```\n|"),
            ] {
                try await open(before + list + suffix, model: model, editor: editor, window: window)
                let group = try XCTUnwrap(markdown.lists.groups.first?.range)
                try await key(117, window: window)
                XCTAssertEqual(editor.selectedRange(), group, "First Delete selects the rich list and its descendants")
                try await key(keyCode, window: window)
                assertSource(expected, model: model, editor: editor)
            }
        }
    }

    @MainActor func testSelectedListDeletionUndoRestoresNodeSelectionAndCaretChangesReleaseIt() async throws {
        let (window, model, editor, markdown) = try await chat(); defer { window.close() }
        let before = "```swift\n🦀 code|\n```\n" + list + "\n\nafter"
        try await open(before, model: model, editor: editor, window: window)
        let original = before.replacingOccurrences(of: "|", with: ""), group = try XCTUnwrap(markdown.lists.groups.first?.range)
        try await key(117, window: window)
        try await key(51, window: window)
        assertSource("```swift\n🦀 code\n```\n|after", model: model, editor: editor)
        editor.undoManager?.undo(); try await settle(window)
        XCTAssertEqual(model.draft, original); XCTAssertEqual(editor.selectedRange(), group)
        editor.undoManager?.redo(); try await settle(window)
        assertSource("```swift\n🦀 code\n```\n|after", model: model, editor: editor)
        editor.undoManager?.undo(); try await settle(window)
        XCTAssertEqual(model.draft, original); XCTAssertEqual(editor.selectedRange(), group)
        try await key(117, window: window)
        assertSource("```swift\n🦀 code\n```\n|after", model: model, editor: editor)

        try await open(before, model: model, editor: editor, window: window)
        try await key(117, window: window)
        let body = try XCTUnwrap(markdown.codeBlocks.first?.body)
        editor.setSelectedRange(NSRange(location: body.location + 3, length: 0))
        try await key(117, window: window)
        assertSource("```swift\n🦀 |ode\n```\n" + list + "\n\nafter", model: model, editor: editor)
    }

    @MainActor func testReplacingSelectedListCreatesOneOrdinaryParagraph() async throws {
        let (window, model, editor, _) = try await chat(); defer { window.close() }
        for (suffix, expected) in [
            ("", "```swift\ncode\n```\nreplacement|"),
            ("\n\nafter", "```swift\ncode\n```\nreplacement|\nafter"),
            ("\n```rust\nnext\n```", "```swift\ncode\n```\nreplacement|\n```rust\nnext\n```"),
        ] {
            let before = "```swift\ncode|\n```\n" + list + suffix
            try await open(before, model: model, editor: editor, window: window)
            let original = before.replacingOccurrences(of: "|", with: "")
            try await key(117, window: window)
            let selected = editor.selectedRange()
            editor.insertText("replacement", replacementRange: selected); try await settle(window)
            assertSource(expected, model: model, editor: editor)
            editor.undoManager?.undo(); try await settle(window)
            XCTAssertEqual(model.draft, original); XCTAssertEqual(editor.selectedRange(), selected)
            editor.undoManager?.redo(); try await settle(window)
            assertSource(expected, model: model, editor: editor)
        }
    }

    @MainActor private func open(_ marked: String, model: ConversationModel, editor: NSTextView, window: NSWindow) async throws {
        let caret = (marked as NSString).range(of: "|").location
        XCTAssertNotEqual(caret, NSNotFound)
        model.draft = marked.replacingOccurrences(of: "|", with: "")
        try await settle(window)
        editor.undoManager?.removeAllActions()
        editor.setSelectedRange(NSRange(location: caret, length: 0)); editor.scrollRangeToVisible(editor.selectedRange())
        XCTAssertTrue(window.makeFirstResponder(editor))
    }

    @MainActor private func assertSource(_ marked: String, model: ConversationModel, editor: NSTextView,
                                       file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(model.draft, marked.replacingOccurrences(of: "|", with: ""), file: file, line: line)
        XCTAssertEqual(editor.selectedRange(), NSRange(location: (marked as NSString).range(of: "|").location, length: 0), file: file, line: line)
    }

    @MainActor private func key(_ code: UInt16, window: NSWindow) async throws {
        let text = code == 51 ? "\u{7f}" : "\u{f728}"
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                 windowNumber: window.windowNumber, context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
        window.sendEvent(event)
        try await settle(window)
    }

    @MainActor private func chat() async throws -> (NSWindow, ConversationModel, NSTextView, ComposerMarkdown) {
        _ = NSApplication.shared
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": [["id": "p", "title": "Project"]], "threads": [["id": "t", "projectId": "p", "title": "List editing", "provider": "codex"]]])
        let model = ConversationModel(store: store); await model.open("t"); model.actions.send = { _, _, _ in }
        let navigation = NavigationModel(store: store); await navigation.refresh(); navigation.selectedThreadID = "t"
        let window = HeyCodeWindow(navigation: navigation, conversation: model)
        window.makeKeyAndOrderFront(nil); try await settle(window)
        let editor = try XCTUnwrap(descendants(try XCTUnwrap(window.contentView)).compactMap { $0 as? NSTextView }.first { $0.accessibilityIdentifier() == "message-composer" })
        let markdown = try XCTUnwrap(editor.textStorage?.delegate as? ComposerMarkdown)
        return (window, model, editor, markdown)
    }

    @MainActor private func settle(_ window: NSWindow) async throws {
        try await Task.sleep(for: .milliseconds(50)); window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded()
    }
    @MainActor private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
}
