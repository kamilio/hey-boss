import AppKit
import XCTest
@testable import HeyCode

final class ComposerCodeBlockEditingTests: XCTestCase {
    @MainActor private func fixture() async throws -> (NSWindow, ConversationModel, NSTextView) {
        _ = NSApplication.shared
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": [["id": "p", "title": "Native workspace"]], "threads": [["id": "t", "projectId": "p", "title": "Code in the composer", "provider": "codex", "status": "running"]]])
        let navigation = NavigationModel(store: store), model = ConversationModel(store: store)
        model.actions.send = { _, _, _ in }
        await navigation.refresh(); await model.open("t")
        let window = HeyCodeWindow(navigation: navigation, conversation: model)
        window.setContentSize(NSSize(width: 1100, height: 760))
        window.makeKeyAndOrderFront(nil)
        try await settle(window)
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        let editor = try XCTUnwrap(descendants(try XCTUnwrap(window.contentView)).compactMap { $0 as? NSTextView }.first { $0.accessibilityIdentifier() == "message-composer" })
        XCTAssertTrue(window.makeFirstResponder(editor))
        return (window, model, editor)
    }
    @MainActor private func settle(_ window: NSWindow) async throws {
        try await Task.sleep(for: .milliseconds(100))
        window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded()
    }
    @MainActor private func key(_ window: NSWindow, code: UInt16 = 36, modifiers: NSEvent.ModifierFlags = []) async throws {
        let characters = code == 48 ? "\t" : code == 76 ? "\u{3}" : "\r"
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
        if modifiers.contains(.command) { XCTAssertTrue(window.performKeyEquivalent(with: event)) }
        else { window.sendEvent(event) }
        try await settle(window)
    }
    @MainActor func testCodeKeysPreserveDraftUndoAndSubmitModifiers() async throws {
        let (window, model, editor) = try await fixture(); defer { window.close() }
        var sent: [[String]] = []
        model.actions.send = { _, text, mode in sent.append([text, mode]) }
        model.draft = "```swift"; try await settle(window)
        editor.setSelectedRange(NSRange(location: model.draft.utf16.count, length: 0))
        try await key(window)
        XCTAssertEqual(model.draft, "```swift\n"); XCTAssertTrue(sent.isEmpty)
        editor.insertText("  let value = 1", replacementRange: editor.selectedRange())
        try await settle(window)
        try await key(window)
        XCTAssertEqual(model.draft, "```swift\n  let value = 1\n  ")
        XCTAssertEqual(editor.selectedRange(), NSRange(location: model.draft.utf16.count, length: 0))
        editor.undoManager?.undo(); try await settle(window)
        XCTAssertEqual(model.draft, "```swift\n  let value = 1")
        XCTAssertEqual(editor.selectedRange(), NSRange(location: model.draft.utf16.count, length: 0))
        editor.undoManager?.redo(); try await settle(window)
        XCTAssertEqual(model.draft, "```swift\n  let value = 1\n  ")
        editor.insertText("- literal code", replacementRange: editor.selectedRange())
        try await settle(window)
        try await key(window, modifiers: .shift)
        XCTAssertTrue(model.draft.hasSuffix("  - literal code\n  "), "List continuation must not modify code")
        try await key(window, code: 48, modifiers: .option)
        XCTAssertTrue(model.draft.hasSuffix("\n    "), "Option+Tab uses code indentation too")
        try await key(window, code: 48, modifiers: .shift)
        XCTAssertTrue(model.draft.hasSuffix("\n  ")); XCTAssertTrue(window.firstResponder === editor)
        XCTAssertTrue(sent.isEmpty)
        editor.setSelectedRange((model.draft as NSString).range(of: "literal code"))
        let unchanged = model.draft, selected = editor.selectedRange()
        for (letter, code, modifiers) in [("b", UInt16(11), NSEvent.ModifierFlags.command), ("i", 34, .command), ("e", 14, .command), ("s", 1, [.command, .shift])] {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: letter, charactersIgnoringModifiers: letter, isARepeat: false, keyCode: code))
            XCTAssertTrue(window.performKeyEquivalent(with: event))
            XCTAssertEqual(model.draft, unchanged, "Inline formatting must not rewrite code")
            XCTAssertEqual(editor.selectedRange(), selected)
        }
        let code = model.draft
        try await key(window, modifiers: .command)
        XCTAssertEqual(sent, [[code, "queue"]], "Command+Return retains the alternate submit action")
        model.draft = "```text\nkeep this code"; try await settle(window)
        editor.setSelectedRange(NSRange(location: model.draft.utf16.count, length: 0))
        try await key(window, modifiers: .control)
        XCTAssertEqual(sent.last, ["```text\nkeep this code", "steer"])
        model.draft = "ordinary message"; try await settle(window)
        try await key(window)
        XCTAssertEqual(sent.last, ["ordinary message", "steer"])
        try await model.flushDrafts()
    }
    @MainActor func testCodeSelectionIndentationKeepsFocusAndComposition() async throws {
        let (window, model, editor) = try await fixture(); defer { window.close() }
        var sends = 0; model.actions.send = { _, _, _ in sends += 1 }
        model.draft = "```swift\nfirst\n\n  second\n```"; try await settle(window)
        let selection = (model.draft as NSString).range(of: "first\n\n  second")
        editor.setSelectedRange(selection)
        try await key(window, code: 48)
        XCTAssertEqual(model.draft, "```swift\n  first\n\n    second\n```")
        XCTAssertEqual((model.draft as NSString).substring(with: editor.selectedRange()), "first\n\n    second")
        try await key(window, code: 48, modifiers: .shift)
        XCTAssertEqual(model.draft, "```swift\nfirst\n\n  second\n```")
        XCTAssertEqual(editor.selectedRange(), selection)
        editor.setSelectedRange(NSRange(location: selection.location, length: 0))
        let before = model.draft
        try await key(window, code: 48, modifiers: .shift)
        XCTAssertEqual(model.draft, before); XCTAssertTrue(window.firstResponder === editor)
        editor.setMarkedText("候補", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: selection.location, length: 0))
        try await key(window)
        XCTAssertEqual(sends, 0, "Return during composition must neither submit nor insert a code newline")
        XCTAssertFalse(editor.string.contains("候\n")); XCTAssertFalse(editor.string.contains("候補\nfirst"))
        editor.unmarkText()
        try await model.flushDrafts()
    }
    @MainActor func testCaptureNativeCodeEditing() async throws {
        let (window, model, editor) = try await fixture(); defer { window.close() }
        model.draft = "Keep the code intact while I write.\n```swift\nfunc greet() {\n  print(\"Hello\")\n}\n```"
        try await settle(window)
        editor.setSelectedRange(NSRange(location: (model.draft as NSString).range(of: "  print").location + "  print(\"Hello\")".utf16.count, length: 0))
        try await key(window)
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { root.deleteLastPathComponent() }
        let directory = root.appendingPathComponent("out/hey-code-native/code-block-editing")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for (name, appearance) in [("dark", NSAppearance.Name.darkAqua), ("light", .aqua)] {
            window.appearance = NSAppearance(named: appearance); try await settle(window)
            let view = try XCTUnwrap(window.contentView?.superview)
            let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: directory.appendingPathComponent("native-code-editing-\(name).png"))
        }
        try await model.flushDrafts()
    }
}
