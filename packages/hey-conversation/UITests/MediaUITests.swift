import XCTest

extension ConversationUITests {
    @MainActor func testVoiceMediaPresentationAndRecovery() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        defer { app.terminate(); XCUIDevice.shared.orientation = .portrait }
        _ = try pairFixture()
        try control(["mediaContent": true])
        app.buttons["startVoice"].tap()
        XCTAssertTrue(app.buttons["endVoice"].waitForExistence(timeout: 15))
        let circuit = app.webViews.buttons["Pause"]
        XCTAssertTrue(circuit.waitForExistence(timeout: 15), "Falstad must mount the shared live circuit renderer.")
        circuit.tap()
        XCTAssertTrue(app.webViews.buttons["Play"].exists)
        shot("media-falstad-portrait")

        for kind in ["Mermaid", "Graphviz", "SVG", "Image"] {
            app.descendants(matching: .any).matching(identifier: "selectMedia").firstMatch.tap()
            app.buttons[kind + " example"].tap()
            XCTAssertTrue(app.webViews.images[kind + " example"].waitForExistence(timeout: 10))
            XCTAssertTrue(app.buttons["endVoice"].isHittable)
            shot("media-" + kind.lowercased())
        }
        XCUIDevice.shared.orientation = .landscapeLeft
        XCTAssertTrue(app.buttons["endVoice"].waitForExistence(timeout: 5))
        shot("media-landscape")
        XCUIDevice.shared.orientation = .portrait
        app.buttons["maximizeConversation"].tap()
        XCTAssertTrue(app.buttons["Show media: Falstad example"].waitForExistence(timeout: 5))
        try control(["failMedia": true])
        app.buttons["Show media: Mermaid example"].tap()
        let retry = app.webViews.buttons["Media unavailable · retry"]
        XCTAssertTrue(retry.waitForExistence(timeout: 10))
        try control(["failMedia": false])
        retry.tap()
        XCTAssertTrue(app.webViews.images["Mermaid example"].waitForExistence(timeout: 10))
        app.buttons["endVoice"].tap()
        app.buttons["newConversation"].tap()
        XCTAssertTrue(app.webViews.firstMatch.waitForNonExistence(timeout: 10))
    }
}
