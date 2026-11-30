//! Small, ephemeral Codex naming requests; no worker or chat session is registered.
use crate::{agent_process::Process, agent_runtime::Provider};
use serde_json::{Value, json};
use std::{
    fs,
    io::{self, Read},
    path::{Path, PathBuf},
    process::Command,
    sync::{
        Arc, LazyLock, Mutex,
        atomic::{AtomicBool, Ordering},
    },
    time::{Duration, Instant},
};

struct Entry {
    key: String,
    result: Option<Value>,
    task: Option<std::thread::JoinHandle<()>>,
}
static CACHE: LazyLock<Arc<Mutex<Vec<Entry>>>> = LazyLock::new(|| Arc::new(Mutex::new(Vec::new())));

pub(crate) struct Shutdown(pub(crate) Arc<AtomicBool>);
impl Drop for Shutdown {
    fn drop(&mut self) {
        self.0.store(true, Ordering::Release);
        let tasks: Vec<_> = CACHE
            .lock()
            .unwrap()
            .drain(..)
            .filter_map(|entry| entry.task)
            .collect();
        for task in tasks {
            let _ = task.join();
        }
    }
}

fn input(node: &str, value: &Value) -> io::Result<Value> {
    if value
        .get("node_id")
        .is_some_and(|v| v.as_str() != Some(node))
    {
        return Err(io::Error::other(
            "Title request belongs to a different machine",
        ));
    }
    let text = value["text"]
        .as_str()
        .filter(|s| !s.trim().is_empty() && s.len() <= 32768)
        .ok_or_else(|| {
            io::Error::other("Title input must contain at most 32 KiB of message text")
        })?;
    let id = value["threadId"]
        .as_str()
        .filter(|s| !s.is_empty() && s.len() <= 512)
        .ok_or_else(|| io::Error::other("Missing title thread identity"))?;
    let project = value["projectTitle"].as_str().unwrap_or("");
    if project.len() > 1024 {
        return Err(io::Error::other("Project title exceeds 1 KiB"));
    }
    Ok(json!({"threadId":id,"text":text,"projectTitle":project}))
}

pub fn request(
    state: &Path,
    node: &str,
    value: &Value,
    cancelled: Arc<AtomicBool>,
) -> io::Result<Value> {
    let input = input(node, value)?;
    Ok(response(node, generate(state, &input, &cancelled)))
}

/// Fleet request handlers return immediately. At most two naming processes run per owner.
pub fn cached_request(
    state: &Path,
    node: &str,
    value: &Value,
    cancelled: Arc<AtomicBool>,
) -> io::Result<Value> {
    let input = input(node, value)?;
    let key = input.to_string();
    let mut cache = CACHE.lock().unwrap();
    if let Some(entry) = cache.iter().find(|entry| entry.key == key) {
        return Ok(entry
            .result
            .clone()
            .unwrap_or_else(|| json!({"ok":true,"node_id":node,"pending":true})));
    }
    if cache.iter().filter(|entry| entry.result.is_none()).count() >= 2 {
        return Ok(json!({"ok":true,"node_id":node,"pending":true}));
    }
    if cache.len() == 32 {
        if let Some(index) = cache.iter().position(|entry| entry.result.is_some()) {
            cache.remove(index);
        }
    }
    cache.push(Entry {
        key: key.clone(),
        result: None,
        task: None,
    });
    let shared = CACHE.clone();
    let pending = json!({"ok":true,"node_id":node,"pending":true});
    let state = state.to_owned();
    let node = node.to_owned();
    let task = std::thread::Builder::new()
        .name("agent-title".into())
        .spawn(move || {
            let result = response(&node, generate(&state, &input, &cancelled));
            if let Some(entry) = shared
                .lock()
                .unwrap()
                .iter_mut()
                .find(|entry| entry.key == key)
            {
                entry.result = Some(result);
            }
        });
    match task {
        Ok(task) => cache.last_mut().unwrap().task = Some(task),
        Err(error) => {
            cache.pop();
            return Err(error);
        }
    }
    Ok(pending)
}
fn response(node: &str, result: io::Result<String>) -> Value {
    match result {
        Ok(title) => json!({"ok":true,"node_id":node,"pending":false,"title":title}),
        Err(error) => json!({"ok":true,"node_id":node,"pending":false,"error":error.to_string()}),
    }
}
fn generate(state: &Path, input: &Value, cancelled: &AtomicBool) -> io::Result<String> {
    let directory = state.join("title-generation");
    fs::create_dir_all(&directory)?;
    let temporary = tempfile::Builder::new()
        .prefix("request-")
        .tempdir_in(directory)?;
    let schema = temporary.path().join("schema.json");
    let output = temporary.path().join("title.json");
    fs::write(&schema, json!({"type":"object","properties":{"title":{"type":"string"}},"required":["title"],"additionalProperties":false}).to_string())?;
    let mut command = Command::new(Provider::Codex.binary()?);
    command
        .current_dir(temporary.path())
        .args([
            "exec",
            "--json",
            "--ephemeral",
            "--skip-git-repo-check",
            "--sandbox",
            "read-only",
            "--config",
            "model_reasoning_effort=\"low\"",
            "--config",
            "web_search=\"disabled\"",
            "--config",
            "features.shell_tool=false",
            "--config",
            "features.hooks=false",
            "--config",
            "features.codex_hooks=false",
        ])
        .arg("--output-schema")
        .arg(schema)
        .arg("--output-last-message")
        .arg(&output);
    // The scratch cwd has no project configuration. Disable each home-configured MCP server.
    if let Some(home) = std::env::var_os("CODEX_HOME")
        .map(PathBuf::from)
        .or_else(|| std::env::var_os("HOME").map(|home| PathBuf::from(home).join(".codex")))
    {
        let path = home.join("config.toml");
        match fs::read_to_string(path) {
            Ok(text) => {
                let config = text
                    .parse::<toml_edit::DocumentMut>()
                    .map_err(io::Error::other)?;
                if let Some(servers) = config
                    .get("mcp_servers")
                    .and_then(toml_edit::Item::as_table_like)
                {
                    let disabled = servers
                        .iter()
                        .map(|(name, _)| {
                            format!("{}={{enabled=false}}", serde_json::to_string(name).unwrap())
                        })
                        .collect::<Vec<_>>()
                        .join(",");
                    command
                        .arg("--config")
                        .arg(format!("mcp_servers={{{disabled}}}"));
                    for (name, _) in servers
                        .iter()
                        .filter(|(name, _)| !name.contains(['.', '=']))
                    {
                        command
                            .arg("--config")
                            .arg(format!("mcp_servers.{name}.enabled=false"));
                    }
                }
            }
            Err(error) if error.kind() == io::ErrorKind::NotFound => {}
            Err(error) => return Err(error),
        }
    }
    command.arg("-");
    let deadline = Instant::now() + Duration::from_secs(45);
    let mut process = Process::spawn(&mut command)?;
    process.send_cancellable(&json!({"instructions":include_str!("agent_title.md"),"project":input["projectTitle"],"message":input["text"]}), deadline, cancelled)?;
    process.close_input();
    loop {
        if cancelled.load(Ordering::Acquire) {
            return Err(io::Error::other("Title generation cancelled"));
        }
        if Instant::now() >= deadline {
            return Err(io::Error::other("Title generation timed out"));
        }
        if let Some(event) = process.receive(Duration::from_millis(100))? {
            if event["type"] == "turn.failed" || event["type"] == "error" {
                return Err(io::Error::other("Codex could not generate a title"));
            }
            if event["type"] == "turn.completed" {
                break;
            }
        }
    }
    while !crate::agent_process::exited(process.pid())? {
        if cancelled.load(Ordering::Acquire) || Instant::now() >= deadline {
            return Err(io::Error::other("Title generation did not exit"));
        }
        std::thread::sleep(Duration::from_millis(10));
    }
    process.stop()?;
    let mut bytes = Vec::new();
    fs::File::open(output)?
        .take(16385)
        .read_to_end(&mut bytes)?;
    if bytes.len() > 16384 {
        return Err(io::Error::other("Generated title exceeded its limit"));
    }
    let value: Value = serde_json::from_slice(&bytes)?;
    let title = value["title"]
        .as_str()
        .unwrap_or("")
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ");
    if title.is_empty()
        || title.chars().count() > 120
        || ["title", "new thread", "new conversation"].contains(&title.to_lowercase().as_str())
    {
        return Err(io::Error::other("Codex returned an invalid title"));
    }
    Ok(title)
}
