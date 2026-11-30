import AppKit
import XCTest
@testable import HeyCode

final class ComposerTabLayoutTests: XCTestCase {
    @MainActor private func editor(_ source: String, width: CGFloat = 480) -> (NSTextView, ComposerMarkdown) {
        _ = NSApplication.shared
        let editor = NSTextView(frame: NSRect(x: 0, y: 0, width: width, height: 240))
        editor.textContainerInset = .zero; editor.textContainer?.lineFragmentPadding = 0
        editor.textContainer?.containerSize = NSSize(width: width, height: .greatestFiniteMagnitude)
        editor.isHorizontallyResizable = false; editor.isVerticallyResizable = true
        let markdown = ComposerMarkdown(); markdown.attach(to: editor)
        editor.string = source; markdown.finishEditing()
        return (editor, markdown)
    }
    @MainActor private func position(_ index: Int, in editor: NSTextView) throws -> NSPoint {
        let layout = try XCTUnwrap(editor.layoutManager), container = try XCTUnwrap(editor.textContainer)
        layout.ensureLayout(for: container)
        let glyph = layout.glyphIndexForCharacter(at: index)
        let line = layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil), position = layout.location(forGlyphAt: glyph)
        return NSPoint(x: line.minX + position.x, y: line.minY)
    }
    @MainActor private func interval(_ font: NSFont) -> CGFloat {
        var character: UniChar = 32, glyph: CGGlyph = 0, advance = CGSize.zero
        CTFontGetGlyphsForCharacters(font, &character, &glyph, 1)
        CTFontGetAdvancesForGlyphs(font, .horizontal, &glyph, &advance, 1)
        return advance.width * 4 + 0.04
    }

    @MainActor func testPlainBoldAndInlineCodeUseTheParagraphTabGrid() throws {
        let step = interval(.systemFont(ofSize: 14))
        // Chromium uses the containing block's font even when the tab has an inline mark.
        for source in ["a\tb\tc", "**a\tb\tc**", "`a\tb\tc`", "a **b\tc**", "a `b\tc`"] {
            let (editor, markdown) = editor(source)
            markdown.updateSelection(NSRange(location: source.utf16.count, length: 0), composing: false)
            let text = source as NSString
            for index in 0..<text.length where text.character(at: index) == 9 {
                let before = try position(index, in: editor), after = try position(index + 1, in: editor)
                let stop = (floor(before.x / step) + 1) * step
                XCTAssertEqual(after.x, stop, accuracy: 0.1, source)
                XCTAssertEqual(after.y, before.y, source)
            }
            XCTAssertEqual(Array(editor.string.utf8), Array(source.utf8))
        }
    }

    @MainActor func testFencedTabsUseMonospaceStopsRelativeToTheCodeInset() throws {
        let longRow = String(repeating: "x\t", count: 20) + "y"
        let source = "Before\n```text\na\tb\tc cafe\u{301} 🦀\t世界\n" + longRow + "\n```\nAfter"
        let (editor, markdown) = editor(source, width: 700)
        let block = try XCTUnwrap(markdown.codeBlocks.first), step = interval(.monospacedSystemFont(ofSize: 13, weight: .regular))
        let body = block.body.location
        XCTAssertEqual(try position(body, in: editor).x, 13, accuracy: 0.1)
        XCTAssertEqual(try position(body + 2, in: editor).x, 13 + step, accuracy: 0.1)
        XCTAssertEqual(try position(body + 4, in: editor).x, 13 + step * 2, accuracy: 0.1)
        let lastTab = (source as NSString).range(of: longRow).location + 40
        XCTAssertEqual(try position(lastTab, in: editor).x, 13 + step * 20, accuracy: 0.1, "The cached grid covers the full composer width")
        editor.setSelectedRange(NSRange(location: body + 1, length: 0)); editor.moveRight(nil)
        XCTAssertEqual(editor.selectedRange().location, body + 2)
        XCTAssertEqual(Array(editor.string.utf8), Array(source.utf8))
    }

    @MainActor func testTabbedWrappingAndCaretPreserveUnicodeSource() throws {
        let step = interval(.systemFont(ofSize: 14)), source = "a\tb\tc\td cafe\u{301} 🦀\t世界"
        let (editor, markdown) = editor(source, width: step * 2.8)
        _ = markdown
        XCTAssertEqual(try position(2, in: editor).x, step, accuracy: 0.1)
        XCTAssertEqual(try position(4, in: editor).x, step * 2, accuracy: 0.1)
        XCTAssertGreaterThan(try position(6, in: editor).y, try position(4, in: editor).y)
        editor.setSelectedRange(NSRange(location: 1, length: 0))
        editor.moveRight(nil)
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 2, length: 0), "A visual tab is still one source character")
        editor.moveLeft(nil)
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 1, length: 0))
        editor.setSelectedRange(NSRange(location: 2, length: 0)); editor.moveDown(nil)
        XCTAssertGreaterThanOrEqual(editor.selectedRange().location, 6)
        let crab = (source as NSString).range(of: "🦀")
        editor.setSelectedRange(NSRange(location: crab.location, length: 0)); editor.moveRight(nil)
        XCTAssertEqual(editor.selectedRange().location, NSMaxRange(crab))
        XCTAssertEqual(Array(editor.string.utf8), Array(source.utf8))
    }

    @MainActor func testNativeTabbedInputPresentationAndRestoredSource() async throws {
        _ = NSApplication.shared
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": [["id": "p", "title": "Native workspace"]], "threads": [["id": "t", "projectId": "p", "title": "Tabbed instructions", "provider": "codex"]]])
        let model = ConversationModel(store: store), navigation = NavigationModel(store: store)
        await navigation.refresh(); await model.open("t")
        model.actions.send = { _, _, _ in XCTFail("Editing tabs must not send") }
        let window = HeyCodeWindow(navigation: navigation, conversation: model)
        window.makeKeyAndOrderFront(nil); defer { window.close() }
        func settle() async throws { try await Task.sleep(for: .milliseconds(160)); window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded() }
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        try await settle()
        let editor = try XCTUnwrap(descendants(try XCTUnwrap(window.contentView)).compactMap { $0 as? NSTextView }.first { $0.accessibilityIdentifier() == "message-composer" })
        let paragraph = try XCTUnwrap(editor.defaultParagraphStyle)
        XCTAssertTrue(paragraph.tabStops.isEmpty)
        XCTAssertEqual(paragraph.defaultTabInterval, interval(.systemFont(ofSize: 14)), accuracy: 0.01)
        let source = "Review these changes:\nA\tB\tC\tD — cafe\u{301} 🦀\n```swift\nlet value = 1\n\tprint(value)\n```"
        editor.insertText(source, replacementRange: NSRange(location: 0, length: 0))
        try await settle()
        XCTAssertEqual(Array(model.draft.utf8), Array(source.utf8))
        var directory = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { directory.deleteLastPathComponent() }
        directory.appendPathComponent("out/hey-code-native/composer-tab-input")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            window.appearance = NSAppearance(named: appearance); try await settle()
            let view = try XCTUnwrap(window.contentView?.superview)
            func capture(_ rect: NSRect, name: String) throws {
                let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: rect))
                view.cacheDisplay(in: rect, to: bitmap)
                try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: directory.appendingPathComponent(name + ".png"))
            }
            try capture(view.bounds, name: "native-tabbed-input-\(name)")
            let scroll = try XCTUnwrap(editor.enclosingScrollView), input = scroll.convert(scroll.bounds, to: view)
            let crop = NSRect(x: input.minX - 18, y: input.minY - (view.isFlipped ? 18 : 50), width: input.width + 36, height: input.height + 68).intersection(view.bounds)
            try capture(crop, name: "native-tabbed-input-detail-\(name)")
        }
        try await model.flushDrafts()
        let restored = ConversationModel(store: store); await restored.open("t")
        XCTAssertEqual(Array(restored.draft.utf8), Array(source.utf8))
    }
}
