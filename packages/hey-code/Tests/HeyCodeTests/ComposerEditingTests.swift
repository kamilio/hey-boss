import AppKit
import XCTest
@testable import HeyCode

final class ComposerEditingTests: XCTestCase {
    func testPlainListEditsMatchReferencePrefixesAndCaretPositions() {
        let cases: [(String, Bool, String?)] = [
            ("- item|", false, "  - item|"),
            ("- item|", true, nil),
            ("  - item|", true, "- item|"),
            ("\t- item|", true, "- item|"),
            (" - item|", true, "- item|"),
            ("- first\n- next|", false, "- first\n  - next|"),
            ("1. parent\n7. child|", false, "1. parent\n   1. child|"),
            ("1. parent\n  7. child|\n2. following", true, "1. parent\n2. child|\n3. following"),
            ("009) parent\n   007) child|\n011) next\n0) last", true, "009) parent\n010) child|\n011) next\n12) last"),
            ("- [x] task\n- next|", false, "- [x] task\n  - next|"),
            ("-  [x] task\n- next|", false, "-  [x] task\n   - next|"),
            ("-\t[x] task\n- next|", false, "-\t[x] task\n    - next|"),
            ("- first\n\t- nested\n- next|", false, "- first\n\t- nested\n\t- next|"),
            ("text\n    - item|", true, "text\n  - item|"),
            ("- first\n\n2. item|", false, "- first\n\n  2. item|"),
            ("1. parent\n   09. nested\n2. next|", false, "1. parent\n   09. nested\n   10. next|"),
            ("- parent\n    7. child|\n2. next", true, "- parent\n7. child|\n2. next"),
            ("1) parent\n   7. child|\n2. next", true, "1) parent\n7. child|\n2. next"),
            ("1. parent\n  7. child|\n  note\n2. next\n* stop\n3. unchanged", true, "1. parent\n2. child|\n  note\n3. next\n* stop\n3. unchanged"),
            ("1. parent\n  7. child|\n\n2. unchanged", true, "1. parent\n2. child|\n\n2. unchanged"),
            ("🐕\n1. parent\n  7. naïve 🦀|\n02. next", true, "🐕\n1. parent\n2. naïve 🦀|\n03. next"),
            ("1. parent\n | 7. child", true, "1. parent\n|2. child"),
            ("1. parent\n  7|. child", true, "1. parent\n2|. child"),
            ("```\n- item|\n```", false, "```\n  - item|\n```"),
            ("-|", false, "  -|"), ("1.|", false, "  1.|"),
            ("-nospace|", false, nil), ("   |", false, nil),
            ("9007199254740992. parent\n  7. child|\n2. next", true, "9007199254740992. parent\n9007199254740992. child|\n2. next"),
            ("9007199254740991. parent\n  7. child|\n2. next", true, "9007199254740991. parent\n9007199254740992. child|\n2. next"),
            ("-\u{FEFF}|", false, "  -\u{FEFF}|"), ("-\u{0085}|", false, nil),
            ("1. parent\n  2. child|\n \u{FEFF}\n2. next", true, "1. parent\n2. child|\n \u{FEFF}\n2. next"),
            ("1. parent\n  2. child|\n \u{0085}\n2. next", true, "1. parent\n2. child|\n \u{0085}\n3. next"),
        ]
        for (marked, outdent, expected) in cases {
            let caret = (marked as NSString).range(of: "|").location
            let text = (marked as NSString).replacingCharacters(in: NSRange(location: caret, length: 1), with: "") as NSString
            guard let edit = ComposerList.edit(text, selection: NSRange(location: caret, length: 0), outdent: outdent) else {
                XCTAssertNil(expected, marked); continue
            }
            let result = text.replacingCharacters(in: edit.range, with: edit.replacement) as NSString
            XCTAssertEqual(result.replacingCharacters(in: NSRange(location: edit.cursor, length: 0), with: "|"), expected, marked)
        }
        XCTAssertNil(ComposerList.edit("- item", selection: NSRange(location: 2, length: 4), outdent: false))
        XCTAssertNil(ComposerList.edit("- item", selection: NSRange(location: NSNotFound, length: 0), outdent: false))
    }

    @MainActor func testTabIndentsCurrentListItemAndKeepsNativeUndo() async throws {
        _ = NSApplication.shared
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": [["id": "p", "title": "Project"]], "threads": [
            ["id": "t", "projectId": "p", "title": "Chat", "provider": "codex"],
            ["id": "other", "projectId": "p", "title": "Other", "provider": "codex"],
        ]])
        let navigation = NavigationModel(store: store), conversation = ConversationModel(store: store)
        conversation.models = [ChatModel(id: "model", provider: "codex", title: "Model", efforts: [])]
        conversation.actions.send = { _, _, _ in }; conversation.actions.configureModel = { _, _, _ in }
        await navigation.refresh(); await conversation.open("t")
        conversation.draft = "- item"
        let window = HeyCodeWindow(navigation: navigation, conversation: conversation)
        window.makeKeyAndOrderFront(nil); defer { window.close() }
        try await Task.sleep(for: .milliseconds(200))
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        let editor = try XCTUnwrap(descendants(try XCTUnwrap(window.contentView)).compactMap { $0 as? NSTextView }.first { $0.accessibilityIdentifier() == "message-composer" })
        XCTAssertTrue(window.makeFirstResponder(editor))
        editor.setSelectedRange(NSRange(location: 6, length: 0))
        func tab(_ modifiers: NSEvent.ModifierFlags = [], repeating: Bool = false) async throws {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "\t", charactersIgnoringModifiers: "\t", isARepeat: repeating, keyCode: 48))
            window.sendEvent(event); try await Task.sleep(for: .milliseconds(75))
        }
        try await tab()
        XCTAssertEqual(conversation.draft, "  - item")
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 8, length: 0))
        XCTAssertTrue(window.firstResponder === editor)
        XCTAssertTrue(editor.undoManager?.canUndo ?? false)
        editor.insertText("!", replacementRange: NSRange(location: NSNotFound, length: 0)); editor.breakUndoCoalescing()
        editor.undoManager?.undo(); try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(conversation.draft, "  - item", "Typing after a list edit must undo separately")
        editor.undoManager?.undo(); try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(conversation.draft, "- item")
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 6, length: 0))
        editor.undoManager?.redo(); try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(conversation.draft, "  - item")
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 8, length: 0))
        editor.setSelectedRange(NSRange(location: 8, length: 0))
        try await tab(.shift)
        XCTAssertEqual(conversation.draft, "- item")
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 6, length: 0))
        XCTAssertTrue(window.firstResponder === editor)
        try await tab([], repeating: true)
        XCTAssertEqual(conversation.draft, "  - item", "Repeated Tab still edits lists")

        conversation.draft = "1. parent\n  7. child\n2. following"
        try await Task.sleep(for: .milliseconds(75))
        editor.setSelectedRange(NSRange(location: 19, length: 0))
        try await tab(.shift)
        XCTAssertEqual(conversation.draft, "1. parent\n2. child\n3. following")
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 17, length: 0))
        editor.undoManager?.undo(); try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(conversation.draft, "1. parent\n  7. child\n2. following", "Indentation and sibling renumbering must undo together")
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 19, length: 0))
        editor.undoManager?.redo(); try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(conversation.draft, "1. parent\n2. child\n3. following")
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 17, length: 0))

        conversation.draft = "- item"; try await Task.sleep(for: .milliseconds(75))
        editor.setSelectedRange(NSRange(location: 2, length: 4))
        try await tab()
        XCTAssertEqual(conversation.draft, "- item")
        XCTAssertFalse(window.firstResponder === editor, "A selection keeps normal Tab navigation")
        XCTAssertTrue(window.makeFirstResponder(editor)); editor.setSelectedRange(NSRange(location: 6, length: 0))
        try await tab(.shift)
        XCTAssertEqual(conversation.draft, "- item")
        XCTAssertFalse(window.firstResponder === editor, "Outdenting a top-level item keeps normal backward navigation")
        XCTAssertTrue(window.makeFirstResponder(editor))
        try await tab(.option)
        XCTAssertEqual(conversation.draft, "- item\t")
        XCTAssertTrue(window.firstResponder === editor)
        editor.setMarkedText("候", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        try await tab()
        XCTAssertTrue(conversation.draft.hasPrefix("- item"), "Composition must not trigger list indentation")
        XCTAssertTrue(window.firstResponder === editor)
        editor.unmarkText()
        let draft = conversation.draft
        await conversation.open("other"); try await Task.sleep(for: .milliseconds(75))
        XCTAssertFalse(editor.undoManager?.canUndo ?? true, "List edits must not undo into another conversation")
        await conversation.open("t"); try await Task.sleep(for: .milliseconds(75))
        XCTAssertEqual(conversation.draft, draft)
        XCTAssertFalse(editor.undoManager?.canUndo ?? true)
    }
}
