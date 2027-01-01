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
        let source = "flowchart LR; A[Cache] --> B[Preview]"
        let dot = "digraph { A [label=Cache]; A -> B }"
        let defaultMermaid = try ConversationDiagrams.mermaid(source)
        let classicMermaid = try ConversationDiagrams.mermaid(source, drawingStyle: .classic)
        let defaultGraphviz = try ConversationDiagrams.graphviz(dot)
        let classicGraphviz = try ConversationDiagrams.graphviz(dot, drawingStyle: .classic)
        precondition(defaultMermaid == classicMermaid)
        precondition(defaultGraphviz == classicGraphviz)
        try checkStyles { try ConversationDiagrams.mermaid(source, drawingStyle: $0) }
        try checkStyles { try ConversationDiagrams.graphviz(dot, drawingStyle: $0) }
        let authored = try ConversationDiagrams.graphviz("digraph { A [fillcolor=gold]; A -> B }", drawingStyle: .sketch)
        precondition(String(decoding: authored, as: UTF8.self).contains("fill=\"gold\""))
        try expectError { try ConversationDiagrams.mermaid(source, drawingStyle: .init(strokeWidth: .infinity)) }
        print("Swift Mermaid and Graphviz SVG/style/error smoke tests passed")
    }

    private static func checkStyles(_ render: (ConversationDiagrams.DrawingStyle) throws -> Data) throws {
        let classic = try render(.classic)
        let empty = try render(.init())
        precondition(classic == empty)
        let sketch = try render(.sketch)
        precondition(sketch != classic)
        let repeated = try render(.sketch)
        precondition(sketch == repeated, "Sketch seed must be deterministic")
        let sketchText = String(decoding: sketch, as: UTF8.self)
        precondition(sketchText.contains("Gallery Ink") && sketchText.contains("@font-face"))
        precondition(sketchText.contains("#20232b"))
        precondition(XMLParser(data: sketch).parse())
        let custom = try render(.init(fontFamily: "Custom & <Font>", ink: "#123456", strokeWidth: 3, seed: 19))
        precondition(XMLParser(data: custom).parse(), "Style text must remain escaped")
        precondition(String(decoding: custom, as: UTF8.self).contains("#123456"))
        precondition(ConversationDiagrams.DrawingStyle.classic.fontFamily == nil)
        precondition(ConversationDiagrams.DrawingStyle.sketch.seed == 7)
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
