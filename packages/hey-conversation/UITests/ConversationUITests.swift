import XCTest
import UIKit

final class ConversationUITests: XCTestCase {
    @MainActor func testResponseStopPreservesQueuedDraft() throws {
        continueAfterFailure = false
        _ = try pairFixture()
        defer { app.terminate() }
        try control(["holdReply": true])
        messageField.tap(); messageField.typeText("Keep working.")
        app.buttons["primaryComposerAction"].tap()
        XCTAssertTrue(app.buttons["Stop reply"].waitForExistence(timeout: 10))
        messageField.tap(); messageField.typeText("Keep this draft after stopping.")
        XCTAssertEqual(app.buttons["primaryComposerAction"].label, "Queue message")
        let stop = app.buttons["responseStop"]
        XCTAssertTrue(stop.isHittable)
        XCTAssertEqual(app.buttons.matching(NSPredicate(format: "label == %@", "Stop reply")).count, 1)
        stop.tap()
        XCTAssertTrue(stop.waitForNonExistence(timeout: 5))
        XCTAssertEqual(messageField.value as? String, "Keep this draft after stopping.")
        XCTAssertEqual(app.buttons["primaryComposerAction"].label, "Send message")
        shot("states-12-stop-preserves-draft")
    }

    @MainActor func testPrimaryComposerDeliveryApprovalAndQueueStates() throws {
        continueAfterFailure = false
        _ = try pairFixture()
        defer { try? control(["offline": false, "releaseActions": true]); app.terminate() }
        if app.buttons["speakReplies"].value as? String == "On" { app.buttons["speakReplies"].tap() }
        let primary = app.buttons["primaryComposerAction"]
        XCTAssertTrue(primary.exists)
        XCTAssertFalse(primary.isEnabled)
        try control(["holdReply": true, "deferIdleState": true])
        messageField.tap(); messageField.typeText("Check this connection.")
        let sendFrame = primary.frame
        primary.tap()
        XCTAssertTrue(app.staticTexts["Check this connection."].waitForExistence(timeout: 5))
        XCTAssertTrue(app.descendants(matching: .any)["responseStatus"].waitForExistence(timeout: 5))
        XCTAssertFalse(primary.isEnabled, "A send with no confirmed turn cannot cancel an unknown reply.")
        shot("states-01-sending")
        try control(["releaseIdleState": true])
        let stopped = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in primary.label == "Stop reply" }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [stopped], timeout: 10), .completed)
        XCTAssertEqual(primary.frame.minX, sendFrame.minX, accuracy: 1)
        XCTAssertEqual(app.buttons.matching(NSPredicate(format: "label == %@", "Stop reply")).count, 1)
        shot("states-02-thinking")
        messageField.typeKey(.return, modifierFlags: .command)
        XCTAssertEqual(primary.label, "Stop reply", "Command-Return must never invoke Stop.")
        messageField.tap(); messageField.typeText("Check the next route.")
        XCTAssertEqual(primary.label, "Queue message")
        XCTAssertTrue(app.buttons["responseStop"].isHittable)
        XCTAssertEqual(app.buttons.matching(NSPredicate(format: "label == %@", "Stop reply")).count, 1)
        shot("states-03-draft-queues")
        try control(["longApproval": true])
        XCTAssertTrue(app.buttons["Allow once"].waitForExistence(timeout: 5))
        XCTAssertTrue(messageField.exists)
        XCTAssertEqual(primary.label, "Queue message")
        XCTAssertTrue(app.buttons["responseStop"].isHittable)
        shot("states-04-approval-with-draft")
        primary.tap()
        let queued = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in primary.label == "Stop reply" }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [queued], timeout: 5), .completed)
        XCTAssertTrue(app.buttons["Allow once"].exists)
        shot("states-05-approval-stop")
        try control(["longApproval": false, "toolActivity": true, "streamReply": true])
        XCTAssertTrue(app.staticTexts["Run checks · Running"].waitForExistence(timeout: 5))
        shot("states-06-working")
        try control(["deferActions": true])
        primary.tap()
        let stopping = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in primary.label == "Stopping reply" }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [stopping], timeout: 5), .completed)
        XCTAssertFalse(primary.isEnabled)
        shot("states-07-stopping")
        try control(["releaseActions": true])
        XCTAssertTrue(app.buttons["Resume queued messages"].waitForExistence(timeout: 5))
        shot("states-08-queue-paused")
        app.buttons["Resume queued messages"].tap()
        try control(["finishReply": true, "suggestion": "Check the next step.", "completeTools": true])
        let suggested = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in primary.label == "Send suggested message" }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [suggested], timeout: 10), .completed)
        XCTAssertEqual(messageField.value as? String, "")
        shot("states-09-suggestion-placeholder")
        messageField.tap(); messageField.typeText(" ")
        XCTAssertFalse(primary.isEnabled, "Whitespace must not submit the now-hidden suggestion.")
        try control(["offline": true])
        messageField.typeText("Keep this offline.")
        primary.tap()
        XCTAssertTrue(app.staticTexts.matching(identifier: "Saved on iPhone").firstMatch.waitForExistence(timeout: 10))
        shot("states-10-offline")
        try control(["offline": false])
        XCTAssertTrue(app.staticTexts.matching(identifier: "Saved on iPhone").firstMatch.waitForNonExistence(timeout: 15))
        app.buttons["startVoice"].tap()
        XCTAssertTrue(app.buttons["endVoice"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["muteVoice"].exists)
        shot("states-11-voice-controls")
        app.buttons["endVoice"].tap()
        XCTAssertTrue(primary.waitForExistence(timeout: 5))
    }

    @MainActor func testColdLaunchAwayFromHomeAndOfflineRecovery() throws {
        continueAfterFailure = false
        _ = try pairFixture(udp: true)
        defer { try? control(["reset": true]); app.terminate() }
        // Saved outboxes from an interrupted test must stay in their original chat.
        app.buttons["New conversation"].tap()
        XCTAssertTrue(app.staticTexts["Saved while away from home."].waitForNonExistence(timeout: 5))
        app.terminate()
        try control(["localHang": true, "bridgeDown": true])
        app.launch()
        XCTAssertFalse(app.secureTextFields["connectionProfile"].exists)
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            self.app.buttons["startVoice"].exists && self.app.buttons["startVoice"].isEnabled
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 8), .completed)
        app.buttons["Connection settings"].tap()
        XCTAssertTrue(app.staticTexts.matching(identifier: "connectionRoute")
            .matching(NSPredicate(format: "label CONTAINS %@", "Private tunnel")).firstMatch.waitForExistence(timeout: 5))
        app.buttons["Done"].tap()
        app.buttons["startVoice"].tap()
        XCTAssertTrue(app.buttons["endVoice"].waitForExistence(timeout: 15))
        XCTAssertTrue(app.otherElements.matching(identifier: "voiceTitle")
            .matching(NSPredicate(format: "label == %@", "Listening")).firstMatch.waitForExistence(timeout: 15))
        shot("remote-cold-launch-voice")
        app.buttons["endVoice"].tap()
        XCTAssertTrue(app.buttons["startVoice"].waitForExistence(timeout: 10))

        try control(["offline": true])
        let composer = app.descendants(matching: .any).matching(identifier: "message").firstMatch
        composer.tap(); composer.typeText("Saved while away from home.")
        app.buttons["Send message"].tap()
        XCTAssertTrue(app.staticTexts["Saved on iPhone"].waitForExistence(timeout: 5))
        app.terminate(); app.launch()
        XCTAssertTrue(app.staticTexts["Saved while away from home."].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Saved on iPhone"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.secureTextFields["connectionProfile"].exists)
        shot("remote-offline-cold-launch")
        try control(["offline": false, "lost": true])
        XCTAssertTrue(app.staticTexts["Saved on iPhone"].waitForNonExistence(timeout: 20))
        XCTAssertEqual(app.staticTexts.matching(identifier: "Saved while away from home.").count, 1)
        shot("remote-cold-launch-recovered")
    }

    @MainActor func testVoiceCaptureControlsDuringPendingStart() throws {
        continueAfterFailure = false
        _ = try pairFixture()
        defer { try? control(["pendingStart": false]); app.terminate() }
        try control(["pendingStart": true])
        app.buttons["startVoice"].tap()
        XCTAssertTrue(app.buttons["endVoice"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.buttons["Mute microphone"].isEnabled)
        let status = app.descendants(matching: .any).matching(identifier: "voiceTitle")
        XCTAssertTrue(status.matching(NSPredicate(format: "label == %@", "Listening")).firstMatch.waitForExistence(timeout: 5), "Local capture must appear while the server start is held.")
        XCTAssertEqual(app.buttons.matching(identifier: "muteVoice").count, 1)
        XCTAssertEqual(app.buttons.matching(identifier: "endVoice").count, 1)
        XCTAssertFalse(app.staticTexts["Connecting…"].exists)
        XCTAssertFalse(app.staticTexts["Reconnecting"].exists)
        XCTAssertFalse(app.activityIndicators.firstMatch.exists)
        shot("pending-voice-capturing")
        app.buttons["Mute microphone"].tap()
        XCTAssertTrue(app.buttons["Unmute microphone"].waitForExistence(timeout: 1))
        XCTAssertFalse(app.staticTexts["Muted"].exists)
        XCTAssertFalse(status.firstMatch.exists, "Intentional mute has one control and no duplicate idle status.")
        shot("pending-voice-muted")
        app.buttons["Unmute microphone"].tap()
        XCTAssertTrue(status.matching(NSPredicate(format: "label == %@", "Listening")).firstMatch.waitForExistence(timeout: 1))
        app.buttons["endVoice"].tap()
        XCTAssertTrue(app.buttons["startVoice"].waitForExistence(timeout: 1), "End must finish locally while the server start is held.")
        XCTAssertFalse(status.firstMatch.exists)
        shot("pending-voice-ended")
        try control(["pendingStart": false])
        XCTAssertFalse(app.buttons["endVoice"].exists)
    }

    @MainActor func testToolCallsDuringVoiceFlow() throws {
        continueAfterFailure = false
        _ = try pairFixture()
        app.buttons["startVoice"].tap()
        XCTAssertTrue(app.buttons["endVoice"].waitForExistence(timeout: 15))
        try control(["toolActivity": true])
        let running = app.buttons["Run checks · Running"]
        XCTAssertTrue(running.waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["2 steps"].isHittable)
        XCTAssertTrue(app.buttons["Read missing file · Failed"].isHittable)
        XCTAssertFalse(app.staticTexts["cargo test\nChecking voice playback…"].exists)
        running.tap()
        XCTAssertTrue(app.staticTexts["cargo test\nChecking voice playback…"].waitForExistence(timeout: 5))
        shot("tools-03-running-during-voice")
        // Polls omit tools when unchanged; expanding details must survive those polls.
        Thread.sleep(forTimeInterval: 2)
        XCTAssertTrue(app.staticTexts["cargo test\nChecking voice playback…"].isHittable)
        running.tap()
        app.buttons["Read missing file · Failed"].tap()
        XCTAssertTrue(app.staticTexts["File not found"].waitForExistence(timeout: 5))
        app.buttons["Read missing file · Failed"].tap()
        try control(["completeTools": true, "toolReply": true])
        XCTAssertTrue(app.buttons["3 steps"].waitForExistence(timeout: 10))
        XCTAssertFalse(running.exists)
        app.buttons["3 steps"].tap()
        let completed = app.staticTexts["Read settings\nVoice enabled\n\nCheck connection\nConnected\n\nRun checks\nAll checks passed"]
        XCTAssertTrue(completed.waitForExistence(timeout: 5))
        let reply = app.textViews["The checks are complete."].firstMatch
        XCTAssertTrue(reply.waitForExistence(timeout: 5))
        XCTAssertLessThan(completed.frame.minY, reply.frame.minY)
        XCTAssertTrue(app.buttons["endVoice"].isHittable)
        shot("tools-04-completed-steps")
        app.buttons["endVoice"].tap()
        XCTAssertTrue(app.buttons["startVoice"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["3 steps"].exists, "Tool history remains visible after voice ends.")
        app.buttons["New conversation"].tap()
        XCTAssertTrue(app.buttons["3 steps"].waitForNonExistence(timeout: 10))
    }

    @MainActor func testCalmConnectionAndSendFeedback() throws {
        continueAfterFailure = false
        let messageField = app.descendants(matching: .any).matching(identifier: "message").firstMatch
        _ = try pairFixture()
        defer { try? control(["offline": false]); app.terminate() }
        messageField.tap(); messageField.typeText("An ordinary send stays quiet.")
        app.buttons["Send message"].tap()
        XCTAssertTrue(app.staticTexts["An ordinary send stays quiet."].waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["Saved on iPhone"].exists)
        XCTAssertFalse(app.staticTexts["notice"].exists)
        shot("calm-03-normal-send")

        try control(["offline": true])
        let transient = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            self.app.staticTexts["Reconnecting"].exists || self.app.staticTexts["Reconnecting to your Mac…"].exists || self.app.staticTexts["notice"].exists
        }, object: nil)
        transient.isInverted = true
        XCTAssertEqual(XCTWaiter.wait(for: [transient], timeout: 4), .completed)
        try control(["offline": false])
        XCTAssertFalse(app.staticTexts["Reconnecting"].exists)

        try control(["offline": true])
        XCTAssertTrue(app.buttons["startVoice"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["startVoice"].isEnabled, "Paired voice capture must not wait for a connection poll.")
        messageField.tap(); messageField.typeText("Keep this safely until my Mac returns.")
        app.buttons["Send message"].tap()
        XCTAssertTrue(app.staticTexts["Saved on iPhone"].waitForExistence(timeout: 8))
        XCTAssertFalse(app.staticTexts["notice"].exists)
        app.buttons["Connection settings"].tap(); app.buttons["Done"].tap()
        XCTAssertTrue(app.staticTexts["connectionRoute"].waitForNonExistence(timeout: 5))
        shot("calm-04-offline")
        app.buttons["Chats"].tap()
        XCTAssertFalse(app.staticTexts["Chats will refresh when connected."].exists)
        shot("calm-05-offline-chats")
        try control(["offline": false, "lost": true])
        XCTAssertTrue(app.buttons["Plan for today"].waitForExistence(timeout: 15))
        app.buttons["Done"].tap()
        XCTAssertTrue(app.staticTexts["Saved on iPhone"].waitForNonExistence(timeout: 20))
        XCTAssertEqual(app.staticTexts.matching(identifier: "Keep this safely until my Mac returns.").count, 1)
        XCTAssertFalse(app.staticTexts["notice"].exists)
        shot("calm-06-recovered")
    }

    let app = XCUIApplication()
    // Find the composer independently of the platform's accessibility element type.
    var messageField: XCUIElement { app.descendants(matching: .any).matching(identifier: "message").firstMatch }
    func shot(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot()); attachment.name = name; attachment.lifetime = .keepAlways; add(attachment)
        // Keep each checkpoint visible in the requested 3 fps recording review.
        Thread.sleep(forTimeInterval: 0.75)
    }
    func control(_ value: [String: Any]) throws {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:4787/control")!)
        request.httpMethod = "POST"; request.httpBody = try JSONSerialization.data(withJSONObject: value)
        let done = expectation(description: "Fixture control")
        URLSession.shared.dataTask(with: request) { _, _, error in XCTAssertNil(error); done.fulfill() }.resume()
        wait(for: [done], timeout: 5)
    }
    func copiedCommandProfile(copyToSimulator: Bool = false, udp: Bool = false) throws -> String {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:4787/test-profile")!)
        request.httpMethod = "POST"
        request.httpBody = try JSONSerialization.data(withJSONObject: ["copiedCommand": true, "copyToSimulator": copyToSimulator, "udp": udp])
        let done = expectation(description: "Fixture profile")
        var profile: String?
        URLSession.shared.dataTask(with: request) { data, response, error in
            XCTAssertNil(error)
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
            profile = data.flatMap { String(data: $0, encoding: .utf8) }
            done.fulfill()
        }.resume()
        // Host simulator clipboard tools can wait behind Xcode's setup work.
        wait(for: [done], timeout: 60)
        return try XCTUnwrap(profile)
    }
    @MainActor func pairFixture(udp: Bool = false) throws -> String {
        try control(["reset": true, "silentPlayback": true])
        app.launch()
        // A previous run may have retained its Keychain connection.
        if app.buttons["Connection settings"].waitForExistence(timeout: 3) {
            app.buttons["Connection settings"].tap()
            for _ in 0..<3 where !app.buttons["Disconnect this iPhone"].isHittable { app.swipeUp() }
            app.buttons["Disconnect this iPhone"].tap()
            app.buttons["Disconnect"].tap()
        }
        XCTAssertTrue(app.secureTextFields["connectionProfile"].waitForExistence(timeout: 5))
        shot("01-welcome")
        app.staticTexts["pairingTitle"].press(forDuration: 1)
        app.buttons["copyPairingCommand"].tap()
        let connectionProfile = try copiedCommandProfile(copyToSimulator: true, udp: udp)
        let field = app.secureTextFields["connectionProfile"]
        field.tap()
        let keyboardReady = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            let keyboard = self.app.keyboards.firstMatch
            guard keyboard.exists else { return false }
            let frame = field.frame
            return frame.height > 0 && frame.minY >= self.app.frame.minY && frame.maxY <= keyboard.frame.minY
        }, object: nil)
        let settled = XCTWaiter.wait(for: [keyboardReady], timeout: 5)
        XCTAssertEqual(settled, .completed, "The pairing field must be fully above the keyboard before opening Paste.")
        guard settled == .completed else {
            throw NSError(domain: "ConversationUITests.Keyboard", code: 1, userInfo: [NSLocalizedDescriptionKey: "Pairing field did not clear the keyboard."])
        }
        field.press(forDuration: 1)
        let paste = app.descendants(matching: .any).matching(identifier: "Paste").firstMatch
        XCTAssertTrue(paste.waitForExistence(timeout: 5))
        paste.tap()
        let allowPaste = app.buttons["Allow Paste"]
        if allowPaste.waitForExistence(timeout: 2) { allowPaste.tap() }
        app.buttons["connect"].tap()
        XCTAssertTrue(app.buttons["startVoice"].waitForExistence(timeout: 15))
        XCTAssertTrue(app.buttons["startVoice"].isEnabled)
        shot("02-ready")
        return connectionProfile
    }
    @MainActor func testRecordedConversationFlow() throws {
        continueAfterFailure = false
        let connectionProfile = try pairFixture()
        app.buttons["Connection settings"].tap()
        XCTAssertTrue(app.staticTexts.matching(identifier: "connectionRoute").matching(NSPredicate(format: "label CONTAINS %@", "Wi-Fi")).firstMatch.waitForExistence(timeout: 10))
        shot("03-connection")
        app.buttons["Update connection"].tap()
        XCTAssertTrue(app.secureTextFields["connectionProfile"].waitForExistence(timeout: 5))
        shot("03a-update-connection")
        app.secureTextFields["connectionProfile"].tap()
        app.secureTextFields["connectionProfile"].typeText(connectionProfile)
        app.buttons["connect"].tap()
        XCTAssertTrue(app.secureTextFields["connectionProfile"].waitForNonExistence(timeout: 15))
        app.buttons["Done"].tap()
        messageField.tap(); messageField.typeText("Help me plan the rest of today.")
        app.buttons["Send message"].tap()
        XCTAssertTrue(app.staticTexts["Help me plan the rest of today."].waitForExistence(timeout: 10))
        shot("04-transcript")
        app.buttons["Chats"].tap()
        XCTAssertTrue(app.buttons["Plan for today"].waitForExistence(timeout: 5))
        shot("05-history"); app.buttons["Done"].tap()
        addUIInterruptionMonitor(withDescription: "Microphone") { alert in
            if alert.buttons["Allow"].exists { alert.buttons["Allow"].tap(); return true }
            if alert.buttons["OK"].exists { alert.buttons["OK"].tap(); return true }
            return false
        }
        // Tap near the edge, not the glyph, to exercise the full native touch target.
        app.buttons["startVoice"].coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).withOffset(CGVector(dx: 18, dy: 0)).tap()
        if !app.buttons["endVoice"].waitForExistence(timeout: 3) { app.tap() }
        XCTAssertTrue(app.buttons["endVoice"].waitForExistence(timeout: 15))
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "voiceTitle").matching(NSPredicate(format: "label == %@", "Listening")).firstMatch.waitForExistence(timeout: 15))
        shot("06-voice-at-home")
        try control(["localDown": true])
        app.buttons["Connection settings"].tap()
        XCTAssertTrue(app.staticTexts.matching(identifier: "connectionRoute").matching(NSPredicate(format: "label CONTAINS %@", "Private tunnel")).firstMatch.waitForExistence(timeout: 20))
        shot("07-automatic-tunnel"); app.buttons["Done"].tap()
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "voiceTitle").matching(NSPredicate(format: "label == %@", "Listening")).firstMatch.waitForExistence(timeout: 10))
        app.buttons["Mute microphone"].tap()
        XCTAssertTrue(app.buttons["Unmute microphone"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["Muted"].exists)
        XCTAssertEqual(app.buttons.matching(identifier: "muteVoice").count, 1)
        shot("08-muted")
        app.buttons["Unmute microphone"].tap()
        try control(["offline": true])
        XCTAssertTrue(app.buttons["Mute microphone"].isEnabled)
        XCTAssertTrue(app.buttons["endVoice"].isHittable)
        XCTAssertFalse(app.staticTexts["Reconnecting"].exists)
        shot("09-voice-offline")
        try control(["offline": false])
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "voiceTitle").matching(NSPredicate(format: "label == %@", "Listening")).firstMatch.waitForExistence(timeout: 15))
        shot("10-voice-recovered")
        try control(["localDown": false])
        app.buttons["Connection settings"].tap()
        XCTAssertTrue(app.staticTexts.matching(identifier: "connectionRoute").matching(NSPredicate(format: "label CONTAINS %@", "Wi-Fi")).firstMatch.waitForExistence(timeout: 10))
        shot("11-back-on-wifi"); app.buttons["Done"].tap()
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "voiceTitle").matching(NSPredicate(format: "label == %@", "Listening")).firstMatch.waitForExistence(timeout: 5))
        app.buttons["endVoice"].tap()
        XCTAssertTrue(app.buttons["startVoice"].waitForExistence(timeout: 10))
        try control(["offline": true])
        messageField.tap(); messageField.typeText("Keep this while offline.")
        app.buttons["Send message"].tap()
        XCTAssertTrue(app.staticTexts["Saved on iPhone"].waitForExistence(timeout: 10))
        shot("12-offline-outbox")
        app.terminate(); app.launch()
        XCTAssertTrue(app.staticTexts["Keep this while offline."].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["Help me plan the rest of today."].exists)
        XCTAssertFalse(app.staticTexts["notice"].exists)
        shot("13-offline-relaunch")
        try control(["offline": false, "lost": true])
        let pending = app.staticTexts["Saved on iPhone"]
        XCTAssertTrue(pending.waitForNonExistence(timeout: 20))
        XCTAssertEqual(app.staticTexts.matching(identifier: "Keep this while offline.").count, 1)
        XCTAssertTrue(app.staticTexts["notice"].waitForNonExistence(timeout: 5))
        shot("14-recovered-without-duplicates")
        shot("15-finished")
        app.terminate()
        app.launchArguments = ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        app.launch()
        XCTAssertTrue(app.buttons["startVoice"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["Connection settings"].isHittable)
        shot("16-large-text")
        XCUIDevice.shared.orientation = .landscapeLeft
        let rotated = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in self.app.frame.width > self.app.frame.height }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [rotated], timeout: 5), .completed)
        XCTAssertTrue(app.buttons["startVoice"].isHittable)
        XCTAssertTrue(app.buttons["Connection settings"].isHittable)
        shot("17-large-text-landscape")
        XCUIDevice.shared.orientation = .portrait
        app.terminate(); app.launchArguments = []; app.launch()
        XCTAssertTrue(app.buttons["startVoice"].waitForExistence(timeout: 10))
    }

    @MainActor func testTranscriptRotationFlow() throws {
        continueAfterFailure = false
        _ = try pairFixture()
        try control(["longHistory": true])
        XCTAssertTrue(app.textViews["History message 80."].firstMatch.waitForExistence(timeout: 10))
        app.terminate()
        app.launchArguments = ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        defer { XCUIDevice.shared.orientation = .portrait; app.terminate(); app.launchArguments = [] }
        app.launch()
        XCTAssertTrue(app.textViews["History message 80."].firstMatch.waitForExistence(timeout: 10))
        XCTAssertTrue(app.textViews["History message 80."].firstMatch.isHittable)
        shot("03-large-latest-portrait")
        for (orientation, name) in [(UIDeviceOrientation.landscapeLeft, "04-large-latest-landscape"), (.portrait, "05-large-latest-portrait-return")] {
            XCUIDevice.shared.orientation = orientation
            let settled = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                let landscape = self.app.frame.width > self.app.frame.height
                let last = self.app.textViews["History message 80."].firstMatch
                return landscape == (orientation == .landscapeLeft) && last.isHittable && last.frame.maxY <= self.messageField.frame.minY
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [settled], timeout: 5), .completed)
            shot(name)
        }
    }

    @MainActor func testTranscriptPagingFlow() throws {
        continueAfterFailure = false
        _ = try pairFixture()
        try control(["longHistory": true])
        XCTAssertTrue(app.textViews["History message 80."].firstMatch.waitForExistence(timeout: 10))
        XCTAssertTrue(app.textViews["History message 80."].firstMatch.isHittable)
        shot("03-latest-messages")
        // Scroll to the top of the current page to reveal its earlier-message control.
        app.scrollViews.firstMatch.swipeDown(velocity: .fast)
        app.scrollViews.firstMatch.swipeDown(velocity: .fast)
        XCTAssertTrue(app.buttons["Earlier messages"].waitForExistence(timeout: 5))
        app.buttons["Earlier messages"].tap()
        XCTAssertTrue(app.staticTexts["History message 21."].waitForExistence(timeout: 10))
        shot("04-earlier-messages")
        app.buttons["Earlier messages"].tap()
        XCTAssertTrue(app.staticTexts["History message 1."].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["Earlier messages"].exists)
        shot("05-oldest-messages")
        app.buttons["Latest messages"].tap()
        XCTAssertTrue(app.textViews["History message 80."].firstMatch.waitForExistence(timeout: 10))
        XCTAssertTrue(app.textViews["History message 80."].firstMatch.isHittable)
        shot("06-return-to-latest")
        app.scrollViews.firstMatch.swipeDown(velocity: .fast)
        app.scrollViews.firstMatch.swipeDown(velocity: .fast)
        app.buttons["Earlier messages"].tap()
        XCTAssertTrue(app.staticTexts["History message 21."].waitForExistence(timeout: 10))
        try control(["offline": true])
        app.terminate(); app.launch()
        XCTAssertTrue(app.textViews["History message 80."].firstMatch.waitForExistence(timeout: 10))
        XCTAssertTrue(app.textViews["History message 80."].firstMatch.isHittable)
        shot("07-offline-latest-cache")
        try control(["offline": false])
    }

    @MainActor func testQueueAndPairingRecoveryFlow() throws {
        continueAfterFailure = false
        let profile = try pairFixture()
        try control(["holdQueue": true, "queuePaused": true])
        messageField.tap(); messageField.typeText("Remove this queued message.")
        app.buttons["Send message"].tap()
        XCTAssertTrue(app.staticTexts["Queued · paused"].waitForExistence(timeout: 10))
        shot("03-queue-paused")
        app.staticTexts["Remove this queued message."].press(forDuration: 1)
        XCTAssertTrue(app.buttons["Remove queued message"].waitForExistence(timeout: 5))
        shot("04-remove-queue-menu")
        app.buttons["Remove queued message"].tap()
        XCTAssertTrue(app.staticTexts["Remove this queued message."].waitForNonExistence(timeout: 10))
        messageField.tap(); messageField.typeText("Keep this queued message.")
        app.buttons["Send message"].tap()
        XCTAssertTrue(app.buttons["Resume queued messages"].waitForExistence(timeout: 10))
        app.buttons["Resume queued messages"].tap()
        XCTAssertTrue(app.staticTexts["Queued · paused"].waitForNonExistence(timeout: 10))
        XCTAssertEqual(app.staticTexts.matching(identifier: "Keep this queued message.").count, 1)
        shot("05-queue-resumed")

        app.buttons["Connection settings"].tap(); app.buttons["Update connection"].tap()
        app.secureTextFields["connectionProfile"].tap(); app.secureTextFields["connectionProfile"].typeText(profile)
        try control(["deferIdleState": true])
        app.buttons["connect"].tap()
        let verifying = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == false AND label == %@", "Connect"), object: app.buttons["connect"])
        XCTAssertEqual(XCTWaiter.wait(for: [verifying], timeout: 5), .completed)
        shot("06-pairing-in-progress")
        app.buttons["Cancel"].tap()
        try control(["releaseIdleState": true])
        XCTAssertTrue(app.secureTextFields["connectionProfile"].waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Update connection"].waitForExistence(timeout: 5))
        shot("07-pairing-cancelled")

        app.buttons["Update connection"].tap()
        app.staticTexts["pairingTitle"].press(forDuration: 1)
        XCTAssertTrue(app.buttons["Create new pairing identity"].waitForExistence(timeout: 5))
        shot("08-new-identity-menu")
        app.buttons["Create new pairing identity"].tap()
        let replacement = try copiedCommandProfile()
        XCTAssertNotEqual(profile, replacement)
        app.secureTextFields["connectionProfile"].tap(); app.secureTextFields["connectionProfile"].typeText(replacement)
        app.buttons["connect"].tap()
        XCTAssertTrue(app.secureTextFields["connectionProfile"].waitForNonExistence(timeout: 15))
        app.buttons["Done"].tap()
        XCTAssertTrue(app.staticTexts["Keep this queued message."].waitForExistence(timeout: 10))
        XCTAssertFalse(app.staticTexts["notice"].exists)
        shot("09-repaired-with-conversation-retained")
    }

    @MainActor func testDenseVoiceControlsFlow() throws {
        try denseVoiceControls()
    }

    @MainActor func testVoicePresentationPreservesDraftFlow() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        _ = try pairFixture()
        defer { XCUIDevice.shared.orientation = .portrait; app.terminate() }
        let messageField = app.descendants(matching: .any).matching(identifier: "message").firstMatch
        let draft = "Save this thought until voice ends."
        messageField.tap(); messageField.typeText(draft)
        app.buttons["startVoice"].tap()
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "voiceTitle").matching(NSPredicate(format: "label == %@", "Listening")).firstMatch.waitForExistence(timeout: 15))
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5))
        XCTAssertFalse(messageField.exists)
        XCTAssertFalse(app.buttons["startVoice"].exists)
        XCTAssertFalse(app.buttons["Send message"].exists)
        let transcript = app.scrollViews["conversationTranscript"]
        XCTAssertGreaterThan(transcript.frame.height, app.frame.height * 0.6)
        XCTAssertFalse(app.descendants(matching: .any).matching(identifier: "mediaPresentation").firstMatch.exists)
        XCTAssertTrue(app.buttons["endVoice"].isHittable)
        shot("voice-transcript-portrait")
        try control(["longHistory": true])
        let latest = app.textViews["History message 80."].firstMatch
        let earlier = app.textViews["History message 78."].firstMatch
        XCTAssertTrue(latest.waitForExistence(timeout: 10))
        let readable = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            [earlier, latest].allSatisfy { row in
                row.exists && row.frame.width > 0 && row.frame.height > 0 &&
                    row.frame.minX >= transcript.frame.minX && row.frame.maxX <= transcript.frame.maxX &&
                    row.frame.minY >= transcript.frame.minY && row.frame.maxY <= transcript.frame.maxY
            }
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [readable], timeout: 5), .completed,
                       "Voice must leave the complete latest and earlier transcript rows readable.")
        shot("voice-transcript-rows-visible")
        transcript.swipeDown()
        XCTAssertTrue(app.buttons["Back to latest"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Back to latest"].isHittable, "Voice must preserve transcript scrolling.")
        shot("voice-transcript-current-reply")
        app.buttons["Mute microphone"].tap()
        XCTAssertTrue(app.buttons["Unmute microphone"].waitForExistence(timeout: 5))
        app.buttons["Unmute microphone"].tap()
        XCUIDevice.shared.orientation = .landscapeLeft
        let rotated = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in self.app.frame.width > self.app.frame.height }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [rotated], timeout: 5), .completed)
        XCTAssertTrue(app.buttons["endVoice"].isHittable)
        XCTAssertFalse(messageField.exists)
        shot("voice-transcript-landscape")
        app.buttons["endVoice"].tap()
        XCTAssertTrue(messageField.waitForExistence(timeout: 10))
        XCTAssertEqual(messageField.value as? String, draft)
        XCTAssertTrue(app.buttons["startVoice"].exists)
        XCTAssertTrue(transcript.exists)
    }

    @MainActor func testDenseVoiceControlsLargeTextFlow() throws {
        app.launchArguments = ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        defer { app.terminate(); app.launchArguments = [] }
        try denseVoiceControls()
    }

    @MainActor private func denseVoiceControls() throws {
        continueAfterFailure = false
        _ = try pairFixture()
        try control(["holdQueue": true, "queuePaused": true])
        messageField.tap()
        messageField.typeText("Keep this queued while speaking.")
        app.buttons["Send message"].tap()
        XCTAssertTrue(app.buttons["Resume queued messages"].waitForExistence(timeout: 10))
        app.buttons["startVoice"].tap()
        XCTAssertTrue(app.buttons["endVoice"].waitForExistence(timeout: 15))
        try control(["decoding": true])
        let indicator = app.descendants(matching: .any).matching(identifier: "voiceTitle")
        var processing = indicator.matching(NSPredicate(format: "label == %@", "Transcribing…")).firstMatch
        XCTAssertTrue(processing.waitForExistence(timeout: 10), "Speech decoding must not be reported as listening.")
        app.buttons["Mute microphone"].tap()
        XCTAssertTrue(app.buttons["Unmute microphone"].waitForExistence(timeout: 1))
        XCTAssertTrue(processing.exists, "Mute must retain useful processing feedback.")
        XCTAssertFalse(app.staticTexts["Muted"].exists)
        shot("03-processing-while-muted")
        app.buttons["Unmute microphone"].tap()
        try control(["decoding": "accepted"])
        XCTAssertTrue(indicator.matching(NSPredicate(format: "label == %@", "Sent · Waiting for reply")).firstMatch.waitForExistence(timeout: 10))
        shot("03-sent")
        processing = indicator.matching(NSPredicate(format: "label == %@", "Processing")).firstMatch
        try control(["decoding": false, "recordingWhileThinking": true])
        XCTAssertTrue(processing.waitForExistence(timeout: 10), "Recording an interruption must retain the thinking indicator.")
        XCTAssertEqual(processing.value as? String, "Microphone active", "Thinking must not hide active microphone capture.")
        shot("03-duet-recording-and-thinking")
        try control(["recordingWhileThinking": false])
        try control(["decoding": false, "replyControls": true])
        XCTAssertTrue(app.buttons["Stop reply"].waitForExistence(timeout: 10))
        shot("03-speaking-with-queue")
        for name in ["Pause reply", "Resume reply", "Speak now", "Reply controls"] {
            XCTAssertFalse(app.buttons[name].exists, name)
        }
        let controls = ["Mute microphone", "Stop reply", "End voice", "Resume queued messages"]
        for name in controls {
            let control = app.buttons[name]
            XCTAssertTrue(control.isHittable, name)
            XCTAssertGreaterThanOrEqual(control.frame.minX, app.frame.minX, name)
            XCTAssertLessThanOrEqual(control.frame.maxX, app.frame.maxX, name)
            XCTAssertGreaterThanOrEqual(control.frame.width, 44, name)
            XCTAssertGreaterThanOrEqual(control.frame.height, 44, name)
        }
        let voiceTitle = app.descendants(matching: .any).matching(identifier: "voiceTitle").firstMatch
        XCTAssertTrue(voiceTitle.isHittable)
        XCTAssertEqual(voiceTitle.label, "Preparing reply", "Server speaking alone must not claim that audio is playing.")
        let muteFrame = app.buttons["muteVoice"].frame
        let endFrame = app.buttons["endVoice"].frame
        try control(["silentPlayback": false])
        let speaking = app.descendants(matching: .any).matching(identifier: "voiceTitle").matching(NSPredicate(format: "label == %@", "Speaking")).firstMatch
        XCTAssertTrue(speaking.waitForExistence(timeout: 10), "Speaking must reflect local audio playback.")
        XCTAssertEqual(app.buttons["muteVoice"].frame.minX, muteFrame.minX, accuracy: 1)
        XCTAssertEqual(app.buttons["muteVoice"].frame.minY, muteFrame.minY, accuracy: 1)
        XCTAssertEqual(app.buttons["muteVoice"].frame.height, muteFrame.height, accuracy: 1)
        XCTAssertEqual(app.buttons["endVoice"].frame.minX, endFrame.minX, accuracy: 1)
        XCTAssertEqual(app.buttons["endVoice"].frame.minY, endFrame.minY, accuracy: 1,
                       "Reply status changes must not move the primary voice controls.")
        XCTAssertEqual(app.buttons["endVoice"].frame.height, endFrame.height, accuracy: 1,
                       "A wrapped activity label must not compress the primary touch targets.")
        shot("03-local-reply-playback")
        XCTAssertGreaterThanOrEqual(voiceTitle.frame.minX, app.frame.minX)
        XCTAssertLessThanOrEqual(voiceTitle.frame.maxX, app.frame.maxX, "The voice activity symbol must remain fully visible.")
        XCTAssertFalse(app.buttons["Send message"].exists)
        app.buttons["Mute microphone"].tap()
        XCTAssertTrue(app.buttons["Unmute microphone"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Stop reply"].isHittable)
        app.buttons["Unmute microphone"].tap()
        XCTAssertTrue(app.buttons["Mute microphone"].waitForExistence(timeout: 5))
        try control(["silentPlayback": true])
        let prepared = app.descendants(matching: .any).matching(identifier: "voiceTitle").matching(NSPredicate(format: "label == %@", "Preparing reply")).firstMatch
        XCTAssertTrue(prepared.waitForExistence(timeout: 5), "Stopping local playback must clear Speaking even while the server still says speaking.")
        app.buttons["Stop reply"].tap()
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "voiceTitle").matching(NSPredicate(format: "label == %@", "Listening")).firstMatch.waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["Stop reply"].exists)
        XCTAssertFalse(app.buttons["Pause reply"].exists)
        XCTAssertFalse(app.buttons["Resume reply"].exists)
        XCTAssertTrue(app.buttons["End voice"].isHittable)
        XCTAssertFalse(app.buttons["startVoice"].exists)
        XCTAssertFalse(app.staticTexts["notice"].exists)
        shot("04-listening-after-stop")
        app.buttons["endVoice"].tap()
        XCTAssertTrue(app.buttons["startVoice"].waitForExistence(timeout: 10))
    }

    @MainActor func testLongDraftKeyboardRotationFlow() throws {
        continueAfterFailure = false
        app.launchArguments = ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        defer { XCUIDevice.shared.orientation = .portrait; app.terminate(); app.launchArguments = [] }
        _ = try pairFixture()
        let draft = (1...8).map { "Draft line \($0)." }.joined(separator: "\n")
        messageField.tap()
        let keyboardVisible = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            let keyboard = self.app.keyboards.firstMatch
            return keyboard.exists && keyboard.frame.height > 0 && keyboard.frame.minY > 0
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [keyboardVisible], timeout: 5), .completed,
                       "Enable the Simulator software keyboard before checking draft rotation.")
        messageField.typeText(draft)
        XCTAssertGreaterThan(app.keyboards.firstMatch.frame.height, 0, "Typing must retain the visible software keyboard.")
        shot("03-long-draft-keyboard")
        for (orientation, name) in [(UIDeviceOrientation.landscapeLeft, "04-draft-landscape"), (.portrait, "05-draft-portrait-return")] {
            XCUIDevice.shared.orientation = orientation
            let settled = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                let keyboard = self.app.keyboards.firstMatch
                return (self.app.frame.width > self.app.frame.height) == (orientation == .landscapeLeft) &&
                    keyboard.exists && keyboard.frame.height > 0 && keyboard.frame.minY > 0
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [settled], timeout: 5), .completed)
            shot(name)
            let send = app.buttons["Send message"]
            XCTAssertTrue(send.isHittable)
            XCTAssertGreaterThanOrEqual(send.frame.minY, app.frame.minY)
            XCTAssertLessThanOrEqual(send.frame.maxY, app.keyboards.firstMatch.frame.minY)
            XCTAssertTrue(app.buttons["Connection settings"].isHittable)
        }
        XCUIDevice.shared.press(.home)
        app.launch()
        XCTAssertEqual(messageField.value as? String, draft)
        shot("06-draft-after-background")
    }

    @MainActor func testTableReadingFlow() throws {
        continueAfterFailure = false
        _ = try pairFixture()
        try control(["tableContent": true])
        let table = app.scrollViews["messageTable"]
        func cell(_ value: String) -> XCUIElement {
            table.textViews.matching(NSPredicate(format: "value == %@", value)).firstMatch
        }
        XCTAssertTrue(table.waitForExistence(timeout: 10))
        shot("03-table-leading-columns")
        if !cell("Project").isHittable { print(app.debugDescription) }
        XCTAssertTrue(cell("Project").isHittable)
        XCTAssertTrue(cell("Ready").isHittable)
        XCTAssertTrue(cell("Voice").isHittable)
        for value in ["Project", "Status", "Ready", "Native conversation with a longer name that wraps on a phone", "Voice", "Testing"] {
            XCTAssertGreaterThanOrEqual(cell(value).frame.minY, table.frame.minY)
            XCTAssertLessThanOrEqual(cell(value).frame.maxY, table.frame.maxY)
        }
        table.swipeLeft()
        XCTAssertTrue(cell("Owner").isHittable)
        XCTAssertTrue(cell("Kamil").isHittable)
        for value in ["Owner", "Kamil", "Sam", "Testing"] {
            XCTAssertGreaterThanOrEqual(cell(value).frame.minY, table.frame.minY)
            XCTAssertLessThanOrEqual(cell(value).frame.maxY, table.frame.maxY)
        }
        shot("04-table-trailing-columns")
        table.swipeRight()
        cell("Ready").press(forDuration: 1)
        let copy = app.descendants(matching: .any).matching(identifier: "Copy").firstMatch
        XCTAssertTrue(copy.waitForExistence(timeout: 5))
        shot("05-table-selection-menu")
        copy.tap()
        let composer = messageField
        composer.tap(); composer.press(forDuration: 1)
        let paste = app.descendants(matching: .any).matching(identifier: "Paste").firstMatch
        XCTAssertTrue(paste.waitForExistence(timeout: 5))
        paste.tap()
        let pasted = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "Ready"), object: composer)
        XCTAssertEqual(XCTWaiter.wait(for: [pasted], timeout: 5), .completed)
        shot("06-table-text-pasted")
        composer.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 5))
        XCTAssertFalse(app.buttons["Send message"].isEnabled)
        app.terminate()
        app.launchArguments = ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        defer { app.terminate(); app.launchArguments = [] }
        app.launch()
        XCTAssertTrue(table.waitForExistence(timeout: 10))
        app.scrollViews.firstMatch.swipeDown(velocity: .fast)
        app.scrollViews.firstMatch.swipeDown(velocity: .fast)
        shot("07-large-table-leading-column")
        XCTAssertTrue(cell("Project").isHittable)
        table.swipeLeft()
        table.swipeLeft()
        shot("08-large-table-trailing-column")
        XCTAssertTrue(cell("Owner").isHittable)
    }

    @MainActor func testCachedLaunchPerformance() throws {
        continueAfterFailure = false
        _ = try pairFixture()
        try control(["longHistory": true])
        XCTAssertTrue(app.textViews["History message 80."].firstMatch.waitForExistence(timeout: 10))
        shot("03-cached-transcript-ready")
        try control(["offline": true])
        defer { try? control(["offline": false]) }
        app.terminate()
        let options = XCTMeasureOptions(); options.iterationCount = 5
        measure(metrics: [XCTApplicationLaunchMetric(waitUntilResponsive: true)], options: options) {
            app.launch()
            XCTAssertTrue(app.textViews["History message 80."].firstMatch.waitForExistence(timeout: 5))
            app.terminate()
        }
    }

    @MainActor func testTranscriptScrollPerformance() throws {
        continueAfterFailure = false
        _ = try pairFixture()
        try control(["longHistory": true])
        XCTAssertTrue(app.textViews["History message 80."].firstMatch.waitForExistence(timeout: 10))
        shot("03-scroll-baseline")
        var metrics: [XCTMetric] = [XCTOSSignpostMetric.scrollingAndDecelerationMetric,
            XCTCPUMetric(application: app), XCTMemoryMetric(application: app)]
        if #available(iOS 26.0, *) { metrics.append(XCTHitchMetric(application: app)) }
        let options = XCTMeasureOptions(); options.iterationCount = 5
        measure(metrics: metrics, options: options) {
            app.scrollViews.firstMatch.swipeDown(velocity: .fast)
            app.scrollViews.firstMatch.swipeUp(velocity: .fast)
        }
        shot("04-scroll-finished")
    }

    @MainActor func testRichPageScrollPerformance() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        app.launchArguments = []
        _ = try pairFixture()
        try control(["richHistory": true])
        let last = app.textViews.matching(NSPredicate(format: "value CONTAINS %@", "Rich history message 80 complete.")).firstMatch
        XCTAssertTrue(last.waitForExistence(timeout: 15))
        let scroll = app.scrollViews.firstMatch
        let latest = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            let frame = last.frame
            return frame.height > 0 && frame.maxY >= scroll.frame.minY && frame.maxY <= self.messageField.frame.minY + 1
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [latest], timeout: 5), .completed)
        shot("03-rich-page-scroll-baseline")
        var metrics: [XCTMetric] = [XCTOSSignpostMetric.scrollingAndDecelerationMetric,
            XCTCPUMetric(application: app), XCTMemoryMetric(application: app)]
        if #available(iOS 26.0, *) { metrics.append(XCTHitchMetric(application: app)) }
        let options = XCTMeasureOptions(); options.iterationCount = 5
        measure(metrics: metrics, options: options) {
            scroll.swipeDown(velocity: .fast)
            scroll.swipeUp(velocity: .fast)
        }
        shot("04-rich-page-scroll-finished")
    }

    @MainActor func testRichPageCachedLaunchPerformance() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        app.launchArguments = []
        _ = try pairFixture()
        try control(["richHistory": true])
        let last = app.textViews.matching(NSPredicate(format: "value CONTAINS %@", "Rich history message 80 complete.")).firstMatch
        XCTAssertTrue(last.waitForExistence(timeout: 15))
        shot("03-rich-page-cached-transcript-ready")
        try control(["offline": true])
        defer { try? control(["offline": false]) }
        app.terminate()
        let options = XCTMeasureOptions(); options.iterationCount = 5
        measure(metrics: [XCTApplicationLaunchMetric(waitUntilResponsive: true)], options: options) {
            app.launch()
            XCTAssertTrue(last.waitForExistence(timeout: 5))
            app.terminate()
        }
    }

    @MainActor func testPastePairingProfileFlow() throws {
        continueAfterFailure = false
        _ = try pairFixture()
        app.buttons["Connection settings"].tap()
        app.buttons["Update connection"].tap()
        XCTAssertTrue(app.secureTextFields["connectionProfile"].waitForExistence(timeout: 5))
        app.staticTexts["pairingTitle"].press(forDuration: 1)
        app.buttons["copyPairingCommand"].tap()
        _ = try copiedCommandProfile(copyToSimulator: true)
        let field = app.secureTextFields["connectionProfile"]
        field.tap(); field.press(forDuration: 1)
        shot("03-paste-menu")
        let paste = app.descendants(matching: .any).matching(identifier: "Paste").firstMatch
        XCTAssertTrue(paste.waitForExistence(timeout: 5))
        paste.tap()
        let allowPaste = app.buttons["Allow Paste"]
        if allowPaste.waitForExistence(timeout: 2) { allowPaste.tap() }
        XCTAssertTrue(app.buttons["connect"].isEnabled)
        shot("04-profile-pasted")
        if app.keyboards.firstMatch.exists {
            XCTAssertLessThanOrEqual(app.buttons["connect"].frame.maxY, app.keyboards.firstMatch.frame.minY,
                                     "The connection action must stay above the keyboard after pasting.")
        }
        app.buttons["connect"].tap()
        XCTAssertTrue(field.waitForNonExistence(timeout: 15))
        app.buttons["Done"].tap()
        XCTAssertTrue(app.buttons["startVoice"].waitForExistence(timeout: 5))
        shot("05-paired-after-paste")
    }

    @MainActor func testMicrophonePermissionDeniedFlow() throws {
        continueAfterFailure = false
        _ = try pairFixture()
        app.buttons["startVoice"].tap()
        XCTAssertTrue(app.staticTexts["Allow microphone access in Settings to start voice."].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["startVoice"].isEnabled)
        XCTAssertFalse(app.buttons["endVoice"].exists)
        shot("03-microphone-denied")
        messageField.tap()
        messageField.typeText("Text still works when microphone permission is denied.")
        app.buttons["Send message"].tap()
        XCTAssertTrue(app.staticTexts["Text still works when microphone permission is denied."].waitForExistence(timeout: 5))
        shot("04-text-without-microphone")
    }
}

extension ConversationUITests {
    @MainActor func testCalmLoadingAndVoiceReturn() throws {
        let messageField = app.descendants(matching: .any).matching(identifier: "message").firstMatch
        continueAfterFailure = false
        _ = try pairFixture()
        defer { app.terminate() }
        XCTAssertFalse(app.activityIndicators.firstMatch.exists)
        try control(["holdSend": true])
        messageField.tap(); messageField.typeText("Keep this message visible.")
        app.buttons["Send message"].tap()
        XCTAssertTrue(app.staticTexts["Keep this message visible."].waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["Waiting to send"].exists)
        try control(["deferIdleState": true, "releaseActions": true])
        shot("loading-03-optimistic-message-awaiting-transcript")
        XCTAssertEqual(app.staticTexts.matching(NSPredicate(format: "label == %@", "Keep this message visible.")).count, 1, "Polling before the send receipt must not duplicate the optimistic bubble.")
        XCTAssertFalse(app.activityIndicators.firstMatch.exists)
        try control(["releaseIdleState": true, "longHistory": true])
        XCTAssertTrue(app.textViews["History message 80."].firstMatch.waitForExistence(timeout: 10))
        app.scrollViews.firstMatch.swipeDown()
        app.scrollViews.firstMatch.swipeDown()
        let visible = app.textViews.matching(NSPredicate(format: "label BEGINSWITH %@", "History message")).allElementsBoundByIndex.first { $0.isHittable }
        let reading = try XCTUnwrap(visible)
        let label = reading.label
        let offset = reading.frame.minY
        app.buttons["startVoice"].tap()
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "voiceTitle").matching(NSPredicate(format: "label == %@", "Listening")).firstMatch.waitForExistence(timeout: 15))
        XCTAssertFalse(app.activityIndicators.firstMatch.exists)
        shot("loading-04-voice-with-stable-indicator")
        app.buttons["endVoice"].tap()
        XCTAssertTrue(app.buttons["startVoice"].waitForExistence(timeout: 10))
        let returned = app.textViews[label].firstMatch
        XCTAssertTrue(returned.isHittable)
        XCTAssertEqual(returned.frame.minY, offset, accuracy: 3, "Voice must preserve the transcript's reading position.")
        shot("loading-05-return-to-reading-position")
        app.buttons["Chats"].tap()
        XCTAssertTrue(app.buttons["Plan for today"].waitForExistence(timeout: 5))
        try control(["deferIdleState": true])
        app.buttons["New chat"].tap()
        XCTAssertTrue(app.buttons["Done"].waitForNonExistence(timeout: 2), "New chat must close the drawer before the held server state returns.")
        XCTAssertTrue(app.buttons["startVoice"].isHittable)
        XCTAssertEqual(messageField.value as? String, "")
        shot("loading-06-local-new-chat-awaiting-server")
        try control(["releaseIdleState": true])
        XCTAssertTrue(app.buttons["Done"].waitForNonExistence(timeout: 10))
        XCTAssertFalse(app.activityIndicators.firstMatch.exists)
        shot("loading-07-new-chat-ready")
    }
}
