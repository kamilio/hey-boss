import AVFoundation
import CoreImage
import CoreText

public enum CameraVideo {
    public static let width = 1280
    public static let height = 720
    public static let fps: Int32 = 30
    public static let frameDuration = CMTime(value: 1, timescale: fps)
    public static let deviceID = UUID(uuidString: "9C422BDD-8BB1-4D58-9A31-1928EAC893DB")!
    public static let sourceID = UUID(uuidString: "B7E41D33-9B8D-45E4-A83C-AF8E6AE156CD")!
    public static let sinkID = UUID(uuidString: "A296A038-F6D9-422B-A49E-BEB6139B3D6C")!
    public static let appID = "local.hey-camera"
    public static let extensionID = "local.hey-camera.extension"

    public static func sample(_ buffer: CVPixelBuffer, at time: CMTime) throws -> CMSampleBuffer {
        var format: CMVideoFormatDescription?
        try check(CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: buffer, formatDescriptionOut: &format))
        var timing = CMSampleTimingInfo(duration: frameDuration, presentationTimeStamp: time, decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        try check(CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: buffer,
            formatDescription: format!, sampleTiming: &timing, sampleBufferOut: &sample))
        return sample!
    }

    public static func check(_ status: OSStatus) throws {
        if status != noErr { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
    }
}

public struct CameraError: LocalizedError {
    public let errorDescription: String?
    public init(_ message: String) { errorDescription = message }
}

/// One GPU context and a bounded IOSurface pool for preview, recording, and the camera.
public final class VideoRenderer {
    public let context = CIContext(options: [.cacheIntermediates: false])
    private let pool: CVPixelBufferPool
    public let bounds = CGRect(x: 0, y: 0, width: CameraVideo.width, height: CameraVideo.height)
    private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!

    public init() throws {
        var pool: CVPixelBufferPool?
        try CameraVideo.check(CVPixelBufferPoolCreate(nil, nil, [
            kCVPixelBufferWidthKey: CameraVideo.width,
            kCVPixelBufferHeightKey: CameraVideo.height,
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferIOSurfacePropertiesKey: [:],
            kCVPixelBufferMetalCompatibilityKey: true,
        ] as CFDictionary, &pool))
        self.pool = pool!
    }

    public func render(_ image: CIImage) throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        try CameraVideo.check(CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil, pool,
            [kCVPixelBufferPoolAllocationThresholdKey: 12] as CFDictionary, &buffer))
        let extent = image.extent
        guard extent.width > 0, extent.height > 0, !extent.isInfinite else { throw CameraError("The video frame is empty.") }
        // Fit the whole image; never crop a portrait video or stretch a camera frame.
        let scale = min(bounds.width / extent.width, bounds.height / extent.height)
        let fitted = image.transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY))
            .transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            .transformed(by: CGAffineTransform(translationX: (bounds.width - extent.width * scale) / 2,
                                               y: (bounds.height - extent.height * scale) / 2))
        let frame = fitted.composited(over: CIImage(color: .black).cropped(to: bounds))
        context.render(frame, to: buffer!, bounds: bounds, colorSpace: colorSpace)
        return buffer!
    }

    public func slate() throws -> CVPixelBuffer {
        let cg = CGContext(data: nil, width: CameraVideo.width, height: CameraVideo.height,
            bitsPerComponent: 8, bytesPerRow: CameraVideo.width * 4, space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        cg.setFillColor(CGColor(srgbRed: 0.055, green: 0.065, blue: 0.09, alpha: 1))
        cg.fill(bounds)
        for (text, size, y, alpha) in [("Hey Camera", 38.0, 370.0, 0.9), ("Camera is off", 20.0, 328.0, 0.5)] {
            let attributes: [NSAttributedString.Key: Any] = [
                NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName(".AppleSystemUIFont" as CFString, size, nil),
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 1, alpha: alpha),
            ]
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
            cg.textPosition = CGPoint(x: (bounds.width - CTLineGetTypographicBounds(line, nil, nil, nil)) / 2, y: y)
            CTLineDraw(line, cg)
        }
        return try render(CIImage(cgImage: cg.makeImage()!))
    }
}
