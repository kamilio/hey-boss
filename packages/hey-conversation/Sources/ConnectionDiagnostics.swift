import Foundation
import Network
import OSLog

@MainActor
final class ConnectionDiagnostics {
    enum Stage: String, Encodable {
        case connect, websocket_open, websocket_receive, websocket_send, websocket_complete
        case wireguard_ready, request_start, request_complete, request_failed, udp_viability_lost, network_changed, close
    }
    enum Route: String, Encodable { case wifi, cellular, wired, other, unavailable }

    struct Event: Encodable {
        let session: UUID
        let build: String
        let stage: Stage
        let time_ms: UInt64
        let elapsed_ms: UInt64
        var error_domain: String?
        var error_code: Int64?
        var underlying_domain: String?
        var underlying_code: Int64?
        var status: UInt16?
        var route: Route?

        init(session: UUID, build: String, stage: Stage, time_ms: UInt64, elapsed_ms: UInt64,
             error: Error? = nil, status: Int? = nil, route: Route? = nil) {
            self.session = session
            self.build = !build.isEmpty && build.utf8.count <= 32 && build.utf8.allSatisfy({ (48...57).contains($0) || $0 == 46 }) ? build : "0"
            self.stage = stage; self.time_ms = time_ms; self.elapsed_ms = elapsed_ms
            self.status = status.flatMap(UInt16.init(exactly:)); self.route = route
            if let error, !ConnectionDiagnostics.isCancellation(error) {
                if let network = error as? NWError, case .posix(let code) = network {
                    error_domain = NSPOSIXErrorDomain; error_code = Int64(code.rawValue)
                    return
                }
                let error = error as NSError
                error_domain = Self.domain(error.domain); error_code = Int64(error.code)
                if let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError {
                    underlying_domain = Self.domain(underlying.domain); underlying_code = Int64(underlying.code)
                }
            }
        }

        private static func domain(_ value: String) -> String? {
            // Domains are identifiers, but arbitrary custom domains can still contain secrets.
            switch value {
            case NSURLErrorDomain, NSPOSIXErrorDomain, NSOSStatusErrorDomain, NSCocoaErrorDomain,
                 "kCFErrorDomainCFNetwork", "kCFErrorDomainSystemConfiguration", "kCFErrorDomainNetDB",
                 "kCFErrorDomainMach", "HeyConversation.ConversationError": return value
            default: return nil
            }
        }
    }

    let id = UUID()
    private let started = ProcessInfo.processInfo.systemUptime
    private let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0"
    private let session: URLSession
    private let request: URLRequest?
    private var pending = [Data]()
    private var sending: Task<Void, Never>?
    private var last = [Stage: TimeInterval]()
    private let logger = Logger(subsystem: "local.hey-boss.conversation", category: "connection")
    var route: Route?

    init(_ connection: Connection) {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil; config.urlCache = nil; config.connectionProxyDictionary = [:]
        config.allowsCellularAccess = false; config.allowsExpensiveNetworkAccess = false
        config.allowsConstrainedNetworkAccess = false; config.waitsForConnectivity = false
        config.timeoutIntervalForRequest = 2; config.timeoutIntervalForResource = 3
        session = URLSession(configuration: config, delegate: NoRedirects(caCertificate: connection.remote?.ca_certificate), delegateQueue: nil)
        if let url = Self.endpoint(connection), let remote = connection.remote {
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue(connection.origin.absoluteString, forHTTPHeaderField: "Origin")
            request.setValue("Bearer \(remote.token)", forHTTPHeaderField: "Authorization")
            self.request = request
        } else { request = nil }
    }

    deinit { session.invalidateAndCancel() }

    static func endpoint(_ connection: Connection) -> URL? {
        connection.pinnedLANBackend?.appendingPathComponent("diagnostics")
    }

    nonisolated static func isLANHost(_ value: String) -> Bool {
        var host = value
        if host.hasPrefix("["), host.hasSuffix("]") { host.removeFirst(); host.removeLast() }
        if host.hasSuffix(".") { host.removeLast() }
        if host.hasSuffix(".local") {
            return host.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { label in
                !label.isEmpty && label.utf8.count <= 63 && label.utf8.allSatisfy {
                    (97...122).contains($0) || (48...57).contains($0) || $0 == 45
                }
            }
        }
        if let address = IPv4Address(host) {
            let bytes = Array(address.rawValue)
            guard bytes.map(String.init).joined(separator: ".") == host else { return false }
            return bytes[0] == 10 || (bytes[0] == 172 && (16...31).contains(bytes[1])) ||
                (bytes[0] == 192 && bytes[1] == 168) || (bytes[0] == 169 && bytes[1] == 254)
        }
        if let address = IPv6Address(host), !host.contains("%") {
            let bytes = Array(address.rawValue)
            return bytes[0] & 0xfe == 0xfc || (bytes[0] == 0xfe && bytes[1] & 0xc0 == 0x80)
        }
        return false
    }

    nonisolated static func isCancellation(_ error: Error) -> Bool {
        error is CancellationError || ((error as NSError).domain == NSURLErrorDomain && (error as NSError).code == NSURLErrorCancelled)
    }

    func record(_ stage: Stage, error: Error? = nil, status: Int? = nil) {
        if let error, Self.isCancellation(error) { return }
        // A return to LAN must flush cellular failures even if this path event
        // is throttled. Never depend on the failing tunnel to report its failure.
        if stage == .network_changed { sendPending() }
        let now = ProcessInfo.processInfo.systemUptime
        // State polling and audio exchange must not turn into request/packet logging.
        if let previous = last[stage], now - previous < 30 { return }
        last[stage] = now
        let event = Event(session: id, build: build, stage: stage,
                          time_ms: UInt64(max(0, Date().timeIntervalSince1970 * 1000)),
                          elapsed_ms: UInt64(max(0, (now - started) * 1000)), error: error, status: status, route: route)
        guard let data = try? JSONEncoder().encode(event), data.count <= 4096 else { return }
        logger.info("\(String(decoding: data, as: UTF8.self), privacy: .public)")
        guard request != nil else { return }
        if pending.count < 16 { pending.append(data) }
        sendPending()
    }

    private func sendPending() {
        guard request != nil, !pending.isEmpty else { return }
        guard sending == nil else { return }
        sending = Task {
            while !pending.isEmpty {
                var request = self.request!
                request.httpBody = pending.first
                var delivered = false
                for attempt in 0..<2 {
                    if let (_, response) = try? await session.data(for: request),
                       let response = response as? HTTPURLResponse, (200...299).contains(response.statusCode) { delivered = true; break }
                    if attempt == 0 { try? await Task.sleep(for: .seconds(1)) }
                }
                guard delivered else { break }
                pending.removeFirst()
            }
            sending = nil
        }
    }
}
