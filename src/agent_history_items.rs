//! Provider message decoding shared by Hey Code imports and the web conversation reader.
use serde_json::Value;

fn text(value: &Value) -> String {
    match value {
        Value::Null => String::new(),
        Value::String(s) => s.clone(),
        _ => value.to_string(),
    }
}
fn blocks(value: &Value) -> String {
    if let Some(s) = value.as_str() {
        return s.to_owned();
    }
    value
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(|b| {
            b["text"].as_str().map(str::to_owned).or_else(|| {
                matches!(b["type"].as_str(), Some("image" | "input_image"))
                    .then(|| "[Image attachment]".into())
            })
        })
        .collect::<Vec<_>>()
        .join("\n")
}
pub(crate) fn items(provider: &str, record: &Value) -> Vec<(&'static str, String)> {
    if provider == "codex" {
        // event_msg repeats response_item messages and must not create duplicate rows.
        if record["type"] != "response_item" {
            return Vec::new();
        }
        let p = &record["payload"];
        let item = match p["type"].as_str().unwrap_or("") {
            "message" if p["role"] == "user" => ("user", blocks(&p["content"])),
            "message" if p["role"] == "assistant" => ("assistant", blocks(&p["content"])),
            "reasoning" => ("reasoning", blocks(&p["summary"])),
            "function_call" | "custom_tool_call" => (
                "tool",
                format!(
                    "{}\n{}",
                    p["name"].as_str().unwrap_or("Tool"),
                    text(
                        p.get("arguments")
                            .or(p.get("input"))
                            .unwrap_or(&Value::Null)
                    )
                ),
            ),
            "function_call_output" | "custom_tool_call_output" => ("tool", text(&p["output"])),
            "web_search_call" => ("tool", text(&p["action"])),
            _ => return Vec::new(),
        };
        return vec![item];
    }
    // Forwarded child results are not parent assistant messages.
    if !record["parent_tool_use_id"].is_null() {
        return Vec::new();
    }
    let role = match record["type"].as_str() {
        Some("user") => "user",
        Some("assistant") => "assistant",
        _ => return Vec::new(),
    };
    let content = &record["message"]["content"];
    if let Some(s) = content.as_str() {
        return vec![(role, s.to_owned())];
    }
    content
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(|b| {
            Some(match b["type"].as_str()? {
                "text" => (role, text(&b["text"])),
                "thinking" => ("reasoning", text(&b["thinking"])),
                "tool_use" => (
                    "tool",
                    format!(
                        "{}\n{}",
                        b["name"].as_str().unwrap_or("Tool"),
                        text(&b["input"])
                    ),
                ),
                "tool_result" => (
                    "tool",
                    if b["content"].is_array() {
                        blocks(&b["content"])
                    } else {
                        text(&b["content"])
                    },
                ),
                "image" => (role, "[Image attachment]".into()),
                _ => return None,
            })
        })
        .collect()
}
