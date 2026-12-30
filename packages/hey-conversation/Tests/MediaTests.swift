import XCTest
@testable import HeyConversation

final class MediaTests: XCTestCase {
    private func fixture(_ fields: [String: Bool]) async throws {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:4787/control")!)
        request.httpMethod = "POST"; request.httpBody = try JSONSerialization.data(withJSONObject: fields)
        let (_, response) = try await URLSession.shared.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
    }

    @MainActor func testMediaSurvivesUnchangedPollsAndStaysInItsChat() async throws {
        try await fixture(["reset": true, "mediaContent": true])
        let profile = try await fixtureProfile()
        let store = ConversationStore()
        await store.disconnect(); await store.connect(profile); store.foreground(false)
        defer { store.transport?.close() }
        XCTAssertTrue(store.connected, store.notice)
        let visuals = try XCTUnwrap(store.snapshot?.visuals)
        XCTAssertEqual(visuals.map(\.kind), ["Mermaid", "Graphviz", "SVG", "Image", "Falstad"])
        await store.refresh()
        XCTAssertNil(store.snapshot?.messages)
        XCTAssertEqual(store.snapshot?.visuals, visuals, "An unchanged revision omits media metadata.")
        for visual in visuals {
            let payload = try await store.call("image", ["media": visual.id, "preferSVG": true])
            XCTAssertNotNil(payload[visual.kind == "Falstad" ? "falstad" : visual.kind == "Image" ? "png" : "svg"])
        }
        try await fixture(["remote": true, "localDown": true])
        await store.refresh() // Let the poll detect that Wi-Fi has gone away.
        let remote = try await store.call("image", ["media": visuals[0].id, "preferSVG": true])
        XCTAssertNotNil(remote["svg"], "Media must use the private tunnel when away from the Mac.")
        try await fixture(["remote": false, "localDown": false])
        try await fixture(["mediaContent": false])
        await store.refresh()
        XCTAssertEqual(store.snapshot?.visuals, [])
        try await fixture(["mediaContent": true])
        await store.refresh()
        await store.select(nil)
        XCTAssertEqual(store.snapshot?.visuals, [], "A new chat must never inherit the previous diagram.")
        await store.disconnect()
    }
}
