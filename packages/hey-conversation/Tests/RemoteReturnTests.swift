import XCTest
@testable import HeyConversation

final class RemoteReturnTests: XCTestCase {
    private func fixture(_ fields: [String: Bool] = [:]) async throws -> [String: Any] {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:4787/control")!)
        request.httpMethod = "POST"
        request.httpBody = try JSONSerialization.data(withJSONObject: fields)
        let (data, response) = try await URLSession.shared.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    @MainActor func testAcceptedRemoteVoiceReplyDoesNotBlockRetryAfterLANReturns() async throws {
        _ = try await fixture(["reset": true, "localDown": true])
        let connection = try Connection.profile(await fixtureProfile())
        let transport = Transport(connection)
        defer { transport.close() }
        let state = try await transport.api(["action": "state"])
        let chat = try XCTUnwrap(state["chat"] as? String), session = UUID().uuidString
        let ready = try await transport.api(["action": "start", "chat": chat, "session": session])
        XCTAssertEqual(ready["inputAcknowledged"] as? Bool, true)
        XCTAssertEqual(transport.route, "Private tunnel")

        let capture = MicrophoneBuffer()
        let firstPCM = Data(repeating: 17, count: 2048), laterPCM = Data(repeating: 42, count: 1024)
        capture.append(firstPCM)
        let first = try capture.take()
        let fields: [String: Any] = ["action": "exchange", "chat": chat, "session": session,
            "input": first.1, "pcm": first.0.base64EncodedString(), "generation": 1, "played": 0, "received": 0]
        _ = try await fixture(["holdRemoteInput": true, "deferLifecycle": true])
        var finished = false
        let pending = Task { () -> Result<[String: Any], Error> in
            defer { finished = true }
            do { return .success(try await transport.api(fields)) }
            catch { return .failure(error) }
        }
        var listFinished = false
        let listing = Task {
            defer { listFinished = true }
            return try await transport.api(["action": "list"])
        }
        defer { pending.cancel(); listing.cancel() }
        do {
            var status = try await fixture()
            let acceptedDeadline = ContinuousClock.now.advanced(by: .seconds(3))
            while (status["pendingRemoteInput"] as? Int != 1 || (status["pendingActions"] as? [Any])?.count != 1),
                  ContinuousClock.now < acceptedDeadline {
                try await Task.sleep(for: .milliseconds(20)); status = try await fixture()
            }
            XCTAssertEqual(status["pendingRemoteInput"] as? Int, 1)
            XCTAssertEqual((status["pendingActions"] as? [Any])?.count, 1)
            let bridgeOpens = try XCTUnwrap(status["bridgeOpens"] as? Int)
            XCTAssertEqual(status["inputAccepted"] as? Int, first.1)
            XCTAssertEqual(status["inputBytes"] as? Int, firstPCM.count)
            XCTAssertFalse(finished, "The accepted remote reply must remain held until the route changes.")
            capture.append(laterPCM)
            _ = try await fixture(["localDown": false])

            // Allow the existing five-second LAN probe interval independently of
            // the time an already accepted voice request takes to yield afterward.
            let returning = Date()
            while transport.route != "Wi-Fi", Date().timeIntervalSince(returning) < 7 {
                _ = try await transport.api(["action": "state", "chat": chat, "session": session])
                if transport.route != "Wi-Fi" { try await Task.sleep(for: .milliseconds(50)) }
            }
            XCTAssertEqual(transport.route, "Wi-Fi")
            let localReady = Date()
            while !finished, Date().timeIntervalSince(localReady) < 2 {
                try await Task.sleep(for: .milliseconds(20))
            }
            print(String(format: "Return-home LAN discovery %.3fs; held exchange finished=%@ after %.3fs of confirmed LAN", localReady.timeIntervalSince(returning), String(finished), Date().timeIntervalSince(localReady)))
            XCTAssertTrue(finished, "Voice stayed blocked after LAN was reachable; it must not wait for the 15-second tunnel deadline.")
            // End the negative run promptly while still checking the caller's
            // acknowledged retry and cleanup. This cancellation is not recovery.
            if !finished { pending.cancel() }
            switch await pending.value {
            case .success: XCTFail("The held remote reply must not complete before the fixture releases it.")
            case .failure(let error):
                XCTAssertTrue(error is CancellationError, error.localizedDescription)
            }
            XCTAssertFalse(listFinished, "Yielding voice to LAN must not abort the held generic request.")
            status = try await fixture()
            XCTAssertEqual(status["tunnels"] as? Int, 1, "Keep the tunnel while the generic request is unfinished.")
            XCTAssertEqual(status["bridgeOpens"] as? Int, bridgeOpens)
            let retry = try capture.take()
            XCTAssertEqual(retry.1, first.1)
            XCTAssertEqual(retry.0, firstPCM)
            XCTAssertEqual(capture.queuedBytes, laterPCM.count)
            let reply = try await transport.api(fields)
            try capture.acknowledge(try XCTUnwrap(reply["input"] as? Int))
            XCTAssertEqual(transport.route, "Wi-Fi")
            status = try await fixture()
            XCTAssertEqual(status["inputAccepted"] as? Int, 1)
            XCTAssertEqual(status["inputBytes"] as? Int, firstPCM.count)
            XCTAssertEqual(status["inputRetries"] as? Int, 1)
            XCTAssertEqual(status["inputMismatches"] as? Int, 0)

            let next = try capture.take()
            XCTAssertEqual(next.1, 2)
            XCTAssertEqual(next.0, laterPCM)
            let nextReply = try await transport.api(["action": "exchange", "chat": chat, "session": session,
                "input": next.1, "pcm": next.0.base64EncodedString(), "generation": 1, "played": 0, "received": 0])
            try capture.acknowledge(try XCTUnwrap(nextReply["input"] as? Int))
            XCTAssertFalse(listFinished)
            _ = try await fixture(["releaseActions": true])
            let listed = try await listing.value
            XCTAssertNotNil(listed["chats"] as? [Any])
            let closeDeadline = ContinuousClock.now.advanced(by: .seconds(2))
            status = try await fixture()
            while status["tunnels"] as? Int != 0, ContinuousClock.now < closeDeadline {
                try await Task.sleep(for: .milliseconds(20)); status = try await fixture()
            }
            XCTAssertEqual(status["tunnels"] as? Int, 0)
            XCTAssertEqual(transport.route, "Wi-Fi", "Finishing an older remote request must not restore a closed tunnel as the active route.")
            XCTAssertEqual(status["bridgeOpens"] as? Int, bridgeOpens)
            let actions = try XCTUnwrap(status["actionRequests"] as? [[String: Any]])
            XCTAssertEqual(actions.filter { $0["action"] as? String == "list" }.count, 1, "The generic POST must never be replayed.")
            XCTAssertEqual(status["inputAccepted"] as? Int, 2)
            XCTAssertEqual(status["inputBytes"] as? Int, firstPCM.count + laterPCM.count)
            XCTAssertEqual(status["inputRetries"] as? Int, 1)
            XCTAssertEqual(status["inputMismatches"] as? Int, 0)
            XCTAssertEqual(status["session"] as? String, session)
            XCTAssertTrue(try capture.take().0.isEmpty)
            _ = try await transport.api(["action": "stop", "chat": chat, "session": session])
            _ = try await fixture(["releaseRemoteInput": true, "localDown": false])
        } catch {
            pending.cancel(); _ = await pending.value
            listing.cancel(); _ = try? await listing.value
            _ = try? await fixture(["releaseRemoteInput": true, "releaseActions": true, "localDown": false])
            throw error
        }
    }
}
