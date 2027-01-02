import ActivityKit
import XCTest
@testable import HeyConversation

final class VoiceActivityTests: XCTestCase {
    func testUnknownServerStateCannotExposePrivateText() throws {
        let privateText = "Private chat: transcript and server.example"
        let state = VoiceActivityAttributes.ContentState(phase: privateText, muted: false, paused: false)
        let data = try JSONEncoder().encode(state)
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: String])
        XCTAssertEqual(payload, ["phase": "active"])
        XCTAssertEqual(state.phase.title, "Voice active")
    }

    func testMuteAndRecoveryOverrideServerListeningState() {
        XCTAssertEqual(VoiceActivityAttributes.ContentState(phase: "recording", muted: false, paused: false).phase, .listening)
        XCTAssertEqual(VoiceActivityAttributes.ContentState(phase: "recording", muted: true, paused: false).phase, .muted)
        XCTAssertEqual(VoiceActivityAttributes.ContentState(phase: "recording", muted: false, paused: true).phase, .paused)
        XCTAssertEqual(VoiceActivityAttributes.ContentState(phase: "reconnecting", muted: true, paused: true).phase, .reconnecting)
    }

    func testLegacyRecoveryActivityKeepsNeutralVoicePresentation() throws {
        let state = try JSONDecoder().decode(VoiceActivityAttributes.ContentState.self, from: Data(#"{"phase":"reconnecting"}"#.utf8))
        XCTAssertEqual(state.phase.title, "Voice active")
        XCTAssertEqual(state.phase.symbol, "waveform")
    }

    func testEndRequiresDeviceAuthentication() {
        XCTAssertEqual(EndVoiceActivityIntent.authenticationPolicy, .requiresLocalDeviceAuthentication)
        XCTAssertFalse(EndVoiceActivityIntent.isDiscoverable)
    }

    @MainActor func testOldActivityCannotStopAnUnrelatedSession() async {
        let controller = VoiceLiveActivityController()
        var stopped = false
        controller.bind { stopped = true }
        await VoiceActivityActions.end?("old-activity")
        XCTAssertFalse(stopped)
        VoiceActivityActions.end = nil
    }
}
