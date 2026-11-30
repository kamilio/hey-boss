import AppKit
import XCTest
@testable import HeyCode

final class ComposerCodeRenderingTests: XCTestCase {
    @MainActor func testCodeGeometryKeepsNativeSourceAndBodyCaretForEmptyClosedAndOpenBlocks() throws {
        _ = NSApplication.shared
        for source in ["```swift\nlet value = 42\n```", "```swift\n\n```", "```swift\n```", "```swift\n", "```swift\nlet value = 42", "```swift\nlet value = 42\n"] {
            let (editor, markdown) = makeEditor()
            let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 480, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false; window.contentView = editor; window.orderFront(nil)
            defer { window.close() }
            editor.string = source; markdown.finishEditing()
            let layout = try XCTUnwrap(editor.layoutManager), container = try XCTUnwrap(editor.textContainer), block = try XCTUnwrap(markdown.codeBlocks.first)
            layout.ensureLayout(for: container)
            let header = layout.lineFragmentRect(forGlyphAt: layout.glyphIndexForCharacter(at: block.opening.location), effectiveRange: nil)
            XCTAssertEqual(header.height, 35, accuracy: 0.01)
            for index in block.opening.location..<NSMaxRange(block.opening) {
                XCTAssertTrue(layout.propertyForGlyph(at: layout.glyphIndexForCharacter(at: index)).contains(.controlCharacter), "Fence metadata must keep real zero-width caret geometry")
            }
            XCTAssertEqual(layout.characterIndex(for: NSPoint(x: 70, y: header.midY), in: container, fractionOfDistanceBetweenInsertionPoints: nil), block.body.location)
            let caret = editor.firstRect(forCharacterRange: NSRange(location: block.body.location, length: 0), actualRange: nil)
            let expected = window.convertPoint(toScreen: editor.convert(NSPoint(x: 13, y: 35), to: nil))
            XCTAssertEqual(caret.minX, expected.x, accuracy: 0.01)
            XCTAssertEqual(caret.height, 17.875, accuracy: 0.01)
            if let closing = block.closing {
                let footer = layout.lineFragmentRect(forGlyphAt: layout.glyphIndexForCharacter(at: closing.location), effectiveRange: nil)
                XCTAssertEqual(footer.height, closing.location == block.body.location ? 26.875 : 9, accuracy: 0.01)
                XCTAssertEqual(layout.characterIndex(for: NSPoint(x: 70, y: footer.midY), in: container, fractionOfDistanceBetweenInsertionPoints: nil), NSMaxRange(block.body))
            } else if source.hasSuffix("\n") {
                XCTAssertEqual(layout.extraLineFragmentUsedRect.height, 17.875, accuracy: 0.01)
                XCTAssertEqual(layout.extraLineFragmentRect.height, 26.875, accuracy: 0.01)
                XCTAssertGreaterThanOrEqual(layout.usedRect(for: container).maxY, layout.extraLineFragmentRect.maxY)
            }
            if block.body.length > 0 {
                let attributes = try XCTUnwrap(editor.textStorage?.attributes(at: block.body.location, effectiveRange: nil))
                let font = try XCTUnwrap(attributes[.font] as? NSFont), paragraph = try XCTUnwrap(attributes[.paragraphStyle] as? NSParagraphStyle)
                XCTAssertEqual(font.pointSize, 13); XCTAssertTrue(font.isFixedPitch)
                XCTAssertEqual(paragraph.minimumLineHeight, 17.875); XCTAssertEqual(paragraph.maximumLineHeight, 17.875)
                XCTAssertEqual(paragraph.headIndent, 13); XCTAssertEqual(paragraph.tailIndent, -13)
            }
            let bitmap = try XCTUnwrap(editor.bitmapImageRepForCachingDisplay(in: editor.bounds))
            editor.cacheDisplay(in: editor.bounds, to: bitmap)
            XCTAssertEqual(editor.string, source)
        }
    }

    @MainActor func testAdjacentBlockMarginsAndNormalTextStyle() throws {
        _ = NSApplication.shared
        let (editor, markdown) = makeEditor()
        editor.string = "Before\n```swift\na\n```\n```rust\nb\n```\nAfter"
        markdown.finishEditing()
        let layout = try XCTUnwrap(editor.layoutManager), container = try XCTUnwrap(editor.textContainer)
        layout.ensureLayout(for: container)
        XCTAssertEqual(markdown.codeBlocks.count, 2)
        let first = markdown.codeBlocks[0], second = markdown.codeBlocks[1]
        func line(_ index: Int) -> NSRect { layout.lineFragmentRect(forGlyphAt: layout.glyphIndexForCharacter(at: index), effectiveRange: nil) }
        XCTAssertEqual(line(first.opening.location).height, 45.4, accuracy: 0.01)
        XCTAssertEqual(line(try XCTUnwrap(first.closing).location).height, 9, accuracy: 0.01, "Adjacent blocks share one margin")
        XCTAssertEqual(line(second.opening.location).height, 45.4, accuracy: 0.01)
        XCTAssertEqual(line(try XCTUnwrap(second.closing).location).height, 19.4, accuracy: 0.01)
        let last = (editor.string as NSString).range(of: "After").location
        XCTAssertEqual(line(last).height, 22.75, accuracy: 0.01)
        let font = try XCTUnwrap(editor.textStorage?.attribute(.font, at: last, effectiveRange: nil) as? NSFont)
        XCTAssertEqual(font.pointSize, 14); XCTAssertFalse(font.isFixedPitch)
    }

    @MainActor func testTypedClosingLineRebasesAndReturnsToVisibleCodeWhenReturnIsUndone() throws {
        _ = NSApplication.shared
        let (editor, markdown) = makeEditor()
        editor.string = "```swift\nlet value = 1\n``"; markdown.finishEditing()
        let storage = try XCTUnwrap(editor.textStorage), layout = try XCTUnwrap(editor.layoutManager)
        let line = storage.length - 2
        markdown.typedClosingLine = line
        storage.replaceCharacters(in: NSRange(location: storage.length, length: 0), with: "`"); markdown.finishEditing()
        let source = "```swift\nlet value = 1\n```"
        XCTAssertNil(try XCTUnwrap(markdown.codeBlocks.first).closing)
        XCTAssertFalse(layout.propertyForGlyph(at: layout.glyphIndexForCharacter(at: line)).contains(.controlCharacter))
        storage.replaceCharacters(in: NSRange(location: storage.length, length: 0), with: "\n"); markdown.finishEditing()
        XCTAssertNotNil(try XCTUnwrap(markdown.codeBlocks.first).closing)
        XCTAssertTrue(layout.propertyForGlyph(at: layout.glyphIndexForCharacter(at: line)).contains(.controlCharacter))
        storage.replaceCharacters(in: NSRange(location: storage.length - 1, length: 1), with: ""); markdown.finishEditing()
        XCTAssertEqual(editor.string, source)
        XCTAssertNil(try XCTUnwrap(markdown.codeBlocks.first).closing)
        XCTAssertFalse(layout.propertyForGlyph(at: layout.glyphIndexForCharacter(at: line)).contains(.controlCharacter), "Undoing Return must invalidate the hidden closing glyphs")
        storage.replaceCharacters(in: NSRange(location: storage.length - 1, length: 1), with: ""); markdown.finishEditing()
        storage.replaceCharacters(in: NSRange(location: storage.length, length: 0), with: "`"); markdown.finishEditing()
        XCTAssertNil(try XCTUnwrap(markdown.codeBlocks.first).closing, "Undo/redo of the third typed fence marker retains its presentation")
        storage.replaceCharacters(in: NSRange(location: 0, length: 0), with: "\n"); markdown.finishEditing()
        XCTAssertEqual(markdown.typedClosingLine, line + 1)
        XCTAssertNil(try XCTUnwrap(markdown.codeBlocks.first).closing)
        storage.replaceCharacters(in: NSRange(location: line + 1, length: 0), with: "x"); markdown.finishEditing()
        XCTAssertNil(markdown.typedClosingLine, "An incompatible edit drops the deferred fence")
        editor.string = source; markdown.finishEditing()
        XCTAssertNotNil(try XCTUnwrap(markdown.codeBlocks.first).closing, "Restored source has no deferred interactive fence")
    }

    @MainActor func testLargeBlockDrawingDoesNotLayoutItsOffscreenBody() throws {
        _ = NSApplication.shared
        let (editor, markdown) = makeEditor()
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 480, height: 180)); scroll.documentView = editor
        let window = NSWindow(contentRect: scroll.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = scroll; window.orderFront(nil); defer { window.close() }
        let source = "```swift\n" + String(repeating: "let value = 42\n", count: 10_000) + "```"
        editor.string = source; markdown.finishEditing()
        let layout = try XCTUnwrap(editor.layoutManager), container = try XCTUnwrap(editor.textContainer)
        layout.ensureLayout(forBoundingRect: NSRect(x: 0, y: 0, width: 480, height: 180), in: container)
        let before = layout.firstUnlaidCharacterIndex()
        XCTAssertLessThan(before, source.utf16.count / 10)
        // NSTextView estimates a very tall document frame; cache only the actual scroll viewport.
        let bitmap = try XCTUnwrap(editor.bitmapImageRepForCachingDisplay(in: scroll.documentVisibleRect))
        editor.cacheDisplay(in: scroll.documentVisibleRect, to: bitmap)
        let after = layout.firstUnlaidCharacterIndex()
        let (stock, _) = makeEditor()
        stock.textStorage?.delegate = nil
        let native = NSLayoutManager(); native.allowsNonContiguousLayout = true
        stock.textContainer?.replaceLayoutManager(native)
        stock.textStorage?.setAttributedString(try XCTUnwrap(editor.textStorage))
        let controlScroll = NSScrollView(frame: scroll.frame); controlScroll.documentView = stock; window.contentView = controlScroll
        native.ensureLayout(forBoundingRect: NSRect(x: 0, y: 0, width: 480, height: 180), in: try XCTUnwrap(stock.textContainer))
        let control = try XCTUnwrap(stock.bitmapImageRepForCachingDisplay(in: controlScroll.documentVisibleRect))
        stock.cacheDisplay(in: controlScroll.documentVisibleRect, to: control)
        print("CODE_VIEWPORT_LAYOUT before=\(before) after=\(after) stock_after=\(native.firstUnlaidCharacterIndex()) total=\(source.utf16.count)")
        XCTAssertLessThan(native.firstUnlaidCharacterIndex(), source.utf16.count / 10)
        XCTAssertLessThan(after, source.utf16.count / 10, "Drawing a visible block fragment must not convert the entire source span to glyphs")
        XCTAssertEqual(editor.string, source)
    }

    @MainActor private func makeEditor() -> (NSTextView, ComposerMarkdown) {
        let editor = NSTextView(frame: NSRect(x: 0, y: 0, width: 480, height: 180))
        editor.textContainerInset = .zero; editor.textContainer?.lineFragmentPadding = 0
        editor.textContainer?.widthTracksTextView = false
        editor.textContainer?.containerSize = NSSize(width: 480, height: CGFloat.greatestFiniteMagnitude)
        let paragraph = NSMutableParagraphStyle(); paragraph.minimumLineHeight = 22.75; paragraph.maximumLineHeight = 22.75
        editor.typingAttributes = [.font: NSFont.systemFont(ofSize: 14), .paragraphStyle: paragraph, .baselineOffset: 3]
        let markdown = ComposerMarkdown(); markdown.attach(to: editor)
        return (editor, markdown)
    }
}
