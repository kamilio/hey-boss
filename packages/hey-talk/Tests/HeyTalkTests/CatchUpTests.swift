import XCTest
@testable import HeyTalk

final class CatchUpTests: XCTestCase {
    func testViewerDocumentUsesItsSnapshotAndKeepsPlaybackAcrossEdits() async throws {
        try SpeechSettings.validate(["catch-up", "--document"])
        let source = try CatchUpSource.document(["id": "file:///notes/Plan.md", "title": "Plan", "text": "# Current draft\n\n<iframe src=\"chart.html\"></iframe>"])
        let passage = try await source.passage()
        XCTAssertEqual(passage.note, "Plan\n\n# Current draft\n\n<iframe src=\"chart.html\"></iframe>")
        XCTAssertTrue(source.sameLocation(as: .document(id: "file:///notes/Plan.md", title: "Renamed", text: "Edited")))
        XCTAssertFalse(source.sameLocation(as: .document(id: "file:///archive/Plan.md", title: "Plan", text: "Edited")))
        XCTAssertFalse(source.sameLocation(as: nil))
        XCTAssertThrowsError(try CatchUpSource.document(["id": "note", "title": "Empty", "text": " \n"]))
        XCTAssertThrowsError(try CatchUpSource.document(["title": "Missing identity", "text": "Draft"]))
    }
    func testExplicitThreadKeepsEnvironmentAndRejectsOtherLinks() throws {
        let environment = "00000000-0000-0000-0000-000000000001"
        let link = "t3code://threads/\(environment)/voice-thread"
        XCTAssertEqual(try CatchUpSource.thread(link), .t3(environment: environment, thread: "voice-thread"))
        try SpeechSettings.validate(["catch-up", link])
        XCTAssertThrowsError(try SpeechSettings.validate(["catch-up", "https://example.com"]))
    }
    func testObsidianRecapsOnlyTheOpenMarkdownNote() throws {
        let note = try ObsidianNote(output: "=> [\"Research\",\"Ideas/Launch.md\"]\n\n## Draft\nCurrent edit.\n")
        XCTAssertEqual(note.path, "Ideas/Launch.md")
        XCTAssertEqual(try note.recapText(), "## Draft\nCurrent edit.")
        let empty = try ObsidianNote(output: "=> [\"Research\",\"Empty.md\"]\n \n")
        XCTAssertThrowsError(try empty.recapText())
        let canvas = try ObsidianNote(output: "=> [\"Research\",\"Board.canvas\"]\n")
        XCTAssertThrowsError(try canvas.recapText())
        XCTAssertThrowsError(try ObsidianNote(output: "Error: CLI disabled"))
    }

    func testEditedNoteKeepsPlaybackButAnotherNoteStartsANewRecap() async throws {
        func source(_ path: String, _ body: String) throws -> CatchUpSource {
            .obsidian(try ObsidianNote(output: "=> [\"Research\",\"" + path + "\"]\n" + body))
        }
        let current = try source("Plan.md", "Current edits")
        XCTAssertTrue(current.sameLocation(as: try source("Plan.md", "Earlier draft")))
        XCTAssertFalse(current.sameLocation(as: try source("Archive/Plan.md", "Current edits")))
        let payload = try await current.passage()
        let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(payload)) as? [String: String]
        XCTAssertEqual(json, ["note": "Current edits"])
    }

    func testStreamEmitsCompleteSentencesBeforeCompletionWithoutSplittingDecimals() throws {
        var stream = RecapStream()
        var sentences = [String]()
        func event(_ type: String, _ delta: String = "") throws -> Bool {
            let data = try JSONSerialization.data(withJSONObject: ["type":type, "delta":delta])
            return try stream.receive(String(decoding: data, as: UTF8.self)) { sentences.append($0) }
        }
        _ = try event("response.reasoning_summary_text.delta", "Ignore this.")
        _ = try event("response.output_text.delta", "Revenue grew 3.")
        XCTAssertTrue(sentences.isEmpty)
        _ = try event("response.output_text.delta", "5 percent. Jo")
        XCTAssertEqual(sentences, ["Revenue grew 3.5 percent."])
        _ = try event("response.output_text.delta", " will follow up.\n\n")
        _ = try event("response.output_text.delta", "Mei owns billing.")
        XCTAssertTrue(try event("response.completed"))
        XCTAssertEqual(sentences, ["Revenue grew 3.5 percent.", " Jo will follow up.", "\n\nMei owns billing."])
    }

    func testIncompleteResponseDoesNotSpeakAnUnfinishedThought() throws {
        var stream = RecapStream()
        var spoken = [String]()
        _ = try stream.receive(#"{"type":"response.output_text.delta","delta":"It passed. But the"}"#) { spoken.append($0) }
        XCTAssertThrowsError(try stream.receive(#"{"type":"response.incomplete","response":{"incomplete_details":{"reason":"max_output_tokens"}}}"#) { spoken.append($0) }) { error in
            XCTAssertTrue(error.localizedDescription.contains("output limit"))
        }
        XCTAssertEqual(spoken, ["It passed."])
    }

    func testChannelPagesBackToMeAndNamesSpeakers() async throws {
        var calls = [String]()
        let result = try await SlackTools.catchUp(URL(string: "https://app.slack.com/client/T123/C456")!) { method, p in
            calls.append(method)
            switch method {
            case "auth.test": return ["team_id":"T123","user_id":"ME"]
            case "users.info": return ["user":["profile":["display_name":"Jo"]]]
            default:
                if p["cursor"] == nil { return ["messages":[["ts":"3","user":"U2","text":"Done."]],"response_metadata":["next_cursor":"next"]] }
                return ["messages":[["ts":"2","user":"U2","text":"On it."],["ts":"1","user":"ME","text":"Question"]],"has_more":true]
            }
        }
        XCTAssertEqual(result.lastMessage,"Question")
        XCTAssertEqual(result.replies,"Jo: On it.\nJo: Done.")
        XCTAssertEqual(calls,["auth.test","conversations.history","conversations.history","users.info"])
    }
    func testThreadCanHaveALaterOwnReplyOnNextPage() async throws {
        let url = URL(string: "https://app.slack.com/client/T123/C456/thread/C456-1234567890.123456")!
        let text = try await SlackTools.catchUp(url) { method,p in
            if method == "auth.test" { return ["team_id":"T123","user_id":"ME"] }
            XCTAssertEqual(method,"conversations.replies"); XCTAssertEqual(p["ts"],"1234567890.123456")
            if p["cursor"] == nil { return ["messages":[["ts":"1","user":"ME"],["ts":"2","text":"old"]],"response_metadata":["next_cursor":"next"]] }
            return ["messages":[["ts":"3","user":"ME"],["ts":"4","username":"Build","text":"Passed."]]]
        }
        XCTAssertEqual(text.replies,"Build: Passed.")
    }
}
