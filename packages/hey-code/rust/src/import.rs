//! Read-only, append-only provider logs. Cursor and messages commit together.
use super::*;
use std::fs::File;
use std::io::{BufRead, BufReader, Read, Seek, SeekFrom};
use std::os::unix::fs::MetadataExt;

const MAX_RECORD: u64 = 16 * 1024 * 1024;
const BATCH_BYTES: u64 = 8 * 1024 * 1024;
const BATCH_RECORDS: usize = 128;

struct Cursor {
    device: u64,
    inode: u64,
    offset: u64,
    length: u64,
    modified: i64,
    nanos: i64,
    anchor: Vec<u8>,
    thread: Option<String>,
    title_set: bool,
}

impl Store {
    pub(super) fn import(&mut self, request: &Value) -> Result<Value> {
        let provider = string(request, "provider")?;
        if !["codex", "claude"].contains(&provider) {
            return Err("Unknown provider".into());
        }
        let path = std::fs::canonicalize(string(request, "path")?)?;
        let path_string = path.to_str().ok_or("Source path must be UTF-8")?;
        let mut file = File::open(&path)?;
        // Other importer processes must not replay an older cursor over newer data.
        let tx = self
            .db
            .transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let meta = file.metadata()?;
        if !meta.is_file() {
            return Err("Import requires a regular JSONL file".into());
        }
        let saved = tx.query_row("SELECT provider,device,inode,offset,length,modified,nanos,anchor,thread_id,title_set FROM imports WHERE path=?1", [path_string], |r| Ok((r.get::<_,String>(0)?, Cursor { device:r.get::<_,i64>(1)? as u64,inode:r.get::<_,i64>(2)? as u64,offset:r.get::<_,i64>(3)? as u64,length:r.get::<_,i64>(4)? as u64,modified:r.get(5)?,nanos:r.get(6)?,anchor:r.get(7)?,thread:r.get(8)?,title_set:r.get(9)? }))).optional()?;
        let mut bytes_read = 0;
        let mut cursor = if let Some((saved_provider, c)) = saved {
            if provider != saved_provider {
                return Err("This source was indexed with a different provider".into());
            }
            if c.device != meta.dev() || c.inode != meta.ino() || meta.len() < c.length {
                return Err("Source was replaced or truncated; existing history was preserved. Import the replacement into a new index.".into());
            }
            // Older indexes did not retain the raw resume identity. Read only the bounded
            // source prefix once; never reconstruct a provider ID from a display ID.
            if let Some(id) = &c.thread
                && !tx.query_row(
                    "SELECT EXISTS(SELECT 1 FROM imported_sessions WHERE thread_id=?1)",
                    [id],
                    |r| r.get::<_, bool>(0),
                )?
            {
                let mut prefix = BufReader::new(file.by_ref().take(BATCH_BYTES));
                let mut line = Vec::new();
                for _ in 0..BATCH_RECORDS {
                    line.clear();
                    let read = prefix.read_until(b'\n', &mut line)?;
                    bytes_read += read as u64;
                    if read == 0 || line.last() != Some(&b'\n') {
                        break;
                    }
                    let record: Value = serde_json::from_slice(&line)?;
                    if let Some((found, cwd, parent)) = identity(provider, &record, &path) {
                        if &found != id {
                            return Err(
                                "Imported source no longer matches its saved identity".into()
                            );
                        }
                        remember_session(&tx, provider, id, cwd, parent.as_deref(), &record)?;
                        break;
                    }
                }
            }
            // A complete unchanged source, including a pending partial line, needs no reads.
            if meta.len() == c.length && meta.mtime() == c.modified && meta.mtime_nsec() == c.nanos
            {
                tx.commit()?;
                return Ok(
                    json!({"threadId":c.thread,"records":0,"messages":0,"bytesRead":bytes_read,"offset":c.offset,"hasMore":false}),
                );
            }
            file.seek(SeekFrom::Start(c.offset - c.anchor.len() as u64))?;
            let mut anchor = vec![0; c.anchor.len()];
            file.read_exact(&mut anchor)?;
            bytes_read += anchor.len() as u64;
            if anchor != c.anchor {
                return Err("Source changed before its saved cursor; existing history was preserved. Import the replacement into a new index.".into());
            }
            c
        } else {
            Cursor {
                device: meta.dev(),
                inode: meta.ino(),
                offset: 0,
                length: 0,
                modified: 0,
                nanos: 0,
                anchor: Vec::new(),
                thread: None,
                title_set: false,
            }
        };
        file.seek(SeekFrom::Start(cursor.offset))?;
        // Snapshot the length so an actively growing log cannot monopolize this call.
        let mut reader = BufReader::with_capacity(64 * 1024, file.take(meta.len() - cursor.offset));
        let start = cursor.offset;
        let mut records = 0;
        let mut messages = 0;
        let mut pending = false;
        let mut imported_model = None;
        let mut line = Vec::new();
        while records < BATCH_RECORDS && cursor.offset - start < BATCH_BYTES {
            line.clear();
            let size = reader
                .by_ref()
                .take(MAX_RECORD + 1)
                .read_until(b'\n', &mut line)?;
            bytes_read += size as u64;
            if size == 0 {
                break;
            }
            if size as u64 > MAX_RECORD {
                return Err(format!("Record at byte {} exceeds 16 MiB", cursor.offset).into());
            }
            if line.last() != Some(&b'\n') {
                pending = true;
                break;
            }
            let record: Value = serde_json::from_slice(&line).map_err(|_| {
                format!(
                    "Invalid JSON at byte {}; this batch was not committed",
                    cursor.offset
                )
            })?;
            if let (Some(existing), Some((found, _, _))) =
                (&cursor.thread, identity(provider, &record, &path))
                && existing != &found
            {
                return Err(format!(
                    "Session identity changed at byte {}; this batch was not committed",
                    cursor.offset
                )
                .into());
            }
            if cursor.thread.is_none()
                && let Some((id, cwd, parent)) = identity(provider, &record, &path)
            {
                let project = format!("local:{cwd}");
                let title = Path::new(cwd)
                    .file_name()
                    .and_then(|s| s.to_str())
                    .unwrap_or(cwd);
                tx.execute("INSERT INTO projects(id,title,path) VALUES(?1,?2,?3) ON CONFLICT(id) DO NOTHING", params![project,title,cwd])?;
                tx.execute("INSERT INTO threads(id,project_id,title,provider,status,updated_at,parent_id) VALUES(?1,?2,?3,?4,'idle',?5,?6) ON CONFLICT(id) DO NOTHING", params![id,project,format!("{} conversation",if provider=="codex" {"Codex"} else {"Claude"}),provider,meta.mtime(),parent])?;
                remember_session(&tx, provider, &id, cwd, parent.as_deref(), &record)?;
                cursor.thread = Some(id);
            }
            if let Some(id) = &cursor.thread {
                let configuration = if provider == "codex" && record["type"] == "turn_context" {
                    Some((&record["payload"]["model"], &record["payload"]["effort"]))
                } else if provider == "claude"
                    && record["type"] == "assistant"
                    && record["parent_tool_use_id"].is_null()
                {
                    Some((&record["message"]["model"], &record["effort"]))
                } else {
                    None
                };
                if let Some((model, effort)) = configuration
                    && let Some(model) = model
                        .as_str()
                        .filter(|s| !s.is_empty() && !s.starts_with('<'))
                {
                    imported_model = Some((model.to_owned(), effort.as_str().map(str::to_owned)));
                }
                if provider == "claude"
                    && record["type"] == "custom-title"
                    && let Some(title) = record["customTitle"].as_str().filter(|s| !s.is_empty())
                {
                    tx.execute(
                        "UPDATE threads SET title=?2 WHERE id=?1",
                        params![id, short_title(title)],
                    )?;
                    cursor.title_set = true;
                }
                for (index, (kind, text)) in items(provider, &record).into_iter().enumerate() {
                    if text.is_empty() {
                        continue;
                    }
                    if !cursor.title_set && kind == "user" {
                        tx.execute(
                            "UPDATE threads SET title=?2 WHERE id=?1",
                            params![id, short_title(&text)],
                        )?;
                        cursor.title_set = true;
                    }
                    let native_id = if provider == "claude" {
                        record["uuid"].as_str()
                    } else {
                        record["payload"]["id"].as_str()
                    };
                    let item_id = native_id
                        .map(|s| format!("history:id:{s}:{index}"))
                        .unwrap_or_else(|| format!("history:offset:{}:{index}", cursor.offset));
                    tx.execute("INSERT INTO messages(thread_id,item_id,kind,text,text_chars) VALUES(?1,?2,?3,?4,?5) ON CONFLICT(thread_id,item_id) DO UPDATE SET kind=excluded.kind,text=excluded.text,text_chars=excluded.text_chars,revision=messages.revision+1",params![id,item_id,kind,text,text.chars().count() as i64])?;
                    messages += 1;
                }
            } else if !items(provider, &record).is_empty() {
                return Err(format!(
                    "Missing session identity or working directory at byte {}",
                    cursor.offset
                )
                .into());
            }
            cursor.offset += size as u64;
            cursor
                .anchor
                .extend_from_slice(&line[line.len().saturating_sub(128)..]);
            if cursor.anchor.len() > 128 {
                cursor.anchor.drain(..cursor.anchor.len() - 128);
            }
            records += 1;
        }
        // length represents bytes examined, not bytes present when a bounded batch stopped.
        let more = !pending && cursor.offset < meta.len();
        let observed = if more { cursor.offset } else { meta.len() };
        if let Some(id) = &cursor.thread
            && records > 0
        {
            // Publish once per bounded batch. A host choice is authoritative over imported logs.
            if let Some((model, effort)) = imported_model {
                tx.execute("UPDATE threads SET model=?2,effort=?3 WHERE id=?1 AND model_override=0 AND NOT EXISTS(SELECT 1 FROM executions WHERE thread_id=?1) AND (model IS NOT ?2 OR effort IS NOT ?3)", params![id,model,effort])?;
            }
            tx.execute(
                "UPDATE threads SET updated_at=max(updated_at,?2) WHERE id=?1",
                params![id, meta.mtime()],
            )?;
        }
        tx.execute("INSERT INTO imports(path,provider,device,inode,offset,length,modified,nanos,anchor,thread_id,title_set) VALUES(?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11) ON CONFLICT(path) DO UPDATE SET offset=excluded.offset,length=excluded.length,modified=excluded.modified,nanos=excluded.nanos,anchor=excluded.anchor,thread_id=excluded.thread_id,title_set=excluded.title_set",params![path_string,provider,cursor.device as i64,cursor.inode as i64,cursor.offset as i64,observed as i64,meta.mtime(),meta.mtime_nsec(),cursor.anchor,cursor.thread,cursor.title_set])?;
        tx.commit()?;
        Ok(
            json!({"threadId":cursor.thread,"records":records,"messages":messages,"bytesRead":bytes_read,"offset":cursor.offset,"hasMore":more}),
        )
    }
}

fn remember_session(
    tx: &rusqlite::Transaction<'_>,
    provider: &str,
    id: &str,
    cwd: &str,
    parent: Option<&str>,
    record: &Value,
) -> Result<()> {
    let raw = if provider == "codex" {
        record["payload"]["id"].as_str()
    } else {
        record["sessionId"].as_str()
    };
    let reference = raw
        .filter(|_| provider != "claude" || parent.is_none())
        .map(|id| json!({"provider":provider,"id":id,"path":null}).to_string());
    tx.execute("INSERT INTO imported_sessions(thread_id,cwd,reference) VALUES(?1,?2,?3) ON CONFLICT(thread_id) DO NOTHING",params![id,cwd,reference])?;
    if Path::new(cwd).is_absolute() {
        tx.execute("INSERT INTO execution_targets(project_id,host,node_id,cwd,repository,local_files) SELECT project_id,'local','',?2,'',1 FROM threads WHERE id=?1 ON CONFLICT(project_id) DO NOTHING",params![id,cwd])?;
    }
    Ok(())
}

fn identity<'a>(
    provider: &str,
    record: &'a Value,
    path: &Path,
) -> Option<(String, &'a str, Option<String>)> {
    if provider == "codex" {
        if record["type"] != "session_meta" {
            return None;
        }
        let meta = &record["payload"];
        let id = meta["id"].as_str()?;
        let cwd = meta["cwd"].as_str()?;
        let parent = meta["source"]["subagent"]["thread_spawn"]["parent_thread_id"]
            .as_str()
            .map(|s| format!("codex:{s}"));
        Some((format!("codex:{id}"), cwd, parent))
    } else {
        let id = record["sessionId"].as_str()?;
        let cwd = record["cwd"].as_str()?;
        // Claude subagent files share their parent's sessionId; never mix those messages.
        let child = record["agentId"].as_str().or_else(|| {
            (path.parent()?.file_name()? == "subagents")
                .then(|| path.file_stem()?.to_str()?.strip_prefix("agent-"))
                .flatten()
        });
        if let Some(child) = child {
            Some((
                format!("claude:{id}:agent:{child}"),
                cwd,
                Some(format!("claude:{id}")),
            ))
        } else {
            Some((format!("claude:{id}"), cwd, None))
        }
    }
}

fn short_title(text: &str) -> String {
    text.split_whitespace()
        .flat_map(|word| word.chars().chain(std::iter::once(' ')))
        .take(120)
        .collect::<String>()
        .trim_end()
        .to_owned()
}
fn text(value: &Value) -> String {
    match value {
        Value::Null => String::new(),
        Value::String(s) => s.clone(),
        _ => value.to_string(),
    }
}
fn blocks(value: &Value) -> String {
    if let Some(s) = value.as_str() {
        return s.to_owned();
    }
    value
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(|b| {
            b["text"].as_str().map(str::to_owned).or_else(|| {
                matches!(b["type"].as_str(), Some("image" | "input_image"))
                    .then(|| "[Image attachment]".into())
            })
        })
        .collect::<Vec<_>>()
        .join("\n")
}
fn items(provider: &str, record: &Value) -> Vec<(&'static str, String)> {
    if provider == "codex" {
        // event_msg repeats response_item messages and must not create duplicate rows.
        if record["type"] != "response_item" {
            return Vec::new();
        }
        let p = &record["payload"];
        let item = match p["type"].as_str().unwrap_or("") {
            "message" if p["role"] == "user" => ("user", blocks(&p["content"])),
            "message" if p["role"] == "assistant" => ("assistant", blocks(&p["content"])),
            "reasoning" => ("reasoning", blocks(&p["summary"])),
            "function_call" | "custom_tool_call" => (
                "tool",
                format!(
                    "{}\n{}",
                    p["name"].as_str().unwrap_or("Tool"),
                    text(
                        p.get("arguments")
                            .or(p.get("input"))
                            .unwrap_or(&Value::Null)
                    )
                ),
            ),
            "function_call_output" | "custom_tool_call_output" => ("tool", text(&p["output"])),
            "web_search_call" => ("tool", text(&p["action"])),
            _ => return Vec::new(),
        };
        return vec![item];
    }
    // Forwarded child results are not parent assistant messages.
    if !record["parent_tool_use_id"].is_null() {
        return Vec::new();
    }
    let role = match record["type"].as_str() {
        Some("user") => "user",
        Some("assistant") => "assistant",
        _ => return Vec::new(),
    };
    let content = &record["message"]["content"];
    if let Some(s) = content.as_str() {
        return vec![(role, s.to_owned())];
    }
    content
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(|b| {
            Some(match b["type"].as_str()? {
                "text" => (role, text(&b["text"])),
                "thinking" => ("reasoning", text(&b["thinking"])),
                "tool_use" => (
                    "tool",
                    format!(
                        "{}\n{}",
                        b["name"].as_str().unwrap_or("Tool"),
                        text(&b["input"])
                    ),
                ),
                "tool_result" => (
                    "tool",
                    if b["content"].is_array() {
                        blocks(&b["content"])
                    } else {
                        text(&b["content"])
                    },
                ),
                "image" => (role, "[Image attachment]".into()),
                _ => return None,
            })
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write;
    use std::path::PathBuf;
    use std::sync::atomic::{AtomicU64, Ordering};

    struct Fixture(PathBuf);
    impl Fixture {
        fn new() -> Self {
            static NEXT: AtomicU64 = AtomicU64::new(0);
            let path = Path::new(env!("CARGO_MANIFEST_DIR")).join(format!(
                "../.build/import-tests/{}-{}",
                std::process::id(),
                NEXT.fetch_add(1, Ordering::Relaxed)
            ));
            std::fs::create_dir_all(&path).unwrap();
            Self(path)
        }
        fn path(&self, name: &str) -> PathBuf {
            self.0.join(name)
        }
        fn append(&self, name: &str, text: &str) {
            std::fs::create_dir_all(self.path(name).parent().unwrap()).unwrap();
            let mut file = std::fs::OpenOptions::new()
                .create(true)
                .append(true)
                .open(self.path(name))
                .unwrap();
            file.write_all(text.as_bytes()).unwrap();
        }
        fn record(&self, name: &str, value: Value) {
            self.append(name, &format!("{value}\n"));
        }
        fn import(&self, store: &mut Store, provider: &str, name: &str) -> Result<Value> {
            store.call(&json!({"op":"import","provider":provider,"path":self.path(name)}))
        }
    }
    impl Drop for Fixture {
        fn drop(&mut self) {
            std::fs::remove_dir_all(&self.0).unwrap();
        }
    }
    fn header(id: &str) -> Value {
        json!({"type":"session_meta","payload":{"id":id,"cwd":"/work/native"}})
    }
    fn message(role: &str, text: &str) -> Value {
        json!({"type":"response_item","payload":{"type":"message","role":role,"content":[{"type":"output_text","text":text}]}})
    }
    fn count(store: &mut Store) -> Value {
        store.call(&json!({"op":"stats"})).unwrap()["messages"].clone()
    }

    #[test]
    fn imported_execution_uses_raw_identity_and_backfills_existing_unchanged_logs() {
        let f = Fixture::new();
        f.record("session.jsonl", header("raw:opaque/session"));
        f.record("session.jsonl", message("user", "Saved chat"));
        let mut s = Store::open(&f.path("index.db")).unwrap();
        f.import(&mut s, "codex", "session.jsonl").unwrap();
        // Simulate a catalog produced before execution bindings existed.
        s.db.execute("DELETE FROM imported_sessions", []).unwrap();
        s.db.execute("DELETE FROM execution_targets", []).unwrap();
        let backfill = f.import(&mut s, "codex", "session.jsonl").unwrap();
        assert!(backfill["bytesRead"].as_u64().unwrap() > 0);
        assert_eq!(backfill["messages"], 0);
        assert_eq!(
            f.import(&mut s, "codex", "session.jsonl").unwrap()["bytesRead"],
            0
        );
        let execution=s.call(&json!({"op":"bindExecution","threadId":"codex:raw:opaque/session","session":"native-owner"})).unwrap()["execution"].clone();
        assert_eq!(execution["host"], "local");
        assert_eq!(
            execution["launch"]["resume"],
            json!({"provider":"codex","id":"raw:opaque/session","path":null})
        );
        s.call(&json!({"op":"write","threads":[{"id":"fresh","projectId":"local:/work/native","provider":"claude","title":"New local chat"}]})).unwrap();
        let fresh = s
            .call(&json!({"op":"bindExecution","threadId":"fresh","session":"fresh-owner"}))
            .unwrap()["execution"]
            .clone();
        assert_eq!(fresh["host"], "local");
        assert_eq!(fresh["launch"]["cwd"], "/work/native");
        assert!(fresh["launch"]["resume"].is_null());
        assert_eq!(
            s.call(&json!({"op":"project","id":"local:/work/native"}))
                .unwrap()["project"]["localFilesAvailable"],
            true
        );
    }
    #[test]
    fn imported_claude_child_cannot_resume_shared_parent_identity() {
        let f = Fixture::new();
        f.record("subagents/agent-child.jsonl",json!({"sessionId":"parent","cwd":"/work/native","type":"assistant","message":{"content":[{"type":"text","text":"Child reply"}]}}));
        let mut s = Store::open(&f.path("index.db")).unwrap();
        let child = f
            .import(&mut s, "claude", "subagents/agent-child.jsonl")
            .unwrap()["threadId"]
            .clone();
        assert!(
            s.call(&json!({"op":"bindExecution","threadId":child,"session":"do-not-resume"}))
                .is_err()
        );
        assert!(
            s.call(&json!({"op":"threadExecution","threadId":child}))
                .unwrap()["execution"]
                .is_null()
        );
    }

    #[test]
    fn imported_models_follow_records_without_overwriting_host_settings() {
        let f = Fixture::new();
        f.record("models.jsonl", header("models"));
        f.record(
            "models.jsonl",
            json!({"type":"turn_context","payload":{"model":"first","effort":"high"}}),
        );
        let mut store = Store::open(&f.path("index.db")).unwrap();
        f.import(&mut store, "codex", "models.jsonl").unwrap();
        let t = store
            .call(&json!({"op":"thread","id":"codex:models"}))
            .unwrap();
        assert_eq!(t["thread"]["model"], "first");
        assert_eq!(t["thread"]["effort"], "high");
        f.record(
            "models.jsonl",
            json!({"type":"turn_context","payload":{"model":"second"}}),
        );
        f.import(&mut store, "codex", "models.jsonl").unwrap();
        let t = store
            .call(&json!({"op":"thread","id":"codex:models"}))
            .unwrap();
        assert_eq!(t["thread"]["model"], "second");
        assert!(t["thread"]["effort"].is_null());
        store.call(&json!({"op":"write","threads":[{"id":"codex:models","projectId":"local:/work/native","title":"Host choice","provider":"codex","model":"host-model","effort":"medium"}]})).unwrap();
        f.record(
            "models.jsonl",
            json!({"type":"turn_context","payload":{"model":"older-log-model","effort":"low"}}),
        );
        f.import(&mut store, "codex", "models.jsonl").unwrap();
        let t = store
            .call(&json!({"op":"thread","id":"codex:models"}))
            .unwrap();
        assert_eq!(t["thread"]["model"], "host-model");
        assert_eq!(t["thread"]["effort"], "medium");
        f.record("claude-models.jsonl", json!({"type":"assistant","uuid":"a","sessionId":"models","cwd":"/work/native","effort":"high","message":{"model":"claude-model","content":[{"type":"text","text":"Saved reply"}]}}));
        f.record("claude-models.jsonl", json!({"type":"assistant","uuid":"b","parent_tool_use_id":"worker","message":{"model":"child-model","content":[]}}));
        f.record(
            "claude-models.jsonl",
            json!({"type":"assistant","uuid":"c","message":{"model":"<synthetic>","content":[]}}),
        );
        f.import(&mut store, "claude", "claude-models.jsonl")
            .unwrap();
        let t = store
            .call(&json!({"op":"thread","id":"claude:models"}))
            .unwrap();
        assert_eq!(t["thread"]["model"], "claude-model");
        assert_eq!(t["thread"]["effort"], "high");
        assert_eq!(
            f.import(&mut store, "claude", "claude-models.jsonl")
                .unwrap()["bytesRead"],
            0
        );
    }

    #[test]
    fn cursor_survives_reopen_and_partial_lines_without_rereading_history() {
        let f = Fixture::new();
        f.record("codex.jsonl", header("saved"));
        f.record("codex.jsonl", message("user", "Build native components"));
        let pending = message("assistant", "Ready").to_string();
        f.append("codex.jsonl", &pending[..30]);
        let mut store = Store::open(&f.path("index.db")).unwrap();
        let first = f.import(&mut store, "codex", "codex.jsonl").unwrap();
        assert_eq!(first["records"], 2);
        assert_eq!(first["hasMore"], false);
        assert_eq!(count(&mut store), 1);
        drop(store);
        let mut store = Store::open(&f.path("index.db")).unwrap();
        assert_eq!(
            f.import(&mut store, "codex", "codex.jsonl").unwrap()["bytesRead"],
            0
        );
        f.append("codex.jsonl", &format!("{}\n", &pending[30..]));
        let next = f.import(&mut store, "codex", "codex.jsonl").unwrap();
        assert_eq!(next["records"], 1);
        assert_eq!(count(&mut store), 2);
        assert!(next["bytesRead"].as_u64().unwrap() <= pending.len() as u64 + 129);
        assert_eq!(
            f.import(&mut store, "codex", "codex.jsonl").unwrap()["bytesRead"],
            0
        );
        let detail = store
            .call(&json!({"op":"thread","id":"codex:saved"}))
            .unwrap();
        assert_eq!(detail["thread"]["title"], "Build native components");
        assert_eq!(detail["thread"]["status"], "idle");
    }

    #[test]
    fn long_imports_yield_bounded_batches_and_skip_duplicate_event_envelopes() {
        let f = Fixture::new();
        f.record("long.jsonl", header("long"));
        for i in 0..2000 {
            f.record("long.jsonl", message("assistant", &format!("Row {i}")));
        }
        f.record(
            "long.jsonl",
            json!({"type":"event_msg","payload":{"type":"agent_message","message":"Row 1999"}}),
        );
        let mut store = Store::open(&f.path("index.db")).unwrap();
        let mut batches = 0;
        loop {
            let batch = f.import(&mut store, "codex", "long.jsonl").unwrap();
            batches += 1;
            assert!(batch["records"].as_u64().unwrap() <= 128);
            if batch["hasMore"] != true {
                break;
            }
        }
        assert!(batches > 10);
        assert_eq!(count(&mut store), 2000);
        let page = store
            .call(&json!({"op":"messages","threadId":"codex:long"}))
            .unwrap();
        assert_eq!(page["items"].as_array().unwrap().len(), 80);
        assert_eq!(page["items"][79]["text"], "Row 1999");
        assert_eq!(
            f.import(&mut store, "codex", "long.jsonl").unwrap()["bytesRead"],
            0
        );
    }

    #[test]
    fn malformed_records_roll_back_messages_and_cursor() {
        let f = Fixture::new();
        f.record("log.jsonl", header("invalid"));
        let mut store = Store::open(&f.path("index.db")).unwrap();
        f.import(&mut store, "codex", "log.jsonl").unwrap();
        f.record(
            "log.jsonl",
            message("assistant", "Do not commit this batch"),
        );
        f.append("log.jsonl", "invalid\n");
        assert!(
            f.import(&mut store, "codex", "log.jsonl")
                .unwrap_err()
                .to_string()
                .contains("Invalid JSON")
        );
        assert_eq!(count(&mut store), 0);
        assert!(f.import(&mut store, "codex", "log.jsonl").is_err());
        assert_eq!(count(&mut store), 0);
    }

    #[test]
    fn replacements_and_truncation_preserve_existing_history() {
        let f = Fixture::new();
        f.record("log.jsonl", header("original"));
        f.record("log.jsonl", message("assistant", "Keep me"));
        let mut store = Store::open(&f.path("index.db")).unwrap();
        f.import(&mut store, "codex", "log.jsonl").unwrap();
        std::fs::rename(f.path("log.jsonl"), f.path("original.jsonl")).unwrap();
        f.record("log.jsonl", header("replacement"));
        assert!(
            f.import(&mut store, "codex", "log.jsonl")
                .unwrap_err()
                .to_string()
                .contains("replaced or truncated")
        );
        assert_eq!(count(&mut store), 1);
        std::fs::remove_file(f.path("log.jsonl")).unwrap();
        std::fs::rename(f.path("original.jsonl"), f.path("log.jsonl")).unwrap();
        std::fs::OpenOptions::new()
            .write(true)
            .open(f.path("log.jsonl"))
            .unwrap()
            .set_len(1)
            .unwrap();
        assert!(f.import(&mut store, "codex", "log.jsonl").is_err());
        assert_eq!(count(&mut store), 1);
    }

    #[test]
    fn claude_preserves_tools_reasoning_native_ids_and_subagent_boundaries() {
        let f = Fixture::new();
        f.record("parent.jsonl",json!({"type":"user","sessionId":"parent","cwd":"/work/native","uuid":"u","message":{"content":"Parent request"}}));
        f.record("parent.jsonl",json!({"type":"assistant","sessionId":"parent","cwd":"/work/native","uuid":"a","message":{"content":[{"type":"text","text":"Partial"},{"type":"tool_use","name":"Read","input":{"file":"Cargo.toml"}}]}}));
        f.record("parent.jsonl",json!({"type":"assistant","uuid":"a","message":{"content":[{"type":"text","text":"Final"},{"type":"tool_use","name":"Read","input":{"file":"Cargo.toml"}}]}}));
        f.record("parent.jsonl",json!({"type":"user","message":{"content":[{"type":"tool_result","content":[{"type":"text","text":"File contents"}]}]}}));
        f.record("parent.jsonl",json!({"type":"assistant","parent_tool_use_id":"child","message":{"content":"Forwarded child text"}}));
        f.record("parent/subagents/agent-worker.jsonl",json!({"type":"assistant","sessionId":"parent","cwd":"/work/native","isSidechain":true,"message":{"content":[{"type":"thinking","thinking":"Check paging"},{"type":"text","text":"Child result"}]}}));
        let mut store = Store::open(&f.path("index.db")).unwrap();
        f.import(&mut store, "claude", "parent/subagents/agent-worker.jsonl")
            .unwrap();
        f.import(&mut store, "claude", "parent.jsonl").unwrap();
        let page = store
            .call(&json!({"op":"messages","threadId":"claude:parent"}))
            .unwrap();
        assert_eq!(page["items"].as_array().unwrap().len(), 4);
        assert_eq!(page["items"][1]["text"], "Final");
        assert_eq!(page["items"][3]["kind"], "tool");
        let detail = store
            .call(&json!({"op":"thread","id":"claude:parent"}))
            .unwrap();
        assert_eq!(detail["subagents"][0]["id"], "claude:parent:agent:worker");
        let list = store
            .call(&json!({"op":"threads","projectId":"local:/work/native"}))
            .unwrap();
        assert_eq!(list["items"].as_array().unwrap().len(), 1);
        let child = store
            .call(&json!({"op":"messages","threadId":"claude:parent:agent:worker"}))
            .unwrap();
        assert_eq!(child["items"][0]["kind"], "reasoning");
        assert_eq!(child["items"][1]["text"], "Child result");
        let known: serde_json::Map<String, Value> = page["items"]
            .as_array()
            .unwrap()
            .iter()
            .map(|item| (item["sequence"].to_string(), item["revision"].clone()))
            .collect();
        f.record("parent.jsonl",json!({"type":"assistant","uuid":"a","message":{"content":[{"type":"text","text":"Revised"},{"type":"tool_use","name":"Read","input":{"file":"Cargo.toml"}}]}}));
        f.import(&mut store, "claude", "parent.jsonl").unwrap();
        let delta = store
            .call(&json!({"op":"messages","threadId":"claude:parent","known":known}))
            .unwrap();
        assert_eq!(delta["order"], page["order"]);
        assert_eq!(delta["items"].as_array().unwrap().len(), 2);
        assert_eq!(delta["items"][0]["text"], "Revised");
        assert_eq!(delta["items"][0]["revision"], 2);
    }

    #[test]
    fn concurrent_importers_share_a_monotonic_cursor() {
        let f = Fixture::new();
        f.record("shared.jsonl", header("shared"));
        for i in 0..500 {
            f.record("shared.jsonl", message("assistant", &format!("Row {i}")));
        }
        let mut store = Store::open(&f.path("index.db")).unwrap();
        let barrier = std::sync::Arc::new(std::sync::Barrier::new(2));
        let workers: Vec<_> = (0..2)
            .map(|_| {
                let database = f.path("index.db");
                let source = f.path("shared.jsonl");
                let barrier = barrier.clone();
                std::thread::spawn(move || {
                    let mut store = Store::open(&database).unwrap();
                    barrier.wait();
                    loop {
                        if store
                            .call(&json!({"op":"import","provider":"codex","path":source}))
                            .unwrap()["hasMore"]
                            != true
                        {
                            break;
                        }
                    }
                })
            })
            .collect();
        for worker in workers {
            worker.join().unwrap();
        }
        assert_eq!(count(&mut store), 500);
        let last = f.import(&mut store, "codex", "shared.jsonl").unwrap();
        assert_eq!(last["bytesRead"], 0);
        assert_eq!(
            last["offset"],
            std::fs::metadata(f.path("shared.jsonl")).unwrap().len()
        );
    }

    #[test]
    fn oversized_records_and_mixed_sessions_fail_without_partial_writes() {
        let f = Fixture::new();
        f.record("huge.jsonl", header("huge"));
        f.append("huge.jsonl", &"x".repeat(MAX_RECORD as usize + 1));
        let mut store = Store::open(&f.path("index.db")).unwrap();
        assert!(
            f.import(&mut store, "codex", "huge.jsonl")
                .unwrap_err()
                .to_string()
                .contains("exceeds 16 MiB")
        );
        assert_eq!(store.call(&json!({"op":"stats"})).unwrap()["threads"], 0);
        f.record("mixed.jsonl", header("one"));
        f.record("mixed.jsonl", message("user", "hello"));
        f.record("mixed.jsonl", header("two"));
        assert!(
            f.import(&mut store, "codex", "mixed.jsonl")
                .unwrap_err()
                .to_string()
                .contains("identity changed")
        );
        assert_eq!(count(&mut store), 0);
    }
}
