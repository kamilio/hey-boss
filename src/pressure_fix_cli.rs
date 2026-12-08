use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::{
    collections::BTreeMap,
    fs,
    io::{self, Read, Write},
    os::{fd::AsRawFd, unix::fs::OpenOptionsExt},
    path::Path,
};

#[derive(Deserialize)]
struct Warning {
    host: String,
    request_id: String,
    heading: String,
    message: String,
}

#[derive(Default, Serialize, Deserialize)]
struct State {
    active: Option<String>,
    deliveries: BTreeMap<String, Delivery>,
}

#[derive(Clone, Serialize, Deserialize)]
struct Delivery {
    session: String,
    text: String,
    start: bool,
    accepted: bool,
}

fn save(path: &Path, state: &State) -> io::Result<()> {
    let pending = path.with_extension("pending");
    let mut file = fs::OpenOptions::new()
        .create(true)
        .truncate(true)
        .write(true)
        .mode(0o600)
        .open(&pending)?;
    file.write_all(&serde_json::to_vec(state)?)?;
    fs::rename(pending, path)
}

fn accepted(result: &Value) -> io::Result<()> {
    if result["ok"] == true
        && matches!(
            result["receipt"]["status"].as_str(),
            Some("queued" | "running" | "completed")
        )
    {
        Ok(())
    } else {
        Err(io::Error::other(
            result["receipt"]["error"]
                .as_str()
                .unwrap_or("Repair request was not accepted"),
        ))
    }
}

fn deliver(
    path: &Path,
    state: &mut State,
    id: &str,
    request: &mut impl FnMut(Value) -> io::Result<Value>,
) -> io::Result<()> {
    let delivery = &state.deliveries[id];
    if delivery.accepted {
        return Ok(());
    }
    if delivery.start {
        accepted(&request(
            json!({"session":delivery.session,"action":"start","request_id":"initialize","launch":{"provider":"codex"}}),
        )?)?;
    }
    accepted(&request(
        json!({"session":delivery.session,"action":"queue","request_id":id,"text":delivery.text}),
    )?)?;
    state.deliveries.get_mut(id).unwrap().accepted = true;
    save(path, state)
}

fn submit(
    path: &Path,
    warning: Warning,
    mut request: impl FnMut(Value) -> io::Result<Value>,
) -> io::Result<Value> {
    let host = &warning.host;
    let mut request = |mut value: Value| {
        value["kind"] = json!("agent_session");
        value["host"] = json!(host);
        value["node_id"] = json!(host);
        request(value)
    };
    // Serialize clicks, new warnings, and retries across desktop restarts/processes.
    let lock = fs::OpenOptions::new()
        .create(true)
        .read(true)
        .write(true)
        .mode(0o600)
        .open(path.with_extension("lock"))?;
    if unsafe { libc::flock(lock.as_raw_fd(), libc::LOCK_EX) } != 0 {
        return Err(io::Error::last_os_error());
    }
    let mut state: State = match fs::read(path) {
        Ok(bytes) => serde_json::from_slice(&bytes)?,
        Err(error) if error.kind() == io::ErrorKind::NotFound => State::default(),
        Err(error) => return Err(error),
    };
    let id = warning.request_id;
    let text = include_str!("pressure-fix.md").replace(
        "{{warning}}",
        &format!("{}\n\n{}", warning.heading, warning.message),
    );
    let delivery = if let Some(saved) = state.deliveries.get(&id) {
        // Prompt edits must not resend an episode or change an interrupted request's payload.
        saved.clone()
    } else {
        // Retry interrupted deliveries with their original IDs before considering another agent.
        let pending: Vec<_> = state
            .deliveries
            .iter()
            .filter(|(_, d)| !d.accepted)
            .map(|(id, _)| id.clone())
            .collect();
        for id in pending {
            deliver(path, &mut state, &id, &mut request)?;
        }
        let mut running = false;
        if let Some(session) = &state.active {
            let snapshot = request(json!({"session":session,"action":"inspect"}))?;
            if snapshot["ok"] != true {
                return Err(io::Error::other("Cannot inspect the repair agent"));
            }
            running = snapshot["owner"]["alive"] == true;
            if !running
                && (snapshot["state"]["outcome_uncertain"] == true
                    || !matches!(snapshot["phase"].as_str(), Some("idle" | "stopped")))
            {
                return Err(io::Error::other(
                    "Previous repair agent ended unexpectedly; inspect it before starting another",
                ));
            }
        }
        let session = if running {
            state.active.clone().unwrap()
        } else {
            use sha2::{Digest, Sha256};
            format!(
                "pressure-fix-{:x}",
                Sha256::digest(serde_json::to_vec(&(host, &id))?)
            )
        };
        let delivery = Delivery {
            session: session.clone(),
            text,
            start: !running,
            accepted: false,
        };
        state.active = Some(session);
        state.deliveries.insert(id.clone(), delivery.clone());
        // Save identity before dispatch: an ambiguous response is retried with the same IDs.
        save(path, &state)?;
        delivery
    };
    deliver(path, &mut state, &id, &mut request)?;
    Ok(json!({"ok":true,"status":"accepted","host":host,"session":delivery.session}))
}

pub fn run() -> io::Result<()> {
    let mut bytes = Vec::new();
    io::stdin().take(64 * 1024 + 1).read_to_end(&mut bytes)?;
    if bytes.len() > 64 * 1024 {
        return Err(io::Error::other("Pressure warning exceeds 64 KiB"));
    }
    let warning: Warning = serde_json::from_slice(&bytes)?;
    if warning.host.is_empty()
        || warning.host.len() > 512
        || warning.host.chars().any(char::is_control)
        || warning.request_id.is_empty()
        || warning.request_id.len() > 512
        || warning.request_id.chars().any(char::is_control)
        || warning.heading.trim().is_empty()
        || warning.message.trim().is_empty()
    {
        return Err(io::Error::other(
            "Warning host node ID, identity, heading, and message are required",
        ));
    }
    let home = std::path::PathBuf::from(
        std::env::var_os("HOME").ok_or_else(|| io::Error::other("HOME is missing"))?,
    );
    let state = std::env::var_os("HEY_BOSS_FLEET_STATE")
        .map(std::path::PathBuf::from)
        .unwrap_or_else(|| home.join(".local/share/hey-boss"));
    fs::create_dir_all(&state)?;
    use sha2::{Digest, Sha256};
    // Keep each owning machine's retries and active session separate. The old
    // pressure-fix.json belongs to historical local runs and must not be reused.
    let path = state.join(format!(
        "pressure-fix-{:x}.json",
        Sha256::digest(warning.host.as_bytes())
    ));
    let result = submit(&path, warning, |request| {
        hey_boss::fleet::call(&request).map_err(io::Error::other)
    })?;
    println!("{result}");
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    fn warning(id: &str) -> Warning {
        Warning {
            host: "devbox-node".into(),
            request_id: id.into(),
            heading: "devboxkjopek · Overloaded".into(),
            message: "Work is waiting on disk reads and writes.".into(),
        }
    }
    fn ok() -> Value {
        json!({"ok":true,"receipt":{"status":"queued"}})
    }
    #[test]
    fn warnings_share_running_agent_then_start_fresh_and_deduplicate_after_restart() {
        let root = tempfile::tempdir_in(std::env::current_dir().unwrap()).unwrap();
        let path = root.path().join("state.json");
        let mut calls = vec![];
        let first = submit(&path, warning("one"), |r| {
            calls.push(r);
            Ok(ok())
        })
        .unwrap();
        assert_eq!(calls.len(), 2);
        assert_eq!(first["host"], "devbox-node");
        assert!(
            calls
                .iter()
                .all(|r| r["kind"] == "agent_session" && r["node_id"] == "devbox-node")
        );
        assert!(
            calls[0]["launch"].get("cwd").is_none(),
            "The caller's home must never be sent to another machine"
        );
        assert!(calls[1]["text"].as_str().unwrap().starts_with(
            "devboxkjopek · Overloaded\n\nWork is waiting on disk reads and writes.\n"
        ));
        assert!(
            calls[1]["text"]
                .as_str()
                .unwrap()
                .contains("hey-harvester feedback")
        );
        submit(&path, warning("one"), |_| panic!("Duplicate dispatch")).unwrap();
        let mut saved: State = serde_json::from_slice(&fs::read(&path).unwrap()).unwrap();
        saved.deliveries.get_mut("one").unwrap().text = "Earlier prompt wording".into();
        save(&path, &saved).unwrap();
        submit(&path, warning("one"), |_| {
            panic!("Prompt edits must not resend warnings")
        })
        .unwrap();
        calls.clear();
        let second = submit(&path, warning("two"), |r| {
            calls.push(r.clone());
            Ok(if r["action"] == "inspect" {
                json!({"ok":true,"owner":{"alive":true}})
            } else {
                ok()
            })
        })
        .unwrap();
        assert_eq!(first["session"], second["session"]);
        assert_eq!(
            calls
                .iter()
                .map(|r| r["action"].as_str().unwrap())
                .collect::<Vec<_>>(),
            ["inspect", "queue"]
        );
        let third = submit(&path, warning("three"), |r| {
            Ok(if r["action"] == "inspect" {
                json!({"ok":true,"owner":{"alive":false},"phase":"idle"})
            } else {
                ok()
            })
        })
        .unwrap();
        assert_ne!(first["session"], third["session"]);
    }
    #[test]
    fn next_warning_recovers_lost_reply_without_duplicate_agent() {
        let root = tempfile::tempdir_in(std::env::current_dir().unwrap()).unwrap();
        let path = root.path().join("state.json");
        let mut lost = Value::Null;
        assert!(
            submit(&path, warning("one"), |r| {
                if r["action"] == "queue" {
                    lost = r;
                    Err(io::Error::other("Lost reply"))
                } else {
                    Ok(ok())
                }
            })
            .is_err()
        );
        submit(&path, warning("two"), |r| {
            if r["action"] == "queue" && r["request_id"] == "one" {
                assert_eq!(r, lost);
            }
            if r["action"] == "inspect" {
                return Ok(json!({"ok":true,"owner":{"alive":true}}));
            }
            Ok(ok())
        })
        .unwrap();
        assert!(submit(&path, warning("three"), |_| Ok(json!({"ok":true,"owner":{"alive":false},"phase":"failed","state":{"outcome_uncertain":true}}))).is_err());
    }

    #[test]
    fn simultaneous_warnings_launch_only_one_agent() {
        use std::sync::{
            Arc, Barrier,
            atomic::{AtomicUsize, Ordering},
        };
        let root = tempfile::tempdir_in(std::env::current_dir().unwrap()).unwrap();
        let starts = AtomicUsize::new(0);
        let messages = AtomicUsize::new(0);
        let barrier = Arc::new(Barrier::new(8));
        std::thread::scope(|scope| {
            for index in 0..8 {
                let barrier = barrier.clone();
                let root = root.path();
                let starts = &starts;
                let messages = &messages;
                scope.spawn(move || {
                    barrier.wait();
                    submit(&root.join("state.json"), warning(&index.to_string()), |r| {
                        match r["action"].as_str().unwrap() {
                            "start" => {
                                starts.fetch_add(1, Ordering::SeqCst);
                            }
                            "queue" => {
                                messages.fetch_add(1, Ordering::SeqCst);
                            }
                            "inspect" => return Ok(json!({"ok":true,"owner":{"alive":true}})),
                            _ => panic!(),
                        }
                        Ok(ok())
                    })
                    .unwrap();
                });
            }
        });
        assert_eq!(starts.load(Ordering::SeqCst), 1);
        assert_eq!(messages.load(Ordering::SeqCst), 8);
    }
}
