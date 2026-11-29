import AppKit
import XCTest
@testable import HeyCode

final class ComposerScrollerTests: XCTestCase {
    @MainActor func testOverflowingDraftKeepsEveryLineInsideTheVisibleInput() async throws {
        _ = NSApplication.shared
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": [["id": "p", "title": "Project"]], "threads": [["id": "t", "projectId": "p", "title": "Draft", "provider": "codex"]]])
        let navigation = NavigationModel(store: store), model = ConversationModel(store: store)
        await navigation.refresh(); await model.open("t")
        model.actions.send = { _, _, _ in XCTFail("Scrolling must not send") }
        let window = HeyCodeWindow(navigation: navigation, conversation: model)
        window.makeKeyAndOrderFront(nil); defer { window.close() }
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        func settle() async throws {
            try await Task.sleep(for: .milliseconds(100))
            window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded()
        }
        try await settle()
        let editor = try XCTUnwrap(descendants(try XCTUnwrap(window.contentView)).compactMap { $0 as? NSTextView }.first { $0.accessibilityIdentifier() == "message-composer" })
        let scroll = try XCTUnwrap(editor.enclosingScrollView)
        let container = try XCTUnwrap(editor.textContainer)
        let draft = String(repeating: "A long instruction with enough words to wrap across the input's right edge. ", count: 100)
        for width: CGFloat in [1260, 800] {
            window.setContentSize(NSSize(width: width, height: 700))
            for style in [NSScroller.Style.legacy, .overlay] {
                scroll.scrollerStyle = style
                editor.selectAll(nil); editor.insertText(draft, replacementRange: NSRange(location: NSNotFound, length: 0))
                try await settle()
                XCTAssertTrue(scroll.verticalScroller is CodeScroller, "The editor must retain the styled native scroller")
                XCTAssertEqual(scroll.scrollerStyle, style)
                XCTAssertEqual(scroll.frame.height, 208, accuracy: 1, "T3's 200-point text viewport has four-point internal padding")
                XCTAssertLessThanOrEqual(container.containerSize.width, scroll.contentView.bounds.width - 8 + 0.5, "Line wrapping must fit inside the padded viewport under either scrollbar preference")
                XCTAssertEqual(scroll.bounds.width - scroll.contentView.bounds.width, scroll.scrollerStyle == .legacy ? 6 : 0, accuracy: 0.5)
                XCTAssertEqual(scroll.verticalScroller?.rect(for: .knob).width ?? 0, 6, accuracy: 0.5)
                XCTAssertEqual(scroll.contentView.bounds.minX, -4, accuracy: 0.5, "The input must keep its left padding instead of panning horizontally to reveal the caret")
                XCTAssertTrue(window.firstResponder === editor)
                XCTAssertEqual(model.draft, draft)
                let bar = try XCTUnwrap(scroll.verticalScroller)
                let track = bar.convert(bar.rect(for: .knobSlot), to: editor)
                let content = try XCTUnwrap(window.contentView)
                let visibleText = editor.visibleRect.intersection(editor.bounds)
                let textPoint = editor.convert(NSPoint(x: min(visibleText.maxX, track.minX) - 1, y: visibleText.midY), to: nil)
                XCTAssertTrue(content.hitTest(content.superview?.convert(textPoint, from: nil) ?? textPoint) === editor, "The scrollbar's invisible native margins must not intercept text clicks")
                if width == 1260 && style == .legacy {
                    scroll.flashScrollers(); try await settle()
                    let frame = try XCTUnwrap(window.contentView?.superview)
                    let bitmap = try XCTUnwrap(frame.bitmapImageRepForCachingDisplay(in: frame.bounds))
                    frame.cacheDisplay(in: frame.bounds, to: bitmap)
                    let knob = bar.convert(bar.rect(for: .knob), to: frame)
                    let scale = CGFloat(bitmap.pixelsWide) / frame.bounds.width
                    let y = Int((frame.isFlipped ? knob.midY : frame.bounds.maxY - knob.midY) * scale)
                    func red(_ x: CGFloat) throws -> CGFloat { try XCTUnwrap(bitmap.colorAt(x: Int(x * scale), y: y)?.usingColorSpace(.sRGB)).redComponent }
                    let ink = try red(knob.midX), background = try red(knob.minX - 2)
                    XCTAssertGreaterThan(abs(ink - background), 0.05, "The native capture must contain a visible thumb")
                    for x in Int(knob.minX * scale)..<Int(knob.maxX * scale) {
                        XCTAssertEqual(try red((CGFloat(x) + 0.5) / scale), ink, accuracy: 0.02, "AppKit must paint all six points instead of clipping to its narrow native metrics")
                    }
                }
                editor.selectAll(nil); editor.insertText("Short draft", replacementRange: NSRange(location: NSNotFound, length: 0))
                try await settle()
                XCTAssertEqual(scroll.frame.height, 53.5, accuracy: 1)
                XCTAssertEqual(editor.convert(editor.textContainerOrigin, to: scroll).y, 4, accuracy: 0.5)
            }
        }
    }
}
