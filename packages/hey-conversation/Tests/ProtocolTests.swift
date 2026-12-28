import XCTest
@testable import HeyConversation

final class ProtocolTests: XCTestCase {
    @MainActor func testExpiredVoiceReceiptDoesNotBlockReconnection() async throws {
        let transport = Transport(try Connection.parse("https://localhost:4786/#pair=0123456789abcdef0123456789abcdef"))
        try await transport.pair(); transport.close()
        UserDefaults.standard.set(["chat": "11111111-1111-4111-8111-111111111111", "session": UUID().uuidString], forKey: "voiceStop")
        let store = ConversationStore()
        await store.refresh()
        XCTAssertTrue(store.connected, store.notice)
        XCTAssertNil(UserDefaults.standard.object(forKey: "voiceStop"))
        store.transport?.close()
    }
    @MainActor func testNativeWireGuardTLSAndExpiredCertificate() async throws {
        let transport = Transport(try Connection.parse("https://localhost:4786/#pair=0123456789abcdef0123456789abcdef"))
        defer { transport.close() }
        try await transport.pair()
        let enrolled = try await transport.enroll()
        XCTAssertTrue(enrolled)
        let body = try JSONSerialization.data(withJSONObject: ["action": "state"])
        let tunnel = try NativeTunnel(connection: transport.connection)
        let response = try await tunnel.request(body: body)
        tunnel.close()
        XCTAssertEqual(response.0, 200)
        let state = try XCTUnwrap(try JSONSerialization.jsonObject(with: response.1) as? [String: Any])
        XCTAssertEqual(state["status"] as? String, "ok")
        var expired = transport.connection
        expired.remote?.backend_url = "https://backend.internal:8444/"
        let rejected = try NativeTunnel(connection: expired)
        defer { rejected.close() }
        do { _ = try await rejected.request(body: body); XCTFail("Expired backend certificate was accepted") }
        catch { XCTAssertTrue(error.localizedDescription.lowercased().contains("certificate"), error.localizedDescription) }
    }
    func testSignInLinkKeepsSecretOutOfOrigin() throws {
        let connection = try Connection.parse("https://mac.local:4785/#pair=0123456789abcdef0123456789abcdef")
        XCTAssertEqual(connection.origin.absoluteString, "https://mac.local:4785")
        XCTAssertEqual(connection.pairingCode.count, 32)
        XCTAssertEqual(Data(base64Encoded: connection.privateKey)?.count, 32)
        for link in ["http://mac.local/#pair=0123456789abcdef0123456789abcdef", "https://user:password@mac.local/#pair=0123456789abcdef0123456789abcdef", "https://mac.local/#pair=bad"] {
            XCTAssertThrowsError(try Connection.parse(link))
        }
    }
    func testTruncatedResponsesNeverAcknowledgeMessages() throws {
        let reply = Data("HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nhello".utf8)
        for length in 0..<reply.count { XCTAssertNil(try HTTPReply.parse(Data(reply.prefix(length)))) }
        let parsed = try XCTUnwrap(HTTPReply.parse(reply))
        XCTAssertEqual(parsed.0, 200); XCTAssertEqual(parsed.1, Data("hello".utf8))
    }
    func testChunkedAndInvalidFraming() throws {
        let reply = Data("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n2\r\nhe\r\n3\r\nllo\r\n0\r\n\r\n".utf8)
        for length in 0..<reply.count { XCTAssertNil(try HTTPReply.parse(Data(reply.prefix(length)))) }
        XCTAssertEqual(try HTTPReply.parse(reply)?.1, Data("hello".utf8))
        for headers in ["Content-Length: -1", "Content-Length: 9000000", "Content-Length: 1\r\nContent-Length: 2", "Transfer-Encoding: chunked\r\nContent-Length: 1"] {
            XCTAssertThrowsError(try HTTPReply.parse(Data("HTTP/1.1 200 OK\r\n\(headers)\r\n\r\nx".utf8)))
        }
    }
    func testAudioBackpressureAndMuteDiscardUnsentSamples() throws {
        let buffer = MicrophoneBuffer()
        buffer.append(Data(repeating: 1, count: 16000), level: 0.2)
        XCTAssertEqual(try buffer.take().0.count, 7680)
        buffer.mute(true); XCTAssertEqual(try buffer.take().0.count, 0)
        buffer.append(Data(repeating: 1, count: 100), level: 0.5)
        XCTAssertEqual(try buffer.take().0.count, 0)
        buffer.mute(false); buffer.append(Data(repeating: 1, count: 33000), level: 0.2)
        XCTAssertThrowsError(try buffer.take())
        XCTAssertEqual(try buffer.take().0.count, 0)
    }
    func testOutboxRetainsChatAndIdAcrossReload() throws {
        var saved = SavedConversation(origin: "https://mac.local:4785", chat: "first")
        saved.outbox = [OutboxMessage(chat: "first", text: "One"), OutboxMessage(chat: "second", text: "Two")]
        saved.drafts["first"] = "Unfinished"
        let decoded = try JSONDecoder().decode(SavedConversation.self, from: JSONEncoder().encode(saved))
        XCTAssertEqual(decoded.outbox.map(\.id), saved.outbox.map(\.id))
        XCTAssertEqual(decoded.outbox.map(\.chat), ["first", "second"])
        XCTAssertEqual(decoded.drafts["first"], "Unfinished")
    }
}
