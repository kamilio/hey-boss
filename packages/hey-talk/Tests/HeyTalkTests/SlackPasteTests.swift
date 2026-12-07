import AppKit
import XCTest
@testable import HeyTalk

final class SlackPasteTests: XCTestCase {
    func testExpiredPickerContextCannotFallBackToAnUnquotedPaste() {
        let service = TalkService(headless: true)
        let count = NSPasteboard.general.changeCount
        var response: [String: Any]?
        service.command(["command": "paste_clipboard", "context": UUID().uuidString,
                         "pid": getpid(), "change_count": count]) { response = $0 }
        XCTAssertEqual(response?["ok"] as? Bool, false)
        XCTAssertEqual(response?["error"] as? String, "The original Slack input changed. Nothing was pasted.")
        XCTAssertEqual(NSPasteboard.general.changeCount, count)
    }

    func testPreparingAnotherProcessDoesNotCaptureTheCurrentQuote() {
        let service = TalkService(headless: true)
        var response: [String: Any]?
        service.command(["command": "prepare_clipboard", "pid": Int32(-1)]) { response = $0 }
        XCTAssertEqual(response?["ok"] as? Bool, true)
        XCTAssertNil(response?["context"])
    }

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
