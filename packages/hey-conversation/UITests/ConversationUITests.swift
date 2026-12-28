import XCTest
import UIKit

final class ConversationUITests: XCTestCase {
    let app = XCUIApplication()
    func shot(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIDevice.shared.screenshot()); attachment.name = name; attachment.lifetime = .keepAlways; add(attachment)
        // Keep each checkpoint visible in the requested 3 fps recording review.
        Thread.sleep(forTimeInterval: 0.75)
    }
    func control(_ value: [String: Bool]) throws {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:4787/control")!)
        request.httpMethod = "POST"; request.httpBody = try JSONSerialization.data(withJSONObject: value)
        let done = expectation(description: "Fixture control")
        URLSession.shared.dataTask(with: request) { _, _, error in XCTAssertNil(error); done.fulfill() }.resume()
        wait(for: [done], timeout: 5)
    }
    func copiedCommandProfile() throws -> String {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:4787/test-profile")!)
        request.httpMethod = "POST"
        request.httpBody = try JSONSerialization.data(withJSONObject: ["copiedCommand": true])
        let done = expectation(description: "Fixture profile")
        var profile: String?
        URLSession.shared.dataTask(with: request) { data, response, error in
            XCTAssertNil(error)
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
            profile = data.flatMap { String(data: $0, encoding: .utf8) }
            done.fulfill()
        }.resume()
        wait(for: [done], timeout: 5)
        return try XCTUnwrap(profile)
    }
    @MainActor func testRecordedConversationFlow() throws {
        continueAfterFailure = false
        try control(["reset": true])
        app.launch()
        // A previous run may have retained its Keychain connection.
        if app.buttons["Connection settings"].waitForExistence(timeout: 3) {
            app.buttons["Connection settings"].tap()
            app.buttons["Disconnect this iPhone"].tap()
            app.buttons["Disconnect"].tap()
        }
        XCTAssertTrue(app.secureTextFields["connectionProfile"].waitForExistence(timeout: 5))
        shot("01-welcome")
        app.buttons["copyPairingCommand"].tap()
        let connectionProfile = try copiedCommandProfile()
        app.secureTextFields["connectionProfile"].tap()
        app.secureTextFields["connectionProfile"].typeText(connectionProfile)
        app.buttons["connect"].tap()
        XCTAssertTrue(app.buttons["startVoice"].waitForExistence(timeout: 15))
        XCTAssertTrue(app.buttons["startVoice"].isEnabled)
        shot("02-ready")
        app.buttons["Connection settings"].tap()
        XCTAssertTrue(app.staticTexts.matching(identifier: "connectionRoute").matching(NSPredicate(format: "label CONTAINS %@", "Wi-Fi")).firstMatch.waitForExistence(timeout: 10))
        shot("03-connection")
        app.buttons["Update connection"].tap()
        XCTAssertTrue(app.secureTextFields["connectionProfile"].waitForExistence(timeout: 5))
        shot("03a-update-connection")
        app.secureTextFields["connectionProfile"].tap()
        app.secureTextFields["connectionProfile"].typeText(connectionProfile)
        app.buttons["connect"].tap()
        XCTAssertTrue(app.secureTextFields["connectionProfile"].waitForNonExistence(timeout: 15))
        app.buttons["Done"].tap()
        app.textFields["message"].tap(); app.textFields["message"].typeText("Help me plan the rest of today.")
        app.buttons["Send message"].tap()
        XCTAssertTrue(app.staticTexts["Help me plan the rest of today."].waitForExistence(timeout: 10))
        shot("04-transcript")
        app.buttons["Chats"].tap()
        XCTAssertTrue(app.buttons["Plan for today"].waitForExistence(timeout: 5))
        shot("05-history"); app.buttons["Done"].tap()
        addUIInterruptionMonitor(withDescription: "Microphone") { alert in
            if alert.buttons["Allow"].exists { alert.buttons["Allow"].tap(); return true }
            if alert.buttons["OK"].exists { alert.buttons["OK"].tap(); return true }
            return false
        }
        // Tap near the edge, not the glyph, to exercise the full native touch target.
        app.buttons["startVoice"].coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).withOffset(CGVector(dx: 18, dy: 0)).tap()
        if !app.buttons["endVoice"].waitForExistence(timeout: 3) { app.tap() }
        XCTAssertTrue(app.buttons["endVoice"].waitForExistence(timeout: 15))
        XCTAssertTrue(app.staticTexts["Listening"].waitForExistence(timeout: 15))
        shot("06-voice-at-home")
        try control(["localDown": true])
        app.buttons["Connection settings"].tap()
        XCTAssertTrue(app.staticTexts.matching(identifier: "connectionRoute").matching(NSPredicate(format: "label CONTAINS %@", "Private tunnel")).firstMatch.waitForExistence(timeout: 20))
        shot("07-automatic-tunnel"); app.buttons["Done"].tap()
        XCTAssertTrue(app.staticTexts["Listening"].waitForExistence(timeout: 10))
        app.buttons["Mute microphone"].tap()
        XCTAssertTrue(app.staticTexts["Muted"].waitForExistence(timeout: 5))
        shot("08-muted")
        app.buttons["Unmute microphone"].tap()
        try control(["offline": true])
        XCTAssertTrue(app.staticTexts["Reconnecting"].waitForExistence(timeout: 12))
        shot("09-voice-reconnecting")
        try control(["offline": false])
        XCTAssertTrue(app.staticTexts["Listening"].waitForExistence(timeout: 15))
        shot("10-voice-recovered")
        try control(["localDown": false])
        app.buttons["Connection settings"].tap()
        XCTAssertTrue(app.staticTexts.matching(identifier: "connectionRoute").matching(NSPredicate(format: "label CONTAINS %@", "Wi-Fi")).firstMatch.waitForExistence(timeout: 10))
        shot("11-back-on-wifi"); app.buttons["Done"].tap()
        XCTAssertTrue(app.staticTexts["Listening"].waitForExistence(timeout: 5))
        app.buttons["endVoice"].tap()
        XCTAssertTrue(app.buttons["startVoice"].waitForExistence(timeout: 10))
        try control(["offline": true])
        app.textFields["message"].tap(); app.textFields["message"].typeText("Keep this while offline.")
        app.buttons["Send message"].tap()
        XCTAssertTrue(app.staticTexts["Waiting to send"].waitForExistence(timeout: 10))
        shot("12-offline-outbox")
        app.terminate(); app.launch()
        XCTAssertTrue(app.staticTexts["Keep this while offline."].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["Help me plan the rest of today."].exists)
        XCTAssertFalse(app.staticTexts["notice"].exists)
        shot("13-offline-relaunch")
        try control(["offline": false, "lost": true])
        let pending = app.staticTexts["Waiting to send"]
        XCTAssertTrue(pending.waitForNonExistence(timeout: 20))
        XCTAssertEqual(app.staticTexts.matching(identifier: "Keep this while offline.").count, 1)
        XCTAssertTrue(app.staticTexts["notice"].waitForNonExistence(timeout: 5))
        shot("14-recovered-without-duplicates")
        shot("15-finished")
        app.terminate()
        app.launchArguments = ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        app.launch()
        XCTAssertTrue(app.buttons["startVoice"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["Connection settings"].isHittable)
        shot("16-large-text")
        XCUIDevice.shared.orientation = .landscapeLeft
        let rotated = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in self.app.frame.width > self.app.frame.height }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [rotated], timeout: 5), .completed)
        XCTAssertTrue(app.buttons["startVoice"].isHittable)
        XCTAssertTrue(app.buttons["Connection settings"].isHittable)
        shot("17-large-text-landscape")
        XCUIDevice.shared.orientation = .portrait
        app.terminate(); app.launchArguments = []; app.launch()
        XCTAssertTrue(app.buttons["startVoice"].waitForExistence(timeout: 10))
    }
}
