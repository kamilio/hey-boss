//! Durable interactive sessions, independent of workers and job capacity.
//! SQLite is the local command transport; the detached owner alone touches the provider.
#[path = "agent_tasks.rs"]
pub mod tasks;
use crate::agent_runtime::{AgentSession, Event, Launch, ModelSelection, Provider, SessionRef};
use rusqlite::{Connection, OptionalExtension, Transaction, TransactionBehavior, params};
use serde::Deserialize;
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::{
    fs::{self, File, OpenOptions},
    io,
    os::{
        fd::AsRawFd,
        unix::{
            fs::{OpenOptionsExt, PermissionsExt},
            process::CommandExt,
        },
    },
    path::{Path, PathBuf},
    process::{Command, Stdio},
    time::{Duration, Instant},
};

const REQUEST_BYTES: usize = 8 * 1024 * 1024;
const PAGE_BYTES: usize = 1024 * 1024;
const IDLE_GRACE: Duration = Duration::from_secs(30);
type Result<T> = std::result::Result<T, Box<dyn std::error::Error + Send + Sync>>;

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Selection {
    provider: Provider,
    cwd: PathBuf,
    model: Option<ModelSelection>,
    effort: Option<String>,
    resume: Option<SessionRef>,
}
impl Selection {
    fn launch(self) -> io::Result<Launch> {
        if !self.cwd.is_absolute() || !self.cwd.is_dir() {
            return Err(invalid(
                "Session cwd must be an existing absolute directory on its owning machine",
            ));
        }
        let mut execution = crate::issues::worker::ExecutionSettings::default();
        let mut env = Default::default();
        if let Some(effort) = self.effort.filter(|v| !v.is_empty()) {
            match self.provider {
                Provider::Codex => {
                    execution.reasoning = effort;
                    execution.validate().map_err(io::Error::other)?;
                }
                Provider::Claude
                    if ["low", "medium", "high", "xhigh", "max"].contains(&effort.as_str()) =>
                {
                    env = std::collections::BTreeMap::from([(
                        "CLAUDE_CODE_EFFORT_LEVEL".into(),
                        effort.into(),
                    )]);
                }
                _ => {
                    return Err(invalid(
                        "Choose a reasoning effort supported by this provider",
                    ));
                }
            }
        }
        Ok(Launch {
            provider: self.provider,
            cwd: self.cwd,
            model: self.model,
            resume: self.resume,
            binary: None,
            env,
            output_schema: None,
            codex_execution: execution,
        })
    }
}
fn invalid(message: &str) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidInput, message)
}
fn field<'a>(value: &'a Value, name: &str) -> io::Result<&'a str> {
    value[name]
        .as_str()
        .filter(|v| !v.is_empty())
        .ok_or_else(|| invalid(&format!("Missing {name}")))
}
fn key(value: &str) -> io::Result<()> {
    if value.is_empty() || value.len() > 512 || value.chars().any(char::is_control) {
        return Err(invalid("Invalid session or request identity"));
    }
    Ok(())
}
fn private_file(path: &Path) -> io::Result<File> {
    OpenOptions::new()
        .create(true)
        .read(true)
        .write(true)
        .mode(0o600)
        .custom_flags(libc::O_NOFOLLOW)
        .open(path)
}
fn directory(state: &Path) -> io::Result<PathBuf> {
    let dir = state.join("agent-sessions");
    fs::create_dir_all(&dir)?;
    if fs::symlink_metadata(&dir)?.file_type().is_symlink() {
        return Err(invalid("Session state directory must not be a symlink"));
    }
    fs::set_permissions(&dir, fs::Permissions::from_mode(0o700))?;
    Ok(dir)
}
fn database(dir: &Path) -> Result<Connection> {
    let path = dir.join("sessions.db");
    private_file(&path)?;
    let db = Connection::open(path)?;
    db.busy_timeout(Duration::from_secs(5))?;
    db.execute_batch(
        "PRAGMA journal_mode=WAL; PRAGMA synchronous=FULL;
        CREATE TABLE IF NOT EXISTS sessions (
            id TEXT PRIMARY KEY, launch TEXT NOT NULL, state TEXT NOT NULL DEFAULT '{}',
            phase TEXT NOT NULL DEFAULT 'starting', pid INTEGER, process_start TEXT,
            provider_pid INTEGER, provider_start TEXT, error TEXT);
        CREATE INDEX IF NOT EXISTS sessions_provider_reference ON sessions(
            json_extract(state,'$.session.provider'),json_extract(state,'$.session.id'));
        CREATE TABLE IF NOT EXISTS commands (
            sequence INTEGER PRIMARY KEY AUTOINCREMENT, session TEXT NOT NULL,
            request_id TEXT NOT NULL, payload TEXT NOT NULL, status TEXT NOT NULL,
            result TEXT, error TEXT, UNIQUE(session,request_id));
        CREATE INDEX IF NOT EXISTS commands_pending ON commands(session,status,sequence);
        CREATE TABLE IF NOT EXISTS events (
            session TEXT NOT NULL, sequence INTEGER NOT NULL, event TEXT NOT NULL,
            PRIMARY KEY(session,sequence));",
    )?;
    let migration = Transaction::new_unchecked(&db, TransactionBehavior::Immediate)?;
    let has_time: bool = migration.query_row(
        "SELECT EXISTS(SELECT 1 FROM pragma_table_info('events') WHERE name='created_at')",
        [],
        |r| r.get(0),
    )?;
    if !has_time {
        migration.execute_batch("ALTER TABLE events ADD COLUMN created_at INTEGER")?;
    }
    migration.execute_batch("CREATE TRIGGER IF NOT EXISTS event_created_at AFTER INSERT ON events WHEN new.created_at IS NULL BEGIN
        UPDATE events SET created_at=unixepoch() WHERE session=new.session AND sequence=new.sequence;
        END;")?;
    migration.execute_batch("CREATE INDEX IF NOT EXISTS task_completions ON events(session,sequence) WHERE json_type(event,'$.TurnCompleted') IS NOT NULL;")?;
    migration.commit()?;
    Ok(db)
}
fn lock(dir: &Path, id: &str, suffix: &str, wait: bool) -> io::Result<File> {
    let hash = format!("{:x}", Sha256::digest(id.as_bytes()));
    let file = private_file(&dir.join(format!("{hash}.{suffix}")))?;
    if unsafe {
        libc::flock(
            file.as_raw_fd(),
            libc::LOCK_EX | if wait { 0 } else { libc::LOCK_NB },
        )
    } != 0
    {
        return Err(io::Error::last_os_error());
    }
    Ok(file)
}
fn alive(pid: Option<u32>, identity: Option<&str>) -> bool {
    pid.zip(identity).is_some_and(|(pid, identity)| {
        crate::agents::process_identity(pid).as_deref() == Some(identity)
    })
}
fn claim_provider(
    db: &Connection,
    dir: &Path,
    id: &str,
    reference: Option<&SessionRef>,
    held: &mut Option<(Provider, String, File)>,
) -> Result<()> {
    let Some(reference) = reference else {
        return Ok(());
    };
    if let Some((provider, session, _)) = held {
        if *provider == reference.provider && *session == reference.id {
            return Ok(());
        }
        return Err(invalid("Provider changed its owned session identity").into());
    }
    let identity = serde_json::to_string(&(reference.provider, &reference.id))?;
    let guard = lock(dir, &identity, "provider-owner", false).map_err(|error| {
        if error.kind() == io::ErrorKind::WouldBlock {
            invalid("This provider session already has a native owner on this machine")
        } else {
            error
        }
    })?;
    // A dead owner releases its lock, but its provider can still be running.
    // Only that original native session may recover and clean up its process.
    let mut query = db.prepare("SELECT id,pid,process_start,provider_pid,provider_start,phase FROM sessions WHERE json_extract(state,'$.session.provider')=?1 AND json_extract(state,'$.session.id')=?2 AND id!=?3")?;
    let mut rows = query.query(params![reference.provider.name(), reference.id, id])?;
    while let Some(row) = rows.next()? {
        let owner_pid = row.get(1)?;
        let owner_identity: Option<String> = row.get(2)?;
        let provider_pid = row.get(3)?;
        let provider_identity: Option<String> = row.get(4)?;
        let phase: String = row.get(5)?;
        if phase != "starting" && alive(owner_pid, owner_identity.as_deref())
            || alive(provider_pid, provider_identity.as_deref())
            || provider_pid
                .map(process_group_exists)
                .transpose()?
                .unwrap_or(false)
        {
            let owner: String = row.get(0)?;
            return Err(invalid(&format!(
                "This provider session is still owned by native session {owner}; resume that session"
            ))
            .into());
        }
    }
    *held = Some((reference.provider, reference.id.clone(), guard));
    Ok(())
}
fn owner(db: &Connection, id: &str) -> Result<Value> {
    let (pid, start): (Option<u32>, Option<String>) = db.query_row(
        "SELECT pid,process_start FROM sessions WHERE id=?1",
        [id],
        |r| Ok((r.get(0)?, r.get(1)?)),
    )?;
    Ok(json!({"pid":pid,"process_start":start,"alive":alive(pid,start.as_deref())}))
}
fn receipt(db: &Connection, id: &str, request: &str) -> Result<Option<Value>> {
    let row: Option<(String, Option<String>, Option<String>)> = db
        .query_row(
            "SELECT status,result,error FROM commands WHERE session=?1 AND request_id=?2",
            params![id, request],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
        )
        .optional()?;
    row.map(|(mut status, result, mut error)| {
        if matches!(status.as_str(), "queued" | "running") && owner(db, id)?["alive"] != true {
            status = "uncertain".into();
            error =
                Some("Owner ended before acknowledging this command; it was not replayed".into());
        }
        Ok(json!({"request_id":request,"status":status,
        "result":result.map(|r|serde_json::from_str::<Value>(&r)).transpose()?,"error":error}))
    })
    .transpose()
}
fn snapshot(db: &Connection, id: &str) -> Result<Value> {
    let (state, phase, error): (String, String, Option<String>) = db
        .query_row(
            "SELECT state,phase,error FROM sessions WHERE id=?1",
            [id],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
        )
        .optional()?
        .ok_or_else(|| invalid("Session is not started"))?;
    let mut state: Value = serde_json::from_str(&state)?;
    let owner = owner(db, id)?;
    // A dead owner never means its last observed turn completed.
    if owner["alive"] != true && !matches!(phase.as_str(), "idle" | "stopped") {
        state["outcome_uncertain"] = json!(true);
    }
    Ok(json!({"ok":true,"session":id,"state":state,"phase":phase,"owner":owner,"error":error}))
}
fn command_response(db: &Connection, id: &str, receipt: Value) -> Result<Value> {
    let exists: bool = db.query_row(
        "SELECT EXISTS(SELECT 1 FROM sessions WHERE id=?1)",
        [id],
        |r| r.get(0),
    )?;
    let mut result = if exists {
        snapshot(db, id)?
    } else if receipt["status"] == "failed"
        && receipt["result"]["rejected"] == true
        && receipt["result"]["session_created"] == false
    {
        json!({"ok":true,"session":id})
    } else {
        return Err(invalid("Session is not started").into());
    };
    result["receipt"] = receipt;
    Ok(result)
}
fn reject_command(
    tx: Transaction<'_>,
    id: &str,
    request: &str,
    payload: &str,
    error: impl std::fmt::Display,
) -> Result<Value> {
    let exists: bool = tx.query_row(
        "SELECT EXISTS(SELECT 1 FROM sessions WHERE id=?1)",
        [id],
        |r| r.get(0),
    )?;
    let proof = json!({"rejected":true,"session_created":exists});
    tx.execute(
        "INSERT INTO commands(session,request_id,payload,status,result,error) VALUES(?1,?2,?3,'failed',?4,?5)",
        params![id, request, payload, proof.to_string(), error.to_string()],
    )?;
    let receipt = receipt(&tx, id, request)?.unwrap();
    if exists {
        event(&tx, id, &json!({"Command":receipt}))?;
    }
    let result = command_response(&tx, id, receipt)?;
    tx.commit()?;
    Ok(result)
}
fn spawn(dir: &Path, state: &Path, binary: &Path, db: &Connection, id: &str) -> Result<()> {
    let hash = format!("{:x}", Sha256::digest(id.as_bytes()));
    let log = OpenOptions::new()
        .create(true)
        .append(true)
        .mode(0o600)
        .custom_flags(libc::O_NOFOLLOW)
        .open(dir.join(format!("{hash}.log")))?;
    let mut command = Command::new(binary);
    command
        .args(["agent", "session-owner", "--state"])
        .arg(state)
        .args(["--id", id])
        .stdin(Stdio::null())
        .stdout(log.try_clone()?)
        .stderr(log);
    unsafe {
        command.pre_exec(|| {
            if libc::setsid() < 0 {
                Err(io::Error::last_os_error())
            } else {
                Ok(())
            }
        });
    }
    let mut child = command.spawn()?;
    let pid = child.id();
    let registered = (|| -> Result<()> {
        let start = crate::agents::process_identity(pid)
            .ok_or_else(|| invalid("Cannot verify session owner identity"))?;
        db.execute(
            "UPDATE sessions SET pid=?2,process_start=?3 WHERE id=?1",
            params![id, pid, start],
        )?;
        Ok(())
    })();
    if let Err(error) = registered {
        // The caller still holds launch.lock, so this child cannot own a provider yet.
        let _ = child.kill();
        let _ = child.wait();
        return Err(error);
    }
    // Reap only; dropping the caller or this thread must never terminate the owner.
    std::thread::spawn(move || {
        let _ = child.wait();
    });
    Ok(())
}

/// Route an owned session operation to its host. Local owners survive the calling process.
pub fn call(host: &str, mut request: Value) -> io::Result<Value> {
    request["kind"] = json!("agent_session");
    request["host"] = json!(host);
    let node = crate::issues::identity::machine().map_err(io::Error::other)?;
    let response = if host == "local" || host == node {
        if request
            .get("node_id")
            .is_some_and(|owner| owner.as_str() != Some(node.as_str()))
        {
            return Err(invalid(
                "Session owning machine identity changed; nothing was executed",
            ));
        }
        let state = std::env::var_os("HEY_BOSS_FLEET_STATE")
            .map(PathBuf::from)
            .or_else(|| {
                std::env::var_os("HOME").map(|p| PathBuf::from(p).join(".local/share/hey-boss"))
            })
            .ok_or_else(|| invalid("HOME is missing"))?;
        let current = std::env::current_exe()?;
        let binary = if current
            .file_name()
            .is_some_and(|name| name == "hey-boss" || name == "hb")
        {
            current
        } else {
            // GUI apps inherit launchd's minimal PATH, not the user's shell PATH.
            let mut directories: Vec<_> =
                std::env::split_paths(&std::env::var_os("PATH").unwrap_or_default()).collect();
            if let Some(home) = std::env::var_os("HOME") {
                let home = PathBuf::from(home);
                directories.extend([home.join(".local/bin"), home.join(".cargo/bin")]);
            }
            directories.extend(["/opt/homebrew/bin".into(), "/usr/local/bin".into()]);
            crate::agent_runtime::find_executable(
                directories.into_iter().map(|p| p.join("hey-boss")),
            )?
            .ok_or_else(|| invalid("Install hey-boss to own local sessions"))?
        };
        self::request(&state, &binary, &request)?
    } else {
        crate::fleet::call(&request).map_err(io::Error::other)?
    };
    if response["ok"] == false {
        return Err(io::Error::other(
            response["error"]
                .as_str()
                .unwrap_or("Session request failed"),
        ));
    }
    Ok(response)
}

/// Queue a durable mutation or read a bounded snapshot. No provider work runs on this caller.
pub fn request(state: &Path, binary: &Path, request: &Value) -> io::Result<Value> {
    request_inner(state, binary, request).map_err(io::Error::other)
}

/// Read an owned conversation without starting or resuming its provider.
pub(crate) fn conversation(
    state: &Path,
    id: &str,
    window: &crate::agent_conversations::Window,
) -> io::Result<Value> {
    let read = || -> Result<Value> {
        key(id)?;
        let db = database(&directory(state)?)?;
        let tx = db.unchecked_transaction()?;
        let mut result = snapshot(&tx, id)?;
        let backwards = window.latest || window.before.is_some();
        if window.at.is_some() {
            return Err(invalid("Owned conversations do not use transcript byte offsets").into());
        }
        let boundary = if backwards {
            window.before.unwrap_or(i64::MAX as u64)
        } else {
            window.cursor
        };
        if boundary > i64::MAX as u64 {
            return Err(invalid("Invalid conversation cursor").into());
        }
        let sql = if backwards {
            "SELECT sequence,event,created_at FROM events WHERE session=?1 AND sequence<?2 ORDER BY sequence DESC LIMIT 201"
        } else {
            "SELECT sequence,event,created_at FROM events WHERE session=?1 AND sequence>?2 ORDER BY sequence LIMIT 201"
        };
        let mut query = tx.prepare(sql)?;
        let mut rows = query.query(params![id, boundary])?;
        let mut events = Vec::new();
        let mut bytes = 0;
        let mut more = false;
        while let Some(row) = rows.next()? {
            let encoded: String = row.get(1)?;
            if events.len() == 200 || (!events.is_empty() && bytes + encoded.len() > PAGE_BYTES) {
                more = true;
                break;
            }
            bytes += encoded.len();
            events.push(json!({"sequence":row.get::<_,u64>(0)?,"event":serde_json::from_str::<Value>(&encoded)?,"timestamp":row.get::<_,Option<i64>>(2)?}));
        }
        if backwards {
            events.reverse();
        }
        let first = events
            .first()
            .and_then(|e| e["sequence"].as_u64())
            .unwrap_or(0);
        result["cursor"] = json!(
            events
                .last()
                .and_then(|e| e["sequence"].as_u64())
                .unwrap_or(window.cursor)
        );
        result["older_cursor"] = json!(first);
        result["has_earlier"] = json!(backwards && more);
        result["has_more"] = json!(!backwards && more);
        result["events"] = json!(events);
        Ok(result)
    };
    read().map_err(io::Error::other)
}
fn request_inner(state: &Path, binary: &Path, request: &Value) -> Result<Value> {
    let id = field(request, "session")?;
    key(id)?;
    let action = field(request, "action")?;
    if serde_json::to_vec(request)?.len() > REQUEST_BYTES {
        return Err(invalid("Session request exceeds 8 MiB").into());
    }
    if action.starts_with("task_") {
        return tasks::request(state, binary, request);
    }
    if action == "conversation" {
        return Ok(crate::agent_conversations::owned_conversation(
            state,
            id,
            &serde_json::from_value(request.clone())?,
        )?);
    }
    let dir = directory(state)?;
    let db = database(&dir)?;
    if matches!(action, "inspect" | "events") {
        let tx = db.unchecked_transaction()?;
        if action == "inspect"
            && let Some(request) = request["request_id"].as_str()
            && let Some(receipt) = receipt(&tx, id, request)?
        {
            let result = command_response(&tx, id, receipt)?;
            tx.commit()?;
            return Ok(result);
        }
        let mut result = snapshot(&tx, id)?;
        if let Some(request) = request["request_id"].as_str() {
            result["receipt"] = receipt(&tx, id, request)?.unwrap_or(Value::Null);
        }
        if action == "events" {
            read_events(&tx, id, request, &mut result)?;
        }
        tx.commit()?;
        return Ok(result);
    }
    if !matches!(
        action,
        "start" | "prompt" | "queue" | "steer" | "interrupt" | "input" | "goal" | "stop"
    ) {
        return Err(invalid("Unknown session action").into());
    }
    let request_id = field(request, "request_id")?;
    key(request_id)?;
    if matches!(action, "prompt" | "steer" | "queue") {
        field(request, "text")?;
    }
    let mut payload = request.clone();
    for key in [
        "kind",
        "host",
        "id",
        "version",
        "node_id",
        "session",
        "request_id",
    ] {
        payload
            .as_object_mut()
            .ok_or_else(|| invalid("Expected session request object"))?
            .remove(key);
    }
    let payload = serde_json::to_string(&payload)?;
    // Also serializes the spawn/register boundary across independent CLI clients.
    let _launch = lock(&dir, id, "launch", true)?;
    let tx = Transaction::new_unchecked(&db, TransactionBehavior::Immediate)?;
    if let Some(previous) = tx
        .query_row(
            "SELECT payload FROM commands WHERE session=?1 AND request_id=?2",
            params![id, request_id],
            |r| r.get::<_, String>(0),
        )
        .optional()?
    {
        if previous != payload {
            return Err(
                invalid("Request identity was already used with different session input").into(),
            );
        }
        let result = command_response(&tx, id, receipt(&tx, id, request_id)?.unwrap())?;
        tx.commit()?;
        return Ok(result);
    }
    let existing: Option<(String, String)> = tx
        .query_row("SELECT phase,state FROM sessions WHERE id=?1", [id], |r| {
            Ok((r.get(0)?, r.get(1)?))
        })
        .optional()?;
    let live = existing.is_some() && owner(&tx, id)?["alive"] == true;
    if matches!(action, "start" | "prompt" | "queue" | "steer" | "goal") && tasks::exists(&tx, id)?
    {
        return reject_command(
            tx,
            id,
            request_id,
            &payload,
            "A task owns one assignment; start a new task instead of reusing its session",
        );
    }
    if request.get("task").is_some() {
        if action != "start" || existing.is_some() || !request["launch"]["resume"].is_null() {
            return reject_command(
                tx,
                id,
                request_id,
                &payload,
                "A task requires a new session",
            );
        }
        field(request, "task")?;
        field(&request["launch"], "cwd")?;
    }
    let start = if action == "start" {
        let mut spec = request["launch"].clone();
        // Machine-level sessions resolve their home on the execution host.
        if spec.is_object() && spec.get("cwd").is_none() {
            spec["cwd"] = json!(
                std::env::var_os("HOME")
                    .map(PathBuf::from)
                    .ok_or_else(|| invalid("HOME is missing"))?
            );
        }
        if existing.is_some() && spec.get("effort").is_none() {
            let saved: String =
                tx.query_row("SELECT launch FROM sessions WHERE id=?1", [id], |r| {
                    r.get(0)
                })?;
            if let Some(effort) = serde_json::from_str::<Value>(&saved)?.get("effort") {
                spec["effort"] = effort.clone();
            }
        }
        let selection: Selection = match serde_json::from_value(spec.clone()) {
            Ok(selection) => selection,
            Err(error) => return reject_command(tx, id, request_id, &payload, error),
        };
        let launch = match selection.launch() {
            Ok(launch) => launch,
            Err(error) => return reject_command(tx, id, request_id, &payload, error),
        };
        if let Some((_, state)) = &existing {
            if live {
                return reject_command(
                    tx,
                    id,
                    request_id,
                    &payload,
                    "This session already has an owner",
                );
            }
            let saved: Value = serde_json::from_str(state)?;
            if !saved["session"].is_null()
                && serde_json::to_value(&launch.resume)? != saved["session"]
            {
                return reject_command(
                    tx,
                    id,
                    request_id,
                    &payload,
                    "Restart requires the exact saved session reference",
                );
            }
        }
        let initial = json!({"provider":launch.provider,"session":launch.resume,"turn":null,"pending_requests":[],"capabilities":launch.provider.capabilities(),"stopped":false,"outcome_uncertain":false});
        Some((spec, initial))
    } else if existing.is_none() {
        return reject_command(tx, id, request_id, &payload, "Session is not started");
    } else {
        None
    };
    let phase = existing
        .as_ref()
        .map(|v| v.0.as_str())
        .unwrap_or("starting");
    if !live
        && action != "start"
        && !(phase == "idle" && matches!(action, "prompt" | "queue" | "goal"))
    {
        return reject_command(
            tx,
            id,
            request_id,
            &payload,
            "Session owner stopped; inspect its state and explicitly resume before sending",
        );
    }
    let queued: i64 = if live {
        tx.query_row(
            "SELECT count(*) FROM commands WHERE session=?1 AND status IN ('queued','running')",
            [id],
            |r| r.get(0),
        )?
    } else {
        0
    };
    if queued >= 64 && matches!(action, "prompt" | "queue" | "steer")
        || queued >= 80 && !matches!(action, "interrupt" | "stop")
    {
        return reject_command(
            tx,
            id,
            request_id,
            &payload,
            "Session command queue is full",
        );
    }
    if matches!(action,"interrupt"|"stop") && tx.query_row("SELECT EXISTS(SELECT 1 FROM commands WHERE session=?1 AND status IN ('queued','running') AND json_extract(payload,'$.action')=?2)",params![id,action],|r|r.get::<_,bool>(0))? {
        return reject_command(tx, id, request_id, &payload, "This session control is already queued");
    }
    if let Some((spec, initial)) = start {
        tx.execute("INSERT INTO sessions(id,launch,state) VALUES(?1,?2,?3) ON CONFLICT(id) DO UPDATE SET launch=excluded.launch,phase='starting',error=NULL",params![id,spec.to_string(),initial.to_string()])?;
    }
    if !live {
        let abandoned:Vec<String>=tx.prepare("SELECT request_id FROM commands WHERE session=?1 AND status IN ('queued','running')")?.query_map([id],|r|r.get(0))?.collect::<rusqlite::Result<_>>()?;
        tx.execute("UPDATE commands SET status='uncertain',error='Owner ended before acknowledging this command; it was not replayed' WHERE session=?1 AND status IN ('queued','running')",[id])?;
        for request in abandoned {
            event(
                &tx,
                id,
                &json!({"Command":receipt(&tx,id,&request)?.unwrap()}),
            )?;
        }
    }
    tx.execute(
        "INSERT INTO commands(session,request_id,payload,status) VALUES(?1,?2,?3,'queued')",
        params![id, request_id, payload],
    )?;
    if let Some(text) = request["task"].as_str() {
        // Launch and the first prompt commit together. A caller disappearing at
        // either acknowledgment boundary cannot lose or duplicate the assignment.
        tx.execute("INSERT INTO commands(session,request_id,payload,status) VALUES(?1,'__task_prompt',?2,'queued')",
            params![id,json!({"action":"queue","text":text}).to_string()])?;
        event(
            &tx,
            id,
            &json!({"Message":{"role":"user","text":text,"request_id":"__task_prompt","status":"queued"}}),
        )?;
    }
    if matches!(action, "prompt" | "steer" | "queue") {
        event(
            &tx,
            id,
            &json!({"Message":{"role":"user","text":request["text"],"request_id":request_id,"status":"queued"}}),
        )?;
    }
    tx.commit()?;
    if !live {
        if let Err(error) = spawn(&dir, state, binary, &db, id) {
            let tx = Transaction::new_unchecked(&db, TransactionBehavior::Immediate)?;
            tx.execute(
                "UPDATE commands SET status='failed',error=?3 WHERE session=?1 AND request_id=?2",
                params![id, request_id, error.to_string()],
            )?;
            tx.execute(
                "UPDATE sessions SET phase='stopped',error=?2 WHERE id=?1",
                params![id, error.to_string()],
            )?;
            event(
                &tx,
                id,
                &json!({"Command":receipt(&tx,id,request_id)?.unwrap()}),
            )?;
            tx.commit()?;
            return Err(error);
        }
    }
    let mut result = snapshot(&db, id)?;
    result["receipt"] = receipt(&db, id, request_id)?.unwrap();
    Ok(result)
}

fn read_events(db: &Connection, id: &str, request: &Value, result: &mut Value) -> Result<()> {
    let after = request["after"].as_u64().unwrap_or(0);
    let limit = request["limit"].as_u64().unwrap_or(100);
    if after > i64::MAX as u64 || !(1..=200).contains(&limit) {
        return Err(invalid("Invalid event cursor or page limit").into());
    }
    let mut query = db.prepare("SELECT sequence,event,created_at FROM events WHERE session=?1 AND sequence>?2 ORDER BY sequence LIMIT ?3")?;
    let mut rows = query.query(params![id, after, limit + 1])?;
    let mut items = vec![];
    let mut cursor = after;
    let mut bytes = 0;
    let mut more = false;
    while let Some(row) = rows.next()? {
        let sequence: u64 = row.get(0)?;
        let event: String = row.get(1)?;
        if items.len() == limit as usize || (!items.is_empty() && bytes + event.len() > PAGE_BYTES)
        {
            more = true;
            break;
        }
        bytes += event.len();
        cursor = sequence;
        items.push(json!({"sequence":sequence,"timestamp":row.get::<_,Option<i64>>(2)?,"event":serde_json::from_str::<Value>(&event)?}));
    }
    result["events"] = json!(items);
    result["cursor"] = json!(cursor);
    result["has_more"] = json!(more);
    Ok(())
}

fn recover_provider(db: &Connection, id: &str) -> Result<()> {
    let (pid, start): (Option<u32>, Option<String>) = db.query_row(
        "SELECT provider_pid,provider_start FROM sessions WHERE id=?1",
        [id],
        |r| Ok((r.get(0)?, r.get(1)?)),
    )?;
    let Some(pid) = pid else { return Ok(()) };
    if alive(Some(pid), start.as_deref()) {
        unsafe {
            libc::kill(-(pid as i32), libc::SIGKILL);
        }
        for _ in 0..20 {
            if !alive(Some(pid), start.as_deref()) {
                break;
            }
            std::thread::sleep(Duration::from_millis(50));
        }
    }
    // A vanished leader can leave tools behind. Never signal a potentially reused group.
    if process_group_exists(pid)? {
        return Err(
            invalid("Previous provider tools are still running; session was not resumed").into(),
        );
    }
    Ok(())
}
fn process_group_exists(pid: u32) -> io::Result<bool> {
    let output = Command::new("ps").args(["-axo", "pgid=,stat="]).output()?;
    if !output.status.success() {
        return Err(invalid("Cannot verify previous provider process group"));
    }
    for line in String::from_utf8_lossy(&output.stdout).lines() {
        let mut parts = line.split_whitespace();
        if parts.next().and_then(|s| s.parse::<u32>().ok()) == Some(pid)
            && parts.next().is_some_and(|s| !s.starts_with('Z'))
        {
            return Ok(true);
        }
    }
    Ok(false)
}
fn event(db: &Connection, id: &str, value: &Value) -> Result<()> {
    db.execute("INSERT INTO events(session,sequence,event,created_at) SELECT ?1,coalesce(max(sequence),0)+1,?2,unixepoch() FROM events WHERE session=?1",params![id,value.to_string()])?;
    Ok(())
}
fn launch(
    db: &Connection,
    dir: &Path,
    id: &str,
    value: Value,
    ownership: &mut Option<(Provider, String, File)>,
) -> Result<AgentSession> {
    let selection: Selection = serde_json::from_value(value)?;
    claim_provider(db, dir, id, selection.resume.as_ref(), ownership)?;
    recover_provider(db, id)?;
    let mut execution = selection.launch()?;
    if tasks::exists(db, id)? {
        execution
            .env
            .insert("HEY_BOSS_TASK".into(), tasks::handle(id)?.into());
    }
    let agent = AgentSession::launch_recorded(execution, |pid| {
        let start = crate::agents::process_identity(pid)
            .ok_or_else(|| invalid("Cannot verify provider identity"))?;
        db.execute(
            "UPDATE sessions SET provider_pid=?2,provider_start=?3 WHERE id=?1",
            params![id, pid, start],
        )
        .map_err(io::Error::other)?;
        Ok(())
    })?;
    claim_provider(db, dir, id, agent.state().session.as_ref(), ownership)?;
    Ok(agent)
}
fn save(
    db: &Connection,
    dir: &Path,
    id: &str,
    agent: &AgentSession,
    phase: &str,
    goal: &Value,
    ownership: &mut Option<(Provider, String, File)>,
) -> Result<()> {
    let snapshot = agent.state();
    claim_provider(db, dir, id, snapshot.session.as_ref(), ownership)?;
    let mut state = serde_json::to_value(snapshot)?;
    // Claude confirms a resumed session only after its first prompt. Preserve
    // the last confirmed reference even when this process has not echoed it yet.
    if state["session"].is_null() {
        let saved: String =
            db.query_row("SELECT state FROM sessions WHERE id=?1", [id], |r| r.get(0))?;
        state["session"] = serde_json::from_str::<Value>(&saved)?["session"].clone();
    }
    if !goal.is_null() {
        state["goal"] = goal.clone();
    }
    db.execute(
        "UPDATE sessions SET state=?2,phase=?3 WHERE id=?1",
        params![id, state.to_string(), phase],
    )?;
    Ok(())
}
fn apply(agent: &mut AgentSession, command: &Value) -> Result<Value> {
    Ok(match field(command, "action")? {
        "prompt" | "queue" => json!({"turn":agent.prompt(field(command,"text")?,None)?}),
        "steer" => {
            json!({"delivery":agent.steer(field(command,"expected_turn")?,field(command,"text")?)?})
        }
        "interrupt" => {
            agent.interrupt()?;
            json!({})
        }
        "input" => {
            if !command["answer"].is_null() && !command["answer"].is_string() {
                return Err(invalid("Input answer must be text or null").into());
            }
            agent.respond_input(field(command, "input_id")?, command["answer"].as_str())?;
            json!({})
        }
        "goal" => {
            json!({"goal":if let Some(status)=command["status"].as_str(){agent.set_goal(command["objective"].as_str(),status)?}else{agent.goal()?}})
        }
        "stop" => {
            agent.stop()?;
            json!({})
        }
        _ => return Err(invalid("Unknown owner action").into()),
    })
}

/// Run only in the detached session-owner child. The lock remains held for its lifetime.
pub fn serve(state: &Path, id: &str) -> io::Result<()> {
    let result = serve_inner(state, id);
    if let Err(error) = &result {
        let _ = (|| -> Result<()> {
            let dir = directory(state)?;
            let db = database(&dir)?;
            db.execute("UPDATE sessions SET phase='uncertain',error=?2,pid=NULL,process_start=NULL WHERE id=?1 AND pid=?3",params![id,error.to_string(),std::process::id()])?;
            Ok(())
        })();
    }
    result.map_err(io::Error::other)
}
fn serve_inner(state: &Path, id: &str) -> Result<()> {
    key(id)?;
    let dir = directory(state)?;
    let _owner = lock(&dir, id, "owner", false)?;
    // Wait for the spawning client to finish recording this process identity.
    let startup = lock(&dir, id, "launch", true)?;
    let db = database(&dir)?;
    let task = tasks::exists(&db, id)?;
    let identity = crate::agents::process_identity(std::process::id())
        .ok_or_else(|| invalid("Cannot verify owner identity"))?;
    db.execute(
        "UPDATE sessions SET pid=?2,process_start=?3 WHERE id=?1",
        params![id, std::process::id(), identity],
    )?;
    drop(startup);
    let phase: String =
        db.query_row("SELECT phase FROM sessions WHERE id=?1", [id], |r| r.get(0))?;
    let mut provider_ownership = None;
    let mut agent = None;
    let saved: String =
        db.query_row("SELECT state FROM sessions WHERE id=?1", [id], |r| r.get(0))?;
    let mut goal = serde_json::from_str::<Value>(&saved)?["goal"].clone();
    if phase == "idle" {
        let (selection, state): (String, String) =
            db.query_row("SELECT launch,state FROM sessions WHERE id=?1", [id], |r| {
                Ok((r.get(0)?, r.get(1)?))
            })?;
        let mut selection: Value = serde_json::from_str(&selection)?;
        let saved: Value = serde_json::from_str(&state)?;
        selection["resume"] = saved["session"].clone();
        goal = saved["goal"].clone();
        agent = Some(launch(&db, &dir, id, selection, &mut provider_ownership)?);
    }
    let mut activity = Instant::now();
    let mut shutdown_guard = None;
    loop {
        let active = agent.as_ref().is_some_and(|a| a.state().turn.is_some());
        let pending:Option<(i64,String,String)>=db.query_row("SELECT sequence,payload,request_id FROM commands WHERE session=?1 AND status='queued' AND (?2=0 OR json_extract(payload,'$.action')!='queue') ORDER BY CASE WHEN json_extract(payload,'$.action')='start' THEN 0 WHEN json_extract(payload,'$.action') IN ('stop','interrupt') THEN 1 ELSE 2 END,sequence LIMIT 1",params![id,active],|r|Ok((r.get(0)?,r.get(1)?,r.get(2)?))).optional()?;
        let mut stop = false;
        let changed = pending.is_some();
        if let Some((sequence, payload, request_id)) = pending {
            activity = Instant::now();
            // Commit the delivery boundary before entering provider code.
            db.execute(
                "UPDATE commands SET status='running' WHERE sequence=?1",
                [sequence],
            )?;
            let command: Value = serde_json::from_str(&payload)?;
            let outcome = if command["action"] == "start" {
                if agent.is_some() {
                    Err(invalid("Session already started").into())
                } else {
                    let saved: String =
                        db.query_row("SELECT launch FROM sessions WHERE id=?1", [id], |r| {
                            r.get(0)
                        })?;
                    launch(
                        &db,
                        &dir,
                        id,
                        serde_json::from_str(&saved)?,
                        &mut provider_ownership,
                    )
                    .map(|started| {
                        agent = Some(started);
                        json!({})
                    })
                }
            } else if let Some(agent) = agent.as_mut() {
                apply(agent, &command)
            } else {
                Err(invalid("Session provider is unavailable").into())
            };
            let tx = Transaction::new_unchecked(&db, TransactionBehavior::Immediate)?;
            match outcome {
                Ok(result) => {
                    tx.execute("UPDATE sessions SET error=NULL WHERE id=?1", [id])?;
                    if let Some(value) = result.get("goal") {
                        goal = value.clone();
                    }
                    tx.execute(
                        "UPDATE commands SET status='completed',result=?2 WHERE sequence=?1",
                        params![sequence, result.to_string()],
                    )?;
                    if matches!(command["action"].as_str(), Some("interrupt" | "stop")) {
                        let cancelled:Vec<String>=tx.prepare("SELECT request_id FROM commands WHERE session=?1 AND status='queued' AND sequence<?2 AND json_extract(payload,'$.action') IN ('prompt','queue','steer')")?.query_map(params![id,sequence],|r|r.get(0))?.collect::<rusqlite::Result<_>>()?;
                        tx.execute("UPDATE commands SET status='cancelled',error='Undelivered input cancelled by interrupt' WHERE session=?1 AND status='queued' AND sequence<?2 AND json_extract(payload,'$.action') IN ('prompt','queue','steer')",params![id,sequence])?;
                        for request in cancelled {
                            event(
                                &tx,
                                id,
                                &json!({"Command":receipt(&tx,id,&request)?.unwrap()}),
                            )?;
                        }
                    }
                    stop = command["action"] == "stop"
                        || agent.as_ref().is_some_and(|a| a.state().stopped);
                }
                Err(error) => {
                    let uncertain = agent.as_ref().is_some_and(|a| a.state().outcome_uncertain);
                    tx.execute(
                        "UPDATE commands SET status=?2,error=?3 WHERE sequence=?1",
                        params![
                            sequence,
                            if uncertain { "uncertain" } else { "failed" },
                            error.to_string()
                        ],
                    )?;
                    tx.execute(
                        "UPDATE sessions SET error=?2 WHERE id=?1",
                        params![id, error.to_string()],
                    )?;
                    stop = agent.is_none() || uncertain;
                }
            }
            if let Some(agent) = &agent {
                save(
                    &tx,
                    &dir,
                    id,
                    agent,
                    if agent.state().outcome_uncertain {
                        "uncertain"
                    } else if agent.state().stopped {
                        "stopped"
                    } else {
                        "ready"
                    },
                    &goal,
                    &mut provider_ownership,
                )?;
            }
            event(
                &tx,
                id,
                &json!({"Command":receipt(&tx,id,&request_id)?.unwrap()}),
            )?;
            tx.commit()?;
        }
        if let Some(agent) = agent.as_mut() {
            let mut events = vec![];
            let mut event_bytes = 0;
            let mut task_finished = false;
            for n in 0..64 {
                match agent.receive(if n == 0 {
                    Duration::from_millis(20)
                } else {
                    Duration::ZERO
                }) {
                    Ok(Some(Event::Other(_))) => {}
                    Ok(Some(event)) => {
                        task_finished |= task && matches!(event, Event::TurnCompleted { .. });
                        if let Event::Goal(value) = &event {
                            goal = value.clone();
                        }
                        let encoded = serde_json::to_string(&event)?;
                        event_bytes += encoded.len();
                        events.push(encoded);
                        if event_bytes >= PAGE_BYTES {
                            break;
                        }
                    }
                    Ok(None) => break,
                    Err(error) => {
                        db.execute(
                            "UPDATE sessions SET error=?2 WHERE id=?1",
                            params![id, error.to_string()],
                        )?;
                        stop = true;
                        break;
                    }
                }
            }
            if task_finished {
                agent.stop()?;
            }
            let state = agent.state();
            stop |= state.stopped;
            if state.turn.is_some()
                || !state.pending_requests.is_empty()
                || !events.is_empty()
                || goal["status"] == "active"
            {
                activity = Instant::now();
            }
            let mut idle = !stop && activity.elapsed() >= IDLE_GRACE;
            if idle {
                let guard = lock(&dir, id, "launch", true)?;
                let queued: bool = db.query_row(
                    "SELECT EXISTS(SELECT 1 FROM commands WHERE session=?1 AND status='queued')",
                    [id],
                    |r| r.get(0),
                )?;
                if queued {
                    idle = false;
                    activity = Instant::now();
                } else {
                    shutdown_guard = Some(guard);
                }
            }
            if idle {
                agent.stop()?;
            }
            if changed || !events.is_empty() || stop || idle {
                let tx = Transaction::new_unchecked(&db, TransactionBehavior::Immediate)?;
                let mut sequence: i64 = tx.query_row(
                    "SELECT coalesce(max(sequence),0) FROM events WHERE session=?1",
                    [id],
                    |r| r.get(0),
                )?;
                for event in &events {
                    sequence += 1;
                    tx.execute(
                        "INSERT INTO events(session,sequence,event,created_at) VALUES(?1,?2,?3,unixepoch())",
                        params![id, sequence, event],
                    )?;
                }
                save(
                    &tx,
                    &dir,
                    id,
                    agent,
                    if idle {
                        "idle"
                    } else if state.outcome_uncertain {
                        "uncertain"
                    } else if stop {
                        "stopped"
                    } else {
                        "ready"
                    },
                    &goal,
                    &mut provider_ownership,
                )?;
                tx.commit()?;
            }
            if idle {
                break;
            }
        }
        if stop {
            break;
        }
        if agent.is_none() {
            return Err(invalid("Session owner has no provider or pending start").into());
        }
    }
    if shutdown_guard.is_none() {
        shutdown_guard = Some(lock(&dir, id, "launch", true)?);
    }
    // Serialize shutdown with enqueue/spawn: a new owner must not race this
    // provider's cleanup or encounter the old ownership lock.
    drop(agent);
    drop(_owner);
    let tx = Transaction::new_unchecked(&db, TransactionBehavior::Immediate)?;
    let failed: Vec<String> = tx
        .prepare("SELECT request_id FROM commands WHERE session=?1 AND status='queued'")?
        .query_map([id], |r| r.get(0))?
        .collect::<rusqlite::Result<_>>()?;
    tx.execute("UPDATE commands SET status='failed',error='Session stopped before delivering this command' WHERE session=?1 AND status='queued'",[id])?;
    for request in failed {
        event(
            &tx,
            id,
            &json!({"Command":receipt(&tx,id,&request)?.unwrap()}),
        )?;
    }
    tx.execute(
        "UPDATE sessions SET pid=NULL,process_start=NULL WHERE id=?1",
        [id],
    )?;
    tx.commit()?;
    drop(provider_ownership);
    drop(shutdown_guard);
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn claude_effort_uses_its_native_environment_and_default_adds_no_override() {
        let selection = |effort: Option<&str>| Selection {
            provider: Provider::Claude,
            cwd: PathBuf::from(env!("CARGO_MANIFEST_DIR")),
            model: None,
            effort: effort.map(str::to_owned),
            resume: None,
        };
        for effort in ["low", "medium", "high", "xhigh", "max"] {
            let launch = selection(Some(effort)).launch().unwrap();
            assert_eq!(
                launch
                    .env
                    .get(std::ffi::OsStr::new("CLAUDE_CODE_EFFORT_LEVEL"))
                    .unwrap(),
                effort
            );
            assert!(launch.codex_execution.reasoning.is_empty());
        }
        for effort in [None, Some("")] {
            assert!(selection(effort).launch().unwrap().env.is_empty());
        }
        for effort in ["none", "minimal", "ultra", "future", " high", "--max"] {
            assert!(selection(Some(effort)).launch().is_err());
        }
    }
    struct Fixture(PathBuf);
    impl Fixture {
        fn new() -> Self {
            let root = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
                .join("out")
                .join(format!("agent-session-registry-{}", uuid::Uuid::new_v4()));
            let dir = directory(&root).unwrap();
            let db = database(&dir).unwrap();
            db.execute("INSERT INTO sessions(id,launch,state,phase,pid,process_start) VALUES('chat','{}','{}','ready',?1,?2)",params![std::process::id(),crate::agents::process_identity(std::process::id()).unwrap()]).unwrap();
            Self(root)
        }
        fn db(&self) -> Connection {
            database(&self.0.join("agent-sessions")).unwrap()
        }
        fn call(&self, mut value: Value) -> io::Result<Value> {
            value["session"] = json!("chat");
            request(&self.0, Path::new("/not-an-executable"), &value)
        }
    }
    impl Drop for Fixture {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }
    #[test]
    fn rejected_start_is_durable_without_a_session_and_cannot_launch_after_reply_loss() {
        let f = Fixture::new();
        f.db().execute("DELETE FROM sessions", []).unwrap();
        let checkout = f.0.join("missing-checkout");
        let input = json!({"action":"start","request_id":"rejected","launch":{"provider":"codex","cwd":checkout}});
        let rejected = f.call(input.clone()).unwrap();
        assert_eq!(rejected["receipt"]["status"], "failed");
        assert_eq!(
            rejected["receipt"]["result"],
            json!({"rejected":true,"session_created":false})
        );
        assert!(
            rejected["receipt"]["error"]
                .as_str()
                .unwrap()
                .contains("existing absolute directory")
        );
        fs::create_dir(&checkout).unwrap();
        // Retrying a lost reply returns the tombstone even after its cause is fixed.
        assert_eq!(f.call(input.clone()).unwrap(), rejected);
        assert_eq!(
            f.call(json!({"action":"inspect","request_id":"rejected"}))
                .unwrap(),
            rejected
        );
        assert_eq!(
            f.db()
                .query_row("SELECT count(*) FROM sessions", [], |r| r.get::<_, i64>(0))
                .unwrap(),
            0
        );
        assert_eq!(
            f.db()
                .query_row("SELECT count(*) FROM commands", [], |r| r.get::<_, i64>(0))
                .unwrap(),
            1
        );
        let mut changed = input.clone();
        changed["launch"]["provider"] = json!("claude");
        assert!(
            f.call(changed).is_err(),
            "A rejection must still enforce request identity"
        );
        // A distinct deliberate attempt reaches spawn, whose failure has no no-session proof.
        let mut retry = input;
        retry["request_id"] = json!("retry");
        assert!(f.call(retry).is_err());
        let failed_spawn = f
            .call(json!({"action":"inspect","request_id":"retry"}))
            .unwrap();
        assert_eq!(failed_spawn["receipt"]["status"], "failed");
        assert!(failed_spawn["receipt"]["result"].is_null());
        assert_eq!(failed_spawn["phase"], "stopped");
    }
    #[test]
    fn rejected_restart_retains_existing_session_and_journals_failure() {
        let f = Fixture::new();
        let input = json!({"action":"start","request_id":"duplicate-owner","launch":{"provider":"codex","cwd":f.0}});
        let rejected = f.call(input.clone()).unwrap();
        assert_eq!(rejected["receipt"]["status"], "failed");
        assert_eq!(
            rejected["receipt"]["result"],
            json!({"rejected":true,"session_created":true})
        );
        assert_eq!(rejected["owner"]["alive"], true);
        assert_eq!(f.call(input).unwrap(), rejected);
        let events = f.call(json!({"action":"events"})).unwrap();
        assert_eq!(events["events"].as_array().unwrap().len(), 1);
        assert_eq!(events["events"][0]["event"]["Command"], rejected["receipt"]);
        assert!(events["events"][0]["timestamp"].as_i64().unwrap() > 0);
    }
    #[test]
    fn provider_reference_lock_serializes_starting_aliases_and_releases_after_owner_exit() {
        let f = Fixture::new();
        let db = f.db();
        let dir = f.0.join("agent-sessions");
        let reference: SessionRef =
            serde_json::from_value(json!({"provider":"codex","id":"shared","path":null})).unwrap();
        let state = json!({"session":reference}).to_string();
        db.execute("UPDATE sessions SET phase='starting',state=?1", [&state])
            .unwrap();
        db.execute("INSERT INTO sessions(id,launch,state,phase,pid,process_start) SELECT 'alias',launch,state,phase,pid,process_start FROM sessions WHERE id='chat'", []).unwrap();
        let mut first = None;
        claim_provider(&db, &dir, "chat", Some(&reference), &mut first).unwrap();
        // Repeated state saves keep the same lock instead of acquiring it again.
        claim_provider(&db, &dir, "chat", Some(&reference), &mut first).unwrap();
        let mut second = None;
        assert!(
            claim_provider(&db, &dir, "alias", Some(&reference), &mut second)
                .unwrap_err()
                .to_string()
                .contains("already has a native owner")
        );
        drop(first);
        claim_provider(&db, &dir, "alias", Some(&reference), &mut second).unwrap();
        let mut other_provider = None;
        let mut claude = reference.clone();
        claude.provider = Provider::Claude;
        claim_provider(&db, &dir, "other", Some(&claude), &mut other_provider).unwrap();
    }
    #[test]
    fn provider_reference_claim_rejects_orphaned_provider_and_old_live_owner() {
        let f = Fixture::new();
        let db = f.db();
        let dir = f.0.join("agent-sessions");
        let reference: SessionRef =
            serde_json::from_value(json!({"provider":"codex","id":"shared","path":null})).unwrap();
        db.execute(
            "UPDATE sessions SET state=?1",
            [json!({"session":reference}).to_string()],
        )
        .unwrap();
        let mut alias = None;
        assert!(
            claim_provider(&db, &dir, "alias", Some(&reference), &mut alias)
                .unwrap_err()
                .to_string()
                .contains("native session chat")
        );
        db.execute("UPDATE sessions SET provider_pid=pid,provider_start=process_start,pid=NULL,process_start=NULL", []).unwrap();
        assert!(
            claim_provider(&db, &dir, "alias", Some(&reference), &mut alias)
                .unwrap_err()
                .to_string()
                .contains("native session chat")
        );
        // Its original native identity remains eligible for the existing recovery path.
        let mut original = None;
        claim_provider(&db, &dir, "chat", Some(&reference), &mut original).unwrap();
    }
    #[test]
    fn agent_sessions_dedupe_ignores_fleet_envelopes_but_rejects_changed_input() {
        let f = Fixture::new();
        let input = json!({"action":"prompt","request_id":"same","text":"hello","host":"local"});
        let queued = f.call(input.clone()).unwrap();
        assert_eq!(queued["receipt"]["status"], "queued");
        let mut remote = input.clone();
        remote["host"] = json!("server-alias");
        remote["kind"] = json!("agent_session");
        remote["id"] = json!("transport-correlation");
        remote["version"] = json!(1);
        assert_eq!(f.call(remote).unwrap()["receipt"], queued["receipt"]);
        let mut conflict = input;
        conflict["text"] = json!("changed");
        assert!(f.call(conflict).is_err());
        assert_eq!(
            f.db()
                .query_row("SELECT count(*) FROM commands", [], |r| r.get::<_, i64>(0))
                .unwrap(),
            1
        );
    }
    #[test]
    fn agent_sessions_event_pages_bound_bytes_and_seek_by_sequence() {
        let f = Fixture::new();
        let db = f.db();
        let tx = db.unchecked_transaction().unwrap();
        let large = json!({"TextDelta":{"text":"a".repeat(600_000)}}).to_string();
        for sequence in 1..=3 {
            tx.execute(
                "INSERT INTO events(session,sequence,event) VALUES('chat',?1,?2)",
                params![sequence, large],
            )
            .unwrap();
        }
        tx.commit().unwrap();
        for after in 0..3 {
            let page = f
                .call(json!({"action":"events","after":after,"limit":200}))
                .unwrap();
            assert_eq!(page["events"].as_array().unwrap().len(), 1);
            assert_eq!(page["cursor"], after + 1);
            assert_eq!(page["has_more"], after < 2);
        }
        assert!(f.call(json!({"action":"events","after":u64::MAX})).is_err());
        assert!(f.call(json!({"action":"events","limit":201})).is_err());
    }
    #[test]
    fn agent_sessions_dead_owner_receipts_are_uncertain_and_never_replayed() {
        let f = Fixture::new();
        let input = json!({"action":"prompt","request_id":"same","text":"hello"});
        f.call(input.clone()).unwrap();
        f.db().execute_batch("UPDATE commands SET status='running'; UPDATE sessions SET pid=NULL,process_start=NULL;").unwrap();
        let result = f.call(input).unwrap();
        assert_eq!(result["receipt"]["status"], "uncertain");
        assert_eq!(result["state"]["outcome_uncertain"], true);
        let rejected = f
            .call(json!({"action":"prompt","request_id":"new","text":"again"}))
            .unwrap();
        assert_eq!(rejected["receipt"]["status"], "failed");
        assert_eq!(rejected["receipt"]["result"]["session_created"], true);
        assert_eq!(
            f.db()
                .query_row("SELECT count(*) FROM commands", [], |r| r.get::<_, i64>(0))
                .unwrap(),
            2
        );
    }
}
