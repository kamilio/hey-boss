use anyhow::{Context, Result};
use serde_json::{Value, json};
use std::{fs, path::Path, process::Stdio, time::Duration};
use tokio::{
    io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader},
    net::{TcpListener, TcpStream},
};

async fn request(listener: &TcpListener) -> Result<(BufReader<TcpStream>, Value)> {
    let (socket, _) = listener.accept().await?;
    let mut socket = BufReader::new(socket);
    let mut line = String::new();
    let mut length = None;
    loop {
        line.clear();
        anyhow::ensure!(
            socket.read_line(&mut line).await? > 0,
            "Truncated HTTP headers"
        );
        if line == "\r\n" {
            break;
        }
        if let Some(value) = line.to_ascii_lowercase().strip_prefix("content-length:") {
            length = Some(value.trim().parse::<usize>()?);
        }
    }
    let mut body = vec![0; length.context("Missing content length")?];
    socket.read_exact(&mut body).await?;
    Ok((socket, serde_json::from_slice(&body)?))
}

async fn respond(socket: &mut BufReader<TcpStream>, item: Value) -> Result<()> {
    let event = json!({"type":"response.completed","response":{"output":[item]}});
    let body = format!("data: {event}\r\n\r\n");
    socket.write_all(format!(
        "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}", body.len()
    ).as_bytes()).await?;
    Ok(())
}

fn assert_orientation(request: &Value, expected: Option<&str>) {
    let prompt = request["instructions"].as_str().unwrap();
    for marker in ["Portrait display.", "Landscape display."] {
        assert_eq!(
            prompt.matches(marker).count(),
            usize::from(expected == Some(marker)),
            "Unexpected orientation guidance: {prompt}"
        );
        assert!(
            !request["input"].to_string().contains(marker),
            "Orientation must not accumulate in conversation history"
        );
    }
}

#[tokio::test]
async fn process_refreshes_airplay_between_tools_and_orientation_between_sends() -> Result<()> {
    let out = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../out");
    fs::create_dir_all(&out)?;
    let dir = tempfile::tempdir_in(out)?;
    let root = dir.path();
    fs::write(root.join("AGENTS.md"), "")?;
    fs::create_dir_all(root.join(".hey-boss/airplay"))?;
    fs::write(
        root.join(".hey-boss/config.json"),
        json!({"conversation":{"root":root,"shell":"/bin/sh"}}).to_string(),
    )?;
    let routing = root.join(".hey-boss/airplay/threads.json");
    fs::write(&routing, "{}")?;
    let listener = TcpListener::bind("127.0.0.1:0").await?;
    let proxy = format!("http://{}", listener.local_addr()?);
    let mut process = tokio::process::Command::new(env!("CARGO_BIN_EXE_conversation-agent"))
        .arg(root.join("session.json"))
        .current_dir(root)
        .env("HOME", root)
        .env("HEY_BOSS_CHAT_ID", "orientation-test")
        .env("HTTP_PROXY", &proxy)
        .env("http_proxy", &proxy)
        .env("NO_PROXY", "")
        .env("no_proxy", "")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .kill_on_drop(true)
        .spawn()?;
    let mut input = process.stdin.take().unwrap();
    let mut events = BufReader::new(process.stdout.take().unwrap()).lines();
    tokio::time::timeout(Duration::from_secs(10), async {
        input.write_all(b"{\"turn\":\"Check the display.\",\"orientation\":\"portrait\"}\n").await?;
        for (index, expected, routes) in [
            (0, "Portrait display.", json!({"orientation-test":{"name":"TV","id":"tv"}})),
            (1, "Landscape display.", json!({})),
        ] {
            let (mut socket, body) = request(&listener).await?;
            assert_orientation(&body, Some(expected));
            // The held response is the barrier: routing is durable before the tool runs.
            fs::write(&routing, routes.to_string())?;
            respond(&mut socket, json!({
                "type":"function_call", "call_id":format!("orientation_{index}"),
                "name":"shell", "arguments":json!({"command":"true","description":"Check display"}).to_string()
            })).await?;
        }
        let (mut socket, body) = request(&listener).await?;
        assert_orientation(&body, Some("Portrait display."));
        assert_eq!(body["input"].as_array().unwrap().iter()
            .filter(|item| item["type"] == "function_call_output").count(), 2);
        respond(&mut socket, json!({"type":"message","role":"assistant","content":[{"type":"output_text","text":"Done."}]})).await?;
        for next in [
            Some((json!({"turn":"Use the wide display.","orientation":"landscape"}), Some("Landscape display."))),
            Some((json!({"turn":"Continue."}), None)),
            None,
        ] {
            loop {
                let event: Value = serde_json::from_str(&events.next_line().await?.context("Agent exited")?)?;
                anyhow::ensure!(event.get("error").is_none(), "{event}");
                if event.get("TurnCompleted").is_some() {
                    assert_eq!(event["TurnCompleted"]["status"], "Completed");
                    break;
                }
            }
            if let Some((turn, expected)) = next {
                input.write_all(format!("{turn}\n").as_bytes()).await?;
                let (mut socket, body) = request(&listener).await?;
                assert_orientation(&body, expected);
                respond(&mut socket, json!({"type":"message","role":"assistant","content":[{"type":"output_text","text":"Done."}]})).await?;
            }
        }
        Ok::<_, anyhow::Error>(())
    }).await??;
    drop(input);
    assert!(
        tokio::time::timeout(Duration::from_secs(5), process.wait())
            .await??
            .success()
    );
    Ok(())
}
