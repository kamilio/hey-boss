use std::{
    fs::{self, File, OpenOptions},
    io::{self, Write},
    net::SocketAddr,
    os::unix::fs::{OpenOptionsExt, PermissionsExt},
    path::{Path, PathBuf},
    sync::{
        Mutex, OnceLock,
        atomic::{AtomicU64, Ordering},
    },
    time::{Instant, SystemTime, UNIX_EPOCH},
};

use serde_json::{Value, json};

const LIMIT: u64 = 5 * 1024 * 1024;
static OUTPUT: OnceLock<Mutex<Output>> = OnceLock::new();
static NEXT: AtomicU64 = AtomicU64::new(1);

struct Output {
    path: PathBuf,
    file: File,
    bytes: u64,
}

fn open(path: &Path) -> io::Result<File> {
    let file = OpenOptions::new()
        .create(true)
        .append(true)
        .mode(0o600)
        .open(path)?;
    file.set_permissions(fs::Permissions::from_mode(0o600))?;
    Ok(file)
}

impl Output {
    fn write(&mut self, line: &[u8]) -> io::Result<()> {
        if self.bytes + line.len() as u64 > LIMIT {
            fs::rename(&self.path, self.path.with_extension("previous.jsonl"))?;
            self.file = open(&self.path)?;
            self.bytes = 0;
        }
        self.file.write_all(line)?;
        self.bytes += line.len() as u64;
        Ok(())
    }
}

pub fn init(directory: &Path) -> io::Result<()> {
    fs::create_dir_all(directory)?;
    fs::set_permissions(directory, fs::Permissions::from_mode(0o700))?;
    let path = directory.join("bridge.jsonl");
    let file = open(&path)?;
    let bytes = file.metadata()?.len();
    OUTPUT
        .set(Mutex::new(Output { path, file, bytes }))
        .map_err(|_| io::Error::other("Bridge logging is already configured"))
}

pub(crate) struct ConnectionLog {
    session: String,
    client_session: Option<String>,
    peer: SocketAddr,
    started: Instant,
    pub stage: &'static str,
    pub sent: u64,
    pub received: u64,
}

impl ConnectionLog {
    pub fn new(peer: SocketAddr) -> Self {
        Self {
            session: format!(
                "{}-{}-{}",
                millis(),
                std::process::id(),
                NEXT.fetch_add(1, Ordering::Relaxed)
            ),
            peer,
            client_session: None,
            started: Instant::now(),
            stage: "accept",
            sent: 0,
            received: 0,
        }
    }

    pub fn event(&mut self, stage: &'static str) {
        self.stage = stage;
        self.write(None);
    }

    pub fn correlate(&mut self, session: &str) {
        if session.len() == 36
            && session.bytes().enumerate().all(|(i, byte)| {
                if matches!(i, 8 | 13 | 18 | 23) {
                    byte == b'-'
                } else {
                    byte.is_ascii_hexdigit()
                }
            })
        {
            self.client_session = Some(session.to_owned());
        }
    }

    pub fn failed(&self, error: &(dyn std::error::Error + 'static)) {
        self.write(Some(error));
    }

    fn record(&self, error: Option<&(dyn std::error::Error + 'static)>) -> Value {
        let mut value = json!({"source":"bridge", "session":self.session,
            "time_ms":millis(), "elapsed_ms":self.started.elapsed().as_millis() as u64,
            "peer":self.peer.to_string(), "stage":self.stage,
            "sent_bytes":self.sent, "received_bytes":self.received});
        if let Some(session) = &self.client_session {
            value["client_session"] = session.clone().into();
        }
        if let Some(error) = error {
            // Never serialize Display/Debug: protocol errors can contain client data.
            let mut current = Some(error);
            let mut code = None;
            let mut class = "protocol";
            for _ in 0..8 {
                let Some(error) = current else { break };
                if let Some(error) = error.downcast_ref::<io::Error>() {
                    class = "io";
                    code = error.raw_os_error();
                    break;
                }
                if error.is::<tokio::time::error::Elapsed>() {
                    class = "timeout";
                }
                if error.is::<rustls::Error>() {
                    class = "tls";
                }
                current = error.source();
            }
            value["error_class"] = class.into();
            if let Some(code) = code {
                value["error_code"] = code.into();
            }
        }
        value
    }

    fn write(&self, error: Option<&(dyn std::error::Error + 'static)>) {
        let mut line = self.record(error).to_string();
        line.push('\n');
        let _ = io::stderr().lock().write_all(line.as_bytes());
        if let Some(output) = OUTPUT.get() {
            if let Ok(mut output) = output.lock() {
                if let Err(error) = output.write(line.as_bytes()) {
                    eprintln!(
                        "Bridge log write failed (os error {:?})",
                        error.raw_os_error()
                    );
                }
            }
        }
    }
}

fn millis() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis() as u64
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn errors_preserve_codes_without_copying_error_text() {
        let mut log = ConnectionLog::new("127.0.0.1:1234".parse().unwrap());
        log.stage = "udp_send";
        let record = log.record(Some(&io::Error::from_raw_os_error(32)));
        assert_eq!(record["error_code"], 32);
        assert_eq!(record["stage"], "udp_send");
        let error = io::Error::other("Authorization: Bearer SECRET chat text private_key");
        let record = log.record(Some(&error)).to_string();
        assert!(!record.contains("SECRET"));
        assert!(!record.contains("Authorization"));
        assert!(!record.contains("private_key"));
        log.correlate("Authorization: Bearer SECRET");
        assert!(log.record(None).get("client_session").is_none());
        log.correlate("bbbbbbbb-1111-2222-3333-aaaaaaaaaaaa");
        assert_eq!(
            log.record(None)["client_session"],
            "bbbbbbbb-1111-2222-3333-aaaaaaaaaaaa"
        );
    }

    #[test]
    fn rotates_with_private_permissions_and_only_one_previous_file() {
        let directory = std::env::current_dir()
            .unwrap()
            .join(format!(".logging-test-{}", std::process::id()));
        fs::create_dir(&directory).unwrap();
        let path = directory.join("bridge.jsonl");
        let file = open(&path).unwrap();
        let mut output = Output {
            path: path.clone(),
            file,
            bytes: LIMIT,
        };
        output.write(b"first\n").unwrap();
        output.bytes = LIMIT;
        output.write(b"second\n").unwrap();
        assert_eq!(fs::read_to_string(&path).unwrap(), "second\n");
        assert_eq!(
            fs::read_to_string(path.with_extension("previous.jsonl")).unwrap(),
            "first\n"
        );
        assert_eq!(
            fs::metadata(path).unwrap().permissions().mode() & 0o777,
            0o600
        );
        assert_eq!(fs::read_dir(&directory).unwrap().count(), 2);
        fs::remove_dir_all(directory).unwrap();
    }
}
