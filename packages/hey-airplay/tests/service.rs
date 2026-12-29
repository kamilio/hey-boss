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
