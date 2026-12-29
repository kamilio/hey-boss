import XCTest
import UIKit

extension ConversationUITests {
    @MainActor func testRichContentCachedLaunchKeepsLatestVisible() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        app.launchArguments = []
        defer { app.terminate(); app.launchArguments = [] }
        _ = try pairFixture()
        try control(["richContent": true])

        let lastLink = app.links["complete"]
        let composer = messageField
        for phase in ["normal", "cached-accessibility"] {
            if phase == "cached-accessibility" {
                app.terminate()
                app.launchArguments = ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
                app.launch()
            }
            XCTAssertTrue(lastLink.waitForExistence(timeout: 10), "Missing final link at \(phase)")
            let visible = NSPredicate { _, _ in
                lastLink.isHittable && lastLink.frame.width > 0 && lastLink.frame.height > 0 &&
                    lastLink.frame.minY >= self.app.scrollViews.firstMatch.frame.minY &&
                    lastLink.frame.maxY <= composer.frame.minY
            }
            let result = XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: visible, object: lastLink)], timeout: 5)
            shot("rich-latest-\(phase)")
            XCTAssertEqual(result, .completed, "The final link must be visible above the composer at \(phase).")
            XCTAssertFalse(app.buttons["Back to latest"].exists)
        }
    }

    @MainActor func testRichContentReadingFlow() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        app.launchArguments = []
        defer { app.terminate(); app.launchArguments = []; XCUIDevice.shared.orientation = .portrait }
        _ = try pairFixture()
        try control(["richContent": true])
        let message = app.textViews.matching(NSPredicate(format: "value CONTAINS %@", "A focused conversation")).firstMatch
        XCTAssertTrue(message.waitForExistence(timeout: 10))
        let value = try XCTUnwrap(message.value as? String)
        for text in ["مرحبا", "日本語", "👨‍👩‍👧‍👦", "print(", "complete."] {
            XCTAssertTrue(value.contains(text), "Missing rich content: \(text)")
        }

        func readBackToBeginning(_ name: String) {
            let scroll = app.scrollViews.firstMatch
            let firstLink = app.links.matching(NSPredicate(format: "label BEGINSWITH %@", "A focused conversation")).firstMatch
            shot("\(name)-bottom")
            for index in 0..<24 {
                if firstLink.isHittable && firstLink.frame.height > 0 &&
                    firstLink.frame.minY >= scroll.frame.minY - 1 { break }
                scroll.swipeDown()
                shot("\(name)-reading-\(index)")
            }
            // Per-link bounds remain useful when XCTest reports a zero-sized parent text view.
            XCTAssertTrue(firstLink.isHittable)
            XCTAssertGreaterThan(firstLink.frame.height, 0)
            XCTAssertGreaterThanOrEqual(firstLink.frame.minY, scroll.frame.minY - 1)
            XCTAssertTrue(app.buttons["Chats"].isHittable)
            XCTAssertTrue(messageField.isHittable)
        }

        readBackToBeginning("rich-portrait")
        XCUIDevice.shared.orientation = .landscapeLeft
        var previous = [CGRect](), stable = 0
        let landscape = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            let geometry = [self.app.frame, self.messageField.frame, self.app.buttons["Back to latest"].frame]
            stable = self.app.frame.width > self.app.frame.height && geometry == previous ? stable + 1 : 0
            previous = geometry
            return stable >= 2
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [landscape], timeout: 5), .completed)
        shot("rich-landscape-top")
        app.buttons["Back to latest"].tap()
        shot("rich-landscape-bottom")
        XCTAssertLessThanOrEqual(message.frame.maxX, app.frame.maxX)

        app.terminate()
        XCUIDevice.shared.orientation = .portrait
        app.launchArguments = ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        app.launch()
        XCTAssertTrue(message.waitForExistence(timeout: 10))
        readBackToBeginning("rich-accessibility")
    }
}
