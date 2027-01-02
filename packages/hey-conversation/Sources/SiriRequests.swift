import Foundation
import Observation

@MainActor @Observable final class SiriRequests {
    static let shared = SiriRequests()

    enum Action: Equatable {
        case call
        case ask(String)
    }

    struct Request: Identifiable, Equatable {
        let id = UUID()
        let action: Action
    }

    // Keep cold-launch requests until the foreground app has a connected chat.
    private(set) var pending: [Request] = []

    func enqueue(_ action: Action) {
        pending.append(Request(action: action))
    }

    // Consume before starting asynchronous work so scene/readiness updates cannot replay it.
    func consume(id: UUID) -> Action? {
        guard let index = pending.firstIndex(where: { $0.id == id }) else { return nil }
        return pending.remove(at: index).action
    }
}
