import XCTest
import Security
import Network
@testable import HeyConversation

@MainActor func fixtureProfile(udp: Bool = false) async throws -> String {
    var request = URLRequest(url: URL(string: "http://127.0.0.1:4787/test-profile")!)
    request.httpMethod = "POST"
    request.httpBody = try JSONSerialization.data(withJSONObject: ["public_key": Connection.identity().publicKey.rawRepresentation.base64EncodedString(), "udp": udp])
    let (data, response) = try await URLSession.shared.data(for: request)
    guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw ConversationError("Fixture profile enrollment failed.") }
    return String(decoding: data, as: UTF8.self)
}

final class ProfileTests: XCTestCase {
    func testNativeVPNProfileKeepsIdentityAndRejectsMalformedEndpoints() throws {
        var value = try profile()
        let original = try Connection.profile(encoded(value))
        value["vpn"] = ["endpoint": "udp://vpn.example:59347", "router_public_key": Data(repeating: 2, count: 32).base64EncodedString(), "tunnel_address": "10.77.42.3"]
        let native = try Connection.profile(encoded(value))
        XCTAssertEqual(native.storageID, original.storageID)
        XCTAssertEqual(native.privateKey, original.privateKey)
        XCTAssertEqual(native.remote?.vpn?.endpoint, "udp://vpn.example:59347")
        for endpoint in ["https://vpn.example:59347", "udp://vpn.example", "udp://vpn.example:0", "udp://user@vpn.example:59347", "udp://vpn.example:59347/tunnel", "udp://vpn.example:59347?key=secret"] {
            var vpn = try XCTUnwrap(value["vpn"] as? [String: String]); vpn["endpoint"] = endpoint; value["vpn"] = vpn
            XCTAssertThrowsError(try Connection.profile(encoded(value)), endpoint)
        }
        var vpn = try XCTUnwrap(value["vpn"] as? [String: String]); vpn["endpoint"] = "udp://203.0.113.7:59347"; value["vpn"] = vpn
        XCTAssertNoThrow(try Connection.profile(encoded(value)), "Public UDP is the existing VPN, not a public web listener.")
        vpn["router_public_key"] = Data(repeating: 0, count: 32).base64EncodedString(); value["vpn"] = vpn
        XCTAssertThrowsError(try Connection.profile(encoded(value)))
    }

    private func encoded(_ profile: [String: Any]) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: profile), as: UTF8.self)
    }
    private func profile() throws -> [String: Any] {
        ["public_key": try Connection.identity().publicKey.rawRepresentation.base64EncodedString(),
         "bridge_url": "wss://conversation.example/tunnel", "router_public_key": Data(repeating: 1, count: 32).base64EncodedString(),
         "tunnel_address": "10.42.0.2", "backend_url": "https://backend.internal:4785/", "backend_address": "10.42.0.1",
         "token": "test-token", "local_url": "https://conversation.example:8443"]
    }
    @MainActor private func control(_ fields: [String: Any]) async throws -> [String: Any] {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:4787/control")!)
        request.httpMethod = "POST"; request.httpBody = try JSONSerialization.data(withJSONObject: fields)
        let (data, _) = try await URLSession.shared.data(for: request)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }
    @MainActor private func waitForVerification() async throws {
        for _ in 0..<100 {
            if try await control([:])["verifyingStates"] as? Int == 1 { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw ConversationError("Pairing verification did not reach the fixture.")
    }
    private func savedCredentialData() throws -> Data {
        var query = Connection.keychain
        query[kSecReturnData as String] = true
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { throw ConversationError("Saved test credential missing.") }
        return data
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
    func testEndpointLiteralPolicyIncludesNormalizedAndMappedAddresses() throws {
        let rejected = ["203.0.113.7", "203.0.113.7.", "203.1", "3405803783", "0xcb007107", "0313.0.0161.07",
            "%32%30%33.0.113.7", "２０３.０.１１３.７", "4294967296", "0.0.0.0", "169.254.1.1", "172.15.0.1", "172.32.0.1",
            "224.0.0.1", "[2001:db8::1]", "[fe80::1]", "[::]", "[::ffff:203.0.113.7]", "[::ffff:cb00:7107]"]
        for host in rejected {
            var next = try profile(); next["bridge_url"] = "wss://\(host)/tunnel"; next["local_url"] = nil
            XCTAssertThrowsError(try Connection.profile(encoded(next)), host)
            next = try profile(); next["local_url"] = "https://\(host):8443"
            XCTAssertThrowsError(try Connection.profile(encoded(next)), host)
        }
        let permitted = ["relay.example", "localhost", "127.0.0.1", "127.1", "2130706433", "10.2.3.4", "172.16.0.1", "172.31.255.254",
            "192.168.1.1", "0xc0a80101", "[::1]", "[fc00::1]", "[fd12:3456::1]", "[::ffff:127.0.0.1]", "[::ffff:192.168.1.1]"]
        for host in permitted {
            var next = try profile(); next["bridge_url"] = "wss://\(host)/tunnel"; next["local_url"] = "https://\(host):8443"
            XCTAssertNoThrow(try Connection.profile(encoded(next)), host)
        }
    }
    func testPersistedPublicEndpointsAreBlockedWithoutDeletingCredentialsOrIdentity() throws {
        let previous = try Connection.load()
        defer { if let previous { try? previous.save() } else { try? Connection.forget() } }
        let identity = try Connection.identity().publicKey.rawRepresentation
        let hosts = ["203.0.113.7", "3405803783", "0xcb007107", "[2001:db8::1]", "[::ffff:203.0.113.7]"]
        for host in hosts {
            for local in [false, true] {
                var connection = try Connection.profile(encoded(profile()))
                if local { connection.remote?.local_url = "https://\(host):8443" }
                else { connection.remote?.bridge_url = "wss://\(host)/tunnel" }
                try connection.save() // Simulate a profile persisted by an older app.
                let before = try savedCredentialData()
                XCTAssertThrowsError(try Connection.load(), host)
                XCTAssertTrue(try savedCredentialData() == before)
                XCTAssertTrue(try Connection.identity().publicKey.rawRepresentation == identity)
            }
        }
    }
    @MainActor func testLeadingZeroIPv4UsesNetworkAddressForImportAndReload() throws {
        let previous = try Connection.load()
        let previousCache = try? Data(contentsOf: SavedConversation.url)
        defer {
            if let previous { try? previous.save() } else { try? Connection.forget() }
            if let previousCache { try? previousCache.write(to: SavedConversation.url, options: .atomic) }
            else { try? FileManager.default.removeItem(at: SavedConversation.url) }
        }
        let identity = try Connection.identity().publicKey.rawRepresentation
        for (host, actual) in [("0177.0.0.1", "177.0.0.1"), ("012.20.30.40", "12.20.30.40")] {
            XCTAssertEqual(IPv4Address(host)?.rawValue, IPv4Address(actual)?.rawValue)
            var fields = try profile()
            var connection = try Connection.profile(encoded(fields))
            fields["bridge_url"] = "wss://\(host)/tunnel"
            fields["local_url"] = "https://\(host):8443"
            XCTAssertThrowsError(try Connection.profile(encoded(fields)), host)
            connection.remote = try JSONDecoder().decode(Connection.Remote.self, from: Data(encoded(fields).utf8))
            try connection.save()
            let credential = try savedCredentialData()
            let chat = "11111111-1111-4111-8111-111111111111"
            let message = OutboxMessage(chat: chat, text: "Keep while rejecting an ambiguous public address.")
            var cache = SavedConversation()
            cache.origin = connection.storageID; cache.chat = chat
            cache.outbox = [message]; cache.drafts[chat] = "Keep this draft."
            try cache.save()
            XCTAssertThrowsError(try Connection.load(), host)
            let store = ConversationStore()
            XCTAssertNil(store.transport, host)
            store.foreground(false)
            store.transport?.close()
            let retained = try JSONDecoder().decode(SavedConversation.self, from: Data(contentsOf: SavedConversation.url))
            XCTAssertEqual(retained.origin, cache.origin)
            XCTAssertEqual(retained.outbox.map(\.id), [message.id])
            XCTAssertEqual(retained.drafts[chat], "Keep this draft.")
            XCTAssertTrue(try savedCredentialData() == credential)
            XCTAssertTrue(try Connection.identity().publicKey.rawRepresentation == identity)
        }
        for (host, actual) in [("0172.16.0.1", "172.16.0.1"), ("0010.0.0.1", "10.0.0.1")] {
            XCTAssertEqual(IPv4Address(host)?.rawValue, IPv4Address(actual)?.rawValue)
            var fields = try profile()
            var connection = try Connection.profile(encoded(fields))
            fields["bridge_url"] = "wss://\(host)/tunnel"
            fields["local_url"] = "https://\(host):8443"
            XCTAssertNoThrow(try Connection.profile(encoded(fields)), host)
            connection.remote = try JSONDecoder().decode(Connection.Remote.self, from: Data(encoded(fields).utf8))
            try connection.save()
            XCTAssertNoThrow(try Connection.load(), host)
        }
    }
    @MainActor func testPersistedURLsMustKeepImportSecurityRulesAndSavedMessages() throws {
        let previous = try Connection.load()
        let previousCache = try? Data(contentsOf: SavedConversation.url)
        defer {
            if let previous { try? previous.save() } else { try? Connection.forget() }
            if let previousCache { try? previousCache.write(to: SavedConversation.url, options: .atomic) }
            else { try? FileManager.default.removeItem(at: SavedConversation.url) }
        }
        let identity = try Connection.identity().publicKey.rawRepresentation
        let invalid = [
            ("bridge_url", "ws://conversation.example/tunnel"),
            ("bridge_url", "wss://user:password@conversation.example/tunnel"),
            ("bridge_url", "wss://conversation.example/tunnel?route=secret"),
            ("bridge_url", "wss://conversation.example/tunnel#fragment"),
            ("backend_url", "http://backend.internal:4785/"),
            ("backend_url", "https://user:password@backend.internal:4785/"),
            ("backend_url", "https://backend.internal:4785/api"),
            ("backend_url", "https://backend.internal:4785/?mode=1"),
            ("backend_url", "https://backend.internal:4785/#fragment"),
            ("local_url", "http://conversation.example:8443"),
            ("local_url", "https://user:password@conversation.example:8443"),
            ("local_url", "https://other.example:8443"),
            ("local_url", "https://conversation.example:443"),
            ("local_url", "https://conversation.example:8443/api"),
            ("local_url", "https://conversation.example:8443/?mode=1"),
            ("local_url", "https://conversation.example:8443/#fragment")
        ]
        for (field, value) in invalid {
            var fields = try profile()
            var connection = try Connection.profile(encoded(fields))
            fields[field] = value
            XCTAssertThrowsError(try Connection.profile(encoded(fields)), field)
            connection.remote = try JSONDecoder().decode(Connection.Remote.self, from: Data(encoded(fields).utf8))
            try connection.save() // Simulate stale or malformed credentials from an older build.
            let credential = try savedCredentialData()
            let chat = "11111111-1111-4111-8111-111111111111"
            let message = OutboxMessage(chat: chat, text: "Keep this pending message.")
            var cache = SavedConversation()
            cache.origin = connection.storageID; cache.chat = chat
            cache.outbox = [message]; cache.drafts[chat] = "Keep this draft."
            try cache.save()
            XCTAssertThrowsError(try Connection.load(), field + ": " + value)
            let store = ConversationStore()
            XCTAssertNil(store.transport, field + ": " + value)
            store.foreground(false)
            store.transport?.close()
            let retained = try JSONDecoder().decode(SavedConversation.self, from: Data(contentsOf: SavedConversation.url))
            XCTAssertEqual(retained.origin, cache.origin)
            XCTAssertEqual(retained.outbox.map(\.id), [message.id])
            XCTAssertEqual(retained.drafts[chat], "Keep this draft.")
            XCTAssertTrue(try savedCredentialData() == credential)
            XCTAssertTrue(try Connection.identity().publicKey.rawRepresentation == identity)
        }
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
        _ = try await control(["reset": true])
        let text = try await fixtureProfile()
        let store = ConversationStore()
        await store.disconnect()
        await store.connect(text)
        XCTAssertTrue(store.connected, store.notice)
        let accepted = try XCTUnwrap(Connection.load())
        XCTAssertEqual(accepted.origin.absoluteString, "https://127.0.0.1:4788")
        XCTAssertEqual(accepted.localOrigin?.absoluteString, "https://127.0.0.1:8443")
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
        _ = try await control(["reset": true])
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
    @MainActor func testDisconnectInvalidatesPendingPairingVerification() async throws {
        _ = try await control(["reset": true])
        let text = try await fixtureProfile()
        let store = ConversationStore()
        await store.disconnect()
        _ = try await control(["verifyDelay": true])
        let pairing = Task { await store.connect(text) }
        defer { pairing.cancel(); store.transport?.close() }
        try await waitForVerification()
        await store.disconnect()
        _ = try await control(["releaseVerifyingStates": true])
        await pairing.value
        XCTAssertNil(try Connection.load())
        XCTAssertNil(store.transport)
        XCTAssertEqual(store.saved.origin, "")
        XCTAssertFalse(store.connected)
        XCTAssertFalse(store.busy)
        XCTAssertEqual(store.notice, "")
    }
    @MainActor func testCancelledPairingKeepsCurrentConnectionWithoutNotice() async throws {
        _ = try await control(["reset": true])
        let text = try await fixtureProfile()
        let connection = try Connection.profile(text)
        try connection.save()
        let store = ConversationStore()
        let original = store.transport
        _ = try await control(["verifyDelay": true])
        let pairing = Task { await store.connect(text) }
        defer { pairing.cancel(); store.transport?.close() }
        try await waitForVerification()
        pairing.cancel()
        _ = try await control(["releaseVerifyingStates": true])
        await pairing.value
        XCTAssertTrue(store.transport === original)
        XCTAssertEqual(try Connection.load()?.storageID, connection.storageID)
        XCTAssertFalse(store.busy)
        XCTAssertEqual(store.notice, "")
        await store.disconnect()
    }
    @MainActor func testDifferentMacPairingRechecksNewPendingDataAfterVerification() async throws {
        _ = try await control(["reset": true])
        let text = try await fixtureProfile()
        var previous = try Connection.profile(text)
        previous.remote?.backend_url = "https://previous.internal:8443/"
        let store = ConversationStore()
        await store.disconnect()
        try previous.save()
        store.transport = Transport(previous)
        store.saved.origin = previous.storageID
        await store.refresh()
        let chat = try XCTUnwrap(store.saved.chat)
        let original = store.transport
        _ = try await control(["verifyDelay": true])
        let pairing = Task { await store.connect(text) }
        defer { pairing.cancel(); store.transport?.close() }
        try await waitForVerification()
        let message = OutboxMessage(chat: chat, text: "Written while pairing.")
        store.saved.outbox = [message]
        store.draft = "Draft written while pairing."
        store.persist()
        _ = try await control(["releaseVerifyingStates": true])
        await pairing.value
        XCTAssertTrue(store.transport === original)
        XCTAssertEqual(try Connection.load()?.storageID, previous.storageID)
        XCTAssertEqual(store.saved.origin, previous.storageID)
        XCTAssertEqual(store.saved.outbox.map(\.id), [message.id])
        XCTAssertEqual(store.saved.drafts[chat], "Draft written while pairing.")
        XCTAssertTrue(store.notice.contains("saved messages"))
        await store.disconnect()
    }
    @MainActor func testReplacementIdentityPreservesConnectionAndQueueUntilVerified() async throws {
        _ = try await control(["reset": true])
        let oldProfile = try await fixtureProfile()
        let store = ConversationStore()
        await store.disconnect()
        await store.connect(oldProfile)
        store.foreground(false)
        XCTAssertTrue(store.connected, store.notice)
        let oldConnection = try XCTUnwrap(Connection.load())
        let oldKey = try Connection.identity().publicKey.rawRepresentation
        let original = store.transport
        let chat = try XCTUnwrap(store.saved.chat)
        let message = OutboxMessage(chat: chat, text: "Keep across identity replacement.", error: "Held for test")
        store.saved.outbox = [message]
        store.saved.drafts[chat] = "Keep this draft."
        store.persist()
        store.busy = true; store.replacePairingIdentity(); store.busy = false
        XCTAssertTrue(try Connection.identity().publicKey.rawRepresentation == oldKey)
        store.voiceOn = true; store.replacePairingIdentity(); store.voiceOn = false
        XCTAssertTrue(try Connection.identity().publicKey.rawRepresentation == oldKey)
        store.voiceStarting = true; store.replacePairingIdentity(); store.voiceStarting = false
        XCTAssertTrue(try Connection.identity().publicKey.rawRepresentation == oldKey)
        store.replacePairingIdentity()
        let replacement = try Connection.identity()
        XCTAssertTrue(replacement.publicKey.rawRepresentation != oldKey)
        XCTAssertEqual(store.pairingCommand, try Connection.pairingCommand())
        XCTAssertTrue(store.transport === original)
        XCTAssertTrue(try Connection.load()?.privateKey == oldConnection.privateKey)
        XCTAssertEqual(store.saved.outbox.map(\.id), [message.id])
        XCTAssertEqual(store.saved.drafts[chat], "Keep this draft.")
        XCTAssertThrowsError(try Connection.profile(oldProfile))
        let newProfile = try await fixtureProfile()
        await store.connect(newProfile)
        XCTAssertTrue(store.connected, store.notice)
        XCTAssertTrue(try Connection.load()?.privateKey == replacement.rawRepresentation.base64EncodedString())
        XCTAssertEqual(store.saved.origin, oldConnection.storageID)
        XCTAssertEqual(store.saved.outbox.map(\.id), [message.id])
        XCTAssertEqual(store.saved.drafts[chat], "Keep this draft.")
        await store.disconnect()
    }
    @MainActor func testBlockedSavedEndpointPreservesDraftsUntilRelayProfileVerified() async throws {
        _ = try await control(["reset": true])
        let text = try await fixtureProfile()
        var blocked = try Connection.profile(text)
        blocked.origin = URL(string: "https://203.0.113.7")!
        blocked.remote?.bridge_url = "wss://203.0.113.7/tunnel"
        blocked.remote?.local_url = "https://203.0.113.7:8443"
        try blocked.save()
        let identity = try Connection.identity().publicKey.rawRepresentation
        let originalCredential = try savedCredentialData()
        let chat = "11111111-1111-4111-8111-111111111111"
        let message = OutboxMessage(chat: chat, text: "Keep while replacing the endpoint.", error: "Held for test")
        var saved = SavedConversation()
        saved.origin = blocked.storageID; saved.chat = chat
        saved.outbox = [message]; saved.drafts[chat] = "Keep the draft."
        try saved.save()
        let store = ConversationStore()
        XCTAssertNil(store.transport)
        XCTAssertTrue(store.notice.contains("relay’s DNS name"))
        XCTAssertEqual(store.saved.origin, blocked.storageID)
        XCTAssertEqual(store.saved.outbox.map(\.id), [message.id])
        store.foreground(false)
        let persisted = try JSONDecoder().decode(SavedConversation.self, from: Data(contentsOf: SavedConversation.url))
        XCTAssertEqual(persisted.outbox.map(\.id), [message.id])
        XCTAssertEqual(persisted.drafts[chat], "Keep the draft.")
        XCTAssertTrue(try savedCredentialData() == originalCredential)
        XCTAssertTrue(try Connection.identity().publicKey.rawRepresentation == identity)
        await store.connect(text) // Only the isolated localhost fixture is contacted.
        XCTAssertTrue(store.connected, store.notice)
        XCTAssertEqual(try Connection.load()?.origin.absoluteString, "https://127.0.0.1:4788")
        XCTAssertEqual(store.saved.outbox.map(\.id), [message.id])
        XCTAssertEqual(store.saved.drafts[chat], "Keep the draft.")
        await store.disconnect()
    }

    @MainActor func testLegacyOriginCacheMigratesFromBlockedEndpointWithoutLosingDrafts() async throws {
        _ = try await control(["reset": true])
        let text = try await fixtureProfile()
        var blocked = try Connection.profile(text)
        blocked.origin = URL(string: "https://203.0.113.7")!
        blocked.remote?.bridge_url = "wss://203.0.113.7/tunnel"
        blocked.remote?.local_url = "https://203.0.113.7:8443"
        try blocked.save()
        let identity = try Connection.identity().publicKey.rawRepresentation
        let chat = "11111111-1111-4111-8111-111111111111"
        let message = OutboxMessage(chat: chat, text: "Queued before the relay migration.", error: "Held for test")
        var saved = SavedConversation()
        // The first native release persisted the website origin, before storageID was introduced.
        saved.origin = blocked.origin.absoluteString; saved.chat = chat
        saved.outbox = [message]; saved.drafts[chat] = "Draft from the earlier native release."
        try saved.save()
        let store = ConversationStore()
        XCTAssertNil(store.transport, "A retired public-IP profile must never create a transport.")
        XCTAssertThrowsError(try Connection.load())
        XCTAssertEqual(store.saved.outbox.map(\.id), [message.id])
        XCTAssertEqual(store.draft, "Draft from the earlier native release.")

        await store.connect(text) // The replacement profile uses only the isolated localhost fixture.
        XCTAssertTrue(store.connected, store.notice)
        XCTAssertEqual(store.saved.origin, blocked.storageID)
        XCTAssertEqual(store.saved.outbox.map(\.id), [message.id])
        XCTAssertEqual(store.saved.outbox.first?.chat, chat)
        XCTAssertEqual(store.saved.drafts[chat], "Draft from the earlier native release.")
        XCTAssertTrue(try Connection.identity().publicKey.rawRepresentation == identity)
        store.foreground(false)
        let persisted = try JSONDecoder().decode(SavedConversation.self, from: Data(contentsOf: SavedConversation.url))
        XCTAssertEqual(persisted.outbox.map(\.id), [message.id])
        XCTAssertEqual(persisted.drafts[chat], "Draft from the earlier native release.")
        await store.disconnect()
    }

    @MainActor func testFailedLegacyMigrationCannotLoseDraftsDuringRelayRepair() async throws {
        #if targetEnvironment(simulator)
        _ = try await control(["reset": true])
        let text = try await fixtureProfile()
        let identity = try Connection.identity().rawRepresentation
        let previous = try Connection.load()
        let previousCache = try? Data(contentsOf: SavedConversation.url)
        let directory = SavedConversation.url.deletingLastPathComponent()
        let files = FileManager.default
        let permissions = try XCTUnwrap(try files.attributesOfItem(atPath: directory.path)[.posixPermissions] as? NSNumber)
        defer {
            XCTAssertNoThrow(try files.setAttributes([.posixPermissions: permissions], ofItemAtPath: directory.path))
            if let previous { XCTAssertNoThrow(try previous.save()) }
            else { XCTAssertNoThrow(try Connection.forget()) }
            if let previousCache { XCTAssertNoThrow(try previousCache.write(to: SavedConversation.url, options: .atomic)) }
            else if files.fileExists(atPath: SavedConversation.url.path) { XCTAssertNoThrow(try files.removeItem(at: SavedConversation.url)) }
        }

        var legacy = try Connection.profile(text)
        legacy.origin = URL(string: "https://203.0.113.7")!
        legacy.remote?.bridge_url = "wss://203.0.113.7/tunnel"
        legacy.remote?.local_url = "https://203.0.113.7:8443"
        try legacy.save()
        let credential = try savedCredentialData()
        let chat = "11111111-1111-4111-8111-111111111111"
        let message = OutboxMessage(chat: chat, text: "Keep the queue through a failed migration.", error: "Held for test")
        var saved = SavedConversation()
        saved.origin = legacy.origin.absoluteString; saved.chat = chat
        saved.outbox = [message]; saved.drafts[chat] = "Keep the draft through a failed migration."
        try saved.save()
        let original = try Data(contentsOf: SavedConversation.url)

        // Atomic saves need directory write permission; the existing cache stays readable.
        try files.setAttributes([.posixPermissions: permissions.intValue & ~0o222], ofItemAtPath: directory.path)
        do {
            try saved.save()
            XCTFail("The simulator allowed an atomic save in a read-only Documents directory; failure was not injected.")
            return
        } catch { }
        XCTAssertEqual(try Data(contentsOf: SavedConversation.url), original)

        let store = ConversationStore()
        defer { store.foreground(false); store.transport?.close() }
        XCTAssertNil(store.transport, "The blocked legacy address must never be contacted.")
        XCTAssertEqual(store.saved.outbox.map(\.id), [message.id])
        XCTAssertEqual(store.draft, saved.drafts[chat])
        await store.connect(text) // Only the isolated localhost fixture is contacted.
        store.foreground(false); store.transport?.close()
        XCTAssertEqual(try Data(contentsOf: SavedConversation.url), original)
        XCTAssertEqual(try savedCredentialData(), credential, "Do not replace the credential until its legacy cache identity is durably migrated.")
        XCTAssertEqual(try Connection.identity().rawRepresentation, identity)

        try files.setAttributes([.posixPermissions: permissions], ofItemAtPath: directory.path)
        let restored = ConversationStore()
        defer { restored.foreground(false); restored.transport?.close() }
        XCTAssertEqual(restored.saved.outbox.map(\.id), [message.id], "Reload after a failed migration and re-pair must retain the same message receipt.")
        XCTAssertEqual(restored.saved.outbox.first?.chat, chat)
        XCTAssertEqual(restored.draft, saved.drafts[chat])
        restored.persist()
        let disk = try JSONDecoder().decode(SavedConversation.self, from: Data(contentsOf: SavedConversation.url))
        XCTAssertEqual(disk.outbox.map(\.id), [message.id])
        XCTAssertEqual(disk.drafts[chat], saved.drafts[chat])
        XCTAssertEqual(try Connection.identity().rawRepresentation, identity)
        #else
        throw XCTSkip("Write-failure injection is restricted to the simulator's Documents directory.")
        #endif
    }
}
