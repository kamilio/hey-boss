import XCTest
import UIKit

extension ConversationUITests {
    @MainActor func testStreamingTableRecognitionKeepsNativeCopySelection() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        app.launchArguments = []
        defer { app.terminate() }
        _ = try pairFixture()
        try control(["streamingTableSelection": true])
        let paragraph = "Ready for a focused conversation."
        let reply = app.textViews.matching(NSPredicate(format: "value BEGINSWITH %@", paragraph)).firstMatch
        XCTAssertTrue(reply.waitForExistence(timeout: 10))
        XCTAssertTrue((reply.value as? String)?.contains("| Option | State |") == true,
                      "The pending table header must initially belong to the same text block.")
        reply.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: 20, dy: 10)).press(forDuration: 1)
        let copy = app.menuItems["Copy"].exists ? app.menuItems["Copy"] : app.buttons["Copy"]
        XCTAssertTrue(copy.waitForExistence(timeout: 5))
        shot("streaming-table-03-selected-before-delimiter")

        try control(["appendStreamingTableSelection": true])
        XCTAssertTrue(app.scrollViews["messageTable"].waitForExistence(timeout: 10))
        let recognized = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", paragraph), object: reply)
        XCTAssertEqual(XCTWaiter.wait(for: [recognized], timeout: 10), .completed)
        shot("streaming-table-04-selection-after-recognition")
        XCTAssertTrue(copy.exists, "Recognizing a table after the selected word must not dismiss Copy.")
        XCTAssertTrue(copy.isHittable)
        copy.tap()

        let composer = app.textFields["message"]
        composer.tap(); composer.press(forDuration: 1)
        let paste = app.menuItems["Paste"].exists ? app.menuItems["Paste"] : app.buttons["Paste"]
        XCTAssertTrue(paste.waitForExistence(timeout: 5))
        paste.tap()
        XCTAssertEqual(composer.value as? String, "Ready", "Copy must retain exactly the original selected word.")
        shot("streaming-table-05-original-selection-copied")
        composer.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 5))
        XCTAssertFalse(app.buttons["Send message"].isEnabled)
    }
}
