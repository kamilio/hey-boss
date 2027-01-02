import XCTest

extension ConversationUITests {
    private var nativeKeyboardMessageField: XCUIElement {
        app.descendants(matching: .any).matching(identifier: "message").firstMatch
    }

    @MainActor func testLargestTextComposerWithKeyboard() throws {
        continueAfterFailure = false
        app.launchArguments = ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        defer { app.terminate(); app.launchArguments = [] }
        _ = try pairFixture()
        nativeKeyboardMessageField.tap(); nativeKeyboardMessageField.typeText("Keep this thought.")
        let send = app.buttons["Send message"]
        XCTAssertTrue(send.isHittable)
        XCTAssertTrue(app.keyboards.firstMatch.exists)
        XCTAssertLessThanOrEqual(send.frame.maxY, app.keyboards.firstMatch.frame.minY + 1)
        XCTAssertGreaterThanOrEqual(nativeKeyboardMessageField.frame.minY, app.frame.minY)
        XCTAssertLessThanOrEqual(nativeKeyboardMessageField.frame.maxY, send.frame.maxY)
        shot("native-keyboard-largest-text-composer")
        nativeKeyboardMessageField.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5))
        XCTAssertEqual(nativeKeyboardMessageField.value as? String, "Keep this thought.")
    }

    @MainActor func testCommandReturnSendsOnceAndReturnKeepsNewline() throws {
        continueAfterFailure = false
        _ = try pairFixture()
        defer { app.terminate() }
        let message = "First keyboard line\nSecond keyboard line"
        nativeKeyboardMessageField.tap()
        nativeKeyboardMessageField.typeText("First keyboard line")
        nativeKeyboardMessageField.typeKey(.return, modifierFlags: [])
        nativeKeyboardMessageField.typeText("Second keyboard line")
        XCTAssertEqual(nativeKeyboardMessageField.value as? String, message)
        XCTAssertFalse(app.staticTexts[message].exists)
        nativeKeyboardMessageField.typeKey(.return, modifierFlags: .command)
        XCTAssertTrue(app.staticTexts[message].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["Send message"].isEnabled)
        nativeKeyboardMessageField.typeKey(.return, modifierFlags: .command)
        XCTAssertEqual(app.staticTexts.matching(identifier: message).count, 1)
    }

    @MainActor func testEscapeDismissesKeyboardDrawerSettingsAndPresentation() throws {
        continueAfterFailure = false
        _ = try pairFixture()
        defer { app.terminate() }
        let draft = "Keep this while closing controls."
        nativeKeyboardMessageField.tap(); nativeKeyboardMessageField.typeText(draft)
        nativeKeyboardMessageField.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5))
        XCTAssertEqual(nativeKeyboardMessageField.value as? String, draft)

        app.buttons["Chats"].tap()
        XCTAssertTrue(app.buttons["Plan for today"].waitForExistence(timeout: 5))
        app.typeKey(.return, modifierFlags: .command)
        XCTAssertFalse(app.staticTexts[draft].exists, "The hidden composer must not send from the chat drawer.")
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(app.buttons["Plan for today"].waitForNonExistence(timeout: 5))
        XCTAssertEqual(nativeKeyboardMessageField.value as? String, draft)

        app.buttons["Connection settings"].tap()
        XCTAssertTrue(app.buttons["Update connection"].waitForExistence(timeout: 5))
        app.buttons["Update connection"].tap()
        XCTAssertTrue(app.secureTextFields["connectionProfile"].waitForExistence(timeout: 5))
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(app.secureTextFields["connectionProfile"].waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Update connection"].exists)
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(app.buttons["Update connection"].waitForNonExistence(timeout: 5))

        app.buttons["maximizeConversation"].tap()
        XCTAssertEqual(app.buttons["maximizeConversation"].label, "Minimize conversation")
        app.typeKey(.escape, modifierFlags: [])
        let minimized = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", "Maximize conversation"), object: app.buttons["maximizeConversation"])
        XCTAssertEqual(XCTWaiter.wait(for: [minimized], timeout: 5), .completed)
        XCTAssertEqual(nativeKeyboardMessageField.value as? String, draft)
        XCTAssertFalse(app.keyboards.firstMatch.exists)
    }

    // Run with microphone access revoked, like testMicrophonePermissionDeniedFlow.
    @MainActor func testDeniedMicrophoneOpensSettingsAndPreservesDraft() throws {
        continueAfterFailure = false
        _ = try pairFixture()
        defer { app.terminate() }
        let settings = app.buttons["microphoneSettings"].firstMatch
        guard settings.waitForExistence(timeout: 2) else {
            throw XCTSkip("Run this check with microphone access revoked.")
        }
        let draft = "Microphone settings must preserve this draft."
        nativeKeyboardMessageField.tap(); nativeKeyboardMessageField.typeText(draft)
        app.buttons["startVoice"].tap()
        XCTAssertTrue(settings.waitForExistence(timeout: 5))
        XCTAssertTrue(settings.isHittable)
        settings.tap()
        let preferences = XCUIApplication(bundleIdentifier: "com.apple.Preferences")
        XCTAssertTrue(preferences.wait(for: .runningForeground, timeout: 5))
        app.activate()
        XCTAssertTrue(nativeKeyboardMessageField.waitForExistence(timeout: 5))
        XCTAssertEqual(nativeKeyboardMessageField.value as? String, draft)
        XCTAssertTrue(app.buttons["startVoice"].isEnabled)
    }
}
