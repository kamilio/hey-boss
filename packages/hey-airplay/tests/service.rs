use hey_airplay::{Request, request};
use std::{
    fs,
    io::{Read, Write},
    net::Shutdown,
    os::unix::net::UnixStream,
    thread,
    time::{Duration, Instant},
};

#[test]
fn ipc_default_off_restart_isolation_and_malformed_clients() {
    let dir = tempfile::tempdir_in(std::env::current_dir().unwrap()).unwrap();
    // Configuration survives a process restart; a saved target starts no mirroring by itself.
    fs::write(
        dir.path().join("threads.json"),
        r#"{"enabled-thread":{"name":"Offline TV","id":"AA:BB"}}"#,
    )
    .unwrap();
    let root = dir.path().to_owned();
    let service = thread::spawn(move || hey_airplay::serve(&root));
    let deadline = Instant::now() + Duration::from_secs(3);
    while !dir.path().join("control.sock").exists() {
        assert!(Instant::now() < deadline);
        thread::sleep(Duration::from_millis(10));
    }
    let status = request(
        dir.path(),
        &Request::Status {
            thread: "enabled-thread".into(),
        },
        &[],
    )
    .unwrap();
    assert_eq!(status["enabled"], true);
    assert_eq!(status["projecting"], false);
    assert!(
        hey_airplay::serve(dir.path()).is_err(),
        "second service must not unlink the first socket"
    );
    let show = request(
        dir.path(),
        &Request::Show {
            thread: "disabled-thread".into(),
        },
        b"invalid image",
    )
    .unwrap();
    assert_eq!(show["enabled"], false);
    let mut bad = UnixStream::connect(dir.path().join("control.sock")).unwrap();
    bad.write_all(b"{broken}\n").unwrap();
    bad.shutdown(Shutdown::Write).unwrap();
    let mut response = String::new();
    bad.read_to_string(&mut response).unwrap();
    assert!(response.contains("failure"));
    let off = request(
        dir.path(),
        &Request::Off {
            thread: "enabled-thread".into(),
        },
        &[],
    )
    .unwrap();
    assert_eq!(off["enabled"], false);
    request(dir.path(), &Request::Shutdown, &[]).unwrap();
    service.join().unwrap().unwrap();
    assert!(!dir.path().join("control.sock").exists());
    let restored = hey_airplay::Controller::open(dir.path()).unwrap();
    assert_eq!(restored.status("enabled-thread")["enabled"], false);
}

#[test]
fn cli_requires_a_thread_instead_of_guessing() {
    let result = std::process::Command::new(env!("CARGO_BIN_EXE_hey-airplay"))
        .arg("status")
        .env_remove("HEY_BOSS_CHAT_ID")
        .output()
        .unwrap();
    assert!(!result.status.success());
    assert!(String::from_utf8_lossy(&result.stderr).contains("--thread"));
}

#[test]
fn cli_preserves_inherited_thread_ids_and_explicit_overrides() {
    let workspace = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../..")
        .canonicalize()
        .unwrap();
    let dir = tempfile::Builder::new()
        .prefix(".ap")
        .tempdir_in(workspace)
        .unwrap();
    let root = dir.path().join(".hey-boss/airplay");
    fs::create_dir_all(&root).unwrap();
    fs::write(
        root.join("threads.json"),
        r#"{"000042":{"name":"Offline TV","id":"AA:BB"}}"#,
    )
    .unwrap();
    for (args, enabled) in [
        (vec!["status"], true),
        (vec!["status", "--thread", "42"], false),
    ] {
        let result = std::process::Command::new(env!("CARGO_BIN_EXE_hey-airplay"))
            .args(args)
            .env("HOME", dir.path())
            .env("HEY_BOSS_CHAT_ID", "000042")
            .output()
            .unwrap();
        assert!(
            result.status.success(),
            "{}",
            String::from_utf8_lossy(&result.stderr)
        );
        let status: serde_json::Value = serde_json::from_slice(&result.stdout).unwrap();
        assert_eq!(status["enabled"], enabled);
        assert_eq!(status["projecting"], false);
    }
    request(&root, &Request::Shutdown, &[]).unwrap();
}

#[test]
fn invalid_config_reports_the_cause_without_a_stale_socket() {
    // macOS limits Unix socket addresses to 104 bytes, including the test HOME.
    let workspace = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../..")
        .canonicalize()
        .unwrap();
    let dir = tempfile::Builder::new()
        .prefix(".ap")
        .tempdir_in(workspace)
        .unwrap();
    let root = dir.path().join(".hey-boss/airplay");
    fs::create_dir_all(&root).unwrap();
    fs::write(root.join("threads.json"), "broken").unwrap();
    let result = std::process::Command::new(env!("CARGO_BIN_EXE_hey-airplay"))
        .args(["status", "--thread", "test"])
        .env("HOME", dir.path())
        .output()
        .unwrap();
    assert!(!result.status.success());
    assert!(
        String::from_utf8_lossy(&result.stderr).contains("expected value"),
        "{}",
        String::from_utf8_lossy(&result.stderr)
    );
    assert!(!root.join("control.sock").exists());
    assert_eq!(
        fs::read_to_string(root.join("threads.json")).unwrap(),
        "broken"
    );
}
