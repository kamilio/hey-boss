import XCTest
import UIKit

extension ConversationUITests {
    @MainActor func testPairingErrorRemainsVisibleWithLargeText() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        app.launchArguments = ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        defer { app.terminate(); app.launchArguments = [] }
        _ = try pairFixture()
        app.buttons["Connection settings"].tap()
        for _ in 0..<3 where !app.buttons["Disconnect this iPhone"].isHittable { app.swipeUp() }
        app.buttons["Disconnect this iPhone"].tap()
        app.buttons["Disconnect"].tap()

        let profile = app.secureTextFields["connectionProfile"]
        XCTAssertTrue(profile.waitForExistence(timeout: 5))
        profile.tap(); profile.typeText("invalid")
        XCTAssertTrue(app.keyboards.firstMatch.exists)
        shot("pairing-error-03-keyboard")
        XCTAssertLessThanOrEqual(profile.frame.maxY, app.keyboards.firstMatch.frame.minY + 1,
                                 "The complete focused profile field must remain above the keyboard.")
        let connect = app.buttons["connect"]
        XCTAssertTrue(connect.isHittable)
        XCTAssertLessThanOrEqual(connect.frame.maxY, app.keyboards.firstMatch.frame.minY + 1,
                                 "Connect must be fully visible before tapping, without an automation scroll.")
        app.buttons["connect"].tap()

        let notice = app.staticTexts["notice"]
        let appeared = notice.waitForExistence(timeout: 5)
        let keyboardDismissed = app.keyboards.firstMatch.waitForNonExistence(timeout: 5)
        shot("pairing-error-04-visible-failure")
        XCTAssertTrue(appeared)
        XCTAssertTrue(keyboardDismissed, "Submitting the profile must dismiss the keyboard so the failure is readable.")
        let scroller = app.scrollViews.containing(.staticText, identifier: "notice").firstMatch
        XCTAssertTrue(scroller.exists)
        let visible = scroller.frame.intersection(app.frame)
        XCTAssertTrue(notice.isHittable)
        XCTAssertGreaterThanOrEqual(notice.frame.minX, visible.minX - 1)
        XCTAssertGreaterThanOrEqual(notice.frame.minY, visible.minY - 1)
        XCTAssertLessThanOrEqual(notice.frame.maxX, visible.maxX + 1)
        XCTAssertLessThanOrEqual(notice.frame.maxY, visible.maxY + 1,
                                "The complete pairing error must be visible without another scroll.")
    }
}
