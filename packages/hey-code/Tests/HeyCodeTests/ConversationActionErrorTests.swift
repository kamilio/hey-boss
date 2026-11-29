import XCTest
@testable import HeyCode

final class ConversationActionErrorTests: XCTestCase {
    @MainActor private func conversation() async throws -> ConversationModel {
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": [["id": "p", "title": "Project"]], "threads": [
            ["id": "t", "projectId": "p", "title": "Chat", "provider": "codex", "model": "first", "status": "running", "goal": ["objective": "Finish", "status": "active"]],
        ]])
        let model = ConversationModel(store: store)
        model.models = [ChatModel(id: "first", provider: "codex", title: "First", efforts: []), ChatModel(id: "second", provider: "codex", title: "Second", efforts: [])]
        await model.open("t")
        return model
    }

    @MainActor func testSuccessfulSendAndGoalRetriesClearTheirPreviousErrors() async throws {
        let model = try await conversation()
        defer { model.actions = ChatActions() }
        model.draft = "Keep this reply"
        model.actions.send = { _, _, _ in throw CodeError(message: "Disconnected") }
        await model.send()
        XCTAssertEqual(model.error, "Disconnected"); XCTAssertEqual(model.draft, "Keep this reply")
        model.draft = ""
        await model.send()
        XCTAssertEqual(model.error, "Disconnected", "An ignored empty Send is not a retry")
        model.draft = "Retry this reply"
        var sent: [String] = []
        model.actions.send = { _, text, _ in
            XCTAssertNil(model.error, "A valid retry dismisses the previous failure before waiting for the host")
            sent.append(text)
        }
        await model.send()
        XCTAssertEqual(sent, ["Retry this reply"]); XCTAssertEqual(model.draft, ""); XCTAssertNil(model.error)

        model.actions.goal = { _, _, _ in throw CodeError(message: "Goal unavailable") }
        await model.setGoal(objective: "Finish", status: "paused")
        XCTAssertEqual(model.error, "Goal unavailable"); XCTAssertEqual(model.thread?.goal?.status, "active")
        let store = model.store
        model.actions.goal = { id, objective, status in
            XCTAssertNil(model.error)
            try await store.write(["threads": [["id": id, "projectId": "p", "title": "Chat", "provider": "codex", "goal": ["objective": objective, "status": status]]]])
        }
        await model.setGoal(objective: "Finish", status: "paused")
        XCTAssertEqual(model.thread?.goal?.status, "paused"); XCTAssertNil(model.error)
    }

    @MainActor func testDelayedModelSuccessPreservesANewerActionFailure() async throws {
        let model = try await conversation(), store = model.store
        model.draft = "Keep the draft"
        model.error = "Previous model request failed"
        var finish: CheckedContinuation<Void, Never>?
        defer { finish?.resume() }
        model.actions.configureModel = { id, choice, _ in
            await withCheckedContinuation { finish = $0 }
            try await store.write(["threads": [["id": id, "projectId": "p", "title": "Chat", "provider": "codex", "model": choice]]])
        }
        let changing = Task { await model.configureModel(id: "second", effort: nil) }
        for _ in 0..<100 { if finish != nil { break }; try await Task.sleep(for: .milliseconds(2)) }
        XCTAssertTrue(model.configuringModel)
        XCTAssertNil(model.error, "The new model request clears the previous failure when it starts")
        model.actions.goal = { _, _, _ in throw CodeError(message: "New goal request failed") }
        await model.setGoal(objective: "Finish", status: "paused")
        XCTAssertEqual(model.error, "New goal request failed")
        let pending = try XCTUnwrap(finish); finish = nil; pending.resume()
        await changing.value
        XCTAssertEqual(model.thread?.model, "second"); XCTAssertFalse(model.configuringModel)
        XCTAssertEqual(model.error, "New goal request failed", "An older successful callback must not dismiss a later action's error")
        XCTAssertEqual(model.draft, "Keep the draft")
    }
}
