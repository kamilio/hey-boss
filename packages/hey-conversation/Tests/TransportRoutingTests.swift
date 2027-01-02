import Network
import XCTest
@testable import HeyConversation

final class TransportRoutingTests: XCTestCase {
    @MainActor func testNativeVPNStartsWithoutWebSocketBridgeAndReturnsToLAN() async throws {
        _ = try await fixture(["reset": true, "localDown": true, "bridgeDown": true])
        let connection = try Connection.profile(await fixtureProfile(udp: true))
        let transport = Transport(connection)
        defer { transport.close() }
        let state = try await transport.api(["action": "state"])
        let chat = try XCTUnwrap(state["chat"] as? String)
        XCTAssertEqual(transport.route, "Private tunnel")
        let session = UUID().uuidString
        let voice = try await transport.api(["action": "start", "chat": chat, "session": session])
        XCTAssertEqual(voice["inputAcknowledged"] as? Bool, true)
        let pcm = Data(repeating: 17, count: 2048)
        let reply = try await transport.api(["action": "exchange", "chat": chat, "session": session,
            "input": 1, "pcm": pcm.base64EncodedString(), "generation": 1, "played": 0, "received": 0])
        XCTAssertEqual(reply["input"] as? Int, 1)
        var status = try await fixture(["localDown": false])
        XCTAssertEqual(status["inputBytes"] as? Int, pcm.count)
        XCTAssertEqual(status["bridgeOpens"] as? Int, 0, "Native VPN must not depend on the WSS bridge.")
        let deadline = ContinuousClock.now.advanced(by: .seconds(7))
        while transport.route != "Wi-Fi", ContinuousClock.now < deadline {
            _ = try await transport.api(["action": "state", "chat": chat])
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(transport.route, "Wi-Fi")
        _ = try await transport.api(["action": "stop", "chat": chat, "session": session])
        status = try await fixture(["reset": true])
        XCTAssertEqual(status["bridgeOpens"] as? Int, 0)
    }

    @MainActor func testForegroundReplacesIdleWebSocketWithoutInterruptingNativeVPN() async throws {
        for udp in [false, true] {
            _ = try await fixture(["reset": true, "localDown": true])
            let transport = Transport(try Connection.profile(await fixtureProfile(udp: udp)))
            defer { transport.close() }
            _ = try await transport.api(["action": "state"])
            let before = try await fixture()
            transport.foreground()
            let started = ContinuousClock.now
            _ = try await transport.api(["action": "state"])
            print("Foreground route recovery (UDP=\(udp)): \(started.duration(to: .now))")
            let after = try await fixture()
            XCTAssertEqual(after["bridgeOpens"] as? Int, (before["bridgeOpens"] as? Int ?? 0) + (udp ? 0 : 1))
            XCTAssertEqual(transport.route, "Private tunnel")
        }
    }

    @MainActor func testForegroundRacesStaleLANInsteadOfWaitingForItsRequestTimeout() async throws {
        _ = try await fixture(["reset": true])
        let transport = Transport(try Connection.profile(await fixtureProfile()))
        defer { transport.close() }
        _ = try await transport.api(["action": "state"])
        XCTAssertEqual(transport.route, "Wi-Fi")
        _ = try await fixture(["localHang": true])
        transport.foreground()
        let started = ContinuousClock.now
        _ = try await transport.api(["action": "new"])
        let elapsed = started.duration(to: .now)
        print("Foreground stale LAN recovery: \(elapsed)")
        XCTAssertLessThan(elapsed, .milliseconds(800))
        XCTAssertEqual(transport.route, "Private tunnel")
        let status = try await fixture(["localHang": false])
        let requests = try XCTUnwrap(status["actionRequests"] as? [[String: Any]])
        XCTAssertEqual(requests.filter { $0["action"] as? String == "new" }.count, 1)
    }

    @MainActor func testClosingDuringLocalProbeCannotCreateTaskOnInvalidatedSession() async throws {
        _ = try await fixture(["reset": true])
        let connection = try Connection.profile(await fixtureProfile())
        for _ in 0..<50 {
            let transport = Transport(connection)
            let request = Task { try? await transport.api(["action": "state"]) }
            await Task.yield()
            transport.close()
            _ = await request.value
            do {
                _ = try await transport.api(["action": "state"])
                XCTFail("Closed transports must reject requests before creating a URLSession task.")
            } catch is CancellationError { }
        }
    }

    private func fixture(_ fields: [String: Bool] = [:]) async throws -> [String: Any] {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:4787/control")!)
        request.httpMethod = "POST"
        request.httpBody = try JSONSerialization.data(withJSONObject: fields)
        let (data, response) = try await URLSession.shared.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    @MainActor func testWiFiToCellularRetiresTunnelWithoutReplayingPosts() async throws {
        try await handover(interfaces: [-1], cellular: true)
    }

    @MainActor func testInterfaceLossRetiresTunnelWithoutReplayingPosts() async throws {
        try await handover(interfaces: [], cellular: false)
    }

    @MainActor func testNoncellularInterfaceChangeRetiresTunnelWithoutReplayingPosts() async throws {
        try await handover(interfaces: [-1], cellular: false)
    }

    @MainActor private func handover(interfaces: [Int], cellular: Bool) async throws {
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { _ in }
        monitor.start(queue: .global(qos: .utility))
        defer { monitor.cancel() }
        let pathDeadline = ContinuousClock.now.advanced(by: .seconds(3))
        while monitor.currentPath.status != .satisfied, ContinuousClock.now < pathDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let path = monitor.currentPath
        guard path.status == .satisfied, !path.usesInterfaceType(.cellular) else {
            XCTFail("This local simulator fixture requires a satisfied noncellular path.")
            return
        }
        _ = try await fixture(["reset": true, "localDown": true])
        let connection = try Connection.profile(await fixtureProfile())
        let transport = Transport(connection)
        defer { transport.close() }
        transport.networkChanged(path)
        let initial = try await transport.api(["action": "state"])
        let chat = try XCTUnwrap(initial["chat"] as? String), session = UUID().uuidString
        _ = try await transport.api(["action": "start", "chat": chat, "session": session])
        let capture = MicrophoneBuffer()
        let pcm = Data(repeating: 23, count: 2048)
        capture.append(pcm)
        let packet = try capture.take()
        let fields: [String: Any] = ["action": "exchange", "chat": chat, "session": session,
            "input": packet.1, "pcm": packet.0.base64EncodedString(), "generation": 1, "played": 0, "received": 0]
        _ = try await fixture(["holdRemoteInput": true, "deferLifecycle": true])
        var voiceFinished = false, postFinished = false
        let voice = Task { () -> Result<[String: Any], Error> in
            defer { voiceFinished = true }
            do { return .success(try await transport.api(fields)) }
            catch { return .failure(error) }
        }
        let post = Task { () -> Result<[String: Any], Error> in
            defer { postFinished = true }
            do { return .success(try await transport.api(["action": "new"])) }
            catch { return .failure(error) }
        }
        defer { voice.cancel(); post.cancel() }
        do {
            var status = try await fixture()
            let heldDeadline = ContinuousClock.now.advanced(by: .seconds(3))
            while (status["pendingRemoteInput"] as? Int != 1 || (status["pendingActions"] as? [Any])?.count != 1), ContinuousClock.now < heldDeadline {
                try await Task.sleep(for: .milliseconds(20)); status = try await fixture()
            }
            XCTAssertEqual(status["pendingRemoteInput"] as? Int, 1)
            XCTAssertEqual((status["pendingActions"] as? [Any])?.count, 1)
            XCTAssertEqual(status["inputAccepted"] as? Int, packet.1)
            let opens = try XCTUnwrap(status["bridgeOpens"] as? Int)
            transport.foreground()
            // Foreground and duplicate NWPath callbacks must not interrupt either held POST.
            transport.networkChanged(path)
            transport.networkChanged(path)
            try await Task.sleep(for: .milliseconds(200))
            XCTAssertFalse(voiceFinished)
            XCTAssertFalse(postFinished)
            status = try await fixture()
            XCTAssertEqual(status["bridgeOpens"] as? Int, opens)

            transport.networkChanged(interfaces: interfaces, cellular: cellular)
            let failedDeadline = ContinuousClock.now.advanced(by: .seconds(1))
            while (!voiceFinished || !postFinished), ContinuousClock.now < failedDeadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertTrue(voiceFinished, "Handover must fail promptly instead of waiting for the 15-second tunnel timeout.")
            XCTAssertTrue(postFinished, "Every request on the stale tunnel must return to its caller.")
            if !voiceFinished || !postFinished { voice.cancel(); post.cancel() }
            for result in [await voice.value, await post.value] {
                if case .success = result { XCTFail("The remote replies are still held.") }
            }
            status = try await fixture()
            XCTAssertEqual(status["inputRetries"] as? Int, 0, "Transport must not replay accepted microphone input itself.")
            XCTAssertEqual(status["bridgeOpens"] as? Int, opens, "Only a caller's next request may open a replacement tunnel.")

            // A caller may retry the acknowledged voice protocol with identical bytes.
            if interfaces.isEmpty { transport.networkChanged(interfaces: [-1], cellular: true) }
            let retry = try capture.take()
            XCTAssertEqual(retry.1, packet.1)
            XCTAssertEqual(retry.0, pcm)
            let reply = try await transport.api(fields)
            try capture.acknowledge(try XCTUnwrap(reply["input"] as? Int))
            XCTAssertFalse(try XCTUnwrap(reply["pcm"] as? String).isEmpty, "The replacement tunnel must deliver reply audio.")
            XCTAssertEqual(transport.route, "Private tunnel")
            status = try await fixture(["releaseRemoteInput": true, "releaseActions": true, "localDown": false])
            XCTAssertEqual(status["bridgeOpens"] as? Int, opens + 1)
            XCTAssertEqual(status["inputAccepted"] as? Int, packet.1)
            XCTAssertEqual(status["inputBytes"] as? Int, pcm.count)
            XCTAssertEqual(status["inputRetries"] as? Int, 1)
            XCTAssertEqual(status["inputMismatches"] as? Int, 0)
            let requests = try XCTUnwrap(status["actionRequests"] as? [[String: Any]])
            XCTAssertEqual(requests.filter { $0["action"] as? String == "new" }.count, 1,
                "The arbitrary POST must never be replayed across handover.")
            XCTAssertTrue(try capture.take().0.isEmpty)
            _ = try await transport.api(["action": "stop", "chat": chat, "session": session])
        } catch {
            voice.cancel(); post.cancel(); _ = await voice.value; _ = await post.value
            _ = try? await fixture(["releaseRemoteInput": true, "releaseActions": true, "localDown": false])
            throw error
        }
    }

    @MainActor func testFirstActionUsesTunnelWhenInitialPathUpdateInvalidatesLANProbe() async throws {
        _ = try await fixture(["reset": true, "localHang": true])
        let connection = try Connection.profile(await fixtureProfile())
        let transport = Transport(connection)
        defer { transport.close() }
        do {
            // Start before yielding to the monitor's initial path callback. The
            // tunnel must win without waiting for the held LAN health probe.
            let started = Date()
            let response = try await transport.api(["action": "new"])
            let elapsed = Date().timeIntervalSince(started)
            print(String(format: "Initial route with held LAN health: %.3fs", elapsed))
            XCTAssertLessThan(elapsed, 0.8, "A working tunnel must not wait for the 1.2-second LAN timeout.")
            XCTAssertNotNil(response["chat"] as? String)
            XCTAssertEqual(transport.route, "Private tunnel")
            let status = try await fixture(["localHang": false])
            let requests = try XCTUnwrap(status["actionRequests"] as? [[String: Any]])
            XCTAssertEqual(requests.filter { $0["action"] as? String == "new" }.count, 1,
                "Routing must complete before the new-conversation POST is sent exactly once.")
        } catch {
            _ = try? await fixture(["localHang": false])
            throw error
        }
    }

    @MainActor func testHealthyLANWinsWhenConcurrentTunnelFails() async throws {
        _ = try await fixture(["reset": true])
        var connection = try Connection.profile(await fixtureProfile())
        connection.remote?.bridge_url = "wss://localhost:1/tunnel"
        let transport = Transport(connection)
        defer { transport.close() }
        let response = try await transport.api(["action": "new"])
        XCTAssertNotNil(response["chat"] as? String)
        XCTAssertEqual(transport.route, "Wi-Fi")
        let status = try await fixture()
        let requests = try XCTUnwrap(status["actionRequests"] as? [[String: Any]])
        XCTAssertEqual(requests.filter { $0["action"] as? String == "new" }.count, 1)
    }

    @MainActor func testWarmLANDoesNotWaitForPeriodicHealthProbe() async throws {
        _ = try await fixture(["reset": true])
        let connection = try Connection.profile(await fixtureProfile())
        let transport = Transport(connection)
        defer { transport.close() }
        _ = try await transport.api(["action": "state"])
        XCTAssertEqual(transport.route, "Wi-Fi")
        try await Task.sleep(for: .milliseconds(5100))
        _ = try await fixture(["healthHang": true])
        do {
            let started = Date()
            _ = try await transport.api(["action": "state"])
            let elapsed = Date().timeIntervalSince(started)
            print(String(format: "Warm LAN with held health after 5 seconds: %.3fs", elapsed))
            XCTAssertLessThan(elapsed, 0.1, "Confirmed LAN requests must not wait for another health probe.")
            XCTAssertEqual(transport.route, "Wi-Fi")
        } catch {
            _ = try? await fixture(["healthHang": false])
            throw error
        }
        _ = try await fixture(["healthHang": false])
    }

    @MainActor func testOlderLANReplyCannotReplaceActiveTunnelRoute() async throws {
        _ = try await fixture(["reset": true])
        let connection = try Connection.profile(await fixtureProfile())
        let transport = Transport(connection)
        defer { transport.close() }
        let initial = try await transport.api(["action": "state"])
        XCTAssertEqual(initial["status"] as? String, "ok")
        let chat = try XCTUnwrap(initial["chat"] as? String)
        XCTAssertEqual(transport.route, "Wi-Fi")
        _ = try await fixture(["deferLifecycle": true])
        let listing = Task { try await transport.api(["action": "list"]) }
        defer { listing.cancel() }
        do {
            var status = try await fixture()
            let deadline = ContinuousClock.now.advanced(by: .seconds(3))
            while (status["pendingActions"] as? [Any])?.count != 1, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20)); status = try await fixture()
            }
            XCTAssertEqual((status["pendingActions"] as? [Any])?.count, 1)
            // Only new LAN requests hang; the already-held list can still reply.
            _ = try await fixture(["localHang": true])
            do {
                _ = try await transport.api(["action": "exchange"])
                XCTFail("The new LAN request must time out before switching routes.")
            } catch {
                XCTAssertEqual((error as NSError).domain, NSURLErrorDomain)
                XCTAssertEqual((error as NSError).code, NSURLErrorTimedOut)
            }
            let remote = try await transport.api(["action": "state", "chat": chat])
            XCTAssertEqual(remote["status"] as? String, "ok")
            XCTAssertEqual(remote["chat"] as? String, chat)
            XCTAssertEqual(transport.route, "Private tunnel")
            _ = try await fixture(["releaseActions": true])
            let listed = try await listing.value
            XCTAssertEqual(listed["status"] as? String, "ok")
            XCTAssertNotNil(listed["chats"] as? [Any])
            XCTAssertEqual(transport.route, "Private tunnel", "An older LAN reply must not overwrite the newer route.")
            let next = try await transport.api(["action": "state", "chat": chat])
            XCTAssertEqual(next["status"] as? String, "ok")
            XCTAssertEqual(next["chat"] as? String, chat)
            XCTAssertEqual(transport.route, "Private tunnel", "The next request still uses the tunnel after the old LAN reply.")
            status = try await fixture(["localHang": false])
            XCTAssertEqual(status["tunnels"] as? Int, 1)
            let actions = try XCTUnwrap(status["actionRequests"] as? [[String: Any]])
            XCTAssertEqual(actions.filter { $0["action"] as? String == "list" }.count, 1)
        } catch {
            listing.cancel(); _ = try? await listing.value
            _ = try? await fixture(["releaseActions": true, "localHang": false])
            throw error
        }
    }

    @MainActor func testTunnelDrainsLargeReplyWithoutSleepingBetweenBufferedChunks() async throws {
        _ = try await fixture(["reset": true])
        let connection = try Connection.profile(await fixtureProfile())
        let transport = Transport(connection)
        defer { transport.close() }
        let text = String(repeating: "x", count: 1024 * 1024)
        _ = try await transport.api(["action": "send", "chat": "11111111-1111-4111-8111-111111111111",
                                     "message": UUID().uuidString, "text": text])
        let tunnel = try NativeTunnel(connection: connection)
        defer { tunnel.close() }
        _ = try await tunnel.request(body: JSONSerialization.data(withJSONObject: ["action": "list"]))
        let started = Date()
        let reply = try await tunnel.request(body: JSONSerialization.data(withJSONObject: ["action": "state", "format": "markdown"]))
        let elapsed = Date().timeIntervalSince(started)
        print(String(format: "Warm tunnel 1 MiB state reply: %.3fs", elapsed))
        XCTAssertEqual(reply.0, 200)
        let state = try XCTUnwrap(JSONSerialization.jsonObject(with: reply.1) as? [String: Any])
        let messages = try XCTUnwrap(state["messages"] as? [[String: Any]])
        XCTAssertEqual(messages.first?["text"] as? String, text)
        XCTAssertLessThan(elapsed, 0.6, "Available tunnel bytes must wake the reader without a polling delay.")
    }

    @MainActor func testTunnelTypicalReplyArrivesUnder100Milliseconds() async throws {
        _ = try await fixture(["reset": true])
        let connection = try Connection.profile(await fixtureProfile())
        let transport = Transport(connection)
        defer { transport.close() }
        let text = String(repeating: "x", count: 90 * 1024)
        _ = try await transport.api(["action": "send", "chat": "11111111-1111-4111-8111-111111111111",
                                     "message": UUID().uuidString, "text": text])
        let tunnel = try NativeTunnel(connection: connection)
        defer { tunnel.close() }
        _ = try await tunnel.request(body: JSONSerialization.data(withJSONObject: ["action": "list"]))
        let started = Date()
        let reply = try await tunnel.request(body: JSONSerialization.data(withJSONObject: ["action": "state", "format": "markdown"]))
        let elapsed = Date().timeIntervalSince(started)
        print(String(format: "Warm tunnel 90 KiB state reply: %.3fs", elapsed))
        XCTAssertEqual(reply.0, 200)
        let state = try XCTUnwrap(JSONSerialization.jsonObject(with: reply.1) as? [String: Any])
        let messages = try XCTUnwrap(state["messages"] as? [[String: Any]])
        XCTAssertEqual(messages.first?["text"] as? String, text)
        XCTAssertLessThan(elapsed, 0.1, "Available tunnel bytes must wake the reader without a polling delay.")
    }
}

extension TransportRoutingTests {
    @MainActor func testNativeVPNKeepsHeldVoiceRequestAcrossCellularHandover() async throws {
        try await voiceHandover(udp: true, losesPath: false)
    }

    @MainActor func testNativeVPNRetriesHeldVoiceInputAfterPathLoss() async throws {
        try await voiceHandover(udp: true, losesPath: true)
    }

    @MainActor func testWSSRetriesHeldVoiceInputAfterCellularHandover() async throws {
        try await voiceHandover(udp: false, losesPath: false)
    }

    @MainActor private func voiceHandover(udp: Bool, losesPath: Bool) async throws {
        _ = try await fixture(["reset": true, "localDown": true, "bridgeDown": udp])
        let store = ConversationStore()
        await store.disconnect(); await store.connect(try await fixtureProfile(udp: udp)); store.foreground(false)
        do {
            let transport = try XCTUnwrap(store.transport)
            store.startVoice()
            var status = try await fixture()
            var deadline = ContinuousClock.now.advanced(by: .seconds(10))
            while (!store.voiceOn || (status["played"] as? Int ?? 0) == 0), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20)); status = try await fixture()
            }
            XCTAssertTrue(store.voiceOn, store.notice)
            XCTAssertEqual(transport.route, "Private tunnel")
            XCTAssertGreaterThan(status["played"] as? Int ?? 0, 0)
            let session = try XCTUnwrap(status["session"] as? String)
            _ = try await fixture(["holdRemoteInput": true])
            deadline = ContinuousClock.now.advanced(by: .seconds(3))
            repeat {
                try await Task.sleep(for: .milliseconds(20)); status = try await fixture()
            } while status["pendingRemoteInput"] as? Int != 1 && ContinuousClock.now < deadline
            XCTAssertEqual(status["pendingRemoteInput"] as? Int, 1)
            let accepted = try XCTUnwrap(status["inputAccepted"] as? Int)
            let opens = try XCTUnwrap(status["bridgeOpens"] as? Int)
            let held = try XCTUnwrap((status["playbackRequests"] as? [[String: Int]])?.last)
            let savedOutputSent = try XCTUnwrap(status["outputSent"] as? Int)
            XCTAssertEqual(held["input"], accepted)

            if losesPath { transport.networkChanged(interfaces: [], cellular: false) }
            transport.networkChanged(interfaces: [-1], cellular: true)
            transport.networkChanged(interfaces: [-1], cellular: true)
            if udp && !losesPath {
                // A viable native UDP path follows routing without killing healthy requests.
                try await Task.sleep(for: .milliseconds(200))
                status = try await fixture()
                XCTAssertEqual(status["inputRetries"] as? Int, 0)
                XCTAssertEqual(status["inputAccepted"] as? Int, accepted)
                XCTAssertEqual(status["pendingRemoteInput"] as? Int, 1)
                _ = try await fixture(["releaseRemoteInput": true])
            }
            // The store owns retries; no test-side exchange may rescue the voice pump.
            deadline = ContinuousClock.now.advanced(by: .seconds(8))
            repeat {
                try await Task.sleep(for: .milliseconds(20)); status = try await fixture()
            } while ((status["played"] as? Int ?? 0) <= savedOutputSent || store.reconnecting) && ContinuousClock.now < deadline
            XCTAssertEqual(status["session"] as? String, session)
            XCTAssertEqual((status["startRequests"] as? [String])?.count, 1)
            XCTAssertEqual(status["pendingRemoteInput"] as? Int, udp && !losesPath ? 0 : 1)
            XCTAssertEqual(status["inputRetries"] as? Int, udp && !losesPath ? 0 : 1,
                           "Retired requests must retry the accepted packet exactly once with its original identity.")
            XCTAssertEqual(status["inputMismatches"] as? Int, 0)
            XCTAssertGreaterThan(status["inputAccepted"] as? Int ?? 0, accepted)
            XCTAssertGreaterThan(status["played"] as? Int ?? 0, savedOutputSent,
                                 "Recovery must play audio sent after handover began.")
            XCTAssertEqual(status["bridgeOpens"] as? Int, udp ? 0 : opens + 1)
            XCTAssertTrue(store.voiceOn, store.notice)
            XCTAssertFalse(store.reconnecting)
            XCTAssertTrue(store.notice.isEmpty, store.notice)
            XCTAssertEqual(transport.route, "Private tunnel")
        } catch {
            _ = try? await fixture(["releaseRemoteInput": true])
            await store.disconnect()
            throw error
        }
        _ = try await fixture(["releaseRemoteInput": true])
        await store.disconnect()
    }
}
