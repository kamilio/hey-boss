import XCTest

extension ConversationUITests {
    @MainActor func testAttachmentOnlyMessageQuickLookFlow() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        app.launchArguments = []
        defer { XCUIDevice.shared.orientation = .portrait; app.terminate() }
        _ = try pairFixture()
        try control(["attachmentContent": true])
        let attachment = app.buttons["attachment-77777777-7777-4777-8777-777777777777"]
        XCTAssertTrue(attachment.waitForExistence(timeout: 10))
        XCTAssertTrue(attachment.label.contains("Conversation notes.txt"))
        let draft = "Keep this draft while I read."
        app.textFields["message"].tap(); app.textFields["message"].typeText(draft)
        app.buttons["Connection settings"].tap(); app.buttons["Done"].tap()
        shot("attachment-03-file-only-message")
        attachment.tap()
        let body = app.descendants(matching: .any).matching(NSPredicate(format:
            "label CONTAINS %@ OR value CONTAINS %@",
            "A quiet afternoon begins with one clear next step.", "A quiet afternoon begins with one clear next step.")).firstMatch
        XCTAssertTrue(body.waitForExistence(timeout: 15), "Quick Look must show the authenticated attachment body.")
        shot("attachment-04-native-document")
        let close = app.buttons["QLOverlayDoneButtonAccessibilityIdentifier"]
        if close.exists { close.tap() } else { app.buttons["Done"].tap() }
        XCTAssertTrue(app.buttons["startVoice"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.textFields["message"].value as? String, draft)
        shot("attachment-05-draft-retained")
        XCTAssertTrue(body.waitForNonExistence(timeout: 5))
        attachment.tap()
        XCTAssertTrue(body.waitForExistence(timeout: 10))
        shot("attachment-05a-repeat-open")
        XCUIDevice.shared.orientation = .landscapeLeft
        let rotated = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in self.app.frame.width > self.app.frame.height }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [rotated], timeout: 5), .completed)
        shot("attachment-05b-landscape-document")
        if close.exists { close.tap() } else { app.buttons["Done"].tap() }
        XCTAssertTrue(body.waitForNonExistence(timeout: 5))
        XCUIDevice.shared.orientation = .portrait
        try control(["queuedAttachment": true])
        XCTAssertTrue(attachment.waitForNonExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["Conversation notes.txt"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.textFields["message"].value as? String, draft)
        shot("attachment-06-queued-file-metadata")
    }

    @MainActor func testOpenAttachmentSurvivesSameChatTranscriptReplacement() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        app.launchArguments = []
        defer { app.terminate() }
        _ = try pairFixture()
        try control(["attachmentContent": true])
        let attachment = app.buttons["attachment-77777777-7777-4777-8777-777777777777"]
        XCTAssertTrue(attachment.waitForExistence(timeout: 10))
        attachment.tap()
        let body = app.descendants(matching: .any).matching(NSPredicate(format:
            "label CONTAINS %@ OR value CONTAINS %@",
            "A quiet afternoon begins with one clear next step.", "A quiet afternoon begins with one clear next step.")).firstMatch
        XCTAssertTrue(body.waitForExistence(timeout: 15))
        let overlayClose = app.buttons["QLOverlayDoneButtonAccessibilityIdentifier"]
        let close = overlayClose.exists ? overlayClose : app.buttons["Done"]
        XCTAssertTrue(close.waitForExistence(timeout: 5))
        shot("attachment-refresh-01-reading")

        try control(["longHistory": true])
        // Keep reading across several 900 ms transcript polls after the attachment
        // row leaves the latest page. Only the reader should dismiss Quick Look.
        let dismissed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            !body.exists || !close.exists || !close.isHittable
        }, object: nil)
        dismissed.isInverted = true
        XCTAssertEqual(XCTWaiter.wait(for: [dismissed], timeout: 4), .completed,
            "A same-chat transcript refresh dismissed the open attachment.")
        shot("attachment-refresh-02-still-reading")
        close.tap()
        XCTAssertTrue(body.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.textViews["History message 80."].firstMatch.waitForExistence(timeout: 10))
        XCTAssertTrue(app.textViews["History message 80."].firstMatch.isHittable)
        shot("attachment-refresh-03-latest-after-dismissal")
    }
}
