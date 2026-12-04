use crate::*;

pub fn open(sha: &str) -> Result<()> {
    let review = rpc(json!({"command":"review","sha":sha}))?;
    let url = field(&review, "url")?;
    let result = Command::new("hey-boss")
        .args(["browser", "open", url])
        .output()?;
    let reply: Value = serde_json::from_slice(&result.stdout).unwrap_or(Value::Null);
    if !result.status.success() || !reply["result"]["session"].is_string() {
        return Err(format!(
            "Could not open the commit on the connected Mac: {}",
            reply["error"]["message"]
                .as_str()
                .unwrap_or_else(|| std::str::from_utf8(&result.stderr)
                    .unwrap_or("No browser acknowledgment")
                    .trim())
        )
        .into());
    }
    println!("Opened {url}");
    Ok(())
}
