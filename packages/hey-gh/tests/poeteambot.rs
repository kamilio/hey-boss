#![cfg(unix)]
use serde_json::json;
use std::{
    fs,
    io::Write,
    os::unix::fs::PermissionsExt,
    process::{Command, Stdio},
};

fn fixture() -> tempfile::TempDir {
    let root = tempfile::tempdir().unwrap();
    let dir = root.path().join("hey-gh/poeteambot");
    fs::create_dir_all(&dir).unwrap();
    fs::write(dir.join("author"), "test-author").unwrap();
    for (id, token) in [(42, "synthetic-ans-app"), (43, "synthetic-poe-app")] {
        let path = dir.join(format!("{id}.json"));
        fs::write(
            &path,
            json!({"client_id":"fixture-client","token":token,"expires_at":"2099-01-01T00:00:00Z"})
                .to_string(),
        )
        .unwrap();
        fs::set_permissions(path, fs::Permissions::from_mode(0o600)).unwrap();
    }
    fs::write(root.path().join("hey-boss"),r##"#!/bin/sh
if [ "$3" != github/poeteambot/config ]; then exit 1; fi
printf '%s' '{"app_id":6213285,"client_id":"fixture-client","installation_ids":{"quora-internal":42,"poe-internal":43}}'
"##).unwrap();
    fs::write(
        root.path().join("gh"),
        r##"#!/bin/sh
printf '%s' "$GH_TOKEN" > "$FIXTURE/credential"
cat > "$FIXTURE/body"
"##,
    )
    .unwrap();
    for name in ["hey-boss", "gh"] {
        fs::set_permissions(root.path().join(name), fs::Permissions::from_mode(0o700)).unwrap();
    }
    root
}
fn run(root: &std::path::Path, args: &[&str], input: &str) -> std::process::Output {
    let mut child = Command::new(env!("CARGO_BIN_EXE_hey-gh"))
        .args(args)
        .current_dir(root)
        .env("PATH", format!("{}:/usr/bin:/bin", root.display()))
        .env("HOME", root)
        .env("XDG_DATA_HOME", root)
        .env("FIXTURE", root)
        .env("GH_TOKEN", "personal-must-not-be-used")
        .env("GITHUB_TOKEN", "personal-must-not-be-used")
        .env("HEY_GH_APP_TOKEN", "old-app-must-not-be-used")
        .env_remove("GH_REPO")
        .env_remove("GH_HOST")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();
    child
        .stdin
        .take()
        .unwrap()
        .write_all(input.as_bytes())
        .unwrap();
    child.wait_with_output().unwrap()
}
#[test]
fn shared_provider_routes_installations_and_never_uses_personal_or_previous_app_tokens() {
    let root = fixture();
    let output = run(
        root.path(),
        &["cached", "app-token"],
        r#"{"target":"/repos/quora-internal/ans","body":null}"#,
    );
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    assert_eq!(output.stdout, b"synthetic-ans-app\n");
    let output = run(
        root.path(),
        &["cached", "app-token"],
        r#"{"target":"/repos/uninstalled/private","body":null}"#,
    );
    assert!(!output.status.success());
    assert!(output.stdout.is_empty());
    assert!(!String::from_utf8_lossy(&output.stderr).contains("must-not-be-used"));
}
#[test]
fn comment_selector_and_api_endpoint_choose_the_correct_app_installation() {
    let root = fixture();
    for args in [
        vec![
            "pr",
            "comment",
            "https://github.com/quora-internal/ans/pull/7",
            "-R",
            "poe-internal/poe",
            "--body-file",
            "-",
        ],
        vec![
            "api",
            "repos/quora-internal/ans/issues/7/comments",
            "--method",
            "POST",
            "--input",
            "-",
        ],
    ] {
        let output = run(root.path(), &args, "All good");
        assert!(
            output.status.success(),
            "{}",
            String::from_utf8_lossy(&output.stderr)
        );
        assert_eq!(
            fs::read_to_string(root.path().join("credential")).unwrap(),
            "synthetic-ans-app"
        );
        assert_eq!(
            fs::read_to_string(root.path().join("body")).unwrap(),
            "All good"
        );
    }
}
