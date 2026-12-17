import Foundation
import XCTest
@testable import HeyCamera

final class CameraUseTests: XCTestCase {
    func event(_ timestamp: UInt64, source: String = CameraUseMonitor.sourceID, method: String = "add", process: String = "com.obsproject.obs-studio.mac-camera-extension") throws -> Data {
        var data = try JSONSerialization.data(withJSONObject: [
            "subsystem": "com.apple.cmio", "processImagePath": "/Library/SystemExtensions/\(process)",
            "eventMessage": "CMIOExtensionProvider.m:1302:-[CMIOExtensionStream _clientQueue_\(method)StreamingClient:] <CMIOExtensionStream: name OBS Camera Extension Stream Source, ID \(source)>, adding streaming client with <private> pid",
            "machTimestamp": timestamp, "threadID": 7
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
    func stopped(_ timestamp: UInt64, thread: UInt64 = 7) throws -> Data {
        var data = try JSONSerialization.data(withJSONObject: [
            "subsystem": "com.apple.cmio", "processImagePath": "/Library/SystemExtensions/com.obsproject.obs-studio.mac-camera-extension",
            "eventMessage": "CMIOExtensionProvider.m:3652:-[CMIOExtensionProvider stopStreamForClientID:streamID:reply:]_block_invoke <CMIOExtensionProvider>, stop streaming for client <private>",
            "machTimestamp": timestamp, "threadID": thread
        ])
        data.append(10); return data
    }
    @MainActor func testStopsOnlyAfterBothReadersStop() async throws {
        let monitor = CameraUseMonitor()
        var stops: [UInt64] = []
        monitor.onStop = { stops.append($0) }
        monitor.receive(try event(1) + event(2))
        monitor.receive(try event(3, method: "remove"))
        // Actual CoreMediaIO logs confirm StopStream only after the LAST reader.
        monitor.receive(try event(4, source: "A3F16177-7044-4DD8-B900-72E2419F7A9A", method: "remove"))
        try await Task.sleep(for: .seconds(1))
        XCTAssertTrue(stops.isEmpty)
        monitor.receive(try event(5, method: "remove") + stopped(6))
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(stops, [6])
    }
    @MainActor func testCleanupAndSinkStopDoNotTurnOffAReader() async throws {
        let monitor = CameraUseMonitor()
        var stops = 0; monitor.onStop = { _ in stops += 1 }
        monitor.receive(try event(1))
        monitor.receive(try event(2, method: "remove"))
        monitor.receive(try event(3, source: "A3F16177-7044-4DD8-B900-72E2419F7A9A", method: "remove") + stopped(4))
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(stops, 0)
        monitor.receive(try event(5, method: "remove") + stopped(6))
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(stops, 1)
    }
    @MainActor func testQuickReconnectAndMonitorShutdownCancelPendingDisable() async throws {
        let monitor = CameraUseMonitor()
        var stops = 0; monitor.onStop = { _ in stops += 1 }
        monitor.receive(try event(1) + event(2, method: "remove") + stopped(3))
        monitor.receive(try event(4))
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(stops, 0)
        monitor.receive(try event(5, method: "remove") + stopped(6))
        monitor.stop()
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(stops, 0)
    }
    @MainActor func testOtherThreadRemovalNeverDisables() async throws {
        let monitor = CameraUseMonitor()
        var stops = 0; monitor.onStop = { _ in stops += 1 }
        monitor.receive(try event(1) + event(2, method: "remove") + stopped(3, thread: 8))
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(stops, 0)
    }
    func testDelayedAutomaticStopDoesNotOverrideNewerManualCommand() async {
        let engine = CameraEngine(camera: nil)
        let event = mach_continuous_time()
        engine.stop()
        await withCheckedContinuation { continuation in
            engine.queue.async { engine.state.mode = "live"; continuation.resume() }
        }
        engine.stop(triggeredAt: event)
        await withCheckedContinuation { continuation in
            engine.queue.async {
                XCTAssertEqual(engine.state.mode, "live")
                continuation.resume()
            }
        }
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
