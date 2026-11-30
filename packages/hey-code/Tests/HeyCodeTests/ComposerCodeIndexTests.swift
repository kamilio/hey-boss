import AppKit
import XCTest
@testable import HeyCode

final class ComposerCodeIndexTests: XCTestCase {
    @MainActor private func make(_ source: String) -> (NSTextView, ComposerMarkdown) {
        _ = NSApplication.shared
        let editor = NSTextView(), markdown = ComposerMarkdown()
        markdown.attach(to: editor); editor.string = source; markdown.finishEditing()
        return (editor, markdown)
    }

    @MainActor func testBlocksKeepExactSourceRangesAndShareFenceGrammar() throws {
        let source = "before\n````swift\n🦀 first\n```\n~~~\nlast\n````` \t\nafter\n~~~text\nsecond" as NSString
        let (_, markdown) = make(source as String)
        let first = try XCTUnwrap(markdown.codeBlocks.first)
        XCTAssertEqual(markdown.codeBlocks.count, 2)
        XCTAssertEqual(source.substring(with: first.opening), "````swift")
        XCTAssertEqual(source.substring(with: first.body), "🦀 first\n```\n~~~\nlast")
        XCTAssertEqual(source.substring(with: try XCTUnwrap(first.closing)), "````` \t")
        XCTAssertEqual(first.fence, "````")
        XCTAssertEqual(first.range, NSUnionRange(first.opening, try XCTUnwrap(first.closing)))
        let second = markdown.codeBlocks[1]
        XCTAssertEqual(source.substring(with: second.opening), "~~~text")
        XCTAssertEqual(source.substring(with: second.body), "second")
        XCTAssertNil(second.closing)
        XCTAssertEqual(NSMaxRange(second.range), source.length)
        XCTAssertTrue(markdown.spans.isEmpty, "Inline syntax inside fenced code remains literal")
        XCTAssertEqual(Array(markdown.blocks(intersecting: first.body)), [first])
        XCTAssertEqual(Array(markdown.blocks(intersecting: second.body)), [second])
        XCTAssertTrue(markdown.blocks(intersecting: NSRange(location: 0, length: 2)).isEmpty)

        for literal in ["```swift", "  ```swift\n**plain**", "```bad`info\nplain", "~~text\nplain"] {
            let (_, index) = make(literal)
            XCTAssertTrue(index.codeBlocks.isEmpty, literal)
        }
        let (_, indented) = make("  ```swift\n**plain**")
        XCTAssertEqual(indented.spans.map(\.mark), [.bold], "Indented source is not a column-zero code fence")
        let (_, escapedNewline) = make("prefix\\\n```swift\nbody\n```")
        XCTAssertEqual(escapedNewline.codeBlocks.count, 1, "A backslash before LF does not hide the next source line's fence")
    }

    @MainActor func testEmptyAndUnfinishedBlocksTrackTheFirstBodyCharacter() throws {
        let (editor, markdown) = make("```swift")
        XCTAssertTrue(markdown.codeBlocks.isEmpty)
        let storage = try XCTUnwrap(editor.textStorage)
        storage.replaceCharacters(in: NSRange(location: storage.length, length: 0), with: "\n")
        XCTAssertEqual(markdown.codeBlocks.count, 1)
        XCTAssertEqual(markdown.codeBlocks[0].body, NSRange(location: storage.length, length: 0))
        storage.replaceCharacters(in: NSRange(location: storage.length, length: 0), with: "🦀")
        XCTAssertEqual(markdown.codeBlocks[0].body.length, 2)
        XCTAssertEqual(NSMaxRange(markdown.codeBlocks[0].body), storage.length)
        storage.replaceCharacters(in: NSRange(location: storage.length, length: 0), with: "tail")
        XCTAssertEqual(markdown.codeBlocks[0].body.length, 6, "Plain tail typing rebases the unclosed body")
        storage.replaceCharacters(in: NSRange(location: storage.length - 4, length: 4), with: "")
        XCTAssertEqual(markdown.codeBlocks[0].body.length, 2)
        storage.replaceCharacters(in: NSRange(location: 0, length: storage.length), with: "```swift\n```")
        let block = try XCTUnwrap(markdown.codeBlocks.first)
        XCTAssertEqual(block.body, NSRange(location: try XCTUnwrap(block.closing).location, length: 0))
        storage.replaceCharacters(in: NSRange(location: 0, length: storage.length), with: "")
        XCTAssertTrue(markdown.codeBlocks.isEmpty, "Deleting a block must remove all cached ranges")
    }

    @MainActor func testFenceLanguageAndClosingSuffixEditsReparseTheirMeaning() throws {
        let fixtures = [
            "```swift\n**literal**\n```",
            "```swift\nbody\n``` trailing",
            "~~~text\nbody\n~~~ \t",
            "```lang\r suffix\nbody\n```\r",
            "before\n````lang\nbody\n```\n**still code**",
        ]
        for source in fixtures {
            for insertion in ["x", " ", "`", "~", "\n", "\\\n", "🦀"] {
                let boundaries = source.indices.map { $0.utf16Offset(in: source) } + [source.utf16.count]
                for offset in boundaries {
                    let (editor, markdown) = make(source)
                    let storage = try XCTUnwrap(editor.textStorage)
                    storage.replaceCharacters(in: NSRange(location: offset, length: 0), with: insertion)
                    let (_, fresh) = make(editor.string)
                    XCTAssertEqual(markdown.codeBlocks, fresh.codeBlocks, "Insertion at \(offset): \(editor.string)")
                    XCTAssertEqual(markdown.spans, fresh.spans, "Inline state after insertion at \(offset): \(editor.string)")
                    storage.replaceCharacters(in: NSRange(location: offset, length: insertion.utf16.count), with: "")
                    let (_, restored) = make(source)
                    XCTAssertEqual(editor.string, source)
                    XCTAssertEqual(markdown.codeBlocks, restored.codeBlocks, "Restored fence metadata at \(offset): \(source)")
                }
            }
        }
    }

    @MainActor func testMixedEditsRebaseCodeAndInlineRangesTogether() throws {
        let (editor, markdown) = make("**before**\n```swift\n🦀 value\n```\n*after*\n~~~\nopen")
        let storage = try XCTUnwrap(editor.textStorage)
        var random: UInt32 = 614_312
        func next() -> Int { random = random &* 1_664_525 &+ 1_013_904_223; return Int(random) }
        let inserts = ["x", " ", "\t", "\n", "\n\n", "`", "```", "````", "~~~", "**", "_", "\\\n", "🦀", "e\u{301}", "swift"]
        for step in 0..<400 {
            let source = editor.string
            let offsets = source.indices.map { $0.utf16Offset(in: source) } + [source.utf16.count]
            let first = next() % offsets.count
            let count = step % 3 == 0 ? 0 : min(offsets.count - first - 1, 1 + next() % 5)
            let range = NSRange(location: offsets[first], length: offsets[first + count] - offsets[first])
            let insertion = step % 4 == 0 ? "" : inserts[next() % inserts.count]
            let expected = (source as NSString).replacingCharacters(in: range, with: insertion)
            storage.replaceCharacters(in: range, with: insertion)
            let (_, fresh) = make(expected)
            XCTAssertEqual(editor.string, expected)
            XCTAssertEqual(markdown.codeBlocks, fresh.codeBlocks, "Stale block metadata after edit \(step): \(expected)")
            XCTAssertEqual(markdown.spans, fresh.spans, "Stale inline metadata after edit \(step): \(expected)")
        }
    }

    @MainActor func testLargePlainAndCodeTypingKeepBoundedMetadata() throws {
        let source = "prefix\n```swift\n" + String(repeating: "plain code without delimiters ", count: 4_000)
        let (editor, markdown) = make(source)
        let storage = try XCTUnwrap(editor.textStorage), initial = try XCTUnwrap(markdown.codeBlocks.first)
        for _ in 0..<200 {
            storage.replaceCharacters(in: NSRange(location: storage.length, length: 0), with: "x")
            XCTAssertEqual(markdown.codeBlocks.count, 1)
            XCTAssertEqual(markdown.codeBlocks[0].opening, initial.opening)
            XCTAssertEqual(NSMaxRange(markdown.codeBlocks[0].body), storage.length)
        }
        let middle = initial.body.location + 50_000
        storage.replaceCharacters(in: NSRange(location: middle, length: 0), with: "🦀")
        XCTAssertEqual(markdown.codeBlocks[0].body.length, initial.body.length + 202)
        XCTAssertEqual(Array(markdown.blocks(intersecting: NSRange(location: middle, length: 1))), markdown.codeBlocks)
        storage.replaceCharacters(in: NSRange(location: 0, length: 0), with: "header ")
        XCTAssertEqual(markdown.codeBlocks[0].opening.location, initial.opening.location + 7)
        XCTAssertTrue(markdown.spans.isEmpty)
    }
}
