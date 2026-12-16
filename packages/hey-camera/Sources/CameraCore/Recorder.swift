import AVFoundation

public final class Recorder {
    public let url: URL
    public private(set) var frameCount = 0
    public private(set) var droppedFrames = 0
    private let writer: AVAssetWriter
    private let input: AVAssetWriterInput
    private let adaptor: AVAssetWriterInputPixelBufferAdaptor
    private var start: CMTime?
    private var last: CMTime?
    private var finishing = false

    public init(url: URL) throws {
        self.url = url
        writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: CameraVideo.width, AVVideoHeightKey: CameraVideo.height,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 6_000_000, AVVideoExpectedSourceFrameRateKey: CameraVideo.fps],
        ])
        input.expectsMediaDataInRealTime = true
        adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        guard writer.canAdd(input) else { throw CameraError("H.264 recording is unavailable.") }
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? CameraError("Could not start recording.") }
        writer.startSession(atSourceTime: .zero)
    }

    public func append(_ buffer: CVPixelBuffer, at time: CMTime) throws {
        guard !finishing else { throw CameraError("Recording is already finishing.") }
        if writer.status == .failed { throw writer.error ?? CameraError("Recording failed.") }
        guard input.isReadyForMoreMediaData else { droppedFrames += 1; return }
        if start == nil { start = time }
        let relative = time - start!
        guard last == nil || relative > last! else { return }
        guard adaptor.append(buffer, withPresentationTime: relative) else {
            throw writer.error ?? CameraError("Could not write the video frame.")
        }
        frameCount += 1; last = relative
    }

    public func finish(_ completion: @escaping (Result<URL, Error>) -> Void) {
        guard !finishing else { completion(.failure(CameraError("Recording is already finishing."))); return }
        finishing = true
        guard frameCount > 0 else {
            writer.cancelWriting()
            try? FileManager.default.removeItem(at: url)
            completion(.failure(CameraError("No frames were recorded."))); return
        }
        writer.endSession(atSourceTime: last! + CameraVideo.frameDuration)
        input.markAsFinished()
        writer.finishWriting { [self] in
            if writer.status == .completed { completion(.success(url)) }
            else { completion(.failure(writer.error ?? CameraError("Could not save the recording."))) }
        }
    }
}
