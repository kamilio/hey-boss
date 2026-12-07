import XCTest
@testable import HeyTalk

final class SlackPasteTests: XCTestCase {
    func testQuoteIncludesEveryParagraphWithoutChangingInlineMarkdown() {
        let text = "That’s an **existing IAM role**, named `example-role`.\n\nThe `example` bucket already grants access."
        XCTAssertEqual(SlackPaste.quoted(text), "> That’s an **existing IAM role**, named `example-role`.\n> \n> The `example` bucket already grants access.")
    }

    func testQuotePreservesBlankLinesIndentationAndUnicode() {
        XCTAssertEqual(SlackPaste.quoted("café 🌍\r\n\r\n  indented\rnext\n"), "> café 🌍\n> \n>   indented\n> next\n> ")
    }

    func testQuoteKeepsListsCodeAndExistingQuotesInsideTheDestinationQuote() {
        XCTAssertEqual(SlackPaste.quoted("- **one**\n- two\n\n```\n<literal>\n```\n> already quoted"),
                       "> - **one**\n> - two\n> \n> ```\n> <literal>\n> ```\n> > already quoted")
    }
}
