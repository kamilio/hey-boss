import XCTest
@testable import HeyConversation

final class VoiceLifecycleTests: XCTestCase {
    @MainActor private func startTask(_ store: ConversationStore) throws -> Task<Void, Never> {
        try XCTUnwrap(Mirror(reflecting: store).children.first { $0.label == "_starting" }?.value as? Task<Void, Never>)
    }

    @VoiceAudioActor private func holdAudio(_ release: DispatchSemaphore, ready: XCTestExpectation) {
        ready.fulfill()
        release.wait()
    }

    private func fixture(_ fields: [String: Any] = [:]) async throws -> [String: Any] {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:4787/control")!)
        request.httpMethod = "POST"
        request.httpBody = try JSONSerialization.data(withJSONObject: fields)
        let (data, response) = try await URLSession.shared.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    @MainActor func testLiveVoicePreservesSessionAndPlaybackAcrossWatchdog() async throws {
        _ = try await fixture(["reset": true])
        let store = ConversationStore()
        await store.disconnect(); await store.connect(try await fixtureProfile()); store.foreground(false)
        do {
            store.startVoice()
            var status = try await fixture()
            var deadline = ContinuousClock.now.advanced(by: .seconds(10))
            while (status["played"] as? Int ?? 0) == 0, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20)); status = try await fixture()
            }
            XCTAssertTrue(store.voiceOn, store.notice)
            let session = try XCTUnwrap(status["session"] as? String)
            let starts = try XCTUnwrap(status["startOptions"] as? [[String: Any]])
            XCTAssertEqual(starts.count, 1)
            XCTAssertEqual(starts.first?["keepRecording"] as? Bool, true)
            XCTAssertGreaterThan(status["played"] as? Int ?? 0, 0)

            status = try await fixture(["offline": true])
            let played = try XCTUnwrap(status["played"] as? Int)
            let savedOutputSent = try XCTUnwrap(status["outputSent"] as? Int)
            let input = try XCTUnwrap(status["inputBytes"] as? Int)
            let accepted = try XCTUnwrap(status["inputAccepted"] as? Int)
            deadline = ContinuousClock.now.advanced(by: .seconds(3))
            while !store.reconnecting, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertTrue(store.reconnecting)
            for age in [119, 121] {
                status = try await fixture(["heartbeatAge": age])
                XCTAssertEqual(status["session"] as? String, session)
                XCTAssertEqual(status["played"] as? Int, played)
                XCTAssertEqual(status["inputAccepted"] as? Int, accepted)
                XCTAssertTrue(store.voiceOn)
            }
            _ = try await fixture(["offline": false])
            deadline = ContinuousClock.now.advanced(by: .seconds(8))
            repeat {
                try await Task.sleep(for: .milliseconds(20)); status = try await fixture()
            } while (store.reconnecting || (status["played"] as? Int ?? 0) <= savedOutputSent || (status["inputBytes"] as? Int ?? 0) <= input) && ContinuousClock.now < deadline
            XCTAssertEqual(status["session"] as? String, session)
            XCTAssertEqual((status["startOptions"] as? [Any])?.count, 1, "Recovery must resume the original session.")
            XCTAssertGreaterThan(status["played"] as? Int ?? 0, savedOutputSent,
                                 "Recovery must play audio sent after the outage began.")
            XCTAssertGreaterThan(status["inputBytes"] as? Int ?? 0, input)
            let requests = try XCTUnwrap(status["playbackRequests"] as? [[String: Int]])
            XCTAssertFalse(requests.isEmpty)
            XCTAssertTrue(requests.allSatisfy { $0["window"] == 3000 })
            XCTAssertLessThanOrEqual(status["maxPlaybackLead"] as? Int ?? Int.max, 72000)
            XCTAssertEqual(status["inputMismatches"] as? Int, 0)
            XCTAssertTrue(store.voiceOn, store.notice)
            XCTAssertFalse(store.reconnecting)
            XCTAssertTrue(store.notice.isEmpty, store.notice)
        } catch {
            _ = try? await fixture(["offline": false])
            await store.disconnect(); throw error
        }
        await store.disconnect()
    }

    @MainActor func testVoiceStartupUsesNegotiatedInputSizeAndLegacyFallback() async throws {
        for (limit, omitted) in [(131072, false), (32768, false), (16384, true)] {
            _ = try await fixture(["reset": true, "pendingStart": true, "maxInputBytes": limit, "omitInputBytes": omitted])
            let store = ConversationStore()
            await store.disconnect(); await store.connect(try await fixtureProfile()); store.foreground(false)
            do {
                store.startVoice()
                var deadline = ContinuousClock.now.advanced(by: .seconds(10))
                while !store.captureRunning, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
                let microphone = try XCTUnwrap(store.microphone)
                microphone.append(Data(repeating: 0, count: 262144))
                _ = try await fixture(["pendingStart": false])
                var status = try await fixture()
                deadline = ContinuousClock.now.advanced(by: .seconds(5))
                while (status["maxInputPacket"] as? Int ?? 0) < limit, ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(20)); status = try await fixture()
                }
                XCTAssertTrue(store.voiceOn, store.notice)
                XCTAssertEqual(status["maxInputPacket"] as? Int, limit)
                XCTAssertEqual(status["inputMismatches"] as? Int, 0)
            } catch {
                _ = try? await fixture(["pendingStart": false])
                await store.disconnect(); throw error
            }
            await store.disconnect()
        }
    }

    @MainActor func testOfflineCaptureLimitKeepsPausedTitleUntilBufferedSpeechDrains() async throws {
        _ = try await fixture(["reset": true])
        let store = ConversationStore()
        await store.disconnect(); await store.connect(try await fixtureProfile()); store.foreground(false)
        do {
            store.startVoice()
            var deadline = ContinuousClock.now.advanced(by: .seconds(10))
            while !store.voiceOn, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertTrue(store.voiceOn, store.notice)
            let microphone = try XCTUnwrap(store.microphone)
            _ = try await fixture(["offline": true])
            deadline = ContinuousClock.now.advanced(by: .seconds(3))
            while !store.reconnecting, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
            microphone.append(Data(repeating: 0, count: 7_680_004))
            deadline = ContinuousClock.now.advanced(by: .seconds(4))
            while store.voiceTitle != "Microphone paused", ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertTrue(microphone.captureLimitReached)
            XCTAssertTrue(store.voiceOn, store.notice)
            XCTAssertEqual(store.voiceTitle, "Microphone paused")
            XCTAssertTrue(store.notice.contains("offline recording limit"))
            store.notice = ""
            await store.refresh()
            XCTAssertEqual(store.voiceTitle, "Microphone paused", "Clearing a notice must not hide the capture pause.")
            let buffered = microphone.queuedBytes
            microphone.append(Data(repeating: 0, count: 4))
            XCTAssertEqual(microphone.queuedBytes, buffered)

            _ = try await fixture(["offline": false])
            deadline = ContinuousClock.now.advanced(by: .seconds(15))
            while (microphone.captureLimitReached || store.notice != "Buffered speech sent. Microphone resumed."), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertFalse(microphone.captureLimitReached)
            XCTAssertTrue(store.voiceOn, store.notice)
            XCTAssertNotEqual(store.voiceTitle, "Microphone paused")
            XCTAssertEqual(store.notice, "Buffered speech sent. Microphone resumed.")
            let status = try await fixture()
            XCTAssertGreaterThanOrEqual(status["inputBytes"] as? Int ?? 0, 7_680_004)
            XCTAssertEqual(status["inputMismatches"] as? Int, 0)
        } catch {
            _ = try? await fixture(["offline": false])
            await store.disconnect(); throw error
        }
        await store.disconnect()
    }

    @MainActor func testQuietFinishesStuckRecordingOnceAndKeepsCallOpen() async throws {
        _ = try await fixture(["reset": true, "recordingWhileThinking": true])
        let profile = try await fixtureProfile()
        let store = ConversationStore()
        await store.disconnect(); await store.connect(profile); store.foreground(false)
        store.startVoice()
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while !store.voiceOn, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        await store.refresh()
        XCTAssertEqual(store.phase, "recording")
        let mic = try XCTUnwrap(store.microphone)
        Array(repeating: Int16(0), count: 64_000).withUnsafeBufferPointer { mic.capture($0) }
        while store.phase == "recording", ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(50)) }
        let status = try await fixture()
        XCTAssertEqual(status["finishes"] as? Int, 1)
        XCTAssertTrue(store.voiceOn)
        XCTAssertEqual(store.phase, "listening")
        await store.stopVoice(); await store.disconnect()
    }

    @MainActor func testRejectedMuteCannotReopenCaptureThroughAcknowledgementOrPoll() async throws {
        for legacy in [false, true] {
            _ = try await fixture(["reset": true, "legacyMuteAck": legacy])
            let profile = try await fixtureProfile()
            let store = ConversationStore()
            await store.disconnect(); await store.connect(profile); store.foreground(false)
            do {
                store.startVoice()
                var deadline = ContinuousClock.now.advanced(by: .seconds(10))
                while !store.voiceOn, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
                XCTAssertTrue(store.voiceOn, store.notice)
                let microphone = try XCTUnwrap(store.microphone)
                _ = try await fixture(["rejectMute": true, "deferActions": true])
                let muting = Task { await store.action("mute") }
                var status = try await fixture()
                deadline = ContinuousClock.now.advanced(by: .seconds(3))
                while (status["pendingActions"] as? [Any])?.count != 1, ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(10)); status = try await fixture()
                }
                XCTAssertEqual((status["pendingActions"] as? [Any])?.count, 1)
                await store.refresh()
                XCTAssertTrue(store.microphoneMuted)
                _ = try await fixture(["releaseActions": true])
                await muting.value
                XCTAssertTrue(store.voiceOn, "A rejected remote mute must retain local privacy without ending playback.")
                XCTAssertTrue(store.microphoneMuted)
                XCTAssertFalse(store.notice.isEmpty)
                let remote = try await store.call("state")
                XCTAssertEqual(remote["muted"] as? Bool, false, "The regression requires an actually contradictory server state.")
                for _ in 0..<2 {
                    await store.refresh()
                    try await Task.sleep(for: .milliseconds(100))
                    XCTAssertTrue(store.microphoneMuted, "Neither an explicit receipt nor a legacy poll may undo intentional mute.")
                    XCTAssertEqual(store.snapshot?.muted, true)
                    XCTAssertTrue(try microphone.take().0.isEmpty)
                    XCTAssertEqual(microphone.queuedBytes, 0)
                }
            } catch {
                _ = try? await fixture(["releaseActions": true])
                await store.disconnect(); throw error
            }
            await store.disconnect()
        }
    }

    @MainActor func testRejectedUnmuteDoesNotSendBufferedSpeechToMutedServer() async throws {
        for legacy in [false, true] {
            _ = try await fixture(["reset": true, "legacyMuteAck": legacy])
            let profile = try await fixtureProfile()
            let store = ConversationStore()
            await store.disconnect(); await store.connect(profile); store.foreground(false)
            do {
                store.startVoice()
                var deadline = ContinuousClock.now.advanced(by: .seconds(10))
                while !store.voiceOn, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
                XCTAssertTrue(store.voiceOn, store.notice)
                await store.action("mute")
                XCTAssertTrue(store.microphoneMuted)
                let microphone = try XCTUnwrap(store.microphone)
                _ = try await fixture(["rejectMute": true, "deferActions": true])
                let unmuting = Task { await store.action("mute") }
                var status = try await fixture()
                deadline = ContinuousClock.now.advanced(by: .seconds(3))
                while (status["pendingActions"] as? [Any])?.count != 1 || microphone.queuedBytes == 0, ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(10)); status = try await fixture()
                }
                XCTAssertFalse(store.microphoneMuted, "Unmute captures immediately while awaiting confirmation.")
                XCTAssertGreaterThan(microphone.queuedBytes, 0)
                let first = try microphone.take()
                XCTAssertFalse(first.0.isEmpty)
                _ = try await fixture(["releaseActions": true])
                await unmuting.value
                status = try await fixture()
                XCTAssertLessThan(status["inputAccepted"] as? Int ?? 0, first.1, "Rejected unmute must never flush PCM into the muted server's discard path.")
                XCTAssertFalse(store.voiceOn)
                XCTAssertFalse(store.captureRunning)
                XCTAssertEqual(store.notice, "Your Mac couldn’t unmute the microphone. Start voice again.")
            } catch {
                _ = try? await fixture(["releaseActions": true])
                await store.disconnect(); throw error
            }
            await store.disconnect()
        }
    }

    @MainActor func testUnmuteDuringHeldMuteWaitsForItsOwnConfirmation() async throws {
        _ = try await fixture(["reset": true])
        let profile = try await fixtureProfile()
        let store = ConversationStore()
        await store.disconnect(); await store.connect(profile); store.foreground(false)
        do {
            store.startVoice()
            var deadline = ContinuousClock.now.advanced(by: .seconds(10))
            while !store.voiceOn, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertTrue(store.voiceOn, store.notice)
            let microphone = try XCTUnwrap(store.microphone)
            _ = try await fixture(["deferActions": true])
            let toggling = Task { await store.action("mute") }
            var status = try await fixture()
            deadline = ContinuousClock.now.advanced(by: .seconds(3))
            while (status["pendingActions"] as? [Any])?.count != 1, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10)); status = try await fixture()
            }
            await store.action("mute")
            XCTAssertFalse(store.microphoneMuted)
            _ = try await fixture(["releaseAction": true])
            status = try await fixture()
            deadline = ContinuousClock.now.advanced(by: .seconds(3))
            while (status["pendingActions"] as? [Any])?.count != 1 || microphone.queuedBytes == 0, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10)); status = try await fixture()
            }
            XCTAssertEqual((status["pendingActions"] as? [Any])?.count, 1)
            let first = try microphone.take()
            XCTAssertFalse(first.0.isEmpty)
            try await Task.sleep(for: .milliseconds(100))
            status = try await fixture()
            XCTAssertLessThan(status["inputAccepted"] as? Int ?? 0, first.1, "Earlier in-flight capture may settle, but these new words must remain local.")
            XCTAssertEqual(try microphone.take().0, first.0)
            _ = try await fixture(["releaseActions": true])
            await toggling.value
            deadline = ContinuousClock.now.advanced(by: .seconds(3))
            repeat {
                try await Task.sleep(for: .milliseconds(10)); status = try await fixture()
            } while (status["inputAccepted"] as? Int ?? 0) < first.1 && ContinuousClock.now < deadline
            XCTAssertGreaterThanOrEqual(status["inputAccepted"] as? Int ?? 0, first.1)
            XCTAssertEqual(status["inputMismatches"] as? Int, 0)
            XCTAssertFalse(store.microphoneMuted)
            XCTAssertEqual(store.snapshot?.muted, false)
            XCTAssertTrue(store.voiceOn, store.notice)
        } catch {
            _ = try? await fixture(["releaseActions": true])
            await store.disconnect(); throw error
        }
        await store.disconnect()
    }

    @MainActor func testDelayedReadinessPreservesFirstCaptureAndRetriesExactlyOnce() async throws {
        _ = try await fixture(["reset": true, "pendingStart": true])
        let profile = try await fixtureProfile()
        let store = ConversationStore()
        await store.disconnect(); await store.connect(profile); store.foreground(false)
        do {
            // A restored chat may still be reconnecting when the user starts speaking.
            store.connected = false
            let tapped = ContinuousClock.now
            store.startVoice()
            let feedback = tapped.duration(to: .now)
            XCTAssertTrue(store.voiceStarting)
            XCTAssertLessThan(feedback, .milliseconds(50), "Local feedback must not await audio hardware or the server.")
            var deadline = tapped.advanced(by: .seconds(10))
            while (store.microphone?.queuedBytes ?? 0) == 0, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            let capture = tapped.duration(to: .now)
            let microphone = try XCTUnwrap(store.microphone)
            XCTAssertTrue(store.captureRunning)
            let first = try microphone.take()
            XCTAssertFalse(first.0.isEmpty, "The first words must be retained while readiness is pending.")
            try await Task.sleep(for: .milliseconds(300))
            XCTAssertGreaterThan(microphone.queuedBytes, 0)
            XCTAssertEqual(try microphone.take().0, first.0)
            XCTAssertFalse(store.voiceOn)
            let pending = try await fixture()
            XCTAssertEqual(pending["inputBytes"] as? Int, 0)

            let released = ContinuousClock.now
            _ = try await fixture(["pendingStart": false, "lostInput": true, "partialInput": true])
            deadline = released.advanced(by: .seconds(5))
            var status = try await fixture()
            var readyAt: ContinuousClock.Instant?
            while (!store.voiceOn || (status["inputRetries"] as? Int ?? 0) < 2), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10)); status = try await fixture()
                if store.voiceOn, readyAt == nil { readyAt = .now }
            }
            XCTAssertTrue(store.voiceOn, store.notice)
            XCTAssertEqual(status["firstInput"] as? String, first.0.base64EncodedString())
            XCTAssertGreaterThanOrEqual(status["inputRetries"] as? Int ?? 0, 2)
            XCTAssertEqual(status["inputMismatches"] as? Int, 0)
            XCTAssertGreaterThanOrEqual(status["inputBytes"] as? Int ?? 0, first.0.count)
            let ready = try XCTUnwrap(readyAt)
            print("Voice startup: local feedback \(feedback), first observed capture \(capture), server ready \(tapped.duration(to: ready)) after tap / \(released.duration(to: ready)) after release, retried input \(released.duration(to: .now)) after release. Capture target is 100 ms; simulator hardware timing is reported, not hidden.")
        } catch {
            _ = try? await fixture(["pendingStart": false])
            await store.disconnect(); throw error
        }
        await store.disconnect()
    }

    @MainActor func testMuteDuringPendingStartDiscardsOnlyIntentionalCapture() async throws {
        _ = try await fixture(["reset": true, "pendingStart": true])
        let profile = try await fixtureProfile()
        let store = ConversationStore()
        await store.disconnect(); await store.connect(profile); store.foreground(false)
        do {
            store.startVoice()
            var deadline = ContinuousClock.now.advanced(by: .seconds(10))
            while !store.captureRunning, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
            let microphone = try XCTUnwrap(store.microphone)
            await store.action("mute")
            XCTAssertEqual(store.snapshot?.muted, true)
            try await Task.sleep(for: .milliseconds(150))
            XCTAssertTrue(try microphone.take().0.isEmpty)
            XCTAssertEqual(microphone.queuedBytes, 0)
            _ = try await fixture(["pendingStart": false])
            deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while !store.voiceOn, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertTrue(store.voiceOn, store.notice)
            XCTAssertEqual(store.snapshot?.muted, true, "Server readiness must not override intentional mute.")
            let muted = try await fixture()
            XCTAssertEqual(muted["inputBytes"] as? Int, 0)
            _ = try await fixture(["delayedMute": true])
            let unmuting = Task { await store.action("mute") }
            deadline = ContinuousClock.now.advanced(by: .seconds(3))
            while store.microphoneMuted, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
            try await Task.sleep(for: .milliseconds(150))
            let first = try microphone.take()
            XCTAssertFalse(first.0.isEmpty, "Unmute must capture the first words while its acknowledgement is held.")
            let waiting = try await fixture()
            XCTAssertEqual(waiting["inputBytes"] as? Int, 0, "An unconfirmed server mute must not discard the new capture.")
            XCTAssertEqual(try microphone.take().0, first.0)
            await unmuting.value
            deadline = ContinuousClock.now.advanced(by: .seconds(3))
            var status = try await fixture()
            while (status["inputBytes"] as? Int ?? 0) == 0, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20)); status = try await fixture()
            }
            XCTAssertGreaterThan(status["inputBytes"] as? Int ?? 0, 0)
            XCTAssertEqual(status["firstInput"] as? String, first.0.base64EncodedString())
            XCTAssertEqual(status["inputMismatches"] as? Int, 0)
            XCTAssertEqual(store.snapshot?.muted, false)
        } catch {
            _ = try? await fixture(["pendingStart": false])
            await store.disconnect(); throw error
        }
        await store.disconnect()
    }

    @MainActor func testNewChatCanCaptureAndMuteBeforeItsFirstSnapshot() async throws {
        _ = try await fixture(["reset": true])
        let profile = try await fixtureProfile()
        let store = ConversationStore()
        await store.disconnect(); await store.connect(profile); store.foreground(false)
        _ = try await fixture(["deferLifecycle": true])
        do {
            await store.select(nil)
            let chat = try XCTUnwrap(store.saved.chat)
            XCTAssertNil(store.snapshot)
            store.startVoice()
            await store.action("mute")
            XCTAssertTrue(store.microphoneMuted, "Mute must work before any server snapshot or audio object exists.")
            var deadline = ContinuousClock.now.advanced(by: .seconds(10))
            while !store.captureRunning, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertTrue(store.captureRunning)
            XCTAssertTrue(store.voiceStarting)
            XCTAssertNil(store.snapshot)
            let microphone = try XCTUnwrap(store.microphone)
            XCTAssertTrue(try microphone.take().0.isEmpty)
            _ = try await fixture(["releaseActions": true])
            deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while !store.voiceOn || store.snapshot == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertTrue(store.voiceOn, store.notice)
            XCTAssertTrue(store.microphoneMuted)
            XCTAssertEqual(store.snapshot?.chat, chat)
            XCTAssertEqual(store.snapshot?.muted, true)
            XCTAssertEqual(store.saved.chat, chat)
            let status = try await fixture()
            XCTAssertEqual(status["inputBytes"] as? Int, 0)
            XCTAssertEqual(store.saved.pendingChats, [])
        } catch {
            _ = try? await fixture(["releaseActions": true])
            await store.disconnect(); throw error
        }
        await store.disconnect()
    }

    @MainActor func testEndReturnsBeforeHeldStopReplyAndAudioTeardown() async throws {
        _ = try await fixture(["reset": true])
        let profile = try await fixtureProfile()
        let store = ConversationStore()
        await store.disconnect(); await store.connect(profile); store.foreground(false)
        store.startVoice()
        var deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while !store.voiceOn, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(store.voiceOn, store.notice)
        _ = try await fixture(["deferLifecycle": true])
        let tapped = ContinuousClock.now
        let stopped = store.endVoice()
        let feedback = tapped.duration(to: .now)
        XCTAssertFalse(store.voiceOn)
        XCTAssertFalse(store.voiceStarting)
        XCTAssertFalse(store.captureRunning)
        XCTAssertFalse(store.playbackRunning)
        XCTAssertNil(store.microphone)
        XCTAssertLessThan(feedback, .milliseconds(50))
        var status = try await fixture()
        deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while (status["pendingActions"] as? [Any])?.count != 1, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10)); status = try await fixture()
        }
        store.retryVoiceStop(); store.retryVoiceStop()
        try await Task.sleep(for: .milliseconds(100))
        status = try await fixture()
        XCTAssertEqual((status["pendingActions"] as? [Any])?.count, 1, "Retries share the in-flight stop acknowledgement.")
        print("Voice end: local feedback \(feedback), server acknowledgement still held.")
        _ = try await fixture(["releaseActions": true])
        await stopped.value
        await store.disconnect()
    }

    @MainActor func testRepairDuringAudioConstructionDoesNotLeaveVoiceStarting() async throws {
        _ = try await fixture(["reset": true])
        let profile = try await fixtureProfile()
        let store = ConversationStore()
        await store.disconnect(); await store.connect(profile); store.foreground(false)
        let original = store.transport
        let release = DispatchSemaphore(value: 0)
        let held = expectation(description: "Audio actor held before construction")
        let gate = Task { @VoiceAudioActor in
            holdAudio(release, ready: held)
        }
        defer { release.signal() }
        await fulfillment(of: [held], timeout: 5)
        do {
            store.startVoice()
            let starting = try startTask(store)
            XCTAssertTrue(store.voiceStarting)
            XCTAssertNil(Mirror(reflecting: store).children.first { $0.label == "_audio" }?.value as? VoiceAudio)
            await store.connect(profile)
            XCTAssertFalse(store.transport === original, "The verified re-pair must overlap the suspended engine construction.")
            release.signal(); await gate.value; await starting.value

            XCTAssertFalse(store.voiceStarting, "A completed, superseded start must not leave the app stuck at Starting.")
            XCTAssertFalse(store.voiceOn)
            XCTAssertNil(Mirror(reflecting: store).children.first { $0.label == "_audio" }?.value as? VoiceAudio)
            XCTAssertTrue(store.notice.isEmpty, store.notice)
        } catch {
            release.signal(); await gate.value
            await store.disconnect()
            throw error
        }
        await store.disconnect()
    }

    @MainActor func testFailedStartCannotPublishWhileReplacementAwaitsAudioConstruction() async throws {
        _ = try await fixture(["reset": true])
        let profile = try await fixtureProfile()
        let store = ConversationStore()
        await store.disconnect(); await store.connect(profile); store.foreground(false)
        let release = DispatchSemaphore(value: 0)
        var gate: Task<Void, Never>?
        defer { release.signal() }
        do {
            _ = try await fixture(["noInputAcknowledgements": true, "deferLifecycle": true])
            store.startVoice()
            let failedStart = try startTask(store)
            var status = try await fixture()
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            func pendingStops(_ value: [String: Any]) -> Int {
                (value["pendingActions"] as? [[String: Any]])?.filter { $0["action"] as? String == "stop" }.count ?? 0
            }
            while pendingStops(status) != 1, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20)); status = try await fixture()
            }
            XCTAssertEqual(pendingStops(status), 1)
            XCTAssertFalse(store.voiceOn)
            XCTAssertFalse(store.voiceStarting)

            // The actor reaches this gate after the old hardware cleanup; its server stop stays held.
            let held = expectation(description: "Replacement construction blocked after old hardware stop")
            gate = Task { @VoiceAudioActor in
                holdAudio(release, ready: held)
            }
            await fulfillment(of: [held], timeout: 5)
            _ = try await fixture(["noInputAcknowledgements": false])
            store.startVoice()
            let replacement = try startTask(store)
            XCTAssertTrue(store.voiceStarting)
            XCTAssertNil(Mirror(reflecting: store).children.first { $0.label == "_audio" }?.value as? VoiceAudio)

            let oldFinished = expectation(description: "Old start finishes while replacement construction is blocked")
            let completion = Task { await failedStart.value; oldFinished.fulfill() }
            _ = try await fixture(["releaseActions": true])
            await fulfillment(of: [oldFinished], timeout: 5)
            XCTAssertTrue(store.voiceStarting, "The replacement must still be inside the construction window.")
            XCTAssertTrue(store.notice.isEmpty, "The old failure must not overwrite the replacement start: \(store.notice)")

            release.signal(); await gate?.value; await completion.value; await replacement.value
            XCTAssertTrue(store.voiceOn, store.notice)
            XCTAssertFalse(store.voiceStarting)
            XCTAssertTrue(store.notice.isEmpty, "The stale startup error must not persist into a live replacement session.")
        } catch {
            release.signal(); await gate?.value
            _ = try? await fixture(["releaseActions": true])
            await store.disconnect()
            throw error
        }
        await store.disconnect()
    }

    @MainActor func testQueuedInterruptionCannotStopReplacementVoiceStart() async throws {
        _ = try await fixture(["reset": true])
        let profile = try await fixtureProfile()
        let store = ConversationStore()
        await store.disconnect()
        await store.connect(profile)
        store.foreground(false)
        do {
            XCTAssertTrue(store.connected, store.notice)
            // Neither attempt has a server session yet. Keep this sequence on one actor turn.
            store.startVoice()
            store.interrupted()
            await store.stopVoice()
            store.startVoice()

            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while !store.voiceOn, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertTrue(store.voiceOn, "The old interruption stopped the replacement: \(store.notice)")
            XCTAssertFalse(store.voiceStarting)
            XCTAssertTrue(store.notice.isEmpty, store.notice)
            var status = try await fixture()
            let session = try XCTUnwrap(status["session"] as? String)
            let inputBefore = status["inputBytes"] as? Int ?? 0
            let captureDeadline = ContinuousClock.now.advanced(by: .seconds(3))
            while (status["inputBytes"] as? Int ?? 0) <= inputBefore, ContinuousClock.now < captureDeadline {
                try await Task.sleep(for: .milliseconds(50)); status = try await fixture()
            }
            XCTAssertEqual(status["session"] as? String, session)
            XCTAssertGreaterThan(status["inputBytes"] as? Int ?? 0, inputBefore,
                                 "Replacement microphone capture must survive stale startup cleanup.")
            XCTAssertEqual(status["inputMismatches"] as? Int, 0)
            XCTAssertTrue(store.voiceOn, store.notice)
            XCTAssertTrue(store.notice.isEmpty, store.notice)
        } catch {
            await store.disconnect()
            throw error
        }
        await store.disconnect()
    }

    @MainActor func testFailedStartCannotPublishItsErrorAfterReplacementVoiceStarts() async throws {
        _ = try await fixture(["reset": true])
        let profile = try await fixtureProfile()
        let store = ConversationStore()
        await store.disconnect()
        await store.connect(profile)
        store.foreground(false)
        do {
            _ = try await fixture(["noInputAcknowledgements": true, "deferLifecycle": true])
            store.startVoice()
            var status = try await fixture()
            var deadline = ContinuousClock.now.advanced(by: .seconds(5))
            func pendingStops(_ value: [String: Any]) -> Int {
                (value["pendingActions"] as? [[String: Any]])?.filter { $0["action"] as? String == "stop" }.count ?? 0
            }
            while (pendingStops(status) != 1 || store.voiceStarting || store.voiceOn), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20)); status = try await fixture()
            }
            XCTAssertEqual(pendingStops(status), 1, "The failed start's stop reply must remain held.")
            XCTAssertFalse(store.voiceOn)
            XCTAssertFalse(store.voiceStarting)

            _ = try await fixture(["noInputAcknowledgements": false])
            store.startVoice()
            // Replacement waits for old hardware teardown and new activation; simulator HAL can stall each for 2.5 s.
            deadline = ContinuousClock.now.advanced(by: .seconds(10))
            while !store.voiceOn, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertTrue(store.voiceOn, store.notice)
            XCTAssertTrue(store.notice.isEmpty, store.notice)
            status = try await fixture()
            let replacement = try XCTUnwrap(status["session"] as? String)
            XCTAssertEqual(pendingStops(status), 1, "The old reply must still be pending after replacement starts.")

            let staleNotice = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in !store.notice.isEmpty }, object: nil)
            staleNotice.isInverted = true
            _ = try await fixture(["releaseActions": true])
            await fulfillment(of: [staleNotice], timeout: 1)
            status = try await fixture()
            XCTAssertTrue(store.notice.isEmpty, "A failed previous start must not overwrite the live session's notice: \(store.notice)")
            XCTAssertTrue(store.voiceOn)
            XCTAssertEqual(status["session"] as? String, replacement)
            XCTAssertEqual((UserDefaults.standard.dictionary(forKey: "voiceStops") as? [String: [String: String]])?[replacement]?["session"], replacement)
        } catch {
            _ = try? await fixture(["releaseActions": true])
            await store.disconnect()
            throw error
        }
        await store.disconnect()
    }
}
