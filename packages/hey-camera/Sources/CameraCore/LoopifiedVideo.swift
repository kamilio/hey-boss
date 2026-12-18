@preconcurrency import AVFoundation

public enum LoopifiedVideo {
    public static let marker = "local.hey-camera.loopified.v1"
    public static let currentGenerator = "rife-v4.6-7"
    public static let bridgeFrames = 7
    public static func generator(_ asset: AVAsset) async throws -> String? {
        for item in try await asset.load(.metadata) where item.identifier?.rawValue == "mdta/\(marker)" {
            if let value = try await item.load(.stringValue),
               [currentGenerator, "ltxv-13b-0.9.8-distilled"].contains(value) { return value }
        }
        return nil
    }
    public static func contains(_ asset: AVAsset) async throws -> Bool {
        try await generator(asset) != nil
    }
    public static func outputURL(for source: URL) -> URL {
        source.deletingLastPathComponent().appendingPathComponent(source.deletingPathExtension().lastPathComponent + " — Loopified.mov")
    }
    /// Only the bridge is generated. The original track is inserted without editing its frames.
    public static func join(source: URL, bridge: URL, output: URL) async throws {
        try Task.checkCancellation()
        let original = AVURLAsset(url: source), generated = AVURLAsset(url: bridge)
        guard let sourceTrack = try await original.loadTracks(withMediaType: .video).first,
              let bridgeTrack = try await generated.loadTracks(withMediaType: .video).first else { throw CameraError("Missing video track.") }
        let sourceRange = try await sourceTrack.load(.timeRange), bridgeRange = try await bridgeTrack.load(.timeRange)
        guard abs(bridgeRange.duration.seconds - Double(bridgeFrames) / 30) < 0.01 else { throw CameraError("Loopify produced an incomplete bridge. Your take is unchanged.") }
        let composition = AVMutableComposition()
        let track = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)!
        try track.insertTimeRange(sourceRange, of: sourceTrack, at: .zero)
        try track.insertTimeRange(bridgeRange, of: bridgeTrack, at: sourceRange.duration)
        // Each segment retains its framing, including rotated source footage.
        let sourceSize = try await sourceTrack.load(.naturalSize)
        let sourceTransform = try await sourceTrack.load(.preferredTransform)
        let bridgeSize = try await bridgeTrack.load(.naturalSize)
        let transformed = CGRect(origin: .zero, size: sourceSize).applying(sourceTransform)
        let size = CGSize(width: abs(transformed.width), height: abs(transformed.height))
        let video = AVMutableVideoComposition()
        video.renderSize = size; video.frameDuration = CMTime(value: 1, timescale: 30)
        let first = AVMutableVideoCompositionInstruction(); first.timeRange = CMTimeRange(start: .zero, duration: sourceRange.duration)
        let firstLayer = AVMutableVideoCompositionLayerInstruction(assetTrack: track)
        firstLayer.setTransform(sourceTransform.concatenating(CGAffineTransform(translationX: -transformed.minX, y: -transformed.minY)), at: .zero)
        first.layerInstructions = [firstLayer]
        let second = AVMutableVideoCompositionInstruction(); second.timeRange = CMTimeRange(start: sourceRange.duration, duration: bridgeRange.duration)
        let secondLayer = AVMutableVideoCompositionLayerInstruction(assetTrack: track)
        let scale = max(size.width / bridgeSize.width, size.height / bridgeSize.height)
        secondLayer.setTransform(CGAffineTransform(scaleX: scale, y: scale).concatenating(CGAffineTransform(
            translationX: (size.width - bridgeSize.width * scale) / 2, y: (size.height - bridgeSize.height * scale) / 2)), at: sourceRange.duration)
        second.layerInstructions = [secondLayer]; video.instructions = [first, second]
        guard let session = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetHighestQuality) else { throw CameraError("Could not save loop.") }
        let tag = AVMutableMetadataItem(); tag.keySpace = .quickTimeMetadata; tag.key = marker as NSString
        tag.value = currentGenerator as NSString
        session.metadata = [tag]; session.videoComposition = video; session.shouldOptimizeForNetworkUse = true
        try await withTaskCancellationHandler {
            try await session.export(to: output, as: .mov)
            try Task.checkCancellation()
        } onCancel: { session.cancelExport() }
    }
}
