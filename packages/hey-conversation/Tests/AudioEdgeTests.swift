import XCTest
import AVFoundation
import SwiftUI
import Darwin
@testable import HeyConversation

final class AudioEdgeTests: XCTestCase {
    func testQuietFallbackRequiresAcknowledgedContinuousMicSilence() throws {
        let mic = MicrophoneBuffer()
        func capture(_ sample: Int16, _ count: Int) throws {
            Array(repeating: sample, count: count).withUnsafeBufferPointer { mic.capture($0) }
            while mic.queuedBytes > 0 {
                let packet = try mic.take()
                XCTAssertFalse(mic.acknowledgedQuiet)
                try mic.acknowledge(packet.1)
            }
        }
        try capture(0, 56_000)
        XCTAssertFalse(mic.acknowledgedQuiet, "Leave the full thinking pause intact")
        try capture(500, 320)
        try capture(8, 59_999)
        XCTAssertFalse(mic.acknowledgedQuiet)
        try capture(8, 1)
        XCTAssertTrue(mic.acknowledgedQuiet)
        mic.mute(true); mic.mute(false)
        XCTAssertFalse(mic.acknowledgedQuiet)
    }

    @VoiceAudioActor func testRunningEngineWithMissingMicCallbacksRecovers() async throws {
        let audio = VoiceAudio()
        defer { audio.stop() }
        try await audio.start()
        let engine = try XCTUnwrap(Mirror(reflecting: audio).children.first { $0.label == "engine" }?.value as? AVAudioEngine)
        engine.inputNode.removeTap(onBus: 0)
        try await Task.sleep(for: .milliseconds(1300))
        XCTAssertTrue(engine.isRunning)
        XCTAssertTrue(try audio.recoverIfNeeded())
        let before = audio.microphone.queuedBytes
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertGreaterThan(audio.microphone.queuedBytes, before)
        XCTAssertFalse(try audio.recoverIfNeeded())
    }

    @MainActor func testPlaybackStatusEndsWhenLocalBuffersFinishOrArePaused() async throws {
        var playing = false
        let audio = await VoiceAudio { playing = $0 }
        do {
            try await audio.start()
            var deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while audio.microphone.queuedBytes == 0, ContinuousClock.now < deadline {
                _ = try await audio.recoverIfNeeded()
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertGreaterThan(audio.microphone.queuedBytes, 0)
            let pcm = Data(repeating: 0, count: 24000).base64EncodedString()
            try await audio.playback(["generation": 1, "offset": 0, "rate": 24000.0, "pcm": pcm])
            deadline = ContinuousClock.now.advanced(by: .seconds(1))
            while !playing, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
            XCTAssertTrue(playing, "Speaking begins when local output is scheduled and the player is running.")
            deadline = ContinuousClock.now.advanced(by: .seconds(2))
            while playing, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
            XCTAssertFalse(playing, "A drained local queue must stop showing Speaking without another server response.")
            let position = await audio.position
            XCTAssertEqual(position.played, 12000)
            try await audio.playback(["generation": 1, "offset": 12000, "rate": 24000.0, "pcm": pcm])
            try await audio.playback(["generation": 1, "paused": true])
            try await Task.sleep(for: .milliseconds(20))
            XCTAssertFalse(playing, "Discarded reply buffers must clear local playback status.")
        } catch {
            await audio.stop(); throw error
        }
        await audio.stop()
    }

    func testDuplexCapturePreservesUserSpeechAndRenderedReferenceAcrossRetries() throws {
        let microphone = MicrophoneBuffer()
        [Int16(100), -200].withUnsafeBufferPointer { microphone.bufferPlayback($0) }
        [Int16(10), -20, 30].withUnsafeBufferPointer { microphone.capture($0) }
        let expected = [Int16(10), 100, -20, -200, 30, 0].withUnsafeBytes { Data($0) }
        let first = try microphone.take(maxBytes: 7)
        XCTAssertEqual(first.0, expected.prefix(4), "Packets must contain complete mic/reference pairs.")
        XCTAssertEqual(try microphone.take(maxBytes: 32768).0, first.0)
        try microphone.acknowledge(first.1)
        let rest = try microphone.take()
        XCTAssertEqual(rest.0, expected.dropFirst(4))
        try microphone.acknowledge(rest.1)
        [Int16(40)].withUnsafeBufferPointer { microphone.capture($0) }
        XCTAssertEqual(try microphone.take().0, [Int16(40), 0].withUnsafeBytes { Data($0) },
                       "Consumed playback must not suppress subsequent user speech.")
    }

    func testHeadphonesMuteAndRouteRecoveryDiscardStalePlaybackReferences() throws {
        let microphone = MicrophoneBuffer()
        func render() { [Int16(100)].withUnsafeBufferPointer { microphone.bufferPlayback($0) } }
        func captured() throws -> Data {
            [Int16(10)].withUnsafeBufferPointer { microphone.capture($0) }
            let packet = try microphone.take(); try microphone.acknowledge(packet.1)
            return packet.0
        }
        let voiceOnly = [Int16(10), 0].withUnsafeBytes { Data($0) }
        render(); microphone.setHeadphones(true); render()
        XCTAssertEqual(try captured(), voiceOnly, "Headset replies must not suppress quiet interruptions.")
        microphone.setHeadphones(false); render()
        XCTAssertEqual(try captured(), [Int16(10), 100].withUnsafeBytes { Data($0) })
        render(); microphone.mute(true); render(); microphone.mute(false)
        XCTAssertEqual(try captured(), voiceOnly)
        render(); microphone.setHeadphones(false)
        XCTAssertEqual(try captured(), voiceOnly, "Rebuilding the graph must discard the old render timeline.")
        Array(repeating: Int16(100), count: 6400).withUnsafeBufferPointer { microphone.bufferPlayback($0) }
        Array(repeating: Int16(10), count: 3200).withUnsafeBufferPointer { microphone.capture($0) }
        let packet = try microphone.take(); try microphone.acknowledge(packet.1)
        XCTAssertEqual(try captured(), voiceOnly, "A capture gap must not retain more than 200 ms of render audio.")
    }

    @VoiceAudioActor func testRenderedPlaybackReachesDuplexCaptureAfterEngineRecovery() async throws {
        let audio = VoiceAudio()
        defer { audio.stop() }
        try await audio.start()
        let engine = try XCTUnwrap(Mirror(reflecting: audio).children.first { $0.label == "engine" }?.value as? AVAudioEngine)
        var deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while audio.microphone.queuedBytes == 0, ContinuousClock.now < deadline {
            _ = try audio.recoverIfNeeded()
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertGreaterThan(audio.microphone.queuedBytes, 0)
        XCTAssertTrue(engine.inputNode.isVoiceProcessingEnabled)
        XCTAssertEqual(AVAudioSession.sharedInstance().category, .playAndRecord)
        XCTAssertEqual(AVAudioSession.sharedInstance().mode, .voiceChat)
        let samples = (0..<12000).map { Int16(sin(Double($0) * 2 * .pi * 440 / 24000) * 1000) }
        let pcm = samples.withUnsafeBytes { Data($0).base64EncodedString() }
        for generation in 1...2 {
            if generation == 2 {
                engine.stop()
                XCTAssertTrue(try audio.recoverIfNeeded())
            }
            audio.microphone.mute(true); audio.microphone.mute(false)
            // Exercise the speaker reference even if the simulator host uses headphones.
            audio.microphone.setHeadphones(false)
            try audio.playback(["generation": generation, "offset": 0, "rate": 24000.0, "pcm": pcm, "volume": 0.25])
            var heardRender = false
            deadline = ContinuousClock.now.advanced(by: .seconds(3))
            while !heardRender, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(50))
                let packet = try audio.microphone.take()
                XCTAssertEqual(packet.0.count % 4, 0)
                heardRender = packet.0.withUnsafeBytes { raw in
                    stride(from: 2, to: raw.count, by: 4).contains { raw.loadUnaligned(fromByteOffset: $0, as: Int16.self) != 0 }
                }
                try audio.microphone.acknowledge(packet.1)
            }
            XCTAssertTrue(heardRender, "Actual mixer output must accompany capture, including after route recovery.")
        }
    }


    func testMicrophoneMeterUsesFreshAudioAcrossRetriesMuteAndCaptureGaps() async throws {
        let microphone = MicrophoneBuffer()
        func capture(_ value: Int16) {
            Array(repeating: Int16.max, count: 320).withUnsafeBufferPointer { microphone.bufferPlayback($0) }
            Array(repeating: value, count: 320).withUnsafeBufferPointer { microphone.capture($0) }
        }
        XCTAssertEqual(microphone.level, 0)
        capture(1024)
        XCTAssertEqual(microphone.level, 1.0 / 32, accuracy: 0.00001)
        let pending = try microphone.take()
        capture(-8192)
        XCTAssertEqual(microphone.level, 0.25, accuracy: 0.00001)
        XCTAssertEqual(try microphone.take().0, pending.0, "A network retry must not drive the live meter.")
        XCTAssertEqual(microphone.level, 0.25, accuracy: 0.00001)
        capture(0)
        XCTAssertEqual(microphone.level, 0, "Silent input must stay quiet even with loud playback references and queued audio.")
        capture(Int16.min)
        XCTAssertEqual(microphone.level, 1)
        microphone.mute(true)
        capture(8192)
        XCTAssertEqual(microphone.level, 0)
        microphone.mute(false)
        XCTAssertEqual(microphone.level, 0, "Unmuting must not reuse a stale level.")
        capture(8192)
        XCTAssertEqual(microphone.level, 0.25)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(microphone.level, 0, "A stopped audio callback must not leave a frozen loud waveform.")
    }

    @MainActor func testWaveformVisiblyScrollsWithAudioAndSettlesAfterMute() async throws {
        let microphone = MicrophoneBuffer()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first { $0.isKeyWindow }
        let host = UIHostingController(rootView: HStack {
            VoiceWaveform(microphone: microphone)
            Text("Recording").font(.footnote)
        }.foregroundStyle(ConversationColors.active).padding(14)
            .background(ConversationColors.surface, in: RoundedRectangle(cornerRadius: 18))
            .padding(20).background(ConversationColors.background)
            .environment(\.scenePhase, .active))
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 280, height: 100)
        window.rootViewController = host; window.makeKeyAndVisible()
        defer { window.isHidden = true; previous?.makeKeyAndVisible() }
        func capture(_ name: String) -> Data? {
            host.view.layoutIfNeeded()
            let image = UIGraphicsImageRenderer(bounds: host.view.bounds).image { _ in
                host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
            }
            let attachment = XCTAttachment(image: image)
            attachment.name = name; attachment.lifetime = .keepAlways; add(attachment)
            return image.pngData()
        }
        try await Task.sleep(for: .milliseconds(250))
        let silence = capture("waveform-silence")
        let loud = Array(repeating: Int16(4096), count: 320)
        loud.withUnsafeBufferPointer { microphone.capture($0) }
        try await Task.sleep(for: .milliseconds(180))
        let onset = capture("waveform-speech-onset")
        XCTAssertNotEqual(onset, silence, "Live microphone input must change the rendered indicator.")
        loud.withUnsafeBufferPointer { microphone.capture($0) }
        try await Task.sleep(for: .milliseconds(180))
        let scrolling = capture("waveform-speech-scrolling")
        XCTAssertNotEqual(scrolling, onset, "Audio history must move across the indicator.")
        microphone.mute(true)
        try await Task.sleep(for: .milliseconds(1200))
        XCTAssertEqual(capture("waveform-muted"), silence, "Muted input must settle back to the silent waveform.")
    }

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
        // 120 seconds of 16 kHz microphone + playback, signed 16-bit PCM.
        let capacity = 120 * 16000 * 4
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
