//! Real owner processes across the configured supervisor/companion transport.
#[path = "support/fleet_tunnel.rs"]
mod fleet_tunnel;
#[path = "support/worker_fixtures.rs"]
mod worker_fixtures;

use fleet_tunnel::Fleet;
use serde_json::{Value, json};
use std::{
    fs,
    io::Write,
    os::unix::{fs::PermissionsExt, net::UnixStream},
    process::Stdio,
    thread,
    time::{Duration, Instant},
};

struct Fixture {
    fleet: Fleet,
    _source: tempfile::TempDir,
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
        let mut child = self
            .fleet
            .command(
                side,
                &[
                    "agent",
                    "session",
                    "--host",
                    host,
                    "--session",
                    session,
                    action,
                ],
            )
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .unwrap();
        writeln!(child.stdin.take().unwrap(), "{payload}").unwrap();
        let output = child.wait_with_output().unwrap();
        assert!(
            output.status.success(),
            "{host}/{session} {action}: {} {}",
            String::from_utf8_lossy(&output.stdout),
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
        assert_eq!(
            f.audit("peer").len(),
            1,
            "Reconnect replayed the provider prompt"
        );

        for (host, session, _) in targets {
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
            let mut cursor = 0;
            let mut completed = false;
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
                    completed |= entry["event"].get("TurnCompleted").is_some();
                }
                assert_eq!(page["cursor"], cursor);
                if page["has_more"] == false {
                    break;
                }
            }
            assert!(completed, "Missing completed event for {host}");
            f.request("main", host, session, "stop", json!({"request_id":"stop"}));
            f.settled(host, session, "stop");
            f.wait("main", host, session, None, |v| {
                v["owner"]["alive"] == false
            });
        }
        assert_eq!(f.worker_rows(), initial_workers);
    }
}
