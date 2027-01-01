use anyhow::Result;
use base64::{Engine, engine::general_purpose::STANDARD};
use hey_boss_conversation::{
    EVENTS, chat_bash::ChatBash, notebook::Notebook, plugins::Plugins, provider,
};
use serde_json::{Value, json};
use std::{fs, path::Path};
use tokio::sync::mpsc;

const PNG: &str =
    "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAusB9Wl2nS8AAAAASUVORK5CYII=";

async fn call(chat: &mut ChatBash, command: &str) -> Result<(Value, Vec<Value>)> {
    let (events, mut output) = mpsc::unbounded_channel::<Value>();
    let (ack, mut acks) = mpsc::unbounded_channel();
    let renderer = tokio::spawn(async move {
        let mut seen = Vec::new();
        let mut state = json!({});
        while let Some(event) = output.recv().await {
            if let Some(media) = event.get("ConversationMedia") {
                if media["action"] == "show" {
                    state = json!({"file":media["title"],"index":media["slide"].as_u64().unwrap_or(1),"count":2,"snapshot":PNG});
                } else if media["action"] == "hide" {
                    state = json!({});
                }
                let images = if media["action"] == "render"
                    || (media["action"] == "inspect" && state.get("file").is_some())
                {
                    vec![PNG]
                } else {
                    vec![]
                };
                let _ = ack.send(
                    json!({"id":media["id"],"output":"Rendered","images":images,"state":state}),
                );
            }
            seen.push(event);
        }
        seen
    });
    let root = Path::new(env!("CARGO_MANIFEST_DIR"));
    let http = reqwest::Client::new();
    let mut tools = Plugins {
        delegates: None,
        focus: None,
        cwd: root,
        home: root,
        login: Path::new("/bin/sh"),
        resources: Path::new(env!("CARGO_BIN_EXE_conversation-diagram"))
            .parent()
            .unwrap(),
        http: &http,
        acks: &mut acks,
    };
    let result = EVENTS
        .scope(
            events,
            chat.call(
                &json!({"command":command,"description":"Testing chat files."}),
                &mut tools,
            ),
        )
        .await?;
    Ok((result, renderer.await?))
}

#[tokio::test]
async fn files_import_persist_and_remain_isolated() -> Result<()> {
    let dir = tempfile::tempdir_in(".")?;
    let state = dir.path().join("one.agent.json");
    let upload = dir.path().join("upload");
    fs::write(&upload, [0, 255, 17, 32])?;
    let mut chat = ChatBash::open(&state)?;
    assert_eq!(
        chat.import(&json!([{"id":"upload-1","path":upload,"name":"data.bin"}]))?,
        ["/workspace/attachments/upload-1/data.bin"]
    );
    let (output, events) = call(&mut chat, "pwd; base64 attachments/upload-1/data.bin; printf first > note.txt; ln note.txt alias.txt; ln -s note.txt link.txt; mkdir folder; printf private > .hidden; cat /etc/passwd").await?;
    assert!(
        output[0]["text"]
            .as_str()
            .unwrap()
            .starts_with("/workspace\nAP8RIA==")
    );
    assert!(output[0]["text"].as_str().unwrap().contains("Exit code:"));
    let exported = events.iter().find_map(|e| e.get("ChatFiles")).unwrap()["files"]
        .as_array()
        .unwrap();
    assert_eq!(exported.len(), 2);
    assert!(
        exported
            .iter()
            .all(|e| !e["path"].as_str().unwrap().contains("hidden"))
    );
    drop(chat);
    let mut chat = ChatBash::open(&state)?;
    let (output, _) = call(
        &mut chat,
        "printf second > alias.txt; cat link.txt; cat note.txt",
    )
    .await?;
    assert_eq!(output[0]["text"], "secondsecond");
    let mut other = ChatBash::open(&dir.path().join("two.agent.json"))?;
    let (output, _) = call(&mut other, "test ! -e /workspace/note.txt && echo isolated").await?;
    assert_eq!(output[0]["text"], "isolated\n");
    Ok(())
}

#[tokio::test]
async fn media_reads_live_edits_bundles_diagrams_and_returns_persisted_images() -> Result<()> {
    let dir = tempfile::tempdir_in(".")?;
    let state = dir.path().join("chat.json");
    let mut chat = ChatBash::open(&state)?;
    let command = "cat > deck.md <<'EOF'\n# First\n![graph](graph.dot)\n![circuit](test.circuit)\n![inline](data:image/png;base64,YQ==)\n---\n# Second\n```mermaid\ngraph LR; A-->B\n```\n```svg\n<svg xmlns=\"http://www.w3.org/2000/svg\"/>\n```\n```falstad\n$ 1 0.000005 10.2 50 5 50\n```\nEOF\nprintf 'digraph { a -> b }' > graph.dot\nprintf '$ 1 0.000005 10.2 50 5 50' > test.circuit\nshow deck.md --slide 2 --style sketch\ncat .presentation.json\nrender deck.md --slide 1\nshow\nhide\ncat .presentation.json";
    let (content, events) = call(&mut chat, command).await?;
    assert!(
        content[0]["text"]
            .as_str()
            .unwrap()
            .contains("\"file\":\"deck.md\"")
    );
    assert!(content[0]["text"].as_str().unwrap().ends_with("{}"));
    assert_eq!(
        content
            .as_array()
            .unwrap()
            .iter()
            .filter(|v| v["type"] == "image")
            .count(),
        2
    );
    let show = events
        .iter()
        .filter_map(|e| e.get("ConversationMedia"))
        .find(|v| v["action"] == "show")
        .unwrap();
    assert_eq!(show["kind"], "Slides");
    assert_eq!(show["slide"], 2);
    let bundle: Value = serde_json::from_slice(&STANDARD.decode(show["data"].as_str().unwrap())?)?;
    assert_eq!(show["drawingStyle"]["seed"], 7);
    assert_eq!(bundle["drawingStyle"], show["drawingStyle"]);
    let render = events
        .iter()
        .filter_map(|e| e.get("ConversationMedia"))
        .find(|v| v["action"] == "render")
        .unwrap();
    assert!(render.get("drawingStyle").is_none());
    let markdown = bundle["markdown"].as_str().unwrap();
    assert!(!markdown.contains("```"));
    assert!(markdown.contains("![graph](graph.dot)\n\n![circuit](test.circuit)\n\n![inline]"));
    assert!(markdown.contains("\n\n![mermaid]"));
    assert!(markdown.contains("data:image/png;base64,YQ=="));
    let assets = bundle["assets"].as_object().unwrap();
    assert_eq!(assets.len(), 5);
    let inline = assets
        .iter()
        .find(|(path, _)| path.ends_with(".mermaid"))
        .unwrap()
        .1
        .as_str()
        .unwrap();
    let svg = STANDARD.decode(inline.strip_prefix("data:image/svg+xml;base64,").unwrap())?;
    assert!(std::str::from_utf8(&svg)?.contains("Chalkboard SE"));
    assert!(String::from_utf8(svg)?.contains(r#"class="mmdc-node" data-id="A""#));
    assert!(
        assets["graph.dot"]
            .as_str()
            .unwrap()
            .starts_with("data:image/svg+xml;base64,")
    );
    assert!(
        assets["test.circuit"]
            .as_str()
            .unwrap()
            .starts_with("data:application/x-falstad;base64,")
    );
    let entries: Value = serde_json::from_slice(&fs::read(state.with_extension("files.json"))?)?;
    let original = entries["entries"]
        .as_array()
        .unwrap()
        .iter()
        .find(|e| e["path"] == "/workspace/deck.md")
        .unwrap();
    assert!(
        String::from_utf8(STANDARD.decode(original["data"].as_str().unwrap())?)?
            .contains("```mermaid")
    );
    let record = json!({"role":"tool","name":"chat_bash","toolCallId":"call","content":content});
    let mut book = Notebook::open(&state, &Value::Null)?;
    book.push(record.clone())?;
    drop(book);
    let book = Notebook::open(&state, &Value::Null)?;
    let input = provider::input(&book.messages)?;
    assert_eq!(
        input[0]["output"][1]["image_url"],
        format!("data:image/png;base64,{PNG}")
    );
    assert_eq!(book.messages[0], record);
    Ok(())
}

#[tokio::test]
async fn presentation_refresh_unlinks_model_created_links_and_validates_commands() -> Result<()> {
    let dir = tempfile::tempdir_in(".")?;
    let mut chat = ChatBash::open(&dir.path().join("chat.json"))?;
    call(
        &mut chat,
        "echo source > source.md; rm .presentation.json; ln -s source.md .presentation.json",
    )
    .await?;
    let (result, _) = call(&mut chat, "cat source.md; cat .presentation.json; rm .presentation.json; ln source.md .presentation.json; hide; cat source.md; show --slide 1; render; show source.md --slide 0").await?;
    let text = result[0]["text"].as_str().unwrap();
    assert!(text.starts_with("source\n{}Rendered\nsource\n"));
    assert!(text.contains("Slides are numbered from 1"));
    assert!(text.contains("Use show"));
    Ok(())
}

#[tokio::test]
async fn cancelled_execution_preserves_completed_writes_before_reopening() -> Result<()> {
    use std::time::Duration;
    let dir = tempfile::tempdir_in(".")?;
    let state = dir.path().join("chat.json");
    let mut chat = ChatBash::open(&state)?;
    let (events, mut output) = mpsc::unbounded_channel::<Value>();
    let (ack, mut acks) = mpsc::unbounded_channel();
    let root = dir.path();
    let http = reqwest::Client::new();
    let mut tools = Plugins {
        delegates: None,
        focus: None,
        cwd: root,
        home: root,
        login: Path::new("/bin/sh"),
        resources: root,
        http: &http,
        acks: &mut acks,
    };
    let args = json!({"command":"echo saved > saved.txt; show; echo continued > cancelled.txt","description":"Wait for the viewer."});
    {
        let run = EVENTS.scope(events, chat.call(&args, &mut tools));
        tokio::pin!(run);
        let mut inspections = 0;
        tokio::time::timeout(Duration::from_secs(5), async {
            loop {
                tokio::select! {
                    result = &mut run => panic!("Command completed before cancellation: {result:?}"),
                    event = output.recv() => {
                        let event = event.unwrap();
                        if let Some(media) = event.get("ConversationMedia") {
                            inspections += 1;
                            if inspections == 2 { break; }
                            ack.send(json!({"id":media["id"],"state":{}})).unwrap();
                        }
                    }
                }
            }
        }).await?;
        // Drop the running call while its custom command awaits the viewer.
    }
    drop(chat);
    let mut chat = tokio::time::timeout(
        Duration::from_secs(5),
        tokio::task::spawn_blocking(move || ChatBash::open(&state)),
    )
    .await???;
    let (result, _) = call(&mut chat, "cat saved.txt; test ! -e cancelled.txt").await?;
    assert_eq!(result[0]["text"], "saved\n");
    Ok(())
}

#[tokio::test]
async fn drawing_style_is_local_to_each_show() -> Result<()> {
    let dir = tempfile::tempdir_in(".")?;
    let mut chat = ChatBash::open(&dir.path().join("drawing.agent.json"))?;
    let (_, events) = call(
        &mut chat,
        r##"
printf 'flowchart LR\nA[Client] --> B[Server]' > flow.mmd
show flow.mmd
show flow.mmd --style sketch
show flow.mmd --style '{"fontFamily":"Georgia","ink":"#284060"}'
show flow.mmd --style classic
show flow.mmd --style '{"ink":"url(bad)"}'
show flow.mmd --style sketch --style sketch
show flow.mmd
"##,
    )
    .await?;
    let shows: Vec<_> = events
        .iter()
        .filter_map(|e| e.get("ConversationMedia"))
        .filter(|v| v["action"] == "show")
        .collect();
    assert_eq!(shows.len(), 5);
    let svg = |i: usize| {
        String::from_utf8(STANDARD.decode(shows[i]["data"].as_str().unwrap()).unwrap()).unwrap()
    };
    assert_eq!(svg(0), svg(3));
    assert_eq!(svg(0), svg(4));
    assert!(shows[0].get("drawingStyle").is_none());
    assert!(svg(1).contains("Chalkboard SE") && svg(1).contains(" Q "));
    assert!(svg(2).contains("Georgia") && svg(2).contains("#284060"));
    assert!(!svg(2).contains("Chalkboard SE"));
    Ok(())
}
