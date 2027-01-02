import XCTest
import CryptoKit
import Network
@testable import HeyConversation

@MainActor
final class ConnectionDiagnosticsTests: XCTestCase {
    func testCellularFailureRemainsQueuedAfterFailedLANUploads() async throws {
        let diagnostics = ConnectionDiagnostics(connection())
        func queued() throws -> [Data] {
            try XCTUnwrap(Mirror(reflecting: diagnostics).children.first { $0.label == "pending" }?.value as? [Data])
        }
        diagnostics.route = .cellular
        diagnostics.record(.request_failed, error: NWError.posix(.ENETDOWN))
        let original = try XCTUnwrap(queued().first)
        // No mac.local collector exists in the isolated fixture. Exhaust both
        // bounded upload attempts; the failure must remain available at home.
        let sending = try XCTUnwrap(Mirror(reflecting: diagnostics).children.first { $0.label == "sending" }?.value as? Task<Void, Never>)
        await sending.value
        XCTAssertEqual(try queued(), [original])
        let event = try XCTUnwrap(JSONSerialization.jsonObject(with: original) as? [String: Any])
        XCTAssertEqual(event["route"] as? String, "cellular")
        XCTAssertEqual(event["error_domain"] as? String, NSPOSIXErrorDomain)
        XCTAssertEqual(event["error_code"] as? Int, Int(POSIXErrorCode.ENETDOWN.rawValue))
    }

    private func connection(host: String = "mac.local") -> Connection {
        Connection(origin: URL(string: "https://\(host):8443")!,
                   privateKey: Curve25519.KeyAgreement.PrivateKey().rawRepresentation.base64EncodedString(),
                   remote: Connection.Remote(bridge_url: "wss://\(host):8443/tunnel",
                       router_public_key: Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation.base64EncodedString(),
                       tunnel_address: "10.77.0.2", backend_url: "https://\(host):8443", ca_certificate: "fixture-ca", token: "private-token"))
    }

    func testLegacyPairingUsesPinnedMacBeforeVPNEnrollment() {
        var saved = connection()
        saved.remote?.backend_url = "https://mac.local:4785/"
        XCTAssertEqual(saved.localOrigin?.absoluteString, "https://mac.local:4785/")
        saved.remote?.ca_certificate = nil
        XCTAssertNil(saved.localOrigin)
        saved.remote?.ca_certificate = "fixture-ca"
        saved.remote?.backend_url = "https://different.local:4785/"
        XCTAssertNil(saved.localOrigin)
        XCTAssertNil(connection(host: "example.com").localOrigin)
    }

    func testCollectorOnlyUsesMatchingLANBackendWithCA() throws {
        for host in ["mac.local", "Mac.LOCAL", "mac.local.", "192.168.1.20", "10.1.2.3", "172.16.0.1", "169.254.1.2", "[fd12::1]", "[fe80::1]"] {
            XCTAssertEqual(ConnectionDiagnostics.endpoint(connection(host: host))?.path, "/diagnostics", host)
        }
        for host in ["example.com", "mac.local.example.com", "local", "8.8.8.8", "127.0.0.1", "172.32.0.1", "192.169.1.2", "010.10.10.10", "0x08080808", "134744072", "[::1]", "[2001:4860:4860::8888]", "[::ffff:8.8.8.8]"] {
            XCTAssertNil(ConnectionDiagnostics.endpoint(connection(host: host)), host)
        }
        var value = connection()
        value.remote?.backend_url = "https://other.local:8443"
        XCTAssertNil(ConnectionDiagnostics.endpoint(value))
        for url in ["http://mac.local:8443", "https://user:secret@mac.local:8443", "https://mac.local:8443/api", "https://mac.local:8443?token=secret", "https://mac.local:8443#secret"] {
            value.remote?.backend_url = url
            XCTAssertNil(ConnectionDiagnostics.endpoint(value), url)
        }
        value = connection(); value.remote?.ca_certificate = nil
        XCTAssertNil(ConnectionDiagnostics.endpoint(value))
    }

    func testEventContainsOnlyBoundedMetadataAndOriginalCodes() throws {
        let underlying = NSError(domain: NSPOSIXErrorDomain, code: 61, userInfo: [NSLocalizedDescriptionKey: "private-payload"])
        let error = NSError(domain: NSURLErrorDomain, code: -1004, userInfo: [
            NSUnderlyingErrorKey: underlying, NSLocalizedDescriptionKey: "private-token private-key private-profile private-chat",
            NSURLErrorFailingURLErrorKey: URL(string: "https://private-host.local/secret")!,
            "headers": ["Authorization": "Bearer private-token"]])
        let event = ConnectionDiagnostics.Event(session: UUID(), build: "2026.12.30", stage: .websocket_complete,
            time_ms: UInt64.max, elapsed_ms: 123, error: error, status: 503, route: .wifi)
        let data = try JSONEncoder().encode(event)
        XCTAssertLessThanOrEqual(data.count, 4096)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(Set(json.keys), Set(["session", "build", "stage", "time_ms", "elapsed_ms", "error_domain", "error_code", "underlying_domain", "underlying_code", "status", "route"]))
        XCTAssertEqual(json["error_domain"] as? String, NSURLErrorDomain)
        XCTAssertEqual(json["error_code"] as? Int, -1004)
        XCTAssertEqual(json["underlying_domain"] as? String, NSPOSIXErrorDomain)
        XCTAssertEqual(json["underlying_code"] as? Int, 61)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("private-"))
        XCTAssertNotNil(UUID(uuidString: try XCTUnwrap(json["session"] as? String)))

        for build in ["private-token", String(repeating: "1", count: 33), ""] {
            let unsafe = ConnectionDiagnostics.Event(session: UUID(), build: build, stage: .connect, time_ms: 0, elapsed_ms: 0,
                error: NSError(domain: "private-token", code: 1), status: -1)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(unsafe)) as? [String: Any])
            XCTAssertEqual(json["build"] as? String, "0")
            XCTAssertNil(json["error_domain"]); XCTAssertNil(json["status"])
        }
    }

    func testNativePOSIXErrorsKeepTheirCanonicalDomainAndRawCode() throws {
        for code in [POSIXErrorCode.ENETDOWN, .ENETUNREACH, .ECONNREFUSED] {
            let event = ConnectionDiagnostics.Event(session: UUID(), build: "1", stage: .request_failed,
                time_ms: 0, elapsed_ms: 0, error: NWError.posix(code))
            let data = try JSONEncoder().encode(event)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(json["error_domain"] as? String, NSPOSIXErrorDomain)
            XCTAssertEqual(json["error_code"] as? Int, Int(code.rawValue))
            XCTAssertNil(json["underlying_domain"])
            XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("description"))
        }
        // A custom NSError domain must not impersonate the typed Network error.
        let custom = ConnectionDiagnostics.Event(session: UUID(), build: "1", stage: .request_failed,
            time_ms: 0, elapsed_ms: 0, error: NSError(domain: "Network.NWError", code: 50))
        XCTAssertNil(custom.error_domain)
    }

    func testUDPViabilityLossDoesNotThrottleTheActualRequestFailure() throws {
        // No collector endpoint: recording exercises the throttle without network I/O.
        let diagnostics = ConnectionDiagnostics(connection(host: "example.com"))
        func recorded() throws -> [ConnectionDiagnostics.Stage: TimeInterval] {
            try XCTUnwrap(Mirror(reflecting: diagnostics).children.first { $0.label == "last" }?.value
                as? [ConnectionDiagnostics.Stage: TimeInterval])
        }
        diagnostics.record(.udp_viability_lost, error: URLError(.networkConnectionLost))
        let viability = try XCTUnwrap(recorded()[.udp_viability_lost])
        diagnostics.record(.request_failed, error: NWError.posix(.ENETDOWN))
        let failure = try XCTUnwrap(recorded()[.request_failed])
        diagnostics.record(.udp_viability_lost, error: URLError(.networkConnectionLost))
        diagnostics.record(.request_failed, error: NWError.posix(.ENETUNREACH))
        XCTAssertEqual(try recorded()[.udp_viability_lost], viability)
        XCTAssertEqual(try recorded()[.request_failed], failure)
        XCTAssertEqual(try recorded().count, 2)
    }

    func testPropagatedViabilityLossDoesNotOccupyRequestFailureStage() async throws {
        var connection = connection(host: "127.0.0.1"); connection.remote?.ca_certificate = nil
        connection.remote?.bridge_url = "wss://127.0.0.1:9/tunnel"
        let diagnostics = ConnectionDiagnostics(connection)
        let tunnel = try NativeTunnel(connection: connection, diagnostics: diagnostics)
        defer { tunnel.close() }
        tunnel.recordFailure(URLError(.networkConnectionLost), stage: .udp_viability_lost)
        do {
            _ = try await tunnel.request(body: Data())
            XCTFail("The stored viability failure must still stop the request.")
        } catch { XCTAssertEqual((error as? URLError)?.code, .networkConnectionLost) }
        let before = try XCTUnwrap(Mirror(reflecting: diagnostics).children.first { $0.label == "last" }?.value
            as? [ConnectionDiagnostics.Stage: TimeInterval])
        XCTAssertNotNil(before[.udp_viability_lost])
        XCTAssertNil(before[.request_failed])
        tunnel.recordFailure(NWError.posix(.ENETDOWN), stage: .request_failed)
        let after = try XCTUnwrap(Mirror(reflecting: diagnostics).children.first { $0.label == "last" }?.value
            as? [ConnectionDiagnostics.Stage: TimeInterval])
        XCTAssertNotNil(after[.request_failed])
    }

    func testFirstFailureSurvivesLaterSendReceiveAndCompletionErrors() async throws {
        var connection = connection(host: "127.0.0.1"); connection.remote?.ca_certificate = nil
        connection.remote?.bridge_url = "wss://127.0.0.1:9/tunnel"
        let tunnel = try NativeTunnel(connection: connection)
        defer { tunnel.close() }
        let original = NSError(domain: NSURLErrorDomain, code: NSURLErrorServerCertificateUntrusted,
                               userInfo: [NSUnderlyingErrorKey: NSError(domain: NSOSStatusErrorDomain, code: -9807)])
        tunnel.recordFailure(original, stage: .websocket_receive)
        tunnel.recordFailure(NSError(domain: NSPOSIXErrorDomain, code: 57), stage: .websocket_send)
        tunnel.recordFailure(NSError(domain: NSURLErrorDomain, code: NSURLErrorNetworkConnectionLost), stage: .websocket_complete)
        XCTAssertTrue(tunnel.failure as NSError? === original)
        do {
            _ = try await tunnel.request(body: Data())
            XCTFail("The original failure must be thrown before sending a request.")
        } catch { XCTAssertTrue(error as NSError === original) }
    }

    func testCancellationAndCloseDoNotBecomeFailures() throws {
        var connection = connection(host: "127.0.0.1"); connection.remote?.ca_certificate = nil
        connection.remote?.bridge_url = "wss://127.0.0.1:9/tunnel"
        let tunnel = try NativeTunnel(connection: connection)
        tunnel.recordFailure(CancellationError(), stage: .websocket_receive)
        tunnel.recordFailure(URLError(.cancelled), stage: .websocket_complete)
        XCTAssertNil(tunnel.failure)
        tunnel.close()
        tunnel.recordFailure(URLError(.networkConnectionLost), stage: .websocket_send)
        XCTAssertNil(tunnel.failure)
        let event = ConnectionDiagnostics.Event(session: UUID(), build: "1", stage: .close, time_ms: 0, elapsed_ms: 0, error: URLError(.cancelled))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(event)) as? [String: Any])
        XCTAssertNil(json["error_domain"]); XCTAssertNil(json["error_code"])
    }

    func testDelegateCapturesCompletionAndNeverFollowsRedirects() {
        let delegate = NoRedirects()
        let socket = URLSession.shared.webSocketTask(with: URL(string: "wss://mac.local/tunnel")!)
        let original = NSError(domain: NSURLErrorDomain, code: -1004)
        var stages = [ConnectionDiagnostics.Stage]()
        delegate.webSocketEvent = { stage, error, status in
            stages.append(stage)
            if stage == .websocket_complete { XCTAssertTrue(error as NSError? === original) }
        }
        delegate.urlSession(.shared, webSocketTask: socket, didOpenWithProtocol: nil)
        delegate.urlSession(.shared, task: socket, didCompleteWithError: original)
        delegate.urlSession(.shared, webSocketTask: socket, didCloseWith: .goingAway, reason: Data("secret-reason".utf8))
        XCTAssertEqual(stages, [.websocket_open, .websocket_complete, .close])
        let url = URL(string: "https://public.example/diagnostics")!
        let response = HTTPURLResponse(url: url, statusCode: 307, httpVersion: nil, headerFields: nil)!
        var called = false
        delegate.urlSession(.shared, task: socket, willPerformHTTPRedirection: response, newRequest: URLRequest(url: url)) { request in
            called = true; XCTAssertNil(request)
        }
        XCTAssertTrue(called)
    }
}
