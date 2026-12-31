import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif

@main
struct Smoke {
    static func main() throws {
        let mermaid = try ConversationDiagrams.mermaid("""
        flowchart LR
            command[Command] --> check{Safe?}
            check -->|Yes| run[Run]
            check -->|No| review[Review]
        """)
        let graphviz = try ConversationDiagrams.graphviz("""
        digraph SafeBash {
            rankdir=LR;
            command [label="Command café"];
            command -> check;
            check -> run [label="safe"];
            check -> review [label="needs review"];
        }
        """)
        // Read the returned buffers after the FFI call and input lifetimes end.
        for svg in [mermaid, graphviz] {
            let text = String(decoding: svg, as: UTF8.self)
            precondition(text.contains("<svg") && text.contains("</svg>"), "Expected SVG")
            precondition(XMLParser(data: svg).parse(), "Expected well-formed XML")
        }
        precondition(String(decoding: mermaid, as: UTF8.self).contains(">Command</text>"))
        precondition(String(decoding: graphviz, as: UTF8.self).contains("Command café"))
        try expectError { try ConversationDiagrams.mermaid("not a diagram") }
        try expectError { try ConversationDiagrams.graphviz("digraph {") }
        try expectError { try ConversationDiagrams.mermaid("") }
        try expectError { try ConversationDiagrams.graphviz("") }
        print("Swift Mermaid and Graphviz SVG/error smoke tests passed")
    }

    private static func expectError(_ render: () throws -> Data) throws {
        do {
            _ = try render()
            preconditionFailure("Expected a render error")
        } catch let error as ConversationDiagrams.RenderError {
            precondition(!error.message.isEmpty, "Expected an error message")
            precondition(error.localizedDescription == error.message)
        }
    }
}
