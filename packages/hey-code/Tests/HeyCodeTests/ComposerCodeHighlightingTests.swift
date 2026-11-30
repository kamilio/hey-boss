import AppKit
import XCTest
@testable import HeyCode

final class ComposerCodeHighlightingTests: XCTestCase {
    private actor Parser {
        struct Request: Sendable { let text: String; let language: String }
        var requests: [Request] = []
        let dense: Bool
        let failing: Bool
        init(dense: Bool = false, failing: Bool = false) { self.dense = dense; self.failing = failing }
        func parse(_ text: String, _ language: String) throws -> [CodeHighlight] {
            requests.append(Request(text: text, language: language))
            if failing { throw CodeError(message: "Fixture parser failure") }
            if dense {
                return (0..<text.utf16.count).map { CodeHighlight(location: $0, length: 1, light: $0.isMultiple(of: 2) ? 0x112233 : 0x445566, dark: $0.isMultiple(of: 2) ? 0xaabbcc : 0xddeeff) }
            }
            return [CodeHighlight(location: 0, length: text.utf16.count, light: language.isEmpty ? 0x0a0a0a : 0x112233, dark: language.isEmpty ? 0xfafafa : 0xaabbcc)]
        }
        func count() -> Int { requests.count }
        func last() -> Request? { requests.last }
    }
    private actor Gate {
        var requests: [(String, CheckedContinuation<[CodeHighlight], Error>)] = []
        func parse(_ text: String, _ language: String) async throws -> [CodeHighlight] {
            try await withCheckedThrowingContinuation { requests.append((text, $0)) }
        }
        func count() -> Int { requests.count }
        func complete(_ index: Int, color: UInt32) {
            let (text, continuation) = requests[index]
            continuation.resume(returning: [CodeHighlight(location: 0, length: text.utf16.count, light: color, dark: color)])
        }
    }

    @MainActor func testColorsAreTemporaryAndUnchangedBodiesReuseResultsAfterRebasing() async throws {
        let parser = Parser()
        let (editor, markdown) = makeEditor("```swift\nlet value = 1\n```")
        let coordinator = ComposerCodeHighlighting(editor: editor) { try await parser.parse($0, $1) }
        defer { coordinator.reset() }
        let storage = try XCTUnwrap(editor.textStorage), layout = try XCTUnwrap(editor.layoutManager)
        let original = NSAttributedString(attributedString: storage)
        let first = try XCTUnwrap(markdown.codeBlocks.first)
        editor.setSelectedRange(NSRange(location: first.body.location + 4, length: 0))
        coordinator.update(blocks: markdown.codeBlocks[...], visible: first.body)
        try await settle()
        await assertCount(parser, 1)
        XCTAssertNotNil(color(layout, at: first.body.location))
        XCTAssertEqual(NSAttributedString(attributedString: storage), original)
        XCTAssertEqual(editor.selectedRange(), NSRange(location: first.body.location + 4, length: 0))
        for _ in 0..<10 { coordinator.update(blocks: markdown.codeBlocks[...], visible: first.body) }
        coordinator.appearanceChanged()
        try await settle()
        await assertCount(parser, 1)
        edit(editor, markdown, coordinator, range: NSRange(location: 0, length: 0), text: "Before\n")
        let moved = try XCTUnwrap(markdown.codeBlocks.first)
        coordinator.update(blocks: markdown.codeBlocks[...], visible: moved.body)
        try await settle()
        await assertCount(parser, 1, "Insertion before an unchanged visible block must reuse its parsed colors")
        XCTAssertNotNil(color(layout, at: moved.body.location))
        XCTAssertNil(color(layout, at: first.body.location))
        XCTAssertEqual(editor.string, "Before\n" + original.string)
    }

    @MainActor func testEditedAndReplacedContextsRejectLateResults() async throws {
        let gate = Gate()
        let (editor, markdown) = makeEditor("```swift\nlet old = 1\n```")
        let coordinator = ComposerCodeHighlighting(editor: editor) { try await gate.parse($0, $1) }
        defer { coordinator.reset() }
        let layout = try XCTUnwrap(editor.layoutManager)
        var body = try XCTUnwrap(markdown.codeBlocks.first).body
        coordinator.update(blocks: markdown.codeBlocks[...], visible: body)
        try await settle(); await assertCount(gate, 1)
        edit(editor, markdown, coordinator, range: NSRange(location: body.location, length: 0), text: "x")
        body = try XCTUnwrap(markdown.codeBlocks.first).body
        coordinator.update(blocks: markdown.codeBlocks[...], visible: body)
        try await settle(); await assertCount(gate, 2)
        await gate.complete(0, color: 0xff0000); try await settle()
        XCTAssertNil(color(layout, at: body.location), "A late result from the old source cannot color the edited source")
        coordinator.reset()
        editor.string = "A different conversation"; markdown.finishEditing()
        await gate.complete(1, color: 0x00ff00); try await settle()
        XCTAssertNil(color(layout, at: 0), "A reply after context reset cannot color plain text")
        XCTAssertEqual(editor.string, "A different conversation")
    }

    @MainActor func testLargeBodiesDebounceEditsButScrollingKeepsPendingWork() async throws {
        let parser = Parser()
        let (editor, markdown) = makeEditor("```swift\n" + String(repeating: "x", count: 2_001) + "\n```")
        let coordinator = ComposerCodeHighlighting(editor: editor) { try await parser.parse($0, $1) }
        defer { coordinator.reset() }
        var body = try XCTUnwrap(markdown.codeBlocks.first).body
        coordinator.update(blocks: markdown.codeBlocks[...], visible: NSRange(location: body.location, length: 20))
        try await settle()
        await assertCount(parser, 1, "Initial mount bypasses the large-body debounce")
        edit(editor, markdown, coordinator, range: NSRange(location: body.location, length: 0), text: "latest")
        body = try XCTUnwrap(markdown.codeBlocks.first).body
        coordinator.update(blocks: markdown.codeBlocks[...], visible: NSRange(location: body.location, length: 20))
        XCTAssertNil(color(try XCTUnwrap(editor.layoutManager), at: body.location), "Insertion at the token start is outside its mapped decoration")
        XCTAssertNotNil(color(try XCTUnwrap(editor.layoutManager), at: body.location + 6), "Mapped colors remain visible while replacement parsing is debounced")
        try await Task.sleep(for: .milliseconds(100)); await assertCount(parser, 1)
        edit(editor, markdown, coordinator, range: NSRange(location: body.location, length: 0), text: "newer")
        body = try XCTUnwrap(markdown.codeBlocks.first).body
        coordinator.update(blocks: markdown.codeBlocks[...], visible: NSRange(location: body.location, length: 20))
        for offset in [20, 40, 60, 80] {
            try await Task.sleep(for: .milliseconds(70))
            coordinator.update(blocks: markdown.codeBlocks[...], visible: NSRange(location: body.location + offset, length: 20))
        }
        try await Task.sleep(for: .milliseconds(80))
        await assertCount(parser, 2, "Obsolete queued edits cancel, while scrolling the same pending snapshot does not restart its debounce")
        let last = await parser.last()
        XCTAssertTrue(last?.text.hasPrefix("newerlatest") == true)
        let layout = try XCTUnwrap(editor.layoutManager)
        XCTAssertNil(color(layout, at: body.location))
        XCTAssertNotNil(color(layout, at: body.location + 80))
        edit(editor, markdown, coordinator, range: NSRange(location: body.location, length: 0), text: "theme")
        body = try XCTUnwrap(markdown.codeBlocks.first).body
        coordinator.update(blocks: markdown.codeBlocks[...], visible: NSRange(location: body.location, length: 20))
        coordinator.appearanceChanged(); try await settle()
        await assertCount(parser, 3, "A theme change bypasses a pending debounce while completed palettes need no new parse")
    }

    @MainActor func testFailedSnapshotStaysPlainWithoutRepeatedRetries() async throws {
        let parser = Parser(failing: true)
        let (editor, markdown) = makeEditor("```swift\nlet value = 1\n```")
        let coordinator = ComposerCodeHighlighting(editor: editor) { try await parser.parse($0, $1) }
        defer { coordinator.reset() }
        var body = try XCTUnwrap(markdown.codeBlocks.first).body
        coordinator.update(blocks: markdown.codeBlocks[...], visible: body); try await settle()
        for _ in 0..<20 { coordinator.update(blocks: markdown.codeBlocks[...], visible: body) }
        try await settle()
        await assertCount(parser, 1)
        XCTAssertNil(color(try XCTUnwrap(editor.layoutManager), at: body.location))
        edit(editor, markdown, coordinator, range: NSRange(location: body.location, length: 0), text: "x")
        body = try XCTUnwrap(markdown.codeBlocks.first).body
        coordinator.update(blocks: markdown.codeBlocks[...], visible: body); try await settle()
        await assertCount(parser, 2, "A changed snapshot may retry a previous parse failure")
    }

    @MainActor func testDenseTwentyThousandTokenResultOnlyColorsTheViewportAndPrunesOffscreenCache() async throws {
        let parser = Parser(dense: true)
        let text = String(repeating: ";", count: 20_000)
        let (editor, markdown) = makeEditor("```javascript\n" + text + "\n```\n```nix\nlet value = 1;\n```")
        let coordinator = ComposerCodeHighlighting(editor: editor) { try await parser.parse($0, $1) }
        defer { coordinator.reset() }
        let layout = try XCTUnwrap(editor.layoutManager), container = try XCTUnwrap(editor.textContainer)
        layout.ensureLayout(forBoundingRect: NSRect(x: 0, y: 0, width: 480, height: 180), in: container)
        let before = layout.firstUnlaidCharacterIndex()
        let stock = NSTextView(frame: editor.frame)
        stock.textContainerInset = editor.textContainerInset
        stock.textContainer?.lineFragmentPadding = container.lineFragmentPadding
        stock.textContainer?.widthTracksTextView = false
        stock.textContainer?.containerSize = container.containerSize
        stock.textStorage?.setAttributedString(try XCTUnwrap(editor.textStorage))
        let stockLayout = try XCTUnwrap(stock.layoutManager), stockContainer = try XCTUnwrap(stock.textContainer)
        stockLayout.ensureLayout(forBoundingRect: NSRect(x: 0, y: 0, width: 480, height: 180), in: stockContainer)
        let body = markdown.codeBlocks[0].body
        coordinator.update(blocks: markdown.codeBlocks[0...0], visible: NSRange(location: body.location, length: 100))
        try await Task.sleep(for: .milliseconds(400))
        await assertCount(parser, 1)
        XCTAssertNotNil(color(layout, at: body.location + 99))
        XCTAssertNil(color(layout, at: body.location + 100))
        print("DENSE_SINGLE_PARAGRAPH_LAYOUT before=\(before) after=\(layout.firstUnlaidCharacterIndex()) stock=\(stockLayout.firstUnlaidCharacterIndex())")
        XCTAssertLessThanOrEqual(layout.firstUnlaidCharacterIndex(), before, "Installing visible temporary colors must not extend initial layout")
        XCTAssertGreaterThanOrEqual(stockLayout.firstUnlaidCharacterIndex(), 20_000, "Stock TextKit also lays out the entire unbroken paragraph")
        let original = color(layout, at: body.location)
        let start = ProcessInfo.processInfo.systemUptime
        for _ in 0..<100 { coordinator.update(blocks: markdown.codeBlocks[0...0], visible: NSRange(location: body.location, length: 100)) }
        print("DENSE_CODE_COLOR_REUSE spans=20000 visible_utf16=100 updates=100 elapsed_ms=\((ProcessInfo.processInfo.systemUptime - start) * 1_000)")
        XCTAssertTrue(original === color(layout, at: body.location), "Unchanged viewport must retain its installed attributes")
        coordinator.update(blocks: markdown.codeBlocks[0...0], visible: NSRange(location: body.location + 500, length: 100))
        XCTAssertNil(color(layout, at: body.location)); XCTAssertNotNil(color(layout, at: body.location + 500))
        XCTAssertNil(color(layout, at: body.location + 600))
        let second = markdown.codeBlocks[1].body
        coordinator.update(blocks: markdown.codeBlocks[1...1], visible: second); try await settle()
        XCTAssertNil(color(layout, at: body.location + 500))
        let last = await parser.last()
        XCTAssertEqual(last?.language, "nix", "Known engine languages outside the picker catalog must reach the parser")
        coordinator.update(blocks: markdown.codeBlocks[0...0], visible: NSRange(location: body.location, length: 100))
        try await Task.sleep(for: .milliseconds(400))
        await assertCount(parser, 3, "Offscreen parsed bodies are pruned rather than retained across thousands of blocks")
        edit(editor, markdown, coordinator, range: NSRange(location: body.location, length: 0), text: "x")
        XCTAssertNil(color(layout, at: body.location), "Crossing the20k limit clears mapped colors immediately")
        coordinator.update(blocks: markdown.codeBlocks[0...0], visible: NSRange(location: body.location, length: 100))
        try await settle(); await assertCount(parser, 3)
    }

    @MainActor func testDenseMultilineColorsDoNotExtendViewportLayout() async throws {
        let parser = Parser(dense: true)
        let (editor, markdown) = makeEditor("```javascript\n" + String(repeating: ";;;;;;;;;\n", count: 2_000) + "```")
        let coordinator = ComposerCodeHighlighting(editor: editor) { try await parser.parse($0, $1) }
        defer { coordinator.reset() }
        let layout = try XCTUnwrap(editor.layoutManager), container = try XCTUnwrap(editor.textContainer)
        layout.ensureLayout(forBoundingRect: NSRect(x: 0, y: 0, width: 480, height: 180), in: container)
        let before = layout.firstUnlaidCharacterIndex(), body = markdown.codeBlocks[0].body
        XCTAssertLessThan(before, 1_000)
        coordinator.update(blocks: markdown.codeBlocks[...], visible: NSRange(location: body.location, length: 100))
        try await settle(); await assertCount(parser, 1)
        XCTAssertNotNil(color(layout, at: body.location + 99))
        XCTAssertNil(color(layout, at: body.location + 100))
        XCTAssertLessThanOrEqual(layout.firstUnlaidCharacterIndex(), before)
    }

    @MainActor func testMappedDecorationEndpointsExcludeBoundaryInsertions() async throws {
        let cases: [(NSRange, String, NSRange)] = [
            (NSRange(location: 0, length: 0), "XY", NSRange(location: 2, length: 6)),
            (NSRange(location: 6, length: 0), "XY", NSRange(location: 0, length: 6)),
            (NSRange(location: 3, length: 0), "XY", NSRange(location: 0, length: 8)),
            (NSRange(location: 0, length: 2), "X", NSRange(location: 0, length: 5)),
            (NSRange(location: 4, length: 2), "X", NSRange(location: 0, length: 5)),
            (NSRange(location: 1, length: 4), "", NSRange(location: 0, length: 2)),
            (NSRange(location: 0, length: 6), "XY", NSRange(location: 0, length: 2)),
            (NSRange(location: 0, length: 6), "", NSRange(location: 0, length: 0)),
        ]
        for (replacement, text, expected) in cases {
            let gate = Gate()
            let (editor, markdown) = makeEditor("```swift\nabcdef\n```")
            let coordinator = ComposerCodeHighlighting(editor: editor) { try await gate.parse($0, $1) }
            let layout = try XCTUnwrap(editor.layoutManager), body = markdown.codeBlocks[0].body
            coordinator.update(blocks: markdown.codeBlocks[...], visible: NSRange(location: body.location, length: 100))
            try await settle(); await assertCount(gate, 1)
            await gate.complete(0, color: 0x112233); try await settle()
            edit(editor, markdown, coordinator, range: NSRange(location: body.location + replacement.location, length: replacement.length), text: text)
            let length = 6 - replacement.length + text.utf16.count
            for offset in 0..<max(1, length) {
                XCTAssertEqual(color(layout, at: body.location + offset) != nil, NSLocationInRange(offset, expected), "Replacement \(replacement) with \(text), offset \(offset)")
            }
            coordinator.reset()
        }
    }

    @MainActor func testLanguageUsesJavaScriptWhitespaceWithoutReparsingTokens() async throws {
        let parser = Parser()
        let (editor, markdown) = makeEditor("")
        let coordinator = ComposerCodeHighlighting(editor: editor) { try await parser.parse($0, $1) }
        defer { coordinator.reset() }
        for (info, expected) in [("\u{FEFF}swift title=file", "swift"), ("\u{0085}swift", "\u{0085}swift"), ("swift\u{0085}metadata", "swift\u{0085}metadata"), ("JS metadata", "JS"), ("GITIGNORE", "GITIGNORE")] {
            coordinator.reset()
            editor.string = "```" + info + "\nvalue\n```"; markdown.finishEditing()
            coordinator.update(blocks: markdown.codeBlocks[...], visible: markdown.codeBlocks[0].body)
            try await settle()
            let request = await parser.last()
            XCTAssertEqual(request?.language, expected)
        }
    }

    @MainActor func testOversizedAndPlainBodiesSkipWorkAndLongWhitespaceKeepsLanguageMeaning() async throws {
        let parser = Parser()
        let (editor, markdown) = makeEditor("```swift\n" + String(repeating: "x", count: 20_001) + "\n```")
        let coordinator = ComposerCodeHighlighting(editor: editor) { try await parser.parse($0, $1) }
        defer { coordinator.reset() }
        coordinator.update(blocks: markdown.codeBlocks[...], visible: markdown.codeBlocks[0].body)
        try await settle(); await assertCount(parser, 0)
        editor.string = "```" + String(repeating: " ", count: 1_000) + "nix title=example\nlet value = 1;\n```"; markdown.finishEditing()
        let body = markdown.codeBlocks[0].body
        coordinator.update(blocks: markdown.codeBlocks[...], visible: body); try await settle()
        let last = await parser.last()
        XCTAssertEqual(last?.language, "nix")
        let layout = try XCTUnwrap(editor.layoutManager)
        XCTAssertNotNil(color(layout, at: body.location))
        let info = NSRange(location: 3, length: markdown.codeBlocks[0].opening.length - 3)
        edit(editor, markdown, coordinator, range: info, text: "text")
        coordinator.update(blocks: markdown.codeBlocks[...], visible: markdown.codeBlocks[0].body)
        try await settle()
        await assertCount(parser, 2)
        XCTAssertNotNil(color(layout, at: markdown.codeBlocks[0].body.location), "Plain code resolves its theme foreground through the same parser pipeline")
        edit(editor, markdown, coordinator, range: NSRange(location: 3, length: 4), text: "gitignore")
        coordinator.update(blocks: markdown.codeBlocks[...], visible: markdown.codeBlocks[0].body); try await settle()
        let ignore = await parser.last()
        XCTAssertEqual(ignore?.language, "ini")
    }

    @MainActor private func makeEditor(_ source: String) -> (NSTextView, ComposerMarkdown) {
        _ = NSApplication.shared
        let editor = NSTextView(frame: NSRect(x: 0, y: 0, width: 480, height: 180))
        editor.textContainerInset = .zero; editor.textContainer?.lineFragmentPadding = 0
        editor.textContainer?.widthTracksTextView = false
        editor.textContainer?.containerSize = NSSize(width: 480, height: CGFloat.greatestFiniteMagnitude)
        let markdown = ComposerMarkdown(); markdown.attach(to: editor)
        editor.string = source; markdown.finishEditing()
        return (editor, markdown)
    }
    @MainActor private func edit(_ editor: NSTextView, _ markdown: ComposerMarkdown, _ coordinator: ComposerCodeHighlighting, range: NSRange, text: String) {
        coordinator.willEdit(replaced: range, delta: text.utf16.count - range.length)
        editor.textStorage?.replaceCharacters(in: range, with: text)
        markdown.finishEditing(); coordinator.finishEditing(blocks: markdown.blocks(intersecting: coordinator.visible))
    }
    @MainActor private func color(_ layout: NSLayoutManager, at index: Int) -> NSColor? {
        layout.temporaryAttribute(.foregroundColor, atCharacterIndex: index, effectiveRange: nil) as? NSColor
    }
    @MainActor private func settle() async throws { try await Task.sleep(for: .milliseconds(60)) }
    @MainActor private func assertCount(_ parser: Parser, _ expected: Int, _ message: String = "", file: StaticString = #filePath, line: UInt = #line) async {
        let count = await parser.count(); XCTAssertEqual(count, expected, message, file: file, line: line)
    }
    @MainActor private func assertCount(_ parser: Gate, _ expected: Int, _ message: String = "", file: StaticString = #filePath, line: UInt = #line) async {
        let count = await parser.count(); XCTAssertEqual(count, expected, message, file: file, line: line)
    }
}
