//! Real owner processes across the configured supervisor/companion transport.
#[path = "support/fleet_tunnel.rs"]
mod fleet_tunnel;
#[path = "support/projects.rs"]
mod projects;
#[path = "support/worker_fixtures.rs"]
mod worker_fixtures;

use base64::{Engine, engine::general_purpose::STANDARD};
use fleet_tunnel::Fleet;
use serde_json::{Value, json};
use std::{
    fs,
    io::Write,
    os::unix::{fs::PermissionsExt, net::UnixStream},
    process::Command,
    thread,
    time::{Duration, Instant},
};

struct Fixture {
    fleet: Fleet,
    _source: tempfile::TempDir,
}

fn history(
    fleet: &Fleet,
    side: &str,
    host: &str,
    action: &str,
    payload: Value,
) -> std::process::Output {
    let mut payload = payload;
    payload["kind"] = json!("agent_session");
    payload["action"] = json!(format!("history_{action}"));
    payload["host"] = json!(host);
    api(fleet, side, payload)
}
fn history_ok(fleet: &Fleet, side: &str, host: &str, action: &str, payload: Value) -> Value {
    let output = history(fleet, side, host, action, payload);
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    serde_json::from_slice(&output.stdout).unwrap()
}

#[test]
fn historical_sources_read_on_their_owner_with_bounded_pages_without_worker_capacity() {
    let source = tempfile::Builder::new()
        .prefix(".history-fleet-")
        .tempdir_in(env!("CARGO_MANIFEST_DIR"))
        .unwrap();
    let wrapper = source.path().join("hey-boss");
    let binary = env!("CARGO_BIN_EXE_hey-boss").replace('\'', "'\\''");
    fs::write(&wrapper,format!("#!/bin/sh\nexport HOME=\"$HEY_BOSS_FLEET_STATE\" CODEX_HOME=\"$HEY_BOSS_FLEET_STATE/.codex\" CLAUDE_CONFIG_DIR=\"$HEY_BOSS_FLEET_STATE/.claude\"\nexec '{binary}' \"$@\"\n")).unwrap();
    fs::set_permissions(&wrapper, fs::Permissions::from_mode(0o700)).unwrap();
    let mut fleet = Fleet::with_binary(&wrapper, "History transport", "codex:history-transport");
    for side in ["main", "peer"] {
        let home = fleet.root.join(side);
        for directory in [
            ".codex/sessions/2026/12/01",
            ".codex/archived_sessions",
            ".claude/projects/project/session/subagents",
        ] {
            fs::create_dir_all(home.join(directory)).unwrap();
        }
        fs::write(
            home.join(".codex/sessions/2026/12/01/session.jsonl"),
            vec![if side == "main" { b'L' } else { b'R' }; 1024 * 1024 + 37],
        )
        .unwrap();
        fs::write(
            home.join(".codex/archived_sessions/archived.jsonl"),
            b"{}\n",
        )
        .unwrap();
        fs::write(
            home.join(".claude/projects/project/session.jsonl"),
            b"{\"sessionId\":\"same-id\"}\n",
        )
        .unwrap();
        fs::write(
            home.join(".claude/projects/project/session/subagents/agent-child.jsonl"),
            b"{\"sessionId\":\"same-id\",\"agentId\":\"child\"}\n",
        )
        .unwrap();
        fs::write(home.join("credentials.jsonl"), b"must not read").unwrap();
    }
    fleet.start();
    for (host, side, byte) in [("local", "main", b'L'), ("fixture.invalid", "peer", b'R')] {
        for provider in ["codex", "claude"] {
            let mut cursor = Value::Null;
            let mut sources = vec![];
            let node = loop {
                let page = history_ok(
                    &fleet,
                    "main",
                    host,
                    "list",
                    json!({"provider":provider,"cursor":cursor}),
                );
                sources.extend(page["sources"].as_array().unwrap().clone());
                cursor = page["cursor"].clone();
                if page["has_more"] == false {
                    break page["node_id"].clone();
                }
            };
            assert_eq!(sources.len(), 2, "{host}/{provider}: {sources:?}");
            assert!(sources.iter().all(|s| {
                s["path"]
                    .as_str()
                    .unwrap()
                    .starts_with(fleet.root.join(side).to_str().unwrap())
            }));
            let empty = history_ok(
                &fleet,
                "main",
                host,
                "list",
                json!({"provider":provider,"cursor":cursor}),
            );
            assert_eq!(empty["sources"], json!([]));
            if provider == "claude" {
                assert!(
                    sources
                        .iter()
                        .any(|s| s["path"].as_str().unwrap().contains("subagents"))
                );
                continue;
            }
            let selected = sources
                .iter()
                .find(|s| s["length"].as_u64().unwrap() > 1024 * 1024)
                .unwrap();
            let mut read = json!({"provider":provider,"path":selected["path"],"device":selected["device"],"inode":selected["inode"],"minimum_length":selected["length"],"offset":0});
            let first = history_ok(&fleet, "main", host, "read", read.clone());
            assert_eq!(first["node_id"], node);
            let bytes = STANDARD.decode(first["data"].as_str().unwrap()).unwrap();
            assert_eq!(bytes, vec![byte; 1024 * 1024]);
            assert_eq!(first["has_more"], true);
            read["offset"] = first["next_offset"].clone();
            read["anchor"] = json!(STANDARD.encode(&bytes[bytes.len() - 128..]));
            let final_page = history_ok(&fleet, "main", host, "read", read.clone());
            assert_eq!(
                STANDARD
                    .decode(final_page["data"].as_str().unwrap())
                    .unwrap(),
                vec![byte; 37]
            );
            assert_eq!(final_page["has_more"], false);
            let path = std::path::Path::new(selected["path"].as_str().unwrap());
            fs::rename(path, path.with_extension("old")).unwrap();
            fs::write(path, b"replacement\n").unwrap();
            let rejected = history(&fleet, "main", host, "read", read);
            assert!(!rejected.status.success());
            assert!(String::from_utf8_lossy(&rejected.stderr).contains("identity changed"));
        }
        let outside = history(
            &fleet,
            "main",
            host,
            "read",
            json!({"provider":"codex","path":fleet.root.join(side).join("credentials.jsonl")}),
        );
        assert!(!outside.status.success());
    }
    for side in ["main", "peer"] {
        assert_eq!(
            fleet.sql(
                side,
                "SELECT (SELECT count(*) FROM issue_workers),(SELECT count(*) FROM worker_runs)"
            ),
            json!([[0, 0]])
        );
        assert!(!fleet.root.join(side).join("agent-sessions").exists());
    }
    let mut supervisor = fleet.services.pop().unwrap();
    unsafe {
        libc::kill(supervisor.id() as i32, libc::SIGTERM);
    }
    supervisor.wait().unwrap();
    let local = history_ok(
        &fleet,
        "peer",
        "local",
        "read",
        json!({"provider":"claude","path":fleet.root.join("peer/.claude/projects/project/session.jsonl"),"length":0}),
    );
    assert_eq!(local["data"], "");
    assert_eq!(local["next_offset"], 0);
}
impl Fixture {
    fn new(provider: &str) -> Self {
        let source = tempfile::Builder::new()
            .prefix(".agent-fleet-")
            .tempdir_in(env!("CARGO_MANIFEST_DIR"))
            .unwrap();
        let wrapper = source.path().join("hey-boss");
        let quote = |path: &std::path::Path| {
            format!("'{}'", path.display().to_string().replace('\'', "'\\''"))
        };
        fs::write(&wrapper,format!(
            "#!/bin/sh\nexport HEY_BOSS_CODEX={} HEY_BOSS_CLAUDE={} HEY_BOSS_FIXTURE_PROVIDER='{provider}'\nexport HEY_BOSS_FIXTURE_JOB_AUDIT=\"$HEY_BOSS_FLEET_STATE/provider-audit.jsonl\"\nexec {} \"$@\"\n",
            quote(&worker_fixtures::binary("agent-runtime")),quote(&worker_fixtures::binary("agent-runtime")),
            quote(std::path::Path::new(env!("CARGO_BIN_EXE_hey-boss")))
        )).unwrap();
        fs::set_permissions(&wrapper, fs::Permissions::from_mode(0o700)).unwrap();
        let mut fleet = Fleet::with_binary(&wrapper, "Chat transport", "codex:chat-transport");
        fleet.start();
        Self {
            fleet,
            _source: source,
        }
    }

    fn request(
        &self,
        side: &str,
        host: &str,
        session: &str,
        action: &str,
        payload: Value,
    ) -> Value {
        let mut payload = payload;
        payload["kind"] = json!("agent_session");
        payload["host"] = json!(host);
        payload["session"] = json!(session);
        payload["action"] = json!(action);
        let output = api(&self.fleet, side, payload);
        assert!(
            output.status.success(),
            "{}",
            String::from_utf8_lossy(&output.stderr)
        );
        serde_json::from_slice(&output.stdout).unwrap()
    }

    fn wait(
        &self,
        side: &str,
        host: &str,
        session: &str,
        request: Option<&str>,
        predicate: impl Fn(&Value) -> bool,
    ) -> Value {
        let deadline = Instant::now() + Duration::from_secs(15);
        loop {
            let state = self.request(
                side,
                host,
                session,
                "inspect",
                json!({"request_id":request}),
            );
            if predicate(&state) {
                return state;
            }
            assert!(Instant::now() < deadline, "Session did not settle: {state}");
            thread::sleep(Duration::from_millis(30));
        }
    }

    fn settled(&self, host: &str, session: &str, request: &str) -> Value {
        let result = self.wait("main", host, session, Some(request), |v| {
            !matches!(v["receipt"]["status"].as_str(), Some("queued" | "running"))
        });
        assert_eq!(result["receipt"]["status"], "completed", "{result}");
        result
    }

    fn audit(&self, side: &str) -> Vec<Value> {
        fs::read_to_string(self.fleet.root.join(side).join("provider-audit.jsonl"))
            .unwrap_or_default()
            .lines()
            .map(|line| serde_json::from_str(line).unwrap())
            .collect()
    }

    fn worker_rows(&self) -> Value {
        json!([
            self.fleet.sql(
                "main",
                "SELECT (SELECT count(*) FROM issue_workers),(SELECT count(*) FROM worker_runs)"
            ),
            self.fleet.sql(
                "peer",
                "SELECT (SELECT count(*) FROM issue_workers),(SELECT count(*) FROM worker_runs)"
            )
        ])
    }

    fn disconnect(&mut self) {
        let mut supervisor = self.fleet.services.pop().unwrap();
        unsafe {
            libc::kill(supervisor.id() as i32, libc::SIGTERM);
        }
        assert!(supervisor.wait().unwrap().success());
        let deadline = Instant::now() + Duration::from_secs(10);
        while UnixStream::connect(self.fleet.root.join("peer/fleet-authority.sock")).is_ok() {
            assert!(
                Instant::now() < deadline,
                "Companion transport did not disconnect"
            );
            thread::sleep(Duration::from_millis(30));
        }
    }
}

impl Drop for Fixture {
    fn drop(&mut self) {
        // A failed assertion must also clean up the detached owners and providers.
        for side in ["main", "peer"] {
            let path = self
                .fleet
                .root
                .join(side)
                .join("agent-sessions/sessions.db");
            if !path.exists() {
                continue;
            }
            if let Ok(db) = rusqlite::Connection::open(path) {
                if let Ok(mut query) =
                    db.prepare("SELECT pid,process_start,provider_pid,provider_start FROM sessions")
                {
                    let Ok(rows) = query.query_map([], |r| {
                        Ok((
                            r.get::<_, Option<u32>>(0)?,
                            r.get::<_, Option<String>>(1)?,
                            r.get::<_, Option<u32>>(2)?,
                            r.get::<_, Option<String>>(3)?,
                        ))
                    }) else {
                        continue;
                    };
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
        }
    }
}

#[test]
fn sessions_use_owner_home_and_remote_conversation_links() {
    let mut f = Fixture::new("codex");
    let remote = "fixture.invalid";
    let session = "remote-repair";
    f.request(
        "main",
        remote,
        session,
        "start",
        json!({"request_id":"start","launch":{"provider":"codex"}}),
    );
    f.settled(remote, session, "start");
    f.request(
        "main",
        remote,
        session,
        "queue",
        json!({"request_id":"remote-one","text":"Work is waiting for CPU."}),
    );
    f.settled(remote, session, "remote-one");
    let link = format!("http://hey-boss.test/agents/session#host={remote}&run=native:{session}");
    let transcript = f
        .fleet
        .command("main", &["lookup", &link])
        .output()
        .unwrap();
    assert!(
        transcript.status.success(),
        "{}",
        String::from_utf8_lossy(&transcript.stderr)
    );
    assert!(
        String::from_utf8_lossy(&transcript.stdout).contains("Work is waiting for CPU."),
        "Remote conversation links must read the owning session"
    );
    assert!(
        f.audit("main").is_empty(),
        "Remote requests must not start local agents"
    );
    let db =
        rusqlite::Connection::open(f.fleet.root.join("peer/agent-sessions/sessions.db")).unwrap();
    let cwd: String = db
        .query_row(
            "SELECT json_extract(launch,'$.cwd') FROM sessions WHERE id=?1",
            [session],
            |r| r.get(0),
        )
        .unwrap();
    // The tunnel fixture inherits its synthetic home from the supervisor.
    assert_eq!(std::path::Path::new(&cwd), f.fleet.root.join("main"));
    f.disconnect();
    assert!(
        !f.fleet
            .command("main", &["lookup", &link])
            .output()
            .unwrap()
            .status
            .success()
    );
}

#[test]
fn configured_project_icons_match_local_and_remote_owner_checkouts_without_sessions() {
    const PROJECT: &str = "github.com/fixture/chat-icons";
    let source = tempfile::Builder::new()
        .prefix(".icon-fleet-")
        .tempdir_in(env!("CARGO_MANIFEST_DIR"))
        .unwrap();
    let wrapper = source.path().join("hey-boss");
    let binary = env!("CARGO_BIN_EXE_hey-boss").replace('\'', "'\\''");
    // The shared tunnel fixture otherwise uses legacy desired.json, which does
    // not prepare configured checkouts. Keep this test on the real YAML path.
    fs::write(
        &wrapper,
        format!("#!/bin/sh\nexport HEY_BOSS_FLEET_DESIRED=\"$HEY_BOSS_FLEET_STATE/fleet.yaml\"\nexec '{binary}' \"$@\"\n"),
    )
    .unwrap();
    fs::set_permissions(&wrapper, fs::Permissions::from_mode(0o700)).unwrap();
    let mut fleet = Fleet::with_binary(&wrapper, "Project icons", "codex:project-icons");
    let mut machines = json!({});
    for (side, host, color) in [
        ("main", "local", "red"),
        ("peer", "fixture.invalid", "green"),
    ] {
        projects::seed(&fleet.root.join(side).join("issues.db"), &[PROJECT]);
        let checkout = fleet.root.join(side).join("checkout");
        fs::create_dir(&checkout).unwrap();
        for args in [
            vec!["init", "--quiet"],
            vec![
                "remote",
                "add",
                "origin",
                "https://github.com/fixture/chat-icons.git",
            ],
            vec![
                "-c",
                "user.name=Fixture",
                "-c",
                "user.email=fixture@example.invalid",
                "commit",
                "--quiet",
                "--allow-empty",
                "--no-verify",
                "-m",
                "Fixture",
            ],
        ] {
            assert!(
                Command::new("git")
                    .args(args)
                    .current_dir(&checkout)
                    .status()
                    .unwrap()
                    .success()
            );
        }
        fs::write(
            checkout.join("brand.svg"),
            format!(r#"<svg xmlns="http://www.w3.org/2000/svg"><invalid-{side}"#),
        )
        .unwrap();
        fs::write(checkout.join("favicon.svg"), format!(r#"<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 16 16"><rect width="16" height="16" fill="{color}"/></svg>"#)).unwrap();
        machines[host] = json!({"workers":[],"projects":{PROJECT:{"git":"https://github.com/fixture/chat-icons.git","path":checkout,"icon":"brand.svg"}}});
        fs::write(fleet.root.join(side).join("fleet.yaml"), "machines: {}\n").unwrap();
    }
    fs::write(
        fleet.root.join("main/fleet.yaml"),
        json!({"machines":machines}).to_string(),
    )
    .unwrap();
    fleet.start();
    let deadline = Instant::now() + Duration::from_secs(15);
    let targets = loop {
        let value = api_ok(
            &fleet,
            "main",
            json!({"kind":"agent_session","action":"targets"}),
        );
        let targets = value["targets"].as_array().unwrap();
        if targets.len() == 2 && targets.iter().all(|target| target["available"] == true) {
            break targets.clone();
        }
        assert!(
            Instant::now() < deadline,
            "Configured checkouts did not settle: {value}"
        );
        thread::sleep(Duration::from_millis(50));
    };
    let request = |side: &str, host: &str, payload: Value, success: bool| {
        let mut payload = payload;
        payload["kind"] = json!("agent_session");
        payload["action"] = json!("icon");
        payload["host"] = json!(host);
        let output = api(&fleet, side, payload);
        assert_eq!(
            output.status.success(),
            success,
            "{host}: {} {}",
            String::from_utf8_lossy(&output.stdout),
            String::from_utf8_lossy(&output.stderr)
        );
        if success {
            serde_json::from_slice::<Value>(&output.stdout).unwrap()
        } else {
            Value::Null
        }
    };
    for (side, host) in [("main", "local"), ("peer", "fixture.invalid")] {
        let target = targets
            .iter()
            .find(|target| target["host"] == host)
            .unwrap();
        let checkout = fleet.root.join(side).join("checkout");
        assert_eq!(target["repository"], PROJECT);
        assert_eq!(target["cwd"], checkout.to_str().unwrap());
        assert_eq!(target["icon"], "brand.svg");
        assert!(!target["node_id"].as_str().unwrap().is_empty());
        let owner_targets = api_ok(
            &fleet,
            side,
            json!({"kind":"agent_session","action":"targets"}),
        );
        assert!(
            owner_targets["targets"]
                .as_array()
                .unwrap()
                .iter()
                .any(|owner| owner["id"] == target["id"] && owner["node_id"] == target["node_id"])
        );
        // Both fixture sides have the same hardware node ID. The alias forces
        // the companion roundtrip; the owner-local call uses the immutable ID.
        let first = request(
            "main",
            host,
            json!({"project":PROJECT,"cwd":checkout,"after":0}),
            true,
        );
        let local = request(
            side,
            target["node_id"].as_str().unwrap(),
            json!({"project":PROJECT,"cwd":checkout,"after":0}),
            true,
        );
        assert_eq!(first, local);
        assert_eq!(first["ok"], true);
        assert_eq!(first["icon"]["extension"], "svg");
        assert_eq!(
            STANDARD
                .decode(first["icon"]["data"].as_str().unwrap())
                .unwrap(),
            fs::read(checkout.join("brand.svg")).unwrap()
        );
        let cursor = first["icon"]["next"].as_u64().unwrap();
        assert!(cursor > 0);
        let fallback = request(
            "main",
            host,
            json!({"project":PROJECT,"cwd":checkout,"after":cursor}),
            true,
        );
        assert_eq!(
            STANDARD
                .decode(fallback["icon"]["data"].as_str().unwrap())
                .unwrap(),
            fs::read(checkout.join("favicon.svg")).unwrap()
        );
        let next = fallback["icon"]["next"].as_u64().unwrap();
        assert!(next > cursor);
        let end = request(
            "main",
            host,
            json!({"project":PROJECT,"cwd":checkout,"after":next}),
            true,
        );
        assert_eq!(end, json!({"ok":true,"icon":null}));
        request(
            "main",
            host,
            json!({"project":PROJECT,"cwd":fleet.root.join(side),"after":0}),
            false,
        );
        assert_eq!(
            fleet.sql(
                side,
                "SELECT (SELECT count(*) FROM issue_workers),(SELECT count(*) FROM worker_runs)"
            ),
            json!([[0, 0]])
        );
        assert!(
            !fleet
                .root
                .join(side)
                .join("agent-sessions/sessions.db")
                .exists(),
            "Icon reads must not open an agent session store"
        );
    }
}

#[test]
fn remote_tasks_submit_once_and_remain_readable_on_the_owner_after_disconnect() {
    let mut f = Fixture::new("codex");
    let cwd = f.fleet.root.join("peer");
    let args = [
        "agent",
        "start",
        "--request-id",
        "remote-task",
        "--target",
        "fixture.invalid",
        "--harness",
        "codex",
        "--cwd",
        cwd.to_str().unwrap(),
        "--task",
        "hold",
    ];
    let rejected = f.fleet.command("main", &args).output().unwrap();
    assert!(!rejected.status.success());
    assert!(String::from_utf8_lossy(&rejected.stderr).contains("fixture.invalid"));
    assert!(f.audit("main").is_empty());
    assert!(f.audit("peer").is_empty());
    assert!(!cwd.join("agent-sessions/sessions.db").exists());
    fs::write(
        cwd.join("auto-workers.json"),
        r#"{"worker_ids":["configured"]}"#,
    )
    .unwrap();
    fs::write(
        cwd.join("fleet-agent.json"),
        r#"{"workers":[{"id":"configured","intent":"pause","config":{}}]}"#,
    )
    .unwrap();

    let started = f.fleet.cli("main", &args, 0);
    let task = started["task"].as_str().unwrap();
    // These two simulated hosts share the OS node ID. Read through the owning
    // side's CLI, and exercise the real relay separately for remote event reads.
    let running = f
        .fleet
        .cli("peer", &["agent", "wait", task, "--timeout", "1"], 0);
    assert_eq!(running["status"], "running", "{running}");
    assert_eq!(f.fleet.cli("main", &args, 0)["task"], task);
    assert!(f.audit("main").is_empty());
    assert_eq!(f.audit("peer").len(), 1);
    let id = task.split_once('/').unwrap().1;
    let mut transport = UnixStream::connect(f.fleet.root.join("main/fleet.sock")).unwrap();
    transport
        .set_read_timeout(Some(Duration::from_secs(15)))
        .unwrap();
    writeln!(transport,"{}",json!({"kind":"agent_session","host":"fixture.invalid","session":id,"action":"task_events","after":0})).unwrap();
    transport.shutdown(std::net::Shutdown::Write).unwrap();
    let remote: Value = serde_json::from_reader(transport).unwrap();
    assert_eq!(remote["task"], task);
    assert!(!remote["events"].as_array().unwrap().is_empty());
    f.disconnect();
    let offline = f.fleet.cli("peer", &["agent", "status", task], 0);
    assert_eq!(offline["status"], "running");
    f.fleet.cli("peer", &["agent", "cancel", task], 0);
    assert_eq!(
        f.fleet.cli("peer", &["agent", "wait", task], 0)["status"],
        "cancelled"
    );
    assert_eq!(f.audit("peer").len(), 1);
}

#[test]
fn rejected_start_receipts_survive_local_and_remote_reconnect_without_launching() {
    let mut f = Fixture::new("codex");
    let workers = f.worker_rows();
    let targets = [("local", "main"), ("fixture.invalid", "peer")];
    let mut rejected = Vec::new();
    for (host, side) in targets {
        let cwd = f.fleet.root.join(side).join("missing-checkout");
        let payload = json!({"request_id":"rejected","launch":{"provider":"codex","cwd":cwd}});
        let response = f.request("main", host, "never-started", "start", payload.clone());
        assert_eq!(response["receipt"]["status"], "failed");
        assert_eq!(
            response["receipt"]["result"],
            json!({"rejected":true,"session_created":false})
        );
        fs::create_dir(cwd).unwrap();
        rejected.push((payload, response));
    }
    f.disconnect();
    let offline = f.request(
        "peer",
        "local",
        "never-started",
        "inspect",
        json!({"request_id":"rejected"}),
    );
    assert_eq!(offline, rejected[1].1);
    f.fleet.start();
    for ((host, side), (payload, response)) in targets.into_iter().zip(rejected) {
        assert_eq!(
            f.request("main", host, "never-started", "start", payload),
            response
        );
        assert_eq!(
            f.request(
                "main",
                host,
                "never-started",
                "inspect",
                json!({"request_id":"rejected"})
            ),
            response
        );
        let db =
            rusqlite::Connection::open(f.fleet.root.join(side).join("agent-sessions/sessions.db"))
                .unwrap();
        assert_eq!(
            db.query_row("SELECT count(*) FROM sessions", [], |r| r.get::<_, i64>(0))
                .unwrap(),
            0
        );
        assert_eq!(
            db.query_row("SELECT count(*) FROM commands", [], |r| r.get::<_, i64>(0))
                .unwrap(),
            1
        );
        assert!(f.audit(side).is_empty());
    }
    assert_eq!(f.worker_rows(), workers);
}

#[test]
fn configured_remote_sessions_match_local_controls_and_survive_transport_reconnect() {
    for provider in ["codex", "claude"] {
        let mut f = Fixture::new(provider);
        let initial_workers = f.worker_rows();
        assert_eq!(initial_workers, json!([[[0, 0]], [[0, 0]]]));
        let targets = [
            ("local", "local-chat", "main"),
            ("fixture.invalid", "remote-chat", "peer"),
        ];
        for (host, session, side) in targets {
            let cwd = f.fleet.root.join(side);
            f.request(
                "main",
                host,
                session,
                "start",
                json!({"request_id":"start","launch":{"provider":provider,"cwd":cwd}}),
            );
            f.settled(host, session, "start");
            f.request(
                "main",
                host,
                session,
                "prompt",
                json!({"request_id":"prompt-once","text":"hold parity"}),
            );
            f.settled(host, session, "prompt-once");
            f.wait("main", host, session, None, |v| {
                v["state"]["turn"].is_string()
            });
            if provider == "codex" {
                f.request(
                    "main",
                    host,
                    session,
                    "goal",
                    json!({"request_id":"goal-active","objective":"Keep the fleet goal","status":"active"}),
                );
                let goal = f.settled(host, session, "goal-active");
                assert_eq!(goal["state"]["goal"]["status"], "active");
            }
        }
        let remote = f.request(
            "main",
            "fixture.invalid",
            "remote-chat",
            "inspect",
            json!({"request_id":"prompt-once"}),
        );
        assert_eq!(f.audit("peer").len(), 1);
        assert_eq!(f.audit("main").len(), 1);
        assert_eq!(f.worker_rows(), initial_workers);
        // The configured alias really reached the companion, not a local owner.
        let db = rusqlite::Connection::open(f.fleet.root.join("main/agent-sessions/sessions.db"))
            .unwrap();
        assert_eq!(
            db.query_row(
                "SELECT count(*) FROM sessions WHERE id='remote-chat'",
                [],
                |r| r.get::<_, i64>(0)
            )
            .unwrap(),
            0
        );
        drop(db);

        f.disconnect();
        let offline = f.request(
            "peer",
            "local",
            "remote-chat",
            "inspect",
            json!({"request_id":"prompt-once"}),
        );
        assert_eq!(offline["owner"]["pid"], remote["owner"]["pid"]);
        assert_eq!(offline["state"]["session"], remote["state"]["session"]);
        assert_eq!(offline["state"]["goal"], remote["state"]["goal"]);
        assert!(offline["state"]["turn"].is_string());
        let retry = f.request(
            "peer",
            "local",
            "remote-chat",
            "prompt",
            json!({"request_id":"prompt-once","text":"hold parity"}),
        );
        assert_eq!(retry["receipt"], remote["receipt"]);
        f.fleet.start();
        let retry = f.request(
            "main",
            "fixture.invalid",
            "remote-chat",
            "prompt",
            json!({"request_id":"prompt-once","text":"hold parity"}),
        );
        assert_eq!(retry["receipt"], remote["receipt"]);
        assert_eq!(retry["owner"]["pid"], remote["owner"]["pid"]);
        assert_eq!(retry["state"]["goal"], remote["state"]["goal"]);
        assert_eq!(
            f.audit("peer").len(),
            1,
            "Reconnect replayed the provider prompt"
        );

        for (host, session, side) in targets {
            f.request(
                "main",
                host,
                session,
                "interrupt",
                json!({"request_id":"interrupt"}),
            );
            f.settled(host, session, "interrupt");
            f.wait("main", host, session, None, |v| {
                v["state"]["turn"].is_null()
            });
            if provider == "codex" {
                f.request(
                    "main",
                    host,
                    session,
                    "goal",
                    json!({"request_id":"goal-paused","objective":"Keep the fleet goal","status":"paused"}),
                );
                f.settled(host, session, "goal-paused");
                f.request(
                    "main",
                    host,
                    session,
                    "goal",
                    json!({"request_id":"goal-read"}),
                );
                let goal = f.settled(host, session, "goal-read");
                assert_eq!(
                    goal["receipt"]["result"]["goal"],
                    json!({"objective":"Keep the fleet goal","status":"paused"}),
                    "Read the owning provider's goal after reconnect, not only its stored snapshot"
                );
            }
            f.request(
                "main",
                host,
                session,
                "prompt",
                json!({"request_id":"approval-turn","text":"approval"}),
            );
            f.settled(host, session, "approval-turn");
            let automatic = f.wait("main", host, session, None, |v| {
                v["state"]["turn"].is_null()
            });
            assert_eq!(automatic["state"]["pending_requests"], json!([]));
            f.request(
                "main",
                host,
                session,
                "prompt",
                json!({"request_id":"queue-question","text":"question fixture"}),
            );
            f.settled(host, session, "queue-question");
            let approval = f.wait("main", host, session, None, |v| {
                v["state"]["pending_requests"]
                    .as_array()
                    .is_some_and(|requests| requests.len() == 1)
            });
            let approval_id = approval["state"]["pending_requests"][0].as_str().unwrap();
            let queued =
                json!({"request_id":"queued-after-approval","text":"queued after approval"});
            let first_queue = f.request("main", host, session, "queue", queued.clone());
            let replay = f.request("main", host, session, "queue", queued);
            assert_eq!(first_queue["receipt"]["status"], "queued");
            assert_eq!(replay["receipt"], first_queue["receipt"]);
            f.request(
                "main",
                host,
                session,
                "steer",
                json!({"request_id":"steer-approval","expected_turn":approval["state"]["turn"],"text":"steered after approval"}),
            );
            let steered = f.settled(host, session, "steer-approval");
            assert_eq!(
                steered["receipt"]["result"]["delivery"],
                if provider == "codex" {
                    "Direct"
                } else {
                    "NextTurn"
                }
            );
            assert_eq!(
                f.audit(side).len(),
                3,
                "Queued input must wait for the question turn"
            );
            f.request(
                "main",
                host,
                session,
                "input",
                json!({"request_id":"decline","input_id":approval_id,"answer":if provider == "codex" { json!({"color":"Green","notes":" Keep spacing. "}).to_string() } else { json!({"Choose a color":"Green"}).to_string() }}),
            );
            f.settled(host, session, "decline");
            f.settled(host, session, "queued-after-approval");
            f.wait("main", host, session, None, |v| {
                v["state"]["turn"].is_null()
            });
            let audit = f.audit(side);
            let mut expected = vec!["hold parity", "approval", "question fixture"];
            if provider == "claude" {
                expected.push("steered after approval");
            }
            expected.push("queued after approval");
            assert_eq!(
                audit
                    .iter()
                    .map(|v| v["text"].as_str().unwrap())
                    .collect::<Vec<_>>(),
                expected
            );

            f.request(
                "main",
                host,
                session,
                "prompt",
                json!({"request_id":"question-turn","text":"question fixture"}),
            );
            f.settled(host, session, "question-turn");
            let input = f.wait("main", host, session, None, |v| {
                v["state"]["pending_requests"]
                    .as_array()
                    .is_some_and(|requests| requests.len() == 1)
            });
            let input_id = input["state"]["pending_requests"][0].as_str().unwrap();
            let answer = if provider == "codex" {
                json!({"color":"Green","notes":" Keep spacing. "})
            } else {
                json!({"Choose a color":"Green"})
            };
            f.request(
                "main",
                host,
                session,
                "input",
                json!({"request_id":"answer","input_id":input_id,"answer":answer.to_string()}),
            );
            f.settled(host, session, "answer");
            f.wait("main", host, session, None, |v| {
                v["state"]["turn"].is_null() && v["state"]["pending_requests"] == json!([])
            });
            let mut cursor = 0;
            let (mut completed, mut streamed, mut approved, mut answered) =
                (false, false, false, false);
            let mut queued_messages = 0;
            loop {
                let page = f.request(
                    "main",
                    host,
                    session,
                    "events",
                    json!({"after":cursor,"limit":2}),
                );
                let events = page["events"].as_array().unwrap();
                assert!(events.len() <= 2);
                for entry in events {
                    assert!(entry["sequence"].as_u64().unwrap() > cursor);
                    cursor = entry["sequence"].as_u64().unwrap();
                    let event = &entry["event"];
                    completed |= event["TurnCompleted"]["output"] == "Green";
                    streamed |= event["TextDelta"]["text"] == "hold parity";
                    approved |= event.get("Approval").is_some();
                    answered |= event["Input"]["id"] == input_id;
                    queued_messages +=
                        usize::from(event["Message"]["request_id"] == "queued-after-approval");
                }
                assert_eq!(page["cursor"], cursor);
                if page["has_more"] == false {
                    break;
                }
            }
            assert!(
                completed && streamed && !approved && answered,
                "Missing streamed control events for {host}"
            );
            assert_eq!(
                queued_messages, 1,
                "Queue retries must not duplicate transcript messages"
            );
            if host == "fixture.invalid" {
                let before = f.request("main", host, session, "inspect", json!({}));
                let reference = before["state"]["session"].clone();
                let delivered = f.audit(side).len();
                let deadline = Instant::now() + Duration::from_secs(40);
                loop {
                    let idle = f.request("main", host, session, "inspect", json!({}));
                    if idle["owner"]["alive"] == false {
                        assert_eq!(idle["phase"], "idle");
                        assert_eq!(idle["state"]["session"], reference);
                        break;
                    }
                    assert!(
                        Instant::now() < deadline,
                        "Remote idle owner stayed alive: {idle}"
                    );
                    thread::sleep(Duration::from_millis(250));
                }
                f.request(
                    "main",
                    host,
                    session,
                    "prompt",
                    json!({"request_id":"resume-idle","text":"hold resumed after idle"}),
                );
                f.settled(host, session, "resume-idle");
                let running = f.wait("main", host, session, None, |v| {
                    v["state"]["turn"].is_string()
                });
                assert_eq!(running["state"]["session"], reference);
                assert_ne!(running["owner"], before["owner"]);
                assert_eq!(
                    f.audit(side).len(),
                    delivered + 1,
                    "Idle resume replayed history"
                );
                let queued = json!({"request_id":"queued-before-owner-crash","text":"must not replay after owner crash"});
                let receipt = f.request("main", host, session, "queue", queued.clone());
                assert_eq!(receipt["receipt"]["status"], "queued");

                // The PID and start identity come only from this isolated fixture's owner.
                let pid = running["owner"]["pid"].as_u64().unwrap() as u32;
                assert_eq!(
                    hey_boss::agents::process_identity(pid).as_deref(),
                    Some(running["owner"]["process_start"].as_str().unwrap())
                );
                assert_eq!(unsafe { libc::kill(pid as i32, libc::SIGKILL) }, 0);
                let failed = f.wait(
                    "main",
                    host,
                    session,
                    Some("queued-before-owner-crash"),
                    |v| v["owner"]["alive"] == false,
                );
                assert_eq!(failed["state"]["outcome_uncertain"], true);
                assert_eq!(failed["receipt"]["status"], "uncertain");
                let replay = f.request("main", host, session, "queue", queued.clone());
                assert_eq!(replay["receipt"]["status"], "uncertain");

                f.request(
                    "main",
                    host,
                    session,
                    "start",
                    json!({"request_id":"resume-crashed-owner","launch":{"provider":provider,"cwd":f.fleet.root.join(side),"resume":reference}}),
                );
                f.settled(host, session, "resume-crashed-owner");
                let replay = f.request("main", host, session, "queue", queued);
                assert_eq!(replay["receipt"]["status"], "uncertain");
                assert_eq!(
                    f.audit(side).len(),
                    delivered + 1,
                    "Owner recovery replayed queued input"
                );
                f.request(
                    "main",
                    host,
                    session,
                    "prompt",
                    json!({"request_id":"fresh-after-crash","text":"continued after owner crash"}),
                );
                f.settled(host, session, "fresh-after-crash");
                let resumed = f.wait("main", host, session, None, |v| {
                    v["state"]["turn"].is_null()
                });
                assert_eq!(resumed["state"]["session"], reference);
                assert_ne!(resumed["owner"], running["owner"]);
                let audit = f.audit(side);
                assert_eq!(audit.len(), delivered + 2);
                assert_eq!(audit.last().unwrap()["text"], "continued after owner crash");
                assert!(
                    !audit
                        .iter()
                        .any(|entry| entry["text"] == "must not replay after owner crash")
                );
            }
            f.request("main", host, session, "stop", json!({"request_id":"stop"}));
            f.settled(host, session, "stop");
            f.wait("main", host, session, None, |v| {
                v["owner"]["alive"] == false
            });
        }
        assert_eq!(f.worker_rows(), initial_workers);
    }
}

#[test]
fn supervisor_client_routes_sessions_to_main() {
    const INPUT: &str = "HEY_BOSS_TEST_SUPERVISOR_REQUEST";
    const OUTPUT: &str = "HEY_BOSS_TEST_SUPERVISOR_RESULT";
    // Isolate library configuration in a child process, like a dependent CLI.
    if let Ok(input) = std::env::var(INPUT) {
        let request = serde_json::from_str(&input).unwrap();
        let result = match hey_boss::fleet::call_supervisor(&request) {
            Ok(value) => value,
            Err(error) => json!({"ok":false,"error":error}),
        };
        fs::write(std::env::var(OUTPUT).unwrap(), result.to_string()).unwrap();
        return;
    }
    let mut f = Fixture::new("codex");
    let call = |f: &Fixture, side: &str, request: Value| -> Value {
        let output = f.fleet.root.join(side).join("client-result.json");
        let environment = f.fleet.command(side, &[]);
        let mut child = Command::new(std::env::current_exe().unwrap());
        for (key, value) in environment.get_envs() {
            match value {
                Some(value) => {
                    child.env(key, value);
                }
                None => {
                    child.env_remove(key);
                }
            }
        }
        let result = child
            .args(["--exact", "supervisor_client_routes_sessions_to_main"])
            .env(INPUT, request.to_string())
            .env(OUTPUT, &output)
            .output()
            .unwrap();
        assert!(
            result.status.success(),
            "{}",
            String::from_utf8_lossy(&result.stderr)
        );
        serde_json::from_slice(&fs::read(output).unwrap()).unwrap()
    };
    for side in ["main", "peer"] {
        let started = call(
            &f,
            side,
            json!({"kind":"agent_session","host":"local",
            "session":"feedback","action":"start","request_id":"start","launch":{"provider":"codex"}}),
        );
        assert_eq!(started["ok"], true, "{started}");
        f.settled("local", "feedback", "start");
        let queued = call(
            &f,
            side,
            json!({"kind":"agent_session","host":"local",
            "session":"feedback","action":"queue","request_id":side,"text":"feedback from companion"}),
        );
        assert_eq!(queued["ok"], true, "{queued}");
        f.settled("local", "feedback", side);
    }
    assert!(!f.audit("main").is_empty());
    assert!(f.audit("peer").is_empty());
    assert!(!f.fleet.root.join("peer/agent-sessions").exists());
    f.disconnect();
    let offline = call(
        &f,
        "peer",
        json!({"kind":"agent_session","host":"local",
        "session":"offline","action":"start","request_id":"start","launch":{"provider":"codex"}}),
    );
    assert_eq!(offline["ok"], false, "{offline}");
    assert_eq!(offline["error"]["code"], "fleet_unavailable");
    assert!(!f.fleet.root.join("peer/agent-sessions").exists());
}

// Separate processes isolate each client's machine configuration, as in production embeddings.
fn api(fleet: &Fleet, side: &str, request: Value) -> std::process::Output {
    use std::os::unix::process::ExitStatusExt;
    let file = fleet.root.join(side).join("api-result.json");
    let environment = fleet.command(side, &[]);
    let mut child = Command::new(std::env::current_exe().unwrap());
    for (key, value) in environment.get_envs() {
        if let Some(value) = value {
            child.env(key, value);
        } else {
            child.env_remove(key);
        }
    }
    let mut output = child
        .args(["--exact", "library_api_client"])
        .env("HEY_BOSS_TEST_API_INPUT", request.to_string())
        .env("HEY_BOSS_TEST_API_OUTPUT", &file)
        .output()
        .unwrap();
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    output.stdout = fs::read(&file).unwrap();
    let value: Value = serde_json::from_slice(&output.stdout).unwrap();
    if value["ok"] == false {
        output.status = std::process::ExitStatus::from_raw(256);
        output.stderr = output.stdout.clone();
    }
    output
}
fn api_ok(fleet: &Fleet, side: &str, request: Value) -> Value {
    let output = api(fleet, side, request);
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    serde_json::from_slice(&output.stdout).unwrap()
}
#[test]
fn library_api_client() {
    let Ok(input) = std::env::var("HEY_BOSS_TEST_API_INPUT") else {
        return;
    };
    let result = hey_boss::fleet::call(&serde_json::from_str(&input).unwrap())
        .unwrap_or_else(|e| json!({"ok":false,"error":e.to_string()}));
    fs::write(
        std::env::var("HEY_BOSS_TEST_API_OUTPUT").unwrap(),
        result.to_string(),
    )
    .unwrap();
}
