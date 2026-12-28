import Foundation
import CryptoKit
import Security
import Network

struct Connection: Codable {
    var origin: URL
    var privateKey: String
    var remote: Remote?

    struct Remote: Codable {
        var public_key: String?
        var bridge_url: String
        var router_public_key: String
        var tunnel_address: String
        var backend_url: String
        var backend_address: String?
        var dns_server: String?
        var ca_certificate: String?
        var token: String
        var local_url: String?
    }

    var localOrigin: URL? {
        remote?.local_url.flatMap(URL.init(string:))
    }
    var storageID: String {
        remote.map { $0.router_public_key + "|" + $0.backend_url } ?? origin.absoluteString
    }

    static func identity() throws -> Curve25519.KeyAgreement.PrivateKey {
        var query = keychain
        query[kSecAttrAccount as String] = "identity"
        query[kSecReturnData as String] = true
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecSuccess, let data = item as? Data {
            return try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: data)
        }
        guard status == errSecItemNotFound else { throw ConversationError("Could not open this iPhone’s pairing identity.") }
        let key = Curve25519.KeyAgreement.PrivateKey()
        query[kSecReturnData as String] = nil
        query[kSecValueData as String] = key.rawRepresentation
        query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        guard SecItemAdd(query as CFDictionary, nil) == errSecSuccess else { throw ConversationError("Could not save this iPhone’s pairing identity.") }
        return key
    }

    static func pairingCommand() throws -> String {
        "hey-boss chat web --pair-browser " + (try identity()).publicKey.rawRepresentation.base64EncodedString()
    }

    static func replaceIdentity() throws {
        let key = Curve25519.KeyAgreement.PrivateKey()
        var query = keychain
        query[kSecAttrAccount as String] = "identity"
        let status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: key.rawRepresentation] as CFDictionary)
        if status == errSecItemNotFound {
            query[kSecValueData as String] = key.rawRepresentation
            query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            guard SecItemAdd(query as CFDictionary, nil) == errSecSuccess else { throw ConversationError("Could not replace this iPhone’s pairing identity.") }
        } else if status != errSecSuccess { throw ConversationError("Could not replace this iPhone’s pairing identity.") }
    }

    static func profile(_ text: String) throws -> Connection {
        guard text.utf8.count <= 65536, let data = text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["private_key"] == nil, object["privateKey"] == nil,
              let remote = try? JSONDecoder().decode(Remote.self, from: data) else {
            throw ConversationError("Paste the complete connection profile copied by your Mac.")
        }
        let key = try identity()
        guard remote.public_key == key.publicKey.rawRepresentation.base64EncodedString() else {
            throw ConversationError("This profile belongs to another device. Copy this iPhone’s pairing command and run it on your Mac.")
        }
        guard let routerKey = Data(base64Encoded: remote.router_public_key), routerKey.count == 32,
              routerKey.contains(where: { $0 != 0 }), routerKey.base64EncodedString() == remote.router_public_key,
              !remote.token.isEmpty, remote.token.utf8.count <= 8192,
              remote.token.utf8.allSatisfy({ $0 > 32 && $0 < 127 }),
              ipv4(remote.tunnel_address), remote.backend_address.map(ipv4) ?? true,
              remote.dns_server.map(ipv4) ?? true,
              remote.ca_certificate.map({ !$0.isEmpty }) ?? true else {
            throw ConversationError("The connection profile has invalid tunnel settings.")
        }
        guard var bridge = URLComponents(string: remote.bridge_url), bridge.scheme == "wss",
              let host = bridge.host, !host.isEmpty, bridge.user == nil, bridge.password == nil,
              bridge.query == nil, bridge.fragment == nil, (1...65535).contains(bridge.port ?? 443),
              remote.bridge_url.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              httpsOrigin(remote.backend_url) != nil else {
            throw ConversationError("The connection profile has an invalid secure address.")
        }
        if let local = remote.local_url {
            guard let address = httpsOrigin(local), address.host?.lowercased() == host.lowercased(), address.port == 8443 else {
                throw ConversationError("The local connection must use the bridge hostname on HTTPS port 8443.")
            }
        }
        bridge.scheme = "https"; bridge.host = host.lowercased(); bridge.path = ""
        if bridge.port == 443 { bridge.port = nil }
        guard let origin = bridge.url else { throw ConversationError("The connection profile has an invalid website address.") }
        return Connection(origin: origin, privateKey: key.rawRepresentation.base64EncodedString(), remote: remote)
    }

    private static func ipv4(_ value: String) -> Bool {
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 4 && parts.allSatisfy { part in
            guard let octet = UInt8(part) else { return false }
            return String(octet) == part
        }
    }
    private static func httpsOrigin(_ value: String) -> URLComponents? {
        guard let url = URLComponents(string: value), url.scheme == "https", let host = url.host, !host.isEmpty,
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              url.path.isEmpty || url.path == "/", (1...65535).contains(url.port ?? 443),
              value.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else { return nil }
        return url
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
    private var closed = false
    private let pathMonitor = NWPathMonitor()
    private var networkRevision = 0
    private(set) var route = "Wi-Fi"
    init(_ connection: Connection) {
        self.connection = connection
        local = connection.localOrigin != nil
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil; config.timeoutIntervalForRequest = 6
        config.timeoutIntervalForResource = 20
        session = URLSession(configuration: config, delegate: NoRedirects(), delegateQueue: nil)
        pathMonitor.pathUpdateHandler = { [weak self] path in
            Task { @MainActor in self?.networkChanged(path) }
        }
        pathMonitor.start(queue: .global(qos: .utility))
    }
    func close() { closed = true; pathMonitor.cancel(); probing?.cancel(); tunnel?.close(); tunnel = nil; session.invalidateAndCancel() }

    private func networkChanged(_ path: NWPath) {
        guard !closed, connection.remote != nil else { return }
        networkRevision += 1
        let revision = networkRevision
        probing?.cancel(); probing = nil; checked = .distantPast
        guard path.status != .satisfied || path.usesInterfaceType(.cellular) else { return }
        local = false; checked = Date()
        // An interface change is not permission to replay an in-flight POST.
        // Cancel it promptly; the voice layer owns acknowledged input retries.
        session.getAllTasks { [weak self] tasks in
            Task { @MainActor in
                guard self?.networkRevision == revision else { return }
                for task in tasks where task.originalRequest?.url?.path == "/api" { task.cancel() }
            }
        }
    }

    func verify() async throws -> [String: Any] {
        guard !closed else { throw CancellationError() }
        let existing = tunnel
        let active = try existing ?? NativeTunnel(connection: connection)
        do {
            let response = try await active.request(body: JSONSerialization.data(withJSONObject: ["action": "state"]))
            guard !closed else { throw CancellationError() }
            let value = try decoded(response)
            if existing == nil {
                if connection.localOrigin == nil { tunnel = active; route = "Private tunnel" }
                else { active.close() }
            }
            return value
        } catch {
            if tunnel === active { tunnel = nil }
            active.close(); throw error
        }
    }
    func api(_ fields: [String: Any]) async throws -> [String: Any] {
        guard !closed else { throw CancellationError() }
        let body = try JSONSerialization.data(withJSONObject: fields)
        let response: (Int, Data)
        if connection.remote != nil, let localOrigin = connection.localOrigin, Date().timeIntervalSince(checked) > 5 {
            if probing == nil {
                let revision = networkRevision
                probing = Task {
                    var request = URLRequest(url: localOrigin.appendingPathComponent("health")); request.timeoutInterval = 1.2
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
        guard !closed else { throw CancellationError() }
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
        return try decoded(response)
    }
    private func decoded(_ response: (Int, Data)) throws -> [String: Any] {
        guard response.0 != 403 else { throw ConversationError("Your Mac needs a fresh connection profile.") }
        guard response.0 == 200 else { throw ConversationError("Your Mac is unavailable. Trying again…", retryable: true) }
        guard let value = try JSONSerialization.jsonObject(with: response.1) as? [String: Any] else { throw ConversationError("The reply was interrupted.") }
        guard value["status"] as? String == "ok" else { throw ConversationError(value["error"] as? String ?? "Your Mac could not complete this action.") }
        return value
    }
    private func direct(_ path: String, body: Data, timeout: TimeInterval = 6) async throws -> (Int, Data) {
        guard let origin = connection.localOrigin else { throw ConversationError("No local connection is configured.") }
        var request = URLRequest(url: origin.appendingPathComponent(String(path.dropFirst())))
        request.timeoutInterval = timeout
        request.httpMethod = "POST"; request.httpBody = body
        request.setValue(connection.origin.absoluteString, forHTTPHeaderField: "Origin")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let token = connection.remote?.token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        let (data, result) = try await session.data(for: request)
        return ((result as? HTTPURLResponse)?.statusCode ?? 0, data)
    }
}
