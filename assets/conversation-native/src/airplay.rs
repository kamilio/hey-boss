use anyhow::{Context, Result, ensure};
use base64::{Engine, engine::general_purpose::STANDARD};
use serde_json::Value;
use std::{io::Read, path::Path, process::Stdio, time::Duration};
use tokio::{io::AsyncWriteExt, process::Command, time::timeout};

/// Read fresh routing state so CLI changes are visible during a turn.
/// hey-airplay projects a fixed 1920×1080 canvas; receiver dimensions aren't exposed.
pub fn orientation(home: &Path) -> Option<&'static str> {
    let thread = std::env::var("HEY_BOSS_CHAT_ID").ok()?;
    let file = std::fs::File::open(home.join(".hey-boss/airplay/threads.json")).ok()?;
    let config: Value =
        serde_json::from_reader(std::io::BufReader::new(file.take(1024 * 1024))).ok()?;
    config.get(&thread)?.as_object()?;
    Some("landscape")
}

/// Runs after the normal screen acknowledgement. No process or network for disabled threads.
pub async fn project(data: &Value, home: &Path) -> Result<Option<String>> {
    let Ok(thread) = std::env::var("HEY_BOSS_CHAT_ID") else {
        return Ok(None);
    };
    let path = home.join(".hey-boss/airplay/threads.json");
    let config = match tokio::fs::File::open(path).await {
        Ok(file) => crate::media::limited(file, 1024 * 1024).await?,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(e) => return Err(e.into()),
    };
    let config: Value = serde_json::from_slice(&config)?;
    if config.get(&thread).is_none() {
        return Ok(None);
    }
    ensure!(
        data["kind"] != "Falstad",
        "Interactive circuits cannot be projected as images"
    );
    let cli = std::env::var_os("HEY_BOSS_CLI_PATH").context("HEY_BOSS_CLI_PATH is missing")?;
    let mut command = Command::new(cli);
    command.args(["chat", "airplay"]);
    let bytes = if let Some(encoded) = data["data"].as_str() {
        command.args(["show", "-"]);
        STANDARD.decode(encoded)?
    } else {
        command.arg("hide");
        Vec::new()
    };
    let mut child = command
        .args(["--thread", &thread])
        .env("HOME", home)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true)
        .spawn()?;
    let mut stdin = child.stdin.take().unwrap();
    let stdout = child.stdout.take().unwrap();
    let stderr = child.stderr.take().unwrap();
    let response = timeout(Duration::from_secs(65), async {
        let (_, output, error, status) = tokio::try_join!(
            async {
                stdin.write_all(&bytes).await?;
                drop(stdin);
                Ok::<_, anyhow::Error>(())
            },
            crate::media::limited(stdout, 64 * 1024),
            crate::media::limited(stderr, 64 * 1024),
            async { Ok(child.wait().await?) },
        )?;
        ensure!(
            status.success(),
            "{}",
            String::from_utf8_lossy(&error).trim()
        );
        let result: Value = serde_json::from_slice(&output)?;
        ensure!(result["error"].is_null(), "{}", result["error"]);
        Ok::<_, anyhow::Error>(if result["projecting"] == true {
            "projecting"
        } else {
            "screen only"
        })
    })
    .await
    .context("AirPlay request timed out")??;
    Ok(Some(response.into()))
}
