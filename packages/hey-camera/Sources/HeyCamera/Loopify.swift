import AVFoundation
import CameraCore
import Combine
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
        let method = try await LoopifiedVideo.generator(AVURLAsset(url: url))
        if method == LoopifiedVideo.currentGenerator { return url }
        var original = url
        if method != nil {
            let suffix = " — Loopified.mov"
            guard url.lastPathComponent.hasSuffix(suffix) else { throw CameraError("Open the original recording to update this loop.") }
            original = url.deletingLastPathComponent().appendingPathComponent(String(url.lastPathComponent.dropLast(suffix.count)) + ".mov")
            guard FileManager.default.fileExists(atPath: original.path) else { throw CameraError("The original recording is needed to update this loop.") }
        }
        let output = LoopifiedVideo.outputURL(for: original)
        let replacing = FileManager.default.fileExists(atPath: output.path)
        if replacing {
            let savedMethod = try await LoopifiedVideo.generator(AVURLAsset(url: output))
            if savedMethod == LoopifiedVideo.currentGenerator { return output }
            guard savedMethod != nil else { throw CameraError("A file already exists at \(output.lastPathComponent). Rename it before trying again.") }
        }
        let asset = AVURLAsset(url: original)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw CameraError("No video in this take.") }
        let range = try await track.load(.timeRange)
        guard range.duration.seconds >= 2 else { throw CameraError("Record at least two seconds before using Loopify.") }
        let directory = output.deletingLastPathComponent().appendingPathComponent(".loopify-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        await progress("Interpolating motion…")
        let bridge = try await LoopBridge.generate(asset, in: directory)
        await progress("Saving loop…")
        let staging = directory.appendingPathComponent("result.mov")
        try await LoopifiedVideo.join(source: original, bridge: bridge, output: staging)
        try Task.checkCancellation()
        if replacing { _ = try FileManager.default.replaceItemAt(output, withItemAt: staging) }
        else { try FileManager.default.moveItem(at: staging, to: output) }
        return output
    }
}
