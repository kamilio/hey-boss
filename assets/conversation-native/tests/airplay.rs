use base64::{Engine, engine::general_purpose::STANDARD};
use hey_boss_conversation::{EVENTS, plugins::Plugins};
use serde_json::{Value, json};
use std::{fs, os::unix::fs::PermissionsExt, path::Path, process::Command};

// Each scenario runs in a fresh process, keeping environment overrides out of parallel tests.
#[test]
fn airplay_media_tool_integration() {
    let out = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../out");
    fs::create_dir_all(&out).unwrap();
    for mode in [
        "off",
        "on",
        "other-thread",
        "failure",
        "hide",
        "screen-failure",
    ] {
        let dir = tempfile::tempdir_in(&out).unwrap();
        let root = dir.path();
        let helper = root.join("cli");
        fs::write(&helper, "#!/bin/sh\nprintf '%s\\n' \"$@\" > \"$AIRPLAY_TEST_ROOT/called\"\ncat > \"$AIRPLAY_TEST_ROOT/bytes\"\nif [ \"$AIRPLAY_TEST_MODE\" = failure ]; then echo 'TV disconnected' >&2; exit 1; fi\nprintf '{\"projecting\":true,\"error\":null}'\n").unwrap();
        fs::set_permissions(&helper, fs::Permissions::from_mode(0o700)).unwrap();
        if mode != "off" {
            fs::create_dir_all(root.join(".hey-boss/airplay")).unwrap();
            let thread = if mode == "other-thread" {
                "other"
            } else {
                "this-thread"
            };
            fs::write(
                root.join(".hey-boss/airplay/threads.json"),
                json!({(thread):{"name":"TV","id":"id"}}).to_string(),
            )
            .unwrap();
        }
        let result = Command::new(std::env::current_exe().unwrap())
            .args(["--exact", "airplay_child", "--nocapture"])
            .env("AIRPLAY_TEST_ROOT", root)
            .env("AIRPLAY_TEST_MODE", mode)
            .env("HEY_BOSS_CHAT_ID", "this-thread")
            .env("HEY_BOSS_CLI_PATH", helper)
            .output()
            .unwrap();
        assert!(
            result.status.success(),
            "{mode}: {} {}",
            String::from_utf8_lossy(&result.stdout),
            String::from_utf8_lossy(&result.stderr)
        );
        let called = root.join("called");
        if matches!(mode, "off" | "other-thread" | "screen-failure") {
            assert!(
                !called.exists(),
                "disabled or failed screen display must not call AirPlay"
            );
        } else {
            let command = fs::read_to_string(called).unwrap_or_else(|e| panic!("{mode}: {e}; stdout={} stderr={}", String::from_utf8_lossy(&result.stdout), String::from_utf8_lossy(&result.stderr)));
            assert!(command.starts_with(if mode == "hide" {
                "chat\nairplay\nhide\n"
            } else {
                "chat\nairplay\nshow\n-\n"
            }));
            assert!(command.ends_with("--thread\nthis-thread\n"));
            if mode != "hide" {
                assert!(
                    fs::read_to_string(root.join("bytes"))
                        .unwrap()
                        .contains("<svg")
                );
            }
        }
    }
}

#[test]
fn airplay_child() {
    let Ok(root) = std::env::var("AIRPLAY_TEST_ROOT") else {
        return;
    };
    let mode = std::env::var("AIRPLAY_TEST_MODE").unwrap();
    tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap().block_on(async {
        let root = Path::new(&root);
        assert_eq!(std::env::var("HEY_BOSS_CHAT_ID").unwrap(), "this-thread");
        if mode == "on" {
            let cfg: Value = serde_json::from_slice(&fs::read(root.join(".hey-boss/airplay/threads.json")).unwrap()).unwrap();
            assert!(cfg.get("this-thread").is_some(), "{cfg}");
        }
        let (events, mut output) = tokio::sync::mpsc::unbounded_channel::<Value>();
        let (ack, mut acks) = tokio::sync::mpsc::unbounded_channel();
        let screen_fails = mode == "screen-failure";
        let selectors = mode == "off";
        let screen = tokio::spawn(async move {
            let event = output.recv().await.unwrap();
            let media = &event["ConversationMedia"];
            if let Some(encoded) = media["data"].as_str() {
                assert!(String::from_utf8(STANDARD.decode(encoded).unwrap()).unwrap().contains("<svg"));
            }
            let mut reply = json!({"id":media["id"]});
            if selectors { reply["output"] = json!("[s1-e1-t1] Input"); }
            if screen_fails { reply["error"] = json!("Screen failed"); }
            ack.send(reply).unwrap();
        });
        let client = reqwest::Client::new();
        let mut plugins = Plugins { delegates: None, cwd: root, focus: None, home: root,
            login: Path::new("/bin/sh"), resources: root, http: &client, acks: &mut acks };
        let name = if mode == "hide" { "hide_media" } else { "show_media" };
        let result = EVENTS.scope(events, plugins.call(name, &json!({"svg":"<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"10\" height=\"10\"/>"}))).await;
        screen.await.unwrap();
        if screen_fails { assert!(result.is_err()); }
        else if selectors { assert_eq!(result.unwrap(), json!("OK\n[s1-e1-t1] Input")); }
        else if mode == "failure" { assert!(result.unwrap().as_str().unwrap().contains("Shown on screen. AirPlay failed: TV disconnected")); }
        else if matches!(mode.as_str(), "on" | "hide") { assert_eq!(result.unwrap(), json!("OK. AirPlay: projecting")); }
        else { assert_eq!(result.unwrap(), json!("OK")); }
    });
}
