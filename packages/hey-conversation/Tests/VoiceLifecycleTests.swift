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

    private func fixture(_ fields: [String: Bool] = [:]) async throws -> [String: Any] {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:4787/control")!)
        request.httpMethod = "POST"
        request.httpBody = try JSONSerialization.data(withJSONObject: fields)
        let (data, response) = try await URLSession.shared.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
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
            XCTAssertEqual(UserDefaults.standard.dictionary(forKey: "voiceStop")?["session"] as? String, replacement)
        } catch {
            _ = try? await fixture(["releaseActions": true])
            await store.disconnect()
            throw error
        }
        await store.disconnect()
    }
}
