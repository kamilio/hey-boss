import AVFoundation
@testable import CameraCore
import CameraExtension
import CoreImage
import CoreMediaIO
import XCTest
@testable import HeyCamera

final class VideoTests: XCTestCase {
    private var directory: URL!
    override func setUpWithError() throws {
        directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent(".checks/\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws {
        for url in (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? [] {
            try? FileManager.default.removeItem(at: LoopPlan.cacheURL(for: url))
        }
        try FileManager.default.removeItem(at: directory)
    }


    func color(_ color: CIColor, width: Int = CameraVideo.width, height: Int = CameraVideo.height) -> CIImage {
        CIImage(color: color).cropped(to: CGRect(x: 0, y: 0, width: width, height: height))
    }
    func pixel(_ buffer: CVPixelBuffer, x: Int = 640, y: Int = 360) -> [UInt8] {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let bytes = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self)
        let offset = y * CVPixelBufferGetBytesPerRow(buffer) + x * 4
        return Array(UnsafeBufferPointer(start: bytes + offset, count: 4))
    }
    func finish(_ recorder: Recorder) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in recorder.finish { continuation.resume(with: $0) } }
    }
    func fixture(frameRate: Int32 = 30, frames: Int = 30) async throws -> URL {
        let renderer = try VideoRenderer()
        let red = try renderer.render(color(.red)), blue = try renderer.render(color(.blue))
        let recorder = try Recorder(url: directory.appendingPathComponent("clip.mov"))
        for index in 0..<frames {
            let count = recorder.frameCount
            for _ in 0..<100 {
                try recorder.append(index < frames / 2 ? red : blue, at: CMTime(value: Int64(index), timescale: frameRate))
                if recorder.frameCount > count { break }
                try await Task.sleep(for: .milliseconds(3))
            }
            XCTAssertEqual(recorder.frameCount, count + 1)
        }
        return try await finish(recorder)
    }

    func testLoopifiedTakePreservesOriginalAndSkipsSeamProcessing() async throws {
        let source = directory.appendingPathComponent("original.mov")
        try FileManager.default.moveItem(at: try await fixture(frames: 90), to: source)
        let originalBytes = try Data(contentsOf: source)
        let bridge = try await fixture(frames: 7)
        let output = LoopifiedVideo.outputURL(for: source)
        try await LoopifiedVideo.join(source: source, bridge: bridge, output: output)
        XCTAssertEqual(try Data(contentsOf: source), originalBytes)
        let marked = try await LoopifiedVideo.contains(AVURLAsset(url: output))
        XCTAssertTrue(marked)
        let movie = try await Movie.open(output)
        XCTAssertEqual(movie.loopPlan.overlap, 0)
        XCTAssertEqual(movie.loopPlan.start, 0)
        XCTAssertEqual(movie.loopDuration, 3 + 7.0 / 30, accuracy: 0.02)
        XCTAssertEqual(movie.sourceTime(at: movie.loopDuration * 3 + 0.3, loop: true), 0.3, accuracy: 0.001)
        let renderer = try VideoRenderer()
        let frame = try XCTUnwrap(movie.frame(at: 0.2, loop: true))
        let buffer = try renderer.render(frame)
        XCTAssertGreaterThan(pixel(buffer)[2], 240)
        XCTAssertLessThan(pixel(buffer)[0], 15)
        let bridgeStart = try renderer.render(XCTUnwrap(movie.frame(at: 3, loop: false)))
        XCTAssertGreaterThan(pixel(bridgeStart)[2], 240) // First bridge frame is red, not a held blue endpoint.
        let bridgeEnd = try renderer.render(XCTUnwrap(movie.frame(at: movie.duration - 1.0 / 30, loop: false)))
        XCTAssertGreaterThan(pixel(bridgeEnd)[0], 240) // Last bridge frame stays blue, not a held red endpoint.
        // Both a finished file and its source reuse the current result without inference.
        let reusedOutput = try await LoopifyStore.process(output) { _ in XCTFail("Already processed") }
        let reusedSource = try await LoopifyStore.process(source) { _ in XCTFail("Already processed") }
        XCTAssertEqual(reusedOutput, output)
        XCTAssertEqual(reusedSource, output)
    }

    func testLoopifyRejectsIncompleteBridgeWithoutPublishingOutput() async throws {
        let source = try await fixture(frames: 90)
        let output = directory.appendingPathComponent("invalid.mov")
        do {
            try await LoopifiedVideo.join(source: source, bridge: source, output: output)
            XCTFail("An invalid bridge must not be saved")
        } catch { XCTAssertFalse(FileManager.default.fileExists(atPath: output.path)) }
    }

    func testLoopifyCancellationDoesNotCreateOutput() async throws {
        let source = try await fixture(frames: 90)
        let task = Task { try Task.checkCancellation(); return try await LoopifyStore.process(source) { _ in } }
        task.cancel()
        do { _ = try await task.value; XCTFail("Expected cancellation") }
        catch is CancellationError {} catch { XCTFail("Unexpected error: \(error)") }
        XCTAssertFalse(FileManager.default.fileExists(atPath: LoopifiedVideo.outputURL(for: source).path))
    }

    func testBridgeExcludesEndpointsAndEncodesEveryIntermediateFrame() async throws {
        let context = CIContext()
        for index in 1...9 {
            let image = color(CIColor(red: Double(index - 1) / 8, green: 0, blue: 0))
            try context.writePNGRepresentation(of: image, to: directory.appendingPathComponent(String(format: "%08d.png", index)),
                format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
        }
        let output = try await LoopBridge.encode(frames: directory, output: directory.appendingPathComponent("bridge.mov"))
        let movie = try await Movie.open(output), renderer = try VideoRenderer()
        XCTAssertEqual(movie.duration, 7.0 / 30, accuracy: 0.001)
        for index in 0..<7 {
            let buffer = try renderer.render(XCTUnwrap(movie.frame(at: Double(index) / 30, loop: false)))
            XCTAssertEqual(Double(pixel(buffer)[2]), Double(index + 1) / 8 * 255, accuracy: 4)
        }
    }

    func testLegacyLoopNeedsOriginalInsteadOfReprocessingGeneratedFrames() async throws {
        let source = try await fixture(frames: 90)
        let output = directory.appendingPathComponent("missing — Loopified.mov")
        let session = try XCTUnwrap(AVAssetExportSession(asset: AVURLAsset(url: source), presetName: AVAssetExportPresetPassthrough))
        let tag = AVMutableMetadataItem(); tag.keySpace = .quickTimeMetadata
        tag.key = LoopifiedVideo.marker as NSString; tag.value = "ltxv-13b-0.9.8-distilled" as NSString
        session.metadata = [tag]; try await session.export(to: output, as: .mov)
        let originalBytes = try Data(contentsOf: output)
        let recognized = try await LoopifiedVideo.contains(AVURLAsset(url: output))
        XCTAssertTrue(recognized)
        do {
            _ = try await LoopifyStore.process(output) { _ in XCTFail("Missing original must fail before inference") }
            XCTFail("Should require the original take")
        } catch { XCTAssertTrue(error.localizedDescription.contains("original recording")) }
        XCTAssertEqual(try Data(contentsOf: output), originalBytes)
        XCTAssertFalse(FileManager.default.fileExists(atPath: LoopifiedVideo.outputURL(for: output).path))
    }

    func testBridgeJoinPreservesEndpointColors() async throws {
        let renderer = try VideoRenderer(), source = directory.appendingPathComponent("source.mov")
        let recorder = try Recorder(url: source)
        let buffer = try renderer.render(color(CIColor(red: 0.25, green: 0.4, blue: 0.6)))
        for index in 0..<3 {
            while recorder.frameCount <= index {
                try recorder.append(buffer, at: CMTime(value: Int64(index), timescale: 30))
                try await Task.sleep(for: .milliseconds(3))
            }
        }
        _ = try await finish(recorder)
        let image = try await AVAssetImageGenerator(asset: AVURLAsset(url: source)).image(at: .zero).image
        for index in 1...9 {
            try renderer.context.writePNGRepresentation(of: CIImage(cgImage: image),
                to: directory.appendingPathComponent(String(format: "%08d.png", index)),
                format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
        }
        let bridge = try await LoopBridge.encode(frames: directory, output: directory.appendingPathComponent("bridge.mov"))
        let output = directory.appendingPathComponent("joined.mov")
        try await LoopifiedVideo.join(source: source, bridge: bridge, output: output)
        let movie = try await Movie.open(output)
        let recorded = pixel(try renderer.render(XCTUnwrap(movie.frame(at: 0, loop: false))))
        let interpolated = pixel(try renderer.render(XCTUnwrap(movie.frame(at: 0.2, loop: false))))
        for channel in 0..<3 { XCTAssertEqual(Int(recorded[channel]), Int(interpolated[channel]), accuracy: 3) }
    }

    func testLoopifyDoesNotReplaceAnUnmarkedMovie() async throws {
        let source = try await fixture(frames: 90), output = LoopifiedVideo.outputURL(for: source)
        try FileManager.default.copyItem(at: source, to: output)
        let bytes = try Data(contentsOf: output)
        do {
            _ = try await LoopifyStore.process(source) { _ in XCTFail("Unrelated output must fail before inference") }
            XCTFail("Should preserve the existing file")
        } catch { XCTAssertTrue(error.localizedDescription.contains("already exists")) }
        XCTAssertEqual(try Data(contentsOf: output), bytes)
    }

    func testRendererPreservesColorWithoutEnhancements() throws {
        let renderer = try VideoRenderer()
        let image = color(CIColor(red: 0.2, green: 0.4, blue: 0.6))
        let buffer = try renderer.render(image)
        let values = pixel(buffer)
        XCTAssertEqual(Int(values[0]), 153, accuracy: 2)
        XCTAssertEqual(Int(values[1]), 102, accuracy: 2)
        XCTAssertEqual(Int(values[2]), 51, accuracy: 2)
        XCTAssertEqual(values[3], 255)
        XCTAssertEqual(CVPixelBufferGetWidth(buffer), 1280)
        XCTAssertEqual(CVPixelBufferGetHeight(buffer), 720)
    }
    func testPortraitIsLetterboxedWithoutStretchOrCrop() throws {
        let buffer = try VideoRenderer().render(color(.red, width: 360, height: 640))
        XCTAssertEqual(pixel(buffer, x: 0), [0, 0, 0, 255])
        XCTAssertEqual(pixel(buffer, x: 639), [0, 0, 255, 255])
        XCTAssertEqual(pixel(buffer, x: 1279), [0, 0, 0, 255])
    }
    func testRendererNormalizesTranslatedExtents() throws {
        let buffer = try VideoRenderer().render(color(.blue).transformed(by: CGAffineTransform(translationX: -720, y: 120)))
        XCTAssertEqual(pixel(buffer), [255, 0, 0, 255])
    }
    func testBackgroundBlurOffLeavesPixelsUntouched() throws {
        let blur = BackgroundBlur(), image = color(CIColor(red: 0.2, green: 0.4, blue: 0.6))
        XCTAssertTrue(try blur.apply(to: image, at: 0) === image)
    }
    func testBackgroundBlurPreservesForegroundAtEveryLevel() throws {
        let image = CIFilter(name: "CICheckerboardGenerator", parameters: ["inputWidth": 48])!.outputImage!
            .cropped(to: CGRect(x: 0, y: 0, width: 1280, height: 720))
        let renderer = try VideoRenderer(), original = try renderer.render(image)
        for level in BlurLevel.allCases {
            let result = try renderer.render(BackgroundBlur.composite(image, mask: color(.white), level: level))
            for x in stride(from: 50, to: 1230, by: 37) { XCTAssertEqual(pixel(result, x: x), pixel(original, x: x), "\(level)") }
        }
    }
    func testBackgroundBlurLevelsProgressivelyRemoveDetail() throws {
        let image = CIFilter(name: "CICheckerboardGenerator", parameters: ["inputWidth": 48])!.outputImage!
            .cropped(to: CGRect(x: 0, y: 0, width: 1280, height: 720))
        let renderer = try VideoRenderer()
        var contrasts: [Double] = []
        for level in BlurLevel.allCases {
            let result = try renderer.render(BackgroundBlur.composite(image, mask: color(.black), level: level))
            let values = stride(from: 100, to: 1180, by: 8).map { Double(pixel(result, x: $0, y: 384)[0]) }
            let mean = values.reduce(0, +) / Double(values.count)
            contrasts.append(values.reduce(0) { $0 + pow($1 - mean, 2) } / Double(values.count))
        }
        XCTAssertGreaterThan(contrasts[0], contrasts[1]); XCTAssertGreaterThan(contrasts[1], contrasts[2])
        XCTAssertGreaterThan(contrasts[2], contrasts[3])
    }
    func testVisionSegmentationRunsAndResets() throws {
        let blur = BackgroundBlur(); blur.level = .medium
        let image = color(.blue)
        let renderer = try VideoRenderer()
        XCTAssertEqual(CVPixelBufferGetWidth(try renderer.render(blur.apply(to: image, at: 0))), 1280)
        XCTAssertEqual(CVPixelBufferGetWidth(try renderer.render(blur.apply(to: image, at: 0.01))), 1280)
        blur.reset()
        XCTAssertEqual(CVPixelBufferGetWidth(try renderer.render(blur.apply(to: image, at: 1))), 1280)
    }
    func testPoolBoundsOutstandingFrames() throws {
        let renderer = try VideoRenderer()
        var held: [CVPixelBuffer] = []
        for _ in 0..<12 { held.append(try renderer.render(color(.red))) }
        XCTAssertThrowsError(try renderer.render(color(.red)))
        held.removeAll()
        XCTAssertNoThrow(try renderer.render(color(.red)))
    }
    func testSampleUsesFreshHostTimeAndFrameDuration() throws {
        let frame = try VideoRenderer().slate()
        let first = try CameraVideo.sample(frame, at: CMTime(value: 100, timescale: 30))
        let second = try CameraVideo.sample(frame, at: CMTime(value: 101, timescale: 30))
        XCTAssertEqual(second.presentationTimeStamp - first.presentationTimeStamp, CameraVideo.frameDuration)
        XCTAssertEqual(second.duration, CameraVideo.frameDuration)
        XCTAssertTrue(first.imageBuffer === second.imageBuffer)
    }

    func testResumeDissolvesIntoCurrentLiveFrameAndFinishesWithoutRetainingTheFreeze() throws {
        let renderer = try VideoRenderer()
        let red = try renderer.render(color(.red)), blue = try renderer.render(color(.blue)), green = try renderer.render(color(.green))
        var transition = try ResumeTransition(renderer: renderer)
        transition.start(from: red, at: 10)
        XCTAssertTrue(try transition.apply(to: blue, at: 10, renderer: renderer) === red)
        let first = pixel(try transition.apply(to: blue, at: 10.05, renderer: renderer))
        let middle = pixel(try transition.apply(to: blue, at: 10.125, renderer: renderer))
        let last = pixel(try transition.apply(to: blue, at: 10.2, renderer: renderer))
        XCTAssertGreaterThan(first[2], middle[2]); XCTAssertGreaterThan(middle[2], last[2])
        XCTAssertLessThan(first[0], middle[0]); XCTAssertLessThan(middle[0], last[0])
        let updated = pixel(try transition.apply(to: green, at: 10.2, renderer: renderer))
        XCTAssertGreaterThan(updated[1], 200); XCTAssertLessThan(updated[0], 5, "The transition must use the newest live frame")
        XCTAssertTrue(try transition.apply(to: green, at: 10.25, renderer: renderer) === green)
        XCTAssertTrue(try transition.apply(to: blue, at: 11, renderer: renderer) === blue)
    }

    func testPausingDuringResumeCanHoldAndResumeTheExactBlendedFrame() throws {
        let renderer = try VideoRenderer()
        let red = try renderer.render(color(.red)), blue = try renderer.render(color(.blue))
        var transition = try ResumeTransition(renderer: renderer)
        transition.start(from: red, at: 0)
        let held = try transition.apply(to: blue, at: 0.1, renderer: renderer)
        transition.reset()
        transition.start(from: held, at: 5)
        XCTAssertTrue(try transition.apply(to: red, at: 5, renderer: renderer) === held)
        XCTAssertTrue(try transition.apply(to: red, at: 5.25, renderer: renderer) === red)
        transition.start(from: blue, at: 6); transition.reset()
        XCTAssertTrue(try transition.apply(to: red, at: 6.1, renderer: renderer) === red)
    }
    func testFreezeStopsPlayheadWithoutJumpOnResume() {
        var timeline = Timeline()
        timeline.advance(to: 10); timeline.advance(to: 11)
        XCTAssertEqual(timeline.position, 1)
        timeline.freeze(true); timeline.advance(to: 20); timeline.advance(to: 50)
        XCTAssertEqual(timeline.position, 1)
        timeline.freeze(false); timeline.advance(to: 60); timeline.advance(to: 61)
        XCTAssertEqual(timeline.position, 2)
        timeline.reset(); XCTAssertEqual(timeline.position, 0); XCTAssertFalse(timeline.frozen)
    }
    func testTimelineIgnoresClockMovingBackwards() {
        var timeline = Timeline(); timeline.advance(to: 20); timeline.advance(to: 19)
        XCTAssertEqual(timeline.position, 0)
    }
    func testRelayClearsStalePrivateFrame() throws {
        let renderer = try VideoRenderer(), slate = try renderer.slate()
        let privateFrame = try renderer.render(color(.red))
        var relay = FrameRelay()
        XCTAssertTrue(relay.output(at: 1, fallback: slate) === slate)
        XCTAssertTrue(relay.receive(privateFrame, at: 2))
        XCTAssertTrue(relay.output(at: 2.49, fallback: slate) === privateFrame)
        XCTAssertTrue(relay.output(at: 2.5, fallback: slate) === slate)
        relay.clear(); XCTAssertTrue(relay.output(at: 2.1, fallback: slate) === slate)
    }
    func testRelayRejectsWrongFormat() throws {
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, 16, 16, kCVPixelFormatType_32BGRA, nil, &buffer)
        var relay = FrameRelay()
        XCTAssertFalse(relay.receive(buffer!, at: 1))
    }
    func testRecordDecodeLoopAndRewind() async throws {
        let url = try await fixture(), movie = try await Movie.open(url)
        XCTAssertEqual(movie.duration, 1, accuracy: 0.04)
        let renderer = try VideoRenderer()
        let first = pixel(try renderer.render(try XCTUnwrap(movie.frame(at: 0.1, loop: true))))
        XCTAssertGreaterThan(first[2], 240); XCTAssertLessThan(first[0], 10)
        let second = pixel(try renderer.render(try XCTUnwrap(movie.frame(at: 0.8, loop: true))))
        XCTAssertGreaterThan(second[0], 240); XCTAssertLessThan(second[2], 10)
        let loop = pixel(try renderer.render(try XCTUnwrap(movie.frame(at: 1.1, loop: true))))
        XCTAssertGreaterThan(loop[2], 240)
        let end = pixel(try renderer.render(try XCTUnwrap(movie.frame(at: 4, loop: false))))
        XCTAssertGreaterThan(end[0], 240)
        let rewind = pixel(try renderer.render(try XCTUnwrap(movie.frame(at: 0, loop: false))))
        XCTAssertGreaterThan(rewind[2], 240)
        let asset = AVURLAsset(url: url)
        let audio = try await asset.loadTracks(withMediaType: .audio)
        XCTAssertTrue(audio.isEmpty)
    }
    func testRepeatedLoopsStayPlayable() async throws {
        let movie = try await Movie.open(fixture())
        for loop in 0..<30 {
            XCTAssertNotNil(try movie.frame(at: Double(loop) * movie.loopDuration + 0.1, loop: true))
            XCTAssertNotNil(try movie.frame(at: Double(loop) * movie.loopDuration + movie.loopDuration - 0.01, loop: true))
            try await Task.sleep(for: .milliseconds(15))

        }
    }
    func testEmptyRecordingFailsAndDeletesFile() async throws {
        let url = directory.appendingPathComponent("empty.mov")
        let recorder = try Recorder(url: url)
        do { _ = try await finish(recorder); XCTFail("Empty recording should fail") } catch {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }
    func testRecorderRejectsDuplicateAndBackwardsTimes() async throws {
        let recorder = try Recorder(url: directory.appendingPathComponent("monotonic.mov"))
        let buffer = try VideoRenderer().slate()
        try recorder.append(buffer, at: CMTime(value: 10, timescale: 30))
        try recorder.append(buffer, at: CMTime(value: 10, timescale: 30))
        try recorder.append(buffer, at: CMTime(value: 9, timescale: 30))
        XCTAssertEqual(recorder.frameCount, 1)
        _ = try await finish(recorder)
        XCTAssertThrowsError(try recorder.append(buffer, at: CMTime(value: 11, timescale: 30)))
    }
    func testInvalidVideoFailsClearly() async throws {
        let url = directory.appendingPathComponent("invalid.mov")
        try Data("not a movie".utf8).write(to: url)
        do { _ = try await Movie.open(url); XCTFail("Invalid movie accepted") } catch {}
    }
    func testMissingVideoFails() async {
        do { _ = try await Movie.open(directory.appendingPathComponent("missing.mov")); XCTFail("Missing movie accepted") } catch {}
    }
    func testExtensionPublishesSourceAndSinkWithSameFormat() throws {
        let provider = try CameraProvider(clientQueue: DispatchQueue(label: "test.camera"))
        XCTAssertEqual(provider.provider.devices.count, 1)
        XCTAssertEqual(provider.camera.device.streams.count, 2)
        XCTAssertEqual(provider.camera.source.stream.direction, .source)
        XCTAssertEqual(provider.camera.sink.stream.direction, .sink)
        for stream in [provider.camera.source!, provider.camera.sink!] {
            let format = stream.formats[0]
            let dimensions = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            XCTAssertEqual(dimensions.width, 1280); XCTAssertEqual(dimensions.height, 720)
            XCTAssertEqual(format.minFrameDuration, CameraVideo.frameDuration)
            let invalid = CMIOExtensionStreamProperties(dictionary: [:]); invalid.activeFormatIndex = 1
            XCTAssertThrowsError(try stream.setStreamProperties(invalid))
        }
    }

    // Feed known movie pixels through the live recording lifecycle without camera permission.
    func recordFixture(_ engine: CameraEngine) {
        engine.queue.async { engine.state.mode = "live" }
        engine.record()
    }

    @MainActor
    func waitForState
(_ engine: CameraEngine, action: () -> Void, matching predicate: @escaping (CameraState) -> Bool) async throws -> CameraState {
        let ready = expectation(description: "Engine reaches expected state")
        var result: CameraState?
        engine.onState = { value in
            if result == nil, predicate(value) { result = value; ready.fulfill() }
        }
        action()
        await fulfillment(of: [ready], timeout: 5)
        engine.onState = nil
        return try XCTUnwrap(result)
    }

    @MainActor
    func testEngineFreezeResumeStopAndInvalidFileRecovery() async throws {
        let url = try await fixture(), engine = CameraEngine(camera: nil)
        _ = try await waitForState(engine, action: { engine.play(url) }, matching: { $0.mode == "video" && $0.position > 0.1 })
        let frozen = try await waitForState(engine, action: { engine.freeze() }, matching: { $0.frozen })
        let stable = expectation(description: "Frozen output remains the same buffer")
        var first: CVPixelBuffer?, count = 0
        engine.onFrame = { frame, _ in
            if let first { XCTAssertTrue(first === frame) } else { first = frame }
            count += 1
            if count == 4 { stable.fulfill() }
        }
        await fulfillment(of: [stable], timeout: 3)
        engine.onFrame = nil
        let resumed = try await waitForState(engine, action: { engine.freeze() }, matching: { !$0.frozen && $0.position > frozen.position })
        XCTAssertEqual(resumed.mode, "video")
        let invalid = try await waitForState(engine, action: { engine.play(directory.appendingPathComponent("missing.mov")) }, matching: { $0.error != nil })
        XCTAssertEqual(invalid.mode, "video", "An invalid replacement must preserve playback")
        let stopped = try await waitForState(engine, action: { engine.stop() }, matching: { $0.mode == "off" })
        XCTAssertFalse(stopped.frozen); XCTAssertFalse(stopped.connected)
    }

    @MainActor
    func testVideoRecoversWhenPreviewConsumersHoldTheBufferPool() async throws {
        let url = try await fixture(), engine = CameraEngine(camera: nil)
        let occupied = expectation(description: "A slow consumer fills the bounded pool")
        var held: [CVPixelBuffer] = []
        var state = CameraState()
        engine.onState = { state = $0 }
        engine.onFrame = { frame, _ in
            if held.count < 12 {
                held.append(frame)
                if held.count == 10 { occupied.fulfill() }
            }
        }
        engine.play(url)
        await fulfillment(of: [occupied], timeout: 5)
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertEqual(state.mode, "video"); XCTAssertNil(state.error)
        let recovered = expectation(description: "Rendering resumes after the consumer releases buffers")
        engine.onFrame = { _, _ in engine.onFrame = nil; recovered.fulfill() }
        held.removeAll()
        await fulfillment(of: [recovered], timeout: 3)
        _ = try await waitForState(engine, action: { engine.stop() }, matching: { $0.mode == "off" })
    }

    @MainActor
    func testStoppingPublishesBlackInsteadOfTheLastPrivateFrame() async throws {
        let url = try await fixture(), engine = CameraEngine(camera: nil)
        _ = try await waitForState(engine, action: { engine.play(url) }, matching: { $0.mode == "video" && $0.position > 0.1 })
        let black = expectation(description: "Stopping replaces the picture with black")
        engine.onFrame = { frame, input in
            guard input == nil, self.pixel(frame) == [0, 0, 0, 255] else { return }
            XCTAssertEqual(self.pixel(frame, x: 40, y: 40), [0, 0, 0, 255])
            XCTAssertEqual(self.pixel(frame, x: 1200, y: 680), [0, 0, 0, 255])
            black.fulfill()
        }
        _ = try await waitForState(engine, action: { engine.stop() }, matching: { $0.mode == "off" })
        await fulfillment(of: [black], timeout: 3)
        engine.onFrame = nil
    }

    @MainActor
    func testEngineRecordAndLoopUsesSavedOutput() async throws {
        let url = try await fixture(), engine = CameraEngine(camera: nil)
        engine.setBlur(.soft)
        _ = try await waitForState(engine, action: { engine.play(url) }, matching: { $0.mode == "video" && $0.position > 0.1 })
        _ = try await waitForState(engine, action: { recordFixture(engine) }, matching: { $0.recording && $0.elapsed > 0.3 })
        let loop = try await waitForState(engine, action: { engine.recordAndLoop() }, matching: {
            $0.lastRecording != nil && $0.sourceName != "clip" && $0.mode == "video" && !$0.saving
        })
        let saved = try XCTUnwrap(loop.lastRecording)
        defer { try? FileManager.default.removeItem(at: saved); try? FileManager.default.removeItem(at: LoopPlan.cacheURL(for: saved)) }
        XCTAssertTrue(loop.looping); XCTAssertFalse(loop.recording)
        XCTAssertEqual(loop.blur, .soft, "Playing a saved take preserves the live blur preference"); XCTAssertTrue(loop.recordedSource)
        let movie = try await Movie.open(saved)
        XCTAssertGreaterThan(movie.duration, 0.2)
        XCTAssertNotNil(try movie.frame(at: 0.1, loop: true))
        _ = try await waitForState(engine, action: { engine.stop() }, matching: { $0.mode == "off" })
    }

    @MainActor
    func testEngineQuitFinishesRecording() async throws {
        let url = try await fixture(), engine = CameraEngine(camera: nil)
        _ = try await waitForState(engine, action: { engine.play(url) }, matching: { $0.mode == "video" && $0.position > 0.1 })
        _ = try await waitForState(engine, action: { recordFixture(engine) }, matching: { $0.recording && $0.elapsed > 0.2 })
        var saved: URL?
        engine.onState = { if let url = $0.lastRecording { saved = url } }
        let stopped = expectation(description: "Quit waits for file finalization")
        engine.shutdown { stopped.fulfill() }
        await fulfillment(of: [stopped], timeout: 5)
        let recording = try XCTUnwrap(saved)
        defer { try? FileManager.default.removeItem(at: recording); try? FileManager.default.removeItem(at: LoopPlan.cacheURL(for: recording)) }
        let movie = try await Movie.open(recording)
        XCTAssertGreaterThan(movie.duration, 0)
    }

    @MainActor
    func testEngineStopCancelsPendingMovieLoad() async throws {
        let url = try await fixture(), engine = CameraEngine(camera: nil)
        _ = try await waitForState(engine, action: { engine.play(url); engine.stop() }, matching: { $0.mode == "off" })
        let remainsOff = expectation(description: "A stale movie load cannot restart the output")
        remainsOff.isInverted = true
        engine.onState = { if $0.mode != "off" { remainsOff.fulfill() } }
        await fulfillment(of: [remainsOff], timeout: 0.5)
        engine.onState = nil
    }

    @MainActor
    func testEngineCanResumeAfterEndOfNonLoopingMovie() async throws {
        let url = try await fixture(), engine = CameraEngine(camera: nil)
        engine.setLoop(false)
        _ = try await waitForState(engine, action: { engine.play(url) }, matching: { $0.frozen && $0.position >= $0.duration })
        let restarted = try await waitForState(engine, action: { engine.freeze() }, matching: { !$0.frozen && $0.position < $0.duration })
        XCTAssertEqual(restarted.mode, "video")
        _ = try await waitForState(engine, action: { engine.stop() }, matching: { $0.mode == "off" })
    }
    func testLoopJoinBlendsAndAdvancesIntoHead() async throws {
        let movie = try await Movie.open(fixture()), renderer = try VideoRenderer()
        let middle = movie.loopDuration - movie.loopPlan.overlap / 2
        let blended = pixel(try renderer.render(try XCTUnwrap(movie.frame(at: middle, loop: true))))
        XCTAssertGreaterThan(blended[0], 80); XCTAssertGreaterThan(blended[2], 80)
        let repeated = pixel(try renderer.render(try XCTUnwrap(movie.frame(at: middle, loop: true))))
        XCTAssertEqual(blended, repeated, "A held playhead must hold dissolve progress")
        let next = pixel(try renderer.render(try XCTUnwrap(movie.frame(at: movie.loopDuration + 0.01, loop: true))))
        XCTAssertGreaterThan(next[2], 240); XCTAssertLessThan(next[0], 10)
        XCTAssertEqual(movie.sourceTime(at: movie.loopDuration * 8 + 0.2, loop: true), movie.loopPlan.start + movie.loopPlan.overlap + 0.2, accuracy: 0.001)
    }

    func testLoopMatcherPreservesLongTakesAndMatchesMotion() {
        func sample(_ time: Double, _ value: Float) -> LoopPlan.Sample {
            LoopPlan.Sample(time: time, pixels: Array(repeating: value, count: 64 * 36))
        }
        let head = [sample(0, 0.2), sample(0.1, 0.4), sample(0.2, 0.6)]
        let tail = [sample(27, 0.6), sample(27.1, 0.4), sample(27.2, 0.2), sample(29.7, 0.2), sample(29.8, 0.4), sample(29.9, 0.6)]
        let plan = LoopPlan.choose(head: head, tail: tail, duration: 30)
        XCTAssertEqual(plan?.start, 0); XCTAssertEqual(plan?.end ?? 0, 29.9, accuracy: 0.001)
        XCTAssertGreaterThan(plan?.duration ?? 0, 29)
    }

    func testSavedLibraryFindsOnlyNonemptyMoviesAndSurvivesRescan() throws {
        let saved = directory.appendingPathComponent("take.mov")
        try Data([1, 2, 3]).write(to: saved)
        try Data().write(to: directory.appendingPathComponent("empty.mov"))
        try Data([1]).write(to: directory.appendingPathComponent(".pending.mov"))
        try Data([1]).write(to: directory.appendingPathComponent("notes.txt"))
        XCTAssertEqual(RecordedLoops.recordings(in: directory), [saved])
        XCTAssertEqual(RecordedLoops.recordings(in: directory), [saved])
        XCTAssertFalse(RecordedLoops.contains(saved))
        XCTAssertTrue(RecordedLoops.contains(RecordedLoops.directory.appendingPathComponent("take.mov")))
    }

    @MainActor
    func testRecordingPlaybackIsRejected() async throws {
        let engine = CameraEngine(camera: nil), url = try await fixture()
        _ = try await waitForState(engine, action: { engine.play(url) }, matching: { $0.mode == "video" })
        let rejected = try await waitForState(engine, action: { engine.record() }, matching: { $0.error != nil })
        XCTAssertFalse(rejected.recording); XCTAssertFalse(rejected.saving)
        XCTAssertTrue(rejected.error?.contains("Go live") == true)
        _ = try await waitForState(engine, action: { engine.stop() }, matching: { $0.mode == "off" })
    }

    @MainActor
    func testDisableWinsOverFinishAndLoop() async throws {
        let engine = CameraEngine(camera: nil), url = try await fixture()
        _ = try await waitForState(engine, action: { engine.play(url) }, matching: { $0.mode == "video" })
        _ = try await waitForState(engine, action: { recordFixture(engine) }, matching: { $0.recording && $0.elapsed > 0.2 })
        let saved = try await waitForState(engine, action: { engine.recordAndLoop(); engine.stop() }, matching: { $0.mode == "off" && !$0.saving && $0.lastRecording != nil })
        let recording = try XCTUnwrap(saved.lastRecording)
        defer { try? FileManager.default.removeItem(at: recording); try? FileManager.default.removeItem(at: LoopPlan.cacheURL(for: recording)) }
        let remainsOff = expectation(description: "Finalized recording cannot restart disabled output"); remainsOff.isInverted = true
        engine.onState = { if $0.mode != "off" || $0.preparing { remainsOff.fulfill() } }
        await fulfillment(of: [remainsOff], timeout: 0.5)
        engine.onState = nil
    }

    @MainActor
    func testValidSourceSwitchFinishesRecording() async throws {
        let engine = CameraEngine(camera: nil), url = try await fixture()
        let other = directory.appendingPathComponent("other.mov"); try FileManager.default.copyItem(at: url, to: other)
        _ = try await waitForState(engine, action: { engine.play(url) }, matching: { $0.mode == "video" })
        _ = try await waitForState(engine, action: { recordFixture(engine) }, matching: { $0.recording && $0.elapsed > 0.2 })
        let saved = try await waitForState(engine, action: { engine.play(other) }, matching: { $0.sourceURL == other && !$0.recording && !$0.saving && $0.lastRecording != nil })
        let recording = try XCTUnwrap(saved.lastRecording)
        defer { try? FileManager.default.removeItem(at: recording) }
        _ = try await waitForState(engine, action: { engine.stop() }, matching: { $0.mode == "off" })
    }

    @MainActor
    func testTurningRepeatOffAfterSeveralLapsFinishesCurrentLap() async throws {
        let engine = CameraEngine(camera: nil), url = try await fixture()
        _ = try await waitForState(engine, action: { engine.play(url) }, matching: { $0.mode == "video" })
        try await Task.sleep(for: .milliseconds(2850))
        let state = try await waitForState(engine, action: { engine.setLoop(false) }, matching: { !$0.looping })
        XCTAssertFalse(state.frozen); XCTAssertLessThan(state.position, state.duration)
        _ = try await waitForState(engine, action: {}, matching: { $0.frozen && $0.position >= $0.duration })
        let restarted = try await waitForState(engine, action: { engine.setLoop(true) }, matching: { $0.looping && !$0.frozen })
        XCTAssertEqual(restarted.mode, "video")
        _ = try await waitForState(engine, action: { engine.stop() }, matching: { $0.mode == "off" })
    }
    @MainActor
    func testFinishAndLoopSupersedesAnAlreadyPreparingMovie() async throws {
        let engine = CameraEngine(camera: nil), url = try await fixture()
        let other = directory.appendingPathComponent("other.mov"); try FileManager.default.copyItem(at: url, to: other)
        _ = try await waitForState(engine, action: { engine.play(url) }, matching: { $0.mode == "video" })
        _ = try await waitForState(engine, action: { recordFixture(engine) }, matching: { $0.recording && $0.elapsed > 0.2 })
        let final = try await waitForState(engine, action: { engine.play(other); engine.recordAndLoop() }, matching: { $0.recordedSource && !$0.preparing && !$0.saving })
        let saved = try XCTUnwrap(final.lastRecording)
        defer { try? FileManager.default.removeItem(at: saved); try? FileManager.default.removeItem(at: LoopPlan.cacheURL(for: saved)) }
        XCTAssertEqual(final.sourceURL, saved)
        let overridden = expectation(description: "Superseded movie never takes over"); overridden.isInverted = true
        engine.onState = { if $0.sourceURL == other { overridden.fulfill() } }
        await fulfillment(of: [overridden], timeout: 0.5)
        engine.onState = nil
        _ = try await waitForState(engine, action: { engine.stop() }, matching: { $0.mode == "off" })
    }

    @MainActor
    func testFailedSavedTakeDoesNotEnableRepeatOnCurrentVideo() async throws {
        let engine = CameraEngine(camera: nil), url = try await fixture()
        _ = try await waitForState(engine, action: { engine.play(url, loop: false) }, matching: { $0.frozen })
        let failed = try await waitForState(engine, action: { engine.play(directory.appendingPathComponent("missing.mov"), loop: true) }, matching: { $0.error != nil })
        XCTAssertFalse(failed.looping); XCTAssertTrue(failed.frozen); XCTAssertEqual(failed.sourceURL, url)
        _ = try await waitForState(engine, action: { engine.stop() }, matching: { $0.mode == "off" })
    }

    func testAnalysisHandlesLowerFrameRatesAndCachesThePlan() async throws {
        for rate: Int32 in [15, 24] {
            let url = try await fixture(frameRate: rate, frames: Int(rate) * 3)
            let movie = try await Movie.open(url)
            XCTAssertGreaterThan(movie.loopDuration, movie.duration * 0.7)
            XCTAssertLessThanOrEqual(movie.loopPlan.end, movie.duration)
            XCTAssertNotNil(try movie.frame(at: movie.loopDuration - 0.1, loop: true))
            let cached = try await Movie.open(url)
            XCTAssertEqual(cached.loopPlan.start, movie.loopPlan.start)
            XCTAssertEqual(cached.loopPlan.end, movie.loopPlan.end)
            try FileManager.default.removeItem(at: url)
            try FileManager.default.removeItem(at: LoopPlan.cacheURL(for: url))
        }
    }

    func testCancelledAnalysisDoesNotPublishACache() async throws {
        let url = try await fixture(frames: 90)
        let task = Task { try Task.checkCancellation(); return try await Movie.open(url) }
        task.cancel()
        do { _ = try await task.value; XCTFail("Cancelled movie analysis completed") } catch is CancellationError {} catch { XCTFail("Unexpected error: \(error)") }
        XCTAssertFalse(FileManager.default.fileExists(atPath: LoopPlan.cacheURL(for: url).path))
    }
}
