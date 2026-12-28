import XCTest
@testable import HeyConversation

@MainActor func fixtureProfile() async throws -> String {
    var request = URLRequest(url: URL(string: "http://127.0.0.1:4787/test-profile")!)
    request.httpMethod = "POST"
    request.httpBody = try JSONSerialization.data(withJSONObject: ["public_key": Connection.identity().publicKey.rawRepresentation.base64EncodedString()])
    let (data, response) = try await URLSession.shared.data(for: request)
    guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw ConversationError("Fixture profile enrollment failed.") }
    return String(decoding: data, as: UTF8.self)
}

final class ProfileTests: XCTestCase {
    private func encoded(_ profile: [String: Any]) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: profile), as: UTF8.self)
    }
    private func profile() throws -> [String: Any] {
        ["public_key": try Connection.identity().publicKey.rawRepresentation.base64EncodedString(),
         "bridge_url": "wss://conversation.example/tunnel", "router_public_key": Data(repeating: 1, count: 32).base64EncodedString(),
         "tunnel_address": "10.42.0.2", "backend_url": "https://backend.internal:4785/", "backend_address": "10.42.0.1",
         "token": "test-token", "local_url": "https://conversation.example:8443"]
    }
    @MainActor private func resetFixture() async throws {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:4787/control")!)
        request.httpMethod = "POST"; request.httpBody = Data("{\"reset\":true}".utf8)
        _ = try await URLSession.shared.data(for: request)
    }
    func testProfileUsesPersistentLocalIdentityAndSeparateOrigins() throws {
        let first = try Connection.identity()
        let second = try Connection.identity()
        XCTAssertEqual(first.rawRepresentation, second.rawRepresentation)
        XCTAssertEqual(try Connection.pairingCommand(), "hey-boss chat web --pair-browser " + first.publicKey.rawRepresentation.base64EncodedString())
        let connection = try Connection.profile(encoded(profile()))
        XCTAssertEqual(connection.privateKey, first.rawRepresentation.base64EncodedString())
        XCTAssertEqual(connection.origin.absoluteString, "https://conversation.example")
        XCTAssertEqual(connection.localOrigin?.absoluteString, "https://conversation.example:8443")
        XCTAssertEqual(connection.remote?.backend_url, "https://backend.internal:4785/")
        var explicitPort = try profile()
        explicitPort["bridge_url"] = "wss://Conversation.Example:443/tunnel"
        XCTAssertEqual(try Connection.profile(encoded(explicitPort)).origin.absoluteString, "https://conversation.example")
        var changed = try profile()
        changed["bridge_url"] = "wss://new-ip.example/tunnel"
        changed["local_url"] = "https://new-ip.example:8443"
        XCTAssertEqual(try Connection.profile(encoded(changed)).storageID, connection.storageID)
        changed["local_url"] = nil
        XCTAssertNil(try Connection.profile(encoded(changed)).localOrigin)
    }
    func testProfileRejectsIdentityAndRoutingTampering() throws {
        let invalid: [(String, Any)] = [
            ("public_key", Data(repeating: 3, count: 32).base64EncodedString()),
            ("private_key", "must-not-be-imported"),
            ("bridge_url", "ws://conversation.example/tunnel"),
            ("bridge_url", "wss://user:password@conversation.example/tunnel"),
            ("bridge_url", "wss://conversation.example/tunnel#fragment"),
            ("backend_url", "http://backend.internal/"),
            ("backend_url", "https://backend.internal/api"),
            ("backend_url", "https://backend.internal/?token=secret"),
            ("local_url", "https://another.example:8443"),
            ("local_url", "https://conversation.example:443"),
            ("local_url", "https://conversation.example:8443/api"),
            ("tunnel_address", "10.42.0.256"),
            ("backend_address", "010.42.0.1"),
            ("dns_server", "localhost"),
            ("router_public_key", Data(repeating: 0, count: 32).base64EncodedString()),
            ("router_public_key", "bad"),
            ("token", "token\r\nInjected: yes"),
            ("ca_certificate", "")
        ]
        for (field, value) in invalid {
            var next = try profile(); next[field] = value
            XCTAssertThrowsError(try Connection.profile(encoded(next)), field)
        }
        XCTAssertThrowsError(try Connection.profile("https://mac.local:4785/#pair=0123456789abcdef0123456789abcdef"))
    }
    @MainActor func testClosedTransportCannotReconnect() async throws {
        let transport = Transport(try Connection.profile(encoded(profile())))
        transport.close()
        do { _ = try await transport.api(["action": "state"]); XCTFail("Closed transport reconnected") }
        catch { XCTAssertTrue(error is CancellationError) }
        do { _ = try await transport.verify(); XCTFail("Closed transport verified") }
        catch { XCTAssertTrue(error is CancellationError) }
    }
    @MainActor func testProfileMustAuthenticateAndValidateRustTLSBeforeSave() async throws {
        try await resetFixture()
        let text = try await fixtureProfile()
        let store = ConversationStore()
        await store.disconnect()
        await store.connect(text)
        XCTAssertTrue(store.connected, store.notice)
        let accepted = try XCTUnwrap(Connection.load())
        XCTAssertEqual(accepted.origin.absoluteString, "https://localhost:4788")
        XCTAssertEqual(accepted.localOrigin?.absoluteString, "https://localhost:8443")
        var profile = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        profile["token"] = "rejected-token"
        await store.connect(try encoded(profile))
        XCTAssertFalse(store.notice.isEmpty)
        XCTAssertEqual(try Connection.load()?.remote?.token, accepted.remote?.token)
        profile["token"] = accepted.remote?.token
        profile["backend_url"] = "https://backend.internal:8444/"
        await store.connect(try encoded(profile))
        XCTAssertTrue(store.notice.lowercased().contains("certificate"), store.notice)
        XCTAssertEqual(try Connection.load()?.storageID, accepted.storageID)
        await store.disconnect()
    }
    @MainActor func testRePairPreservesSameMacQueueAndRejectsAnotherMac() async throws {
        try await resetFixture()
        let text = try await fixtureProfile()
        let store = ConversationStore()
        await store.disconnect()
        await store.connect(text)
        XCTAssertTrue(store.connected, store.notice)
        let chat = try XCTUnwrap(store.saved.chat)
        let message = OutboxMessage(chat: chat, text: "Preserve this message.", error: "Held for test")
        store.saved.outbox = [message]
        store.saved.drafts[chat] = "Preserve this draft."
        store.persist()
        await store.connect(text)
        XCTAssertEqual(store.saved.outbox.map(\.id), [message.id])
        XCTAssertEqual(store.saved.outbox.first?.chat, chat)
        XCTAssertEqual(store.saved.drafts[chat], "Preserve this draft.")
        var other = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        other["backend_url"] = "https://other.internal:8443/"
        await store.connect(try encoded(other))
        XCTAssertTrue(store.notice.contains("saved messages"), store.notice)
        XCTAssertEqual(store.saved.outbox.map(\.id), [message.id])
        XCTAssertEqual(try Connection.load()?.remote?.backend_url, "https://backend.internal:8443/")
        await store.disconnect()
    }
}
