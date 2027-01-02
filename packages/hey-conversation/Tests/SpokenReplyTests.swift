import XCTest
import AVFoundation
@testable import HeyConversation

final class SpokenReplyTests: XCTestCase {
    func testAutomaticRoutesDoNotTreatGenericBluetoothAsHeadphones() {
        XCTAssertTrue(VoiceAudio.automaticallySpeaks(port: .headphones, name: "Headphones"))
        XCTAssertTrue(VoiceAudio.automaticallySpeaks(port: .bluetoothA2DP, name: "Kamil’s AirPods Pro"))
        XCTAssertTrue(VoiceAudio.automaticallySpeaks(port: .bluetoothHFP, name: "AirPods Max"))
        for port: AVAudioSession.Port in [.builtInSpeaker, .builtInReceiver, .airPlay, .carAudio, .usbAudio] {
            XCTAssertFalse(VoiceAudio.automaticallySpeaks(port: port, name: "AirPods"))
        }
        for port: AVAudioSession.Port in [.bluetoothA2DP, .bluetoothHFP, .bluetoothLE] {
            XCTAssertFalse(VoiceAudio.automaticallySpeaks(port: port, name: "Living room speaker"))
            XCTAssertFalse(VoiceAudio.automaticallySpeaks(port: port, name: "My headphones"))
        }
    }

    @MainActor func testPlaybackOnlyNeverRequestsMicrophoneAndDoesNotRecoverStoppedAudio() async throws {
        let permission = AVAudioApplication.shared.recordPermission
        let audio = await VoiceAudio()
        do {
            try await audio.start(playbackOnly: true)
            XCTAssertEqual(AVAudioApplication.shared.recordPermission, permission)
            XCTAssertEqual(AVAudioSession.sharedInstance().category, .playback)
            XCTAssertEqual(AVAudioSession.sharedInstance().mode, .spokenAudio)
            XCTAssertTrue(AVAudioSession.sharedInstance().prefersInterruptionOnRouteDisconnect)
            let samples = Array(repeating: Int16(100), count: 2400)
            let pcm = samples.withUnsafeBytes { Data($0).base64EncodedString() }
            try await audio.playback(["generation": 1, "offset": 0, "rate": 24000.0, "pcm": pcm])
            let deadline = ContinuousClock.now.advanced(by: .seconds(3))
            while await audio.played < 2400, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(30)) }
            let played = await audio.played
            let microphone = await audio.microphone
            XCTAssertEqual(played, 2400)
            XCTAssertEqual(microphone.queuedBytes, 0)
            XCTAssertTrue(try microphone.take().0.isEmpty)
            await audio.stop()
            do { _ = try await audio.recoverIfNeeded(); XCTFail("A stopped reply must not restart.") } catch { }
            do {
                try await audio.playback(["generation": 2, "offset": 0, "rate": 24000.0, "pcm": pcm])
                XCTFail("Late playback must not restart a stopped reply.")
            } catch { }
        } catch { await audio.stop(); throw error }
        await audio.stop()
    }

    private func fixture(_ values: [String: Bool] = [:]) async throws -> [String: Any] {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:4787/control")!)
        request.httpMethod = "POST"; request.httpBody = try JSONSerialization.data(withJSONObject: values)
        let (data, _) = try await URLSession.shared.data(for: request)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    @MainActor func testTypedReplyHasNoMicAndToggleOrDisconnectCannotReplayIt() async throws {
        _ = try await fixture(["reset": true])
        let preferences = UserDefaults.standard.dictionary(forKey: "spokenReplyRoutes")
        defer { UserDefaults.standard.set(preferences, forKey: "spokenReplyRoutes") }
        let store = ConversationStore()
        await store.disconnect(); await store.connect(try await fixtureProfile()); store.foreground(false)
        if !store.speakReplies { store.toggleSpeakReplies() }
        store.draft = "A new typed question"
        await store.send()
        let sendDeadline1 = ContinuousClock.now.advanced(by: .seconds(10))
        while !store.saved.outbox.isEmpty, ContinuousClock.now < sendDeadline1 { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(store.saved.outbox.isEmpty, store.notice)
        XCTAssertTrue(store.replyOn, store.notice)
        XCTAssertFalse(store.voiceOn); XCTAssertFalse(store.voiceStarting)
        var status = try await fixture()
        XCTAssertEqual(status["playbackOnly"] as? Bool, true)
        XCTAssertEqual(status["inputBytes"] as? Int, 0)
        let sends = try XCTUnwrap(status["spokenSends"] as? [[String: Any]])
        XCTAssertEqual(sends.count, 1); XCTAssertEqual(sends.first?["speakReply"] as? Bool, true)
        let first = status["session"] as? String
        let playbackDeadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !store.audioPlaying, ContinuousClock.now < playbackDeadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(store.audioPlaying, "Buffered speech must defer VoiceOver announcements.")
        store.replyRouteChanged(disconnected: true)
        XCTAssertFalse(store.replyOn)
        await store.refresh()
        let stopDeadline = ContinuousClock.now.advanced(by: .seconds(5))
        while store.audioPlaying, ContinuousClock.now < stopDeadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertFalse(store.audioPlaying, "Release deferred announcements after the audio engine stops.")
        status = try await fixture()
        XCTAssertTrue(status["session"] is NSNull)
        XCTAssertEqual((status["startRequests"] as? [Any])?.count, 1)
        if store.speakReplies { store.toggleSpeakReplies() }
        store.draft = "Keep this reply silent"
        await store.send()
        let sendDeadline2 = ContinuousClock.now.advanced(by: .seconds(10))
        while !store.saved.outbox.isEmpty, ContinuousClock.now < sendDeadline2 { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(store.saved.outbox.isEmpty, store.notice)
        status = try await fixture()
        XCTAssertEqual((status["spokenSends"] as? [[String: Any]])?.last?["speakReply"] as? Bool, false)
        store.toggleSpeakReplies()
        await store.refresh()
        status = try await fixture()
        XCTAssertEqual((status["startRequests"] as? [Any])?.count, 1, "Enabling never starts history playback.")
        store.snapshot?.supportsSpokenReplies = nil
        store.draft = "An older Mac must still receive typed text"
        await store.send()
        let sendDeadline3 = ContinuousClock.now.advanced(by: .seconds(10))
        while !store.saved.outbox.isEmpty, ContinuousClock.now < sendDeadline3 { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(store.saved.outbox.isEmpty, store.notice)
        status = try await fixture()
        XCTAssertEqual((status["startRequests"] as? [Any])?.count, 1, "Never let an old server interpret playback-only startup as live voice.")
        store.snapshot?.supportsSpokenReplies = true
        store.draft = "Read this new reply"
        await store.send()
        let sendDeadline4 = ContinuousClock.now.advanced(by: .seconds(10))
        while !store.saved.outbox.isEmpty, ContinuousClock.now < sendDeadline4 { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(store.saved.outbox.isEmpty, store.notice)
        status = try await fixture()
        XCTAssertNotEqual(status["session"] as? String, first)
        XCTAssertEqual((status["startRequests"] as? [Any])?.count, 2)
        XCTAssertEqual(status["inputBytes"] as? Int, 0)
        await store.disconnect()
    }

    @MainActor func testSiriRequestsWaitForConnectionSendOnceAndPreserveComposer() async throws {
        _ = try await fixture(["reset": true])
        let preferences = UserDefaults.standard.dictionary(forKey: "spokenReplyRoutes")
        defer { UserDefaults.standard.set(preferences, forKey: "spokenReplyRoutes") }
        let store = ConversationStore()
        await store.disconnect()
        for request in SiriRequests.shared.pending { _ = SiriRequests.shared.consume(id: request.id) }
        SiriRequests.shared.enqueue(.ask("First Siri request"))
        SiriRequests.shared.enqueue(.ask("Second Siri request"))
        await store.handleSiriRequest()
        XCTAssertEqual(SiriRequests.shared.pending.count, 2)
        await store.connect(try await fixtureProfile()); store.foreground(false)
        if store.speakReplies { store.toggleSpeakReplies() }
        let snapshot = store.snapshot
        store.snapshot = nil
        await store.handleSiriRequest()
        XCTAssertEqual(SiriRequests.shared.pending.count, 2, "Wait for the selected chat snapshot.")
        store.snapshot = snapshot; store.busy = true
        await store.handleSiriRequest()
        XCTAssertEqual(SiriRequests.shared.pending.count, 2, "Do not consume requests during another chat action.")
        store.busy = false
        store.draft = "Keep my unfinished draft"
        let chat = try XCTUnwrap(store.saved.chat)
        try await store.importAttachment(Data("Unsent private draft attachment".utf8), name: "Draft.txt", type: "text/plain", chat: chat, origin: store.saved.origin)
        let file = try XCTUnwrap(store.draftAttachments.first)
        _ = try await fixture(["holdSend": true])
        let first = Task { await store.handleSiriRequest() }
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        var pending = try await fixture()
        while (pending["pendingActions"] as? [[String: Any]])?.contains(where: { $0["action"] as? String == "queue" }) != true,
              ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20)); pending = try await fixture()
        }
        XCTAssertTrue(store.handlingSiri)
        await store.handleSiriRequest()
        XCTAssertEqual(SiriRequests.shared.pending.count, 1, "A reentrant readiness update must not consume another request.")
        _ = try await fixture(["releaseActions": true])
        await first.value
        await store.handleSiriRequest()
        await store.handleSiriRequest()
        XCTAssertTrue(SiriRequests.shared.pending.isEmpty)
        XCTAssertEqual(store.draft, "Keep my unfinished draft")
        XCTAssertEqual(store.draftAttachments, [file])
        XCTAssertTrue(store.messages.filter { $0.speaker == "You" }.allSatisfy { $0.files?.isEmpty != false })
        XCTAssertFalse(store.handlingSiri)
        let status = try await fixture()
        XCTAssertEqual(status["delivered"] as? Int, 2)
        XCTAssertEqual(status["inputBytes"] as? Int, 0)
        XCTAssertEqual((status["uploadRequests"] as? [Any])?.count, 0, "Siri must not upload the composer's attachments.")
        await store.disconnect()
    }
}
