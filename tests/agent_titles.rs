#[path = "support/worker_fixtures.rs"]
mod worker_fixtures;
use serde_json::{Value, json};
use std::{
    io::Write,
    process::{Command, Stdio},
};

#[test]
fn ephemeral_titles_preserve_failure_and_leave_no_chat_or_worker_state() {
    let directory = tempfile::Builder::new()
        .prefix(".title-test-")
        .tempdir_in(env!("CARGO_MANIFEST_DIR"))
        .unwrap();
    for mode in ["success", "failed", "invalid", "slow"] {
        let state = directory.path().join(mode);
        let pid_file = directory.path().join(format!("{mode}.pid"));
        let mut child = Command::new(env!("CARGO_BIN_EXE_hey-boss"))
            .args(["agent", "title", "--host", "local"])
            .env("HEY_BOSS_FLEET_STATE", &state)
            .env("HEY_BOSS_CODEX", worker_fixtures::binary("agent-runtime"))
            .env("HEY_BOSS_FIXTURE_TITLE", mode)
            .env("HEY_BOSS_FIXTURE_MODEL_PID", &pid_file)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .unwrap();
        child
            .stdin
            .take()
            .unwrap()
            .write_all(
                json!({"threadId":"chat","projectTitle":"Project","text":"Make long chats faster"})
                    .to_string()
                    .as_bytes(),
            )
            .unwrap();
        if mode == "slow" {
            let deadline = std::time::Instant::now() + std::time::Duration::from_secs(10);
            while !pid_file.exists() && std::time::Instant::now() < deadline {
                std::thread::sleep(std::time::Duration::from_millis(20));
            }
            assert!(pid_file.exists(), "Naming process did not start");
            assert_eq!(unsafe { libc::kill(child.id() as i32, libc::SIGTERM) }, 0);
            while child.try_wait().unwrap().is_none() {
                if std::time::Instant::now() >= deadline {
                    let _ = child.kill();
                    panic!("Naming did not stop after cancellation");
                }
                std::thread::sleep(std::time::Duration::from_millis(20));
            }
            let pid: i32 = std::fs::read_to_string(&pid_file).unwrap().parse().unwrap();
            assert_eq!(unsafe { libc::kill(pid, 0) }, -1, "Codex must be reaped");
        }
        let output = child.wait_with_output().unwrap();
        assert!(
            output.status.success(),
            "{}",
            String::from_utf8_lossy(&output.stderr)
        );
        let response: Value = serde_json::from_slice(&output.stdout).unwrap();
        assert_eq!(response["pending"], false);
        if mode == "success" {
            assert_eq!(response["title"], "Faster Long Conversations");
        } else {
            assert!(response["error"].is_string());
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
