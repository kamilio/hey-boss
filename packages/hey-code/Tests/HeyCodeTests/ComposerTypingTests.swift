import AppKit
import SwiftUI
import XCTest
@testable import HeyCode

final class ComposerTypingTests: XCTestCase {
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

    @MainActor func testReadOnlyAndLoadingConversationsDoNotAcceptTranscriptTyping() async throws {
        let chat = try await Chat.make()
        defer { chat.window.close() }
        let draft = chat.model.draft
        chat.model.actions.send = nil; try await chat.settle()
        XCTAssertFalse(chat.editor.isEditable)
        for source: NSView in [chat.body, chat.table] {
            XCTAssertTrue(chat.window.makeFirstResponder(source))
            try chat.key("x", code: 7)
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
        XCTAssertEqual(chat.model.draft, draft)
        XCTAssertFalse(chat.window.firstResponder === chat.editor)
        release.signal(); await held.value; await opening.value
    }

    @MainActor func testSearchControlsAndOverlaysKeepTheirOwnTyping() async throws {
        let chat = try await Chat.make(workspace: true)
        defer { chat.window.close() }
        let draft = chat.model.draft
        let sidebar = try XCTUnwrap(Chat.descendants(try XCTUnwrap(chat.window.contentView)).compactMap { $0 as? NSTextField }.first { $0.accessibilityIdentifier() == "sidebar-search" })
        XCTAssertTrue(chat.window.makeFirstResponder(sidebar))
        try chat.key("s", code: 1); try await chat.settle()
        XCTAssertEqual(chat.navigation.search, "s")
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
        let sheet = try XCTUnwrap(chat.window.attachedSheet)
        XCTAssertTrue(chat.window.makeFirstResponder(chat.table))
        chat.table.keyDown(with: try chat.event("x", code: 7))
        XCTAssertEqual(chat.model.draft, draft, "A parent-dispatched event must not bypass its modal sheet")
        let search = try XCTUnwrap(sheet.firstResponder as? NSTextView)
        try chat.key("q", code: 12, in: sheet); try await chat.settle()
        XCTAssertEqual(search.string, "q")
        XCTAssertEqual(chat.model.draft, draft)
        try chat.key("\u{1b}", code: 53, in: sheet); try await chat.settle()
        XCTAssertNil(chat.window.attachedSheet)

        XCTAssertTrue(chat.window.performKeyEquivalent(with: try chat.event("M", code: 46, modifiers: [.command, .shift])))
        try await chat.settle()
        let panel = try XCTUnwrap(chat.window.childWindows?.compactMap { $0 as? ModelPopover.Panel }.first { $0.isVisible })
        XCTAssertTrue(chat.window.makeFirstResponder(chat.table))
        chat.table.keyDown(with: try chat.event("x", code: 7))
        XCTAssertEqual(chat.model.draft, draft, "A visible picker blocks parent transcript forwarding")
        let modelSearch = try XCTUnwrap(panel.firstResponder as? NSTextView)
        try chat.key("m", code: 46, in: panel); try await chat.settle()
        XCTAssertEqual(modelSearch.string, "m")
        XCTAssertEqual(chat.model.draft, draft)
        try chat.key("\u{1b}", code: 53, in: panel); try await chat.settle()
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
                let host = NSHostingView(rootView: ConversationView(model: model, openSubagent: { _ in }))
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

