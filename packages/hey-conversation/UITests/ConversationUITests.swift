import XCTest

final class ConversationUITests: XCTestCase {
    let app = XCUIApplication()
    func shot(_ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot()); attachment.name = name; attachment.lifetime = .keepAlways; add(attachment)
    }
    func control(_ value: [String: Bool]) throws {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:4787/control")!)
        request.httpMethod = "POST"; request.httpBody = try JSONSerialization.data(withJSONObject: value)
        let done = expectation(description: "Fixture control")
        URLSession.shared.dataTask(with: request) { _, _, error in XCTAssertNil(error); done.fulfill() }.resume()
        wait(for: [done], timeout: 5)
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
        XCTAssertTrue(app.secureTextFields["signInLink"].waitForExistence(timeout: 5))
        shot("01-welcome")
        app.secureTextFields["signInLink"].tap()
        app.secureTextFields["signInLink"].typeText("https://localhost:4786/#pair=0123456789abcdef0123456789abcdef")
        app.buttons["connect"].tap()
        XCTAssertTrue(app.buttons["startVoice"].waitForExistence(timeout: 15))
        XCTAssertTrue(app.buttons["startVoice"].isEnabled)
        shot("02-ready")
        app.buttons["Connection settings"].tap()
        XCTAssertTrue(app.staticTexts["Private tunnel, Ready"].waitForExistence(timeout: 10))
        shot("03-private-tunnel-ready")
        app.buttons["Done"].tap()
        app.textFields["message"].tap(); app.textFields["message"].typeText("Help me plan the rest of today.")
        app.buttons["Send message"].tap()
        XCTAssertTrue(app.staticTexts["Help me plan the rest of today."].waitForExistence(timeout: 10))
        shot("04-transcript")
        app.buttons["Chats"].tap()
        XCTAssertTrue(app.buttons["Plan for today"].waitForExistence(timeout: 5))
        shot("05-history"); app.buttons["Done"].tap()
        try control(["remote": true])
        app.buttons["Connection settings"].tap()
        // Wait for the next LAN health probe, then verify the real WireGuard path.
        XCTAssertTrue(app.staticTexts.matching(identifier: "connectionRoute").matching(NSPredicate(format: "label CONTAINS %@", "Private tunnel")).firstMatch.waitForExistence(timeout: 20))
        shot("06-remote-connection"); app.buttons["Done"].tap()
        addUIInterruptionMonitor(withDescription: "Microphone") { alert in
            if alert.buttons["Allow"].exists { alert.buttons["Allow"].tap(); return true }
            if alert.buttons["OK"].exists { alert.buttons["OK"].tap(); return true }
            return false
        }
        app.buttons["startVoice"].tap()
        if !app.buttons["endVoice"].waitForExistence(timeout: 3) { app.tap() }
        XCTAssertTrue(app.buttons["endVoice"].waitForExistence(timeout: 15))
        XCTAssertTrue(app.staticTexts["Listening"].waitForExistence(timeout: 15))
        shot("07-listening")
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
        app.buttons["endVoice"].tap()
        XCTAssertTrue(app.buttons["startVoice"].waitForExistence(timeout: 10))
        try control(["offline": true])
        app.textFields["message"].tap(); app.textFields["message"].typeText("Keep this while offline.")
        app.buttons["Send message"].tap()
        XCTAssertTrue(app.staticTexts["Waiting to send"].waitForExistence(timeout: 10))
        shot("11-offline-outbox")
        app.terminate(); app.launch()
        XCTAssertTrue(app.staticTexts["Keep this while offline."].waitForExistence(timeout: 10))
        try control(["offline": false, "lost": true])
        let pending = app.staticTexts["Waiting to send"]
        XCTAssertTrue(pending.waitForNonExistence(timeout: 20))
        XCTAssertEqual(app.staticTexts.matching(identifier: "Keep this while offline.").count, 1)
        shot("12-recovered-without-duplicates")
        shot("13-finished")
    }
}
