import CoreImage
import Vision

public enum BlurLevel: String, CaseIterable, Sendable {
    case off = "Off", soft = "Soft", medium = "Medium", strong = "Strong"
    public var radius: Double {
        switch self { case .off: 0; case .soft: 10; case .medium: 22; case .strong: 40 }
    }
}

/// Person segmentation stays on-device. The engine serializes access with the video queue.
public final class BackgroundBlur {
    public var level: BlurLevel = .off
    private var request = VNGeneratePersonSegmentationRequest()
    private var mask: CIImage?
    private var lastMaskTime = -Double.infinity
    private var lastExtent = CGRect.zero
    public init() { configure() }
    private func configure() {
        request.qualityLevel = .balanced
        request.outputPixelFormat = kCVPixelFormatType_OneComponent8
    }
    public func reset() {
        request = VNGeneratePersonSegmentationRequest(); configure()
        mask = nil; lastMaskTime = -.infinity; lastExtent = .zero
    }
    public func apply(to image: CIImage, at seconds: Double) throws -> CIImage {
        guard level != .off else { return image }
        let image = image.transformed(by: CGAffineTransform(translationX: -image.extent.minX, y: -image.extent.minY))
        let extent = image.extent
        // The mask is refreshed at 15 fps; the output and the foreground remain at 30 fps.
        if mask == nil || seconds - lastMaskTime >= 1.0 / 15 || extent != lastExtent {
            let scale = min(1, 640 / max(extent.width, extent.height))
            let input = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            try VNImageRequestHandler(ciImage: input, options: [:]).perform([request])
            guard let buffer = request.results?.first?.pixelBuffer else {
                throw CameraError("Background blur could not create a person mask. Turn blur off to continue.")
            }
            let small = CIImage(cvPixelBuffer: buffer)
            mask = small.transformed(by: CGAffineTransform(scaleX: extent.width / small.extent.width, y: extent.height / small.extent.height))
            lastMaskTime = seconds; lastExtent = extent
        }
        return Self.composite(image, mask: mask!, level: level)
    }
    public static func composite(_ image: CIImage, mask: CIImage, level: BlurLevel) -> CIImage {
        guard level != .off else { return image }
        let extent = image.extent
        let radius = level.radius * extent.width / Double(CameraVideo.width)
        let background = image.clampedToExtent().applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: radius]).cropped(to: extent)
        let softened = mask.clampedToExtent().applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: 1.5]).cropped(to: extent)
        return image.applyingFilter("CIBlendWithMask", parameters: [kCIInputBackgroundImageKey: background, kCIInputMaskImageKey: softened]).cropped(to: extent)
    }
}
