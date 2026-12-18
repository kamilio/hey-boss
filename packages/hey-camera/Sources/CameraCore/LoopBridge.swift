import AVFoundation
import CoreImage

public enum LoopBridge {
    public static func generate(_ asset: AVAsset, in directory: URL) async throws -> URL {
        guard let executable = Bundle.main.url(forAuxiliaryExecutable: "rife-ncnn-vulkan"),
              let model = Bundle.main.url(forResource: "rife-v4.6", withExtension: nil) else {
            throw CameraError("Reinstall Hey Camera to include its Loopify model.")
        }
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw CameraError("No video in this take.") }
        let range = try await track.load(.timeRange)
        let input = directory.appendingPathComponent("input"), frames = directory.appendingPathComponent("frames")
        for url in [input, frames] { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
        let images = AVAssetImageGenerator(asset: asset)
        images.appliesPreferredTrackTransform = true
        images.maximumSize = CGSize(width: CameraVideo.width, height: CameraVideo.height)
        images.requestedTimeToleranceBefore = .zero; images.requestedTimeToleranceAfter = .zero
        let context = CIContext()
        for (index, time) in [range.end - CMTime(value: 1, timescale: 30), range.start].enumerated() {
            try Task.checkCancellation()
            let image = try await images.image(at: time).image
            let url = input.appendingPathComponent("\(index).png")
            // RIFE writes untagged PNGs; give it sRGB pixels so loading its output
            // does not reinterpret the camera's video color profile.
            try context.writePNGRepresentation(of: CIImage(cgImage: image), to: url,
                format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
        }
        let process = Process()
        process.executableURL = executable
        // RIFE's directory mode samples count / num-frame. For two endpoints,
        // 16 outputs contain t=0, 1/8, …, 7/8, 1 followed by repeated t=1.
        process.arguments = ["-i", input.path, "-o", frames.path, "-n", "16", "-m", model.path, "-j", "1:1:1"]
        process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
        try Task.checkCancellation()
        try process.run()
        defer { if process.isRunning { process.terminate(); process.waitUntilExit() } }
        while process.isRunning { try await Task.sleep(for: .milliseconds(50)) }
        try Task.checkCancellation()
        guard process.terminationStatus == 0 else { throw CameraError("Could not interpolate this take. Your original is unchanged.") }
        return try await encode(frames: frames, output: directory.appendingPathComponent("bridge.mov"))
    }

    static func encode(frames: URL, output: URL) async throws -> URL {
        let writer = try AVAssetWriter(outputURL: output, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: CameraVideo.width, AVVideoHeightKey: CameraVideo.height,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 12_000_000],
            AVVideoColorPropertiesKey: [AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2],
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        guard writer.canAdd(input) else { throw CameraError("Could not encode the loop bridge.") }
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? CameraError("Could not write the loop bridge.") }
        defer { if writer.status == .writing { writer.cancelWriting() } }
        writer.startSession(atSourceTime: .zero)
        let renderer = try VideoRenderer()
        // Exclude both endpoints: they already exist in the original recording.
        for index in 0..<LoopifiedVideo.bridgeFrames {
            try Task.checkCancellation()
            guard let image = CIImage(contentsOf: frames.appendingPathComponent(String(format: "%08d.png", index + 2))) else {
                throw CameraError("Loopify produced an incomplete bridge.")
            }
            while !input.isReadyForMoreMediaData {
                guard writer.status == .writing else { throw writer.error ?? CameraError("Could not encode the loop bridge.") }
                try await Task.sleep(for: .milliseconds(5))
            }
            let buffer = try renderer.render(image)
            CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
            CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_sRGB, .shouldPropagate)
            guard adaptor.append(buffer, withPresentationTime: CMTime(value: Int64(index), timescale: 30)) else {
                throw writer.error ?? CameraError("Could not write the loop bridge.")
            }
        }
        writer.endSession(atSourceTime: CMTime(value: Int64(LoopifiedVideo.bridgeFrames), timescale: 30))
        input.markAsFinished()
        await writer.finishWriting()
        try Task.checkCancellation()
        guard writer.status == .completed else { throw writer.error ?? CameraError("Could not finish the loop bridge.") }
        return output
    }
}
