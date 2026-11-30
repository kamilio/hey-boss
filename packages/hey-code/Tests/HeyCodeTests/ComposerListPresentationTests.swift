import Foundation
import XCTest
@testable import HeyCode

final class ComposerListPresentationTests: XCTestCase {
    private func parse(_ text: String, excluding: [NSRange] = [], input: ComposerList.Input = .init()) -> ComposerList.Presentation {
        let source = text as NSString
        return ComposerList.parse(source, range: NSRange(location: 0, length: source.length), excluding: excluding, input: input)
    }

    func testExactMarkersAndPunctuationCreateSeparateSiblingGroups() {
        let text = "- a\n- b\n* c\n+ d\n1. e\n09. f\n2) g\n- [ ] h\n- [X] i\n- j"
        let source = text as NSString, parsed = parse(text)
        XCTAssertEqual(parsed.items.map(\.group), [0, 0, 1, 2, 3, 3, 4, 5, 5, 6])
        XCTAssertEqual(parsed.groups.map(\.kind), [.bullet("-"), .bullet("*"), .bullet("+"), .ordered("."), .ordered(")"), .task, .bullet("-")])
        XCTAssertTrue(parsed.groups.allSatisfy { $0.parent == nil })
        XCTAssertEqual(parsed.items.map { source.substring(with: $0.marker) }, ["-", "-", "*", "+", "1.", "09.", "2)", "- [ ]", "- [X]", "-"])
        XCTAssertEqual(parsed.groups[3].widestMarkerLength, 3)
        XCTAssertEqual(parsed.items[7].checked, false)
        XCTAssertEqual(parsed.items[8].checked, true)
        XCTAssertNil(parsed.items[9].checked)
    }

    func testNestedGroupsReturnToParentAndDoNotMergeDifferentParentItems() {
        let text = "- parent\n  1. child\n    + grand\n  2. sibling\n- second\n  003. other child"
        let source = text as NSString, parsed = parse(text)
        XCTAssertEqual(parsed.items.map(\.group), [0, 1, 2, 1, 0, 3])
        XCTAssertEqual(parsed.groups.map(\.parent), [nil, 0, 1, 0])
        XCTAssertEqual(parsed.groups.map(\.widestMarkerLength), [1, 2, 1, 4])
        XCTAssertEqual(parsed.groups[0].range, NSRange(location: 0, length: source.length))
        XCTAssertEqual(source.substring(with: parsed.groups[1].range), "  1. child\n    + grand\n  2. sibling")
        XCTAssertEqual(source.substring(with: parsed.groups[3].range), "  003. other child")
    }

    func testTabsAndSpacesNestByExactPrefixRatherThanVisualColumn() {
        let parsed = parse("- root\n\t- tab\n\t\t- deep\n    - spaces\n\t- tab again")
        XCTAssertEqual(parsed.items.map(\.group), [0, 1, 2, 3, 4])
        XCTAssertEqual(parsed.groups.map(\.parent), [nil, 0, 1, 0, 0])
        XCTAssertEqual(parsed.items.map { $0.indent.length }, [0, 1, 2, 4, 1])
    }

    func testFirstIndentedItemIsRootAndIncompatibleRootIndentCanReuseGroup() {
        let text = "\t- first\n  - second\n - third\n   - nested\n\t+ new kind"
        let source = text as NSString, parsed = parse(text)
        XCTAssertEqual(parsed.items.map(\.group), [0, 0, 0, 1, 2])
        XCTAssertEqual(parsed.groups.map(\.parent), [nil, 0, nil])
        XCTAssertEqual(parsed.items.map { source.substring(with: $0.indent) }, ["\t", "  ", " ", "   ", "\t"])
        XCTAssertEqual(parse("  - first").groups.first?.parent, nil)
    }

    func testRestoredTasksKeepMarkerSpacesCaseAndGreedyContentSpacing() {
        let text = "- [ ]\n-\t[x]\tcompleted\n-  [X]  upper\n- [x]text\n*\t[x] bullet\n+\t[ ] bullet\n- [q] invalid\n-\u{FEFF}[x] literal\n- [x]\u{FEFF} trailing"
        let source = text as NSString, parsed = parse(text)
        XCTAssertEqual(parsed.items.count, 8)
        XCTAssertEqual(parsed.items.prefix(3).map(\.checked), [false, true, true])
        XCTAssertTrue(parsed.items.dropFirst(3).allSatisfy { $0.checked == nil })
        XCTAssertEqual(parsed.items.prefix(3).map { source.substring(with: $0.marker) }, ["- [ ]", "-\t[x]", "-  [X]"])
        XCTAssertEqual(parsed.items.map { source.substring(with: $0.body) }, ["", "completed", "upper", "[x]text", "[x] bullet", "[ ] bullet", "[q] invalid", "[x]\u{FEFF} trailing"])
        XCTAssertEqual(parsed.items[2].prefix.length, 8)
        XCTAssertEqual(parsed.groups.first?.kind, .task)
        // Enter/Tab intentionally use the separate plain-source helper grammar.
        let oldEdit = ComposerList.newline("-  [x] text", selection: NSRange(location: 11, length: 0))
        XCTAssertEqual(oldEdit?.replacement, "\n- ")
    }

    func testHugeOrderedMarkersPreserveZerosAndPunctuationWithoutNumberConversion() {
        let digits = String(repeating: "0", count: 100_000) + "7"
        let text = digits + ") first\n1) next", source = text as NSString, parsed = parse(text)
        XCTAssertEqual(parsed.groups.count, 1)
        XCTAssertEqual(parsed.groups[0].kind, .ordered(")"))
        XCTAssertEqual(parsed.groups[0].widestMarkerLength, 100_002)
        XCTAssertEqual(parsed.items[0].marker, NSRange(location: 0, length: 100_002))
        XCTAssertEqual(source.substring(with: parsed.items[0].body), "first")
        XCTAssertEqual(source.character(at: NSMaxRange(parsed.items[0].marker) - 1), 41)
        XCTAssertEqual(parsed.items[1].marker.length, 2)
    }

    func testCodeExclusionsAndNonListLinesEndGroups() {
        let text = "- before\n```\n- code\n  001. code\n```\n- after\n  continuation paragraph\n  - new root\n\n- last\n"
        let source = text as NSString
        let fence = NSUnionRange(source.range(of: "```"), source.range(of: "```", options: .backwards))
        let parsed = parse(text, excluding: [fence])
        XCTAssertEqual(parsed.items.map { source.substring(with: $0.body) }, ["before", "after", "new root", "last"])
        XCTAssertEqual(parsed.groups.count, 4)
        XCTAssertTrue(parsed.groups.allSatisfy { $0.parent == nil })
        XCTAssertEqual(source.substring(with: parsed.groups[0].range), "- before")
        XCTAssertEqual(source.substring(with: parsed.groups[1].range), "- after")
        XCTAssertEqual(source.substring(with: parsed.groups[2].range), "  - new root")
    }

    func testEmptyMarkersTrailingLinesAndThematicBreaks() {
        XCTAssertTrue(parse("").items.isEmpty)
        XCTAssertTrue(parse("plain\n   \n-nospace\n1.nospace\n-\u{FEFF}\n1.\u{0085}").items.isEmpty)
        let parsed = parse("-\n1.\n+ \n*\t\n- [x]\n")
        XCTAssertEqual(parsed.items.count, 5)
        XCTAssertTrue(parsed.items.allSatisfy { $0.body.length == 0 })
        let text = "- before\n- - -\n* * *\n---\n  - - -\n- after"
        let source = text as NSString, rules = parse(text)
        XCTAssertEqual(rules.items.map { source.substring(with: $0.body) }, ["before", "- -", "after"])
        XCTAssertEqual(rules.groups.count, 2)
        XCTAssertEqual(rules.items.map(\.group), [0, 1, 1])
    }

    func testAffectedLineRangeKeepsAbsoluteUTF16Offsets() {
        let text = "🦀 prefix\n- café 🦊\n- e\u{301}\ntrailer", source = text as NSString
        let first = source.range(of: "- café"), last = source.range(of: "e\u{301}", options: .literal)
        let parsed = ComposerList.parse(source, range: NSRange(location: first.location + 2, length: NSMaxRange(last) - first.location - 2))
        XCTAssertEqual(parsed.items.map { source.substring(with: $0.body) }, ["café 🦊", "e\u{301}"])
        guard parsed.items.count == 2 else { return }
        XCTAssertEqual(parsed.items[0].prefix, NSRange(location: first.location, length: 2))
        XCTAssertEqual(parsed.items[0].body.length, 7)
        XCTAssertEqual(parsed.items[1].body.length, 2)
        XCTAssertEqual(parsed.groups[0].range, NSRange(location: first.location, length: NSMaxRange(last) - first.location))
        XCTAssertTrue(ComposerList.parse(source, range: NSRange(location: NSNotFound, length: 0)).items.isEmpty)
        XCTAssertTrue(ComposerList.parse(source, range: NSRange(location: source.length + 1, length: 0)).items.isEmpty)
    }

    func testTypedWhitespaceRemainsSparseAndDoesNotChangeRestoredGrammar() {
        let text = "-\u{00A0}body\n1.\u{FEFF}ordered\n-\u{00A0}[x]\u{00A0}task", source = text as NSString
        let starts: Set<Int> = [0, source.range(of: "1.").location, source.range(of: "-\u{00A0}[x]", options: .literal).location]
        XCTAssertTrue(parse(text).items.isEmpty)
        let typed = parse(text, input: .init(whitespaceLines: starts))
        XCTAssertEqual(typed.items.map { source.substring(with: $0.body) }, ["body", "ordered", "task"])
        XCTAssertEqual(typed.groups.map(\.kind), [.bullet("-"), .ordered("."), .task])
        XCTAssertEqual(parse(text, input: .init(whitespaceLines: [0])).items.count, 1)
        XCTAssertTrue(parse("-\u{0085}body", input: .init(whitespaceLines: [0])).items.isEmpty)
        XCTAssertTrue(parse("-\rbody", input: .init(whitespaceLines: [0])).items.isEmpty)
    }

    func testRetainedPrefixesPreserveExistingNodesAndLeadingBodySpaces() {
        let text = "-5\n- - -\n-  body\n1.foo", source = text as NSString
        let overrides = [0: 1, source.range(of: "- - -").location: 2, source.range(of: "-  body").location: 2, source.range(of: "1.foo").location: 2]
        let retained = parse(text, input: .init(prefixes: overrides))
        XCTAssertEqual(retained.items.map { source.substring(with: $0.body) }, ["5", "- -", " body", "foo"])
        XCTAssertEqual(parse(text).items.map { source.substring(with: $0.body) }, ["body"])
        XCTAssertTrue(parse("word", input: .init(prefixes: [0: 2])).items.isEmpty)
        XCTAssertTrue(parse("-x", input: .init(prefixes: [0: 2])).items.isEmpty)
        XCTAssertTrue(parse("- body", input: .init(prefixes: [0: 100])).items.isEmpty)
    }

    func testTaskConversionUndoRetainsOrdinaryBulletBody() {
        let text = "- [x] done", source = text as NSString
        XCTAssertEqual(parse(text).groups.map(\.kind), [.task])
        let undone = parse(text, input: .init(literalTaskLines: [0]))
        XCTAssertEqual(undone.groups.map(\.kind), [.bullet("-")])
        XCTAssertEqual(undone.items.map { source.substring(with: $0.body) }, ["[x] done"])
        let retained = parse("- [x]done", input: .init(prefixes: [0: 5]))
        XCTAssertEqual(retained.items.first?.checked, true)
        XCTAssertEqual(retained.items.first?.body, NSRange(location: 5, length: 4))
    }
}
