import XCTest
@testable import HeyCode

final class ConversationLoadingTests: XCTestCase {
    @MainActor func testHistoryPagingAllowsActionsWhileOpeningAnotherChatBlocksThem() async throws {
        for opening in [false, true] {
            let store = try await HistoryStore(path: ":memory:")
            try await store.write(["projects": [["id": "p", "title": "Project"]], "threads": [
                ["id": "a", "projectId": "p", "title": "First", "provider": "codex", "status": "running", "model": "first"],
                ["id": "b", "projectId": "p", "title": "Second", "provider": "claude"],
            ]])
            let model = ConversationModel(store: store)
            model.models = [ChatModel(id: "second", provider: "codex", title: "Second", efforts: [])]
            await model.open("a"); model.draft = "Keep the intended recipient"
            var sent: [String] = [], stopped: [String] = [], configured: [String] = []
            model.actions.send = { id, _, _ in sent.append(id) }
            model.actions.stop = { stopped.append($0) }
            model.actions.configureModel = { id, choice, _ in
                configured.append(id)
                try await store.write(["threads": [["id": id, "projectId": "p", "title": "First", "provider": "codex", "model": choice]]])
            }
            let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
            let held = Task.detached { await store.holdForRaceTest(entered: entered, release: release) }
            defer { release.signal() }
            XCTAssertEqual(entered.wait(timeout: .now() + 2), .success)
            let loading = Task {
                if opening { await model.open("b") }
                else { await model.page(older: true) }
            }
            for _ in 0..<100 { if model.loading { break }; await Task.yield() }
            XCTAssertTrue(model.loading); XCTAssertEqual(model.opening, opening)
            await model.send(); await model.stop()
            let configuring = Task { await model.configureModel(id: "second", effort: nil) }
            try await Task.sleep(for: .milliseconds(20))
            let expected = opening ? [] : ["a"]
            XCTAssertEqual(sent, expected); XCTAssertEqual(stopped, expected); XCTAssertEqual(configured, expected)
            XCTAssertEqual(model.draft, opening ? "Keep the intended recipient" : "")
            release.signal(); await held.value; await loading.value; await configuring.value
            XCTAssertFalse(model.loading); XCTAssertFalse(model.opening)
            XCTAssertEqual(model.thread?.id, opening ? "b" : "a")
            if !opening { XCTAssertEqual(model.thread?.model, "second") }
        }
    }
}
