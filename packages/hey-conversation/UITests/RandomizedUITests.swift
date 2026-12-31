import XCTest
import UIKit

extension ConversationUITests {
    private struct FlowRandom: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state ^= state << 13; state ^= state >> 7; state ^= state << 17
            return state
        }
    }

    private func randomFixtureState(chat: String) async throws -> [String: Any] {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:4787/api")!)
        request.httpMethod = "POST"
        request.setValue("https://127.0.0.1:4788", forHTTPHeaderField: "Origin")
        request.setValue("Bearer fixture-token", forHTTPHeaderField: "Authorization")
        var body: [String: Any] = ["action": "state"]
        body["chat"] = chat
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        request.timeoutInterval = 5
        let (data, response) = try await URLSession.shared.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        let value = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(value["status"] as? String, "ok")
        return value
    }

    @MainActor private func randomSelectedChat() throws -> String {
        let drawer = app.buttons["Chats"].exists
        if drawer { app.buttons["Chats"].tap() }
        let rows = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "chat-"))
        let selected = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            rows.allElementsBoundByIndex.filter { $0.isSelected }.count == 1
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [selected], timeout: 5), .completed)
        let row = try XCTUnwrap(rows.allElementsBoundByIndex.first(where: { $0.isSelected }))
        let chat = String(row.identifier.dropFirst("chat-".count))
        if drawer {
            app.buttons["Done"].tap()
            XCTAssertTrue(messageField.waitForExistence(timeout: 5))
        }
        return chat
    }

    @MainActor private func randomSelectChat(_ chat: String, context: String) {
        let drawer = app.buttons["Chats"].exists
        if drawer { app.buttons["Chats"].tap() }
        let row = app.buttons["chat-\(chat)"]
        XCTAssertTrue(row.waitForExistence(timeout: 5), context)
        row.tap()
        if drawer {
            XCTAssertTrue(app.buttons["Chats"].waitForExistence(timeout: 5), context)
            app.buttons["Chats"].tap()
        }
        let selected = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            row.exists && row.isSelected
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [selected], timeout: 5), .completed, context)
        let rows = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "chat-"))
        XCTAssertEqual(rows.allElementsBoundByIndex.filter { $0.isSelected }.count, 1, context)
        if drawer {
            app.buttons["Done"].tap()
            XCTAssertTrue(messageField.waitForExistence(timeout: 5), context)
        }
    }

    private func randomDelivered(_ text: String, chat: String, context: String) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while true {
            let state = try await randomFixtureState(chat: chat)
            let messages = state["messages"] as? [[String: Any]] ?? []
            let count = messages.filter { $0["speaker"] as? String == "You" && $0["text"] as? String == text }.count
            if count != 0 || ContinuousClock.now >= deadline {
                XCTAssertEqual(count, 1, context)
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    @MainActor private func randomDraft(_ expected: String, context: String) throws {
        let field = messageField
        let matches = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            let actual = field.value as? String ?? ""
            return actual == expected
        }, object: nil)
        let result = XCTWaiter.wait(for: [matches], timeout: 5)
        XCTAssertEqual(result, .completed, "\(context): expected \(expected.debugDescription), actual \(String(describing: field.value)), frame \(field.frame)")
        guard result == .completed else {
            throw NSError(domain: "RandomizedUITests", code: 5)
        }
    }

    @MainActor private func replaceRandomDraft(_ text: String) throws {
        let field = messageField
        field.tap()
        guard app.keyboards.firstMatch.waitForExistence(timeout: 5) else {
            XCTFail("The composer did not obtain keyboard focus before replacement.")
            throw NSError(domain: "RandomizedUITests", code: 1)
        }
        let existing = field.value as? String ?? ""
        if !existing.isEmpty {
            field.tap()
            shot("replacement-edit-menu")
            if !app.menuItems["Select All"].exists && !app.buttons["Select All"].exists && !app.buttons["Forward"].exists {
                field.press(forDuration: 1)
                shot("replacement-edit-menu-reopened")
            }
            if !app.menuItems["Select All"].exists && !app.buttons["Select All"].exists && app.buttons["Forward"].exists {
                app.buttons["Forward"].tap()
                shot("replacement-edit-menu-next-page")
            }
            let selectAll = app.menuItems["Select All"].exists ? app.menuItems["Select All"] : app.buttons["Select All"]
            guard selectAll.waitForExistence(timeout: 3) else {
                XCTFail("The native edit menu did not offer Select All: \(app.debugDescription)")
                throw NSError(domain: "RandomizedUITests", code: 4)
            }
            selectAll.tap()
            field.typeText(XCUIKeyboardKey.delete.rawValue)
            let cleared = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                let actual = field.value as? String ?? ""
                return actual.isEmpty
            }, object: nil)
            guard XCTWaiter.wait(for: [cleared], timeout: 5) == .completed else {
                shot("replacement-failed")
                XCTFail("Deleting existing draft \(existing.debugDescription) left \((field.value as? String ?? "").debugDescription); refusing to append replacement text.")
                throw NSError(domain: "RandomizedUITests", code: 2)
            }
        }
        field.typeText(text.isEmpty ? XCUIKeyboardKey.delete.rawValue : text)
        let replaced = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            let actual = field.value as? String ?? ""
            return actual == text
        }, object: nil)
        guard XCTWaiter.wait(for: [replaced], timeout: 5) == .completed else {
            XCTFail("Draft replacement did not match the requested text; refusing to send or continue.")
            throw NSError(domain: "RandomizedUITests", code: 3)
        }
    }

    @MainActor private func randomOnline() {
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            self.app.buttons["startVoice"].exists && self.app.buttons["startVoice"].isEnabled
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 15), .completed)
    }

    @MainActor func testRandomizedFlowSeed73() async throws { try await randomizedFlow(seed: 73) }
    @MainActor func testRandomizedFlowSeed829() async throws { try await randomizedFlow(seed: 829) }
    @MainActor func testRandomizedFlowSeed912() async throws { try await randomizedFlow(seed: 912) }
    @MainActor func testRandomizedMaximumTextFlowSeed48271() async throws {
        try await randomizedFlow(seed: 48271, largeText: true)
    }
    @MainActor func testRandomizedHundredActionFlowSeed104729() async throws {
        try await randomizedFlow(seed: 104729, rounds: 10)
    }

    @MainActor func testMaximumTextTranscriptRotationAfterRelaunch() async throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        app.launchArguments = ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        defer {
            app.terminate()
            XCUIDevice.shared.orientation = .portrait
            app.launchArguments = []
        }
        _ = try pairFixture()
        let chat = try randomSelectedChat()
        let text = "Seed 48271, step 5, message for chat 0."
        try replaceRandomDraft(text)
        app.buttons["Send message"].tap()
        try await randomDelivered(text, chat: chat, context: "The rotation fixture must contain exactly one sent message.")
        app.buttons["Connection settings"].tap()
        app.buttons["Done"].tap()
        let keyboardHidden = app.keyboards.firstMatch.waitForNonExistence(timeout: 5)
        XCTAssertTrue(keyboardHidden)
        guard keyboardHidden else { return }
        let reply = app.textViews.matching(NSPredicate(format: "identifier != %@", "message")).firstMatch
        let replyExists = reply.waitForExistence(timeout: 10)
        XCTAssertTrue(replyExists)
        guard replyExists else { return }
        let replyText = try XCTUnwrap(reply.value as? String)
        XCTAssertFalse(replyText.isEmpty)
        try randomDraft("", context: "Sending must leave an empty draft before rotation.")
        shot("max-text-rotation-01-populated-portrait")

        XCUIDevice.shared.press(.home)
        app.terminate()
        app.launch()
        let composerExists = messageField.waitForExistence(timeout: 10)
        XCTAssertTrue(composerExists)
        guard composerExists else { return }
        randomOnline()
        try randomDraft("", context: "Relaunch must preserve the empty draft.")
        let restoredReplyExists = reply.waitForExistence(timeout: 10)
        XCTAssertTrue(restoredReplyExists)
        guard restoredReplyExists else { return }
        XCTAssertEqual(reply.value as? String, replyText)
        func latestEndVisible(_ landscape: Bool, _ stage: String) -> Bool {
            let settled = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                let screen = self.app.frame
                guard (screen.width > screen.height) == landscape, reply.exists else { return false }
                let frame = reply.frame
                let viewport = self.app.scrollViews.firstMatch.frame
                let composer = self.messageField.frame
                return frame.height > 0 && viewport.height > 0 && composer.height > 0 &&
                    frame.maxY >= viewport.minY - 1 && frame.maxY <= composer.minY + 1
            }, object: nil)
            let result = XCTWaiter.wait(for: [settled], timeout: 5)
            XCTAssertEqual(result, .completed, "\(stage): the actual end of the reply must remain visible above the composer.")
            return result == .completed
        }
        guard latestEndVisible(false, "Restored portrait") else { return }
        shot("max-text-rotation-02-restored-portrait")

        XCUIDevice.shared.orientation = .landscapeLeft
        guard latestEndVisible(true, "Landscape") else { return }
        XCTAssertTrue(app.buttons["Connection settings"].isHittable)
        XCTAssertTrue(app.buttons["startVoice"].isHittable)
        try randomDraft("", context: "Rotation must not alter the draft.")
        XCTAssertEqual(reply.value as? String, replyText)
        shot("max-text-rotation-03-landscape")
        app.buttons["Connection settings"].tap()
        let settingsOpened = app.staticTexts["connectionRoute"].waitForExistence(timeout: 5)
        XCTAssertTrue(settingsOpened)
        guard settingsOpened else { return }
        app.buttons["Done"].tap()
        let settingsClosed = app.buttons["startVoice"].waitForExistence(timeout: 5)
        XCTAssertTrue(settingsClosed)
        guard settingsClosed else { return }
        try await randomDelivered(text, chat: chat, context: "Rotation and relaunch must preserve the transcript without redelivery.")
        shot("max-text-rotation-04-responsive-after-settings")

        XCUIDevice.shared.orientation = .portrait
        guard latestEndVisible(false, "Portrait return") else { return }
        XCTAssertTrue(app.buttons["Connection settings"].isHittable)
        XCTAssertTrue(app.buttons["startVoice"].isHittable)
        try randomDraft("", context: "Returning to portrait must preserve the empty draft.")
        XCTAssertEqual(reply.value as? String, replyText)
        app.buttons["Connection settings"].tap()
        let portraitSettingsOpened = app.staticTexts["connectionRoute"].waitForExistence(timeout: 5)
        XCTAssertTrue(portraitSettingsOpened)
        guard portraitSettingsOpened else { return }
        app.buttons["Done"].tap()
        let portraitSettingsClosed = app.buttons["startVoice"].waitForExistence(timeout: 5)
        XCTAssertTrue(portraitSettingsClosed)
        guard portraitSettingsClosed else { return }
        guard latestEndVisible(false, "Portrait after settings") else { return }
        XCTAssertEqual(reply.value as? String, replyText)
        try randomDraft("", context: "Portrait settings interaction must not change the draft.")
        shot("max-text-rotation-05-responsive-portrait-return")
    }

    @MainActor func testOfflineChatDrawerKeepsDraftAndQueueOwnership() async throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        app.launchArguments = []
        defer {
            try? control(["offline": false, "localDown": false, "lost": false])
            XCUIDevice.shared.orientation = .portrait
            app.terminate()
        }
        _ = try pairFixture()
        let first = try randomSelectedChat()
        let firstDraft = "First chat draft.\nKeep it here while opening another chat offline."
        let secondDraft = "Second chat draft.\nKeep this separate from the offline message."
        let editedDraft = "Edited in the first chat after switching offline.\nStill unsent."
        let queued = "This offline message belongs only to the first chat."
        try replaceRandomDraft(firstDraft)
        app.buttons["newConversation"].tap()
        try randomDraft("", context: "Create the second chat without moving the first chat's draft.")
        let second = try randomSelectedChat()
        XCTAssertNotEqual(first, second)
        try replaceRandomDraft(secondDraft)
        randomSelectChat(first, context: "Prime both history rows before the network fails.")
        try randomDraft(firstDraft, context: "The first chat must own the draft before going offline.")

        try control(["offline": true])
        XCTAssertTrue(app.buttons["startVoice"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["startVoice"].isEnabled, "Paired voice capture must not wait for a connection poll.")
        try replaceRandomDraft(queued)
        app.buttons["Send message"].tap()
        XCTAssertTrue(app.staticTexts["Saved on iPhone"].waitForExistence(timeout: 10))
        try replaceRandomDraft(firstDraft)
        app.buttons["Connection settings"].tap(); app.buttons["Done"].tap()
        shot("offline-open-03-before-switch")
        app.buttons["Chats"].tap()
        let target = app.buttons["chat-\(second)"]
        XCTAssertTrue(target.waitForExistence(timeout: 5), "Use the history already loaded before going offline.")
        shot("offline-open-04-cached-drawer")
        XCTAssertTrue(target.isEnabled, "Paired chat navigation remains available offline.")
        target.tap()
        try randomDraft(secondDraft, context: "Offline navigation must restore the second chat's exact draft.")
        XCTAssertEqual(try randomSelectedChat(), second)
        XCTAssertFalse(app.staticTexts[queued].exists, "The first chat's saved message must not appear in the second chat.")
        XCTAssertFalse(app.staticTexts["Saved on iPhone"].exists)
        shot("offline-open-05-second-chat")

        randomSelectChat(first, context: "Return to the first chat while still offline.")
        try randomDraft(firstDraft, context: "Offline navigation must preserve the first chat's exact draft.")
        XCTAssertTrue(app.staticTexts[queued].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Saved on iPhone"].exists)
        XCTAssertFalse(app.staticTexts["notice"].exists)
        shot("offline-open-05a-returned-first-chat")

        try replaceRandomDraft(editedDraft)
        app.buttons["Connection settings"].tap(); app.buttons["Done"].tap()
        XCUIDevice.shared.press(.home); app.terminate(); app.launch()
        try randomDraft(editedDraft, context: "Offline relaunch must keep edits in the selected first chat after switching away and back.")
        XCTAssertTrue(app.staticTexts[queued].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["Saved on iPhone"].exists)
        shot("offline-open-06-offline-relaunch")
        try control(["offline": false, "lost": true])
        XCTAssertTrue(app.staticTexts["Saved on iPhone"].waitForNonExistence(timeout: 20))
        randomOnline()
        try await randomDelivered(queued, chat: first, context: "Recovery must deliver the original queued text exactly once in its original chat.")
        XCTAssertEqual(try randomSelectedChat(), first, "Reconnecting must preserve the locally selected first chat.")

        for (chat, draft, expected) in [(first, editedDraft, [queued]), (second, secondDraft, [String]())] {
            randomSelectChat(chat, context: "Verify each chat after offline navigation and recovery.")
            try randomDraft(draft, context: "Offline navigation and retry must preserve exact per-chat draft contents.")
            let state = try await randomFixtureState(chat: chat)
            let messages = try XCTUnwrap(state["messages"] as? [[String: Any]])
                .filter { $0["speaker"] as? String == "You" }.compactMap { $0["text"] as? String }
            XCTAssertEqual(messages, expected, "The queued message and unsent drafts must never move to the other chat.")
            XCTAssertTrue(try XCTUnwrap(state["queue"] as? [[String: Any]]).isEmpty)
            shot("offline-open-07-final-\(chat == first ? "first" : "second")")
        }
        var request = URLRequest(url: URL(string: "http://127.0.0.1:4787/control")!)
        request.httpMethod = "POST"; request.httpBody = Data("{}".utf8)
        let (data, response) = try await URLSession.shared.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        let status = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let receipts = try XCTUnwrap(status["receiptChats"] as? [String: String])
        XCTAssertEqual(receipts.count, 1, "The lost reply retry must reuse the one accepted message ID.")
        let receipt = try XCTUnwrap(receipts.first)
        XCTAssertNotNil(UUID(uuidString: receipt.key))
        XCTAssertEqual(receipt.value, first)
        XCTAssertGreaterThanOrEqual(status["sendAttempts"] as? Int ?? 0, 2, "The test must exercise an accepted send followed by retry.")
        XCTAssertEqual(status["delivered"] as? Int, 1)
    }

    @MainActor func testTwoChatDraftAndQueueRecoveryFlow() async throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        app.launchArguments = []
        defer {
            try? control(["offline": false, "localDown": false, "holdQueue": false, "queuePaused": false, "lost": false])
            XCUIDevice.shared.orientation = .portrait
            app.terminate()
        }
        _ = try pairFixture()
        let first = try randomSelectedChat()
        let firstDraft = "First chat draft.\nKeep this separate from its queued message."
        let secondDraft = "Second chat draft.\nDo not send this when resuming the queue."
        let cancelled = "Cancel only the first chat's queued message."
        let delivered = "Deliver only the second chat's queued message."
        try replaceRandomDraft(firstDraft)
        app.buttons["newConversation"].tap()
        try randomDraft("", context: "Creating the second chat must leave the first draft in its chat.")
        let second = try randomSelectedChat()
        XCTAssertNotEqual(first, second)
        try replaceRandomDraft(secondDraft)
        randomSelectChat(first, context: "Return to the first chat before going offline.")
        try randomDraft(firstDraft, context: "The first chat's draft must survive navigation.")

        try control(["offline": true])
        XCTAssertTrue(app.buttons["startVoice"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["startVoice"].isEnabled, "Paired voice capture must not wait for a connection poll.")
        try replaceRandomDraft(cancelled)
        app.buttons["Send message"].tap()
        XCTAssertTrue(app.staticTexts["Saved on iPhone"].waitForExistence(timeout: 10))
        try replaceRandomDraft(firstDraft)
        app.buttons["Connection settings"].tap(); app.buttons["Done"].tap()
        shot("two-chat-03-offline-queue-and-draft")
        XCUIDevice.shared.press(.home); app.terminate(); app.launch()
        try randomDraft(firstDraft, context: "Offline relaunch must retain a draft alongside its pending message.")
        XCTAssertTrue(app.staticTexts[cancelled].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["Saved on iPhone"].exists)
        shot("two-chat-04-offline-restored")

        // Lose the first acceptance reply while both chats' server queues stay paused.
        try control(["offline": false, "holdQueue": true, "queuePaused": true, "lost": true])
        XCTAssertTrue(app.staticTexts["Queued · paused"].waitForExistence(timeout: 20))
        randomOnline()
        randomSelectChat(second, context: "The first chat's pending queue must not take over the second chat.")
        try randomDraft(secondDraft, context: "The second draft must survive the first chat's offline recovery.")
        XCTAssertFalse(app.staticTexts[cancelled].exists)
        try replaceRandomDraft(delivered)
        app.buttons["Send message"].tap()
        XCTAssertTrue(app.staticTexts["Queued · paused"].waitForExistence(timeout: 10))
        try replaceRandomDraft(secondDraft)
        app.buttons["Connection settings"].tap(); app.buttons["Done"].tap()
        shot("two-chat-05-second-queue-and-draft")
        XCUIDevice.shared.press(.home); app.terminate(); app.launch()
        try randomDraft(secondDraft, context: "Relaunch must restore the selected second chat's draft.")
        randomOnline()
        XCTAssertTrue(app.staticTexts[delivered].waitForExistence(timeout: 10))
        XCTAssertFalse(app.staticTexts[cancelled].exists)

        randomSelectChat(first, context: "Remove only the first chat's queued message after relaunch.")
        try randomDraft(firstDraft, context: "Cancellation must leave the first draft intact.")
        XCTAssertTrue(app.staticTexts[cancelled].waitForExistence(timeout: 10))
        app.staticTexts[cancelled].press(forDuration: 1)
        XCTAssertTrue(app.buttons["Remove queued message"].waitForExistence(timeout: 5))
        shot("two-chat-06-cancel-first-queue")
        app.buttons["Remove queued message"].tap()
        XCTAssertTrue(app.staticTexts[cancelled].waitForNonExistence(timeout: 10))
        try randomDraft(firstDraft, context: "Removing queued text must not remove the separate composer draft.")

        randomSelectChat(second, context: "Resume only the second chat's queued message.")
        try randomDraft(secondDraft, context: "Resuming the queue must not send or clear the composer draft.")
        XCTAssertTrue(app.buttons["Resume queued messages"].waitForExistence(timeout: 10))
        app.buttons["Resume queued messages"].tap()
        try await randomDelivered(delivered, chat: second, context: "The second queued message must be delivered exactly once.")
        XCTAssertTrue(app.staticTexts["Queued · paused"].waitForNonExistence(timeout: 10))
        try randomDraft(secondDraft, context: "The second draft remains editable after its queue drains.")
        shot("two-chat-07-second-queue-resumed")
        XCUIDevice.shared.press(.home); app.terminate(); app.launch()
        randomOnline()
        for (chat, draft, expected) in [(first, firstDraft, [String]()), (second, secondDraft, [delivered])] {
            randomSelectChat(chat, context: "Check final chat ownership after another relaunch.")
            try randomDraft(draft, context: "Each chat must keep its own unsent draft.")
            let state = try await randomFixtureState(chat: chat)
            let messages = try XCTUnwrap(state["messages"] as? [[String: Any]])
                .filter { $0["speaker"] as? String == "You" }.compactMap { $0["text"] as? String }
            XCTAssertEqual(messages, expected, "Cancellation and retry must not duplicate, resurrect, or move a message between chats.")
            XCTAssertTrue(try XCTUnwrap(state["queue"] as? [[String: Any]]).isEmpty)
            XCTAssertFalse(app.staticTexts[cancelled].exists)
            shot("two-chat-08-final-\(chat == first ? "first" : "second")")
        }
    }

    @MainActor func testReplaceRestoredMultilineDraftFlow() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        app.launchArguments = []
        defer { XCUIDevice.shared.orientation = .portrait; app.terminate() }
        _ = try pairFixture()
        try replaceRandomDraft("Short draft before replacement.")
        app.buttons["Connection settings"].tap(); app.buttons["Done"].tap()
        try replaceRandomDraft("Another short draft.")
        try randomDraft("Another short draft.", context: "Refocusing a single-line field must still permit complete replacement.")
        let original = (1...8).map { "Restored draft line \($0)." }.joined(separator: "\n")
        try replaceRandomDraft(original)
        shot("replace-03-eight-line-draft")
        app.buttons["Connection settings"].tap(); app.buttons["Done"].tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5))
        XCUIDevice.shared.orientation = .landscapeLeft
        let rotated = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in self.app.frame.width > self.app.frame.height }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [rotated], timeout: 5), .completed)
        shot("replace-04-landscape")
        XCUIDevice.shared.press(.home); app.terminate(); app.launch()
        try randomDraft(original, context: "Relaunch must preserve the entire multiline draft before editing.")
        shot("replace-05-restored-multiline")
        try replaceRandomDraft("The replacement is exact.")
        try randomDraft("The replacement is exact.", context: "Replacement must not retain any old line.")
        shot("replace-06-short-replacement")
    }

    @MainActor private func randomizedFlow(seed: UInt64, rounds: Int = 2, largeText: Bool = false) async throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        app.launchArguments = largeText ? ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"] : []
        defer {
            try? control(["offline": false, "localDown": false, "lost": false])
            XCUIDevice.shared.orientation = .portrait
            if app.buttons["Done"].exists { app.buttons["Done"].tap() }
            if app.buttons["endVoice"].exists {
                app.buttons["endVoice"].tap()
                _ = app.buttons["startVoice"].waitForExistence(timeout: 10)
            }
            app.terminate()
            app.launchArguments = []
            try? control(["reset": true])
        }
        _ = try pairFixture()
        var current = try randomSelectedChat()
        var chats = [current], drafts = [String: String](), messages = [String: [String]]()
        var random = FlowRandom(state: seed)
        var trace = [Int]()
        var landscape = false

        for round in 0..<rounds {
            var operations = Array(0..<10)
            operations.shuffle(using: &random)
            for operation in operations {
                trace.append(operation)
                let context = "Seed \(seed), round \(round + 1)/\(rounds), largeText \(largeText), operations \(trace), chat \(current)"
                let text = "Seed \(seed), step \(trace.count), message for chat \(chats.firstIndex(of: current)!)."
                try randomDraft(drafts[current] ?? "", context: context)
                switch operation {
                case 0:
                    let edited = (drafts[current] ?? "") + " Edited at step \(trace.count)."
                    try replaceRandomDraft(edited); drafts[current] = edited
                case 1:
                    try replaceRandomDraft(text); drafts[current] = text
                    app.buttons["Send message"].tap()
                    drafts[current] = ""; messages[current, default: []].append(text)
                    // A confirmed bubble can leave the small landscape viewport as its reply arrives.
                    try await randomDelivered(text, chat: current, context: context)
                case 2:
                    let target = chats[Int(random.next() % UInt64(chats.count))]
                    randomSelectChat(target, context: context); current = target
                    try randomDraft(drafts[current] ?? "", context: context)
                case 3:
                    // A nonempty old draft makes completion of the new-chat switch observable.
                    if (drafts[current] ?? "").isEmpty {
                        let retained = "Keep the draft from step \(trace.count)."
                        try replaceRandomDraft(retained); drafts[current] = retained
                    }
                    app.buttons["newConversation"].tap()
                    try randomDraft("", context: context)
                    let created = try randomSelectedChat()
                    XCTAssertFalse(chats.contains(created), context)
                    current = created; chats.append(created); drafts[created] = ""
                case 4:
                    XCUIDevice.shared.press(.home)
                    app.terminate(); app.launch()
                    XCTAssertTrue(messageField.waitForExistence(timeout: 10), context)
                    randomOnline()
                case 5:
                    landscape.toggle()
                    XCUIDevice.shared.orientation = landscape ? .landscapeLeft : .portrait
                    let rotated = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                        (self.app.frame.width > self.app.frame.height) == landscape
                    }, object: nil)
                    XCTAssertEqual(XCTWaiter.wait(for: [rotated], timeout: 5), .completed, context)
                    XCTAssertTrue(app.buttons["Connection settings"].isHittable, context)
                    if !(drafts[current] ?? "").isEmpty { XCTAssertTrue(app.buttons["Send message"].isHittable, context) }
                    else { XCTAssertTrue(app.buttons["startVoice"].isHittable, context) }
                    let keyboard = app.keyboards.firstMatch
                    if keyboard.exists {
                        XCTAssertLessThanOrEqual(app.buttons["Send message"].frame.maxY, keyboard.frame.minY, context)
                    }
                case 6:
                    app.buttons["Connection settings"].tap()
                    XCTAssertTrue(app.staticTexts["connectionRoute"].waitForExistence(timeout: 5), context)
                    app.buttons["Done"].tap()
                    XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5), context)
                case 7:
                    try control(["offline": true])
                    XCTAssertTrue(app.buttons["startVoice"].waitForExistence(timeout: 10), context)
        XCTAssertTrue(app.buttons["startVoice"].isEnabled, "Paired voice capture must not wait for a connection poll.")
                    try replaceRandomDraft(text); drafts[current] = text
                    app.buttons["Send message"].tap()
                    drafts[current] = ""; messages[current, default: []].append(text)
                    XCTAssertTrue(app.staticTexts["Saved on iPhone"].waitForExistence(timeout: 10), context)
                    XCUIDevice.shared.press(.home); app.terminate(); app.launch()
                    XCTAssertTrue(app.staticTexts[text].waitForExistence(timeout: 10), context)
                    XCTAssertEqual(app.staticTexts.matching(identifier: text).count, 1, context)
                    shot("random-\(seed)-\(trace.count)-offline-relaunch")
                    try control(["offline": false, "lost": true])
                    XCTAssertTrue(app.staticTexts["Saved on iPhone"].waitForNonExistence(timeout: 20), context)
                    randomOnline()
                    try await randomDelivered(text, chat: current, context: context)
                case 8:
                    let long = (1...8).map { "Draft \(seed), line \($0), step \(trace.count)." }.joined(separator: "\n")
                    try replaceRandomDraft(long); drafts[current] = long
                    XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5), context)
                    XCTAssertTrue(app.buttons["Send message"].isHittable, context)
                    app.buttons["Connection settings"].tap(); app.buttons["Done"].tap()
                    XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5), context)
                default:
                    randomOnline()
                    app.buttons["startVoice"].tap()
                    XCTAssertTrue(app.buttons["endVoice"].waitForExistence(timeout: 15), context)
                    XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "voiceTitle").matching(NSPredicate(format: "label == %@", "Listening")).firstMatch.waitForExistence(timeout: 10), context)
                    app.buttons["Mute microphone"].tap()
                    XCTAssertTrue(app.buttons["Unmute microphone"].waitForExistence(timeout: 5), context)
                    shot("random-\(seed)-\(trace.count)-muted")
                    app.buttons["Unmute microphone"].tap()
                    XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "voiceTitle").matching(NSPredicate(format: "label == %@", "Listening")).firstMatch.waitForExistence(timeout: 5), context)
                    app.buttons["endVoice"].tap()
                    randomOnline()
                }
                try randomDraft(drafts[current] ?? "", context: context)
                if trace.count % 3 == 0 { shot("random-\(seed)-\(trace.count)-operation-\(operation)") }
            }
            XCTAssertEqual(trace.count, (round + 1) * 10)
        }

        for chat in chats {
            randomSelectChat(chat, context: "Seed \(seed): revisit each chat's saved draft.")
            try randomDraft(drafts[chat] ?? "", context: "Seed \(seed): retain the draft in its original chat \(chat).")
            let state = try await randomFixtureState(chat: chat)
            let received = try XCTUnwrap(state["messages"] as? [[String: Any]])
                .filter { $0["speaker"] as? String == "You" }.compactMap { $0["text"] as? String }
            XCTAssertEqual(received, messages[chat] ?? [], "Seed \(seed): messages must arrive exactly once in their original chat \(chat).")
        }
        shot("random-\(seed)-complete")
    }
}
