use serde_json::{Value, json};
use std::{
    fs,
    io::{Read, Write},
    os::unix::net::UnixListener,
    path::PathBuf,
    process::{Command, Output},
};

struct Home(PathBuf);
impl Home {
    fn new() -> Self {
        let root = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
            .join(format!(".check-{}", &uuid::Uuid::new_v4().to_string()[..8]));
        fs::create_dir_all(&root).unwrap();
        Self(root)
    }
    fn run(&self, args: &[&str]) -> Output {
        Command::new(env!("CARGO_BIN_EXE_browser-lab"))
            .env("HOME", &self.0)
            .env_remove("HEY_BOSS_FLEET_STATE")
            .env_remove("BROWSER_LAB_STATE")
            .args(args)
            .output()
            .unwrap()
    }
}
impl Drop for Home {
    fn drop(&mut self) {
        fs::remove_dir_all(&self.0).unwrap();
    }
}

#[test]
fn local_open_and_connect_work_without_fleet_or_hey_boss() {
    let home = Home::new();
    let state = home.0.join(".local/share/browser-lab");
    fs::create_dir_all(state.join("node_modules/playwright-core")).unwrap();
    fs::write(
        state.join("node_modules/playwright-core/package.json"),
        "{}",
    )
    .unwrap();
    let server = tiny_http::Server::http("127.0.0.1:0").unwrap();
    fs::write(
        state.join("endpoint.json"),
        json!({"url": format!("http://{}", server.server_addr())}).to_string(),
    )
    .unwrap();
    fs::write(state.join("token"), "private-test-token").unwrap();
    let handler = std::thread::spawn(move || {
        let mut request = server.recv().unwrap();
        assert_eq!(request.url(), "/browser/api/sessions");
        assert_eq!(request.method(), &tiny_http::Method::Post);
        let mut bytes = String::new();
        request.as_reader().read_to_string(&mut bytes).unwrap();
        assert_eq!(
            serde_json::from_str::<Value>(&bytes).unwrap(),
            json!({"engine":null,"profile":"iphone"})
        );
        request
            .respond(
                tiny_http::Response::from_string(
                    r#"{"id":"01234567-89ab-cdef-0123-456789abcdef"}"#,
                )
                .with_status_code(201),
            )
            .unwrap();
        let request = server.recv().unwrap();
        assert_eq!(
            request.url(),
            "/browser/api/sessions/01234567-89ab-cdef-0123-456789abcdef/automation"
        );
        request
            .respond(tiny_http::Response::from_string(
                r#"{"engine":"webkit","wsEndpoint":"ws://127.0.0.1:1234/private"}"#,
            ))
            .unwrap();
    });
    let opened = home.run(&["open", "--profile", "iphone"]);
    assert!(
        opened.status.success(),
        "{}",
        String::from_utf8_lossy(&opened.stderr)
    );
    assert!(!String::from_utf8_lossy(&opened.stdout).contains("private-test-token"));
    let connected = home.run(&["connect", "01234567-89ab-cdef-0123-456789abcdef"]);
    assert!(connected.status.success());
    let result: Value = serde_json::from_slice(&connected.stdout).unwrap();
    assert_eq!(
        result["headers"]["Authorization"],
        "Bearer private-test-token"
    );
    handler.join().unwrap();
}

#[test]
fn remote_requests_use_fleet_and_never_fall_back_to_local() {
    let home = Home::new();
    // Keep the Unix socket path below macOS's 104-byte limit.
    let socket = home.0.join("fleet.sock");
    let listener = UnixListener::bind(&socket).unwrap();
    let handler = std::thread::spawn(move || {
        let (mut stream, _) = listener.accept().unwrap();
        let mut bytes = String::new();
        stream.read_to_string(&mut bytes).unwrap();
        let request: Value = serde_json::from_str(&bytes).unwrap();
        assert_eq!(
            request,
            json!({"kind":"browser","host":"devbox","path":"/sessions"})
        );
        stream
            .write_all(b"{\"ok\":true,\"status\":200,\"body\":{\"sessions\":[]}}\n")
            .unwrap();
    });
    let output = Command::new(env!("CARGO_BIN_EXE_browser-lab"))
        .env("HOME", &home.0)
        .env("HEY_BOSS_FLEET_STATE", &home.0)
        .args(["sessions", "--host", "devbox"])
        .output()
        .unwrap();
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    handler.join().unwrap();
    let output = home.run(&["sessions", "--host", "missing"]);
    assert!(!output.status.success());
    assert!(String::from_utf8_lossy(&output.stderr).contains("Fleet supervisor unavailable"));
}

#[test]
fn installing_skill_does_not_enable_a_browser_service() {
    let home = Home::new();
    assert!(home.run(&["install-skill"]).status.success());
    assert!(home.0.join(".agents/skills/browser-lab/SKILL.md").is_file());
    assert!(!home.0.join(".local/share/browser-lab").exists());
    assert!(
        !home
            .0
            .join("Library/LaunchAgents/local.hey-browser-lab.plist")
            .exists()
    );
}

#[test]
fn service_reports_installed_runtime_instead_of_bundled_source() {
    use sha2::{Digest, Sha256};
    use std::os::unix::fs::PermissionsExt;
    let home = Home::new();
    let state = home.0.join(".local/share/browser-lab");
    fs::create_dir_all(state.join("src")).unwrap();
    fs::create_dir_all(state.join("node_modules/playwright-core")).unwrap();
    fs::write(
        state.join("node_modules/playwright-core/package.json"),
        "{}",
    )
    .unwrap();
    let mut hash = Sha256::new();
    for name in [
        "package.json",
        "src/main.ts",
        "src/server.ts",
        "src/backend.ts",
        "src/protocol.ts",
        "src/doctor.ts",
    ] {
        fs::write(state.join(name), name).unwrap();
        hash.update(name.as_bytes());
    }
    let bun = home.0.join(".bun/bin/bun");
    fs::create_dir_all(bun.parent().unwrap()).unwrap();
    fs::write(&bun, "#!/bin/sh\nprintf '%s' \"$HEY_BROWSER_LAB_BUILD\"\n").unwrap();
    fs::set_permissions(&bun, fs::Permissions::from_mode(0o755)).unwrap();
    let output = home.run(&["serve"]);
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    assert_eq!(
        String::from_utf8(output.stdout).unwrap(),
        format!("{:x}", hash.finalize())
    );
}
