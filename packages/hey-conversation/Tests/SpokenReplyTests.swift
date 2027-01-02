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

    @VoiceAudioActor func testPlaybackOnlyNeverRequestsMicrophoneAndDoesNotRecoverStoppedAudio() async throws {
        let permission = AVAudioApplication.shared.recordPermission
        let audio = VoiceAudio()
        defer { audio.stop() }
        try await audio.start(playbackOnly: true)
        XCTAssertEqual(AVAudioApplication.shared.recordPermission, permission)
        XCTAssertEqual(AVAudioSession.sharedInstance().category, .playback)
        XCTAssertEqual(AVAudioSession.sharedInstance().mode, .spokenAudio)
        XCTAssertTrue(AVAudioSession.sharedInstance().prefersInterruptionOnRouteDisconnect)
        let samples = Array(repeating: Int16(100), count: 2400)
        let pcm = samples.withUnsafeBytes { Data($0).base64EncodedString() }
        try audio.playback(["generation": 1, "offset": 0, "rate": 24000.0, "pcm": pcm])
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while audio.played < 2400, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(30)) }
        XCTAssertEqual(audio.played, 2400)
        XCTAssertEqual(audio.microphone.queuedBytes, 0)
        XCTAssertTrue(try audio.microphone.take().0.isEmpty)
        let engine = try XCTUnwrap(Mirror(reflecting: audio).children.first { $0.label == "engine" }?.value as? AVAudioEngine)
        engine.stop()
        XCTAssertThrowsError(try audio.recoverIfNeeded())
        XCTAssertThrowsError(try audio.playback(["generation": 2, "offset": 0, "rate": 24000.0, "pcm": pcm]))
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
        XCTAssertTrue(store.replyOn, store.notice)
        XCTAssertFalse(store.voiceOn); XCTAssertFalse(store.voiceStarting)
        var status = try await fixture()
        XCTAssertEqual(status["playbackOnly"] as? Bool, true)
        XCTAssertEqual(status["inputBytes"] as? Int, 0)
        let sends = try XCTUnwrap(status["spokenSends"] as? [[String: Any]])
        XCTAssertEqual(sends.count, 1); XCTAssertEqual(sends.first?["speakReply"] as? Bool, true)
        let first = status["session"] as? String
        store.replyRouteChanged(disconnected: true)
        XCTAssertFalse(store.replyOn); XCTAssertFalse(store.audioPlaying)
        await store.refresh()
        status = try await fixture()
        XCTAssertTrue(status["session"] is NSNull)
        XCTAssertEqual((status["startRequests"] as? [Any])?.count, 1)
        if store.speakReplies { store.toggleSpeakReplies() }
        store.draft = "Keep this reply silent"
        await store.send()
        status = try await fixture()
        XCTAssertEqual((status["spokenSends"] as? [[String: Any]])?.last?["speakReply"] as? Bool, false)
        store.toggleSpeakReplies()
        await store.refresh()
        status = try await fixture()
        XCTAssertEqual((status["startRequests"] as? [Any])?.count, 1, "Enabling never starts history playback.")
        store.snapshot?.supportsSpokenReplies = nil
        store.draft = "An older Mac must still receive typed text"
        await store.send()
        status = try await fixture()
        XCTAssertEqual((status["startRequests"] as? [Any])?.count, 1, "Never let an old server interpret playback-only startup as live voice.")
        store.snapshot?.supportsSpokenReplies = true
        store.draft = "Read this new reply"
        await store.send()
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
        store.draft = "Keep my unfinished draft"
        await store.handleSiriRequest()
        await store.handleSiriRequest()
        await store.handleSiriRequest()
        XCTAssertTrue(SiriRequests.shared.pending.isEmpty)
        XCTAssertEqual(store.draft, "Keep my unfinished draft")
        XCTAssertFalse(store.handlingSiri)
        let status = try await fixture()
        XCTAssertEqual(status["delivered"] as? Int, 2)
        XCTAssertEqual(status["inputBytes"] as? Int, 0)
        await store.disconnect()
    }
}
