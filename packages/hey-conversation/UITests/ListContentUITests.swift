import XCTest
import UIKit

extension ConversationUITests {
    @MainActor func testListContentReadingFlow() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        app.launchArguments = []
        defer { app.terminate(); app.launchArguments = [] }
        _ = try pairFixture()
        try control(["listContent": true])

        let sentinels = ["Lists begin", "Level one", "Level two", "Level three", "Level four",
                         "Level five", "Level six", "Ordered items", "Ninety-eight", "Continuation",
                         "Ninety-nine", "One hundred", "Separate list", "Wide ordinal",
                         "Plain paragraph", "Plain bullet", "Lists complete"]
        func link(_ name: String) -> XCUIElement {
            // UIKit includes the bullet or ordinal when it shares the link's range.
            app.links.matching(NSPredicate(format: "label CONTAINS %@", name)).firstMatch
        }
        for phase in ["normal", "accessibility"] {
            if phase == "accessibility" {
                app.terminate()
                app.launchArguments = ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
                app.launch()
            }
            let scroll = app.scrollViews.firstMatch
            let composer = app.textFields["message"]
            func visible(_ link: XCUIElement) -> Bool {
                link.exists && link.isHittable && link.frame.width > 0 && link.frame.height > 0 &&
                    link.frame.minY >= scroll.frame.minY - 1 && link.frame.maxY <= composer.frame.minY &&
                    link.frame.minX >= scroll.frame.minX && link.frame.maxX <= scroll.frame.maxX
            }
            let last = link("Lists complete")
            XCTAssertTrue(last.waitForExistence(timeout: 10))
            let latestVisible = NSPredicate { _, _ in visible(last) }
            XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: latestVisible, object: last)], timeout: 5), .completed)

            var seen = Set<String>()
            for viewport in 0..<60 {
                shot("lists-\(phase)-viewport-\(viewport)")
                for name in sentinels where visible(link(name)) { seen.insert(name) }
                if visible(link("Lists begin")) { break }
                // Keep enough overlap to read links wrapping in narrow accessibility-sized lists.
                let start = scroll.coordinate(withNormalizedOffset: CGVector(dx: 0.98, dy: 0.25))
                let end = scroll.coordinate(withNormalizedOffset: CGVector(dx: 0.98, dy: 0.55))
                start.press(forDuration: 0.01, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.1)
            }
            XCTAssertEqual(seen, Set(sentinels), "Every list section must be fully visible while reading at \(phase).")
            XCTAssertTrue(visible(link("Lists begin")))
            XCTAssertTrue(app.buttons["Chats"].isHittable)
            XCTAssertTrue(composer.isHittable)
        }
    }
}
