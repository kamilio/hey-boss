import Network
import XCTest
@testable import HeyConversation

final class NetworkReturnTests: XCTestCase {
    private func fixture(_ fields: [String: Bool] = [:]) async throws -> [String: Any] {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:4787/control")!)
        request.httpMethod = "POST"
        request.httpBody = try JSONSerialization.data(withJSONObject: fields)
        let (data, response) = try await URLSession.shared.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    @MainActor func testNetworkCallbackRecoversVoiceWhenEveryTunnelRequestIsHeld() async throws {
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
        let initial = try await transport.api(["action": "state"])
        let chat = try XCTUnwrap(initial["chat"] as? String), session = UUID().uuidString
        _ = try await transport.api(["action": "start", "chat": chat, "session": session])
        XCTAssertEqual(transport.route, "Private tunnel")
        let capture = MicrophoneBuffer()
        let pcm = Data(repeating: 23, count: 2048)
        capture.append(pcm)
        let packet = try capture.take()
        let fields: [String: Any] = ["action": "exchange", "chat": chat, "session": session,
            "input": packet.1, "pcm": packet.0.base64EncodedString(), "generation": 1, "played": 0, "received": 0]
        _ = try await fixture(["holdRemoteInput": true, "verifyDelay": true])
        var voiceFinished = false, stateFinished = false
        let voice = Task { () -> Result<[String: Any], Error> in
            defer { voiceFinished = true }
            do { return .success(try await transport.api(fields)) }
            catch { return .failure(error) }
        }
        let state = Task { () -> Result<[String: Any], Error> in
            defer { stateFinished = true }
            do { return .success(try await transport.api(["action": "state", "chat": chat, "session": session])) }
            catch { return .failure(error) }
        }
        defer { voice.cancel(); state.cancel() }
        do {
            var status = try await fixture()
            let heldDeadline = ContinuousClock.now.advanced(by: .seconds(3))
            while (status["pendingRemoteInput"] as? Int != 1 || status["verifyingStates"] as? Int != 1), ContinuousClock.now < heldDeadline {
                try await Task.sleep(for: .milliseconds(20)); status = try await fixture()
            }
            XCTAssertEqual(status["pendingRemoteInput"] as? Int, 1)
            XCTAssertEqual(status["verifyingStates"] as? Int, 1)
            XCTAssertEqual(status["inputAccepted"] as? Int, packet.1)
            XCTAssertFalse(voiceFinished)
            XCTAssertFalse(stateFinished)
            _ = try await fixture(["localDown": false])
            let changed = Date()
            transport.networkChanged(path)
            // No new api() call may start a probe: both app request loops are held.
            while !voiceFinished, Date().timeIntervalSince(changed) < 2 {
                try await Task.sleep(for: .milliseconds(20))
            }
            print(String(format: "All requests held: network callback recovered voice=%@ in %.3fs", String(voiceFinished), Date().timeIntervalSince(changed)))
            XCTAssertTrue(voiceFinished, "The network callback must discover LAN without waiting for an API request to finish.")
            XCTAssertFalse(stateFinished, "Recovering voice must not cancel an unrelated held request.")
            if !voiceFinished {
                voice.cancel(); state.cancel(); _ = await voice.value; _ = await state.value
                _ = try await fixture(["releaseRemoteInput": true, "releaseVerifyingStates": true, "localDown": false])
                return
            }
            switch await voice.value {
            case .success: XCTFail("The remote reply is still held; recovery must return control to the voice caller.")
            case .failure(let error):
                if let failure = error as? ConversationError { XCTAssertTrue(failure.retryable, failure.localizedDescription) }
            }
            let retry = try capture.take()
            XCTAssertEqual(retry.1, packet.1)
            XCTAssertEqual(retry.0, pcm)
            let reply = try await transport.api(fields)
            try capture.acknowledge(try XCTUnwrap(reply["input"] as? Int))
            XCTAssertEqual(transport.route, "Wi-Fi")
            XCTAssertFalse(stateFinished)
            status = try await fixture(["releaseVerifyingStates": true, "releaseRemoteInput": true])
            let stateReply = try await state.value.get()
            XCTAssertEqual(stateReply["chat"] as? String, chat)
            let closeDeadline = ContinuousClock.now.advanced(by: .seconds(2))
            while status["tunnels"] as? Int != 0, ContinuousClock.now < closeDeadline {
                try await Task.sleep(for: .milliseconds(20)); status = try await fixture()
            }
            XCTAssertEqual(status["tunnels"] as? Int, 0)
            XCTAssertEqual(status["inputAccepted"] as? Int, 1)
            XCTAssertEqual(status["inputBytes"] as? Int, pcm.count)
            XCTAssertEqual(status["inputRetries"] as? Int, 1)
            XCTAssertEqual(status["inputMismatches"] as? Int, 0)
            XCTAssertTrue(try capture.take().0.isEmpty)
            _ = try await transport.api(["action": "stop", "chat": chat, "session": session])
        } catch {
            voice.cancel(); state.cancel(); _ = await voice.value; _ = await state.value
            _ = try? await fixture(["releaseRemoteInput": true, "releaseVerifyingStates": true, "localDown": false])
            throw error
        }
    }
}
