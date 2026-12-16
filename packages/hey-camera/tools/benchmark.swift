import Foundation
import CoreImage
import Vision

@main
struct Benchmark {
    static func main() throws {
        guard CommandLine.arguments.count == 2,
              let original = CIImage(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1])) else {
            throw CameraError("Usage: tools/benchmark.sh PORTRAIT_IMAGE")
        }
        func report(_ name: String, _ work: (Int) throws -> Void) rethrows {
            var samples: [Double] = []
            for index in 0..<65 {
                let start = CFAbsoluteTimeGetCurrent()
                try autoreleasepool { try work(index) }
                if index >= 5 { samples.append((CFAbsoluteTimeGetCurrent() - start) * 1000) }
            }
            samples.sort()
            print(String(format: "%@ median %.2f ms, p95 %.2f ms", name, samples[30], samples[57]))
        }
        for (name, quality) in [("fast", VNGeneratePersonSegmentationRequest.QualityLevel.fast), ("balanced", .balanced), ("accurate", .accurate)] {
            let request = VNGeneratePersonSegmentationRequest(); request.qualityLevel = quality
            let scale = 640 / max(original.extent.width, original.extent.height)
            let image = original.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            try report("Vision \(name)") { index in
                let moved = image.transformed(by: CGAffineTransform(translationX: Double(index % 5), y: 0)).cropped(to: image.extent)
                try VNImageRequestHandler(ciImage: moved, options: [:]).perform([request])
            }
        }
        let renderer = try VideoRenderer()
        let frame = try renderer.render(original)
        let image = CIImage(cvPixelBuffer: frame)
        for level in BlurLevel.allCases {
            let blur = BackgroundBlur(); blur.level = level
            try report("720p output \(level.rawValue)") { index in
                let moved = image.transformed(by: CGAffineTransform(translationX: Double(index % 5), y: 0)).cropped(to: image.extent)
                _ = try renderer.render(blur.apply(to: moved, at: Double(index) / 30))
            }
        }
    }
}
