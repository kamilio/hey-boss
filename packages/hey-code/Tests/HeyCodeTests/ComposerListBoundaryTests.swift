import Foundation
import XCTest
@testable import HeyCode

final class ComposerListBoundaryTests: XCTestCase {
    private func edit(_ marked: String, backward: Bool = true, excluding: [NSRange] = [], literalLines: Set<Int> = []) -> String? {
        let caret = (marked as NSString).range(of: "|").location
        let text = marked.replacingOccurrences(of: "|", with: "") as NSString
        let parsed = ComposerList.parse(text, range: NSRange(location: 0, length: text.length), excluding: excluding + literalLines.map { NSRange(location: $0, length: 1) })
        guard let result = ComposerList.boundary(text, selection: NSRange(location: caret, length: 0), presentation: parsed, backward: backward, excluding: excluding, literalLines: literalLines) else { return nil }
        let changed = NSMutableString(string: text as String)
        changed.replaceCharacters(in: result.range, with: result.replacement)
        changed.insert("|", at: result.cursor)
        return changed as String
    }

    func testRootBackspaceUnwrapsInsteadOfDeletingHiddenMarkerCharacters() {
        XCTAssertEqual(edit("- |first"), "|first")
        XCTAssertEqual(edit("  007. |first"), "|first")
        XCTAssertEqual(edit("- first\n- |second"), "- first\n\n|second")
        XCTAssertEqual(edit("- |first\n  - child\n- second"), "|first\n  - child\n- second")
        XCTAssertEqual(edit("- [X] |done"), "|done")
    }

    func testNestedBackspaceCopiesParentMarkerAndPreservesDescendantSource() {
        XCTAssertEqual(edit("- parent\n  7. |child\n    + grand\n  8. sibling\n- next"), "- parent\n- |child\n    + grand\n  8. sibling\n- next")
        XCTAssertEqual(edit("009) parent\n  * |child\n    - grand\n017) next\n  6. nested\n098) last"), "009) parent\n010) |child\n    - grand\n011) next\n  6. nested\n012) last")
        XCTAssertEqual(edit("\t- parent\n\t  + |child"), "\t- parent\n\t- |child")
    }

    func testNestedTasksKeepStateAndCopyParentMarkerSpacing() {
        XCTAssertEqual(edit("-\t[ ] parent\n  -  [X]  |done\n- [ ] next"), "-\t[ ] parent\n-\t[x]  |done\n- [ ] next")
    }

    func testDifferentItemTypesJoinPreviousTextblock() {
        XCTAssertEqual(edit("- parent\n  - [x] |task\n  - [ ] next"), "- parent|task\n  - [ ] next")
        XCTAssertEqual(edit("- [ ] parent\n  1. |ordinary\n  2. next"), "- [ ] parent|ordinary\n  2. next")
        XCTAssertEqual(edit("- parent\n  - [x] |child\n    - grand\n  - [ ] second\n- sibling"), "- parent|child\n  - [x] \n    - grand\n  - [ ] second\n- sibling")
        XCTAssertEqual(edit("- [x] parent\n  - |child\n    - grand\n  - second\n- [ ] sibling"), "- [x] parent|child\n  - \n    - grand\n  - second\n- [ ] sibling")
    }

    func testForwardJoinsBodiesWithoutRenumberingRemainingMarkers() {
        XCTAssertEqual(edit("001. first|\n002. second\n003. third", backward: false), "001. first|second\n003. third")
        XCTAssertEqual(edit("- parent|\n  - child\n  - sibling", backward: false), "- parent|child\n  - sibling")
        XCTAssertEqual(edit("- parent\n  - child|\n- next", backward: false), "- parent\n  - child|next")
        XCTAssertEqual(edit("- [x] task|\n- bullet", backward: false), "- [x] task|bullet")
        XCTAssertEqual(edit("plain|\n- list", backward: false), "plain|list")
        XCTAssertEqual(edit("|\n- list", backward: false), "|list")
    }

    func testForwardJoiningKeepsOnlyContainersNeededByDescendants() {
        XCTAssertEqual(edit("- parent|\n  - child\n    - grand\n  - second\n- sibling", backward: false), "- parent|child\n  - \n    - grand\n  - second\n- sibling")
        XCTAssertEqual(edit("- [x] a|\n- b\n  - grand\n- c", backward: false), "- [x] a|b\n- \n  - grand\n- c")
        XCTAssertEqual(edit("- a|\n1. b\n  - grand\n2. c", backward: false), "- a|b\n  - grand\n2. c")
        XCTAssertEqual(edit("- p\n  - a|\n- b\n  - grand\n- c", backward: false), "- p\n  - a|b\n  - grand\n- c")
        XCTAssertEqual(edit("plain|\n- b\n  - grand\n- c", backward: false), "plain|b\n- \n  - grand\n- c")
        XCTAssertEqual(edit("|\n- b\n  - grand\n- c", backward: false), "|b\n- \n  - grand\n- c")
    }

    func testListParagraphJoinsConsumeSerializationSeparator() {
        XCTAssertEqual(edit("- first|\n\nparagraph", backward: false), "- first|paragraph")
        XCTAssertEqual(edit("- first\n\n|paragraph"), "- first|paragraph")
        XCTAssertEqual(edit("- first|\nparagraph", backward: false), "- first|paragraph")
        XCTAssertEqual(edit("- first\n|paragraph"), "- first|paragraph")
        XCTAssertEqual(edit("- first|\n\n\nparagraph", backward: false), "- first|\n\nparagraph")
        XCTAssertEqual(edit("- first\n\n|\nparagraph"), "- first|\n\nparagraph")
        XCTAssertNil(edit("- first\n|\nparagraph"))
        XCTAssertNil(edit("- first\n\n|"))
    }

    func testForwardStructuralBlocksKeepTheirOwnBoundaryRules() {
        XCTAssertEqual(edit("- first|\n# Heading", backward: false), "- first|Heading")
        XCTAssertEqual(edit("- first|\n> quote\n> next", backward: false), "- first|quote\n> next")
        XCTAssertEqual(edit("- first|\n\n# Heading", backward: false), "- first|\n# Heading")
        XCTAssertNil(edit("- first|\n---\nparagraph", backward: false))
    }

    func testLiteralInputUndoParagraphsJoinWithTheirMarkersIntact() {
        XCTAssertEqual(edit("- a\n\n|# text", literalLines: [5]), "- a|# text")
        XCTAssertEqual(edit("- a|\n\n# text", backward: false, literalLines: [5]), "- a|# text")
        XCTAssertEqual(edit("- a|\n# text", backward: false, literalLines: [4]), "- a|# text")
        XCTAssertEqual(edit("- a\n\n|- text", literalLines: [5]), "- a|- text")
        XCTAssertEqual(edit("- a|\n- text", backward: false, literalLines: [4]), "- a|- text")
    }

    func testCodeBoundaryConsumesDeleteWithoutJoining() {
        let text = "- first\n```\n- code\n```"
        let fence = (text as NSString).range(of: "```\n- code\n```", options: .literal)
        XCTAssertEqual(edit("- first|\n```\n- code\n```", backward: false, excluding: [fence]), "- first|\n```\n- code\n```")
        XCTAssertNil(edit("- first\n```\n- |code\n```", excluding: [fence]))
    }

    func testOrdinaryCharactersAndSelectionsUseNativeDeletion() {
        XCTAssertNil(edit("- bo|dy"))
        XCTAssertNil(edit("- bo|dy", backward: false))
        XCTAssertNil(edit("plain|\ntext", backward: false))
        XCTAssertNil(edit("plain\n|text"))
        let text: NSString = "- body"
        let parsed = ComposerList.parse(text, range: NSRange(location: 0, length: text.length))
        XCTAssertNil(ComposerList.boundary(text, selection: NSRange(location: 2, length: 1), presentation: parsed, backward: true))
    }
}
