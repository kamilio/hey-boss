use crate::{emit, field, media};
use anyhow::{Context, Result, bail, ensure};
use futures_util::future::join_all;
use serde_json::{Value, json};
use std::{path::Path, process::Stdio, time::Duration};
use tokio::{
    io::{AsyncRead, AsyncReadExt, AsyncWriteExt},
    net::UnixStream,
    process::Command,
    sync::mpsc,
    time::timeout,
};
use uuid::Uuid;

fn object(properties: Value, required: &[&str]) -> Value {
    json!({"type":"object","properties":properties,"required":required,"additionalProperties":false})
}
pub fn schemas() -> Vec<Value> {
    let s = json!({"type":"string"});
    let cmd = object(
        json!({"command":s,"description":s}),
        &["command", "description"],
    );
    let image = object(
        json!({"type":s,"mimeType":s,"data":s,"image_url":{"anyOf":[s,object(json!({"url":s}),&["url"])]}}),
        &[],
    );
    [
        ("speak",include_str!("../../conversation-tools/speak.md"),object(json!({"text":s}),&["text"])),
        ("yield_to_user",include_str!("../../conversation-tools/yield_to_user.md"),object(json!({}),&[])),
        ("delegate",include_str!("../../conversation-tools/delegate.md"),object(json!({"request":s,"description":s,"provider":{"type":"string","enum":["poe","t3","claude","codex","pi"],"default":"poe"},"fork":{"type":"boolean"}}),&["request"])),
        ("pronunciation_feedback",include_str!("../../conversation-tools/pronunciation_feedback.md"),object(json!({}),&[])),
        ("shell",include_str!("../../conversation-tools/shell.md"),cmd.clone()),
        ("chat_bash",include_str!("../../conversation-tools/chat_bash.md"),cmd.clone()),
        ("batch",include_str!("../../conversation-tools/batch.md"),object(json!({"commands":{"type":"array","items":cmd,"minItems":1,"maxItems":8}}),&["commands"])),
        ("inspect_window",include_str!("../../conversation-tools/inspect_window.md"),object(json!({"target":s,"mode":{"type":"string","enum":["accessibility","screenshot","both"]}}),&["target","mode"])),
        ("show_media",include_str!("../../conversation-tools/show_media.md"),object(json!({"title":s,"file":s,"url":s,"image":image,"svg":s,"graphviz":s,"mermaid":s,"falstad":s,"drawingStyle":{"type":"string","enum":["classic","sketch"]}}),&[])),
        ("hide_media",include_str!("../../conversation-tools/hide_media.md"),object(json!({}),&[])),
    ].into_iter().map(|(name,description,parameters)|json!({"type":"function","name":name,"description":description.trim(),"parameters":parameters,"strict":false})).collect()
}
async fn output(mut stream: impl AsyncRead + Unpin) -> Result<String> {
    let mut tail = poe_agent_rust::shell_tools::RetainedOutput::default();
    let mut buf = [0; 8192];
    let mut pending = Vec::new();
    loop {
        let n = stream.read(&mut buf).await?;
        if n == 0 {
            break;
        }
        pending.extend_from_slice(&buf[..n]);
        let keep = match std::str::from_utf8(&pending) {
            Err(e) if e.error_len().is_none() => e.valid_up_to(),
            _ => pending.len(),
        };
        tail.append(
            &String::from_utf8_lossy(&pending[..keep])
                .encode_utf16()
                .collect::<Vec<_>>(),
        );
        pending.drain(..keep);
    }
    tail.append(
        &String::from_utf8_lossy(&pending)
            .encode_utf16()
            .collect::<Vec<_>>(),
    );
    Ok(String::from_utf16_lossy(&tail.format()))
}
struct Group(i32);
struct Completion {
    cancelled: Option<Value>,
    events: Option<mpsc::UnboundedSender<Value>>,
}
impl Drop for Completion {
    fn drop(&mut self) {
        if let Some(event) = self.cancelled.take() {
            if let Some(events) = &self.events {
                let _ = events.send(event);
            } else {
                let _ = emit(event);
            }
        }
    }
}
impl Drop for Group {
    fn drop(&mut self) {
        unsafe {
            libc::kill(-self.0, libc::SIGKILL);
        }
    }
}
async fn shell(cwd: &Path, login: &Path, args: &Value) -> Result<String> {
    let cmd = field(args, "command")?;
    args["description"]
        .as_str()
        .context("Missing description")?;
    let id = Uuid::new_v4().to_string();
    emit(json!({"ToolStarted":{"id":id,"input":args}}))?;
    let mut cancelled = args.clone();
    cancelled["exit_code"] = Value::Null;
    cancelled["aggregatedOutput"] = json!("Command cancelled");
    let mut completion = Completion {
        cancelled: Some(json!({"ToolCompleted":{"id":id,"output":cancelled,"failed":true}})),
        events: crate::EVENTS.try_with(Clone::clone).ok(),
    };
    let mut exit_code = None;
    let result: Result<String> = async {
        let background = std::env::var_os("HEY_BOSS_JOB_RUN").is_some();
        let mut command = Command::new(login);
        if !background {
            command.process_group(0);
        }
        let mut child = command
            .args([
                if background { "-lc" } else { "-ilc" },
                &format!("set +m; trap 'exit 143' TERM;\n{cmd}"),
            ])
            .current_dir(cwd)
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .kill_on_drop(true)
            .spawn()?;
        let pid = child.id().context("Missing shell PID")? as i32;
        let group = (!background).then(|| Group(pid));
        let out = child.stdout.take().unwrap();
        let err = child.stderr.take().unwrap();
        let (s, o, e) = timeout(Duration::from_secs(120), async {
            tokio::try_join!(async { Ok(child.wait().await?) }, output(out), output(err))
        })
        .await
        .context("Command timed out after 120 seconds")??;
        exit_code = s.code();
        std::mem::forget(group);
        let combined = [o.trim_end(), e.trim_end()]
            .into_iter()
            .filter(|s| !s.is_empty())
            .collect::<Vec<_>>()
            .join("\n");
        if exit_code == Some(127) && ["show", "render", "hide"].iter().any(|name| {
            e.lines().any(|line| line.ends_with(&format!("command not found: {name}"))
                || line.ends_with(&format!("{name}: command not found")))
        }) {
            bail!("{combined}\n{}", include_str!("../../conversation-tools/shell-error.md").trim());
        }
        ensure!(s.success(), "{s}: {combined}");
        Ok(if combined.is_empty() {
            "Command completed with no output".into()
        } else {
            combined
        })
    }
    .await;
    let mut out = args.clone();
    out["exit_code"] = json!(exit_code);
    out["aggregatedOutput"] = json!(match &result {
        Ok(s) => s.clone(),
        Err(e) => e.to_string(),
    });
    completion.cancelled = None;
    emit(json!({"ToolCompleted":{"id":id,"output":out,"failed":result.is_err()}}))?;
    result
}
pub struct Plugins<'a> {
    pub delegates: Option<&'a crate::delegate::Delegates>,
    pub cwd: &'a Path,
    pub focus: Option<String>,
    pub home: &'a Path,
    pub login: &'a Path,
    pub resources: &'a Path,
    pub http: &'a reqwest::Client,
    pub acks: &'a mut mpsc::UnboundedReceiver<Value>,
}
impl Plugins<'_> {
    pub async fn present(&mut self, mut data: Value) -> Result<Value> {
        let id = Uuid::new_v4().to_string();
        data["id"] = json!(id);
        emit(json!({"ConversationMedia":data}))?;
        timeout(Duration::from_secs(60), async {
            while let Some(ack) = self.acks.recv().await {
                if ack["id"] == id {
                    if let Some(error) = ack["error"].as_str() {
                        bail!("{error}");
                    }
                    return Ok(ack);
                }
            }
            bail!("Conversation closed")
        })
        .await
        .context("Desktop did not acknowledge the media within 60 seconds")?
    }
    pub async fn talk(&self, request: Value) -> Result<Value> {
        let mut sock = UnixStream::connect(
            self.home
                .join("Library/Application Support/hey-talk/control.sock"),
        )
        .await
        .context("Start Hey Talk on this Mac to use desktop context and paste.")?;
        let line = format!("{request}\n");
        ensure!(
            line.len() < 16384,
            "Text exceeds Hey Talk's command size limit."
        );
        sock.write_all(line.as_bytes()).await?;
        let data: Value = serde_json::from_slice(&media::limited(sock, 8 * 1024 * 1024).await?)?;
        ensure!(
            data["ok"] == true,
            "{}",
            data["error"].as_str().unwrap_or("Desktop request failed")
        );
        Ok(data)
    }
    pub async fn call(&mut self, name: &str, args: &Value) -> Result<Value> {
        match name {
            "paste" => {
                ensure!(
                    args.as_object().is_some_and(|v| v.len() == 1),
                    "Expected only text."
                );
                let text = args["text"].as_str().context("Missing text")?;
                timeout(
                    Duration::from_secs(5),
                    self.talk(json!({"command":"paste_text","focus":self.focus,"text":text})),
                )
                .await??;
                Ok(json!("Pasted without submitting."))
            }
            "pronunciation_feedback" => {
                ensure!(
                    std::env::var("HEY_PRONOUNCE_CHAT_ID").is_ok(),
                    "No current conversation for pronunciation feedback"
                );
                let executable = std::path::PathBuf::from(std::env::var("HOME")?)
                    .join(".local/bin/hey-pronounce");
                let result = timeout(
                    Duration::from_secs(60),
                    Command::new(executable)
                        .args(["feedback", "--sync", "--limit", "5"])
                        .kill_on_drop(true)
                        .output(),
                )
                .await??;
                ensure!(
                    result.status.success(),
                    "{}",
                    String::from_utf8_lossy(&result.stderr)
                );
                Ok(json!(String::from_utf8_lossy(&result.stdout)))
            }
            "shell" | "batch" => commands(self.cwd, self.login, name, args).await,
            "show_media" | "hide_media" => {
                let data = if name == "hide_media" {
                    json!({})
                } else {
                    media::prepare(args, self.cwd, self.home, self.resources, self.http).await?
                };
                let ack = self.present(data.clone()).await?;
                let mut output = match crate::airplay::project(&data, self.home).await {
                    Ok(Some(status)) => format!("OK. AirPlay: {status}"),
                    Ok(None) => "OK".to_owned(),
                    Err(error) => format!("Shown on screen. AirPlay failed: {error}"),
                };
                if let Some(snapshot) = ack["output"].as_str().filter(|_| name == "show_media") {
                    output.push('\n');
                    output.push_str(snapshot);
                }
                Ok(json!(output))
            }
            "inspect_window" => {
                let target = field(args, "target")?;
                let mode = field(args, "mode")?;
                ensure!(
                    matches!(mode, "screenshot" | "accessibility" | "both"),
                    "Unknown inspection mode"
                );
                let id = Uuid::new_v4().to_string();
                let mut input = json!({"command":format!("{mode}: {target}"),"description":format!("Looking at {}.",if target=="active"{"the current window"}else{target})});
                emit(json!({"ToolStarted":{"id":id,"input":input}}))?;
                let result: Result<Value> = timeout(Duration::from_secs(105), async {
                    let req = if target == "spoken" {
                        ensure!(
                            mode == "screenshot",
                            "Use screenshot for the previously observed window."
                        );
                        json!({"command":"spoken_window","focus":self.focus})
                    } else {
                        json!({"command":"inspect_window","mode":mode,"target":target})
                    };
                    self.talk(req).await
                })
                .await
                .unwrap_or_else(|_| Err(anyhow::anyhow!("Hey Talk did not answer.")));
                let result = result.map(|v| {
                    let text = format!(
                        "{}{}",
                        v["source"].as_str().unwrap_or(""),
                        v["text"]
                            .as_str()
                            .filter(|s| !s.is_empty())
                            .map(|s| format!("\n{s}"))
                            .unwrap_or_default()
                    );
                    let mut parts = vec![json!({"type":"text","text":text})];
                    let mut display = text;
                    if let Some(data) = v["jpeg"].as_str().filter(|s| !s.is_empty()) {
                        parts.push(json!({"type":"image","mimeType":"image/jpeg","data":data}));
                        display += "\nScreenshot attached.";
                    }
                    (json!(parts), display)
                });
                input["aggregatedOutput"] = json!(match &result {
                    Ok((_, s)) => s.clone(),
                    Err(e) => e.to_string(),
                });
                emit(json!({"ToolCompleted":{"id":id,"output":input,"failed":result.is_err()}}))?;
                Ok(result?.0)
            }
            _ => bail!("Unknown conversation tool: {name}"),
        }
    }
}

pub async fn commands(cwd: &Path, login: &Path, name: &str, args: &Value) -> Result<Value> {
    match name {
        "shell" => Ok(json!(shell(cwd, login, args).await?)),
        "batch" => {
            let list = args["commands"].as_array().context("Missing commands")?;
            ensure!((1..=8).contains(&list.len()), "batch requires 1–8 commands");
            for a in list {
                field(a, "command")?;
                field(a, "description")?;
            }
            let outputs = join_all(list.iter().map(|a| async {
                let mut out = a.clone();
                match shell(cwd, login, a).await {
                    Ok(s) => out["output"] = json!(s),
                    Err(e) => out["error"] = json!(e.to_string()),
                };
                out
            }))
            .await;
            Ok(json!(serde_json::to_string(&outputs)?))
        }
        _ => unreachable!(),
    }
}
