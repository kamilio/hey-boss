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
