use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::{
    fs,
    io::{self, Read, Write},
    net::Shutdown,
    os::unix::net::UnixStream,
    path::Path,
};
use tiny_http::{Header, Method, Request, Response, Server, SslConfig};

#[path = "conversation_web/diagnostics.rs"]
mod diagnostics;
#[path = "conversation_web/enrollment.rs"]
mod enrollment;
#[path = "conversation_web/pair_app.rs"]
mod pair_app;

const ASSETS: &[(&str, &str, &[u8])] = &[
    (
        "/media.js",
        "text/javascript",
        include_bytes!("conversation_web/media.js"),
    ),
    (
        "/media.css",
        "text/css",
        include_bytes!("conversation_web/media.css"),
    ),
    (
        "/circuits.js",
        "text/javascript",
        include_bytes!("../assets/circuit-preview/circuits.js"),
    ),
    ("/connection.json", "application/json", b"{}"),
    (
        "/transport.js",
        "text/javascript",
        include_bytes!("conversation_web/transport.js"),
    ),
    (
        "/tunnel/tunnel.js",
        "text/javascript",
        include_bytes!("../assets/conversation-tunnel/tunnel.js"),
    ),
    (
        "/tunnel/http.js",
        "text/javascript",
        include_bytes!("../assets/conversation-tunnel/http.js"),
    ),
    (
        "/tunnel/identity.js",
        "text/javascript",
        include_bytes!("../assets/conversation-tunnel/identity.js"),
    ),
    (
        "/tunnel/pkg/hey_tunnel.js",
        "text/javascript",
        include_bytes!("../assets/conversation-tunnel/pkg/hey_tunnel.js"),
    ),
    (
        "/tunnel/pkg/hey_tunnel_bg.wasm",
        "application/wasm",
        include_bytes!("../assets/conversation-tunnel/pkg/hey_tunnel_bg.wasm"),
    ),
    (
        "/tunnel/pkg/BoringTun-LICENSE",
        "text/plain",
        include_bytes!("../assets/conversation-tunnel/pkg/BoringTun-LICENSE"),
    ),
    (
        "/",
        "text/html; charset=utf-8",
        include_bytes!("conversation_web/index.html"),
    ),
    (
        "/app.js",
        "text/javascript",
        include_bytes!("conversation_web/app.js"),
    ),
    (
        "/sw.js",
        "text/javascript",
        include_bytes!("conversation_web/sw.js"),
    ),
    (
        "/mic.js",
        "text/javascript",
        include_bytes!("conversation_web/mic.js"),
    ),
    (
        "/components.css",
        "text/css",
        include_bytes!("issues/web/components.css"),
    ),
    (
        "/brand.png",
        "image/png",
        include_bytes!("issues/web/icon.png"),
    ),
    (
        "/app.css",
        "text/css",
        include_bytes!("conversation_web/app.css"),
    ),
    (
        "/manifest.webmanifest",
        "application/manifest+json",
        include_bytes!("conversation_web/manifest.webmanifest"),
    ),
    (
        "/icon.png",
        "image/png",
        include_bytes!("conversation_web/icon.png"),
    ),
];
struct Release {
    revision: String,
    manifest: Vec<u8>,
    worker: Vec<u8>,
    index: Vec<u8>,
    app: Vec<u8>,
}

impl Release {
    fn new(config: &[u8], website: bool) -> Self {
        let index = include_str!("conversation_web/index.html");
        let index = if website {
            index
                .replacen(
                    "<head>",
                    "<head><meta name=\"conversation-tunnel\" content=\"only\">",
                    1,
                )
                .replace(
                    "connect-src 'self' wss:",
                    "connect-src 'self' wss: https://*:8443",
                )
                .into_bytes()
        } else {
            index.as_bytes().to_vec()
        };
        let mut hash = Sha256::new();
        for (path, _, data) in ASSETS {
            hash.update(path.as_bytes());
            hash.update(if *path == "/" { index.as_slice() } else { data });
        }
        hash.update(config);
        let revision = format!("{:x}", hash.finalize());
        let assets: Vec<_> = ASSETS
            .iter()
            .map(|(path, _, _)| *path)
            .filter(|path| *path != "/sw.js")
            .collect();
        let worker = include_str!("conversation_web/sw.js")
            .replace("__REVISION__", &revision)
            .replace("__ASSETS__", &serde_json::to_string(&assets).unwrap())
            .into_bytes();
        let manifest = serde_json::to_vec(&json!({"revision":revision,"assets":assets})).unwrap();
        let app = format!(
            "{}\n/* Conversations-Revision: {revision} */\n",
            include_str!("conversation_web/app.js")
        )
        .into_bytes();
        Self {
            revision,
            manifest,
            worker,
            index,
            app,
        }
    }
}

fn export_site(directory: &Path) -> io::Result<()> {
    let release = Release::new(b"{}", true);
    fs::create_dir(directory)?;
    let result = (|| {
        for (path, _, data) in ASSETS {
            let name = if *path == "/" {
                "index.html"
            } else {
                &path[1..]
            };
            let destination = directory.join(name);
            fs::create_dir_all(destination.parent().unwrap())?;
            let data: &[u8] = match *path {
                "/" => &release.index,
                "/app.js" => &release.app,
                "/sw.js" => &release.worker,
                _ => data,
            };
            fs::write(destination, data)?;
        }
        fs::write(directory.join("release.json"), &release.manifest)
    })();
    if result.is_err() {
        let _ = fs::remove_dir_all(directory);
    }
    result
}

fn copy_to_clipboard(data: &[u8]) -> io::Result<()> {
    let mut child = std::process::Command::new("/usr/bin/pbcopy")
        .stdin(std::process::Stdio::piped())
        .spawn()?;
    let copied = child.stdin.take().unwrap().write_all(data);
    let status = child.wait()?;
    copied?;
    if !status.success() {
        return Err(io::Error::other("Could not copy to the clipboard"));
    }
    Ok(())
}

fn header(key: &str, value: &str) -> Header {
    Header::from_bytes(key, value).unwrap()
}
fn reply(
    req: Request,
    code: u16,
    mime: &str,
    data: Vec<u8>,
    cookie: Option<&str>,
    revision: Option<&str>,
) -> io::Result<()> {
    let mut response = Response::from_data(data)
        .with_status_code(code)
        .with_header(header("Content-Type", mime))
        .with_header(header("Cache-Control", "no-store"))
        .with_header(header("X-Content-Type-Options", "nosniff"))
        .with_header(header(
            "Content-Security-Policy",
            "default-src 'self'; script-src 'self' 'wasm-unsafe-eval'; connect-src 'self' wss:; img-src 'self' data: https: http:; frame-src 'self' https: http:; frame-ancestors 'none'; base-uri 'none'; form-action 'self'",
        ));
    if let Some(key) = cookie {
        response.add_header(header("Set-Cookie", &format!("__Host-conversations={key}; Secure; HttpOnly; SameSite=Strict; Path=/; Max-Age=31536000")));
    }
    if let Some(revision) = revision {
        response.add_header(header("X-Conversations-Revision", revision));
    }
    req.respond(response)
}
fn private_peer(ip: std::net::IpAddr) -> bool {
    match ip.to_canonical() {
        std::net::IpAddr::V4(ip) => ip.is_private() || ip.is_loopback() || ip.is_link_local(),
        std::net::IpAddr::V6(ip) => {
            ip.is_unique_local() || ip.is_loopback() || ip.is_unicast_link_local()
        }
    }
}

// A subscription must never occupy a request worker. Flush each notification
// explicitly; the normal chunk encoder buffers small writes until the next block.
fn watch(req: Request, mut stream: UnixStream) -> io::Result<()> {
    use std::sync::atomic::{AtomicUsize, Ordering};
    static ACTIVE: AtomicUsize = AtomicUsize::new(0);
    struct Slot;
    impl Drop for Slot {
        fn drop(&mut self) {
            ACTIVE.fetch_sub(1, Ordering::Relaxed);
        }
    }
    stream.set_read_timeout(Some(std::time::Duration::from_secs(45)))?;
    let count = ACTIVE.fetch_add(1, Ordering::Relaxed);
    let slot = Slot;
    if count >= 32 {
        return reply(req, 503, "text/plain", vec![], None, None);
    }
    std::thread::Builder::new().name("conversation-watch".into()).spawn(move || -> io::Result<()> {
        let _slot = slot;
        let mut out = req.into_writer();
        out.write_all(b"HTTP/1.1 200 OK\r\nContent-Type: application/x-ndjson\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\nTransfer-Encoding: chunked\r\n\r\n")?;
        let mut buf = [0;4096];
        loop {
            let n = stream.read(&mut buf)?;
            write!(out, "{n:x}\r\n")?;
            out.write_all(&buf[..n])?;
            out.write_all(b"\r\n")?;
            out.flush()?;
            if n == 0 { return Ok(()); }
        }
    })?;
    Ok(())
}

fn install_asset(url: &str) -> Option<(&str, &str, &'static str)> {
    let (revision, file) = url.strip_prefix("/install/")?.split_once('/')?;
    if revision.len() != 64
        || !revision
            .bytes()
            .all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase())
    {
        return None;
    }
    let (file, mime) = match file {
        "" | "index.html" => ("index.html", "text/html; charset=utf-8"),
        "style.css" => ("style.css", "text/css"),
        "icon.png" => ("icon.png", "image/png"),
        "manifest.plist" => ("manifest.plist", "text/xml"),
        "app.ipa" => ("app.ipa", "application/octet-stream"),
        _ => return None,
    };
    Some((revision, file, mime))
}

fn handle(
    mut req: Request,
    host: &str,
    key: &str,
    socket: &Path,
    enrollment: Option<&enrollment::Enrollment>,
    release: &Release,
) -> io::Result<()> {
    let field = |name: &'static str| {
        req.headers()
            .iter()
            .find(|h| h.field.equiv(name))
            .map(|h| h.value.as_str())
            .unwrap_or("")
    };
    if !field("Host").eq_ignore_ascii_case(host) {
        return reply(req, 403, "text/plain", vec![], None, None);
    }
    if req.url() == "/pair-app" && req.method() == &Method::Get {
        return pair_app::page(req);
    }
    if req.url() == "/exchange" && req.method() == &Method::Post {
        let Some(enrollment) = enrollment else {
            return reply(
                req,
                503,
                "text/plain",
                b"Configure the WireGuard router first.".to_vec(),
                None,
                None,
            );
        };
        return pair_app::exchange(req, host, enrollment, |key| enrollment.enroll_native(key));
    }
    if matches!(req.method(), Method::Get | Method::Head) {
        if let Some((revision, file, mime)) = install_asset(req.url()) {
            let path = socket
                .parent()
                .unwrap()
                .join("conversation-web/ios-install")
                .join(revision)
                .join(file);
            let file = match fs::File::open(path) {
                Ok(file) => file,
                Err(error) if error.kind() == io::ErrorKind::NotFound => {
                    return reply(req, 404, "text/plain", vec![], None, None);
                }
                Err(error) => return Err(error),
            };
            return req.respond(Response::from_file(file)
                .with_header(header("Content-Type", mime))
                .with_header(header("Cache-Control", "no-store"))
                .with_header(header("X-Content-Type-Options", "nosniff"))
                .with_header(header("Content-Security-Policy", "default-src 'none'; style-src 'self'; img-src 'self'; frame-ancestors 'none'; base-uri 'none'")));
        }
    }
    if req.method() == &Method::Get && req.url() == "/health" {
        return reply(
            req,
            200,
            "application/json",
            serde_json::to_vec(&json!({"local":true,"enrollment":enrollment.is_some()}))?,
            None,
            None,
        );
    }
    if req.method() == &Method::Get {
        if req.url() == "/release.json" {
            return reply(
                req,
                200,
                "application/json",
                release.manifest.clone(),
                None,
                None,
            );
        }
        if let Some((_, mime, data)) = ASSETS.iter().find(|(path, _, _)| *path == req.url()) {
            let data = match req.url() {
                "/sw.js" => release.worker.clone(),
                "/app.js" => release.app.clone(),
                "/" => release.index.clone(),
                _ => data.to_vec(),
            };
            let revision =
                matches!(req.url(), "/app.js" | "/sw.js").then_some(release.revision.as_str());
            return reply(req, 200, mime, data, None, revision);
        }
    }
    if req.method() != &Method::Post
        || !matches!(req.url(), "/pair" | "/api" | "/enroll" | "/diagnostics")
    {
        return reply(req, 404, "text/plain", vec![], None, None);
    }
    let pair = req.url() == "/pair";
    let local = field("Origin").eq_ignore_ascii_case(&format!("https://{host}"));
    let enroll = req.url() == "/enroll";
    let diagnostics = req.url() == "/diagnostics";
    let cookie = field("Cookie")
        .split(';')
        .find_map(|s| s.trim().strip_prefix("__Host-conversations="))
        .unwrap_or("")
        .to_owned();
    let paired = local && cookie == key;
    let bearer = field("Authorization")
        .strip_prefix("Bearer ")
        .unwrap_or("")
        .to_owned();
    let website = matches!(req.url(), "/api" | "/diagnostics" | "/enroll")
        && enrollment.is_some_and(|e| e.website_origin(field("Origin")));
    let credential = if !bearer.is_empty() {
        bearer.as_str()
    } else if local {
        cookie.as_str()
    } else {
        ""
    };
    let device = (local || website) && enrollment.is_some_and(|e| e.authenticated(credential));
    let authenticated = (paired && bearer.is_empty()) || device;
    if (!local && !website) || (!pair && !authenticated) {
        return reply(req, 403, "text/plain", vec![], None, None);
    }
    if diagnostics
        && (!device
            || bearer.is_empty()
            || !req
                .remote_addr()
                .is_some_and(|peer| private_peer(peer.ip())))
    {
        return reply(req, 403, "text/plain", vec![], None, None);
    }
    let limit = if diagnostics {
        diagnostics::MAX_BODY
    } else if pair || enroll {
        65536
    } else {
        8 * 1024 * 1024 - 1024
    };
    if req.body_length().is_none_or(|n| n > limit) {
        return reply(req, 413, "text/plain", vec![], None, None);
    }
    let mut body = Vec::new();
    req.as_reader()
        .take(limit as u64 + 1)
        .read_to_end(&mut body)?;
    if body.len() > limit {
        return reply(req, 413, "text/plain", vec![], None, None);
    }
    if diagnostics {
        let directory = socket
            .parent()
            .unwrap()
            .join("conversation-web/diagnostics");
        let code = diagnostics::collect(&directory, &body)?;
        return reply(req, code, "text/plain", vec![], None, None);
    }
    if pair {
        let ok = body == key.as_bytes();
        return reply(
            req,
            if ok { 200 } else { 403 },
            "text/plain",
            vec![],
            ok.then_some(key),
            None,
        );
    }
    let Ok(p) = serde_json::from_slice::<Value>(&body) else {
        return reply(req, 400, "text/plain", vec![], None, None);
    };
    if enroll {
        let Some(enrollment) = enrollment else {
            return reply(
                req,
                200,
                "application/json",
                br#"{"configured":false}"#.to_vec(),
                None,
                None,
            );
        };
        let Some(public_key) = p["public_key"].as_str() else {
            return reply(req, 400, "text/plain", vec![], None, None);
        };
        if !paired && !enrollment.owns(credential, public_key) {
            return reply(req, 403, "text/plain", vec![], None, None);
        }
        let profile = if p["transport"] == "udp" {
            enrollment.enroll_native(public_key)
        } else {
            enrollment.enroll(public_key)
        };
        return match profile {
            Ok(profile) => reply(
                req,
                200,
                "application/json",
                serde_json::to_vec(&profile)?,
                profile["token"].as_str(),
                None,
            ),
            Err(error) if error.kind() == io::ErrorKind::PermissionDenied => reply(
                req,
                403,
                "application/json",
                br#"{"error":"This browser has been revoked."}"#.to_vec(),
                None,
                None,
            ),
            Err(error) => {
                eprintln!("Phone enrollment: {error}");
                reply(req, 503, "application/json", br#"{"error":"Phone setup could not reach the WireGuard router. Keep this page open on Wi-Fi and retry."}"#.to_vec(), None, None)
            }
        };
    }
    let limit = match p["action"].as_str() {
        Some("upload") => limit,
        Some("exchange") => 256 * 1024,
        _ => 65536,
    };
    if body.len() > limit {
        return reply(req, 413, "text/plain", vec![], None, None);
    }
    // Never forward a browser-supplied daemon command.
    let payload = match p["action"].as_str() {
        Some("list") => json!({"command":"chat_list","sync":false,"chat_id":p["after"]}),
        Some(_) => json!({"command":"chat_phone","sync":false,"phone":p}),
        None => return reply(req, 400, "text/plain", vec![], None, None),
    };
    let mut stream = UnixStream::connect(socket)?;
    stream.set_read_timeout(Some(std::time::Duration::from_secs(5)))?;
    serde_json::to_writer(&mut stream, &payload)?;
    stream.shutdown(Shutdown::Write)?;
    if p["action"] == "watch" {
        return watch(req, stream);
    }
    let mut data = Vec::new();
    stream.read_to_end(&mut data)?;
    reply(
        req,
        200,
        "application/json",
        browser_response(&p, data)?,
        (local && device).then_some(credential),
        None,
    )
}

fn browser_response(p: &Value, mut data: Vec<u8>) -> io::Result<Vec<u8>> {
    if p["action"] == "state" && p["format"] != "markdown" {
        let mut result: Value = serde_json::from_slice(&data)?;
        if let Some(messages) = result["messages"].as_array_mut() {
            for message in messages {
                if message["speaker"] != "You"
                    && let Some(text) = message["text"].as_str()
                {
                    message["html"] = hey_boss::markdown::render_fragment(text).into();
                    message.as_object_mut().unwrap().remove("text");
                }
            }
            data = serde_json::to_vec(&result)?;
        }
    }
    Ok(data)
}

pub(super) fn run(
    install: bool,
    pairing_code: bool,
    copy_link: bool,
    tunnel_config: Option<&Path>,
    export_site: Option<&Path>,
    pair_browser: Option<&str>,
    revoke_browser: Option<&str>,
    pair_app: bool,
) -> io::Result<()> {
    if let Some(directory) = export_site {
        self::export_site(directory)?;
        println!(
            "Static site exported. Host its contents at the HTTPS origin of your configured WSS bridge."
        );
        return Ok(());
    }
    let exe = std::env::current_exe()?.canonicalize()?;
    if !cfg!(target_os = "macos") || exe.with_file_name("hey-boss.companion").exists() {
        return Err(io::Error::other(
            "Run this on the Mac with Hey Boss Conversations",
        ));
    }
    if install {
        let status = std::process::Command::new("/bin/bash")
            .args([
                "-ec",
                include_str!("conversation_web/install.sh"),
                "conversation-web",
            ])
            .arg(exe)
            .status()?;
        return if status.success() {
            Ok(())
        } else {
            Err(io::Error::other("Conversation web setup failed"))
        };
    }
    let state = fs::read_to_string(exe.with_file_name("hey-boss.state"))?;
    let state = Path::new(state.trim());
    let web = state.join("conversation-web");
    if let Some(source) = tunnel_config {
        use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
        let config = enrollment::Config::read(source)?;
        fs::create_dir_all(&web)?;
        let path = web.join("router.json");
        let mut file = fs::OpenOptions::new()
            .write(true)
            .create(true)
            .truncate(true)
            .mode(0o600)
            .open(&path)?;
        file.set_permissions(fs::Permissions::from_mode(0o600))?;
        file.write_all(&serde_json::to_vec_pretty(&config)?)?;
        println!(
            "Router settings saved. Restart the Conversations web service. For a hosted site, open it and run the pairing command shown in the browser."
        );
        return Ok(());
    }
    let key = fs::read_to_string(web.join("pairing-code")).map_err(|e| {
        if e.kind() == io::ErrorKind::NotFound {
            io::Error::other("Run hey-boss chat web --install on the Mac first.")
        } else {
            e
        }
    })?;
    let key = key.trim();
    if key.len() != 32 || !key.bytes().all(|b| b.is_ascii_hexdigit()) {
        return Err(io::Error::other("Invalid pairing code"));
    }
    if pairing_code {
        println!("{key}");
        return Ok(());
    }
    let managed = web.join("https");
    let tls = if managed.try_exists()? {
        &managed
    } else {
        &web
    };
    let host = fs::read_to_string(tls.join("host"))?;
    if copy_link {
        copy_to_clipboard(format!("https://{}/#pair={key}", host.trim()).as_bytes())?;
        println!("Sign-in link copied. Paste it into Safari on your iPhone.");
        return Ok(());
    }
    let enrollment = enrollment::Enrollment::open(&web, host.trim())?;
    if pair_app {
        let enrollment = enrollment.as_ref().ok_or_else(|| {
            io::Error::other("Configure the WireGuard router with --tunnel-config first")
        })?;
        let fingerprint = pair_app::fingerprint(&fs::read_to_string(tls.join("server.pem"))?)?;
        let code = enrollment.issue_app_code(pair_app::now())?;
        println!(
            "Pairing code: {code}\nValid for 10 minutes, once. Open this link on your iPhone:\nhttps://{}/pair-app#code={code}&fingerprint={fingerprint}",
            host.trim()
        );
        return Ok(());
    }
    if let Some(public_key) = revoke_browser {
        enrollment
            .as_ref()
            .ok_or_else(|| io::Error::other("Configure the WireGuard router first"))?
            .revoke(public_key)?;
        println!("Browser access revoked and router peer removed.");
        return Ok(());
    }
    if let Some(public_key) = pair_browser {
        let enrollment = enrollment.as_ref().ok_or_else(|| {
            io::Error::other("Configure the WireGuard router with --tunnel-config first")
        })?;
        let profile = enrollment.enroll(public_key)?;
        copy_to_clipboard(&serde_json::to_vec(&profile)?)?;
        println!(
            "Browser profile copied. Paste it into the website in the browser that supplied this public key."
        );
        return Ok(());
    }
    let listener = socket2::Socket::new(socket2::Domain::IPV6, socket2::Type::STREAM, None)?;
    listener.set_only_v6(false)?;
    listener.set_reuse_address(true)?;
    listener.bind(&std::net::SocketAddr::from((std::net::Ipv6Addr::UNSPECIFIED, 4785)).into())?;
    listener.listen(128)?;
    let server = Server::from_listener_filtered(
        std::net::TcpListener::from(listener),
        Some(SslConfig {
            certificate: fs::read(tls.join("server.pem"))?,
            private_key: fs::read(tls.join("server.key"))?,
        }),
        private_peer,
    )
    .map_err(io::Error::other)?;
    let socket = state.join("daemon.sock");
    let release = Release::new(b"{}", false);
    std::thread::scope(|scope| {
        if let Some(enrollment) = &enrollment {
            scope.spawn(|| {
                loop {
                    if let Err(error) = enrollment.reconcile() {
                        eprintln!("Phone peers: {error}");
                    }
                    std::thread::sleep(std::time::Duration::from_secs(60));
                }
            });
        }
        for _ in 0..4 {
            scope.spawn(|| {
                for req in server.incoming_requests() {
                    if let Err(e) = handle(
                        req,
                        host.trim(),
                        key,
                        &socket,
                        enrollment.as_ref(),
                        &release,
                    ) {
                        eprintln!("Conversation web: {e}");
                    }
                }
            });
        }
    });
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn install_assets_cannot_expose_signing_keys_or_escape_the_release() {
        let revision = "a".repeat(64);
        for file in [
            "",
            "index.html",
            "style.css",
            "icon.png",
            "manifest.plist",
            "app.ipa",
        ] {
            assert!(install_asset(&format!("/install/{revision}/{file}")).is_some());
        }
        for path in [
            format!("/install/{revision}/../server.key"),
            format!("/install/{revision}/%2e%2e/server.key"),
            format!("/install/{revision}/key.pem"),
            format!("/install/{revision}/app.ipa/extra"),
            "/install/../server.key".into(),
            "/install/latest/app.ipa".into(),
        ] {
            assert!(install_asset(&path).is_none(), "{path}");
        }
    }

    #[test]
    fn install_downloads_support_head_and_require_the_expected_host() {
        let directory = tempfile::tempdir_in(".").unwrap();
        let revision = "a".repeat(64);
        let site = directory
            .path()
            .join("conversation-web/ios-install")
            .join(&revision);
        fs::create_dir_all(&site).unwrap();
        fs::write(site.join("app.ipa"), b"signed app").unwrap();
        let socket = directory.path().join("daemon.sock");
        let release = Release::new(b"{}", false);
        let server = Server::http("127.0.0.1:0").unwrap();
        let address = server.server_addr().to_ip().unwrap();
        std::thread::scope(|scope| {
            scope.spawn(|| {
                for _ in 0..4 {
                    handle(
                        server.recv().unwrap(),
                        "mac.local",
                        "secret",
                        &socket,
                        None,
                        &release,
                    )
                    .unwrap();
                }
            });
            for (method, host, file, status) in [
                ("GET", "mac.local", "app.ipa", 200),
                ("HEAD", "mac.local", "app.ipa", 200),
                ("GET", "wrong.local", "app.ipa", 403),
                ("GET", "mac.local", "manifest.plist", 404),
            ] {
                let mut stream = std::net::TcpStream::connect(address).unwrap();
                stream
                    .set_read_timeout(Some(std::time::Duration::from_secs(5)))
                    .unwrap();
                write!(stream, "{method} /install/{revision}/{file} HTTP/1.1\r\nHost: {host}\r\nConnection: close\r\n\r\n").unwrap();
                let mut response = String::new();
                stream.read_to_string(&mut response).unwrap();
                let (headers, body) = response.split_once("\r\n\r\n").unwrap();
                assert!(headers.starts_with(&format!("HTTP/1.1 {status}")));
                if status == 200 {
                    let headers = headers.to_ascii_lowercase();
                    assert!(headers.contains("content-length: 10"));
                    assert!(headers.contains("cache-control: no-store"));
                    assert!(headers.contains("x-content-type-options: nosniff"));
                    assert_eq!(body, if method == "HEAD" { "" } else { "signed app" });
                }
            }
        });
    }

    #[test]
    fn state_markdown_preserves_source_and_defaults_to_web_html() {
        let source = json!({"messageStart": 8, "messages": [
            {"speaker":"You", "text":"**question**"},
            {"speaker":"Hey Boss", "text":"**answer**"}
        ]});
        let bytes = serde_json::to_vec(&source).unwrap();
        let markdown = json!({"action":"state", "format":"markdown"});
        assert_eq!(browser_response(&markdown, bytes.clone()).unwrap(), bytes);
        for request in [
            json!({"action":"state"}),
            json!({"action":"state","format":"unknown"}),
        ] {
            let data = browser_response(&request, bytes.clone()).unwrap();
            let web: Value = serde_json::from_slice(&data).unwrap();
            assert_eq!(web["messageStart"], 8);
            assert_eq!(web["messages"][0], source["messages"][0]);
            let answer = &web["messages"][1];
            assert!(answer.get("text").is_none());
            assert!(
                answer["html"]
                    .as_str()
                    .unwrap()
                    .contains("<strong>answer</strong>")
            );
        }
    }

    #[test]
    fn website_export_is_complete_distinct_and_refuses_existing_directories() {
        let directory = tempfile::tempdir_in(".").unwrap();
        let site = directory.path().join("site");
        run(false, false, false, None, Some(&site), None, None, false).unwrap();
        let release = Release::new(b"{}", true);
        assert_ne!(release.revision, Release::new(b"{}", false).revision);
        let index = fs::read_to_string(site.join("index.html")).unwrap();
        assert!(index.contains("<meta name=\"conversation-tunnel\" content=\"only\">"));
        assert!(index.contains("connect-src 'self' wss: https://*:8443"));
        assert!(
            !String::from_utf8(Release::new(b"{}", false).index)
                .unwrap()
                .contains("https://*:8443")
        );
        assert_eq!(fs::read(site.join("connection.json")).unwrap(), b"{}");
        let manifest: Value =
            serde_json::from_slice(&fs::read(site.join("release.json")).unwrap()).unwrap();
        assert_eq!(manifest["revision"], release.revision);
        for asset in manifest["assets"].as_array().unwrap() {
            let path = asset.as_str().unwrap();
            assert!(
                site.join(if path == "/" {
                    "index.html"
                } else {
                    &path[1..]
                })
                .is_file()
            );
        }
        let app = fs::read_to_string(site.join("app.js")).unwrap();
        assert!(app.ends_with(&format!(
            "/* Conversations-Revision: {} */\n",
            release.revision
        )));
        assert_eq!(fs::read(site.join("sw.js")).unwrap(), release.worker);
        assert_eq!(
            export_site(&site).unwrap_err().kind(),
            io::ErrorKind::AlreadyExists
        );
        assert_eq!(fs::read_to_string(site.join("index.html")).unwrap(), index);
        for secret in [
            "router.json",
            "devices.sqlite",
            "pairing-code",
            "server.key",
            "profile.json",
        ] {
            assert!(!site.join(secret).exists());
        }
    }

    #[test]
    fn release_manifest_and_script_headers_match_the_worker() {
        let release = Release::new(b"{}", false);
        let manifest: Value = serde_json::from_slice(&release.manifest).unwrap();
        assert_eq!(manifest["revision"], release.revision);
        let worker = std::str::from_utf8(&release.worker).unwrap();
        assert!(worker.contains(&release.revision));
        assert!(worker.contains(&manifest["assets"].to_string()));
        assert!(!worker.contains("__REVISION__"));
        assert!(!worker.contains("__ASSETS__"));
        assert!(
            !manifest["assets"]
                .as_array()
                .unwrap()
                .iter()
                .any(|asset| asset == "/sw.js")
        );

        let server = Server::http("127.0.0.1:0").unwrap();
        let address = server.server_addr().to_ip().unwrap();
        std::thread::scope(|scope| {
            scope.spawn(|| {
                for _ in 0..3 {
                    handle(
                        server.recv().unwrap(),
                        "mac.local",
                        "secret",
                        Path::new("absent.sock"),
                        None,
                        &release,
                    )
                    .unwrap();
                }
            });
            for path in ["/release.json", "/app.js", "/sw.js"] {
                let mut stream = std::net::TcpStream::connect(address).unwrap();
                stream
                    .set_read_timeout(Some(std::time::Duration::from_secs(5)))
                    .unwrap();
                write!(
                    stream,
                    "GET {path} HTTP/1.1\r\nHost: mac.local\r\nConnection: close\r\n\r\n"
                )
                .unwrap();
                let mut response = String::new();
                stream.read_to_string(&mut response).unwrap();
                let (headers, body) = response.split_once("\r\n\r\n").unwrap();
                assert!(headers.starts_with("HTTP/1.1 200"));
                let headers = headers.to_ascii_lowercase();
                assert!(headers.contains("cache-control: no-store\r\n"));
                if path == "/release.json" {
                    assert_eq!(serde_json::from_str::<Value>(body).unwrap(), manifest);
                } else {
                    assert!(
                        headers
                            .contains(&format!("x-conversations-revision: {}", release.revision))
                    );
                }
            }
        });
    }

    #[test]
    fn shell_revision_covers_connection_settings_and_all_tunnel_dependencies() {
        assert_ne!(
            Release::new(b"{}", false).worker,
            Release::new(br#"{"bridge_url":"wss://bridge.example/tunnel"}"#, false).worker
        );
        assert!(
            !String::from_utf8(Release::new(b"{}", false).worker)
                .unwrap()
                .contains("__REVISION__")
        );
        for path in [
            "/transport.js",
            "/tunnel/tunnel.js",
            "/tunnel/http.js",
            "/tunnel/identity.js",
            "/tunnel/pkg/hey_tunnel.js",
            "/tunnel/pkg/hey_tunnel_bg.wasm",
        ] {
            assert!(
                ASSETS
                    .iter()
                    .any(|(asset, _, data)| *asset == path && !data.is_empty())
            );
            let manifest: Value =
                serde_json::from_slice(&Release::new(b"{}", false).manifest).unwrap();
            assert!(
                manifest["assets"]
                    .as_array()
                    .unwrap()
                    .iter()
                    .any(|asset| asset == path)
            );
        }
    }

    #[test]
    fn only_authenticated_uploads_and_exchanges_may_exceed_the_small_request_limit() {
        let release = Release::new(b"{}", false);
        let directory = tempfile::tempdir_in(".").unwrap();
        let socket = directory.path().join("absent.sock");
        for (action, size, cookie, forwarded) in [
            ("upload", 70000, "secret", true),
            ("upload", 8 * 1024 * 1024 - 1024, "secret", true),
            ("upload", 8 * 1024 * 1024 - 1023, "secret", false),
            ("upload", 70000, "wrong", false),
            ("exchange", 65537, "secret", true),
            ("exchange", 175000, "secret", true),
            ("exchange", 256 * 1024, "secret", true),
            ("exchange", 256 * 1024 + 1, "secret", false),
            ("exchange", 256 * 1024, "wrong", false),
            ("exchange", 256 * 1024, "", false),
            ("send", 65536, "secret", true),
            ("send", 65537, "secret", false),
            ("state", 65537, "secret", false),
            ("list", 65537, "secret", false),
            ("unknown", 65537, "secret", false),
        ] {
            let overhead = json!({"action":action,"data":""}).to_string().len();
            let body = json!({"action":action,"data":"a".repeat(size - overhead)}).to_string();
            assert_eq!(body.len(), size);
            let request = tiny_http::TestRequest::new()
                .with_method(Method::Post)
                .with_path("/api")
                .with_header(header("Host", "mac.local:4785"))
                .with_header(header("Origin", "https://mac.local:4785"))
                .with_header(header("Cookie", &format!("__Host-conversations={cookie}")))
                .with_body(Box::leak(body.into_boxed_str()));
            let result = handle(
                request.into(),
                "mac.local:4785",
                "secret",
                &socket,
                None,
                &release,
            );
            if forwarded {
                assert_eq!(
                    result.unwrap_err().kind(),
                    io::ErrorKind::NotFound,
                    "{action}: {size} bytes"
                );
            } else {
                assert!(result.is_ok(), "{action}: {size} bytes");
            }
        }
    }

    #[test]
    fn watch_flushes_each_event_before_eof() {
        use std::io::{BufRead, BufReader};
        let server = Server::http("127.0.0.1:0").unwrap();
        let mut client =
            std::net::TcpStream::connect(server.server_addr().to_ip().unwrap()).unwrap();
        client
            .set_read_timeout(Some(std::time::Duration::from_secs(2)))
            .unwrap();
        client
            .write_all(b"POST /api HTTP/1.1\r\nHost: localhost\r\nContent-Length: 0\r\n\r\n")
            .unwrap();
        let (reader, mut daemon) = UnixStream::pair().unwrap();
        watch(server.recv().unwrap(), reader).unwrap();
        writeln!(daemon, "{{}}").unwrap();
        let mut lines = BufReader::new(client).lines().map(Result::unwrap);
        for line in lines.by_ref() {
            if line.is_empty() {
                break;
            }
        }
        assert_eq!(lines.next().unwrap(), "3");
        assert_eq!(lines.next().unwrap(), "{}");
        assert_eq!(lines.next().unwrap(), "");
        for event in [r#"{"ready":true}"#, r#"{"state":true}"#] {
            writeln!(daemon, "{event}").unwrap();
            assert_eq!(lines.next().unwrap(), format!("{:x}", event.len() + 1));
            assert_eq!(lines.next().unwrap(), event);
            assert_eq!(lines.next().unwrap(), "");
        }
        drop(daemon);
        assert_eq!(lines.next().unwrap(), "0");
    }

    #[test]
    fn listener_rejects_public_peers_before_tls() {
        for ip in [
            "127.0.0.1",
            "::1",
            "192.168.0.42",
            "::ffff:10.0.0.2",
            "fd00::1",
            "fe80::1",
        ] {
            assert!(private_peer(ip.parse().unwrap()));
        }
        for ip in ["203.0.113.2", "::ffff:203.0.113.2", "2001:db8::1"] {
            assert!(!private_peer(ip.parse().unwrap()));
        }
    }

    #[test]
    fn authentication_is_required_regardless_of_peer_network() {
        let release = Release::new(b"{}", false);
        let directory = tempfile::tempdir_in(".").unwrap();
        let socket = directory.path().join("absent.sock");
        for peer in [
            "192.168.1.20:1234",
            "203.0.113.20:1234",
            "[2001:db8::1]:1234",
        ] {
            for (host, origin, cookie, authorized) in [
                (
                    "mac.local:4785",
                    "https://mac.local:4785",
                    "__Host-conversations=secret",
                    true,
                ),
                ("mac.local:4785", "https://mac.local:4785", "", false),
                (
                    "mac.local:4785",
                    "https://mac.local:4785",
                    "__Host-conversations=wrong",
                    false,
                ),
                (
                    "mac.local:4785",
                    "https://other.example",
                    "__Host-conversations=secret",
                    false,
                ),
                (
                    "other.example",
                    "https://mac.local:4785",
                    "__Host-conversations=secret",
                    false,
                ),
            ] {
                let request = tiny_http::TestRequest::new()
                    .with_https()
                    .with_remote_addr(peer.parse().unwrap())
                    .with_method(Method::Post)
                    .with_path("/api")
                    .with_header(header("Host", host))
                    .with_header(header("Origin", origin))
                    .with_header(header("Cookie", cookie))
                    .with_body(r#"{"action":"state"}"#);
                let result = handle(
                    request.into(),
                    "mac.local:4785",
                    "secret",
                    &socket,
                    None,
                    &release,
                );
                if authorized {
                    // Only an authenticated request may attempt to reach the daemon.
                    assert_eq!(result.unwrap_err().kind(), io::ErrorKind::NotFound);
                } else {
                    assert!(result.is_ok(), "Unauthorized request reached the daemon");
                }
            }
        }
    }
}
