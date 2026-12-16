import CoreMedia

/// Output continues at 30 fps while freeze holds both the image and the movie playhead.
public struct Timeline {
    public private(set) var position = 0.0
    public private(set) var frozen = false
    private var previous: Double?
    public init() {}
    public mutating func reset() { position = 0; previous = nil; frozen = false }
    public mutating func freeze(_ value: Bool) { frozen = value; previous = nil }
    public mutating func advance(to hostSeconds: Double) {
        if let previous, !frozen { position += max(0, hostSeconds - previous) }
        previous = hostSeconds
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
