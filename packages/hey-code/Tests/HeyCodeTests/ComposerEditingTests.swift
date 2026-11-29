import AppKit
import XCTest
@testable import HeyCode

final class ComposerEditingTests: XCTestCase {
    func testListNewlinesMatchReferenceContinuationAndEmptyItems() {
        let cases: [(String, String?)] = [
            ("- item|", "- item\n- |"), ("+ item|", "+ item\n+ |"), ("* item|", "* item\n* |"),
            ("- [x] done|", "- [x] done\n- [ ] |"), ("- [X] done|", "- [X] done\n- [ ] |"),
            ("- [ ] task|", "- [ ] task\n- [ ] |"), ("-  [x] text|", "-  [x] text\n- |"),
            ("001) item|\n002) next", "001) item\n002) |\n003) next"),
            ("1. ab|cd\n2. next", "1. ab\n2. |cd\n3. next"),
            ("- |", "|"), ("-|", nil), ("1.|", nil), ("- | ", nil),
            ("- \u{FEFF}|", "|"), ("- \u{0085}|", "- \u{0085}\n- |"),
            ("1. parent\n   - |\n2. next", "1. parent\n2. |\n3. next"),
            ("- parent\n  - [x] |", "- parent\n- |"),
            ("- [x] parent\n  4) |", "- [x] parent\n- [ ] |"),
            ("- parent\n\n  - |", "- parent\n\n|"),
            ("\t- item|", "\t- item\n\t- |"),
            ("🐕\n9. naïve 🦀|\n10. next", "🐕\n9. naïve 🦀\n10. |\n11. next"),
            ("1|. item", nil), ("1. |\n2. next", "|\n2. next"), ("1. parent\n   2. |  ", nil),
            ("```\n- item|\n```", "```\n- item\n- |\n```"),
            ("9007199254740991. item|\n2. next", "9007199254740991. item\n9007199254740992. |\n2. next"),
        ]
        for (marked, expected) in cases {
            let caret = (marked as NSString).range(of: "|").location
            let text = (marked as NSString).replacingCharacters(in: NSRange(location: caret, length: 1), with: "") as NSString
            guard let edit = ComposerList.newline(text, selection: NSRange(location: caret, length: 0)) else {
                XCTAssertNil(expected, marked); continue
            }
            let result = text.replacingCharacters(in: edit.range, with: edit.replacement) as NSString
            XCTAssertEqual(result.replacingCharacters(in: NSRange(location: edit.cursor, length: 0), with: "|"), expected, marked)
        }
        XCTAssertNil(ComposerList.newline("- item", selection: NSRange(location: 2, length: 4)))
        XCTAssertNil(ComposerList.newline("- item", selection: NSRange(location: NSNotFound, length: 0)))
    }

    @MainActor func testListNewlinesKeepSendShortcutsAndUndo() async throws {
        _ = NSApplication.shared
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": [["id": "p", "title": "Project"]], "threads": [["id": "t", "projectId": "p", "title": "Chat", "provider": "codex", "status": "running"]]])
        let navigation = NavigationModel(store: store), conversation = ConversationModel(store: store)
        var sent: [[String]] = []
        conversation.actions.send = { _, text, mode in sent.append([text, mode]) }
        await navigation.refresh(); await conversation.open("t"); conversation.draft = "- item"
        let window = HeyCodeWindow(navigation: navigation, conversation: conversation)
        window.makeKeyAndOrderFront(nil); defer { window.close() }
        try await Task.sleep(for: .milliseconds(200))
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        let editor = try XCTUnwrap(descendants(try XCTUnwrap(window.contentView)).compactMap { $0 as? NSTextView }.first { $0.accessibilityIdentifier() == "message-composer" })
        XCTAssertTrue(window.makeFirstResponder(editor)); editor.setSelectedRange(NSRange(location: 6, length: 0))
        func key(_ modifiers: NSEvent.ModifierFlags, code: UInt16 = 36) async throws {
            let characters = code == 76 ? "\u{3}" : "\r"
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
            if modifiers.contains(.command) { XCTAssertTrue(window.performKeyEquivalent(with: event)) }
            else { window.sendEvent(event) }
            try await Task.sleep(for: .milliseconds(75))
        }
        func draft(_ text: String, caret: Int? = nil) async throws {
            conversation.draft = text; try await Task.sleep(for: .milliseconds(75))
            XCTAssertTrue(window.makeFirstResponder(editor))
            editor.setSelectedRange(NSRange(location: caret ?? text.utf16.count, length: 0))
        }
        try await key(.shift)
        XCTAssertEqual(conversation.draft, "- item\n- ")
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 9, length: 0))
        XCTAssertTrue(window.firstResponder === editor); XCTAssertTrue(sent.isEmpty)
        editor.undoManager?.undo(); try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(conversation.draft, "- item")
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 6, length: 0))
        editor.undoManager?.redo(); try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(conversation.draft, "- item\n- ")
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 9, length: 0))
        try await key(.shift)
        XCTAssertEqual(conversation.draft, "- item\n", "A newline on an empty top-level item exits the list")

        try await draft("- [x] done")
        try await key(.option, code: 76)
        XCTAssertEqual(conversation.draft, "- [x] done\n- [ ] ")
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 17, length: 0))
        try await draft("01. parent\n    - \n02. sibling", caret: 17)
        try await key(.shift)
        XCTAssertEqual(conversation.draft, "01. parent\n02. \n03. sibling")
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 15, length: 0))
        editor.undoManager?.undo(); try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(conversation.draft, "01. parent\n    - \n02. sibling")
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 17, length: 0))

        try await draft("- item")
        editor.setSelectedRange(NSRange(location: 2, length: 4))
        try await key(.shift)
        XCTAssertEqual(conversation.draft, "- \n", "A selection uses ordinary newline replacement")
        try await draft("- item")
        editor.setMarkedText("候", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        try await key(.shift)
        XCTAssertFalse(conversation.draft.contains("\n- "), "Composition must not trigger list continuation")
        editor.unmarkText(); XCTAssertTrue(sent.isEmpty)
        try await draft("- send this list")
        try await key([])
        XCTAssertEqual(sent, [["- send this list", "steer"]]); XCTAssertTrue(conversation.draft.isEmpty)
        try await draft("- send with alternate delivery")
        try await key(.command)
        XCTAssertEqual(sent.last, ["- send with alternate delivery", "queue"])
        XCTAssertTrue(conversation.draft.isEmpty)
    }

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
        let undoItem = NSMenuItem(title: "Undo", action: Selector("undo:"), keyEquivalent: "z")
        let redoItem = NSMenuItem(title: "Redo", action: Selector("redo:"), keyEquivalent: "z")
        func undo() { XCTAssertTrue(editor.tryToPerform(Selector("undo:"), with: nil)) }
        func redo() { XCTAssertTrue(editor.tryToPerform(Selector("redo:"), with: nil)) }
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
        XCTAssertTrue(editor.validateMenuItem(undoItem)); XCTAssertFalse(editor.validateMenuItem(redoItem))
        editor.insertText("!", replacementRange: NSRange(location: NSNotFound, length: 0)); editor.breakUndoCoalescing()
        undo(); try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(conversation.draft, "  - item", "Typing after a list edit must undo separately")
        undo(); try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(conversation.draft, "- item")
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 6, length: 0))
        XCTAssertFalse(editor.validateMenuItem(undoItem)); XCTAssertTrue(editor.validateMenuItem(redoItem))
        redo(); try await Task.sleep(for: .milliseconds(50))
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
        undo(); try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(conversation.draft, "1. parent\n  7. child\n2. following", "Indentation and sibling renumbering must undo together")
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 19, length: 0))
        redo(); try await Task.sleep(for: .milliseconds(50))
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
        XCTAssertFalse(editor.validateMenuItem(undoItem)); XCTAssertFalse(editor.validateMenuItem(redoItem))
        try await tab()
        XCTAssertTrue(conversation.draft.hasPrefix("- item"), "Composition must not trigger list indentation")
        XCTAssertTrue(window.firstResponder === editor)
        editor.unmarkText()
        let draft = conversation.draft
        await conversation.open("other"); try await Task.sleep(for: .milliseconds(75))
        XCTAssertFalse(editor.undoManager?.canUndo ?? true, "List edits must not undo into another conversation")
        XCTAssertFalse(editor.validateMenuItem(undoItem)); XCTAssertFalse(editor.validateMenuItem(redoItem))
        await conversation.open("t"); try await Task.sleep(for: .milliseconds(75))
        XCTAssertEqual(conversation.draft, draft)
        XCTAssertFalse(editor.undoManager?.canUndo ?? true)
    }
}
