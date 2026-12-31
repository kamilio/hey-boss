import XCTest
@testable import HeyConversation

final class MediaTests: XCTestCase {
    private func fixture(_ fields: [String: Any]) async throws {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:4787/control")!)
        request.httpMethod = "POST"; request.httpBody = try JSONSerialization.data(withJSONObject: fields)
        let (_, response) = try await URLSession.shared.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
    }

    func testLegacyStandaloneCueAndClear() throws {
        let state = try JSONDecoder().decode(ConversationSlideState.self, from: Data(#"{"id":"image","index":1,"serial":1,"highlight":"s1-e1","point":"s1-e1"}"#.utf8))
        XCTAssertNil(state.highlightBox)
        XCTAssertEqual(state.webCue(for: nil)["highlight"] as? String, "s1-e1")
        XCTAssertEqual(state.webCue(for: nil)["point"] as? String, "s1-e1")
        XCTAssertEqual(state.webCue(for: nil)["clear"] as? Bool, true)
        XCTAssertEqual(state.webCue(for: "s1-e1").count, 1, "Native slide blocks already draw whole-block marks.")
        var cleared = state
        cleared.highlight = nil; cleared.point = nil
        XCTAssertEqual(cleared.webCue(for: nil).count, 1)
    }

    func testEmbeddedCueTargetsOnlyItsBlockAndKeepsComponentZero() throws {
        let state = try JSONDecoder().decode(ConversationSlideState.self, from: Data(#"{"id":"slides","index":2,"serial":3,"highlight":"s2-e3-v1","point":"s2-e4-v1","highlightBox":{"ref":"s2-e3","x":0.1,"y":0.2,"w":0.3,"h":0.4},"pointBox":{"ref":"s2-e4","component":0}}"#.utf8))
        let image = state.webCue(for: "s2-e3")
        let box = try XCTUnwrap(image["highlightBox"] as? [String: Any])
        XCTAssertEqual(box["ref"] as? String, "s1-e1")
        XCTAssertEqual(box["w"] as? Double, 0.3)
        XCTAssertNil(box["component"])
        XCTAssertNil(image["highlight"])
        XCTAssertNil(image["pointBox"])
        let circuit = state.webCue(for: "s2-e4")
        XCTAssertEqual((circuit["pointBox"] as? [String: Any])?["component"] as? Int, 0)
        XCTAssertNil(circuit["highlightBox"])
        XCTAssertEqual(state.webCue(for: "s2-e1").count, 1)
        XCTAssertTrue(JSONSerialization.isValidJSONObject(image))
        XCTAssertTrue(JSONSerialization.isValidJSONObject(circuit))
    }

    func testImageBoxUsesDisplayedImageDimensions() throws {
        let state = try JSONDecoder().decode(ConversationSlideState.self, from: Data(#"{"id":"image","index":1,"serial":1,"highlightBox":{"ref":"s1-e1","x":0.1,"y":0.2,"w":0.3,"h":0.4},"pointBox":{"ref":"s1-e1","component":0}}"#.utf8))
        XCTAssertEqual(state.highlightBox?.rect(in: CGSize(width: 300, height: 100)), CGRect(x: 30, y: 20, width: 90, height: 40))
        XCTAssertNil(state.pointBox?.rect(in: CGSize(width: 300, height: 100)))
        XCTAssertNotNil(state.webCue(for: nil)["highlightBox"])
        XCTAssertNotNil(state.webCue(for: nil)["pointBox"])
    }

    func testSlideBlocksKeepReferencesAcrossNotesAndFences() throws {
        let markdown = "# Heading\n\nParagraph **bold**\n\n- First\n  - Nested\n- Second\n\n```text\n---\n# Still code\n```\n\nNotes:\nHidden\n---\n# Next\n\n![Diagram](diagram.svg)"
        let data = try JSONSerialization.data(withJSONObject: ["markdown": markdown, "assets": ["diagram.svg": "data:image/svg+xml;base64,PHN2Zy8+"]])
        let deck = try JSONDecoder().decode(ConversationSlideDeck.self, from: data)
        XCTAssertEqual(deck.slides.map(\.count), [5, 2])
        XCTAssertEqual(deck.slides[0][0].heading, 1)
        XCTAssertEqual(deck.slides[0][4].text, "---\n# Still code")
        XCTAssertTrue(deck.slides[0][4].code)
        XCTAssertEqual(deck.slides[1][1].parts.first?.image, "diagram.svg")
    }

    func testPortraitImageChoosesNarrowCanvas() throws {
        let svg = "<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 300 900'></svg>"
        let payload: [String: Any] = ["markdown": "# Portrait\n\n![Tall](tall.svg)\n\n---\n\n# Text", "assets": ["tall.svg": "data:image/svg+xml;base64," + Data(svg.utf8).base64EncodedString()]]
        let deck = try JSONDecoder().decode(ConversationSlideDeck.self, from: JSONSerialization.data(withJSONObject: payload))
        XCTAssertEqual(deck.portraitSlides, [0])
    }

    @MainActor func testSlidesCuesArriveWithoutTranscriptRevisionAndDisappearWhenHidden() async throws {
        try await fixture(["reset": true, "slidesContent": true])
        let store = ConversationStore()
        await store.disconnect(); await store.connect(try await fixtureProfile()); store.foreground(false)
        defer { store.transport?.close() }
        XCTAssertEqual(store.snapshot?.slideState?.index, 1)
        let payload = try await store.call("image", ["media": "slides"])
        XCTAssertNotNil(payload["slides"])
        _ = try await store.call("slide", ["media": "slides", "slide": 2])
        await store.refresh()
        XCTAssertNil(store.snapshot?.messages)
        XCTAssertEqual(store.snapshot?.slideState?.index, 2)
        XCTAssertEqual(store.snapshot?.slideState?.serial, 2)
        await store.refresh()
        XCTAssertEqual(store.snapshot?.slideState?.serial, 2)
        try await fixture(["slideCue": NSNull()])
        await store.refresh()
        XCTAssertNil(store.snapshot?.slideState)
        await store.disconnect()
    }

    @MainActor func testMediaSurvivesUnchangedPollsAndStaysInItsChat() async throws {
        try await fixture(["reset": true, "mediaContent": true])
        let profile = try await fixtureProfile()
        let store = ConversationStore()
        await store.disconnect(); await store.connect(profile); store.foreground(false)
        defer { store.transport?.close() }
        XCTAssertTrue(store.connected, store.notice)
        let visuals = try XCTUnwrap(store.snapshot?.visuals)
        XCTAssertEqual(visuals.map(\.kind), ["Mermaid", "Graphviz", "SVG", "Image", "Falstad"])
        await store.refresh()
        XCTAssertNil(store.snapshot?.messages)
        XCTAssertEqual(store.snapshot?.visuals, visuals, "An unchanged revision omits media metadata.")
        for visual in visuals {
            let payload = try await store.call("image", ["media": visual.id, "preferSVG": true])
            XCTAssertNotNil(payload[visual.kind == "Falstad" ? "falstad" : visual.kind == "Image" ? "png" : "svg"])
        }
        try await fixture(["remote": true, "localDown": true])
        await store.refresh() // Let the poll detect that Wi-Fi has gone away.
        let remote = try await store.call("image", ["media": visuals[0].id, "preferSVG": true])
        XCTAssertNotNil(remote["svg"], "Media must use the private tunnel when away from the Mac.")
        try await fixture(["remote": false, "localDown": false])
        try await fixture(["mediaContent": false])
        await store.refresh()
        XCTAssertEqual(store.snapshot?.visuals, [])
        try await fixture(["mediaContent": true])
        await store.refresh()
        await store.select(nil)
        XCTAssertNil(store.snapshot?.visuals, "Local navigation must remove the previous diagram immediately.")
        try await waitForConversation(store) { store.snapshot?.chat == store.saved.chat }
        XCTAssertEqual(store.snapshot?.visuals, [], "A new chat must never inherit the previous diagram.")
        await store.disconnect()
    }
}
