import XCTest
@testable import HeyConversation

final class TransportRoutingTests: XCTestCase {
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

    @MainActor func testFirstActionUsesTunnelWhenInitialPathUpdateInvalidatesLANProbe() async throws {
        _ = try await fixture(["reset": true, "localHang": true])
        let connection = try Connection.profile(await fixtureProfile())
        let transport = Transport(connection)
        defer { transport.close() }
        do {
            // Start before yielding to the monitor's initial path callback. The held
            // LAN probe must be resolved again before choosing a route for this POST.
            let response = try await transport.api(["action": "new"])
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
}
