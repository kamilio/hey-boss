import XCTest
import UIKit

extension ConversationUITests {
    private func approvalFixture(_ fields: [String: Bool] = [:]) throws -> [String: Any] {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:4787/control")!)
        request.httpMethod = "POST"
        request.httpBody = try JSONSerialization.data(withJSONObject: fields)
        let done = expectation(description: "Local approval fixture")
        var value: [String: Any]?
        URLSession.shared.dataTask(with: request) { data, response, error in
            XCTAssertNil(error)
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
            if let data { value = try? JSONSerialization.jsonObject(with: data) as? [String: Any] }
            done.fulfill()
        }.resume()
        wait(for: [done], timeout: 5)
        return try XCTUnwrap(value)
    }

    @MainActor private func approvalControlsRemainAccessible() {
        for name in ["Decline", "Allow once", "Connection settings"] {
            let button = app.buttons[name]
            XCTAssertTrue(button.isHittable, "\(name) must remain reachable while reviewing the command.")
            XCTAssertGreaterThanOrEqual(button.frame.height, 44, "\(name) needs a full 44-point touch target.")
            XCTAssertGreaterThanOrEqual(button.frame.minY, app.frame.minY)
            XCTAssertLessThanOrEqual(button.frame.maxY, app.frame.maxY)
        }
    }

    @MainActor func testLongApprovalFlow() throws { try longApprovalFlow(largeText: false) }
    @MainActor func testLongApprovalLargeTextFlow() throws { try longApprovalFlow(largeText: true) }

    @MainActor func testApprovalInterruptsManualMediaAndRestoresReading() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        defer { try? control(["longApproval": false]); app.terminate() }
        _ = try pairFixture()
        try control(["mediaContent": true])
        let card = app.buttons["Show media: Mermaid example"]
        XCTAssertTrue(card.waitForExistence(timeout: 10))
        card.tap()
        XCTAssertTrue(app.webViews.buttons["Show whole diagram"].waitForExistence(timeout: 10))
        _ = try approvalFixture(["longApproval": true])
        XCTAssertTrue(app.buttons["Allow once"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.webViews.firstMatch.waitForNonExistence(timeout: 5))
        approvalControlsRemainAccessible()
        shot("approval-media-decision")
        app.buttons["Decline"].tap()
        XCTAssertTrue(app.webViews.buttons["Show whole diagram"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.webViews.buttons["Show whole diagram"].isHittable)
        shot("approval-media-reading-restored")
    }

    @MainActor func testApprovalArrivingDuringTypingAndVoiceFlow() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        app.launchArguments = ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        defer {
            try? control(["longApproval": false])
            XCUIDevice.shared.orientation = .portrait
            app.terminate(); app.launchArguments = []
        }
        _ = try pairFixture()
        let draft = "Keep this thought while I decide."
        messageField.tap(); messageField.typeText(draft)
        XCTAssertTrue(app.keyboards.firstMatch.exists)
        _ = try approvalFixture(["longApproval": true])
        XCTAssertTrue(app.buttons["Allow once"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5))
        XCTAssertFalse(messageField.exists)
        approvalControlsRemainAccessible()
        shot("approval-typing-03-decision-replaces-keyboard")
        app.buttons["Decline"].tap()
        XCTAssertTrue(messageField.waitForExistence(timeout: 10))
        XCTAssertEqual(messageField.value as? String, draft)
        app.buttons["startVoice"].tap()
        XCTAssertTrue(app.buttons["endVoice"].waitForExistence(timeout: 10))
        let status = try approvalFixture(["longApproval": true])
        let approval = try XCTUnwrap(status["approval"] as? [String: String])
        let text = try XCTUnwrap(approval["text"])
        XCTAssertTrue(app.buttons["Allow once"].waitForExistence(timeout: 10))
        approvalControlsRemainAccessible()
        XCTAssertTrue(app.buttons["endVoice"].isHittable)
        shot("approval-voice-04-portrait")
        XCUIDevice.shared.orientation = .landscapeLeft
        let rotated = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in self.app.frame.width > self.app.frame.height }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [rotated], timeout: 5), .completed)
        approvalControlsRemainAccessible()
        XCTAssertTrue(app.buttons["endVoice"].isHittable)
        XCTAssertTrue(app.buttons["muteVoice"].isHittable)
        let details = app.scrollViews["approvalDetails"]
        let content = app.staticTexts.matching(NSPredicate(format: "label == %@", text)).firstMatch
        let font = UIFont.preferredFont(forTextStyle: .footnote,
                                        compatibleWith: UITraitCollection(preferredContentSizeCategory: .accessibilityExtraExtraExtraLarge))
        let command = try XCTUnwrap(text.range(of: "git diff \\"))
        // Measure the exact first command line, not only the approval heading or action buttons.
        let commandPrefix = String(text[..<command.upperBound]) as NSString
        let commandVisible = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            let viewport = details.frame.intersection(self.app.frame)
            guard content.exists, content.frame.width > 0, viewport.height >= ceil(font.lineHeight * 2) else { return false }
            let commandBottom = commandPrefix.boundingRect(
                with: CGSize(width: content.frame.width, height: .greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: font], context: nil).height
            return content.frame.minY >= viewport.minY - 1 && content.frame.minY + ceil(commandBottom) <= viewport.maxY + 1
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [commandVisible], timeout: 5), .completed,
                       "The actual git diff command must be readable in landscape while voice and largest text are active.")
        shot("approval-voice-05-landscape")
        for _ in 0..<30 where content.frame.maxY > details.frame.maxY + 1 { details.swipeUp() }
        XCTAssertLessThanOrEqual(content.frame.maxY, details.frame.maxY + 1)
        XCTAssertGreaterThanOrEqual(content.frame.maxY - font.lineHeight, details.frame.minY,
                                   "The final line of command details must also remain reachable while voice is active.")
        approvalControlsRemainAccessible()
        XCTAssertTrue(app.buttons["muteVoice"].isHittable)
        XCTAssertTrue(app.buttons["endVoice"].isHittable)
        shot("approval-voice-05a-landscape-details-end")
        app.buttons["endVoice"].tap()
        XCTAssertTrue(app.buttons["endVoice"].waitForNonExistence(timeout: 10))
        XCTAssertTrue(app.buttons["Allow once"].isHittable)
        app.buttons["Allow once"].tap()
        XCTAssertTrue(messageField.waitForExistence(timeout: 10))
        XCTAssertEqual(messageField.value as? String, draft)
        shot("approval-voice-06-draft-retained")
    }

    @MainActor private func longApprovalFlow(largeText: Bool) throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        app.launchArguments = largeText ? ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"] : []
        defer { try? control(["longApproval": false]); XCUIDevice.shared.orientation = .portrait; app.terminate(); app.launchArguments = [] }
        _ = try pairFixture()
        let draft = "Keep my draft while I review."
        messageField.tap(); messageField.typeText(draft)
        app.buttons["Connection settings"].tap(); app.buttons["Done"].tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5))
        let status = try approvalFixture(["longApproval": true])
        let first = try XCTUnwrap(status["approval"] as? [String: String])
        let firstID = try XCTUnwrap(first["id"]), text = try XCTUnwrap(first["text"])
        XCTAssertTrue(app.buttons["Allow once"].waitForExistence(timeout: 10))
        let content = app.staticTexts.matching(NSPredicate(format: "label == %@", text)).firstMatch
        XCTAssertTrue(content.exists)
        let scroller = app.scrollViews.containing(NSPredicate(format: "label == %@", text)).firstMatch
        XCTAssertTrue(scroller.exists)
        let traits = UITraitCollection(preferredContentSizeCategory: largeText ? .accessibilityExtraExtraExtraLarge : .large)
        let lineHeight = UIFont.preferredFont(forTextStyle: .footnote, compatibleWith: traits).lineHeight
        let minimumViewport = max(44, ceil(lineHeight * 2))
        shot("approval-03-portrait-start")
        XCTAssertGreaterThanOrEqual(scroller.frame.intersection(app.frame).height, minimumViewport,
                                    "Approval details need room for at least two readable lines at the requested text size.")
        approvalControlsRemainAccessible()
        XCTAssertGreaterThan(content.frame.height, scroller.frame.height, "The fixture must require scrolling through the full details.")
        for page in 0..<30 where content.frame.maxY > scroller.frame.maxY + 1 {
            scroller.swipeUp()
            if page % 4 == 3 { shot("approval-scroll-\(page + 1)") }
        }
        shot("approval-04-portrait-end")
        XCTAssertLessThanOrEqual(content.frame.maxY, scroller.frame.maxY + 1, "The last line of approval details must be reachable.")
        XCTAssertTrue(content.label.contains("Review ends here."))
        approvalControlsRemainAccessible()

        XCUIDevice.shared.orientation = .landscapeLeft
        let rotated = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in self.app.frame.width > self.app.frame.height }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [rotated], timeout: 5), .completed)
        shot("approval-05-landscape")
        XCTAssertGreaterThanOrEqual(scroller.frame.intersection(app.frame).height, minimumViewport,
                                    "Landscape must not collapse approval details into an unreadable strip.")
        approvalControlsRemainAccessible()
        // Rotation can preserve the old scroll offset; review the full landscape viewport again.
        for _ in 0..<30 where content.frame.minY < scroller.frame.minY - 1 { scroller.swipeDown() }
        XCTAssertGreaterThanOrEqual(content.frame.minY, scroller.frame.minY - 1,
                                    "The beginning of approval details must remain reachable in landscape.")
        XCTAssertGreaterThan(content.frame.maxY, scroller.frame.maxY, "The landscape fixture must require actual scrolling.")
        for _ in 0..<30 where content.frame.maxY > scroller.frame.maxY + 1 { scroller.swipeUp() }
        shot("approval-05a-landscape-end")
        XCTAssertLessThanOrEqual(content.frame.maxY, scroller.frame.maxY + 1,
                                "The last line of approval details must be reachable in landscape.")
        XCTAssertGreaterThanOrEqual(content.frame.maxY - lineHeight, scroller.frame.minY,
                                   "The full final line must fit inside the landscape viewport.")
        approvalControlsRemainAccessible()
        XCTAssertFalse(messageField.exists, "The saved draft must not squeeze the active decision's reading space.")
        XCUIDevice.shared.orientation = .portrait
        let portrait = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in self.app.frame.height > self.app.frame.width }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [portrait], timeout: 5), .completed)
        app.buttons["Decline"].tap()
        XCTAssertTrue(app.buttons["Allow once"].waitForNonExistence(timeout: 10))
        let declined = try XCTUnwrap(approvalFixture()["approvalDecisions"] as? [[String: String]])
        XCTAssertEqual(declined.map { $0["action"] }, ["decline"])
        XCTAssertEqual(declined.map { $0["text"] }, [firstID])
        XCTAssertEqual(messageField.value as? String, draft)

        let next = try XCTUnwrap(approvalFixture(["longApproval": true])["approval"] as? [String: String])
        let secondID = try XCTUnwrap(next["id"])
        XCTAssertNotEqual(secondID, firstID)
        XCTAssertTrue(app.buttons["Allow once"].waitForExistence(timeout: 10))
        shot("approval-06-second-decision")
        app.buttons["Allow once"].tap()
        XCTAssertTrue(app.buttons["Allow once"].waitForNonExistence(timeout: 10))
        let decisions = try XCTUnwrap(approvalFixture()["approvalDecisions"] as? [[String: String]])
        XCTAssertEqual(decisions.map { $0["action"] }, ["decline", "allow"])
        XCTAssertEqual(decisions.map { $0["text"] }, [firstID, secondID])
        XCTAssertEqual(messageField.value as? String, draft)
        shot("approval-07-draft-preserved")
    }
}
