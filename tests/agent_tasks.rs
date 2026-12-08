#[path = "support/worker_fixtures.rs"]
mod worker_fixtures;
use hey_boss::agent_tasks;
use rusqlite::Connection;
use serde_json::{Value, json};
use std::{
    fs,
    process::{Command, Output},
    time::{Duration, Instant},
};

struct Fixture {
    root: tempfile::TempDir,
    provider: &'static str,
}
impl Fixture {
    fn new(provider: &'static str) -> Self {
        let fixture = Self {
            root: tempfile::Builder::new()
                .prefix(".agent-tasks-")
                .tempdir_in(env!("CARGO_MANIFEST_DIR"))
                .unwrap(),
            provider,
        };
        fs::write(fixture.root.path().join("desired.json"), r#"{"machines":{"local":{"workers":[{"id":"configured","intent":"pause","config":{}}]}}}"#).unwrap();
        fs::write(
            fixture.root.path().join("auto-workers.json"),
            r#"{"worker_ids":["configured"]}"#,
        )
        .unwrap();
        fixture
    }

    fn command(&self, args: &[&str]) -> Command {
        let mut command = Command::new(env!("CARGO_BIN_EXE_hey-boss"));
        let provider = worker_fixtures::binary("agent-runtime");
        command
            .args(["agent"])
            .args(args)
            .env("HEY_BOSS_FLEET_STATE", self.root.path())
            .env("HOME", self.root.path())
            .env("HEY_BOSS_ISSUE_DB", self.root.path().join("issues.db"))
            .env(
                "HEY_BOSS_FLEET_DESIRED",
                self.root.path().join("desired.json"),
            )
            .env("HEY_BOSS_CODEX", &provider)
            .env("HEY_BOSS_CLAUDE", &provider)
            .env("HEY_BOSS_PI", &provider)
            .env("HEY_BOSS_FIXTURE_PROVIDER", self.provider)
            .env("HEY_BOSS_FIXTURE_ROOT", self.root.path())
            .env("HEY_BOSS_FIXTURE_FRESH_THREADS", "1")
            .env(
                "HEY_BOSS_FIXTURE_JOB_AUDIT",
                self.root.path().join("audit.jsonl"),
            )
            .env_remove("HEY_BOSS_TASK")
            .env_remove("HEY_BOSS_WORKER_RUN")
            .env_remove("HEY_BOSS_JOB_RUN");
        command
    }
    fn ok(output: Output) -> Value {
        assert!(
            output.status.success(),
            "{}\n{}\n{}",
            output.status,
            String::from_utf8_lossy(&output.stdout),
            String::from_utf8_lossy(&output.stderr)
        );
        serde_json::from_slice(&output.stdout).unwrap()
    }
    fn cli(&self, args: &[&str]) -> Value {
        Self::ok(self.command(args).output().unwrap())
    }
    fn launch(&self, key: &str, text: &str) -> Command {
        self.command(&[
            "start",
            "--request-id",
            key,
            "--harness",
            self.provider,
            "--cwd",
            self.root.path().to_str().unwrap(),
            "--task",
            text,
        ])
    }
    fn start(&self, key: &str, text: &str) -> Value {
        Self::ok(self.launch(key, text).output().unwrap())
    }
    fn wait(&self, task: &str) -> Value {
        self.cli(&["wait", task, "--timeout", "10"])
    }
    fn audit(&self) -> Vec<Value> {
        fs::read_to_string(self.root.path().join("audit.jsonl"))
            .unwrap_or_default()
            .lines()
            .map(|s| serde_json::from_str(s).unwrap())
            .collect()
    }
    fn db(&self) -> Connection {
        Connection::open(self.root.path().join("agent-sessions/sessions.db")).unwrap()
    }
    fn inspect_until(&self, task: &str, predicate: impl Fn(&Value) -> bool) -> Value {
        let deadline = Instant::now() + Duration::from_secs(10);
        loop {
            let value = self.cli(&["status", task]);
            if predicate(&value) {
                return value;
            }
            assert!(Instant::now() < deadline, "{value}");
            std::thread::sleep(Duration::from_millis(20));
        }
    }
}
impl Drop for Fixture {
    fn drop(&mut self) {
        if let Ok(db) = Connection::open(self.root.path().join("agent-sessions/sessions.db"))
            && let Ok(mut query) =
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
            for (pid, start, provider, provider_start) in rows.flatten() {
                for (pid, start, group) in [(pid, start, false), (provider, provider_start, true)] {
                    if let Some((pid, start)) = pid.zip(start)
                        && hey_boss::agents::process_identity(pid).as_deref() == Some(&start)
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

#[test]
fn tasks_commit_once_complete_and_replay_cursor_pages_for_every_harness() {
    for provider in ["codex", "claude", "pi"] {
        let f = Fixture::new(provider);
        let start = f.start("once", "burst completion");
        let task = start["task"].as_str().unwrap();
        let result = f.wait(task);
        assert_eq!(result["status"], "completed", "{provider}: {result}");
        assert_eq!(result["result"]["output"], "burst completion");
        assert_eq!(result["model"]["id"], "default-model");
        assert_eq!(result["wait_reason"], "settled");
        assert_eq!(f.start("once", "burst completion")["task"], task);
        assert_eq!(f.audit().len(), 1);
        let conflict = f.launch("once", "different task").output().unwrap();
        assert!(!conflict.status.success());
        assert!(String::from_utf8_lossy(&conflict.stderr).contains("different session input"));
        let mut after = 0;
        let mut records = vec![];
        loop {
            let page = f.cli(&[
                "events",
                task,
                "--after",
                &after.to_string(),
                "--limit",
                "1",
            ]);
            assert_eq!(page["status"], "completed");
            let events = page["events"].as_array().unwrap();
            assert!(events.len() <= 1);
            records.extend(events.clone());
            after = page["cursor"].as_u64().unwrap();
            if page["has_more"] == false {
                break;
            }
        }
        assert!(
            records
                .windows(2)
                .all(|w| w[0]["sequence"].as_u64() < w[1]["sequence"].as_u64())
        );
        assert_eq!(
            records
                .iter()
                .filter(|e| e["event"].get("TurnCompleted").is_some())
                .count(),
            1
        );
        let empty = f.cli(&["events", task, "--after", &after.to_string(), "--wait", "1"]);
        assert_eq!(empty["events"], json!([]));
        let output = f.command(&["events", task, "--follow"]).output().unwrap();
        assert!(
            output.status.success(),
            "{}",
            String::from_utf8_lossy(&output.stderr)
        );
        let pages: Vec<Value> = String::from_utf8(output.stdout)
            .unwrap()
            .lines()
            .map(|s| serde_json::from_str(s).unwrap())
            .collect();
        assert_eq!(pages.last().unwrap()["cursor"], after);
        assert_eq!(f.cli(&["cancel", task])["status"], "completed");
        let id = task.split_once('/').unwrap().1;
        let rejected = hey_boss::agent_sessions::request(
            f.root.path(),
            std::path::Path::new(env!("CARGO_BIN_EXE_hey-boss")),
            &json!({"session":id,"action":"prompt","request_id":"second-assignment","text":"no"}),
        )
        .unwrap();
        assert_eq!(rejected["receipt"]["status"], "failed");
        assert_eq!(f.audit().len(), 1);
    }
}

#[test]
fn timeout_detaches_and_cancel_stops_execution_without_relaunch() {
    for provider in ["codex", "claude", "pi"] {
        let f = Fixture::new(provider);
        let start = f.start("holding", "hold");
        let task = start["task"].as_str().unwrap();
        f.inspect_until(task, |s| s["status"] == "running");
        let result = f.cli(&["wait", task, "--timeout", "0"]);
        assert_eq!(result["wait_reason"], "timeout");
        assert_eq!(result["status"], "running");
        assert_eq!(f.start("holding", "hold")["task"], task);
        let page = f.cli(&["events", task]);
        let after = page["cursor"].as_u64().unwrap();
        let began = Instant::now();
        let page = f.cli(&["events", task, "--after", &after.to_string(), "--wait", "1"]);
        assert!(began.elapsed() >= Duration::from_millis(900));
        assert_eq!(page["events"], json!([]));
        f.cli(&["cancel", task]);
        let result = f.wait(task);
        assert_eq!(result["status"], "cancelled", "{result}");
        assert_eq!(f.cli(&["cancel", task])["status"], "cancelled");
        assert_eq!(f.audit().len(), 1);
        let pid = f.audit()[0]["pid"].as_u64().unwrap() as u32;
        assert!(hey_boss::agents::process_identity(pid).is_none());
    }
}

#[test]
fn input_ends_wait_and_explicit_response_continues_the_same_task() {
    let f = Fixture::new("codex");
    let start = f.start("question", "question fixture");
    let task = start["task"].as_str().unwrap();
    let waiting = f.wait(task);
    assert_eq!(waiting["status"], "waiting", "{waiting}");
    assert_eq!(waiting["wait_reason"], "input_required");
    let id = waiting["pending_requests"][0]["Input"]["id"]
        .as_str()
        .unwrap();
    f.cli(&[
        "respond",
        task,
        "--request-id",
        "answer",
        "--input-id",
        id,
        "--decline",
    ]);
    assert_eq!(f.wait(task)["status"], "completed");
    assert_eq!(f.audit().len(), 1);
}

#[test]
fn rejected_starts_and_missing_harnesses_are_durable_failures() {
    let f = Fixture::new("codex");
    let missing = f.root.path().join("missing");
    let run = || {
        f.command(&[
            "start",
            "--request-id",
            "bad-cwd",
            "--harness",
            "codex",
            "--cwd",
            missing.to_str().unwrap(),
            "--task",
            "no",
        ])
        .output()
        .unwrap()
    };
    let rejected = Fixture::ok(run());
    assert_eq!(rejected["status"], "failed");
    fs::create_dir(&missing).unwrap();
    assert_eq!(Fixture::ok(run())["status"], "failed");
    let result = Fixture::ok(
        f.launch("no-cli", "no")
            .env("HEY_BOSS_CODEX", f.root.path().join("absent-binary"))
            .output()
            .unwrap(),
    );
    let result = f.wait(result["task"].as_str().unwrap());
    assert_eq!(result["status"], "failed", "{result}");
    assert!(f.audit().is_empty());
}

#[test]
fn dead_owner_is_uncertain_until_explicit_cancel_and_never_replays() {
    let f = Fixture::new("codex");
    let start = f.start("crash", "hold");
    let task = start["task"].as_str().unwrap();
    f.inspect_until(task, |v| v["status"] == "running");
    let pid: u32 = f
        .db()
        .query_row("SELECT pid FROM sessions", [], |r| r.get(0))
        .unwrap();
    unsafe {
        libc::kill(pid as i32, libc::SIGKILL);
    }
    f.inspect_until(task, |v| v["status"] == "uncertain");
    assert_eq!(f.wait(task)["wait_reason"], "uncertain");
    assert_eq!(f.start("crash", "hold")["status"], "uncertain");
    assert_eq!(f.cli(&["cancel", task])["status"], "cancelled");
    assert_eq!(f.audit().len(), 1);
}

#[test]
fn explicit_models_and_managed_parent_defaults_are_pinned() {
    let f = Fixture::new("codex");
    let first = Fixture::ok(
        f.launch("parent", "done")
            .args(["--model", "custom-model"])
            .output()
            .unwrap(),
    );
    let parent = first["task"].as_str().unwrap();
    assert_eq!(f.wait(parent)["model"]["id"], "custom-model");
    let second = Fixture::ok(
        f.launch("child", "done")
            .env("HEY_BOSS_TASK", parent)
            .output()
            .unwrap(),
    );
    assert_eq!(
        f.wait(second["task"].as_str().unwrap())["model"]["id"],
        "custom-model"
    );
    assert_eq!(f.audit().len(), 2);
}

#[test]
fn task_handles_and_wait_bounds_are_checked_without_launching() {
    assert!(agent_tasks::get("local").is_err());
    assert!(agent_tasks::get("local/task-../../x").is_err());
    assert!(agent_tasks::wait("unused", Duration::from_secs(31)).is_err());
    assert!(agent_tasks::events("unused", u64::MAX, 100, Duration::ZERO).is_err());
}

#[test]
fn concurrent_submissions_share_one_assignment_and_caller_exit_does_not_stop_it() {
    let f = Fixture::new("codex");
    let mut first = f.launch("concurrent", "hold");
    first
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::piped());
    let first = first.spawn().unwrap();
    let second = f.start("concurrent", "hold");
    let first = Fixture::ok(first.wait_with_output().unwrap());
    assert_eq!(first["task"], second["task"]);
    let task = first["task"].as_str().unwrap();
    f.inspect_until(task, |v| v["status"] == "running");
    assert_eq!(f.audit().len(), 1);
    f.cli(&["cancel", task]);
    assert_eq!(f.wait(task)["status"], "cancelled");
}

#[test]
fn task_identity_is_checked_on_the_execution_host() {
    let f = Fixture::new("codex");
    let start = f.start("identity", "done");
    let task = start["task"].as_str().unwrap();
    f.wait(task);
    let result = hey_boss::agent_sessions::request(
        f.root.path(),
        std::path::Path::new(env!("CARGO_BIN_EXE_hey-boss")),
        &json!({"session":task.split_once('/').unwrap().1,"node_id":"replacement-node","action":"task_cancel"}),
    );
    assert!(result.unwrap_err().to_string().contains("identity changed"));
}

#[test]
fn cancellation_during_launch_prevents_the_committed_prompt_from_running() {
    use std::os::unix::fs::PermissionsExt;
    let f = Fixture::new("codex");
    let wrapper = f.root.path().join("slow-codex");
    let binary = worker_fixtures::binary("agent-runtime")
        .to_string_lossy()
        .replace('\'', "'\\''");
    fs::write(
        &wrapper,
        format!("#!/bin/sh\nsleep 1\nexec '{binary}' \"$@\"\n"),
    )
    .unwrap();
    fs::set_permissions(&wrapper, fs::Permissions::from_mode(0o700)).unwrap();
    let started = Fixture::ok(
        f.launch("bootstrap", "must not execute")
            .env("HEY_BOSS_CODEX", wrapper)
            .output()
            .unwrap(),
    );
    let task = started["task"].as_str().unwrap();
    f.cli(&["cancel", task]);
    assert_eq!(f.wait(task)["status"], "cancelled");
    assert!(f.audit().is_empty());
}

#[test]
fn tool_approvals_are_automatic_without_a_pending_decision() {
    for provider in ["codex", "claude"] {
        let f = Fixture::new(provider);
        let started = f.start("approval", "approval");
        let task = started["task"].as_str().unwrap();
        let completed = f.wait(task);
        assert_eq!(completed["status"], "completed", "{completed}");
        assert!(completed["pending_requests"].as_array().unwrap().is_empty());
        let events = f.cli(&["events", task]);
        assert!(!events.to_string().contains("\"Approval\""));
    }
}

#[test]
fn target_without_a_configured_worker_fails_without_creating_a_task() {
    let f = Fixture::new("codex");
    fs::write(
        f.root.path().join("desired.json"),
        r#"{"machines":{"local":{"workers":[]}}}"#,
    )
    .unwrap();
    let output = f.launch("no-worker", "must not run").output().unwrap();
    assert!(!output.status.success());
    assert!(
        String::from_utf8_lossy(&output.stderr).contains("Target local has no configured worker")
    );
    assert!(f.audit().is_empty());
    assert!(!f.root.path().join("agent-sessions/sessions.db").exists());
}
