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
        XCTAssertTrue(app.staticTexts["Ready"].waitForExistence(timeout: 10))
        shot("03-private-tunnel-ready")
        app.buttons["Done"].tap()
        app.buttons["transcript"].tap()
        app.textViews["message"].tap(); app.textViews["message"].typeText("Make room for a new idea.")
        app.buttons["Send message"].tap()
        XCTAssertTrue(app.staticTexts["Make room for a new idea."].waitForExistence(timeout: 10))
        shot("04-transcript")
        app.buttons["Done"].tap()
        app.buttons["Conversations"].tap()
        XCTAssertTrue(app.buttons["A little space to think"].waitForExistence(timeout: 5))
        shot("05-history"); app.buttons["Done"].tap()
        try control(["remote": true])
        // Wait for the next LAN health probe, then verify the real WireGuard path.
        XCTAssertTrue(app.staticTexts.matching(identifier: "connectionRoute").matching(NSPredicate(format: "label == %@", "Private tunnel")).firstMatch.waitForExistence(timeout: 20))
        app.buttons["Connection settings"].tap()
        shot("06-remote-connection"); app.buttons["Done"].tap()
        addUIInterruptionMonitor(withDescription: "Microphone") { alert in
            if alert.buttons["Allow"].exists { alert.buttons["Allow"].tap(); return true }
            if alert.buttons["OK"].exists { alert.buttons["OK"].tap(); return true }
            return false
        }
        app.buttons["startVoice"].tap()
        if !app.buttons["endVoice"].waitForExistence(timeout: 3) { app.tap() }
        XCTAssertTrue(app.buttons["endVoice"].waitForExistence(timeout: 15))
        XCTAssertTrue(app.staticTexts["I’m listening."].waitForExistence(timeout: 15))
        shot("07-listening")
        app.buttons["Mute microphone"].tap()
        XCTAssertTrue(app.staticTexts["Mic is muted"].waitForExistence(timeout: 5))
        shot("08-muted")
        app.buttons["Unmute microphone"].tap()
        try control(["offline": true])
        XCTAssertTrue(app.staticTexts["Reconnecting"].waitForExistence(timeout: 12))
        shot("09-voice-reconnecting")
        try control(["offline": false])
        XCTAssertTrue(app.staticTexts["I’m listening."].waitForExistence(timeout: 15))
        shot("10-voice-recovered")
        app.buttons["endVoice"].tap()
        XCTAssertTrue(app.buttons["startVoice"].waitForExistence(timeout: 10))
        try control(["offline": true])
        app.buttons["transcript"].tap()
        app.textViews["message"].tap(); app.textViews["message"].typeText("Keep this while offline.")
        app.buttons["Send message"].tap()
        XCTAssertTrue(app.staticTexts["Saved on this iPhone · waiting to send"].waitForExistence(timeout: 10))
        shot("11-offline-outbox")
        app.terminate(); app.launch()
        app.buttons["transcript"].tap()
        XCTAssertTrue(app.staticTexts["Keep this while offline."].waitForExistence(timeout: 10))
        try control(["offline": false, "lost": true])
        XCTAssertTrue(app.staticTexts["HEY BOSS"].firstMatch.waitForExistence(timeout: 20))
        let pending = app.staticTexts["Saved on this iPhone · waiting to send"]
        XCTAssertTrue(pending.waitForNonExistence(timeout: 20))
        shot("12-recovered-without-duplicates")
        app.buttons["Done"].tap()
        shot("13-finished")
    }
}
