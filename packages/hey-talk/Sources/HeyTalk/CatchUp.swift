import AppKit
import NaturalLanguage
import TalkCore

enum CatchUpSource: Equatable {
    case t3(environment: String, thread: String), slack(URL), obsidian(ObsidianNote)
    case document(id: String, title: String, text: String)

    static func document(_ value: [String: Any]) throws -> Self {
        guard let id = value["id"] as? String, !id.isEmpty,
              let title = value["title"] as? String,
              let text = value["text"] as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw TalkError("Catch Up needs a document with an id, title, and nonempty text.")
        }
        return .document(id: id, title: title, text: text)
    }

    static func thread(_ value: String) throws -> Self {
        guard let prefix = ["t3code://threads/", "t3code://app/#/"].first(where: value.hasPrefix) else { throw TalkError("Expected a T3 thread link.") }
        let ids = value.dropFirst(prefix.count).split(separator: "/", omittingEmptySubsequences: false)
        guard ids.count == 2, UUID(uuidString: String(ids[0])) != nil, !ids[1].isEmpty,
              ids[1].utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || [95,58,45].contains($0) }) else { throw TalkError("Expected a T3 thread link.") }
        return .t3(environment: String(ids[0]).lowercased(), thread: String(ids[1]))
    }

    @MainActor static func current() async throws -> Self {
        guard let app = FocusedInput.keyboardApp else { throw TalkError("Focus a T3 thread, Slack conversation, or Obsidian note.") }
        if app.bundleIdentifier == "md.obsidian" {
            let note = try await Task.detached { try ConversationContext.obsidianNote(app, focusedOnly: true) }.value
            return .obsidian(note)
        }
        guard let window = ConversationContext.focusedWindow(app) else {
            throw TalkError("Focus a T3 or Slack conversation and allow Hey Talk Accessibility access.")
        }
        switch app.bundleIdentifier {
        case "com.kamilio.kamilcode":
            let document = FocusedInput.read(app: app, forAuto: false)?.document ??
                BrowserPage.page(in: window, deadline: ProcessInfo.processInfo.systemUptime + 0.4)?.url.absoluteString
            if let document, let source = try? thread(document) { return source }
        case "com.tinyspeck.slackmacgap":
            if let path = ConversationContext.slackRoute(app, window: window), let url = URL(string: path) { return .slack(url) }
        default: break
        }
        throw TalkError("Open the T3 thread, Slack conversation, or Obsidian note you want to hear.")
    }

    func sameLocation(as other: Self?) -> Bool {
        if case let .document(id, _, _) = self, case let .document(previous, _, _) = other { return id == previous }
        if case let .obsidian(note) = self, case let .obsidian(previous) = other {
            return note.vault == previous.vault && note.path == previous.path
        }
        return self == other
    }

    func passage() async throws -> SpokenRecap {
        switch self {
        case let .t3(environment, thread): return try await T3Server.shared.catchUp(thread, environment: environment)
        case let .obsidian(note): return SpokenRecap(note: try note.recapText())
        case let .slack(route): return try await SlackTools.catchUp(route, call: SlackAPI().call)
        case let .document(_, title, text): return SpokenRecap(note: title + "\n\n" + text)
        }
    }
}

struct SpokenRecap: Codable {
    var lastMessage: String? = nil
    var replies: String? = nil
    var note: String? = nil
    var status: String? = nil
    var t3UpdateKey: String? = nil

    @MainActor func summarize(onSentence: (String) throws -> Void) async throws {
        let bundle = Bundle.main.bundleURL.pathExtension == "app" ? Bundle.main : Bundle.module
        guard let url = bundle.url(forResource: "catch_up", withExtension: "md") else { throw TalkError("Reinstall Hey Talk to restore the recap prompt.") }
        var request = try ProxyResponses.request()
        var passage = self
        passage.t3UpdateKey = nil
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "model":"gpt-6-luna", "store":false, "stream":true, "reasoning":["effort":"none"],
            "instructions":try String(contentsOf: url, encoding: .utf8), "input":String(decoding: try JSONEncoder().encode(passage), as: UTF8.self)])
        let (bytes, response) = try await URLSession.shared.bytes(for: request)
        guard let http = response as? HTTPURLResponse else { throw TalkError("The recap service is unavailable.") }
        guard (200..<300).contains(http.statusCode) else { throw TalkError("The recap service returned HTTP \(http.statusCode).") }
        var stream = RecapStream()
        for try await line in bytes.lines where line.hasPrefix("data:") {
            try Task.checkCancellation()
            let data = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
            if data == "[DONE]" { break }
            if try stream.receive(data, onSentence: onSentence) { return }
        }
        throw TalkError("The recap connection closed before the response finished.")
    }
}

struct RecapStream {
    private let sentences = NLTokenizer(unit: .sentence)
    private var pending = ""
    private var emitted = false

    mutating func receive(_ data: String, onSentence: (String) throws -> Void) throws -> Bool {
        guard let event = try JSONSerialization.jsonObject(with: Data(data.utf8)) as? [String: Any] else {
            throw TalkError("Invalid recap stream.")
        }
        switch event["type"] as? String {
        case "response.output_text.delta":
            pending += event["delta"] as? String ?? ""
            // Keep the last fragment until the tokenizer sees the next sentence:
            // a delta ending in a period might be half of a decimal or abbreviation.
            while let start = pending.firstIndex(where: { !$0.isWhitespace }) {
                sentences.string = pending
                let range = sentences.tokenRange(at: start)
                guard !range.isEmpty, let end = pending[range].lastIndex(where: { !$0.isWhitespace }) else { break }
                let next = pending.index(after: end)
                let tail = pending[next...]
                guard tail.contains(where: { !$0.isWhitespace }) || tail.contains(where: \.isNewline) else { break }
                try onSentence(String(pending[(emitted ? pending.startIndex : start)..<next]))
                emitted = true
                pending = String(tail)
            }
        case "response.completed":
            if let end = pending.lastIndex(where: { !$0.isWhitespace }) {
                let rest = String(pending[...end])
                try onSentence(emitted ? rest : rest.trimmingCharacters(in: .whitespacesAndNewlines))
                emitted = true
            }
            guard emitted else { throw TalkError("The recap service returned no spoken text.") }
            return true
        case "error", "response.failed":
            throw TalkError("The recap service failed while generating the response.")
        case "response.incomplete":
            let response = event["response"] as? [String: Any]
            let details = response?["incomplete_details"] as? [String: Any]
            if details?["reason"] as? String == "max_output_tokens" {
                throw TalkError("The recap reached the service’s output limit.")
            }
            throw TalkError("The recap service stopped before it finished the response.")
        default: break
        }
        return false
    }
}
