import XCTest
@testable import HeyConversation

final class ProtocolTests: XCTestCase {
    private var previousCache: Data?

    override func setUpWithError() throws {
        if FileManager.default.fileExists(atPath: SavedConversation.url.path) {
            previousCache = try Data(contentsOf: SavedConversation.url)
        }
        // Each fixture reset replaces its chats; no test may inherit a deleted selection.
        try SavedConversation().save()
    }

    override func tearDownWithError() throws {
        if let previousCache { try previousCache.write(to: SavedConversation.url, options: .atomic) }
        else if FileManager.default.fileExists(atPath: SavedConversation.url.path) {
            try FileManager.default.removeItem(at: SavedConversation.url)
        }
    }

    @MainActor func testSocketAbortNeverLeaksTheSystemErrorIntoTheComposer() {
        let store = ConversationStore()
        let error = NSError(domain: NSPOSIXErrorDomain, code: 53)
        XCTAssertEqual(store.friendly(error), "Couldn’t reach your Mac. Check that it’s awake and try again.")
    }

    @MainActor func testVoiceStartWaitsQuietlyAndCanBeCancelled() async throws {
        _ = try await fixture(["reset": true, "pendingStart": true])
        let transport = try await pairedTransport(); transport.close()
        try SavedConversation().save()
        let store = ConversationStore()
        defer { store.foreground(false); store.transport?.close() }
        await store.refresh(); store.startVoice()
        var status = try await fixture()
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while (status["startRequests"] as? [String] ?? []).count < 2, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50)); status = try await fixture()
        }
        let requests = try XCTUnwrap(status["startRequests"] as? [String])
        XCTAssertGreaterThanOrEqual(requests.count, 2)
        XCTAssertEqual(Set(requests).count, 1, "A pending start must keep the same session identity.")
        XCTAssertTrue(store.voiceStarting)
        XCTAssertFalse(store.voiceOn)
        XCTAssertEqual(status["inputBytes"] as? Int, 0, "Captured speech waits locally until the server is ready.")
        XCTAssertTrue(store.notice.isEmpty, store.notice)
        await store.stopVoice()
        _ = try await fixture(["pendingStart": false])
        try await Task.sleep(for: .milliseconds(750))
        XCTAssertFalse(store.voiceOn)
        XCTAssertFalse(store.voiceStarting)
        XCTAssertTrue(store.notice.isEmpty, store.notice)
        status = try await fixture()
        XCTAssertEqual((status["startRequests"] as? [String])?.count, requests.count)
        XCTAssertNil(UserDefaults.standard.dictionary(forKey: "voiceStops"))
    }

    @MainActor func testVoiceStartRecoversLostReplyAndHandoffEndsQuietly() async throws {
        _ = try await fixture(["reset": true, "lostStart": true])
        let transport = try await pairedTransport(); transport.close()
        try SavedConversation().save()
        let store = ConversationStore()
        defer { store.foreground(false); store.transport?.close() }
        await store.refresh(); store.startVoice()
        var deadline = ContinuousClock.now.advanced(by: .seconds(15))
        while store.voiceStarting, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertTrue(store.voiceOn, store.notice)
        let status = try await fixture()
        let requests = try XCTUnwrap(status["startRequests"] as? [String])
        XCTAssertGreaterThanOrEqual(requests.count, 2)
        XCTAssertEqual(Set(requests).count, 1)
        _ = try await fixture(["endVoice": true])
        deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while store.voiceOn, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertFalse(store.voiceOn)
        XCTAssertTrue(store.notice.isEmpty, store.notice)
        try await waitForConversation(store) { UserDefaults.standard.dictionary(forKey: "voiceStops") == nil }
        XCTAssertNil(UserDefaults.standard.dictionary(forKey: "voiceStops"))
    }

    @MainActor func testBriefOutageRetriesQueuedMessageWithoutTwoSecondPollingDelay() async throws {
        _ = try await fixture(["reset": true])
        let transport = try await pairedTransport(); transport.close()
        try SavedConversation().save()
        let store = ConversationStore()
        defer { store.foreground(false); store.transport?.close(); store.connected = true }
        await store.refresh()
        let item = OutboxMessage(chat: try XCTUnwrap(store.saved.chat), text: "Retry as soon as the connection returns.")
        store.saved.outbox = [item]; store.persist()
        _ = try await fixture(["offline": true])
        store.startPolling()
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while store.connected, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertFalse(store.connected)
        _ = try await fixture(["offline": false])
        let returned = ContinuousClock.now
        while !store.saved.outbox.isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        let elapsed = returned.duration(to: .now)
        print("Brief outage queued delivery: \(elapsed)")
        XCTAssertLessThan(elapsed, .milliseconds(500), "A brief failure must not impose the sustained-outage polling delay.")
        XCTAssertTrue(store.connected)
        XCTAssertTrue(store.saved.outbox.isEmpty)
        XCTAssertEqual(store.messages.filter { $0.phoneID == item.id }.count, 1)
        let status = try await fixture()
        XCTAssertEqual(status["sendAttempts"] as? Int, 1)
    }

    @MainActor func testForegroundRefreshDoesNotWaitForExistingPollingInterval() async throws {
        _ = try await fixture(["reset": true])
        let transport = try await pairedTransport(); transport.close()
        try SavedConversation().save()
        let store = ConversationStore()
        defer { store.foreground(false); store.transport?.close(); store.connected = true }
        await store.refresh()
        store.startPolling()
        try await Task.sleep(for: .milliseconds(100))
        _ = try await fixture(["offline": true])
        let resumed = ContinuousClock.now
        store.foreground(true)
        let deadline = resumed.advanced(by: .milliseconds(500))
        while store.connected, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        print("Foreground state refresh: \(resumed.duration(to: .now))")
        XCTAssertFalse(store.connected, "Foreground must refresh immediately even when the voice/background poll already exists.")
        _ = try await fixture(["offline": false])
    }

    @MainActor func testVoiceTitleDescribesCaptureDuringConnectionRecovery() async throws {
        _ = try await fixture(["reset": true])
        let transport = try await pairedTransport(); transport.close()
        try SavedConversation().save()
        let store = ConversationStore()
        defer { store.voiceOn = false; store.reconnecting = false; store.connected = true; store.transport?.close() }
        await store.refresh()
        store.connected = false
        XCTAssertEqual(store.voiceTitle, "Start voice")
        XCTAssertEqual(store.phase, "idle")
        store.snapshot?.voice.phase = "speaking"; store.snapshot?.voice.message = "Speaking"
        store.voiceOn = true; store.reconnecting = true
        XCTAssertEqual(store.voiceTitle, "Listening", "The microphone keeps capturing during transport recovery.")
        XCTAssertEqual(store.phase, "listening", "Live Activity must describe capture instead of a stale Mac speaking/thinking state.")
        await store.action("mute")
        XCTAssertEqual(store.voiceTitle, "Muted")
        XCTAssertEqual(VoiceActivityAttributes.ContentState(phase: store.phase, muted: true, paused: false).phase, .muted)
    }

    @MainActor func testToolActivitySurvivesPollingAndFollowsTranscriptPages() async throws {
        _ = try await fixture(["reset": true, "toolActivity": true])
        let transport = try await pairedTransport(); transport.close()
        try SavedConversation().save()
        let store = ConversationStore()
        defer { store.foreground(false); store.transport?.close() }
        await store.refresh()
        XCTAssertTrue(store.messages.isEmpty, "Tools can arrive before any assistant text.")
        XCTAssertEqual(store.snapshot?.tools?.map(\.state), ["Completed", "Completed", "Running", "Failed"])
        XCTAssertEqual(store.snapshot?.tools?.map(\.at), [0, 0, 0, 0])
        let revision = store.snapshot?.revision
        await store.refresh()
        XCTAssertEqual(store.snapshot?.revision, revision)
        XCTAssertNil(store.snapshot?.messages, "The fixture must omit unchanged transcript fields.")
        XCTAssertEqual(store.snapshot?.tools?.count, 4, "Unchanged polls must retain visible tools.")

        _ = try await fixture(["completeTools": true, "toolReply": true])
        await store.refresh()
        XCTAssertEqual(store.snapshot?.tools?[2].state, "Completed")
        XCTAssertEqual(store.snapshot?.tools?[2].detail, "All checks passed")
        XCTAssertEqual(store.messages.first?.text, "The checks are complete.")
        _ = try await fixture(["toolActivity": false])
        await store.refresh()
        XCTAssertEqual(store.snapshot?.tools?.count, 0, "An explicit empty list must remove old tools.")

        _ = try await fixture(["longHistory": true, "pagedTools": true])
        await store.refresh()
        XCTAssertEqual(store.snapshot?.start, 50)
        XCTAssertEqual(store.snapshot?.tools?.map(\.at), [50, 80])
        await store.page(before: 50)
        XCTAssertEqual(store.snapshot?.start, 20)
        XCTAssertEqual(store.snapshot?.tools?.map(\.at), [50], "Only this page's boundary tool belongs in history.")
        await store.page(before: nil)
        XCTAssertEqual(store.snapshot?.tools?.map(\.at), [50, 80])
        await store.select(nil)
        XCTAssertTrue(store.messages.isEmpty)
        XCTAssertTrue(store.snapshot?.tools?.isEmpty ?? true, "Tools from the previous chat must not leak into a new chat.")
    }

    @MainActor func testConnectionRecoveryPreservesActionNotice() async throws {
        _ = try await fixture(["reset": true])
        let transport = try await pairedTransport(); transport.close()
        try SavedConversation().save()
        let store = ConversationStore()
        defer { store.foreground(false); store.transport?.close(); store.connected = true }
        await store.refresh()
        store.notice = "Could not save your message. It is still in the composer."
        let notice = store.notice
        _ = try await fixture(["offline": true])
        await store.refresh()
        XCTAssertFalse(store.connected)
        XCTAssertTrue(store.connectionNotice.isEmpty, "A retryable failure must not add routine connection chatter.")
        try await Task.sleep(for: .milliseconds(3200))
        XCTAssertNil(store.responseStatus, "An idle outage must not add a reconnecting banner.")
        await store.history()
        XCTAssertEqual(store.notice, notice, "Background list recovery must not replace an actionable notice.")
        _ = try await fixture(["offline": false])
        await store.refresh()
        XCTAssertTrue(store.connected)
        XCTAssertEqual(store.notice, notice, "Reconnection must not erase a storage or action failure.")
    }

    @MainActor func testVoiceRecoveryStatusWaitsForAudioAndStopRetriesQuietly() async throws {
        _ = try await fixture(["reset": true])
        let transport = try await pairedTransport(); transport.close()
        try SavedConversation().save()
        let store = ConversationStore()
        defer { store.foreground(false); store.transport?.close(); store.connected = true }
        await store.refresh()
        store.reconnecting = true
        await store.refresh()
        XCTAssertTrue(store.reconnecting, "A successful text poll must not claim audio has recovered.")
        XCTAssertTrue(store.notice.isEmpty)
        store.reconnecting = false
        store.startVoice()
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while store.voiceStarting, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(store.voiceOn, store.notice)
        _ = try await fixture(["offline": true])
        await store.stopVoice()
        XCTAssertFalse(store.voiceOn)
        XCTAssertTrue(store.notice.isEmpty, "Ending voice locally succeeds even while the Mac is unreachable.")
        XCTAssertNotNil(UserDefaults.standard.dictionary(forKey: "voiceStops"))
        _ = try await fixture(["offline": false])
        await store.refresh()
        try await waitForConversation(store) { UserDefaults.standard.dictionary(forKey: "voiceStops") == nil }
        XCTAssertNil(UserDefaults.standard.dictionary(forKey: "voiceStops"), "The durable stop receipt still retries after recovery.")
    }

    @MainActor private func pairedTransport() async throws -> Transport {
        let connection = try Connection.profile(await fixtureProfile())
        let transport = Transport(connection)
        do {
            try connection.save()
            return transport
        } catch { transport.close(); throw error }
    }
    private func fixture(_ fields: [String: Any] = [:]) async throws -> [String: Any] {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:4787/control")!)
        request.httpMethod = "POST"
        request.httpBody = try JSONSerialization.data(withJSONObject: fields)
        let (data, _) = try await URLSession.shared.data(for: request)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }
    @MainActor func testCancellingLocalRequestKeepsHealthyLANRoute() async throws {
        _ = try await fixture(["reset": true])
        let connection = try Connection.profile(await fixtureProfile())
        let transport = Transport(connection)
        defer { transport.close() }
        _ = try await fixture(["deferIdleState": true])
        let state = Task { try await transport.api(["action": "state"]) }
        defer { state.cancel() }
        do {
            var status = try await fixture()
            let deadline = ContinuousClock.now.advanced(by: .seconds(3))
            while status["pendingIdleStates"] as? Int != 1, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20)); status = try await fixture()
            }
            XCTAssertEqual(status["pendingIdleStates"] as? Int, 1)
            XCTAssertEqual(status["bridgeOpens"] as? Int, 0)
            state.cancel()
            switch await state.result {
            case .success: XCTFail("The cancelled request must not succeed.")
            case .failure(let error): XCTAssertEqual((error as NSError).code, NSURLErrorCancelled)
            }
            let listed = try await transport.api(["action": "list"])
            XCTAssertNotNil(listed["chats"] as? [Any])
            XCTAssertEqual(transport.route, "Wi-Fi")
            _ = try await fixture(["releaseIdleState": true])
            status = try await fixture()
            XCTAssertEqual(status["bridgeOpens"] as? Int, 0, "Cancelling a request must not send healthy LAN traffic through the tunnel.")
        } catch {
            _ = try? await fixture(["releaseIdleState": true])
            throw error
        }
    }
    @MainActor func testCancellingTunnelRequestKeepsSiblingStreamAlive() async throws {
        _ = try await fixture(["reset": true])
        var connection = try Connection.profile(await fixtureProfile())
        connection.remote?.local_url = nil
        let transport = Transport(connection)
        defer { transport.close() }
        _ = try await transport.verify()
        _ = try await fixture(["deferIdleState": true, "deferLifecycle": true])
        let state = Task { try await transport.api(["action": "state"]) }
        let listing = Task { try await transport.api(["action": "list"]) }
        defer { state.cancel(); listing.cancel() }
        do {
            var status = try await fixture()
            let deadline = ContinuousClock.now.advanced(by: .seconds(3))
            while ((status["pendingIdleStates"] as? Int != 1) || (status["pendingActions"] as? [Any])?.count != 1),
                  ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20)); status = try await fixture()
            }
            XCTAssertEqual(status["pendingIdleStates"] as? Int, 1)
            XCTAssertEqual((status["pendingActions"] as? [Any])?.count, 1)
            let opens = try XCTUnwrap(status["bridgeOpens"] as? Int)
            state.cancel()
            switch await state.result {
            case .success: XCTFail("The cancelled request must not succeed.")
            case .failure(let error): XCTAssertTrue(error is CancellationError)
            }
            _ = try await fixture(["releaseActions": true])
            let listed = try await listing.value
            XCTAssertNotNil(listed["chats"] as? [Any], "Cancelling another stream must not abort this reply.")
            _ = try await fixture(["releaseIdleState": true])
            let next = try await transport.api(["action": "state"])
            XCTAssertNotNil(next["chat"] as? String)
            status = try await fixture()
            XCTAssertEqual(status["bridgeOpens"] as? Int, opens, "Cancellation must keep the existing tunnel reusable.")
            XCTAssertEqual(status["tunnels"] as? Int, 1)
        } catch {
            _ = try? await fixture(["releaseActions": true, "releaseIdleState": true])
            throw error
        }
    }
    @MainActor func testDelayedNavigationCannotRestoreDisconnectedConversation() async throws {
        for operation in ["list", "open", "new"] {
            _ = try await fixture(["reset": true])
            let transport = try await pairedTransport(); transport.close()
            let store = ConversationStore(); await store.refresh()
            let chat = try XCTUnwrap(store.saved.chat)
            _ = try await fixture(["deferLifecycle": true])
            let navigation = Task {
                if operation == "list" { await store.history() }
                else { await store.select(operation == "open" ? chat : nil) }
            }
            var status = try await fixture()
            let deadline = Date().addingTimeInterval(3)
            while (status["pendingActions"] as? [Any])?.count != 1, Date() < deadline {
                try await Task.sleep(for: .milliseconds(20)); status = try await fixture()
            }
            XCTAssertEqual((status["pendingActions"] as? [Any])?.count, 1)
            await store.disconnect()
            _ = try await fixture(["releaseActions": true])
            await navigation.value
            XCTAssertNil(store.transport)
            XCTAssertNil(store.saved.chat)
            XCTAssertTrue(store.chats.isEmpty)
            XCTAssertNil(store.chatNext)
            XCTAssertTrue(store.notice.isEmpty, "\(operation): \(store.notice)")
            let saved = try JSONDecoder().decode(SavedConversation.self, from: Data(contentsOf: SavedConversation.url))
            XCTAssertNil(saved.chat)
        }
    }
    @MainActor func testIdleAudioInterruptionDoesNotReplaceConversationNotice() async throws {
        let store = ConversationStore()
        defer { store.transport?.close() }
        store.notice = "Keep the current conversation notice."
        store.interrupted()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(store.notice, "Keep the current conversation notice.")
        XCTAssertFalse(store.voiceOn)
        XCTAssertFalse(store.voiceStarting)
    }
    @MainActor func testOldStopReplyCannotEraseNewSessionStopReceipt() async throws {
        _ = try await fixture(["reset": true])
        let transport = try await pairedTransport(); transport.close()
        let store = ConversationStore(); await store.refresh(); store.startVoice()
        var deadline = Date().addingTimeInterval(5)
        while !store.voiceOn, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(store.voiceOn, store.notice)
        let oldReceipt = try XCTUnwrap((UserDefaults.standard.dictionary(forKey: "voiceStops") as? [String: [String: String]])?.values.first)
        _ = try await fixture(["deferLifecycle": true])
        let oldStop = Task { await store.stopVoice() }
        var status = try await fixture()
        deadline = Date().addingTimeInterval(3)
        while (status["pendingActions"] as? [Any])?.count != 1, Date() < deadline {
            try await Task.sleep(for: .milliseconds(20)); status = try await fixture()
        }
        XCTAssertEqual((status["pendingActions"] as? [Any])?.count, 1)
        store.startVoice()
        deadline = Date().addingTimeInterval(10)
        while !store.voiceOn, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(store.voiceOn, store.notice)
        let newReceipt = try XCTUnwrap((UserDefaults.standard.dictionary(forKey: "voiceStops") as? [String: [String: String]])?.values.first { $0["session"] != oldReceipt["session"] })
        XCTAssertNotEqual(newReceipt["session"], oldReceipt["session"])
        let newStop = Task { await store.stopVoice() }
        deadline = Date().addingTimeInterval(3)
        status = try await fixture()
        while (status["pendingActions"] as? [Any])?.count != 2, Date() < deadline {
            try await Task.sleep(for: .milliseconds(20)); status = try await fixture()
        }
        XCTAssertEqual((status["pendingActions"] as? [Any])?.count, 2)
        _ = try await fixture(["releaseAction": true]); await oldStop.value
        XCTAssertEqual(UserDefaults.standard.dictionary(forKey: "voiceStops") as? [String: [String: String]], [try XCTUnwrap(newReceipt["session"]): newReceipt])
        _ = try await fixture(["releaseActions": true, "failAction": true]); await newStop.value
        await store.refresh()
        try await waitForConversation(store) { UserDefaults.standard.dictionary(forKey: "voiceStops") == nil }
        status = try await fixture()
        let stops = try XCTUnwrap(status["actionRequests"] as? [[String: Any]]).filter { $0["action"] as? String == "stop" && $0["session"] as? String == newReceipt["session"] }
        XCTAssertEqual(stops.count, 2, "The newer stop receipt must survive and retry after its own failed reply")
        XCTAssertNil(UserDefaults.standard.dictionary(forKey: "voiceStops"))
        await store.disconnect()
    }
    @MainActor func testOfflineStopsForDifferentChatsSurviveRelaunch() async throws {
        _ = try await fixture(["reset": true])
        let transport = try await pairedTransport(); transport.close()
        try SavedConversation().save()
        let store = ConversationStore()
        defer { store.foreground(false); store.transport?.close() }
        await store.refresh(); store.startVoice()
        var deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while store.voiceStarting, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(store.voiceOn, store.notice)
        let first = try XCTUnwrap((UserDefaults.standard.dictionary(forKey: "voiceStops") as? [String: [String: String]])?.values.first)
        _ = try await fixture(["offline": true])
        await store.stopVoice()
        await store.select(nil)
        XCTAssertNotEqual(store.saved.chat, first["chat"])
        store.startVoice()
        deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while !store.captureRunning, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(store.captureRunning)
        XCTAssertTrue(store.voiceStarting, "The new chat stays local while the Mac is offline.")
        let receipts = try XCTUnwrap(UserDefaults.standard.dictionary(forKey: "voiceStops") as? [String: [String: String]])
        XCTAssertEqual(receipts.count, 2, "Opening another mic must retain the first failed stop.")
        let started = ContinuousClock.now
        let ended = store.endVoice()
        XCTAssertLessThan(ContinuousClock.now - started, .milliseconds(100))
        XCTAssertFalse(store.captureRunning)
        XCTAssertFalse(store.voiceStarting)
        await ended.value
        store.transport?.close()

        let relaunched = ConversationStore()
        defer { relaunched.foreground(false); relaunched.transport?.close() }
        XCTAssertEqual(UserDefaults.standard.dictionary(forKey: "voiceStops") as? [String: [String: String]], receipts)
        _ = try await fixture(["offline": false])
        await relaunched.refresh()
        deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while UserDefaults.standard.object(forKey: "voiceStops") != nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertNil(UserDefaults.standard.object(forKey: "voiceStops"))
        let status = try await fixture()
        let stops = try XCTUnwrap(status["actionRequests"] as? [[String: Any]]).filter { $0["action"] as? String == "stop" }
        XCTAssertEqual(Set(stops.compactMap { $0["session"] as? String }), Set(receipts.keys))
        XCTAssertEqual(stops.count, 2, "Each recovered receipt is sent once, including the never-ready session.")
    }
    @MainActor func testLegacyStopMigrationKeepsOriginalMacAfterPairingChanges() async throws {
        _ = try await fixture(["reset": true])
        let transport = try await pairedTransport()
        let origin = transport.connection.storageID
        transport.close()
        let oldSession = UUID().uuidString, currentSession = UUID().uuidString
        var saved = SavedConversation(); saved.origin = "previous-mac"; try saved.save()
        UserDefaults.standard.set(["chat": UUID().uuidString, "session": oldSession], forKey: "voiceStop")
        UserDefaults.standard.set([currentSession: ["chat": UUID().uuidString, "session": currentSession, "origin": origin]], forKey: "voiceStops")
        defer {
            UserDefaults.standard.removeObject(forKey: "voiceStops")
            UserDefaults.standard.removeObject(forKey: "voiceStop")
        }
        let store = ConversationStore()
        defer { store.foreground(false); store.transport?.close() }
        XCTAssertNil(UserDefaults.standard.object(forKey: "voiceStop"))
        let receipts = try XCTUnwrap(UserDefaults.standard.dictionary(forKey: "voiceStops") as? [String: [String: String]])
        XCTAssertEqual(receipts[oldSession]?["origin"], "previous-mac")
        XCTAssertEqual(receipts.count, 2)
        await store.refresh()
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while (UserDefaults.standard.dictionary(forKey: "voiceStops") as? [String: [String: String]])?[currentSession] != nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(UserDefaults.standard.dictionary(forKey: "voiceStops") as? [String: [String: String]], [oldSession: try XCTUnwrap(receipts[oldSession])])
        let status = try await fixture()
        let stops = try XCTUnwrap(status["actionRequests"] as? [[String: Any]]).filter { $0["action"] as? String == "stop" }
        XCTAssertEqual(stops.compactMap { $0["session"] as? String }, [currentSession], "A new Mac must never receive the previous Mac's stop.")
        store.transport?.close()
        let relaunched = ConversationStore()
        XCTAssertEqual((UserDefaults.standard.dictionary(forKey: "voiceStops") as? [String: [String: String]])?[oldSession], receipts[oldSession])
        relaunched.transport?.close()
    }
    @MainActor func testMissingQueuedSendPreservesPendingIDsWithoutSending() async throws {
        _ = try await fixture(["reset": true])
        let transport = try await pairedTransport(); transport.close()
        let store = ConversationStore(); await store.refresh()
        XCTAssertEqual(store.snapshot?.queuedSend, true)
        _ = try await fixture(["missingQueuedSend": true])
        store.draft = "Keep this until the Mac supports safe sends."
        await store.send()
        try await waitForConversation(store) { store.saved.outbox.first?.error?.contains("Update Hey Boss") == true && store.snapshot?.queuedSend == nil }
        let first = try XCTUnwrap(store.saved.outbox.first)
        XCTAssertNil(store.snapshot?.queuedSend)
        store.draft = "Keep this second message too."
        await store.send()
        try await waitForConversation(store) { store.saved.outbox.first?.error?.contains("Update Hey Boss") == true }
        let status = try await fixture()
        XCTAssertEqual(status["sendAttempts"] as? Int, 0)
        XCTAssertEqual(store.saved.outbox.first?.id, first.id)
        XCTAssertEqual(store.saved.outbox.count, 2)
        XCTAssertTrue(store.saved.outbox.first?.error?.contains("Update Hey Boss") == true, store.notice)
        let saved = try JSONDecoder().decode(SavedConversation.self, from: Data(contentsOf: SavedConversation.url))
        XCTAssertEqual(saved.outbox.map(\.id), store.saved.outbox.map(\.id))
        await store.removeQueued(first.id, chat: first.chat)
        XCTAssertEqual(store.saved.outbox.count, 1)
        XCTAssertNotEqual(store.saved.outbox.first?.id, first.id)
        await store.disconnect()
    }
    @MainActor func testMismatchedChatNeverReceivesPendingText() async throws {
        _ = try await fixture(["reset": true])
        let transport = try await pairedTransport(); transport.close()
        let store = ConversationStore(); await store.refresh()
        let chat = try XCTUnwrap(store.saved.chat)
        _ = try await fixture(["mismatchedChat": true])
        store.draft = "Only send this to its original conversation."
        await store.send()
        try await waitForConversation(store) { !store.notice.isEmpty || !store.connectionNotice.isEmpty }
        let status = try await fixture()
        XCTAssertEqual(status["sendAttempts"] as? Int, 0)
        XCTAssertEqual(store.saved.outbox.count, 1)
        XCTAssertEqual(store.saved.outbox.first?.chat, chat)
        XCTAssertTrue(store.saved.outbox.first?.error?.contains("Open this chat") == true || store.connectionNotice.contains("different conversation"))
        await store.disconnect()
    }
    @MainActor func testRemovingLostAcknowledgementReconcilesServerQueueBeforeLocalDeletion() async throws {
        _ = try await fixture(["reset": true, "holdQueue": true, "queuePaused": true, "lostQueued": true])
        let transport = try await pairedTransport(); transport.close()
        let store = ConversationStore(); await store.refresh()
        store.draft = "Remove the accepted message whose reply was lost."
        await store.send()
        try await waitForConversation(store) { !store.connected }
        let pending = try XCTUnwrap(store.saved.outbox.first)
        store.foreground(false)
        let relaunched = ConversationStore()
        await relaunched.removeQueued(pending.id, chat: pending.chat)
        XCTAssertEqual(relaunched.saved.outbox.first?.id, pending.id, "An offline relaunch has no fresh cancellation capabilities")
        XCTAssertEqual(relaunched.notice, "Reconnect to remove this message.")
        relaunched.transport?.close()
        await store.removeQueued(pending.id, chat: pending.chat)
        XCTAssertEqual(store.saved.outbox.first?.id, pending.id, "Offline cancellation must not silently discard an uncertain server receipt")
        _ = try await fixture(["offline": false])
        try await waitForConversation(store) {
            store.connected && !store.saved.outbox.contains { $0.id == pending.id }
                && store.snapshot?.queue?.contains { $0.id == pending.id } == true
        }
        await store.removeQueued(pending.id, chat: pending.chat)
        XCTAssertTrue(store.saved.outbox.isEmpty)
        let saved = try JSONDecoder().decode(SavedConversation.self, from: Data(contentsOf: SavedConversation.url))
        XCTAssertTrue(saved.outbox.isEmpty)
        let status = try await fixture()
        let cancellations = try XCTUnwrap(status["cancelRequests"] as? [[String: String]])
        XCTAssertEqual(cancellations, [["chat": pending.chat, "message": pending.id]])
        XCTAssertEqual((status["queued"] as? [Any])?.count, 0)
        XCTAssertEqual(status["sendAttempts"] as? Int, 2)
        XCTAssertEqual(status["receipts"] as? Int, 1)
        XCTAssertEqual(status["delivered"] as? Int, 0)
        // A delayed retry of the same receipt remains cancelled on the server.
        _ = try await store.call("send", ["chat": pending.chat, "message": pending.id, "text": pending.text])
        let finalStatus = try await fixture()
        XCTAssertEqual(finalStatus["delivered"] as? Int, 0)
        await store.disconnect()
    }
    @MainActor func testRemovalWaitsForInflightSendBeforeCancellingExactReceipt() async throws {
        _ = try await fixture(["reset": true, "holdQueue": true, "delayedSend": true])
        let transport = try await pairedTransport(); transport.close()
        let store = ConversationStore(); await store.refresh()
        store.draft = "Cancel while acknowledgement is in flight."
        let send = Task { await store.send() }
        var status = try await fixture(), deadline = Date().addingTimeInterval(3)
        while status["sendAttempts"] as? Int == 0, Date() < deadline {
            try await Task.sleep(for: .milliseconds(10)); status = try await fixture()
        }
        let pending = try XCTUnwrap(store.saved.outbox.first)
        await store.removeQueued(pending.id, chat: pending.chat)
        await send.value
        status = try await fixture()
        XCTAssertEqual(status["cancelRequests"] as? [[String: String]], [["chat": pending.chat, "message": pending.id]])
        XCTAssertEqual(status["sendAttempts"] as? Int, 1)
        XCTAssertEqual((status["queued"] as? [Any])?.count, 0)
        XCTAssertTrue(store.saved.outbox.isEmpty)
        XCTAssertTrue(store.snapshot?.queue?.isEmpty ?? true)
        await store.disconnect()
    }
    @MainActor func testResumePausedServerQueueUsesExactExistingActionAndChat() async throws {
        _ = try await fixture(["reset": true, "holdQueue": true, "queuePaused": true])
        let transport = try await pairedTransport(); transport.close()
        let store = ConversationStore(); await store.refresh()
        store.draft = "Resume this paused message."
        await store.send()
        try await waitForConversation(store) { store.saved.outbox.isEmpty }
        let chat = try XCTUnwrap(store.saved.chat)
        XCTAssertTrue(store.saved.outbox.isEmpty)
        XCTAssertEqual(store.snapshot?.queue?.count, 1)
        XCTAssertEqual(store.snapshot?.queuePaused, true)
        await store.resumeQueue()
        let status = try await fixture()
        XCTAssertEqual(status["resumeRequests"] as? [[String: String]], [["chat": chat]])
        XCTAssertEqual(status["delivered"] as? Int, 1)
        XCTAssertEqual(store.snapshot?.queuePaused, false)
        XCTAssertTrue(store.snapshot?.queue?.isEmpty ?? false)
        XCTAssertEqual(store.messages.filter { $0.text == "Resume this paused message." }.count, 1)
        XCTAssertEqual(store.snapshot?.paused, false)
        await store.disconnect()
    }
    @MainActor func testVoiceStartRejectsAnEarlierIdleSnapshot() async throws {
        _ = try await fixture(["reset": true])
        let transport = try await pairedTransport()
        transport.close()
        let store = ConversationStore()
        await store.refresh()
        XCTAssertEqual(store.voiceTitle, "Start voice")
        _ = try await fixture(["deferIdleState": true])
        let pending = Task { await store.refresh() }
        let requested = Date().addingTimeInterval(3)
        var status = try await fixture()
        while status["pendingIdleStates"] as? Int == 0, Date() < requested {
            try await Task.sleep(for: .milliseconds(20))
            status = try await fixture()
        }
        XCTAssertEqual(status["pendingIdleStates"] as? Int, 1)
        store.startVoice()
        let ready = Date().addingTimeInterval(5)
        while store.voiceStarting, Date() < ready { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(store.voiceOn, store.notice)
        XCTAssertEqual(store.voiceTitle, "Listening")
        XCTAssertEqual(store.snapshot?.muted, false)
        XCTAssertEqual(store.snapshot?.paused, false)
        _ = try await fixture(["releaseIdleState": true])
        await pending.value
        XCTAssertTrue(store.voiceOn)
        XCTAssertEqual(store.voiceTitle, "Listening")
        await store.disconnect()
    }
    @MainActor func testOfflineRelaunchKeepsConfirmedTranscriptAndQuietlyQueuesMessages() async throws {
        _ = try await fixture(["reset": true])
        let transport = try await pairedTransport()
        transport.close()
        let store = ConversationStore()
        await store.refresh()
        store.draft = "This confirmed message survives an offline launch."
        await store.send()
        try await waitForConversation(store) { store.saved.outbox.isEmpty }
        XCTAssertTrue(store.saved.outbox.isEmpty)
        let chat = try XCTUnwrap(store.saved.chat)
        XCTAssertTrue(store.messages.contains { $0.text == "This confirmed message survives an offline launch." })
        store.foreground(false)
        store.transport?.close()
        _ = try await fixture(["offline": true])
        let relaunched = ConversationStore()
        XCTAssertEqual(relaunched.saved.chat, chat)
        XCTAssertTrue(relaunched.messages.contains { $0.text == "This confirmed message survives an offline launch." })
        await relaunched.refresh()
        XCTAssertFalse(relaunched.connected)
        XCTAssertTrue(relaunched.notice.isEmpty, relaunched.notice)
        relaunched.draft = "Send when the connection returns."
        await relaunched.send()
        XCTAssertEqual(relaunched.saved.outbox.count, 1)
        XCTAssertEqual(relaunched.saved.outbox.first?.chat, chat)
        XCTAssertTrue(relaunched.notice.isEmpty, relaunched.notice)
        XCTAssertTrue(relaunched.messages.contains { $0.text == "This confirmed message survives an offline launch." })
        _ = try await fixture(["offline": false])
        try await waitForConversation(relaunched) { relaunched.saved.outbox.isEmpty }
        XCTAssertTrue(relaunched.saved.outbox.isEmpty)
        XCTAssertEqual(relaunched.messages.filter { $0.text == "Send when the connection returns." }.count, 1)
        await relaunched.select(nil)
        XCTAssertNotEqual(relaunched.saved.chat, chat)
        XCTAssertTrue(relaunched.messages.isEmpty)
        relaunched.foreground(false)
        let saved = try JSONDecoder().decode(SavedConversation.self, from: Data(contentsOf: SavedConversation.url))
        XCTAssertTrue(saved.messages?.isEmpty ?? true)
        await relaunched.disconnect()
    }
    func testSavedConversationBeforeTranscriptCachingStillDecodes() throws {
        let saved = try JSONDecoder().decode(SavedConversation.self, from: Data(#"{"origin":"https://localhost:4788","chat":"old-chat","drafts":{"old-chat":"Keep my draft"},"outbox":[]}"#.utf8))
        XCTAssertEqual(saved.drafts["old-chat"], "Keep my draft")
        XCTAssertNil(saved.messages)
    }
    @MainActor func testMaximumSlashHeavyMicrophonePacketFitsHTTPBodyLimit() async throws {
        for remote in [false, true] {
            _ = try await fixture(["reset": true])
            var connection = try Connection.profile(await fixtureProfile())
            if remote { connection.remote?.local_url = nil }
            let transport = Transport(connection)
            defer { transport.close() }
            let state = try await transport.api(["action": "state"])
            let chat = try XCTUnwrap(state["chat"] as? String), session = UUID().uuidString
            let ready = try await transport.api(["action": "start", "chat": chat, "session": session, "duplex": true])
            let maximum = try XCTUnwrap(ready["inputBytes"] as? Int)
            XCTAssertEqual(maximum, 131072)
            // Escaping the base64 slashes would exceed the fixture's 256 KiB HTTP cap.
            let pcm = Data(repeating: 0xff, count: maximum)
            let reply = try await transport.api(["action": "exchange", "chat": chat, "session": session,
                "input": 1, "pcm": pcm.base64EncodedString(), "generation": 1, "played": 0, "received": 0])
            XCTAssertEqual(reply["input"] as? Int, 1)
            XCTAssertEqual(transport.route, remote ? "Private tunnel" : "Wi-Fi")
            let status = try await fixture()
            XCTAssertEqual(status["inputBytes"] as? Int, maximum)
            XCTAssertEqual(status["maxInputPacket"] as? Int, maximum)
            let received = try XCTUnwrap(status["firstInput"] as? String)
            XCTAssertEqual(Data(base64Encoded: received), pcm)
            _ = try await transport.api(["action": "stop", "chat": chat, "session": session])
        }
    }
    @MainActor func testNegotiatedPacketsDrainBacklogOverSlowConnectionWithoutDuplicateAudio() async throws {
        _ = try await fixture(["reset": true, "slowInput": true, "lostInput": true])
        let transport = try await pairedTransport()
        defer { transport.close() }
        let state = try await transport.api(["action": "state"])
        let chat = try XCTUnwrap(state["chat"] as? String), session = UUID().uuidString
        let ready = try await transport.api(["action": "start", "chat": chat, "session": session, "duplex": true])
        let maximum = try XCTUnwrap(ready["inputBytes"] as? Int)
        XCTAssertEqual(maximum, 131072)
        let capture = MicrophoneBuffer()
        var captured = Data(repeating: 1, count: 192000), delivered = Data()
        capture.append(captured)
        // Keep producing 16 kHz mic/reference PCM16 pairs during each real 350 ms exchange.
        let recording = Task {
            var value: UInt8 = 2
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(20)) } catch { return }
                let bytes = Data(repeating: value, count: 1280)
                captured.append(bytes); capture.append(bytes); value &+= 1
            }
        }
        defer { recording.cancel() }
        var accepted = 0
        let started = Date()
        for _ in 0..<24 {
            let packet = try capture.take(maxBytes: maximum)
            do {
                let reply = try await transport.api(["action": "exchange", "chat": chat, "session": session,
                    "input": packet.1, "pcm": packet.0.base64EncodedString(), "generation": 1, "played": 0, "received": 0])
                let acknowledgement = try XCTUnwrap(reply["input"] as? Int)
                try capture.acknowledge(acknowledgement)
                if acknowledgement == packet.1 { delivered.append(packet.0); accepted += 1 }
            } catch {
                let retry = try capture.take(maxBytes: maximum)
                XCTAssertEqual(retry.0, packet.0)
                XCTAssertEqual(retry.1, packet.1)
            }
            if capture.queuedBytes <= 32000 { break }
        }
        recording.cancel(); await recording.value
        XCTAssertLessThanOrEqual(capture.queuedBytes, 32000, "Capture must catch up despite RTT exceeding the old 240 ms packet duration")
        XCTAssertLessThan(Date().timeIntervalSince(started), 9)
        let tail = try capture.take(maxBytes: maximum)
        if !tail.0.isEmpty {
            let reply = try await transport.api(["action": "exchange", "chat": chat, "session": session,
                "input": tail.1, "pcm": tail.0.base64EncodedString(), "generation": 1, "played": 0, "received": 0])
            try capture.acknowledge(try XCTUnwrap(reply["input"] as? Int))
            delivered.append(tail.0); accepted += 1
        }
        XCTAssertEqual(delivered, captured)
        XCTAssertTrue(try capture.take(maxBytes: maximum).0.isEmpty)
        let status = try await fixture()
        XCTAssertEqual(status["inputBytes"] as? Int, captured.count)
        XCTAssertEqual(status["inputAccepted"] as? Int, accepted)
        XCTAssertEqual(status["inputRetries"] as? Int, 1)
        XCTAssertEqual(status["inputMismatches"] as? Int, 0)
        print(String(format: "350 ms RTT recovered three-second audio backlog in %.3fs without dropping or duplicating %d bytes", Date().timeIntervalSince(started), captured.count))
        _ = try await transport.api(["action": "stop", "chat": chat, "session": session])
        _ = try await fixture(["reset": true])
    }
    @MainActor func testPendingMicrophoneReceiptPacesRetriesWithCaptureBacklog() async throws {
        _ = try await fixture(["reset": true])
        let profile = try await fixtureProfile()
        let store = ConversationStore()
        await store.disconnect()
        await store.connect(profile)
        store.foreground(false)
        do {
            store.startVoice()
            var deadline = ContinuousClock.now.advanced(by: .seconds(5))
            var status = try await fixture()
            while (!store.voiceOn || (status["inputBytes"] as? Int ?? 0) == 0), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20)); status = try await fixture()
            }
            XCTAssertTrue(store.voiceOn, store.notice)
            let session = try XCTUnwrap(status["session"] as? String)
            // Inspect existing capture, without changing it or injecting microphone samples.
            let audio = try XCTUnwrap(Mirror(reflecting: store).children.first { $0.label == "_audio" }?.value as? VoiceAudio)
            _ = try await fixture(["offline": true])
            deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while audio.microphone.queuedBytes < 65536, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertGreaterThanOrEqual(audio.microphone.queuedBytes, 65536, "Actual capture must build the backlog before measuring retries.")

            status = try await fixture(["offline": false, "blockedInput": true])
            let retriesBefore = status["inputRetries"] as? Int ?? 0
            // Allow the transport's five-second LAN probe to finish before timing fast retries.
            deadline = ContinuousClock.now.advanced(by: .seconds(7))
            repeat {
                try await Task.sleep(for: .milliseconds(20)); status = try await fixture()
            } while ((status["inputRetries"] as? Int ?? 0) == retriesBefore || store.transport?.route != "Wi-Fi") && ContinuousClock.now < deadline
            XCTAssertGreaterThan(status["inputRetries"] as? Int ?? 0, retriesBefore)
            XCTAssertEqual(store.transport?.route, "Wi-Fi", "Measure backpressure on the actual recovered LAN route, not the slower tunnel.")
            XCTAssertGreaterThanOrEqual(audio.microphone.queuedBytes, 32768)
            let blockedBytes = try XCTUnwrap(status["inputBytes"] as? Int)
            let blockedReceipt = try XCTUnwrap(status["inputAccepted"] as? Int)
            let pending = try XCTUnwrap((status["playbackRequests"] as? [[String: Int]])?.last?["input"])
            XCTAssertGreaterThan(pending, blockedReceipt)
            let baselineRetries = try XCTUnwrap(status["inputRetries"] as? Int)
            let started = ContinuousClock.now
            try await Task.sleep(for: .milliseconds(400))
            status = try await fixture()
            let elapsed = started.duration(to: ContinuousClock.now).components
            let seconds = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
            let retries = (status["inputRetries"] as? Int ?? 0) - baselineRetries
            XCTAssertLessThanOrEqual(retries, Int(ceil(seconds / 0.065)) + 4,
                                     "A full detector pipe must not cause unpaced retries of the same PCM packet.")
            XCTAssertEqual(status["inputBytes"] as? Int, blockedBytes)
            XCTAssertEqual(status["inputAccepted"] as? Int, blockedReceipt)
            XCTAssertEqual(status["inputMismatches"] as? Int, 0)
            print("Blocked microphone receipt: \(retries) retries in \(seconds) seconds.")

            _ = try await fixture(["blockedInput": false])
            deadline = ContinuousClock.now.advanced(by: .seconds(4))
            repeat {
                try await Task.sleep(for: .milliseconds(20)); status = try await fixture()
            } while ((status["inputAccepted"] as? Int ?? 0) < pending || audio.microphone.queuedBytes >= 32768) && ContinuousClock.now < deadline
            XCTAssertGreaterThanOrEqual(status["inputAccepted"] as? Int ?? 0, pending)
            XCTAssertGreaterThan(status["inputBytes"] as? Int ?? 0, blockedBytes)
            XCTAssertLessThan(audio.microphone.queuedBytes, 32768, "Fully accepted packets must still drain the backlog promptly.")
            XCTAssertEqual(status["session"] as? String, session)
            XCTAssertEqual(status["inputMismatches"] as? Int, 0)
            XCTAssertTrue(store.voiceOn, store.notice)
        } catch {
            _ = try? await fixture(["offline": false, "blockedInput": false])
            await store.disconnect()
            throw error
        }
        await store.disconnect()
    }

    @MainActor func testAcceptedMicrophonePacketRetriesAcrossRouteWithoutDuplication() async throws {
        _ = try await fixture(["reset": true])
        let transport = try await pairedTransport()
        defer { transport.close() }
        let state = try await transport.api(["action": "state"])
        let chat = try XCTUnwrap(state["chat"] as? String), session = UUID().uuidString
        let ready = try await transport.api(["action": "start", "chat": chat, "session": session, "duplex": false])
        XCTAssertEqual(ready["inputAcknowledged"] as? Bool, true)
        let capture = MicrophoneBuffer()
        capture.append(Data(repeating: 1, count: 1024))
        let first = try capture.take()
        _ = try await fixture(["leaveAfterInput": true])
        let fields: [String: Any] = ["action": "exchange", "chat": chat, "session": session,
            "input": first.1, "pcm": first.0.base64EncodedString(), "generation": 1, "played": 0, "received": 0]
        do { _ = try await transport.api(fields); XCTFail("Expected the accepted packet's reply to be lost") }
        catch { }
        capture.append(Data(repeating: 2, count: 2048))
        let retained = try capture.take()
        XCTAssertEqual(retained.1, first.1)
        XCTAssertEqual(retained.0, first.0)
        let retry = try await transport.api(fields)
        try capture.acknowledge(try XCTUnwrap(retry["input"] as? Int))
        let next = try capture.take()
        XCTAssertEqual(next.1, 2)
        let response = try await transport.api(["action": "exchange", "chat": chat, "session": session,
            "input": next.1, "pcm": next.0.base64EncodedString(), "generation": 1, "played": 0, "received": 0])
        try capture.acknowledge(try XCTUnwrap(response["input"] as? Int))
        let status = try await fixture()
        XCTAssertEqual(transport.route, "Private tunnel")
        XCTAssertEqual(status["inputAccepted"] as? Int, 2)
        XCTAssertEqual(status["inputBytes"] as? Int, 3072)
        XCTAssertEqual(status["inputRetries"] as? Int, 1)
        XCTAssertEqual(status["inputMismatches"] as? Int, 0)
        XCTAssertTrue(try capture.take().0.isEmpty)
        _ = try await transport.api(["action": "stop", "chat": chat, "session": session])
        _ = try await fixture(["reset": true])
    }
    @MainActor func testVoiceLifecycleKeepsMainActorResponsive() async throws {
        _ = try await fixture(["reset": true])
        let transport = try await pairedTransport(); transport.close()
        let store = ConversationStore()
        await store.refresh()
        @MainActor final class Measurement {
            var phase = "start", ticks = 0
            var maximumGaps = [String: Double]()
        }
        let measurement = Measurement()
        let heartbeat = Task { @MainActor in
            var previous = ContinuousClock.now
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(10)) } catch { return }
                let now = ContinuousClock.now
                let elapsed = previous.duration(to: now).components
                let seconds = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
                measurement.maximumGaps[measurement.phase] = max(measurement.maximumGaps[measurement.phase] ?? 0, seconds)
                previous = now; measurement.ticks += 1
            }
        }
        defer { heartbeat.cancel() }
        do {
            // Arm the heartbeat before real hardware startup can occupy the main actor.
            while measurement.ticks == 0 { try await Task.sleep(for: .milliseconds(10)) }
            store.startVoice()
            var deadline = ContinuousClock.now.advanced(by: .seconds(15))
            while !store.voiceOn, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertTrue(store.voiceOn, store.notice)
            try await Task.sleep(for: .milliseconds(20))
            measurement.phase = "capture"
            try await Task.sleep(for: .milliseconds(20))
            var status = try await fixture()
            deadline = ContinuousClock.now.advanced(by: .seconds(15))
            while ((status["inputBytes"] as? Int ?? 0) == 0 ||
                   ((status["playbackRequests"] as? [[String: Int]])?.last?["played"] ?? 0) == 0), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20)); status = try await fixture()
            }
            XCTAssertGreaterThan(status["inputBytes"] as? Int ?? 0, 0, "The test requires actual microphone capture.")
            XCTAssertGreaterThan((status["playbackRequests"] as? [[String: Int]])?.last?["played"] ?? 0, 0,
                                 "The test requires real playback progress.")
            measurement.phase = "stop"
            let beforeStop = measurement.ticks
            await store.stopVoice()
            // Let the heartbeat observe the final synchronous stop before cancelling it.
            while measurement.ticks == beforeStop { try await Task.sleep(for: .milliseconds(10)) }
            heartbeat.cancel()
            status = try await fixture()
            XCTAssertFalse(store.voiceOn)
            XCTAssertTrue(status["session"] is NSNull)
            await store.disconnect()
        } catch {
            heartbeat.cancel()
            await store.disconnect()
            _ = try? await fixture(["reset": true])
            throw error
        }
        _ = try await fixture(["reset": true])
        for measuredPhase in ["start", "capture", "stop"] {
            let gap = try XCTUnwrap(measurement.maximumGaps[measuredPhase])
            print(String(format: "Voice %@ main-actor maximum heartbeat gap: %.3f ms", measuredPhase, gap * 1000))
            XCTAssertLessThan(gap, 0.250, "Voice \(measuredPhase) must not block the main actor.")
        }
    }

    @MainActor func testVoiceRequiresAcknowledgedInputSupport() async throws {
        _ = try await fixture(["reset": true, "noInputAcknowledgements": true])
        let transport = try await pairedTransport()
        transport.close()
        let store = ConversationStore()
        await store.refresh(); store.startVoice()
        // Simulator audio start and stop can each block while its host device reconfigures.
        let deadline = Date().addingTimeInterval(10)
        while (store.voiceStarting || store.notice.isEmpty), Date() < deadline { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertFalse(store.voiceOn)
        XCTAssertFalse(store.voiceStarting)
        XCTAssertTrue(store.saved.outbox.first?.error?.contains("Update Hey Boss") == true, store.notice)
        let state = try await fixture()
        XCTAssertTrue(state["session"] is NSNull)
        await store.disconnect()
        _ = try await fixture(["reset": true])
    }
    @MainActor func testVoiceRequiresDuplexEchoCancellationSupport() async throws {
        _ = try await fixture(["reset": true, "noDuplex": true])
        let transport = try await pairedTransport()
        transport.close()
        let store = ConversationStore()
        await store.refresh(); store.startVoice()
        let deadline = Date().addingTimeInterval(5)
        while (store.voiceStarting || store.notice.isEmpty), Date() < deadline { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertFalse(store.voiceOn)
        XCTAssertFalse(store.voiceStarting)
        XCTAssertTrue(store.saved.outbox.first?.error?.contains("Update Hey Boss") == true, store.notice)
        let state = try await fixture()
        XCTAssertTrue(state["session"] is NSNull)
        await store.disconnect()
        _ = try await fixture(["reset": true])
    }
    @MainActor func testSilentLocalLossUsesVoiceTimeoutThenRemote() async throws {
        _ = try await fixture(["reset": true])
        let transport = try await pairedTransport()
        defer { transport.close() }
        let state = try await transport.api(["action": "state"])
        let chat = try XCTUnwrap(state["chat"] as? String), session = UUID().uuidString
        _ = try await transport.api(["action": "start", "chat": chat, "session": session])
        _ = try await fixture(["localHang": true])
        let start = Date()
        do {
            _ = try await transport.api(["action": "exchange", "chat": chat, "session": session, "generation": 1, "played": 0, "received": 0])
            XCTFail("A silent local endpoint should time out instead of replaying the exchange remotely")
        } catch { XCTAssertEqual((error as NSError).code, NSURLErrorTimedOut) }
        let timeout = Date().timeIntervalSince(start)
        XCTAssertLessThan(timeout, 3, "Voice must not wait for the old six-second direct timeout")
        _ = try await transport.api(["action": "exchange", "chat": chat, "session": session, "generation": 1, "played": 0, "received": 0])
        XCTAssertEqual(transport.route, "Private tunnel")
        print(String(format: "Silent local voice timeout %.3fs; fresh remote exchange completed by %.3fs", timeout, Date().timeIntervalSince(start)))
        _ = try await fixture(["reset": true])
    }
    @MainActor func testVoiceHandsOffFromLocalFailureAndClosesTunnelAtHome() async throws {
        _ = try await fixture(["reset": true])
        let transport = try await pairedTransport()
        transport.close()
        let pairingOpens = try await fixture()["bridgeOpens"] as? Int
        _ = try await fixture(["reset": true])
        let store = ConversationStore()
        do {
            await store.refresh(); store.startPolling(); store.startVoice()
            let ready = Date().addingTimeInterval(5)
            while !store.voiceOn, Date() < ready { try await Task.sleep(for: .milliseconds(50)) }
            XCTAssertTrue(store.voiceOn, store.notice)
            var home = try await fixture()
            let audioDeadline = Date().addingTimeInterval(3)
            while ((home["played"] as? Int ?? 0) == 0 || (home["inputBytes"] as? Int ?? 0) == 0), Date() < audioDeadline {
                try await Task.sleep(for: .milliseconds(100))
                home = try await fixture()
            }
            XCTAssertGreaterThan(home["played"] as? Int ?? 0, 0, "The speaker must acknowledge actual playback")
            XCTAssertGreaterThan(home["inputBytes"] as? Int ?? 0, 0, "The microphone must deliver captured frames")
            XCTAssertEqual(home["tunnels"] as? Int, 0)
            XCTAssertEqual(home["bridgeOpens"] as? Int, pairingOpens, "Home voice must not reopen the tunnel after pairing verification")
            let session = try XCTUnwrap(home["session"] as? String)

            _ = try await fixture(["leaveAfterSend": true])
            let leaving = Date()
            store.draft = "Keep this message when Wi-Fi drops."
            await store.send()
            try await waitForConversation(store) { store.saved.outbox.isEmpty }
            let remoteDeadline = Date().addingTimeInterval(5)
            while (store.transport?.route != "Private tunnel" || store.reconnecting || !store.saved.outbox.isEmpty), Date() < remoteDeadline {
                try await Task.sleep(for: .milliseconds(50))
            }
            let handoff = Date().timeIntervalSince(leaving)
            let away = try await fixture()
            XCTAssertEqual(away["localDown"] as? Bool, true)
            XCTAssertEqual(away["tunnels"] as? Int, 1)
            XCTAssertEqual(away["session"] as? String, session)
            XCTAssertEqual(away["receipts"] as? Int, 1)
            XCTAssertEqual(away["sendAttempts"] as? Int, 2)
            XCTAssertTrue(store.voiceOn, store.notice)
            XCTAssertFalse(store.reconnecting)
            XCTAssertTrue(store.saved.outbox.isEmpty)
            XCTAssertTrue(store.notice.isEmpty, store.notice)

            _ = try await fixture(["lostInput": true, "partialInput": true])
            let retryDeadline = Date().addingTimeInterval(3)
            var retried = try await fixture()
            while ((retried["inputRetries"] as? Int ?? 0) == 0 || store.reconnecting), Date() < retryDeadline {
                try await Task.sleep(for: .milliseconds(100))
                retried = try await fixture()
            }
            XCTAssertGreaterThan(retried["inputRetries"] as? Int ?? 0, 0)
            XCTAssertEqual(retried["inputMismatches"] as? Int, 0)
            XCTAssertTrue(store.voiceOn, store.notice)

            _ = try await fixture(["localDown": false])
            let returning = Date()
            var restored = try await fixture()
            while (store.transport?.route != "Wi-Fi" || restored["tunnels"] as? Int != 0), Date().timeIntervalSince(returning) < 7 {
                try await Task.sleep(for: .milliseconds(100))
                restored = try await fixture()
                XCTAssertTrue(store.voiceOn, store.notice)
            }
            XCTAssertEqual(store.transport?.route, "Wi-Fi")
            XCTAssertEqual(restored["tunnels"] as? Int, 0)
            XCTAssertEqual(restored["session"] as? String, session)
            XCTAssertEqual(restored["receipts"] as? Int, 1)
            XCTAssertGreaterThan(restored["played"] as? Int ?? 0, home["played"] as? Int ?? 0)
            XCTAssertGreaterThan(restored["inputAccepted"] as? Int ?? 0, home["inputAccepted"] as? Int ?? 0)
            XCTAssertEqual(restored["inputMismatches"] as? Int, 0)
            print(String(format: "Live voice handoff: leave %.3fs, return %.3fs (actual HTTPS failure; no network-interface notification)", handoff, Date().timeIntervalSince(returning)))
        } catch {
            await store.disconnect()
            throw error
        }
        await store.disconnect()
    }
    @MainActor func testConcurrentTunnelRequestsKeepRepliesSeparate() async throws {
        let transport = try await pairedTransport()
        defer { transport.close() }
        let tunnel = try NativeTunnel(connection: transport.connection)
        defer { tunnel.close() }
        for batch in 0..<4 {
            async let first = tunnel.request(body: JSONSerialization.data(withJSONObject: ["action": "state", "probe": "first-\(batch)"]))
            async let second = tunnel.request(body: JSONSerialization.data(withJSONObject: ["action": "state", "probe": "second-\(batch)"]))
            async let third = tunnel.request(body: JSONSerialization.data(withJSONObject: ["action": "state", "probe": "third-\(batch)"]))
            let replies = try await [first, second, third]
            for (index, prefix) in ["first", "second", "third"].enumerated() {
                XCTAssertEqual(replies[index].0, 200)
                let value = try XCTUnwrap(JSONSerialization.jsonObject(with: replies[index].1) as? [String: Any])
                XCTAssertEqual(value["probe"] as? String, "\(prefix)-\(batch)")
            }
        }
    }
    @MainActor func testQuietPooledTunnelResumesAuthenticatedStateAndConcurrentRequests() async throws {
        _ = try await fixture(["reset": true])
        let connection = try Connection.profile(await fixtureProfile())
        let tunnel = try NativeTunnel(connection: connection)
        defer { tunnel.close() }
        func check(_ response: (Int, Data), probe: String) throws {
            XCTAssertEqual(response.0, 200)
            let value = try XCTUnwrap(JSONSerialization.jsonObject(with: response.1) as? [String: Any])
            XCTAssertEqual(value["status"] as? String, "ok")
            XCTAssertEqual(value["chat"] as? String, "11111111-1111-4111-8111-111111111111")
            XCTAssertEqual(value["probe"] as? String, probe)
        }
        try check(await tunnel.request(body: JSONSerialization.data(withJSONObject: ["action": "state", "probe": "warm"])), probe: "warm")
        let initial = try await fixture()
        XCTAssertEqual(initial["tunnels"] as? Int, 1)
        let bridgeOpens = try XCTUnwrap(initial["bridgeOpens"] as? Int)
        // Cross the shared core's 20-second TCP keepalive deadline with a pooled
        // authenticated TLS stream, without app polling or an active voice session.
        try await Task.sleep(for: .seconds(26))

        let resumed = Date()
        try check(await tunnel.request(body: JSONSerialization.data(withJSONObject: ["action": "state", "probe": "after-quiet"])), probe: "after-quiet")
        let resumeSeconds = Date().timeIntervalSince(resumed)
        XCTAssertLessThan(resumeSeconds, 1, "The first request after idle must wake the tunnel promptly.")
        let burstStarted = Date()
        async let first = tunnel.request(body: JSONSerialization.data(withJSONObject: ["action": "state", "probe": "burst-first"]))
        async let second = tunnel.request(body: JSONSerialization.data(withJSONObject: ["action": "state", "probe": "burst-second"]))
        async let third = tunnel.request(body: JSONSerialization.data(withJSONObject: ["action": "state", "probe": "burst-third"]))
        let replies = try await [first, second, third]
        let burstSeconds = Date().timeIntervalSince(burstStarted)
        for (index, probe) in ["burst-first", "burst-second", "burst-third"].enumerated() {
            try check(replies[index], probe: probe)
        }
        XCTAssertLessThan(burstSeconds, 1, "Concurrent requests must still make independent progress after idle.")
        let status = try await fixture()
        XCTAssertEqual(status["tunnels"] as? Int, 1)
        XCTAssertEqual(status["bridgeOpens"] as? Int, bridgeOpens, "Idle recovery must reuse the authenticated tunnel.")
        XCTAssertTrue(status["session"] is NSNull)
    }
    @MainActor func testTunnelDoesNotReplayAnUncertainPost() async throws {
        var control = URLRequest(url: URL(string: "http://127.0.0.1:4787/control")!)
        control.httpMethod = "POST"
        control.httpBody = try JSONSerialization.data(withJSONObject: ["reset": true, "lost": true])
        _ = try await URLSession.shared.data(for: control)
        let transport = try await pairedTransport()
        defer { transport.close() }
        let state = try await transport.api(["action": "state"])
        let chat = try XCTUnwrap(state["chat"] as? String)
        let tunnel = try NativeTunnel(connection: transport.connection)
        defer { tunnel.close() }
        let body = try JSONSerialization.data(withJSONObject: ["action": "send", "chat": chat, "message": UUID().uuidString, "text": "Apply exactly once."])
        let response = try await tunnel.request(body: body)
        // The peer returns 502 when the fixture applies a send then drops its reply.
        // A hidden retry would instead succeed and return 200.
        XCTAssertEqual(response.0, 502)
        control.httpBody = Data("{}".utf8)
        let (data, _) = try await URLSession.shared.data(for: control)
        let status = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(status["receipts"] as? Int, 1)
    }
    func testHTTPReuseRequiresCompleteUnambiguousFraming() throws {
        XCTAssertEqual(try HTTPReply.parse(Data("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n".utf8))?.2, true)
        XCTAssertEqual(try HTTPReply.parse(Data("HTTP/1.0 200 OK\r\nContent-Length: 0\r\n\r\n".utf8))?.2, false)
        XCTAssertEqual(try HTTPReply.parse(Data("HTTP/1.0 200 OK\r\nConnection: keep-alive\r\nContent-Length: 0\r\n\r\n".utf8))?.2, true)
        XCTAssertEqual(try HTTPReply.parse(Data("HTTP/1.1 200 OK\r\nConnection: keep-alive, Close\r\nContent-Length: 0\r\n\r\n".utf8))?.2, false)
        for response in [
            "HTTP/1.1 200 OK\r\nContent-Length: 1\r\n\r\nxx",
            "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\nextra"
        ] { XCTAssertThrowsError(try HTTPReply.parse(Data(response.utf8))) }
    }
    @MainActor func testBackgroundFlushesLatestDraftBeforeDebounce() throws {
        let store = ConversationStore()
        defer { store.transport?.close() }
        store.saved = SavedConversation(origin: "https://localhost:4788", chat: "draft-chat")
        store.draft = "First"
        store.draft = "Latest text"
        store.foreground(false)
        let saved = try JSONDecoder().decode(SavedConversation.self, from: Data(contentsOf: SavedConversation.url))
        XCTAssertEqual(saved.drafts["draft-chat"], "Latest text")
    }
    @MainActor func testLocalAndTunnelVoiceExchangeLatency() async throws {
        let transport = try await pairedTransport()
        defer { transport.close() }
        let tunnel = try NativeTunnel(connection: transport.connection)
        defer { tunnel.close() }
        let session = UUID().uuidString
        let state = try await transport.api(["action": "state"])
        let chat = try XCTUnwrap(state["chat"] as? String)
        _ = try await transport.api(["action": "start", "chat": chat, "session": session, "duplex": false])
        var received = 0, input = 0
        for remote in [false, true] {
            var samples: [Double] = []
            for _ in 0..<20 {
                input += 1
                let fields: [String: Any] = ["action": "exchange", "chat": chat, "session": session,
                    "generation": 1, "played": received, "received": received,
                    "input": input, "pcm": Data(repeating: 0, count: 2080).base64EncodedString()]
                let start = ContinuousClock.now
                let response: [String: Any]
                if remote {
                    let reply = try await tunnel.request(body: JSONSerialization.data(withJSONObject: fields))
                    XCTAssertEqual(reply.0, 200)
                    response = try XCTUnwrap(JSONSerialization.jsonObject(with: reply.1) as? [String: Any])
                } else { response = try await transport.api(fields) }
                let elapsed = start.duration(to: .now).components
                samples.append(Double(elapsed.seconds) * 1000 + Double(elapsed.attoseconds) / 1e15)
                XCTAssertEqual(response["status"] as? String, "ok")
                received += Data(base64Encoded: try XCTUnwrap(response["pcm"] as? String))!.count / 2
            }
            let first = samples[0]
            samples.sort()
            let result = String(format: "%@ voice exchange: first %.1f ms, median %.1f ms, p95 %.1f ms (20 requests, local fixture)", remote ? "WireGuard/TLS/WSS" : "Wi-Fi HTTPS", first, samples[10], samples[18])
            print(result)
            let attachment = XCTAttachment(string: result)
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        _ = try await transport.api(["action": "stop", "chat": chat, "session": session])
    }
    @MainActor func testPlaybackWindowKeepsLegacyLimitAndCapsNegotiatedReserve() async throws {
        _ = try await fixture(["reset": true])
        let transport = try await pairedTransport()
        defer { transport.close() }
        let state = try await transport.api(["action": "state"])
        let chat = try XCTUnwrap(state["chat"] as? String), session = UUID().uuidString
        _ = try await transport.api(["action": "start", "chat": chat, "session": session])
        func frames(_ received: Int, _ played: Int, _ window: Int?) async throws -> Int {
            var fields: [String: Any] = ["action": "exchange", "chat": chat, "session": session,
                "generation": 1, "played": played, "received": received]
            fields["playbackMilliseconds"] = window
            let reply = try await transport.api(fields)
            XCTAssertEqual(reply["offset"] as? Int, received)
            return try XCTUnwrap(Data(base64Encoded: try XCTUnwrap(reply["pcm"] as? String))).count / 2
        }
        let first = try await frames(0, 0, 1500)
        let legacy = try await frames(first, 0, nil)
        let second = try await frames(first, 0, 1500)
        let capped = try await frames(first + second, 0, Int.max)
        let full = try await frames(first + second + capped, 0, 3000)
        let advanced = try await frames(first + second + capped, 4800, 3000)
        XCTAssertEqual(first, 12000, "A 1500 ms window retains the legacy 500 ms first packet")
        XCTAssertEqual(legacy, 0, "Clients without negotiation retain their 500 ms window")
        XCTAssertEqual(second, 24000, "Later packets fill the negotiated reserve")
        XCTAssertEqual(capped, 36000, "Larger requests remain bounded by the three-second reserve")
        XCTAssertEqual(full, 0, "Receiving does not acknowledge hearing")
        XCTAssertEqual(advanced, 4800, "Only played frames make room for more output")
        let status = try await fixture()
        XCTAssertEqual(status["maxPlaybackLead"] as? Int, 72000)
        _ = try await transport.api(["action": "stop", "chat": chat, "session": session])
    }
    @MainActor func testNativePlaybackReserveAndRetryUseCurrentHeardPositions() async throws {
        _ = try await fixture(["reset": true])
        let transport = try await pairedTransport(); transport.close()
        let store = ConversationStore(); await store.refresh(); store.startVoice()
        var deadline = Date().addingTimeInterval(5), status = try await fixture()
        while (!store.voiceOn || (status["played"] as? Int ?? 0) == 0), Date() < deadline {
            try await Task.sleep(for: .milliseconds(20)); status = try await fixture()
        }
        XCTAssertTrue(store.voiceOn, store.notice)
        XCTAssertGreaterThan(status["played"] as? Int ?? 0, 0)
        XCTAssertGreaterThan(status["maxPlaybackLead"] as? Int ?? 0, 12000, "Native playback must build a reserve beyond the legacy half second")
        _ = try await fixture(["lostInput": true])
        deadline = Date().addingTimeInterval(3)
        repeat {
            try await Task.sleep(for: .milliseconds(20)); status = try await fixture()
        } while ((status["inputRetries"] as? Int ?? 0) == 0 || store.reconnecting) && Date() < deadline
        let requests = try XCTUnwrap(status["playbackRequests"] as? [[String: Int]])
        let retryIndex = try XCTUnwrap(requests.indices.dropFirst().first { index in
            requests[index]["input"] != 0 && requests[..<index].contains { $0["input"] == requests[index]["input"] }
        })
        let retried = requests[retryIndex]
        let original = try XCTUnwrap(requests[..<retryIndex].first { $0["input"] == retried["input"] })
        XCTAssertEqual(retried["generation"], original["generation"])
        XCTAssertGreaterThanOrEqual(retried["played"] ?? -1, original["played"] ?? 0)
        XCTAssertEqual(retried["received"], original["received"], "A lost reply must not discard output that was already buffered")
        XCTAssertGreaterThan(retried["received"] ?? 0, retried["played"] ?? 0, "The playback reserve should survive a brief retry")
        for request in requests {
            XCTAssertEqual(request["window"], 3000)
            XCTAssertGreaterThanOrEqual(request["received"] ?? -1, request["played"] ?? 0)
            XCTAssertLessThanOrEqual((request["received"] ?? 0) - (request["played"] ?? 0), 72000)
        }
        XCTAssertLessThanOrEqual(status["maxPlaybackLead"] as? Int ?? Int.max, 72000)
        XCTAssertEqual(status["inputMismatches"] as? Int, 0)
        XCTAssertTrue(store.voiceOn, store.notice)
        XCTAssertFalse(store.reconnecting)
        await store.disconnect()
    }
    @MainActor func testMuteFeedbackDoesNotWaitForNetworkOrRegressOnPoll() async throws {
        var control = URLRequest(url: URL(string: "http://127.0.0.1:4787/control")!)
        control.httpMethod = "POST"
        control.httpBody = try JSONSerialization.data(withJSONObject: ["reset": true, "delayedMute": true])
        _ = try await URLSession.shared.data(for: control)
        let transport = try await pairedTransport()
        transport.close()
        let store = ConversationStore()
        defer { store.transport?.close() }
        await store.refresh()
        store.startVoice()
        let deadline = Date().addingTimeInterval(5)
        while !store.voiceOn, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(store.voiceOn, store.notice)
        XCTAssertEqual(store.snapshot?.muted, false)
        let mute = Task { await store.action("mute") }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(store.snapshot?.muted, true)
        await store.refresh()
        XCTAssertEqual(store.snapshot?.muted, true)
        await mute.value
        XCTAssertEqual(store.snapshot?.muted, true)
        await store.disconnect()
        control.httpBody = try JSONSerialization.data(withJSONObject: ["reset": true])
        _ = try await URLSession.shared.data(for: control)
    }
    @MainActor func testLateMuteCannotAffectReplacementSessionOrClearItsPendingMute() async throws {
        for failOld in [false, true] {
            _ = try await fixture(["reset": true, "deferActions": true])
            let transport = try await pairedTransport(); transport.close()
            let store = ConversationStore(); await store.refresh(); store.startVoice()
            var deadline = Date().addingTimeInterval(5)
            while !store.voiceOn, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertTrue(store.voiceOn, store.notice)
            let old = Task { await store.action("mute") }
            var status = try await fixture()
            deadline = Date().addingTimeInterval(3)
            while (status["pendingActions"] as? [Any])?.count != 1, Date() < deadline {
                try await Task.sleep(for: .milliseconds(20)); status = try await fixture()
            }
            XCTAssertEqual((status["pendingActions"] as? [Any])?.count, 1)
            let oldSession = try XCTUnwrap(status["session"] as? String)
            if failOld { await store.select(nil) } else { await store.stopVoice() }
            store.startVoice()
            deadline = Date().addingTimeInterval(5)
            while !store.voiceOn, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertTrue(store.voiceOn, store.notice)
            status = try await fixture()
            let newSession = try XCTUnwrap(status["session"] as? String)
            XCTAssertNotEqual(newSession, oldSession)
            deadline = Date().addingTimeInterval(1)
            while (status["inputBytes"] as? Int ?? 0) == 0, Date() < deadline {
                try await Task.sleep(for: .milliseconds(20)); status = try await fixture()
            }
            XCTAssertGreaterThan(status["inputBytes"] as? Int ?? 0, 0, "The stopped session's pending mute must not silence new capture")
            let current = Task { await store.action("mute") }
            deadline = Date().addingTimeInterval(3)
            status = try await fixture()
            while (status["pendingActions"] as? [Any])?.count != 2, Date() < deadline {
                try await Task.sleep(for: .milliseconds(20)); status = try await fixture()
            }
            XCTAssertEqual((status["pendingActions"] as? [Any])?.count, 2)
            _ = try await fixture(["releaseAction": true, "failAction": failOld])
            await old.value
            XCTAssertTrue(store.voiceOn, store.notice)
            XCTAssertEqual(store.snapshot?.muted, true)
            XCTAssertTrue(store.notice.isEmpty, store.notice)
            let duplicate = Task { await store.action("mute") }
            try await Task.sleep(for: .milliseconds(100))
            status = try await fixture()
            XCTAssertEqual((status["actionRequests"] as? [[String: Any]])?.filter { $0["action"] as? String == "mute" }.count, 2, "The old defer must not clear the new session's pending mute")
            XCTAssertEqual(status["session"] as? String, newSession)
            _ = try await fixture(["releaseActions": true])
            await current.value; await duplicate.value
            await store.disconnect()
        }
    }
    @MainActor func testActionCallbacksAfterDisconnectDoNotChangeWelcomeState() async throws {
        for operation in ["remove", "resume", "model"] {
            _ = try await fixture(["reset": true, "holdQueue": true, "queuePaused": true])
            let transport = try await pairedTransport(); transport.close()
            let store = ConversationStore(); await store.refresh()
            store.draft = "Disconnect while the queue action is pending."
            await store.send()
            try await waitForConversation(store) { store.saved.outbox.isEmpty }
            let row = try XCTUnwrap(store.snapshot?.queue?.first), chat = try XCTUnwrap(store.saved.chat)
            _ = try await fixture(["deferActions": true])
            let action = Task {
                if operation == "resume" { await store.resumeQueue() }
                else if operation == "remove" { await store.removeQueued(row.id, chat: chat) }
                else { await store.action("model", ["text": "default"]) }
            }
            var status = try await fixture()
            let deadline = Date().addingTimeInterval(3)
            while (status["pendingActions"] as? [Any])?.count != 1, Date() < deadline {
                try await Task.sleep(for: .milliseconds(20)); status = try await fixture()
            }
            XCTAssertEqual((status["pendingActions"] as? [Any])?.count, 1)
            await store.disconnect()
            _ = try await fixture(["releaseActions": true, "failAction": true])
            await action.value
            XCTAssertNil(store.transport)
            XCTAssertNil(store.snapshot)
            XCTAssertEqual(store.saved.origin, "")
            XCTAssertTrue(store.saved.outbox.isEmpty)
            XCTAssertTrue(store.notice.isEmpty, store.notice)
        }
    }
    @MainActor func testRevisionOnlyRefreshKeepsConversationPresentation() async throws {
        let transport = try await pairedTransport()
        transport.close()
        let store = ConversationStore()
        defer { store.transport?.close() }
        await store.refresh()
        let heading = try XCTUnwrap(store.snapshot?.heading)
        let hint = try XCTUnwrap(store.snapshot?.hint)
        let placeholder = try XCTUnwrap(store.snapshot?.placeholder)
        let response = try await store.call("state", ["revision": try XCTUnwrap(store.snapshot?.revision)])
        XCTAssertNil(response["heading"])
        await store.refresh()
        XCTAssertEqual(store.snapshot?.heading, heading)
        XCTAssertEqual(store.snapshot?.hint, hint)
        XCTAssertEqual(store.snapshot?.placeholder, placeholder)
    }
    @MainActor func testExpiredVoiceReceiptDoesNotBlockReconnection() async throws {
        let transport = try await pairedTransport()
        var saved = SavedConversation(); saved.origin = transport.connection.storageID; try saved.save()
        transport.close()
        let id = UUID().uuidString
        UserDefaults.standard.set(["chat": "11111111-1111-4111-8111-111111111111", "session": id], forKey: "voiceStop")
        let store = ConversationStore()
        XCTAssertNotNil((UserDefaults.standard.dictionary(forKey: "voiceStops") as? [String: [String: String]])?[id])
        await store.refresh()
        XCTAssertTrue(store.connected, store.notice)
        XCTAssertNil(UserDefaults.standard.object(forKey: "voiceStop"))
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while (UserDefaults.standard.dictionary(forKey: "voiceStops") as? [String: [String: String]])?[id] != nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertNil((UserDefaults.standard.dictionary(forKey: "voiceStops") as? [String: [String: String]])?[id])
        store.transport?.close()
    }
    @MainActor func testNativeWireGuardTLSAndExpiredCertificate() async throws {
        let transport = try await pairedTransport()
        defer { transport.close() }
        let body = try JSONSerialization.data(withJSONObject: ["action": "state"])
        let tunnel = try NativeTunnel(connection: transport.connection)
        let response = try await tunnel.request(body: body)
        tunnel.close()
        XCTAssertEqual(response.0, 200)
        let state = try XCTUnwrap(try JSONSerialization.jsonObject(with: response.1) as? [String: Any])
        XCTAssertEqual(state["status"] as? String, "ok")
        var expired = transport.connection
        expired.remote?.backend_url = "https://backend.internal:8444/"
        let rejected = try NativeTunnel(connection: expired)
        defer { rejected.close() }
        do { _ = try await rejected.request(body: body); XCTFail("Expired backend certificate was accepted") }
        catch {
            XCTAssertEqual(error.localizedDescription, "Could not verify your Mac’s certificate. Check Hey Boss on your Mac.")
            XCTAssertEqual((error as? ConversationError)?.retryable, false, "Certificate rejection must not retry microphone capture for two minutes.")
        }
    }
    func testTruncatedResponsesNeverAcknowledgeMessages() throws {
        let reply = Data("HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nhello".utf8)
        for length in 0..<reply.count { XCTAssertNil(try HTTPReply.parse(Data(reply.prefix(length)))) }
        let parsed = try XCTUnwrap(HTTPReply.parse(reply))
        XCTAssertEqual(parsed.0, 200); XCTAssertEqual(parsed.1, Data("hello".utf8))
    }
    func testChunkedAndInvalidFraming() throws {
        let reply = Data("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n2\r\nhe\r\n3\r\nllo\r\n0\r\n\r\n".utf8)
        for length in 0..<reply.count { XCTAssertNil(try HTTPReply.parse(Data(reply.prefix(length)))) }
        XCTAssertEqual(try HTTPReply.parse(reply)?.1, Data("hello".utf8))
        for headers in ["Content-Length: -1", "Content-Length: 9000000", "Content-Length: 1\r\nContent-Length: 2", "Transfer-Encoding: chunked\r\nContent-Length: 1"] {
            XCTAssertThrowsError(try HTTPReply.parse(Data("HTTP/1.1 200 OK\r\n\(headers)\r\n\r\nx".utf8)))
        }
    }
    func testCompleteHeadersHaveTheSameSizeBoundAsPartialHeaders() throws {
        let prefix = "HTTP/1.1 200 OK\r\nContent-Length: 0\r\nX-Padding: "
        let boundary = Data((prefix + String(repeating: "x", count: 65536 - prefix.utf8.count - 4) + "\r\n\r\n").utf8)
        XCTAssertEqual(boundary.count, 65536)
        XCTAssertEqual(try HTTPReply.parse(boundary)?.0, 200)
        let oversized = Data((prefix + String(repeating: "x", count: 65536) + "\r\n\r\n").utf8)
        XCTAssertThrowsError(try HTTPReply.parse(oversized))
        XCTAssertThrowsError(try HTTPReply.parse(Data(oversized.dropLast(4))))
    }
    func testFragmentedBinaryChunksKeepExactPayloadAndWaitForTerminator() throws {
        let payload = Data((0..<32771).map { UInt8(truncatingIfNeeded: $0 * 73) })
        var reply = Data("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n".utf8)
        var offset = 0
        for size in [1, 17, 8192, 3, 16384, 8174] {
            reply.append(Data("\(String(size, radix: 16));part=\(offset)\r\n".utf8))
            reply.append(payload[offset..<offset+size]); reply.append(Data("\r\n".utf8))
            offset += size
        }
        XCTAssertEqual(offset, payload.count)
        reply.append(Data("0\r\n\r\n".utf8))
        for fragment in [7, 511, 16384] {
            var received = Data()
            for start in stride(from: 0, to: reply.count, by: fragment) {
                received.append(reply[start..<min(start+fragment, reply.count)])
                let parsed = try HTTPReply.parse(received)
                if received.count < reply.count { XCTAssertNil(parsed) }
                else {
                    XCTAssertEqual(parsed?.0, 200)
                    XCTAssertEqual(parsed?.1, payload)
                    XCTAssertEqual(parsed?.2, true)
                }
            }
        }
    }
    func testAudioBackpressureAndMuteDiscardUnsentSamples() throws {
        let buffer = MicrophoneBuffer()
        buffer.append(Data(repeating: 1, count: 16000))
        XCTAssertEqual(try buffer.take().0.count, 16000)
        buffer.mute(true); XCTAssertEqual(try buffer.take().0.count, 0)
        buffer.append(Data(repeating: 1, count: 100))
        XCTAssertEqual(try buffer.take().0.count, 0)
        buffer.mute(false); buffer.append(Data(repeating: 1, count: 7_680_001))
        XCTAssertThrowsError(try buffer.take())
        buffer.mute(true)
        XCTAssertEqual(try buffer.take().0.count, 0)
    }
    func testMicrophonePacketsStayImmutableUntilFullyAcknowledged() throws {
        let buffer = MicrophoneBuffer()
        buffer.append(Data(repeating: 1, count: 1024))
        let first = try buffer.take()
        XCTAssertEqual(first.1, 1)
        buffer.append(Data(repeating: 2, count: 2048))
        try buffer.acknowledge(0)
        let retry = try buffer.take()
        XCTAssertEqual(retry.0, first.0)
        XCTAssertEqual(retry.1, first.1)
        try buffer.acknowledge(first.1)
        let next = try buffer.take()
        XCTAssertEqual(next.1, 2)
        XCTAssertEqual(next.0, Data(repeating: 2, count: 2048))
        try buffer.acknowledge(1)
        XCTAssertEqual(try buffer.take().0, next.0)
        XCTAssertThrowsError(try buffer.acknowledge(3))
        buffer.mute(true); buffer.mute(false)
        buffer.append(Data(repeating: 3, count: 256))
        XCTAssertEqual(try buffer.take().1, 3)
    }
    func testOutboxRetainsChatAndIdAcrossReload() throws {
        var saved = SavedConversation(origin: "https://mac.local:4785", chat: "first")
        saved.outbox = [OutboxMessage(chat: "first", text: "One"), OutboxMessage(chat: "second", text: "Two")]
        saved.drafts["first"] = "Unfinished"
        let decoded = try JSONDecoder().decode(SavedConversation.self, from: JSONEncoder().encode(saved))
        XCTAssertEqual(decoded.outbox.map(\.id), saved.outbox.map(\.id))
        XCTAssertEqual(decoded.outbox.map(\.chat), ["first", "second"])
        XCTAssertEqual(decoded.drafts["first"], "Unfinished")
    }
    @MainActor func testFinishingSendAfterDisconnectLeavesWelcomeUnchanged() async throws {
        _ = try await fixture(["reset": true, "delayedSend": true])
        let transport = try await pairedTransport(); transport.close()
        let store = ConversationStore(); await store.refresh()
        store.draft = "Send before disconnecting."
        let sending = Task { await store.send() }
        let deadline = Date().addingTimeInterval(3)
        var status = try await fixture()
        while (status["sendAttempts"] as? Int ?? 0) == 0, Date() < deadline {
            try await Task.sleep(for: .milliseconds(10)); status = try await fixture()
        }
        XCTAssertEqual(status["sendAttempts"] as? Int, 1)
        await store.disconnect(); await sending.value
        XCTAssertNil(store.transport)
        XCTAssertTrue(store.notice.isEmpty)
        XCTAssertTrue(store.saved.outbox.isEmpty)
        XCTAssertFalse(store.connected)
    }
    @MainActor func testTranscriptPagesKeepLatestOfflineCacheAndPendingIDs() async throws {
        _ = try await fixture(["reset": true, "longHistory": true])
        let transport = try await pairedTransport(); transport.close()
        let store = ConversationStore(); await store.refresh()
        XCTAssertEqual(store.messages.map(\.id), Array(50..<80))
        let chat = try XCTUnwrap(store.saved.chat)
        let pending = OutboxMessage(chat: chat, text: "Keep this queued message.", error: "Held for test")
        store.saved.outbox = [pending]; store.draft = "Keep this draft."; store.persist()
        await store.page(before: 50)
        XCTAssertEqual(store.messages.map(\.id), Array(20..<50))
        await store.page(before: 20)
        XCTAssertEqual(store.messages.map(\.id), Array(0..<20))
        await store.refresh()
        XCTAssertEqual(store.messages.first?.text, "History message 1.")
        await store.page(before: nil)
        XCTAssertEqual(store.messages.last?.text, "History message 80.")
        await store.page(before: 50)
        store.foreground(false)
        _ = try await fixture(["offline": true])
        let restored = ConversationStore()
        XCTAssertNil(restored.before)
        XCTAssertEqual(restored.messages.count, 30)
        XCTAssertEqual(restored.messages.first?.text, "History message 51.")
        XCTAssertEqual(restored.messages.last?.text, "History message 80.")
        XCTAssertEqual(restored.saved.outbox.map(\.id), [pending.id])
        XCTAssertEqual(restored.draft, "Keep this draft.")
        restored.transport?.close()
        _ = try await fixture(["offline": false])
        await store.disconnect()
    }
    @MainActor func testMismatchedStateCannotRedirectSelectionOrReplaceCachedMessages() async throws {
        _ = try await fixture(["reset": true, "longHistory": true])
        let transport = try await pairedTransport(); transport.close()
        let store = ConversationStore(); await store.refresh()
        await store.page(before: 50)
        XCTAssertEqual(store.messages.first?.text, "History message 21.")
        let chat = store.saved.chat
        _ = try await fixture(["mismatchedChat": true])
        await store.refresh()
        XCTAssertEqual(store.before, 50)
        XCTAssertEqual(store.saved.chat, chat)
        XCTAssertFalse(store.connectionNotice.isEmpty)
        XCTAssertEqual(store.messages.map(\.id), Array(20..<50))
        XCTAssertEqual(store.saved.messages?.last?.text, "History message 80.")
        await store.disconnect()
    }
}

extension ProtocolTests {
    @MainActor func testBufferedPlaybackSurvivesTransientTransportFailure() async throws {
        _ = try await fixture(["reset": true])
        let transport = try await pairedTransport(); transport.close()
        let store = ConversationStore(); await store.refresh(); store.startVoice()
        do {
            var status = try await fixture()
            var deadline = ContinuousClock.now.advanced(by: .seconds(5))
            var latest: [String: Int] { (status["playbackRequests"] as? [[String: Int]])?.last ?? [:] }
            while (!store.voiceOn || (latest["played"] ?? 0) == 0 || (latest["received"] ?? 0) - (latest["played"] ?? 0) < 30000), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20)); status = try await fixture()
            }
            XCTAssertTrue(store.voiceOn, store.notice)
            XCTAssertGreaterThan(latest["played"] ?? 0, 0, "Playback must be active before testing the outage.")
            XCTAssertGreaterThanOrEqual((latest["received"] ?? 0) - (latest["played"] ?? 0), 30000)
            status = try await fixture(["offline": true])
            let before = try XCTUnwrap((status["playbackRequests"] as? [[String: Int]])?.last)
            let savedOutputSent = try XCTUnwrap(status["outputSent"] as? Int)
            deadline = ContinuousClock.now.advanced(by: .seconds(2))
            while !store.reconnecting, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertTrue(store.reconnecting)
            // No responses arrive for longer than one output buffer; only the existing reserve can play.
            try await Task.sleep(for: .milliseconds(850))
            _ = try await fixture(["offline": false])
            deadline = ContinuousClock.now.advanced(by: .seconds(3))
            repeat {
                try await Task.sleep(for: .milliseconds(20)); status = try await fixture()
            } while (store.reconnecting || (status["played"] as? Int ?? 0) <= savedOutputSent) && ContinuousClock.now < deadline
            let requests = try XCTUnwrap(status["playbackRequests"] as? [[String: Int]])
            let recovered = try XCTUnwrap(requests.first { ($0["request"] ?? 0) > (before["request"] ?? 0) })
            XCTAssertGreaterThanOrEqual(recovered["received"] ?? -1, before["received"] ?? 0,
                                        "An outage must not roll back output already buffered on the iPhone.")
            XCTAssertGreaterThan(recovered["played"] ?? 0, before["played"] ?? 0,
                                 "Buffered output must keep reaching playback completion while responses are unavailable.")
            XCTAssertLessThanOrEqual(recovered["played"] ?? Int.max, recovered["received"] ?? 0)
            XCTAssertGreaterThan(status["played"] as? Int ?? 0, savedOutputSent,
                                 "Recovery must play audio sent after the outage began.")
            XCTAssertEqual(status["inputMismatches"] as? Int, 0)
            XCTAssertTrue(store.voiceOn, store.notice)
            XCTAssertFalse(store.reconnecting)
        } catch {
            _ = try? await fixture(["offline": false])
            await store.disconnect()
            throw error
        }
        await store.disconnect()
    }

    @VoiceAudioActor private func waitForCapture(_ audio: VoiceAudio) async throws -> Bool {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        var lastError = ""
        // Match the running voice pump's recovery from the asynchronous route change after activation.
        while audio.microphone.queuedBytes == 0, ContinuousClock.now < deadline {
            do { _ = try audio.recoverIfNeeded() } catch { lastError = error.localizedDescription }
            try await Task.sleep(for: .milliseconds(50))
        }
        guard audio.microphone.queuedBytes > 0 else {
            XCTFail("Capture did not become active before the lifecycle test: \(lastError)")
            return false
        }
        return true
    }

    @VoiceAudioActor private func capturedBytes(_ audio: VoiceAudio) async throws -> Int {
        let pending = try audio.microphone.take(maxBytes: 32768)
        try audio.microphone.acknowledge(pending.1)
        while audio.microphone.queuedBytes > 0 {
            let packet = try audio.microphone.take(maxBytes: 32768)
            try audio.microphone.acknowledge(packet.1)
        }
        try await Task.sleep(for: .milliseconds(500))
        return audio.microphone.queuedBytes
    }

    @VoiceAudioActor func testStoppingUnusedAudioDoesNotInterruptCurrentCapture() async throws {
        let unused = VoiceAudio(), current = VoiceAudio()
        defer { current.stop() }
        try await current.start()
        guard try await waitForCapture(current) else { return }
        let before = try await capturedBytes(current)
        guard before > 0 else { XCTFail("Current capture did not stay active before stale cleanup."); return }

        // A cancelled permission request can finish after its replacement started.
        unused.stop()
        XCTAssertFalse(try current.recoverIfNeeded(), "A stale audio object stopped the current engine.")
        let after = try await capturedBytes(current)
        XCTAssertGreaterThan(after, 0,
                             "Stopping an audio object that never started interrupted current capture.")
    }

    @VoiceAudioActor func testStartingReplacementRetiresPreviousCaptureBeforeLateStop() async throws {
        let previous = VoiceAudio(), current = VoiceAudio()
        defer { previous.stop(); current.stop() }
        try await previous.start()
        guard try await waitForCapture(previous) else { return }
        let original = try await capturedBytes(previous)
        guard original > 0 else { XCTFail("Previous capture did not become active."); return }
        XCTAssertFalse(try previous.microphone.take().0.isEmpty)

        // The replacement can reach the audio actor before the old stop task.
        try await current.start()
        XCTAssertEqual(previous.microphone.queuedBytes, 0, "Starting replacement voice must clear the old microphone backlog.")
        XCTAssertTrue(try previous.microphone.take().0.isEmpty, "The previous microphone must not retain an unacknowledged packet.")
        guard try await waitForCapture(current) else { return }
        let beforeStop = try await capturedBytes(current)
        XCTAssertGreaterThan(beforeStop, 0)
        XCTAssertTrue(try previous.microphone.take().0.isEmpty, "The retired microphone must stay muted while replacement capture runs.")

        let pcm = Data(repeating: 0, count: 4800).base64EncodedString()
        try current.playback(["generation": 1, "offset": 0, "rate": 24000.0, "pcm": pcm])
        var deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while current.played < 2400, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertEqual(current.played, 2400, "Replacement output must reach actual playback completion.")

        previous.stop()
        XCTAssertFalse(try current.recoverIfNeeded(), "A late first stop of the previous engine interrupted its replacement.")
        let afterStop = try await capturedBytes(current)
        XCTAssertGreaterThan(afterStop, 0)
        try current.playback(["generation": 1, "offset": 2400, "rate": 24000.0, "pcm": pcm])
        deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while current.played < 4800, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertEqual(current.played, 4800, "Late old cleanup must preserve replacement playback acknowledgements.")
        XCTAssertEqual(current.received, 4800)
        XCTAssertTrue(try previous.microphone.take().0.isEmpty)
    }

    @VoiceAudioActor func testStoppingOldAudioAgainDoesNotInterruptReplacementCapture() async throws {
        let previous = VoiceAudio(), current = VoiceAudio()
        defer { previous.stop(); current.stop() }
        try await previous.start()
        guard try await waitForCapture(previous) else { return }
        let original = try await capturedBytes(previous)
        guard original > 0 else { XCTFail("Previous capture did not become active."); return }
        previous.stop()
        try await current.start()
        guard try await waitForCapture(current) else { return }
        let before = try await capturedBytes(current)
        guard before > 0 else { XCTFail("Replacement capture did not stay active before stale cleanup."); return }

        previous.stop()
        XCTAssertFalse(try current.recoverIfNeeded(), "Stopping an old engine twice stopped its replacement.")
        let after = try await capturedBytes(current)
        XCTAssertGreaterThan(after, 0,
                             "A late cleanup from the previous session interrupted replacement capture.")
    }
}

extension ProtocolTests {
    @MainActor func testChatSwitchShowsDestinationDraftAndTranscriptBeforeReply() async throws {
        _ = try await fixture(["reset": true])
        let transport = try await pairedTransport(); transport.close()
        try SavedConversation().save()
        let store = ConversationStore()
        defer { store.foreground(false); store.transport?.close() }
        await store.refresh()
        let first = try XCTUnwrap(store.saved.chat)
        await store.select(nil)
        store.draft = "Keep this visible during the switch."
        await store.send()
        try await waitForConversation(store) { store.saved.outbox.isEmpty }
        let second = store.saved.chat
        store.draft = "Unsent draft"
        _ = try await fixture(["deferIdleState": true])
        let switching = Task { await store.select(first) }
        defer { switching.cancel() }
        do {
            for _ in 0..<150 {
                if try await fixture()["pendingIdleStates"] as? Int == 1 { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            let status = try await fixture()
            XCTAssertEqual(status["pendingIdleStates"] as? Int, 1)
            XCTAssertEqual(store.saved.chat, first)
            XCTAssertNil(store.snapshot)
            XCTAssertTrue(store.messages.isEmpty)
            XCTAssertTrue(store.draft.isEmpty)
            XCTAssertEqual(store.saved.drafts[try XCTUnwrap(second)], "Unsent draft")
            _ = try await fixture(["releaseIdleState": true])
            await switching.value
            try await waitForConversation(store) { store.snapshot?.chat == first }
            XCTAssertEqual(store.saved.chat, first)
            XCTAssertEqual(store.snapshot?.chat, first)
            XCTAssertTrue(store.messages.isEmpty)
            XCTAssertEqual(store.saved.drafts[try XCTUnwrap(second)], "Unsent draft")
        } catch {
            _ = try? await fixture(["releaseIdleState": true])
            throw error
        }
    }

    @MainActor func testAcknowledgedSendStaysVisibleUntilTranscriptArrives() async throws {
        for offline in [false, true] {
            _ = try await fixture(["reset": true])
            let transport = try await pairedTransport(); transport.close()
            try SavedConversation().save()
            let store = ConversationStore()
            defer { store.foreground(false); store.transport?.close() }
            await store.refresh()
            _ = try await fixture(["holdSend": true])
            store.draft = "Keep my message on screen."
            let sending = Task { await store.send() }
            defer { sending.cancel() }
            do {
                for _ in 0..<150 {
                    if (try await fixture()["pendingActions"] as? [Any])?.count == 1 { break }
                    try await Task.sleep(for: .milliseconds(20))
                }
                XCTAssertEqual(store.saved.outbox.count, 1)
                if !offline {
                    await store.refresh()
                    XCTAssertEqual(store.messages.first?.phoneID, store.saved.outbox.first?.id, "The transcript must identify a delivered message before its HTTP acknowledgement arrives.")
                }
                _ = try await fixture(offline ? ["offline": true] : ["deferIdleState": true])
                _ = try await fixture(["releaseActions": true])
                if offline { await sending.value }
                else {
                    for _ in 0..<150 {
                        if try await fixture()["pendingIdleStates"] as? Int == 1 { break }
                        try await Task.sleep(for: .milliseconds(20))
                    }
                    let status = try await fixture()
                    XCTAssertEqual(status["pendingIdleStates"] as? Int, 1)
                }
                XCTAssertEqual(store.saved.outbox.map(\.text), ["Keep my message on screen."], "Acknowledgement alone must not remove the optimistic bubble.")
                XCTAssertTrue(store.draft.isEmpty)
                _ = try await fixture(["releaseIdleState": true, "offline": false])
                await sending.value
                try await waitForConversation(store) { store.saved.outbox.isEmpty }
                XCTAssertTrue(store.saved.outbox.isEmpty)
                XCTAssertEqual(store.messages.filter { $0.text == "Keep my message on screen." }.count, 1)
                let status = try await fixture()
                XCTAssertEqual(status["sendAttempts"] as? Int, 1, "An acknowledged message must not be sent again while its transcript catches up.")
            } catch {
                _ = try? await fixture(["releaseActions": true, "releaseIdleState": true, "offline": false])
                throw error
            }
        }
    }
}

extension ProtocolTests {
    @MainActor func testOfflineChatSwitchKeepsItsDestinationAfterConnectionReturns() async throws {
        _ = try await fixture(["reset": true])
        let transport = try await pairedTransport(); transport.close()
        try SavedConversation().save()
        let store = ConversationStore()
        defer { store.foreground(false); store.transport?.close() }
        await store.refresh()
        let first = try XCTUnwrap(store.saved.chat)
        store.draft = "First chat draft"
        await store.select(nil)
        let second = try XCTUnwrap(store.saved.chat)
        try await waitForConversation(store) { store.snapshot?.chat == second }
        _ = try await fixture(["offline": true])
        await store.refresh()
        XCTAssertFalse(store.connected)
        store.showChats = true
        let started = ContinuousClock.now
        await store.select(first)
        XCTAssertLessThan(started.duration(to: .now), .milliseconds(50))
        XCTAssertEqual(store.saved.chat, first)
        XCTAssertEqual(store.draft, "First chat draft")
        XCTAssertFalse(store.showChats)
        _ = try await fixture(["offline": false])
        try await waitForConversation(store) { store.snapshot?.chat == first && store.connected }
        XCTAssertEqual(store.saved.chat, first)
        XCTAssertEqual(store.draft, "First chat draft")
    }
}

extension ProtocolTests {
    @MainActor func testPlaybackInitialPacketRespectsNegotiatedWindow() async throws {
        _ = try await fixture(["reset": true])
        let transport = try await pairedTransport()
        defer { transport.close() }
        let state = try await transport.api(["action": "state"])
        let chat = try XCTUnwrap(state["chat"] as? String)
        for (window, expected) in [(nil, 12000), (500, 12000), (1500, 12000), (1501, 36000), (3000, 36000), (Int.max, 36000)] as [(Int?, Int)] {
            let session = UUID().uuidString
            _ = try await transport.api(["action": "start", "chat": chat, "session": session])
            var fields: [String: Any] = ["action": "exchange", "chat": chat, "session": session,
                "generation": 0, "played": 0, "received": 0]
            fields["playbackMilliseconds"] = window
            let reply = try await transport.api(fields)
            XCTAssertEqual(reply["offset"] as? Int, 0)
            let pcm = try XCTUnwrap(Data(base64Encoded: try XCTUnwrap(reply["pcm"] as? String)))
            XCTAssertEqual(pcm.count / 2, expected, "Unexpected initial packet for window \(String(describing: window)).")
            _ = try await transport.api(["action": "stop", "chat": chat, "session": session])
        }
    }

    @MainActor func testWatchdogExpiresUnpreservedRecordingAfterTwoMinutes() async throws {
        _ = try await fixture(["reset": true])
        let transport = try await pairedTransport()
        defer { transport.close() }
        let state = try await transport.api(["action": "state"])
        let chat = try XCTUnwrap(state["chat"] as? String), session = UUID().uuidString
        _ = try await transport.api(["action": "start", "chat": chat, "session": session, "duplex": true])
        var status = try await fixture(["heartbeatAge": 119])
        XCTAssertEqual(status["session"] as? String, session)
        XCTAssertEqual((status["startOptions"] as? [[String: Any]])?.last?["keepRecording"] as? Bool, false)
        status = try await fixture(["heartbeatAge": 121])
        XCTAssertTrue(status["session"] is NSNull)
        let ended = try await transport.api(["action": "exchange", "chat": chat, "session": session])
        XCTAssertEqual(ended["ended"] as? Bool, true)
    }

    @MainActor func testNativeVoicePreservesSessionAndPlaysNewAudioAfterWatchdogGap() async throws {
        _ = try await fixture(["reset": true, "localDown": true, "bridgeDown": true])
        let store = ConversationStore()
        await store.disconnect(); await store.connect(try await fixtureProfile(udp: true)); store.foreground(false)
        do {
            store.startVoice()
            var status = try await fixture()
            var deadline = ContinuousClock.now.advanced(by: .seconds(10))
            while (!store.voiceOn || (status["played"] as? Int ?? 0) == 0), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20)); status = try await fixture()
            }
            XCTAssertTrue(store.voiceOn, store.notice)
            let session = try XCTUnwrap(status["session"] as? String)
            let starts = try XCTUnwrap(status["startOptions"] as? [[String: Any]])
            XCTAssertEqual(starts.count, 1)
            XCTAssertEqual(starts.first?["keepRecording"] as? Bool, true,
                           "Actual native startup must preserve server audio across a long gap.")
            XCTAssertGreaterThan(status["played"] as? Int ?? 0, 0)
            status = try await fixture(["offline": true])
            let played = try XCTUnwrap(status["played"] as? Int)
            let input = try XCTUnwrap(status["inputBytes"] as? Int)
            let savedOutputSent = try XCTUnwrap(status["outputSent"] as? Int)
            deadline = ContinuousClock.now.advanced(by: .seconds(3))
            while !store.reconnecting, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertTrue(store.reconnecting)
            for age in [119, 121] {
                status = try await fixture(["heartbeatAge": age])
                XCTAssertEqual(status["session"] as? String, session)
                XCTAssertEqual(status["played"] as? Int, played)
                XCTAssertEqual(status["inputBytes"] as? Int, input)
                XCTAssertTrue(store.voiceOn)
            }
            _ = try await fixture(["offline": false])
            deadline = ContinuousClock.now.advanced(by: .seconds(8))
            repeat {
                try await Task.sleep(for: .milliseconds(20)); status = try await fixture()
            } while (store.reconnecting || (status["played"] as? Int ?? 0) <= savedOutputSent || (status["inputBytes"] as? Int ?? 0) <= input) && ContinuousClock.now < deadline
            XCTAssertEqual(status["session"] as? String, session)
            XCTAssertEqual((status["startRequests"] as? [String])?.count, 1, "Recovery must retain the original session.")
            XCTAssertGreaterThan(status["played"] as? Int ?? 0, savedOutputSent,
                                 "Recovery must play audio sent after the outage began.")
            XCTAssertGreaterThan(status["inputBytes"] as? Int ?? 0, input)
            XCTAssertEqual(status["inputMismatches"] as? Int, 0)
            XCTAssertEqual(status["bridgeOpens"] as? Int, 0, "Native voice recovery must work with the WSS bridge unavailable.")
            let requests = try XCTUnwrap(status["playbackRequests"] as? [[String: Int]])
            XCTAssertFalse(requests.isEmpty)
            XCTAssertTrue(requests.allSatisfy { $0["window"] == 3000 })
            XCTAssertGreaterThan(status["maxPlaybackLead"] as? Int ?? 0, 36000)
            XCTAssertTrue(store.voiceOn, store.notice)
            XCTAssertFalse(store.reconnecting)
        } catch {
            _ = try? await fixture(["offline": false])
            await store.disconnect()
            throw error
        }
        await store.disconnect()
    }

}
