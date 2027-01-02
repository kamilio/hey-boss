use crate::{context, field, notebook::Notebook, provider};
use anyhow::Result;
use serde_json::{Value, json};
use std::path::Path;

/// Sample a copy of the model context. Neither the instruction nor the answer
/// is written to the notebook, and no tools are available to the sample.
pub async fn sample(
    http: &reqwest::Client,
    url: &str,
    home: &Path,
    cwd: &Path,
    state: &Path,
    model: &str,
) -> Result<Option<String>> {
    let mut messages = Notebook::open(state, &Value::Null)?.messages.clone();
    messages
        .push(json!({"role":"user","content":include_str!("../../conversation-suggestion.md")}));
    let keys: Value = serde_json::from_str(
        &context::optional(&home.join(".hey-boss/proxy/config.access-keys.json"))?
            .unwrap_or_else(|| "{}".into()),
    )?;
    let key = if keys.get("local").is_some() {
        field(&keys, "local")?
    } else {
        "local"
    };
    let (message, _) = provider::complete(
        http,
        url,
        key,
        model,
        &context::prompt(home, cwd)?,
        &messages,
        &[],
        false,
        None,
    )
    .await?;
    Ok(text(&message))
}

pub fn text(message: &Value) -> Option<String> {
    if message["tool_calls"]
        .as_array()
        .is_some_and(|calls| !calls.is_empty())
    {
        return None;
    }
    let text = message["content"].as_str()?.trim();
    if text.is_empty()
        || text.chars().count() > 240
        || text.split_whitespace().count() >= 20
        || !text.chars().any(char::is_alphanumeric)
        || text.chars().any(char::is_control)
        || text.starts_with("Delegated task")
        || text.starts_with("Update on pull request #")
    {
        return None;
    }
    Some(text.to_owned())
}
