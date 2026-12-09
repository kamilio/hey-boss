//! Read-only, bounded Codex history. Scheduler snapshots are never chat history.
#[path = "agent_history_items.rs"]
mod history;
use crate::database::Connection;
use crate::issues::{Error, Result};
use rusqlite::{OpenFlags, OptionalExtension};
use serde_json::{Value, json};
use std::collections::HashSet;
use std::io::{BufRead, BufReader, Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};
use std::time::Duration;

#[derive(Default, serde::Deserialize, serde::Serialize)]
pub struct Window {
    #[serde(default)]
    pub cursor: u64,
    #[serde(default)]
    pub before: Option<u64>,
    #[serde(default)]
    pub latest: bool,
    #[serde(default)]
    pub at: Option<u64>,
}

const PAGE_BYTES: u64 = 1024 * 1024;
const ENTRY_BYTES: u64 = 8 * 1024 * 1024;

fn database(path: &Path) -> Result<Connection> {
    let db = Connection::open_with_flags(path, OpenFlags::SQLITE_OPEN_READ_ONLY)?;
    db.busy_timeout(Duration::from_secs(2))?;
    Ok(db)
}
fn visible(db: &Connection) -> Result<HashSet<String>> {
    Ok(db
        .prepare("SELECT id FROM projects WHERE hidden_at IS NULL")?
        .query_map([], |r| r.get(0))?
        .collect::<rusqlite::Result<_>>()?)
}

pub fn overview() -> Result<Value> {
    compact(
        fleet_overview(crate::fleet::call)?,
        &visible(&database(&crate::issues::database_path()?)?)?,
    )
}
fn fleet_overview(mut call: impl FnMut(&Value) -> Result<Value>) -> Result<Value> {
    let overview = call(&json!({"kind":"overview"}))?;
    let complete = overview["machines"]
        .as_array()
        .into_iter()
        .flatten()
        .flat_map(|m| m["workers"].as_array().into_iter().flatten())
        .flat_map(|w| w["runs"].as_array().into_iter().flatten())
        .all(|run| COMPACT_RUN_FIELDS.iter().all(|key| run.get(*key).is_some()));
    // Older supervisors omit assignment identity from their overview. Retain
    // full-status compatibility until they upgrade; explicit nulls are valid.
    if complete {
        Ok(overview)
    } else {
        call(&json!({"kind":"status"}))
    }
}
fn compact(mut data: Value, projects: &HashSet<String>) -> Result<Value> {
    for machine in data["machines"].as_array_mut().into_iter().flatten() {
        for worker in machine["workers"].as_array_mut().into_iter().flatten() {
            let runs = match worker["runs"].take() {
                Value::Array(runs) => runs,
                _ => vec![],
            };
            let chiefs = match worker["chiefs"].take() {
                Value::Array(chiefs) => chiefs,
                _ => vec![],
            };
            if let Some(object) = worker.as_object_mut() {
                object.retain(|k, _| {
                    matches!(
                        k.as_str(),
                        "id" | "pid"
                            | "config"
                            | "managed"
                            | "retiring"
                            | "intent"
                            | "active"
                            | "job_active"
                            | "free"
                            | "eligible"
                            | "desired_concurrency"
                            | "retry_at"
                            | "error"
                    )
                });
            }
            // Keep bounded worker health alongside the compact task list.
            worker["runs"] = Value::Array(runs_for_project(&runs, projects));
            worker["chiefs"] = Value::Array(runs_for_project(&chiefs, projects));
        }
        if let Some(object) = machine.as_object_mut() {
            object.retain(|k, _| {
                matches!(
                    k.as_str(),
                    "host"
                        | "node"
                        | "hostname"
                        | "state"
                        | "heartbeat"
                        | "role"
                        | "sync"
                        | "sync_observed_at"
                        | "database_errors"
                        | "peer_sync_error"
                        | "conflicts"
                        | "workers"
                        | "desired_revision"
                        | "applied_revision"
                        | "configuration_error"
                        | "projects"
                        | "workspace"
                        | "project_retries"
                )
            });
        }
    }
    data["events"] = json!([]);
    for conflict in data["conflicts"].as_array_mut().into_iter().flatten() {
        if let Some(object) = conflict.as_object_mut() {
            object.remove("saved_change");
        }
    }
    Ok(data)
}
fn runs_for_project(runs: &[Value], projects: &HashSet<String>) -> Vec<Value> {
    runs.iter()
        .filter(|r| projects.contains(r["project_id"].as_str().unwrap_or("")))
        .map(compact_run)
        .collect()
}
const COMPACT_RUN_FIELDS: [&str; 14] = [
    "id",
    "kind",
    "next_at",
    "enabled",
    "project_id",
    "project_name",
    "number",
    "title",
    "session_id",
    "actor_id",
    "model",
    "state",
    "started_at",
    "finished_at",
];
pub(crate) fn compact_run(run: &Value) -> Value {
    let mut value = json!({});
    for key in COMPACT_RUN_FIELDS {
        value[key] = run[key].clone();
    }
    for key in ["summary", "last_event"] {
        value[key] = json!(
            run[key]
                .as_str()
                .unwrap_or("")
                .chars()
                .take(1000)
                .collect::<String>()
        );
    }
    value
}

pub fn conversation(host: &str, run: &str, window: &Window) -> Result<Value> {
    if let Some(id) = run.strip_prefix("native:") {
        if host == "local" {
            let socket = crate::fleet::socket_path()?;
            return owned_conversation(socket.parent().unwrap(), id, window);
        }
        return crate::fleet::call(&json!({"kind":"agent_session","host":host,
            "session":id,"action":"conversation","cursor":window.cursor,
            "before":window.before,"latest":window.latest,"at":window.at}));
    }
    let status = overview()?;
    let machine = status["machines"]
        .as_array()
        .and_then(|ms| {
            ms.iter().find(|m| {
                m["host"] == host
                    || m["hostname"] == host
                    || (run.starts_with("job:") && m["node"] == host)
            })
        })
        .ok_or_else(|| Error::invalid("This device is no longer available"))?;
    let known = machine["workers"]
        .as_array()
        .into_iter()
        .flatten()
        .flat_map(|w| {
            ["runs", "chiefs"]
                .into_iter()
                .flat_map(move |key| w[key].as_array().into_iter().flatten())
        })
        .any(|r| r["id"] == run);
    let db = database(&crate::issues::database_path()?)?;
    if !known && historical_run(&db, machine, run)?.is_none() {
        return Err(Error::invalid("This agent is no longer available"));
    }
    let host = machine["host"].as_str().unwrap_or("");
    if host == "local" {
        let mut result = local_window(run, window)?;
        crate::issues::provenance::enrich_conversation(
            &database(&crate::issues::database_path()?)?,
            run,
            &mut result,
        )?;
        return Ok(result);
    }
    if machine["state"] != "connected" {
        return Err(Error::new(
            "device_disconnected",
            "This device is disconnected. Reconnect to load its conversation.",
        ));
    }
    if !crate::health::remote::valid_host(host) {
        return Err(Error::invalid("Invalid device"));
    }
    // The supervisor already has an authenticated, live connection and enriches
    // the response. Fresh SSH processes can fail from the web service's environment
    // even while that device's heartbeat and saved history are available.
    remote_history(host, run, window, crate::fleet::call)
}

pub(crate) fn owned_conversation(state: &Path, id: &str, window: &Window) -> Result<Value> {
    let page = crate::agent_sessions::conversation(state, id, window)?;
    let provider = page["state"]["provider"].as_str().unwrap_or("codex");
    let ended = page["owner"]["alive"] != true;
    let phase = if page["state"]["outcome_uncertain"] == true || !page["error"].is_null() {
        "failed"
    } else if page["phase"] == "stopped" {
        "stopped"
    } else if ended {
        "completed"
    } else if page["state"]["pending_requests"]
        .as_array()
        .is_some_and(|p| !p.is_empty())
    {
        "needs_input"
    } else {
        "running"
    };
    let messages: Vec<_> = page["events"]
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(|entry| {
            item(
                &json!({"type":"agent_event","provider":provider,"event":entry["event"]}),
                entry["sequence"].as_u64()?,
            )
        })
        .collect();
    Ok(
        json!({"ok":true,"availability":"available","messages":messages,
        "cursor":page["cursor"],"older_cursor":page["older_cursor"],"has_earlier":page["has_earlier"],"has_more":page["has_more"],
        "run":{"id":format!("native:{id}"),"title":"Machine pressure repair","project_name":"Machine health","standalone":true,
        "state":phase,"session_id":page["state"]["session"]["id"],"finished_at":if ended { Some(0) } else { None }}}),
    )
}

fn remote_history(
    host: &str,
    run: &str,
    window: &Window,
    call: impl FnOnce(&Value) -> Result<Value>,
) -> Result<Value> {
    call(&json!({"kind":"conversation","host":host,"run":run,
        "cursor":window.cursor,"before":window.before,"latest":window.latest,"at":window.at}))
}

pub(crate) fn historical_run(db: &Connection, machine: &Value, run: &str) -> Result<Option<Value>> {
    if let Some(node) = machine["node"].as_str()
        && let Some(saved) = crate::issues::provenance::saved_attempt(db, node, run)?
    {
        return Ok(Some(saved));
    }
    if run.starts_with("job:") {
        return Ok(crate::jobs::conversation::saved(db, run)?
            .filter(|r| r["machine"].is_string() && r["machine"] == machine["node"]));
    }
    for host in [machine["host"].as_str(), machine["hostname"].as_str()]
        .into_iter()
        .flatten()
    {
        if let Some(origin) = crate::issues::provenance::referenced(db, host, run)? {
            return if run.starts_with("session:") {
                crate::issues::provenance::saved_run(db, run)
            } else {
                Ok(Some(if origin["run"].is_object() {
                    origin["run"].clone()
                } else {
                    origin
                }))
            };
        }
    }
    Ok(None)
}

pub fn assignment(project: &str, number: i64, agent: &str) -> Result<Value> {
    let db = database(&crate::issues::database_path()?)?;
    let run = if agent.is_empty() {
        crate::issues::provenance::latest_run(&db, project, number)?
    } else {
        crate::issues::provenance::assigned_run(&db, project, number, agent)?
    }
    .ok_or_else(|| Error::invalid("This assignment no longer has a saved Codex session"))?;
    let actor = run["actor_id"].as_str().unwrap_or(agent).to_owned();
    let status = overview()?;
    assignment_entry(
        run,
        &status,
        if agent.is_empty() { &actor } else { agent },
        &crate::issues::identity::machine()?,
    )
}

fn assignment_entry(
    mut run: Value,
    status: &Value,
    agent: &str,
    local_machine: &str,
) -> Result<Value> {
    let local = run["machine"] == local_machine;
    let machine = status["machines"]
        .as_array()
        .and_then(|ms| {
            ms.iter().find(|m| {
                (local && m["host"] == "local")
                    || (!local
                        && (m["node"]
                            .as_str()
                            .is_some_and(|node| run["machine"] == node)
                            || m["host"] == run["host"]
                            || m["hostname"] == run["host"]))
            })
        })
        .ok_or_else(|| Error::invalid("The assignment's device is no longer available"))?;
    // Companion attempts live in the worker snapshot, not this device's run
    // table. Use the same attempt as Workers before falling back to saved history.
    let attempt = machine["workers"]
        .as_array()
        .into_iter()
        .flatten()
        .flat_map(|worker| {
            worker["runs"]
                .as_array()
                .into_iter()
                .flatten()
                .map(move |attempt| (worker, attempt))
        })
        .filter(|(_, attempt)| {
            attempt["project_id"] == run["project_id"]
                && attempt["number"] == run["number"]
                && (attempt["session_id"]
                    .as_str()
                    .is_some_and(|session| !session.is_empty() && run["session_id"] == session)
                    || (attempt["session_id"].is_null() && attempt["actor_id"] == agent))
        })
        .max_by_key(|(_, attempt)| attempt["started_at"].as_i64());
    let mut online = machine["state"] == "connected";
    if let Some((worker, attempt)) = attempt {
        online &= worker["pid"].as_i64().is_some_and(|pid| pid > 0);
        if attempt["started_at"].as_i64() >= run["started_at"].as_i64() {
            run = attempt.clone();
        }
    }
    // Workers may record their launch actor before the session claims the issue.
    // The response remains bound to the assignment authorized above.
    run["actor_id"] = json!(agent);
    let device = json!({"host":machine["host"],"hostname":machine["hostname"],"state":machine["state"],"heartbeat":machine["heartbeat"]});
    Ok(json!({"ok":true,"machine":device,"run":run,"online":online}))
}

pub fn local_window(run: &str, window: &Window) -> Result<Value> {
    let home = std::env::var_os("CODEX_HOME")
        .map(PathBuf::from)
        .or_else(|| std::env::var_os("HOME").map(|h| PathBuf::from(h).join(".codex")))
        .ok_or_else(|| Error::invalid("Codex storage is unavailable"))?;
    window_page(
        &database(&crate::issues::database_path()?)?,
        &home,
        run,
        window,
    )
}
pub(crate) fn valid_session(session: &str) -> bool {
    session.len() == 36
        && session.bytes().enumerate().all(|(i, b)| {
            if [8, 13, 18, 23].contains(&i) {
                b == b'-'
            } else {
                b.is_ascii_hexdigit()
            }
        })
}
use crate::agents::rollout;

/// Best-effort bounded metadata capture on the caller's device, before SSH.
/// Tool text and arguments are deliberately excluded from persisted origins.
pub(crate) fn creation_context(
    session: &str,
) -> (Option<crate::issues::Invocation>, Option<String>) {
    capture_creation_context(session).unwrap_or_default()
}
fn capture_creation_context(
    session: &str,
) -> Option<(Option<crate::issues::Invocation>, Option<String>)> {
    if !valid_session(session) {
        return None;
    }
    let home = std::env::var_os("CODEX_HOME")
        .map(PathBuf::from)
        .or_else(|| std::env::var_os("HOME").map(|h| PathBuf::from(h).join(".codex")))?;
    let (invocation, model) = rollout(&home, session)
        .and_then(|path| creation_context_at(&path))
        .unwrap_or_default();
    Some((invocation, model))
}

pub(crate) fn model_name(value: &str) -> Option<String> {
    let value = value.trim();
    (!value.is_empty() && value.len() <= 256 && !value.chars().any(char::is_control))
        .then(|| value.to_owned())
}

pub(crate) fn pi_home() -> Option<PathBuf> {
    std::env::var_os("PI_CODING_AGENT_DIR")
        .map(PathBuf::from)
        .or_else(|| std::env::var_os("HOME").map(|h| PathBuf::from(h).join(".pi/agent")))
}

pub(crate) fn pi_model(session: &str) -> Option<String> {
    if !valid_session(session) {
        return None;
    }
    let sessions = pi_home()?.join("sessions");
    let mut dirs = vec![std::fs::read_dir(sessions).ok()?];
    let mut entries = 0usize;
    while let Some(dir) = dirs.last_mut() {
        let Some(entry) = dir.next() else {
            dirs.pop();
            continue;
        };
        entries += 1;
        if entries > 4096 {
            break;
        }
        let Ok(entry) = entry else { continue };
        let Ok(kind) = entry.file_type() else {
            continue;
        };
        if kind.is_dir() && dirs.len() < 4 {
            if let Ok(sub) = std::fs::read_dir(entry.path()) {
                dirs.push(sub);
            }
        } else if kind.is_file() {
            let name = entry.file_name();
            let Some(name) = name.to_str().and_then(|n| n.strip_suffix(".jsonl")) else {
                continue;
            };
            if name.ends_with(session)
                && let Some(model) = recovered_pi_model(&entry.path(), session)
            {
                return Some(model);
            }
        }
    }
    None
}

/// A filename alone is not session evidence. Recovery also checks the bounded
/// session header before reading the same bounded tail used by live capture.
pub(crate) fn recovered_model(path: &Path, session: &str) -> Option<String> {
    if !valid_session(session) {
        return None;
    }
    let file = std::fs::File::open(path).ok()?;
    let mut header = Vec::new();
    BufReader::new(file.take(64 * 1024))
        .read_until(b'\n', &mut header)
        .ok()?;
    if header.last() != Some(&b'\n') {
        return None;
    }
    let record: Value = serde_json::from_slice(&header).ok()?;
    if record["type"] != "session_meta" || record["payload"]["id"] != session {
        return None;
    }
    creation_context_at(path)?.1
}

pub(crate) fn recovered_pi_model(path: &Path, session: &str) -> Option<String> {
    if !valid_session(session) {
        return None;
    }
    let file = std::fs::File::open(path).ok()?;
    let mut header = Vec::new();
    BufReader::new(file.take(64 * 1024))
        .read_until(b'\n', &mut header)
        .ok()?;
    if header.last() != Some(&b'\n') {
        return None;
    }
    let record: Value = serde_json::from_slice(&header).ok()?;
    if record["type"] != "session" || record["id"] != session {
        return None;
    }
    pi_model_at(path)
}

fn pi_model_at(path: &Path) -> Option<String> {
    let mut file = std::fs::File::open(path).ok()?;
    let size = file.metadata().ok()?.len();
    let base = size.saturating_sub(ENTRY_BYTES);
    file.seek(SeekFrom::Start(base)).ok()?;
    let mut reader = BufReader::new(file.take(size - base));
    if base > 0 {
        let mut partial = Vec::new();
        reader.read_until(b'\n', &mut partial).ok()?;
    }
    let mut model = None;
    loop {
        let mut line = Vec::new();
        if reader.read_until(b'\n', &mut line).ok()? == 0 {
            break;
        }
        if line.last() != Some(&b'\n') {
            break;
        }
        let Ok(record) = serde_json::from_slice::<Value>(&line) else {
            continue;
        };
        if record["type"] == "model_change" {
            model = record["modelId"].as_str().and_then(model_name);
        } else if record["type"] == "message"
            && record["message"]["role"] == "assistant"
            && let Some(m) = record["message"]["model"].as_str().and_then(model_name)
        {
            model = Some(m);
        }
    }
    model
}

fn creation_context_at(path: &Path) -> Option<(Option<crate::issues::Invocation>, Option<String>)> {
    let mut file = std::fs::File::open(path).ok()?;
    let size = file.metadata().ok()?.len();
    let base = size.saturating_sub(ENTRY_BYTES);
    file.seek(SeekFrom::Start(base)).ok()?;
    // Snapshot the tail length: concurrent appends and oversized tool output
    // cannot make this best-effort capture read or allocate without a bound.
    let mut reader = BufReader::new(file.take(size - base));
    let mut offset = base;
    if base > 0 {
        let mut partial = Vec::new();
        reader.read_until(b'\n', &mut partial).ok()?;
        offset += partial.len() as u64;
    }
    let mut found = None;
    let mut model = None;
    loop {
        let record_offset = offset;
        let mut line = Vec::new();
        if reader.read_until(b'\n', &mut line).ok()? == 0 {
            break;
        }
        if line.last() != Some(&b'\n') {
            break;
        }
        offset += line.len() as u64;
        let Ok(record) = serde_json::from_slice::<Value>(&line) else {
            continue;
        };
        if record["type"] == "turn_context" {
            model = record["payload"]["model"].as_str().and_then(model_name);
        }
        if record["type"] == "response_item"
            && matches!(
                record["payload"]["type"].as_str(),
                Some("function_call" | "custom_tool_call")
            )
        {
            found = Some(crate::issues::Invocation {
                offset: record_offset,
                call_id: record["payload"]["call_id"]
                    .as_str()
                    .filter(|s| !s.is_empty() && s.len() <= 256)
                    .map(str::to_owned),
            });
        }
    }
    Some((found, model))
}
#[cfg(test)]
fn page(db: &Connection, home: &Path, run: &str, cursor: u64) -> Result<Value> {
    window_page(
        db,
        home,
        run,
        &Window {
            cursor,
            ..Window::default()
        },
    )
}
pub(crate) fn window_page(
    db: &Connection,
    home: &Path,
    run: &str,
    window: &Window,
) -> Result<Value> {
    let cursor = window.cursor;
    let metadata = crate::issues::provenance::saved_run(db, run)?;
    let saved: Option<Option<String>> = if run.starts_with("session:")
        || run.starts_with("chief:")
        || run.starts_with("job:")
    {
        metadata
            .as_ref()
            .map(|r| r["session_id"].as_str().map(str::to_owned))
    } else {
        db.query_row("SELECT r.session_id FROM worker_runs r JOIN projects p ON p.id=r.project_id WHERE r.id=?1 AND p.hidden_at IS NULL",[run],|r|r.get(0)).optional()?
    };
    let session =
        saved.ok_or_else(|| Error::invalid("This conversation is no longer available"))?;
    let mut result =
        json!({"ok":true,"messages":[],"cursor":cursor,"has_more":false,"availability":"waiting"});
    result["run"] = json!(metadata);
    if db.query_row(
        "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE name='agent_steering' AND type='table')",
        [],
        |r| r.get::<_, bool>(0),
    )? {
        let mut stmt = db.prepare("SELECT request_id,scope,text,state,error FROM agent_steering WHERE run_id=?1 AND scope='broadcast' ORDER BY created_at DESC,rowid DESC LIMIT 16")?;
        result["broadcasts"] = json!(stmt.query_map([run], |r| Ok(json!({"request_id":r.get::<_,String>(0)?,"scope":r.get::<_,String>(1)?,"text":r.get::<_,String>(2)?,"state":r.get::<_,String>(3)?,"error":r.get::<_,Option<String>>(4)?})))?.collect::<rusqlite::Result<Vec<_>>>()?);
    }
    let Some(session) = session else {
        return Ok(result);
    };
    if !valid_session(&session) {
        return Err(Error::invalid("Invalid saved conversation ID"));
    }
    let provider = result["run"]["actor_id"]
        .as_str()
        .and_then(|s| s.split(':').next())
        .unwrap_or("codex");
    let (path, storage) = if matches!(provider, "claude" | "pi") {
        let path = crate::agent_transcript::location(
            &crate::issues::database_path()?,
            provider,
            &session,
        )?;
        if !path.exists() {
            return Ok(result);
        }
        let storage = path.parent().unwrap().to_path_buf();
        (path, storage)
    } else {
        let Some(path) = rollout(home, &session) else {
            return Ok(result);
        };
        (path, home.to_path_buf())
    };
    if !path.canonicalize()?.starts_with(storage.canonicalize()?) {
        return Err(Error::invalid(
            "Saved conversation is outside Codex storage",
        ));
    }
    if result["run"].is_object()
        && cursor == 0
        && let Some((_, Some(model))) = creation_context_at(&path)
    {
        result["run"]["model"] = json!(model);
    }
    let file = std::fs::File::open(path)?;
    let size = file.metadata()?.len();
    if cursor > size {
        return Err(Error::invalid("Conversation changed. Reload its history."));
    }
    let mut reader = BufReader::new(file);
    let historical = window.latest || window.before.is_some() || window.at.is_some();
    let (start, boundary) = if let Some(at) = window.at {
        if at > size {
            return Err(Error::invalid(
                "The saved invocation is outside this conversation",
            ));
        }
        let (start, _) = recent_range(&mut reader, at, None)?;
        (start, size.min(at.saturating_add(PAGE_BYTES / 2)))
    } else if historical {
        recent_range(&mut reader, size, window.before)?
    } else {
        (cursor, size)
    };
    if start > 0 {
        reader.seek(SeekFrom::Start(start - 1))?;
        let mut byte = [0];
        reader.read_exact(&mut byte)?;
        if byte[0] != b'\n' {
            return Err(Error::invalid("Invalid conversation cursor"));
        }
    }
    reader.seek(SeekFrom::Start(start))?;
    let mut messages = Vec::new();
    let mut complete = true;
    while reader.stream_position()? < boundary
        && (historical || reader.stream_position()? - start < PAGE_BYTES)
    {
        let offset = reader.stream_position()?;
        let mut line = Vec::new();
        reader
            .by_ref()
            .take(ENTRY_BYTES + 1)
            .read_until(b'\n', &mut line)?;
        if line.is_empty() {
            break;
        }
        if line.len() as u64 > ENTRY_BYTES {
            return Err(Error::invalid("A saved conversation entry exceeds 8 MiB"));
        }
        if line.last() != Some(&b'\n') {
            reader.seek(SeekFrom::Start(offset))?;
            complete = false;
            break;
        }
        let record: Value = serde_json::from_slice(&line)?;
        if let Some(message) = item(&record, offset) {
            messages.push(message);
        }
    }
    let end = reader.stream_position()?;
    result["messages"] = json!(messages);
    result["cursor"] = json!(end);
    result["has_more"] = json!((!historical || window.at.is_some()) && end < size && complete);
    if historical {
        result["older_cursor"] = json!(start);
        result["has_earlier"] = json!(start > 0);
    }
    result["availability"] = json!("available");
    Ok(result)
}
fn recent_range(
    reader: &mut BufReader<std::fs::File>,
    size: u64,
    before: Option<u64>,
) -> Result<(u64, u64)> {
    let boundary = before.unwrap_or(size);
    if boundary > size {
        return Err(Error::invalid("Invalid earlier-history cursor"));
    }
    if boundary == 0 {
        return Ok((0, 0));
    }
    let base = boundary.saturating_sub(PAGE_BYTES + ENTRY_BYTES);
    reader.seek(SeekFrom::Start(base))?;
    let mut bytes = vec![0; (boundary - base) as usize];
    reader.read_exact(&mut bytes)?;
    if before.is_some() && bytes.last() != Some(&b'\n') {
        return Err(Error::invalid("Invalid earlier-history cursor"));
    }
    let end = bytes
        .iter()
        .rposition(|b| *b == b'\n')
        .map(|i| i + 1)
        .unwrap_or(0);
    let target = end.saturating_sub(PAGE_BYTES as usize);
    let start = bytes[..target]
        .iter()
        .rposition(|b| *b == b'\n')
        .map(|i| i + 1)
        .unwrap_or(0);
    if base > 0 && start == 0 {
        return Err(Error::invalid("A saved conversation entry exceeds 8 MiB"));
    }
    Ok((base + start as u64, base + end as u64))
}

fn item(record: &Value, offset: u64) -> Option<Value> {
    if record["type"] == "agent_event" {
        use crate::agent_runtime::Event;
        let event: Event = serde_json::from_value(record["event"].clone()).ok()?;
        let (role, label, text) = match event {
            Event::Message { role, text } if matches!(role.as_str(), "user" | "assistant") => {
                let label = if role == "user" {
                    "You"
                } else {
                    match record["provider"].as_str()? {
                        "claude" => "Claude",
                        "pi" => "Pi",
                        "codex" => "Codex",
                        _ => return None,
                    }
                };
                (role, label.to_owned(), text)
            }
            Event::ToolStarted { name, input, .. } => ("tool".into(), name, text(Some(&input))),
            Event::ToolCompleted { output, failed, .. } => (
                "tool".into(),
                if failed { "Failed" } else { "Result" }.into(),
                text(Some(&output)),
            ),
            _ => return None,
        };
        let mut message = json!({"id":offset.to_string(),"role":role,"label":label,"text":text});
        if role == "assistant" {
            message["html"] = json!(crate::markdown::render_fragment(&text));
        }
        return Some(message);
    }
    let (kind, mut text) = history::items("codex", record).into_iter().next()?;
    let value = &record["payload"];
    let role = if kind == "reasoning" {
        "activity"
    } else {
        kind
    };
    let label = match value["type"].as_str()? {
        "message" => {
            if role == "user" {
                "You"
            } else {
                "Codex"
            }
        }
        "reasoning" => "Thinking",
        "function_call" | "custom_tool_call" => {
            let label = value["name"].as_str().unwrap_or("Tool");
            text = text
                .strip_prefix(&format!("{label}\n"))
                .unwrap_or(&text)
                .to_owned();
            label
        }
        "web_search_call" => "Search",
        _ => "Result",
    };
    if text.is_empty() {
        return None;
    }
    let mut message = json!({"id":offset.to_string(),"role":role,"label":label,"text":text,"at":record["timestamp"]});
    if role == "assistant" {
        message["html"] = json!(crate::markdown::render_fragment(&text));
    }
    Some(message)
}
fn text(value: Option<&Value>) -> String {
    match value {
        None | Some(Value::Null) => String::new(),
        Some(Value::String(s)) => s.clone(),
        Some(v) => v.to_string(),
    }
}

// Drain pipes concurrently and enforce a wall-clock timeout. Credentials and
// request content use stdin, never command arguments or diagnostic output.
#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write;
    #[test]
    fn owned_conversation_pages_live_and_finished_events_without_launching() {
        let root = tempfile::tempdir_in(std::env::current_dir().unwrap()).unwrap();
        let id = "pressure-fix-test";
        assert!(
            crate::agent_sessions::request(
                root.path(),
                Path::new("/cannot-launch"),
                &json!({"session":id,"action":"inspect"})
            )
            .is_err()
        );
        let db =
            rusqlite::Connection::open(root.path().join("agent-sessions/sessions.db")).unwrap();
        db.execute(
            "INSERT INTO sessions(id,launch,state,phase) VALUES(?1,'{}',?2,'idle')",
            rusqlite::params![
                id,
                json!({"provider":"codex","session":{"id":"provider-session","provider":"codex"}})
                    .to_string()
            ],
        )
        .unwrap();
        for sequence in 1..=205 {
            let message = json!({"Message":{"role":if sequence % 2 == 1 {"user"} else {"assistant"},"text":format!("Message {sequence}")}});
            db.execute(
                "INSERT INTO events(session,sequence,event,created_at) VALUES(?1,?2,?3,1)",
                rusqlite::params![id, sequence, message.to_string()],
            )
            .unwrap();
        }
        let latest = owned_conversation(
            root.path(),
            id,
            &Window {
                latest: true,
                ..Window::default()
            },
        )
        .unwrap();
        assert_eq!(latest["messages"].as_array().unwrap().len(), 200);
        assert_eq!(latest["messages"][0]["text"], "Message 6");
        assert_eq!(latest["messages"][0]["label"], "Codex");
        assert_eq!(latest["run"]["state"], "completed");
        assert_eq!(latest["run"]["id"], format!("native:{id}"));
        assert_eq!(latest["has_earlier"], true);
        let older = owned_conversation(
            root.path(),
            id,
            &Window {
                before: Some(6),
                ..Window::default()
            },
        )
        .unwrap();
        assert_eq!(older["messages"].as_array().unwrap().len(), 5);
        assert_eq!(older["has_earlier"], false);
        db.execute(
            "UPDATE sessions SET phase='ready',pid=?1,process_start=?2",
            rusqlite::params![
                std::process::id(),
                crate::agents::process_identity(std::process::id()).unwrap()
            ],
        )
        .unwrap();
        db.execute("INSERT INTO events(session,sequence,event) VALUES(?1,206,?2)",rusqlite::params![id,json!({"ToolStarted":{"id":"tool","name":"Disk inspection","input":{"command":"df -h"}}}).to_string()]).unwrap();
        let live = owned_conversation(
            root.path(),
            id,
            &Window {
                cursor: 205,
                ..Window::default()
            },
        )
        .unwrap();
        assert_eq!(live["run"]["state"], "running");
        assert_eq!(live["messages"][0]["label"], "Disk inspection");
        assert_eq!(live["cursor"], 206);
        assert!(owned_conversation(root.path(), "unknown", &Window::default()).is_err());
        assert_eq!(
            db.query_row("SELECT count(*) FROM commands", [], |r| r.get::<_, u64>(0))
                .unwrap(),
            0
        );
    }
    #[test]
    fn remote_history_uses_the_authenticated_fleet_and_preserves_paging() {
        let window = Window {
            cursor: 41,
            before: Some(123),
            latest: false,
            at: Some(70),
        };
        let saved = json!({"ok":true,"messages":[{"id":"70","role":"assistant","text":"Saved reply"}],"has_earlier":true,"older_cursor":20});
        let result = remote_history("peer", "saved-run", &window, |request| {
            assert_eq!(request, &json!({"kind":"conversation","host":"peer","run":"saved-run","cursor":41,"before":123,"latest":false,"at":70}));
            Ok(saved.clone())
        }).unwrap();
        assert_eq!(result, saved);
        let error = remote_history("peer", "saved-run", &Window::default(), |_| {
            Err(Error::new("fleet_unavailable", "Offline"))
        })
        .unwrap_err();
        assert_eq!(error.code, "fleet_unavailable");
    }
    use std::sync::atomic::{AtomicU64, Ordering};
    static SEQUENCE: AtomicU64 = AtomicU64::new(0);
    struct Fixture {
        root: PathBuf,
        db: Connection,
        path: PathBuf,
    }
    impl Fixture {
        fn new() -> Self {
            let root = std::env::temp_dir().join(format!(
                "hey-boss-conversation-{}-{}",
                std::process::id(),
                SEQUENCE.fetch_add(1, Ordering::Relaxed)
            ));
            let path = root.join(
                "sessions/2026/09/19/rollout-test-aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee.jsonl",
            );
            std::fs::create_dir_all(path.parent().unwrap()).unwrap();
            let db = Connection::open_in_memory().unwrap();
            db.execute_batch("CREATE TABLE agents(id TEXT PRIMARY KEY,metadata TEXT);")
                .unwrap();
            db.execute_batch("CREATE TABLE projects(id TEXT,name TEXT,hidden_at INTEGER); INSERT INTO projects VALUES('Atlas','Atlas',NULL); CREATE TABLE worker_runs(id TEXT,project_id TEXT,session_id TEXT,issue_number INTEGER,job TEXT,state TEXT,started_at INTEGER,finished_at INTEGER,actor_id TEXT); INSERT INTO worker_runs VALUES('run','Atlas','aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee',1,'{}','completed',1,2,'codex:fixture');").unwrap();
            Self { root, db, path }
        }
        fn page(&self, cursor: u64) -> Result<Value> {
            page(&self.db, &self.root, "run", cursor)
        }
        fn line(role: &str, text: &str) -> String {
            json!({"type":"response_item","payload":{"type":"message","role":role,"content":[{"type":"output_text","text":text}]}}).to_string()+"\n"
        }
    }
    impl Drop for Fixture {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.root);
        }
    }
    #[test]
    fn completed_remote_attempt_resolves_without_recent_workers_or_creation_origins() {
        let f = Fixture::new();
        f.db.execute_batch("CREATE TABLE issues(project_id TEXT,number INTEGER,title TEXT,origin TEXT); CREATE TABLE artifacts(project_id TEXT,title TEXT,origin TEXT); CREATE TABLE distributed_attempts(id TEXT,machine TEXT,project_id TEXT,issue_number INTEGER,state TEXT,started_at INTEGER,finished_at INTEGER,payload TEXT); INSERT INTO issues VALUES('Atlas',1,'Saved task',NULL); INSERT INTO distributed_attempts VALUES('remote-run','node-1','Atlas',1,'completed',1,2,'{\"session_id\":\"aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee\",\"actor_id\":\"codex:saved\"}');").unwrap();
        let machine =
            json!({"host":"ssh-alias","hostname":"actual-host","node":"node-1","workers":[]});
        let run = historical_run(&f.db, &machine, "remote-run")
            .unwrap()
            .unwrap();
        assert_eq!(run["id"], "remote-run");
        assert_eq!(run["session_id"], "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee");
        assert_eq!(run["title"], "Saved task");
        assert!(
            historical_run(
                &f.db,
                &json!({"host":"other","node":"node-2"}),
                "remote-run"
            )
            .unwrap()
            .is_none()
        );
        assert!(
            historical_run(&f.db, &machine, "unknown")
                .unwrap()
                .is_none()
        );
        f.db.execute("UPDATE projects SET hidden_at=3", []).unwrap();
        assert!(
            historical_run(&f.db, &machine, "remote-run")
                .unwrap()
                .is_none()
        );
    }
    #[test]
    fn issue_conversation_follows_new_runs_after_they_finish() {
        let f = Fixture::new();
        f.db.execute_batch("ALTER TABLE worker_runs ADD COLUMN machine TEXT DEFAULT 'local-node'; CREATE TABLE issues(project_id TEXT,number INTEGER,title TEXT,deleted_at INTEGER); INSERT INTO issues VALUES('Atlas',1,'Task',NULL); CREATE TABLE distributed_attempts(id TEXT,machine TEXT,project_id TEXT,issue_number INTEGER,state TEXT,started_at INTEGER,finished_at INTEGER,payload TEXT); INSERT INTO distributed_attempts VALUES('new-run','remote-node','Atlas',1,'running',10,NULL,'{\"session_id\":\"new-session\",\"actor_id\":\"codex:new\"}');").unwrap();
        let latest = || {
            crate::issues::provenance::latest_run(&f.db, "Atlas", 1)
                .unwrap()
                .unwrap()
        };
        assert_eq!(latest()["id"], "new-run");
        assert_eq!(latest()["machine"], "remote-node");
        f.db.execute(
            "UPDATE distributed_attempts SET state='completed',finished_at=20",
            [],
        )
        .unwrap();
        assert_eq!(latest()["id"], "new-run");
        assert!(
            crate::issues::provenance::latest_run(&f.db, "Atlas", 2)
                .unwrap()
                .is_none()
        );
        f.db.execute("UPDATE projects SET hidden_at=30", [])
            .unwrap();
        assert!(
            crate::issues::provenance::latest_run(&f.db, "Atlas", 1)
                .unwrap()
                .is_none()
        );
    }
    #[test]
    fn assigned_standalone_session_reads_saved_messages_without_worker_history() {
        let f = Fixture::new();
        f.db.execute_batch("CREATE TABLE issues(project_id TEXT,number INTEGER,title TEXT,assignee TEXT,deleted_at INTEGER,origin TEXT); CREATE TABLE artifacts(project_id TEXT,title TEXT,origin TEXT); DELETE FROM worker_runs; INSERT INTO issues VALUES('Atlas',4,'Repair','codex:exact',NULL,NULL);").unwrap();
        let actor = json!({"id":"codex:exact","kind":"codex","session_id":"aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee","machine":"remote","host":"mac.local","pid":null,"process_start":null,"cwd":"/work","source":"test"});
        f.db.execute(
            "INSERT INTO agents VALUES('codex:exact',?1)",
            [actor.to_string()],
        )
        .unwrap();
        assert!(
            historical_run(
                &f.db,
                &json!({"host":"ssh-mac","hostname":"mac.local"}),
                "session:aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
            )
            .unwrap()
            .is_some()
        );
        assert!(
            historical_run(
                &f.db,
                &json!({"host":"other","hostname":"other.local"}),
                "session:aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
            )
            .unwrap()
            .is_none()
        );
        std::fs::write(
            &f.path,
            Fixture::line("assistant", "Saved repair conversation"),
        )
        .unwrap();
        let page = window_page(
            &f.db,
            &f.root,
            "session:aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee",
            &Window {
                latest: true,
                ..Window::default()
            },
        )
        .unwrap();
        assert_eq!(page["messages"][0]["text"], "Saved repair conversation");
        assert_eq!(page["run"]["number"], 4);
        assert_eq!(page["run"]["standalone"], true);
    }
    #[test]
    fn roles_tools_markdown_and_no_duplicate_events() {
        let f = Fixture::new();
        let content=Fixture::line("user","Original request")+&json!({"type":"event_msg","payload":{"type":"agent_message","message":"Reply"}}).to_string()+"\n"+&Fixture::line("assistant","**Reply** <script>alert(1)</script>")+&json!({"type":"response_item","payload":{"type":"function_call","name":"exec_command","arguments":"cargo test"}}).to_string()+"\n"+&json!({"type":"response_item","payload":{"type":"function_call_output","output":"Passed"}}).to_string()+"\n";
        std::fs::write(&f.path, content).unwrap();
        let p = f.page(0).unwrap();
        let messages = p["messages"].as_array().unwrap();
        assert_eq!(
            messages
                .iter()
                .map(|m| m["role"].as_str().unwrap())
                .collect::<Vec<_>>(),
            ["user", "assistant", "tool", "tool"]
        );
        assert!(
            messages[1]["html"]
                .as_str()
                .unwrap()
                .contains("<strong>Reply</strong>")
        );
        assert!(!messages[1]["html"].as_str().unwrap().contains("<script>"));
        assert_eq!(
            f.page(p["cursor"].as_u64().unwrap()).unwrap()["messages"],
            json!([])
        );
    }
    #[test]
    fn partial_write_waits_then_arrives_once() {
        let f = Fixture::new();
        let line = Fixture::line("assistant", "Streaming reply");
        std::fs::write(&f.path, &line[..line.len() - 10]).unwrap();
        assert_eq!(f.page(0).unwrap()["cursor"], 0);
        std::fs::OpenOptions::new()
            .append(true)
            .open(&f.path)
            .unwrap()
            .write_all(&line.as_bytes()[line.len() - 10..])
            .unwrap();
        assert_eq!(f.page(0).unwrap()["messages"][0]["text"], "Streaming reply");
    }
    #[test]
    fn latest_window_loads_backwards_without_overlap_and_keeps_live_cursor() {
        let f = Fixture::new();
        let history = (0..150)
            .map(|i| Fixture::line("assistant", &format!("{i}:{}", "x".repeat(20000))))
            .collect::<String>();
        let pending = Fixture::line("assistant", "Live final reply");
        std::fs::write(&f.path, history.clone() + &pending[..pending.len() - 5]).unwrap();
        let mut p = window_page(
            &f.db,
            &f.root,
            "run",
            &Window {
                latest: true,
                ..Window::default()
            },
        )
        .unwrap();
        assert!(
            p["messages"].as_array().unwrap().last().unwrap()["text"]
                .as_str()
                .unwrap()
                .starts_with("149:")
        );
        let live_cursor = p["cursor"].as_u64().unwrap();
        assert_eq!(live_cursor, history.len() as u64);
        let mut ids = std::collections::HashSet::new();
        loop {
            for message in p["messages"].as_array().unwrap() {
                assert!(ids.insert(message["id"].as_str().unwrap().to_owned()));
            }
            if p["has_earlier"] == false {
                break;
            }
            p = window_page(
                &f.db,
                &f.root,
                "run",
                &Window {
                    before: p["older_cursor"].as_u64(),
                    ..Window::default()
                },
            )
            .unwrap();
        }
        assert_eq!(ids.len(), 150);
        assert!(
            window_page(
                &f.db,
                &f.root,
                "run",
                &Window {
                    before: Some(2),
                    ..Window::default()
                }
            )
            .is_err()
        );
        std::fs::OpenOptions::new()
            .append(true)
            .open(&f.path)
            .unwrap()
            .write_all(&pending.as_bytes()[pending.len() - 5..])
            .unwrap();
        assert_eq!(
            f.page(live_cursor).unwrap()["messages"][0]["text"],
            "Live final reply"
        );
    }
    #[test]
    fn pages_preserve_all_history_and_reject_invalid_offsets() {
        let f = Fixture::new();
        std::fs::write(
            &f.path,
            (0..150)
                .map(|i| Fixture::line("assistant", &format!("{i}{}", "x".repeat(20000))))
                .collect::<String>(),
        )
        .unwrap();
        let (mut cursor, mut count, mut pages) = (0, 0, 0);
        loop {
            let p = f.page(cursor).unwrap();
            count += p["messages"].as_array().unwrap().len();
            pages += 1;
            cursor = p["cursor"].as_u64().unwrap();
            if p["has_more"] == false {
                break;
            }
        }
        assert_eq!(count, 150);
        assert!(pages > 1);
        assert!(f.page(2).is_err());
        assert!(f.page(cursor + 1).is_err());
    }
    #[test]
    fn missing_hidden_unknown_and_arbitrary_sessions_are_explicit() {
        let f = Fixture::new();
        assert_eq!(f.page(0).unwrap()["availability"], "waiting");
        assert!(page(&f.db, &f.root, "../private", 0).is_err());
        f.db.execute("UPDATE worker_runs SET session_id='../private'", [])
            .unwrap();
        assert!(f.page(0).is_err());
        f.db.execute("UPDATE projects SET hidden_at=1", []).unwrap();
        assert!(f.page(0).is_err());
    }
    #[test]
    fn private_reasoning_and_instructions_are_not_exposed() {
        assert!(item(&json!({"type":"response_item","payload":{"type":"message","role":"developer","content":[{"text":"Private instruction"}]}}),0).is_none());
        let p=item(&json!({"type":"response_item","payload":{"type":"reasoning","summary":[{"text":"Public summary"}],"encrypted_content":"private ciphertext"}}),0).unwrap();
        assert_eq!(p["text"], "Public summary");
        assert!(!p.to_string().contains("ciphertext"));
    }
    #[test]
    fn recovered_models_require_exact_complete_session_headers() {
        let f = Fixture::new();
        let session = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee";
        let context =
            json!({"type":"turn_context","payload":{"model":"gpt-6-astra"}}).to_string() + "\n";
        for header in [
            json!({"type":"session_meta","payload":{"id":"ffffffff-bbbb-cccc-dddd-eeeeeeeeeeee"}})
                .to_string()
                + "\n",
            "{broken}\n".into(),
            "x".repeat(64 * 1024) + "\n",
            String::new(),
        ] {
            std::fs::write(&f.path, header + &context).unwrap();
            assert_eq!(recovered_model(&f.path, session), None);
        }
        let header = json!({"type":"session_meta","payload":{"id":session}}).to_string() + "\n";
        std::fs::write(
            &f.path,
            header + &"x".repeat(ENTRY_BYTES as usize + 1) + "\n" + &context,
        )
        .unwrap();
        assert_eq!(
            recovered_model(&f.path, session).as_deref(),
            Some("gpt-6-astra")
        );
        assert_eq!(recovered_model(&f.path, "../private"), None);
    }
    #[test]
    fn recovered_pi_models_require_exact_session_headers_and_use_latest_model() {
        let f = Fixture::new();
        let session = "01a25c26-231c-7388-8548-69ee0f692c2c";
        let header = json!({"type":"session","version":3,"id":session,"timestamp":"2026-12-09T18:52:12.957Z","cwd":"/work"}).to_string() + "\n";
        let first = json!({"type":"model_change","id":"m1","modelId":"poe/First-Model"}).to_string() + "\n";
        let second = json!({"type":"model_change","id":"m2","modelId":"poe/Gemini-4-Neon"}).to_string() + "\n";
        for bad_header in [
            json!({"type":"session","id":"ffffffff-bbbb-cccc-dddd-eeeeeeeeeeee"}).to_string()
                + "\n",
            json!({"type":"session_meta","payload":{"id":session}}).to_string() + "\n",
            "{broken}\n".into(),
            String::new(),
        ] {
            std::fs::write(&f.path, bad_header + &second).unwrap();
            assert_eq!(recovered_pi_model(&f.path, session), None);
        }
        std::fs::write(&f.path, header.clone() + &first + &second).unwrap();
        assert_eq!(
            recovered_pi_model(&f.path, session).as_deref(),
            Some("poe/Gemini-4-Neon")
        );
        let assistant_msg = json!({"type":"message","message":{"role":"assistant","model":"poe/Assistant-Model"}}).to_string() + "\n";
        std::fs::write(&f.path, header + &first + &assistant_msg).unwrap();
        assert_eq!(
            recovered_pi_model(&f.path, session).as_deref(),
            Some("poe/Assistant-Model")
        );
        assert_eq!(recovered_pi_model(&f.path, "../private"), None);
    }
    #[test]
    fn creation_model_uses_complete_turn_metadata_and_bounds_large_records() {
        let f = Fixture::new();
        let context = |model: &str| {
            json!({"type":"turn_context","payload":{"model":model}}).to_string() + "\n"
        };
        std::fs::write(
            &f.path,
            context("gpt-old")
                + &context("gpt-current")
                + "{broken}\n"
                + &json!({"type":"response_item","payload":{"model":"not-turn-metadata"}})
                    .to_string()
                + "\n"
                + context("partial").trim_end(),
        )
        .unwrap();
        assert_eq!(
            creation_context_at(&f.path).unwrap().1.as_deref(),
            Some("gpt-current")
        );
        std::fs::write(&f.path, context("gpt-old") + &context("bad\u{1b}model")).unwrap();
        assert!(creation_context_at(&f.path).unwrap().1.is_none());
        // Oversized tool lines cannot cause capture to scan the whole history.
        let large = "x".repeat(ENTRY_BYTES as usize + 1);
        std::fs::write(
            &f.path,
            context("outside-tail") + &large + "\n" + &context("gpt-tail"),
        )
        .unwrap();
        assert_eq!(
            creation_context_at(&f.path).unwrap().1.as_deref(),
            Some("gpt-tail")
        );
        std::fs::write(&f.path, large).unwrap();
        let (invocation, model) = creation_context_at(&f.path).unwrap();
        assert!(invocation.is_none() && model.is_none());
    }
    #[test]
    fn invocation_metadata_and_anchored_history_use_exact_record_offsets() {
        let f = Fixture::new();
        let before = (0..100)
            .map(|_| Fixture::line("assistant", &"old context ".repeat(3000)))
            .collect::<String>();
        let call=json!({"type":"response_item","payload":{"type":"function_call","name":"exec_command","call_id":"create-call","arguments":"hey-boss issue create"}}).to_string()+"\n";
        let after = (0..100)
            .map(|_| Fixture::line("assistant", &"new context ".repeat(3000)))
            .collect::<String>();
        std::fs::write(&f.path, before.clone() + &call + &after + "{\"type\":").unwrap();
        let invocation = creation_context_at(&f.path).unwrap().0.unwrap();
        assert_eq!(invocation.offset, before.len() as u64);
        assert_eq!(invocation.call_id.as_deref(), Some("create-call"));
        let page = window_page(
            &f.db,
            &f.root,
            "run",
            &Window {
                at: Some(invocation.offset),
                ..Default::default()
            },
        )
        .unwrap();
        let invocation_id = invocation.offset.to_string();
        assert!(
            page["messages"]
                .as_array()
                .unwrap()
                .iter()
                .any(|m| m["id"] == invocation_id)
        );
        assert!(page["has_earlier"].as_bool().unwrap());
        assert!(page["has_more"].as_bool().unwrap());
        assert!(
            window_page(
                &f.db,
                &f.root,
                "run",
                &Window {
                    at: Some(u64::MAX),
                    ..Default::default()
                }
            )
            .is_err()
        );
    }
    #[test]
    fn chief_conversation_reads_the_saved_thread_and_filters_hidden_projects() {
        let f = Fixture::new();
        f.db.execute_batch("CREATE TABLE project_settings(project_id TEXT,chief_enabled INTEGER); INSERT INTO project_settings VALUES('Atlas',1);
            CREATE TABLE project_chiefs(project_id TEXT,machine TEXT,state TEXT,pid INTEGER,session_id TEXT,started_at INTEGER,finished_at INTEGER,next_at INTEGER,summary TEXT,last_event TEXT,worker_id TEXT,queued INTEGER NOT NULL DEFAULT 0);
            INSERT INTO project_chiefs VALUES('Atlas','local','idle',NULL,'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee',1,2,3600002,'Organized','Done','owner',0);").unwrap();
        std::fs::write(
            &f.path,
            Fixture::line("assistant", "Chief finished its pass."),
        )
        .unwrap();
        let result = window_page(&f.db, &f.root, "chief:local:Atlas", &Window::default()).unwrap();
        assert_eq!(result["run"]["kind"], "chief");
        assert_eq!(result["messages"][0]["text"], "Chief finished its pass.");
        assert_eq!(result["run"]["next_at"], 3600002);
        let compacted = compact(json!({"machines":[{"workers":[{"chiefs":[result["run"].clone(),json!({"project_id":"Hidden"})]}]}]}), &HashSet::from(["Atlas".into()])).unwrap();
        assert_eq!(
            compacted["machines"][0]["workers"][0]["chiefs"]
                .as_array()
                .unwrap()
                .len(),
            1
        );
        f.db.execute("UPDATE projects SET hidden_at=1", []).unwrap();
        assert!(window_page(&f.db, &f.root, "chief:local:Atlas", &Window::default()).is_err());
    }
    fn assignment_fixture() -> (Value, Value) {
        let saved = json!({"id":"session:exact","project_id":"Atlas","number":4,"session_id":"exact","actor_id":"codex:exact","machine":"remote","host":"devbox.local","state":"running","started_at":null,"finished_at":null,"standalone":true});
        let run = json!({"id":"attempt","project_id":"Atlas","number":4,"session_id":"exact","actor_id":"worker:attempt","state":"running","started_at":125000,"finished_at":null});
        let status = json!({"machines":[{"host":"devbox","hostname":"devbox.local","state":"connected","heartbeat":200,"workers":[{"pid":42,"runs":[run]}]}]});
        (saved, status)
    }

    #[test]
    fn assignment_uses_the_workers_attempt_timing_and_claimed_identity() {
        let (saved, status) = assignment_fixture();
        let entry = assignment_entry(saved, &status, "codex:exact", "local-id").unwrap();
        assert_eq!(entry["run"]["id"], "attempt");
        assert_eq!(entry["run"]["started_at"], 125000);
        assert_eq!(entry["run"]["actor_id"], "codex:exact");
        assert_ne!(entry["run"]["standalone"], true);
        assert_eq!(entry["online"], true);
    }

    #[test]
    fn assignment_does_not_borrow_another_tasks_or_devices_runtime() {
        let (saved, status) = assignment_fixture();
        for (key, value) in [
            ("project_id", json!("Other")),
            ("number", json!(5)),
            ("session_id", json!("other")),
            ("session_id", Value::Null),
        ] {
            let mut status = status.clone();
            status["machines"][0]["workers"][0]["runs"][0][key] = value;
            let entry =
                assignment_entry(saved.clone(), &status, "codex:exact", "local-id").unwrap();
            assert_eq!(entry["run"]["id"], "session:exact", "{key}");
            assert!(entry["run"]["started_at"].is_null());
        }
        let mut status = status;
        let mut other = status["machines"][0].clone();
        other["host"] = json!("other");
        other["hostname"] = json!("other.local");
        status["machines"][0]["workers"] = json!([]);
        status["machines"].as_array_mut().unwrap().insert(0, other);
        let entry = assignment_entry(saved, &status, "codex:exact", "local-id").unwrap();
        assert!(entry["run"]["started_at"].is_null());
    }

    #[test]
    fn assignment_selects_latest_attempt_and_preserves_finished_or_offline_state() {
        let (saved, mut status) = assignment_fixture();
        let mut latest = status["machines"][0]["workers"][0]["runs"][0].clone();
        latest["id"] = json!("retry");
        latest["started_at"] = json!(150000);
        latest["finished_at"] = json!(180000);
        latest["state"] = json!("completed");
        status["machines"][0]["workers"][0]["runs"]
            .as_array_mut()
            .unwrap()
            .push(latest);
        let entry = assignment_entry(saved.clone(), &status, "codex:exact", "local-id").unwrap();
        assert_eq!(entry["run"]["id"], "retry");
        assert_eq!(entry["run"]["finished_at"], 180000);
        assert_eq!(entry["run"]["state"], "completed");
        status["machines"][0]["state"] = json!("disconnected");
        let entry = assignment_entry(saved.clone(), &status, "codex:exact", "local-id").unwrap();
        assert_eq!(entry["online"], false);
        assert_eq!(entry["run"]["started_at"], 150000);
        status["machines"][0]["state"] = json!("connected");
        status["machines"][0]["workers"][0]["pid"] = Value::Null;
        let entry = assignment_entry(saved, &status, "codex:exact", "local-id").unwrap();
        assert_eq!(entry["online"], false);
    }

    #[test]
    fn assignment_preserves_saved_history_and_resolves_local_or_early_claims() {
        let (mut saved, mut status) = assignment_fixture();
        saved["id"] = json!("newer");
        saved["started_at"] = json!(160000);
        saved["finished_at"] = json!(190000);
        saved["state"] = json!("completed");
        saved["actor_id"] = json!("worker:launch");
        let entry = assignment_entry(saved.clone(), &status, "codex:exact", "local-id").unwrap();
        assert_eq!(entry["run"]["id"], "newer");
        assert_eq!(entry["run"]["actor_id"], "codex:exact");
        assert_eq!(entry["run"]["finished_at"], 190000);
        status["machines"][0]["workers"] = json!([]);
        let entry = assignment_entry(saved, &status, "codex:exact", "local-id").unwrap();
        assert_eq!(entry["run"]["id"], "newer");

        let (mut saved, mut status) = assignment_fixture();
        saved["machine"] = json!("local-id");
        status["machines"][0]["host"] = json!("local");
        status["machines"][0]["workers"][0]["runs"][0]["session_id"] = Value::Null;
        status["machines"][0]["workers"][0]["runs"][0]["actor_id"] = json!("codex:exact");
        let entry = assignment_entry(saved, &status, "codex:exact", "local-id").unwrap();
        assert_eq!(entry["machine"]["host"], "local");
        assert_eq!(entry["run"]["started_at"], 125000);
    }

    #[test]
    fn fleet_overview_uses_one_compact_request_when_identity_is_available() {
        let expected = json!({"machines":[{"workers":[{"runs":runs_for_project(&[json!({"id":"run","project_id":"Atlas","actor_id":"actor","session_id":"session"})], &HashSet::from(["Atlas".into()]))}]}]});
        let mut requests = vec![];
        let result = fleet_overview(|request| {
            requests.push(request.clone());
            Ok(expected.clone())
        })
        .unwrap();
        assert_eq!(result, expected);
        assert_eq!(requests, vec![json!({"kind":"overview"})]);
    }
    #[test]
    fn fleet_overview_falls_back_for_legacy_projection_on_any_machine() {
        let full = json!({"machines":[{"workers":[{"runs":[{"id":"run","actor_id":"actor","session_id":"session"}]}]}]});
        let complete = runs_for_project(
            &[json!({"project_id":"Atlas"})],
            &HashSet::from(["Atlas".into()]),
        );
        for missing in ["actor_id", "session_id", "kind", "enabled", "next_at"] {
            let mut incomplete = complete[0].clone();
            incomplete.as_object_mut().unwrap().remove(missing);
            let old = json!({"machines":[{"workers":[{"runs":complete}]},{"workers":[{"runs":[incomplete]}]}]});
            let mut requests = vec![];
            let result = fleet_overview(|request| {
                requests.push(request.clone());
                Ok(if request["kind"] == "overview" {
                    old.clone()
                } else {
                    full.clone()
                })
            })
            .unwrap();
            assert_eq!(result, full);
            assert_eq!(
                requests,
                vec![json!({"kind":"overview"}), json!({"kind":"status"})],
                "{missing}"
            );
        }
    }
    #[test]
    fn fleet_overview_accepts_empty_runs_and_propagates_transport_errors() {
        let chiefs = json!({"machines":[{"workers":[{"runs":[],"chiefs":[{"actor_id":"chief","session_id":"session"}]}]}]});
        let mut requests = vec![];
        let result = fleet_overview(|request| {
            requests.push(request.clone());
            Ok(chiefs.clone())
        })
        .unwrap();
        assert_eq!(result, chiefs);
        assert_eq!(requests, vec![json!({"kind":"overview"})]);
        let mut attempts = 0;
        let error = fleet_overview(|_| {
            attempts += 1;
            Err(Error::new(
                "fleet_unavailable",
                "synthetic transport failure",
            ))
        })
        .unwrap_err();
        assert_eq!(attempts, 1);
        assert!(error.to_string().contains("synthetic transport failure"));
    }
    #[test]
    fn compact_overview_filters_hidden_projects_without_mutating_input() {
        let original = json!({"machines":[{"host":"local","workers":[{"id":"service","pid":1,"runs":[{"id":"run","project_id":"Atlas","events":["large private event"],"summary":"Done"},{"id":"hidden","project_id":"Hidden"}]}]}],"conflicts":[{"reason":"Conflict","saved_change":"private"}],"events":["private"]});
        let result = compact(original.clone(), &HashSet::from(["Atlas".into()])).unwrap();
        assert_eq!(
            result["machines"][0]["workers"][0]["runs"]
                .as_array()
                .unwrap()
                .len(),
            1
        );
        assert!(
            result["machines"][0]["workers"][0]["runs"][0]
                .get("events")
                .is_none()
        );
        assert_eq!(
            original["machines"][0]["workers"][0]["runs"][0]["events"][0],
            "large private event"
        );
        assert!(result["conflicts"][0].get("saved_change").is_none());
    }

    #[test]
    fn compact_overview_preserves_sync_health_and_contention_recovery() {
        let mut machine = json!({"host":"peer","role":"companion","state":"connected",
            "heartbeat":100,"sync_observed_at":100,
            "sync":{"state":"healthy","message":"Changes are applied and sync is responding"},
            "database_errors":{"pull":"Database writer queue timed out before execution"},
            "peer_sync_error":null,"conflicts":0,
            "workers":[{"id":"productive","pid":123,"active":1,"runs":[]}],
            "unneeded_history":["discard"]});
        for recovered in [false, true] {
            if recovered {
                machine["database_errors"] = json!({});
            }
            let result = compact(json!({"machines":[machine.clone()]}), &HashSet::new()).unwrap();
            let projected = &result["machines"][0];
            assert_eq!(projected["state"], "connected");
            assert_eq!(projected["workers"][0]["pid"], 123);
            assert_eq!(projected["workers"][0]["active"], 1);
            for key in [
                "role",
                "sync",
                "sync_observed_at",
                "database_errors",
                "peer_sync_error",
                "conflicts",
            ] {
                assert_eq!(projected.get(key), machine.get(key), "Dashboard lost {key}");
            }
            assert!(projected.get("unneeded_history").is_none());
        }
    }

    #[test]
    fn compact_overview_preserves_worker_configuration_status() {
        let original = json!({"machines":[{"host":"local","workspace":"~/projects","projects":{"github.com/acme/atlas":{"git":"git@github.com:acme/atlas.git","path":"~/projects/atlas"}},"desired_revision":"new","applied_revision":"old","configuration_error":"Checkout unavailable","workers":[{"id":"worker","managed":true,"retiring":false,"intent":"pause","active":1,"job_active":2,"free":1,"eligible":0,"desired_concurrency":2,"retry_at":123,"error":"Retrying","runs":[]}]}]});
        let result = compact(original.clone(), &HashSet::new()).unwrap();
        for key in [
            "desired_revision",
            "applied_revision",
            "configuration_error",
            "projects",
            "workspace",
        ] {
            assert_eq!(result["machines"][0][key], original["machines"][0][key]);
        }
        for key in [
            "managed",
            "retiring",
            "intent",
            "active",
            "job_active",
            "free",
            "eligible",
            "retry_at",
            "error",
            "desired_concurrency",
        ] {
            assert_eq!(
                result["machines"][0]["workers"][0][key],
                original["machines"][0]["workers"][0][key]
            );
        }
    }
    #[test]
    fn compact_overview_retains_assignment_identity() {
        let runs = runs_for_project(
            &[
                json!({"id":"run","project_id":"Atlas","actor_id":"worker:run","session_id":"session","model":"gpt-6-astra","expanded_prompt":"private"}),
            ],
            &HashSet::from(["Atlas".into()]),
        );
        assert_eq!(runs[0]["actor_id"], "worker:run");
        assert_eq!(runs[0]["session_id"], "session");
        assert_eq!(runs[0]["model"], "gpt-6-astra");
        assert!(runs[0].get("expanded_prompt").is_none());
    }
}
