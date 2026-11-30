import AppKit
import SwiftUI
import XCTest
@testable import HeyCode

final class ComposerHeadingTests: XCTestCase {
    @MainActor func testHeadingLevelsHidePrefixesAndScaleInlineMarksWithoutChangingSource() throws {
        let (editor, markdown) = textView()
        let source = "# One\n## Two\n### Three\n#### Four\n##### Five\n###### Six"
        editor.string = source; markdown.finishEditing()
        XCTAssertEqual(markdown.headings.map(\.level), [1, 2, 3, 4, 5, 6])
        let storage = try XCTUnwrap(editor.textStorage), layout = try XCTUnwrap(editor.layoutManager)
        for heading in markdown.headings {
            markdown.updateSelection(NSRange(location: heading.body.location, length: 0), composing: false)
            let font = try XCTUnwrap(storage.attribute(.font, at: heading.body.location, effectiveRange: nil) as? NSFont)
            let paragraph = try XCTUnwrap(storage.attribute(.paragraphStyle, at: heading.body.location, effectiveRange: nil) as? NSParagraphStyle)
            XCTAssertEqual(font.pointSize, [20, 18, 16, 14, 14, 14][heading.level - 1])
            XCTAssertEqual(font.fontName, NSFont.systemFont(ofSize: font.pointSize, weight: .semibold).fontName)
            XCTAssertEqual(paragraph.minimumLineHeight, font.pointSize * 1.3, accuracy: 0.001)
            XCTAssertEqual(paragraph.maximumLineHeight, paragraph.minimumLineHeight)
            XCTAssertEqual(paragraph.paragraphSpacingBefore, heading.level == 1 ? 0 : 20)
            XCTAssertEqual(paragraph.paragraphSpacing, 0, "Adjacent heading margins collapse; the final heading has no bottom margin")
            XCTAssertEqual(paragraph.defaultTabInterval, (" " as NSString).size(withAttributes: [.font: font]).width * 4 + 0.04, accuracy: 0.001)
            layout.ensureLayout(for: try XCTUnwrap(editor.textContainer))
            XCTAssertEqual(layout.location(forGlyphAt: layout.glyphIndexForCharacter(at: heading.body.location)).x, 0, accuracy: 0.001, "Hidden heading syntax reserves no horizontal space")
            XCTAssertEqual(layout.lineFragmentUsedRect(forGlyphAt: layout.glyphIndexForCharacter(at: heading.body.location), effectiveRange: nil).height, heading.lineHeight, accuracy: 0.001)
        }
        XCTAssertEqual(editor.string, source)
        let muted = try XCTUnwrap(storage.attribute(.foregroundColor, at: markdown.headings[5].body.location, effectiveRange: nil) as? NSColor)
        XCTAssertEqual(muted, CodeColor.mutedText)

        for (prefix, size) in [("#", CGFloat(20)), ("##", 18), ("###", 16), ("####", 14)] {
            editor.string = "\(prefix) **Bold** *italic* `code` ~~old~~"; markdown.finishEditing()
            let body = editor.string as NSString
            let bold = try XCTUnwrap(storage.attribute(.font, at: body.range(of: "Bold").location, effectiveRange: nil) as? NSFont)
            let italic = try XCTUnwrap(storage.attribute(.font, at: body.range(of: "italic").location, effectiveRange: nil) as? NSFont)
            let code = try XCTUnwrap(storage.attribute(.font, at: body.range(of: "code").location, effectiveRange: nil) as? NSFont)
            XCTAssertEqual(bold.pointSize, size); XCTAssertTrue(NSFontManager.shared.traits(of: bold).contains(.boldFontMask))
            XCTAssertEqual(bold.fontName, NSFont.systemFont(ofSize: size, weight: .black).fontName, "CSS bolder on a600 heading resolves to900")
            XCTAssertEqual(italic.pointSize, size); XCTAssertTrue(NSFontManager.shared.traits(of: italic).contains(.italicFontMask))
            XCTAssertEqual(code.pointSize, size * 0.92, accuracy: 0.001)
            XCTAssertEqual(code.fontName, NSFont.monospacedSystemFont(ofSize: size * 0.92, weight: .semibold).fontName)
        }
    }

    @MainActor func testIncrementalHeadingEditsMatchFreshParsingOutsideFencesAndEscapes() throws {
        let (editor, markdown) = textView()
        let fixtures = ["# Heading", "## \t🦀 café\nplain\n### Next", "# \ntext", "plain\n# Header\n", "```swift\n# literal\n```\n## Header",
                        " # indented\n####### seven\n\\# escaped\n#no-space\n- # list\n> # quote", "# **bold** and `code`\n## second"]
        for source in fixtures {
            editor.string = source; markdown.finishEditing()
            for index in Set([0, 1, 2, source.utf16.count / 2, source.utf16.count]) where index <= source.utf16.count {
                for insertion in ["x", " ", "# ", "\n", "*", "\\"] {
                    if insertion == " ", markdown.headings.contains(where: { $0.body.location == index }) { continue }
                    let storage = try XCTUnwrap(editor.textStorage)
                    storage.replaceCharacters(in: NSRange(location: index, length: 0), with: insertion); markdown.finishEditing()
                    let (fresh, reference) = textView(); fresh.string = editor.string; reference.finishEditing()
                    XCTAssertEqual(markdown.headings, reference.headings, editor.string)
                    XCTAssertEqual(markdown.spans, reference.spans, editor.string)
                    for character in 0..<storage.length {
                        let actual = storage.attribute(.font, at: character, effectiveRange: nil) as? NSFont
                        let expected = fresh.textStorage?.attribute(.font, at: character, effectiveRange: nil) as? NSFont
                        XCTAssertEqual(actual, expected, "Attribute mismatch at \(character): \(editor.string)")
                    }
                    storage.replaceCharacters(in: NSRange(location: index, length: insertion.utf16.count), with: ""); markdown.finishEditing()
                    XCTAssertEqual(editor.string, source)
                }
            }
        }
        editor.string = fixtures[5]; markdown.finishEditing(); XCTAssertTrue(markdown.headings.isEmpty)

        editor.string = "# Title"; markdown.finishEditing()
        editor.textStorage?.replaceCharacters(in: NSRange(location: 2, length: 0), with: " "); markdown.finishEditing()
        XCTAssertEqual(markdown.headings.first?.prefix, NSRange(location: 0, length: 2))
        editor.textStorage?.replaceCharacters(in: NSRange(location: 3, length: 0), with: "*"); markdown.finishEditing()
        XCTAssertEqual(markdown.headings.first?.prefix, NSRange(location: 0, length: 2), "Typing inline syntax preserves a leading space in the existing heading body")
        editor.string = "# Title rest"; markdown.finishEditing()
        editor.textStorage?.replaceCharacters(in: NSRange(location: 2, length: 5), with: ""); markdown.finishEditing()
        editor.textStorage?.replaceCharacters(in: NSRange(location: 3, length: 0), with: "*"); markdown.finishEditing()
        XCTAssertEqual(markdown.headings.first?.prefix, NSRange(location: 0, length: 2), "Deleting body text preserves a newly exposed leading space")
    }

    @MainActor func testHeadingMarginsAndLiteralUndoInvalidateAdjacentParagraphs() throws {
        let (editor, markdown) = textView()
        let storage = try XCTUnwrap(editor.textStorage)
        func paragraph(_ index: Int) throws -> NSParagraphStyle { try XCTUnwrap(storage.attribute(.paragraphStyle, at: index, effectiveRange: nil) as? NSParagraphStyle) }
        editor.string = "# One\n## "; markdown.finishEditing()
        let layout = try XCTUnwrap(editor.layoutManager), container = try XCTUnwrap(editor.textContainer)
        func secondLineTop() -> CGFloat {
            layout.ensureLayout(for: container)
            return layout.lineFragmentUsedRect(forGlyphAt: layout.glyphIndexForCharacter(at: 6), effectiveRange: nil).minY
        }
        XCTAssertEqual(try paragraph(2).paragraphSpacing, 0)
        let headingTop = secondLineTop()
        markdown.setHeadingLiteral(at: 6, true)
        XCTAssertEqual(try paragraph(2).paragraphSpacing, 8)
        XCTAssertEqual(headingTop - secondLineTop(), 12, accuracy: 0.75, "Heading→heading20px becomes heading→paragraph8px")
        XCTAssertEqual((storage.attribute(.font, at: 6, effectiveRange: nil) as? NSFont)?.pointSize, 14)
        markdown.setHeadingLiteral(at: 6, false)
        XCTAssertEqual(try paragraph(2).paragraphSpacing, 0)
        XCTAssertEqual(secondLineTop(), headingTop, accuracy: 0.75)
        markdown.resetHeadingInput()

        editor.string = "# One"; markdown.finishEditing()
        XCTAssertEqual(try paragraph(2).paragraphSpacingBefore, 0); XCTAssertEqual(try paragraph(2).paragraphSpacing, 0)
        storage.replaceCharacters(in: NSRange(location: 0, length: 0), with: "\n"); markdown.finishEditing()
        XCTAssertEqual(try paragraph(3).paragraphSpacingBefore, 20)
        storage.replaceCharacters(in: NSRange(location: storage.length, length: 0), with: "\n"); markdown.finishEditing()
        XCTAssertEqual(try paragraph(3).paragraphSpacing, 8)
        storage.replaceCharacters(in: NSRange(location: 0, length: 1), with: ""); markdown.finishEditing()
        XCTAssertEqual(try paragraph(2).paragraphSpacingBefore, 0)

        for source in ["# One\n```swift\nvalue\n```", "```swift\nvalue\n```\n# One"] {
            editor.string = source; markdown.finishEditing()
            let heading = try XCTUnwrap(markdown.headings.first), block = try XCTUnwrap(markdown.codeBlocks.first)
            let layout = try XCTUnwrap(editor.layoutManager), container = try XCTUnwrap(editor.textContainer)
            layout.ensureLayout(for: container)
            func line(_ index: Int) -> NSRect { layout.lineFragmentRect(forGlyphAt: layout.glyphIndexForCharacter(at: index), effectiveRange: nil) }
            if heading.prefix.location == 0 {
                XCTAssertEqual(try paragraph(heading.body.location).paragraphSpacing, 0)
                let headerRect = layout.lineFragmentUsedRect(forGlyphAt: layout.glyphIndexForCharacter(at: block.opening.location), effectiveRange: nil)
                let headingRect = layout.lineFragmentUsedRect(forGlyphAt: layout.glyphIndexForCharacter(at: heading.body.location), effectiveRange: nil)
                XCTAssertEqual(headerRect.minY - headingRect.maxY, 10.4, accuracy: 0.75)
            } else {
                let closing = try XCTUnwrap(block.closing)
                let headingRect = layout.lineFragmentUsedRect(forGlyphAt: layout.glyphIndexForCharacter(at: heading.body.location), effectiveRange: nil)
                XCTAssertEqual(headingRect.minY - line(closing.location).maxY, 20, accuracy: 0.75)
            }
        }
        for source in ["Paragraph\n# Heading", "# First\n## Second"] {
            editor.string = source; markdown.finishEditing(); layout.ensureLayout(for: container)
            let last = try XCTUnwrap(markdown.headings.last)
            let before = layout.lineFragmentUsedRect(forGlyphAt: layout.glyphIndexForCharacter(at: last.prefix.location - 1), effectiveRange: nil)
            let after = layout.lineFragmentUsedRect(forGlyphAt: layout.glyphIndexForCharacter(at: last.body.location), effectiveRange: nil)
            XCTAssertEqual(after.minY - before.maxY, 20, accuracy: 0.75, "Visible paragraph/heading and heading/heading gaps match T3")
        }
    }

    @MainActor func testHeadingSplitAndBoundaryEditsPreserveMarkdownAndCodeFences() throws {
        let (editor, markdown) = textView()
        for (source, caret, expected, expectedCaret) in [
            ("# Heading", 2, "\n# Heading", 3), ("# Heading", 5, "# Hea\n# ding", 8),
            ("# Heading", 9, "# Heading\n", 10), ("# ", 2, "# \n", 3),
            ("# 🦀café", 4, "# 🦀\n# café", 7),
        ] {
            editor.string = source; markdown.finishEditing()
            let edit = try XCTUnwrap(markdown.headingNewline(source as NSString, selection: NSRange(location: caret, length: 0)))
            XCTAssertEqual((source as NSString).replacingCharacters(in: edit.range, with: edit.text), expected)
            XCTAssertEqual(edit.selection, NSRange(location: expectedCaret, length: 0))
        }
        for (source, expected) in [
            ("# Head", "# Head"), ("# ", ""), ("\n# Head", "# Head"),
            ("before\n## Head", "beforeHead"), ("# First\n## Second", "# FirstSecond"),
            ("```swift\nvalue\n```\n# **Bold** `code`", "```swift\nvalueBold code\n```"),
            ("```swift\n```\n# Head", "# Head"),
        ] {
            editor.string = source; markdown.finishEditing()
            let heading = try XCTUnwrap(markdown.headings.last)
            let edit = try XCTUnwrap(markdown.headingBoundary(source as NSString, selection: NSRange(location: heading.body.location, length: 0), keyCode: 51))
            XCTAssertEqual((source as NSString).replacingCharacters(in: edit.range, with: edit.text), expected)
        }
        for (source, caret, expected) in [("# Head\n```swift\nvalue\n```", 6, "# Head\n```swift\nvalue\n```"), ("before\n# Head", 6, "beforeHead"), ("\n# Head", 0, "# Head")] {
            editor.string = source; markdown.finishEditing()
            let edit = try XCTUnwrap(markdown.headingBoundary(source as NSString, selection: NSRange(location: caret, length: 0), keyCode: 117))
            XCTAssertEqual((source as NSString).replacingCharacters(in: edit.range, with: edit.text), expected)
        }
    }

    @MainActor func testTypedHeadingUndoAndEmptyTrailingParagraphUseNativeEditing() async throws {
        let (window, model, editor, markdown) = try await chat(); defer { window.close() }
        try await key("#", code: 20, modifiers: .shift, in: window)
        try await key(" ", code: 49, in: window)
        XCTAssertEqual(model.draft, "# "); XCTAssertEqual(markdown.headings.count, 1)
        try await key("\u{7f}", code: 51, in: window)
        XCTAssertEqual(model.draft, "# "); XCTAssertTrue(markdown.headings.isEmpty, "Undoing the typed input rule reveals the same literal source")
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 2, length: 0))
        XCTAssertTrue(editor.tryToPerform(Selector("undo:"), with: nil)); try await settle(window)
        XCTAssertEqual(model.draft, "# "); XCTAssertEqual(markdown.headings.count, 1)
        XCTAssertTrue(editor.tryToPerform(Selector("redo:"), with: nil)); try await settle(window)
        XCTAssertTrue(markdown.headings.isEmpty)
        editor.insertText("literal", replacementRange: editor.selectedRange()); try await settle(window)
        XCTAssertEqual(model.draft, "# literal"); XCTAssertTrue(markdown.headings.isEmpty)
        editor.breakUndoCoalescing()
        editor.setSelectedRange(NSRange(location: 0, length: editor.string.utf16.count))
        editor.insertText("replacement", replacementRange: editor.selectedRange()); editor.breakUndoCoalescing(); try await settle(window)
        editor.undoManager?.undo(); try await settle(window)
        XCTAssertEqual(model.draft, "# literal"); XCTAssertTrue(markdown.headings.isEmpty, "Undo restores literal paragraph identity after replacing the whole node")
        editor.undoManager?.redo(); try await settle(window)
        XCTAssertEqual(model.draft, "replacement")
        editor.undoManager?.undo(); try await settle(window)
        XCTAssertEqual(model.draft, "# literal"); XCTAssertTrue(markdown.headings.isEmpty)
        editor.setSelectedRange(NSRange(location: 1, length: 0)); editor.breakUndoCoalescing()
        try await key("\u{7f}", code: 51, in: window); editor.breakUndoCoalescing()
        XCTAssertEqual(model.draft, " literal")
        editor.undoManager?.undo(); try await settle(window)
        XCTAssertEqual(model.draft, "# literal"); XCTAssertTrue(markdown.headings.isEmpty)
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 0, length: 1), "Native undo selects only the restored hash, never the adjacent space")

        model.draft = "# Heading"; try await settle(window)
        editor.setSelectedRange(NSRange(location: model.draft.utf16.count, length: 0))
        try await key("\r", code: 36, modifiers: .shift, in: window)
        XCTAssertEqual(model.draft, "# Heading\n"); XCTAssertEqual(editor.selectedRange(), NSRange(location: 10, length: 0))
        let layout = try XCTUnwrap(editor.layoutManager), container = try XCTUnwrap(editor.textContainer)
        layout.ensureLayout(for: container)
        XCTAssertEqual(layout.extraLineFragmentRect.height, 22.75, accuracy: 0.75, "The empty new paragraph is normal sized before typing into it")
        XCTAssertEqual((editor.typingAttributes[.font] as? NSFont)?.pointSize, 14)
        XCTAssertEqual((editor.typingAttributes[.paragraphStyle] as? NSParagraphStyle)?.minimumLineHeight, 22.75)
        XCTAssertTrue(editor.tryToPerform(Selector("undo:"), with: nil)); try await settle(window)
        XCTAssertEqual(model.draft, "# Heading"); XCTAssertEqual(editor.selectedRange(), NSRange(location: 9, length: 0))
    }

    @MainActor func testHeadingCustomSplitUndoPreservesLeadingBodySpaces() async throws {
        let (window, model, editor, markdown) = try await chat(); defer { window.close() }
        model.draft = "# Heading"; try await settle(window)
        editor.setSelectedRange(NSRange(location: 2, length: 0))
        editor.insertText(" ", replacementRange: editor.selectedRange()); editor.breakUndoCoalescing(); try await settle(window)
        XCTAssertEqual(markdown.headings.first?.prefix, NSRange(location: 0, length: 2))
        editor.setSelectedRange(NSRange(location: 2, length: 0))
        try await key("\r", code: 36, modifiers: .shift, in: window)
        XCTAssertEqual(model.draft, "\n#  Heading")
        XCTAssertEqual(markdown.headings.first?.prefix, NSRange(location: 1, length: 2))
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 3, length: 0))
        editor.undoManager?.undo(); try await settle(window)
        XCTAssertEqual(model.draft, "#  Heading")
        XCTAssertEqual(markdown.headings.first?.prefix, NSRange(location: 0, length: 2))
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 2, length: 0))
        editor.undoManager?.redo(); try await settle(window)
        XCTAssertEqual(model.draft, "\n#  Heading")
        XCTAssertEqual(markdown.headings.first?.prefix, NSRange(location: 1, length: 2))
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 3, length: 0))
    }

    @MainActor func testHeadingCaretClipboardCompositionAndSendKeepExactSource() async throws {
        let (window, model, editor, markdown) = try await chat(); defer { window.close() }
        model.draft = "before\n## 🦀 café\nafter"; try await settle(window)
        let heading = try XCTUnwrap(markdown.headings.first)
        editor.setSelectedRange(NSRange(location: heading.body.location, length: 0))
        try await key("\u{f729}", code: 115, in: window)
        XCTAssertEqual(editor.selectedRange(), NSRange(location: heading.body.location, length: 0))
        try await key("\u{f702}", code: 123, in: window)
        XCTAssertEqual(editor.selectedRange(), NSRange(location: heading.prefix.location - 1, length: 0))
        try await key("\u{f703}", code: 124, in: window)
        XCTAssertEqual(editor.selectedRange(), NSRange(location: heading.body.location, length: 0))
        try await key("\u{f702}", code: 123, modifiers: .shift, in: window)
        XCTAssertEqual(editor.selectedRange(), NSRange(location: heading.prefix.location - 1, length: heading.prefix.length + 1), "Shift+Left crosses hidden syntax in one step")
        editor.setSelectedRange(NSRange(location: heading.body.location + 2, length: 0))
        try await key("\u{f729}", code: 115, modifiers: .shift, in: window)
        XCTAssertEqual(editor.selectedRange(), NSRange(location: heading.body.location, length: 2), "Shift+Home selects visible heading text without its hidden prefix")
        let board = NSPasteboard(name: .init("heading-test-\(UUID().uuidString)")); defer { board.releaseGlobally() }
        editor.setSelectedRange(heading.body)
        XCTAssertTrue(editor.writeSelection(to: board, type: .string)); XCTAssertEqual(board.string(forType: .string), "🦀 café")
        editor.setSelectedRange(NSRange(location: heading.body.location, length: model.draft.utf16.count - heading.body.location))
        XCTAssertTrue(editor.writeSelection(to: board, type: .string)); XCTAssertEqual(board.string(forType: .string), "## 🦀 café\nafter")

        for marked in ["# ", "# 候補"] {
            model.draft = ""; try await settle(window)
            editor.setMarkedText(marked, selectedRange: NSRange(location: marked.utf16.count, length: 0), replacementRange: NSRange(location: 0, length: 0))
            XCTAssertTrue(editor.hasMarkedText()); XCTAssertEqual(editor.string, marked)
            XCTAssertEqual(editor.markedRange(), NSRange(location: 0, length: marked.utf16.count))
            XCTAssertEqual(editor.selectedRange(), NSRange(location: marked.utf16.count, length: 0))
            let layout = try XCTUnwrap(editor.layoutManager), container = try XCTUnwrap(editor.textContainer)
            layout.ensureLayout(for: container)
            let first = layout.location(forGlyphAt: layout.glyphIndexForCharacter(at: 0)).x
            let second = layout.location(forGlyphAt: layout.glyphIndexForCharacter(at: 1)).x
            XCTAssertGreaterThan(second - first, 0, "Potential heading prefix remains visible while marked text is active")
            editor.unmarkText(); try await settle(window)
            XCTAssertFalse(editor.hasMarkedText()); XCTAssertEqual(editor.string, marked)
        }
        editor.insertText("🦀", replacementRange: editor.selectedRange()); try await settle(window)
        XCTAssertEqual(model.draft, "# 候補🦀")
        var sent: String?
        model.actions.send = { _, text, _ in sent = text }
        try await key("\r", code: 36, in: window)
        XCTAssertEqual(sent, "# 候補🦀", "Return sends the original Markdown rather than a rendered projection")
    }

    @MainActor func testCaptureHeadingComposerAndBoundedLongHeadingTyping() async throws {
        let (window, model, editor, _) = try await chat(); defer { window.close() }
        let sample = "# A better native input\nKeep the small details comfortable.\n## Clear hierarchy\nUse **strong text**, *quiet emphasis*, and `swift test`.\n### Smooth editing\n#### Fourth level\n##### Fifth level\n###### Quiet sixth level"
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { root.deleteLastPathComponent() }
        let directory = root.appendingPathComponent("out/hey-code-native/heading-composer")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        model.draft = sample
        for (theme, appearance) in [("dark", NSAppearance.Name.darkAqua), ("light", .aqua)] {
            window.appearance = NSAppearance(named: appearance)
            for (position, caret) in [("top", 2), ("bottom", sample.utf16.count)] {
                try await settle(window)
                editor.setSelectedRange(NSRange(location: caret, length: 0)); editor.scrollRangeToVisible(editor.selectedRange())
                try await settle(window)
                let surface = try XCTUnwrap(window.contentView?.superview), bitmap = try XCTUnwrap(surface.bitmapImageRepForCachingDisplay(in: surface.bounds))
                surface.cacheDisplay(in: surface.bounds, to: bitmap)
                try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: directory.appendingPathComponent("native-headings-\(theme)-\(position).png"))
            }
        }
        let words = String(repeating: "ordinary words ", count: 6_667)
        for (kind, long) in [("heading", "# " + words), ("plain", words), ("many-headings", String(repeating: "# ordinary words\n", count: 6_250))] {
        for caret in [50_003, long.utf16.count - (kind == "many-headings" ? 1 : 0)] {
            model.draft = long; try await settle(window)
            editor.setSelectedRange(NSRange(location: caret, length: 0)); editor.scrollRangeToVisible(editor.selectedRange())
            var dispatch: [Double] = [], presented: [Double] = []
            for _ in 0..<60 {
                let start = ProcessInfo.processInfo.systemUptime
                editor.insertText("x", replacementRange: editor.selectedRange())
                dispatch.append((ProcessInfo.processInfo.systemUptime - start) * 1_000)
                try await Task.sleep(for: .milliseconds(1)); window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded()
                presented.append((ProcessInfo.processInfo.systemUptime - start) * 1_000)
            }
            XCTAssertEqual(editor.selectedRange(), NSRange(location: caret + 60, length: 0))
            XCTAssertEqual(model.draft.utf16.count, long.utf16.count + 60)
            XCTAssertLessThan(dispatch.sorted()[56], 50)
            print("NATIVE_HEADING_TYPING kind=\(kind) characters=\(long.utf16.count) caret=\(caret) dispatch_p95_ms=\(dispatch.sorted()[56]) insert_through_layout_display_p95_ms=\(presented.sorted()[56]) included_yield_ms=1")
        }
        }
    }

    @MainActor private func textView() -> (NSTextView, ComposerMarkdown) {
        _ = NSApplication.shared
        let editor = NSTextView(frame: NSRect(x: 0, y: 0, width: 600, height: 1000))
        editor.font = .systemFont(ofSize: 14); editor.textContainerInset = .zero; editor.textContainer?.lineFragmentPadding = 0
        let paragraph = NSMutableParagraphStyle(); paragraph.minimumLineHeight = 22.75; paragraph.maximumLineHeight = 22.75
        editor.defaultParagraphStyle = paragraph
        let markdown = ComposerMarkdown(); markdown.attach(to: editor)
        return (editor, markdown)
    }
    @MainActor private func chat() async throws -> (NSWindow, ConversationModel, NSTextView, ComposerMarkdown) {
        _ = NSApplication.shared
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": [["id": "p", "title": "Project"]], "threads": [["id": "t", "projectId": "p", "title": "Heading polish", "provider": "codex"]]])
        let model = ConversationModel(store: store); await model.open("t"); model.actions.send = { _, _, _ in }
        let navigation = NavigationModel(store: store); await navigation.refresh(); navigation.selectedThreadID = "t"
        let window = HeyCodeWindow(navigation: navigation, conversation: model)
        window.makeKeyAndOrderFront(nil); try await settle(window)
        let editor = try XCTUnwrap(descendants(try XCTUnwrap(window.contentView)).compactMap { $0 as? NSTextView }.first { $0.accessibilityIdentifier() == "message-composer" })
        XCTAssertTrue(window.makeFirstResponder(editor))
        let markdown = try XCTUnwrap(editor.textStorage?.delegate as? ComposerMarkdown)
        return (window, model, editor, markdown)
    }
    @MainActor private func key(_ text: String, code: UInt16, modifiers: NSEvent.ModifierFlags = [], in window: NSWindow) async throws {
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
        NSApp.postEvent(event, atStart: true)
        let next = try XCTUnwrap(NSApp.nextEvent(matching: .keyDown, until: Date(), inMode: .default, dequeue: true))
        if modifiers.contains(.command) { _ = window.performKeyEquivalent(with: next) } else { NSApp.sendEvent(next) }
        try await settle(window)
    }
    @MainActor private func settle(_ window: NSWindow) async throws {
        try await Task.sleep(for: .milliseconds(100)); window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded()
    }
    @MainActor private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
}
