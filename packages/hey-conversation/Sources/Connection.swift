import Foundation
import CryptoKit
import Security
import Network

struct Connection: Codable {
    var origin: URL
    var pairingCode: String
    var privateKey: String
    var remote: Remote?

    struct Remote: Codable {
        var bridge_url: String
        var router_public_key: String
        var tunnel_address: String
        var backend_url: String
        var backend_address: String?
        var dns_server: String?
        var ca_certificate: String?
        var token: String
    }

    static func parse(_ link: String) throws -> Connection {
        guard var url = URLComponents(string: link.trimmingCharacters(in: .whitespacesAndNewlines)),
              url.scheme == "https", url.host != nil, url.user == nil, url.password == nil,
              let fragment = url.fragment, fragment.hasPrefix("pair="),
              fragment.dropFirst(5).count == 32,
              fragment.dropFirst(5).allSatisfy({ $0.isHexDigit }) else {
            throw ConversationError("Paste the sign-in link copied from your Mac.")
        }
        let code = String(fragment.dropFirst(5))
        url.fragment = nil; url.query = nil; url.path = ""
        return Connection(origin: url.url!, pairingCode: code,
            privateKey: Curve25519.KeyAgreement.PrivateKey().rawRepresentation.base64EncodedString())
    }

    static let keychain: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "local.hey-conversation", kSecAttrAccount as String: "connection"]
    static func load() throws -> Connection? {
        var query = keychain; query[kSecReturnData as String] = true
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = item as? Data else { throw ConversationError("Could not open the saved connection.") }
        return try JSONDecoder().decode(Connection.self, from: data)
    }
    func save() throws {
        let data = try JSONEncoder().encode(self)
        let status = SecItemUpdate(Self.keychain as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var query = Self.keychain; query[kSecValueData as String] = data
            query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            guard SecItemAdd(query as CFDictionary, nil) == errSecSuccess else { throw ConversationError("Could not save the connection securely.") }
        } else if status != errSecSuccess { throw ConversationError("Could not update the saved connection.") }
    }
    static func forget() throws {
        let status = SecItemDelete(keychain as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw ConversationError("Could not remove the connection.") }
    }
}

struct ConversationError: LocalizedError {
    var message: String
    var retryable: Bool
    init(_ message: String, retryable: Bool = false) { self.message = message; self.retryable = retryable }
    var errorDescription: String? { message }
}

final class NoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
}

@MainActor
final class Transport {
    var connection: Connection
    private let session: URLSession
    private var tunnel: NativeTunnel?
    private var local = true
    private var checked = Date.distantPast
    private var probing: Task<Bool, Never>?
    private var remoteRequests = 0
    private let pathMonitor = NWPathMonitor()
    private var networkRevision = 0
    private(set) var route = "Wi-Fi"
    init(_ connection: Connection) {
        self.connection = connection
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil; config.timeoutIntervalForRequest = 6
        config.timeoutIntervalForResource = 20
        session = URLSession(configuration: config, delegate: NoRedirects(), delegateQueue: nil)
        pathMonitor.pathUpdateHandler = { [weak self] path in
            Task { @MainActor in self?.networkChanged(path) }
        }
        pathMonitor.start(queue: .global(qos: .utility))
    }
    func close() { pathMonitor.cancel(); probing?.cancel(); tunnel?.close(); tunnel = nil; session.invalidateAndCancel() }

    private func networkChanged(_ path: NWPath) {
        guard connection.remote != nil else { return }
        networkRevision += 1
        let revision = networkRevision
        probing?.cancel(); probing = nil; checked = .distantPast
        guard path.status != .satisfied || path.usesInterfaceType(.cellular) else { return }
        local = false; checked = Date()
        // An interface change is not permission to replay an in-flight POST.
        // Cancel it promptly; the next exchange carries only newly captured audio.
        session.getAllTasks { [weak self] tasks in
            Task { @MainActor in
                guard self?.networkRevision == revision else { return }
                for task in tasks where task.originalRequest?.url?.path == "/api" { task.cancel() }
            }
        }
    }

    func pair() async throws {
        let result = try await direct("/pair", body: Data(connection.pairingCode.utf8))
        guard result.0 == 200 else { throw ConversationError("That sign-in link didn’t match. Copy a fresh link from your Mac.") }
        try connection.save()
    }
    func enroll() async throws -> Bool {
        let key = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: Data(base64Encoded: connection.privateKey)!)
        let body = try JSONSerialization.data(withJSONObject: ["public_key": key.publicKey.rawRepresentation.base64EncodedString()])
        let (status, data) = try await direct("/enroll", body: body)
        guard status == 200 else { throw ConversationError("Remote access could not be set up. Check the WireGuard router on your Mac.") }
        if let object = try JSONSerialization.jsonObject(with: data) as? [String: Any], object["configured"] as? Bool == false { return false }
        connection.remote = try JSONDecoder().decode(Connection.Remote.self, from: data)
        try connection.save(); return true
    }
    func api(_ fields: [String: Any]) async throws -> [String: Any] {
        let body = try JSONSerialization.data(withJSONObject: fields)
        let response: (Int, Data)
        if connection.remote != nil, Date().timeIntervalSince(checked) > 5 {
            if probing == nil {
                let revision = networkRevision
                probing = Task {
                    var request = URLRequest(url: connection.origin.appendingPathComponent("health")); request.timeoutInterval = 1.2
                    let reachable: Bool
                    if let (data, result) = try? await session.data(for: request), (result as? HTTPURLResponse)?.statusCode == 200,
                       let health = try? JSONSerialization.jsonObject(with: data) as? [String: Any], health["local"] as? Bool == true { reachable = true }
                    else { reachable = false }
                    guard !Task.isCancelled, revision == networkRevision else { return false }
                    local = reachable; checked = Date(); probing = nil
                    if reachable, remoteRequests == 0 { tunnel?.close(); tunnel = nil }
                    return reachable
                }
            }
            // Once remote, a LAN probe must never stall the audio stream.
            if local { _ = await probing?.value }
        }
        if local || connection.remote == nil {
            do { response = try await direct("/api", body: body, timeout: fields["action"] as? String == "exchange" ? 1.5 : 6); route = "Wi-Fi" }
            catch { local = false; checked = .distantPast; throw error } // Never replay microphone data or a POST here.
        } else {
            if tunnel == nil { tunnel = try NativeTunnel(connection: connection) }
            let active = tunnel!
            remoteRequests += 1
            defer {
                remoteRequests -= 1
                // Finish in-flight requests before stopping the tunnel's 100 Hz timer.
                if local, remoteRequests == 0, tunnel === active { active.close(); tunnel = nil }
            }
            do { response = try await active.request(body: body); route = "Private tunnel" }
            catch {
                if tunnel === active { active.close(); tunnel = nil }
                throw error
            }
        }
        guard response.0 != 403 else { throw ConversationError("Your Mac needs a fresh sign-in link.") }
        guard response.0 == 200 else { throw ConversationError("Your Mac is unavailable. Trying again…", retryable: true) }
        guard let value = try JSONSerialization.jsonObject(with: response.1) as? [String: Any] else { throw ConversationError("The reply was interrupted.") }
        guard value["status"] as? String == "ok" else { throw ConversationError(value["error"] as? String ?? "Your Mac could not complete this action.") }
        return value
    }
    private func direct(_ path: String, body: Data, timeout: TimeInterval = 6) async throws -> (Int, Data) {
        var request = URLRequest(url: connection.origin.appendingPathComponent(String(path.dropFirst())))
        request.timeoutInterval = timeout
        request.httpMethod = "POST"; request.httpBody = body
        request.setValue(connection.origin.absoluteString, forHTTPHeaderField: "Origin")
        request.setValue("__Host-conversations=\(connection.pairingCode)", forHTTPHeaderField: "Cookie")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let token = connection.remote?.token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        let (data, result) = try await session.data(for: request)
        return ((result as? HTTPURLResponse)?.statusCode ?? 0, data)
    }
}
