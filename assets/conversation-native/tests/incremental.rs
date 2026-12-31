use anyhow::Result;
use hey_boss_conversation::{EVENTS, agent, notebook::Notebook, plugins::Plugins, provider};
use serde_json::{Value, json};
use std::{collections::HashSet, fs, path::Path, time::Duration};
use tokio::{
    io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader},
    net::{TcpListener, TcpStream},
    sync::mpsc,
};

async fn request(stream: &mut BufReader<TcpStream>, chat: bool) -> Result<Value> {
    let mut line = String::new();
    stream.read_line(&mut line).await?;
    assert_eq!(
        line.trim_end(),
        if chat {
            "POST /v1/chat/completions HTTP/1.1"
        } else {
            "POST /v1/responses HTTP/1.1"
        }
    );
    let mut length = None;
    loop {
        line.clear();
        assert!(stream.read_line(&mut line).await? > 0);
        if line == "\r\n" {
            break;
        }
        if let Some(value) = line.to_ascii_lowercase().strip_prefix("content-length:") {
            length = Some(value.trim().parse::<usize>()?);
        }
    }
    let mut bytes = vec![0; length.unwrap()];
    stream.read_exact(&mut bytes).await?;
    Ok(serde_json::from_slice(&bytes)?)
}

async fn event(stream: &mut BufReader<TcpStream>, value: Value) -> Result<()> {
    stream
        .write_all(format!("data: {value}\r\n\r\n").as_bytes())
        .await?;
    Ok(())
}

async fn begin(stream: &mut BufReader<TcpStream>, chat: bool, calls: &[Value]) -> Result<()> {
    stream
        .write_all(
            b"HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n",
        )
        .await?;
    for (index, call) in calls.iter().enumerate() {
        event(
            stream,
            if chat {
                json!({"choices":[{"index":0,"delta":{"tool_calls":[{
                    "index":index,"id":call["call_id"],"type":"function",
                    "function":{"name":call["name"],"arguments":call["arguments"]}
                }]}}]})
            } else {
                json!({"type":"response.output_item.done","output_index":index,"item":call})
            },
        )
        .await?;
    }
    Ok(())
}

async fn finish(
    stream: &mut BufReader<TcpStream>,
    chat: bool,
    calls: &[Value],
    text: &str,
) -> Result<()> {
    if chat {
        event(
            stream,
            json!({"choices":[{"index":0,"delta":{"content":text},
                "finish_reason":if calls.is_empty() { "stop" } else { "tool_calls" }}]}),
        )
        .await?;
        stream.write_all(b"data: [DONE]\r\n\r\n").await?;
    } else {
        let mut output = calls.to_vec();
        if !text.is_empty() {
            event(
                stream,
                json!({"type":"response.output_text.delta","delta":text}),
            )
            .await?;
            output.push(json!({"type":"message","role":"assistant",
                "content":[{"type":"output_text","text":text}]}));
        }
        event(
            stream,
            json!({"type":"response.completed","response":{"output":output}}),
        )
        .await?;
    }
    stream.shutdown().await?;
    Ok(())
}

fn shell(id: &str, command: &str) -> Value {
    json!({"type":"function_call","id":format!("item_{id}"),"call_id":id,"name":"shell",
        "arguments":json!({"command":command,"description":id}).to_string()})
}

fn history(request: &Value, chat: bool) -> &[Value] {
    request[if chat { "messages" } else { "input" }]
        .as_array()
        .unwrap()
}

fn assert_pairs(items: &[Value], chat: bool, expected: &[&str]) {
    let mut pending = HashSet::new();
    let mut answered = HashSet::new();
    for item in items {
        if item["type"] == "function_call_output" || item["role"] == "tool" {
            let id = item[if chat { "tool_call_id" } else { "call_id" }]
                .as_str()
                .unwrap();
            assert!(pending.remove(id), "Orphan tool output: {item}");
            assert!(answered.insert(id), "Repeated tool output: {item}");
        } else if item["type"] == "function_call" {
            assert!(pending.insert(item["call_id"].as_str().unwrap()));
        } else {
            assert!(
                pending.is_empty(),
                "Message interrupts tool outputs: {item}"
            );
            for call in item["tool_calls"].as_array().into_iter().flatten() {
                assert!(pending.insert(call["id"].as_str().unwrap()));
            }
        }
    }
    assert!(pending.is_empty(), "Missing tool outputs: {pending:?}");
    assert_eq!(answered, expected.iter().copied().collect());
    assert_eq!(
        items.iter().filter(|item| item["role"] == "user").count(),
        1,
        "Tool completions must retain their native tool role"
    );
}

fn output<'a>(items: &'a [Value], chat: bool, id: &str) -> &'a str {
    let replies: Vec<_> = items
        .iter()
        .filter(|item| {
            (item["type"] == "function_call_output" || item["role"] == "tool")
                && item[if chat { "tool_call_id" } else { "call_id" }] == id
        })
        .collect();
    assert_eq!(replies.len(), 1, "Expected one native result for {id}");
    replies[0][if chat { "content" } else { "output" }]
        .as_str()
        .unwrap()
}

async fn incremental_shells(model: &str) -> Result<()> {
    let dir = tempfile::tempdir_in(std::env::current_dir()?)?;
    let root = dir.path();
    fs::write(root.join("AGENTS.md"), "")?;
    let state = root.join("session.json");
    let listener = TcpListener::bind("127.0.0.1:0").await?;
    let url = format!("http://{}/v1/responses", listener.local_addr()?);
    let chat = model == "poe/Gemini-4-Neon";
    let (completed, mut completions) = mpsc::unbounded_channel();
    let (events, mut emitted) = mpsc::unbounded_channel::<Value>();
    let server = async {
        let (socket, _) = listener.accept().await?;
        let mut stream = BufReader::new(socket);
        let first = request(&mut stream, chat).await?;
        assert_pairs(history(&first, chat), chat, &[]);
        let calls = [
            shell(
                "slow_call",
                "echo run >> slow-runs; touch slow-started; while [ ! -e release-slow ]; do sleep 0.01; done; printf slow-result",
            ),
            shell(
                "fast_call",
                "echo run >> fast-runs; while [ ! -e slow-started ]; do sleep 0.01; done; printf fast-result",
            ),
        ];
        begin(&mut stream, chat, &calls).await?;
        // The fast sibling has finished, but the slow sibling cannot finish yet.
        assert_eq!(completions.recv().await.unwrap(), "fast_call");
        assert!(root.join("slow-started").exists());
        assert!(!root.join("release-slow").exists());
        finish(&mut stream, chat, &calls, "").await?;

        let (socket, _) = listener.accept().await?;
        let mut stream = BufReader::new(socket);
        let second = request(&mut stream, chat).await?;
        let items = history(&second, chat);
        assert_pairs(items, chat, &["slow_call", "fast_call"]);
        assert!(output(items, chat, "fast_call").contains("fast-result"));
        assert_eq!(
            serde_json::from_str::<Value>(output(items, chat, "slow_call"))?,
            json!({"status":"running"})
        );
        assert!(!root.join("release-slow").exists());
        let release = [shell(
            "release_call",
            "echo run >> release-runs; touch release-slow; while [ ! -e release-final ]; do sleep 0.01; done; printf release-result",
        )];
        begin(&mut stream, chat, &release).await?;
        assert_eq!(completions.recv().await.unwrap(), "slow_call");
        finish(&mut stream, chat, &release, "").await?;

        let (socket, _) = listener.accept().await?;
        let mut stream = BufReader::new(socket);
        let third = request(&mut stream, chat).await?;
        let items = history(&third, chat);
        assert_pairs(items, chat, &["slow_call", "fast_call", "release_call"]);
        assert!(output(items, chat, "slow_call").contains("slow-result"));
        assert_eq!(
            serde_json::from_str::<Value>(output(items, chat, "release_call"))?,
            json!({"status":"running"})
        );
        assert!(!root.join("release-final").exists());
        begin(&mut stream, chat, &[]).await?;
        finish(&mut stream, chat, &[], "Premature.").await?;
        // This inference began with a pending result, so its text cannot be final.
        fs::write(root.join("release-final"), "")?;
        assert_eq!(completions.recv().await.unwrap(), "release_call");

        let (socket, _) = listener.accept().await?;
        let mut stream = BufReader::new(socket);
        let fourth = request(&mut stream, chat).await?;
        let items = history(&fourth, chat);
        assert_pairs(items, chat, &["slow_call", "fast_call", "release_call"]);
        for (id, result) in [
            ("slow_call", "slow-result"),
            ("fast_call", "fast-result"),
            ("release_call", "release-result"),
        ] {
            assert!(output(items, chat, id).contains(result));
        }
        assert!(!fourth.to_string().contains("Premature."));
        begin(&mut stream, chat, &[]).await?;
        finish(&mut stream, chat, &[], "Done.").await?;
        Ok::<_, anyhow::Error>(())
    };
    let observe = async {
        let mut seen = Vec::new();
        while let Some(event) = emitted.recv().await {
            if let Some(done) = event.get("ToolCompleted") {
                assert_eq!(done["failed"], false);
                completed
                    .send(done["output"]["description"].as_str().unwrap().to_owned())
                    .unwrap();
            }
            seen.push(event);
        }
        seen
    };
    let (_ack, mut acks) = mpsc::unbounded_channel();
    let http = reqwest::Client::new();
    let mut plugins = Plugins {
        delegates: None,
        focus: None,
        home: root,
        cwd: root,
        login: Path::new("/bin/sh"),
        resources: root,
        http: &http,
        acks: &mut acks,
    };
    let input = json!({"turn":"Run the commands.","model":model});
    let run = EVENTS.scope(events, agent::run(&state, &url, &input, &mut plugins));
    let (result, served, events) = tokio::time::timeout(Duration::from_secs(10), async {
        tokio::join!(run, server, observe)
    })
    .await?;
    result?;
    served?;
    assert!(
        events
            .iter()
            .all(|event| !event.to_string().contains("Premature."))
    );
    let finished: Vec<_> = events
        .iter()
        .filter_map(|event| event.get("TurnCompleted"))
        .collect();
    assert_eq!(finished.len(), 1);
    assert_eq!(finished[0]["status"], "Completed");
    assert_eq!(finished[0]["output"], "Done.");
    assert_eq!(
        events
            .iter()
            .filter(|event| event.get("ToolStarted").is_some())
            .count(),
        3
    );
    for name in ["slow", "fast", "release"] {
        assert_eq!(
            fs::read_to_string(root.join(format!("{name}-runs")))?,
            "run\n"
        );
    }
    let book = Notebook::open(&state, &Value::Null)?;
    let items = provider::input(&book.messages)?;
    assert_pairs(&items, false, &["slow_call", "fast_call", "release_call"]);
    assert!(output(&items, false, "slow_call").contains("slow-result"));
    assert!(
        !items
            .iter()
            .any(|item| item.to_string().contains("Premature."))
    );
    Ok(())
}

#[tokio::test]
async fn responses_replace_pending_results_and_wait_before_final_text() -> Result<()> {
    incremental_shells("gpt-6.2-sol").await
}

#[tokio::test]
async fn neon_replace_pending_results_and_wait_before_final_text() -> Result<()> {
    incremental_shells("poe/Gemini-4-Neon").await
}
