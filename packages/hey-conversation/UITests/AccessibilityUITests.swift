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
        let connection = app.staticTexts["Connection"]
        let traits = UITraitCollection(preferredContentSizeCategory: .accessibilityExtraExtraExtraLarge)
        let font = UIFontMetrics(forTextStyle: .body).scaledFont(for: UIFont.systemFont(ofSize: 16), compatibleWith: traits)
        XCTAssertLessThanOrEqual(connection.frame.height, ceil(font.lineHeight) + 2,
                                 "Connection must fit on one readable line at the largest text size.")
        XCTAssertGreaterThanOrEqual(connection.frame.width, ("Connection" as NSString).size(withAttributes: [.font: font]).width - 2)
        app.buttons["modelPicker"].tap()
        let selectedModel = app.buttons["Hey Boss"]
        XCTAssertTrue(selectedModel.waitForExistence(timeout: 5))
        shot("settings-large-03-model-picker")
        selectedModel.tap()
        let pickerDismissed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            self.app.buttons["Update connection"].isHittable
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [pickerDismissed], timeout: 5), .completed)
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

    @MainActor func testLargeTextDisconnectCancellationPreservesDraft() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        app.launchArguments = ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        defer { app.terminate(); app.launchArguments = [] }
        _ = try pairFixture()
        let draft = "Keep this exact draft."
        messageField.tap(); messageField.typeText(draft)
        app.buttons["Connection settings"].tap()
        let disconnect = app.buttons["Disconnect this iPhone"]
        for _ in 0..<3 where !disconnect.isHittable { app.swipeUp() }
        XCTAssertTrue(disconnect.isHittable)
        disconnect.tap()
        let alert = app.alerts["Disconnect this iPhone?"]
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        let body = alert.staticTexts["This removes the saved connection and unsent messages from this iPhone."]
        XCTAssertTrue(body.exists)
        shot("disconnect-large-03-alert")
        for _ in 0..<2 {
            if alert.scrollViews.firstMatch.exists { alert.scrollViews.firstMatch.swipeUp() }
            else { body.swipeUp() }
        }
        shot("disconnect-large-04-scrolled-alert")
        alert.buttons["Cancel"].tap()
        XCTAssertTrue(alert.waitForNonExistence(timeout: 5))
        app.buttons["Done"].tap()
        XCTAssertTrue(app.buttons["startVoice"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["startVoice"].isEnabled)
        XCTAssertEqual(messageField.value as? String, draft)
        shot("disconnect-large-05-preserved-draft")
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
        messageField.tap(); messageField.typeText(message)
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
