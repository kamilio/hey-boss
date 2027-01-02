import ActivityKit
import AppIntents
import Foundation

struct VoiceActivityAttributes: ActivityAttributes {
    // Never put chat IDs, titles, transcripts, or connection details in ActivityKit.
    let startedAt: Date

    struct ContentState: Codable, Hashable {
        enum Phase: String, Codable {
            case starting, listening, thinking, speaking, muted, paused, reconnecting, active

            var title: String {
                switch self {
                case .starting: "Starting voice"
                case .listening: "Listening"
                case .thinking: "Thinking"
                case .speaking: "Speaking"
                case .muted: "Microphone muted"
                case .paused: "Listening paused"
                case .reconnecting: "Reconnecting"
                case .active: "Voice active"
                }
            }

            var symbol: String {
                switch self {
                case .muted: "mic.slash.fill"
                case .paused: "pause.fill"
                case .reconnecting: "wifi.exclamationmark"
                case .thinking, .starting: "ellipsis"
                case .speaking: "speaker.wave.2.fill"
                case .listening, .active: "waveform"
                }
            }
        }

        let phase: Phase

        init(phase: String, muted: Bool, paused: Bool) {
            if phase == "starting" { self.phase = .starting }
            else if phase == "reconnecting" { self.phase = .reconnecting }
            else if muted { self.phase = .muted }
            else if paused { self.phase = .paused }
            else if phase == "recording" { self.phase = .listening }
            else { self.phase = Phase(rawValue: phase) ?? .active }
        }
    }
}

// LiveActivityIntent runs in the app process. The widget never receives the store.
@MainActor enum VoiceActivityActions {
    static var end: ((String) async -> Void)?
}

struct EndVoiceActivityIntent: LiveActivityIntent {
    static var title: LocalizedStringResource = "End voice"
    static var authenticationPolicy: IntentAuthenticationPolicy = .requiresLocalDeviceAuthentication
    static var isDiscoverable = false

    @Parameter(title: "Activity") var activityID: String

    init() {}
    init(activityID: String) { self.activityID = activityID }

    @MainActor func perform() async throws -> some IntentResult {
        await VoiceActivityActions.end?(activityID)
        for activity in Activity<VoiceActivityAttributes>.activities where activity.id == activityID {
            await activity.end(nil, dismissalPolicy: .immediate)
        }
        return .result()
    }
}
