import AppKit
import XCTest
@testable import HeyCode

final class ComposerMarkdownTests: XCTestCase {
    @MainActor func testStylesKeepSourceAndRevealOnlySelectedSpan() throws {
        _ = NSApplication.shared
        let editor = NSTextView(frame: NSRect(x: 0, y: 0, width: 600, height: 200))
        let markdown = ComposerMarkdown(); markdown.attach(to: editor)
        let source = "**bold *nested*** ~~old~~ `a_b` plain"
        editor.string = source
        markdown.finishEditing()
        markdown.updateSelection(NSRange(location: source.utf16.count, length: 0), composing: false)
        let storage = try XCTUnwrap(editor.textStorage), layout = try XCTUnwrap(editor.layoutManager)
        XCTAssertEqual(storage.string, source)
        XCTAssertEqual(markdown.spans.map(\.mark), [.bold, .italic, .strike, .code])
        let nested = (source as NSString).range(of: "nested")
        let font = try XCTUnwrap(storage.attribute(.font, at: nested.location, effectiveRange: nil) as? NSFont)
        XCTAssertTrue(NSFontManager.shared.traits(of: font).contains([.boldFontMask, .italicFontMask]))
        func hidden(_ index: Int) -> Bool { layout.propertyForGlyph(at: layout.glyphIndexForCharacter(at: index)).contains(.null) }
        XCTAssertTrue(hidden(0)); XCTAssertTrue(hidden((source as NSString).range(of: "~~").location))
        markdown.updateSelection(nested, composing: false)
        XCTAssertFalse(hidden(0)); XCTAssertFalse(hidden(nested.location - 1))
        XCTAssertTrue(hidden((source as NSString).range(of: "~~").location))
        markdown.updateSelection(nested, composing: true)
        XCTAssertTrue(hidden((source as NSString).range(of: "~~").location), "Composition must not reflow unrelated formatting throughout a large draft")
        XCTAssertEqual(storage.string, source)
    }

    @MainActor func testIncrementalEditsMatchFreshParseAndLeaveEscapesPathsAndFencesLiteral() throws {
        _ = NSApplication.shared
        let editor = NSTextView(), markdown = ComposerMarkdown(); markdown.attach(to: editor)
        let fixtures = ["**bold**", "***both***", "a_file_name.swift", #"\*literal\* and **bold**"#,
                        "```swift\n**literal**\n```\n*italic*", "`**literal**`", "~~strike~~", "*a **b** c*", "__bold__ _italic_", "**unfinished", "   ```\n**code**\n```", "`unmatched **bold**"]
        for source in fixtures {
            editor.string = source
            for index in Set([0, 1, 2, source.utf16.count / 2, source.utf16.count]).sorted() {
                for insertion in ["x", " ", "*x_", "\\"] {
                    let storage = try XCTUnwrap(editor.textStorage)
                    storage.replaceCharacters(in: NSRange(location: index, length: 0), with: insertion)
                    let fresh = NSTextView(), reference = ComposerMarkdown(); reference.attach(to: fresh); fresh.string = editor.string
                    XCTAssertEqual(markdown.spans, reference.spans, "Incremental parse differs: \(editor.string)")
                    storage.replaceCharacters(in: NSRange(location: index, length: insertion.utf16.count), with: "")
                    XCTAssertEqual(storage.string, source)
                }
            }
        }
        editor.string = fixtures[4]
        XCTAssertEqual(markdown.spans.map(\.mark), [.italic])
        editor.string = fixtures[2]; XCTAssertTrue(markdown.spans.isEmpty)
    }

    @MainActor func testHiddenGlyphHitTestingDoesNotCreateInvisibleCaretStops() throws {
        _ = NSApplication.shared
        let editor = NSTextView(frame: NSRect(x: 0, y: 0, width: 600, height: 200))
        editor.font = .systemFont(ofSize: 14); editor.textContainerInset = .zero; editor.textContainer?.lineFragmentPadding = 0
        let markdown = ComposerMarkdown(); markdown.attach(to: editor)
        for word in ["bold", "🦀", "café", "a\u{301}", "עברית"] {
            editor.string = "**\(word)** rest"
            markdown.finishEditing()
            markdown.updateSelection(NSRange(location: editor.string.utf16.count, length: 0), composing: false)
            let layout = try XCTUnwrap(editor.layoutManager), container = try XCTUnwrap(editor.textContainer)
            layout.ensureLayout(for: container)
            let body = NSRange(location: 2, length: word.utf16.count)
            let start = layout.location(forGlyphAt: layout.glyphIndexForCharacter(at: 0)).x
            let end = layout.location(forGlyphAt: layout.glyphIndexForCharacter(at: NSMaxRange(body))).x
            let rect = NSRect(x: min(start, end), y: 0, width: abs(end - start), height: 17)
            for x in stride(from: rect.minX + 0.1, through: rect.maxX - 0.1, by: 0.5) {
                var fraction: CGFloat = 0
                let index = layout.characterIndex(for: NSPoint(x: x, y: rect.midY), in: container, fractionOfDistanceBetweenInsertionPoints: &fraction)
                XCTAssertGreaterThanOrEqual(index, body.location, word)
                XCTAssertLessThanOrEqual(index, NSMaxRange(body), "Click must not land inside a hidden marker: \(word)")
            }
            let opening = layout.boundingRect(forGlyphRange: layout.glyphRange(forCharacterRange: NSRange(location: 0, length: 2), actualCharacterRange: nil), in: container)
            XCTAssertEqual(opening.width, 0, accuracy: 0.01, "Hidden markers must leave no gap")
        }
    }

    @MainActor func testRevealInvalidatesCachedCaretAndHitTestPositions() throws {
        _ = NSApplication.shared
        let editor = NSTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 100))
        editor.textContainerInset = .zero; editor.textContainer?.lineFragmentPadding = 0
        let markdown = ComposerMarkdown(); markdown.attach(to: editor)
        editor.string = "before `code` after"; markdown.finishEditing()
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 400, height: 100), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = editor; window.orderFront(nil); defer { window.close() }
        let layout = try XCTUnwrap(editor.layoutManager), container = try XCTUnwrap(editor.textContainer)
        for selection in [0, 10, 0, 10] {
            markdown.updateSelection(NSRange(location: selection, length: 0), composing: false)
            layout.ensureLayout(for: container)
            let glyph = layout.glyphIndexForCharacter(at: 10), position = layout.location(forGlyphAt: glyph)
            let point = window.convertPoint(toScreen: editor.convert(NSPoint(x: position.x, y: 0), to: nil))
            let caret = editor.firstRect(forCharacterRange: NSRange(location: 10, length: 0), actualRange: nil)
            XCTAssertEqual(caret.minX, point.x, accuracy: 0.01, "Showing or hiding syntax must invalidate cached insertion points")
            var fraction: CGFloat = 0
            XCTAssertEqual(layout.characterIndex(for: NSPoint(x: position.x + 0.1, y: 8), in: container, fractionOfDistanceBetweenInsertionPoints: &fraction), 10)
        }
    }

    @MainActor func testMixedUnicodeEditsAlwaysMatchFreshParsing() throws {
        _ = NSApplication.shared
        let editor = NSTextView(), markdown = ComposerMarkdown(); markdown.attach(to: editor)
        editor.string = "before **bold** and `code`\npath_file.swift λ🦀\n"
        var random: UInt32 = 728_419
        func next() -> Int { random = random &* 1_664_525 &+ 1_013_904_223; return Int(random) }
        let insertions = ["x", " ", "*", "**", "_", "__", "~~", "`", "\\", "\n", "\n\n", "λ", "🦀", "e\u{301}", "```"]
        for step in 0..<300 {
            let source = editor.string
            let offsets = source.indices.map { $0.utf16Offset(in: source) } + [source.utf16.count]
            let first = next() % offsets.count
            let count = step % 3 == 0 ? 0 : min(offsets.count - first - 1, 1 + next() % 3)
            let range = NSRange(location: offsets[first], length: offsets[first + count] - offsets[first])
            let insertion = step % 4 == 0 ? "" : insertions[next() % insertions.count]
            let expected = (source as NSString).replacingCharacters(in: range, with: insertion)
            editor.textStorage?.replaceCharacters(in: range, with: insertion); markdown.finishEditing()
            let fresh = NSTextView(), reference = ComposerMarkdown(); reference.attach(to: fresh); fresh.string = expected
            XCTAssertEqual(editor.string, expected, "Source changed during mixed edit \(step)")
            XCTAssertEqual(markdown.spans, reference.spans, "Stale formatting after mixed edit \(step): \(expected)")
        }
    }

    @MainActor func testInlineCodePaddingKeepsSourceHitTestingAndLineHeight() throws {
        _ = NSApplication.shared
        let editor = NSTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        editor.textContainerInset = .zero; editor.textContainer?.lineFragmentPadding = 0
        let paragraph = NSMutableParagraphStyle(); paragraph.minimumLineHeight = 22.75; paragraph.maximumLineHeight = 22.75
        editor.typingAttributes = [.font: NSFont.systemFont(ofSize: 14), .paragraphStyle: paragraph, .baselineOffset: 3]
        let markdown = ComposerMarkdown(); markdown.attach(to: editor)
        editor.string = "before `swift λ🦀 test` after"; markdown.finishEditing()
        let source = editor.string, span = try XCTUnwrap(markdown.spans.first)
        let layout = try XCTUnwrap(editor.layoutManager), container = try XCTUnwrap(editor.textContainer)
        let font = try XCTUnwrap(editor.textStorage?.attribute(.font, at: span.body.location, effectiveRange: nil) as? NSFont)
        for active in [false, true, false] {
            markdown.updateSelection(NSRange(location: active ? span.body.location + 2 : 0, length: 0), composing: false)
            layout.ensureLayout(for: container)
            for marker in [span.opening, span.closing] {
                let glyph = layout.glyphIndexForCharacter(at: marker.location)
                XCTAssertTrue(layout.propertyForGlyph(at: glyph).contains(.controlCharacter))
                let x = layout.location(forGlyphAt: glyph).x, next = layout.location(forGlyphAt: glyph + 1).x
                XCTAssertEqual(next - x, 3.22 + (active ? ("`" as NSString).size(withAttributes: [.font: font]).width : 0), accuracy: 0.01)
                if !active {
                    for fraction in [0.1, 0.9] {
                        let hit = layout.characterIndex(for: NSPoint(x: x + (next - x) * fraction, y: 10), in: container, fractionOfDistanceBetweenInsertionPoints: nil)
                        XCTAssertEqual(hit, marker == span.opening ? span.body.location : NSMaxRange(span.body), "Code padding must lead to its body, without an invisible syntax caret stop")
                    }
                }
            }
            XCTAssertNil(editor.textStorage?.attribute(.backgroundColor, at: span.body.location, effectiveRange: nil), "Code uses the padded rounded background, not a rectangular glyph background")
            XCTAssertEqual(editor.string, source)
        }
        container.widthTracksTextView = false
        for width: CGFloat in [45, 60, 90, 120, 400] {
            container.containerSize = NSSize(width: width, height: 300)
            layout.ensureLayout(for: container)
            layout.enumerateLineFragments(forGlyphRange: NSRange(location: 0, length: layout.numberOfGlyphs)) { rect, _, _, _, _ in
                XCTAssertEqual(rect.height, 22.75, accuracy: 0.01, "Code padding must not increase the reference line height")
            }
            let bitmap = try XCTUnwrap(editor.bitmapImageRepForCachingDisplay(in: editor.bounds))
            editor.cacheDisplay(in: editor.bounds, to: bitmap)
            XCTAssertEqual(editor.string, source)
        }
    }

    @MainActor func testCodeLayoutKeepsNativeTabsControlsAndBidirectionalText() throws {
        _ = NSApplication.shared
        let prefix = "one\ttwo\nthree\u{2028}four\u{000B}five\u{200B}six\n"
        func editor() -> NSTextView {
            let view = NSTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
            view.textContainerInset = .zero; view.textContainer?.lineFragmentPadding = 0
            let paragraph = NSMutableParagraphStyle(); paragraph.minimumLineHeight = 22.75; paragraph.maximumLineHeight = 22.75
            paragraph.tabStops = []; paragraph.defaultTabInterval = ComposerMarkdown.plainTabInterval
            view.typingAttributes = [.font: NSFont.systemFont(ofSize: 14), .paragraphStyle: paragraph, .baselineOffset: 3]
            return view
        }
        let rich = editor(), stock = editor(), markdown = ComposerMarkdown(); markdown.attach(to: rich)
        for suffix in ["before `code` after", "לפני `קוד` אחרי", "قبل `swift λ🦀` بعد"] {
            let source = prefix + suffix
            rich.string = source; markdown.finishEditing(); stock.string = source
            let layout = try XCTUnwrap(rich.layoutManager), native = try XCTUnwrap(stock.layoutManager)
            let container = try XCTUnwrap(rich.textContainer)
            native.ensureLayout(for: try XCTUnwrap(stock.textContainer))
            for selection in [0, try XCTUnwrap(markdown.spans.first).body.location] {
                markdown.updateSelection(NSRange(location: selection, length: 0), composing: false)
                layout.ensureLayout(for: container)
                for index in 0..<prefix.utf16.count {
                    let glyph = layout.glyphIndexForCharacter(at: index), control = native.glyphIndexForCharacter(at: index)
                    XCTAssertEqual(layout.location(forGlyphAt: glyph), native.location(forGlyphAt: control), "Tabs and control glyphs must keep native spacing")
                    XCTAssertEqual(layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil), native.lineFragmentRect(forGlyphAt: control, effectiveRange: nil))
                }
                for y in stride(from: CGFloat(0), through: layout.usedRect(for: container).maxY, by: 10) {
                    for x in stride(from: CGFloat(0), through: CGFloat(400), by: 10) {
                        let hit = layout.characterIndex(for: NSPoint(x: x, y: y), in: container, fractionOfDistanceBetweenInsertionPoints: nil)
                        XCTAssertTrue((0...source.utf16.count).contains(hit), "Bidirectional hit testing must keep source offsets valid")
                    }
                }
                let bitmap = try XCTUnwrap(rich.bitmapImageRepForCachingDisplay(in: rich.bounds))
                rich.cacheDisplay(in: rich.bounds, to: bitmap)
                XCTAssertEqual(rich.string, source)
            }
        }
    }

    @MainActor func testNativeShortcutsCopyUndoCompositionAndMouseSelection() async throws {
        let fixture = try await makeEditor(); defer { fixture.window.close() }
        let (window, model, editor) = fixture
        func settle() async throws { try await Task.sleep(for: .milliseconds(60)); window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded() }
        func shortcut(_ key: String, shift: Bool = false) throws {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: shift ? [.command, .shift] : .command, timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: 0))
            XCTAssertTrue(window.performKeyEquivalent(with: event))
        }
        for (key, delimiter, shift) in [("b", "**", false), ("i", "*", false), ("e", "`", false), ("s", "~~", true)] {
            model.draft = "Keep λ🦀 café ready"; try await settle()
            let selected = (editor.string as NSString).range(of: "λ🦀 café")
            editor.setSelectedRange(selected)
            try shortcut(key, shift: shift); try await settle()
            XCTAssertEqual(model.draft, "Keep \(delimiter)λ🦀 café\(delimiter) ready")
            XCTAssertEqual(editor.selectedRange(), NSRange(location: selected.location + delimiter.utf16.count, length: selected.length))
            let pasteboard = NSPasteboard.withUniqueName(); defer { pasteboard.releaseGlobally() }
            XCTAssertTrue(editor.writeSelection(to: pasteboard, type: .string))
            XCTAssertEqual(pasteboard.string(forType: .string), delimiter + "λ🦀 café" + delimiter)
            _ = editor.tryToPerform(Selector("undo:"), with: nil); try await settle()
            XCTAssertEqual(model.draft, "Keep λ🦀 café ready"); XCTAssertEqual(editor.selectedRange(), selected)
            _ = editor.tryToPerform(Selector("redo:"), with: nil); try await settle()
            XCTAssertEqual(model.draft, "Keep \(delimiter)λ🦀 café\(delimiter) ready")
            try shortcut(key, shift: shift); try await settle()
            XCTAssertEqual(model.draft, "Keep λ🦀 café ready")
            model.draft = ""; try await settle(); editor.setSelectedRange(NSRange(location: 0, length: 0))
            try shortcut(key, shift: shift)
            var typed = ""
            for character in ["b", "o", "λ", "🦀"] {
                editor.insertText(character, replacementRange: editor.selectedRange()); typed += character
                XCTAssertEqual(editor.string, delimiter + typed + delimiter)
                XCTAssertEqual(editor.selectedRange(), NSRange(location: delimiter.utf16.count + typed.utf16.count, length: 0), "Styling a new span must not move typing past its closing marker")
            }
        }
        model.draft = "**bold** rest"; try await settle()
        editor.setSelectedRange(NSRange(location: editor.string.utf16.count, length: 0))
        try await settle()
        let layout = try XCTUnwrap(editor.layoutManager), container = try XCTUnwrap(editor.textContainer)
        layout.ensureLayout(for: container)
        let glyph = layout.glyphIndexForCharacter(at: 5)
        let rect = layout.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: container)
        let local = NSPoint(x: rect.minX + rect.width * 0.8 + editor.textContainerOrigin.x, y: rect.midY + editor.textContainerOrigin.y)
        let point = editor.convert(local, to: nil)
        XCTAssertEqual(editor.characterIndexForInsertion(at: local), 6)
        func mouse(_ type: NSEvent.EventType, at location: NSPoint? = nil) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: location ?? point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1))
        }
        let content = try XCTUnwrap(window.contentView), parent = try XCTUnwrap(content.superview)
        XCTAssertTrue(content.hitTest(parent.convert(local, from: editor)) === editor)
        // The XCTest process cannot activate a key window here; even a stock NSTextView ignores
        // window.sendEvent. Exercise the actual AppKit mouse tracker after verifying ancestor hit testing.
        NSApp.postEvent(try mouse(.leftMouseUp), atStart: true); editor.mouseDown(with: try mouse(.leftMouseDown))
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 6, length: 0), "Clicking the last visible letter must place the caret before its source delimiter")
        editor.setSelectedRange(NSRange(location: editor.string.utf16.count, length: 0)); layout.ensureLayout(for: container)
        let first = layout.boundingRect(forGlyphRange: NSRange(location: layout.glyphIndexForCharacter(at: 2), length: 1), in: container)
        let dragStart = editor.convert(NSPoint(x: first.minX + first.width * 0.2 + editor.textContainerOrigin.x, y: first.midY + editor.textContainerOrigin.y), to: nil)
        NSApp.postEvent(try mouse(.leftMouseUp), atStart: true)
        NSApp.postEvent(try mouse(.leftMouseDragged), atStart: true)
        editor.mouseDown(with: try mouse(.leftMouseDown, at: dragStart))
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 2, length: 4), "Dragging across collapsed syntax must keep native source selection stable")
        editor.setSelectedRange(NSRange(location: 6, length: 0))
        editor.insertText("!", replacementRange: editor.selectedRange()); try await settle()
        XCTAssertEqual(model.draft, "**bold!** rest")
        editor.setMarkedText("候", selectedRange: NSRange(location: 1, length: 0), replacementRange: editor.selectedRange())
        let composing = editor.string
        try shortcut("b"); XCTAssertEqual(editor.string, composing)
        editor.insertText("選", replacementRange: NSRange(location: NSNotFound, length: 0)); try await settle()
        XCTAssertFalse(editor.hasMarkedText()); XCTAssertEqual(model.draft, "**bold!選** rest")
        var sent: String?
        model.actions.send = { _, text, _ in sent = text }
        let send = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
        editor.keyDown(with: send); try await settle()
        XCTAssertEqual(sent, "**bold!選** rest", "Sending uses the unchanged Markdown source")
    }

    @MainActor func testFormattingAtCaretAndPartialSelectionPreservesMarkdown() throws {
        _ = NSApplication.shared
        let editor = NSTextView(), markdown = ComposerMarkdown(); markdown.attach(to: editor)
        editor.string = "**abcd**"
        var edit = try XCTUnwrap(markdown.toggle(.bold, in: editor.string as NSString, selection: NSRange(location: 3, length: 2)))
        XCTAssertEqual(edit.text, "**a**bc**d**")
        XCTAssertEqual(edit.selection, NSRange(location: 5, length: 2))
        edit = try XCTUnwrap(markdown.toggle(.bold, in: editor.string as NSString, selection: NSRange(location: 4, length: 0)))
        XCTAssertEqual(edit.text, "**ab****cd**"); XCTAssertEqual(edit.selection.location, 6)
        editor.string = edit.text
        let back = try XCTUnwrap(markdown.toggle(.bold, in: editor.string as NSString, selection: edit.selection))
        XCTAssertEqual((editor.string as NSString).replacingCharacters(in: back.range, with: back.text), "**abcd**")
        for (source, mark, selection, expected) in [("__abcdef__", ComposerMarkdown.Mark.bold, NSRange(location: 4, length: 2), "**ab**cd**ef**"), ("_abcdef_", .italic, NSRange(location: 3, length: 2), "*ab*cd*ef*")] {
            editor.string = source
            let edit = try XCTUnwrap(markdown.toggle(mark, in: source as NSString, selection: selection))
            XCTAssertEqual(edit.text, expected)
            editor.string = edit.text
            XCTAssertEqual(markdown.spans.map(\.mark), [mark, mark])
        }
        editor.string = "  hello \t"
        let trimmed = try XCTUnwrap(markdown.toggle(.bold, in: editor.string as NSString, selection: NSRange(location: 0, length: editor.string.utf16.count)))
        XCTAssertEqual((editor.string as NSString).replacingCharacters(in: trimmed.range, with: trimmed.text), "  **hello** \t")
        for (source, mark) in [("**word**", ComposerMarkdown.Mark.bold), ("_word_", .italic), ("`word`", .code), ("~~word~~", .strike)] {
            editor.string = source
            let edit = try XCTUnwrap(markdown.toggle(mark, in: source as NSString, selection: NSRange(location: 0, length: source.utf16.count)))
            XCTAssertEqual(edit.text, "word", "Select All and toggle must remove the existing style")
        }
        editor.string = "a`b"
        XCTAssertNil(markdown.toggle(.code, in: editor.string as NSString, selection: NSRange(location: 0, length: 3)))
        editor.string = "``literal``"
        XCTAssertTrue(markdown.spans.isEmpty, "Unsupported delimiter widths remain exact literal source")
    }

    @MainActor func testHundredThousandCharacterFormattedAndSingleLineTyping() async throws {
        let fixture = try await makeEditor(); defer { fixture.window.close() }
        let (window, model, editor) = fixture
        for (name, pattern, caret) in [("formatted", "**bold** *italic* ~~old~~ `code` and words\n", 100_000), ("formatted-middle", "**bold** *italic* ~~old~~ `code` and words\n", 50_003), ("single-line", "ordinary words ", 100_000), ("literal-middle", "ordinary words ", 50_003)] {
            let source = String(String(repeating: pattern, count: 100_000 / pattern.count + 1).prefix(100_000))
            model.draft = source; try await Task.sleep(for: .milliseconds(100))
            editor.setSelectedRange(NSRange(location: caret, length: 0)); editor.scrollRangeToVisible(editor.selectedRange())
            var timings: [Double] = [], displayed: [Double] = []
            for index in 0..<100 {
                let start = ProcessInfo.processInfo.systemUptime
                editor.insertText(index % 10 == 0 ? " " : "x", replacementRange: editor.selectedRange())
                timings.append((ProcessInfo.processInfo.systemUptime - start) * 1_000)
                try await Task.sleep(for: .milliseconds(1))
                window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded()
                displayed.append((ProcessInfo.processInfo.systemUptime - start) * 1_000)
            }
            XCTAssertEqual(model.draft.utf16.count, 100_100)
            XCTAssertEqual(editor.selectedRange(), NSRange(location: caret + 100, length: 0))
            print("NATIVE_RICH_TYPING kind=\(name) characters=100000 dispatch_p95_ms=\(timings.sorted()[94]) layout_display_p95_ms=\(displayed.sorted()[94]) includes_gpu=false")
            XCTAssertLessThan(timings.sorted()[94], 50, "Formatting must not block interactive typing")
        }
    }

    @MainActor func testCaptureNativeRichComposer() async throws {
        let fixture = try await makeEditor(); defer { fixture.window.close() }
        let (window, model, editor) = fixture
        window.setContentSize(NSSize(width: 1260, height: 880))
        model.draft = "Give the **native input** a little more care.\nKeep *quiet details* readable, ~~old ideas~~ editable, and `swift test` close at hand.\n\nA long conversation should feel just as quick as a new one."
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { root.deleteLastPathComponent() }
        let directory = root.appendingPathComponent("out/hey-code-native/rich-composer")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for (name, appearance) in [("dark", NSAppearance.Name.darkAqua), ("light", .aqua)] {
            window.appearance = NSAppearance(named: appearance)
            for (state, cursor) in [("resting", model.draft.utf16.count), ("editing", (model.draft as NSString).range(of: "native").location + 3), ("code-editing", (model.draft as NSString).range(of: "swift").location + 3)] {
                try await Task.sleep(for: .milliseconds(120))
                editor.setSelectedRange(NSRange(location: cursor, length: 0))
                try await Task.sleep(for: .milliseconds(80))
                let view = try XCTUnwrap(window.contentView?.superview)
                view.layoutSubtreeIfNeeded(); window.displayIfNeeded()
                let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                view.cacheDisplay(in: view.bounds, to: bitmap)
                try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: directory.appendingPathComponent("native-rich-\(name)-\(state).png"))
            }
        }
    }

    @MainActor func testLiteralMiddleAgainstStockTextLayout() async throws {
        let fixture = try await makeEditor(); defer { fixture.window.close() }
        let (window, model, editor) = fixture
        let storage = try XCTUnwrap(editor.textStorage), container = try XCTUnwrap(editor.textContainer)
        let formatter = storage.delegate, richLayout = try XCTUnwrap(editor.layoutManager)
        let source = String(String(repeating: "ordinary words ", count: 6_667).prefix(100_000))
        var results: [Double] = []
        for enabled in [true, false, true] {
            storage.delegate = enabled ? formatter : nil
            let layout = enabled ? richLayout : NSLayoutManager()
            layout.allowsNonContiguousLayout = true
            if editor.layoutManager !== layout { container.replaceLayoutManager(layout) }
            model.draft = source; try await Task.sleep(for: .milliseconds(100))
            editor.setSelectedRange(NSRange(location: 50_003, length: 0)); editor.scrollRangeToVisible(editor.selectedRange())
            window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded()
            var dispatch: [Double] = [], display: [Double] = []
            for _ in 0..<60 {
                let start = ProcessInfo.processInfo.systemUptime
                editor.insertText("x", replacementRange: editor.selectedRange())
                dispatch.append((ProcessInfo.processInfo.systemUptime - start) * 1_000)
                try await Task.sleep(for: .milliseconds(1))
                window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded()
                display.append((ProcessInfo.processInfo.systemUptime - start) * 1_000)
            }
            XCTAssertEqual(editor.string.utf16.count, 100_060)
            XCTAssertEqual(editor.selectedRange(), NSRange(location: 50_063, length: 0))
            let p95 = dispatch.sorted()[56]; results.append(p95)
            print("NATIVE_LITERAL_BASELINE formatter=\(enabled) dispatch_p95_ms=\(p95) layout_display_p95_ms=\(display.sorted()[56])")
        }
        XCTAssertLessThan(results[2], results[1] * 1.4 + 3, "A literal draft must not pay for a second formatting reflow")
    }

    @MainActor private func makeEditor() async throws -> (window: NSWindow, model: ConversationModel, editor: NSTextView) {
        _ = NSApplication.shared
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": [["id": "p", "title": "Project"]], "threads": [["id": "t", "projectId": "p", "title": "Chat", "provider": "codex"]]])
        let navigation = NavigationModel(store: store), model = ConversationModel(store: store)
        model.actions.send = { _, _, _ in }; await navigation.refresh(); await model.open("t")
        let window = HeyCodeWindow(navigation: navigation, conversation: model)
        window.makeKeyAndOrderFront(nil); try await Task.sleep(for: .milliseconds(150))
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        let editor = try XCTUnwrap(descendants(try XCTUnwrap(window.contentView)).compactMap { $0 as? NSTextView }.first { $0.accessibilityIdentifier() == "message-composer" })
        XCTAssertTrue(window.makeFirstResponder(editor))
        return (window, model, editor)
    }
}
