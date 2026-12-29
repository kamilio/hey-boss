import XCTest
import UIKit

extension ConversationUITests {
    @MainActor func testLargeTextSettingsFlow() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        app.launchArguments = ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        defer { app.terminate(); app.launchArguments = [] }
        _ = try pairFixture()
        app.buttons["Connection settings"].tap()
        XCTAssertTrue(app.buttons["Update connection"].waitForExistence(timeout: 5))
        shot("settings-large-03-top")
        let updateHeight = app.buttons["Update connection"].frame.height
        app.swipeUp()
        let disconnect = app.buttons["Disconnect this iPhone"]
        XCTAssertTrue(disconnect.isHittable)
        shot("settings-large-04-bottom")
        XCTAssertGreaterThanOrEqual(disconnect.frame.height, updateHeight - 1,
                                    "Both long connection actions must have room to wrap at the largest text size.")
        app.buttons["Done"].tap()
        XCTAssertTrue(app.buttons["startVoice"].waitForExistence(timeout: 5))
    }

    @MainActor private func accessibilityCheckpoint(_ name: String) {
        shot(name)
        do {
            // Review rendered contrast separately: UIKit misreads the translucent SwiftUI bubble (9.47:1).
            try app.performAccessibilityAudit(for: [.hitRegion, .textClipped, .sufficientElementDescription])
        } catch {
            // Keep each finding as a failure while examining the remaining independent screens.
            XCTFail("Accessibility audit failed at \(name): \(error)")
        }
    }

    @MainActor func testConversationAccessibilityAudit() throws {
        continueAfterFailure = true
        XCUIDevice.shared.orientation = .portrait
        app.launchArguments = []
        defer { app.terminate(); XCUIDevice.shared.orientation = .portrait }
        _ = try pairFixture()
        accessibilityCheckpoint("accessibility-03-empty-conversation")

        let message = "Compare the two plans and give me one clear next step."
        app.textFields["message"].tap(); app.textFields["message"].typeText(message)
        app.buttons["Send message"].tap()
        XCTAssertTrue(app.staticTexts[message].waitForExistence(timeout: 10))
        app.buttons["Connection settings"].tap(); app.buttons["Done"].tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5))
        accessibilityCheckpoint("accessibility-04-transcript")

        app.buttons["Chats"].tap()
        XCTAssertTrue(app.buttons["Plan for today"].waitForExistence(timeout: 5))
        accessibilityCheckpoint("accessibility-05-chat-drawer")
        app.buttons["Done"].tap()

        app.buttons["Connection settings"].tap()
        XCTAssertTrue(app.staticTexts["connectionRoute"].waitForExistence(timeout: 5))
        shot("accessibility-06-settings-medium")
        app.swipeUp()
        XCTAssertTrue(app.buttons["Disconnect this iPhone"].isHittable)
        accessibilityCheckpoint("accessibility-06-settings")
    }
}
