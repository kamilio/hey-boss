use serde::{Deserialize, Serialize};
use std::{
    fs::{self, DirBuilder, OpenOptions},
    io::{self, Write},
    os::unix::fs::{DirBuilderExt, OpenOptionsExt, PermissionsExt},
    path::Path,
    sync::Mutex,
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};

pub(super) const MAX_BODY: usize = 4096;
const MAX_FILE: u64 = 5 * 1024 * 1024;
const EVENTS_PER_MINUTE: u32 = 600;
// One lock bounds the whole collector and keeps rotation/appends atomic across workers.
static WRITER: Mutex<Option<(Instant, u32)>> = Mutex::new(None);

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct Event {
    session: String,
    build: String,
    stage: String,
    time_ms: u64,
    elapsed_ms: u64,
    #[serde(skip_serializing_if = "Option::is_none")]
    error_domain: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    error_code: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    underlying_domain: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    underlying_code: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    status: Option<u16>,
    #[serde(skip_serializing_if = "Option::is_none")]
    route: Option<String>,
}

impl Event {
    fn parse(body: &[u8]) -> Result<Self, u16> {
        if body.len() > MAX_BODY {
            return Err(413);
        }
        let event: Self = serde_json::from_slice(body).map_err(|_| 400u16)?;
        let stage = matches!(
            event.stage.as_str(),
            "connect"
                | "websocket_open"
                | "websocket_receive"
                | "websocket_send"
                | "websocket_complete"
                | "wireguard_ready"
                | "request_start"
                | "request_complete"
                | "request_failed"
                | "udp_viability_lost"
                | "network_changed"
                | "close"
        );
        let route = event.route.as_deref().is_none_or(|route| {
            matches!(
                route,
                "wifi" | "cellular" | "wired" | "other" | "unavailable"
            )
        });
        let uuid = event.session.len() == 36
            && event.session.bytes().enumerate().all(|(i, b)| {
                if matches!(i, 8 | 13 | 18 | 23) {
                    b == b'-'
                } else {
                    b.is_ascii_hexdigit()
                }
            });
        let build = !event.build.is_empty()
            && event.build.len() <= 32
            && event
                .build
                .split('.')
                .all(|part| !part.is_empty() && part.bytes().all(|b| b.is_ascii_digit()));
        let domains = [&event.error_domain, &event.underlying_domain]
            .into_iter()
            .flatten()
            .all(|domain| {
                matches!(
                    domain.as_str(),
                    "NSURLErrorDomain"
                        | "NSPOSIXErrorDomain"
                        | "NSOSStatusErrorDomain"
                        | "NSCocoaErrorDomain"
                        | "kCFErrorDomainCFNetwork"
                        | "kCFErrorDomainSystemConfiguration"
                        | "kCFErrorDomainNetDB"
                        | "kCFErrorDomainMach"
                        | "HeyConversation.ConversationError"
                )
            });
        if !stage || !route || !uuid || !build || !domains {
            return Err(400);
        }
        Ok(event)
    }
}

fn admit(window: &mut Option<(Instant, u32)>, now: Instant) -> bool {
    let (start, count) = window.get_or_insert((now, 0));
    if now.duration_since(*start) >= Duration::from_secs(60) {
        *start = now;
        *count = 0;
    }
    if *count >= EVENTS_PER_MINUTE {
        return false;
    }
    *count += 1;
    true
}

pub(super) fn collect(directory: &Path, body: &[u8]) -> io::Result<u16> {
    let event = match Event::parse(body) {
        Ok(event) => event,
        Err(code) => return Ok(code),
    };
    let mut window = WRITER
        .lock()
        .map_err(|_| io::Error::other("Diagnostics writer unavailable"))?;
    if !admit(&mut window, Instant::now()) {
        return Ok(429);
    }
    append(directory, event)?;
    Ok(204)
}

fn append(directory: &Path, event: Event) -> io::Result<()> {
    #[derive(Serialize)]
    struct Record {
        received_at_ms: u64,
        source: &'static str,
        #[serde(flatten)]
        event: Event,
    }
    let record = Record {
        received_at_ms: SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map_err(io::Error::other)?
            .as_millis() as u64,
        source: "ios",
        event,
    };
    let mut line = serde_json::to_vec(&record)?;
    line.push(b'\n');
    DirBuilder::new()
        .recursive(true)
        .mode(0o700)
        .create(directory)?;
    fs::set_permissions(directory, fs::Permissions::from_mode(0o700))?;
    let current = directory.join("iphone.jsonl");
    if current.try_exists()? && fs::metadata(&current)?.len() + line.len() as u64 > MAX_FILE {
        fs::set_permissions(&current, fs::Permissions::from_mode(0o600))?;
        fs::rename(&current, directory.join("iphone.previous.jsonl"))?;
    }
    let mut file = OpenOptions::new()
        .create(true)
        .append(true)
        .mode(0o600)
        .open(current)?;
    file.set_permissions(fs::Permissions::from_mode(0o600))?;
    file.write_all(&line)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::{Value, json};

    fn event() -> Value {
        json!({"session":"12345678-1234-4234-8234-123456789abc", "build":"1.23.456",
            "stage":"request_failed", "time_ms":1234, "elapsed_ms":12,
            "error_domain":"NSURLErrorDomain", "error_code":-1009,
            "underlying_domain":"kCFErrorDomainCFNetwork", "underlying_code":-1009,
            "status":503, "route":"wifi"})
    }

    #[test]
    fn diagnostics_accepts_all_stages_and_routes_without_optional_fields() {
        let mut event = json!({"session":"12345678-1234-4234-8234-123456789abc",
            "build":"20261230", "stage":"connect", "time_ms":u64::MAX, "elapsed_ms":0});
        for stage in [
            "connect",
            "websocket_open",
            "websocket_receive",
            "websocket_send",
            "websocket_complete",
            "wireguard_ready",
            "request_start",
            "request_complete",
            "request_failed",
            "udp_viability_lost",
            "network_changed",
            "close",
        ] {
            event["stage"] = json!(stage);
            assert!(Event::parse(event.to_string().as_bytes()).is_ok());
        }
        for route in ["wifi", "cellular", "wired", "other", "unavailable"] {
            event["route"] = json!(route);
            assert!(Event::parse(event.to_string().as_bytes()).is_ok());
        }
        for domain in [
            "NSURLErrorDomain",
            "NSPOSIXErrorDomain",
            "NSOSStatusErrorDomain",
            "NSCocoaErrorDomain",
            "kCFErrorDomainCFNetwork",
            "kCFErrorDomainSystemConfiguration",
            "kCFErrorDomainNetDB",
            "kCFErrorDomainMach",
            "HeyConversation.ConversationError",
        ] {
            event["error_domain"] = json!(domain);
            event["underlying_domain"] = json!(domain);
            assert!(Event::parse(event.to_string().as_bytes()).is_ok());
        }
    }

    #[test]
    fn diagnostics_preserves_viability_and_native_posix_failures() {
        for (stage, domain, code) in [
            ("udp_viability_lost", "NSURLErrorDomain", -1005),
            ("request_failed", "NSPOSIXErrorDomain", 50),
        ] {
            let value = json!({"session":"12345678-1234-4234-8234-123456789abc",
                "build":"1", "stage":stage, "time_ms":1, "elapsed_ms":0,
                "error_domain":domain, "error_code":code});
            let parsed = Event::parse(value.to_string().as_bytes()).unwrap();
            assert_eq!(serde_json::to_value(parsed).unwrap(), value);
        }
        let mut unsafe_domain = event();
        unsafe_domain["error_domain"] = json!("Network.NWError");
        assert!(matches!(
            Event::parse(unsafe_domain.to_string().as_bytes()),
            Err(400)
        ));
    }

    #[test]
    fn diagnostics_rejects_unknown_fields_and_unsafe_or_invalid_values() {
        for (key, value) in [
            ("url", json!("https://private.example/?token=secret")),
            ("payload", json!({"token":"secret"})),
            ("message", json!("Bearer secret")),
            ("source", json!("ios")),
            ("received_at_ms", json!(1)),
            ("session", json!("secret")),
            ("session", json!("12345678_1234-4234-8234-123456789abc")),
            ("build", json!("secret")),
            ("build", json!("1".repeat(33))),
            ("build", json!("1..2")),
            ("stage", json!("https://private.example")),
            ("stage", json!({"connect":null})),
            ("route", json!("ssid-secret")),
            ("route", json!({"wifi":null})),
            ("time_ms", json!(-1)),
            ("elapsed_ms", json!(1.5)),
            ("error_code", json!("secret")),
            ("underlying_code", json!(u64::MAX)),
            ("status", json!(65536)),
            ("error_domain", json!("https://private.example")),
            ("error_domain", json!("Bearer secret")),
            ("error_domain", json!("BearerSecretToken123")),
            ("underlying_domain", json!("CustomSecretDomain")),
            ("error_domain", json!("domain\nsecret")),
            ("underlying_domain", json!("a".repeat(65))),
            ("underlying_domain", json!("")),
        ] {
            let mut invalid = event();
            invalid[key] = value;
            assert!(
                matches!(
                    Event::parse(&serde_json::to_vec(&invalid).unwrap()),
                    Err(400)
                ),
                "{key}"
            );
        }
        let mut missing = event();
        missing.as_object_mut().unwrap().remove("session");
        for invalid in [
            missing.to_string(),
            "[]".into(),
            format!("{}{}", event(), event()),
            event()
                .to_string()
                .replace("\"time_ms\":1234", "\"time_ms\":1234,\"time_ms\":2"),
        ] {
            assert!(matches!(Event::parse(invalid.as_bytes()), Err(400)));
        }
        let body = event().to_string();
        let padded = format!("{body}{}", " ".repeat(MAX_BODY - body.len()));
        assert!(Event::parse(padded.as_bytes()).is_ok());
        assert!(matches!(
            Event::parse(format!("{padded} ").as_bytes()),
            Err(413)
        ));
    }

    #[test]
    fn diagnostics_rotates_and_keeps_only_two_private_files() {
        let directory = tempfile::tempdir_in(".").unwrap();
        let logs = directory.path().join("diagnostics");
        let body = event().to_string();
        append(&logs, Event::parse(body.as_bytes()).unwrap()).unwrap();
        fs::write(logs.join("bridge.jsonl"), "bridge event\n").unwrap();
        let current = logs.join("iphone.jsonl");
        let previous = logs.join("iphone.previous.jsonl");
        let first = fs::read(&current).unwrap();
        let record: Value = serde_json::from_slice(&first).unwrap();
        assert_eq!(record["source"], "ios");
        assert!(record["received_at_ms"].as_u64().unwrap() > 0);
        for (key, value) in event().as_object().unwrap() {
            assert_eq!(&record[key], value);
        }
        for marker in ["first rotation", "second rotation"] {
            let mut file = OpenOptions::new().write(true).open(&current).unwrap();
            file.write_all(marker.as_bytes()).unwrap();
            file.set_len(MAX_FILE).unwrap();
            append(&logs, Event::parse(body.as_bytes()).unwrap()).unwrap();
            assert_eq!(fs::metadata(&previous).unwrap().len(), MAX_FILE);
            assert!(fs::read(&previous).unwrap().starts_with(marker.as_bytes()));
            assert!(fs::metadata(&current).unwrap().len() < MAX_BODY as u64);
            for path in [&current, &previous] {
                assert_eq!(
                    fs::metadata(path).unwrap().permissions().mode() & 0o777,
                    0o600
                );
            }
        }
        assert_eq!(fs::read_dir(&logs).unwrap().count(), 3);
        assert_eq!(
            fs::read_to_string(logs.join("bridge.jsonl")).unwrap(),
            "bridge event\n"
        );
        assert_eq!(
            fs::metadata(&logs).unwrap().permissions().mode() & 0o777,
            0o700
        );
    }

    #[test]
    fn diagnostics_rate_is_bounded_and_recovers_after_one_minute() {
        let mut window = None;
        let now = Instant::now();
        for _ in 0..EVENTS_PER_MINUTE {
            assert!(admit(&mut window, now));
        }
        assert!(!admit(&mut window, now + Duration::from_secs(59)));
        assert!(admit(&mut window, now + Duration::from_secs(60)));
    }

    #[test]
    fn diagnostics_http_requires_private_peer_host_origin_and_unrevoked_bearer() {
        use super::super::{Release, enrollment::Enrollment, handle, header};
        use tiny_http::{Method, Server, TestRequest};

        let directory = tempfile::tempdir_in(".").unwrap();
        let web = directory.path().join("conversation-web");
        fs::create_dir_all(web.join("https")).unwrap();
        fs::write(web.join("router.json"), br#"{"bridge_url":"wss://m5mb-kjopek.local:8443/tunnel","router_ssh":"root@router","backend_address":"192.168.1.20"}"#).unwrap();
        let enrollment = Enrollment::open(&web, "m5mb-kjopek.local:4785")
            .unwrap()
            .unwrap();
        let db = rusqlite::Connection::open(web.join("devices.sqlite")).unwrap();
        let token = "a".repeat(64);
        db.execute(
            "INSERT INTO devices VALUES ('device', '10.77.0.2', ?1)",
            [&token],
        )
        .unwrap();
        let bearer = format!("Bearer {token}");
        let device_cookie = format!("__Host-conversations={token}");
        let socket = directory.path().join("absent.sock");
        let release = Release::new(b"{}", false);
        let body = event().to_string();
        let oversized = format!("{body}{}", " ".repeat(MAX_BODY));
        let unsafe_body = body.replace("NSURLErrorDomain", "https://secret.example/?token=secret");
        let cases = [
            (
                "m5mb-kjopek.local:4785",
                "https://m5mb-kjopek.local:4785",
                bearer.as_str(),
                "",
                body.as_str(),
                204,
            ),
            (
                "m5mb-kjopek.local:4785",
                "https://m5mb-kjopek.local:8443",
                bearer.as_str(),
                "",
                body.as_str(),
                204,
            ),
            (
                "other.local:4785",
                "https://m5mb-kjopek.local:4785",
                bearer.as_str(),
                "",
                body.as_str(),
                403,
            ),
            (
                "m5mb-kjopek.local:4785.attacker",
                "https://m5mb-kjopek.local:4785",
                bearer.as_str(),
                "",
                body.as_str(),
                403,
            ),
            (
                "m5mb-kjopek.local:4785",
                "https://wrong.example",
                bearer.as_str(),
                "",
                body.as_str(),
                403,
            ),
            (
                "m5mb-kjopek.local:4785",
                "https://m5mb-kjopek.local:8443/",
                bearer.as_str(),
                "",
                body.as_str(),
                403,
            ),
            (
                "m5mb-kjopek.local:4785",
                "",
                bearer.as_str(),
                "",
                body.as_str(),
                403,
            ),
            (
                "m5mb-kjopek.local:4785",
                "https://m5mb-kjopek.local:4785",
                "Bearer wrong",
                "__Host-conversations=secret",
                body.as_str(),
                403,
            ),
            (
                "m5mb-kjopek.local:4785",
                "https://m5mb-kjopek.local:4785",
                "",
                device_cookie.as_str(),
                body.as_str(),
                403,
            ),
            (
                "m5mb-kjopek.local:4785",
                "https://m5mb-kjopek.local:4785",
                "",
                "__Host-conversations=secret",
                body.as_str(),
                403,
            ),
            (
                "m5mb-kjopek.local:4785",
                "https://m5mb-kjopek.local:4785",
                bearer.as_str(),
                "",
                unsafe_body.as_str(),
                400,
            ),
            (
                "m5mb-kjopek.local:4785",
                "https://m5mb-kjopek.local:4785",
                bearer.as_str(),
                "",
                oversized.as_str(),
                413,
            ),
        ];
        let server = Server::http("127.0.0.1:0").unwrap();
        let url = format!("http://{}/diagnostics", server.server_addr());
        std::thread::scope(|scope| {
            scope.spawn(|| {
                for _ in 0..cases.len() + 2 {
                    let request = server
                        .recv_timeout(Duration::from_secs(5))
                        .unwrap()
                        .unwrap();
                    handle(
                        request,
                        "m5mb-kjopek.local:4785",
                        "secret",
                        &socket,
                        Some(&enrollment),
                        &release,
                    )
                    .unwrap();
                }
            });
            let client = reqwest::blocking::Client::builder()
                .timeout(Duration::from_secs(3))
                .build()
                .unwrap();
            for (host, origin, authorization, cookie, payload, status) in cases {
                let response = client
                    .post(&url)
                    .header("Host", host)
                    .header("Origin", origin)
                    .header("Authorization", authorization)
                    .header("Cookie", cookie)
                    .body(payload.to_owned())
                    .send()
                    .unwrap();
                assert_eq!(response.status().as_u16(), status, "{host} {origin}");
                assert!(
                    response
                        .headers()
                        .get("Access-Control-Allow-Origin")
                        .is_none()
                );
                assert!(response.headers().get("Set-Cookie").is_none());
                assert!(response.text().unwrap().is_empty());
            }
            let preflight = client
                .request(reqwest::Method::OPTIONS, &url)
                .header("Host", "m5mb-kjopek.local:4785")
                .header("Origin", "https://m5mb-kjopek.local:8443")
                .send()
                .unwrap();
            assert_eq!(preflight.status().as_u16(), 404);
            assert!(
                preflight
                    .headers()
                    .get("Access-Control-Allow-Origin")
                    .is_none()
            );
            // Revocation is persisted by a separate CLI process; the live handler must see it.
            db.execute("UPDATE devices SET token='revoked:device'", [])
                .unwrap();
            let response = client
                .post(&url)
                .header("Host", "m5mb-kjopek.local:4785")
                .header("Origin", "https://m5mb-kjopek.local:8443")
                .header("Authorization", &bearer)
                .body(body.clone())
                .send()
                .unwrap();
            assert_eq!(response.status().as_u16(), 403);
        });
        db.execute("UPDATE devices SET token=?1", [&token]).unwrap();
        let public = TestRequest::new()
            .with_method(Method::Post)
            .with_path("/diagnostics")
            .with_remote_addr("203.0.113.20:1234".parse().unwrap())
            .with_header(header("Host", "m5mb-kjopek.local:4785"))
            .with_header(header("Origin", "https://m5mb-kjopek.local:8443"))
            .with_header(header("Authorization", &bearer))
            .with_body(r#"{"session":"12345678-1234-4234-8234-123456789abc","build":"1","stage":"connect","time_ms":1,"elapsed_ms":0}"#);
        handle(
            public.into(),
            "m5mb-kjopek.local:4785",
            "secret",
            &socket,
            Some(&enrollment),
            &release,
        )
        .unwrap();
        let saved = fs::read_to_string(web.join("diagnostics/iphone.jsonl")).unwrap();
        assert_eq!(saved.lines().count(), 2);
        assert!(!saved.contains(&token));
        assert!(!saved.contains("secret"));
    }
}
