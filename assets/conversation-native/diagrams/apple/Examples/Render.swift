import Foundation

@main
struct RenderExample {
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
            command -> check;
            check -> run [label="safe"];
            check -> review [label="needs review"];
        }
        """)
        try mermaid.write(to: URL(fileURLWithPath: "mermaid.svg"))
        try graphviz.write(to: URL(fileURLWithPath: "graphviz.svg"))
    }
}
