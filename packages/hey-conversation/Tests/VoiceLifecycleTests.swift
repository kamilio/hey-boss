import XCTest
@testable import HeyConversation

final class VoiceLifecycleTests: XCTestCase {
    private func fixture(_ fields: [String: Bool] = [:]) async throws -> [String: Any] {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:4787/control")!)
        request.httpMethod = "POST"
        request.httpBody = try JSONSerialization.data(withJSONObject: fields)
        let (data, response) = try await URLSession.shared.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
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
            deadline = ContinuousClock.now.advanced(by: .seconds(5))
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
