import AVFoundation
import CoreImage

/// Decodes on the engine queue. Only the current and next frames remain in memory.
public final class Movie: @unchecked Sendable {
    public let url: URL
    public let duration: Double
    private let asset: AVURLAsset
    private let track: AVAssetTrack
    private let transform: CGAffineTransform
    private var reader: AVAssetReader?
    private var output: AVAssetReaderTrackOutput?
    private var current: CMSampleBuffer?
    private var next: CMSampleBuffer?
    private var lastTime = -1.0

    public static func open(_ url: URL) async throws -> Movie {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw CameraError("This file has no video track.")
        }
        let duration = try await asset.load(.duration).seconds
        guard duration.isFinite, duration > 0 else { throw CameraError("This video has no playable duration.") }
        let transform = try await track.load(.preferredTransform)
        return try Movie(url: url, asset: asset, track: track, duration: duration, transform: transform)
    }

    private init(url: URL, asset: AVURLAsset, track: AVAssetTrack, duration: Double, transform: CGAffineTransform) throws {
        self.url = url; self.asset = asset; self.track = track; self.duration = duration; self.transform = transform
        try rewind()
    }

    private func rewind() throws {
        reader?.cancelReading()
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw CameraError("This video format cannot be decoded.") }
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? CameraError("Could not open the video.") }
        self.reader = reader; self.output = output
        current = nil; next = output.copyNextSampleBuffer(); lastTime = -1
        guard next != nil else { throw reader.error ?? CameraError("This video contains no readable frames.") }
    }

    public func frame(at seconds: Double, loop: Bool) throws -> CIImage? {
        let time = loop ? max(0, seconds).truncatingRemainder(dividingBy: duration) : min(max(0, seconds), duration)
        if time < lastTime { try rewind() }
        while let pending = next, current == nil || pending.presentationTimeStamp.seconds <= time {
            current = pending
            next = output?.copyNextSampleBuffer()
        }
        if reader?.status == .failed { throw reader?.error ?? CameraError("Video decoding failed.") }
        lastTime = time
        guard let current, let buffer = current.imageBuffer else { return nil }
        return CIImage(cvPixelBuffer: buffer).transformed(by: transform)
    }
}
