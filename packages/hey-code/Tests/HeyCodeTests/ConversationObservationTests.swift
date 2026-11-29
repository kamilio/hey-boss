import Observation
import os
import XCTest
@testable import HeyCode

final class ConversationObservationTests: XCTestCase {
    @MainActor func testMessageRefreshDoesNotInvalidateUnchangedConversationMetadata() async throws {
        let store = try await HistoryStore(path: ":memory:")
        try await store.write(["projects": [["id": "p", "title": "Project"]], "threads": [
            ["id": "t", "projectId": "p", "title": "Chat", "provider": "codex", "status": "running", "model": "first", "effort": "medium", "goal": ["objective": "Finish", "status": "active", "tokensUsed": 10]],
            ["id": "child", "projectId": "p", "parentId": "t", "title": "Worker", "provider": "claude", "status": "running"],
        ]])
        let model = ConversationModel(store: store)
        await model.open("t")
        let metadataChanges = OSAllocatedUnfairLock(initialState: 0)
        let transcriptChanges = OSAllocatedUnfairLock(initialState: 0)
        for index in 0..<20 {
            withObservationTracking {
                _ = model.thread?.projectId
                _ = model.subagents
            } onChange: { metadataChanges.withLock { $0 += 1 } }
            withObservationTracking { _ = model.items } onChange: { transcriptChanges.withLock { $0 += 1 } }
            try await store.write(["messages": [["threadId": "t", "id": "reply", "kind": "assistant", "text": "Streaming reply \(index)"]]])
            await model.refreshLatest()
            XCTAssertEqual(model.items.last?.text, "Streaming reply \(index)")
        }
        XCTAssertEqual(metadataChanges.withLock { $0 }, 0, "Message-only refreshes must not invalidate the workspace's project identity or subagent controls")
        XCTAssertEqual(transcriptChanges.withLock { $0 }, 20, "Every changed reply must still reach the transcript")

        let changed = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking { _ = model.thread; _ = model.subagents } onChange: { changed.withLock { $0 = true } }
        try await store.write(["threads": [
            ["id": "t", "projectId": "p", "title": "Renamed", "provider": "codex", "status": "waiting", "model": "second", "effort": "high", "goal": ["objective": "Finish the next step", "status": "paused", "tokensUsed": 11]],
            ["id": "child", "projectId": "p", "parentId": "t", "title": "Finished worker", "provider": "claude", "status": "completed"],
        ]])
        await model.refreshLatest()
        XCTAssertTrue(changed.withLock { $0 }, "Actual metadata changes must still invalidate their controls")
        XCTAssertEqual(model.thread?.title, "Renamed"); XCTAssertEqual(model.thread?.status, "waiting")
        XCTAssertEqual(model.thread?.model, "second"); XCTAssertEqual(model.thread?.effort, "high")
        XCTAssertEqual(model.thread?.goal?.status, "paused"); XCTAssertEqual(model.thread?.goal?.tokensUsed, 11)
        XCTAssertEqual(model.subagents.first?.title, "Finished worker"); XCTAssertEqual(model.subagents.first?.status, "completed")

        let childChanged = OSAllocatedUnfairLock(initialState: false)
        let parentChanged = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking { _ = model.subagents } onChange: { childChanged.withLock { $0 = true } }
        withObservationTracking { _ = model.thread } onChange: { parentChanged.withLock { $0 = true } }
        try await store.write(["threads": [
            ["id": "child", "projectId": "p", "parentId": "t", "title": "Resumed worker", "provider": "claude", "status": "running"],
        ]])
        await model.refreshLatest()
        XCTAssertTrue(childChanged.withLock { $0 }, "Child-only changes must still update the subagent controls")
        XCTAssertFalse(parentChanged.withLock { $0 }, "Child-only changes must leave unchanged parent metadata alone")
        XCTAssertEqual(model.subagents.first?.title, "Resumed worker")
        XCTAssertEqual(model.subagents.first?.status, "running")
    }
}
