import AppKit
import SwiftUI
import XCTest
@testable import HeyCode

final class PickerSearchTests: XCTestCase {
    @MainActor func testCrossProviderResultsUseProviderAndModelForChecksAndKeyboardSelection() async throws {
        _ = NSApplication.shared
        let codex = ChatModel(id: "shared", provider: "codex", title: "Shared model", efforts: [])
        let claude = ChatModel(id: "shared", provider: "claude", title: "Shared model", efforts: [])
        var chosen: [ChatModel] = []
        func picker(_ models: [ChatModel]) -> ModelPicker {
            ModelPicker(models: models, selected: "shared", selectedProvider: "claude") { chosen.append($0) }
        }
        let host = NSHostingView(rootView: picker([codex, claude]))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 360, height: 346), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host; window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        func settle() async throws { try await Task.sleep(for: .milliseconds(100)); host.layoutSubtreeIfNeeded() }
        try await settle()
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        let table = try XCTUnwrap(descendants(host).compactMap { $0 as? NSTableView }.first)
        XCTAssertEqual(table.selectedRow, 1)
        XCTAssertFalse(try XCTUnwrap(table.view(atColumn: 0, row: 0, makeIfNecessary: true)).isAccessibilitySelected())
        XCTAssertTrue(try XCTUnwrap(table.view(atColumn: 0, row: 1, makeIfNecessary: true)).isAccessibilitySelected())
        editor.insertText("shared", replacementRange: NSRange(location: 0, length: 0)); try await settle()
        XCTAssertEqual(table.selectedRow, 0)
        editor.doCommand(by: #selector(NSResponder.moveDown(_:)))
        editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        XCTAssertEqual(chosen, [claude], "Duplicate model IDs must activate the highlighted provider")
        editor.setSelectedRange(NSRange(location: 2, length: 1))
        let inserted = ChatModel(id: "new", provider: "codex", title: "Shared alternate", efforts: [])
        host.rootView = picker([inserted, codex, claude]); try await settle()
        XCTAssertEqual(table.selectedRow, 1, "Async arrivals preserve T3's numeric highlighted position")
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 2, length: 1)); XCTAssertTrue(window.firstResponder === editor)
        editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        XCTAssertEqual(chosen, [claude, codex])
        editor.insertText("", replacementRange: NSRange(location: 0, length: editor.string.utf16.count)); try await settle()
        XCTAssertEqual(table.selectedRow, 2, "Clearing search restores the committed provider/model pair")
        editor.insertText("claude", replacementRange: NSRange(location: 0, length: 0))
        editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        XCTAssertEqual(chosen.last, claude, "Immediate Return uses the new cross-provider query")
    }

    @MainActor func testPendingSearchHighlightsAsyncArrivalOnlyWhileSearchRemainsFocused() async throws {
        _ = NSApplication.shared
        let codex = ChatModel(id: "a", provider: "codex", title: "Alpha", efforts: [])
        let claude = ChatModel(id: "b", provider: "claude", title: "Beta", efforts: [])
        var chosen: [ChatModel] = []
        func picker(_ models: [ChatModel]) -> ModelPicker { ModelPicker(models: models, selected: nil) { chosen.append($0) } }
        let host = NSHostingView(rootView: picker([]))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 360, height: 346), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host; window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        func settle() async throws { try await Task.sleep(for: .milliseconds(100)); host.layoutSubtreeIfNeeded() }
        try await settle()
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        let table = try XCTUnwrap(descendants(host).compactMap { $0 as? NSTableView }.first)
        host.rootView = picker([codex]); try await settle()
        XCTAssertEqual(table.selectedRow, -1, "Opening without a committed model does not choose the first row")
        editor.doCommand(by: #selector(NSResponder.insertNewline(_:))); XCTAssertTrue(chosen.isEmpty)
        editor.insertText("claude", replacementRange: NSRange(location: 0, length: 0)); try await settle()
        XCTAssertEqual(table.numberOfRows, 0)
        editor.setSelectedRange(NSRange(location: 2, length: 1))
        host.rootView = picker([codex, claude]); try await settle()
        XCTAssertEqual(table.selectedRow, 0, "Pending input-change highlights the first async match")
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 2, length: 1)); XCTAssertTrue(window.firstResponder === editor)
        editor.doCommand(by: #selector(NSResponder.insertNewline(_:))); XCTAssertEqual(chosen, [claude])
        editor.insertText("missing", replacementRange: NSRange(location: 0, length: editor.string.utf16.count)); try await settle()
        XCTAssertEqual(table.numberOfRows, 0)
        XCTAssertTrue(window.makeFirstResponder(nil)); try await settle()
        host.rootView = picker([codex, claude, ChatModel(id: "c", provider: "claude", title: "Missing model", efforts: [])]); try await settle()
        XCTAssertEqual(table.numberOfRows, 1); XCTAssertEqual(table.selectedRow, -1)
        XCTAssertTrue(chosen == [claude], "Unfocused async results must not restore an old pending highlight")
    }

    @MainActor func testModelCatalogUpdatesReconcileHighlightWithoutResettingSearch() async throws {
        _ = NSApplication.shared
        func model(_ id: String, _ title: String? = nil) -> ChatModel { ChatModel(id: id, provider: "codex", title: title ?? "Catalog \(id)", efforts: []) }
        let a = model("a"), b = model("b"), c = model("c"), d = model("d")
        var selected: [String] = []
        func picker(_ models: [ChatModel]) -> ModelPicker { ModelPicker(models: [model("unrelated", "Outside")] + models, selected: "a") { selected.append($0.id) } }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 360, height: 346), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: picker([a, b, c]))
        window.contentView = host; window.makeKeyAndOrderFront(nil); defer { window.close() }
        func settle() async throws {
            try await Task.sleep(for: .milliseconds(100)); host.layoutSubtreeIfNeeded(); window.displayIfNeeded()
        }
        func key(_ characters: String, code: UInt16) async throws {
            window.sendEvent(try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)))
            try await settle()
        }
        try await settle()
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        editor.insertText("Catalog", replacementRange: NSRange(location: 0, length: 0)); try await settle()
        try await key("\u{f701}", code: 125)
        for (models, expected) in [([a, d, c], "d"), ([c, a, d], "a")] {
            let count = selected.count, caret = NSRange(location: 2, length: 1)
            editor.setSelectedRange(caret)
            host.rootView = picker(models); try await settle()
            XCTAssertEqual(selected.count, count, "Catalog updates must not apply a model")
            XCTAssertEqual(editor.string, "Catalog"); XCTAssertEqual(editor.selectedRange(), caret)
            XCTAssertTrue(window.firstResponder === editor)
            try await key("\r", code: 36)
            XCTAssertEqual(selected.count, count + 1)
            XCTAssertEqual(selected.last, expected, "The highlighted filtered row position follows catalog replacements and reordering")
        }
        let count = selected.count
        host.rootView = picker([c]); try await settle(); try await key("\r", code: 36)
        XCTAssertEqual(selected.count, count, "Removing the highlighted row position must clear it")
        host.rootView = picker([c, d]); try await settle(); try await key("\r", code: 36)
        XCTAssertEqual(selected.count, count, "Catalog growth must not restore a cleared highlight")
        try await key("\u{f701}", code: 125); try await key("\r", code: 36)
        XCTAssertEqual(selected.last, "c", "Arrows resume navigation after the old position disappears")
        editor.setMarkedText("Catalog", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
        let selection = editor.selectedRange()
        host.rootView = picker([d, b]); try await settle()
        XCTAssertTrue(editor.hasMarkedText()); XCTAssertEqual(editor.selectedRange(), selection)
        XCTAssertEqual(editor.string, "Catalog"); XCTAssertTrue(window.firstResponder === editor)
        editor.unmarkText(); try await key("\r", code: 36)
        XCTAssertEqual(selected.last, "d")
        try await key("\u{f701}", code: 125)
        editor.selectAll(nil); editor.insertText("cat", replacementRange: NSRange(location: NSNotFound, length: 0))
        host.rootView = picker([b, d]); try await settle()
        try await key("\r", code: 36)
        XCTAssertEqual(selected.last, "b", "A simultaneous query change must still highlight its first match")
        XCTAssertEqual(editor.string, "cat"); XCTAssertTrue(window.firstResponder === editor)
    }

    @MainActor func testHomeAndEndMoveTheSearchCaretWithoutChangingTheQuery() async throws {
        _ = NSApplication.shared
        let original = "Alpha 🦀 beta"
        var query = original
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 288, height: 80), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: PickerSearchField(text: Binding(get: { query }, set: { query = $0 }), label: "Search", placeholder: "Search...", identifier: "picker-search-test", command: { _ in false }))
        window.makeKeyAndOrderFront(nil); defer { window.close() }
        try await Task.sleep(for: .milliseconds(100))
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        for (characters, code, destination) in [("\u{f729}", UInt16(115), 0), ("\u{f72b}", UInt16(119), original.utf16.count)] {
            editor.setSelectedRange(NSRange(location: 6, length: 2))
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
            window.sendEvent(event)
            XCTAssertEqual(editor.selectedRange(), NSRange(location: destination, length: 0))
            XCTAssertEqual(query, original)
            XCTAssertTrue(window.firstResponder === editor)
        }
    }

    @MainActor func testSearchFieldsKeepTheirOwnTextAndFontAcrossFocusChanges() async throws {
        _ = NSApplication.shared
        var sidebar = "Alpha", picker = "Beta", sidebarFocused = false, pickerFocused = false
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 288, height: 100), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: VStack {
            SidebarSearchField(text: Binding(get: { sidebar }, set: { sidebar = $0 }), focused: Binding(get: { sidebarFocused }, set: { sidebarFocused = $0 }), command: { _ in false })
            PickerSearchField(text: Binding(get: { picker }, set: { picker = $0 }), label: "Models", placeholder: "Search models...", identifier: "picker-search-test", focused: Binding(get: { pickerFocused }, set: { pickerFocused = $0 }), command: { _ in false })
        })
        window.makeKeyAndOrderFront(nil); defer { window.close() }
        try await Task.sleep(for: .milliseconds(100))
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        let fields = descendants(try XCTUnwrap(window.contentView)).compactMap { $0 as? NSTextField }
        let first = try XCTUnwrap(fields.first { $0.accessibilityIdentifier() == "sidebar-search" })
        let second = try XCTUnwrap(fields.first { $0.accessibilityIdentifier() == "picker-search-test" })
        for field in [first, second, first, second] {
            XCTAssertTrue(window.makeFirstResponder(field))
            let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
            XCTAssertTrue(editor.isFieldEditor); XCTAssertFalse(editor.drawsBackground)
            XCTAssertEqual(editor.font, .systemFont(ofSize: 14, weight: field === first ? .medium : .regular))
            XCTAssertEqual(editor.string, field === first ? sidebar : picker)
            editor.insertText("x", replacementRange: NSRange(location: editor.string.utf16.count, length: 0))
            XCTAssertEqual(field.stringValue, editor.string)
            XCTAssertTrue(field.currentEditor() === editor)
            XCTAssertNil((field === first ? second : first).currentEditor())
        }
        XCTAssertEqual(sidebar, "Alphaxx"); XCTAssertEqual(picker, "Betaxx")
        XCTAssertTrue(window.makeFirstResponder(nil))
        XCTAssertEqual(first.stringValue, sidebar); XCTAssertEqual(second.stringValue, picker)
        XCTAssertFalse(sidebarFocused); XCTAssertFalse(pickerFocused)
    }

    @MainActor func testModelSearchMatchesTokensAcrossNamesAndProvider() async throws {
        _ = NSApplication.shared
        var selected: [String] = []
        let models = [
            ChatModel(id: "sonnet", provider: "claude", title: "Claude Sonnet", efforts: []),
            ChatModel(id: "gpt-5.2", provider: "codex", title: "GPT 5.2", efforts: []),
            ChatModel(id: "gpt-5.4", provider: "codex", title: "GPT 5.4", efforts: []),
        ]
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 360, height: 346), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: ModelPicker(models: models, selected: "gpt-5.2") { selected.append($0.id) })
        window.makeKeyAndOrderFront(nil); defer { window.close() }
        try await Task.sleep(for: .milliseconds(150))
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        for (query, expected) in [("  GPT   5.4  ", "gpt-5.4"), ("codex 5.4", "gpt-5.4"), ("snnt", "sonnet"), ("   ", "gpt-5.2"), ("", "gpt-5.2")] {
            editor.selectAll(nil); editor.insertText(query, replacementRange: NSRange(location: NSNotFound, length: 0))
            try await Task.sleep(for: .milliseconds(40))
            let count = selected.count
            window.sendEvent(try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36)))
            try await Task.sleep(for: .milliseconds(20))
            XCTAssertEqual(selected.count, count + 1, "Query: \(query)")
            XCTAssertEqual(selected.last, expected, "Query: \(query)")
            XCTAssertTrue(window.firstResponder === editor)
        }
    }

    @MainActor func testModelSearchCompositionKeepsArrowsAndReturnInTheEditor() async throws {
        _ = NSApplication.shared
        var selected: [String] = []
        let models = [ChatModel(id: "first", provider: "codex", title: "First model", efforts: []), ChatModel(id: "second", provider: "codex", title: "Second model", efforts: [])]
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 360, height: 346), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: ModelPicker(models: models, selected: "first") { selected.append($0.id) })
        window.makeKeyAndOrderFront(nil); defer { window.close() }
        try await Task.sleep(for: .milliseconds(150))
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        func key(_ characters: String, code: UInt16) async throws {
            window.sendEvent(try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)))
            try await Task.sleep(for: .milliseconds(30))
        }
        editor.setMarkedText("m", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: 0, length: 0))
        try await key("\u{f701}", code: 125)
        editor.unmarkText(); try await key("\r", code: 36)
        XCTAssertEqual(selected, ["first"], "Candidate navigation must not move the highlighted model")
        selected.removeAll()
        editor.selectAll(nil); editor.insertText("", replacementRange: NSRange(location: NSNotFound, length: 0))
        try await Task.sleep(for: .milliseconds(30))
        editor.setMarkedText("m", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: 0, length: 0))
        try await key("\r", code: 36)
        XCTAssertTrue(selected.isEmpty, "Confirming composition must not configure a model")
        editor.unmarkText()
    }

    @MainActor func testViewUpdatesPreserveCompositionAndHonorExplicitResets() async throws {
        _ = NSApplication.shared
        var text = "Pro", focusRequest = 0
        func search() -> PickerSearchField {
            PickerSearchField(text: Binding(get: { text }, set: { text = $0 }), label: "Projects", placeholder: "Search projects...", identifier: "picker-search-test", focusRequest: focusRequest, command: { _ in false })
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 288, height: 80), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: search()); window.contentView = host
        window.makeKeyAndOrderFront(nil); defer { window.close() }
        try await Task.sleep(for: .milliseconds(100))
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        editor.insertText("x", replacementRange: NSRange(location: 3, length: 0))
        XCTAssertEqual(text, "Prox")
        text = "Pro"; host.rootView = search(); try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(editor.string, "Pro", "A reset before the next render must replace the native edit")
        editor.setMarkedText("候補", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: 3, length: 0))
        XCTAssertEqual(text, "Pro候補", "Search must follow unfinished composition")
        let previousCandidate = text
        editor.setMarkedText("入力", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertEqual(text, "Pro入力", "Replacing a candidate must update the query without committing it")
        XCTAssertEqual(previousCandidate, "Pro候補", "Published candidates must not retain mutable editor storage")
        let selection = editor.selectedRange()
        host.rootView = search(); try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(editor.hasMarkedText(), "Unrelated updates must preserve unfinished composition")
        XCTAssertEqual(editor.string, "Pro入力")
        XCTAssertEqual(editor.selectedRange(), selection)
        focusRequest += 1; host.rootView = search(); try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(editor.hasMarkedText(), "Refocusing the same editor must preserve composition")
        XCTAssertEqual(editor.selectedRange(), selection)
        text = ""; host.rootView = search(); try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(editor.string, "", "An explicit mode reset must still clear the native input")
        XCTAssertFalse(editor.hasMarkedText())
        for value in ["é", "e\u{301}", "é"] {
            text = value; host.rootView = search(); try await Task.sleep(for: .milliseconds(50))
            XCTAssertEqual(Array(editor.string.utf16), Array(value.utf16), "Explicit resets must retain exact UTF-16 input")
        }
        XCTAssertTrue(window.firstResponder === editor)
        XCTAssertTrue(window.makeFirstResponder(nil))
        focusRequest += 1; host.rootView = search(); try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(window.firstResponder === editor, "A new focus request must still restore an inactive input")
    }

    @MainActor func testResultsArrivingInProjectAndCommandPickersPreserveComposition() async throws {
        _ = NSApplication.shared
        for commands in [false, true] {
            let store = try await HistoryStore(path: ":memory:")
            try await store.write(["projects": [["id": "a", "title": "候補 Alpha"], ["id": "b", "title": "候補 Beta"]]])
            let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
            let held = Task.detached { await store.holdForRaceTest(entered: entered, release: release) }
            defer { release.signal() }
            XCTAssertEqual(entered.wait(timeout: .now() + 2), .success)
            var actions = 0
            let content: AnyView = commands
                ? AnyView(CommandPalette(store: store, startsWithProjects: true, open: { _ in actions += 1 }, chooseProject: { _ in actions += 1 }, newThread: { _ in actions += 1 }))
                : AnyView(ProjectSelector(store: store, selected: nil) { _ in actions += 1 })
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: commands ? 576 : 288, height: 320), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let host = NSHostingView(rootView: content); window.contentView = host
            window.makeKeyAndOrderFront(nil); defer { window.close() }
            try await Task.sleep(for: .milliseconds(180))
            func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
            func rows() -> Int { descendants(host).compactMap { $0 as? NSTableView }.first?.numberOfRows ?? 0 }
            XCTAssertLessThan(rows(), 3, "The result request must still be held")
            let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
            editor.setMarkedText("候補", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: 0, length: 0))
            let selection = editor.selectedRange()
            release.signal(); await held.value
            try await Task.sleep(for: .milliseconds(250)); host.layoutSubtreeIfNeeded()
            XCTAssertEqual(rows(), commands ? 3 : 2, "Results matching the unfinished candidate must have arrived")
            XCTAssertTrue(editor.hasMarkedText(), "Arriving results must preserve composition in \(commands ? "commands" : "projects")")
            XCTAssertEqual(editor.string, "候補")
            XCTAssertEqual(editor.selectedRange(), selection)
            XCTAssertTrue(window.firstResponder === editor)
            XCTAssertEqual(actions, 0)
            editor.unmarkText()
        }
    }
}
