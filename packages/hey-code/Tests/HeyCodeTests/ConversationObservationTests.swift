import AppKit
import Observation
import os
import XCTest
@testable import HeyCode

final class ConversationObservationTests: XCTestCase {
    @MainActor func testCatalogRefreshUpdatesOpenUnboundChatWithoutDisturbingReading() async throws {
        _ = NSApplication.shared
        for local in [true, false] {
            let store = try await HistoryStore(path: ":memory:")
            var target: [String: Any] = ["id": "p", "host": local ? "local" : "server", "node_id": "owner", "cwd": "/owner/project", "repository": "owner/repo", "title": "Project", "local": local, "icon": "old.png"]
            _ = try await store.json(["op": "executionTargets", "items": [target]])
            try await store.write(["threads": [["id": "t", "projectId": "p", "title": "Chat", "provider": "codex", "status": "idle"]], "messages": (0..<200).map { ["threadId": "t", "id": "m\($0)", "kind": "assistant", "text": "Message \($0)\n\nA reply in a long conversation."] }])
            let navigation = NavigationModel(store: store), conversation = ConversationModel(store: store)
            // This chat has no provider session to poll; catalog changes must reach it independently.
            conversation.connectExecution(NativeAgentExecution(store: store, executable: URL(fileURLWithPath: "/usr/bin/false")))
            await navigation.refresh(); await conversation.open("t")
            let window = HeyCodeWindow(navigation: navigation, conversation: conversation)
            window.makeKeyAndOrderFront(nil)
            defer { conversation.suspendExecutionPolling(); window.close() }
            func settle() async throws {
                try await Task.sleep(for: .milliseconds(100))
                window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded()
            }
            func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
            conversation.draft = "Keep my unsent reply"
            try await settle()
            let table = try XCTUnwrap(descendants(try XCTUnwrap(window.contentView)).compactMap { $0 as? NSTableView }.first { $0.accessibilityIdentifier() == "conversation-transcript" })
            let scroll = try XCTUnwrap(table.enclosingScrollView)
            let event = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: 360, wheel2: 0, wheel3: 0))
            scroll.scrollWheel(with: try XCTUnwrap(NSEvent(cgEvent: event)))
            try await settle()
            XCTAssertFalse(conversation.followsLatest)
            let offset = scroll.contentView.bounds.minY, items = conversation.items, revision = conversation.revision
            let catalogRevision = navigation.catalogRevision
            target["icon"] = "new.png"
            _ = try await store.json(["op": "executionTargets", "items": [target]])
            await navigation.refresh()
            for _ in 0..<20 {
                try await settle()
                if conversation.project?.iconSource?.icon == "new.png" { break }
            }
            XCTAssertGreaterThan(navigation.catalogRevision, catalogRevision)
            XCTAssertEqual(conversation.project?.iconSource?.icon, "new.png")
            XCTAssertEqual(conversation.draft, "Keep my unsent reply")
            XCTAssertEqual(conversation.items, items)
            XCTAssertEqual(conversation.revision, revision)
            XCTAssertEqual(scroll.contentView.bounds.minY, offset, accuracy: 1)
            XCTAssertFalse(conversation.followsLatest)
            XCTAssertNil(conversation.error, "Refreshing an unbound chat must not launch a provider process")
        }
    }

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
