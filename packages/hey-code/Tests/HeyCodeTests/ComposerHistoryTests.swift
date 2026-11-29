import AppKit
import XCTest
@testable import HeyCode

final class ComposerHistoryTests: XCTestCase {
    @MainActor func testRecallSkipsMixedTruncatedDuplicatesAndBlankPromptsInBothDirections() async throws {
        _ = NSApplication.shared
        let store = try await HistoryStore(path: ":memory:")
        let blank = String(repeating: " ", count: 9000), repeated = "Repeated prompt"
        let cases = [[repeated, blank + repeated], [blank + repeated, repeated], [repeated, blank, repeated]]
        var messages: [[String: Any]] = []
        for (index, prompts) in cases.enumerated() {
            for (position, text) in (["Older anchor"] + prompts + ["Newer anchor"]).enumerated() {
                messages.append(["threadId": "t\(index)", "id": "m\(position)", "kind": "user", "text": text])
            }
        }
        try await store.write(["projects": [["id": "p", "title": "Project"]], "threads": cases.indices.map {
            ["id": "t\($0)", "projectId": "p", "title": "Case \($0)", "provider": "codex"]
        }, "messages": messages])
        let navigation = NavigationModel(store: store), conversation = ConversationModel(store: store)
        conversation.actions.send = { _, _, _ in }
        await navigation.refresh(); await conversation.open("t0")
        let window = HeyCodeWindow(navigation: navigation, conversation: conversation)
        window.makeKeyAndOrderFront(nil); defer { window.close() }
        func settle() async throws {
            try await Task.sleep(for: .milliseconds(120))
            window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded()
        }
        try await settle()
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        let editor = try XCTUnwrap(descendants(try XCTUnwrap(window.contentView)).compactMap { $0 as? NSTextView }.first { $0.accessibilityIdentifier() == "message-composer" })
        for index in cases.indices {
            if index > 0 { await conversation.open("t\(index)"); try await settle() }
            XCTAssertTrue(conversation.items.contains { $0.truncated }, "Case \(index) must exercise full-text loading")
            XCTAssertTrue(window.makeFirstResponder(editor))
            for (up, expectedPrompts) in [(true, ["Newer anchor", repeated, "Older anchor"]), (false, [repeated, "Newer anchor", ""])] {
                for expected in expectedPrompts {
                    let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: up ? "\u{f700}" : "\u{f701}", charactersIgnoringModifiers: up ? "\u{f700}" : "\u{f701}", isARepeat: false, keyCode: up ? 126 : 125))
                    window.sendEvent(event); try await settle()
                    XCTAssertEqual(conversation.draft, expected, "Case \(index), \(up ? "Up" : "Down") skips duplicates after full-text cleanup")
                    XCTAssertEqual(editor.selectedRange(), NSRange(location: expected.utf16.count, length: 0))
                }
            }
        }
    }

    @MainActor func testRecallKeepsVisualArrowNavigationAndIsolatesDrafts() async throws {
        _ = NSApplication.shared
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": [["id": "p", "title": "Project"]], "threads": [
            ["id": "t", "projectId": "p", "title": "Chat", "provider": "codex"],
            ["id": "other", "projectId": "p", "title": "Other", "provider": "claude"],
        ], "messages": [
            ["threadId": "t", "id": "old", "kind": "user", "text": "Older prompt"],
            ["threadId": "t", "id": "multi", "kind": "user", "text": "First line\nSecond line"],
            ["threadId": "t", "id": "duplicate", "kind": "user", "text": " First line\nSecond line\n"],
            ["threadId": "t", "id": "latest", "kind": "user", "text": "Latest prompt"],
            ["threadId": "t", "id": "assistant", "kind": "assistant", "text": "This is not an input prompt"],
            ["threadId": "t", "id": "empty", "kind": "user", "text": " \n\t"],
            ["threadId": "other", "id": "user", "kind": "user", "text": "Other conversation prompt"],
        ]])
        let navigation = NavigationModel(store: store), conversation = ConversationModel(store: store)
        var sent: [String] = []
        conversation.actions.send = { _, text, _ in sent.append(text) }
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
        func arrow(_ up: Bool, modifiers: NSEvent.ModifierFlags = []) throws {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: up ? "\u{f700}" : "\u{f701}", charactersIgnoringModifiers: up ? "\u{f700}" : "\u{f701}", isARepeat: false, keyCode: up ? 126 : 125))
            window.sendEvent(event)
        }
        try arrow(true); try await settle()
        XCTAssertEqual(conversation.draft, "Latest prompt")
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 13, length: 0))
        try arrow(true); try await settle()
        XCTAssertEqual(conversation.draft, "First line\nSecond line")
        try arrow(true); try await settle()
        XCTAssertEqual(conversation.draft, "First line\nSecond line", "Up moves within a multiline prompt before recalling another one")
        XCTAssertLessThanOrEqual(editor.selectedRange().location, 10)
        try arrow(true); try await settle()
        XCTAssertEqual(conversation.draft, "Older prompt", "Adjacent duplicate prompts are skipped")
        try arrow(false); try await settle()
        XCTAssertEqual(conversation.draft, "First line\nSecond line")
        try arrow(false); try await settle()
        XCTAssertEqual(conversation.draft, "Latest prompt")
        try arrow(false); try await settle()
        XCTAssertEqual(conversation.draft, "")
        editor.setMarkedText("候", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        try arrow(true)
        XCTAssertEqual(editor.string, "候", "Input-method composition keeps its own arrow handling")
        editor.unmarkText(); conversation.draft = ""; try await settle()
        for modifier in [NSEvent.ModifierFlags.shift, .option, .command, .control] {
            try arrow(true, modifiers: modifier); try await settle()
            XCTAssertEqual(conversation.draft, "")
        }
        conversation.draft = " "; try await settle(); try arrow(true); try await settle()
        XCTAssertEqual(conversation.draft, " ", "Whitespace is an existing draft")
        conversation.draft = ""; try await settle(); try arrow(true); try await settle()
        editor.insertText(" edited", replacementRange: NSRange(location: NSNotFound, length: 0))
        try arrow(true); try arrow(false); try await settle()
        XCTAssertEqual(conversation.draft, "Latest prompt edited", "Editing leaves history mode")
        conversation.draft = ""; try await settle(); try arrow(true); try await settle()
        editor.undoManager?.undo(); try await settle()
        XCTAssertEqual(conversation.draft, "", "Prompt replacement remains a native undoable edit")

        let wrapped = String(repeating: "A prompt that wraps onto several visual lines. ", count: 8).trimmingCharacters(in: .whitespacesAndNewlines)
        try await store.write(["messages": [["threadId": "t", "id": "wrapped", "kind": "user", "text": wrapped]]])
        await conversation.refreshLatest(); try await settle(); try arrow(true); try await settle()
        XCTAssertEqual(conversation.draft, wrapped)
        try arrow(true); try await settle()
        XCTAssertEqual(conversation.draft, wrapped, "Wrapped visual lines behave like explicit newlines")
        editor.setSelectedRange(NSRange(location: 0, length: 5))
        try arrow(true); try await settle()
        XCTAssertEqual(conversation.draft, wrapped, "A nonempty selection must not recall a prompt")
        editor.setSelectedRange(NSRange(location: 0, length: 0)); try arrow(true); try await settle()
        XCTAssertEqual(conversation.draft, "Latest prompt")
        try arrow(false); try await settle()
        let layout = try XCTUnwrap(editor.layoutManager)
        var firstLine = NSRange()
        _ = layout.lineFragmentRect(forGlyphAt: 0, effectiveRange: &firstLine)
        let firstCharacters = layout.characterRange(forGlyphRange: firstLine, actualGlyphRange: nil)
        editor.setSelectedRange(NSRange(location: NSMaxRange(firstCharacters), length: 0), affinity: .upstream, stillSelecting: false)
        try arrow(true); try await settle()
        XCTAssertEqual(conversation.draft, "Latest prompt", "An upstream caret at the first wrap boundary is still on the first visual line")
        try arrow(false); try await settle()
        var lastLine = NSRange()
        _ = layout.lineFragmentRect(forGlyphAt: layout.glyphIndexForCharacter(at: wrapped.utf16.count - 1), effectiveRange: &lastLine)
        let lastCharacters = layout.characterRange(forGlyphRange: lastLine, actualGlyphRange: nil)
        editor.setSelectedRange(NSRange(location: lastCharacters.location, length: 0), affinity: .upstream, stillSelecting: false)
        try arrow(false); try await settle()
        XCTAssertEqual(conversation.draft, wrapped, "An upstream caret before the final visual line must move normally")
        try arrow(false); try await settle()
        XCTAssertEqual(conversation.draft, "")

        let long = String(repeating: "Long prompt 🦀 ", count: 800).trimmingCharacters(in: .whitespacesAndNewlines)
        try await store.write(["messages": [["threadId": "t", "id": "long", "kind": "user", "text": long]]])
        await conversation.refreshLatest(); conversation.draft = ""; try await settle()
        XCTAssertTrue(conversation.items.last?.truncated == true)
        try arrow(true)
        editor.insertText("Typing wins", replacementRange: NSRange(location: NSNotFound, length: 0))
        try await settle()
        XCTAssertEqual(conversation.draft, "Typing wins", "A delayed full-prompt read must not overwrite typing")
        conversation.draft = ""; try await settle(); try arrow(true); try await settle()
        XCTAssertEqual(conversation.draft, long, "Recall must load the full prompt, not its transcript excerpt")
        XCTAssertEqual(editor.selectedRange(), NSRange(location: long.utf16.count, length: 0))
        try await store.write(["messages": [
            ["threadId": "t", "id": "long-duplicate", "kind": "user", "text": long],
            ["threadId": "t", "id": "long-empty", "kind": "user", "text": String(repeating: " ", count: 9000)],
        ]])
        await conversation.refreshLatest(); conversation.draft = ""; try await settle(); try arrow(true); try await settle()
        XCTAssertEqual(conversation.draft, long, "Full-text cleanup skips blank prompts beyond the excerpt limit")
        editor.setSelectedRange(NSRange(location: 0, length: 0)); try arrow(true); try await settle()
        XCTAssertEqual(conversation.draft, wrapped, "Full-length adjacent duplicates are skipped too")
        conversation.draft = ""; try await settle(); try arrow(true); try await settle()

        await conversation.open("other"); try await settle(); try arrow(false); try await settle()
        XCTAssertEqual(conversation.draft, "")
        try arrow(true); try await settle()
        XCTAssertEqual(conversation.draft, "Other conversation prompt")
        await conversation.open("t"); try await settle()
        XCTAssertEqual(conversation.draft, long, "Each conversation preserves its own draft")
        editor.setSelectedRange(NSRange(location: 0, length: 0)); try arrow(true); try await settle()
        XCTAssertEqual(conversation.draft, long, "A restored draft does not inherit recall mode")
        try await store.write(["messages": [["threadId": "t", "id": "oversized", "kind": "user", "text": String(repeating: "x", count: 1_048_577)]]])
        await conversation.open("t"); conversation.draft = ""; try await settle()
        XCTAssertEqual(conversation.items.last?.id, "oversized", "Recall only visits loaded prompts, so the limit check must start on the latest page")
        try arrow(true); try await settle()
        XCTAssertEqual(conversation.draft, "", "A prompt beyond the full-text limit must not be inserted partially")
        XCTAssertEqual(conversation.error, "This message is too long to recall in the composer")
        XCTAssertTrue(sent.isEmpty)
        XCTAssertTrue(window.firstResponder === editor)
    }

    @MainActor func testRecallUsesBoundedHistoryAfterExtendedConversation() async throws {
        _ = NSApplication.shared
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": [["id": "p", "title": "Project"]], "threads": [["id": "t", "projectId": "p", "title": "Long chat", "provider": "codex"]]])
        let prompt = String(repeating: "Keep the long conversation responsive. ", count: 200)
        for batch in 0..<2 {
            try await store.write(["messages": (0..<1000).map { i in
                let n = batch * 1000 + i
                return ["threadId": "t", "id": "m\(n)", "kind": n % 2 == 0 ? "user" : "assistant", "text": n % 2 == 0 ? "Prompt \(n): " + prompt : "Completed."]
            }])
        }
        let navigation = NavigationModel(store: store), conversation = ConversationModel(store: store)
        conversation.actions.send = { _, _, _ in }
        await navigation.refresh(); await conversation.open("t"); await conversation.page(older: true)
        let window = HeyCodeWindow(navigation: navigation, conversation: conversation)
        window.makeKeyAndOrderFront(nil); defer { window.close() }
        try await Task.sleep(for: .milliseconds(200))
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        let editor = try XCTUnwrap(descendants(try XCTUnwrap(window.contentView)).compactMap { $0 as? NSTextView }.first { $0.accessibilityIdentifier() == "message-composer" })
        XCTAssertTrue(window.makeFirstResponder(editor))
        var dispatch: [Double] = [], paint: [Double] = []
        func milliseconds(_ duration: Duration) -> Double { Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15 }
        for sample in 0..<25 {
            for up in [true, false] {
                let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: up ? "\u{f700}" : "\u{f701}", charactersIgnoringModifiers: up ? "\u{f700}" : "\u{f701}", isARepeat: false, keyCode: up ? 126 : 125))
                let start = ContinuousClock.now
                window.sendEvent(event)
                let handled = ContinuousClock.now
                try await Task.sleep(for: .milliseconds(1))
                window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded()
                if sample >= 5 { dispatch.append(milliseconds(start.duration(to: handled))); paint.append(milliseconds(start.duration(to: .now))) }
                XCTAssertEqual(conversation.draft, up ? "Prompt 1998: " + prompt.trimmingCharacters(in: .whitespacesAndNewlines) : "")
            }
        }
        XCTAssertEqual(conversation.items.count, 160)
        XCTAssertTrue(window.firstResponder === editor)
        print("NATIVE_PROMPT_RECALL_PERFORMANCE " + String(decoding: try JSONSerialization.data(withJSONObject: ["storedMessages": 2000, "retainedMessages": conversation.items.count, "samples": dispatch.count, "keyP95Ms": dispatch.sorted()[dispatch.count * 95 / 100], "keyToLayoutP95Ms": paint.sorted()[paint.count * 95 / 100], "measurement": "Native arrows recall and clear a long prompt; includes a 1 ms render yield and excludes GPU presentation"], options: [.sortedKeys]), as: UTF8.self))
    }
}
