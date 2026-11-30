import Foundation
import XCTest
@testable import HeyCode

final class ComposerCodeBlockTests: XCTestCase {
    private func source(_ marked: String) -> (NSString, NSRange) {
        let text = marked as NSString
        let caret = text.range(of: "|")
        if caret.location != NSNotFound {
            return (text.replacingCharacters(in: caret, with: "") as NSString, NSRange(location: caret.location, length: 0))
        }
        let opening = text.range(of: "‹"), closing = text.range(of: "›")
        let value = text.replacingCharacters(in: closing, with: "") as NSString
        return (value.replacingCharacters(in: opening, with: "") as NSString, NSRange(location: opening.location, length: closing.location - opening.location - 1))
    }
    private func applying(_ edit: ComposerCodeBlock.Edit, to text: NSString) -> String {
        let changed = text.replacingCharacters(in: edit.range, with: edit.text) as NSString
        if edit.selection.length == 0 { return changed.replacingCharacters(in: edit.selection, with: "|") }
        let end = changed.replacingCharacters(in: NSRange(location: NSMaxRange(edit.selection), length: 0), with: "›") as NSString
        return end.replacingCharacters(in: NSRange(location: edit.selection.location, length: 0), with: "‹")
    }

    private func assertBoundary(_ before: String, key: UInt16, after: String, file: StaticString = #filePath, line: UInt = #line) throws {
        let (text, selection) = source(before)
        let block = try XCTUnwrap(ComposerCodeBlock.block(text, selection: selection), before, file: file, line: line)
        let nextStart = NSMaxRange(block.range) + 1
        let next = nextStart < text.length ? ComposerCodeBlock.block(text, selection: NSRange(location: nextStart, length: 0)) : nil
        let edit = try XCTUnwrap(ComposerCodeBlock.boundary(text, block: block, selection: selection, keyCode: key, nextBlock: next), before, file: file, line: line)
        XCTAssertEqual(applying(edit, to: text), after, before, file: file, line: line)
    }

    func testCodeBoundaryArrowsCreateOrSelectAdjacentParagraphs() throws {
        try assertBoundary("```swift\n|let x\n```", key: 126, after: "|\n```swift\nlet x\n```")
        for (before, after) in [
            ("```swift\nlet x|\n```", "```swift\nlet x\n```\n|"),
            ("~~~js\nlet x|", "~~~js\nlet x\n~~~\n|"),
            ("~~~js\n|", "~~~js\n~~~\n|"),
            ("```\n|```", "```\n```\n|"),
            ("```\n🦀|\n```\nnext", "```\n🦀\n```\n|next"),
            ("```\na|\n```\n~~~js\nb\n~~~", "```\na\n```\n~~~js\n|b\n~~~"),
        ] { try assertBoundary(before, key: 125, after: after) }
    }

    func testBackspaceUnwrapsCodeWithoutEscapingBodyOrMergingPreviousParagraph() throws {
        for (before, after) in [
            ("```swift\n|let x\n```", "|let x"),
            ("before\n~~~js\n|**literal**\n`x` \\_ 🦀\n~~~~ \t\nafter", "before\n|**literal**\n`x` \\_ 🦀\nafter"),
            ("before\n```\n|unfinished", "before\n|unfinished"),
            ("```\n|```", "|"),
            ("```\n|", "|"),
        ] { try assertBoundary(before, key: 51, after: after) }
    }

    func testForwardDeleteRemovesEmptyCodeAndJoinsNextNodeWithoutNewline() throws {
        for (before, after) in [
            ("```\n|```", "|"),
            ("before\n```\n|```\nafter", "before\n|after"),
            ("before\n```\n|```", "before|"),
            ("```\n|", "|"),
            ("```\na|\n```", "```\na|\n```"),
            ("```\na|", "```\na|"),
            ("~~~js\na|\n~~~~ \t\n🦀 **b**\nafter", "~~~js\na|🦀 **b**\n~~~~ \t\nafter"),
            ("```swift\na|\n```\n~~~js\nb\nc\n~~~\nafter", "```swift\na|b\nc\n```\nafter"),
            ("```swift\na|\n```\n~~~js\nb", "```swift\na|b\n```"),
            ("```\na|\n```\n\nafter", "```\na|\n```\nafter"),
        ] { try assertBoundary(before, key: 117, after: after) }
    }

    func testCodeBoundaryLeavesInteriorCaretsSelectionsAndOtherKeysToEditor() throws {
        let cases: [(String, UInt16)] = [
            ("```\na|b\n```", 51), ("```\na|b\n```", 117),
            ("```\na|b\n```", 125), ("before\n```\n|a\n```", 126),
            ("```\n|a\n```", 123), ("```\n‹ab›\n```", 51),
        ]
        for (before, key) in cases {
            let (text, selection) = source(before)
            let block = try XCTUnwrap(ComposerCodeBlock.block(text, selection: selection))
            XCTAssertNil(ComposerCodeBlock.boundary(text, block: block, selection: selection, keyCode: key, nextBlock: nil), before)
        }
    }

    func testCodeMergeLengthensFencesOnlyForValidClosingLinesInMergedBody() throws {
        for (before, after) in [
            ("```swift title=x\na|\n``` \t\n~~~js\nb\n```\nc\n~~~\nafter", "````swift title=x\na|b\n```\nc\n```` \t\nafter"),
            ("before\n~~~js\n🦀|\n~~~~ \t\n```\nb\n~~~~~ \t\nc\n```", "before\n~~~~~~js\n🦀|b\n~~~~~ \t\nc\n~~~~~~ \t"),
            ("```swift\n``|\n```\n~~~\n`\nb\n~~~", "````swift\n``|`\nb\n````"),
            ("```swift\na|\n```\n~~~\nb\n````` trailing\n  ```\n~~~", "```swift\na|b\n````` trailing\n  ```\n```"),
        ] {
            try assertBoundary(before, key: 117, after: after)
            let (text, selection) = source(before)
            let block = try XCTUnwrap(ComposerCodeBlock.block(text, selection: selection))
            let next = try XCTUnwrap(ComposerCodeBlock.block(text, selection: NSRange(location: NSMaxRange(block.range) + 1, length: 0)))
            let edit = try XCTUnwrap(ComposerCodeBlock.boundary(text, block: block, selection: selection, keyCode: 117, nextBlock: next))
            let changed = text.replacingCharacters(in: edit.range, with: edit.text) as NSString
            let merged = try XCTUnwrap(ComposerCodeBlock.block(changed, selection: edit.selection))
            XCTAssertEqual(changed.substring(with: merged.body), text.substring(with: block.body) + text.substring(with: next.body))
        }
    }

    func testCodeBoundaryDoesNotSkipParagraphForLaterIndexedBlock() throws {
        let (text, selection) = source("```\na|\n```\nplain\n~~~\nb\n~~~")
        let block = try XCTUnwrap(ComposerCodeBlock.block(text, selection: selection))
        let next = try XCTUnwrap(ComposerCodeBlock.block(text, selection: text.range(of: "~~~")))
        let cases: [(UInt16, String)] = [
            (125, "```\na\n```\n|plain\n~~~\nb\n~~~"),
            (117, "```\na|plain\n```\n~~~\nb\n~~~"),
        ]
        for (key, after) in cases {
            let edit = try XCTUnwrap(ComposerCodeBlock.boundary(text, block: block, selection: selection, keyCode: key, nextBlock: next))
            XCTAssertEqual(applying(edit, to: text), after)
        }
    }

    func testNewlinesPreserveLiteralFencesAndCodeIndentation() throws {
        for (before, after) in [
            ("```swift|", "```swift\n|"),
            ("~~~any `info`|", "~~~any `info`\n|"),
            ("```swift|\nlet x\n```", "```swift\n|\nlet x\n```"),
            ("```\n- item|\n```", "```\n- item\n|\n```"),
            ("```\n  foo|\n```", "```\n  foo\n  |\n```"),
            ("```\n\t  foo|\n```", "```\n\t  foo\n\t  |\n```"),
            ("```\n  |  foo\n```", "```\n  \n  |  foo\n```"),
            ("```\n  a‹bc\nother›z\n```", "```\n  a\n  |z\n```"),
            ("~~~js\nfoo\n~~~~ \t|\nrest", "~~~js\nfoo\n~~~~ \t\n|\nrest"),
            ("```\n🦀 λ|\n```", "```\n🦀 λ\n|\n```"),
        ] {
            let (text, selection) = source(before)
            let edit = try XCTUnwrap(ComposerCodeBlock.newline(text, selection: selection), before)
            XCTAssertEqual(applying(edit, to: text), after, before)
        }
    }

    func testBlankLineExitClosesUnfinishedCodeAndPreservesExistingClose() throws {
        for (before, after) in [
            ("```\nfoo\n\n|", "```\nfoo\n```\n|"),
            ("````swift\nfoo\n \t\n  |", "````swift\nfoo\n````\n|"),
            ("~~~js\nfoo\n\n|\n~~~~ \t\nnext", "~~~js\nfoo\n~~~~ \t\n|\nnext"),
            ("```\n\n\n|", "```\n```\n|"),
        ] {
            let (text, selection) = source(before)
            let edit = try XCTUnwrap(ComposerCodeBlock.newline(text, selection: selection), before)
            XCTAssertEqual(applying(edit, to: text), after, before)
        }
    }

    func testIndentAndOutdentFollowCodeSelectionsWithoutListEditing() throws {
        let cases: [(String, Bool, String)] = [
            ("```\n- it|em\n```", false, "```\n- it  |em\n```"),
            ("```\n  f|oo\n```", true, "```\nf|oo\n```"),
            ("```\n\tf|oo\n```", true, "```\nf|oo\n```"),
            ("```\n f|oo\n```", true, "```\nf|oo\n```"),
            ("```\nf|oo\n```", true, "```\nf|oo\n```"),
            ("```\n‹foo\n\nbar›\n```", false, "```\n  ‹foo\n\n  bar›\n```"),
            ("```\n‹foo\n›bar\n```", false, "```\n  ‹foo\n›bar\n```"),
            ("```\n ‹ foo\n\tbar›\n```", true, "```\n‹foo\nbar›\n```"),
            ("```\n  |foo\n```", true, "```\n|foo\n```"),
            ("```\n‹🦀 λ\nβ›\n```", false, "```\n  ‹🦀 λ\n  β›\n```"),
        ]
        for (before, outdent, after) in cases {
            let (text, selection) = source(before)
            let edit = try XCTUnwrap(ComposerCodeBlock.indent(text, selection: selection, outdent: outdent), before)
            XCTAssertEqual(applying(edit, to: text), after, before)
        }
    }

    func testRecognitionUsesWholeColumnZeroFencesAndMatchingClosingLengths() throws {
        for marked in ["plain|", "  ```swift|", "```bad`info|", "``code|", "```\ncode\n```\nplain|", "```\n‹code\n```\nplain›"] {
            let (text, selection) = source(marked)
            XCTAssertNil(ComposerCodeBlock.newline(text, selection: selection), marked)
            XCTAssertNil(ComposerCodeBlock.indent(text, selection: selection, outdent: false), marked)
            XCTAssertFalse(ComposerCodeBlock.containsSelection(text, selection: selection), marked)
        }
        for marked in ["````swift\n```\nbody|", "~~~\n```\nbody|", "```\n``` trailing\nbody|", "```\n‹🦀 code›\n```"] {
            let (text, selection) = source(marked)
            XCTAssertNotNil(ComposerCodeBlock.newline(text, selection: selection), marked)
            XCTAssertTrue(ComposerCodeBlock.containsSelection(text, selection: selection), marked)
        }
        for selection in [NSRange(location: NSNotFound, length: 0), NSRange(location: 4, length: 100), NSRange(location: -1, length: 0)] {
            XCTAssertNil(ComposerCodeBlock.newline("```\ncode", selection: selection))
            XCTAssertNil(ComposerCodeBlock.indent("```\ncode", selection: selection, outdent: false))
        }
    }
}
