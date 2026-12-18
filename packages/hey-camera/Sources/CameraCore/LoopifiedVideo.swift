@preconcurrency import AVFoundation

public enum LoopifiedVideo {
    public static let marker = "local.hey-camera.loopified.v1"
    public static func contains(_ asset: AVAsset) async throws -> Bool {
        for item in try await asset.load(.metadata) where item.identifier?.rawValue == "mdta/\(marker)" {
            if try await item.load(.stringValue) == "ltxv-13b-0.9.8-distilled" { return true }
        }
        return false
    }
    public static func outputURL(for source: URL) -> URL {
        source.deletingLastPathComponent().appendingPathComponent(source.deletingPathExtension().lastPathComponent + " — Loopified.mov")
    }
    public static func export(_ asset: AVAsset, to url: URL, range: CMTimeRange) async throws {
        try Task.checkCancellation()
        guard let source = try await asset.loadTracks(withMediaType: .video).first else { throw CameraError("Missing video track.") }
        let clip = AVMutableComposition()
        let track = clip.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)!
        try track.insertTimeRange(range, of: source, at: .zero)
        track.preferredTransform = try await source.load(.preferredTransform)
        guard let session = AVAssetExportSession(asset: clip, presetName: AVAssetExportPresetHighestQuality) else {
            throw CameraError("Could not prepare the video export.")
        }
        session.shouldOptimizeForNetworkUse = true
        try await withTaskCancellationHandler {
            try await session.export(to: url, as: .mov)
            try Task.checkCancellation()
        } onCancel: { session.cancelExport() }
    }
    /// Only the bridge is generated. The original track is inserted without editing its frames.
    public static func join(source: URL, bridge: URL, output: URL) async throws {
        try Task.checkCancellation()
        let original = AVURLAsset(url: source), generated = AVURLAsset(url: bridge)
        guard let sourceTrack = try await original.loadTracks(withMediaType: .video).first,
              let bridgeTrack = try await generated.loadTracks(withMediaType: .video).first else { throw CameraError("Missing video track.") }
        let sourceRange = try await sourceTrack.load(.timeRange), bridgeRange = try await bridgeTrack.load(.timeRange)
        guard abs(bridgeRange.duration.seconds - 23.0 / 30) < 0.05 else { throw CameraError("The service returned an incomplete bridge. Your take is unchanged.") }
        let composition = AVMutableComposition()
        let track = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)!
        try track.insertTimeRange(sourceRange, of: sourceTrack, at: .zero)
        try track.insertTimeRange(bridgeRange, of: bridgeTrack, at: sourceRange.duration)
        // Each segment retains its framing even though the generated bridge has lower resolution.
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
        // Anchor the generated gap to the real endpoint frames. Only the bridge is
        // feathered; none of the recorded footage is dissolved or regenerated.
        let anchors = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)!
        let frame = CMTime(value: 1, timescale: 30), hold = CMTime(value: 4, timescale: 30), fade = CMTime(value: 3, timescale: 30)
        let ending = sourceRange.duration + bridgeRange.duration
        try anchors.insertTimeRange(CMTimeRange(start: sourceRange.end - frame, duration: frame), of: sourceTrack, at: sourceRange.duration)
        anchors.scaleTimeRange(CMTimeRange(start: sourceRange.duration, duration: frame), toDuration: hold)
        try anchors.insertTimeRange(CMTimeRange(start: sourceRange.start, duration: frame), of: sourceTrack, at: ending - hold)
        anchors.scaleTimeRange(CMTimeRange(start: ending - hold, duration: frame), toDuration: hold)
        let anchorLayer = AVMutableVideoCompositionLayerInstruction(assetTrack: anchors)
        anchorLayer.setTransform(sourceTransform.concatenating(CGAffineTransform(translationX: -transformed.minX, y: -transformed.minY)), at: sourceRange.duration)
        anchorLayer.setOpacityRamp(fromStartOpacity: 1, toEndOpacity: 0, timeRange: CMTimeRange(start: sourceRange.duration, duration: fade))
        anchorLayer.setOpacityRamp(fromStartOpacity: 0, toEndOpacity: 1, timeRange: CMTimeRange(start: ending - hold, duration: fade))
        second.layerInstructions = [anchorLayer, secondLayer]; video.instructions = [first, second]
        guard let session = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetHighestQuality) else { throw CameraError("Could not save loop.") }
        let tag = AVMutableMetadataItem(); tag.keySpace = .quickTimeMetadata; tag.key = marker as NSString
        tag.value = "ltxv-13b-0.9.8-distilled" as NSString
        session.metadata = [tag]; session.videoComposition = video; session.shouldOptimizeForNetworkUse = true
        try await withTaskCancellationHandler {
            try await session.export(to: output, as: .mov)
            try Task.checkCancellation()
        } onCancel: { session.cancelExport() }
    }
}
