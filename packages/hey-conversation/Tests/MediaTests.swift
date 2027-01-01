import XCTest
import SwiftUI
@testable import HeyConversation

final class MediaTests: XCTestCase {
    func testGalleryInkRegistersOnDemandForSlides() throws {
        let classic = ConversationDrawingStyle()
        XCTAssertEqual(classic.font(size: 26), .system(size: 26, weight: .regular))
        let custom = try JSONDecoder().decode(ConversationDrawingStyle.self, from: Data(#"{"fontFamily":"Arial, sans-serif"}"#.utf8))
        XCTAssertEqual(custom.font(size: 26), .custom("ArialMT", fixedSize: 26).weight(.regular))
        XCTAssertNil(UIFont(name: "GalleryInk-Regular", size: 26))

        let deck = try JSONDecoder().decode(ConversationSlideDeck.self, from: Data(##"{"markdown":"# Sketch","drawingStyle":{"fontFamily":"Gallery Ink, Chalkboard SE, Bradley Hand, Segoe Print, Comic Sans MS, cursive"}}"##.utf8))
        let sketch = try XCTUnwrap(deck.drawingStyle)
        XCTAssertEqual(sketch.font(size: 26), .custom("GalleryInk-Regular", fixedSize: 26).weight(.regular))
        let face = try XCTUnwrap(UIFont(name: "GalleryInk-Regular", size: 26))
        XCTAssertEqual(face.familyName, "Gallery Ink")
        XCTAssertEqual(face.fontName, "GalleryInk-Regular")
        XCTAssertEqual(sketch.font(size: 36, weight: .bold), .custom(face.fontName, fixedSize: 36).weight(.bold))
        XCTAssertEqual(classic.font(size: 26), .system(size: 26, weight: .regular))
        XCTAssertEqual(custom.font(size: 26), .custom("ArialMT", fixedSize: 26).weight(.regular))
    }

    func testDrawingStyleResolvesNativeFontFaces() throws {
        let cursive = try JSONDecoder().decode(ConversationDrawingStyle.self, from: Data(#"{"fontFamily":"MissingFont, cursive"}"#.utf8))
        XCTAssertNotNil(UIFont(name: "ChalkboardSE-Regular", size: 26))
        XCTAssertEqual(cursive.font(size: 26), .custom("ChalkboardSE-Regular", fixedSize: 26).weight(.regular))
        let family = try JSONDecoder().decode(ConversationDrawingStyle.self, from: Data(#"{"fontFamily":"Chalkboard SE, cursive"}"#.utf8))
        XCTAssertEqual(family.font(size: 36, weight: .bold), .custom("ChalkboardSE-Regular", fixedSize: 36).weight(.bold))
    }

    func testDrawingStyleKeepsLegacyVisualsAndSlideDefaults() throws {
        let visual = try JSONDecoder().decode(ConversationVisual.self, from: Data(##"{"id":"old","at":0,"title":"Legacy","kind":"Falstad"}"##.utf8))
        XCTAssertNil(visual.drawingStyle)
        XCTAssertNil(visual.webValue["drawingStyle"])
        let deck = try JSONDecoder().decode(ConversationSlideDeck.self, from: Data(##"{"markdown":"# Legacy"}"##.utf8))
        XCTAssertNil(deck.drawingStyle)
        let style = ConversationDrawingStyle()
        XCTAssertTrue(style.webValue.isEmpty)
        XCTAssertNil(style.inkColor)
        XCTAssertNil(style.paperColor)
        XCTAssertNil(style.fillColor)
        XCTAssertEqual(style.font(size: 26), .system(size: 26, weight: .regular))
        XCTAssertEqual(style.font(size: 44, weight: .bold), .system(size: 44, weight: .bold))
    }

    func testDrawingStyleReachesWebAndSlideBundleWithoutChangingAssets() throws {
        let style: [String: Any] = ["fontFamily": "Chalkboard SE, cursive", "ink": "#203c58", "fill": "#edf5ff", "paper": "#faf9f5", "strokeWidth": 2.5, "roughness": 1.2, "seed": 42]
        let visual = try JSONDecoder().decode(ConversationVisual.self, from: JSONSerialization.data(withJSONObject: ["id": "circuit", "at": 0, "title": "Circuit", "kind": "Falstad", "drawingStyle": style]))
        let forwarded = try XCTUnwrap(visual.webValue["drawingStyle"] as? [String: Any])
        XCTAssertEqual(forwarded as NSDictionary, style as NSDictionary)
        let assets = ["authored.svg": "data:image/svg+xml;base64,PHN2Zy8+", "circuit.txt": "data:application/x-falstad;base64,JCAx"]
        let deck = try JSONDecoder().decode(ConversationSlideDeck.self, from: JSONSerialization.data(withJSONObject: ["markdown": "# Styled\n\n![Circuit](circuit.txt)", "assets": assets, "drawingStyle": style]))
        XCTAssertEqual(deck.drawingStyle, visual.drawingStyle)
        XCTAssertEqual(deck.assets, assets)
        let embedded = ConversationVisual(id: "circuit.txt", at: 0, title: "Circuit", kind: "Falstad", drawingStyle: deck.drawingStyle)
        XCTAssertEqual(embedded.webValue["drawingStyle"] as? NSDictionary, forwarded as NSDictionary)
    }

    func testDrawingStyleDropsUnsafeAndMalformedFields() throws {
        let style = try JSONDecoder().decode(ConversationDrawingStyle.self, from: Data(##"{"fontFamily":"serif; background:url(https://bad)","ink":"url(https://bad)","fill":"#fff","paper":23,"strokeWidth":-1,"roughness":"bad","seed":{}}"##.utf8))
        XCTAssertTrue(style.webValue.isEmpty)
        let partial = try JSONDecoder().decode(ConversationDrawingStyle.self, from: Data(##"{"fontFamily":"Arial, sans-serif","ink":"#12aBcD","paper":"red","roughness":0,"seed":0}"##.utf8))
        XCTAssertEqual(partial.fontFamily, "Arial, sans-serif")
        XCTAssertEqual(partial.ink, "#12aBcD")
        XCTAssertNil(partial.paper)
        XCTAssertEqual(partial.roughness, 0)
        XCTAssertEqual(partial.seed, 0)
        XCTAssertEqual(partial.inkColor, Color(red: 18 / 255, green: 171 / 255, blue: 205 / 255))
        let scalar = try JSONDecoder().decode(ConversationVisual.self, from: Data(##"{"id":"bad","at":0,"title":"Safe","kind":"Falstad","drawingStyle":false}"##.utf8))
        XCTAssertTrue(scalar.drawingStyle?.webValue.isEmpty == true)
    }

    func testDrawingStyleFontFallbacksAndNumericBounds() throws {
        let style = try JSONDecoder().decode(ConversationDrawingStyle.self, from: Data(##"{"fontFamily":"MissingFont, serif","strokeWidth":1e100,"roughness":-3,"seed":1e100}"##.utf8))
        XCTAssertEqual(style.font(size: 36, weight: .bold), .system(size: 36, weight: .bold, design: .serif))
        XCTAssertNil(style.strokeWidth)
        XCTAssertNil(style.roughness)
        XCTAssertNil(style.seed)
        let maximum = try JSONDecoder().decode(ConversationDrawingStyle.self, from: Data(##"{"strokeWidth":100,"roughness":10,"seed":4294967295}"##.utf8))
        XCTAssertEqual(maximum.strokeWidth, 100)
        XCTAssertEqual(maximum.roughness, 10)
        XCTAssertEqual(maximum.seed, Double(UInt32.max))
        let unknown = try JSONDecoder().decode(ConversationDrawingStyle.self, from: Data(##"{"fontFamily":"MissingFont"}"##.utf8))
        XCTAssertEqual(unknown.font(size: 26), .system(size: 26, weight: .regular))
        for font in ["Arial\n", "Arial\"", "Arial\\", "Arial</style>", String(repeating: "A", count: 257)] {
            let rejected = try JSONDecoder().decode(ConversationDrawingStyle.self, from: JSONSerialization.data(withJSONObject: ["fontFamily": font]))
            XCTAssertNil(rejected.fontFamily)
        }
    }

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
