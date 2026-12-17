import Foundation
import XCTest
@testable import HeyCamera

final class CameraUseTests: XCTestCase {
    func event(_ timestamp: UInt64, source: String = CameraUseMonitor.sourceID, method: String = "add", process: String = "com.obsproject.obs-studio.mac-camera-extension") throws -> Data {
        var data = try JSONSerialization.data(withJSONObject: [
            "subsystem": "com.apple.cmio", "processImagePath": "/Library/SystemExtensions/\(process)",
            "eventMessage": "CMIOExtensionProvider.m:1302:-[CMIOExtensionStream _clientQueue_\(method)StreamingClient:] <CMIOExtensionStream: name OBS Camera Extension Stream Source, ID \(source)>, adding streaming client with <private> pid",
            "machTimestamp": timestamp
        ])
        data.append(10); return data
    }
    func testOnlyOBSSourceStartsTrigger() throws {
        let monitor = CameraUseMonitor(); var starts: [UInt64] = []
        monitor.onStart = { starts.append($0) }
        monitor.receive(Data("Filtering the log data\nnot JSON\n".utf8))
        monitor.receive(try event(1, source: "A3F16177-7044-4DD8-B900-72E2419F7A9A"))
        monitor.receive(try event(2, method: "remove"))
        monitor.receive(try event(3, process: "another-camera"))
        monitor.receive(try event(4))
        XCTAssertEqual(starts, [4])
    }
    func testChunkedDuplicateAndOlderEvents() throws {
        let monitor = CameraUseMonitor(); var starts: [UInt64] = []
        monitor.onStart = { starts.append($0) }
        let first = try event(100)
        monitor.receive(first.prefix(17)); XCTAssertTrue(starts.isEmpty)
        monitor.receive(first.dropFirst(17) + (try event(100)) + (try event(99)) + (try event(101)))
        XCTAssertEqual(starts, [100, 101])
    }
    func testMalformedLongLineRecovers() throws {
        let monitor = CameraUseMonitor(); var starts: [UInt64] = []
        monitor.onStart = { starts.append($0) }
        monitor.receive(Data(repeating: 65, count: 70_000))
        monitor.receive(try event(1))
        XCTAssertEqual(starts, [1])
    }
    func testDisableRejectsAnEarlierStartEventEvenWhenDeliveredLater() async {
        let engine = CameraEngine(camera: nil)
        let event = mach_continuous_time()
        engine.stop()
        engine.live(deviceID: "invalid-device-must-not-be-opened", triggeredAt: event)
        await withCheckedContinuation { continuation in
            engine.queue.async {
                XCTAssertEqual(engine.state.mode, "off")
                XCTAssertNil(engine.state.error)
                continuation.resume()
            }
        }
    }
    func testAutomaticStartLeavesFrozenLoopAndPreparationAlone() async {
        let engine = CameraEngine(camera: nil)
        await withCheckedContinuation { continuation in
            engine.queue.async { engine.state.mode = "video"; engine.state.frozen = true; continuation.resume() }
        }
        engine.live(deviceID: "invalid-device-must-not-be-opened", triggeredAt: mach_continuous_time())
        await withCheckedContinuation { continuation in
            engine.queue.async {
                XCTAssertEqual(engine.state.mode, "video"); XCTAssertTrue(engine.state.frozen)
                XCTAssertNil(engine.state.error)
                engine.state.mode = "off"; engine.state.preparing = true
                continuation.resume()
            }
        }
        engine.live(deviceID: "invalid-device-must-not-be-opened", triggeredAt: mach_continuous_time())
        await withCheckedContinuation { continuation in
            engine.queue.async {
                XCTAssertTrue(engine.state.preparing); XCTAssertNil(engine.state.error)
                continuation.resume()
            }
        }
    }
}
