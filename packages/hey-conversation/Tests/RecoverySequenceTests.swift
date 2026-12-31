import XCTest
@testable import HeyConversation

@MainActor func waitForConversation(_ store: ConversationStore, until condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now.advanced(by: .seconds(5))
    while !condition(), ContinuousClock.now < deadline {
        await store.refresh()
        if !condition() { try await Task.sleep(for: .milliseconds(20)) }
    }
    XCTAssertTrue(condition(), "Conversation did not reconcile: \(store.notice) \(store.connectionNotice)")
}

final class RecoverySequenceTests: XCTestCase {
    private struct Random: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state ^= state << 13; state ^= state >> 7; state ^= state << 17
            return state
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

    @MainActor func testRecoverySequenceSeed17() async throws { try await recoverySequence(seed: 17) }
    @MainActor func testRecoverySequenceSeed2053() async throws { try await recoverySequence(seed: 2053) }
    @MainActor func testRecoverySequenceSeed65537() async throws { try await recoverySequence(seed: 65537) }

    @MainActor func testSelectingChatDoesNotWaitForAnOlderStateReply() async throws {
        _ = try await fixture(["reset": true])
        let connection = try Connection.profile(await fixtureProfile())
        try connection.save(); try SavedConversation().save()
        let store = ConversationStore()
        defer { store.foreground(false); store.transport?.close() }
        await store.refresh()
        let first = try XCTUnwrap(store.saved.chat)
        await store.select(nil)
        let second = try XCTUnwrap(store.saved.chat)
        store.draft = "Show this chat without waiting for the previous chat."
        await store.send()
        try await waitForConversation(store) { store.saved.outbox.isEmpty }
        await store.select(first)
        try await waitForConversation(store) { store.snapshot?.chat == first }

        _ = try await fixture(["deferIdleState": true])
        let olderRead = Task { await store.refresh() }
        defer { olderRead.cancel() }
        var status = try await fixture()
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while status["pendingIdleStates"] as? Int != 1, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20)); status = try await fixture()
        }
        XCTAssertEqual(status["pendingIdleStates"] as? Int, 1)
        // Leave the old response held, while allowing the newly selected chat's state to reply.
        _ = try await fixture(["deferIdleState": false])
        await store.select(second)
        let loadedChat = store.saved.chat
        let loadedMessages = store.messages.compactMap(\.text)
        status = try await fixture()
        _ = try await fixture(["releaseIdleState": true])
        await olderRead.value

        XCTAssertEqual(status["pendingIdleStates"] as? Int, 1, "The previous request must still be waiting during selection.")
        XCTAssertEqual(loadedChat, second, "An unrelated old state request must not leave the selected chat blank.")
        XCTAssertTrue(loadedMessages.contains("Show this chat without waiting for the previous chat."))
        XCTAssertEqual(store.saved.chat, second, "The late old response must not restore the previous chat.")
        XCTAssertEqual(store.messages.compactMap(\.text), loadedMessages)
    }

    @MainActor func testRapidSelectionsAndDraftsIgnoreHeldReplies() async throws {
        _ = try await fixture(["reset": true])
        let connection = try Connection.profile(await fixtureProfile())
        try connection.save(); try SavedConversation().save()
        let store = ConversationStore()
        defer { store.foreground(false); store.transport?.close() }
        await store.refresh()
        let first = try XCTUnwrap(store.saved.chat)
        store.draft = "First draft"
        await store.select(nil)
        let second = try XCTUnwrap(store.saved.chat)
        try await waitForConversation(store) { store.snapshot?.chat == second }
        store.draft = "Second draft"
        _ = try await fixture(["deferIdleState": true])
        let oldPoll = Task { await store.refresh() }
        defer { oldPoll.cancel() }
        do {
            var status = try await fixture()
            let deadline = ContinuousClock.now.advanced(by: .seconds(3))
            while status["pendingIdleStates"] as? Int != 1, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20)); status = try await fixture()
            }
            XCTAssertEqual(status["pendingIdleStates"] as? Int, 1)
            for selected in [first, second, first] {
                let started = ContinuousClock.now
                await store.select(selected)
                XCTAssertLessThan(started.duration(to: .now), .milliseconds(50))
                XCTAssertEqual(store.saved.chat, selected)
                XCTAssertEqual(store.draft, selected == first ? "First draft" : "Second draft")
                XCTAssertFalse(store.busy)
            }
            store.draft = "Typed in first while replies wait"
            let started = ContinuousClock.now
            await store.send()
            XCTAssertLessThan(started.duration(to: .now), .milliseconds(50))
            XCTAssertTrue(store.draft.isEmpty)
            XCTAssertEqual(store.saved.outbox.first?.chat, first)
            XCTAssertEqual(store.saved.drafts[second], "Second draft")
            _ = try await fixture(["releaseIdleState": true])
            await oldPoll.value
            try await waitForConversation(store) { store.saved.outbox.isEmpty && store.snapshot?.chat == first }
            XCTAssertEqual(store.saved.chat, first)
            XCTAssertEqual(store.messages.filter { $0.text == "Typed in first while replies wait" }.count, 1)
            XCTAssertEqual(store.saved.drafts[second], "Second draft")
        } catch {
            _ = try? await fixture(["releaseIdleState": true])
            throw error
        }
    }

    @MainActor func testHeldNewReplyRelaunchAndSendUseOneChatAndOneReceipt() async throws {
        _ = try await fixture(["reset": true, "deferLifecycle": true])
        let connection = try Connection.profile(await fixtureProfile())
        try connection.save(); try SavedConversation().save()
        let store = ConversationStore()
        await store.refresh()
        var relaunched: ConversationStore?
        defer {
            store.foreground(false); store.transport?.close()
            relaunched?.foreground(false); relaunched?.transport?.close()
        }
        do {
            let started = ContinuousClock.now
            await store.select(nil)
            XCTAssertLessThan(started.duration(to: .now), .milliseconds(50))
            let chat = try XCTUnwrap(store.saved.chat)
            var status = try await fixture()
            let deadline = ContinuousClock.now.advanced(by: .seconds(3))
            while (status["pendingActions"] as? [[String: Any]])?.contains(where: { $0["action"] as? String == "new" }) != true,
                  ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20)); status = try await fixture()
            }
            XCTAssertEqual(store.saved.pendingChats, [chat])
            store.draft = "Exactly once after a lost creation reply"
            await store.send()
            let id = try XCTUnwrap(store.saved.outbox.first?.id)
            store.foreground(false); store.transport?.close()
            _ = try await fixture(["offline": true, "releaseActions": true])
            let restored = ConversationStore(); relaunched = restored
            XCTAssertEqual(restored.saved.chat, chat)
            XCTAssertEqual(restored.chats.first?.id, chat)
            XCTAssertEqual(restored.saved.pendingChats, [chat])
            XCTAssertEqual(restored.saved.outbox.first?.id, id)
            XCTAssertTrue(restored.draft.isEmpty)
            _ = try await fixture(["offline": false, "lostQueued": true])
            await restored.refresh()
            XCTAssertEqual(restored.saved.chat, chat)
            XCTAssertEqual(restored.saved.outbox.first?.id, id)
            _ = try await fixture(["offline": false])
            try await waitForConversation(restored) { restored.saved.outbox.isEmpty }
            XCTAssertTrue(restored.saved.pendingChats.isEmpty)
            let listed = try await restored.call("list")
            XCTAssertEqual((listed["chats"] as? [[String: Any]])?.filter { $0["id"] as? String == chat }.count, 1)
            XCTAssertEqual(restored.messages.filter { $0.phoneID == id }.count, 1)
            status = try await fixture()
            XCTAssertEqual(status["receipts"] as? Int, 1)
            XCTAssertEqual((status["receiptChats"] as? [String: String])?[id], chat)
            XCTAssertEqual(status["delivered"] as? Int, 1)
        } catch {
            _ = try? await fixture(["offline": false, "releaseActions": true])
            throw error
        }
    }

    @MainActor func testPairingOvertakesDisconnectWaitingForOldVoiceStop() async throws {
        _ = try await fixture(["reset": true])
        let profile = try await fixtureProfile()
        let connection = try Connection.profile(profile)
        try connection.save(); try SavedConversation().save()
        let store = ConversationStore()
        defer { store.foreground(false); store.transport?.close() }
        var disconnecting: Task<Void, Never>?
        do {
            await store.refresh(); store.startVoice()
            var deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while !store.voiceOn, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
            guard store.voiceOn else { XCTFail(store.notice); await store.stopVoice(); return }
            let previous = store.transport
            _ = try await fixture(["deferLifecycle": true])
            disconnecting = Task { await store.disconnect() }
            var status = try await fixture()
            deadline = ContinuousClock.now.advanced(by: .seconds(3))
            while (status["pendingActions"] as? [Any])?.count != 1, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20)); status = try await fixture()
            }
            XCTAssertEqual((status["pendingActions"] as? [Any])?.count, 1)
            XCTAssertFalse(store.voiceOn)
            await store.connect(profile)
            let replacement = store.transport
            XCTAssertNotNil(replacement)
            XCTAssertFalse(replacement === previous, "Pairing must finish before the previous stop response is released.")
            store.draft = "Written after pairing while the old disconnect waits."
            store.foreground(false)

            _ = try await fixture(["releaseActions": true])
            await disconnecting?.value
            XCTAssertTrue(store.transport === replacement, "An old disconnect must not close a newly paired transport.")
            XCTAssertNotNil(try Connection.load(), "An old disconnect must not erase the newly verified profile.")
            XCTAssertEqual(store.draft, "Written after pairing while the old disconnect waits.")
            let disk = try JSONDecoder().decode(SavedConversation.self, from: Data(contentsOf: SavedConversation.url))
            XCTAssertEqual(disk.drafts[store.saved.chat ?? ""], store.draft)
            await store.stopVoice()
        } catch {
            _ = try? await fixture(["releaseActions": true])
            await disconnecting?.value
            await store.stopVoice()
            throw error
        }
    }

    @MainActor private func recoverySequence(seed: UInt64) async throws {
        _ = try await fixture(["reset": true, "holdQueue": true, "queuePaused": true])
        let connection = try Connection.profile(await fixtureProfile())
        try connection.save()
        try SavedConversation().save()
        var store = ConversationStore()
        defer { store.foreground(false); store.transport?.close() }
        await store.refresh()
        var chats = [try XCTUnwrap(store.saved.chat)]
        for _ in 0..<2 {
            await store.select(nil)
            chats.append(try XCTUnwrap(store.saved.chat))
            try await waitForConversation(store) { store.snapshot?.chat == store.saved.chat }
        }
        XCTAssertEqual(Set(chats).count, 3)

        var random = Random(state: seed)
        var submitted: [String: (chat: String, text: String)] = [:]
        var removed = Set<String>()
        var drafts: [String: String] = [:]
        var trace = [Int]()
        for round in 0..<4 {
            // Every round exercises every operation; seeds vary their ordering and selected chat.
            var operations = Array(0..<10)
            operations.shuffle(using: &random)
            for operation in operations {
                trace.append(operation)
                let context = "seed=\(seed), operations=\(trace)"
                let chat = try XCTUnwrap(store.saved.chat, context)
                let text = "Sequence \(seed), round \(round), step \(trace.count)."
                switch operation {
                case 0:
                    store.draft = text; drafts[chat] = text
                case 1:
                    _ = try await fixture(["offline": true])
                    await store.refresh()
                    store.draft = text; drafts[chat] = text
                    await store.send()
                    let item = try XCTUnwrap(store.saved.outbox.first { $0.text == text }, context)
                    submitted[item.id] = (chat, text); drafts[chat] = nil
                case 2:
                    _ = try await fixture(["offline": false, "lost": false, "lostQueued": false, "delayedSend": false])
                    await store.refresh()
                    try await waitForConversation(store) { store.connected && store.snapshot?.chat == chat }
                    let beforeLoss = try await fixture()
                    let attempts = try XCTUnwrap(beforeLoss["sendAttempts"] as? Int)
                    _ = try await fixture(["lostQueued": true])
                    store.draft = text; drafts[chat] = text
                    await store.send()
                    let item = try XCTUnwrap(store.saved.outbox.first { $0.text == text }, context)
                    submitted[item.id] = (chat, text); drafts[chat] = nil
                    var status = try await fixture()
                    let deadline = ContinuousClock.now.advanced(by: .seconds(5))
                    while (status["offline"] as? Bool != true || (status["sendAttempts"] as? Int ?? 0) <= attempts || store.connected),
                          ContinuousClock.now < deadline {
                        await store.refresh()
                        try await Task.sleep(for: .milliseconds(20)); status = try await fixture()
                    }
                    XCTAssertEqual(status["offline"] as? Bool, true, context)
                    XCTAssertGreaterThan(status["sendAttempts"] as? Int ?? 0, attempts, "The lost-reply injection must be consumed before the next operation. \(context)")
                    XCTAssertFalse(store.connected, context)
                case 3:
                    _ = try await fixture(["offline": false, "lost": true, "delayedSend": true])
                    await store.refresh()
                    _ = try await fixture(["lost": false, "delayedSend": false])
                    await store.refresh()
                case 4, 9:
                    if operation == 9 { store.draft = text; drafts[chat] = text }
                    let pending = store.saved.outbox.map(\.id)
                    store.foreground(false); store.transport?.close()
                    store = ConversationStore()
                    XCTAssertEqual(store.saved.chat, chat, context)
                    XCTAssertEqual(store.saved.outbox.map(\.id), pending, context)
                case 5:
                    _ = try await fixture(["offline": false])
                    await store.refresh()
                    let next = chats[Int(random.next() % UInt64(chats.count))]
                    await store.select(next)
                    XCTAssertEqual(store.saved.chat, next, context)
                case 6:
                    _ = try await fixture(["offline": false])
                    await store.refresh()
                    await store.resumeQueue()
                    _ = try await fixture(["holdQueue": true, "queuePaused": true])
                case 7:
                    _ = try await fixture(["offline": false, "lost": false, "lostQueued": false, "delayedSend": false])
                    await store.refresh()
                    try await waitForConversation(store) {
                        store.connected && store.snapshot?.chat == chat && !store.saved.outbox.contains { $0.chat == chat }
                    }
                    if let item = store.snapshot?.queue?.randomElement(using: &random) {
                        XCTAssertNotNil(submitted[item.id], context)
                        await store.removeQueued(item.id, chat: chat)
                        let status = try await fixture()
                        XCTAssertEqual((status["cancelRequests"] as? [[String: String]])?.last, ["chat": chat, "message": item.id], context)
                        XCTAssertFalse((status["queued"] as? [[String: Any]])?.contains { $0["id"] as? String == item.id } ?? true, context)
                        XCTAssertFalse(store.snapshot?.queue?.contains { $0.id == item.id } ?? false, context)
                        removed.insert(item.id)
                    }
                default:
                    await store.refresh(); await store.refresh(); await store.refresh()
                }

                XCTAssertEqual(store.saved.drafts.filter { !$0.value.isEmpty }, drafts, context)
                XCTAssertEqual(store.draft, drafts[store.saved.chat ?? ""] ?? "", context)
                XCTAssertEqual(Set(store.saved.outbox.map(\.id)).count, store.saved.outbox.count, context)
                for item in store.saved.outbox {
                    let original = try XCTUnwrap(submitted[item.id], context)
                    XCTAssertEqual(item.chat, original.chat, context)
                    XCTAssertEqual(item.text, original.text, context)
                    XCTAssertFalse(removed.contains(item.id), context)
                }
                let disk = try JSONDecoder().decode(SavedConversation.self, from: Data(contentsOf: SavedConversation.url))
                XCTAssertEqual(disk.outbox.map(\.id), store.saved.outbox.map(\.id), context)
            }
        }

        _ = try await fixture(["offline": false, "lost": false, "lostQueued": false, "delayedSend": false])
        await store.refresh(); await store.refresh()
        var received: [String: [String]] = [:]
        for chat in chats {
            await store.select(chat)
            try await waitForConversation(store) { store.snapshot?.chat == chat && !store.saved.outbox.contains { $0.chat == chat } }
            _ = try await fixture(["queuePaused": true])
            await store.refresh(); await store.resumeQueue()
            var before: Int?
            repeat {
                var request: [String: Any] = ["chat": chat]
                request["before"] = before
                let state = try await store.call("state", request)
                let messages = try XCTUnwrap(state["messages"] as? [[String: Any]])
                received[chat, default: []] += messages.compactMap { $0["speaker"] as? String == "You" ? $0["text"] as? String : nil }
                before = (state["start"] as? Int).flatMap { $0 > 0 ? $0 : nil }
            } while before != nil
        }
        let status = try await fixture()
        XCTAssertTrue(store.saved.outbox.isEmpty, "seed=\(seed): \(store.notice)")
        let receipts = try XCTUnwrap(status["receiptChats"] as? [String: String])
        XCTAssertEqual(Set(receipts.keys), Set(submitted.keys), "seed=\(seed): retries changed message identity")
        for (id, original) in submitted {
            XCTAssertEqual(receipts[id], original.chat, "seed=\(seed), id=\(id)")
            for chat in chats {
                let expected = chat == original.chat && !removed.contains(id) ? 1 : 0
                XCTAssertEqual(received[chat, default: []].filter { $0 == original.text }.count, expected,
                               "seed=\(seed), id=\(id), target=\(original.chat), observed=\(chat)")
            }
        }
        XCTAssertEqual(status["delivered"] as? Int, submitted.count - removed.count, "seed=\(seed)")
        XCTAssertEqual((status["queued"] as? [Any])?.count, 0, "seed=\(seed)")
    }
}
