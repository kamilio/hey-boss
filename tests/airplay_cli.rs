use std::{
    fs,
    os::unix::fs::{PermissionsExt, symlink},
    path::Path,
    process::Command,
};

#[test]
fn homebrew_symlinks_find_the_companion_and_preserve_arguments() {
    let dir = tempfile::tempdir_in(env!("CARGO_MANIFEST_DIR")).unwrap();
    let root = dir.path();
    for directory in ["libexec/bin", "bin", "path", "fallback"] {
        fs::create_dir_all(root.join(directory)).unwrap();
    }
    fs::copy(
        env!("CARGO_BIN_EXE_hey-boss"),
        root.join("libexec/bin/hey-boss"),
    )
    .unwrap();
    symlink("../libexec/bin/hey-boss", root.join("bin/hey-boss")).unwrap();
    symlink("../bin/hey-boss", root.join("path/hey-boss")).unwrap();
    let companion = root.join("libexec/bin/hey-airplay");
    fs::write(&companion, "#!/bin/sh\nprintf '%s\\n' \"$@\"\n").unwrap();
    fs::set_permissions(&companion, fs::Permissions::from_mode(0o700)).unwrap();
    assert_forwarded(&root.join("path/hey-boss"), "/usr/bin:/bin");

    // Standalone installations can still find the companion on PATH.
    fs::rename(companion, root.join("fallback/hey-airplay")).unwrap();
    assert_forwarded(
        &root.join("path/hey-boss"),
        root.join("fallback").to_str().unwrap(),
    );
}

fn assert_forwarded(binary: &Path, path: &str) {
    for prefix in [&["chat", "airplay"][..], &["airplay"][..]] {
        let output = Command::new(binary)
            .args(prefix)
            .args(["on", "Living Room TV", "--thread", "thread-id"])
            .env("PATH", path)
            .output()
            .unwrap();
        assert!(
            output.status.success(),
            "{}",
            String::from_utf8_lossy(&output.stderr)
        );
        assert_eq!(output.stdout, b"on\nLiving Room TV\n--thread\nthread-id\n");
        let help = Command::new(binary)
            .args(prefix)
            .arg("--help")
            .env("PATH", path)
            .output()
            .unwrap();
        assert!(help.status.success());
        assert_eq!(help.stdout, b"--help\n");
        let pair_help = Command::new(binary)
            .args(prefix)
            .args(["pair", "--help"])
            .env("PATH", path)
            .output()
            .unwrap();
        assert!(pair_help.status.success());
        assert_eq!(pair_help.stdout, b"pair\n--help\n");
    }
}

#[test]
fn airplay_help_is_nested_under_chat() {
    for (args, visible) in [(&["--help"][..], false), (&["chat", "--help"][..], true)] {
        let output = Command::new(env!("CARGO_BIN_EXE_hey-boss"))
            .args(args)
            .output()
            .unwrap();
        assert!(output.status.success());
        assert_eq!(
            String::from_utf8(output.stdout)
                .unwrap()
                .contains("  airplay "),
            visible
        );
    }
}

#[test]
fn pairing_private_dialog_delivers_exact_values_and_respects_cancellation() {
    use std::{io::Write, os::unix::net::UnixListener};
    for (value, password) in [
        (Some("007042"), false),
        (Some("  p'\"$word\\\n雪  "), true),
        (None, false),
    ] {
        let dir = tempfile::tempdir_in(env!("CARGO_MANIFEST_DIR")).unwrap();
        let root = dir.path();
        let binary = root.join("hey-boss");
        fs::copy(env!("CARGO_BIN_EXE_hey-boss"), &binary).unwrap();
        fs::write(root.join("hey-boss.state"), root.to_str().unwrap()).unwrap();
        let companion = root.join("hey-airplay");
        // This stands in for the receiver's PIN callback, not the protocol or native UI.
        fs::write(&companion, r##"#!/usr/bin/ruby
require 'socket'
require 'json'
channel = UNIXSocket.for_fd(Integer(ENV.fetch('HEY_AIRPLAY_PAIR_FD')))
channel.write(JSON.generate({target: ARGV.fetch(1), password: ENV.fetch('TEST_PASSWORD') == 'true'}))
channel.close_write
value = JSON.parse(channel.read)
exit 2 unless value == ENV.fetch('TEST_EXPECTED_PIN')
puts JSON.generate({paired: true, target: ARGV.fetch(1)})
"##).unwrap();
        fs::set_permissions(&companion, fs::Permissions::from_mode(0o700)).unwrap();
        let listener = UnixListener::bind(root.join("daemon.sock")).unwrap();
        listener.set_nonblocking(true).unwrap();
        let server = std::thread::spawn(move || {
            let deadline = std::time::Instant::now() + std::time::Duration::from_secs(10);
            let (mut stream, _) = loop {
                match listener.accept() {
                    Ok(connection) => break connection,
                    Err(error) if error.kind() == std::io::ErrorKind::WouldBlock => {
                        assert!(
                            std::time::Instant::now() < deadline,
                            "private dialog was never requested"
                        );
                        std::thread::sleep(std::time::Duration::from_millis(10));
                    }
                    Err(error) => panic!("{error}"),
                }
            };
            stream.set_nonblocking(false).unwrap();
            stream
                .set_read_timeout(Some(std::time::Duration::from_secs(10)))
                .unwrap();
            let request: serde_json::Value = serde_json::from_reader(&mut stream).unwrap();
            assert_eq!(request["command"], "secret");
            assert_eq!(request["project"], "AirPlay");
            assert!(
                request["title"]
                    .as_str()
                    .unwrap()
                    .contains("Living Room (2)")
            );
            let question: serde_json::Value =
                serde_json::from_str(request["question"].as_str().unwrap()).unwrap();
            assert_eq!(question["login"], false);
            assert_eq!(
                question["fields"],
                serde_json::json!([if password {
                    "AIRPLAY_PASSWORD"
                } else {
                    "AIRPLAY_PIN"
                }])
            );
            let response = match value {
                Some(value) => {
                    serde_json::json!({"status":"ok","result":serde_json::to_string(&[value]).unwrap()})
                }
                None => serde_json::json!({"status":"cancelled"}),
            };
            stream
                .write_all(&serde_json::to_vec(&response).unwrap())
                .unwrap();
            drop(stream);
            assert!(
                listener.accept().is_err(),
                "must not re-prompt after cancellation"
            );
        });
        let output = Command::new(binary)
            .args(["chat", "airplay", "pair", "Living Room (2)"])
            .env("TEST_PASSWORD", password.to_string())
            .env("TEST_EXPECTED_PIN", value.unwrap_or("cancelled-sentinel"))
            .output()
            .unwrap();
        server.join().unwrap();
        assert_eq!(
            output.status.success(),
            value.is_some(),
            "{}",
            String::from_utf8_lossy(&output.stderr)
        );
        if let Some(value) = value {
            assert!(!String::from_utf8_lossy(&output.stdout).contains(value));
            assert!(!String::from_utf8_lossy(&output.stderr).contains(value));
            let result: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
            assert_eq!(result["paired"], true);
        } else {
            assert!(String::from_utf8_lossy(&output.stderr).contains("cancelled"));
        }
    }
}
