import Foundation
import CryptoKit
import Security
import Network
import Darwin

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
        var vpn: VPN?

        struct VPN: Codable {
            var endpoint: String
            var router_public_key: String
            var tunnel_address: String
        }
    }

    var localOrigin: URL? {
        guard let remote else { return nil }
        if let local = remote.local_url { return URL(string: local) }
        // Older pairings can reach the pinned Mac even before VPN enrollment.
        guard remote.vpn != nil || pinnedLANBackend != nil else { return nil }
        return URL(string: remote.backend_url)
    }
    var pinnedLANBackend: URL? {
        guard let remote, let ca = remote.ca_certificate, !ca.isEmpty,
              let backend = Self.httpsOrigin(remote.backend_url),
              let host = backend.host?.lowercased(),
              let bridge = URLComponents(string: remote.bridge_url), bridge.scheme == "wss",
              host == bridge.host?.lowercased(), ConnectionDiagnostics.isLANHost(host) else { return nil }
        return backend.url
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
        return Connection(origin: try validatedOrigin(remote), privateKey: key.rawRepresentation.base64EncodedString(), remote: remote)
    }

    private static func validatedOrigin(_ remote: Remote) throws -> URL {
        if let vpn = remote.vpn {
            guard let endpoint = URLComponents(string: vpn.endpoint), endpoint.scheme == "udp",
                  let host = endpoint.host, !host.isEmpty, endpoint.user == nil, endpoint.password == nil,
                  endpoint.path.isEmpty, endpoint.query == nil, endpoint.fragment == nil,
                  let port = endpoint.port, (1...65535).contains(port),
                  vpn.endpoint.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
                  let key = Data(base64Encoded: vpn.router_public_key), key.count == 32,
                  key.contains(where: { $0 != 0 }), key.base64EncodedString() == vpn.router_public_key,
                  ipv4(vpn.tunnel_address) else {
                throw ConversationError("The connection profile has invalid VPN settings.")
            }
        }
        try checkEndpointHost(remote.bridge_url)
        if let local = remote.local_url { try checkEndpointHost(local) }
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
        return origin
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

    private static func checkEndpointHost(_ value: String) throws {
        guard let components = URLComponents(string: value), let rawHost = components.host,
              rawHost.unicodeScalars.allSatisfy({ $0.value > 32 && $0.value < 127 }),
              let host = components.url?.host, permittedEndpointHost(host) else {
            throw ConversationError("Paste a new connection profile using your relay’s DNS name. Public IP endpoints are no longer supported; your saved messages are kept.")
        }
    }
    private static func permittedEndpointHost(_ value: String) -> Bool {
        var host = value.lowercased()
        if host.hasPrefix("["), host.hasSuffix("]") { host.removeFirst(); host.removeLast() }
        while host.hasSuffix(".") { host.removeLast() }
        guard !host.isEmpty, !host.contains("%") else { return false }
        var address = in_addr()
        let octets: [UInt8]
        // Network treats four-part addresses as decimal, including leading zeroes.
        if let address = IPv4Address(host) {
            octets = Array(address.rawValue)
        } else if inet_aton(host, &address) == 1 {
            octets = withUnsafeBytes(of: address.s_addr) { Array($0) }
        } else if let address = IPv6Address(host) {
            let bytes = Array(address.rawValue)
            if bytes.prefix(10).allSatisfy({ $0 == 0 }), bytes[10] == 255, bytes[11] == 255 {
                octets = Array(bytes.suffix(4))
            } else {
                return bytes[0] & 0xfe == 0xfc || (bytes.prefix(15).allSatisfy({ $0 == 0 }) && bytes[15] == 1)
            }
        } else {
            if host.contains(":") { return false }
            // Reject malformed or overflowing numeric literals instead of treating them as DNS.
            return !host.split(separator: ".").allSatisfy { part in
                part.allSatisfy(\.isNumber) || (part.hasPrefix("0x") && part.dropFirst(2).allSatisfy(\.isHexDigit))
            }
        }
        return octets[0] == 127 || octets[0] == 10 ||
            (octets[0] == 172 && (16...31).contains(octets[1])) || (octets[0] == 192 && octets[1] == 168)
    }

    static let keychain: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "local.hey-conversation", kSecAttrAccount as String: "connection"]
    static func load() throws -> Connection? {
        guard let connection = try storedConnection() else { return nil }
        if let remote = connection.remote { _ = try validatedOrigin(remote) }
        else { try checkEndpointHost(connection.origin.absoluteString) }
        return connection
    }
    static func storageID(forSavedOrigin origin: String) throws -> String? {
        guard let connection = try storedConnection(), connection.origin.absoluteString == origin else { return nil }
        return connection.storageID
    }
    private static func storedConnection() throws -> Connection? {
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

final class NoRedirects: NSObject, URLSessionWebSocketDelegate {
    private let caCertificate: String?
    var webSocketEvent: ((ConnectionDiagnostics.Stage, Error?, Int?) -> Void)?
    init(caCertificate: String? = nil) { self.caCertificate = caCertificate }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let caCertificate else { completionHandler(.performDefaultHandling, nil); return }
        let pem = caCertificate.replacingOccurrences(of: "-----BEGIN CERTIFICATE-----", with: "")
            .replacingOccurrences(of: "-----END CERTIFICATE-----", with: "")
        guard let data = Data(base64Encoded: pem, options: .ignoreUnknownCharacters),
              let certificate = SecCertificateCreateWithData(nil, data as CFData),
              let trust = challenge.protectionSpace.serverTrust,
              SecTrustSetAnchorCertificates(trust, [certificate] as CFArray) == errSecSuccess,
              SecTrustSetAnchorCertificatesOnly(trust, false) == errSecSuccess,
              SecTrustEvaluateWithError(trust, nil) else {
            completionHandler(.cancelAuthenticationChallenge, nil); return
        }
        completionHandler(.useCredential, URLCredential(trust: trust))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) {
        webSocketEvent?(.websocket_open, nil, nil)
    }
    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask,
                    didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        webSocketEvent?(.close, nil, closeCode.rawValue)
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard task is URLSessionWebSocketTask else { return }
        webSocketEvent?(.websocket_complete, error, (task.response as? HTTPURLResponse)?.statusCode)
    }
}

@MainActor
final class Transport {
    var connection: Connection
    private let session: URLSession
    private let diagnostics: ConnectionDiagnostics
    private var tunnel: NativeTunnel?
    private var local = true
    private var checked = Date.distantPast
    private var probing: Task<Bool, Never>?
    private var remoteRequests = 0
    private var requests = 0
    private var closed = false
    private var updating: Task<Void, Never>?
    private var updated = Date.distantPast
    private let pathMonitor = NWPathMonitor()
    private var networkRevision = 0
    private var networkInterfaces: [Int]?
    private(set) var route = "Wi-Fi"
    init(_ connection: Connection) {
        self.connection = connection
        diagnostics = ConnectionDiagnostics(connection)
        diagnostics.record(.connect)
        local = connection.localOrigin != nil
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil; config.timeoutIntervalForRequest = 6
        config.timeoutIntervalForResource = 30
        session = URLSession(configuration: config, delegate: NoRedirects(caCertificate: connection.remote?.ca_certificate), delegateQueue: nil)
        pathMonitor.pathUpdateHandler = { [weak self] path in
            Task { @MainActor in self?.networkChanged(path) }
        }
        pathMonitor.start(queue: .global(qos: .utility))
    }
    func close() {
        guard !closed else { return }
        diagnostics.record(.close)
        closed = true; pathMonitor.cancel(); probing?.cancel(); updating?.cancel(); tunnel?.close(); tunnel = nil; session.invalidateAndCancel()
    }

    func foreground() {
        guard !closed, connection.remote != nil, requests == 0 else { return }
        // Recheck LAN after suspension; an open WebSocket may also have gone stale.
        networkRevision += 1
        probing?.cancel(); probing = nil; checked = .distantPast
        local = connection.localOrigin != nil
        if connection.remote?.vpn == nil { tunnel?.close(); tunnel = nil }
    }

    func networkChanged(_ path: NWPath) {
        guard !closed else { return }
        diagnostics.route = path.status != .satisfied ? .unavailable : path.usesInterfaceType(.wifi) ? .wifi :
            path.usesInterfaceType(.cellular) ? .cellular : path.usesInterfaceType(.wiredEthernet) ? .wired : .other
        diagnostics.record(.network_changed)
        networkChanged(interfaces: path.status == .satisfied
            ? path.availableInterfaces.filter { path.usesInterfaceType($0.type) }.map(\.index).sorted() : [],
            cellular: path.usesInterfaceType(.cellular))
    }

    func networkChanged(interfaces: [Int], cellular: Bool) {
        guard !closed, connection.remote != nil else { return }
        if networkInterfaces == interfaces {
            if !interfaces.isEmpty, !cellular { startLocalProbe() }
            return
        }
        if networkInterfaces != nil, connection.remote?.vpn == nil || interfaces.isEmpty {
            // WSS can remain alive on a vanished interface. Healthy native UDP
            // follows NWConnection routing; retire it only when the path is lost.
            tunnel?.close(); tunnel = nil
        }
        networkInterfaces = interfaces
        networkRevision += 1
        let revision = networkRevision
        probing?.cancel(); probing = nil; checked = .distantPast
        if !interfaces.isEmpty, !cellular {
            startLocalProbe()
            return
        }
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

    private func startLocalProbe() {
        guard !closed, connection.remote != nil, let localOrigin = connection.localOrigin, probing == nil else { return }
        let revision = networkRevision
        probing = Task {
            guard !closed, !Task.isCancelled else { return false }
            var request = URLRequest(url: localOrigin.appendingPathComponent("health")); request.timeoutInterval = 1.2
            let reachable: Bool
            if let (data, result) = try? await data(for: request), (result as? HTTPURLResponse)?.statusCode == 200,
               let health = try? JSONSerialization.jsonObject(with: data) as? [String: Any], health["local"] as? Bool == true { reachable = true }
            else { reachable = false }
            guard !Task.isCancelled, revision == networkRevision else { return false }
            local = reachable; checked = Date(); probing = nil
            if reachable, remoteRequests == 0 { tunnel?.close(); tunnel = nil }
            return reachable
        }
    }

    func verify() async throws -> [String: Any] {
        guard !closed else { throw CancellationError() }
        let existing = tunnel
        let active = try existing ?? NativeTunnel(connection: connection, diagnostics: diagnostics)
        do {
            let response = try await active.request(body: JSONSerialization.data(withJSONObject: ["action": "state", "format": "markdown"]))
            let value = try await decoded(response)
            try Task.checkCancellation()
            guard !closed else { throw CancellationError() }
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
        requests += 1
        defer { requests -= 1 }
        var fields = fields
        if fields["action"] as? String == "state" { fields["format"] = "markdown" }
        let body = try JSONSerialization.data(withJSONObject: fields, options: .withoutEscapingSlashes)
        let response: (Int, Data)
        while connection.remote != nil, connection.localOrigin != nil,
              checked == .distantPast || (!local && Date().timeIntervalSince(checked) > 5) {
            guard !closed else { throw CancellationError() }
            startLocalProbe()
            // Once remote, a LAN probe must never stall the audio stream.
            if !local { break }
            if tunnel == nil {
                // Let fast LAN win without churning WireGuard handshakes, which
                // the router rate-limits to one initiation every 20 ms.
                try await Task.sleep(for: .milliseconds(20))
                guard !closed else { throw CancellationError() }
                if checked != .distantPast { continue }
            }
            // Establish both routes before sending this POST exactly once.
            do {
                if tunnel == nil { tunnel = try NativeTunnel(connection: connection, diagnostics: diagnostics) }
                if try tunnel!.ready() { local = false; break }
            } catch {
                tunnel?.close(); tunnel = nil
                _ = await probing?.value
                try Task.checkCancellation()
                continue
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        guard !closed else { throw CancellationError() }
        if local || connection.remote == nil {
            do {
                response = try await direct("/api", body: body, timeout: fields["action"] as? String == "exchange" ? 1.5 : fields["action"] as? String == "upload" ? 30 : 6)
                route = local ? "Wi-Fi" : "Private tunnel"
            }
            catch {
                if !Task.isCancelled { local = false; checked = .distantPast }
                throw error // Never replay microphone data or a POST here.
            }
        } else {
            if tunnel == nil { tunnel = try NativeTunnel(connection: connection, diagnostics: diagnostics) }
            let active = tunnel!
            remoteRequests += 1
            defer {
                remoteRequests -= 1
                // Finish in-flight requests before stopping the tunnel's 100 Hz timer.
                if local, remoteRequests == 0, tunnel === active { active.close(); tunnel = nil }
            }
            do {
                response = try await active.request(body: body, timeout: fields["action"] as? String == "upload" ? 30 : 15,
                    cancelled: { fields["action"] as? String == "exchange" && self.local })
                route = local ? "Wi-Fi" : "Private tunnel"
            }
            catch {
                if !(error is CancellationError), tunnel === active { active.close(); tunnel = nil }
                throw error
            }
        }
        let value = try await decoded(response)
        if fields["action"] as? String == "state" { updateVPN() }
        return value
    }
    private func updateVPN() {
        guard !closed, connection.remote?.vpn == nil, updating == nil, Date().timeIntervalSince(updated) > 60,
              let remote = connection.remote, let key = remote.public_key,
              let backend = URL(string: remote.backend_url) else { return }
        updated = Date()
        updating = Task {
            defer { updating = nil }
            do {
                var request = URLRequest(url: (connection.localOrigin ?? backend).appendingPathComponent("enroll"))
                request.httpMethod = "POST"
                request.setValue(connection.origin.absoluteString, forHTTPHeaderField: "Origin")
                request.setValue("Bearer \(remote.token)", forHTTPHeaderField: "Authorization")
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.httpBody = try JSONSerialization.data(withJSONObject: ["public_key": key, "transport": "udp"])
                let (bytes, response) = try await data(for: request)
                guard (response as? HTTPURLResponse)?.statusCode == 200 else { return }
                let next = try Connection.profile(String(decoding: bytes, as: UTF8.self))
                guard next.remote?.vpn != nil, next.storageID == connection.storageID else { return }
                let candidate = try NativeTunnel(connection: next)
                defer { candidate.close() }
                _ = try await decoded(candidate.request(body: JSONSerialization.data(withJSONObject: ["action": "state"])))
                try Task.checkCancellation()
                guard !closed, remoteRequests == 0 else { return }
                try next.save()
                tunnel?.close(); tunnel = nil; connection = next
                checked = .distantPast
                startLocalProbe()
            } catch { /* Keep the working saved connection; retry on a later state update. */ }
        }
    }
    private nonisolated func decoded(_ response: (Int, Data)) async throws -> [String: Any] {
        guard response.0 != 403 else { throw ConversationError("Your Mac needs a fresh connection profile.") }
        guard response.0 == 200 else { throw ConversationError("Your Mac is unavailable. Trying again…", retryable: true) }
        guard let value = (try? JSONSerialization.jsonObject(with: response.1)) as? [String: Any] else { throw ConversationError("The reply was interrupted.", retryable: true) }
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
        diagnostics.record(.request_start)
        do {
            let (data, result) = try await data(for: request)
            let status = (result as? HTTPURLResponse)?.statusCode ?? 0
            diagnostics.record(.request_complete, status: status)
            return (status, data)
        } catch {
            diagnostics.record(.request_failed, error: error)
            throw error
        }
    }
    private func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        var task: URLSessionDataTask?
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                guard !closed else { continuation.resume(throwing: CancellationError()); return }
                // Create on the actor before suspension. URLSession.data(for:)
                // creates off-actor and can race close()/invalidateAndCancel().
                task = session.dataTask(with: request) { data, response, error in
                    if let error { continuation.resume(throwing: error) }
                    else if let data, let response { continuation.resume(returning: (data, response)) }
                    else { continuation.resume(throwing: URLError(.badServerResponse)) }
                }
                task?.resume()
            }
        } onCancel: {
            Task { @MainActor in task?.cancel() }
        }
    }
}
