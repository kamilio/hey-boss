import Foundation
import HeyCodeCore

struct CodeHighlight: Decodable, Equatable, Sendable {
    let location: Int
    let length: Int
    let light: UInt32
    let dark: UInt32
}

// Parsing has its own executor; it never queues ahead of history reads or writes.
actor CodeHighlighter {
    static let shared = CodeHighlighter()
    private struct Response: Decodable {
        struct Payload: Decodable { let spans: [CodeHighlight] }
        let ok: Bool
        let result: Payload?
        let error: String?
    }

    func highlight(text: String, language: String) throws -> [CodeHighlight] {
        assert(!Thread.isMainThread, "Syntax parsing must stay off the UI thread")
        try Task.checkCancellation()
        let data = try JSONSerialization.data(withJSONObject: ["language": language, "text": text])
        guard let request = String(data: data, encoding: .utf8),
              let raw = request.withCString({ hc_highlight($0) }) else {
            throw CodeError(message: "The syntax highlighter returned no response")
        }
        defer { hc_free(raw) }
        try Task.checkCancellation()
        let response = try JSONDecoder().decode(Response.self, from: Data(bytes: raw, count: strlen(raw)))
        guard response.ok, let result = response.result else {
            throw CodeError(message: response.error ?? "Code highlighting failed")
        }
        return result.spans
    }
}
