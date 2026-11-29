import AppKit
import XCTest
@testable import HeyCode

final class TranscriptTextTests: XCTestCase {
    func testBlockSpacingPreservesContentAndInlineStyles() throws {
        let text = transcriptText("Hello **world**.\n\nNext paragraph.\n\n- One\n- Two with `code`\n\n## Title\n\n[Link](https://example.com) and *emphasis*.", kind: "assistant")
        XCTAssertEqual(text.string, "Hello world.\nNext paragraph.\n•\tOne\n•\tTwo with code\nTitle\nLink and emphasis.")
        func attributes(_ value: String) -> [NSAttributedString.Key: Any] { text.attributes(at: (text.string as NSString).range(of: value).location, effectiveRange: nil) }
        XCTAssertEqual((attributes("Hello")[.paragraphStyle] as? NSParagraphStyle)?.paragraphSpacing, 10.4)
        XCTAssertEqual((attributes("One")[.paragraphStyle] as? NSParagraphStyle)?.paragraphSpacing, 4)
        XCTAssertEqual((attributes("Title")[.paragraphStyle] as? NSParagraphStyle)?.paragraphSpacing, 10.4)
        XCTAssertTrue(NSFontManager.shared.traits(of: try XCTUnwrap(attributes("world")[.font] as? NSFont)).contains(.boldFontMask))
        XCTAssertTrue(NSFontManager.shared.traits(of: try XCTUnwrap(attributes("emphasis")[.font] as? NSFont)).contains(.italicFontMask))
        XCTAssertEqual(attributes("Link")[.link] as? URL, URL(string: "https://example.com"))
    }

    func testNestedListsCodeWhitespaceAndLiteralMessages() {
        let source = "3. Third\n   - Nested 🦀\n4. Fourth\n\n```swift\nlet x = 1\n\nprint(x)\n```\n\nNext paragraph."
        let rendered = transcriptText(source, kind: "assistant")
        XCTAssertEqual(rendered.string, "3.\tThird\n•\tNested 🦀\n4.\tFourth\nlet x = 1\n\nprint(x)\nNext paragraph.")
        let firstCodeLine = (rendered.string as NSString).range(of: "let x").location
        let lastCodeLine = (rendered.string as NSString).range(of: "print(x)").location
        XCTAssertEqual((rendered.attribute(.paragraphStyle, at: firstCodeLine, effectiveRange: nil) as? NSParagraphStyle)?.paragraphSpacing, 0)
        XCTAssertEqual((rendered.attribute(.paragraphStyle, at: lastCodeLine, effectiveRange: nil) as? NSParagraphStyle)?.paragraphSpacing, 10.4)
        let nested = (rendered.string as NSString).range(of: "Nested").location
        XCTAssertEqual((rendered.attribute(.paragraphStyle, at: nested, effectiveRange: nil) as? NSParagraphStyle)?.headIndent, 40)
        XCTAssertEqual(transcriptText(source, kind: "user").string, source)
        XCTAssertEqual(transcriptText(source, kind: "tool").string, source)
        XCTAssertEqual(transcriptText("| A | B |\n| --- | --- |\n| 1 | 2 |", kind: "assistant").string, "A\tB\n1\t2")
    }
}
