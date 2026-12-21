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

#[cfg(target_os = "linux")]
#[path = "fleet/native/user_bus.rs"]
mod user_bus;

#[derive(Args)]
pub struct Options {
    #[command(subcommand)]
    action: Action,
}
#[derive(Subcommand)]
enum Action {
    /// Refresh an enabled service after a runtime upgrade.
    #[command(hide = true)]
    Refresh,
    /// Install the standalone runtime and Chromium, Firefox, and WebKit on this machine.
    Setup,
    /// Run this machine's Browser Lab in the foreground.
    Serve,
    /// Check the running local service and launch each engine through Playwright.
    Doctor,
    /// List browser sessions on configured machines.
    Sessions,
    /// Open a browser on a configured machine.
    Open {
        #[arg(long)]
        host: String,
        #[arg(long, value_parser=["chromium","firefox","webkit","chrome"])]
        engine: Option<String>,
        #[arg(long, default_value="desktop", value_parser=["desktop","iphone","android"])]
        profile: String,
    },
    /// Close one session on its owning machine.
    Close {
        #[arg(long)]
        host: String,
        session: String,
    },
    /// Print the local Playwright endpoint and authentication headers for a service.
    Connect { session: String },
}

pub fn directory() -> io::Result<PathBuf> {
    Ok(crate::fleet::socket_path()?
        .parent()
        .unwrap()
        .join("browser-lab"))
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
            "Browser Lab is not installed; run hey-boss browser-lab setup on this machine",
        ));
    }
    Ok(root)
}
pub fn setup() -> io::Result<()> {
    #[cfg(target_os = "linux")]
    if !Path::new("/usr/bin/xvfb-run").is_file() || !Path::new("/usr/bin/xauth").is_file() {
        return Err(io::Error::other("Install xvfb and xauth before setting up Browser Lab"));
    }
    let root = directory()?;
    fs::create_dir_all(root.join("src"))?;
    fs::set_permissions(&root, fs::Permissions::from_mode(0o700))?;
    for (name, bytes) in [
        (
            "package.json",
            include_bytes!("../packages/hey-browser-lab/package.json").as_slice(),
        ),
        (
            "bun.lock",
            include_bytes!("../packages/hey-browser-lab/bun.lock").as_slice(),
        ),
        (
            "src/main.ts",
            include_bytes!("../packages/hey-browser-lab/src/main.ts").as_slice(),
        ),
        (
            "src/server.ts",
            include_bytes!("../packages/hey-browser-lab/src/server.ts").as_slice(),
        ),
        (
            "src/backend.ts",
            include_bytes!("../packages/hey-browser-lab/src/backend.ts").as_slice(),
        ),
        (
            "src/protocol.ts",
            include_bytes!("../packages/hey-browser-lab/src/protocol.ts").as_slice(),
        ),
        (
            "src/doctor.ts",
            include_bytes!("../packages/hey-browser-lab/src/doctor.ts").as_slice(),
        ),
    ] {
        private(&root.join(name), bytes)?;
    }
    if !root.join("token").exists() {
        let token = format!(
            "{}{}",
            crate::issues::worker::random_id().map_err(io::Error::other)?,
            crate::issues::worker::random_id().map_err(io::Error::other)?
        );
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
pub(crate) fn configure(home: &Path, state: &Path, binary: &Path, enabled: bool) -> io::Result<()> {
    let root = state.join("browser-lab");
    let marker = root.join("enabled");
    if !enabled && !marker.exists() {
        return Ok(());
    }
    if enabled {
        if !root
            .join("node_modules/playwright-core/package.json")
            .is_file()
        {
            return Err(io::Error::other(
                "Run hey-boss browser-lab setup on this machine before enabling browser in fleet.yaml",
            ));
        }
        #[cfg(target_os = "macos")]
        if marker.exists() {
            return Ok(());
        }
    }
    #[cfg(target_os = "linux")]
    {
        let unit = home.join(".config/systemd/user/hey-browser-lab.service");
        if enabled {
            if !Path::new("/usr/bin/xvfb-run").is_file() || !Path::new("/usr/bin/xauth").is_file() {
                return Err(io::Error::other("Install xvfb and xauth before enabling Browser Lab"));
            }
            fs::create_dir_all(unit.parent().unwrap())?;
            let binary = binary
                .to_string_lossy()
                .replace('\\', "\\\\")
                .replace('"', "\\\"")
                .replace('%', "%%");
            let scratch = root.join("scratch").to_string_lossy().replace('\\', "\\\\").replace('"', "\\\"").replace('%', "%%");
            let contents = format!("[Unit]\nDescription=Hey Boss Browser Lab\n[Service]\nEnvironment=\"TMPDIR={scratch}\"\nExecStart=/usr/bin/xvfb-run --auto-servernum \"{binary}\" browser-lab serve\nRestart=on-failure\nRestartSec=3\nKillMode=control-group\n[Install]\nWantedBy=default.target\n");
            if marker.exists() && fs::read_to_string(&unit).ok().as_deref() == Some(contents.as_str()) {
                return Ok(());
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
            checked(user_bus::command("systemctl").args(["--user", "restart", "hey-browser-lab.service"]))?;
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
            private(&unit, format!("<?xml version=\"1.0\"?><plist version=\"1.0\"><dict><key>Label</key><string>local.hey-browser-lab</string><key>ProgramArguments</key><array><string>{}</string><string>browser-lab</string><string>serve</string></array><key>RunAtLoad</key><true/><key>KeepAlive</key><true/><key>ThrottleInterval</key><integer>3</integer><key>StandardOutPath</key><string>{}</string><key>StandardErrorPath</key><string>{}</string></dict></plist>\n",xml(binary),xml(&root.join("service.log")),xml(&root.join("service.log"))).as_bytes())?;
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
pub(crate) fn request(state: &Path, request: &Value) -> io::Result<Value> {
    let path = request["path"].as_str().unwrap_or("");
    if !valid_path(path) {
        return Err(io::Error::other("Invalid Browser Lab route"));
    }
    let method = request["method"].as_str().unwrap_or("GET");
    if !["GET", "POST", "DELETE"].contains(&method) {
        return Err(io::Error::other("Invalid Browser Lab method"));
    }
    let (url, token) = credentials(&state.join("browser-lab"))?;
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
        Action::Refresh => { refresh()?; return Ok(()); }
        Action::Setup => { setup()?; return Ok(()); }
        Action::Serve => {
            let root = runtime()?;
            let lock = fs::OpenOptions::new().create(true).truncate(false).read(true).write(true).mode(0o600).open(root.join("service.lock"))?;
            use std::os::fd::AsRawFd;
            if unsafe {libc::flock(lock.as_raw_fd(),libc::LOCK_EX|libc::LOCK_NB)} != 0 { return Err(io::Error::other("Browser Lab is already running")); }
            let mut child = Command::new(bun()?).current_dir(&root).env("HEY_BROWSER_LAB_BUILD",source_id()).env("TMPDIR",root.join("scratch")).arg("src/main.ts").spawn()?;
            let pid = child.id();
            ctrlc::set_handler(move || { unsafe {libc::kill(pid as i32,libc::SIGTERM);} }).map_err(io::Error::other)?;
            if !child.wait()?.success() { return Err(io::Error::other("Browser Lab stopped unexpectedly")); }
            return Ok(());
        }
        Action::Doctor => {
            let root=runtime()?;
            checked(Command::new(bun()?).current_dir(&root).env("TMPDIR",root.join("scratch")).arg("src/doctor.ts"))?;
            return Ok(());
        }
        Action::Connect {session} => {
            let root=runtime()?;
            let result=request(root.parent().unwrap(),&json!({"path":format!("/sessions/{session}/automation")}))?;
            if result["status"] != 200 { return Err(io::Error::other(result["body"].to_string())); }
            let (_,token)=credentials(&root)?;
            let mut result=result["body"].clone();
            result["headers"]=json!({"Authorization":format!("Bearer {token}")});
            result
        }
        Action::Sessions => crate::fleet::call(&json!({"kind":"browser","action":"list"})).map_err(io::Error::other)?,
        Action::Open {host,engine,profile} => crate::fleet::call(&json!({"kind":"browser","host":host,"method":"POST","path":"/sessions","body":{"engine":engine,"profile":profile}})).map_err(io::Error::other)?,
        Action::Close {host,session} => crate::fleet::call(&json!({"kind":"browser","host":host,"method":"DELETE","path":format!("/sessions/{session}")})).map_err(io::Error::other)?,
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

fn source_id() -> String {
    use sha2::{Digest, Sha256};
    let mut hash = Sha256::new();
    for bytes in [
        include_bytes!("../packages/hey-browser-lab/package.json").as_slice(),
        include_bytes!("../packages/hey-browser-lab/src/main.ts").as_slice(),
        include_bytes!("../packages/hey-browser-lab/src/server.ts").as_slice(),
        include_bytes!("../packages/hey-browser-lab/src/backend.ts").as_slice(),
        include_bytes!("../packages/hey-browser-lab/src/protocol.ts").as_slice(),
        include_bytes!("../packages/hey-browser-lab/src/doctor.ts").as_slice(),
    ] {
        hash.update(bytes);
    }
    format!("{:x}", hash.finalize())
}
fn refresh() -> io::Result<()> {
    let root = directory()?;
    if !root.join("enabled").exists() {
        return Ok(());
    }
    let state = root.parent().unwrap();
    if request(state, &json!({"path":"/health"})).is_ok_and(|v| v["body"]["build"] == source_id()) {
        return Ok(());
    }
    setup()?;
    #[cfg(target_os = "linux")]
    {
        let home = PathBuf::from(std::env::var_os("HOME").ok_or_else(|| io::Error::other("HOME is missing"))?);
        configure(&home, state, &std::env::current_exe()?, true)?;
        checked(user_bus::command("systemctl").args(["--user", "restart", "hey-browser-lab.service"]))?;
    }
    #[cfg(target_os = "macos")]
    checked(Command::new("launchctl").args([
        "kickstart",
        "-k",
        &format!("gui/{}/local.hey-browser-lab", unsafe { libc::getuid() }),
    ]))?;
    for _ in 0..30 {
        if request(state, &json!({"path":"/health"}))
            .is_ok_and(|v| v["body"]["build"] == source_id())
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
        let root = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join(format!(
            ".build/browser-relay-{}",
            crate::issues::worker::random_id().unwrap()
        ));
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
            &root,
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
