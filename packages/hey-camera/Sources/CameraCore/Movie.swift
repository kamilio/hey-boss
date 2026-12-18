import AVFoundation
import CoreImage

/// Two bounded decoders overlap at the join; reader preparation runs off the delivery queue.
public final class Movie: @unchecked Sendable {
    public let url: URL
    public let duration: Double
    public let loopPlan: LoopPlan
    public var loopDuration: Double { loopPlan.duration }
    private var decoder: MovieDecoder
    private var incoming: MovieDecoder?
    private let preparation = DispatchQueue(label: "local.hey-camera.loop-reader", qos: .userInitiated, autoreleaseFrequency: .workItem)
    private let lock = NSLock()
    private var prepared: Result<MovieDecoder, Error>?
    private var previousSeconds: Double?

    public static func open(_ url: URL) async throws -> Movie {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw CameraError("This file has no video track.") }
        let duration = try await track.load(.timeRange).end.seconds
        guard duration.isFinite, duration > 0 else { throw CameraError("This video has no playable duration.") }
        let transform = try await track.load(.preferredTransform)
        let plan = try await LoopPlan.prepare(asset: asset, duration: duration)
        try Task.checkCancellation()
        let decoder = try MovieDecoder(asset: asset, track: track, transform: transform, start: 0)
        let incoming = try MovieDecoder(asset: asset, track: track, transform: transform, start: plan.start)
        return Movie(url: url, duration: duration, plan: plan, decoder: decoder, incoming: incoming)
    }
    private init(url: URL, duration: Double, plan: LoopPlan, decoder: MovieDecoder, incoming: MovieDecoder) {
        self.url = url; self.duration = duration; self.loopPlan = plan; self.decoder = decoder; self.incoming = incoming
    }
    public func sourceTime(at seconds: Double, loop: Bool) -> Double {
        loop ? loopPlan.start + loopPlan.overlap + max(0, seconds).truncatingRemainder(dividingBy: loopDuration)
             : min(max(0, seconds), duration)
    }
    private func nextDecoder() throws -> MovieDecoder? {
        if incoming == nil, let result = lock.withLock({ let value = prepared; prepared = nil; return value }) { incoming = try result.get() }
        return incoming
    }
    public func frame(at seconds: Double, loop: Bool) throws -> CIImage? {
        guard loop else { previousSeconds = nil; return try decoder.frame(at: sourceTime(at: seconds, loop: false)) }
        let position = max(0, seconds).truncatingRemainder(dividingBy: loopDuration)
        if let previousSeconds, seconds < previousSeconds || floor(seconds / loopDuration) != floor(previousSeconds / loopDuration) {
            guard let next = try nextDecoder() else { return decoder.image }
            let old = decoder
            decoder = next; incoming = nil
            let start = loopPlan.start
            preparation.async { [weak self] in
                let result = Result { try old.seek(to: start); return old }
                self?.lock.withLock { self?.prepared = result }
            }
        }
        previousSeconds = seconds
        let time = loopPlan.start + loopPlan.overlap + position
        guard let tail = try decoder.frame(at: time) else { return nil }
        guard loopPlan.overlap > 0 else { return tail }
        let progress = (time - (loopPlan.end - loopPlan.overlap)) / loopPlan.overlap
        guard progress >= 0, let incoming = try nextDecoder(),
              let head = try incoming.frame(at: loopPlan.start + progress * loopPlan.overlap) else { return tail }
        let t = min(1, progress), eased = t * t * (3 - 2 * t)
        return tail.applyingFilter("CIDissolveTransition", parameters: [kCIInputTargetImageKey: head, kCIInputTimeKey: eased])
    }
}

private final class MovieDecoder: @unchecked Sendable {
    private let asset: AVURLAsset
    private let track: AVAssetTrack
    private let transform: CGAffineTransform
    private var reader: AVAssetReader?
    private var output: AVAssetReaderTrackOutput?
    private var current: CMSampleBuffer?
    private var next: CMSampleBuffer?
    private var lastTime = -Double.infinity
    var image: CIImage? {
        guard let buffer = current?.imageBuffer else { return nil }
        return CIImage(cvPixelBuffer: buffer).transformed(by: transform)
    }
    init(asset: AVURLAsset, track: AVAssetTrack, transform: CGAffineTransform, start: Double) throws {
        self.asset = asset; self.track = track; self.transform = transform
        try seek(to: start)
    }
    func seek(to seconds: Double) throws {
        reader?.cancelReading()
        let reader = try AVAssetReader(asset: asset)
        reader.timeRange = CMTimeRange(start: CMTime(seconds: max(0, seconds), preferredTimescale: 600), duration: .positiveInfinity)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw CameraError("This video format cannot be decoded.") }
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? CameraError("Could not open the video.") }
        self.reader = reader; self.output = output
        current = nil; next = output.copyNextSampleBuffer(); lastTime = seconds
        guard next != nil else { throw reader.error ?? CameraError("This video contains no readable frames.") }
    }
    func frame(at seconds: Double) throws -> CIImage? {
        if seconds < lastTime { try seek(to: seconds) }
        while let pending = next, current == nil || pending.presentationTimeStamp.seconds <= seconds {
            current = pending; next = output?.copyNextSampleBuffer()
        }
        if reader?.status == .failed { throw reader?.error ?? CameraError("Video decoding failed.") }
        lastTime = seconds
        return image
    }
}
