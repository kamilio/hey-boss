//! One durable assignment per owned session. Waiting and following happen on
//! clients so a remote host's bounded control queue stays available to cancel.
use super::*;
use serde::Serialize;

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Start {
    pub request_id: String,
    pub task: String,
    pub harness: Provider,
    pub target: String,
    pub cwd: PathBuf,
    pub model: Option<ModelSelection>,
}

/// The request key is scoped to the selected host. Reuse it after a lost reply.
pub fn start(input: &Start) -> io::Result<Value> {
    key(&input.request_id)?;
    let mut model = input.model.clone();
    if model.is_none()
        && let Ok(parent) = std::env::var("HEY_BOSS_TASK")
    {
        let parent = get(&parent)?;
        if parent["harness"] == input.harness.name() {
            model = serde_json::from_value(parent["model"].clone())?;
        }
    }
    call(
        &input.target,
        json!({
            "action":"task_start", "session":identity(&input.request_id),
            "request_id":input.request_id,"task":input.task,
            "launch":{"provider":input.harness,"cwd":input.cwd,"model":model}
        }),
    )
}

pub fn get(task: &str) -> io::Result<Value> {
    control(task, "task_status", json!({}))
}

/// Events and the status in each page are read from one SQLite snapshot.
/// `wait` bounds client waiting, not execution; each fleet RPC is short-lived.
pub fn events(task: &str, after: u64, limit: u32, wait: Duration) -> io::Result<Value> {
    if after > i64::MAX as u64 || !(1..=200).contains(&limit) {
        return Err(invalid("Invalid event cursor or page limit"));
    }
    bounded(wait)?;
    let started = Instant::now();
    loop {
        let result = control(task, "task_events", json!({"after":after,"limit":limit}))?;
        if result["cursor"].as_u64() != Some(after)
            || settled(&result)
            || result["status"] == "uncertain"
            || started.elapsed() >= wait
        {
            return Ok(result);
        }
        pause(started, wait);
    }
}

/// Return a snapshot on a result, required input, uncertainty, or timeout.
/// Losing the connection is an error; it never changes the task's state.
pub fn wait(task: &str, timeout: Duration) -> io::Result<Value> {
    bounded(timeout)?;
    let started = Instant::now();
    loop {
        let mut result = get(task)?;
        let reason = if settled(&result) {
            Some("settled")
        } else if result["status"] == "waiting" {
            Some("input_required")
        } else if result["status"] == "uncertain" {
            Some("uncertain")
        } else if started.elapsed() >= timeout {
            Some("timeout")
        } else {
            None
        };
        if let Some(reason) = reason {
            result["wait_reason"] = json!(reason);
            return Ok(result);
        }
        pause(started, timeout);
    }
}

/// Reconnect by passing the last page's cursor. Returning false unsubscribes
/// without stopping the child. The callback also receives the final snapshot.
pub fn follow(
    task: &str,
    mut after: u64,
    mut consume: impl FnMut(&Value) -> io::Result<bool>,
) -> io::Result<()> {
    loop {
        let page = events(task, after, 100, Duration::from_secs(30))?;
        after = page["cursor"]
            .as_u64()
            .ok_or_else(|| invalid("Missing task event cursor"))?;
        if !consume(&page)?
            || (page["has_more"] == false && (settled(&page) || page["status"] == "uncertain"))
        {
            return Ok(());
        }
    }
}

pub fn cancel(task: &str) -> io::Result<Value> {
    control(task, "task_cancel", json!({}))
}

/// Use the runtime's existing guarded input/approval controls. Answers retain
/// each harness's native format; no approval is inferred from a task's status.
pub fn respond(
    task: &str,
    request_id: &str,
    input_id: &str,
    answer: Option<&str>,
) -> io::Result<Value> {
    control(
        task,
        "input",
        json!({"request_id":request_id,"input_id":input_id,"answer":answer}),
    )
}
pub fn decide(task: &str, request_id: &str, approval_id: &str, allow: bool) -> io::Result<Value> {
    control(
        task,
        "decide",
        json!({"request_id":request_id,"approval_id":approval_id,"allow":allow}),
    )
}

pub fn settled(value: &Value) -> bool {
    matches!(
        value["status"].as_str(),
        Some("completed" | "failed" | "cancelled")
    )
}
fn bounded(duration: Duration) -> io::Result<()> {
    if duration > Duration::from_secs(30) {
        return Err(invalid(
            "A task wait may not exceed 30 seconds; the task keeps running",
        ));
    }
    Ok(())
}
fn pause(started: Instant, timeout: Duration) {
    std::thread::sleep(Duration::from_millis(250).min(timeout.saturating_sub(started.elapsed())));
}
fn identity(request_id: &str) -> String {
    format!("task-{:x}", Sha256::digest(request_id.as_bytes()))
}
pub(super) fn handle(id: &str) -> Result<String> {
    Ok(format!("{}/{id}", crate::issues::identity::machine()?))
}
fn control(task: &str, action: &str, mut fields: Value) -> io::Result<Value> {
    let (node, id) = task
        .split_once('/')
        .ok_or_else(|| invalid("Use the complete task handle returned by agent start"))?;
    if node.is_empty()
        || node.len() > 256
        || !node.bytes().all(|c| c.is_ascii_alphanumeric() || c == b'-')
        || !id
            .strip_prefix("task-")
            .is_some_and(|s| s.len() == 64 && s.bytes().all(|c| c.is_ascii_hexdigit()))
    {
        return Err(invalid("Invalid task handle"));
    }
    fields["node_id"] = json!(node);
    fields["session"] = json!(id);
    fields["action"] = json!(action);
    call(node, fields)
}
fn call(host: &str, mut request: Value) -> io::Result<Value> {
    request["kind"] = json!("agent_session");
    request["host"] = json!(host);
    let node = crate::issues::identity::machine().map_err(io::Error::other)?;
    let response = if host == "local" || host == node {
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
            crate::agent_runtime::find_executable(
                std::env::split_paths(&std::env::var_os("PATH").unwrap_or_default())
                    .map(|p| p.join("hey-boss")),
            )?
            .ok_or_else(|| invalid("Install hey-boss on PATH to own local tasks"))?
        };
        super::request(&state, &binary, &request)?
    } else {
        crate::fleet::call(&request).map_err(io::Error::other)?
    };
    if response["ok"] == false {
        return Err(io::Error::other(
            response["error"].as_str().unwrap_or("Task request failed"),
        ));
    }
    Ok(response)
}

pub(super) fn exists(db: &Connection, id: &str) -> Result<bool> {
    Ok(db.query_row("SELECT EXISTS(SELECT 1 FROM commands WHERE session=?1 AND request_id='__task_start' AND json_type(payload,'$.task')='text')", [id], |r| r.get(0))?)
}

pub(super) fn request(state: &Path, binary: &Path, request: &Value) -> Result<Value> {
    let node = crate::issues::identity::machine()?;
    if request
        .get("node_id")
        .is_some_and(|n| n.as_str() != Some(&node))
    {
        return Err(invalid("Task owning machine identity changed; nothing was executed").into());
    }
    let id = field(request, "session")?;
    match field(request, "action")? {
        "task_start" => {
            let key = field(request, "request_id")?;
            super::key(key)?;
            if id != identity(key) {
                return Err(invalid("Task identity does not match its request_id").into());
            }
            field(request, "task")?;
            field(&request["launch"], "cwd")?;
            if !request["launch"]["resume"].is_null() {
                return Err(invalid("Tasks start fresh sessions").into());
            }
            let mut start = request.clone();
            start["action"] = json!("start");
            start["request_id"] = json!("__task_start");
            start["task_request_id"] = json!(key);
            super::request_inner(state, binary, &start)?;
        }
        "task_cancel" => cancel_owned(state, binary, id)?,
        "task_status" | "task_events" => {}
        _ => return Err(invalid("Unknown task action").into()),
    }
    let db = database(&directory(state)?)?;
    let tx = db.unchecked_transaction()?;
    let mut result = snapshot(&tx, id)?;
    if request["action"] == "task_events" {
        read_events(&tx, id, request, &mut result)?;
    }
    tx.commit()?;
    Ok(result)
}

fn snapshot(db: &Connection, id: &str) -> Result<Value> {
    if !exists(db, id)? {
        return Err(invalid("Task not found on its owning machine").into());
    }
    let payload: String = db.query_row(
        "SELECT payload FROM commands WHERE session=?1 AND request_id='__task_start'",
        [id],
        |r| r.get(0),
    )?;
    let payload: Value = serde_json::from_str(&payload)?;
    let start = receipt(db, id, "__task_start")?.unwrap();
    let prompt = receipt(db, id, "__task_prompt")?.unwrap_or(Value::Null);
    let cancel = receipt(db, id, "__task_cancel")?.unwrap_or(Value::Null);
    let session = if start["result"]["session_created"] == false {
        json!({})
    } else {
        super::snapshot(db, id)?
    };
    let turn = &prompt["result"]["turn"];
    let completion: Option<String> = db.query_row(
        "SELECT event FROM events WHERE session=?1 AND json_type(event,'$.TurnCompleted') IS NOT NULL AND json_extract(event,'$.TurnCompleted.id')=?2 ORDER BY sequence DESC LIMIT 1",
        params![id,turn.as_str()], |r| r.get(0)).optional()?;
    let completion = completion
        .map(|s| serde_json::from_str::<Value>(&s))
        .transpose()?
        .unwrap_or(Value::Null);
    let result = &completion["TurnCompleted"];
    let pending = &session["state"]["pending_requests"];
    let mut requests = vec![];
    let mut unanswered = false;
    for pending in pending.as_array().into_iter().flatten() {
        let responding: bool = db.query_row("SELECT EXISTS(SELECT 1 FROM commands WHERE session=?1 AND status IN ('queued','running') AND ((json_extract(payload,'$.action')='input' AND json_extract(payload,'$.input_id')=?2) OR (json_extract(payload,'$.action')='decide' AND json_extract(payload,'$.approval_id')=?2)))", params![id,pending.as_str()], |r|r.get(0))?;
        if responding {
            continue;
        }
        unanswered = true;
        let value: Option<String> = db.query_row("SELECT event FROM events WHERE session=?1 AND (json_extract(event,'$.Approval.id')=?2 OR json_extract(event,'$.Input.id')=?2) ORDER BY sequence DESC LIMIT 1", params![id,pending.as_str()], |r|r.get(0)).optional()?;
        if let Some(value) = value {
            requests.push(serde_json::from_str::<Value>(&value)?);
        }
    }
    let status = if result["status"] == "Completed" {
        "completed"
    } else if result["status"] == "Failed" {
        "failed"
    } else if cancel["status"] == "completed" && session["state"]["stopped"] == true {
        "cancelled"
    } else if start["status"] == "failed" || prompt["status"] == "failed" {
        "failed"
    } else if session["state"]["outcome_uncertain"] == true
        || prompt["status"] == "uncertain"
        || start["status"] == "uncertain"
    {
        "uncertain"
    } else if result["status"] == "Interrupted" || prompt["status"] == "cancelled" {
        "cancelled"
    } else if matches!(cancel["status"].as_str(), Some("queued" | "running")) {
        "cancelling"
    } else if unanswered {
        "waiting"
    } else if turn.is_string() {
        "running"
    } else {
        "starting"
    };
    let model = session["state"]["session"]["model"].clone();
    let error = [
        &session["error"],
        &prompt["error"],
        &start["error"],
        &cancel["error"],
    ]
    .into_iter()
    .find(|v| !v.is_null())
    .cloned()
    .unwrap_or(Value::Null);
    Ok(
        json!({"ok":true,"task":handle(id)?,"request_id":payload["task_request_id"],
        "status":status,"harness":payload["launch"]["provider"],"cwd":payload["launch"]["cwd"],
        "model":model,"requested_model":payload["launch"]["model"],
        "session":session["state"]["session"],"turn":turn,"pending_requests":requests,
        "result":result,"error":error}),
    )
}

fn cancel_owned(state: &Path, binary: &Path, id: &str) -> Result<()> {
    let dir = directory(state)?;
    let db = database(&dir)?;
    let guard = lock(&dir, id, "launch", true)?;
    let current = snapshot(&db, id)?;
    if settled(&current) {
        return Ok(());
    }
    if owner(&db, id)?["alive"] == true {
        drop(guard);
        let result = super::request_inner(
            state,
            binary,
            &json!({"session":id,"action":"stop","request_id":"__task_cancel"}),
        );
        if let Err(error) = result {
            if !settled(&snapshot(&db, id)?) {
                return Err(error);
            }
        }
        return Ok(());
    }
    // A dead owner is not cancellation. Verify and clean up its recorded
    // provider first, without replaying any prompt or starting a new harness.
    recover_provider(&db, id)?;
    let tx = Transaction::new_unchecked(&db, TransactionBehavior::Immediate)?;
    tx.execute("UPDATE commands SET status='cancelled',error='Task cancelled before acknowledgment' WHERE session=?1 AND status IN ('queued','running')",[id])?;
    tx.execute("INSERT INTO commands(session,request_id,payload,status,result) VALUES(?1,'__task_cancel','{\"action\":\"stop\"}','completed','{}') ON CONFLICT(session,request_id) DO UPDATE SET status='completed',result='{}',error=NULL",[id])?;
    tx.execute("UPDATE sessions SET phase='stopped',state=json_set(state,'$.stopped',json('true'),'$.turn',NULL,'$.pending_requests',json('[]')) WHERE id=?1",[id])?;
    event(
        &tx,
        id,
        &json!({"Command":receipt(&tx,id,"__task_cancel")?.unwrap()}),
    )?;
    tx.commit()?;
    Ok(())
}
