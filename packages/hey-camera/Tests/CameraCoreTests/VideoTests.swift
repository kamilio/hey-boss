import AVFoundation
import CameraCore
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
    override func tearDownWithError() throws { try FileManager.default.removeItem(at: directory) }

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
    func fixture() async throws -> URL {
        let renderer = try VideoRenderer()
        let red = try renderer.render(color(.red)), blue = try renderer.render(color(.blue))
        let recorder = try Recorder(url: directory.appendingPathComponent("clip.mov"))
        for index in 0..<30 {
            let count = recorder.frameCount
            for _ in 0..<100 {
                try recorder.append(index < 15 ? red : blue, at: CMTime(value: Int64(index), timescale: 30))
                if recorder.frameCount > count { break }
                try await Task.sleep(for: .milliseconds(3))
            }
            XCTAssertEqual(recorder.frameCount, count + 1)
        }
        return try await finish(recorder)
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
            XCTAssertNotNil(try movie.frame(at: Double(loop) + 0.1, loop: true))
            XCTAssertNotNil(try movie.frame(at: Double(loop) + 0.9, loop: true))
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

    @MainActor
    func waitForState(_ engine: CameraEngine, action: () -> Void, matching predicate: @escaping (CameraState) -> Bool) async throws -> CameraState {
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
        _ = try await waitForState(engine, action: { engine.record() }, matching: { $0.recording && $0.elapsed > 0.3 })
        let loop = try await waitForState(engine, action: { engine.recordAndLoop() }, matching: {
            $0.lastRecording != nil && $0.sourceName != "clip" && $0.mode == "video" && !$0.saving
        })
        let saved = try XCTUnwrap(loop.lastRecording)
        defer { try? FileManager.default.removeItem(at: saved) }
        XCTAssertTrue(loop.looping); XCTAssertFalse(loop.recording)
        XCTAssertEqual(loop.blur, .off, "A recording already contains the chosen blur")
        let movie = try await Movie.open(saved)
        XCTAssertGreaterThan(movie.duration, 0.2)
        XCTAssertNotNil(try movie.frame(at: 0.1, loop: true))
        _ = try await waitForState(engine, action: { engine.stop() }, matching: { $0.mode == "off" })
    }

    @MainActor
    func testEngineQuitFinishesRecording() async throws {
        let url = try await fixture(), engine = CameraEngine(camera: nil)
        _ = try await waitForState(engine, action: { engine.play(url) }, matching: { $0.mode == "video" && $0.position > 0.1 })
        _ = try await waitForState(engine, action: { engine.record() }, matching: { $0.recording && $0.elapsed > 0.2 })
        var saved: URL?
        engine.onState = { if let url = $0.lastRecording { saved = url } }
        let stopped = expectation(description: "Quit waits for file finalization")
        engine.shutdown { stopped.fulfill() }
        await fulfillment(of: [stopped], timeout: 5)
        let recording = try XCTUnwrap(saved)
        defer { try? FileManager.default.removeItem(at: recording) }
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
}
