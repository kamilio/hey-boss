//! Embedded web UI. Loopback listener, optional private HTTPS proxy, shared SQLite.
use super::{Actor, Error, Operation, Project, Request, Result, Store, identity};
use serde::Deserialize;
use serde_json::{Value, json};
use std::io::{Read, Write};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;
use tiny_http::{Header, Method, Response, Server, StatusCode};

#[path = "web/code_reviews.rs"]
mod code_reviews;
mod lan;
#[cfg(test)]
mod listener_tests;
#[path = "web/pages.rs"]
mod pages;
#[path = "web/viewer.rs"]
mod viewer;
mod local_http;
#[path = "web/browser.rs"]
mod browser;

fn parse_query(url: &str) -> Result<std::collections::HashMap<String, String>> {
    fn decode(input: &str) -> Result<String> {
        let mut bytes = Vec::new();
        let mut chars = input.bytes();
        while let Some(byte) = chars.next() {
            bytes.push(match byte {
                b'+' => b' ',
                b'%' => {
                    let a = chars.next().and_then(|c| (c as char).to_digit(16));
                    let b = chars.next().and_then(|c| (c as char).to_digit(16));
                    match (a, b) {
                        (Some(a), Some(b)) => (a * 16 + b) as u8,
                        _ => return Err(Error::invalid("Invalid query encoding")),
                    }
                }
                other => other,
            });
        }
        String::from_utf8(bytes).map_err(|_| Error::invalid("Invalid query encoding"))
    }
    url.split_once('?')
        .map(|(_, query)| {
            query
                .split('&')
                .map(|part| {
                    let (key, value) = part.split_once('=').unwrap_or((part, ""));
                    Ok((decode(key)?, decode(value)?))
                })
                .collect()
        })
        .unwrap_or_else(|| Ok(std::collections::HashMap::new()))
}

pub struct Config {
    pub port: u16,
    pub mobile_origin: Option<String>,
    pub allow_public_ip: Option<std::net::Ipv4Addr>,
    pub discover: bool,
    pub project: Option<String>,
    pub actor: Option<String>,
    pub host: Option<String>,
    pub json: bool,
}
enum Backend {
    Local(std::path::PathBuf),
    Remote(String),
}
struct App {
    backend: Backend,
    project: Project,
    actor: Actor,
    token: String,
    authority: String,
    local_ports: Vec<u16>,
    mobile_origin: Option<String>,
    lan: lan::Guard,
}
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Action {
    project: String,
    operation: Operation,
    request_id: Option<String>,
    #[serde(default)]
    host: Option<String>,
}
impl App {
    fn execute(
        &self,
        project: Option<String>,
        operation: Operation,
        request_id: Option<String>,
    ) -> Result<Value> {
        self.execute_at(project, operation, request_id, None)
    }
    fn execute_at(
        &self,
        project: Option<String>,
        operation: Operation,
        request_id: Option<String>,
        host: Option<&str>,
    ) -> Result<Value> {
        let request = Request {
            version: 1,
            project: self.project.clone(),
            project_override: project,
            actor: Some(self.actor.clone()),
            operation,
            request_id,
        };
        if let Some(host) = host {
            if !crate::health::remote::valid_host(host) {
                return Err(Error::invalid("Invalid SSH host"));
            }
            return super::remote::call(host, &request);
        }
        match &self.backend {
            Backend::Local(path) => Store::open(path)?.execute(&request),
            Backend::Remote(host) => super::remote::call(host, &request),
        }
    }
}

// launchd starts in $HOME; that directory must not displace registered work.
fn initial_project(resolved: &Value, explicit: bool) -> Result<Project> {
    let detected: Project = serde_json::from_value(resolved["project"].clone())?;
    if !explicit && identity::is_home_project(&detected) {
        // Projects are already ordered by recent activity. Reuse the startup
        // response instead of adding a database read to bootstrap or requests.
        if let Some(project) = resolved["projects"]
            .as_array()
            .into_iter()
            .flatten()
            .filter(|p| p["hidden_at"].is_null())
            .filter_map(|p| {
                Some(Project {
                    id: p["id"].as_str()?.into(),
                    name: p["name"].as_str()?.into(),
                })
            })
            .find(|p| !identity::is_home_project(p))
        {
            return Ok(project);
        }
    }
    Ok(detected)
}

pub fn serve(config: Config) -> Result<()> {
    crate::database::foreground_requests()?;
    if config
        .allow_public_ip
        .is_some_and(|ip| lan::parse_public_ip(&ip.to_string()).is_none())
    {
        return Err(Error::invalid("Expected a public IPv4 address"));
    }
    if config.allow_public_ip.is_some() && config.mobile_origin.is_some() {
        return Err(Error::invalid(
            "Public-IP LAN access cannot be combined with a proxy origin",
        ));
    }

    let _database_owner = if config.host.is_none() {
        Some(crate::database::Owner::host(&super::database_path()?)?)
    } else {
        None
    };
    use std::os::unix::process::CommandExt;
    let mobile_origin = config
        .mobile_origin
        .map(validate_mobile_origin)
        .transpose()?;
    let executable = std::env::current_exe()?.canonicalize()?;
    let original_executable = super::worker::executable_identity(&executable);
    let cwd = std::env::current_dir()?.canonicalize()?;
    let machine = identity::machine()?;
    let project = identity::project(&cwd, &machine)?;
    // The web app always belongs to Boss, regardless of the launching session.
    let actor = Actor {
        id: "human:boss".into(),
        kind: "human".into(),
        session_id: None,
        machine,
        host: identity::host(),
        pid: None,
        process_start: None,
        cwd,
        source: "web interface".into(),
        invocation: None,
        creation_run: None,
        model: None,
    };
    let backend = match config.host {
        Some(host) => {
            if !crate::health::remote::valid_host(&host) {
                return Err(Error::invalid("Invalid SSH host"));
            }
            Backend::Remote(host)
        }
        None => {
            let path = super::database_path()?;
            Store::open(&path)?;
            Backend::Local(path)
        }
    };
    let bind = if config.allow_public_ip.is_none() {
        "127.0.0.1"
    } else {
        "0.0.0.0"
    };
    let server =
        Server::http((bind, config.port)).map_err(|e| Error::new("io_error", e.to_string()))?;
    let authority = format!("127.0.0.1:{}", server.server_addr().to_ip().unwrap().port());
    let mut servers = vec![server];
    // Custom and ephemeral ports deliberately remain a single isolated service.
    let (socket_activated, local_http_error) = if config.port == 4781 {
        add_local_http(&mut servers, local_http::port_80())
    } else {
        (false, None)
    };
    let local_ports = servers
        .iter()
        .map(|server| server.server_addr().to_ip().unwrap().port())
        .collect::<Vec<_>>();
    let local_url = local_ports.contains(&80).then_some("http://hey-boss.test/");
    let mut secret = [0_u8; 32];
    std::fs::File::open("/dev/urandom")?.read_exact(&mut secret)?;
    let mut app = App {
        backend,
        project,
        actor,
        token: secret.iter().map(|b| format!("{b:02x}")).collect(),
        authority,
        local_ports,
        mobile_origin,
        lan: lan::Guard::start(config.allow_public_ip),
    };
    let explicit_project = config.project.is_some();
    let resolved = app.execute(
        config.project,
        Operation::Projects {
            include_hidden: true,
        },
        None,
    )?;
    app.project = initial_project(&resolved, explicit_project)?;
    let base_url = local_url
        .map(str::to_owned)
        .unwrap_or_else(|| format!("http://{}/", app.authority));
    let url = base_url;
    let lan_url = config
        .allow_public_ip
        .and_then(|_| lan::current())
        .map(|network| format!("http://{}:{}/", network.address, app.local_ports[0]));
    if config.allow_public_ip.is_some() {
        eprintln!(
            "LAN access awaits a matching background public-IP check (no Location permission required)."
        );
        if let Some(url) = &lan_url {
            eprintln!("LAN · {url}");
        }
    }
    if config.json {
        println!(
            "{}",
            json!({"ok":true,"url":url,"local_url":local_url,"local_http_error":local_http_error,"mobile_url":app.mobile_origin,"lan_url":lan_url,"project":app.project,"actor":app.actor.id})
        );
    } else {
        println!("Hey Boss Issues · {url}\nPress Ctrl+C to stop.");
        if let Some(origin) = &app.mobile_origin {
            println!("Mobile · {origin}/ (requires private Tailscale Serve)");
        }
        if let Some(url) = local_url {
            println!("Local · {url} (requires a 127.0.0.1 hey-boss.test hosts entry)");
        }
    }
    std::io::stdout().flush()?;
    let app = Arc::new(app);
    let stop = Arc::new(AtomicBool::new(false));
    let reload = Arc::new(AtomicBool::new(false));
    super::worker::install_signals_for_upgrade(stop.clone(), Some(reload.clone()))?;
    {
        let stop = stop.clone();
        let reload = reload.clone();
        let executable = executable.clone();
        std::thread::spawn(move || {
            while !stop.load(Ordering::Relaxed) {
                if super::worker::executable_identity(&executable)
                    .is_some_and(|current| Some(current) != original_executable)
                {
                    reload.store(true, Ordering::Relaxed);
                    if stop
                        .compare_exchange(false, true, Ordering::Relaxed, Ordering::Relaxed)
                        .is_err()
                    {
                        reload.store(false, Ordering::Relaxed);
                    }
                    break;
                }
                std::thread::sleep(Duration::from_millis(250));
            }
        });
    }
    if config.discover && matches!(app.backend, Backend::Local(_)) {
        let app = Arc::clone(&app);
        let stop = stop.clone();
        std::thread::spawn(move || {
            while !stop.load(Ordering::Relaxed) {
                // Process/Git inspection happens outside the database lock so the UI
                // stays responsive while projects are discovered.
                let projects =
                    super::discovery::projects(&crate::agents::scan(), &app.actor.machine);
                if let Backend::Local(path) = &app.backend {
                    let result = Store::open(path).and_then(|mut store| {
                        store.discover_projects(&projects)?;
                        super::worker::recover(&mut store, &app.actor.machine)?;
                        Ok(())
                    });
                    if let Err(error) = result {
                        eprintln!("Project discovery: {error}");
                    }
                }
                std::thread::sleep(std::time::Duration::from_secs(15));
            }
        });
    }
    serve_requests(&servers, &app, &stop);
    if reload.load(Ordering::Relaxed) {
        // launchd retains the privileged socket. Exit normally so KeepAlive starts
        // a new process that can activate it again (activation is once per process).
        if socket_activated {
            return Ok(());
        }
        let port = servers[0].server_addr().to_ip().unwrap().port().to_string();
        let mut args: Vec<_> = std::env::args_os().skip(1).collect();
        for index in 0..args.len().saturating_sub(1) {
            if args[index] == "--port" && args[index + 1] == "0" {
                args[index + 1] = port.clone().into();
            }
        }
        for arg in &mut args {
            if arg == "--port=0" {
                *arg = format!("--port={port}").into();
            }
        }
        drop(servers);
        drop(app);
        return Err(std::process::Command::new(executable)
            .args(args)
            .exec()
            .into());
    }
    Ok(())
}

fn add_local_http(
    servers: &mut Vec<Server>,
    listener: std::io::Result<(std::net::TcpListener, bool)>,
) -> (bool, Option<String>) {
    match listener.and_then(|(listener, activated)| {
        Server::from_listener(listener, None)
            .map(|server| (server, activated))
            .map_err(std::io::Error::other)
    }) {
        Ok((server, activated)) => {
            servers.push(server);
            (activated, None)
        }
        Err(error) => {
            let message = format!(
                "Port 80 unavailable: {error}. Port 4781 remains available. For macOS administrator setup, see docs/local-http.md; do not run Hey Boss as root."
            );
            eprintln!("{message}");
            (false, Some(message))
        }
    }
}

fn serve_requests(servers: &[Server], app: &Arc<App>, stop: &Arc<AtomicBool>) {
    std::thread::scope(|scope| {
        for server in servers {
            for _ in 0..16 {
                scope.spawn(move || {
                while !stop.load(Ordering::Relaxed) {
                    match server.recv_timeout(Duration::from_millis(250)) {
                        Ok(Some(request))
                            if request.url().split('?').next() == Some("/api/fleet/events") =>
                        {
                            let app = Arc::clone(app);
                            let stop = Arc::clone(stop);
                            std::thread::spawn(move || {
                                if request.method() != &Method::Get || !allowed(&request, &app, false) {
                                    let _ = request.respond(Response::empty(403));
                                    return;
                                }
                                match crate::fleet::subscribe() {
                                    Ok(mut stream) => {
                                        let peer = request.remote_addr().map(|p| p.ip());
                                        let host = header(&request, "host").map(str::to_owned);
                                        let origin = header(&request, "origin").map(str::to_owned);
                                        let site = header(&request, "sec-fetch-site").map(str::to_owned);
                                        let mut output = request.into_writer();

                                        if output.write_all(b"HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-cache\r\nConnection: close\r\n\r\n").and_then(|_| output.flush()).is_err() { return; }
                                        let mut bytes = [0u8; 8192];
                                        while !stop.load(Ordering::Relaxed) {
                                            match stream.read(&mut bytes) {
                                                Ok(0) | Err(_) => break,
                                                Ok(n) => {
                                                    if let Some(peer) = peer.filter(|p| !p.is_loopback()) {
                                                        if !lan_allowed(peer, host.as_deref(), origin.as_deref(), site.as_deref(), &app, app.lan.network()) { break; }
                                                    }
                                                    if output.write_all(&bytes[..n]).and_then(|_| output.flush()).is_err() { break; }
                                                }

                                            }
                                        }
                                    }
                                    Err(_) => {
                                        let _ = request.respond(Response::empty(503));
                                    }
                                }
                            });
                        }
                        Ok(Some(request)) => respond(request, app),
                        Ok(None) => {}
                        Err(_) => break,
                    }
                }
            });
            }
        }
    });
}

fn header<'a>(request: &'a tiny_http::Request, name: &str) -> Option<&'a str> {
    request
        .headers()
        .iter()
        .find(|h| h.field.to_string().eq_ignore_ascii_case(name))
        .map(|h| h.value.as_str())
}
// This is an explicit trusted proxy origin, never an arbitrary forwarded header.
// Tailscale provides authentication/TLS; this server stays on IPv4 loopback.
fn validate_mobile_origin(origin: String) -> Result<String> {
    let invalid = || {
        Error::invalid(
            "Mobile origin must be an HTTPS Tailscale hostname (https://machine.tailnet.ts.net[:port]), without a path",
        )
    };
    let authority = origin.strip_prefix("https://").ok_or_else(invalid)?;
    let hostname = if let Some((hostname, port)) = authority.split_once(':') {
        if !port.bytes().all(|b| b.is_ascii_digit()) {
            return Err(invalid());
        }
        port.parse::<u16>()
            .ok()
            .filter(|port| *port != 0)
            .ok_or_else(invalid)?;
        if port == "443" || port.starts_with('0') {
            return Err(invalid());
        }
        hostname
    } else {
        authority
    };
    let labels: Vec<_> = hostname.split('.').collect();
    if hostname.len() > 253
        || labels.len() < 4
        || !hostname.ends_with(".ts.net")
        || labels.iter().any(|label| {
            label.is_empty()
                || label.len() > 63
                || label.starts_with('-')
                || label.ends_with('-')
                || !label
                    .bytes()
                    .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-')
        })
    {
        return Err(invalid());
    }
    Ok(origin)
}
fn allowed(request: &tiny_http::Request, app: &App, content: bool) -> bool {
    let Some(peer) = request.remote_addr() else {
        return false;
    };
    let forwarded = request.headers().iter().any(|h| {
        let name = h.field.as_str().as_str();
        name.eq_ignore_ascii_case("forwarded")
            || name.to_ascii_lowercase().starts_with("x-forwarded-")
    });
    // Only the existing, explicitly configured loopback Tailscale proxy may forward.
    let private_proxy = peer.ip().is_loopback()
        && app
            .mobile_origin
            .as_deref()
            .is_some_and(|origin| header(request, "host") == origin.strip_prefix("https://"));
    if forwarded && !private_proxy {
        return false;
    }
    if !peer.ip().is_loopback() {
        return lan_allowed(
            peer.ip(),
            header(request, "host"),
            if content { None } else { header(request, "origin") },
            if content { None } else { header(request, "sec-fetch-site") },
            app,
            app.lan.network(),
        );
    }

    same_origin(
        header(request, "host"),
        if content { None } else { header(request, "origin") },
        if content { None } else { header(request, "sec-fetch-site") },
        &app.local_ports,
        app.mobile_origin.as_deref(),
    )
}

fn lan_allowed(
    peer: std::net::IpAddr,
    host: Option<&str>,
    origin: Option<&str>,
    site: Option<&str>,
    app: &App,
    network: Option<lan::Network>,
) -> bool {
    let (std::net::IpAddr::V4(peer), Some(network)) = (peer, network) else {
        return false;
    };
    if !network.permits(peer) || site.is_some_and(|s| !["same-origin", "none"].contains(&s)) {
        return false;
    }
    // Exact IP authorities prevent DNS rebinding and restrict LAN to the primary port.
    let port = app.local_ports[0];
    let expected = if port == 80 {
        network.address.to_string()
    } else {
        format!("{}:{port}", network.address)
    };
    host == Some(expected.as_str())
        && origin.is_none_or(|origin| origin == format!("http://{expected}"))
}

fn same_origin(
    host: Option<&str>,
    origin: Option<&str>,
    site: Option<&str>,
    ports: &[u16],
    mobile_origin: Option<&str>,
) -> bool {
    if site.is_some_and(|site| !["same-origin", "none"].contains(&site)) {
        return false;
    }
    if let Some(authority) = host.and_then(|host| local_http::authority(host, ports)) {
        return origin.is_none_or(|origin| {
            origin
                .strip_prefix("http://")
                .and_then(|host| local_http::authority(host, ports))
                .as_deref()
                == Some(&authority)
        });
    }
    // The explicit private HTTPS proxy policy stays independent of local HTTP.
    let expected_origin = match host {
        Some(host)
            if mobile_origin
                .is_some_and(|origin| origin.strip_prefix("https://") == Some(host)) =>
        {
            mobile_origin.unwrap()
        }
        _ => return false,
    };
    if origin.is_some_and(|value| value != expected_origin) {
        return false;
    }
    true
}

fn respond(mut request: tiny_http::Request, app: &App) {
    if request.url().starts_with("/page-content/") { pages::respond(request, app); return; }
    let start = std::time::Instant::now();
    // Mermaid's sanitized SVG includes scoped styles. Only its document page
    // permits those styles; script execution remains restricted to local assets.
    let artifact_page = matches!(request.url().split('?').next(), Some("/artifacts" | "/viewer"));
    let html_preview = request.url().split('?').next() == Some("/html-preview");
    let review_page = matches!(request.url().split('?').next(), Some("/code-review" | "/commit-review"));
    let reply = route(&mut request, app);
    let (status, kind, bytes) = match reply {
        Ok(value) => value,
        Err(error) => {
            let status = match error.code.as_str() {
                "forbidden" => 403,
                "not_found" => 404,
                "conflict"
                | "subtask_claim_conflict"
                | "fleet_reserved"
                | "project_paused"
                | "fleet_allocation_missing"
                | "fleet_allocation_expired" => 409,
                "invalid_input" | "identity_unavailable" | "project_not_initialized" => 400,
                _ => 503,
            };
            (
                status,
                "application/json; charset=utf-8",
                serde_json::to_vec(&json!({"ok":false,"error":error})).unwrap(),
            )
        }
    };
    let mut response = Response::from_data(bytes).with_status_code(StatusCode(status));
    for (name, value) in [
        ("Content-Type", kind),
        ("Connection", "close"),
        ("Cache-Control", "no-store"),
        ("X-Content-Type-Options", "nosniff"),
        ("Referrer-Policy", "no-referrer"),
        (
            "X-Frame-Options",
            if html_preview || review_page { "SAMEORIGIN" } else { "DENY" },
        ),
        (
            "Content-Security-Policy",
            if html_preview {
                include_str!("web/html-preview.csp").trim()
            } else if review_page {
                "default-src 'none'; script-src 'self'; style-src 'self'; style-src-attr 'unsafe-inline'; connect-src 'self'; img-src 'self' data: blob:; font-src 'self'; frame-src 'self' https: http:; base-uri 'none'; form-action 'none'; frame-ancestors 'self'"
            } else if artifact_page {
                "default-src 'none'; script-src 'self'; style-src 'self' 'unsafe-inline'; connect-src 'self'; img-src 'self' data: blob: https: http:; font-src 'self'; frame-src 'self' https: http:; base-uri 'none'; form-action 'none'; frame-ancestors 'none'"
            } else {
                "default-src 'none'; script-src 'self'; style-src 'self'; style-src-attr 'unsafe-inline'; connect-src 'self'; img-src 'self' data: blob: https: http:; font-src 'self'; frame-src 'self' https: http:; base-uri 'none'; form-action 'none'; frame-ancestors 'none'"
            },
        ),
    ] {
        response.add_header(Header::from_bytes(name, value).unwrap());
    }
    response.add_header(
        Header::from_bytes(
            "Server-Timing",
            format!("app;dur={:.2}", start.elapsed().as_secs_f64() * 1000.0),
        )
        .unwrap(),
    );
    let _ = request.respond(response);
}
fn route(request: &mut tiny_http::Request, app: &App) -> Result<(u16, &'static str, Vec<u8>)> {
    let path = request.url().split('?').next().unwrap_or("/").to_owned();
    // External links may open the reader shell; its data still requires same-origin requests.
    let artifact_navigation = request.method() == &Method::Get
        && matches!(path.as_str(), "/artifacts" | "/viewer")
        && header(request, "sec-fetch-mode") == Some("navigate")
        && header(request, "sec-fetch-dest") == Some("document");
    if !allowed(request, app, artifact_navigation) {
        return Err(Error::new(
            "forbidden",
            "This interface only accepts its configured same-origin requests",
        ));
    }
    if request.method() == &Method::Get && path == "/api/browser" {
        return json_response(browser::sessions()?);
    }
    if request.method() == &Method::Get && path == "/html-preview" {
        return Ok((
            200,
            "text/html; charset=utf-8",
            include_bytes!("web/html-preview.html").to_vec(),
        ));
    }
    if request.method() == &Method::Get && path == "/routes.js" {
        return Ok((
            200,
            "text/javascript; charset=utf-8",
            crate::routes::javascript().into_bytes(),
        ));
    }
    if request.method() == &Method::Get {
        if path == "/api/viewer" {
            return json_response(viewer::read(app, request.url())?);
        }
        if path == "/api/pages" { return json_response(pages::api(app, request.url())?); }
        if path == "/api/pages/providers" { return json_response(pages::providers()?); }
        if path == "/api/secrets" {
            let inventory = crate::secrets::open()
                .and_then(|mut store| store.inventory())
                .map_err(|e| Error::new("secrets_unavailable", e.to_string()))?;
            return json_response(serde_json::to_value(inventory)?);
        }
        if path == "/api/skills" {
            return json_response(crate::skill::manager::report()?);
        }
        if path == "/api/admin/catalog" {
            static CATALOG: std::sync::OnceLock<Value> = std::sync::OnceLock::new();
            if let Some(value) = CATALOG.get() {
                return json_response(value.clone());
            }
            let value = crate::admin::cli(&["admin", "catalog", "--json"], &Value::Null)?;
            let _ = CATALOG.set(value.clone());
            return json_response(value);
        }
        if path == "/llms.txt" {
            return Ok((
                200,
                "text/plain; charset=utf-8",
                crate::agent_guidance::GUIDE.as_bytes().to_vec(),
            ));
        }
        if path == "/agent-guide.js" {
            return Ok((
                200,
                "text/javascript; charset=utf-8",
                crate::agent_guidance::SCRIPT.as_bytes().to_vec(),
            ));
        }
        let asset: Option<(&str, &[u8])> = match path.as_str() {
            "/viewer" => Some(("text/html; charset=utf-8", include_bytes!("web/viewer.html"))),
            "/viewer.js" => Some(("text/javascript; charset=utf-8", include_bytes!("web/viewer.js"))),
            "/viewer.css" => Some(("text/css; charset=utf-8", include_bytes!("web/viewer.css"))),
            "/commit-review" => Some((
                "text/html; charset=utf-8",
                include_bytes!("web/commit-review.html"),
            )),
            "/commit-review.js" => Some((
                "text/javascript; charset=utf-8",
                include_bytes!("web/commit-review.js"),
            )),
            "/commit-review.css" => Some((
                "text/css; charset=utf-8",
                include_bytes!("web/commit-review.css"),
            )),
            "/git-review/diff.js" => Some((
                "text/javascript; charset=utf-8",
                include_bytes!("web/git-review/diff.js"),
            )),
            "/git-review/git-page.js" => Some((
                "text/javascript; charset=utf-8",
                include_bytes!("web/git-review/git-page.js"),
            )),
            "/git-review/git-comments.js" => Some((
                "text/javascript; charset=utf-8",
                include_bytes!("web/git-review/git-comments.js"),
            )),
            "/git-review/git-layout.js" => Some((
                "text/javascript; charset=utf-8",
                include_bytes!("web/git-review/git-layout.js"),
            )),
            "/git-review/git-files.js" => Some((
                "text/javascript; charset=utf-8",
                include_bytes!("web/git-review/git-files.js"),
            )),
            "/git-review/git-rows.js" => Some((
                "text/javascript; charset=utf-8",
                include_bytes!("web/git-review/git-rows.js"),
            )),
            "/git-review/git-activity.js" => Some((
                "text/javascript; charset=utf-8",
                include_bytes!("web/git-review/git-activity.js"),
            )),
            "/pages" => Some(("text/html; charset=utf-8", include_bytes!("web/pages.html"))),
            "/pages.js" => Some(("text/javascript; charset=utf-8", include_bytes!("web/pages.js"))),
            "/pages.css" => Some(("text/css; charset=utf-8", include_bytes!("web/pages.css"))),
            _ if path.starts_with("/pages/") => Some(("text/html; charset=utf-8", include_bytes!("web/page.html"))),
            "/browser" => Some(("text/html; charset=utf-8", include_bytes!("web/browser.html"))),
            "/browser.js" => Some(("text/javascript; charset=utf-8", include_bytes!("web/browser.js"))),
            "/browser.css" => Some(("text/css; charset=utf-8", include_bytes!("web/browser.css"))),
            "/secrets" => Some((
                "text/html; charset=utf-8",
                include_bytes!("web/secrets.html"),
            )),
            "/secrets.js" => Some((
                "text/javascript; charset=utf-8",
                include_bytes!("web/secrets.js"),
            )),
            "/secrets.css" => Some(("text/css; charset=utf-8", include_bytes!("web/secrets.css"))),
            "/prompts" => Some(("text/html; charset=utf-8", include_bytes!("web/prompts.html"))),
            "/prompts.js" => Some(("text/javascript; charset=utf-8", include_bytes!("web/prompts.js"))),
            "/skills" => Some((
                "text/html; charset=utf-8",
                include_bytes!("web/skills.html"),
            )),
            "/skills.js" => Some((
                "text/javascript; charset=utf-8",
                include_bytes!("web/skills.js"),
            )),
            "/skills.css" => Some(("text/css; charset=utf-8", include_bytes!("web/skills.css"))),
            "/admin" => Some(("text/html; charset=utf-8", crate::admin::HTML.as_bytes())),
            "/admin.js" => Some((
                "text/javascript; charset=utf-8",
                crate::admin::SCRIPT.as_bytes(),
            )),
            "/admin.css" => Some(("text/css; charset=utf-8", crate::admin::STYLE.as_bytes())),
            "/" | "/issues" => Some(("text/html; charset=utf-8", include_bytes!("web/index.html"))),
            "/code-reviews" | "/code-review" => Some((
                "text/html; charset=utf-8",
                include_bytes!("web/code-reviews.html"),
            )),
            "/code-reviews.css" => Some(("text/css", include_bytes!("web/code-reviews.css"))),
            "/code-reviews.js" => Some((
                "application/javascript",
                include_bytes!("web/code-reviews.js"),
            )),
            "/shelf" => Some(("text/html; charset=utf-8", include_bytes!("web/shelf.html"))),
            "/shelf.js" => Some(("text/javascript; charset=utf-8", include_bytes!("web/shelf.js"))),
            "/shelf.css" => Some(("text/css; charset=utf-8", include_bytes!("web/shelf.css"))),
            "/merged-prs" => Some((
                "text/html; charset=utf-8",
                include_bytes!("web/merged-prs.html"),
            )),
            "/merged-prs.js" => Some((
                "text/javascript; charset=utf-8",
                include_bytes!("web/merged-prs.js"),
            )),
            "/merged-prs.css" => Some((
                "text/css; charset=utf-8",
                include_bytes!("web/merged-prs.css"),
            )),
            "/artifacts" => Some((
                "text/html; charset=utf-8",
                include_bytes!("web/artifacts.html"),
            )),
            "/artifact-editor.js" => Some((
                "application/javascript; charset=utf-8",
                include_bytes!("web/artifact-editor.js"),
            )),
            "/html-preview.js" => Some((
                "text/javascript; charset=utf-8",
                include_bytes!("web/html-preview.js"),
            )),
            "/html-preview.css" => Some((
                "text/css; charset=utf-8",
                include_bytes!("web/html-preview.css"),
            )),
            "/artifact-diagrams.js" => Some((
                "application/javascript; charset=utf-8",
                include_bytes!("web/artifact-diagrams.js"),
            )),
            "/circuits.js" => Some((
                "text/javascript; charset=utf-8",
                include_bytes!("../../assets/circuit-preview/circuits.js"),
            )),
            "/attachments.js" => Some((
                "text/javascript; charset=utf-8",
                include_bytes!("web/attachments.js"),
            )),
            "/attachments.css" => Some((
                "text/css; charset=utf-8",
                include_bytes!("web/attachments.css"),
            )),
            "/artifacts.js" => Some((
                "text/javascript; charset=utf-8",
                include_bytes!("web/artifacts.js"),
            )),
            "/artifacts.css" => Some((
                "text/css; charset=utf-8",
                include_bytes!("web/artifacts.css"),
            )),
            "/jobs" | "/runs" => Some(("text/html; charset=utf-8", include_bytes!("web/jobs.html"))),
            "/jobs.js" => Some((
                "text/javascript; charset=utf-8",
                include_bytes!("web/jobs.js"),
            )),
            "/jobs.css" => Some(("text/css; charset=utf-8", include_bytes!("web/jobs.css"))),
            "/jobs-calendar.js" => Some((
                "text/javascript; charset=utf-8",
                include_bytes!("web/jobs-calendar.js"),
            )),
            "/agents" | "/agents/session" | "/workers" => {
                Some(("text/html; charset=utf-8", include_bytes!("web/fleet.html")))
            }
            "/fleet.css" => Some(("text/css; charset=utf-8", include_bytes!("web/fleet.css"))),
            "/fleet.js" => Some((
                "text/javascript; charset=utf-8",
                include_bytes!("web/fleet.js"),
            )),
            "/status.css" => Some(("text/css; charset=utf-8", include_bytes!("web/status.css"))),
            "/origin.css" => Some(("text/css; charset=utf-8", include_bytes!("web/origin.css"))),
            "/origin.js" => Some((
                "text/javascript; charset=utf-8",
                include_bytes!("web/origin.js"),
            )),
            "/status.js" => Some((
                "text/javascript; charset=utf-8",
                include_bytes!("web/status.js"),
            )),
            "/app.css" => Some(("text/css; charset=utf-8", include_bytes!("web/app.css"))),
            "/filters.css" => Some(("text/css; charset=utf-8", include_bytes!("web/filters.css"))),
            "/filters.js" => Some((
                "text/javascript; charset=utf-8",
                include_bytes!("web/filters.js"),
            )),
            "/project-settings.css" => Some((
                "text/css; charset=utf-8",
                include_bytes!("web/project-settings.css"),
            )),
            "/components.css" => Some((
                "text/css; charset=utf-8",
                include_bytes!("web/components.css"),
            )),
            "/pagination.css" => Some((
                "text/css; charset=utf-8",
                include_bytes!("web/pagination.css"),
            )),
            "/pagination.js" => Some((
                "text/javascript; charset=utf-8",
                include_bytes!("web/pagination.js"),
            )),
            "/components.js" => Some((
                "text/javascript; charset=utf-8",
                include_bytes!("web/components.js"),
            )),
            "/quick-issue.js" => Some((
                "text/javascript; charset=utf-8",
                include_bytes!("web/quick-issue.js"),
            )),
            "/app.js" => Some((
                "text/javascript; charset=utf-8",
                include_bytes!("web/app.js"),
            )),
            "/review-preview.js" => Some(("text/javascript; charset=utf-8", include_bytes!("web/review-preview.js"))),
            "/assignments.js" => Some((
                "application/javascript; charset=utf-8",
                include_bytes!("web/assignments.js"),
            )),
            "/assignments.css" => Some((
                "text/css; charset=utf-8",
                include_bytes!("web/assignments.css"),
            )),
            "/inbox.js" => Some((
                "text/javascript; charset=utf-8",
                include_bytes!("web/inbox.js"),
            )),
            "/tags.js" => Some((
                "text/javascript; charset=utf-8",
                include_bytes!("web/tags.js"),
            )),
            "/blockers.js" => Some((
                "text/javascript; charset=utf-8",
                include_bytes!("web/blockers.js"),
            )),
            "/subtasks.js" => Some((
                "text/javascript; charset=utf-8",
                include_bytes!("web/subtasks.js"),
            )),
            "/issue-order.js" => Some((
                "text/javascript; charset=utf-8",
                include_bytes!("web/issue-order.js"),
            )),
            "/global-settings.js" => Some((
                "text/javascript; charset=utf-8",
                include_bytes!("web/global-settings.js"),
            )),
            "/file-explorer.js" => Some(("text/javascript; charset=utf-8", include_bytes!("web/file-explorer.js"))),
            "/file-explorer.css" => Some(("text/css; charset=utf-8", include_bytes!("web/file-explorer.css"))),
            "/project-settings.js" => Some((
                "text/javascript; charset=utf-8",
                include_bytes!("web/project-settings.js"),
            )),
            "/icon.png" => Some(("image/png", include_bytes!("web/icon.png"))),
            _ if path.starts_with("/diagram-assets/") => {
                let diagrams: &[(&str, &[u8])] = include!("web/diagram-assets.rs");
                diagrams
                    .iter()
                    .find(|(name, _)| *name == path)
                    .map(|(_, bytes)| ("application/javascript; charset=utf-8", *bytes))
            }
            _ => None,
        };
        if let Some((kind, data)) = asset {
            if matches!(
                path.as_str(),
                "/" | "/issues"
                    | "/workers"
                    | "/agents"
                    | "/agents/session"
                    | "/code-reviews"
                    | "/code-review"
                    | "/merged-prs"
                    | "/shelf"
                    | "/jobs"
                    | "/runs"
                    | "/artifacts"
                    | "/prompts"
                    | "/skills"
                    | "/browser"
                    | "/secrets"
                    | "/pages"
                    | "/admin"
            ) {
                let issues = matches!(path.as_str(), "/" | "/issues");
                let shell = include_str!("web/app-shell.html")
                    .replace("<!--browser-current-->", if path == "/browser" { " aria-current=\"page\"" } else { "" })
                    .replace("<!--prompts-current-->", if path == "/prompts" { " aria-current=\"page\"" } else { "" })
                    .replace("<!--pages-current-->", if path == "/pages" { " aria-current=\"page\"" } else { "" })
                    .replace(
                        "<!--secrets-current-->",
                        if path == "/secrets" {
                            " aria-current=\"page\""
                        } else {
                            ""
                        },
                    )
                    .replace(
                        "<!--profile-->",
                        if issues {
                            include_str!("web/issue-profile.html")
                        } else {
                            ""
                        },
                    )
                    .replace(
                        "<!--project-action-->",
                        if issues {
                            include_str!("web/issue-project-action.html")
                        } else {
                            ""
                        },
                    )
                    .replace(
                        "<!--workers-current-->",
                        if matches!(path.as_str(), "/workers" | "/agents") {
                            " aria-current=\"page\""
                        } else {
                            ""
                        },
                    )
                    .replace(
                        "<!--artifacts-current-->",
                        if path == "/artifacts" {
                            " aria-current=\"page\""
                        } else {
                            ""
                        },
                    )
                    .replace(
                        "<!--skills-current-->",
                        if path == "/skills" {
                            " aria-current=\"page\""
                        } else {
                            ""
                        },
                    )
                    .replace(
                        "<!--admin-current-->",
                        if path == "/admin" {
                            " aria-current=\"page\""
                        } else {
                            ""
                        },
                    );
                let html = std::str::from_utf8(data)
                    .unwrap()
                    .replace("<!--app-shell-->", &shell);
                return Ok((
                    200,
                    kind,
                    crate::agent_guidance::decorate(&html).into_bytes(),
                ));
            }
            return Ok((200, kind, data.to_vec()));
        }
        if path == "/api/fleet/assignment" {
            let query = parse_query(request.url())?;
            return json_response(crate::agent_conversations::assignment(
                query.get("project").map(String::as_str).unwrap_or(""),
                query.get("issue").and_then(|n| n.parse().ok()).unwrap_or(0),
                query.get("agent").map(String::as_str).unwrap_or(""),
            )?);
        }
        if path == "/api/fleet/conversation" {
            let query = parse_query(request.url())?;
            let cursor = query
                .get("cursor")
                .map(|s| s.parse::<u64>())
                .transpose()
                .map_err(|_| Error::invalid("Invalid conversation cursor"))?
                .unwrap_or(0);
            let result = crate::agent_conversations::conversation(
                query.get("host").map(String::as_str).unwrap_or(""),
                query.get("run").map(String::as_str).unwrap_or(""),
                &crate::agent_conversations::Window {
                    cursor,
                    before: query
                        .get("before")
                        .map(|s| s.parse::<u64>())
                        .transpose()
                        .map_err(|_| Error::invalid("Invalid earlier-history cursor"))?,
                    latest: query.get("latest").is_some_and(|v| v == "1"),
                    at: query
                        .get("at")
                        .map(|s| s.parse::<u64>())
                        .transpose()
                        .map_err(|_| Error::invalid("Invalid invocation cursor"))?,
                },
            )?;
            return json_response(result);
        }
        if path == "/api/fleet/status" {
            return json_response(crate::agent_conversations::overview()?);
        }
        if path == "/api/fleet/configuration" {
            return json_response(crate::fleet::call(&json!({"kind":"configuration"}))?);
        }
        if path == "/api/bootstrap" {
            let mut result = app.execute(
                None,
                Operation::Projects {
                    include_hidden: true,
                },
                None,
            )?;
            result["backend_host"] = match &app.backend {
                Backend::Local(_) => Value::Null,
                Backend::Remote(host) => json!(host),
            };
            result["csrf"] = json!(app.token);
            result["actor"] = json!({"id":app.actor.id,"kind":app.actor.kind});
            return json_response(result);
        }
    }
    if request.method() == &Method::Post
        && [
            "/api/code-reviews/publish",
            "/api/code-reviews/diff",
            "/api/action",
            "/api/jobs/runtime",
            "/api/preview",
            "/api/inbox",
            "/api/fleet",
            "/api/fleet/chief",
            "/api/fleet/takeover",
            "/api/fleet/broadcast",
            "/api/fleet/configuration",
            "/api/admin/preview",
            "/api/skills",
            "/api/browser",
            "/api/pages/files",
            "/api/prompts/open",
            "/api/pages/delete",
            "/api/pages/share",
            "/api/pages/sync",
        ]
        .contains(&path.as_str())
    {
        if header(request, "x-hey-boss-csrf") != Some(app.token.as_str()) {
            return Err(Error::new(
                "forbidden",
                "Reload the page to reconnect to this server",
            ));
        }
        if !header(request, "content-type").is_some_and(|s| {
            s.split(';')
                .next()
                .is_some_and(|s| s.trim() == "application/json")
        }) {
            return Err(Error::invalid("Expected application/json"));
        }
        let mut bytes = Vec::new();
        request
            .as_reader()
            .take(super::WIRE_LIMIT as u64 + 1)
            .read_to_end(&mut bytes)?;
        if bytes.len() > super::WIRE_LIMIT {
            return Err(Error::invalid("Request exceeds 16 MiB"));
        }
        if path == "/api/browser" { return json_response(browser::request(&bytes)?); }
        if path == "/api/code-reviews/diff" {
            return json_response(code_reviews::diff(app, &bytes)?);
        }
        if path == "/api/code-reviews/publish" {
            return json_response(code_reviews::publish(app, &bytes)?);
        }
        if path == "/api/pages/files" { return json_response(pages::edit(app, &bytes)?); }
        if path == "/api/prompts/open" {
            #[derive(Deserialize)]
            #[serde(deny_unknown_fields)]
            struct Open {
                project: String,
                key: String,
            }
            let open: Open = serde_json::from_slice(&bytes)?;
            let Backend::Local(database) = &app.backend else {
                return Err(Error::invalid("Use the browser editor for remote projects."));
            };
            if !cfg!(target_os = "macos")
                || !request.remote_addr().is_some_and(|addr| addr.ip().is_loopback())
                || header(request, "host").and_then(|h| local_http::authority(h, &app.local_ports)).is_none()
            {
                return Err(Error::invalid("Open the native editor from the local Mac dashboard."));
            }
            let value = app.execute(Some(open.project), Operation::ProjectSettings, None)?;
            let project: Project = serde_json::from_value(value["project"].clone())?;
            let path = super::config_files::prompt_file(database, &project, &open.key)?;
            return json_response(crate::notices::execute(&crate::notices::Action::OpenArtifact {
                project: project.id,
                title: Some(format!("{} · {}.md", project.name, open.key)),
                file: Some(path.to_string_lossy().into_owned()),
                id: None,
                host: None,
                body: None,
                issue: None,
                skill_session: None,
            })?);
        }
        if path == "/api/pages/delete" { return json_response(pages::delete(app, &bytes)?); }
        if path == "/api/pages/share" { return json_response(pages::share(app, &bytes)?); }
        if path == "/api/pages/sync" { return json_response(pages::sync(app, &bytes)?); }
        if path == "/api/jobs/runtime" {
            return json_response(crate::jobs::web::runtime(serde_json::from_slice(&bytes)?)?);
        }
        if path == "/api/skills" {
            return json_response(crate::skill::manager::act(serde_json::from_slice(&bytes)?)?);
        }
        if path == "/api/admin/preview" {
            #[derive(Deserialize)]
            #[serde(deny_unknown_fields)]
            struct Preview {
                command: String,
                #[serde(default)]
                issue: Value,
            }
            if bytes.len() > 256 * 1024 {
                return Err(Error::invalid("Preview context exceeds 256 KiB"));
            }
            let input: Preview = serde_json::from_slice(&bytes)?;
            if input.command.len() > 200 {
                return Err(Error::invalid("Invalid command"));
            }
            static CAPTURE: std::sync::Mutex<()> = std::sync::Mutex::new(());
            let _guard = CAPTURE.try_lock().map_err(|_| {
                Error::new(
                    "preview_busy",
                    "Another preview is running. Try again shortly.",
                )
            })?;
            return json_response(crate::admin::cli(
                &["admin", "preview", &input.command, "--json", "--seed-stdin"],
                &json!({"issue":input.issue}),
            )?);
        }
        if path == "/api/fleet" {
            let value: Value = serde_json::from_slice(&bytes)?;
            if value["kind"] != "signal" {
                return Err(Error::invalid("Expected a worker signal"));
            }
            return json_response(crate::fleet::call(&value)?);
        }
        if path == "/api/fleet/chief" {
            let value: Value = serde_json::from_slice(&bytes)?;
            if !value.is_object() {
                return Err(Error::invalid("Expected a Chief request"));
            }
            return Err(Error::invalid("Chief has been retired; use Jobs"));
        }
        if path == "/api/fleet/configuration" {
            let mut value: Value = serde_json::from_slice(&bytes)?;
            if !value.is_object() {
                return Err(Error::invalid("Expected configuration object"));
            }
            value["kind"] = json!("configuration");
            return json_response(crate::fleet::call(&value)?);
        }
        if path == "/api/fleet/takeover" || path == "/api/fleet/broadcast" {
            let mut value: Value = serde_json::from_slice(&bytes)?;
            if !value.is_object() {
                return Err(Error::invalid("Expected an agent action object"));
            }
            value["kind"] = json!(if path.ends_with("/broadcast") {
                "broadcast"
            } else {
                "takeover"
            });
            return json_response(crate::fleet::call(&value)?);
        }
        if path == "/api/preview" {
            #[derive(Deserialize)]
            #[serde(deny_unknown_fields)]
            struct Preview {
                body: String,
            }
            let input: Preview = serde_json::from_slice(&bytes)?;
            if input.body.len() > super::BODY_LIMIT {
                return Err(Error::invalid("Markdown exceeds 1 MiB"));
            }
            return json_response(
                json!({"ok":true,"html":crate::markdown::render_fragment(&input.body)}),
            );
        }
        if path == "/api/inbox" {
            let mut action: crate::notices::Action = serde_json::from_slice(&bytes)?;
            if let crate::notices::Action::Link {
                issue: Some(reference),
                ..
            } = &mut action
            {
                reference.validate()?;
                let issue = app.execute_at(
                    Some(reference.project.clone()),
                    Operation::View {
                        number: reference.number,
                    },
                    None,
                    reference.host.as_deref(),
                )?;
                reference.project = issue["project"]["id"].as_str().unwrap().into();
            }
            return json_response(crate::notices::execute(&action)?);
        }
        let action: Action = serde_json::from_slice(&bytes)?;
        if matches!(action.operation, Operation::Status { .. }) {
            return Err(Error::new(
                "forbidden",
                "Issue status updates use the terminal workflow",
            ));
        }
        let code_review = matches!(&action.operation, Operation::CodeReview { .. });
        let commit_message = matches!(
            &action.operation,
            Operation::CommitReview {
                operation: super::commit_reviews::Operation::View
                    | super::commit_reviews::Operation::Message { .. },
                ..
            } | Operation::Shelf {
                operation: super::shelf::Operation::Open { .. },
            }
        );
        let mut result = app.execute_at(
            Some(action.project),
            action.operation,
            action.request_id,
            action.host.as_deref(),
        )?;
        if code_review && let Some(review) = result.get_mut("review") {
            if let Some(body) = review["body"].as_str() {
                review["body_html"] = json!(crate::markdown::render_fragment(body));
            }
            if let Some(comments) = review["comments"].as_array_mut() {
                for comment in comments {
                    if let Some(body) = comment["body"].as_str() {
                        comment["body_html"] = json!(crate::markdown::render_fragment(body));
                    }
                }
            }
        }
        if commit_message {
            let message = result["review"]["message"]
                .as_str()
                .or_else(|| result["message"].as_str())
                .unwrap_or_default();
            let body = message.split_once('\n').map_or("", |(_, body)| body);
            result["message_body_html"] = json!(crate::markdown::render_fragment(body));
        }
        if let Some(issue) = result.get_mut("issue")
            && let Some(body) = issue["body"].as_str()
        {
            issue["body_html"] = json!(crate::markdown::render_fragment(body));
        }
        if let Some(comments) = result["comments"].as_array_mut() {
            for comment in comments {
                if let Some(body) = comment["body"].as_str() {
                    comment["body_html"] = json!(crate::markdown::render_fragment(body));
                }
            }
        }
        json_response(result)
    } else {
        Err(Error::new("not_found", "Route not found"))
    }
}
fn json_response(value: Value) -> Result<(u16, &'static str, Vec<u8>)> {
    Ok((
        200,
        "application/json; charset=utf-8",
        serde_json::to_vec(&value)?,
    ))
}

#[cfg(test)]
mod tests {
    use super::validate_mobile_origin;

    #[test]
    fn mobile_origins_are_private_https_origins_without_url_components() {
        for origin in [
            "https://mac.example.ts.net",
            "https://dev-box.example.ts.net:8443",
        ] {
            assert_eq!(validate_mobile_origin(origin.into()).unwrap(), origin);
        }
        for origin in [
            "http://mac.example.ts.net",
            "https://example.com",
            "https://ts.net",
            "https://example.ts.net",
            "https://mac.example.ts.net/",
            "https://mac.example.ts.net/issues",
            "https://mac.example.ts.net?x=1",
            "https://mac.example.ts.net#fragment",
            "https://user@mac.example.ts.net",
            "https://mac.example.ts.net.evil.com",
            "https://mac..ts.net",
            "https://-mac.example.ts.net",
            "https://mac-.example.ts.net",
            "https://MAC.example.ts.net",
            "https://mac.example.ts.net:0",
            "https://mac.example.ts.net:65536",
            "https://mac.example.ts.net:+8443",
            "https://mac.example.ts.net:08443",
            "https://mac.example.ts.net:443",
            "https://mac.example.ts.net:8443:1",
            "https://mac.example.ts.net\r\n",
        ] {
            assert!(validate_mobile_origin(origin.into()).is_err(), "{origin:?}");
        }
    }
}
