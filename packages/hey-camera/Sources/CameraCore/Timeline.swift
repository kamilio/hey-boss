import CoreMedia
import CoreImage

/// Output continues at 30 fps while freeze holds both the image and the movie playhead.
public struct Timeline {
    public private(set) var position = 0.0
    public private(set) var frozen = false
    private var previous: Double?
    public init() {}
    public mutating func reset() { position = 0; previous = nil; frozen = false }
    public mutating func freeze(_ value: Bool) { frozen = value; previous = nil }
    public mutating func seek(to seconds: Double) { position = max(0, seconds); previous = nil }
    public mutating func advance(to hostSeconds: Double) {
        if let previous, !frozen { position += max(0, hostSeconds - previous) }
        previous = hostSeconds
    }
}

/// Hold the exact frozen output, then dissolve into current live frames over 250 ms.
public struct ResumeTransition {
    private var frozen: CVPixelBuffer?
    private var started = 0.0
    public init(renderer: VideoRenderer) throws {
        // Compile the GPU filter before the first resume, not during its 250 ms window.
        let first = try renderer.render(CIImage(color: .black).cropped(to: renderer.bounds))
        let second = try renderer.render(CIImage(color: .white).cropped(to: renderer.bounds))
        start(from: first, at: 0)
        _ = try apply(to: second, at: 0.125, renderer: renderer)
        reset()
    }
    public mutating func start(from frame: CVPixelBuffer, at seconds: Double) {
        frozen = frame; started = seconds
    }
    public mutating func reset() { frozen = nil }
    public mutating func apply(to current: CVPixelBuffer, at seconds: Double, renderer: VideoRenderer) throws -> CVPixelBuffer {
        guard let frozen else { return current }
        let progress = min(1, max(0, (seconds - started) / 0.25))
        if progress >= 1 { reset(); return current }
        if progress == 0 { return frozen }
        let eased = progress * progress * (3 - 2 * progress)
        return try renderer.render(CIImage(cvPixelBuffer: frozen).applyingFilter("CIDissolveTransition", parameters: [
            kCIInputTargetImageKey: CIImage(cvPixelBuffer: current), kCIInputTimeKey: eased,
        ]))
    }
}

/// A crashed or stopped producer must never leave a private frame on air indefinitely.
public struct FrameRelay {
    private var frame: CVPixelBuffer?
    private var receivedAt = -Double.infinity
    public init() {}
    public mutating func receive(_ buffer: CVPixelBuffer, at seconds: Double) -> Bool {
        guard CVPixelBufferGetWidth(buffer) == CameraVideo.width,
              CVPixelBufferGetHeight(buffer) == CameraVideo.height,
              CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA else { return false }
        frame = buffer; receivedAt = seconds
        return true
    }
    public mutating func clear() { frame = nil; receivedAt = -.infinity }
    public func output(at seconds: Double, fallback: CVPixelBuffer) -> CVPixelBuffer {
        if let frame, seconds - receivedAt < 0.5 { return frame }
        return fallback
    }
}
