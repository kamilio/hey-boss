import XCTest
import UIKit

extension ConversationUITests {
    @MainActor func testSidebarScrollingAndDismissal() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        defer { app.terminate(); app.launchArguments = [] }
        for category in ["", "UICTContentSizeCategoryAccessibilityXXXL"] {
            app.launchArguments = category.isEmpty ? [] : ["-UIPreferredContentSizeCategoryName", category]
            _ = try pairFixture()
            let draft = "Keep this draft while I browse chats."
            messageField.tap(); messageField.typeText(draft)
            try control(["manyChats": true])
            app.buttons["Chats"].tap()
            let first = app.buttons["Cloudflare Tunnel and Local App Delivery"]
            XCTAssertTrue(first.waitForExistence(timeout: 5))
            let close = app.buttons["Done"]
            let drawer = app.descendants(matching: .any).matching(identifier: "chatDrawer").firstMatch
            XCTAssertGreaterThan(drawer.frame.width, app.frame.width / 2)
            XCTAssertLessThanOrEqual(drawer.frame.maxX, app.frame.maxX - 44, "Chats must open from the side with the conversation still exposed.")
            XCTAssertTrue(close.exists)
            XCTAssertTrue(close.isHittable)
            XCTAssertTrue(app.buttons["New chat"].isHittable)
            XCTAssertGreaterThanOrEqual(first.frame.minY, max(close.frame.maxY, app.staticTexts["Chats"].frame.maxY) - 1,
                                       "The first chat must start below the sidebar header.")
            shot(category.isEmpty ? "sidebar-03-native-list" : "sidebar-07-largest-text")
            let selected = app.buttons["Plan for today"]
            for _ in 0..<20 {
                if selected.exists && selected.isHittable { break }
                app.swipeUp()
            }
            XCTAssertTrue(selected.isHittable)
            XCTAssertTrue(selected.isSelected)
            XCTAssertTrue(app.buttons["New chat"].isHittable)
            shot(category.isEmpty ? "sidebar-04-scrolled-selection" : "sidebar-08-large-scrolled")
            selected.tap()
            XCTAssertEqual(messageField.value as? String, draft)
            app.buttons["Chats"].tap()
            XCTAssertTrue(close.waitForExistence(timeout: 5))
            close.tap()
            XCTAssertEqual(messageField.value as? String, draft)
            app.buttons["Chats"].tap()
            XCTAssertTrue(close.waitForExistence(timeout: 5))
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.97, dy: 0.5)).tap()
            XCTAssertTrue(close.waitForNonExistence(timeout: 5))
            XCTAssertEqual(messageField.value as? String, draft)
            app.buttons["Chats"].tap()
            XCTAssertTrue(close.waitForExistence(timeout: 5))
            drawer.swipeLeft()
            XCTAssertTrue(close.waitForNonExistence(timeout: 5))
            XCTAssertEqual(messageField.value as? String, draft)
            shot(category.isEmpty ? "sidebar-05-dismissed" : "sidebar-09-large-dismissed")
            app.terminate()
        }
    }

    @MainActor func testLargePhoneSidebarRecoversAfterOfflineRelaunch() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        app.launchArguments = []
        defer { try? control(["offline": false]); XCUIDevice.shared.orientation = .portrait; app.terminate() }
        _ = try pairFixture()
        let screen = app.frame.size
        try XCTSkipIf(min(screen.width, screen.height) < 414, "Requires a large iPhone at its default display size.")
        XCUIDevice.shared.orientation = .landscapeLeft
        let rows = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "chat-"))
        XCTAssertTrue(rows.firstMatch.waitForExistence(timeout: 5))
        let selectedID = try XCTUnwrap(rows.allElementsBoundByIndex.first(where: { $0.isSelected })).identifier
        XCTAssertTrue(app.buttons[selectedID].isHittable)
        XCTAssertFalse(app.buttons["Chats"].exists)
        shot("sidebar-recovery-03-online")
        try control(["offline": true])
        XCTAssertTrue(app.buttons["startVoice"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["startVoice"].isEnabled, "Paired voice capture must not wait for a connection poll.")
        app.terminate(); app.launch()
        XCTAssertTrue(app.buttons["startVoice"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["startVoice"].isEnabled, "Paired voice capture must not wait for a connection poll.")
        shot("sidebar-recovery-04-offline-relaunch")
        try control(["offline": false])
        let recovered = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            self.app.buttons[selectedID].exists && self.app.buttons[selectedID].isSelected &&
                self.app.buttons[selectedID].isHittable && self.app.buttons["startVoice"].isEnabled
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [recovered], timeout: 15), .completed,
                       "The persistent sidebar must reload when the offline launch reconnects.")
        XCTAssertFalse(app.buttons["Chats"].exists)
        shot("sidebar-recovery-05-restored")
    }

    @MainActor func testChatDrawerExposesSelectedConversation() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        app.launchArguments = []
        defer { app.terminate() }
        _ = try pairFixture()
        app.buttons["Chats"].tap()
        let rows = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "chat-"))
        XCTAssertTrue(rows.firstMatch.waitForExistence(timeout: 5))
        let firstID = try XCTUnwrap(rows.allElementsBoundByIndex.first(where: { $0.isSelected })).identifier
        XCTAssertEqual(app.buttons.matching(identifier: firstID).count, 1)
        app.buttons["Done"].tap()
        XCTAssertTrue(app.buttons["New chat"].waitForNonExistence(timeout: 5))
        XCTAssertFalse(rows.firstMatch.exists, "The closed drawer must not expose offscreen chats to accessibility.")
        let field = messageField
        let firstDraft = "Draft in the first conversation."
        let secondDraft = "Draft in the second conversation."
        field.tap(); field.typeText(firstDraft)
        app.buttons["newConversation"].tap()
        let created = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            let value = field.value as? String
            return value == ""
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [created], timeout: 5), .completed)
        field.tap(); field.typeText(secondDraft)
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        let headerTop = app.buttons["Chats"].frame.minY
        shot("selected-chat-02-keyboard-before-drawer")
        app.buttons["Chats"].tap()
        let first = app.buttons[firstID]
        XCTAssertTrue(first.waitForExistence(timeout: 5))
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5))
        for control in [app.buttons["New chat"], app.buttons["Done"]] {
            XCTAssertTrue(control.isHittable)
            XCTAssertGreaterThanOrEqual(control.frame.minY, headerTop,
                                       "Opening chats from the keyboard must keep its controls below the status bar.")
        }
        shot("selected-chat-02a-drawer-after-keyboard")
        let secondID = try XCTUnwrap(rows.allElementsBoundByIndex.first(where: { $0.isSelected })).identifier
        XCTAssertNotEqual(secondID, firstID)
        XCTAssertEqual(app.buttons.matching(identifier: secondID).count, 1)

        for (selectedID, otherID, draft) in [(firstID, secondID, firstDraft), (secondID, firstID, secondDraft)] {
            app.buttons[selectedID].tap()
            let switched = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                field.value as? String == draft
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [switched], timeout: 5), .completed)
            app.buttons["Chats"].tap()
            let selected = app.buttons[selectedID]
            XCTAssertTrue(selected.waitForExistence(timeout: 5))
            shot("selected-chat-\(selectedID == firstID ? "03-first" : "04-second")")
            XCTAssertTrue(selected.isSelected, "VoiceOver must identify the current conversation as selected.")
            XCTAssertFalse(app.buttons[otherID].isSelected, "The previous conversation must lose its selected trait.")
        }
    }

    @MainActor func testLargePhoneSidebarRotationPreservesDraft() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        app.launchArguments = []
        defer { XCUIDevice.shared.orientation = .portrait; app.terminate() }
        _ = try pairFixture()
        // Use the app window; the automation runner can report a different screen size.
        let screen = app.frame.size
        try XCTSkipIf(min(screen.width, screen.height) < 414, "Requires a large iPhone at its default display size.")
        let message = "Keep this conversation through sidebar rotation."
        let draft = "First draft line.\nSecond draft line.\nThird draft line."
        let field = messageField
        field.tap(); field.typeText(message)
        app.buttons["Send message"].tap()
        XCTAssertTrue(app.staticTexts[message].waitForExistence(timeout: 10))
        field.tap(); field.typeText(draft)
        app.buttons["Chats"].tap()
        let rows = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "chat-"))
        XCTAssertTrue(rows.firstMatch.waitForExistence(timeout: 5))
        let rowID = try XCTUnwrap(rows.allElementsBoundByIndex.first(where: { $0.isSelected })).identifier
        let row = app.buttons[rowID]
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5))
        shot("adaptive-sidebar-03-portrait-drawer")

        XCUIDevice.shared.orientation = .landscapeLeft
        let landscape = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            self.app.frame.width > self.app.frame.height && !self.app.buttons["Chats"].exists && row.isHittable && field.isHittable
        }, object: nil)
        let expanded = XCTWaiter.wait(for: [landscape], timeout: 5)
        shot("adaptive-sidebar-04-persistent-landscape")
        XCTAssertEqual(expanded, .completed, "Run on a large iPhone whose landscape size class displays the persistent sidebar.")
        XCTAssertEqual(app.buttons.matching(identifier: rowID).count, 1)
        row.tap()
        XCTAssertEqual(field.value as? String, draft)
        XCTAssertEqual(app.staticTexts.matching(identifier: message).count, 1)

        field.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        shot("adaptive-sidebar-05-landscape-keyboard")
        XCTAssertEqual(field.value as? String, draft)
        XCTAssertTrue(row.isHittable)
        XCTAssertGreaterThanOrEqual(field.frame.minX, row.frame.maxX)
        XCTAssertLessThanOrEqual(field.frame.maxY, app.buttons["Send message"].frame.minY)
        XCTAssertLessThanOrEqual(app.buttons["Send message"].frame.maxY, app.keyboards.firstMatch.frame.minY)
        let settings = app.buttons["Connection settings"]
        XCTAssertGreaterThanOrEqual(settings.frame.minY, app.frame.minY)
        XCTAssertLessThanOrEqual(settings.frame.maxY, app.keyboards.firstMatch.frame.minY)
        settings.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        XCTAssertTrue(app.buttons["Done"].waitForExistence(timeout: 5))
        app.buttons["Done"].tap()
        XCTAssertEqual(field.value as? String, draft)
        field.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))

        XCUIDevice.shared.orientation = .portrait
        let portrait = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            self.app.frame.height > self.app.frame.width && self.app.buttons["Chats"].isHittable
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [portrait], timeout: 5), .completed)
        shot("adaptive-sidebar-06-portrait-return")
        XCTAssertEqual(field.value as? String, draft)
        XCTAssertEqual(app.staticTexts.matching(identifier: message).count, 1)
        XCTAssertLessThanOrEqual(app.buttons["Send message"].frame.maxY, app.keyboards.firstMatch.frame.minY)
        app.buttons["Chats"].tap()
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        XCTAssertEqual(app.buttons.matching(identifier: rowID).count, 1)
        shot("adaptive-sidebar-07-restored-drawer")
        row.tap()
        XCTAssertEqual(field.value as? String, draft)
        XCTAssertEqual(app.staticTexts.matching(identifier: message).count, 1)
    }

    @MainActor func testOfflineDrawerKeepsNavigationAvailable() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        app.launchArguments = []
        defer { try? control(["offline": false]); app.terminate() }
        _ = try pairFixture()
        try control(["offline": true])
        XCTAssertTrue(app.buttons["startVoice"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["startVoice"].isEnabled, "Paired voice capture must not wait for a connection poll.")
        XCTAssertTrue(app.buttons["newConversation"].isEnabled)
        app.buttons["Chats"].tap()
        let newChat = app.buttons["New chat"]
        XCTAssertTrue(newChat.waitForExistence(timeout: 5))
        shot("offline-drawer-03-new-chat")
        XCTAssertTrue(newChat.isEnabled, "The drawer must allow new chats immediately, matching the header.")
    }
}
