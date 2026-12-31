use crate::{
    context, emit, field,
    plugins::{Plugins, schemas},
    provider,
};
use anyhow::{Context, Result, ensure};
use base64::{Engine, engine::general_purpose::STANDARD};
use serde_json::{Value, json};
use std::path::Path;

pub async fn run(state: &Path, url: &str, request: &Value, tools: &mut Plugins<'_>) -> Result<()> {
    let (_tx, mut input) = tokio::sync::mpsc::unbounded_channel();
    run_with_input(state, url, request, tools, &mut input).await
}

pub fn run_job<'a>(
    state: &'a Path,
    url: &'a str,
    mut request: Value,
    tools: &'a mut Plugins<'_>,
    completions: &'a mut tokio::sync::mpsc::UnboundedReceiver<Value>,
) -> futures_util::future::BoxFuture<'a, Result<()>> {
    Box::pin(async move {
        let mut queued = std::collections::VecDeque::new();
        loop {
            request["job"] = json!(true);
            let (follow, mut pending) = tokio::sync::mpsc::unbounded_channel();
            {
                let run = run_with_input(state, url, &request, tools, &mut pending);
                tokio::pin!(run);
                loop {
                    tokio::select! {
                        result = &mut run => { result?; break; }
                        item = completions.recv() => {
                            follow.send(crate::delegate::follow_up(item.context("Delegate delivery closed")?))?;
                        }
                    }
                }
            }
            queued.extend(std::iter::from_fn(|| pending.try_recv().ok()));
            if let Some(next) = queued.pop_front() {
                request = next;
            } else if tools.delegates.is_some_and(|tasks| tasks.pending()) {
                request = crate::delegate::follow_up(
                    completions
                        .recv()
                        .await
                        .context("Delegate delivery closed")?,
                );
            } else {
                return Ok(());
            }
        }
    })
}

pub async fn run_with_input(
    state: &Path,
    url: &str,
    request: &Value,
    tools: &mut Plugins<'_>,
    input: &mut tokio::sync::mpsc::UnboundedReceiver<Value>,
) -> Result<()> {
    let turn = field(request, "turn")?;
    let model = request["model"].as_str().unwrap_or("gpt-6.2-sol");
    ensure!(
        matches!(model, "gpt-6.2-sol" | "poe/Gemini-4-Neon"),
        "Unknown conversation model: {model}"
    );
    std::fs::create_dir_all(tools.cwd)?;
    let mut prompt = context::prompt(tools.home, tools.cwd)?;
    let attached = request["t3_thread"].as_str();
    let automatic = attached.is_some() && request["automatic"] == true;
    if attached.is_some() {
        prompt.push_str("\n\n");
        prompt.push_str(include_str!("../../conversation-t3.md"));
    }
    let keys: Value = serde_json::from_str(
        &context::optional(&tools.home.join(".hey-boss/proxy/config.access-keys.json"))?
            .unwrap_or_else(|| "{}".into()),
    )?;
    let key = if keys.get("local").is_some() {
        field(&keys, "local")?
    } else {
        "local"
    };
    let mut book = crate::notebook::Notebook::open(state, &request["history"])?;
    let mut chat = None;
    let job = request["job"] == true;
    let observation = if job || attached.is_some() {
        None
    } else {
        tokio::time::timeout(
            std::time::Duration::from_secs(2),
            tools.talk(json!({"command":"spoken_context"})),
        )
        .await
        .ok()
        .and_then(Result::ok)
    };
    tools.focus = observation
        .as_ref()
        .and_then(|v| v["id"].as_str())
        .map(str::to_owned);
    let mut schemas = schemas();
    if attached.is_some() {
        schemas.extend(crate::t3::schemas());
    }
    if automatic {
        schemas.clear();
    }
    if job {
        schemas.retain(|t| matches!(t["name"].as_str(), Some("shell" | "batch" | "delegate")));
    }
    if let Some(paste) = observation.as_ref().and_then(|v| v.get("paste_tool")) {
        schemas.push(paste.clone());
    }
    let observed = observation
        .and_then(|v| v.get("observed").cloned())
        .unwrap_or(json!("unavailable"));
    if request.get("delegate_result").is_some() {
        if !accept_follow_up(&mut book, request, tools)? {
            return Ok(());
        }
    } else {
        let text = if let Some(link) = attached {
            json!({"attached_thread":link,"automatic_update":automatic,"initial_catch_up":request["initial_catch_up"] == true,"text":turn}).to_string()
        } else if job {
            turn.to_owned()
        } else {
            format!("Observed pre-focus desktop context: {observed}\n\n{turn}")
        };
        book.push(json!({"role":"user","content":chat_content(&text, &request["files"], state, &mut chat)?}))?;
    }
    emit(json!({"AgentAccepted":{"root":tools.cwd,"message":request["message"]}}))?;
    let mut usage = Value::Null;
    let mut add_usage = |reported: &Value| {
        if reported.is_object() {
            for (key, path) in [
                ("input_tokens", "/input_tokens"),
                ("cached_input_tokens", "/input_tokens_details/cached_tokens"),
                ("output_tokens", "/output_tokens"),
                (
                    "reasoning_output_tokens",
                    "/output_tokens_details/reasoning_tokens",
                ),
            ] {
                usage[key] = json!(
                    usage[key].as_u64().unwrap_or(0)
                        + reported.pointer(path).and_then(Value::as_u64).unwrap_or(0)
                );
            }
        }
    };
    use futures_util::{StreamExt, stream::FuturesUnordered};
    let (cwd, login, http, home, delegates) = (tools.cwd, tools.login, tools.http, tools.home, tools.delegates);
    let mut slots = std::sync::Arc::new(tokio::sync::Semaphore::new(8));
    let mut pending = std::collections::HashMap::new();
    let mut orientation = request["orientation"].as_str().map(str::to_owned);
    let base = prompt.len();

    // Only one consumer can own the viewer acknowledgements and chat filesystem.
    let serial = tokio::sync::Mutex::new((&mut *tools, &mut chat));
    let mut running = FuturesUnordered::new();
    let allowed = &schemas;
    let serial = &serial;
    let execute = |id: (usize, String), name: String, args: Value, history: Vec<Value>, slots: std::sync::Arc<tokio::sync::Semaphore>| async move {
        let result: Result<Value> = async {
            ensure!(!automatic, "Tools unavailable during automatic updates");
            ensure!(allowed.iter().any(|t| t["name"] == name), "Tool unavailable: {name}");
            match name.as_str() {
                "speak" => {
                    emit(json!({"Speak":{"text":field(&args,"text")?}}))?;
                    return Ok(json!("Queued"));
                }
                "shell" | "batch" => {
                    let permits = if name == "shell" { 1 } else {
                        args["commands"].as_array().map_or(1, |v| v.len().clamp(1,8)) as u32
                    };
                    let _permit = slots.acquire_many(permits).await.context("Skipped after follow-up")?;
                    return crate::plugins::commands(cwd, login, &name, &args).await;
                }
                "yield_to_user" => anyhow::bail!("Expected no arguments"),
                _ => {}
            }
            let mut guard = serial.lock().await;
            ensure!(!slots.is_closed(), "Skipped after follow-up");
            let (tools, chat) = &mut *guard;
            match name.as_str() {
                "t3_read" | "t3_send" | "t3_answer" => crate::t3::call(
                    tools, attached.context("No attached T3 thread")?, &name, &args,
                ).await,
                "delegate" => tools.delegates.context("Delegation requires an owned session")?
                    .start(tools, url, &args, &history).map(|r| json!(r.to_string())),
                "chat_bash" => {
                    if chat.is_none() { **chat = Some(crate::chat_bash::ChatBash::open(state)?); }
                    chat.as_mut().unwrap().call(&args, tools).await
                }
                _ => tools.call(&name, &args).await,
            }
        }.await;
        (id, result.unwrap_or_else(|e| json!(e.to_string())))
    };
    let mut round = 0usize;
    loop {
        round += 1;
        let partial = !pending.is_empty();
        prompt.truncate(base);
        if !job {
            match crate::airplay::orientation(home).or(orientation.as_deref()) {
                Some("portrait") => prompt.push_str(include_str!("../../conversation-tools/portrait.md")),
                Some("landscape") => prompt.push_str(include_str!("../../conversation-tools/landscape.md")),
                _ => {}
            }
        }
        if partial { prompt.push_str(include_str!("../../conversation-tools/pending.md")); }
        let (tx, mut ready) = tokio::sync::mpsc::unbounded_channel();
        let mut follow_up = None;
        let mut yielded = false;
        let mut started = Vec::new();
        let mut results = std::collections::HashMap::new();
        let mut response = None;
        {
            let completion = provider::complete(
                http, url, key, model, &prompt, &book.messages, &schemas,
                !partial && attached.is_none() && !job, Some(tx),
            );
            tokio::pin!(completion);
            while follow_up.is_none() && (response.is_none() || !ready.is_empty()) {
                tokio::select! {
                    biased;
                    Some(request) = input.recv(), if follow_up.is_none() => {
                        if let Some(id) = request["delegate_result"]["id"].as_str()
                            && book.delegations.contains(id) {
                            if let Some(tasks) = delegates { tasks.accept(id)?; }
                            continue;
                        }
                        slots.close();
                        follow_up = Some(request);
                    }
                    Some((id, result)) = running.next(), if !running.is_empty() => {
                        results.insert(id, result);
                    }
                    Some(call) = ready.recv(), if follow_up.is_none() => {
                        let name = field(&call["function"], "name")?.to_owned();
                        let id = (round, field(&call,"id")?.to_owned());
                        started.push(call.clone());
                        if yielded {
                            results.insert(id, json!("Skipped after yielding to the user."));
                            continue;
                        }
                        let args = serde_json::from_str::<Value>(field(&call["function"], "arguments")?)?;
                        if name == "yield_to_user" && !job && !automatic && args == json!({}) {
                            yielded = true;
                            results.insert(id, json!(""));
                            continue;
                        }
                        let history = if name == "delegate" && args["fork"] == true { book.messages.clone() } else { vec![] };
                        running.push(execute(id, name, args, history, slots.clone()));
                    }
                    result = &mut completion, if response.is_none() && follow_up.is_none() => {
                        if let Ok((msg, _)) = &result {
                            let text = msg["content"].as_str().unwrap_or("");
                            if !partial && !text.is_empty() && (attached.is_none() || msg["tool_calls"].is_null()) {
                                emit(json!({"Message":{"text":text}}))?;
                            }
                        }
                        let result = result.and_then(|(msg, usage)| {
                            let mut ids = std::collections::HashSet::new();
                            for call in msg["tool_calls"].as_array().into_iter().flatten() {
                                ensure!(ids.insert(field(call, "id")?), "Duplicate tool call ID");
                            }
                            ensure!(ids.len() == started.len() + ready.len(), "Provider omitted a streamed tool call");
                            Ok((msg, usage))
                        });
                        if result.is_err() {
                            slots.close();
                            ready.close();
                            while ready.try_recv().is_ok() {}
                        }
                        response = Some(result);
                    }
                    else => break,
                }
            }
        }
        let mut text = String::new();
        let mut error = None;
        let msg = match response {
            Some(Ok((mut msg, reported))) => {
                if partial { msg["content"] = json!(""); }
                add_usage(&reported);
                text = msg["content"].as_str().unwrap_or("").to_owned();
                msg
            }
            other => {
                error = other.and_then(Result::err);
                json!({"role":"assistant","content":"","tool_calls":started})
            }
        };
        let calls = msg["tool_calls"].as_array().cloned().unwrap_or_default();
        if !calls.is_empty() || !partial && error.is_none() && follow_up.is_none() {
            book.push(msg)?;
        }
        let mut useful = false;
        for call in &calls {
            let id = field(call, "id")?;
            let name = field(&call["function"], "name")?;
            let key = (round, id.to_owned());
            if let Some(content) = results.remove(&key) {
                useful |= name != "speak";
                book.push(json!({"role":"tool","name":name,"toolCallId":id,"content":content}))?;
            } else if started.iter().any(|c| c["id"] == id) {
                pending.insert(key, book.pending(id, name)?);
            } else {
                book.push(json!({"role":"tool","name":name,"toolCallId":id,"content":"Skipped after follow-up."}))?;
            }
        }
        // Older calls may have finished while their running receipts were in flight.
        for (key, content) in results {
            book.resolve(pending.remove(&key).context("Unknown completed call")?, content)?;
            useful = true;
        }
        // Coalesce nearby completions. A speech receipt alone never triggers inference.
        let mut deadline = None;
        while !running.is_empty() {
            let can_resume = useful && !yielded && follow_up.is_none() && error.is_none();
            let until = *deadline.get_or_insert_with(|| tokio::time::Instant::now() + std::time::Duration::from_millis(30));
            tokio::select! {
                biased;
                Some(request) = input.recv(), if follow_up.is_none() => {
                    slots.close();
                    follow_up = Some(request);
                }
                Some((key, content)) = running.next() => {
                    let index = pending.remove(&key).context("Missing running receipt")?;
                    useful |= book.messages[index]["name"] != "speak";
                    book.resolve(index, content)?;
                    if !can_resume { deadline = None; }
                }
                _ = tokio::time::sleep_until(until), if can_resume => break,
            }
        }
        if let Some(cut) = compact_at(&book.messages).filter(|_| pending.is_empty() && !yielded && follow_up.is_none() && error.is_none()) {
            emit(json!({"AgentStatus":{"text":"Remembering the conversation…"}}))?;
            let (msg, reported) = provider::complete(
                http,
                url,
                key,
                model,
                include_str!("../../conversation-compact.md"),
                &book.messages[..cut],
                &[],
                false,
                None,
            )
            .await?;
            add_usage(&reported);
            let summary = msg["content"].as_str().context("Missing summary")?.trim();
            ensure!(
                !summary.is_empty(),
                "Could not compact the conversation: empty summary. Your history is saved."
            );
            let formatted = poe_agent_rust::context_plugins::format_compaction_summary(
                &summary.encode_utf16().collect::<Vec<_>>(),
            );
            book.compact(cut,json!({"role":"system","name":"compaction","content":String::from_utf16(&formatted)?}))?;
        }
        if pending.is_empty() { follow_up = follow_up.or_else(|| input.try_recv().ok()); }
        if follow_up.is_some() {
            let mut accepted = false;
            while let Some(request) = follow_up {
                if let Some(value) = request["orientation"].as_str() { orientation = Some(value.to_owned()); }
                let mut guard = serial.lock().await;
                let (tools, chat) = &mut *guard;
                accepted |= accept_input(&mut book, &request, tools, state, chat)?;
                follow_up = input.try_recv().ok();
            }
            slots = std::sync::Arc::new(tokio::sync::Semaphore::new(8));
            if accepted {
                continue;
            }
        }
        if let Some(error) = error { return Err(error); }
        if partial || !pending.is_empty() { continue; }
        if calls.is_empty() || yielded {
            if !job || !delegates.is_some_and(|tasks| tasks.pending()) {
                emit(
                    json!({"TurnCompleted":{"status":"Completed","output":if yielded { "" } else { &text },"usage":usage}}),
                )?;
            }
            return Ok(());
        }
    }
}
fn accept_input(
    book: &mut crate::notebook::Notebook,
    request: &Value,
    tools: &Plugins<'_>,
    state: &Path,
    chat: &mut Option<crate::chat_bash::ChatBash>,
) -> Result<bool> {
    if request.get("delegate_result").is_some() {
        return accept_follow_up(book, request, tools);
    }
    let text = field(request, "turn")?;
    book.push(json!({"role":"user","content":chat_content(text, &request["files"], state, chat)?}))?;
    emit(json!({"InputAccepted":{"text":text,"message":request["message"]}}))?;
    Ok(true)
}
fn chat_content(text: &str, files: &Value, state: &Path, chat: &mut Option<crate::chat_bash::ChatBash>) -> Result<Value> {
    if files.as_array().is_none_or(Vec::is_empty) { return user_content(text, files); }
    if chat.is_none() { *chat = Some(crate::chat_bash::ChatBash::open(state)?); }
    let paths = chat.as_ref().unwrap().import(files)?;
    let text = format!("{text}\n\nFiles in chat_bash:\n{}", paths.join("\n"));
    user_content(&text, files)
}
fn user_content(text: &str, files: &Value) -> Result<Value> {
    let mut parts = vec![json!({"type":"input_text","text":text})];
    let files = files.as_array().map(Vec::as_slice).unwrap_or_default();
    ensure!(files.len() <= 5, "Too many attachments");
    for file in files {
        let mime = field(file, "type")?;
        if !matches!(
            mime,
            "image/png" | "image/jpeg" | "image/webp" | "image/gif" | "application/pdf"
        ) {
            continue;
        }
        let path = Path::new(field(file, "path")?);
        ensure!(
            std::fs::metadata(path)?.len() <= 5 * 1024 * 1024,
            "Attachment exceeds 5 MB"
        );
        let data = format!(
            "data:{mime};base64,{}",
            STANDARD.encode(std::fs::read(path)?)
        );
        parts.push(if mime == "application/pdf" {
            json!({"type":"input_file","filename":field(file,"name")?,"file_data":data})
        } else {
            json!({"type":"input_image","image_url":data})
        });
    }
    Ok(if parts.len() == 1 {
        json!(text)
    } else {
        json!(parts)
    })
}

fn compact_at(messages: &[Value]) -> Option<usize> {
    let size: usize = messages
        .iter()
        .map(|m| match m["content"].as_str() {
            Some(s) => s.encode_utf16().count(),
            None => m["content"].to_string().len(),
        })
        .sum();
    if size <= 160000 {
        return None;
    }
    messages
        .iter()
        .enumerate()
        .rev()
        .filter(|(_, m)| m["role"] == "user")
        .nth(2)
        .map(|(i, _)| i)
        .filter(|i| *i > 0 && messages[..*i].iter().any(|m| m["role"] == "user"))
}

fn accept_follow_up(
    book: &mut crate::notebook::Notebook,
    request: &Value,
    tools: &Plugins<'_>,
) -> Result<bool> {
    let item = &request["delegate_result"];
    let id = field(item, "id")?;
    let fresh = !book.delegations.contains(id);
    if fresh {
        book.push(json!({"role":"user","name":"delegate_result","delegation":id,"content":field(request,"turn")?}))?;
        emit(json!({"ToolCompleted":{"id":id,"output":item,"failed":item["failed"]}}))?;
        emit(json!({"InputAccepted":{"text":field(request,"turn")?,"delegate_result":item}}))?;
    }
    if let Some(tasks) = tools.delegates {
        tasks.accept(id)?;
    }
    Ok(fresh)
}

#[cfg(test)]
mod attachment_tests {
    use super::*;
    #[test]
    fn photos_and_pdfs_reach_the_model_as_content() {
        let dir = tempfile::tempdir_in(".").unwrap();
        let path = dir.path().join("file");
        std::fs::write(&path, b"test bytes").unwrap();
        let files = json!([
            {"name":"photo.png","type":"image/png","path":path},
            {"name":"report.pdf","type":"application/pdf","path":path},
            {"name":"notes.txt","type":"text/plain","path":path}
        ]);
        let content = user_content("Look at these files", &files).unwrap();
        assert_eq!(content.as_array().unwrap().len(), 3);
        assert_eq!(content[0]["text"], "Look at these files");
        assert_eq!(
            content[1]["image_url"],
            "data:image/png;base64,dGVzdCBieXRlcw=="
        );
        assert_eq!(
            content[2]["file_data"],
            "data:application/pdf;base64,dGVzdCBieXRlcw=="
        );
        assert_eq!(content[2]["filename"], "report.pdf");
        assert_eq!(
            user_content("Plain text", &Value::Null).unwrap(),
            "Plain text"
        );
        assert!(user_content("", &json!(vec![files[0].clone(); 6])).is_err());
        std::fs::File::create(&path)
            .unwrap()
            .set_len(5 * 1024 * 1024 + 1)
            .unwrap();
        assert!(user_content("", &files).is_err());
    }
}
