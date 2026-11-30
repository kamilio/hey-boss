import AppKit
import SwiftUI
import XCTest
@testable import HeyCode

final class ComposerListRenderingTests: XCTestCase {
    @MainActor func testRestoredListGuttersWrapAndTabStopsUseNativeGeometry() throws {
        let (editor, markdown) = textView(width: 600)
        editor.string = "- plain\n  001. **bold**\t`code`\n  02. next\n- [ ] task\n  - [X] child\n    + grand\n- last"
        markdown.finishEditing()
        let layout = try XCTUnwrap(editor.layoutManager), container = try XCTUnwrap(editor.textContainer), storage = try XCTUnwrap(editor.textStorage)
        layout.ensureLayout(for: container)
        let zero = ("0" as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 14)]).width
        let expected: [CGFloat] = [20, 20 + max(20, 5 * zero), 20 + max(20, 5 * zero), 23.2, 68.4, 88.4, 20]
        XCTAssertEqual(markdown.lists.items.count, expected.count)
        for (item, x) in zip(markdown.lists.items, expected) {
            XCTAssertEqual(point(item.body.location, layout: layout).x, x, accuracy: 0.05)
            let paragraph = try XCTUnwrap(storage.attribute(.paragraphStyle, at: item.body.location, effectiveRange: nil) as? NSParagraphStyle)
            XCTAssertEqual(paragraph.firstLineHeadIndent, x, accuracy: 0.05)
            XCTAssertEqual(paragraph.headIndent, x, accuracy: 0.05)
            XCTAssertEqual(paragraph.defaultTabInterval, ComposerMarkdown.plainTabInterval, accuracy: 0.001)
            XCTAssertEqual(try XCTUnwrap(paragraph.tabStops.first).location, x + ComposerMarkdown.plainTabInterval, accuracy: 0.05)
        }
        let (wrapped, wrapMarkdown) = textView(width: 220)
        wrapped.string = "- " + String(repeating: "Comfortable hanging text ", count: 20); wrapMarkdown.finishEditing()
        let wrapLayout = try XCTUnwrap(wrapped.layoutManager), wrapContainer = try XCTUnwrap(wrapped.textContainer)
        wrapLayout.ensureLayout(for: wrapContainer)
        var lines = 0
        wrapLayout.enumerateLineFragments(forGlyphRange: wrapLayout.glyphRange(for: wrapContainer)) { _, used, _, glyphs, _ in
            lines += 1
            XCTAssertEqual(used.minX, 20, accuracy: 0.1)
            XCTAssertEqual(used.height, 22.75, accuracy: 0.1)
            XCTAssertEqual(self.point(wrapLayout.characterIndexForGlyph(at: glyphs.location), layout: wrapLayout).x, 20, accuracy: 0.1)
        }
        XCTAssertGreaterThan(lines, 5)
    }

    @MainActor func testListMarginsAndOnlyStructuralBlankLinesCollapse() throws {
        for (source, first, gap) in [
            ("Lead\n- Tail", "Lead", CGFloat(10.4)), ("- Lead\nTail", "Lead", 10.4),
            ("Lead\n- [ ] Tail", "Lead", 0), ("- [ ] Lead\nTail", "Lead", 0),
            ("- Lead\n  - Tail", "Lead", 10.4), ("- Lead\n  - [ ] Tail", "Lead", 0),
            ("- [ ] Lead\n  - Tail", "Lead", 10.4), ("- [ ] Lead\n  - [ ] Tail", "Lead", 0),
            ("- Lead\n  - [ ] child\n- Tail", "child", 0),
            ("- Lead\n\nTail", "Lead", 10.4), ("- Lead\n\n\nTail", "Lead", 33.15),
        ] {
            let (editor, markdown) = textView(width: 600); editor.string = source; markdown.finishEditing()
            let layout = try XCTUnwrap(editor.layoutManager), container = try XCTUnwrap(editor.textContainer)
            layout.ensureLayout(for: container)
            let text = source as NSString
            let before = line(text.range(of: first).location, layout: layout), after = line(text.range(of: "Tail").location, layout: layout)
            XCTAssertEqual(after.minY - before.maxY, gap, accuracy: 0.2, source)
        }
        let (editor, markdown) = textView(width: 600)
        editor.string = "- Lead\n  - Tail"; markdown.finishEditing()
        let layout = try XCTUnwrap(editor.layoutManager), container = try XCTUnwrap(editor.textContainer)
        layout.ensureLayout(for: container)
        XCTAssertEqual(layout.usedRect(for: container).maxY - line(11, layout: layout).maxY, 10.4, accuracy: 0.2, "The final nested ordinary list retains its bottom margin")

        editor.string = "- a\n\n___x"; markdown.finishEditing()
        editor.textStorage?.replaceCharacters(in: NSRange(location: 8, length: 1), with: ""); markdown.finishEditing()
        let (fresh, freshMarkdown) = textView(width: 600); fresh.string = "- a\n\n___"; freshMarkdown.finishEditing()
        layout.ensureLayout(for: container); fresh.layoutManager?.ensureLayout(for: try XCTUnwrap(fresh.textContainer))
        XCTAssertEqual(line(5, layout: layout).minY, line(5, layout: try XCTUnwrap(fresh.layoutManager)).minY, accuracy: 0.1)
    }

    @MainActor func testIncrementalListRunSplicesMatchFreshParsingIncludingEscapedNewlines() throws {
        let fixtures: [(String, NSRange, String)] = [
            ("- first\n- second\n\n- third", NSRange(location: 16, length: 1), ""),
            ("- first\n- second\n- third", NSRange(location: 8, length: 2), "paragraph "),
            ("- root\n  1. child\n- next", NSRange(location: 9, length: 1), "00"),
            ("plain\\\n", NSRange(location: 7, length: 0), "- item"),
            ("plain\\\n- item", NSRange(location: 6, length: 1), ""),
            ("- root\n  - child\n- next", NSRange(location: 7, length: 2), ""),
            ("- first\n- second\n- third", NSRange(location: 8, length: 8), "- - -"),
            ("```\n- code\n```\n- tail", NSRange(location: 0, length: 3), "plain"),
            ("- first\n- second", NSRange(location: 0, length: 0), "```\n"),
        ]
        for (source, range, replacement) in fixtures {
            let (editor, markdown) = textView(width: 600); editor.string = source; markdown.finishEditing()
            editor.textStorage?.replaceCharacters(in: range, with: replacement); markdown.finishEditing()
            let expected = (source as NSString).replacingCharacters(in: range, with: replacement)
            let (fresh, reference) = textView(width: 600); fresh.string = expected; reference.finishEditing()
            XCTAssertEqual(editor.string, expected)
            XCTAssertEqual(markdown.lists.items, reference.lists.items, expected)
            XCTAssertEqual(markdown.lists.groups, reference.lists.groups, expected)
            let storage = try XCTUnwrap(editor.textStorage)
            for index in 0..<storage.length {
                XCTAssertEqual(storage.attribute(.paragraphStyle, at: index, effectiveRange: nil) as? NSParagraphStyle,
                               fresh.textStorage?.attribute(.paragraphStyle, at: index, effectiveRange: nil) as? NSParagraphStyle, "\(expected) at\(index)")
            }
        }
    }

    @MainActor func testTypedListRulesKeepLiteralPrefixesAndNativeUndo() async throws {
        let (window, model, editor, markdown) = try await chat(); defer { window.close() }
        try await type("-", in: window); XCTAssertTrue(markdown.lists.items.isEmpty)
        try await type(" ", in: window); XCTAssertTrue(markdown.lists.items.isEmpty)
        try await type("i", in: window); XCTAssertEqual(markdown.lists.items.count, 1)
        try await key("\u{7f}", code: 51, in: window)
        XCTAssertEqual(model.draft, "- i"); XCTAssertTrue(markdown.lists.items.isEmpty)
        try await type("tem", in: window)
        XCTAssertEqual(model.draft, "- item"); XCTAssertTrue(markdown.lists.items.isEmpty)

        model.draft = ""; try await settle(window)
        try await type("* ", in: window); XCTAssertEqual(markdown.lists.items.count, 1)
        try await key("\u{7f}", code: 51, in: window)
        XCTAssertEqual(model.draft, "* "); XCTAssertTrue(markdown.lists.items.isEmpty)
        try await type("a", in: window); XCTAssertEqual(markdown.lists.items.count, 1, "Boundary typing can normalize a reverted star item")

        model.draft = ""; try await settle(window)
        try await type("1.", in: window); XCTAssertTrue(markdown.lists.items.isEmpty)
        try await key("\u{00a0}", code: 49, in: window)
        XCTAssertEqual(model.draft, "1.\u{00a0}"); XCTAssertEqual(markdown.lists.items.count, 1)
        model.draft = ""; try await settle(window)
        model.draft = "1.\u{00a0}"; try await settle(window)
        XCTAssertTrue(markdown.lists.items.isEmpty, "Restored source keeps the ASCII separator grammar")

        model.draft = ""; try await settle(window)
        try await type("- [X]", in: window); XCTAssertTrue(markdown.lists.items.isEmpty)
        try await type(" ", in: window)
        XCTAssertEqual(model.draft, "- [x] "); XCTAssertEqual(markdown.lists.items.first?.checked, true)
        editor.undoManager?.undo(); try await settle(window)
        XCTAssertEqual(model.draft, "- [X]"); XCTAssertTrue(markdown.lists.items.isEmpty, "Normalized source undo restores pending literal state")
        editor.undoManager?.redo(); try await settle(window)
        XCTAssertEqual(model.draft, "- [x] ")
        model.draft = ""; try await settle(window)
        try await type("- [X] ", in: window)
        try await key("\u{7f}", code: 51, in: window)
        XCTAssertEqual(model.draft, "- [X] "); XCTAssertTrue(markdown.lists.items.isEmpty)

        model.draft = ""; try await settle(window)
        try await type("* [x] ", in: window)
        XCTAssertEqual(model.draft, "- [x] "); XCTAssertEqual(markdown.lists.items.first?.checked, true)
        try await key("\u{7f}", code: 51, in: window)
        XCTAssertEqual(model.draft, "* [x] "); XCTAssertNil(markdown.lists.items.first?.checked); XCTAssertEqual(markdown.lists.items.count, 1)
    }

    @MainActor func testListBoundariesClipboardHelpersAndUnicodeKeepExactSource() async throws {
        let (window, model, editor, markdown) = try await chat(); defer { window.close() }
        model.draft = "- 🦀 café\n- next"; try await settle(window)
        let first = try XCTUnwrap(markdown.lists.items.first), second = try XCTUnwrap(markdown.lists.items.last)
        editor.setSelectedRange(NSRange(location: second.body.location, length: 0))
        try await key("\u{f702}", code: 123, modifiers: .shift, in: window)
        XCTAssertEqual(editor.selectedRange(), NSRange(location: second.prefix.location - 1, length: second.prefix.length + 1))
        let board = NSPasteboard(name: .init("native-list-test-\(UUID().uuidString)")); defer { board.releaseGlobally() }
        editor.setSelectedRange(first.body); XCTAssertTrue(editor.writeSelection(to: board, type: .string)); XCTAssertEqual(board.string(forType: .string), "🦀 café")
        editor.setSelectedRange(NSRange(location: first.body.location, length: model.draft.utf16.count - first.body.location))
        XCTAssertTrue(editor.writeSelection(to: board, type: .string)); XCTAssertEqual(board.string(forType: .string), "- 🦀 café\n- next")
        editor.setSelectedRange(NSRange(location: second.body.location, length: 0))
        try await key("\u{7f}", code: 51, in: window)
        XCTAssertEqual(model.draft, "- 🦀 café\n\nnext")
        editor.undoManager?.undo(); try await settle(window); XCTAssertEqual(model.draft, "- 🦀 café\n- next")

        model.draft = "- one\n- two"; try await settle(window)
        editor.insertText("[ ] task", replacementRange: NSRange(location: 2, length: 3)); try await settle(window)
        XCTAssertNil(markdown.lists.items.first?.checked)
        editor.setSelectedRange(NSRange(location: try XCTUnwrap(markdown.lists.items.last).body.location, length: 0))
        try await key("\u{7f}", code: 51, in: window)
        XCTAssertNil(markdown.lists.items.first?.checked, "Unrelated native boundary edits retain literal checkbox text inside an existing bullet")

        model.draft = "- a\n- "; try await settle(window)
        editor.setSelectedRange(NSRange(location: 6, length: 0))
        try await key("\r", code: 36, modifiers: .shift, in: window)
        XCTAssertEqual(model.draft, "- a\n")
        let layout = try XCTUnwrap(editor.layoutManager); layout.ensureLayout(for: try XCTUnwrap(editor.textContainer))
        XCTAssertEqual(layout.extraLineFragmentUsedRect.minX, 0, accuracy: 0.01)
        XCTAssertEqual(layout.extraLineFragmentUsedRect.height, 22.75, accuracy: 0.2)
        XCTAssertEqual((editor.typingAttributes[.paragraphStyle] as? NSParagraphStyle)?.firstLineHeadIndent, 0)

        model.draft = "- a\n\n"; try await settle(window)
        editor.setSelectedRange(NSRange(location: 5, length: 0)); try await type("# ", in: window)
        try await key("\u{7f}", code: 51, in: window)
        XCTAssertTrue(markdown.headings.isEmpty)
        layout.ensureLayout(for: try XCTUnwrap(editor.textContainer))
        XCTAssertEqual(line(5, layout: layout).minY - line(2, layout: layout).maxY, 10.4, accuracy: 0.2)
        editor.setSelectedRange(NSRange(location: 3, length: 0)); try await key("\r", code: 36, modifiers: .shift, in: window)
        XCTAssertFalse(markdown.headings.isEmpty, "Successful source list helpers reparse transient nodes throughout the draft")
    }

    @MainActor func testListIMEReplacementsRevealPrefixAndRestoreIndentOnlyAfterCommit() async throws {
        let (window, model, editor, markdown) = try await chat(); defer { window.close() }
        for marked in ["- 候", "- 候補"] {
            let replacement = editor.hasMarkedText() ? editor.markedRange() : NSRange(location: 0, length: 0)
            editor.setMarkedText(marked, selectedRange: NSRange(location: marked.utf16.count, length: 0), replacementRange: replacement)
            XCTAssertEqual(editor.string, marked); XCTAssertTrue(editor.hasMarkedText())
            XCTAssertEqual(editor.markedRange(), NSRange(location: 0, length: marked.utf16.count))
            XCTAssertEqual(editor.selectedRange(), NSRange(location: marked.utf16.count, length: 0))
            let layout = try XCTUnwrap(editor.layoutManager); layout.ensureLayout(for: try XCTUnwrap(editor.textContainer))
            XCTAssertGreaterThan(point(1, layout: layout).x - point(0, layout: layout).x, 0)
            XCTAssertEqual((editor.textStorage?.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)?.headIndent, 0)
        }
        editor.unmarkText(); try await settle(window)
        XCTAssertEqual(editor.string, "- 候補"); XCTAssertEqual(markdown.lists.items.count, 1)
        XCTAssertEqual((editor.textStorage?.attribute(.paragraphStyle, at: 2, effectiveRange: nil) as? NSParagraphStyle)?.headIndent, 20)
        model.draft = ""; try await settle(window)
        editor.setMarkedText("- ", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: 0, length: 0))
        editor.unmarkText(); try await settle(window)
        XCTAssertEqual(editor.string, "- "); XCTAssertTrue(markdown.lists.items.isEmpty, "An empty dash remains literal at the composition caret")
    }

    @MainActor func testVisibleCheckboxMouseClickPreservesOffscreenCaretViewportAndUndo() async throws {
        let (window, model, editor, _) = try await chat(); defer { window.close() }
        let source = "- [ ] visible\n" + String(repeating: "- [ ] another task\n", count: 6_000)
        model.draft = source; try await settle(window)
        let selection = NSRange(location: source.utf16.count, length: 0)
        let clip = try XCTUnwrap(editor.enclosingScrollView?.contentView)
        clip.scroll(to: .zero); try await settle(window)
        editor.setSelectedRange(selection); try await settle(window)
        XCTAssertEqual(clip.bounds.origin.y, 0, accuracy: 0.5, "An offscreen selection must not reveal itself")
        let checkbox = try XCTUnwrap(descendants(editor).compactMap { $0 as? NSButton }.first { $0.accessibilityIdentifier() == "composer-task-checkbox" && $0.tag == 3 })
        let origin = clip.bounds.origin, before = try XCTUnwrap(editor.layoutManager).firstUnlaidCharacterIndex()
        XCTAssertLessThan(before, source.utf16.count, "The offscreen draft must still have unlaid text before the click")
        let location = checkbox.convert(NSPoint(x: checkbox.bounds.midX, y: checkbox.bounds.midY), to: nil)
        let down = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: location, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        let up = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseUp, location: location, modifierFlags: [], timestamp: 0.1, windowNumber: window.windowNumber, context: nil, eventNumber: 2, clickCount: 1, pressure: 0))
        NSApp.postEvent(up, atStart: true); checkbox.mouseDown(with: down); try await settle(window)
        XCTAssertTrue(window.firstResponder === editor)
        XCTAssertEqual(editor.selectedRange(), selection)
        XCTAssertEqual(clip.bounds.origin.y, origin.y, accuracy: 0.5)
        XCTAssertTrue(model.draft.hasPrefix("- [x] visible"))
        XCTAssertEqual(editor.layoutManager?.firstUnlaidCharacterIndex(), before)
        XCTAssertLessThan(descendants(editor).filter { $0.accessibilityIdentifier() == "composer-task-checkbox" }.count, 30)
        editor.undoManager?.undo(); try await settle(window); XCTAssertEqual(model.draft, source)
        var elapsed: [Double] = []
        for _ in 0..<30 {
            let start = ProcessInfo.processInfo.systemUptime
            checkbox.performClick(nil)
            try await Task.sleep(for: .milliseconds(1)); window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded()
            elapsed.append((ProcessInfo.processInfo.systemUptime - start) * 1_000)
        }
        print("NATIVE_LIST_CHECKBOX items=6001 insert_through_layout_display_p95_ms=\(elapsed.sorted()[28]) included_yield_ms=1")
        XCTAssertLessThan(elapsed.sorted()[28], 50)
    }

    @MainActor func testCaptureNativeListsAndLargeDraftInsertionDeletion() async throws {
        let (window, model, editor, markdown) = try await chat(); defer { window.close() }
        let sample = "Polished native lists\n1. Keep **clear hierarchy** and `native input`\n002. Align marker widths without changing source\n   - Nested bullets wrap naturally with enough words to demonstrate the hanging body column, keeping every continuation aligned with the text above while the marker stays in its own quiet gutter\n     + A quiet nested shape\n- [ ] Review spacing and typography\n- [x] Keep checked text comfortable\n  - [ ] A nested task\n    1) Mixed nesting uses the right gutter\nFinish with the small details."
        var root = URL(fileURLWithPath: #filePath); for _ in 0..<5 { root.deleteLastPathComponent() }
        let directory = root.appendingPathComponent("out/hey-code-native/list-composer")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        model.draft = sample
        for (theme, appearance) in [("dark", NSAppearance.Name.darkAqua), ("light", .aqua)] {
            window.appearance = NSAppearance(named: appearance)
            for (position, caret) in [("top", 0), ("bottom", sample.utf16.count)] {
                try await settle(window); editor.setSelectedRange(NSRange(location: caret, length: 0)); editor.scrollRangeToVisible(editor.selectedRange()); try await settle(window)
                let surface = try XCTUnwrap(window.contentView?.superview), bitmap = try XCTUnwrap(surface.bitmapImageRepForCachingDisplay(in: surface.bounds))
                surface.cacheDisplay(in: surface.bounds, to: bitmap)
                try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: directory.appendingPathComponent("native-lists-\(theme)-\(position).png"))
            }
        }
        let words = String(repeating: "ordinary words ", count: 6_667)
        for (kind, source) in [("single-item", "- " + words + "\n- later"), ("many-items", String(repeating: "- ordinary words\n", count: 6_250)), ("inline-plain", String(repeating: "text **bold** ", count: 7_143))] {
            model.draft = source; try await settle(window)
            if kind == "single-item", let last = markdown.lists.items.last {
                editor.insertText(" ", replacementRange: NSRange(location: last.body.location, length: 0)); try await settle(window)
            }
            let caret = kind == "inline-plain" ? model.draft.utf16.count : 50_003
            editor.setSelectedRange(NSRange(location: caret, length: 0)); editor.scrollRangeToVisible(editor.selectedRange())
            var inserted: [Double] = [], deleted: [Double] = []
            for _ in 0..<40 {
                var start = ProcessInfo.processInfo.systemUptime
                editor.insertText("x", replacementRange: editor.selectedRange())
                try await Task.sleep(for: .milliseconds(1)); window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded()
                inserted.append((ProcessInfo.processInfo.systemUptime - start) * 1_000)
                let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "\u{7f}", charactersIgnoringModifiers: "\u{7f}", isARepeat: false, keyCode: 51))
                start = ProcessInfo.processInfo.systemUptime; window.sendEvent(event)
                try await Task.sleep(for: .milliseconds(1)); window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded()
                deleted.append((ProcessInfo.processInfo.systemUptime - start) * 1_000)
            }
            XCTAssertEqual(editor.selectedRange(), NSRange(location: caret, length: 0))
            XCTAssertLessThan(inserted.sorted()[37], 70); XCTAssertLessThan(deleted.sorted()[37], 70)
            print("NATIVE_LIST_TYPING kind=\(kind) characters=\(model.draft.utf16.count) insert_layout_display_p95_ms=\(inserted.sorted()[37]) delete_layout_display_p95_ms=\(deleted.sorted()[37]) included_yield_ms=1")
        }
    }

    @MainActor private func textView(width: CGFloat) -> (NSTextView, ComposerMarkdown) {
        _ = NSApplication.shared
        let editor = NSTextView(frame: NSRect(x: 0, y: 0, width: width, height: 1000))
        editor.font = .systemFont(ofSize: 14); editor.textContainerInset = .zero; editor.textContainer?.lineFragmentPadding = 0
        editor.textContainer?.widthTracksTextView = false; editor.textContainer?.containerSize = NSSize(width: width, height: .greatestFiniteMagnitude)
        let paragraph = NSMutableParagraphStyle(); paragraph.minimumLineHeight = 22.75; paragraph.maximumLineHeight = 22.75; paragraph.tabStops = []; paragraph.defaultTabInterval = ComposerMarkdown.plainTabInterval
        editor.defaultParagraphStyle = paragraph
        let markdown = ComposerMarkdown(); markdown.attach(to: editor)
        return (editor, markdown)
    }
    @MainActor private func point(_ index: Int, layout: NSLayoutManager) -> NSPoint {
        let glyph = layout.glyphIndexForCharacter(at: index), line = layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil), point = layout.location(forGlyphAt: glyph)
        return NSPoint(x: line.minX + point.x, y: line.minY + point.y)
    }
    @MainActor private func line(_ index: Int, layout: NSLayoutManager) -> NSRect { layout.lineFragmentUsedRect(forGlyphAt: layout.glyphIndexForCharacter(at: index), effectiveRange: nil) }
    @MainActor private func chat() async throws -> (NSWindow, ConversationModel, NSTextView, ComposerMarkdown) {
        _ = NSApplication.shared
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": [["id": "p", "title": "Project"]], "threads": [["id": "t", "projectId": "p", "title": "List polish", "provider": "codex"]]])
        let model = ConversationModel(store: store); await model.open("t"); model.actions.send = { _, _, _ in }
        let navigation = NavigationModel(store: store); await navigation.refresh(); navigation.selectedThreadID = "t"
        let window = HeyCodeWindow(navigation: navigation, conversation: model); window.makeKeyAndOrderFront(nil); try await settle(window)
        let editor = try XCTUnwrap(descendants(try XCTUnwrap(window.contentView)).compactMap { $0 as? NSTextView }.first { $0.accessibilityIdentifier() == "message-composer" })
        XCTAssertTrue(window.makeFirstResponder(editor))
        return (window, model, editor, try XCTUnwrap(editor.textStorage?.delegate as? ComposerMarkdown))
    }
    @MainActor private func type(_ text: String, in window: NSWindow) async throws {
        for character in text {
            let value = String(character)
            try await key(value, code: value == " " ? 49 : 0, in: window)
        }
    }
    @MainActor private func key(_ text: String, code: UInt16, modifiers: NSEvent.ModifierFlags = [], in window: NSWindow) async throws {
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
        window.sendEvent(event); try await settle(window)
    }
    @MainActor private func settle(_ window: NSWindow) async throws {
        try await Task.sleep(for: .milliseconds(100)); window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded()
    }
    @MainActor private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
}
