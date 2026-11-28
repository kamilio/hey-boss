import XCTest
@testable import HeyCode

final class HistoryTests: XCTestCase {
    func seeded() async throws -> HistoryStore {
        let store = try HistoryStore(path: ":memory:")
        try await store.write(["projects": [["id": "p", "title": "Project", "path": "/work/native", "environment": "Mac"]], "threads": [
            ["id": "a", "projectId": "p", "title": "First", "provider": "codex", "status": "running", "updatedAt": 2],
            ["id": "b", "projectId": "p", "title": "Second", "provider": "claude", "status": "completed", "updatedAt": 1],
        ]])
        for batch in 0..<3 {
            try await store.write(["messages": (0..<1000).map { i in ["threadId": "a", "id": "m\(batch * 1000 + i)", "kind": "assistant", "text": "Message \(batch * 1000 + i)"] }])
        }
        return store
    }
    func testRustBridgePagesAndErrors() async throws {
        let store = try await seeded()
        let projects: Page<Project> = try await store.call(["op": "projects", "query": "nat"])
        XCTAssertEqual(projects.items.map(\.id), ["p"])
        let page: TranscriptPage = try await store.call(["op": "messages", "threadId": "a"])
        XCTAssertEqual(page.items.count, 80); XCTAssertEqual(page.items.last?.id, "m2999"); XCTAssertTrue(page.hasOlder)
        do { let _: StoreStats = try await store.call(["op": "missing"]); XCTFail("invalid operation accepted") } catch { XCTAssertTrue(error.localizedDescription.contains("Unknown operation")) }
    }
    @MainActor func testLongHistoryRetainsOnlyBoundedWindow() async throws {
        let store = try await seeded(), model = ConversationModel(store: store)
        await model.open("a")
        for _ in 0..<20 { await model.page(older: true); XCTAssertLessThanOrEqual(model.items.count, 160) }
        XCTAssertTrue(model.hasNewer); XCTAssertTrue(model.hasOlder)
        let oldFirst = model.items.first!.sequence
        await model.page(older: false); XCTAssertGreaterThan(model.items.first!.sequence, oldFirst)
        await model.open("b"); XCTAssertEqual(model.items.count, 0); XCTAssertEqual(model.thread?.provider, "claude")
    }
    @MainActor func testDraftIsolationAndFailedSend() async throws {
        let store = try await seeded(), model = ConversationModel(store: store)
        await model.open("a"); model.draft = "Keep this"
        model.actions.send = { _, _, _ in throw CodeError(message: "Disconnected") }
        await model.send(); XCTAssertEqual(model.draft, "Keep this"); XCTAssertEqual(model.error, "Disconnected")
        await model.open("b"); model.draft = "Other draft"
        await model.open("a"); XCTAssertEqual(model.draft, "Keep this")
        var delivered: [String] = []
        model.actions.send = { id, text, mode in delivered = [id, text, mode] }
        await model.send(); XCTAssertEqual(delivered, ["a", "Keep this", "steer"]); XCTAssertEqual(model.draft, "")
        await model.open("b"); XCTAssertEqual(model.draft, "Other draft")
    }
    @MainActor func testNavigationDoesNotObserveStreamingModel() async throws {
        let store = try await seeded(), navigation = NavigationModel(store: store), conversation = ConversationModel(store: store)
        await navigation.refresh(); let revision = navigation.revision
        await conversation.open("a")
        try await store.write(["messages": [["threadId": "a", "id": "stream", "kind": "assistant", "text": "Streaming"]]])
        await conversation.refreshLatest()
        XCTAssertEqual(navigation.revision, revision)
        XCTAssertEqual(conversation.items.last?.text, "Streaming")
    }
}
