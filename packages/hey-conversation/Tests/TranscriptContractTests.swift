import XCTest
@testable import HeyConversation

final class TranscriptContractTests: XCTestCase {
    private func fixture(_ path: String, _ fields: [String: Any]) async throws -> [String: Any] {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:4787" + path)!)
        request.httpMethod = "POST"
        request.setValue("https://127.0.0.1:4788", forHTTPHeaderField: "Origin")
        request.setValue("Bearer fixture-token", forHTTPHeaderField: "Authorization")
        request.httpBody = try JSONSerialization.data(withJSONObject: fields)
        let (data, response) = try await URLSession.shared.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    @MainActor func testNativeVerificationAndBothRoutesRequestOriginalMarkdown() async throws {
        _ = try await fixture("/control", ["reset": true, "richContent": true])
        let connection = try Connection.profile(await fixtureProfile())
        let source = try String(contentsOf: XCTUnwrap(Bundle(for: Self.self).url(forResource: "rich-content", withExtension: "md")), encoding: .utf8)
        let browser = try await fixture("/api", ["action": "state"])
        let browserMessage = try XCTUnwrap((browser["messages"] as? [[String: Any]])?.first)
        XCTAssertNil(browserMessage["text"], "The fixture must match the real backend's default HTML response.")
        XCTAssertNotNil(browserMessage["html"] as? String)

        func check(_ value: [String: Any]) throws {
            let snapshot = try JSONDecoder().decode(Snapshot.self, from: JSONSerialization.data(withJSONObject: value))
            let message = try XCTUnwrap(snapshot.messages?.first)
            XCTAssertEqual(message.text, source)
            XCTAssertNil(message.html, "Native rendering must receive the original Markdown, not a converted HTML copy.")
        }
        let local = Transport(connection)
        defer { local.close() }
        try check(await local.verify())
        try check(await local.api(["action": "state"]))
        XCTAssertEqual(local.route, "Wi-Fi")
        local.close()

        var remoteConnection = connection
        remoteConnection.remote?.local_url = nil
        let remote = Transport(remoteConnection)
        defer { remote.close() }
        try check(await remote.verify())
        try check(await remote.api(["action": "state"]))
        XCTAssertEqual(remote.route, "Private tunnel")
    }
}
