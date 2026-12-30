import Foundation
import CryptoKit
import Security

struct PairingLink {
    let server: URL
    let fingerprint: String
    let code: String

    init(_ text: String) throws {
        let invalid = ConversationError("Open a fresh pairing link from your Mac, or paste it here.")
        guard text.utf8.count <= 4096, text.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else { throw invalid }
        let serverText: String
        let fingerprint: String
        let code: String
        if text.utf8.count == 8, text.utf8.allSatisfy({ $0 < 128 }), Self.validCode(text.uppercased()) {
            guard let remembered = UserDefaults.standard.dictionary(forKey: "pairingServer") as? [String: String],
                  let origin = remembered["server"], let pin = remembered["fingerprint"] else {
                throw ConversationError("Open your Mac’s pairing link first. After pairing, you can enter just the code.")
            }
            serverText = origin; fingerprint = pin; code = text.uppercased()
        } else {
            guard var url = URLComponents(string: text), url.user == nil, url.password == nil else { throw invalid }
            let items: [URLQueryItem]
            if url.scheme == "heyconversation" {
                guard url.host == "pair", url.port == nil, url.path.isEmpty, url.fragment == nil,
                      let query = url.queryItems, query.count == 3,
                      Set(query.map(\.name)) == Set(["server", "code", "fingerprint"]) else { throw invalid }
                items = query
                serverText = query.first(where: { $0.name == "server" })?.value ?? ""
            } else {
                guard url.scheme == "https", url.path == "/pair-app", url.query == nil,
                      let fragment = url.percentEncodedFragment else { throw invalid }
                var fields = URLComponents(); fields.percentEncodedQuery = fragment
                guard let query = fields.queryItems, query.count == 2,
                      Set(query.map(\.name)) == Set(["code", "fingerprint"]) else { throw invalid }
                items = query
                url.path = ""; url.fragment = nil
                serverText = url.string ?? ""
            }
            code = items.first(where: { $0.name == "code" })?.value ?? ""
            fingerprint = items.first(where: { $0.name == "fingerprint" })?.value ?? ""
        }
        guard Self.validCode(code), fingerprint.utf8.count == 64,
              fingerprint.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              let origin = URLComponents(string: serverText), origin.scheme == "https",
              origin.user == nil, origin.password == nil, origin.query == nil, origin.fragment == nil,
              origin.path.isEmpty || origin.path == "/", (1...65535).contains(origin.port ?? 443),
              serverText.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              let host = origin.host, ConnectionDiagnostics.isLANHost(host.lowercased()),
              let server = origin.url else { throw invalid }
        self.server = server; self.fingerprint = fingerprint; self.code = code
    }

    private static func validCode(_ value: String) -> Bool {
        value.utf8.count == 8 && value.utf8.allSatisfy { "0123456789ABCDEFGHJKMNPQRSTVWXYZ".utf8.contains($0) }
    }

    func rememberServer() {
        UserDefaults.standard.set(["server": server.absoluteString, "fingerprint": fingerprint], forKey: "pairingServer")
    }

    func request() throws -> URLRequest {
        var origin = URLComponents(url: server, resolvingAgainstBaseURL: false)!
        origin.path = ""
        var request = URLRequest(url: server.appendingPathComponent("exchange"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(origin.string!, forHTTPHeaderField: "Origin")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["code": code,
            "public_key": Connection.identity().publicKey.rawRepresentation.base64EncodedString()])
        return request
    }

    func exchange() async throws -> Connection {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil; config.urlCache = nil; config.urlCredentialStorage = nil
        config.connectionProxyDictionary = [:]
        config.allowsCellularAccess = false; config.allowsExpensiveNetworkAccess = false
        config.allowsConstrainedNetworkAccess = false; config.waitsForConnectivity = false
        config.timeoutIntervalForRequest = 10; config.timeoutIntervalForResource = 20
        let session = URLSession(configuration: config, delegate: PairingTrust(host: server.host!, fingerprint: fingerprint), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        do {
            let (bytes, response) = try await session.bytes(for: request())
            guard let response = response as? HTTPURLResponse else { throw ConversationError("Your Mac returned an invalid pairing response. Create a fresh code.") }
            switch response.statusCode {
            case 200: break
            case 403: throw ConversationError("This code expired or was already used. Create a fresh code on your Mac.")
            case 429: throw ConversationError("Too many pairing attempts. Wait a moment, then create a fresh code on your Mac.")
            case 503: throw ConversationError("Your Mac could not finish pairing. Create a fresh code and try again.")
            default: throw ConversationError("Your Mac could not exchange this code. Create a fresh pairing link.")
            }
            guard response.expectedContentLength <= 65536 else { throw ConversationError("The pairing response is too large. Create a fresh code.") }
            var data = Data()
            for try await byte in bytes {
                guard data.count < 65536 else { throw ConversationError("The pairing response is too large. Create a fresh code.") }
                data.append(byte)
            }
            guard let text = String(data: data, encoding: .utf8) else { throw ConversationError("Your Mac returned an invalid pairing response. Create a fresh code.") }
            return try Connection.profile(text)
        } catch is CancellationError { throw CancellationError() }
        catch let error as ConversationError { throw error }
        catch {
            if Task.isCancelled { throw CancellationError() }
            throw ConversationError("Could not securely pair with your Mac. Join its Wi-Fi, keep it awake, and open a fresh pairing link.")
        }
    }
}

final class PairingTrust: NSObject, URLSessionTaskDelegate {
    let host: String
    let fingerprint: String
    init(host: String, fingerprint: String) {
        self.host = host.hasPrefix("[") && host.hasSuffix("]") ? String(host.dropFirst().dropLast()) : host
        self.fingerprint = fingerprint
    }

    func accepts(_ trust: SecTrust) -> Bool {
        guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], let leaf = chain.first,
              SHA256.hash(data: SecCertificateCopyData(leaf) as Data).map({ String(format: "%02x", $0) }).joined() == fingerprint,
              SecTrustSetPolicies(trust, SecPolicyCreateSSL(true, host as CFString)) == errSecSuccess,
              SecTrustSetNetworkFetchAllowed(trust, false) == errSecSuccess,
              SecTrustSetAnchorCertificates(trust, [leaf] as CFArray) == errSecSuccess,
              SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess else { return false }
        return SecTrustEvaluateWithError(trust, nil)
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              challenge.protectionSpace.host.lowercased() == host.lowercased(),
              let trust = challenge.protectionSpace.serverTrust, accepts(trust) else {
            completionHandler(.cancelAuthenticationChallenge, nil); return
        }
        completionHandler(.useCredential, URLCredential(trust: trust))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
}
