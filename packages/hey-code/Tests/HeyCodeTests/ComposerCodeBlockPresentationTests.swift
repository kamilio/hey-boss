import AppKit
import XCTest
@testable import HeyCode

final class ComposerCodeBlockPresentationTests: XCTestCase {
    @MainActor private func fixture(_ text: String) async throws -> (NSWindow, ConversationModel, NSTextView) {
        _ = NSApplication.shared
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": [["id": "p", "title": "Native workspace"]], "threads": [
            ["id": "a", "projectId": "p", "title": "Polish the native input", "provider": "codex"],
            ["id": "b", "projectId": "p", "title": "Another conversation", "provider": "claude"]
        ]])
        let model = ConversationModel(store: store), navigation = NavigationModel(store: store)
        model.actions.send = { _, _, _ in }
        await navigation.refresh(); await model.open("a"); model.draft = text
        let window = HeyCodeWindow(navigation: navigation, conversation: model)
        window.setContentSize(NSSize(width: 1260, height: 880))
        window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true)
        try await settle(window)
        let editor = try XCTUnwrap(descendants(try XCTUnwrap(window.contentView)).compactMap { $0 as? NSTextView }.first { $0.accessibilityIdentifier() == "message-composer" })
        XCTAssertTrue(window.makeFirstResponder(editor))
        return (window, model, editor)
    }
    @MainActor private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
    @MainActor private func settle(_ window: NSWindow) async throws {
        try await Task.sleep(for: .milliseconds(120))
        window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded()
    }
    @MainActor private func languageButton(_ editor: NSTextView) throws -> CodeLanguageButton {
        try XCTUnwrap(descendants(editor).compactMap { $0 as? CodeLanguageButton }.first { !$0.isHidden })
    }
    @MainActor private func choose(_ query: String, button: CodeLanguageButton, window: NSWindow) async throws {
        button.performClick(nil); try await settle(window)
        let panel = try XCTUnwrap(window.childWindows?.first { $0.isVisible })
        let search = try XCTUnwrap(panel.firstResponder as? NSTextView)
        search.insertText(query, replacementRange: NSRange(location: 0, length: search.string.utf16.count))
        try await settle(window)
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: panel.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
        panel.sendEvent(event); try await settle(window)
        XCTAssertFalse(panel.isVisible)
    }
    @MainActor func testLanguageSelectionPreservesInfoUndoAndNativeFocus() async throws {
        let source = "Before\n```  RS title=example\nlet value = 1;\n```\nAfter"
        let (window, model, editor) = try await fixture(source); defer { window.close() }
        let selection = (source as NSString).range(of: "value")
        editor.setSelectedRange(selection)
        let button = try languageButton(editor)
        XCTAssertEqual(button.accessibilityLabel(), "Code language: Rust")
        try await choose("swift", button: button, window: window)
        XCTAssertEqual(model.draft, "Before\n```  swift title=example\nlet value = 1;\n```\nAfter")
        let markdown = try XCTUnwrap(editor.textStorage?.delegate as? ComposerMarkdown)
        XCTAssertTrue(window.firstResponder === editor)
        XCTAssertEqual(editor.selectedRange(), NSRange(location: NSMaxRange(try XCTUnwrap(markdown.codeBlocks.first).body), length: 0))
        editor.undoManager?.undo(); try await settle(window)
        XCTAssertEqual(model.draft, source)
        XCTAssertEqual(editor.selectedRange(), selection)
        editor.undoManager?.redo(); try await settle(window)
        XCTAssertTrue(model.draft.contains("```  swift title=example"))
        try await choose("plain", button: try languageButton(editor), window: window)
        XCTAssertEqual(model.draft, "Before\n```  text title=example\nlet value = 1;\n```\nAfter")
        XCTAssertTrue(window.firstResponder === editor)
        try await model.flushDrafts()
    }
    @MainActor func testLanguagePickerClosesOnThreadChangeAndDisablesForReadOnlyChat() async throws {
        let (window, model, editor) = try await fixture("```swift\nlet value = 1\n```"); defer { window.close() }
        try languageButton(editor).performClick(nil); try await settle(window)
        let panel = try XCTUnwrap(window.childWindows?.first { $0.isVisible })
        await model.open("b"); try await settle(window)
        XCTAssertFalse(panel.isVisible)
        XCTAssertEqual(model.draft, "")
        await model.open("a"); try await settle(window)
        XCTAssertEqual(model.draft, "```swift\nlet value = 1\n```")
        model.actions.send = nil; try await settle(window)
        let button = try languageButton(editor)
        XCTAssertFalse(editor.isEditable); XCTAssertFalse(button.isEnabled)
        button.performClick(nil); try await settle(window)
        XCTAssertFalse(window.childWindows?.contains { $0.isVisible } ?? false)
        try await model.flushDrafts()
    }
    @MainActor func testManyCodeBlocksRetainOnlyVisibleHeaderControls() async throws {
        let text = (0..<500).map { "```swift\nlet value\($0) = \($0)\n```\n" }.joined()
        let (window, model, editor) = try await fixture(text); defer { window.close() }
        let markdown = try XCTUnwrap(editor.textStorage?.delegate as? ComposerMarkdown)
        XCTAssertEqual(markdown.codeBlocks.count, 500)
        for location in [0, text.utf16.count / 2, text.utf16.count] {
            editor.setSelectedRange(NSRange(location: location, length: 0))
            editor.scrollRangeToVisible(editor.selectedRange()); try await settle(window)
            let buttons = descendants(editor).compactMap { $0 as? CodeLanguageButton }
            XCTAssertLessThanOrEqual(buttons.count, 8, "Offscreen code blocks must not retain native controls")
            XCTAssertEqual(model.draft, text)
        }
        try await model.flushDrafts()
    }
    @MainActor func testEmptyClosedBlockPreservesClosingFenceDuringTypingAndComposition() async throws {
        let source = "Before\n```swift\n```\nAfter"
        let (window, model, editor) = try await fixture(source); defer { window.close() }
        let start = (source as NSString).range(of: "\n```\n").location + 1
        editor.setSelectedRange(NSRange(location: start, length: 0))
        editor.insertText("🦀", replacementRange: editor.selectedRange()); try await settle(window)
        XCTAssertEqual(model.draft, "Before\n```swift\n🦀\n```\nAfter")
        XCTAssertEqual(editor.selectedRange(), NSRange(location: start + 2, length: 0))
        editor.undoManager?.undo(); try await settle(window)
        XCTAssertEqual(model.draft, source)
        XCTAssertEqual(editor.selectedRange(), NSRange(location: start, length: 0))
        editor.undoManager?.redo(); try await settle(window)
        XCTAssertEqual(model.draft, "Before\n```swift\n🦀\n```\nAfter")
        editor.undoManager?.undo(); try await settle(window)
        editor.setMarkedText("候補", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: start, length: 0))
        XCTAssertTrue(editor.hasMarkedText())
        XCTAssertEqual(editor.string, "Before\n```swift\n候補\n```\nAfter")
        editor.insertText("確定", replacementRange: editor.markedRange()); try await settle(window)
        XCTAssertFalse(editor.hasMarkedText())
        XCTAssertEqual(model.draft, "Before\n```swift\n確定\n```\nAfter")
        XCTAssertEqual(editor.selectedRange(), NSRange(location: start + 2, length: 0))
        let markdown = try XCTUnwrap(editor.textStorage?.delegate as? ComposerMarkdown)
        let body = try XCTUnwrap(markdown.codeBlocks.first).body
        XCTAssertEqual(markdown.copy(editor.string as NSString, selection: body), "確定")
        try await model.flushDrafts()
    }
    @MainActor func testTypedClosingFenceRemainsCodeUntilReturnAndUndoRestoresIt() async throws {
        let source = "```swift\nlet x = 1\n"
        let (window, model, editor) = try await fixture(source); defer { window.close() }
        editor.setSelectedRange(NSRange(location: source.utf16.count, length: 0))
        func key(_ text: String, code: UInt16) throws {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
            window.sendEvent(event)
        }
        for _ in 0..<3 { try key("`", code: 50) }
        try await settle(window)
        let markdown = try XCTUnwrap(editor.textStorage?.delegate as? ComposerMarkdown)
        let layout = try XCTUnwrap(editor.layoutManager)
        XCTAssertEqual(model.draft, source + "```")
        XCTAssertNil(try XCTUnwrap(markdown.codeBlocks.first).closing)
        XCTAssertEqual(editor.selectedRange(), NSRange(location: model.draft.utf16.count, length: 0))
        for offset in source.utf16.count..<model.draft.utf16.count {
            XCTAssertFalse(layout.propertyForGlyph(at: layout.glyphIndexForCharacter(at: offset)).contains(.controlCharacter))
        }
        editor.breakUndoCoalescing()
        try key("\r", code: 36); try await settle(window)
        XCTAssertEqual(model.draft, source + "```\n")
        XCTAssertNotNil(try XCTUnwrap(markdown.codeBlocks.first).closing)
        XCTAssertEqual(editor.selectedRange(), NSRange(location: model.draft.utf16.count, length: 0))
        editor.undoManager?.undo(); try await settle(window)
        XCTAssertEqual(model.draft, source + "```")
        XCTAssertNil(try XCTUnwrap(markdown.codeBlocks.first).closing)
        XCTAssertEqual(editor.selectedRange(), NSRange(location: model.draft.utf16.count, length: 0))
        try await model.flushDrafts()
    }
    @MainActor func testNativeBoundaryKeysPreserveFocusAndUndo() async throws {
        let (window, model, editor) = try await fixture(""); defer { window.close() }
        let cases: [(String, UInt16, Bool, String, Int)] = [
            ("```swift\nx\n```", 126, false, "\n```swift\nx\n```", 0),
            ("```swift\nx\n```", 125, true, "```swift\nx\n```\n", 15),
            ("Before\n```swift\nx\n```\nAfter", 51, false, "Before\nx\nAfter", 7),
            ("```swift\nx\n```\ny", 117, true, "```swift\nxy\n```", 10),
            ("```swift\nx\n```", 117, true, "```swift\nx\n```", 10),
        ]
        for (source, code, end, expected, caret) in cases {
            model.draft = source; try await settle(window)
            editor.undoManager?.removeAllActions()
            let position = (source as NSString).range(of: "x").location + (end ? 1 : 0)
            editor.setSelectedRange(NSRange(location: position, length: 0))
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: code))
            window.sendEvent(event); try await settle(window)
            XCTAssertEqual(model.draft, expected, "Key \(code)")
            XCTAssertEqual(editor.selectedRange(), NSRange(location: caret, length: 0), "Key \(code)")
            XCTAssertTrue(window.firstResponder === editor)
            if source != expected {
                editor.undoManager?.undo(); try await settle(window)
                XCTAssertEqual(model.draft, source)
                XCTAssertEqual(editor.selectedRange(), NSRange(location: position, length: 0))
            } else { XCTAssertFalse(editor.undoManager?.canUndo ?? true) }
        }
        try await model.flushDrafts()
    }
    @MainActor func testCaptureCodeBlockTypographyAndLanguagePicker() async throws {
        let source = "Keep the code readable while I write.\n```swift\nlet greeting = \"Hello, native UI\"\nprint(greeting)\n```"
        let (window, model, editor) = try await fixture(source); defer { window.close() }
        editor.setSelectedRange((source as NSString).range(of: "greeting")); try await settle(window)
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { root.deleteLastPathComponent() }
        let directory = root.appendingPathComponent("out/hey-code-native/code-block-rendering")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        func capture(_ view: NSView, name: String) throws {
            let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: directory.appendingPathComponent(name + ".png"))
        }
        for (name, appearance) in [("dark", NSAppearance.Name.darkAqua), ("light", .aqua)] {
            window.appearance = NSAppearance(named: appearance); try await settle(window)
            try capture(try XCTUnwrap(window.contentView?.superview), name: "native-code-block-\(name)")
            try languageButton(editor).performClick(nil); try await settle(window)
            let panel = try XCTUnwrap(window.childWindows?.first { $0.isVisible })
            try capture(try XCTUnwrap(panel.contentView), name: "native-code-language-\(name)")
            try languageButton(editor).closePicker(); try await settle(window)
        }
        try await model.flushDrafts()
    }
}
