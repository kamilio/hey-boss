use serde_json::{Value, json};
use std::{fs, path::Path, process::Command};

#[test]
fn conversation_scope_is_inherited_by_all_recording_lookups() {
    let home = std::env::current_dir()
        .unwrap()
        .join(format!(".cli-test-{}", std::process::id()));
    let recordings = home.join("Library/Application Support/Hey Pronounce/Recordings");
    for (chat, id, time) in [("chat-a", "a", 1), ("chat-b", "b", 2)] {
        let directory = recordings.join(chat);
        fs::create_dir_all(&directory).unwrap();
        fs::write(directory.join(format!("{id}.json")), serde_json::to_vec(&json!({"id":id,"chat_id":chat,"recorded_at":time,"transcript":chat,"path":directory.join(format!("{id}.wav"))})).unwrap()).unwrap();
        fs::write(
            directory.join(format!("{id}.feedback.json")),
            serde_json::to_vec(&json!({"words":[{"word":chat}],"phones":["large raw array"]}))
                .unwrap(),
        )
        .unwrap();
    }
    fn call(home: &Path, scope: Option<&str>, args: &[&str]) -> std::process::Output {
        let mut command = Command::new(env!("CARGO_BIN_EXE_hey-pronounce"));
        command
            .env("HOME", home)
            .env_remove("HEY_PRONOUNCE_CHAT_ID")
            .args(args);
        if let Some(scope) = scope {
            command.env("HEY_PRONOUNCE_CHAT_ID", scope);
        }
        command.output().unwrap()
    }
    let value = |scope, args: &[&str]| -> Value {
        let output = call(&home, scope, args);
        assert!(
            output.status.success(),
            "{}",
            String::from_utf8_lossy(&output.stderr)
        );
        serde_json::from_slice(&output.stdout).unwrap()
    };
    assert_eq!(value(None, &["latest"])["id"], "b");
    assert_eq!(value(Some("chat-a"), &["latest"])["id"], "a");
    assert_eq!(
        value(Some("chat-a"), &["list"]).as_array().unwrap().len(),
        1
    );
    let feedback = value(Some("chat-a"), &["feedback"]);
    assert_eq!(feedback[0]["feedback"]["words"][0]["word"], "chat-a");
    assert!(feedback[0]["feedback"].get("phones").is_none());
    assert_eq!(
        value(Some("chat-a"), &["show", "a"])["transcript"],
        "chat-a"
    );
    assert!(!call(&home, Some("chat-a"), &["show", "b"]).status.success());
    assert!(
        !call(&home, Some("chat-a"), &["analyze", "b"])
            .status
            .success()
    );
    assert_eq!(
        value(Some("chat-a"), &["latest", "--chat", "chat-b"])["id"],
        "b"
    );
    assert_eq!(value(Some("missing"), &["feedback"]), json!([]));
    assert!(!call(&home, Some("missing"), &["latest"]).status.success());
    // Cached analysis is returned even though this fixture has no WAV or model.
    assert_eq!(
        value(Some("chat-a"), &["analyze", "a"])["words"][0]["word"],
        "chat-a"
    );
    use std::os::fd::AsRawFd;
    unsafe extern "C" {
        fn flock(fd: i32, operation: i32) -> i32;
    }
    let lock = fs::File::create(recordings.join("chat-b/b.analysis.lock")).unwrap();
    assert_eq!(unsafe { flock(lock.as_raw_fd(), 2 | 4) }, 0);
    assert_eq!(
        value(Some("chat-b"), &["analyze", "b"])["status"],
        "pending"
    );
    fs::remove_file(recordings.join("chat-b/b.feedback.json")).unwrap();
    let result_path = recordings.join("chat-b/b.feedback.json");
    let worker = std::thread::spawn(move || {
        std::thread::sleep(std::time::Duration::from_millis(200));
        fs::write(result_path, br#"{"words":[],"analysis_seconds":0.1}"#).unwrap();
        drop(lock);
    });
    let started = std::time::Instant::now();
    let ready = value(Some("chat-b"), &["feedback", "--sync"]);
    assert_eq!(ready[0]["feedback"]["analysis_seconds"], 0.1);
    assert!(started.elapsed() >= std::time::Duration::from_millis(150));
    worker.join().unwrap();
    fs::remove_file(recordings.join("chat-b/b.feedback.json")).unwrap();
    assert_eq!(
        value(Some("chat-b"), &["latest"])["feedback_status"],
        "pending_or_unavailable"
    );
    assert!(
        !call(&home, Some("chat-b"), &["analyze", "b"])
            .status
            .success()
    );
    assert_eq!(
        value(Some("chat-b"), &["feedback"])[0]["feedback_status"],
        "error"
    );
    fs::remove_dir_all(home).unwrap();
}
