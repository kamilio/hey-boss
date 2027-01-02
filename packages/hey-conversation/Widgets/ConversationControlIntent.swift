import AppIntents

enum ConversationDestination: String, AppEnum {
    case chat
    case call

    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Conversation"
    static let caseDisplayRepresentations: [Self: DisplayRepresentation] = [
        .chat: "Open Chat",
        .call: "Call Hey Boss"
    ]
}

// OpenIntent must belong to both the app and widget targets so it runs in the app.
struct ConversationControlIntent: OpenIntent {
    static let title: LocalizedStringResource = "Open Hey Conversation"
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresLocalDeviceAuthentication
    static let isDiscoverable = false

    @Parameter(title: "Conversation")
    var target: ConversationDestination

    init() {}
    init(target: ConversationDestination) { self.target = target }

    @MainActor func perform() async throws -> some IntentResult {
        if target == .call { SiriRequests.shared.enqueue(.call) }
        return .result()
    }
}
