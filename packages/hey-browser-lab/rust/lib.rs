//! Browser processes belong to the machine service, never to a viewer or tunnel.
use clap::{Args, Subcommand};
use serde_json::{Value, json};
use std::{
    fs,
    io::{self, Read, Write},
    os::unix::fs::{OpenOptionsExt, PermissionsExt},
    path::{Path, PathBuf},
    process::Command,
    time::Duration,
};

pub mod user_bus;

#[derive(Args)]
pub struct Options {
    #[command(subcommand)]
    action: Action,
}
#[derive(Subcommand)]
enum Action {
    /// Refresh an enabled service after a runtime upgrade.
    Refresh,
    /// Install the standalone runtime and Chromium, Firefox, and WebKit on this machine.
    Setup,
    /// Run this machine's Browser Lab in the foreground.
    Serve,
    /// Check the running local service and launch each engine through Playwright.
    Doctor,
    /// Start this machine's background service (after setup).
    Start,
    /// Stop this machine's service and all of its browser sessions.
    Stop,
    /// Install the Browser Lab skill for local coding agents.
    InstallSkill,
    /// List Browser Lab hosts through the local fleet supervisor.
    Servers,
    /// List sessions on this machine, or on a fleet host.
    Sessions {
        #[arg(long)]
        host: Option<String>,
    },
    /// Open a browser on this machine, or on a fleet host.
    Open {
        #[arg(long)]
        host: Option<String>,
        #[arg(long, value_parser=["chromium","firefox","webkit","chrome"])]
        engine: Option<String>,
        #[arg(long, default_value="desktop", value_parser=["desktop","iphone","android"])]
        profile: String,
    },
    /// Close one session on its owning machine.
    Close {
        #[arg(long)]
        host: Option<String>,
        session: String,
    },
    /// Print the local Playwright endpoint and authentication headers for a service.
    Connect { session: String },
}

fn home() -> io::Result<PathBuf> {
    std::env::var_os("HOME")
        .map(PathBuf::from)
        .ok_or_else(|| io::Error::other("HOME is missing"))
}

/// Existing installations keep their browser libraries and private credentials.
pub fn directory_for(home: &Path, fleet_state: &Path) -> PathBuf {
    let legacy = fleet_state.join("browser-lab");
    if legacy.exists() {
        legacy
    } else {
        home.join(".local/share/browser-lab")
    }
}
pub fn directory() -> io::Result<PathBuf> {
    if let Some(root) = std::env::var_os("BROWSER_LAB_STATE") {
        return std::path::absolute(root);
    }
    let home = home()?;
    let state = std::env::var_os("HEY_BOSS_FLEET_STATE")
        .map(PathBuf::from)
        .unwrap_or_else(|| home.join(".local/share/hey-boss"));
    Ok(directory_for(&home, &state))
}
fn random_id() -> String {
    uuid::Uuid::new_v4().to_string()
}

pub fn install_skill() -> io::Result<()> {
    let home = home()?;
    for agent in [".codex", ".agents", ".claude"] {
        let path = home.join(agent).join("skills/browser-lab");
        fs::create_dir_all(&path)?;
        fs::write(
            path.join("SKILL.md"),
            include_bytes!("../skills/browser-lab/SKILL.md"),
        )?;
    }
    Ok(())
}
fn private(path: &Path, bytes: &[u8]) -> io::Result<()> {
    let mut file = fs::OpenOptions::new()
        .write(true)
        .create(true)
        .truncate(true)
        .mode(0o600)
        .open(path)?;
    file.write_all(bytes)
}
fn bun() -> io::Result<PathBuf> {
    let home = std::env::var_os("HOME")
        .map(PathBuf::from)
        .ok_or_else(|| io::Error::other("HOME is missing"))?;
    for path in [
        home.join(".bun/bin/bun"),
        home.join(".local/bin/bun"),
        PathBuf::from("/opt/homebrew/bin/bun"),
        PathBuf::from("/usr/local/bin/bun"),
    ] {
        if path.is_file() {
            return Ok(path);
        }
    }
    Err(io::Error::other(
        "Install Bun before setting up Browser Lab",
    ))
}
fn checked(command: &mut Command) -> io::Result<()> {
    if command.status()?.success() {
        Ok(())
    } else {
        Err(io::Error::other("Browser Lab command failed"))
    }
}
fn runtime() -> io::Result<PathBuf> {
    let root = directory()?;
    if !root
        .join("node_modules/playwright-core/package.json")
        .is_file()
    {
        return Err(io::Error::other(
            "Browser Lab is not installed; run browser-lab setup on this machine",
        ));
    }
    Ok(root)
}
pub fn setup() -> io::Result<()> {
    #[cfg(target_os = "linux")]
    if !Path::new("/usr/bin/xvfb-run").is_file() || !Path::new("/usr/bin/xauth").is_file() {
        return Err(io::Error::other(
            "Install xvfb and xauth before setting up Browser Lab",
        ));
    }
    let root = directory()?;
    fs::create_dir_all(root.join("src"))?;
    fs::set_permissions(&root, fs::Permissions::from_mode(0o700))?;
    for (name, bytes) in [
        ("package.json", include_bytes!("../package.json").as_slice()),
        ("bun.lock", include_bytes!("../bun.lock").as_slice()),
        ("src/main.ts", include_bytes!("../src/main.ts").as_slice()),
        (
            "src/server.ts",
            include_bytes!("../src/server.ts").as_slice(),
        ),
        (
            "src/backend.ts",
            include_bytes!("../src/backend.ts").as_slice(),
        ),
        (
            "src/protocol.ts",
            include_bytes!("../src/protocol.ts").as_slice(),
        ),
        (
            "src/doctor.ts",
            include_bytes!("../src/doctor.ts").as_slice(),
        ),
    ] {
        private(&root.join(name), bytes)?;
    }
    if !root.join("token").exists() {
        let token = format!("{}{}", random_id(), random_id());
        private(&root.join("token"), token.as_bytes())?;
    }
    fs::create_dir_all(root.join("scratch"))?;
    checked(
        Command::new(bun()?)
            .current_dir(&root)
            .env("TMPDIR", root.join("scratch"))
            .args(["install", "--frozen-lockfile"]),
    )?;
    checked(
        Command::new(bun()?)
            .current_dir(&root)
            .env("TMPDIR", root.join("scratch"))
            .args([
                "node_modules/playwright-core/cli.js",
                "install",
                "chromium",
                "firefox",
                "webkit",
            ]),
    )
}

/// Called only on configuration changes. systemd/launchd own the independent service.
pub fn configure(home: &Path, root: &Path, binary: &Path, enabled: bool) -> io::Result<()> {
    let marker = root.join("enabled");
    if !enabled && !marker.exists() {
        return Ok(());
    }
    if enabled && marker.exists() && has_sessions(root) {
        eprintln!("Browser Lab service update deferred while sessions are running.");
        return Ok(());
    }
    if enabled {
        if !root
            .join("node_modules/playwright-core/package.json")
            .is_file()
        {
            return Err(io::Error::other(
                "Run browser-lab setup on this machine before starting the service",
            ));
        }
    }
    #[cfg(target_os = "linux")]
    {
        let unit = home.join(".config/systemd/user/hey-browser-lab.service");
        if enabled {
            if !Path::new("/usr/bin/xvfb-run").is_file() || !Path::new("/usr/bin/xauth").is_file() {
                return Err(io::Error::other(
                    "Install xvfb and xauth before enabling Browser Lab",
                ));
            }
            fs::create_dir_all(unit.parent().unwrap())?;
            let binary = binary
                .to_string_lossy()
                .replace('\\', "\\\\")
                .replace('"', "\\\"")
                .replace('%', "%%");
            let scratch = root
                .join("scratch")
                .to_string_lossy()
                .replace('\\', "\\\\")
                .replace('"', "\\\"")
                .replace('%', "%%");
            let state = root
                .to_string_lossy()
                .replace('\\', "\\\\")
                .replace('"', "\\\"")
                .replace('%', "%%");
            let contents = format!(
                "[Unit]\nDescription=Browser Lab\n[Service]\nEnvironment=\"TMPDIR={scratch}\"\nEnvironment=\"BROWSER_LAB_STATE={state}\"\nExecStart=/usr/bin/xvfb-run --auto-servernum \"{binary}\" serve\nRestart=on-failure\nRestartSec=3\nKillMode=control-group\n[Install]\nWantedBy=default.target\n"
            );
            if marker.exists()
                && fs::read_to_string(&unit).ok().as_deref() == Some(contents.as_str())
            {
                return checked(user_bus::command("systemctl").args([
                    "--user",
                    "enable",
                    "--now",
                    "hey-browser-lab.service",
                ]));
            }
            private(&unit, contents.as_bytes())?;
            checked(user_bus::command("systemctl").args(["--user", "daemon-reload"]))?;
        }
        checked(user_bus::command("systemctl").args([
            "--user",
            if enabled { "enable" } else { "disable" },
            "--now",
            "hey-browser-lab.service",
        ]))?;
        if enabled && marker.exists() {
            checked(user_bus::command("systemctl").args([
                "--user",
                "restart",
                "hey-browser-lab.service",
            ]))?;
        }
    }
    #[cfg(target_os = "macos")]
    {
        let unit = home.join("Library/LaunchAgents/local.hey-browser-lab.plist");
        let domain = format!("gui/{}", unsafe { libc::getuid() });
        let target = format!("{domain}/local.hey-browser-lab");
        if enabled {
            fs::create_dir_all(unit.parent().unwrap())?;
            let xml = |value: &Path| {
                value
                    .to_string_lossy()
                    .replace('&', "&amp;")
                    .replace('<', "&lt;")
                    .replace('>', "&gt;")
                    .replace('"', "&quot;")
            };
            let contents = format!(
                "<?xml version=\"1.0\"?><plist version=\"1.0\"><dict><key>Label</key><string>local.hey-browser-lab</string><key>ProgramArguments</key><array><string>{}</string><string>serve</string></array><key>EnvironmentVariables</key><dict><key>BROWSER_LAB_STATE</key><string>{}</string></dict><key>RunAtLoad</key><true/><key>KeepAlive</key><true/><key>ThrottleInterval</key><integer>3</integer><key>StandardOutPath</key><string>{}</string><key>StandardErrorPath</key><string>{}</string></dict></plist>\n",
                xml(binary),
                xml(root),
                xml(&root.join("service.log")),
                xml(&root.join("service.log"))
            );
            let loaded = Command::new("launchctl")
                .args(["print", &target])
                .output()?
                .status
                .success();
            if loaded && fs::read_to_string(&unit).ok().as_deref() == Some(contents.as_str()) {
                return Ok(());
            }
            if loaded {
                checked(Command::new("launchctl").args(["bootout", &target]))?;
            }
            private(&unit, contents.as_bytes())?;
            checked(
                Command::new("launchctl")
                    .args(["bootstrap", &domain])
                    .arg(&unit),
            )?;
        } else {
            checked(Command::new("launchctl").args(["bootout", &target]))?;
        }
    }
    if enabled {
        private(&marker, b"enabled\n")?;
    } else {
        fs::remove_file(marker)?;
    }
    Ok(())
}

fn credentials(root: &Path) -> io::Result<(String, String)> {
    let endpoint: Value =
        serde_json::from_slice(&fs::read(root.join("endpoint.json"))?).map_err(io::Error::other)?;
    let url = endpoint["url"]
        .as_str()
        .ok_or_else(|| io::Error::other("Invalid Browser Lab endpoint"))?;
    let parsed = reqwest::Url::parse(url).map_err(io::Error::other)?;
    if parsed.scheme() != "http"
        || parsed.host_str() != Some("127.0.0.1")
        || parsed.path() != "/"
        || parsed.query().is_some()
        || !parsed.username().is_empty()
        || parsed.password().is_some()
    {
        return Err(io::Error::other(
            "Browser Lab endpoint must be loopback HTTP",
        ));
    }
    Ok((
        url.to_owned(),
        fs::read_to_string(root.join("token"))?.trim().to_owned(),
    ))
}

/// The fleet can address only Browser Lab routes, never arbitrary local ports or URLs.
pub fn request(root: &Path, request: &Value) -> io::Result<Value> {
    let path = request["path"].as_str().unwrap_or("");
    if !valid_path(path) {
        return Err(io::Error::other("Invalid Browser Lab route"));
    }
    let method = request["method"].as_str().unwrap_or("GET");
    if !["GET", "POST", "DELETE"].contains(&method) {
        return Err(io::Error::other("Invalid Browser Lab method"));
    }
    let (url, token) = credentials(root)?;
    let client = reqwest::blocking::Client::builder()
        .no_proxy()
        .timeout(Duration::from_secs(35))
        .redirect(reqwest::redirect::Policy::none())
        .build()
        .map_err(io::Error::other)?;
    let mut call = client
        .request(
            method.parse().map_err(io::Error::other)?,
            format!("{url}/browser/api{path}"),
        )
        .bearer_auth(token);
    if let Some(controller) = request["controller"].as_str() {
        call = call.header("x-browser-controller", controller);
    }
    if let Some(body) = request.get("body") {
        call = call.json(body);
    }
    let response = call.send().map_err(io::Error::other)?;
    let status = response.status().as_u16();
    let mut bytes = Vec::new();
    response.take(8 * 1024 * 1024 + 1).read_to_end(&mut bytes)?;
    if bytes.len() > 8 * 1024 * 1024 {
        return Err(io::Error::other("Browser Lab response exceeds 8 MiB"));
    }
    let body: Value = serde_json::from_slice(&bytes).map_err(io::Error::other)?;
    Ok(json!({"ok":true,"status":status,"body":body}))
}
fn valid_path(path: &str) -> bool {
    let parts: Vec<_> = path.split('/').collect();
    let id = |s: &str| s.len() == 36 && s.bytes().all(|b| b.is_ascii_hexdigit() || b == b'-');
    matches!(parts.as_slice(), ["", "health" | "sessions"])
        || matches!(parts.as_slice(),["","sessions",s] if id(s))
        || matches!(parts.as_slice(),["","sessions",s,"commands"|"control"|"automation"] if id(s))
}
pub fn run(options: &Options) -> io::Result<()> {
    let result = match &options.action {
        Action::Start => {
            configure(&home()?, &runtime()?, &std::env::current_exe()?, true)?;
            return Ok(());
        }
        Action::Stop => {
            configure(&home()?, &directory()?, &std::env::current_exe()?, false)?;
            return Ok(());
        }
        Action::InstallSkill => {
            install_skill()?;
            return Ok(());
        }
        Action::Servers => fleet_request(&json!({"kind":"browser","action":"list"}))?,
        Action::Refresh => {
            refresh()?;
            return Ok(());
        }
        Action::Setup => {
            setup()?;
            return Ok(());
        }
        Action::Serve => {
            let root = runtime()?;
            let lock = fs::OpenOptions::new()
                .create(true)
                .truncate(false)
                .read(true)
                .write(true)
                .mode(0o600)
                .open(root.join("service.lock"))?;
            use std::os::fd::AsRawFd;
            if unsafe { libc::flock(lock.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) } != 0 {
                return Err(io::Error::other("Browser Lab is already running"));
            }
            let mut child = Command::new(bun()?)
                .current_dir(&root)
                .env("HEY_BROWSER_LAB_BUILD", installed_source_id(&root)?)
                .env("TMPDIR", root.join("scratch"))
                .arg("src/main.ts")
                .spawn()?;
            let pid = child.id();
            ctrlc::set_handler(move || unsafe {
                libc::kill(pid as i32, libc::SIGTERM);
            })
            .map_err(io::Error::other)?;
            if !child.wait()?.success() {
                return Err(io::Error::other("Browser Lab stopped unexpectedly"));
            }
            return Ok(());
        }
        Action::Doctor => {
            let root = runtime()?;
            checked(
                Command::new(bun()?)
                    .current_dir(&root)
                    .env("TMPDIR", root.join("scratch"))
                    .arg("src/doctor.ts"),
            )?;
            return Ok(());
        }
        Action::Connect { session } => {
            let root = runtime()?;
            let result = request(
                &root,
                &json!({"path":format!("/sessions/{session}/automation")}),
            )?;
            if result["status"] != 200 {
                return Err(io::Error::other(result["body"].to_string()));
            }
            let (_, token) = credentials(&root)?;
            let mut result = result["body"].clone();
            result["headers"] = json!({"Authorization":format!("Bearer {token}")});
            result
        }
        Action::Sessions { host } => session_request(host.as_deref(), json!({"path":"/sessions"}))?,
        Action::Open {
            host,
            engine,
            profile,
        } => session_request(
            host.as_deref(),
            json!({"method":"POST","path":"/sessions","body":{"engine":engine,"profile":profile}}),
        )?,
        Action::Close { host, session } => session_request(
            host.as_deref(),
            json!({"method":"DELETE","path":format!("/sessions/{session}")}),
        )?,
    };
    if result["status"]
        .as_u64()
        .is_some_and(|status| status >= 400)
    {
        return Err(io::Error::other(
            result["body"]["error"]
                .as_str()
                .unwrap_or("Browser Lab request failed"),
        ));
    }
    println!(
        "{}",
        serde_json::to_string_pretty(&result).map_err(io::Error::other)?
    );
    Ok(())
}

// Report the runtime on disk, even when fleet configuration restarted a new CLI
// before refresh had a chance to install its bundled TypeScript.
fn installed_source_id(root: &Path) -> io::Result<String> {
    use sha2::{Digest, Sha256};
    let mut hash = Sha256::new();
    for name in [
        "package.json",
        "src/main.ts",
        "src/server.ts",
        "src/backend.ts",
        "src/protocol.ts",
        "src/doctor.ts",
    ] {
        hash.update(fs::read(root.join(name))?);
    }
    Ok(format!("{:x}", hash.finalize()))
}

fn source_id() -> String {
    use sha2::{Digest, Sha256};
    let mut hash = Sha256::new();
    for bytes in [
        include_bytes!("../package.json").as_slice(),
        include_bytes!("../src/main.ts").as_slice(),
        include_bytes!("../src/server.ts").as_slice(),
        include_bytes!("../src/backend.ts").as_slice(),
        include_bytes!("../src/protocol.ts").as_slice(),
        include_bytes!("../src/doctor.ts").as_slice(),
    ] {
        hash.update(bytes);
    }
    format!("{:x}", hash.finalize())
}
fn session_request(host: Option<&str>, mut message: Value) -> io::Result<Value> {
    if let Some(host) = host {
        message["kind"] = json!("browser");
        message["host"] = json!(host);
        fleet_request(&message)
    } else {
        request(&directory()?, &message)
    }
}

/// Optional integration: use the supervisor's existing authenticated transport.
fn fleet_request(message: &Value) -> io::Result<Value> {
    let state = std::env::var_os("HEY_BOSS_FLEET_STATE")
        .map(PathBuf::from)
        .unwrap_or(home()?.join(".local/share/hey-boss"));
    let mut stream = std::os::unix::net::UnixStream::connect(state.join("fleet.sock"))
        .map_err(|e| io::Error::other(format!("Fleet supervisor unavailable: {e}. Run without --host on the browser's machine, or use --host on the fleet supervisor.")))?;
    stream.set_read_timeout(Some(Duration::from_secs(45)))?;
    stream.set_write_timeout(Some(Duration::from_secs(15)))?;
    serde_json::to_writer(&mut stream, message)?;
    stream.write_all(b"\n")?;
    stream.shutdown(std::net::Shutdown::Write)?;
    let mut bytes = Vec::new();
    stream.take(16 * 1024 * 1024 + 1).read_to_end(&mut bytes)?;
    if bytes.len() > 16 * 1024 * 1024 {
        return Err(io::Error::other("Fleet response exceeds 16 MiB"));
    }
    let result: Value = serde_json::from_slice(&bytes)?;
    if result["ok"] != true {
        return Err(io::Error::other(
            result["error"]
                .as_str()
                .unwrap_or("Fleet returned an incomplete response"),
        ));
    }
    Ok(result)
}

fn has_sessions(root: &Path) -> bool {
    request(root, &json!({"path":"/sessions"})).is_ok_and(|v| {
        v["body"]["sessions"]
            .as_array()
            .is_some_and(|sessions| !sessions.is_empty())
    })
}

fn refresh() -> io::Result<()> {
    let root = directory()?;
    if !root.join("enabled").exists() {
        return Ok(());
    }
    if has_sessions(&root) {
        eprintln!(
            "Browser Lab refresh deferred: sessions are still running. Run browser-lab refresh when they finish."
        );
        return Ok(());
    }
    let expected = source_id();
    let current = installed_source_id(&root).is_ok_and(|id| id == expected)
        && request(&root, &json!({"path":"/health"})).is_ok_and(|v| v["body"]["build"] == expected);
    if !current {
        setup()?;
    }
    configure(&home()?, &root, &std::env::current_exe()?, true)?;
    // The Rust executable can change independently of the browser runtime.
    #[cfg(target_os = "linux")]
    checked(user_bus::command("systemctl").args(["--user", "restart", "hey-browser-lab.service"]))?;
    #[cfg(target_os = "macos")]
    checked(Command::new("launchctl").args([
        "kickstart",
        "-k",
        &format!("gui/{}/local.hey-browser-lab", unsafe { libc::getuid() }),
    ]))?;
    for _ in 0..30 {
        if request(&root, &json!({"path":"/health"})).is_ok_and(|v| v["body"]["build"] == expected)
        {
            return Ok(());
        }
        std::thread::sleep(Duration::from_millis(200));
    }
    Err(io::Error::other(
        "Running Browser Lab did not verify the installed runtime",
    ))
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn fleet_request_uses_owner_private_endpoint_and_keeps_credentials_local() {
        let root = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
            .join(format!(".build/browser-relay-{}", random_id()));
        fs::create_dir_all(root.join("browser-lab")).unwrap();
        let server = tiny_http::Server::http("127.0.0.1:0").unwrap();
        let url = format!("http://{}", server.server_addr().to_ip().unwrap());
        private(
            &root.join("browser-lab/endpoint.json"),
            json!({"url":url}).to_string().as_bytes(),
        )
        .unwrap();
        private(&root.join("browser-lab/token"), b"synthetic-test-token").unwrap();
        let handle = std::thread::spawn(move || {
            let mut request = server.recv().unwrap();
            assert_eq!(request.url(), "/browser/api/sessions");
            assert_eq!(
                request
                    .headers()
                    .iter()
                    .find(|h| h.field.equiv("Authorization"))
                    .unwrap()
                    .value
                    .as_str(),
                "Bearer synthetic-test-token"
            );
            let mut body = String::new();
            request.as_reader().read_to_string(&mut body).unwrap();
            assert_eq!(
                serde_json::from_str::<Value>(&body).unwrap()["engine"],
                "webkit"
            );
            request
                .respond(
                    tiny_http::Response::from_string("{\"id\":\"test-session\"}")
                        .with_status_code(201),
                )
                .unwrap();
        });
        let result = request(
            &root.join("browser-lab"),
            &json!({"path":"/sessions","method":"POST","body":{"engine":"webkit"}}),
        )
        .unwrap();
        assert_eq!(result["status"], 201);
        assert_eq!(result["body"]["id"], "test-session");
        assert!(!result.to_string().contains("synthetic-test-token"));
        handle.join().unwrap();
        fs::remove_dir_all(root).unwrap();
    }
    #[test]
    fn state_migration_keeps_existing_runtime_paths() {
        let home = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
            .join(format!(".build/migration-{}", random_id()));
        let fleet = home.join(".local/share/hey-boss");
        assert_eq!(
            directory_for(&home, &fleet),
            home.join(".local/share/browser-lab")
        );
        fs::create_dir_all(fleet.join("browser-lab")).unwrap();
        assert_eq!(directory_for(&home, &fleet), fleet.join("browser-lab"));
        fs::remove_dir_all(home).unwrap();
    }
    #[test]
    fn relay_only_accepts_browser_api_paths() {
        let id = "01234567-89ab-cdef-0123-456789abcdef";
        for path in ["/sessions".to_owned(), format!("/sessions/{id}/commands")] {
            assert!(valid_path(&path));
        }
        for path in [
            "//evil.test",
            "/../health",
            "/sessions?url=http://other",
            "/sessions/%2e%2e/commands",
            "/connections/not-an-id",
            "/sessions/01234567-89ab-cdef-0123-456789abcdef/playwright",
        ] {
            assert!(!valid_path(path), "{path}");
        }
    }
}
