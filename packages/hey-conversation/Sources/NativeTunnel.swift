import Foundation

@MainActor
final class NativeTunnel {
    private var core: UnsafeMutableRawPointer?
    private let socket: URLSessionWebSocketTask
    private let session: URLSession
    private let connection: Connection
    private var ticking: Task<Void, Never>?
    private var receiving: Task<Void, Never>?
    private var failure: Error?
    private var buffer = [UInt8](repeating: 0, count: 65536)

    init(connection: Connection) throws {
        self.connection = connection
        guard let remote = connection.remote, let backend = URL(string: remote.backend_url), let host = backend.host,
              let bridge = URL(string: remote.bridge_url), bridge.scheme == "wss" else { throw ConversationError("Remote connection settings are incomplete.") }
        var config: [String: Any] = ["private_key": connection.privateKey, "router_public_key": remote.router_public_key,
            "tunnel_address": remote.tunnel_address, "backend_host": remote.backend_address ?? host,
            "tls": backend.scheme == "https", "server_name": host]
        if let dns = remote.dns_server { config["dns_server"] = dns }
        if let ca = remote.ca_certificate { config["ca_certificate"] = ca }
        let json = String(decoding: try JSONSerialization.data(withJSONObject: config), as: UTF8.self)
        guard let core = json.withCString({ hc_create($0) }) else { throw ConversationError("The private tunnel configuration is invalid.") }
        self.core = core
        session = URLSession(configuration: .ephemeral, delegate: NoRedirects(), delegateQueue: nil)
        var request = URLRequest(url: bridge)
        request.setValue(connection.origin.absoluteString, forHTTPHeaderField: "Origin")
        socket = session.webSocketTask(with: request); socket.maximumMessageSize = 65536; socket.resume()
        receiving = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                do {
                    let message = try await socket.receive()
                    guard let core = self.core else { return }
                    guard case .data(let data) = message, !data.isEmpty else { throw ConversationError("Unexpected tunnel response.") }
                    try data.withUnsafeBytes { raw in try self.check(hc_receive(core, raw.bindMemory(to: UInt8.self).baseAddress!, data.count)) }
                } catch { self.failure = error; return }
            }
        }
        ticking = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, let core = self.core else { return }
                do {
                    try self.check(hc_poll(core))
                    while true {
                        let count = hc_packet(core, &self.buffer); try self.check(count)
                        if count == 0 { break }
                        try await socket.send(.data(Data(self.buffer.prefix(Int(count)))))
                        if self.core == nil { return }
                    }
                    try await Task.sleep(for: .milliseconds(10))
                } catch { self.failure = error; return }
            }
        }
    }
    func close() {
        ticking?.cancel(); receiving?.cancel(); ticking = nil; receiving = nil
        socket.cancel(with: .goingAway, reason: nil); session.invalidateAndCancel()
        if let core { hc_destroy(core); self.core = nil }
    }
    private func check(_ result: Int32) throws {
        if result < 0 { throw ConversationError(core.map { String(cString: hc_error($0)) } ?? "Tunnel closed.", retryable: true) }
    }
    private func active(until deadline: Date) throws -> UnsafeMutableRawPointer {
        try Task.checkCancellation()
        if let failure { throw failure }
        guard let core, Date() < deadline else { throw ConversationError("The private tunnel could not reach your Mac.", retryable: true) }
        return core
    }
    func request(body: Data) async throws -> (Int, Data) {
        let deadline = Date().addingTimeInterval(15)
        while !hc_ready(try active(until: deadline)) { try await Task.sleep(for: .milliseconds(10)) }
        let core = try active(until: deadline)
        let remote = connection.remote!, backend = URL(string: remote.backend_url)!
        let port = backend.port ?? (backend.scheme == "https" ? 443 : 80)
        let opened = hc_open(core, UInt16(port)); try check(opened)
        let id = UInt32(opened)
        defer { if self.core == core { hc_close(core, id) } }
        let host = backend.host! + (backend.port.map { ":\($0)" } ?? "")
        let header = "POST /api HTTP/1.1\r\nHost: \(host)\r\nOrigin: \(connection.origin.absoluteString)\r\nAuthorization: Bearer \(remote.token)\r\nContent-Type: application/json\r\nAccept-Encoding: identity\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        let request = Data(header.utf8) + body
        var written = 0, response = Data()
        while true {
            let current = try active(until: deadline)
            guard current == core else { throw ConversationError("Tunnel reconnected.", retryable: true) }
            if written < request.count {
                let count = request.withUnsafeBytes { raw in hc_write(core, id, raw.bindMemory(to: UInt8.self).baseAddress!.advanced(by: written), request.count - written) }
                try check(count); written += Int(count)
            }
            let count = hc_read(core, id, &buffer); try check(count)
            if count > 0 {
                response.append(contentsOf: buffer.prefix(Int(count)))
                guard response.count <= 8 * 1024 * 1024 else { throw ConversationError("The reply is too large.") }
                if let result = try HTTPReply.parse(response) { return result }
            }
            let finished = hc_finished(core, id); try check(finished)
            if finished == 1 { throw ConversationError("The tunnel reply was interrupted.", retryable: true) }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}

// The private API sends bounded HTTP responses. Parse framing before acknowledging
// a request so a truncated response cannot be mistaken for success.
enum HTTPReply {
    static func parse(_ data: Data) throws -> (Int, Data)? {
        guard let separator = data.range(of: Data("\r\n\r\n".utf8)) else {
            if data.count > 65536 { throw ConversationError("Invalid response headers.") }; return nil
        }
        guard let header = String(data: data[..<separator.lowerBound], encoding: .utf8) else { throw ConversationError("Invalid response headers.") }
        let lines = header.components(separatedBy: "\r\n")
        guard let status = lines.first?.split(separator: " ").dropFirst().first.flatMap({ Int($0) }) else { throw ConversationError("Invalid HTTP response.") }
        var headers = [String: String]()
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { throw ConversationError("Invalid response headers.") }
            let key = line[..<colon].lowercased()
            guard headers[key] == nil else { throw ConversationError("Duplicate response header.") }
            headers[key] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        if let encoding = headers["transfer-encoding"] {
            guard encoding.lowercased() == "chunked", headers["content-length"] == nil else { throw ConversationError("Unsupported HTTP framing.") }
            let body = Data(data[separator.upperBound...])
            var position = 0, decoded = Data()
            while true {
                guard let end = body.range(of: Data("\r\n".utf8), in: position..<body.count),
                      let line = String(data: body[position..<end.lowerBound], encoding: .ascii),
                      let size = line.split(separator: ";").first.flatMap({ Int($0, radix: 16) }), size >= 0, size <= 8 * 1024 * 1024 else {
                    if body.count - position > 128 { throw ConversationError("Invalid HTTP chunk.") }; return nil
                }
                position = end.upperBound
                if size == 0 {
                    guard body.count >= position + 2 else { return nil }
                    guard body[position..<position+2] == Data("\r\n".utf8) else { throw ConversationError("Unsupported HTTP trailers.") }
                    return (status, decoded)
                }
                guard body.count >= position + size + 2 else { return nil }
                guard body[position+size..<position+size+2] == Data("\r\n".utf8) else { throw ConversationError("Invalid HTTP chunk.") }
                decoded.append(body[position..<position+size]); position += size + 2
            }
        }
        guard let value = headers["content-length"], let length = Int(value), length >= 0, length <= 8 * 1024 * 1024 else { throw ConversationError("Missing response length.") }
        guard data.count - separator.upperBound >= length else { return nil }
        return (status, Data(data[separator.upperBound..<separator.upperBound + length]))
    }
}
