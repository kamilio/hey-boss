import XCTest
import UIKit

extension ConversationUITests {
    @MainActor func testLargeTextComposerEditMenuScrollPreservesDraft() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        app.launchArguments = ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        defer { app.terminate(); app.launchArguments = [] }
        _ = try pairFixture()
        let field = messageField
        let draft = "Keep the draft from step 13."
        let replacement = "The replacement is exact."
        field.tap(); field.typeText(draft)
        app.buttons["Connection settings"].tap(); app.buttons["Done"].tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5))
        field.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        XCTAssertEqual(field.value as? String, draft)
        field.tap()
        let menuReady = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            self.app.menuItems["Select All"].exists || self.app.buttons["Select All"].exists || self.app.buttons["Forward"].exists
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [menuReady], timeout: 5), .completed)
        shot("composer-menu-large-03-before-scroll")
        if !app.menuItems["Select All"].exists && !app.buttons["Select All"].exists && app.buttons["Forward"].exists {
            app.buttons["Forward"].tap()
        }
        let selectAll = app.menuItems["Select All"].exists ? app.menuItems["Select All"] : app.buttons["Select All"]
        let menu = app.collectionViews.containing(.any, identifier: "Select All").firstMatch
        XCTAssertTrue(menu.waitForExistence(timeout: 5))
        if selectAll.frame.maxY > menu.frame.maxY { menu.swipeUp(velocity: .slow) }
        let revealed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            let action = selectAll.frame, viewport = menu.frame
            return action.minX >= viewport.minX - 1 && action.maxX <= viewport.maxX + 1 &&
                action.minY >= viewport.minY && action.maxY <= viewport.maxY + 1
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [revealed], timeout: 5), .completed,
                       "The native menu must scroll to reveal the complete Select All action.")
        shot("composer-menu-large-04-fully-visible-action")
        XCTAssertTrue(selectAll.isEnabled)
        XCTAssertTrue(selectAll.isHittable)
        XCTAssertTrue(app.keyboards.firstMatch.exists)
        XCTAssertEqual(field.value as? String, draft, "Opening the edit menu must preserve the exact draft.")
        selectAll.tap()
        XCTAssertTrue(app.keyboards.firstMatch.exists)
        field.typeText(replacement)
        let replaced = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            field.value as? String == replacement
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [replaced], timeout: 5), .completed,
                       "Select All must replace the entire draft without retaining or appending old text.")
        XCTAssertEqual(field.value as? String, replacement)
        XCTAssertTrue(app.keyboards.firstMatch.exists)
        let send = app.buttons["Send message"]
        XCTAssertTrue(send.isEnabled)
        XCTAssertTrue(send.isHittable)
        XCTAssertLessThanOrEqual(send.frame.maxY, app.keyboards.firstMatch.frame.minY)
        shot("composer-menu-large-05-exact-replacement")
    }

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
        let confirmation = app.descendants(matching: .any).matching(identifier: "disconnectConfirmation").firstMatch
        XCTAssertTrue(confirmation.waitForExistence(timeout: 5))
        let body = confirmation.staticTexts["This removes the saved connection and unsent messages from this iPhone."]
        XCTAssertTrue(body.exists)
        shot("disconnect-large-03-confirmation")
        confirmation.scrollViews["disconnectWarningScroll"].swipeUp()
        shot("disconnect-large-04-scrolled-confirmation")
        confirmation.buttons["Cancel"].tap()
        XCTAssertTrue(confirmation.waitForNonExistence(timeout: 5))
        app.buttons["Done"].tap()
        XCTAssertTrue(app.buttons["startVoice"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["startVoice"].isEnabled)
        XCTAssertEqual(messageField.value as? String, draft)
        shot("disconnect-large-05-preserved-draft")
    }

    @MainActor func testLargeTextLandscapeDisconnectCancellationPreservesDraft() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        app.launchArguments = ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        defer { app.terminate(); app.launchArguments = []; XCUIDevice.shared.orientation = .portrait }
        _ = try pairFixture()
        let draft = "Keep this landscape draft."
        messageField.tap(); messageField.typeText(draft)
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        XCUIDevice.shared.orientation = .landscapeLeft
        let rotated = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            self.app.frame.width > self.app.frame.height && self.app.keyboards.firstMatch.exists
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [rotated], timeout: 5), .completed)
        app.buttons["Connection settings"].tap()
        let disconnect = app.buttons["Disconnect this iPhone"]
        for _ in 0..<4 where !disconnect.isHittable { app.swipeUp() }
        XCTAssertTrue(disconnect.isHittable)
        disconnect.tap()
        let confirmation = app.descendants(matching: .any).matching(identifier: "disconnectConfirmation").firstMatch
        XCTAssertTrue(confirmation.waitForExistence(timeout: 5))
        let title = confirmation.staticTexts["Disconnect?"]
        let confirm = confirmation.buttons["Disconnect"]
        let cancel = confirmation.buttons["Cancel"]
        let body = confirmation.staticTexts.matching(NSPredicate(format: "label CONTAINS[c] %@", "unsent")).firstMatch
        let scroll = confirmation.scrollViews["disconnectWarningScroll"]
        shot("disconnect-large-landscape-03-confirmation")
        XCTAssertTrue(title.exists)
        XCTAssertTrue(body.exists)
        XCTAssertTrue(confirm.isHittable)
        XCTAssertTrue(cancel.isHittable)
        XCTAssertEqual(confirm.label, "Disconnect")
        XCTAssertEqual(cancel.label, "Cancel")
        for action in [confirm, cancel] {
            XCTAssertGreaterThanOrEqual(action.frame.height, 44)
            XCTAssertTrue(confirmation.frame.intersection(app.frame).contains(action.frame),
                          "Each complete native action must fit in the visible confirmation.")
            XCTAssertFalse(scroll.frame.intersects(action.frame), "The warning viewport must not overlap either action.")
        }
        XCTAssertFalse(confirm.frame.intersects(cancel.frame))
        XCTAssertGreaterThan(body.frame.height, 0)
        var startVisible = false, endVisible = false
        XCTAssertTrue(scroll.exists)
        XCTAssertTrue(scroll.frame.intersection(app.frame).contains(title.frame), "The full confirmation title must be readable.")
        for _ in 0..<12 {
            let viewport = scroll.frame.intersection(app.frame)
            let frame = body.frame
            startVisible = startVisible || (frame.minY >= viewport.minY - 1 && frame.minY < viewport.maxY)
            endVisible = endVisible || (frame.maxY <= viewport.maxY + 1 && frame.maxY > viewport.minY)
            if startVisible && endVisible { break }
            scroll.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.75))
                .press(forDuration: 0.01, thenDragTo: scroll.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)),
                       withVelocity: .slow, thenHoldForDuration: 0.1)
        }
        shot("disconnect-large-landscape-04-scrolled-confirmation")
        XCTAssertTrue(startVisible, "The beginning of the warning must be readable above the actions.")
        XCTAssertTrue(endVisible, "Native scrolling must reveal the end of the warning above the actions.")
        try app.performAccessibilityAudit(for: .textClipped) { issue in
            guard let element = issue.element else { return false }
            // The warning scrolls; the two action labels must fit without clipped glyphs.
            return !["Disconnect", "Cancel"].contains(element.label) &&
                ![confirm, cancel].contains { $0.frame.intersects(element.frame) }
        }
        cancel.tap()
        XCTAssertTrue(confirmation.waitForNonExistence(timeout: 5))
        app.buttons["Done"].tap()
        XCTAssertTrue(app.buttons["startVoice"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["startVoice"].isEnabled)
        XCTAssertEqual(messageField.value as? String, draft)
        shot("disconnect-large-landscape-05-preserved-draft")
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
