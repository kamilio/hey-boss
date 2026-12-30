import XCTest
import CryptoKit
import Security
@testable import HeyConversation

final class PairingTests: XCTestCase {
    private let pin = String(repeating: "a", count: 64)
    private func link(_ server: String = "https://mac.local:4785", code: String = "AB23CD45") -> String {
        var url = URLComponents(string: "heyconversation://pair")!
        url.queryItems = [URLQueryItem(name: "server", value: server), URLQueryItem(name: "code", value: code),
                          URLQueryItem(name: "fingerprint", value: pin)]
        return url.string!
    }

    func testLinksAndRememberedServerNeverStoreCode() throws {
        let defaults = UserDefaults.standard
        let previous = defaults.object(forKey: "pairingServer")
        defer { defaults.set(previous, forKey: "pairingServer") }
        defaults.removeObject(forKey: "pairingServer")
        XCTAssertThrowsError(try PairingLink("AB23CD45"))
        let parsed = try PairingLink(link())
        XCTAssertEqual(parsed.server.absoluteString, "https://mac.local:4785")
        XCTAssertEqual(parsed.code, "AB23CD45")
        XCTAssertEqual(parsed.fingerprint, pin)
        XCTAssertNil(defaults.object(forKey: "pairingServer"))
        parsed.rememberServer()
        XCTAssertEqual(defaults.dictionary(forKey: "pairingServer") as? [String: String],
                       ["server": "https://mac.local:4785", "fingerprint": pin])
        XCTAssertEqual(try PairingLink("9876ZYXW").code, "9876ZYXW")
        XCTAssertEqual(try PairingLink("ab23cd45").code, "AB23CD45")
        XCTAssertEqual(try PairingLink("9876ZYXW").server, parsed.server)
        let web = try PairingLink("https://mac.local:4785/pair-app#code=AB23CD45&fingerprint=\(pin)")
        XCTAssertEqual(web.server, parsed.server)
        XCTAssertEqual(web.fingerprint, pin)
    }

    func testRejectsAmbiguousOrNonLocalLinks() throws {
        for host in ["mac.local", "MAC.LOCAL", "mac.local.", "10.1.2.3", "172.16.0.2", "192.168.1.2", "169.254.1.2", "[fd12::1]", "[fe80::1]"] {
            XCTAssertNoThrow(try PairingLink(link("https://\(host):4785/")), host)
        }
        for server in ["http://mac.local", "https://user:pass@mac.local", "https://mac.local/api", "https://mac.local?x=1",
                       "https://mac.local#x", "https://mac.local:0", "https://mac.local:65536", "https://example.com",
                       "https://mac.local.example.com", "https://127.0.0.1", "https://8.8.8.8", "https://2130706433",
                       "https://010.1.2.3", "https://[::1]", "https://[::ffff:10.1.2.3]", "https://[2001:4860::1]"] {
            XCTAssertThrowsError(try PairingLink(link(server)), server)
        }
        for code in ["ab23cd45", "AB23CD4", "AB23CD456", "AB23CD4I", "AB23CD4L", "AB23CD4O", "AB23CD4U", "AB23CD4 "] {
            XCTAssertThrowsError(try PairingLink(link(code: code)), code)
        }
        for value in [link() + "&code=ZZZZZZZZ", link() + "&extra=1", link() + "#fragment",
                      link().replacingOccurrences(of: "//pair?", with: "//pair/?"),
                      link().replacingOccurrences(of: "//pair?", with: "//pair:123?"),
                      link().replacingOccurrences(of: "//pair?", with: "//user@pair?"),
                      link().replacingOccurrences(of: pin, with: pin.uppercased()),
                      link().replacingOccurrences(of: pin, with: String(pin.dropLast())),
                      "https://mac.local/pair-app?extra=1#code=AB23CD45&fingerprint=\(pin)",
                      "https://mac.local/pair-app#code=AB23CD45&code=AB23CD45&fingerprint=\(pin)",
                      "https://mac.local/pair-app#code=AB23CD45&fingerprint=\(pin)&extra=1"] {
            XCTAssertThrowsError(try PairingLink(value))
        }
    }

    func testExchangeRequestHasExactOriginAndPhoneIdentity() throws {
        for server in ["https://mac.local:4785", "https://mac.local:4785/"] {
            let request = try PairingLink(link(server)).request()
            XCTAssertEqual(request.url?.absoluteString, "https://mac.local:4785/exchange")
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Origin"), "https://mac.local:4785")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: String])
            XCTAssertEqual(body, ["code": "AB23CD45", "public_key": try Connection.identity().publicKey.rawRepresentation.base64EncodedString()])
        }
    }

    private func certificate() throws -> SecCertificate {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "PairingCertificate", withExtension: "cer"))
        return try XCTUnwrap(SecCertificateCreateWithData(nil, Data(contentsOf: url) as CFData))
    }

    private func trust(_ certificate: SecCertificate, at date: String = "2027-01-01T00:00:00Z") throws -> SecTrust {
        var trust: SecTrust?
        XCTAssertEqual(SecTrustCreateWithCertificates(certificate, SecPolicyCreateSSL(true, "pairing.local" as CFString), &trust), errSecSuccess)
        let value = try XCTUnwrap(trust)
        XCTAssertEqual(SecTrustSetVerifyDate(value, ISO8601DateFormatter().date(from: date)! as CFDate), errSecSuccess)
        return value
    }

    func testPinNeverBypassesHostnameOrCertificateValidity() throws {
        let leaf = try certificate()
        let fingerprint = SHA256.hash(data: SecCertificateCopyData(leaf) as Data).map { String(format: "%02x", $0) }.joined()
        let delegate = PairingTrust(host: "pairing.local", fingerprint: fingerprint)
        XCTAssertTrue(delegate.accepts(try trust(leaf)), "An exact leaf pin can bootstrap the otherwise untrusted certificate.")
        XCTAssertFalse(PairingTrust(host: "other.local", fingerprint: fingerprint).accepts(try trust(leaf)))
        XCTAssertFalse(PairingTrust(host: "pairing.local", fingerprint: pin).accepts(try trust(leaf)))
        XCTAssertFalse(delegate.accepts(try trust(leaf, at: "2040-01-01T00:00:00Z")), "An expired pinned leaf must fail.")
        XCTAssertFalse(delegate.accepts(try trust(leaf, at: "2020-01-01T00:00:00Z")), "A not-yet-valid pinned leaf must fail.")
    }

    func testExchangeNeverFollowsRedirects() {
        let delegate = PairingTrust(host: "pairing.local", fingerprint: pin)
        let url = URL(string: "https://public.example/exchange")!
        let response = HTTPURLResponse(url: url, statusCode: 307, httpVersion: nil, headerFields: nil)!
        var called = false
        delegate.urlSession(.shared, task: URLSession.shared.dataTask(with: url), willPerformHTTPRedirection: response,
                            newRequest: URLRequest(url: url)) { request in
            called = true; XCTAssertNil(request)
        }
        XCTAssertTrue(called)
    }

    @MainActor func testExchangedProfileSurvivesFailedConnectionAndReloadWithDrafts() async throws {
        let previous = try Connection.load()
        let cache = try? Data(contentsOf: SavedConversation.url)
        defer {
            if let previous { try? previous.save() } else { try? Connection.forget() }
            if let cache { try? cache.write(to: SavedConversation.url, options: .atomic) }
            else { try? FileManager.default.removeItem(at: SavedConversation.url) }
        }
        let json: [String: Any] = ["public_key": try Connection.identity().publicKey.rawRepresentation.base64EncodedString(),
            "bridge_url": "wss://127.0.0.1:9/tunnel", "router_public_key": Data(repeating: 1, count: 32).base64EncodedString(),
            "tunnel_address": "10.42.0.2", "backend_url": "https://backend.internal:4785/", "token": "fixture-token"]
        let connection = try Connection.profile(String(decoding: JSONSerialization.data(withJSONObject: json), as: UTF8.self))
        var saved = SavedConversation(); saved.origin = connection.storageID; saved.chat = "fixture-chat"
        saved.drafts["fixture-chat"] = "Keep this draft."
        saved.outbox = [OutboxMessage(chat: "fixture-chat", text: "Keep this message.", error: "Held for test")]
        try saved.save(); try Connection.forget()
        let store = ConversationStore()
        defer { store.foreground(false); store.transport?.close() }
        try store.savePairing(connection)
        XCTAssertEqual(try Connection.load()?.storageID, connection.storageID, "The consumed code must not be needed again.")
        do { _ = try await store.transport?.verify(); XCTFail("The fixture port is closed.") } catch { }
        let reloaded = ConversationStore()
        defer { reloaded.foreground(false); reloaded.transport?.close() }
        XCTAssertNotNil(reloaded.transport)
        XCTAssertEqual(reloaded.draft, "Keep this draft.")
        XCTAssertEqual(reloaded.saved.outbox.map(\.id), saved.outbox.map(\.id))
        var other = connection; other.remote?.backend_url = "https://other.internal:4785/"
        XCTAssertThrowsError(try reloaded.savePairing(other))
        XCTAssertEqual(try Connection.load()?.storageID, connection.storageID)
    }
}
