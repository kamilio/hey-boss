import AppKit
import SwiftUI
import XCTest
@testable import HeyCode

final class ComposerTypingTests: XCTestCase {
    @MainActor func testCanonicallyEquivalentEditsKeepExactDraftUndoAndRestoredBytes() async throws {
        let chat = try await Chat.make(); defer { chat.window.close() }
        for (original, replacement) in [("Keep caf\u{e9} 🦀", "Keep cafe\u{301} 🦀"),
                                         ("s\u{0323}\u{0307}", "s\u{0307}\u{0323}")] {
            XCTAssertEqual(original, replacement, "Swift equality hides this source change")
            chat.model.draft = original; try await chat.settle()
            XCTAssertTrue(chat.window.makeFirstResponder(chat.editor))
            chat.editor.setSelectedRange(NSRange(location: 0, length: original.utf16.count))
            chat.editor.insertText(replacement, replacementRange: chat.editor.selectedRange())
            chat.editor.breakUndoCoalescing(); try await chat.settle()
            XCTAssertEqual(Array(chat.model.draft.utf8), Array(replacement.utf8))
            XCTAssertEqual(chat.editor.selectedRange(), NSRange(location: replacement.utf16.count, length: 0))
            try await chat.model.flushDrafts()
            let restored = ConversationModel(store: chat.store)
            await restored.open("t")
            XCTAssertEqual(Array(restored.draft.utf8), Array(replacement.utf8))
            chat.editor.undoManager?.undo(); try await chat.settle()
            XCTAssertEqual(Array(chat.model.draft.utf8), Array(original.utf8))
            chat.editor.undoManager?.redo(); try await chat.settle()
            XCTAssertEqual(Array(chat.model.draft.utf8), Array(replacement.utf8))
            chat.model.draft = original; try await chat.settle()
            XCTAssertEqual(Array(chat.editor.string.utf8), Array(original.utf8), "External draft updates must also preserve exact source")
        }
        try await chat.model.flushDrafts()
    }

    @MainActor func testTypedDelimitersWrapSelectedUnicodeAndUndoAsOneEdit() async throws {
        let chat = try await Chat.make()
        defer { chat.window.close() }
        let content = "λ🦀 café\n第二行", source = "Keep \(content) ready"
        let selected = (source as NSString).range(of: content)
        let pairs: [(String, String, UInt16, NSEvent.ModifierFlags)] = [
            ("(", ")", 25, .shift), ("[", "]", 33, []), ("{", "}", 33, .shift),
            ("'", "'", 39, []), ("\"", "\"", 39, .shift), ("“", "”", 33, .option),
            ("`", "`", 50, []), ("<", ">", 43, .shift), ("«", "»", 42, .option),
            ("*", "*", 28, .shift), ("_", "_", 27, .shift),
        ]
        for (opening, closing, code, modifiers) in pairs {
            chat.model.draft = source; try await chat.settle()
            XCTAssertTrue(chat.window.makeFirstResponder(chat.editor))
            chat.editor.setSelectedRange(selected)
            try chat.key(opening, code: code, modifiers: modifiers); try await chat.settle()
            let expected = "Keep \(opening)\(content)\(closing) ready"
            let interior = NSRange(location: selected.location + opening.utf16.count, length: selected.length)
            XCTAssertEqual(chat.model.draft, expected, opening)
            XCTAssertEqual(chat.editor.selectedRange(), interior, opening)
            XCTAssertTrue(chat.window.firstResponder === chat.editor)
            XCTAssertTrue(chat.editor.tryToPerform(Selector("undo:"), with: nil))
            try await chat.settle()
            XCTAssertEqual(chat.model.draft, source, opening)
            XCTAssertEqual(chat.editor.selectedRange(), selected, opening)
            XCTAssertFalse(chat.editor.undoManager?.canUndo ?? true, "Wrapping must be one edit")
            XCTAssertTrue(chat.editor.tryToPerform(Selector("redo:"), with: nil))
            try await chat.settle()
            XCTAssertEqual(chat.model.draft, expected, opening)
            XCTAssertEqual(chat.editor.selectedRange(), interior, opening)
            XCTAssertFalse(chat.editor.undoManager?.canRedo ?? true)
        }
    }

    @MainActor func testDelimiterWrappingKeepsReplacementPasteAndCompositionNative() async throws {
        let clipboard = try Clipboard(); defer { clipboard.restore() }
        let chat = try await Chat.make()
        defer { chat.window.close() }
        let source = "Keep this draft", selection = NSRange(location: 5, length: 4)
        func reset(_ range: NSRange? = nil) async throws {
            chat.model.draft = source; try await chat.settle()
            XCTAssertTrue(chat.window.makeFirstResponder(chat.editor))
            chat.editor.setSelectedRange(range ?? selection)
        }
        try await reset(); try chat.key("z", code: 6); try await chat.settle()
        XCTAssertEqual(chat.model.draft, "Keep z draft")
        try await reset(); try chat.key(")", code: 29, modifiers: .shift); try await chat.settle()
        XCTAssertEqual(chat.model.draft, "Keep ) draft", "A closing delimiter replaces the selection")
        try await reset(NSRange(location: 5, length: 0)); try chat.key("(", code: 25, modifiers: .shift); try await chat.settle()
        XCTAssertEqual(chat.model.draft, "Keep (this draft", "A caret does not insert an automatic closing delimiter")
        try await reset()
        clipboard.set([[.string: Data("(".utf8)]])
        chat.editor.paste(nil); try await chat.settle()
        XCTAssertEqual(chat.model.draft, "Keep ( draft", "Pasting a delimiter still replaces selected text")
        try await reset()
        chat.editor.setMarkedText("候", selectedRange: NSRange(location: 0, length: 1), replacementRange: selection)
        chat.editor.insertText("(", replacementRange: NSRange(location: NSNotFound, length: 0))
        try await chat.settle()
        XCTAssertEqual(chat.model.draft, "Keep ( draft", "An input-method commit does not wrap its marked selection")
        XCTAssertFalse(chat.editor.hasMarkedText())
        try await reset()
        chat.model.actions.send = nil; try await chat.settle()
        XCTAssertFalse(chat.editor.isEditable)
        try chat.key("(", code: 25, modifiers: .shift); try await chat.settle()
        XCTAssertEqual(chat.model.draft, source)
    }

    @MainActor func testSwitchingChatsPlacesCaretAfterRestoredDraftWithoutStealingSearchFocus() async throws {
        let chat = try await Chat.make(workspace: true)
        defer { chat.window.close() }
        let destination = String(repeating: "λ🦀 café\n", count: 30) + "第二行"
        try await chat.store.write(["drafts": [["threadId": "other", "text": destination]]])
        XCTAssertTrue(chat.window.makeFirstResponder(chat.editor))
        let selection = NSRange(location: 5, length: 4)
        chat.editor.setSelectedRange(selection)
        await chat.model.refreshLatest(); try await chat.settle()
        XCTAssertEqual(chat.editor.selectedRange(), selection, "A same-chat refresh must preserve the user's selection")
        await chat.model.open("other"); try await chat.settle()
        XCTAssertTrue(chat.window.firstResponder === chat.editor)
        XCTAssertEqual(chat.editor.string, destination)
        XCTAssertEqual(chat.editor.selectedRange(), NSRange(location: destination.utf16.count, length: 0))
        func assertEndVisible() throws {
            let scroll = try XCTUnwrap(chat.editor.enclosingScrollView)
            let layout = try XCTUnwrap(chat.editor.layoutManager)
            let glyph = layout.glyphIndexForCharacter(at: try XCTUnwrap(chat.editor.textStorage).length - 1)
            let line = layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil).offsetBy(dx: 0, dy: chat.editor.textContainerOrigin.y)
            XCTAssertGreaterThanOrEqual(line.minY, scroll.documentVisibleRect.minY - 1)
            XCTAssertLessThanOrEqual(line.maxY, scroll.documentVisibleRect.maxY + 1, "The restored caret must be visible inside a long draft")
        }
        try assertEndVisible()
        try chat.key("x", code: 7); try await chat.settle()
        XCTAssertEqual(chat.model.draft, destination + "x", "Typing after switching must append to the restored draft")
        await chat.model.open("t"); try await chat.settle()
        XCTAssertEqual(chat.editor.selectedRange(), NSRange(location: "Keep this draft".utf16.count, length: 0))
        XCTAssertEqual(chat.model.draft, "Keep this draft")

        let field = try XCTUnwrap(Chat.descendants(try XCTUnwrap(chat.window.contentView)).compactMap { $0 as? NSTextField }.first { $0.accessibilityIdentifier() == "sidebar-search" })
        XCTAssertTrue(chat.window.makeFirstResponder(field))
        let search = try XCTUnwrap(chat.window.firstResponder as? NSTextView)
        search.insertText("Chat", replacementRange: NSRange(location: NSNotFound, length: 0))
        await chat.model.open("other"); try await chat.settle()
        XCTAssertTrue(chat.window.firstResponder === search)
        XCTAssertEqual(search.string, "Chat")
        XCTAssertEqual(chat.editor.selectedRange(), NSRange(location: (destination + "x").utf16.count, length: 0))
        XCTAssertEqual(chat.model.draft, destination + "x")
        try assertEndVisible()
        chat.model.draft = "Keep this draft"; try await chat.settle()
        chat.editor.setSelectedRange(NSRange(location: 0, length: 0))
        await chat.model.open("t"); try await chat.settle()
        XCTAssertEqual(chat.editor.selectedRange(), NSRange(location: "Keep this draft".utf16.count, length: 0), "Switching between identical drafts still moves the caret to the end")
        XCTAssertTrue(chat.window.firstResponder === search)
    }

    @MainActor func testComposerInputCannotCrossAnUnrenderedConversationSwitch() async throws {
        let chat = try await Chat.make(workspace: true)
        defer { chat.window.close() }
        try await chat.store.write(["drafts": [["threadId": "other", "text": "Second draft"]]])
        var sent: [[String]] = []
        chat.model.actions.send = { id, text, _ in sent.append([id, text]) }
        XCTAssertTrue(chat.window.makeFirstResponder(chat.editor))
        chat.editor.setSelectedRange(NSRange(location: chat.editor.string.utf16.count, length: 0))
        await chat.model.open("other")
        XCTAssertEqual(chat.model.draft, "Second draft")
        XCTAssertEqual(chat.editor.string, "Keep this draft", "Exercise the gap before AppKit renders the newly opened conversation")
        try chat.key("x", code: 7)
        try chat.key("\r", code: 36)
        try await chat.settle()
        XCTAssertTrue(sent.isEmpty, "Input from the previous native editor must not submit the new conversation's draft")
        XCTAssertEqual(chat.model.draft, "Second draft", "A stale editor must not overwrite the destination draft")
        XCTAssertEqual(chat.editor.string, "Second draft")
        await chat.model.open("t")
        XCTAssertEqual(chat.model.draft, "Keep this draft")
    }

    @MainActor func testTranscriptPasteAppendsPlainTextAndKeepsNativeUndo() async throws {
        let clipboard = try Clipboard(); defer { clipboard.restore() }
        let chat = try await Chat.make(); defer { chat.window.close() }
        let draft = chat.model.draft, selection = NSRange(location: 5, length: 4)
        let replySelection = NSRange(location: 2, length: 8)
        for source: NSView in [chat.body, chat.table] {
            for text in ["\nλ🦀 café\n第二行", " \n\t "] {
                clipboard.set([[.string: Data(text.utf8)]])
                chat.editor.setSelectedRange(selection)
                chat.body.setSelectedRange(replySelection)
                XCTAssertTrue(chat.window.makeFirstResponder(source))
                if source === chat.body {
                    XCTAssertTrue(chat.body.validateMenuItem(NSMenuItem(title: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")))
                }
                XCTAssertTrue(chat.canPaste(source), "The native Paste menu action is available from the transcript")
                XCTAssertTrue(source.tryToPerform(#selector(NSText.paste(_:)), with: nil))
                try await chat.settle()
                XCTAssertEqual(chat.model.draft, draft + text, "Paste appends the exact Unicode, newlines, and whitespace at the draft's end")
                XCTAssertTrue(chat.window.firstResponder === chat.editor)
                XCTAssertEqual(chat.editor.selectedRange(), NSRange(location: (draft + text).utf16.count, length: 0))
                XCTAssertEqual(chat.body.string, "A selectable assistant reply.")
                XCTAssertEqual(chat.body.selectedRange(), replySelection)
                chat.editor.breakUndoCoalescing(); chat.editor.undoManager?.undo(); try await chat.settle()
                XCTAssertEqual(chat.model.draft, draft)
            }
        }
        clipboard.set([[.URL: Data("file:///dev/null".utf8), .string: Data("Copied link".utf8)]])
        XCTAssertTrue(chat.window.makeFirstResponder(chat.table))
        XCTAssertTrue(chat.canPaste(chat.table), "Link text is distinct from an advertised file item")
        XCTAssertTrue(chat.table.tryToPerform(#selector(NSText.paste(_:)), with: nil))
        try await chat.settle()
        XCTAssertEqual(chat.model.draft, draft + "Copied link")
        chat.editor.undoManager?.undo(); try await chat.settle()

        clipboard.set([[.string: Data("λ\n🦀".utf8)]])
        XCTAssertTrue(chat.window.makeFirstResponder(chat.editor))
        chat.editor.setSelectedRange(selection)
        XCTAssertTrue(chat.editor.tryToPerform(#selector(NSText.paste(_:)), with: nil))
        try await chat.settle()
        XCTAssertEqual(chat.model.draft, "Keep λ\n🦀 draft", "Direct composer paste still replaces its selection")

        let provider = DeferredClipboardText()
        NSPasteboard.general.declareTypes([.string], owner: provider)
        XCTAssertTrue(chat.window.makeFirstResponder(chat.table))
        XCTAssertEqual(provider.requests, 0)
        XCTAssertTrue(chat.canPaste(chat.table))
        XCTAssertEqual(provider.requests, 0, "Menu validation must only inspect formats, without asking for promised text")
        let beforeDeferredPaste = chat.model.draft
        XCTAssertTrue(chat.table.tryToPerform(#selector(NSText.paste(_:)), with: nil))
        try await chat.settle()
        XCTAssertEqual(chat.model.draft, beforeDeferredPaste + "Deferred text")
        XCTAssertGreaterThan(provider.requests, 0, "The paste action requests the deferred payload")
    }

    @MainActor func testClipboardLineEndingsNormalizeWithoutChangingOtherTextInsertion() async throws {
        let clipboard = try Clipboard(); defer { clipboard.restore() }
        let chat = try await Chat.make()
        defer { chat.window.close() }
        let draft = "Keep this draft", selected = NSRange(location: 5, length: 4)
        let raw = "λ\r\n🦀\t code\r第二行\nlast", normalized = "λ\n🦀\t code\n第二行\nlast"
        let cases = [(raw, normalized), ("λ\r\n🦀\t code\r\n", "λ\n🦀\t code\n"),
                     ("λ\r🦀\t code\r", "λ\n🦀\t code\n"), ("λ\n🦀\t code\n", "λ\n🦀\t code\n")]
        for (pasted, expectedText) in cases {
            for source: NSView in [chat.editor, chat.body, chat.table] {
                chat.model.draft = draft; try await chat.settle()
                chat.editor.setSelectedRange(selected)
                clipboard.set([[.string: Data(pasted.utf8)]])
                XCTAssertTrue(chat.window.makeFirstResponder(source))
                XCTAssertTrue(source.tryToPerform(#selector(NSText.paste(_:)), with: nil))
                try await chat.settle()
                let direct = source === chat.editor
                let expected = direct ? "Keep \(expectedText) draft" : draft + expectedText
                let insertion = direct ? selected.location : draft.utf16.count
                let caret = NSRange(location: insertion + expectedText.utf16.count, length: 0)
                XCTAssertEqual(chat.model.draft, expected, direct ? "Direct paste" : "Transcript paste")
                XCTAssertEqual(chat.editor.selectedRange(), caret)
                XCTAssertTrue(chat.window.firstResponder === chat.editor)
                XCTAssertTrue(chat.editor.tryToPerform(Selector("undo:"), with: nil))
                try await chat.settle()
                XCTAssertEqual(chat.model.draft, draft)
                XCTAssertEqual(chat.editor.selectedRange(), direct ? selected : NSRange(location: draft.utf16.count, length: 0))
                XCTAssertFalse(chat.editor.undoManager?.canUndo ?? true)
                XCTAssertTrue(chat.editor.tryToPerform(Selector("redo:"), with: nil))
                try await chat.settle()
                XCTAssertEqual(chat.model.draft, expected)
                XCTAssertEqual(chat.editor.selectedRange(), caret)
            }
        }
        chat.model.draft = draft; try await chat.settle()
        chat.editor.insertText(raw, replacementRange: selected)
        try await chat.settle()
        XCTAssertEqual(chat.model.draft, "Keep \(raw) draft", "Programmatic insertion preserves its original line endings")
        try await chat.store.write(["drafts": [["threadId": "other", "text": raw]]])
        await chat.model.open("other"); try await chat.settle()
        XCTAssertEqual(chat.model.draft, raw, "Loading a stored draft must not rewrite its text")
        XCTAssertEqual(chat.editor.string, raw)
    }

    @MainActor func testNormalizedPasteMatchesNativePasteInsideMarkedText() async throws {
        let clipboard = try Clipboard(); defer { clipboard.restore() }
        let chat = try await Chat.make()
        defer { chat.window.close() }
        var native: [(text: String, selection: NSRange, marked: NSRange, composing: Bool)] = []
        for pasted in ["λ\n🦀", "λ\r\n🦀"] {
            chat.editor.unmarkText()
            chat.model.draft = "Keep this draft"; try await chat.settle()
            XCTAssertTrue(chat.window.makeFirstResponder(chat.editor))
            chat.editor.setMarkedText("候補", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: 5, length: 4))
            try await chat.settle()
            XCTAssertTrue(chat.editor.hasMarkedText())
            XCTAssertEqual(chat.editor.selectedRange(), NSRange(location: 6, length: 0))
            clipboard.set([[.string: Data(pasted.utf8)]])
            chat.editor.paste(nil); try await chat.settle()
            for (index, action) in [nil, "undo:", "redo:"].enumerated() {
                if let action {
                    XCTAssertTrue(chat.editor.tryToPerform(Selector(action), with: nil))
                    try await chat.settle()
                }
                let state = (text: chat.editor.string, selection: chat.editor.selectedRange(), marked: chat.editor.markedRange(), composing: chat.editor.hasMarkedText())
                XCTAssertEqual(state.text, index == 1 ? "Keep 候補 draft" : "Keep 候補λ\n🦀 draft")
                XCTAssertFalse(state.composing)
                if pasted.contains("\r\n") {
                    XCTAssertEqual(state.text, native[index].text)
                    XCTAssertEqual(state.selection, native[index].selection)
                    XCTAssertEqual(state.marked, native[index].marked)
                    XCTAssertEqual(state.composing, native[index].composing)
                } else { native.append(state) }
            }
        }
        chat.editor.unmarkText()
    }

    @MainActor func testTranscriptPasteRejectsEmptyAndFileBearingClipboard() async throws {
        let clipboard = try Clipboard(); defer { clipboard.restore() }
        let chat = try await Chat.make(); defer { chat.window.close() }
        let draft = chat.model.draft
        let fileURL = Data("file:///dev/null".utf8), text = Data("clipboard text".utf8)
        let png = try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+a32kAAAAASUVORK5CYII="))
        var contents: [([[NSPasteboard.PasteboardType: Data]], Bool)] = [
            ([], false), ([[.string: Data()]], true),
            ([[NSPasteboard.PasteboardType("org.hey-code.test.binary"): Data([0, 1])]], false),
            ([[.fileURL: fileURL, .string: text]], false),
            ([[.string: text], [.fileURL: fileURL]], false), ([[.png: png, .string: text]], false),
        ]
        contents += NSFilePromiseReceiver.readableDraggedTypes.map { ([[NSPasteboard.PasteboardType($0): Data(), .string: text]], false) }
        for (items, menuEnabled) in contents {
            clipboard.set(items)
            for source: NSView in [chat.body, chat.table] {
                XCTAssertTrue(chat.window.makeFirstResponder(source))
                XCTAssertEqual(chat.canPaste(source), menuEnabled, "An advertised string can enable Paste without reading whether its payload is empty")
                _ = source.tryToPerform(#selector(NSText.paste(_:)), with: nil)
                XCTAssertEqual(chat.model.draft, draft)
                XCTAssertTrue(chat.window.firstResponder === source, "Rejected paste must not redirect focus")
                XCTAssertEqual(chat.body.string, "A selectable assistant reply.")
            }
        }
    }

    @MainActor func testTranscriptTypingAppendsAndKeepsNativeEditingAndUndo() async throws {
        let chat = try await Chat.make()
        defer { chat.window.close() }
        let draft = chat.model.draft
        let oldSelection = NSRange(location: 5, length: 4)
        chat.editor.setSelectedRange(oldSelection)
        XCTAssertTrue(chat.window.makeFirstResponder(chat.body))
        let transcriptSelection = NSRange(location: 2, length: 8)
        chat.body.setSelectedRange(transcriptSelection)
        try chat.key("x", code: 7); try await chat.settle()
        XCTAssertEqual(chat.model.draft, draft + "x", "Typing from a selected reply appends instead of replacing the old composer selection")
        XCTAssertTrue(chat.window.firstResponder === chat.editor)
        XCTAssertEqual(chat.editor.selectedRange(), NSRange(location: (draft + "x").utf16.count, length: 0))
        XCTAssertEqual(chat.body.string, "A selectable assistant reply.")
        XCTAssertEqual(chat.body.selectedRange(), transcriptSelection)
        chat.editor.breakUndoCoalescing(); chat.editor.undoManager?.undo(); try await chat.settle()
        XCTAssertEqual(chat.model.draft, draft, "Forwarded typing is a normal native undoable insertion")

        chat.editor.setSelectedRange(oldSelection)
        XCTAssertTrue(chat.window.makeFirstResponder(chat.table))
        try chat.key("Y", code: 16, modifiers: .shift); try await chat.settle()
        XCTAssertEqual(chat.model.draft, draft + "Y", "The transcript table also forwards printable Shift-modified input")
        XCTAssertTrue(chat.window.firstResponder === chat.editor)
        chat.editor.breakUndoCoalescing(); chat.editor.undoManager?.undo(); try await chat.settle()
        XCTAssertEqual(chat.model.draft, draft)

        XCTAssertTrue(chat.window.makeFirstResponder(chat.body))
        try chat.key(" ", code: 49); try await chat.settle()
        XCTAssertEqual(chat.model.draft, draft + " ", "Space is printable input on the transcript")
        chat.editor.breakUndoCoalescing(); chat.editor.undoManager?.undo(); try await chat.settle()
        XCTAssertEqual(chat.model.draft, draft)

        XCTAssertTrue(chat.window.makeFirstResponder(chat.editor))
        chat.editor.setSelectedRange(oldSelection)
        try chat.key("z", code: 6); try await chat.settle()
        XCTAssertEqual(chat.model.draft, "Keep z draft", "Typing directly in the composer still replaces its selection")
    }

    @MainActor func testNavigationModifiersAndMarkedTextDoNotRedirect() async throws {
        let chat = try await Chat.make()
        defer { chat.window.close() }
        let draft = chat.model.draft
        let keys: [(String, UInt16, NSEvent.ModifierFlags)] = [
            ("\u{f700}", 126, []), ("\u{f701}", 125, []), ("\u{f702}", 123, []), ("\u{f703}", 124, []),
            ("\u{f729}", 115, []), ("\u{f72b}", 119, []), ("\u{f72c}", 116, []), ("\u{f72d}", 121, []),
            ("\r", 36, []), ("\t", 48, []), ("\u{1b}", 53, []), ("\u{7f}", 51, []),
            ("c", 8, .command), ("a", 0, .control), ("å", 0, .option),
        ]
        for source: NSView in [chat.body, chat.table] {
            for (characters, code, modifiers) in keys {
                XCTAssertTrue(chat.window.makeFirstResponder(source))
                try chat.key(characters, code: code, modifiers: modifiers)
                XCTAssertEqual(chat.model.draft, draft, "Navigation and modified shortcuts must not become draft text")
            }
        }
        XCTAssertTrue(chat.window.makeFirstResponder(chat.editor))
        chat.editor.setSelectedRange(NSRange(location: 5, length: 0))
        chat.editor.setMarkedText("候", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertTrue(chat.editor.hasMarkedText())
        let composing = chat.editor.string, marked = chat.editor.markedRange()
        // A focus change would commit the IME candidate. Exercise a stale transcript
        // key directly while the composer's marked-text session is still active.
        chat.table.keyDown(with: try chat.event("x", code: 7))
        XCTAssertEqual(chat.editor.string, composing)
        XCTAssertEqual(chat.editor.markedRange(), marked)
        XCTAssertTrue(chat.editor.hasMarkedText())
        chat.editor.unmarkText()
    }

    @MainActor func testHistoryPagingKeepsComposerTypingPasteAndSendAvailable() async throws {
        let clipboard = try Clipboard(); defer { clipboard.restore() }
        clipboard.set([[.string: Data(" pasted".utf8)]])
        let chat = try await Chat.make()
        defer { chat.window.close() }
        var sent: [String] = []
        chat.model.actions.send = { id, text, _ in XCTAssertEqual(id, "t"); sent.append(text) }
        for older in [true, false] {
            chat.model.draft = ""; try await chat.settle()
            let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
            let held = Task.detached { await chat.store.holdForRaceTest(entered: entered, release: release) }
            defer { release.signal() }
            XCTAssertEqual(entered.wait(timeout: .now() + 2), .success)
            let paging = Task { await chat.model.page(older: older) }
            try await chat.settle()
            XCTAssertTrue(chat.model.loading)
            XCTAssertTrue(chat.editor.isEditable, "Fetching transcript history must not make the current draft read-only")
            XCTAssertTrue(chat.window.makeFirstResponder(chat.editor))
            try chat.key("x", code: 7)
            XCTAssertEqual(chat.model.draft, "x")
            XCTAssertTrue(chat.window.makeFirstResponder(chat.table))
            try chat.key("y", code: 16)
            XCTAssertTrue(chat.window.firstResponder === chat.editor)
            XCTAssertEqual(chat.model.draft, "xy")
            XCTAssertTrue(chat.window.makeFirstResponder(chat.table))
            XCTAssertTrue(chat.canPaste(chat.table))
            _ = chat.table.tryToPerform(#selector(NSText.paste(_:)), with: nil)
            XCTAssertEqual(chat.model.draft, "xy pasted")
            await chat.model.send()
            XCTAssertEqual(sent.last, "xy pasted")
            XCTAssertEqual(chat.model.draft, "")
            try await chat.settle()
            chat.editor.insertText("Keep while paging", replacementRange: NSRange(location: NSNotFound, length: 0))
            release.signal(); await held.value; await paging.value
            try await chat.settle()
            XCTAssertEqual(chat.model.draft, "Keep while paging")
            XCTAssertTrue(chat.editor.isEditable); XCTAssertFalse(chat.model.loading)
        }
        XCTAssertEqual(sent.count, 2)
    }

    @MainActor func testReadOnlyAndLoadingConversationsDoNotAcceptTranscriptTyping() async throws {
        let clipboard = try Clipboard(); defer { clipboard.restore() }
        clipboard.set([[.string: Data("Append".utf8)]])
        let chat = try await Chat.make()
        defer { chat.window.close() }
        let draft = chat.model.draft
        chat.model.actions.send = nil; try await chat.settle()
        XCTAssertFalse(chat.editor.isEditable)
        for source: NSView in [chat.body, chat.table] {
            XCTAssertTrue(chat.window.makeFirstResponder(source))
            try chat.key("x", code: 7)
            XCTAssertFalse(chat.canPaste(source))
            _ = source.tryToPerform(#selector(NSText.paste(_:)), with: nil)
            XCTAssertEqual(chat.model.draft, draft)
            XCTAssertFalse(chat.window.firstResponder === chat.editor)
        }
        chat.model.actions.send = { _, _, _ in XCTFail("Typing must not send") }
        try await chat.settle()
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let held = Task.detached { await chat.store.holdForRaceTest(entered: entered, release: release) }
        defer { release.signal() }
        XCTAssertEqual(entered.wait(timeout: .now() + 2), .success)
        let opening = Task { await chat.model.open("other") }
        try await chat.settle()
        XCTAssertTrue(chat.model.loading)
        XCTAssertTrue(chat.window.makeFirstResponder(chat.table))
        try chat.key("x", code: 7)
        XCTAssertFalse(chat.canPaste(chat.table))
        _ = chat.table.tryToPerform(#selector(NSText.paste(_:)), with: nil)
        XCTAssertEqual(chat.model.draft, draft)
        XCTAssertFalse(chat.window.firstResponder === chat.editor)
        release.signal(); await held.value; await opening.value
    }

    @MainActor func testSearchControlsAndOverlaysKeepTheirOwnTyping() async throws {
        let clipboard = try Clipboard(); defer { clipboard.restore() }
        clipboard.set([[.string: Data("Append".utf8)]])
        let chat = try await Chat.make(workspace: true)
        defer { chat.window.close() }
        let draft = chat.model.draft
        let sidebar = try XCTUnwrap(Chat.descendants(try XCTUnwrap(chat.window.contentView)).compactMap { $0 as? NSTextField }.first { $0.accessibilityIdentifier() == "sidebar-search" })
        XCTAssertTrue(chat.window.makeFirstResponder(sidebar))
        try chat.key("s", code: 1); try await chat.settle()
        XCTAssertEqual(chat.navigation.search, "s")
        XCTAssertEqual(chat.model.draft, draft)
        XCTAssertTrue(try XCTUnwrap(sidebar.currentEditor()).tryToPerform(#selector(NSText.paste(_:)), with: nil))
        try await chat.settle()
        XCTAssertEqual(chat.navigation.search, "sAppend")
        XCTAssertEqual(chat.model.draft, draft)

        let button = NSButton(title: "Another control", target: nil, action: nil)
        button.frame = NSRect(x: 10, y: 10, width: 140, height: 28)
        chat.window.contentView?.addSubview(button)
        XCTAssertTrue(chat.window.makeFirstResponder(button))
        try chat.key("x", code: 7)
        XCTAssertEqual(chat.model.draft, draft)
        XCTAssertFalse(chat.window.firstResponder === chat.editor)
        button.removeFromSuperview()

        XCTAssertTrue(chat.window.performKeyEquivalent(with: try chat.event("k", code: 40, modifiers: .command)))
        try await chat.settle()
        let sheet = try XCTUnwrap(chat.window.commandPalette)
        XCTAssertTrue(chat.window.makeFirstResponder(chat.table))
        chat.table.keyDown(with: try chat.event("x", code: 7))
        XCTAssertFalse(chat.canPaste(chat.table))
        _ = chat.table.tryToPerform(#selector(NSText.paste(_:)), with: nil)
        XCTAssertEqual(chat.model.draft, draft, "A parent-dispatched event must not bypass its modal sheet")
        let search = try XCTUnwrap(sheet.firstResponder as? NSTextView)
        try chat.key("q", code: 12, in: sheet); try await chat.settle()
        XCTAssertEqual(search.string, "q")
        XCTAssertTrue(search.tryToPerform(#selector(NSText.paste(_:)), with: nil)); try await chat.settle()
        XCTAssertEqual(search.string, "qAppend")
        XCTAssertEqual(chat.model.draft, draft)
        try chat.key("\u{1b}", code: 53, in: sheet); try await chat.settle()
        XCTAssertNil(chat.window.commandPalette)

        XCTAssertTrue(chat.window.performKeyEquivalent(with: try chat.event("M", code: 46, modifiers: [.command, .shift])))
        try await chat.settle()
        let panel = try XCTUnwrap(chat.window.childWindows?.compactMap { $0 as? ModelPopover.Panel }.first { $0.isVisible })
        XCTAssertTrue(chat.window.makeFirstResponder(chat.table))
        chat.table.keyDown(with: try chat.event("x", code: 7))
        XCTAssertFalse(chat.canPaste(chat.table))
        _ = chat.table.tryToPerform(#selector(NSText.paste(_:)), with: nil)
        XCTAssertEqual(chat.model.draft, draft, "A visible picker blocks parent transcript forwarding")
        let modelSearch = try XCTUnwrap(panel.firstResponder as? NSTextView)
        try chat.key("m", code: 46, in: panel); try await chat.settle()
        XCTAssertEqual(modelSearch.string, "m")
        XCTAssertTrue(modelSearch.tryToPerform(#selector(NSText.paste(_:)), with: nil)); try await chat.settle()
        XCTAssertEqual(modelSearch.string, "mAppend")
        XCTAssertEqual(chat.model.draft, draft)
        try chat.key("\u{1b}", code: 53, in: panel); try await chat.settle()
    }

    private final class DeferredClipboardText: NSObject, NSPasteboardTypeOwner {
        var requests = 0
        func pasteboard(_ pasteboard: NSPasteboard, provideDataForType type: NSPasteboard.PasteboardType) {
            requests += 1
            pasteboard.setString("Deferred text", forType: type)
        }
    }

    @MainActor private struct Clipboard {
        let saved: [[(NSPasteboard.PasteboardType, Data)]]
        init() throws {
            let board = NSPasteboard.general
            let items = board.pasteboardItems ?? []
            XCTAssertTrue(!items.isEmpty || (board.types ?? []).isEmpty, "Clipboard formats must be readable before the test changes them")
            guard !items.isEmpty || (board.types ?? []).isEmpty else { throw CodeError(message: "Cannot preserve clipboard items") }
            saved = try items.map { item in try item.types.map { type in (type, try XCTUnwrap(item.data(forType: type))) } }
        }
        func set(_ values: [[NSPasteboard.PasteboardType: Data]]) {
            let items = values.map { values in
                let item = NSPasteboardItem()
                for (type, data) in values { XCTAssertTrue(item.setData(data, forType: type)) }
                return item
            }
            NSPasteboard.general.clearContents()
            if !items.isEmpty { XCTAssertTrue(NSPasteboard.general.writeObjects(items)) }
        }
        func restore() {
            let items = saved.map { values in
                let item = NSPasteboardItem()
                for (type, data) in values { XCTAssertTrue(item.setData(data, forType: type)) }
                return item
            }
            NSPasteboard.general.clearContents()
            if !items.isEmpty { XCTAssertTrue(NSPasteboard.general.writeObjects(items)) }
        }
    }

    @MainActor private struct Chat {
        let store: HistoryStore
        let navigation: NavigationModel
        let model: ConversationModel
        let window: NSWindow
        let editor: NSTextView
        let body: NSTextView
        let table: NSTableView

        static func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        static func make(workspace: Bool = false) async throws -> Chat {
            _ = NSApplication.shared
            let store = try await HistoryStore(path: ":memory:")
            try await store.write(["projects": [["id": "p", "title": "Project"]], "threads": [
                ["id": "t", "projectId": "p", "title": "Chat", "provider": "codex", "model": "model"],
                ["id": "other", "projectId": "p", "title": "Other", "provider": "claude"],
            ], "messages": [["threadId": "t", "id": "reply", "kind": "assistant", "text": "A selectable assistant reply."]]])
            let navigation = NavigationModel(store: store), model = ConversationModel(store: store)
            model.actions.send = { _, _, _ in XCTFail("Typing must not send") }
            model.models = [ChatModel(id: "model", provider: "codex", title: "Model", efforts: [])]
            model.actions.configureModel = { _, _, _ in }
            await navigation.refresh(); await model.open("t")
            navigation.selectedThreadID = "t"; model.draft = "Keep this draft"
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1260, height: 880), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            if workspace {
                let host = NSHostingView(rootView: HeyCodeWorkspace(navigation: navigation, conversation: model))
                host.sizingOptions = []; window.contentView = host
            } else {
                let host = NSHostingView(rootView: ConversationView(model: model) { _ in })
                host.sizingOptions = []; window.contentView = host
            }
            window.makeKeyAndOrderFront(nil)
            do {
                try await Task.sleep(for: .milliseconds(180))
                window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded()
                let views = descendants(try XCTUnwrap(window.contentView))
                let editor = try XCTUnwrap(views.compactMap { $0 as? NSTextView }.first { $0.accessibilityIdentifier() == "message-composer" })
                let table = try XCTUnwrap(views.compactMap { $0 as? NSTableView }.first { $0.accessibilityIdentifier() == "conversation-transcript" })
                let body = try XCTUnwrap(descendants(table).compactMap { $0 as? NSTextView }.first { $0.string == "A selectable assistant reply." })
                return Chat(store: store, navigation: navigation, model: model, window: window, editor: editor, body: body, table: table)
            } catch { window.close(); throw error }
        }
        func settle() async throws {
            try await Task.sleep(for: .milliseconds(120))
            window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded()
        }
        func canPaste(_ source: NSResponder) -> Bool {
            let menu = NSMenu()
            let paste = NSMenuItem(title: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
            paste.target = source; menu.addItem(paste); menu.update()
            return paste.isEnabled
        }
        func event(_ characters: String, code: UInt16, modifiers: NSEvent.ModifierFlags = [], in target: NSWindow? = nil, type: NSEvent.EventType = .keyDown) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(with: type, location: .zero, modifierFlags: modifiers, timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: (target ?? window).windowNumber, context: nil, characters: characters, charactersIgnoringModifiers: characters.lowercased(), isARepeat: false, keyCode: code))
        }
        func key(_ characters: String, code: UInt16, modifiers: NSEvent.ModifierFlags = [], in target: NSWindow? = nil) throws {
            let target = target ?? window
            target.sendEvent(try event(characters, code: code, modifiers: modifiers, in: target))
            target.sendEvent(try event(characters, code: code, modifiers: modifiers, in: target, type: .keyUp))
        }
    }
}

