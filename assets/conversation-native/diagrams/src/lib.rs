use diagram_renderer_rust::{render_dot_svg, render_mermaid_svg};

const LIMIT: usize = 12 * 1024 * 1024;

pub fn mermaid(input: &str) -> Result<String, String> {
    render_mermaid_svg(input, LIMIT)
}

pub fn graphviz(input: &str) -> Result<Vec<u8>, String> {
    render_dot_svg(
        input,
        &[("fontname", "Helvetica"), ("fontsize", "20")],
        &[
            ("fontname", "Helvetica"),
            ("fontsize", "20"),
            ("shape", "box"),
            ("style", "rounded,filled"),
            ("fillcolor", "#edf5ff"),
            ("color", "#7495b8"),
            ("fontcolor", "#203c58"),
        ],
        &[
            ("fontname", "Helvetica"),
            ("fontsize", "20"),
            ("color", "#637f96"),
        ],
    )
}

mod apple;

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn safe_bash_preserves_semantic_groups_and_repeated_labels() {
        let svg = mermaid("flowchart LR\nA[Cache] -->|résumé| B[Cache]").unwrap();
        for expected in [
            r#"class="mmdc-node" data-id="A""#,
            r#"class="mmdc-node" data-id="B""#,
            r#"class="mmdc-edge" data-id="edge_1""#,
            r#"class="mmdc-label-pill""#,
            ">résumé</text>",
        ] {
            assert!(svg.contains(expected), "{expected}");
        }
        assert_eq!(svg.matches(">Cache</text>").count(), 2);
    }

    #[test]
    fn messages_notes_and_slices_stay_selectable() {
        let svg = mermaid("sequenceDiagram\nAlice->>Bob: Hello\nNote over Bob: Read").unwrap();
        assert!(svg.contains(r#"data-id="seq_msg_1""#));
        assert!(svg.contains(r#"class="mmdc-note""#));
        let pie = mermaid("pie\n\"A\": 1\n\"B\": 2").unwrap();
        assert_eq!(pie.matches(r#"class="mmdc-pie-slice""#).count(), 2);
    }

    #[test]
    fn mermaid_rejects_invalid_input() {
        assert!(mermaid("not a diagram").is_err());
    }

    #[test]
    fn preserves_node_style_edge_labels_and_font() {
        let svg = String::from_utf8(
            graphviz(r#"digraph { Source [fillcolor=gold]; Source -> Preview [label="résumé"]; }"#)
                .unwrap(),
        )
        .unwrap();
        for expected in [
            "<svg",
            ">Source<",
            ">Preview<",
            ">résumé<",
            "font-size=\"20",
            "fill=\"gold\"",
        ] {
            assert!(svg.contains(expected), "{svg}");
        }
    }
}
