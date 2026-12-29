import XCTest
import UIKit

extension ConversationUITests {
    @MainActor func testStreamingReplyKeepsNativeCopySelection() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        app.launchArguments = []
        defer { app.terminate() }
        _ = try pairFixture()
        try control(["streamingSelection": true])
        let reply = app.textViews.matching(NSPredicate(format: "value BEGINSWITH %@", "Ready for a focused conversation.")).firstMatch
        XCTAssertTrue(reply.waitForExistence(timeout: 10))
        // The first word is 43 pt wide at the app's regular body size.
        let selectedWord = reply.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: 20, dy: 10))
        selectedWord.press(forDuration: 1)
        let copy = app.menuItems["Copy"].exists ? app.menuItems["Copy"] : app.buttons["Copy"]
        XCTAssertTrue(copy.waitForExistence(timeout: 5))
        shot("streaming-03-selected-before-update")

        try control(["appendStreamingSelection": true])
        let appended = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value CONTAINS %@", "More words arrive"), object: reply)
        XCTAssertEqual(XCTWaiter.wait(for: [appended], timeout: 10), .completed)
        shot("streaming-04-selection-after-update")
        XCTAssertTrue(copy.exists, "An arriving reply must not dismiss the open Copy menu.")
        copy.tap()

        let composer = app.textFields["message"]
        composer.tap(); composer.press(forDuration: 1)
        let paste = app.menuItems["Paste"].exists ? app.menuItems["Paste"] : app.buttons["Paste"]
        XCTAssertTrue(paste.waitForExistence(timeout: 5))
        paste.tap()
        XCTAssertEqual(composer.value as? String, "Ready")
        shot("streaming-05-original-selection-copied")
        composer.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 5))
        XCTAssertFalse(app.buttons["Send message"].isEnabled)
    }
}
