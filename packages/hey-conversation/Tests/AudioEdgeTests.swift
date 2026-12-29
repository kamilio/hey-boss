import XCTest
import AVFoundation
import Darwin
@testable import HeyConversation

final class AudioEdgeTests: XCTestCase {
    func testAcknowledgedCaptureDoesNotRetainConsumedStorage() throws {
        func footprint() throws -> UInt64 {
            var info = task_vm_info_data_t()
            var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
            let result = withUnsafeMutablePointer(to: &info) { pointer in
                pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                    task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
                }
            }
            guard result == KERN_SUCCESS else { throw NSError(domain: NSMachErrorDomain, code: Int(result)) }
            return info.phys_footprint
        }

        let microphone = MicrophoneBuffer()
        let packetBytes = 32768, queuedPackets = 112, cycles = 10000
        for index in 0..<queuedPackets {
            microphone.append(Data(repeating: UInt8(truncatingIfNeeded: index), count: packetBytes))
        }
        let before = try footprint()
        for index in 0..<cycles {
            try autoreleasepool {
                let packet = try microphone.take(maxBytes: packetBytes)
                XCTAssertEqual(packet.0, Data(repeating: UInt8(truncatingIfNeeded: index), count: packetBytes))
                XCTAssertEqual(packet.1, index + 1)
                let retry = try microphone.take(maxBytes: 2)
                XCTAssertEqual(retry.0, packet.0, "A smaller retry allowance must preserve the pending packet.")
                XCTAssertEqual(retry.1, packet.1)
                try microphone.acknowledge(packet.1)
                microphone.append(Data(repeating: UInt8(truncatingIfNeeded: index + queuedPackets), count: packetBytes))
            }
        }
        let after = try footprint()
        let growth = after > before ? after - before : 0
        XCTAssertEqual(microphone.queuedBytes, queuedPackets * packetBytes)
        XCTAssertLessThan(growth, 64 * 1024 * 1024,
                          "Acknowledged PCM must release consumed storage while the logical backlog stays fixed.")
        print("Capture storage after \(cycles) acknowledged packets: footprint grew \(growth) bytes.")
    }

    @VoiceAudioActor func testControlOnlyVolumeUpdatesApplyToBufferedPlayback() async throws {
        let audio = VoiceAudio()
        defer { audio.stop() }
        try await audio.start()
        var deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while audio.microphone.queuedBytes == 0, ContinuousClock.now < deadline {
            _ = try? audio.recoverIfNeeded()
            try await Task.sleep(for: .milliseconds(50))
        }
        guard audio.microphone.queuedBytes > 0 else { XCTFail("Audio must be active before testing buffered volume changes."); return }
        let player = try XCTUnwrap(Mirror(reflecting: audio).children.first { $0.label == "player" }?.value as? AVAudioPlayerNode)
        let primer = Data(repeating: 0, count: 4800).base64EncodedString()
        try audio.playback(["generation": 1, "offset": 0, "rate": 24000.0, "pcm": primer, "volume": NSNumber(value: 1)])
        deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while audio.played < 2400, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(25)) }
        guard audio.played == 2400 else { XCTFail("The primer must finish playing before testing buffered volume changes."); return }
        let reserve = Data(repeating: 0, count: 36000).base64EncodedString()
        try audio.playback(["generation": 1, "offset": 2400, "rate": 24000.0, "pcm": reserve, "volume": NSNumber(value: 0.48)])
        XCTAssertEqual(player.volume, 0.48, accuracy: 0.001, "Fractional JSON volume must apply to PCM packets.")
        XCTAssertTrue(player.isPlaying, "The playback reserve must be active before testing gain changes.")
        XCTAssertEqual(audio.received, 20400)
        XCTAssertEqual(audio.played, 2400)

        // A full playback reserve can leave volume controls as the only new output.
        try audio.playback(["generation": 1, "volume": NSNumber(value: 1)])
        XCTAssertEqual(player.volume, 1, accuracy: 0.001)
        try audio.playback(["generation": 1, "volume": NSNumber(value: 0.48)])
        XCTAssertEqual(player.volume, 0.48, accuracy: 0.001, "Speech onset must soften audio already queued on the phone.")
        try audio.playback(["generation": 1, "pcm": "", "volume": NSNumber(value: 0.22)])
        XCTAssertEqual(player.volume, 0.22, accuracy: 0.001)
        try audio.playback(["generation": 1, "volume": NSNumber(value: 1)])
        XCTAssertEqual(player.volume, 1, accuracy: 0.001, "Restoring volume must not wait for another PCM packet.")
        XCTAssertTrue(player.isPlaying)
        XCTAssertEqual(audio.received, 20400, "Gain changes must preserve buffered audio.")
        XCTAssertEqual(audio.played, 2400, "Gain changes must not acknowledge unheard audio.")
    }

    func testLateMicrophoneReceiptAfterMuteCannotDiscardNewCapture() throws {
        let microphone = MicrophoneBuffer()
        microphone.append(Data(repeating: 1, count: 4096))
        let beforeMute = try microphone.take()
        microphone.append(Data(repeating: 2, count: 512))
        microphone.mute(true)
        microphone.append(Data(repeating: 3, count: 512))
        microphone.mute(false)
        let fresh = Data(repeating: 4, count: 768)
        microphone.append(fresh)
        let afterMute = try microphone.take()
        XCTAssertGreaterThan(afterMute.1, beforeMute.1)
        XCTAssertEqual(afterMute.0, fresh, "Unmuting must not replay capture from before or during mute.")

        try microphone.acknowledge(beforeMute.1)
        let retry = try microphone.take()
        XCTAssertEqual(retry.0, fresh, "A late receipt for discarded capture must not acknowledge new audio.")
        XCTAssertEqual(retry.1, afterMute.1)
        let subsequent = Data(repeating: 5, count: 1024)
        microphone.append(subsequent)
        try microphone.acknowledge(afterMute.1)
        let next = try microphone.take()
        XCTAssertEqual(next.0, subsequent)
        XCTAssertGreaterThan(next.1, afterMute.1)
    }

    func testCaptureLimitIncludesUnacknowledgedAudioAndReleasesConfirmedBytes() throws {
        let microphone = MicrophoneBuffer()
        // 120 seconds of 16 kHz, mono, signed 16-bit PCM.
        let capacity = 120 * 16000 * 2
        microphone.append(Data(repeating: 1, count: capacity))
        let inFlight = try microphone.take(maxBytes: 32768)
        XCTAssertEqual(inFlight.0.count, 32768)
        XCTAssertEqual(microphone.queuedBytes + inFlight.0.count, capacity)
        XCTAssertEqual(try microphone.take().0, inFlight.0)

        try microphone.acknowledge(inFlight.1)
        microphone.append(Data(repeating: 2, count: inFlight.0.count))
        let next = try microphone.take(maxBytes: 32768)
        XCTAssertEqual(next.0.count, 32768, "Confirmed input must release space for new capture.")
        XCTAssertEqual(microphone.queuedBytes + next.0.count, capacity)
        microphone.append(Data(repeating: 3, count: 2))
        XCTAssertThrowsError(try microphone.take(), "One additional PCM sample exceeds the total retained capture limit.")
    }

    @VoiceAudioActor func testGenerationAndPauseDiscardCallbacksWithoutAcknowledgingUnheardAudio() async throws {
        let audio = VoiceAudio()
        defer { audio.stop() }
        try await audio.start()
        var deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while audio.microphone.queuedBytes == 0, ContinuousClock.now < deadline {
            _ = try? audio.recoverIfNeeded()
            try await Task.sleep(for: .milliseconds(50))
        }
        guard audio.microphone.queuedBytes > 0 else { XCTFail("Audio must be active before testing discarded callbacks."); return }
        let brief = Data(repeating: 0, count: 4800).base64EncodedString()
        let reserve = Data(repeating: 0, count: 36000).base64EncodedString()
        try audio.playback(["generation": 1, "offset": 0, "rate": 24000.0, "pcm": brief])
        deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while audio.played < 2400, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(25)) }
        guard audio.played == 2400 else { XCTFail("The primer must finish playing before testing cancellation."); return }

        try audio.playback(["generation": 1, "offset": 2400, "rate": 24000.0, "pcm": reserve])
        try audio.playback(["generation": 2])
        XCTAssertEqual(audio.received, 0)
        XCTAssertEqual(audio.played, 0)
        try await Task.sleep(for: .milliseconds(850))
        XCTAssertEqual(audio.played, 0, "Completion from the discarded generation must not acknowledge the new reply.")
        try audio.playback(["generation": 2, "offset": 0, "rate": 24000.0, "pcm": brief])
        deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while audio.played < 2400, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(25)) }
        guard audio.played == 2400 else { XCTFail("The replacement generation must play normally."); return }

        try audio.playback(["generation": 2, "offset": 2400, "rate": 24000.0, "pcm": reserve])
        try audio.playback(["generation": 2, "paused": true])
        try audio.playback(["generation": 2, "paused": true])
        XCTAssertEqual(audio.received, 2400)
        try await Task.sleep(for: .milliseconds(850))
        XCTAssertEqual(audio.played, 2400, "Paused, discarded output must not count as heard audio.")
        try audio.playback(["generation": 2, "offset": 2400, "rate": 24000.0, "pcm": brief])
        deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while audio.played < 4800, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertEqual(audio.played, 4800, "Playback must resume from the last heard frame.")
        XCTAssertEqual(audio.received, 4800)
    }
}
