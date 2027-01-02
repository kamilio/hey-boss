import XCTest
@testable import HeyConversation

final class PlaybackControlIntegrationTests: XCTestCase {
    @MainActor func testPauseSerializesCommandsAndDiscardsOlderPolls() async throws {
        _ = try await fixture(["reset": true])
        let connection = try Connection.profile(await fixtureProfile())
        try connection.save()
        try SavedConversation().save()
        let store = ConversationStore()
        defer { store.foreground(false); store.transport?.close() }
        await store.refresh()
        store.snapshot?.canPause = true

        _ = try await fixture(["deferIdleState": true, "deferActions": true])
        let stalePoll = Task { await store.refresh() }
        var status = try await fixture()
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while (status["pendingIdleStates"] as? Int ?? 0) == 0, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20)); status = try await fixture()
        }
        XCTAssertEqual(status["pendingIdleStates"] as? Int, 1)

        let pause = Task { await store.action("pause") }
        while (status["pendingActions"] as? [[String: Any]])?.isEmpty != false, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20)); status = try await fixture()
        }
        XCTAssertEqual(store.snapshot?.paused, true)
        await store.action("pause")
        status = try await fixture(["releaseIdleState": true])
        await stalePoll.value
        XCTAssertEqual(store.snapshot?.paused, true, "A poll captured before Pause must not undo its optimistic state.")
        XCTAssertEqual((status["actionRequests"] as? [[String: Any]])?.filter { $0["action"] as? String == "pause" }.count, 1)

        _ = try await fixture(["releaseActions": true])
        await pause.value
        XCTAssertEqual(store.snapshot?.paused, true)
    }

    private func fixture(_ fields: [String: Bool] = [:]) async throws -> [String: Any] {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:4787/control")!)
        request.httpMethod = "POST"
        request.httpBody = try JSONSerialization.data(withJSONObject: fields)
        let (data, _) = try await URLSession.shared.data(for: request)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }
}
