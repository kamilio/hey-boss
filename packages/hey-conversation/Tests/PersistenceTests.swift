import XCTest
import Security
@testable import HeyConversation

final class PersistenceTests: XCTestCase {
    @MainActor func testEmptySendConsumesSuggestionAndKeepsExactTextInOutbox() async throws {
        try SavedConversation().save()
        let store = ConversationStore()
        defer { store.foreground(false) }
        store.saved.chat = "suggestion-chat"
        store.connected = true
        store.snapshot = try JSONDecoder().decode(Snapshot.self, from: JSONSerialization.data(withJSONObject: [
            "chat":"suggestion-chat", "voice":["phase":"idle","message":"Ready"], "revision":1,
            "muted":false,"paused":false,"canPause":false,"canSend":true,"queuedSend":true,
            "canSelectModel":true,"model":"test","models":[],"start":0,
            "suggestion":["id":"completed-turn","text":"Fix it and test reconnecting."]
        ]))
        XCTAssertEqual(store.suggestedMessage?.text, "Fix it and test reconnecting.")
        XCTAssertTrue(store.draft.isEmpty)
        for whitespace in [" ", "\n", "\t"] {
            store.draft = whitespace
            XCTAssertNil(store.suggestedMessage, "Whitespace must never submit an invisible placeholder.")
        }
        store.draft = ""
        store.snapshot?.voice.phase = "thinking"
        XCTAssertNil(store.suggestedMessage, "Locked generation is not idle even when canCancel is absent.")
        store.snapshot?.voice.phase = "speaking"
        XCTAssertEqual(store.responseStatus, "Speaking", "Speech on the Mac must not look like model thinking.")
        XCTAssertFalse(store.replyActive, "Status must not override a locked cancellation capability.")
        store.snapshot?.paused = true
        XCTAssertEqual(store.responseStatus, "Reply paused")
        store.snapshot?.voice.phase = "idle"
        store.snapshot?.paused = true
        XCTAssertNil(store.suggestedMessage)
        store.snapshot?.paused = false
        store.draft = "My own message"
        XCTAssertNil(store.suggestedMessage)
        store.draft = ""
        store.connected = false
        XCTAssertNil(store.suggestedMessage)
        store.connected = true
        await store.send()
        await store.send()
        XCTAssertEqual(store.saved.outbox.map(\.text), ["Fix it and test reconnecting."])
        XCTAssertNil(store.suggestedMessage)
        XCTAssertTrue(store.draft.isEmpty)
        let saved = try JSONDecoder().decode(SavedConversation.self, from: Data(contentsOf: SavedConversation.url))
        XCTAssertEqual(saved.outbox.map(\.id), store.saved.outbox.map(\.id))
        // A delayed poll repeating the consumed ID must not re-enable empty Send.
        store.saved.outbox = []
        XCTAssertNil(store.suggestedMessage)
        store.snapshot?.suggestion = .init(id:"next-turn", text:"Show me the test.")
        XCTAssertEqual(store.suggestedMessage?.text, "Show me the test.")
        store.saved.chat = "another-chat"
        XCTAssertNil(store.suggestedMessage)
    }

    @MainActor func testPendingSendQueueAndEmptyCompletionKeepHonestProgress() async throws {
        _ = try await fixture(["reset": true, "holdReply": true])
        try Connection.profile(await fixtureProfile()).save()
        try SavedConversation().save()
        let store = ConversationStore()
        defer { store.foreground(false); store.transport?.close() }
        await store.refresh(); if store.speakReplies { store.toggleSpeakReplies() }
        store.draft = "Keep working until I stop."
        await store.send()
        XCTAssertEqual(store.responseStatus, "Sending…", "Durable save must immediately show progress before a request starts.")
        XCTAssertFalse(store.replyActive, "An unconfirmed send cannot Stop an unknown turn.")
        let first = try XCTUnwrap(store.saved.outbox.first)
        try await waitForConversation(store) { store.saved.outbox.isEmpty && store.replyActive }
        XCTAssertEqual(store.snapshot?.turn, first.id)
        XCTAssertEqual(store.responseStatus, "Thinking…")
        _ = try await fixture(["streamReply": true, "toolActivity": true])
        try await waitForConversation(store) { store.snapshot?.tools?.contains { $0.state == "Running" } == true }
        XCTAssertEqual(store.responseStatus, "Working…")
        _ = try await fixture(["completeTools": true])
        try await waitForConversation(store) { store.snapshot?.tools?.first { $0.label == "Run checks" }?.state == "Completed" }
        XCTAssertEqual(store.responseStatus, "Thinking…", "A preamble and completed tool do not finish the turn.")
        store.draft = "Do this next."
        await store.send()
        try await waitForConversation(store) { store.saved.outbox.isEmpty && store.snapshot?.queue?.count == 1 }
        XCTAssertEqual(store.snapshot?.turn, first.id, "Queue must preserve the active turn.")
        let status = try await fixture()
        XCTAssertEqual((status["sendRequests"] as? [[String: String]])?.map { $0["action"] }, ["queue", "queue"])
        await store.action("cancel")
        XCTAssertFalse(store.replyActive)
        XCTAssertTrue(store.snapshot?.queuePaused == true)
        XCTAssertNil(store.responseStatus)
        await store.resumeQueue()
        try await waitForConversation(store) { store.snapshot?.queue?.isEmpty == true }
        XCTAssertEqual(store.messages.filter { $0.text == "Do this next." }.count, 1)
        _ = try await fixture(["holdReply": true])
        store.draft = "A reply can finish without text."
        await store.send()
        try await waitForConversation(store) { store.saved.outbox.isEmpty && store.replyActive }
        _ = try await fixture(["finishReply": true])
        try await waitForConversation(store) { !store.replyActive }
        XCTAssertNil(store.responseStatus, "An empty completed turn must clear pending Thinking.")
        _ = try await fixture(["holdReply": true])
        store.draft = "Stop this from another device."
        await store.send()
        try await waitForConversation(store) { store.saved.outbox.isEmpty && store.replyActive }
        _ = try await fixture(["externalStop": true])
        // A send-triggered poll may still be finishing; refresh coalesces it.
        try await waitForConversation(store) { store.snapshot?.turn == nil && !store.replyActive }
        XCTAssertNil(store.snapshot?.turn)
        XCTAssertNil(store.responseStatus, "An external Stop must not leave Sending forever.")
    }

    @MainActor func testVisibleReceiptOwnsProgressBeforeAcknowledgement() async throws {
        for queued in [false, true] {
            _ = try await fixture(["reset": true, "holdReply": !queued, "holdQueue": queued, "holdSend": true])
            try Connection.profile(await fixtureProfile()).save()
            try SavedConversation().save()
            let store = ConversationStore()
            defer { store.foreground(false); store.transport?.close() }
            await store.refresh(); if store.speakReplies { store.toggleSpeakReplies() }
            store.draft = "Receipt before acknowledgement."
            await store.send()
            let id = try XCTUnwrap(store.saved.outbox.first?.id)
            for _ in 0..<100 {
                if (try await fixture()["pendingActions"] as? [Any])?.count == 1 { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            await store.refresh()
            XCTAssertEqual(store.saved.outbox.first?.id, id, "A visible receipt must not discard the durable ACK retry record.")
            XCTAssertEqual(store.responseStatus, queued ? nil : "Thinking…")
            _ = try await fixture(["releaseActions": true])
            try await waitForConversation(store) { store.saved.outbox.isEmpty }
        }
    }

    @MainActor func testMalformedReceiptRetainsSameIDAndOtherChatsStillDrain() async throws {
        _ = try await fixture(["reset": true, "malformedAck": true])
        try Connection.profile(await fixtureProfile()).save()
        try SavedConversation().save()
        let store = ConversationStore()
        defer { store.foreground(false); store.transport?.close() }
        await store.refresh(); if store.speakReplies { store.toggleSpeakReplies() }
        let firstChat = try XCTUnwrap(store.saved.chat)
        store.draft = "Do not duplicate a malformed acknowledgement."
        await store.send()
        let firstID = try XCTUnwrap(store.saved.outbox.first?.id)
        try await waitForConversation(store) { store.saved.outbox.first?.error != nil }
        XCTAssertTrue(store.saved.outbox.first?.error?.contains("didn’t confirm") == true)
        XCTAssertNil(store.responseStatus)
        _ = try await fixture(["rejectedChat": firstChat])
        await store.retryMessage(firstID)
        try await waitForConversation(store) { store.saved.outbox.first?.error?.contains("repair") == true }
        await store.select(nil)
        store.draft = "This chat must still deliver."
        await store.send()
        try await waitForConversation(store) { store.messages.contains { $0.text == "This chat must still deliver." } }
        XCTAssertEqual(store.saved.outbox.first?.id, firstID)
        _ = try await fixture(["rejectedChat": NSNull()])
        await store.select(firstChat)
        await store.retryMessage(firstID)
        try await waitForConversation(store) { store.saved.outbox.isEmpty }
        XCTAssertEqual(store.messages.filter { $0.phoneID == firstID }.count, 1)
    }

    @MainActor func testRemovingQueueThatAlreadyStartedOffersStopWithoutClaimingRemoval() async throws {
        _ = try await fixture(["reset": true, "holdQueue": true, "holdReply": true])
        try Connection.profile(await fixtureProfile()).save()
        try SavedConversation().save()
        let store = ConversationStore()
        defer { store.foreground(false); store.transport?.close() }
        await store.refresh(); if store.speakReplies { store.toggleSpeakReplies() }
        store.draft = "This queue item starts before removal."
        await store.send()
        try await waitForConversation(store) { store.saved.outbox.isEmpty && store.snapshot?.queue?.count == 1 }
        let item = try XCTUnwrap(store.snapshot?.queue?.first)
        let chat = try XCTUnwrap(store.saved.chat)
        _ = try await store.call("resume_queue", ["chat": chat])
        await store.removeQueued(item.id, chat: chat)
        XCTAssertTrue(store.replyActive)
        XCTAssertEqual(store.snapshot?.turn, item.id)
        XCTAssertTrue(store.notice.contains("already started"))
        XCTAssertTrue(store.notice.contains("Stop reply"))
        XCTAssertTrue(store.snapshot?.queue?.isEmpty == true)
    }

    @MainActor func testCancelRecoversOverNativeVPNWithoutAnotherTap() async throws {
        _ = try await fixture(["reset": true, "holdReply": true, "localDown": true, "bridgeDown": true])
        try Connection.profile(await fixtureProfile(udp: true)).save()
        try SavedConversation().save()
        let store = ConversationStore()
        defer { store.foreground(false); store.transport?.close() }
        await store.refresh(); if store.speakReplies { store.toggleSpeakReplies() }
        store.draft = "Keep this exact reply until Stop arrives."
        await store.send()
        try await waitForConversation(store) { store.saved.outbox.isEmpty && store.replyActive }
        let turn = try XCTUnwrap(store.snapshot?.turn), chat = try XCTUnwrap(store.saved.chat)
        _ = try await fixture(["cancelFailures": 2])
        let cancel = Task { await store.action("cancel") }
        defer { cancel.cancel() }
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while store.connected, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(store.cancellingTurn, turn)
        XCTAssertEqual(store.responseStatus, "Reconnecting to stop…")
        XCTAssertTrue(store.notice.isEmpty)
        await cancel.value
        XCTAssertNil(store.cancellingTurn)
        XCTAssertFalse(store.replyActive)
        XCTAssertTrue(store.connected)
        XCTAssertTrue(store.notice.isEmpty)
        let status = try await fixture()
        let requests = try XCTUnwrap(status["actionRequests"] as? [[String: Any]]).filter { $0["action"] as? String == "cancel" }
        XCTAssertEqual(requests.count, 3)
        XCTAssertTrue(requests.allSatisfy { $0["message"] as? String == turn && $0["chat"] as? String == chat })
        XCTAssertEqual(status["bridgeOpens"] as? Int, 0)
    }

    @MainActor func testLostCancelReceiptConfirmsStoppedReplyWithoutFalseError() async throws {
        _ = try await fixture(["reset": true, "holdReply": true, "loseCancelReply": true])
        try Connection.profile(await fixtureProfile()).save()
        try SavedConversation().save()
        let store = ConversationStore()
        defer { store.foreground(false); store.transport?.close() }
        await store.refresh(); if store.speakReplies { store.toggleSpeakReplies() }
        store.draft = "Stop even if the receipt is lost."
        await store.send()
        try await waitForConversation(store) { store.saved.outbox.isEmpty && store.replyActive }
        await store.action("cancel")
        XCTAssertFalse(store.replyActive)
        XCTAssertNil(store.cancellingTurn)
        XCTAssertTrue(store.notice.isEmpty)
    }

    @MainActor func testStaleCancelAndChatSwitchCannotConfirmWrongTurn() async throws {
        _ = try await fixture(["reset": true, "holdReply": true])
        try Connection.profile(await fixtureProfile()).save()
        try SavedConversation().save()
        let store = ConversationStore()
        defer { store.foreground(false); store.transport?.close() }
        await store.refresh(); if store.speakReplies { store.toggleSpeakReplies() }
        store.draft = "Wait for cancellation."
        await store.send()
        try await waitForConversation(store) { store.saved.outbox.isEmpty && store.replyActive }
        _ = try await fixture(["staleCancel": true])
        await store.action("cancel")
        XCTAssertTrue(store.replyActive)
        XCTAssertTrue(store.notice.contains("reply changed"))
        _ = try await fixture(["staleCancel": false, "deferActions": true])
        let cancel = Task { await store.action("cancel") }
        for _ in 0..<50 where store.cancellingTurn == nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNotNil(store.cancellingTurn)
        XCTAssertEqual(store.responseStatus, "Stopping…")
        await store.select(nil)
        XCTAssertNil(store.cancellingTurn)
        _ = try await fixture(["releaseActions": true, "failAction": true])
        await cancel.value
        XCTAssertTrue(store.notice.isEmpty, "An old cancellation failure cannot appear in the new chat.")
        XCTAssertFalse(store.replyActive)
    }

    @MainActor func testSiriSendKeepsManualDraftFilesAndUsesQueue() async throws {
        _ = try await fixture(["reset": true, "holdReply": true])
        try Connection.profile(await fixtureProfile()).save()
        try SavedConversation().save()
        let store = ConversationStore()
        defer { store.foreground(false); store.transport?.close(); store.pruneAttachmentFiles() }
        await store.refresh(); if store.speakReplies { store.toggleSpeakReplies() }
        let chat = try XCTUnwrap(store.saved.chat)
        try await store.importAttachment(Data("Keep this file".utf8), name: "notes.txt", type: "text/plain", chat: chat, origin: store.saved.origin)
        let files = store.draftAttachments
        store.draft = "My manual draft"
        await store.send("A Siri request")
        XCTAssertEqual(store.draft, "My manual draft")
        XCTAssertEqual(store.draftAttachments, files)
        XCTAssertTrue(store.replyActive)
        store.draft = ""
        await store.send()
        try await waitForConversation(store) { store.saved.outbox.isEmpty && store.snapshot?.queue?.count == 1 }
        XCTAssertEqual(store.snapshot?.queue?.first?.files, files)
        XCTAssertTrue(store.draftAttachments.isEmpty)
        let status = try await fixture()
        XCTAssertEqual((status["uploadRequests"] as? [[String: Any]])?.count, 1)
        XCTAssertEqual((status["sendRequests"] as? [[String: String]])?.map { $0["action"] }, ["queue", "queue"])
    }
    private var previousCache: Data?
    private var previousCredential: Data?

    @MainActor func testExistingPairingLearnsVPNAtHomeAndColdLaunchesAway() async throws {
        _ = try await fixture(["reset": true, "upgradeVPN": true])
        let old = try Connection.profile(await fixtureProfile())
        try old.save()
        var cache = SavedConversation()
        cache.origin = old.storageID
        cache.chat = "11111111-1111-4111-8111-111111111111"
        cache.drafts[cache.chat!] = "Keep this draft through the VPN update."
        try cache.save()
        let store = ConversationStore()
        await store.refresh()
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while store.transport?.connection.remote?.vpn == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertNotNil(store.transport?.connection.remote?.vpn)
        let updated = try XCTUnwrap(Connection.load())
        XCTAssertNotNil(updated.remote?.vpn)
        XCTAssertEqual(updated.storageID, old.storageID)
        XCTAssertEqual(updated.privateKey, old.privateKey)
        XCTAssertEqual(updated.remote?.token, old.remote?.token)
        store.foreground(false); store.transport?.close(); store.connected = true
        _ = try await fixture(["localDown": true, "bridgeDown": true])
        let relaunched = ConversationStore()
        defer { relaunched.foreground(false); relaunched.transport?.close(); relaunched.connected = true }
        XCTAssertEqual(relaunched.draft, "Keep this draft through the VPN update.")
        await relaunched.refresh()
        XCTAssertTrue(relaunched.connected, relaunched.connectionNotice)
        XCTAssertEqual(relaunched.transport?.route, "Private tunnel")
        XCTAssertEqual(relaunched.saved.chat, cache.chat)
        XCTAssertEqual(relaunched.draft, "Keep this draft through the VPN update.")
        _ = try await fixture(["reset": true])
    }

    private func fixture(_ fields: [String: Any] = [:]) async throws -> [String: Any] {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:4787/control")!)
        request.httpMethod = "POST"
        request.httpBody = try JSONSerialization.data(withJSONObject: fields)
        let (data, response) = try await URLSession.shared.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    @MainActor func testColdLaunchOutsideLANRestoresConnectionAndCanSend() async throws {
        for mode in ["localDown", "localHang", "noLocalURL"] {
            _ = try await fixture(["reset": true, "localDown": mode == "localDown", "localHang": mode == "localHang"])
            var connection = try Connection.profile(await fixtureProfile())
            if mode == "noLocalURL" { connection.remote?.local_url = nil }
            try connection.save()
            var cache = SavedConversation()
            cache.origin = connection.storageID
            cache.chat = "11111111-1111-4111-8111-111111111111"
            cache.drafts[cache.chat!] = "Draft saved before leaving home."
            cache.messages = [Message(speaker: "You", text: "Cached before leaving home.")]
            try cache.save()

            let started = ContinuousClock.now
            let store = ConversationStore()
            defer { store.foreground(false); store.transport?.close(); store.connected = true }
            XCTAssertEqual(store.messages.first?.text, "Cached before leaving home.")
            XCTAssertEqual(store.draft, "Draft saved before leaving home.")
            XCTAssertNotNil(store.transport, "A saved profile must load without reaching the LAN: \(mode)")
            await store.refresh()
            XCTAssertLessThan(started.duration(to: .now), .seconds(5), "Cold launch must not wait for the home network: \(mode)")
            XCTAssertTrue(store.connected, "\(mode): \(store.connectionNotice)")
            XCTAssertEqual(store.transport?.route, "Private tunnel")
            XCTAssertEqual(store.saved.chat, cache.chat)
            XCTAssertEqual(store.draft, "Draft saved before leaving home.")
            await store.history()
            XCTAssertTrue(store.chats.contains { $0.id == cache.chat })
            await store.send()
            let sent = ContinuousClock.now.advanced(by: .seconds(5))
            while !store.saved.outbox.isEmpty, ContinuousClock.now < sent {
                await store.refresh()
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertTrue(store.saved.outbox.isEmpty)
            XCTAssertEqual(store.messages.filter { $0.text == "Draft saved before leaving home." }.count, 1)
            let status = try await fixture()
            XCTAssertEqual(status["sendAttempts"] as? Int, 1)
            XCTAssertEqual(status["receipts"] as? Int, 1)
            XCTAssertEqual(status["bridgeOpens"] as? Int, 1, "Startup and first send should share one tunnel.")
        }
        _ = try await fixture(["reset": true])
    }

    @MainActor func testOfflineColdLaunchAutomaticallyRecoversOverTunnelWithoutLosingQueue() async throws {
        _ = try await fixture(["reset": true, "bridgeDown": true, "vpnDown": true, "localDown": true])
        let connection = try Connection.profile(await fixtureProfile(udp: true))
        try connection.save()
        let chat = "11111111-1111-4111-8111-111111111111"
        let pending = OutboxMessage(chat: chat, text: "Queued before the app was closed.")
        var cache = SavedConversation()
        cache.origin = connection.storageID; cache.chat = chat
        cache.outbox = [pending]; cache.drafts[chat] = "An unfinished draft."
        cache.messages = [Message(speaker: "You", text: "Available without a network.")]
        try cache.save()
        let store = ConversationStore()
        defer { store.foreground(false); store.transport?.close(); store.connected = true }
        store.foreground(true)
        try await Task.sleep(for: .milliseconds(1500))
        XCTAssertEqual(store.responseStatus, "Saved on iPhone")
        XCTAssertFalse(store.connected)
        XCTAssertNotNil(store.transport)
        XCTAssertEqual(store.messages.first?.text, "Available without a network.")
        XCTAssertEqual(store.saved.outbox.map(\.id), [pending.id])
        XCTAssertEqual(store.draft, "An unfinished draft.")
        XCTAssertTrue(store.notice.isEmpty)
        XCTAssertTrue(store.connectionNotice.isEmpty)

        _ = try await fixture(["vpnDown": false, "lost": true])
        let recovered = ContinuousClock.now.advanced(by: .seconds(12))
        while (!store.connected || !store.saved.outbox.isEmpty), ContinuousClock.now < recovered {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(store.connected)
        XCTAssertEqual(store.transport?.route, "Private tunnel")
        XCTAssertTrue(store.saved.outbox.isEmpty)
        XCTAssertEqual(store.saved.chat, chat)
        XCTAssertEqual(store.draft, "An unfinished draft.")
        XCTAssertEqual(store.messages.filter { $0.phoneID == pending.id }.count, 1)
        let status = try await fixture()
        XCTAssertEqual(status["receipts"] as? Int, 1, "A lost acknowledgement must not duplicate the queued message.")
        XCTAssertEqual((status["receiptChats"] as? [String: String])?[pending.id], chat)
        _ = try await fixture(["reset": true])
    }

    override func setUpWithError() throws {
        if FileManager.default.fileExists(atPath: SavedConversation.url.path) {
            previousCache = try Data(contentsOf: SavedConversation.url)
        }
        var query = Connection.keychain
        query[kSecReturnData as String] = true
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw ConversationError("Could not preserve the test connection.")
        }
        previousCredential = item as? Data
        // These persistence tests must not contact any saved backend during refresh().
        try Connection.forget()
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

    @MainActor func testMalformedOptionalTranscriptKeepsDraftsAndOutbox() throws {
        let chat = "cache-fixture-chat"
        let pending = OutboxMessage(chat: chat, text: "Keep this unsent message.")
        var saved = SavedConversation()
        saved.origin = "cache-fixture"; saved.chat = chat
        saved.drafts[chat] = "Keep this draft."
        saved.outbox = [pending]
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(saved)) as? [String: Any])
        object["messages"] = [["speaker": NSNull(), "text": "Unreadable derived transcript entry."]]
        try JSONSerialization.data(withJSONObject: object).write(to: SavedConversation.url, options: .atomic)

        let store = ConversationStore()
        defer { store.transport?.close() }
        XCTAssertEqual(store.saved.chat, chat)
        XCTAssertEqual(store.saved.origin, saved.origin)
        XCTAssertEqual(store.draft, "Keep this draft.")
        XCTAssertEqual(store.saved.outbox.map(\.id), [pending.id])
        XCTAssertEqual(store.saved.outbox.first?.chat, chat)
        XCTAssertTrue(store.messages.isEmpty)
        store.foreground(false)
        let persisted = try JSONDecoder().decode(SavedConversation.self, from: Data(contentsOf: SavedConversation.url))
        XCTAssertEqual(persisted.drafts[chat], "Keep this draft.")
        XCTAssertEqual(persisted.outbox.map(\.id), [pending.id])
        XCTAssertEqual(persisted.outbox.first?.text, pending.text)
    }

    @MainActor func testMalformedCacheIsNotOverwrittenByLifecyclePersistence() async throws {
        let source = Data(#"{"origin":"cache-fixture","drafts":{"chat":"Recover this draft"},"outbox":["#.utf8)
        try source.write(to: SavedConversation.url, options: .atomic)
        let store = ConversationStore()
        defer { store.transport?.close() }
        XCTAssertFalse(store.notice.isEmpty, "An unreadable saved conversation must not look like an empty account.")
        store.foreground(false)
        XCTAssertEqual(try Data(contentsOf: SavedConversation.url), source, "Backgrounding must retain the unreadable original.")
        await store.refresh()
        store.persist()
        XCTAssertEqual(try Data(contentsOf: SavedConversation.url), source, "Refresh/save must not replace unreadable user data with an empty cache.")
        store.saved.chat = "new-chat"
        store.draft = "Do not replace the recovery file with this send."
        await store.send()
        XCTAssertEqual(store.draft, "Do not replace the recovery file with this send.")
        XCTAssertTrue(store.saved.outbox.isEmpty)
        XCTAssertEqual(try Data(contentsOf: SavedConversation.url), source)
        store.foreground(false)
        await store.disconnect()
        let reset = try JSONDecoder().decode(SavedConversation.self, from: Data(contentsOf: SavedConversation.url))
        XCTAssertTrue(reset.outbox.isEmpty)
        XCTAssertTrue(reset.drafts.isEmpty)
        XCTAssertTrue(store.notice.isEmpty, "Explicitly confirmed disconnect must allow a clean connection afterward.")
    }

    @MainActor func testOfflineNavigationAndSendPersistBeforeReturning() async throws {
        let first = UUID().uuidString, second = UUID().uuidString
        var cache = SavedConversation()
        cache.chat = first
        cache.chats = [Chat(id: first, title: "First"), Chat(id: second, title: "Second")]
        cache.transcripts = [first: [Message(speaker: "You", text: "First transcript")],
                             second: [Message(speaker: "You", text: "Second transcript")]]
        cache.drafts = [first: "First draft", second: "Second draft"]
        try cache.save()
        let store = ConversationStore()
        defer { store.foreground(false); store.transport?.close() }
        XCTAssertEqual(store.chats.map(\.id), [first, second])
        XCTAssertEqual(store.messages.first?.text, "First transcript")
        store.busy = true // An unrelated remote action must not lock local navigation.
        store.showChats = true
        var started = ContinuousClock.now
        await store.select(second)
        XCTAssertLessThan(started.duration(to: .now), .milliseconds(50))
        XCTAssertEqual(store.saved.chat, second)
        XCTAssertEqual(store.messages.first?.text, "Second transcript")
        XCTAssertEqual(store.draft, "Second draft")
        XCTAssertFalse(store.showChats)
        started = .now
        await store.select(nil)
        XCTAssertLessThan(started.duration(to: .now), .milliseconds(50))
        let created = try XCTUnwrap(store.saved.chat)
        XCTAssertNotNil(UUID(uuidString: created))
        XCTAssertTrue(store.messages.isEmpty)
        XCTAssertTrue(store.draft.isEmpty)
        store.draft = "Send this only to the new chat"
        started = .now
        await store.send()
        XCTAssertLessThan(started.duration(to: .now), .milliseconds(50))
        XCTAssertTrue(store.draft.isEmpty)
        let message = try XCTUnwrap(store.saved.outbox.first)
        XCTAssertEqual(message.chat, created)
        let disk = try JSONDecoder().decode(SavedConversation.self, from: Data(contentsOf: SavedConversation.url))
        XCTAssertEqual(disk.pendingChats, [created])
        XCTAssertEqual(disk.outbox.map(\.id), [message.id])
        XCTAssertEqual(disk.drafts, [first: "First draft", second: "Second draft"])

        let relaunched = ConversationStore()
        defer { relaunched.foreground(false); relaunched.transport?.close() }
        XCTAssertEqual(relaunched.saved.chat, created)
        XCTAssertEqual(relaunched.chats.first?.id, created)
        XCTAssertEqual(relaunched.saved.outbox.map(\.id), [message.id])
        await relaunched.select(first)
        XCTAssertEqual(relaunched.messages.first?.text, "First transcript")
        XCTAssertEqual(relaunched.draft, "First draft")
        await relaunched.select(second)
        XCTAssertEqual(relaunched.messages.first?.text, "Second transcript")
        XCTAssertEqual(relaunched.draft, "Second draft")
        XCTAssertEqual(relaunched.saved.outbox.first?.chat, created)
    }
}
