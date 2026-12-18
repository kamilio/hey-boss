import AVFoundation
import CameraCore
import Combine
import Security

struct LoopifyCredentials {
    let endpoint: URL
    let token: String
    private static let service = "local.hey-camera.loopify"
    static func configure(endpoint: String, token: String) throws {
        guard let url = URL(string: endpoint), url.scheme == "https",
              let host = url.host, [".modal.run", ".modal.host", ".modal.direct"].contains(where: host.hasSuffix),
              token.count >= 32 else { throw CameraError("Expected a Modal HTTPS endpoint and a token with at least 32 characters.") }
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: "api"]
        let data = Data(token.utf8)
        let status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var item = query; item[kSecValueData as String] = data; item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else { throw CameraError("Could not save the Loopify key in Keychain.") }
        } else if status != errSecSuccess { throw CameraError("Could not update the Loopify key in Keychain.") }
        UserDefaults.standard.set(url.absoluteString, forKey: "loopifyEndpoint")
    }
    static func load() throws -> Self {
        guard let endpoint = UserDefaults.standard.string(forKey: "loopifyEndpoint").flatMap(URL.init(string:)) else { throw CameraError("Loopify has not been configured on this Mac.") }
        var value: CFTypeRef?
        let status = SecItemCopyMatching([kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
            kSecAttrAccount as String: "api", kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne] as CFDictionary, &value)
        guard status == errSecSuccess, let data = value as? Data, let token = String(data: data, encoding: .utf8) else { throw CameraError("Could not read the Loopify key from Keychain.") }
        return Self(endpoint: endpoint, token: token)
    }
}

@MainActor final class LoopifyStore: ObservableObject {
    nonisolated init() {}
    @Published private(set) var source: URL?
    @Published private(set) var phase = ""
    @Published private(set) var completed: URL?
    @Published var error: String?
    private var task: Task<Void, Never>?
    func start(_ url: URL) {
        guard task == nil else { return }
        source = url; error = nil; completed = nil; phase = "Preparing…"
        task = Task {
            do {
                let output = try await Self.process(url) { [weak self] status in await self?.setPhase(status) }
                try Task.checkCancellation()
                completed = output
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
            source = nil; phase = ""; task = nil
        }
    }
    func cancel() { task?.cancel() }
    private func setPhase(_ status: String) { phase = status }
    nonisolated static func process(_ url: URL, progress: @escaping @Sendable (String) async -> Void) async throws -> URL {
        try Task.checkCancellation()
        let asset = AVURLAsset(url: url)
        if try await LoopifiedVideo.contains(asset) { return url }
        let output = LoopifiedVideo.outputURL(for: url)
        if FileManager.default.fileExists(atPath: output.path) {
            if try await LoopifiedVideo.contains(AVURLAsset(url: output)) { return output }
            throw CameraError("A file already exists at \(output.lastPathComponent). Rename it before trying again.")
        }
        let credentials = try LoopifyCredentials.load()
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw CameraError("No video in this take.") }
        let range = try await track.load(.timeRange)
        guard range.duration.seconds >= 2 else { throw CameraError("Record at least two seconds before using Loopify.") }
        let directory = RecordedLoops.directory.appendingPathComponent(".loopify-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let context = CMTime(value: 17, timescale: 30)
        let head = directory.appendingPathComponent("head.mov"), tail = directory.appendingPathComponent("tail.mov")
        try await LoopifiedVideo.export(asset, to: head, range: CMTimeRange(start: range.start, duration: context))
        try await LoopifiedVideo.export(asset, to: tail, range: CMTimeRange(start: range.end - context, duration: context))
        try Task.checkCancellation()
        var request = URLRequest(url: credentials.endpoint.appendingPathComponent("loopify"))
        request.httpMethod = "POST"; request.timeoutInterval = 900
        request.setValue("Bearer \(credentials.token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(["head": Data(contentsOf: head).base64EncodedString(), "tail": Data(contentsOf: tail).base64EncodedString()])
        let config = URLSessionConfiguration.ephemeral; config.timeoutIntervalForResource = 900
        let session = URLSession(configuration: config); defer { session.invalidateAndCancel() }
        // Modal Servers return 503 while scaling from zero; those requests never reach inference.
        await progress("Waking GPU…")
        var health = URLRequest(url: credentials.endpoint.appendingPathComponent("health"))
        health.setValue("Bearer \(credentials.token)", forHTTPHeaderField: "Authorization")
        health.timeoutInterval = 20
        for attempt in 0..<60 {
            let (_, response) = try await session.data(for: health)
            let status = (response as? HTTPURLResponse)?.statusCode
            if status == 200 { break }
            guard status == 503, attempt < 59 else { throw CameraError("Loopify could not start its GPU. Try again shortly.") }
            try await Task.sleep(for: .seconds(3))
        }
        await progress("Generating bridge…")
        let (data, response) = try await session.data(for: request)
        guard let response = response as? HTTPURLResponse else { throw CameraError("No response from Loopify.") }
        guard response.statusCode == 200 else {
            let message = String(data: data.prefix(300), encoding: .utf8) ?? "HTTP \(response.statusCode)"
            throw CameraError("Loopify: \(message)")
        }
        guard data.count < 20 * 1024 * 1024, response.mimeType?.hasPrefix("video/") == true else { throw CameraError("Loopify returned an invalid bridge.") }
        try Task.checkCancellation()
        let bridge = directory.appendingPathComponent("bridge.mov"); try data.write(to: bridge)
        await progress("Saving loop…")
        let staging = directory.appendingPathComponent("result.mov")
        try await LoopifiedVideo.join(source: url, bridge: bridge, output: staging)
        try Task.checkCancellation()
        try FileManager.default.moveItem(at: staging, to: output)
        return output
    }
}
