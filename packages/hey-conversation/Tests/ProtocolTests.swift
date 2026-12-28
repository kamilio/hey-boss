import XCTest
@testable import HeyConversation

final class ProtocolTests: XCTestCase {
    private func fixture(_ fields: [String: Bool] = [:]) async throws -> [String: Any] {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:4787/control")!)
        request.httpMethod = "POST"
        request.httpBody = try JSONSerialization.data(withJSONObject: fields)
        let (data, _) = try await URLSession.shared.data(for: request)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }
    @MainActor func testSilentLocalLossUsesVoiceTimeoutThenRemote() async throws {
        _ = try await fixture(["reset": true])
        let transport = Transport(try Connection.parse("https://localhost:4786/#pair=0123456789abcdef0123456789abcdef"))
        defer { transport.close() }
        try await transport.pair()
        let enrolled = try await transport.enroll()
        XCTAssertTrue(enrolled)
        let state = try await transport.api(["action": "state"])
        let chat = try XCTUnwrap(state["chat"] as? String), session = UUID().uuidString
        _ = try await transport.api(["action": "start", "chat": chat, "session": session])
        _ = try await fixture(["localHang": true])
        let start = Date()
        do {
            _ = try await transport.api(["action": "exchange", "chat": chat, "session": session, "generation": 1, "played": 0, "received": 0])
            XCTFail("A silent local endpoint should time out instead of replaying the exchange remotely")
        } catch { XCTAssertEqual((error as NSError).code, NSURLErrorTimedOut) }
        let timeout = Date().timeIntervalSince(start)
        XCTAssertLessThan(timeout, 3, "Voice must not wait for the old six-second direct timeout")
        _ = try await transport.api(["action": "exchange", "chat": chat, "session": session, "generation": 1, "played": 0, "received": 0])
        XCTAssertEqual(transport.route, "Private tunnel")
        print(String(format: "Silent local voice timeout %.3fs; fresh remote exchange completed by %.3fs", timeout, Date().timeIntervalSince(start)))
        _ = try await fixture(["reset": true])
    }
    @MainActor func testVoiceHandsOffFromLocalFailureAndClosesTunnelAtHome() async throws {
        _ = try await fixture(["reset": true])
        let transport = Transport(try Connection.parse("https://localhost:4786/#pair=0123456789abcdef0123456789abcdef"))
        try await transport.pair()
        let enrolled = try await transport.enroll()
        XCTAssertTrue(enrolled)
        transport.close()
        let store = ConversationStore()
        do {
            await store.refresh(); store.startPolling(); store.startVoice()
            let ready = Date().addingTimeInterval(5)
            while !store.voiceOn, Date() < ready { try await Task.sleep(for: .milliseconds(50)) }
            XCTAssertTrue(store.voiceOn, store.notice)
            let home = try await fixture()
            XCTAssertEqual(home["tunnels"] as? Int, 0)
            XCTAssertEqual(home["bridgeOpens"] as? Int, 0)
            let session = try XCTUnwrap(home["session"] as? String)

            _ = try await fixture(["leaveAfterSend": true])
            let leaving = Date()
            store.draft = "Keep this message when Wi-Fi drops."
            await store.send()
            let remoteDeadline = Date().addingTimeInterval(5)
            while (store.transport?.route != "Private tunnel" || store.reconnecting || !store.saved.outbox.isEmpty), Date() < remoteDeadline {
                try await Task.sleep(for: .milliseconds(50))
            }
            let handoff = Date().timeIntervalSince(leaving)
            let away = try await fixture()
            XCTAssertEqual(away["localDown"] as? Bool, true)
            XCTAssertEqual(away["tunnels"] as? Int, 1)
            XCTAssertEqual(away["session"] as? String, session)
            XCTAssertEqual(away["receipts"] as? Int, 1)
            XCTAssertEqual(away["sendAttempts"] as? Int, 2)
            XCTAssertTrue(store.voiceOn, store.notice)
            XCTAssertFalse(store.reconnecting)
            XCTAssertTrue(store.saved.outbox.isEmpty)
            XCTAssertTrue(store.notice.isEmpty, store.notice)

            _ = try await fixture(["localDown": false])
            let returning = Date()
            var restored = try await fixture()
            while (store.transport?.route != "Wi-Fi" || restored["tunnels"] as? Int != 0), Date().timeIntervalSince(returning) < 7 {
                try await Task.sleep(for: .milliseconds(100))
                restored = try await fixture()
                XCTAssertTrue(store.voiceOn, store.notice)
            }
            XCTAssertEqual(store.transport?.route, "Wi-Fi")
            XCTAssertEqual(restored["tunnels"] as? Int, 0)
            XCTAssertEqual(restored["session"] as? String, session)
            XCTAssertEqual(restored["receipts"] as? Int, 1)
            print(String(format: "Live voice handoff: leave %.3fs, return %.3fs (actual HTTPS failure; no network-interface notification)", handoff, Date().timeIntervalSince(returning)))
        } catch {
            await store.disconnect()
            throw error
        }
        await store.disconnect()
    }
    @MainActor func testConcurrentTunnelRequestsKeepRepliesSeparate() async throws {
        let transport = Transport(try Connection.parse("https://localhost:4786/#pair=0123456789abcdef0123456789abcdef"))
        defer { transport.close() }
        try await transport.pair()
        let enrolled = try await transport.enroll()
        XCTAssertTrue(enrolled)
        let tunnel = try NativeTunnel(connection: transport.connection)
        defer { tunnel.close() }
        for batch in 0..<4 {
            async let first = tunnel.request(body: JSONSerialization.data(withJSONObject: ["action": "state", "probe": "first-\(batch)"]))
            async let second = tunnel.request(body: JSONSerialization.data(withJSONObject: ["action": "state", "probe": "second-\(batch)"]))
            async let third = tunnel.request(body: JSONSerialization.data(withJSONObject: ["action": "state", "probe": "third-\(batch)"]))
            let replies = try await [first, second, third]
            for (index, prefix) in ["first", "second", "third"].enumerated() {
                XCTAssertEqual(replies[index].0, 200)
                let value = try XCTUnwrap(JSONSerialization.jsonObject(with: replies[index].1) as? [String: Any])
                XCTAssertEqual(value["probe"] as? String, "\(prefix)-\(batch)")
            }
        }
    }
    @MainActor func testTunnelDoesNotReplayAnUncertainPost() async throws {
        var control = URLRequest(url: URL(string: "http://127.0.0.1:4787/control")!)
        control.httpMethod = "POST"
        control.httpBody = try JSONSerialization.data(withJSONObject: ["reset": true, "lost": true])
        _ = try await URLSession.shared.data(for: control)
        let transport = Transport(try Connection.parse("https://localhost:4786/#pair=0123456789abcdef0123456789abcdef"))
        defer { transport.close() }
        try await transport.pair()
        let enrolled = try await transport.enroll()
        XCTAssertTrue(enrolled)
        let state = try await transport.api(["action": "state"])
        let chat = try XCTUnwrap(state["chat"] as? String)
        let tunnel = try NativeTunnel(connection: transport.connection)
        defer { tunnel.close() }
        let body = try JSONSerialization.data(withJSONObject: ["action": "send", "chat": chat, "message": UUID().uuidString, "text": "Apply exactly once."])
        let response = try await tunnel.request(body: body)
        // The peer returns 502 when the fixture applies a send then drops its reply.
        // A hidden retry would instead succeed and return 200.
        XCTAssertEqual(response.0, 502)
        control.httpBody = Data("{}".utf8)
        let (data, _) = try await URLSession.shared.data(for: control)
        let status = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(status["receipts"] as? Int, 1)
    }
    func testHTTPReuseRequiresCompleteUnambiguousFraming() throws {
        XCTAssertEqual(try HTTPReply.parse(Data("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n".utf8))?.2, true)
        XCTAssertEqual(try HTTPReply.parse(Data("HTTP/1.0 200 OK\r\nContent-Length: 0\r\n\r\n".utf8))?.2, false)
        XCTAssertEqual(try HTTPReply.parse(Data("HTTP/1.0 200 OK\r\nConnection: keep-alive\r\nContent-Length: 0\r\n\r\n".utf8))?.2, true)
        XCTAssertEqual(try HTTPReply.parse(Data("HTTP/1.1 200 OK\r\nConnection: keep-alive, Close\r\nContent-Length: 0\r\n\r\n".utf8))?.2, false)
        for response in [
            "HTTP/1.1 200 OK\r\nContent-Length: 1\r\n\r\nxx",
            "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\nextra"
        ] { XCTAssertThrowsError(try HTTPReply.parse(Data(response.utf8))) }
    }
    @MainActor func testBackgroundFlushesLatestDraftBeforeDebounce() throws {
        let store = ConversationStore()
        defer { store.transport?.close() }
        store.saved = SavedConversation(origin: "https://localhost:4786", chat: "draft-chat")
        store.draft = "First"
        store.draft = "Latest text"
        store.foreground(false)
        let saved = try JSONDecoder().decode(SavedConversation.self, from: Data(contentsOf: SavedConversation.url))
        XCTAssertEqual(saved.drafts["draft-chat"], "Latest text")
    }
    @MainActor func testLocalAndTunnelVoiceExchangeLatency() async throws {
        let transport = Transport(try Connection.parse("https://localhost:4786/#pair=0123456789abcdef0123456789abcdef"))
        defer { transport.close() }
        try await transport.pair()
        let enrolled = try await transport.enroll()
        XCTAssertTrue(enrolled)
        let tunnel = try NativeTunnel(connection: transport.connection)
        defer { tunnel.close() }
        let session = UUID().uuidString
        let state = try await transport.api(["action": "state"])
        let chat = try XCTUnwrap(state["chat"] as? String)
        _ = try await transport.api(["action": "start", "chat": chat, "session": session, "duplex": false])
        var received = 0
        for remote in [false, true] {
            var samples: [Double] = []
            for _ in 0..<20 {
                let fields: [String: Any] = ["action": "exchange", "chat": chat, "session": session,
                    "generation": 1, "played": received, "received": received,
                    "pcm": Data(repeating: 0, count: 2080).base64EncodedString()]
                let start = ContinuousClock.now
                let response: [String: Any]
                if remote {
                    let reply = try await tunnel.request(body: JSONSerialization.data(withJSONObject: fields))
                    XCTAssertEqual(reply.0, 200)
                    response = try XCTUnwrap(JSONSerialization.jsonObject(with: reply.1) as? [String: Any])
                } else { response = try await transport.api(fields) }
                let elapsed = start.duration(to: .now).components
                samples.append(Double(elapsed.seconds) * 1000 + Double(elapsed.attoseconds) / 1e15)
                XCTAssertEqual(response["status"] as? String, "ok")
                received += Data(base64Encoded: try XCTUnwrap(response["pcm"] as? String))!.count / 2
            }
            let first = samples[0]
            samples.sort()
            let result = String(format: "%@ voice exchange: first %.1f ms, median %.1f ms, p95 %.1f ms (20 requests, local fixture)", remote ? "WireGuard/TLS/WSS" : "Wi-Fi HTTPS", first, samples[10], samples[18])
            print(result)
            let attachment = XCTAttachment(string: result)
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        _ = try await transport.api(["action": "stop", "chat": chat, "session": session])
    }
    @MainActor func testMuteFeedbackDoesNotWaitForNetworkOrRegressOnPoll() async throws {
        var control = URLRequest(url: URL(string: "http://127.0.0.1:4787/control")!)
        control.httpMethod = "POST"
        control.httpBody = try JSONSerialization.data(withJSONObject: ["reset": true, "delayedMute": true])
        _ = try await URLSession.shared.data(for: control)
        let transport = Transport(try Connection.parse("https://localhost:4786/#pair=0123456789abcdef0123456789abcdef"))
        try await transport.pair(); transport.close()
        let store = ConversationStore()
        defer { store.transport?.close() }
        await store.refresh()
        XCTAssertEqual(store.snapshot?.muted, false)
        let mute = Task { await store.action("mute") }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(store.snapshot?.muted, true)
        await store.refresh()
        XCTAssertEqual(store.snapshot?.muted, true)
        await mute.value
        XCTAssertEqual(store.snapshot?.muted, true)
        control.httpBody = try JSONSerialization.data(withJSONObject: ["reset": true])
        _ = try await URLSession.shared.data(for: control)
    }
    @MainActor func testRevisionOnlyRefreshKeepsConversationPresentation() async throws {
        let transport = Transport(try Connection.parse("https://localhost:4786/#pair=0123456789abcdef0123456789abcdef"))
        try await transport.pair(); transport.close()
        let store = ConversationStore()
        defer { store.transport?.close() }
        await store.refresh()
        let heading = try XCTUnwrap(store.snapshot?.heading)
        let hint = try XCTUnwrap(store.snapshot?.hint)
        let placeholder = try XCTUnwrap(store.snapshot?.placeholder)
        let response = try await store.call("state", ["revision": try XCTUnwrap(store.snapshot?.revision)])
        XCTAssertNil(response["heading"])
        await store.refresh()
        XCTAssertEqual(store.snapshot?.heading, heading)
        XCTAssertEqual(store.snapshot?.hint, hint)
        XCTAssertEqual(store.snapshot?.placeholder, placeholder)
    }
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
        buffer.append(Data(repeating: 1, count: 33000), level: 0.2)
        buffer.mute(true)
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
