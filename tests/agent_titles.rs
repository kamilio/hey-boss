#[path = "support/worker_fixtures.rs"]
mod worker_fixtures;
use serde_json::{Value, json};
use std::{
    process::Command,
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
    },
    time::{Duration, Instant},
};

#[test]
fn ephemeral_titles_preserve_failure_and_leave_no_chat_or_worker_state() {
    if let Ok(output) = std::env::var("HEY_BOSS_TEST_TITLE_OUTPUT") {
        let cancelled = Arc::new(AtomicBool::new(false));
        let cancel = if std::env::var("HEY_BOSS_FIXTURE_TITLE").unwrap() == "slow" {
            let cancelled = cancelled.clone();
            Some(std::thread::spawn(move || {
                let path =
                    std::path::PathBuf::from(std::env::var("HEY_BOSS_FIXTURE_MODEL_PID").unwrap());
                let deadline = Instant::now() + Duration::from_secs(10);
                while !path.exists() {
                    assert!(Instant::now() < deadline, "Naming process did not start");
                    std::thread::sleep(Duration::from_millis(20));
                }
                cancelled.store(true, Ordering::Release);
            }))
        } else {
            None
        };
        let response = hey_boss::agent_titles::request(
            &std::path::PathBuf::from(std::env::var("HEY_BOSS_FLEET_STATE").unwrap()),
            "local",
            &json!({"threadId":"chat","projectTitle":"Project","text":"Make long chats faster"}),
            cancelled,
        )
        .unwrap();
        if let Some(cancel) = cancel {
            cancel.join().unwrap();
        }
        std::fs::write(output, response.to_string()).unwrap();
        return;
    }
    let directory = tempfile::Builder::new()
        .prefix(".title-test-")
        .tempdir_in(env!("CARGO_MANIFEST_DIR"))
        .unwrap();
    for mode in ["success", "failed", "invalid", "slow"] {
        let state = directory.path().join(mode);
        let pid_file = directory.path().join(format!("{mode}.pid"));
        let response_file = directory.path().join(format!("{mode}.json"));
        let output = Command::new(std::env::current_exe().unwrap())
            .args([
                "--exact",
                "ephemeral_titles_preserve_failure_and_leave_no_chat_or_worker_state",
                "--nocapture",
            ])
            .env("HEY_BOSS_TEST_TITLE_OUTPUT", &response_file)
            .env("HEY_BOSS_FLEET_STATE", &state)
            .env("HEY_BOSS_CODEX", worker_fixtures::binary("agent-runtime"))
            .env("HEY_BOSS_FIXTURE_TITLE", mode)
            .env("HEY_BOSS_FIXTURE_MODEL_PID", &pid_file)
            .output()
            .unwrap();
        assert!(
            output.status.success(),
            "{}\n{}\n{}",
            output.status,
            String::from_utf8_lossy(&output.stdout),
            String::from_utf8_lossy(&output.stderr)
        );
        let response: Value =
            serde_json::from_slice(&std::fs::read(response_file).unwrap()).unwrap();
        assert_eq!(response["pending"], false);
        if mode == "success" {
            assert_eq!(response["title"], "Faster Long Conversations");
        } else {
            assert!(response["error"].is_string());
        }
        if mode == "slow" {
            let pid: i32 = std::fs::read_to_string(&pid_file).unwrap().parse().unwrap();
            assert_eq!(unsafe { libc::kill(pid, 0) }, -1, "Codex must be reaped");
        }
        assert_eq!(std::fs::read_dir(&state).unwrap().count(), 1);
        assert_eq!(
            std::fs::read_dir(state.join("title-generation"))
                .unwrap()
                .count(),
            0
        );
    }
}
