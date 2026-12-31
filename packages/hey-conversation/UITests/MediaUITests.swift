import XCTest

extension ConversationUITests {
    @MainActor func testNativeSlidesNavigationAndCues() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        _ = try pairFixture()
        defer { app.terminate() }
        try control(["slidesContent": true])
        let card = app.buttons["Show media: Slides example"]
        XCTAssertTrue(card.waitForExistence(timeout: 10)); card.tap()
        let position = app.staticTexts["slidePosition"]
        XCTAssertTrue(position.waitForExistence(timeout: 10))
        XCTAssertEqual(position.label, "1 / 2")
        XCTAssertFalse(app.webViews.firstMatch.exists, "Slide text and layout must render natively.")
        XCTAssertGreaterThanOrEqual(app.staticTexts["First slide"].frame.height, 24, "Portrait slides must use readable text instead of shrinking a landscape canvas.")
        app.buttons["Next slide"].tap()
        XCTAssertEqual(position.label, "2 / 2")
        shot("slides-native-second")
        try control(["slideCue": ["id": "slides", "index": 1, "highlight": "s1-e2", "point": "s1-e3", "serial": 10]])
        let changed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in position.label == "1 / 2" }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [changed], timeout: 10), .completed)
        shot("slides-native-cue")
        try control(["slideCue": NSNull()])
        let hidden = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in !position.exists }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [hidden], timeout: 10), .completed)
        XCTAssertTrue(messageField.waitForExistence(timeout: 5), "Ending the presentation must restore the conversation.")
        card.tap()
        XCTAssertTrue(position.waitForExistence(timeout: 5), "The saved slide card must remain available for manual review.")
        shot("slides-native-reopened")
    }

    @MainActor func testMediaReadingWithLargeText() throws {
        continueAfterFailure = false
        app.launchArguments = ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        XCUIDevice.shared.orientation = .portrait
        defer { app.terminate(); app.launchArguments = []; XCUIDevice.shared.orientation = .portrait }
        _ = try pairFixture()
        try control(["mediaContent": true])
        messageField.tap(); messageField.typeText("Keep this thought.")
        app.buttons["Connection settings"].tap(); app.buttons["Done"].tap()
        let card = app.buttons["Show media: Mermaid example"]
        XCTAssertTrue(card.waitForExistence(timeout: 10))
        card.tap()
        let overview = app.webViews.buttons["Show whole diagram"]
        XCTAssertTrue(overview.waitForExistence(timeout: 10))
        XCTAssertTrue(overview.isHittable)
        XCTAssertGreaterThanOrEqual(overview.frame.height, 44)
        XCTAssertFalse(messageField.exists)
        shot("media-large-reading")
        overview.tap()
        XCTAssertTrue(app.webViews.buttons["Read diagram"].isHittable)
        shot("media-large-overview")
        XCUIDevice.shared.orientation = .landscapeLeft
        let landscape = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            self.app.frame.width > self.app.frame.height && self.app.webViews.firstMatch.frame.width > self.app.webViews.firstMatch.frame.height
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [landscape], timeout: 5), .completed)
        XCTAssertTrue(app.buttons["maximizeConversation"].isHittable)
        shot("media-large-landscape")
        app.buttons["maximizeConversation"].tap()
        XCTAssertTrue(messageField.waitForExistence(timeout: 5))
        XCTAssertEqual(messageField.value as? String, "Keep this thought.")
    }

    @MainActor func testSavedConversationReplay() throws {
        let request = URLRequest(url: URL(string: "http://127.0.0.1:4787/replays")!)
        let loaded = expectation(description: "Saved conversation inventory")
        var inventory: [[String: Any]] = []
        URLSession.shared.dataTask(with: request) { data, _, error in
            XCTAssertNil(error)
            if let data { inventory = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] ?? [] }
            loaded.fulfill()
        }.resume()
        wait(for: [loaded], timeout: 10)
        guard !inventory.isEmpty else { throw XCTSkip("Set CONVERSATION_REPLAY on the fixture to replay saved conversations.") }
        continueAfterFailure = false
        _ = try pairFixture()
        defer { app.terminate() }
        for (index, chat) in inventory.enumerated() {
            let count = try XCTUnwrap(chat["messages"] as? Int)
            for end in 1...max(1, count) {
                var request = URLRequest(url: URL(string: "http://127.0.0.1:4787/control")!)
                request.httpMethod = "POST"
                request.httpBody = try JSONSerialization.data(withJSONObject: ["replayChat": index, "replayEnd": end])
                let applied = expectation(description: "Replay \(index):\(end)")
                URLSession.shared.dataTask(with: request) { _, _, error in XCTAssertNil(error); applied.fulfill() }.resume()
                wait(for: [applied], timeout: 5)
                Thread.sleep(forTimeInterval: 1.1)
                for title in ["Back to latest", "Latest messages"] where app.buttons[title].exists && app.buttons[title].isHittable {
                    app.buttons[title].tap()
                }
                XCTAssertTrue(app.buttons["startVoice"].isHittable)
                XCTAssertFalse(app.staticTexts["Connecting…"].exists)
                XCTAssertFalse(app.staticTexts["Reconnecting"].exists)
                shot("replay-\(index)-message-\(end)")
                for visual in (chat["visuals"] as? [[String: Any]] ?? []).filter({ $0["at"] as? Int == end }) {
                    let id = try XCTUnwrap(visual["id"] as? String)
                    let card = app.buttons["media-" + id]
                    for _ in 0..<12 {
                        if card.exists && card.isHittable { break }
                        app.swipeUp()
                    }
                    XCTAssertTrue(card.waitForExistence(timeout: 5))
                    XCTAssertTrue(card.isHittable, "The saved media card must be visible before opening it.")
                    card.tap()
                    let opened = app.webViews.firstMatch.waitForExistence(timeout: 5)
                    if !opened { shot("replay-\(index)-media-open-failed-\(end)") }
                    XCTAssertTrue(opened)
                    let loaded = visual["kind"] as? String == "Falstad" ? "Pause" : visual["kind"] as? String == "Image" ? "Read diagram" : "Show whole diagram"
                    XCTAssertTrue(app.webViews.buttons[loaded].waitForExistence(timeout: 15))
                    XCTAssertFalse(app.staticTexts["Connecting…"].exists)
                    shot("replay-\(index)-media-\(end)")
                    if app.webViews.buttons["Show whole diagram"].exists {
                        app.webViews.firstMatch.swipeUp()
                        shot("replay-\(index)-pan-\(end)")
                        app.webViews.buttons["Show whole diagram"].tap()
                        shot("replay-\(index)-overview-\(end)")
                    }
                    app.buttons["maximizeConversation"].tap()
                    let restored = app.buttons["startVoice"].waitForExistence(timeout: 5)
                    if !restored { shot("replay-\(index)-media-close-failed-\(end)") }
                    XCTAssertTrue(restored, "Closing media must restore the conversation controls.")
                }
            }
        }
    }

    @MainActor func testVoiceMediaPresentationAndRecovery() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        defer { app.terminate(); XCUIDevice.shared.orientation = .portrait }
        _ = try pairFixture()
        try control(["mediaContent": true])
        app.buttons["startVoice"].tap()
        XCTAssertTrue(app.buttons["endVoice"].waitForExistence(timeout: 15))
        XCTAssertFalse(app.webViews.firstMatch.exists, "Starting voice must keep the transcript visible.")
        let card = app.buttons["Show media: Falstad example"]
        XCTAssertTrue(card.waitForExistence(timeout: 10))
        card.tap()
        let circuit = app.webViews.buttons["Pause"]
        XCTAssertTrue(circuit.waitForExistence(timeout: 15), "Falstad must mount the shared live circuit renderer.")
        circuit.tap()
        XCTAssertTrue(app.webViews.buttons["Play"].exists)
        shot("media-falstad-portrait")

        for kind in ["Mermaid", "Graphviz", "SVG", "Image"] {
            app.descendants(matching: .any).matching(identifier: "selectMedia").firstMatch.tap()
            app.buttons[kind + " example"].tap()
            XCTAssertTrue(app.webViews.images[kind + " example"].waitForExistence(timeout: 10))
            XCTAssertTrue(app.buttons["endVoice"].isHittable)
            shot("media-" + kind.lowercased())
            if kind == "Mermaid" {
                app.webViews.firstMatch.pinch(withScale: 0.5, velocity: -1)
                shot("media-pinch-out")
                app.webViews.firstMatch.pinch(withScale: 2, velocity: 1)
                XCTAssertLessThanOrEqual(app.webViews.images["Mermaid example"].frame.width, 960 * 6 + 1, "Zoom must remain bounded by the fixture's original drawing dimensions.")
                shot("media-pinch-in")
                app.webViews.firstMatch.swipeLeft()
                shot("media-pan-right")
                app.webViews.firstMatch.swipeRight()
                shot("media-pan-left")
            }
        }
        XCUIDevice.shared.orientation = .landscapeLeft
        XCTAssertTrue(app.buttons["endVoice"].waitForExistence(timeout: 5))
        shot("media-landscape")
        XCUIDevice.shared.orientation = .portrait
        let portrait = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in self.app.frame.height > self.app.frame.width }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [portrait], timeout: 5), .completed)
        app.buttons["maximizeConversation"].tap()
        XCTAssertTrue(app.buttons["Show media: Falstad example"].waitForExistence(timeout: 5))
        try control(["failMedia": true])
        app.buttons["media-media-0"].coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        let retry = app.webViews.buttons["Media unavailable · retry"]
        XCTAssertTrue(retry.waitForExistence(timeout: 10))
        try control(["failMedia": false])
        retry.tap()
        XCTAssertTrue(app.webViews.images["Mermaid example"].waitForExistence(timeout: 10))
        app.buttons["endVoice"].tap()
        app.buttons["newConversation"].tap()
        XCTAssertTrue(app.webViews.firstMatch.waitForNonExistence(timeout: 10))
    }
}
