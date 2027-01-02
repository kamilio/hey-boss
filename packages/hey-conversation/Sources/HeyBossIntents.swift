import AppIntents
import Foundation

struct CallHeyBossIntent: AppIntent {
    static var title: LocalizedStringResource = "Call Hey Boss"
    static var description = IntentDescription("Open your current chat and start a live voice conversation.")
    static var openAppWhenRun = true
    static var authenticationPolicy: IntentAuthenticationPolicy = .requiresLocalDeviceAuthentication

    @MainActor func perform() async throws -> some IntentResult & ProvidesDialog {
        SiriRequests.shared.enqueue(.call)
        return .result(dialog: "Opening Hey Boss for voice.")
    }
}

struct AskHeyBossIntent: AppIntent {
    static var title: LocalizedStringResource = "Ask Hey Boss"
    static var description = IntentDescription("Send a request to Hey Boss in your current chat.")
    static var openAppWhenRun = true
    static var authenticationPolicy: IntentAuthenticationPolicy = .requiresLocalDeviceAuthentication

    @Parameter(title: "Request", requestValueDialog: "What would you like to ask Hey Boss?")
    var request: String

    static var parameterSummary: some ParameterSummary {
        Summary("Ask Hey Boss \(\.$request)")
    }

    @MainActor func perform() async throws -> some IntentResult & ProvidesDialog {
        let text = request.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            throw $request.needsValueError("What would you like to ask Hey Boss?")
        }
        SiriRequests.shared.enqueue(.ask(text))
        return .result(dialog: "Opening Hey Boss with your request.")
    }
}

struct HeyBossShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: CallHeyBossIntent(),
            phrases: ["Call \(.applicationName)", "Talk to \(.applicationName)"],
            shortTitle: "Call Hey Boss",
            systemImageName: "waveform"
        )
        AppShortcut(
            intent: AskHeyBossIntent(),
            phrases: ["Ask \(.applicationName)", "Ask \(.applicationName) a question"],
            shortTitle: "Ask Hey Boss",
            systemImageName: "bubble.left"
        )
    }
}
