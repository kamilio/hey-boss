use base64::{Engine, engine::general_purpose::STANDARD};
use diagram_renderer_rust::render_dot_svg;
use mermaid_rs_renderer::{DiagramKind, RenderOptions, layout::DiagramData};
use std::io::{self, Read, Write};

fn mermaid(input: &str) -> Result<String, Box<dyn std::error::Error>> {
    let options = RenderOptions::modern();
    let parsed = mermaid_rs_renderer::parse_mermaid_strict(input)?;
    let layout =
        mermaid_rs_renderer::compute_layout(&parsed.graph, &options.theme, &options.layout);
    let mut svg = mermaid_rs_renderer::render_svg(&layout, &options.theme, &options.layout);
    let view = mermaid_rs_renderer::measure_svg_dimensions(&layout, &options.layout, None);
    // Requirement rendering translates the whole graph inside its viewBox.
    let (dx, dy) = if layout.kind == DiagramKind::Requirement {
        (
            options.layout.requirement.render_padding_x,
            options.layout.requirement.render_padding_y,
        )
    } else {
        (0.0, 0.0)
    };
    let mut targets = Vec::new();
    let mut add = |label: String, x: f32, y: f32, w: f32, h: f32| {
        if label.trim().is_empty() || ![x, y, w, h].iter().all(|v| v.is_finite()) {
            return;
        }
        let left = ((x + dx - view.viewbox_x) / view.viewbox_width).clamp(0.0, 1.0);
        let top = ((y + dy - view.viewbox_y) / view.viewbox_height).clamp(0.0, 1.0);
        let right = ((x + dx + w - view.viewbox_x) / view.viewbox_width).clamp(0.0, 1.0);
        let bottom = ((y + dy + h - view.viewbox_y) / view.viewbox_height).clamp(0.0, 1.0);
        if right > left && bottom > top {
            targets.push(serde_json::json!({
                "label": label, "x": left, "y": top, "w": right - left, "h": bottom - top
            }));
        }
    };
    for node in layout.nodes.values().filter(|node| !node.hidden) {
        add(
            node.label.lines.join("\n"),
            node.x,
            node.y,
            node.width,
            node.height,
        );
    }
    for group in &layout.subgraphs {
        add(
            group.label.clone(),
            group.x,
            group.y,
            group.width,
            group.height,
        );
    }
    for edge in &layout.edges {
        if edge.points.is_empty()
            || matches!(
                edge.override_style.stroke.as_deref(),
                Some("none" | "transparent")
            )
            || edge.override_style.stroke_width == Some(0.0)
        {
            continue;
        }
        let label = edge
            .label
            .as_ref()
            .map(|label| label.lines.join("\n"))
            .filter(|label| !label.trim().is_empty())
            .unwrap_or_else(|| {
                let name = |id: &String| {
                    layout
                        .nodes
                        .get(id)
                        .map(|node| node.label.lines.join("\n"))
                        .unwrap_or_else(|| id.clone())
                };
                format!("{} → {}", name(&edge.from), name(&edge.to))
            });
        // Include the routed connector, arrowheads, and all its label rectangles.
        let pad = edge.override_style.stroke_width.unwrap_or(2.0).max(8.0) / 2.0;
        let mut left = f32::INFINITY;
        let mut top = f32::INFINITY;
        let mut right = f32::NEG_INFINITY;
        let mut bottom = f32::NEG_INFINITY;
        for &(x, y) in &edge.points {
            left = left.min(x - pad);
            top = top.min(y - pad);
            right = right.max(x + pad);
            bottom = bottom.max(y + pad);
        }
        let anchor = edge.label_anchor.or_else(|| {
            if layout.kind != DiagramKind::Sequence {
                return None;
            }
            let start = edge.points[0];
            let end = edge.points[edge.points.len() - 1];
            edge.label.as_ref().map(|label| {
                (
                    (start.0 + end.0) / 2.0,
                    start.1 - (options.theme.font_size * 0.25).clamp(3.0, 5.0) - label.height / 2.0,
                )
            })
        });
        for (label, anchor) in [
            (&edge.label, anchor),
            (&edge.start_label, edge.start_label_anchor),
            (&edge.end_label, edge.end_label_anchor),
        ] {
            if let (Some(label), Some((x, y))) = (label, anchor) {
                left = left.min(x - label.width / 2.0);
                top = top.min(y - label.height / 2.0);
                right = right.max(x + label.width / 2.0);
                bottom = bottom.max(y + label.height / 2.0);
            }
        }
        add(label, left, top, right - left, bottom - top);
    }
    match &layout.diagram {
        DiagramData::Sequence(sequence) => {
            for node in sequence.footboxes.iter().filter(|node| !node.hidden) {
                add(
                    node.label.lines.join("\n"),
                    node.x,
                    node.y,
                    node.width,
                    node.height,
                );
            }
            for note in &sequence.notes {
                add(
                    note.label.lines.join("\n"),
                    note.x,
                    note.y,
                    note.width,
                    note.height,
                );
            }
        }
        DiagramData::Graph { state_notes } => {
            for note in state_notes {
                add(
                    note.label.lines.join("\n"),
                    note.x,
                    note.y,
                    note.width,
                    note.height,
                );
            }
        }
        DiagramData::Pie(pie) => {
            for slice in &pie.slices {
                if slice.value <= 0.0 {
                    continue;
                }
                let (cx, cy) = pie.center;
                let (mut left, mut top, mut right, mut bottom) = (cx, cy, cx, cy);
                let quarter = std::f32::consts::FRAC_PI_2;
                let start = slice.start_angle.min(slice.end_angle);
                let end = slice.start_angle.max(slice.end_angle);
                let angles = [start, end].into_iter().chain(
                    ((start / quarter).ceil() as i32..=(end / quarter).floor() as i32)
                        .map(|i| i as f32 * quarter),
                );
                for angle in angles {
                    let x = cx + pie.radius * angle.cos();
                    let y = cy + pie.radius * angle.sin();
                    left = left.min(x);
                    top = top.min(y);
                    right = right.max(x);
                    bottom = bottom.max(y);
                }
                add(
                    slice.label.lines.join("\n"),
                    left,
                    top,
                    right - left,
                    bottom - top,
                );
            }
        }
        DiagramData::Gantt(gantt) => {
            for task in &gantt.tasks {
                add(
                    task.label.lines.join("\n"),
                    task.x,
                    task.y,
                    task.width,
                    task.height,
                );
            }
        }
        _ => {}
    }
    let metadata = STANDARD.encode(serde_json::to_vec(&targets)?);
    svg.insert_str(
        svg.rfind("</svg>").ok_or("Missing SVG closing tag")?,
        &format!("<metadata id=\"hey-targets\">{metadata}</metadata>"),
    );
    Ok(svg)
}

fn graphviz(input: &str) -> Result<Vec<u8>, String> {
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
fn main() -> Result<(), Box<dyn std::error::Error>> {
    let mut input = String::new();
    io::stdin().read_to_string(&mut input)?;
    let svg = match std::env::args().nth(1).as_deref() {
        Some("graphviz") => graphviz(&input)?,
        Some("mermaid") => mermaid(&input)?.into_bytes(),
        _ => return Err("Expected graphviz or mermaid".into()),
    };
    io::stdout().write_all(&svg)?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn targets(svg: &str) -> Vec<serde_json::Value> {
        let encoded = svg
            .split_once("<metadata id=\"hey-targets\">")
            .unwrap()
            .1
            .split_once("</metadata>")
            .unwrap()
            .0;
        serde_json::from_slice(&STANDARD.decode(encoded).unwrap()).unwrap()
    }

    #[test]
    fn mermaid_preserves_rendering_and_adds_normalized_targets() {
        for source in [
            "flowchart LR\nA[Input] -->|résumé| B[Output]",
            "sequenceDiagram\nAlice->>Bob: Hi\nNote over Bob: Read this",
            "mindmap\n  root((Root))\n    Child\n    Other",
            "pie\n\"Yes\" : 4\n\"No\" : 2",
            "classDiagram\nAnimal <|-- Duck",
        ] {
            let svg = mermaid(source).unwrap();
            let start = svg.find("<metadata id=\"hey-targets\">").unwrap();
            let original =
                mermaid_rs_renderer::render_with_options(source, RenderOptions::modern()).unwrap();
            assert_eq!(format!("{}</svg>", &svg[..start]), original);
            let targets = targets(&svg);
            assert!(!targets.is_empty(), "{source}");
            for target in targets {
                let n = |key| target[key].as_f64().unwrap();
                assert!(!target["label"].as_str().unwrap().is_empty());
                assert!(n("x") >= 0.0 && n("y") >= 0.0);
                assert!(n("w") > 0.0 && n("h") > 0.0);
                assert!(n("x") + n("w") <= 1.000001);
                assert!(n("y") + n("h") <= 1.000001);
            }
        }
    }

    #[test]
    fn sequence_targets_account_for_negative_viewbox_origin() {
        let source = "sequenceDiagram\nAlice->>Bob: Hello";
        let options = RenderOptions::modern();
        let parsed = mermaid_rs_renderer::parse_mermaid_strict(source).unwrap();
        let layout =
            mermaid_rs_renderer::compute_layout(&parsed.graph, &options.theme, &options.layout);
        let targets = targets(&mermaid(source).unwrap());
        let alice = layout
            .nodes
            .values()
            .find(|node| node.label.lines == ["Alice"])
            .unwrap();
        let target = targets
            .iter()
            .find(|target| target["label"] == "Alice")
            .unwrap();
        let expected_x = (alice.x + 50.0) / (layout.width + 100.0);
        let expected_y = (alice.y + 10.0) / (layout.height + 21.0);
        assert!((target["x"].as_f64().unwrap() - expected_x as f64).abs() < 0.000001);
        assert!((target["y"].as_f64().unwrap() - expected_y as f64).abs() < 0.000001);
        assert!(targets.iter().any(|target| target["label"] == "Hello"));
    }

    #[test]
    fn keeps_duplicate_nodes_and_meaningful_edges_but_skips_invisible_links() {
        let targets = targets(
            &mermaid("flowchart LR\nA[Cache] -->|hit| B[Cache]\nB --> C[Store]\nA ~~~ C").unwrap(),
        );
        assert_eq!(
            targets
                .iter()
                .filter(|target| target["label"] == "Cache")
                .count(),
            2
        );
        assert!(targets.iter().any(|target| target["label"] == "hit"));
        assert!(
            targets
                .iter()
                .any(|target| target["label"] == "Cache → Store")
        );
        assert_eq!(targets.len(), 5);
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
