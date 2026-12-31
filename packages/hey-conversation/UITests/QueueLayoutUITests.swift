import XCTest
import UIKit

extension ConversationUITests {
    @MainActor func testQueuedMessageKeepsItsWrappingAfterAcknowledgement() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        app.launchArguments = []
        defer { try? control(["offline": false]); app.terminate() }
        _ = try pairFixture()
        try control(["offline": true])
        XCTAssertTrue(app.buttons["startVoice"].waitForExistence(timeout: 10))
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == false"), object: app.buttons["startVoice"])], timeout: 12), .completed)
        let message = "Keep this queued message in exactly the same place when the connection returns, without changing its wrapping."
        messageField.tap(); messageField.typeText(message)
        app.buttons["Send message"].tap()
        XCTAssertTrue(app.staticTexts["Saved on iPhone"].waitForExistence(timeout: 10))
        app.buttons["Connection settings"].tap(); app.buttons["Done"].tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5))
        let texts = app.staticTexts.matching(identifier: message)
        XCTAssertEqual(texts.count, 1)
        XCTAssertTrue(texts.firstMatch.isHittable)
        shot("queue-layout-03-offline-message")
        let queued = texts.firstMatch.frame

        try control(["offline": false, "lost": true])
        XCTAssertTrue(app.staticTexts["Saved on iPhone"].waitForNonExistence(timeout: 20))
        XCTAssertEqual(texts.count, 1, "A lost acknowledgement must not produce a duplicate message.")
        XCTAssertTrue(texts.firstMatch.isHittable)
        shot("queue-layout-04-confirmed-message")
        let confirmed = texts.firstMatch.frame
        XCTAssertEqual(confirmed.width, queued.width, accuracy: 1,
                       "Acknowledgement must not change the user's message width.")
        XCTAssertEqual(confirmed.height, queued.height, accuracy: 1,
                       "Acknowledgement must not rewrap the user's message.")
    }
}
