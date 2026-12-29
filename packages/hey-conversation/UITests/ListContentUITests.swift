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
            // UIKit can include surrounding list text in accessibility labels.
            app.links.matching(NSPredicate(format: "label CONTAINS %@", name)).firstMatch
        }
        for phase in ["normal", "accessibility"] {
            if phase == "accessibility" {
                app.terminate()
                app.launchArguments = ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
                app.launch()
            }
            let scroll = app.scrollViews.firstMatch
            let composer = messageField
            func visible(_ link: XCUIElement, in viewport: CGRect, above composerTop: CGFloat) -> Bool {
                guard link.exists else { return false }
                let frame = link.frame
                return frame.width > 0 && frame.height > 0 &&
                    frame.minY >= viewport.minY - 1 && frame.maxY <= composerTop &&
                    frame.minX >= viewport.minX && frame.maxX <= viewport.maxX && link.isHittable
            }
            let last = link("Lists complete")
            XCTAssertTrue(last.waitForExistence(timeout: 10))
            let latestVisible = NSPredicate { _, _ in visible(last, in: scroll.frame, above: composer.frame.minY) }
            XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: latestVisible, object: last)], timeout: 5), .completed)

            var seen = Set<String>()
            for viewport in 0..<60 {
                shot("lists-\(phase)-viewport-\(viewport)")
                let bounds = scroll.frame, composerTop = composer.frame.minY
                for name in sentinels where !seen.contains(name) {
                    if visible(link(name), in: bounds, above: composerTop) { seen.insert(name) }
                }
                if seen.contains("Lists begin") { break }
                // Keep enough overlap to read links wrapping in narrow accessibility-sized lists.
                let start = scroll.coordinate(withNormalizedOffset: CGVector(dx: 0.98, dy: 0.25))
                let end = scroll.coordinate(withNormalizedOffset: CGVector(dx: 0.98, dy: 0.55))
                start.press(forDuration: 0.01, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.1)
            }
            XCTAssertEqual(seen, Set(sentinels), "Every list section must be fully visible while reading at \(phase).")
            XCTAssertTrue(visible(link("Lists begin"), in: scroll.frame, above: composer.frame.minY))
            XCTAssertTrue(app.buttons["Chats"].isHittable)
            XCTAssertTrue(composer.isHittable)
        }
    }
}
