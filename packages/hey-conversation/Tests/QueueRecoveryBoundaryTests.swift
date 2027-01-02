import XCTest
import Security
@testable import HeyConversation

final class QueueRecoveryBoundaryTests: XCTestCase {
    private var previousCache: Data?
    private var previousCredential: Data?

    override func setUpWithError() throws {
        if FileManager.default.fileExists(atPath: SavedConversation.url.path) {
            previousCache = try Data(contentsOf: SavedConversation.url)
        }
        var query = Connection.keychain; query[kSecReturnData as String] = true
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw ConversationError("Could not preserve the test connection.")
        }
        previousCredential = item as? Data
    }

    override func tearDownWithError() throws {
        if let previousCache { try previousCache.write(to: SavedConversation.url, options: .atomic) }
        else if FileManager.default.fileExists(atPath: SavedConversation.url.path) {
            try FileManager.default.removeItem(at: SavedConversation.url)
        }
        try Connection.forget()
        if let previousCredential {
            var query = Connection.keychain
            query[kSecValueData as String] = previousCredential
            query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            XCTAssertEqual(SecItemAdd(query as CFDictionary, nil), errSecSuccess)
        }
    }

    private func fixture(_ fields: [String: Bool] = [:]) async throws -> [String: Any] {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:4787/control")!)
        request.httpMethod = "POST"
        request.httpBody = try JSONSerialization.data(withJSONObject: fields)
        let (data, response) = try await URLSession.shared.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    @MainActor func testAcceptedMessageSurvivesFailedReceiptSaveAndRelaunchWithoutDuplicateDelivery() async throws {
        #if targetEnvironment(simulator)
        _ = try await fixture(["reset": true])
        let connection = try Connection.profile(await fixtureProfile())
        try connection.save(); try SavedConversation().save()
        let store = ConversationStore()
        defer { store.foreground(false); store.transport?.close() }
        await store.refresh()
        _ = try await fixture(["offline": true])
        await store.refresh()
        store.busy = true // Keep upload behind the injected disk failure, even if a background poll recovers.
        store.draft = "Deliver this once even if saving its acknowledgement fails."
        await store.send()
        let pending = try XCTUnwrap(store.saved.outbox.first)
        let draft = "Keep this newer unsent draft alongside the durable receipt."
        store.draft = draft; store.foreground(false)
        let original = try Data(contentsOf: SavedConversation.url)
        _ = try await fixture(["offline": false])

        let files = FileManager.default, directory = SavedConversation.url.deletingLastPathComponent()
        let permissions = try XCTUnwrap(try files.attributesOfItem(atPath: directory.path)[.posixPermissions] as? NSNumber)
        defer { XCTAssertNoThrow(try files.setAttributes([.posixPermissions: permissions], ofItemAtPath: directory.path)) }
        try files.setAttributes([.posixPermissions: permissions.intValue & ~0o222], ofItemAtPath: directory.path)
        do {
            try store.saved.save()
            XCTFail("The simulator allowed an atomic save in read-only Documents; failure was not injected.")
            return
        } catch { }

        store.busy = false
        try await waitForConversation(store) { store.saved.outbox.isEmpty }
        store.foreground(false); store.transport?.close()
        XCTAssertTrue(store.saved.outbox.isEmpty, "The Mac accepted the pending message before the local write failed.")
        XCTAssertEqual(try Data(contentsOf: SavedConversation.url), original)
        var status = try await fixture()
        XCTAssertEqual(status["sendAttempts"] as? Int, 1)
        XCTAssertEqual(status["delivered"] as? Int, 1)

        try files.setAttributes([.posixPermissions: permissions], ofItemAtPath: directory.path)
        let restored = ConversationStore()
        defer { restored.foreground(false); restored.transport?.close() }
        XCTAssertEqual(restored.saved.outbox.map(\.id), [pending.id])
        XCTAssertEqual(restored.draft, draft)
        try await waitForConversation(restored) { restored.saved.outbox.isEmpty }
        status = try await fixture()
        XCTAssertEqual(status["sendAttempts"] as? Int, 2, "Relaunch must reconcile the durable receipt with the Mac.")
        XCTAssertEqual(status["receiptChats"] as? [String: String], [pending.id: pending.chat])
        XCTAssertEqual(status["delivered"] as? Int, 1, "Replaying the accepted ID must not deliver another copy.")
        XCTAssertTrue(restored.saved.outbox.isEmpty)
        XCTAssertEqual(restored.draft, draft)
        restored.persist()
        let disk = try JSONDecoder().decode(SavedConversation.self, from: Data(contentsOf: SavedConversation.url))
        XCTAssertTrue(disk.outbox.isEmpty)
        XCTAssertEqual(disk.drafts[pending.chat], draft)
        #else
        throw XCTSkip("Write-failure injection is restricted to the simulator's Documents directory.")
        #endif
    }

    @MainActor func testAcceptedSendRemainsVisibleWhileOlderPollingStateIsHeld() async throws {
        _ = try await fixture(["reset": true])
        let connection = try Connection.profile(await fixtureProfile())
        try connection.save(); try SavedConversation().save()
        let store = ConversationStore()
        defer { store.foreground(false); store.transport?.close() }
        await store.refresh()
        let chat = try XCTUnwrap(store.saved.chat)
        // Capture a changed transcript page, rather than an unchanged-revision reply without messages.
        _ = try await fixture(["longHistory": true, "deferIdleState": true])
        let olderRead = Task { await store.refresh() }
        defer { olderRead.cancel() }
        do {
            var status = try await fixture()
            let deadline = ContinuousClock.now.advanced(by: .seconds(3))
            while status["pendingIdleStates"] as? Int != 1, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20)); status = try await fixture()
            }
            XCTAssertEqual(status["pendingIdleStates"] as? Int, 1)
            _ = try await fixture(["deferIdleState": false])
            let text = "Keep this accepted message visible without waiting for the older poll."
            store.draft = text
            await store.send()
            XCTAssertEqual(store.saved.outbox.first?.text, text)
            XCTAssertTrue(store.draft.isEmpty)
            try await waitForConversation(store) { store.saved.outbox.isEmpty }
            status = try await fixture()
            XCTAssertEqual(status["pendingIdleStates"] as? Int, 1, "The older transcript must still be held after delivery is reconciled.")
            XCTAssertEqual(status["sendAttempts"] as? Int, 1)
            XCTAssertEqual(status["delivered"] as? Int, 1)
            XCTAssertTrue(store.saved.outbox.isEmpty, "The Mac acknowledged the message before its local queued bubble disappeared.")
            XCTAssertEqual(store.messages.filter { $0.speaker == "You" && $0.text == text }.count, 1,
                           "Accepted text must stay visible while an unrelated older poll is pending.")
            let acceptedRevision = store.snapshot?.revision
            let nextDraft = "Keep this newer draft when the older transcript arrives."
            store.draft = nextDraft

            _ = try await fixture(["releaseIdleState": true])
            await olderRead.value
            XCTAssertEqual(store.messages.filter { $0.speaker == "You" && $0.text == text }.count, 1,
                           "The stale transcript page must not erase an acknowledged message.")
            XCTAssertEqual(store.snapshot?.revision, acceptedRevision, "The old reply must not roll the visible state revision backward.")
            XCTAssertEqual(store.saved.chat, chat)
            XCTAssertEqual(store.draft, nextDraft)
            XCTAssertTrue(store.saved.outbox.isEmpty)
        } catch {
            _ = try? await fixture(["releaseIdleState": true])
            olderRead.cancel(); await olderRead.value
            throw error
        }
    }

    @MainActor func testPollingFlushShowsEveryAcceptedMessageWithoutAnotherPoll() async throws {
        _ = try await fixture(["reset": true])
        let connection = try Connection.profile(await fixtureProfile())
        try connection.save(); try SavedConversation().save()
        let store = ConversationStore()
        defer { store.foreground(false); store.transport?.close() }
        await store.refresh()
        let chat = try XCTUnwrap(store.saved.chat)
        _ = try await fixture(["offline": true])
        await store.refresh()
        let texts = ["First offline message.", "Second offline message."]
        // Seed the durable offline queue so no send-triggered background refresh overlaps this one poll.
        store.saved.outbox = texts.map { OutboxMessage(chat: chat, text: $0) }; store.persist()
        let pending = store.saved.outbox.map(\.id)
        XCTAssertEqual(pending.count, 2)
        let draft = "This draft must not join the recovered queue."
        store.draft = draft
        _ = try await fixture(["offline": false])

        await store.refresh()

        XCTAssertTrue(store.saved.outbox.isEmpty)
        XCTAssertEqual(store.messages.filter { $0.speaker == "You" }.map(\.text), texts,
                       "The polling refresh must include every message it accepted while flushing.")
        XCTAssertEqual(store.draft, draft)
        let status = try await fixture()
        XCTAssertEqual(status["sendAttempts"] as? Int, 2)
        XCTAssertEqual(status["delivered"] as? Int, 2)
        XCTAssertEqual(status["receiptChats"] as? [String: String], Dictionary(uniqueKeysWithValues: pending.map { ($0, chat) }))
    }

    @MainActor func testAcceptedSendDoesNotDiscardPendingMuteFailure() async throws {
        _ = try await fixture(["reset": true])
        let connection = try Connection.profile(await fixtureProfile())
        try connection.save(); try SavedConversation().save()
        let store = ConversationStore()
        defer { store.foreground(false); store.transport?.close() }
        await store.refresh(); store.startVoice()
        var deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !store.voiceOn, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(store.voiceOn, store.notice)
        _ = try await fixture(["deferActions": true])
        let mute = Task { await store.action("mute") }
        defer { mute.cancel() }
        do {
            var status = try await fixture()
            deadline = ContinuousClock.now.advanced(by: .seconds(3))
            while (status["pendingActions"] as? [Any])?.count != 1, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20)); status = try await fixture()
            }
            XCTAssertEqual((status["pendingActions"] as? [[String: Any]])?.first?["action"] as? String, "mute")
            XCTAssertEqual(store.snapshot?.muted, true)
            let text = "Accept this text while the same session's mute is pending."
            store.draft = text; await store.send()
            try await waitForConversation(store) { store.saved.outbox.isEmpty }
            XCTAssertTrue(store.saved.outbox.isEmpty)
            XCTAssertEqual(store.messages.filter { $0.speaker == "You" && $0.text == text }.count, 1)

            _ = try await fixture(["releaseActions": true, "failAction": true])
            await mute.value
            XCTAssertFalse(store.voiceOn, "The current session must still stop when its own mute request fails.")
            XCTAssertEqual(store.notice, "Delayed action failed.")
            await store.stopVoice()
        } catch {
            _ = try? await fixture(["releaseActions": true])
            await mute.value; await store.stopVoice()
            throw error
        }
    }

    @MainActor func testQueueAndApprovalChangesDoNotDiscardPendingMuteFailure() async throws {
        for operation in ["resume_queue", "cancel_queued", "allow", "page"] {
            _ = try await fixture(["reset": true, "holdQueue": true, "queuePaused": true])
            let connection = try Connection.profile(await fixtureProfile())
            try connection.save(); try SavedConversation().save()
            let store = ConversationStore()
            defer { store.foreground(false); store.transport?.close() }
            await store.refresh()
            store.draft = "Keep voice ownership while changing this queue."
            await store.send()
            try await waitForConversation(store) { store.saved.outbox.isEmpty && store.snapshot?.queue?.isEmpty == false }
            let queued = try XCTUnwrap(store.snapshot?.queue?.first)
            let chat = try XCTUnwrap(store.saved.chat)
            _ = try await fixture(["longApproval": true, "longHistory": true])
            await store.refresh()
            let approval = try XCTUnwrap(store.snapshot?.approval?.id)
            let previousPage = try XCTUnwrap(store.snapshot?.start)
            XCTAssertGreaterThan(previousPage, 0)
            store.startVoice()
            var deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while !store.voiceOn, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertTrue(store.voiceOn, store.notice)
            _ = try await fixture(["deferActions": true])
            let mute = Task { await store.action("mute") }
            defer { mute.cancel() }
            do {
                var status = try await fixture()
                deadline = ContinuousClock.now.advanced(by: .seconds(3))
                while (status["pendingActions"] as? [Any])?.count != 1, ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(20)); status = try await fixture()
                }
                XCTAssertEqual((status["pendingActions"] as? [[String: Any]])?.first?["action"] as? String, "mute")
                _ = try await fixture(["deferActions": false])
                if operation == "resume_queue" { await store.resumeQueue() }
                else if operation == "cancel_queued" { await store.removeQueued(queued.id, chat: chat) }
                else if operation == "page" { await store.page(before: previousPage) }
                else { await store.action("allow", ["text": approval]) }
                if operation == "allow" { XCTAssertNil(store.snapshot?.approval) }
                else if operation == "page" { XCTAssertLessThan(store.snapshot?.start ?? previousPage, previousPage) }
                else { XCTAssertTrue(store.snapshot?.queue?.isEmpty == true) }

                _ = try await fixture(["releaseActions": true, "failAction": true])
                await mute.value
                XCTAssertFalse(store.voiceOn, "\(operation) must preserve the current mute request's failure handling.")
                XCTAssertEqual(store.notice, "Delayed action failed.", operation)
                await store.stopVoice()
            } catch {
                _ = try? await fixture(["releaseActions": true])
                await mute.value; await store.stopVoice()
                throw error
            }
        }
    }

    @MainActor func testSendAcknowledgementCannotTakeOwnershipFromNewerSelectionOrRepair() async throws {
        for repair in [false, true] {
            _ = try await fixture(["reset": true])
            let profile = try await fixtureProfile()
            let connection = try Connection.profile(profile)
            try connection.save(); try SavedConversation().save()
            let store = ConversationStore()
            defer { store.foreground(false); store.transport?.close() }
            await store.refresh()
            let first = try XCTUnwrap(store.saved.chat)
            await store.select(nil)
            let second = try XCTUnwrap(store.saved.chat)
            try await waitForConversation(store) { store.snapshot?.chat == second }
            let secondDraft = "Keep the second chat's draft when the first send finishes."
            store.draft = secondDraft; store.persist()
            await store.select(first)
            try await waitForConversation(store) { store.snapshot?.chat == first }
            let original = store.transport
            let text = "Finish this send while a newer operation owns the conversation."
            store.draft = text
            _ = try await fixture(["holdSend": true, "verifyDelay": repair])
            let started = ContinuousClock.now
            await store.send()
            XCTAssertLessThan(started.duration(to: .now), .milliseconds(50))
            XCTAssertTrue(store.draft.isEmpty)
            let receipt = try XCTUnwrap(store.saved.outbox.first)
            var transition: Task<Void, Never>?
            defer { transition?.cancel() }
            do {
                var status = try await fixture()
                var deadline = ContinuousClock.now.advanced(by: .seconds(3))
                while (status["pendingActions"] as? [[String: Any]])?.first?["action"] as? String != "queue", ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(10)); status = try await fixture()
                }
                XCTAssertEqual(status["sendAttempts"] as? Int, 1)
                XCTAssertEqual((status["pendingActions"] as? [[String: Any]])?.first?["action"] as? String, "queue")
                let firstDraft = "A newer draft in the first chat stays separate from its accepted send."
                store.draft = firstDraft; store.persist()
                if !repair { _ = try await fixture(["deferIdleState": true]) }
                transition = Task {
                    if repair { await store.connect(profile) }
                    else { await store.select(second) }
                }
                deadline = ContinuousClock.now.advanced(by: .seconds(3))
                func transitionIsHeld(_ value: [String: Any]) -> Bool {
                    repair ? value["verifyingStates"] as? Int == 1 : value["pendingIdleStates"] as? Int == 1
                }
                while !transitionIsHeld(status), ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(10)); status = try await fixture()
                }
                XCTAssertTrue(transitionIsHeld(status))
                XCTAssertEqual(store.busy, repair, "Only explicit re-pairing owns a remote busy operation.")
                XCTAssertEqual(store.saved.chat, repair ? first : second)
                XCTAssertEqual(store.draft, repair ? firstDraft : secondDraft)
                XCTAssertEqual(store.saved.outbox.first?.id, receipt.id, "A held server reply keeps the durable receipt even though send completed locally.")

                status = try await fixture(["releaseAction": true, "holdSend": false])
                XCTAssertFalse((status["pendingActions"] as? [[String: Any]])?.contains { $0["action"] as? String == "queue" } ?? true)
                if repair {
                    // Wait for the old ACK to be consumed while verification remains held.
                    try await waitForConversation(store) { store.saved.outbox.isEmpty }
                    XCTAssertTrue(store.busy, "The send ACK must not unlock pending re-pairing.")
                    XCTAssertTrue(store.transport === original)
                    _ = try await fixture(["releaseVerifyingStates": true])
                } else {
                    XCTAssertEqual(store.saved.chat, second)
                    XCTAssertEqual(store.draft, secondDraft)
                    XCTAssertFalse(store.busy)
                    _ = try await fixture(["releaseIdleState": true])
                }
                await transition?.value
                let selected = repair ? first : second
                let draft = repair ? firstDraft : secondDraft
                try await waitForConversation(store) { store.snapshot?.chat == selected && !store.busy }
                XCTAssertEqual(store.saved.chat, selected)
                XCTAssertEqual(store.draft, draft)
                if repair { XCTAssertFalse(store.transport === original, "An old send must not invalidate verified re-pairing.") }
                else {
                    // Reconcile the old chat's receipt only after its replacement transcript is visible.
                    await store.select(first)
                    try await waitForConversation(store) { store.snapshot?.chat == first && store.saved.outbox.isEmpty }
                    XCTAssertEqual(store.messages.filter { $0.phoneID == receipt.id }.count, 1)
                    await store.select(second)
                    try await waitForConversation(store) { store.snapshot?.chat == second }
                }
                XCTAssertEqual(store.saved.chat, selected, "The old send must not reverse completed navigation.")
                XCTAssertEqual(store.draft, draft)
                XCTAssertEqual(store.saved.drafts[first], firstDraft)
                XCTAssertEqual(store.saved.drafts[second], secondDraft)
                XCTAssertFalse(store.busy)
                XCTAssertTrue(store.saved.outbox.isEmpty)
                status = try await fixture()
                XCTAssertEqual(status["sendAttempts"] as? Int, 1)
                XCTAssertEqual(status["delivered"] as? Int, 1)
            } catch {
                _ = try? await fixture(["releaseIdleState": true, "releaseActions": true, "releaseVerifyingStates": true])
                transition?.cancel(); await transition?.value
                throw error
            }
        }
    }

    @MainActor func testOldStateCannotResurrectQueueAfterCancellationOrResume() async throws {
        for resume in [false, true] {
            _ = try await fixture(["reset": true, "holdQueue": true, "queuePaused": true])
            let connection = try Connection.profile(await fixtureProfile())
            try connection.save(); try SavedConversation().save()
            let store = ConversationStore()
            defer { store.foreground(false); store.transport?.close() }
            await store.refresh()
            let text = "Keep the queue mutation newer than the held state reply."
            store.draft = text; await store.send()
            try await waitForConversation(store) { store.saved.outbox.isEmpty && store.snapshot?.queue?.isEmpty == false }
            let queued = try XCTUnwrap(store.snapshot?.queue?.first)
            let chat = try XCTUnwrap(store.saved.chat)
            store.draft = "A separate draft must survive the old response."
            store.foreground(false)
            _ = try await fixture(["deferIdleState": true])
            let olderRead = Task { await store.refresh() }
            defer { olderRead.cancel() }
            do {
                var status = try await fixture()
                let deadline = ContinuousClock.now.advanced(by: .seconds(3))
                while status["pendingIdleStates"] as? Int != 1, ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(20)); status = try await fixture()
                }
                XCTAssertEqual(status["pendingIdleStates"] as? Int, 1)
                // Keep the captured response held while allowing the mutation's fresh state to finish.
                _ = try await fixture(["deferIdleState": false])
                if resume { await store.resumeQueue() }
                else { await store.removeQueued(queued.id, chat: chat) }
                XCTAssertTrue(store.snapshot?.queue?.isEmpty == true)
                XCTAssertEqual(store.messages.filter { $0.speaker == "You" && $0.text == text }.count, resume ? 1 : 0)
                _ = try await fixture(["releaseIdleState": true])
                await olderRead.value
                XCTAssertTrue(store.snapshot?.queue?.isEmpty == true, "A stale state must not resurrect the old queue.")
                XCTAssertEqual(store.messages.filter { $0.speaker == "You" && $0.text == text }.count, resume ? 1 : 0,
                               "A stale state must not roll back the resumed message's transcript.")
                XCTAssertEqual(store.saved.chat, chat)
                XCTAssertEqual(store.draft, "A separate draft must survive the old response.")
                XCTAssertTrue(store.saved.outbox.isEmpty)
                status = try await fixture()
                XCTAssertEqual(status["sendAttempts"] as? Int, 1)
                XCTAssertEqual(status["delivered"] as? Int, resume ? 1 : 0)
            } catch {
                _ = try? await fixture(["releaseIdleState": true])
                olderRead.cancel(); await olderRead.value
                throw error
            }
        }
    }
}
