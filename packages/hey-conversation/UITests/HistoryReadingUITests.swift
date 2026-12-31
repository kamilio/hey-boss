import XCTest
import UIKit

extension ConversationUITests {
    @MainActor func testLandscapeKeyboardKeepsLatestLineVisible() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        app.launchArguments = []
        defer { XCUIDevice.shared.orientation = .portrait; app.terminate() }
        _ = try pairFixture()
        try control(["longHistory": true])
        let last = app.textViews["History message 80."].firstMatch
        XCTAssertTrue(last.waitForExistence(timeout: 10))
        messageField.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        XCUIDevice.shared.orientation = .landscapeLeft
        let landscape = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            self.app.frame.width > self.app.frame.height && self.app.keyboards.firstMatch.exists
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [landscape], timeout: 5), .completed)
        let scroll = app.scrollViews.firstMatch
        let visible = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            let line = last.frame, viewport = scroll.frame
            return line.height > 0 && line.minY >= viewport.minY - 1 && line.maxY <= viewport.maxY + 1
        }, object: nil)
        let result = XCTWaiter.wait(for: [visible], timeout: 5)
        shot("landscape-reading-03-empty-composer")
        XCTAssertEqual(result, .completed, "The complete latest line must fit above the focused composer: line=\(last.frame), viewport=\(scroll.frame)")
        messageField.typeText("Keep this thought.")
        XCTAssertEqual(messageField.value as? String, "Keep this thought.")
        XCTAssertGreaterThanOrEqual(last.frame.minY, scroll.frame.minY - 1)
        XCTAssertLessThanOrEqual(last.frame.maxY, scroll.frame.maxY + 1)
        XCTAssertLessThanOrEqual(app.buttons["Send message"].frame.maxY, app.keyboards.firstMatch.frame.minY)
        shot("landscape-reading-04-short-draft")
    }

    @MainActor func testOldestHistoryStaysVisibleAndLastRowClearsLatestButton() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        app.launchArguments = []
        defer { app.terminate(); app.launchArguments = [] }
        _ = try pairFixture()
        try control(["longHistory": true, "mediaContent": true])
        XCTAssertTrue(app.textViews["History message 80."].firstMatch.waitForExistence(timeout: 10))

        let scroll = app.scrollViews.firstMatch
        scroll.swipeDown(velocity: .fast)
        scroll.swipeDown(velocity: .fast)
        let earlier = app.buttons["Earlier messages"]
        XCTAssertTrue(earlier.waitForExistence(timeout: 5))
        earlier.tap()
        XCTAssertTrue(app.staticTexts["History message 21."].waitForExistence(timeout: 10))
        earlier.tap()

        let first = app.staticTexts["History message 1."]
        XCTAssertTrue(first.waitForExistence(timeout: 10))
        // Four recorded checkpoints hold the oldest page for more than two seconds.
        for checkpoint in 1...4 {
            XCTAssertTrue(first.exists && first.isHittable)
            XCTAssertGreaterThan(first.frame.height, 0)
            XCTAssertGreaterThanOrEqual(first.frame.minY, scroll.frame.minY - 1)
            XCTAssertLessThanOrEqual(first.frame.maxY, scroll.frame.maxY)
            XCTAssertFalse(earlier.exists)
            shot("history-reading-oldest-held-\(checkpoint)")
        }

        let readingPosition = first.frame.minY
        app.buttons["Show media: Mermaid example"].tap()
        XCTAssertTrue(app.webViews.images["Mermaid example"].waitForExistence(timeout: 10))
        Thread.sleep(forTimeInterval: 2)
        XCTAssertTrue(app.webViews.images["Mermaid example"].exists, "Opening old media must not fetch a page that replaces it.")
        shot("history-reading-old-media")
        app.buttons["maximizeConversation"].tap()
        XCTAssertTrue(first.waitForExistence(timeout: 5))
        XCTAssertEqual(first.frame.minY, readingPosition, accuracy: 2, "Closing media must preserve the history reading position.")
        shot("history-reading-returned-to-same-position")

        // Read to the end of this twenty-message page, without jumping to latest.
        for checkpoint in 1...3 {
            scroll.swipeUp(velocity: .fast)
            shot("history-reading-toward-last-\(checkpoint)")
        }
        let last = app.textViews["History message 20."].firstMatch
        let latest = app.buttons["Latest messages"]
        XCTAssertTrue(last.waitForExistence(timeout: 5))
        XCTAssertTrue(last.isHittable)
        XCTAssertTrue(latest.isHittable)
        XCTAssertGreaterThan(last.frame.width, 0)
        XCTAssertGreaterThan(last.frame.height, 0)
        let settledBottom = last.frame

        // A further reading gesture must settle at the same bottom, not clear an overlay by overscrolling.
        scroll.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.75))
            .press(forDuration: 0.05, thenDragTo: scroll.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.35)))
        shot("history-reading-final-row-after-extra-scroll")
        XCTAssertEqual(last.frame.minY, settledBottom.minY, accuracy: 2)
        XCTAssertGreaterThanOrEqual(last.frame.minY, scroll.frame.minY)
        XCTAssertLessThanOrEqual(last.frame.maxY, scroll.frame.maxY)
        XCTAssertTrue(last.frame.intersection(latest.frame).isNull,
                      "Latest button \(latest.frame) obscures the final old-page message \(last.frame), which cannot scroll farther upward.")
    }
}
