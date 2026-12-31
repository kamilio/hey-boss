import XCTest
import UIKit

extension ConversationUITests {
    private func backgroundVoiceFixture(_ fields: [String: Bool] = [:]) async throws -> [String: Any] {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:4787/control")!)
        request.httpMethod = "POST"
        request.httpBody = try JSONSerialization.data(withJSONObject: fields)
        request.timeoutInterval = 5
        let (data, response) = try await URLSession.shared.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    @MainActor func testBackgroundVoiceKeepsCaptureAndSessionAcrossRouteRecovery() async throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        app.launchArguments = []
        _ = try pairFixture()
        defer { app.terminate() }
        var ownedSession: String?
        var lastBytes = 0, lastInput = 0
        func observe() async throws -> [String: Any] {
            let value = try await backgroundVoiceFixture()
            XCTAssertEqual(value["session"] as? String, ownedSession, "Backgrounding must not replace the live fixture session.")
            let bytes = try XCTUnwrap(value["inputBytes"] as? Int)
            let input = try XCTUnwrap(value["inputAccepted"] as? Int)
            XCTAssertGreaterThanOrEqual(bytes, lastBytes, "A route switch must not reset captured-audio delivery.")
            XCTAssertGreaterThanOrEqual(input, lastInput, "Microphone sequence receipts must not restart.")
            XCTAssertEqual(value["inputMismatches"] as? Int, 0)
            lastBytes = max(lastBytes, bytes); lastInput = max(lastInput, input)
            return value
        }
        do {
            app.buttons["startVoice"].tap()
            XCTAssertTrue(app.buttons["endVoice"].waitForExistence(timeout: 15))
            XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "voiceTitle").matching(NSPredicate(format: "label == %@", "Listening")).firstMatch.waitForExistence(timeout: 10))
            var status = try await backgroundVoiceFixture()
            var deadline = ContinuousClock.now.advanced(by: .seconds(8))
            while status["session"] as? String == nil, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(50)); status = try await backgroundVoiceFixture()
            }
            ownedSession = try XCTUnwrap(status["session"] as? String)
            deadline = ContinuousClock.now.advanced(by: .seconds(8))
            while (lastBytes < 32000 || status["tunnels"] as? Int != 0), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(50)); status = try await observe()
            }
            guard lastBytes >= 32000, status["tunnels"] as? Int == 0 else {
                throw NSError(domain: "BackgroundVoiceUITests", code: 2, userInfo: [NSLocalizedDescriptionKey:
                    "Initial LAN audio did not settle within eight seconds: \(lastBytes) captured bytes, \(String(describing: status["tunnels"])) open tunnels."])
            }
            shot("background-03-listening-on-wifi")

            let foregroundBytes = lastBytes, foregroundInput = lastInput
            XCUIDevice.shared.press(.home)
            XCTAssertTrue(app.wait(for: .runningBackground, timeout: 5))
            deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while lastBytes < foregroundBytes + 16000, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(50)); status = try await observe()
            }
            XCTAssertGreaterThanOrEqual(lastBytes, foregroundBytes + 16000, "Capture must continue while the app is on the Home Screen.")
            XCTAssertGreaterThan(lastInput, foregroundInput)
            XCTAssertEqual(app.state, .runningBackground)
            shot("background-04-home-capture-continues")

            let localBytes = lastBytes
            _ = try await backgroundVoiceFixture(["localDown": true])
            deadline = ContinuousClock.now.advanced(by: .seconds(8))
            repeat {
                try await Task.sleep(for: .milliseconds(50)); status = try await observe()
            } while ((status["tunnels"] as? Int ?? 0) != 1 || lastBytes < localBytes + 16000) && ContinuousClock.now < deadline
            XCTAssertEqual(status["tunnels"] as? Int, 1)
            XCTAssertGreaterThanOrEqual(lastBytes, localBytes + 16000)
            XCTAssertEqual(app.state, .runningBackground)
            shot("background-05-home-private-tunnel")

            status = try await backgroundVoiceFixture(["offline": true])
            let outageBytes = try XCTUnwrap(status["inputBytes"] as? Int)
            let retries = try XCTUnwrap(status["inputRetries"] as? Int)
            // Deny API replies for at least 850 ms, while background capture remains active.
            try await Task.sleep(for: .milliseconds(850))
            status = try await observe()
            XCTAssertEqual(status["inputBytes"] as? Int, outageBytes)
            XCTAssertEqual(app.state, .runningBackground)
            shot("background-06-home-network-outage")
            _ = try await backgroundVoiceFixture(["offline": false, "lostInput": true])
            deadline = ContinuousClock.now.advanced(by: .seconds(8))
            repeat {
                try await Task.sleep(for: .milliseconds(50)); status = try await observe()
            } while (lastBytes <= outageBytes + 16000 || (status["inputRetries"] as? Int ?? 0) <= retries) && ContinuousClock.now < deadline
            XCTAssertGreaterThan(lastBytes, outageBytes + 16000)
            XCTAssertGreaterThan(status["inputRetries"] as? Int ?? 0, retries, "Exercise an accepted reply loss without changing retry PCM.")
            XCTAssertEqual(app.state, .runningBackground)
            shot("background-07-home-recovered")

            app.activate()
            XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "voiceTitle").matching(NSPredicate(format: "label == %@", "Listening")).firstMatch.waitForExistence(timeout: 10))
            XCTAssertTrue(app.buttons["endVoice"].isHittable)
            XCTAssertFalse(app.buttons["startVoice"].exists)
            XCTAssertFalse(app.staticTexts["notice"].exists)
            _ = try await observe()
            shot("background-08-same-voice-foreground")

            _ = try await backgroundVoiceFixture(["localDown": false])
            deadline = ContinuousClock.now.advanced(by: .seconds(8))
            repeat {
                try await Task.sleep(for: .milliseconds(50)); status = try await observe()
            } while status["tunnels"] as? Int != 0 && ContinuousClock.now < deadline
            XCTAssertEqual(status["tunnels"] as? Int, 0)
            app.buttons["Connection settings"].tap()
            XCTAssertTrue(app.staticTexts.matching(identifier: "connectionRoute").matching(NSPredicate(format: "label CONTAINS %@", "Wi-Fi")).firstMatch.waitForExistence(timeout: 5))
            shot("background-09-wifi-restored")
            app.buttons["Done"].tap()
            app.buttons["endVoice"].tap()
            XCTAssertTrue(app.buttons["startVoice"].waitForExistence(timeout: 10))
            status = try await backgroundVoiceFixture()
            deadline = ContinuousClock.now.advanced(by: .seconds(8))
            while !(status["session"] is NSNull), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(50)); status = try await backgroundVoiceFixture()
            }
            guard status["session"] is NSNull else {
                XCTFail("The test-owned fixture session did not stop.")
                throw NSError(domain: "BackgroundVoiceUITests", code: 1)
            }
            ownedSession = nil
            shot("background-10-owned-session-ended")
        } catch {
            let status = try? await backgroundVoiceFixture(["offline": false, "localDown": false, "lostInput": false])
            if let ownedSession, status?["session"] as? String == ownedSession {
                app.activate()
                if app.buttons["Done"].exists { app.buttons["Done"].tap() }
                if app.buttons["endVoice"].waitForExistence(timeout: 5) {
                    app.buttons["endVoice"].tap()
                    _ = app.buttons["startVoice"].waitForExistence(timeout: 10)
                }
            }
            throw error
        }
    }
}
