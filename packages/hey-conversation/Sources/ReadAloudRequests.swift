import Foundation
import Observation

@MainActor @Observable final class ReadAloudRequests {
    static let shared = ReadAloudRequests()

    struct Request: Identifiable {
        let id = UUID()
        let input: String
        let player: ReadAloudPlayer
    }

    private(set) var request: Request?
    private var completion: CheckedContinuation<Void, Error>?
    private var reading: Task<Void, Never>?

    func read(_ input: String) async throws {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw ReadAloudError.empty }
        guard request == nil else { throw ConversationError("Stop the current reading before starting another.") }
        let next = Request(input: text, player: ReadAloudPlayer())
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await withCheckedThrowingContinuation { continuation in
                completion = continuation
                request = next
            }
        } onCancel: {
            Task { @MainActor in self.cancel(id: next.id) }
        }
    }

    // The foreground scene starts this independently of connection or chat readiness.
    func start(id: UUID, audioBusy: Bool) {
        guard let request, request.id == id, reading == nil else { return }
        guard !audioBusy else {
            finish(id: id, result: .failure(ConversationError("Stop conversation audio before reading aloud.")))
            return
        }
        reading = Task {
            do {
                let document = try await ReadAloudContent.resolve(request.input)
                try Task.checkCancellation()
                try await request.player.read(document)
                finish(id: id, result: .success(()))
            } catch {
                finish(id: id, result: .failure(error))
            }
        }
    }

    func cancel(id: UUID) {
        guard let request, request.id == id else { return }
        reading?.cancel()
        request.player.stop()
        finish(id: id, result: .failure(CancellationError()))
    }

    private func finish(id: UUID, result: Result<Void, Error>) {
        guard request?.id == id else { return }
        let continuation = completion
        completion = nil
        reading = nil
        request = nil
        continuation?.resume(with: result)
    }
}
