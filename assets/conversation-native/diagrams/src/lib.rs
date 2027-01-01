pub use diagram_renderer_rust::DrawingStyle;
use diagram_renderer_rust::{render_dot_svg_with_style, render_mermaid_svg_with_style};
use serde::{Deserialize, Serialize};
use serde_json::Value;

#[derive(Serialize, Deserialize)]
#[serde(remote = "DrawingStyle", rename_all = "camelCase", deny_unknown_fields)]
struct Style {
    #[serde(skip_serializing_if = "Option::is_none")]
    font_family: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    ink: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    fill: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    paper: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    stroke_width: Option<f64>,
    #[serde(default)]
    roughness: f64,
    #[serde(default)]
    seed: u32,
}

pub fn parse_style(json: &str) -> Result<DrawingStyle, String> {
    let value: Value = serde_json::from_str(json).map_err(|e| e.to_string())?;
    decode_style(value)
}

fn decode_style(value: Value) -> Result<DrawingStyle, String> {
    let style = match value.as_str() {
        Some("sketch") => DrawingStyle::sketch(),
        Some("classic") => DrawingStyle::default(),
        _ if value.is_object() => Style::deserialize(value).map_err(|e| e.to_string())?,
        _ => return Err("Expected classic, sketch or a drawing style object".into()),
    };
    if !(0.0..=10.0).contains(&style.roughness)
        || style
            .stroke_width
            .is_some_and(|w| !(0.0..=100.0).contains(&w))
        || style
            .font_family
            .as_ref()
            .is_some_and(|f| f.len() > 256 || f.is_empty() || f.chars().any(char::is_control))
    {
        return Err("Invalid drawing style".into());
    }
    for color in [&style.ink, &style.fill, &style.paper]
        .into_iter()
        .flatten()
    {
        if color.len() != 7
            || !color.starts_with('#')
            || !color.as_bytes()[1..].iter().all(u8::is_ascii_hexdigit)
        {
            return Err("Expected #RRGGBB".into());
        }
    }
    Ok(style)
}

pub fn resolve_style(value: &Value) -> Result<Value, String> {
    let style = decode_style(value.clone())?;
    if style == DrawingStyle::default() {
        return Ok(Value::Null);
    }
    if style.font_family.as_ref().is_some_and(|f| {
        f.split(',').any(|family| {
            let name = family.trim_start_matches(' ');
            !name.starts_with(|c: char| c.is_ascii_alphabetic())
                || !name
                    .chars()
                    .all(|c| c.is_ascii_alphanumeric() || " -".contains(c))
        })
    }) {
        return Err("Invalid presentation font".into());
    }
    Style::serialize(&style, serde_json::value::Serializer).map_err(|e| e.to_string())
}

const LIMIT: usize = 12 * 1024 * 1024;

pub fn mermaid(input: &str) -> Result<String, String> {
    mermaid_with_style(input, &DrawingStyle::default())
}

pub fn mermaid_with_style(input: &str, style: &DrawingStyle) -> Result<String, String> {
    render_mermaid_svg_with_style(input, LIMIT, style)
}

pub fn graphviz(input: &str) -> Result<Vec<u8>, String> {
    graphviz_with_style(input, &DrawingStyle::default())
}

pub fn graphviz_with_style(input: &str, style: &DrawingStyle) -> Result<Vec<u8>, String> {
    render_dot_svg_with_style(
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
        style,
    )
}

mod apple;

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn presentation_styles_are_validated_and_round_trip() {
        use serde_json::json;
        for input in [json!("classic"), json!({})] {
            assert_eq!(resolve_style(&input).unwrap(), Value::Null);
        }
        for input in [
            json!("sketch"),
            json!({"fontFamily":"Georgia","ink":"#123456"}),
            json!({"roughness":1.0,"seed":0}),
        ] {
            let resolved = resolve_style(&input).unwrap();
            assert_eq!(resolve_style(&resolved).unwrap(), resolved);
            assert_eq!(
                parse_style(&resolved.to_string()).unwrap(),
                decode_style(input).unwrap()
            );
        }
        for input in [
            json!("unknown"),
            json!({"fontFamily":"Georgia; display:none"}),
            json!({"ink":"url(x)"}),
            json!({"roughness":11}),
            json!({"seed":-1}),
            json!({"strokeWidth":101}),
            json!({"bogus":1}),
        ] {
            assert!(resolve_style(&input).is_err());
        }
    }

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
