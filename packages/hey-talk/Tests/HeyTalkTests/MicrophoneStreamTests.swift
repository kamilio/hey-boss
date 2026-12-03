import XCTest
import AVFoundation
@testable import HeyTalk

final class MicrophoneStreamTests: XCTestCase {
    private final class Session: AVCaptureSession {
        var stops = 0
        var active = false
        override var isRunning: Bool { active }
        override func startRunning() { active = true }
        override func stopRunning() { stops += 1; active = false }
    }

    private func stream(_ session: AVCaptureSession, output: AVCaptureAudioDataOutput = AVCaptureAudioDataOutput(),
                        interrupted: @escaping (String) -> Void = { _ in }) -> SystemMicrophoneStream {
        SystemMicrophoneStream(session: session, output: output, queue: DispatchQueue(label: "microphone-test"),
                               receive: { _ in }, interrupted: interrupted)
    }

    func testStopThenDeinitDoesNotStopDuringRouteReconfiguration() throws {
        let session = Session(), output = AVCaptureAudioDataOutput()
        var interruptions = 0
        var microphone: SystemMicrophoneStream? = stream(session, output: output) { _ in interruptions += 1 }
        weak let released = microphone
        try microphone?.start()
        XCTAssertNotNil(output.sampleBufferDelegate)
        NotificationCenter.default.post(name: AVCaptureSession.wasInterruptedNotification, object: session)
        XCTAssertEqual(interruptions, 1)

        microphone?.stop()
        XCTAssertEqual(session.stops, 1)
        XCTAssertNil(output.sampleBufferDelegate)
        // In the crash, macOS began reconfiguring after the first stop and
        // closeStream() released the stream while that configuration was open.
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        microphone?.stop()
        XCTAssertThrowsError(try microphone?.start())
        microphone = nil
        XCTAssertNil(released)
        XCTAssertEqual(session.stops, 1, "Repeated cleanup must not call AVFoundation again")
        NotificationCenter.default.post(name: AVCaptureSession.wasInterruptedNotification, object: session)
        XCTAssertEqual(interruptions, 1, "Cleanup must remove the interruption observers")
    }

    func testDeinitWithoutExplicitStopStillClosesSession() throws {
        let session = Session()
        var microphone: SystemMicrophoneStream? = stream(session)
        try microphone?.start()
        microphone = nil
        XCTAssertEqual(session.stops, 1)
        XCTAssertFalse(session.isRunning)
    }
}
