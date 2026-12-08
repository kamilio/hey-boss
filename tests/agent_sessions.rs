#[path = "support/worker_fixtures.rs"]
mod worker_fixtures;
use hey_boss::agent_sessions;
use rusqlite::Connection;
use serde_json::{Value, json};
use std::{
    fs,
    os::unix::fs::PermissionsExt,
    path::PathBuf,
    process::Command,
    time::{Duration, Instant},
};

struct Fixture {
    root: PathBuf,
    binary: PathBuf,
    provider: &'static str,
}
impl Fixture {
    fn new(provider: &'static str) -> Self {
        let root = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
            .join("out")
            .join(format!("agent-sessions-{}", uuid::Uuid::new_v4()));
        fs::create_dir_all(&root).unwrap();
        let binary = root.join("owner");
        let quote =
            |path: PathBuf| format!("'{}'", path.display().to_string().replace('\'', "'\\''"));
        let fixture = quote(worker_fixtures::binary("agent-runtime"));
        fs::write(&binary,format!("#!/bin/sh\nexport HEY_BOSS_CODEX={fixture} HEY_BOSS_CLAUDE={fixture}\nexport HEY_BOSS_JOB_RUN=synthetic-caller-job\nexport HEY_BOSS_FIXTURE_PROVIDER='{provider}' HEY_BOSS_FIXTURE_JOB_AUDIT={}\nexport HEY_BOSS_ISSUE_DB={}\nexec {} \"$@\"\n",quote(root.join("audit.jsonl")),quote(root.join("issues.db")),quote(PathBuf::from(env!("CARGO_BIN_EXE_hey-boss"))))).unwrap();
        fs::set_permissions(&binary, fs::Permissions::from_mode(0o700)).unwrap();
        let db = Connection::open(root.join("issues.db")).unwrap();
        db.execute_batch("CREATE TABLE issue_workers(id TEXT PRIMARY KEY,concurrency INTEGER); CREATE TABLE worker_runs(id TEXT PRIMARY KEY,worker_id TEXT);").unwrap();
        Self {
            root,
            binary,
            provider,
        }
    }
    fn call(&self, mut value: Value) -> std::io::Result<Value> {
        if value.get("session").is_none() {
            value["session"] = json!("fixture-chat");
        }
        agent_sessions::request(&self.root, &self.binary, &value)
    }
    fn inspect(&self) -> Value {
        self.call(json!({"action":"inspect"})).unwrap()
    }
    fn wait(&self, mut predicate: impl FnMut(&Value) -> bool) -> Value {
        let end = Instant::now() + Duration::from_secs(15);
        loop {
            let value = self.inspect();
            if predicate(&value) {
                return value;
            }
            assert!(
                Instant::now() < end,
                "Session did not reach expected state: {value}"
            );
            std::thread::sleep(Duration::from_millis(20));
        }
    }
    fn settled(&self, key: &str) -> Value {
        self.settled_session("fixture-chat", key)
    }
    fn settled_session(&self, session: &str, key: &str) -> Value {
        let end = Instant::now() + Duration::from_secs(15);
        loop {
            let value = self
                .call(json!({"session":session,"action":"inspect","request_id":key}))
                .unwrap();
            if !matches!(
                value["receipt"]["status"].as_str(),
                Some("queued" | "running")
            ) {
                return value;
            }
            assert!(Instant::now() < end, "Command did not settle: {value}");
            std::thread::sleep(Duration::from_millis(20));
        }
    }
    fn start(&self, key: &str, resume: Value) {
        self.call(json!({"action":"start","request_id":key,"launch":{"provider":self.provider,"cwd":self.root,"resume":resume}})).unwrap();
        let result = self.settled(key);
        assert_eq!(result["receipt"]["status"], "completed", "{result}");
    }
    fn audit(&self) -> Vec<Value> {
        let records: Vec<Value> = fs::read_to_string(self.root.join("audit.jsonl"))
            .unwrap_or_default()
            .lines()
            .map(|s| serde_json::from_str(s).unwrap())
            .collect();
        assert!(
            records.iter().all(|r| r["run"].is_null()),
            "Interactive session inherited scheduled job identity: {records:?}"
        );
        records
    }
    fn stop(&self, key: &str) {
        self.call(json!({"action":"stop","request_id":key}))
            .unwrap();
        assert_eq!(self.settled(key)["receipt"]["status"], "completed");
        self.wait(|v| v["owner"]["alive"] == false);
    }
}
impl Drop for Fixture {
    fn drop(&mut self) {
        if let Ok(db) = Connection::open(self.root.join("agent-sessions/sessions.db")) {
            if let Ok(mut query) =
                db.prepare("SELECT pid,process_start,provider_pid,provider_start FROM sessions")
                && let Ok(rows) = query.query_map([], |r| {
                    Ok((
                        r.get::<_, Option<u32>>(0)?,
                        r.get::<_, Option<String>>(1)?,
                        r.get::<_, Option<u32>>(2)?,
                        r.get::<_, Option<String>>(3)?,
                    ))
                })
            {
                for (pid, identity, provider, provider_identity) in rows.flatten() {
                    for (pid, identity, group) in
                        [(pid, identity, false), (provider, provider_identity, true)]
                    {
                        if let (Some(pid), Some(identity)) = (pid, identity) {
                            if hey_boss::agents::process_identity(pid).as_deref()
                                == Some(identity.as_str())
                            {
                                unsafe {
                                    libc::kill(
                                        if group { -(pid as i32) } else { pid as i32 },
                                        libc::SIGKILL,
                                    );
                                }
                            }
                        }
                    }
                }
            }
        }
        let _ = fs::remove_dir_all(&self.root);
    }
}

#[test]
fn historical_rejection_receipt_preserves_a_session_started_by_another_request() {
    for provider in ["codex", "claude"] {
        let f = Fixture::new(provider);
        let old_start = json!({"action":"start","request_id":"rejected-a","launch":{"provider":provider,"cwd":f.root.join("missing-checkout")}});
        let rejected = f.call(old_start.clone()).unwrap();
        assert_eq!(rejected["receipt"]["result"]["session_created"], false);
        f.start("accepted-b", Value::Null);
        f.call(json!({"action":"prompt","request_id":"hold-b","text":"hold"}))
            .unwrap();
        f.settled("hold-b");
        let running = f.wait(|value| value["state"]["turn"].is_string());
        for response in [
            f.call(json!({"action":"inspect","request_id":"rejected-a"}))
                .unwrap(),
            f.call(old_start).unwrap(),
        ] {
            assert_eq!(response["receipt"], rejected["receipt"]);
            assert_eq!(response["state"]["session"], running["state"]["session"]);
            assert_eq!(response["state"]["turn"], running["state"]["turn"]);
            assert_eq!(response["owner"]["pid"], running["owner"]["pid"]);
            assert_eq!(response["owner"]["alive"], true);
        }
        assert_eq!(f.audit().len(), 1);
        f.stop("finish");
    }
}

#[test]
fn different_native_ids_cannot_resume_a_live_provider_and_can_resume_after_stop() {
    for provider in ["codex", "claude"] {
        let f = Fixture::new(provider);
        f.start("start", Value::Null);
        f.call(json!({"action":"prompt","request_id":"hold","text":"hold"}))
            .unwrap();
        f.settled("hold");
        let running = f.wait(|v| v["state"]["turn"].is_string());
        let reference = running["state"]["session"].clone();
        assert!(reference.is_object());
        let start = |request_id: &str| json!({"session":"alias","action":"start","request_id":request_id,"launch":{"provider":provider,"cwd":f.root,"resume":reference}});
        f.call(start("duplicate")).unwrap();
        let rejected = f.settled_session("alias", "duplicate");
        assert_eq!(rejected["receipt"]["status"], "failed", "{rejected}");
        assert!(
            rejected["receipt"]["error"]
                .as_str()
                .unwrap()
                .contains("already has a native owner")
        );
        assert_eq!(f.inspect()["owner"]["pid"], running["owner"]["pid"]);
        assert_eq!(f.inspect()["state"]["turn"], running["state"]["turn"]);
        let db = Connection::open(f.root.join("agent-sessions/sessions.db")).unwrap();
        assert!(
            db.query_row(
                "SELECT provider_pid FROM sessions WHERE id='alias'",
                [],
                |r| r.get::<_, Option<u32>>(0)
            )
            .unwrap()
            .is_none(),
            "Rejected alias must never launch a provider"
        );
        let end = Instant::now() + Duration::from_secs(5);
        while f
            .call(json!({"session":"alias","action":"inspect"}))
            .unwrap()["owner"]["alive"]
            == true
        {
            assert!(Instant::now() < end);
            std::thread::sleep(Duration::from_millis(20));
        }
        f.stop("stop");
        f.call(start("after-stop")).unwrap();
        assert_eq!(
            f.settled_session("alias", "after-stop")["receipt"]["status"],
            "completed"
        );
        f.call(json!({"session":"alias","action":"stop","request_id":"stop-alias"}))
            .unwrap();
        assert_eq!(
            f.settled_session("alias", "stop-alias")["receipt"]["status"],
            "completed"
        );
        let end = Instant::now() + Duration::from_secs(5);
        while f
            .call(json!({"session":"alias","action":"inspect"}))
            .unwrap()["owner"]["alive"]
            == true
        {
            assert!(Instant::now() < end);
            std::thread::sleep(Duration::from_millis(20));
        }
    }
}

#[test]
fn local_node_library_reads_sessions_without_fleet_or_issue_database() {
    if let Ok(input) = std::env::var("HEY_BOSS_TEST_SESSION_INPUT") {
        let value: Value = serde_json::from_str(&input).unwrap();
        let result = agent_sessions::call(value["host"].as_str().unwrap(), value.clone())
            .unwrap_or_else(|error| json!({"ok":false,"error":error.to_string()}));
        fs::write(
            std::env::var("HEY_BOSS_TEST_SESSION_OUTPUT").unwrap(),
            result.to_string(),
        )
        .unwrap();
        return;
    }

    let f = Fixture::new("codex");
    f.start("start", Value::Null);
    let unusable_database = f.root.join("unusable-issues.db");
    fs::create_dir(&unusable_database).unwrap();
    let node = hey_boss::issues::identity::machine().unwrap();
    let request = |host: &str, action: &str, payload: Value| {
        use std::os::unix::process::ExitStatusExt;
        let mut payload = payload;
        payload["host"] = json!(host);
        payload["action"] = json!(action);
        payload["session"] = json!("fixture-chat");
        let path = f.root.join("client-result.json");
        let mut output = Command::new(std::env::current_exe().unwrap())
            .args([
                "--exact",
                "local_node_library_reads_sessions_without_fleet_or_issue_database",
            ])
            .env("HEY_BOSS_TEST_SESSION_INPUT", payload.to_string())
            .env("HEY_BOSS_TEST_SESSION_OUTPUT", &path)
            .env("HEY_BOSS_FLEET_STATE", &f.root)
            .env("HEY_BOSS_ISSUE_DB", &unusable_database)
            .output()
            .unwrap();
        assert!(
            output.status.success(),
            "{}",
            String::from_utf8_lossy(&output.stderr)
        );
        output.stdout = fs::read(path).unwrap();
        let value: Value = serde_json::from_slice(&output.stdout).unwrap();
        if value["ok"] == false {
            output.status = std::process::ExitStatus::from_raw(256);
            output.stderr = output.stdout.clone();
        }
        output
    };
    for host in ["local", node.as_str()] {
        for action in ["inspect", "events"] {
            let output = request(host, action, json!({"request_id":"start"}));
            assert!(
                output.status.success(),
                "{host}/{action}: {}",
                String::from_utf8_lossy(&output.stderr)
            );
            let result: Value = serde_json::from_slice(&output.stdout).unwrap();
            assert_eq!(result["session"], "fixture-chat");
            assert_eq!(result["receipt"]["status"], "completed");
            assert_eq!(result["owner"]["alive"], true);
            if action == "events" {
                assert!(!result["events"].as_array().unwrap().is_empty());
            }
        }
    }
    // A different node must still use fleet routing, never the local session.
    assert!(
        !request("unavailable-remote-node", "inspect", json!({}))
            .status
            .success()
    );
    assert!(
        !request(
            &node,
            "inspect",
            json!({"node_id":"unavailable-remote-node"})
        )
        .status
        .success()
    );
    assert!(!f.root.join("fleet.sock").exists());
    assert_eq!(fs::read_dir(&unusable_database).unwrap().count(), 0);
    f.stop("stop");
}

#[test]
fn detached_sessions_preserve_controls_dedupe_and_worker_capacity() {
    for provider in ["codex", "claude"] {
        let f = Fixture::new(provider);
        // A host with no workers can start a conversation.
        f.start("start", Value::Null);
        let db = Connection::open(f.root.join("issues.db")).unwrap();
        assert_eq!(
            db.query_row("SELECT count(*) FROM issue_workers", [], |r| r
                .get::<_, i64>(0))
                .unwrap(),
            0
        );
        // Full worker capacity cannot block another interactive turn or be consumed by it.
        db.execute_batch("INSERT INTO issue_workers VALUES('full',1); INSERT INTO worker_runs VALUES('busy','full');").unwrap();
        let prompt = json!({"kind":"agent_session","host":"local","action":"prompt","request_id":"prompt","text":"hold"});
        f.call(prompt.clone()).unwrap();
        let result = f.settled("prompt");
        assert_eq!(result["receipt"]["status"], "completed", "{result}");
        let running = f.wait(|v| v["state"]["turn"].is_string());
        let pid = running["owner"]["pid"].clone();
        // Every request closes its client connection. Work stays owned independently.
        std::thread::sleep(Duration::from_millis(100));
        assert_eq!(f.inspect()["owner"]["pid"], pid);
        let mut replay = prompt.clone();
        replay["host"] = json!("configured-alias");
        replay["id"] = json!("new-fleet-correlation");
        replay["version"] = json!(1);
        assert_eq!(f.call(replay).unwrap()["receipt"], result["receipt"]);
        let mut conflict = prompt;
        conflict["text"] = json!("different");
        assert!(f.call(conflict).is_err());
        assert_eq!(f.audit().len(), 1);
        f.call(json!({"action":"interrupt","request_id":"interrupt"}))
            .unwrap();
        assert_eq!(f.settled("interrupt")["receipt"]["status"], "completed");
        let completed = f.wait(|v| v["state"]["turn"].is_null());
        let reference = completed["state"]["session"].clone();
        let mut cursor = 0;
        let mut events = vec![];
        loop {
            let page = f
                .call(json!({"action":"events","after":cursor,"limit":1}))
                .unwrap();
            let entries = page["events"].as_array().unwrap();
            assert!(entries.len() <= 1);
            if let Some(entry) = entries.first() {
                assert!(entry["sequence"].as_u64().unwrap() > cursor);
                events.push(entry["event"].clone());
            }
            cursor = page["cursor"].as_u64().unwrap();
            if page["has_more"] == false {
                break;
            }
        }
        assert!(
            events.iter().any(|e| e.get("TurnCompleted").is_some()),
            "{events:?}"
        );
        assert!(events.iter().all(|e| e.get("Other").is_none()));
        f.stop("stop");
        f.start("resume", reference.clone());
        assert_eq!(f.inspect()["state"]["session"], reference);
        f.call(json!({"action":"prompt","request_id":"next","text":"continued"}))
            .unwrap();
        assert_eq!(f.settled("next")["receipt"]["status"], "completed");
        f.wait(|v| v["state"]["turn"].is_null());
        assert_eq!(f.audit().len(), 2);
        assert_eq!(
            db.query_row("SELECT count(*) FROM issue_workers", [], |r| r
                .get::<_, i64>(0))
                .unwrap(),
            1
        );
        assert_eq!(
            db.query_row("SELECT count(*) FROM worker_runs", [], |r| r
                .get::<_, i64>(0))
                .unwrap(),
            1
        );
        f.stop("final");
    }
}

#[test]
fn owner_crash_never_replays_a_prompt_and_requires_exact_resume() {
    let f = Fixture::new("codex");
    f.start("start", Value::Null);
    f.call(json!({"action":"prompt","request_id":"sent","text":"hold"}))
        .unwrap();
    f.settled("sent");
    let running = f.wait(|v| v["state"]["turn"].is_string());
    let reference = running["state"]["session"].clone();
    let queued = json!({"action":"queue","request_id":"queued-before-crash","text":"must not run"});
    assert_eq!(
        f.call(queued.clone()).unwrap()["receipt"]["status"],
        "queued"
    );
    unsafe {
        libc::kill(
            running["owner"]["pid"].as_u64().unwrap() as i32,
            libc::SIGKILL,
        );
    }
    f.wait(|v| v["owner"]["alive"] == false);
    assert_eq!(f.inspect()["state"]["outcome_uncertain"], true);
    assert_eq!(
        f.call(queued.clone()).unwrap()["receipt"]["status"],
        "uncertain"
    );
    let repeat = f
        .call(json!({"action":"prompt","request_id":"sent","text":"hold"}))
        .unwrap();
    assert_eq!(repeat["receipt"]["status"], "completed");
    assert_eq!(repeat["owner"]["alive"], false);
    assert_eq!(
        f.call(json!({"action":"prompt","request_id":"new","text":"must not send"}))
            .unwrap()["receipt"]["status"],
        "failed"
    );
    assert_eq!(f.call(json!({"action":"start","request_id":"wrong","launch":{"provider":"codex","cwd":f.root}})).unwrap()["receipt"]["status"], "failed");
    f.start("resume", reference.clone());
    assert_eq!(f.call(queued).unwrap()["receipt"]["status"], "uncertain");
    assert_eq!(f.inspect()["state"]["session"], reference);
    assert_eq!(f.audit().len(), 1);
    f.stop("finish");
}

#[test]
fn queued_turns_are_durable_ordered_deduped_and_interruptible_at_capacity() {
    let f = Fixture::new("codex");
    f.start("start", Value::Null);
    f.call(json!({"action":"prompt","request_id":"first","text":"queued turns"}))
        .unwrap();
    f.settled("first");
    for id in ["second", "third"] {
        let input = json!({"action":"queue","request_id":id,"text":id});
        f.call(input.clone()).unwrap();
        f.call(input).unwrap();
    }
    for id in ["second", "third"] {
        assert_eq!(f.settled(id)["receipt"]["status"], "completed");
    }
    f.wait(|v| v["state"]["turn"].is_null());
    assert_eq!(
        f.audit()
            .iter()
            .map(|v| v["text"].as_str().unwrap())
            .collect::<Vec<_>>(),
        vec!["queued turns", "second", "third"]
    );
    let events = f.call(json!({"action":"events","limit":200})).unwrap();
    for id in ["first", "second", "third"] {
        assert_eq!(
            events["events"]
                .as_array()
                .unwrap()
                .iter()
                .filter(|e| e["event"]["Message"]["request_id"] == id)
                .count(),
            1
        );
    }
    f.call(json!({"action":"prompt","request_id":"hold","text":"hold"}))
        .unwrap();
    f.settled("hold");
    for i in 0..64 {
        f.call(json!({"action":"queue","request_id":format!("queued-{i}"),"text":"must not run"}))
            .unwrap();
    }
    assert_eq!(
        f.call(json!({"action":"queue","request_id":"overflow","text":"must not run"}))
            .unwrap()["receipt"]["status"],
        "failed"
    );
    f.call(json!({"action":"interrupt","request_id":"interrupt"}))
        .unwrap();
    assert_eq!(f.settled("interrupt")["receipt"]["status"], "completed");
    for i in 0..64 {
        assert_eq!(
            f.settled(&format!("queued-{i}"))["receipt"]["status"],
            "cancelled"
        );
    }
    assert_eq!(f.audit().len(), 4);
    f.stop("finish");
}

#[test]
fn idle_sessions_release_processes_then_resume_without_replaying_history() {
    let f = Fixture::new("codex");
    f.start("start", Value::Null);
    f.call(json!({"action":"prompt","request_id":"first","text":"completed"}))
        .unwrap();
    f.settled("first");
    let completed = f.wait(|v| v["state"]["turn"].is_null());
    let reference = completed["state"]["session"].clone();
    let deadline = Instant::now() + Duration::from_secs(40);
    loop {
        let state = f.inspect();
        if state["owner"]["alive"] == false {
            assert_eq!(state["phase"], "idle");
            break;
        }
        assert!(
            Instant::now() < deadline,
            "Idle owner retained its provider: {state}"
        );
        std::thread::sleep(Duration::from_millis(100));
    }
    f.call(json!({"action":"prompt","request_id":"second","text":"resumed"}))
        .unwrap();
    assert_eq!(f.settled("second")["receipt"]["status"], "completed");
    assert_eq!(f.inspect()["state"]["session"], reference);
    assert_eq!(f.audit().len(), 2);
    f.stop("finish");
}

#[test]
fn uncertain_provider_acknowledgement_is_not_retried() {
    let f = Fixture::new("codex");
    f.start("start", Value::Null);
    let input =
        json!({"action":"prompt","request_id":"ambiguous","text":"malformed acknowledgement"});
    f.call(input.clone()).unwrap();
    assert_eq!(f.settled("ambiguous")["receipt"]["status"], "uncertain");
    f.wait(|v| v["owner"]["alive"] == false);
    assert_eq!(f.call(input).unwrap()["receipt"]["status"], "uncertain");
    assert_eq!(f.audit().len(), 1);
}

#[test]
fn codex_effort_and_active_goal_survive_explicit_resume() {
    let f = Fixture::new("codex");
    let wrapper = fs::read_to_string(&f.binary).unwrap().replace(
        "#!/bin/sh\n",
        "#!/bin/sh\nexport HEY_BOSS_FIXTURE_EFFORT=high\n",
    );
    fs::write(&f.binary, wrapper).unwrap();
    f.call(json!({"action":"start","request_id":"start","launch":{"provider":"codex","cwd":f.root,"effort":"high"}})).unwrap();
    assert_eq!(f.settled("start")["receipt"]["status"], "completed");
    f.call(json!({"action":"prompt","request_id":"first","text":"completed"}))
        .unwrap();
    assert_eq!(f.settled("first")["receipt"]["status"], "completed");
    f.wait(|v| v["state"]["turn"].is_null());
    f.call(json!({"action":"goal","request_id":"goal","objective":"Fixture objective","status":"active"})).unwrap();
    let state = f.settled("goal");
    assert_eq!(state["receipt"]["status"], "completed");
    assert_eq!(state["state"]["goal"]["status"], "active");
    let reference = state["state"]["session"].clone();
    f.stop("stop");
    f.start("resume", reference);
    assert_eq!(f.inspect()["state"]["goal"]["status"], "active");
    f.call(json!({"action":"prompt","request_id":"second","text":"continued"}))
        .unwrap();
    assert_eq!(f.settled("second")["receipt"]["status"], "completed");
    f.wait(|v| v["state"]["turn"].is_null());
    assert_eq!(f.audit().len(), 2);
    f.stop("finish");
}

#[test]
fn claude_effort_reaches_the_provider_and_survives_explicit_resume() {
    for effort in [Some("high"), None] {
        let f = Fixture::new("claude");
        let expected = effort.unwrap_or("medium");
        let wrapper = fs::read_to_string(&f.binary).unwrap().replace(
            "#!/bin/sh\n",
            &format!("#!/bin/sh\nexport CLAUDE_CODE_EFFORT_LEVEL=medium HEY_BOSS_FIXTURE_EFFORT={expected}\n"),
        );
        fs::write(&f.binary, wrapper).unwrap();
        f.call(json!({"action":"start","request_id":"start","launch":{"provider":"claude","cwd":f.root,"effort":effort}})).unwrap();
        assert_eq!(f.settled("start")["receipt"]["status"], "completed");
        f.call(json!({"action":"prompt","request_id":"first","text":"completed"}))
            .unwrap();
        assert_eq!(f.settled("first")["receipt"]["status"], "completed");
        let state = f.wait(|v| v["state"]["turn"].is_null());
        let reference = state["state"]["session"].clone();
        f.stop("stop");
        f.start("resume", reference);
        f.call(json!({"action":"prompt","request_id":"second","text":"continued"}))
            .unwrap();
        assert_eq!(f.settled("second")["receipt"]["status"], "completed");
        f.wait(|v| v["state"]["turn"].is_null());
        assert_eq!(f.audit().len(), 2);
        f.stop("finish");
    }
}

#[test]
fn interrupt_during_bootstrap_cancels_input_before_inference() {
    let f = Fixture::new("codex");
    let wrapper = fs::read_to_string(&f.binary)
        .unwrap()
        .replace("#!/bin/sh\n", "#!/bin/sh\nsleep 0.3\n");
    fs::write(&f.binary, wrapper).unwrap();
    f.call(
        json!({"action":"start","request_id":"start","launch":{"provider":"codex","cwd":f.root}}),
    )
    .unwrap();
    f.call(json!({"action":"prompt","request_id":"pending","text":"must not run"}))
        .unwrap();
    f.call(json!({"action":"interrupt","request_id":"interrupt"}))
        .unwrap();
    assert_eq!(f.settled("interrupt")["receipt"]["status"], "completed");
    assert_eq!(f.settled("pending")["receipt"]["status"], "cancelled");
    assert!(f.audit().is_empty());
    f.stop("finish");
}
