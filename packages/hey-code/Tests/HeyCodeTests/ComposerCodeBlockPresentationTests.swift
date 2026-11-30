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
    @MainActor func testLanguagePickerWrapsResultsKeepsCaretAndDismissesEmptySearch() async throws {
        let source = "```swift\nlet value = 1\n```"
        let (window, model, editor) = try await fixture(source); defer { window.close() }
        let button = try languageButton(editor)
        button.performClick(nil); try await settle(window)
        let panel = try XCTUnwrap(window.childWindows?.first { $0.isVisible })
        let search = try XCTUnwrap(panel.firstResponder as? NSTextView)
        let table = try XCTUnwrap(descendants(try XCTUnwrap(panel.contentView)).compactMap { $0 as? NSTableView }.first)
        func key(_ text: String, code: UInt16) throws {
            panel.sendEvent(try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: panel.windowNumber, context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code)))
        }
        func query(_ text: String) async throws {
            search.insertText(text, replacementRange: NSRange(location: 0, length: search.string.utf16.count))
            try await settle(window)
        }
        let selected = try XCTUnwrap(CodeLanguage.catalog.firstIndex { $0.id == "swift" })
        XCTAssertEqual(table.selectedRow, selected)
        for _ in selected..<CodeLanguage.catalog.count { try key("\u{f701}", code: 125) }
        XCTAssertEqual(table.selectedRow, 0, "Down wraps directly from the last language to the first")
        try key("\u{f700}", code: 126)
        XCTAssertEqual(table.selectedRow, table.numberOfRows - 1, "Up wraps to the last language")
        try await query(" \u{FEFF} ")
        XCTAssertEqual(table.selectedRow, selected, "Whitespace-only search restores the chosen language")
        try await query("script")
        XCTAssertEqual(table.numberOfRows, 2)
        for (text, code, caret) in [("\u{f729}", UInt16(115), 0), ("\u{f72b}", UInt16(119), 6)] {
            search.setSelectedRange(NSRange(location: 2, length: 2))
            try key(text, code: code)
            XCTAssertEqual(search.selectedRange(), NSRange(location: caret, length: 0))
            XCTAssertEqual(table.selectedRow, code == 115 ? 0 : table.numberOfRows - 1, "Home/End move the caret and highlight the first/last result")
            XCTAssertEqual(search.string, "script")
            XCTAssertTrue(panel.firstResponder === search)
        }
        let highlighted = table.selectedRow
        search.setMarkedText("script", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: 0, length: search.string.utf16.count))
        XCTAssertTrue(search.hasMarkedText())
        try key("\u{f701}", code: 125)
        XCTAssertEqual(table.selectedRow, highlighted, "Arrows belong to the input method during composition")
        XCTAssertTrue(panel.isVisible)
        search.unmarkText()
        try await query("no-such-language")
        XCTAssertEqual(table.numberOfRows, 0)
        try key("\r", code: 36); try await settle(window)
        XCTAssertFalse(panel.isVisible, "Return closes an empty-result popup without changing the language")
        XCTAssertTrue(window.firstResponder === button)
        XCTAssertEqual(model.draft, source)
        try await model.flushDrafts()
    }

    @MainActor func testLanguagePickerPointerModePreservesSearchFocusAndSelectedLanguage() async throws {
        let source = "```\u{FEFF}swift title=example\nlet value = 1\n```"
        let (window, model, editor) = try await fixture(source); defer { window.close() }
        let button = try languageButton(editor)
        XCTAssertEqual(button.accessibilityLabel(), "Code language: Swift")
        button.performClick(nil); try await settle(window)
        let panel = try XCTUnwrap(window.childWindows?.first { $0.isVisible })
        let search = try XCTUnwrap(panel.firstResponder as? NSTextView)
        let content = try XCTUnwrap(panel.contentView)
        let table = try XCTUnwrap(descendants(content).compactMap { $0 as? NSTableView }.first)
        let selected = table.selectedRow
        let row = selected - 1, rect = table.rect(ofRow: row)
        let point = table.convert(NSPoint(x: rect.midX, y: rect.midY), to: nil)
        let moved = try XCTUnwrap(NSEvent.mouseEvent(with: .mouseMoved, location: point, modifierFlags: [], timestamp: 0, windowNumber: panel.windowNumber, context: nil, eventNumber: 0, clickCount: 0, pressure: 0))
        table.mouseExited(with: moved)
        XCTAssertEqual(table.selectedRow, -1, "The initial highlight follows pointer mode until keyboard input")
        table.mouseMoved(with: moved)
        XCTAssertEqual(table.selectedRow, row)
        XCTAssertTrue(panel.firstResponder === search, "Hover must leave typing focus in search")
        let current = try XCTUnwrap(table.view(atColumn: 0, row: selected, makeIfNecessary: true))
        XCTAssertTrue(current.isAccessibilitySelected(), "Hover never changes the chosen language's check")
        var directory = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { directory.deleteLastPathComponent() }
        directory.appendPathComponent("out/hey-code-native/code-language-interaction")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for (name, appearance) in [("dark", NSAppearance.Name.darkAqua), ("light", .aqua)] {
            window.appearance = NSAppearance(named: appearance); try await settle(window)
            XCTAssertEqual(table.selectedRow, row)
            let bitmap = try XCTUnwrap(content.bitmapImageRepForCachingDisplay(in: content.bounds))
            content.cacheDisplay(in: content.bounds, to: bitmap)
            try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: directory.appendingPathComponent("native-language-hover-\(name).png"))
        }
        panel.sendEvent(try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: panel.windowNumber, context: nil, characters: "\u{f701}", charactersIgnoringModifiers: "\u{f701}", isARepeat: false, keyCode: 125)))
        XCTAssertEqual(table.selectedRow, selected)
        table.mouseEntered(with: moved)
        XCTAssertEqual(table.selectedRow, selected, "Entering under a stationary pointer cannot override keyboard navigation")
        table.mouseExited(with: moved)
        XCTAssertEqual(table.selectedRow, selected, "Leaving in keyboard mode keeps the keyboard highlight")
        table.mouseMoved(with: moved)
        XCTAssertEqual(table.selectedRow, row, "Actual movement restores pointer navigation")
        table.mouseExited(with: moved)
        XCTAssertEqual(table.selectedRow, -1, "Leaving in pointer mode clears only the hover highlight")
        XCTAssertTrue(current.isAccessibilitySelected())
        XCTAssertTrue(panel.firstResponder === search)
        panel.sendEvent(try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: panel.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36)))
        try await settle(window)
        XCTAssertFalse(panel.isVisible)
        XCTAssertTrue(window.firstResponder === button)
        XCTAssertEqual(model.draft, source)
        try await model.flushDrafts()
    }

    @MainActor func testAliasAndMulticolorIconsFollowAppearanceWithoutChangingTheDraft() async throws {
        let source = "```luau title=example\nlocal answer = 42\n```\n```/pnpm-lock.yaml\nlockfileVersion: '9.0'\n```"
        let (window, model, editor) = try await fixture(source); defer { window.close() }
        let buttons = descendants(editor).compactMap { $0 as? CodeLanguageButton }
        let lua = try XCTUnwrap(buttons.first { $0.rawInfo.hasPrefix("luau") })
        let pnpm = try XCTUnwrap(buttons.first { $0.rawInfo == "/pnpm-lock.yaml" })
        let luaGlyph = try XCTUnwrap(lua.subviews.compactMap { $0 as? NSImageView }.first)
        let pnpmGlyph = try XCTUnwrap(pnpm.subviews.compactMap { $0 as? NSImageView }.first)
        XCTAssertEqual(lua.accessibilityLabel(), "Code language: luau")
        pnpm.performClick(nil); try await settle(window)
        let panel = try XCTUnwrap(window.childWindows?.first { $0.isVisible })
        let content = try XCTUnwrap(panel.contentView)
        let table = try XCTUnwrap(descendants(content).compactMap { $0 as? NSTableView }.first)
        let cell = try XCTUnwrap(table.view(atColumn: 0, row: 0, makeIfNecessary: true))
        let pickerGlyph = try XCTUnwrap(cell.subviews.compactMap { $0 as? NSImageView }.first)
        var directory = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { directory.deleteLastPathComponent() }
        directory.appendPathComponent("out/hey-code-native/language-icons")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        func capture(_ view: NSView, rect: NSRect, name: String) throws {
            let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: rect))
            view.cacheDisplay(in: rect, to: bitmap)
            try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: directory.appendingPathComponent(name + ".png"))
        }
        for (name, appearance, gray): (String, NSAppearance.Name, UInt32) in [("dark", .darkAqua, 0xadadb1), ("light", .aqua, 0x84848a)] {
            window.appearance = NSAppearance(named: appearance); try await settle(window)
            XCTAssertTrue(panel.isVisible, "Appearance updates must keep the open language picker")
            XCTAssertTrue(luaGlyph.image === CodeLanguage.current("lua").image(for: lua.effectiveAppearance))
            XCTAssertTrue(pnpmGlyph.image === CodeLanguage.current("/pnpm-lock.yaml").image(for: pnpm.effectiveAppearance))
            XCTAssertTrue(pickerGlyph.image === pnpmGlyph.image)
            XCTAssertFalse(try XCTUnwrap(pnpmGlyph.image).isTemplate)
            for glyph in [pnpmGlyph, pickerGlyph] {
                let root = try XCTUnwrap(glyph.window?.contentView)
                let rect = glyph.convert(glyph.bounds, to: root)
                let bitmap = try XCTUnwrap(root.bitmapImageRepForCachingDisplay(in: rect))
                root.cacheDisplay(in: rect, to: bitmap)
                // colorAt labels samples Generic RGB even when capture uses the monitor's ICC profile.
                let srgb = try XCTUnwrap(bitmap.converting(to: .sRGB, renderingIntent: .default))
                for target: UInt32 in [0xf9ad00, gray] {
                    var found = false
                    for y in 0..<srgb.pixelsHigh {
                        for x in 0..<srgb.pixelsWide {
                            guard let color = srgb.colorAt(x: x, y: y), color.alphaComponent > 0.9 else { continue }
                            if abs(color.redComponent - CGFloat((target >> 16) & 255) / 255) < 0.02,
                               abs(color.greenComponent - CGFloat((target >> 8) & 255) / 255) < 0.02,
                               abs(color.blueComponent - CGFloat(target & 255) / 255) < 0.02 { found = true }
                        }
                    }
                    XCTAssertTrue(found, "pnpm must retain both its orange and \(name) gray inside native image views")
                }
            }
            let frame = try XCTUnwrap(window.contentView?.superview), scroll = try XCTUnwrap(editor.enclosingScrollView)
            let input = scroll.convert(scroll.bounds, to: frame)
            let crop = NSRect(x: input.minX - 18, y: input.minY - (frame.isFlipped ? 18 : 50), width: input.width + 36, height: input.height + 68).intersection(frame.bounds)
            try capture(frame, rect: crop, name: "native-alias-input-\(name)")
            try capture(content, rect: content.bounds, name: "native-multicolor-picker-\(name)")
            XCTAssertEqual(model.draft, source)
        }
        pnpm.closePicker()
        try await model.flushDrafts()
    }

    @MainActor func testLongLanguageHeadersKeepNativeTypingAndLayoutResponsive() async throws {
        let (window, model, editor) = try await fixture(""); defer { window.close() }
        for count in [16, 100_000] {
            let language = String(repeating: "x", count: count) + ".swift"
            let source = "```" + language + "\nlet value = 1\n```"
            model.draft = source; try await settle(window)
            let header = try languageButton(editor)
            XCTAssertEqual(header.rawInfo, language)
            let measure = ProcessInfo.processInfo.systemUptime
            for _ in 0..<100 { XCTAssertLessThanOrEqual(header.intrinsicContentSize.width, 204) }
            let sizing = (ProcessInfo.processInfo.systemUptime - measure) * 1_000
            let position = (source as NSString).range(of: "let value = 1").location + 13
            editor.setSelectedRange(NSRange(location: position, length: 0))
            var times: [Double] = []
            for _ in 0..<200 {
                let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "x", charactersIgnoringModifiers: "x", isARepeat: false, keyCode: 7))
                let start = ProcessInfo.processInfo.systemUptime
                window.sendEvent(event)
                try await Task.sleep(for: .milliseconds(1))
                window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded()
                times.append((ProcessInfo.processInfo.systemUptime - start) * 1_000)
            }
            XCTAssertEqual(model.draft, (source as NSString).replacingCharacters(in: NSRange(location: position, length: 0), with: String(repeating: "x", count: 200)))
            XCTAssertEqual(editor.selectedRange(), NSRange(location: position + 200, length: 0))
            XCTAssertEqual(header.rawInfo, language)
            print("NATIVE_LANGUAGE_HEADER utf16=\(language.utf16.count) sizing_100_ms=\(sizing) typing_p95_ms=\(times.sorted()[189]) includes_gpu=false")
        }
        try await model.flushDrafts()
    }

    @MainActor func testLanguageHeaderMeasurementsRefreshWithInfoAndAppearance() throws {
        let header = CodeLanguageButton(frame: .zero)
        header.rawInfo = "ts"
        let wide = header.intrinsicContentSize
        header.rawInfo = "r"
        let narrow = header.intrinsicContentSize
        XCTAssertLessThan(narrow.width, wide.width)
        XCTAssertEqual(narrow.height, 24)
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            header.appearance = NSAppearance(named: appearance)
            XCTAssertEqual(header.intrinsicContentSize, narrow)
            header.frame.size = narrow; header.layoutSubtreeIfNeeded()
            let label = try XCTUnwrap(header.subviews.compactMap { $0 as? NSTextField }.first)
            XCTAssertEqual(label.stringValue, "R")
            XCTAssertGreaterThan(label.frame.height, 0)
            XCTAssertTrue(header.bounds.contains(label.frame))
        }
        header.rawInfo = "ts"
        XCTAssertEqual(header.intrinsicContentSize, wide)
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

    @MainActor func testNativeSyntaxColorsPreserveSourceUndoAndAppearance() async throws {
        let source = "Keep the code readable while I write.\n```swift\nlet greeting = \"Hello, native UI\"\nlet count = 42\n// Render only what is visible.\nprint(greeting, count)\n```"
        let (window, model, editor) = try await fixture(source); defer { window.close() }
        let layout = try XCTUnwrap(editor.layoutManager)
        let keyword = (source as NSString).range(of: "let greeting").location
        func highlighted(_ offset: Int) -> NSColor? {
            layout.temporaryAttribute(.foregroundColor, atCharacterIndex: offset, effectiveRange: nil) as? NSColor
        }
        func waitForColor(_ offset: Int) async throws {
            for _ in 0..<100 {
                if highlighted(offset) != nil { return }
                try await Task.sleep(for: .milliseconds(20))
                window.contentView?.layoutSubtreeIfNeeded()
            }
            XCTFail("Native syntax color was not applied")
        }
        func rgb(_ color: NSColor) throws -> UInt32 {
            var resolved: NSColor?
            editor.effectiveAppearance.performAsCurrentDrawingAppearance { resolved = color.usingColorSpace(.sRGB) }
            let value = try XCTUnwrap(resolved)
            return UInt32((value.redComponent * 255).rounded()) << 16 | UInt32((value.greenComponent * 255).rounded()) << 8 | UInt32((value.blueComponent * 255).rounded())
        }
        try await waitForColor(keyword)
        editor.setSelectedRange(NSRange(location: (source as NSString).range(of: "count)\n").location + 6, length: 0))
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { root.deleteLastPathComponent() }
        let directory = root.appendingPathComponent("out/hey-code-native/code-highlighting")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for (name, appearance, keywordColor, stringColor): (String, NSAppearance.Name, UInt32, UInt32) in [
            ("dark", .darkAqua, 0xff678d, 0x5ecc71), ("light", .aqua, 0xb12251, 0x106a2b),
        ] {
            window.appearance = NSAppearance(named: appearance); try await settle(window)
            XCTAssertEqual(try rgb(try XCTUnwrap(highlighted(keyword))), keywordColor)
            XCTAssertEqual(try rgb(try XCTUnwrap(highlighted((source as NSString).range(of: "Hello").location))), stringColor)
            XCTAssertNil(highlighted(0), "Colors must stay inside code bodies")
            XCTAssertNotEqual(try rgb(try XCTUnwrap(editor.textStorage?.attribute(.foregroundColor, at: keyword, effectiveRange: nil) as? NSColor)), keywordColor, "Syntax colors must not modify text storage")
            XCTAssertEqual(model.draft, source); XCTAssertFalse(editor.undoManager?.canUndo ?? true)
            let view = try XCTUnwrap(window.contentView?.superview)
            func capture(_ rect: NSRect, name: String) throws {
                let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: rect))
                view.cacheDisplay(in: rect, to: bitmap)
                try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: directory.appendingPathComponent(name + ".png"))
            }
            try capture(view.bounds, name: "native-syntax-\(name)")
            let scroll = try XCTUnwrap(editor.enclosingScrollView)
            let input = scroll.convert(scroll.bounds, to: view)
            let crop = NSRect(x: input.minX - 18, y: input.minY - (view.isFlipped ? 18 : 50), width: input.width + 36, height: input.height + 68).intersection(view.bounds)
            try capture(crop, name: "native-syntax-input-\(name)")
        }
        let hello = (source as NSString).range(of: "Hello")
        editor.setSelectedRange(hello)
        editor.insertText("Bonjour 🦀", replacementRange: hello); try await settle(window)
        try await waitForColor((editor.string as NSString).range(of: "Bonjour").location)
        XCTAssertEqual(model.draft, (source as NSString).replacingCharacters(in: hello, with: "Bonjour 🦀"))
        editor.undoManager?.undo(); try await settle(window)
        XCTAssertEqual(model.draft, source)
        XCTAssertFalse(editor.undoManager?.canUndo ?? true, "Color updates must add no undo actions")
        try await choose("plain", button: try languageButton(editor), window: window)
        try await settle(window)
        let plain = (editor.string as NSString).range(of: "let greeting").location
        for _ in 0..<100 {
            if let color = highlighted(plain), try rgb(color) == 0x0a0a0a { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(try rgb(try XCTUnwrap(highlighted(plain))), 0x0a0a0a, "Plain text uses the reference theme foreground instead of retaining syntax colors")
        try await model.flushDrafts()
    }

    @MainActor func testLongCodeTypingRetainsColorsWhileDebouncing() async throws {
        let line = "const value = \"hello\"; print(value); // note\n"
        let body = String(String(repeating: line, count: 500).prefix(18_999)) + "v"
        let prefix = "```javascript\n", source = prefix + body + "\n```"
        let (window, model, editor) = try await fixture(source); defer { window.close() }
        let end = prefix.utf16.count + body.utf16.count
        editor.setSelectedRange(NSRange(location: end, length: 0)); editor.scrollRangeToVisible(editor.selectedRange())
        try await settle(window)
        let layout = try XCTUnwrap(editor.layoutManager)
        func hasColor(_ position: Int) -> Bool {
            layout.temporaryAttribute(.foregroundColor, atCharacterIndex: position, effectiveRange: nil) != nil
        }
        for _ in 0..<100 {
            if hasColor(end - 1) { break }
            try await Task.sleep(for: .milliseconds(20)); window.contentView?.layoutSubtreeIfNeeded()
        }
        XCTAssertTrue(hasColor(end - 1))
        var times: [Double] = []
        for _ in 0..<200 {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, characters: "x", charactersIgnoringModifiers: "x", isARepeat: false, keyCode: 7))
            let start = ProcessInfo.processInfo.systemUptime
            window.sendEvent(event)
            try await Task.sleep(for: .milliseconds(1))
            window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded()
            times.append((ProcessInfo.processInfo.systemUptime - start) * 1_000)
            XCTAssertTrue(hasColor(end - 1), "An unchanged visible token must retain its color while typing")
        }
        XCTAssertEqual(model.draft, prefix + body + String(repeating: "x", count: 200) + "\n```")
        XCTAssertEqual(editor.selectedRange(), NSRange(location: end + 200, length: 0))
        try await Task.sleep(for: .milliseconds(400)); window.contentView?.layoutSubtreeIfNeeded()
        XCTAssertTrue(hasColor(end + 199), "The replacement result must color newly typed code after debounce")
        print("NATIVE_CODE_TYPING utf16=19000 samples=200 key_to_layout_p95_ms=\(times.sorted()[189]) includes_gpu=false")
        try await model.flushDrafts()
    }
}
