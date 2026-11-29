import XCTest
@testable import HeyCode

final class StopTests: XCTestCase {
    private func seeded() async throws -> HistoryStore {
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": [["id": "p", "title": "Project"]], "threads": [
            ["id": "a", "projectId": "p", "title": "First", "provider": "codex", "status": "running"],
            ["id": "b", "projectId": "p", "title": "Second", "provider": "claude", "status": "running"],
        ]])
        return store
    }

    @MainActor func testStopAcknowledgementWaitsForInactiveMetadataThenBrieflyLands() async throws {
        let store = try await seeded(), model = ConversationModel(store: store)
        await model.open("a")
        var targets: [String] = []
        model.actions.stop = { targets.append($0) }
        await model.stop()
        XCTAssertEqual(targets, ["a"])
        XCTAssertTrue(model.stopPhase == .pending, "Callback acknowledgement alone does not mean the agent stopped")
        XCTAssertTrue(model.active)
        await model.stop()
        XCTAssertEqual(targets, ["a"], "A pending stop must not send duplicate requests")
        await model.refreshLatest()
        XCTAssertTrue(model.stopPhase == .pending, "Unchanged active metadata keeps the stop pending")
        try await store.write(["threads": [["id": "a", "projectId": "p", "title": "First", "provider": "codex", "status": "completed"]]])
        await model.refreshLatest()
        XCTAssertFalse(model.active); XCTAssertTrue(model.stopPhase == .landed)
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertTrue(model.stopPhase == .landed, "The completion indication remains visible briefly")
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertNil(model.stopPhase)
        XCTAssertNil(model.error)
    }

    @MainActor func testStopCapturesThreadAndRestoresOnlyThatThreadsPendingPhase() async throws {
        let store = try await seeded(), model = ConversationModel(store: store)
        await model.open("a")
        var targets: [String] = [], finishes: [String: CheckedContinuation<Void, Error>] = [:]
        defer { for finish in finishes.values { finish.resume() } }
        model.actions.stop = { id in
            targets.append(id)
            try await withCheckedThrowingContinuation { finishes[id] = $0 }
        }
        let first = Task { await model.stop() }
        for _ in 0..<100 { if finishes["a"] != nil { break }; try await Task.sleep(for: .milliseconds(2)) }
        XCTAssertTrue(model.stopPhase == .pending)
        await model.open("b")
        XCTAssertNil(model.stopPhase, "A different chat does not inherit another chat's pending stop")
        let second = Task { await model.stop() }
        for _ in 0..<100 { if finishes["b"] != nil { break }; try await Task.sleep(for: .milliseconds(2)) }
        XCTAssertEqual(targets, ["a", "b"])
        await model.open("a")
        XCTAssertTrue(model.stopPhase == .pending, "Returning to a chat with an in-flight callback restores its pending state")
        await model.open("b")
        XCTAssertTrue(model.stopPhase == .pending)
        model.error = "Current conversation error"
        let old = try XCTUnwrap(finishes.removeValue(forKey: "a"))
        old.resume(throwing: CodeError(message: "Old conversation stop failed")); await first.value
        XCTAssertEqual(model.thread?.id, "b"); XCTAssertTrue(model.stopPhase == .pending)
        XCTAssertTrue(model.pending.contains("stop:b"))
        XCTAssertEqual(model.error, "Current conversation error", "A late error from another conversation must not replace the current error")
        let current = try XCTUnwrap(finishes.removeValue(forKey: "b"))
        current.resume(); await second.value
        XCTAssertTrue(model.stopPhase == .pending)
        await model.open("a")
        XCTAssertNil(model.stopPhase, "A finished callback does not reappear as pending after a thread switch")
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertNil(model.stopPhase)
    }

    @MainActor func testConfirmedStopLetsReplacementRunStopBeforeOldCallbackReturns() async throws {
        let store = try await seeded(), model = ConversationModel(store: store)
        await model.open("a")
        var finishes: [CheckedContinuation<Void, Error>] = [], targets: [String] = []
        defer { for finish in finishes { finish.resume() } }
        model.actions.stop = { id in
            targets.append(id)
            try await withCheckedThrowingContinuation { finishes.append($0) }
        }
        let first = Task { await model.stop() }
        for _ in 0..<100 { if finishes.count == 1 { break }; try await Task.sleep(for: .milliseconds(2)) }
        XCTAssertTrue(model.stopPhase == .pending); XCTAssertTrue(model.pending.contains("stop:a"))
        try await store.write(["threads": [["id": "a", "projectId": "p", "title": "First", "provider": "codex", "status": "completed"]]])
        await model.refreshLatest()
        XCTAssertTrue(model.stopPhase == .landed)
        XCTAssertFalse(model.pending.contains("stop:a"), "Confirmed inactive metadata releases the old request even while its callback remains suspended")
        try await store.write(["threads": [["id": "a", "projectId": "p", "title": "First", "provider": "codex", "status": "running"]]])
        await model.refreshLatest()
        XCTAssertTrue(model.active); XCTAssertNil(model.stopPhase, "A replacement run does not inherit the completed run's stop state")
        let second = Task { await model.stop() }
        for _ in 0..<100 { if finishes.count == 2 { break }; try await Task.sleep(for: .milliseconds(2)) }
        XCTAssertEqual(targets, ["a", "a"], "The replacement run can stop before the first callback returns")
        XCTAssertTrue(model.stopPhase == .pending); XCTAssertTrue(model.pending.contains("stop:a"))
        let obsolete = try XCTUnwrap(finishes.first); finishes.removeFirst()
        obsolete.resume(throwing: CodeError(message: "Late failure from the completed run")); await first.value
        XCTAssertNil(model.error)
        XCTAssertTrue(model.stopPhase == .pending); XCTAssertTrue(model.pending.contains("stop:a"), "The old callback cannot release the replacement request's lock")
        try await Task.sleep(for: .milliseconds(550))
        XCTAssertTrue(model.stopPhase == .pending, "The old landed timer cannot clear the replacement request")
        let current = try XCTUnwrap(finishes.first); finishes.removeFirst()
        current.resume(); await second.value
        XCTAssertTrue(model.stopPhase == .pending); XCTAssertNil(model.error)
        try await store.write(["threads": [["id": "a", "projectId": "p", "title": "First", "provider": "codex", "status": "completed"]]])
        await model.refreshLatest()
        XCTAssertTrue(model.stopPhase == .landed)
    }

    @MainActor func testTimedOutStopRetriesIgnoreOldSuccessAndFailure() async throws {
        let store = try await seeded()
        let success = ConversationModel(store: store), failure = ConversationModel(store: store)
        await success.open("a"); await failure.open("a")
        var successFinishes: [CheckedContinuation<Void, Error>] = [], failureFinishes: [CheckedContinuation<Void, Error>] = []
        var successCalls = 0, failureCalls = 0
        defer {
            for finish in successFinishes { finish.resume() }
            for finish in failureFinishes { finish.resume() }
        }
        success.actions.stop = { id in
            XCTAssertEqual(id, "a"); successCalls += 1
            try await withCheckedThrowingContinuation { successFinishes.append($0) }
        }
        failure.actions.stop = { id in
            XCTAssertEqual(id, "a"); failureCalls += 1
            try await withCheckedThrowingContinuation { failureFinishes.append($0) }
        }
        let oldSuccess = Task { await success.stop() }, oldFailure = Task { await failure.stop() }
        for _ in 0..<100 {
            if successFinishes.count == 1 && failureFinishes.count == 1 { break }
            try await Task.sleep(for: .milliseconds(2))
        }
        XCTAssertTrue(success.stopPhase == .pending); XCTAssertTrue(failure.stopPhase == .pending)
        // Both real production timers run during this single ten-second wait.
        try await Task.sleep(for: .seconds(10))
        for _ in 0..<100 {
            if success.stopPhase == .timedOut && failure.stopPhase == .timedOut { break }
            try await Task.sleep(for: .milliseconds(2))
        }
        XCTAssertTrue(success.stopPhase == .timedOut); XCTAssertTrue(failure.stopPhase == .timedOut)
        XCTAssertTrue(success.active); XCTAssertTrue(failure.active)
        let retrySuccess = Task { await success.stop() }, retryFailure = Task { await failure.stop() }
        for _ in 0..<100 {
            if successFinishes.count == 2 && failureFinishes.count == 2 { break }
            try await Task.sleep(for: .milliseconds(2))
        }
        XCTAssertEqual(successCalls, 2); XCTAssertEqual(failureCalls, 2)
        XCTAssertTrue(success.stopPhase == .pending); XCTAssertTrue(failure.stopPhase == .pending)
        success.error = "Newer operation error"; failure.error = "Another newer error"
        let succeeded = try XCTUnwrap(successFinishes.first), failed = try XCTUnwrap(failureFinishes.first)
        successFinishes.removeFirst(); failureFinishes.removeFirst()
        succeeded.resume(); failed.resume(throwing: CodeError(message: "Obsolete stop failure"))
        await oldSuccess.value; await oldFailure.value
        XCTAssertTrue(success.stopPhase == .pending); XCTAssertTrue(failure.stopPhase == .pending)
        XCTAssertTrue(success.pending.contains("stop:a")); XCTAssertTrue(failure.pending.contains("stop:a"))
        XCTAssertEqual(success.error, "Newer operation error"); XCTAssertEqual(failure.error, "Another newer error")
        success.actions.stop = { _ in successCalls += 1 }; failure.actions.stop = { _ in failureCalls += 1 }
        await success.stop(); await failure.stop()
        XCTAssertEqual(successCalls, 2); XCTAssertEqual(failureCalls, 2, "Old callback completion must not unlock the newer pending request")
        let nextSuccess = try XCTUnwrap(successFinishes.first), nextFailure = try XCTUnwrap(failureFinishes.first)
        successFinishes.removeFirst(); failureFinishes.removeFirst()
        nextSuccess.resume(); nextFailure.resume()
        await retrySuccess.value; await retryFailure.value
        XCTAssertTrue(success.stopPhase == .pending); XCTAssertTrue(failure.stopPhase == .pending)
        try await store.write(["threads": [["id": "a", "projectId": "p", "title": "First", "provider": "codex", "status": "completed"]]])
        await success.refreshLatest(); await failure.refreshLatest()
        XCTAssertTrue(success.stopPhase == .landed); XCTAssertTrue(failure.stopPhase == .landed)
    }
}
