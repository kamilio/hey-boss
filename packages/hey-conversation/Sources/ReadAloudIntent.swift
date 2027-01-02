import AppIntents
import Foundation

struct ReadAloudIntent: AudioPlaybackIntent {
    static var title: LocalizedStringResource = "Read Aloud"
    static var description = IntentDescription("Read shared text or a web article using this iPhone’s voice. In a Share Sheet shortcut, pass Shortcut Input as Text or URL. Web links are fetched directly; nothing is sent to a chat.")
    static var openAppWhenRun = true
    static var authenticationPolicy: IntentAuthenticationPolicy = .requiresLocalDeviceAuthentication

    @Parameter(title: "Text or URL", inputConnectionBehavior: .connectToPreviousIntentResult)
    var input: String

    static var parameterSummary: some ParameterSummary {
        Summary("Read \(\.$input) aloud")
    }

    @MainActor func perform() async throws -> some IntentResult {
        try await ReadAloudRequests.shared.read(input)
        return .result()
    }
}
