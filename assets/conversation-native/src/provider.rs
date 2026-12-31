use crate::{emit, field};
use anyhow::{Context, Result, bail, ensure};
use futures_util::TryStreamExt;
use serde_json::{Value, json};
use tokio::io::{AsyncBufReadExt, BufReader};
use tokio_util::io::StreamReader;

pub fn input(messages: &[Value]) -> Result<Vec<Value>> {
    let mut input = Vec::new();
    for m in messages {
        match field(m, "role")? {
            "tool" => {
                let output = if let Some(parts) = m["content"].as_array() {
                    let mut result = vec![];
                    for p in parts {
                        let part = match field(p, "type")? {
                            "text" => json!({"type": "input_text", "text": p["text"]}),
                            "image" => {
                                let url = format!(
                                    "data:{};base64,{}",
                                    field(p, "mimeType")?,
                                    field(p, "data")?
                                );
                                json!({"type": "input_image", "image_url": url})
                            }
                            kind => bail!("Unknown tool output: {kind}"),
                        };
                        result.push(part);
                    }
                    json!(result)
                } else {
                    m["content"].clone()
                };
                input.push(json!({"type":"function_call_output","call_id":field(m,"toolCallId")?,"output":output}));
            }
            role @ ("system" | "user" | "assistant") => {
                if !m["content"].is_null() && m["content"] != "" {
                    input.push(json!({"role":role,"content":m["content"]}));
                }
                for c in m["tool_calls"].as_array().into_iter().flatten() {
                    input.push(json!({"type":"function_call","name":field(&c["function"],"name")?,"call_id":field(c,"id")?,"arguments":c["function"]["arguments"]}));
                }
            }
            other => bail!("Unknown history role {other}"),
        }
    }
    Ok(input)
}
fn function_call(item: &Value) -> Result<Value> {
    Ok(json!({"id":field(item,"call_id")?, "type":"function",
        "function":{"name":field(item,"name")?, "arguments":item["arguments"]}}))
}

pub async fn complete(
    client: &reqwest::Client,
    url: &str,
    key: &str,
    model: &str,
    prompt: &str,
    messages: &[Value],
    tools: &[Value],
    speak: bool,
    ready_calls: Option<tokio::sync::mpsc::UnboundedSender<Value>>,
) -> Result<(Value, Value)> {
    let chat = model == "poe/Gemini-4-Neon";
    let body = if chat {
        let mut history = vec![json!({"role":"system","content":prompt})];
        history.extend(chat_messages(messages)?);
        let mut body = json!({"model":model,"messages":history,"thinking_level":"low","stream":true,"stream_options":{"include_usage":true}});
        if !tools.is_empty() {
            body["tools"] = json!(
                tools
                    .iter()
                    .map(|tool| {
                        let mut function = tool.clone();
                        function.as_object_mut().unwrap().remove("type");
                        json!({"type":"function","function":function})
                    })
                    .collect::<Vec<_>>()
            );
        }
        body
    } else {
        json!({"model":model,"instructions":prompt,"input":input(messages)?,"tools":tools,"stream":true,"store":false,"reasoning":{"effort":"low"},"text":{"verbosity":"low"}})
    };
    let endpoint = if chat {
        format!(
            "{}/chat/completions",
            url.strip_suffix("/responses")
                .context("Invalid conversation endpoint")?
        )
    } else {
        url.to_owned()
    };
    let res = client
        .post(endpoint)
        .timeout(std::time::Duration::from_secs(180))
        .bearer_auth(key)
        .json(&body)
        .send()
        .await?;
    if !res.status().is_success() {
        bail!(
            "Conversation provider: HTTP {}: {}",
            res.status(),
            res.text().await?
        );
    }
    let stream = StreamReader::new(res.bytes_stream().map_err(std::io::Error::other));
    let mut lines = BufReader::new(stream).lines();
    let mut data = String::new();
    let mut items = vec![];
    let mut delta = String::new();
    let mut calls = std::collections::BTreeMap::<u64, Value>::new();
    let mut sent = std::collections::HashMap::new();
    let mut ready = |call: &Value| -> Result<()> {
        let Some(tx) = &ready_calls else { return Ok(()) };
        let id = field(call, "id")?;
        let args = field(&call["function"], "arguments")?;
        let signature = (field(&call["function"], "name")?.to_owned(), args.trim().to_owned());
        if let Some(previous) = sent.get(id) {
            ensure!(previous == &signature, "Provider changed a completed tool call");
        } else {
            serde_json::from_str::<Value>(args)?;
            sent.insert(id.to_owned(), signature);
            tx.send(call.clone())?;
        }
        Ok(())
    };
    let mut pending = std::collections::HashMap::new();
    let mut finished = false;
    let mut usage = Value::Null;
    loop {
        let line = lines.next_line().await?;
        if let Some(s) = line.as_deref().filter(|s| !s.is_empty()) {
            if let Some(s) = s.strip_prefix("data:") {
                data.push_str(s.strip_prefix(' ').unwrap_or(s));
                data.push('\n');
            }
            continue;
        }
        if chat && (data.trim() == "[DONE]" || (line.is_none() && data.trim().is_empty())) {
            ensure!(finished, "Conversation stream ended before completion");
            let mut message = json!({"role":"assistant","content":delta});
            if !calls.is_empty() {
                for call in calls.values() {
                    ensure!(
                        !field(call, "id")?.is_empty()
                            && !field(&call["function"], "name")?.is_empty(),
                        "Incomplete tool call"
                    );
                    serde_json::from_str::<Value>(field(&call["function"], "arguments")?)?;
                    ready(call)?;
                }
                message["tool_calls"] = json!(calls.into_values().collect::<Vec<_>>());
            }
            return Ok((message, usage));
        }
        if !data.trim().is_empty() && data.trim() != "[DONE]" {
            let event: Value = serde_json::from_str(&data)?;
            if chat {
                if let Some(error) = event.get("error") {
                    bail!("Conversation provider: {error}");
                }
                if let Some(reported) = event.get("usage").filter(|v| v.is_object()) {
                    usage = json!({"input_tokens":reported["prompt_tokens"],"output_tokens":reported["completion_tokens"],"input_tokens_details":reported["prompt_tokens_details"],"output_tokens_details":reported["completion_tokens_details"]});
                }
                for choice in event["choices"].as_array().into_iter().flatten() {
                    if choice["index"].as_u64().unwrap_or(0) != 0 {
                        continue;
                    }
                    let change = &choice["delta"];
                    if let Some(text) = change["content"].as_str() {
                        delta.push_str(text);
                        if speak {
                            emit(json!({"TextDelta":{"text":text}}))?;
                        }
                    }
                    for part in change["tool_calls"].as_array().into_iter().flatten() {
                        let index = part["index"].as_u64().context("Missing tool call index")?;
                        let call = calls.entry(index).or_insert_with(|| json!({"id":"","type":"function","function":{"name":"","arguments":""}}));
                        for path in ["/id", "/function/name", "/function/arguments"] {
                            if let Some(text) = part.pointer(path).and_then(Value::as_str) {
                                if let Some(Value::String(target)) = call.pointer_mut(path) {
                                    target.push_str(text);
                                }
                            }
                        }
                        // Chat Completions has no per-call done event. Wait for a full object.
                        if field(call, "id").is_ok() && field(&call["function"], "name").is_ok()
                            && let Some(raw) = call["function"]["arguments"].as_str()
                            && raw.trim_end().ends_with('}')
                            && serde_json::from_str::<serde_json::Map<String, Value>>(raw).is_ok()
                        {
                            ready(call)?;
                        }
                    }
                    if let Some(reason) = choice["finish_reason"].as_str() {
                        ensure!(
                            matches!(reason, "stop" | "tool_calls"),
                            "Conversation stopped: {reason}"
                        );
                        finished = true;
                    }
                }
                data.clear();
                continue;
            }
            match event["type"].as_str() {
                Some("response.output_text.delta") => {
                    let s = event["delta"].as_str().context("Invalid text delta")?;
                    delta += s;
                    if speak {
                        emit(json!({"TextDelta":{"text":s}}))?;
                    }
                }
                Some("response.output_item.added") if event["item"]["type"] == "function_call" => {
                    if let Some(id) = event["item"]["id"].as_str() {
                        pending.insert(id.to_owned(), event["item"].clone());
                    }
                }
                Some("response.function_call_arguments.done") => {
                    if let Some(mut item) = event["item_id"].as_str().and_then(|id| pending.remove(id)) {
                        item["arguments"] = event["arguments"].clone();
                        ready(&function_call(&item)?)?;
                    }
                }
                Some("response.output_item.done") => {
                    let item = &event["item"];
                    if item["type"] == "function_call" {
                        ready(&function_call(item)?)?;
                    }
                    items.push(item.clone());
                }
                Some("response.completed") => {
                    if let Some(output) = event["response"]["output"]
                        .as_array()
                        .filter(|x| !x.is_empty())
                    {
                        items = output.clone();
                    }
                    let mut calls = vec![];
                    let mut texts = vec![];
                    for item in items {
                        match item["type"].as_str(){
                        Some("function_call") => {
                            let call = function_call(&item)?;
                            ready(&call)?;
                            calls.push(call);
                        }
                        Some("message") => {
                            for part in item["content"].as_array().into_iter().flatten() {
                                if let Some(text) = part["text"].as_str().or_else(|| part["refusal"].as_str()) {
                                    texts.push(text.to_owned());
                                }
                            }
                        }
                        _=>{}
                    }
                    }
                    let mut msg = json!({"role":"assistant","content":if texts.is_empty(){delta}else{texts.join("\n")}});
                    if !calls.is_empty() {
                        msg["tool_calls"] = json!(calls);
                    }
                    return Ok((msg, event["response"]["usage"].clone()));
                }
                Some("error" | "response.failed" | "response.incomplete") => bail!(
                    "Conversation provider: {}",
                    event
                        .pointer("/response/error/message")
                        .or_else(|| event.get("message"))
                        .unwrap_or(&event)
                ),
                _ => {}
            }
        }
        data.clear();
        ensure!(
            line.is_some(),
            "Conversation stream ended before completion"
        );
    }
}

fn chat_messages(messages: &[Value]) -> Result<Vec<Value>> {
    let mut history = vec![];
    let mut images = vec![];
    for message in messages {
        if message["role"] != "tool" && !images.is_empty() {
            history.push(json!({"role":"user","content":std::mem::take(&mut images)}));
        }
        let mut message = message.clone();
        if message["role"] == "tool" {
            message["tool_call_id"] = message["toolCallId"].take();
            message.as_object_mut().unwrap().remove("toolCallId");
            // Chat Completions tool replies are text; images follow as user content.
            if let Some(parts) = message["content"].as_array() {
                let mut text = vec![];
                for part in parts {
                    match field(part, "type")? {
                        "text" => text.push(field(part, "text")?.to_owned()),
                        "image" => images.push(json!({"type":"image_url","image_url":{"url":format!("data:{};base64,{}",field(part,"mimeType")?,field(part,"data")?)}})),
                        kind => bail!("Unknown tool output: {kind}"),
                    }
                }
                message["content"] = json!(text.join("\n"));
                history.push(message);
                continue;
            }
        } else if let Some(parts) = message["content"].as_array_mut() {
            for part in parts {
                *part = match field(part, "type")? {
                    "input_text" | "output_text" => json!({"type":"text","text":part["text"]}),
                    "input_image" => {
                        json!({"type":"image_url","image_url":{"url":part["image_url"]}})
                    }
                    "input_file" => {
                        json!({"type":"file","file":{"filename":part["filename"],"file_data":part["file_data"]}})
                    }
                    kind => bail!("Unknown message content: {kind}"),
                };
            }
        }
        history.push(message);
    }
    if !images.is_empty() {
        history.push(json!({"role":"user","content":images}));
    }
    Ok(history)
}

#[cfg(test)]
mod tests {
    use super::*;
    use tokio::{
        io::{AsyncReadExt, AsyncWriteExt},
        net::TcpListener,
    };

    #[tokio::test]
    async fn neon_streams_tool_fragments_and_preserves_history_and_usage() -> Result<()> {
        let listener = TcpListener::bind("127.0.0.1:0").await?;
        let url = format!("http://{}/v1/responses", listener.local_addr()?);
        let server = tokio::spawn(async move {
            let (stream, _) = listener.accept().await?;
            let mut stream = BufReader::new(stream);
            let mut header = String::new();
            stream.read_line(&mut header).await?;
            ensure!(header.starts_with("POST /v1/chat/completions "));
            let mut len = 0;
            loop {
                header.clear();
                stream.read_line(&mut header).await?;
                if header == "\r\n" {
                    break;
                }
                if let Some(n) = header.to_lowercase().strip_prefix("content-length:") {
                    len = n.trim().parse()?;
                }
            }
            let mut bytes = vec![0; len];
            stream.read_exact(&mut bytes).await?;
            let request: Value = serde_json::from_slice(&bytes)?;
            let events = [
                json!({"choices":[{"index":0,"delta":{"content":"Checking ","tool_calls":[{"index":0,"id":"call_1","function":{"name":"shell","arguments":"{\"command\":"}}]}}]}),
                json!({"choices":[{"index":0,"delta":{"content":"now.","tool_calls":[{"index":0,"function":{"arguments":"\"pwd\"}"}}]},"finish_reason":"tool_calls"}]}),
                json!({"choices":[],"usage":{"prompt_tokens":12,"completion_tokens":8,"prompt_tokens_details":{"cached_tokens":3}}}),
            ];
            let body = events
                .iter()
                .map(|e| format!("data: {e}\n\n"))
                .collect::<String>()
                + "data: [DONE]\n\n";
            stream
                .write_all(
                    format!(
                        "HTTP/1.1 200 OK\r\nContent-Length: {}\r\n\r\n{body}",
                        body.len()
                    )
                    .as_bytes(),
                )
                .await?;
            Ok::<_, anyhow::Error>(request)
        });
        let messages = vec![
            json!({"role":"user","content":[{"type":"input_text","text":"Inspect"},{"type":"input_image","image_url":"data:image/png;base64,YQ=="},{"type":"input_file","filename":"a.pdf","file_data":"data:application/pdf;base64,Yg=="}]}),
            json!({"role":"assistant","content":"","tool_calls":[{"id":"old","type":"function","function":{"name":"shell","arguments":"{}"}}]}),
            json!({"role":"tool","name":"shell","toolCallId":"old","content":"done"}),
        ];
        let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel();
        let (message, usage) = crate::EVENTS
            .scope(
                tx,
                complete(
                    &reqwest::Client::new(),
                    &url,
                    "test",
                    "poe/Gemini-4-Neon",
                    "Test",
                    &messages,
                    &[json!({"type":"function","name":"shell","parameters":{"type":"object"}})],
                    true,
                    None,
                ),
            )
            .await?;
        assert_eq!(message["content"], "Checking now.");
        assert_eq!(
            message["tool_calls"][0]["function"]["arguments"],
            r#"{"command":"pwd"}"#
        );
        assert_eq!(usage["input_tokens"], 12);
        assert_eq!(usage["input_tokens_details"]["cached_tokens"], 3);
        assert_eq!(rx.try_recv()?["TextDelta"]["text"], "Checking ");
        let request = server.await??;
        assert_eq!(request["model"], "poe/Gemini-4-Neon");
        assert_eq!(request["thinking_level"], "low");
        assert_eq!(
            request["messages"][1]["content"][1]["image_url"]["url"],
            "data:image/png;base64,YQ=="
        );
        assert_eq!(
            request["messages"][1]["content"][2]["file"]["filename"],
            "a.pdf"
        );
        assert_eq!(request["messages"][3]["tool_call_id"], "old");
        assert_eq!(request["tools"][0]["function"]["name"], "shell");
        assert!(request.get("reasoning").is_none());
        Ok(())
    }

    #[tokio::test]
    async fn neon_rejects_truncated_filtered_and_failed_streams() -> Result<()> {
        for body in [
            "data: {\"choices\":[{\"delta\":{\"content\":\"partial\"}}]}\n\ndata: [DONE]\n\n",
            "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"length\"}]}\n\n",
            "data: {\"error\":{\"message\":\"unavailable\"}}\n\n",
        ] {
            let listener = TcpListener::bind("127.0.0.1:0").await?;
            let url = format!("http://{}/v1/responses", listener.local_addr()?);
            let server = tokio::spawn(async move {
                let (mut stream, _) = listener.accept().await.unwrap();
                let mut buf = [0; 8192];
                stream.read(&mut buf).await.unwrap();
                stream
                    .write_all(
                        format!(
                            "HTTP/1.1 200 OK\r\nContent-Length: {}\r\n\r\n{body}",
                            body.len()
                        )
                        .as_bytes(),
                    )
                    .await
                    .unwrap();
            });
            assert!(
                complete(
                    &reqwest::Client::new(),
                    &url,
                    "test",
                    "poe/Gemini-4-Neon",
                    "Test",
                    &[],
                    &[],
                    false,
                    None,
                )
                .await
                .is_err()
            );
            server.await?;
        }
        Ok(())
    }

    #[test]
    fn tool_images_follow_all_tool_results() -> Result<()> {
        let messages = chat_messages(&[
            json!({"role":"tool","toolCallId":"one","content":[{"type":"image","mimeType":"image/png","data":"YQ=="}]}),
            json!({"role":"tool","toolCallId":"two","content":"result"}),
        ])?;
        assert_eq!(messages[0]["tool_call_id"], "one");
        assert_eq!(messages[1]["tool_call_id"], "two");
        assert_eq!(messages[2]["role"], "user");
        Ok(())
    }
}
