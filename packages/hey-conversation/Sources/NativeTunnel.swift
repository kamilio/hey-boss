import Foundation
import Network

@MainActor
final class NativeTunnel {
    private var core: UnsafeMutableRawPointer?
    private let socket: URLSessionWebSocketTask?
    private let session: URLSession?
    private let udp: NWConnection?
    private let connection: Connection
    private let diagnostics: ConnectionDiagnostics
    private var ticking: Task<Void, Never>?
    private var sleeping: Task<Void, Never>?
    private var needsPoll = false
    private var receiving: Task<Void, Never>?
    private(set) var failure: Error?
    private var buffer = [UInt8](repeating: 0, count: 65536)
    private var idleStreams = [UInt32]()
    private var readers = [UInt32: Task<Void, Never>]()

    init(connection: Connection, diagnostics: ConnectionDiagnostics? = nil) throws {
        self.connection = connection
        self.diagnostics = diagnostics ?? ConnectionDiagnostics(connection)
        self.diagnostics.record(.connect)
        guard let remote = connection.remote, let backend = URL(string: remote.backend_url), let host = backend.host,
              let bridge = URL(string: remote.bridge_url), bridge.scheme == "wss" else { throw ConversationError("Remote connection settings are incomplete.") }
        var config: [String: Any] = ["private_key": connection.privateKey, "router_public_key": remote.vpn?.router_public_key ?? remote.router_public_key,
            "tunnel_address": remote.vpn?.tunnel_address ?? remote.tunnel_address, "backend_host": remote.backend_address ?? host,
            "tls": backend.scheme == "https", "server_name": host]
        if let dns = remote.dns_server { config["dns_server"] = dns }
        if let ca = remote.ca_certificate { config["ca_certificate"] = ca }
        let json = String(decoding: try JSONSerialization.data(withJSONObject: config), as: UTF8.self)
        guard let core = json.withCString({ hc_create($0) }) else { throw ConversationError("The private tunnel configuration is invalid.") }
        self.core = core
        if let vpn = remote.vpn {
            guard let endpoint = URLComponents(string: vpn.endpoint), let hostname = endpoint.host,
                  let number = endpoint.port, let port = NWEndpoint.Port(rawValue: UInt16(exactly: number) ?? 0), port.rawValue != 0 else {
                hc_destroy(core); self.core = nil
                throw ConversationError("The VPN address is invalid.")
            }
            session = nil; socket = nil
            udp = NWConnection(host: NWEndpoint.Host(hostname), port: port, using: .udp)
        } else {
            udp = nil
            let delegate = NoRedirects(caCertificate: remote.ca_certificate)
            let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
            self.session = session
            var request = URLRequest(url: bridge)
            request.setValue(connection.origin.absoluteString, forHTTPHeaderField: "Origin")
            request.setValue(self.diagnostics.id.uuidString, forHTTPHeaderField: "X-Hey-Connection")
            socket = session.webSocketTask(with: request); socket?.maximumMessageSize = 65536
            delegate.webSocketEvent = { [weak self, diagnostics = self.diagnostics] stage, error, status in
                Task { @MainActor in
                    if let self, self.core != nil, let error { self.recordFailure(error, stage: stage, status: status) }
                    else { diagnostics.record(stage, error: error, status: status) }
                }
            }
        }
        udp?.stateUpdateHandler = { [weak self] state in
            switch state {
            case .waiting(let error), .failed(let error):
                Task { @MainActor in self?.recordFailure(error, stage: .request_failed) }
            default: break
            }
        }
        udp?.viabilityUpdateHandler = { [weak self] viable in
            guard !viable else { return }
            // A ready UDP connection can lose its route without entering .failed.
            // Fail pending requests; their callers decide whether they may retry.
            Task { @MainActor in self?.recordFailure(URLError(.networkConnectionLost), stage: .udp_viability_lost) }
        }
        udp?.start(queue: .global(qos: .userInitiated))
        socket?.resume()
        receiving = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                do {
                    let data: Data
                    if let udp {
                        data = try await withCheckedThrowingContinuation { continuation in
                            udp.receiveMessage { bytes, _, _, error in
                                if let error { continuation.resume(throwing: error) }
                                else { continuation.resume(returning: bytes ?? Data()) }
                            }
                        }
                    } else {
                        guard let socket, case .data(let bytes) = try await socket.receive(), !bytes.isEmpty else {
                            throw ConversationError("Unexpected tunnel response.")
                        }
                        data = bytes
                    }
                    guard let core = self.core else { return }
                    if data.isEmpty { continue }
                    try data.withUnsafeBytes { raw in try self.check(hc_receive(core, raw.bindMemory(to: UInt8.self).baseAddress!, data.count)) }
                    try self.check(hc_poll(core))
                    for reader in self.readers.values { reader.cancel() }
                    self.wake()
                } catch { self.recordFailure(error, stage: udp == nil ? .websocket_receive : .request_failed); return }
            }
        }
        ticking = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, let core = self.core else { return }
                do {
                    self.needsPoll = false
                    try self.check(hc_poll(core))
                    while true {
                        let count = hc_packet(core, &self.buffer); try self.check(count)
                        if count == 0 { break }
                        let packet = Data(self.buffer.prefix(Int(count)))
                        if let udp {
                            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                                udp.send(content: packet, completion: .contentProcessed { error in
                                    if let error { continuation.resume(throwing: error) }
                                    else { continuation.resume() }
                                })
                            }
                        } else { try await socket?.send(.data(packet)) }
                        if self.core == nil { return }
                    }
                    if self.needsPoll { continue }
                    let delay = max(1, hc_next_delay(core))
                    let sleeper = Task<Void, Never> { try? await Task.sleep(for: .milliseconds(delay)) }
                    self.sleeping = sleeper
                    await sleeper.value
                    self.sleeping = nil
                } catch { self.recordFailure(error, stage: udp == nil ? .websocket_send : .request_failed); return }
            }
        }
    }
    private func wake() {
        needsPoll = true
        // Only interrupt the timer. The single sender must finish its current
        // WebSocket send before taking the next encrypted packet.
        sleeping?.cancel()
    }
    func close() {
        guard core != nil else { return }
        diagnostics.record(.close)
        ticking?.cancel(); sleeping?.cancel(); receiving?.cancel()
        ticking = nil; sleeping = nil; receiving = nil
        udp?.cancel(); socket?.cancel(with: .goingAway, reason: nil); session?.invalidateAndCancel()
        idleStreams.removeAll()
        for reader in readers.values { reader.cancel() }
        if let core { hc_destroy(core); self.core = nil }
    }
    func recordFailure(_ error: Error, stage: ConnectionDiagnostics.Stage, status: Int? = nil) {
        guard core != nil, !ConnectionDiagnostics.isCancellation(error) else { return }
        if failure == nil { failure = error }
        diagnostics.record(stage, error: error, status: status)
    }
    private func check(_ result: Int32) throws {
        if result < 0 {
            let message = core.map { String(cString: hc_error($0)) } ?? "Tunnel closed."
            if message.hasPrefix("TLS: invalid peer certificate:") {
                throw ConversationError("Could not verify your Mac’s certificate. Check Hey Boss on your Mac.")
            }
            throw ConversationError(message, retryable: true)
        }
    }
    private func active(until deadline: Date, cancelled: () -> Bool) throws -> UnsafeMutableRawPointer {
        try Task.checkCancellation()
        if cancelled() { throw CancellationError() }
        if let failure { throw failure }
        guard let core, Date() < deadline else { throw ConversationError("The private tunnel could not reach your Mac.", retryable: true) }
        return core
    }
    func ready() throws -> Bool {
        if let failure { throw failure }
        guard let core else { throw CancellationError() }
        return hc_ready(core)
    }
    func request(body: Data, timeout: TimeInterval = 15, cancelled: () -> Bool = { false }) async throws -> (Int, Data) {
        diagnostics.record(.request_start)
        do {
            let response = try await performRequest(body: body, timeout: timeout, cancelled: cancelled)
            diagnostics.record(.request_complete, status: response.0)
            return response
        } catch {
            // Stored tunnel failures were already recorded under their original stage.
            if failure == nil { diagnostics.record(.request_failed, error: error) }
            throw error
        }
    }
    private func performRequest(body: Data, timeout: TimeInterval, cancelled: () -> Bool) async throws -> (Int, Data) {
        let deadline = Date().addingTimeInterval(timeout)
        while !hc_ready(try active(until: deadline, cancelled: cancelled)) { try await Task.sleep(for: .milliseconds(10)) }
        diagnostics.record(.wireguard_ready)
        let core = try active(until: deadline, cancelled: cancelled)
        let remote = connection.remote!, backend = URL(string: remote.backend_url)!
        let port = backend.port ?? (backend.scheme == "https" ? 443 : 80)
        var available: UInt32?
        while let candidate = idleStreams.popLast() {
            // Discard closed or misaligned idle streams before writing any POST bytes.
            if hc_read(core, candidate, &buffer) == 0, hc_finished(core, candidate) == 0 {
                available = candidate; break
            }
            hc_close(core, candidate)
            wake()
        }
        let id: UInt32
        if let available { id = available }
        else {
            let opened = hc_open(core, UInt16(port)); try check(opened)
            id = UInt32(opened)
            wake()
        }
        var reusable = false
        defer {
            if self.core == core {
                if reusable, idleStreams.count < 2 { idleStreams.append(id) }
                else { hc_close(core, id); wake() }
            }
        }
        let host = backend.host! + (backend.port.map { ":\($0)" } ?? "")
        let header = "POST /api HTTP/1.1\r\nHost: \(host)\r\nOrigin: \(connection.origin.absoluteString)\r\nAuthorization: Bearer \(remote.token)\r\nContent-Type: application/json\r\nAccept-Encoding: identity\r\nContent-Length: \(body.count)\r\nConnection: keep-alive\r\n\r\n"
        let request = Data(header.utf8) + body
        var written = 0, response = Data()
        while true {
            let current = try active(until: deadline, cancelled: cancelled)
            guard current == core else { throw ConversationError("Tunnel reconnected.", retryable: true) }
            if written < request.count {
                let count = request.withUnsafeBytes { raw in hc_write(core, id, raw.bindMemory(to: UInt8.self).baseAddress!.advanced(by: written), request.count - written) }
                try check(count); written += Int(count)
                // Advance queued TLS bytes immediately; the timer still handles retransmissions.
                if count > 0 { try check(hc_poll(core)); wake() }
            }
            let count = hc_read(core, id, &buffer); try check(count)
            if count > 0 {
                wake()
                response.append(contentsOf: buffer.prefix(Int(count)))
                guard response.count <= 8 * 1024 * 1024 else { throw ConversationError("The reply is too large.") }
                if let result = try HTTPReply.parse(response) {
                    reusable = result.2 && result.0 < 500 && written == request.count && hc_finished(core, id) == 0
                    return (result.0, result.1)
                }
                continue
            }
            let finished = hc_finished(core, id); try check(finished)
            if finished == 1 { throw ConversationError("The tunnel reply was interrupted.", retryable: true) }
            let reader = Task<Void, Never> { try? await Task.sleep(for: .milliseconds(10)) }
            readers[id] = reader
            await reader.value
            readers[id] = nil
        }
    }
}

// The private API sends bounded HTTP responses. Parse framing before acknowledging
// a request so a truncated response cannot be mistaken for success.
enum HTTPReply {
    static func parse(_ data: Data) throws -> (Int, Data, Bool)? {
        guard let separator = data.range(of: Data("\r\n\r\n".utf8)) else {
            if data.count > 65536 { throw ConversationError("Invalid response headers.") }; return nil
        }
        guard separator.upperBound <= 65536,
              let header = String(data: data[..<separator.lowerBound], encoding: .utf8) else { throw ConversationError("Invalid response headers.") }
        let lines = header.components(separatedBy: "\r\n")
        let statusLine = lines[0].split(separator: " ")
        guard statusLine.count >= 2, statusLine[0] == "HTTP/1.0" || statusLine[0] == "HTTP/1.1",
              let status = Int(statusLine[1]), (200...599).contains(status) else { throw ConversationError("Invalid HTTP response.") }
        var headers = [String: String]()
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { throw ConversationError("Invalid response headers.") }
            let key = line[..<colon].lowercased()
            guard headers[key] == nil else { throw ConversationError("Duplicate response header.") }
            headers[key] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let connection = headers["connection"]?.lowercased().split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) } ?? []
        let reusable = !connection.contains("close") && (statusLine[0] == "HTTP/1.1" || connection.contains("keep-alive"))
        if let encoding = headers["transfer-encoding"] {
            guard encoding.lowercased() == "chunked", headers["content-length"] == nil else { throw ConversationError("Unsupported HTTP framing.") }
            var position = separator.upperBound
            var chunks = [Range<Int>]()
            while true {
                guard let end = data.range(of: Data("\r\n".utf8), in: position..<data.count),
                      let line = String(data: data[position..<end.lowerBound], encoding: .ascii),
                      let size = line.split(separator: ";").first.flatMap({ Int($0, radix: 16) }), size >= 0, size <= 8 * 1024 * 1024 else {
                    if data.count - position > 128 { throw ConversationError("Invalid HTTP chunk.") }; return nil
                }
                position = end.upperBound
                if size == 0 {
                    guard data.count >= position + 2 else { return nil }
                    guard data[position..<position+2] == Data("\r\n".utf8) else { throw ConversationError("Unsupported HTTP trailers.") }
                    guard data.count == position + 2 else { throw ConversationError("Unexpected bytes after HTTP response.") }
                    // Incomplete reads only inspect framing; copy payload bytes once.
                    var decoded = Data()
                    decoded.reserveCapacity(chunks.reduce(0) { $0 + $1.count })
                    for chunk in chunks { decoded.append(data[chunk]) }
                    return (status, decoded, reusable)
                }
                guard data.count >= position + size + 2 else { return nil }
                guard data[position+size..<position+size+2] == Data("\r\n".utf8) else { throw ConversationError("Invalid HTTP chunk.") }
                chunks.append(position..<position+size); position += size + 2
            }
        }
        guard let value = headers["content-length"], let length = Int(value), length >= 0, length <= 8 * 1024 * 1024 else { throw ConversationError("Missing response length.") }
        guard data.count - separator.upperBound >= length else { return nil }
        guard data.count - separator.upperBound == length else { throw ConversationError("Unexpected bytes after HTTP response.") }
        return (status, Data(data[separator.upperBound..<separator.upperBound + length]), reusable)
    }
}
