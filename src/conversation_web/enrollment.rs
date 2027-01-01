use super::*;
use base64::{Engine, engine::general_purpose::STANDARD};
use std::{
    net::Ipv4Addr,
    os::unix::fs::PermissionsExt,
    path::PathBuf,
    process::{Command, Stdio},
    sync::Mutex,
    time::{Duration, Instant},
};

/// Infrastructure is configured once on the Mac, never on individual phones.
#[derive(serde::Deserialize, serde::Serialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Config {
    bridge_url: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    local_url: Option<String>,
    router_ssh: String,
    #[serde(default = "interface")]
    interface: String,
    backend_address: Ipv4Addr,
    #[serde(skip_serializing_if = "Option::is_none")]
    vpn: Option<Vpn>,
}
#[derive(serde::Deserialize, serde::Serialize)]
#[serde(deny_unknown_fields)]
struct Vpn {
    interface: String,
    endpoint: String,
}
fn interface() -> String {
    "wg0".into()
}
impl Config {
    pub(super) fn read(path: &Path) -> io::Result<Self> {
        let config: Self = serde_json::from_slice(&fs::read(path)?)?;
        if let Some(vpn) = &config.vpn {
            let endpoint = reqwest::Url::parse(&vpn.endpoint).map_err(io::Error::other)?;
            if endpoint.scheme() != "udp"
                || endpoint.host_str().is_none()
                || endpoint.port().is_none_or(|port| port == 0)
                || !endpoint.username().is_empty()
                || endpoint.password().is_some()
                || !endpoint.path().is_empty()
                || endpoint.query().is_some()
                || endpoint.fragment().is_some()
                || vpn.endpoint.chars().any(char::is_whitespace)
                || vpn.interface.is_empty()
                || vpn.interface.len() > 15
                || vpn.interface == config.interface
                || !vpn
                    .interface
                    .bytes()
                    .all(|b| b.is_ascii_alphanumeric() || b"_-".contains(&b))
            {
                return Err(io::Error::other(
                    "Use a separate WireGuard interface and udp://host:port for the native VPN",
                ));
            }
        }
        let url = reqwest::Url::parse(&config.bridge_url).map_err(io::Error::other)?;
        if let Some(host) = url.host_str() {
            let public = match host.trim_matches(['[', ']']).parse::<std::net::IpAddr>() {
                Ok(std::net::IpAddr::V4(ip)) => !ip.is_private() && !ip.is_loopback(),
                Ok(std::net::IpAddr::V6(ip)) => !ip.is_unique_local() && !ip.is_loopback(),
                Err(_) => false,
            };
            if public {
                return Err(io::Error::other(
                    "Use a private bridge or an outbound relay hostname",
                ));
            }
        }
        if url
            .host_str()
            .is_some_and(|host| host.eq_ignore_ascii_case("YOUR_BRIDGE_HOST"))
        {
            return Err(io::Error::other(
                "Replace YOUR_BRIDGE_HOST with your actual WSS bridge hostname",
            ));
        }
        if url.scheme() != "wss"
            || url.host_str().is_none()
            || !url.username().is_empty()
            || url.password().is_some()
            || url.fragment().is_some()
            || config.router_ssh.is_empty()
            || config.router_ssh.starts_with('-')
            || !config
                .router_ssh
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b"@._-:".contains(&b))
            || config.interface.is_empty()
            || config.interface.len() > 15
            || !config
                .interface
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b"_-".contains(&b))
        {
            return Err(io::Error::other(
                "Use a WSS bridge URL, SSH host/alias and WireGuard interface name",
            ));
        }
        if let Some(local) = &config.local_url {
            let host = url.host_str().unwrap();
            if host.trim_end_matches('.').ends_with(".local")
                || url.port() == Some(8443)
                || local.strip_suffix('/').unwrap_or(local) != format!("https://{host}:8443")
            {
                return Err(io::Error::other(
                    "Use the website hostname over HTTPS on port 8443 for local_url",
                ));
            }
        }
        Ok(config)
    }
    pub(super) fn website_origin(&self) -> String {
        let mut url = reqwest::Url::parse(&self.bridge_url).unwrap();
        url.set_scheme("https").unwrap();
        url.origin().ascii_serialization()
    }
    fn ssh(&self, script: &str) -> io::Result<String> {
        let mut child = Command::new("ssh")
            .args([
                "-oBatchMode=yes",
                "-oConnectTimeout=5",
                "-oServerAliveInterval=5",
                "-oServerAliveCountMax=1",
                "--",
                &self.router_ssh,
                "sh",
                "-s",
            ])
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()?;
        child.stdin.take().unwrap().write_all(script.as_bytes())?;
        let stdout = child.stdout.take().unwrap();
        let reader = std::thread::spawn(move || {
            let mut bytes = Vec::new();
            stdout
                .take(1024 * 1024)
                .read_to_end(&mut bytes)
                .map(|_| bytes)
        });
        let deadline = Instant::now() + Duration::from_secs(12);
        let status = loop {
            if let Some(status) = child.try_wait()? {
                break status;
            }
            if Instant::now() >= deadline {
                let _ = child.kill();
                let _ = child.wait();
                let _ = reader.join();
                return Err(io::Error::other("WireGuard router SSH timed out"));
            }
            std::thread::sleep(Duration::from_millis(25));
        };
        let bytes = reader
            .join()
            .map_err(|_| io::Error::other("Router output failed"))??;
        if !status.success() || bytes.len() >= 1024 * 1024 {
            return Err(io::Error::other(
                "Cannot manage WireGuard on the router; check SSH access and wg/ip permissions",
            ));
        }
        String::from_utf8(bytes).map_err(io::Error::other)
    }
    fn snapshot(&self, interface: &str) -> io::Result<Router> {
        Router::parse(&self.ssh(&format!("set -e\nwg show {interface} public-key\nip -o -4 addr show dev {interface}\nprintf '\\nPEERS\\n'\nwg show {interface} allowed-ips\n"))?)
    }
    fn add(&self, interface: &str, key: &str, address: Ipv4Addr) -> io::Result<()> {
        valid_key(key)?;
        self.ssh(&format!(
            "wg set {interface} peer '{key}' allowed-ips {address}/32\n"
        ))
        .map(|_| ())
    }
    fn remove(&self, interface: &str, key: &str) -> io::Result<()> {
        valid_key(key)?;
        self.ssh(&format!("wg set {interface} peer '{key}' remove\n"))
            .map(|_| ())
    }
}
pub(super) fn valid_key(key: &str) -> io::Result<()> {
    if STANDARD.decode(key).is_ok_and(|bytes| {
        bytes.len() == 32 && bytes.iter().any(|b| *b != 0) && STANDARD.encode(bytes) == key
    }) {
        Ok(())
    } else {
        Err(io::Error::other("Invalid WireGuard public key"))
    }
}
struct Router {
    public_key: String,
    address: Ipv4Addr,
    prefix: u32,
    peers: Vec<(String, Vec<(u32, u32)>)>,
}
fn cidr(text: &str) -> io::Result<(u32, u32)> {
    let (address, prefix) = text
        .split_once('/')
        .ok_or_else(|| io::Error::other("Missing router subnet"))?;
    let address: Ipv4Addr = address.parse().map_err(io::Error::other)?;
    let prefix: u32 = prefix.parse().map_err(io::Error::other)?;
    if prefix > 32 {
        return Err(io::Error::other("Invalid router subnet"));
    }
    Ok((u32::from(address), prefix))
}
fn contains(address: u32, network: u32, prefix: u32) -> bool {
    prefix == 0 || address >> (32 - prefix) == network >> (32 - prefix)
}
impl Router {
    fn parse(text: &str) -> io::Result<Self> {
        let (network, peers) = text
            .split_once("\nPEERS\n")
            .ok_or_else(|| io::Error::other("Incomplete router state"))?;
        let mut lines = network.lines();
        let public_key = lines.next().unwrap_or("").to_owned();
        valid_key(&public_key)?;
        let mut addresses = lines.flat_map(|line| {
            let words: Vec<_> = line.split_whitespace().collect();
            words
                .windows(2)
                .filter(|pair| pair[0] == "inet")
                .map(|pair| pair[1].to_owned())
                .collect::<Vec<_>>()
        });
        let (address, prefix) = cidr(&addresses.next().ok_or_else(|| {
            io::Error::other("Assign an IPv4 subnet to the router WireGuard interface first")
        })?)?;
        if addresses.next().is_some() || !(16..=30).contains(&prefix) {
            return Err(io::Error::other(
                "WireGuard interface needs one IPv4 subnet between /16 and /30",
            ));
        }
        let peers = peers
            .lines()
            .map(|line| {
                let mut fields = line.split_whitespace();
                let key = fields.next().unwrap_or("").to_owned();
                valid_key(&key)?;
                let ranges = fields
                    .flat_map(|s| s.split(','))
                    .filter(|s| !s.is_empty() && *s != "(none)" && !s.contains(':'))
                    .map(cidr)
                    .collect::<io::Result<Vec<_>>>()?;
                Ok((key, ranges))
            })
            .collect::<io::Result<Vec<_>>>()?;
        Ok(Self {
            public_key,
            address: address.into(),
            prefix,
            peers,
        })
    }
    fn available(&self, address: Ipv4Addr, key: &str) -> bool {
        address != self.address
            && self.peers.iter().all(|(peer, ranges)| {
                peer == key
                    || ranges
                        .iter()
                        .all(|&(net, prefix)| !contains(address.into(), net, prefix))
            })
    }
    fn check(&self, address: Ipv4Addr, key: &str) -> io::Result<()> {
        if !contains(address.into(), self.address.into(), self.prefix)
            || !self.available(address, key)
            || self
                .peers
                .iter()
                .any(|(peer, ranges)| peer == key && ranges != &vec![(address.into(), 32)])
        {
            return Err(io::Error::other(
                "Saved phone address conflicts with router configuration",
            ));
        }
        Ok(())
    }
}
pub(super) struct Enrollment {
    config: Config,
    db: Mutex<rusqlite::Connection>,
    provisioning: PathBuf,
    backend_url: String,
    ca_certificate: Option<String>,
}
impl Enrollment {
    pub(super) fn open(web: &Path, host: &str) -> io::Result<Option<Self>> {
        let path = web.join("router.json");
        if !path.exists() {
            return Ok(None);
        }
        let config = Config::read(&path)?;
        let path = web.join("devices.sqlite");
        use std::os::unix::fs::OpenOptionsExt;
        fs::OpenOptions::new()
            .create(true)
            .append(true)
            .mode(0o600)
            .open(&path)?;
        fs::set_permissions(&path, fs::Permissions::from_mode(0o600))?;
        let db = rusqlite::Connection::open(path).map_err(io::Error::other)?;
        db.execute_batch("CREATE TABLE IF NOT EXISTS devices (public_key TEXT PRIMARY KEY, address TEXT NOT NULL UNIQUE, token TEXT NOT NULL UNIQUE)").map_err(io::Error::other)?;
        db.execute_batch("CREATE TABLE IF NOT EXISTS vpn_devices (public_key TEXT PRIMARY KEY, address TEXT NOT NULL UNIQUE)").map_err(io::Error::other)?;
        db.execute_batch("CREATE TABLE IF NOT EXISTS app_pairing (id INTEGER PRIMARY KEY CHECK(id=1), hash BLOB, expires INTEGER NOT NULL, window INTEGER NOT NULL, attempts INTEGER NOT NULL)").map_err(io::Error::other)?;
        let ca_certificate = if web.join("https").try_exists()? {
            None
        } else {
            let ca = fs::read(web.join("Hey Boss Wi-Fi.cer"))?;
            let encoded = STANDARD.encode(ca);
            Some(format!(
                "-----BEGIN CERTIFICATE-----\n{}\n-----END CERTIFICATE-----\n",
                encoded
                    .as_bytes()
                    .chunks(64)
                    .map(|s| std::str::from_utf8(s).unwrap())
                    .collect::<Vec<_>>()
                    .join("\n")
            ))
        };
        Ok(Some(Self {
            config,
            db: Mutex::new(db),
            provisioning: web.join("devices.lock"),
            backend_url: format!("https://{host}/"),
            ca_certificate,
        }))
    }
    pub(super) fn website_origin(&self, origin: &str) -> bool {
        origin == self.config.website_origin()
    }
    pub(super) fn issue_app_code(&self, now: i64) -> io::Result<String> {
        let mut random = [0u8; 8];
        fs::File::open("/dev/urandom")?.read_exact(&mut random)?;
        let code: String = random
            .iter()
            .map(|b| b"0123456789ABCDEFGHJKMNPQRSTVWXYZ"[(b & 31) as usize] as char)
            .collect();
        self.db.lock().unwrap().execute(
            "INSERT INTO app_pairing VALUES (1,?1,?2,0,0) ON CONFLICT(id) DO UPDATE SET hash=excluded.hash, expires=excluded.expires",
            rusqlite::params![Sha256::digest(code.as_bytes()).as_slice(), now + 600],
        ).map_err(io::Error::other)?;
        Ok(code)
    }
    pub(super) fn app_attempt(&self, now: i64) -> io::Result<bool> {
        let mut db = self.db.lock().unwrap();
        let tx = db
            .transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)
            .map_err(io::Error::other)?;
        tx.execute(
            "INSERT OR IGNORE INTO app_pairing VALUES (1,NULL,0,0,0)",
            [],
        )
        .map_err(io::Error::other)?;
        tx.execute(
            "UPDATE app_pairing SET window=?1, attempts=0 WHERE id=1 AND (window<=?2 OR window>?1)",
            rusqlite::params![now, now.saturating_sub(60)],
        )
        .map_err(io::Error::other)?;
        let allowed = tx
            .execute(
                "UPDATE app_pairing SET attempts=attempts+1 WHERE id=1 AND attempts<10",
                [],
            )
            .map_err(io::Error::other)?
            == 1;
        tx.commit().map_err(io::Error::other)?;
        Ok(allowed)
    }
    pub(super) fn consume_app_code(&self, code: &str, now: i64) -> io::Result<bool> {
        let mut db = self.db.lock().unwrap();
        let tx = db
            .transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)
            .map_err(io::Error::other)?;
        use rusqlite::OptionalExtension;
        let saved: Option<(Option<Vec<u8>>, i64)> = tx
            .query_row(
                "SELECT hash, expires FROM app_pairing WHERE id=1",
                [],
                |row| Ok((row.get(0)?, row.get(1)?)),
            )
            .optional()
            .map_err(io::Error::other)?;
        let digest = Sha256::digest(code.as_bytes());
        let valid = saved.is_some_and(|(hash, expires)| {
            let hash = hash.unwrap_or_default();
            let difference = hash
                .iter()
                .zip(digest.iter())
                .fold(0u8, |diff, (a, b)| diff | std::hint::black_box(a ^ b));
            hash.len() == digest.len() && difference == 0 && now < expires
        });
        if valid {
            tx.execute("UPDATE app_pairing SET hash=NULL, expires=0 WHERE id=1", [])
                .map_err(io::Error::other)?;
        }
        tx.commit().map_err(io::Error::other)?;
        Ok(valid)
    }
    fn lock(&self) -> io::Result<fs::File> {
        use std::os::unix::fs::OpenOptionsExt;
        let file = fs::OpenOptions::new()
            .create(true)
            .append(true)
            .mode(0o600)
            .open(&self.provisioning)?;
        file.lock()?;
        Ok(file)
    }
    pub(super) fn revoke(&self, key: &str) -> io::Result<()> {
        self.revoke_with(key, || {
            let bridge = self.config.remove(&self.config.interface, key);
            let native: bool = self
                .db
                .lock()
                .unwrap()
                .query_row(
                    "SELECT EXISTS(SELECT 1 FROM vpn_devices WHERE public_key=?1)",
                    [key],
                    |row| row.get(0),
                )
                .map_err(io::Error::other)?;
            let vpn = self
                .config
                .vpn
                .as_ref()
                .filter(|_| native)
                .map(|vpn| self.config.remove(&vpn.interface, key))
                .transpose();
            bridge.and(vpn.map(|_| ()))
        })
    }
    fn revoke_with(&self, key: &str, remove: impl FnOnce() -> io::Result<()>) -> io::Result<()> {
        valid_key(key)?;
        let _provisioning = self.lock()?;
        let changed = self
            .db
            .lock()
            .unwrap()
            .execute(
                "UPDATE devices SET token=?1 WHERE public_key=?2",
                [format!("revoked:{key}"), key.to_owned()],
            )
            .map_err(io::Error::other)?;
        if changed == 0 {
            return Err(io::Error::other("This browser is not enrolled"));
        }
        remove().map_err(|error| {
            io::Error::other(format!(
                "Browser credential revoked; router peer removal will retry: {error}"
            ))
        })
    }
    pub(super) fn authenticated(&self, token: &str) -> bool {
        if token.len() != 64 {
            return false;
        }
        self.db
            .lock()
            .unwrap()
            .query_row("SELECT 1 FROM devices WHERE token=?1", [token], |_| Ok(()))
            .is_ok()
    }
    pub(super) fn owns(&self, token: &str, key: &str) -> bool {
        self.db
            .lock()
            .unwrap()
            .query_row(
                "SELECT 1 FROM devices WHERE token=?1 AND public_key=?2",
                [token, key],
                |_| Ok(()),
            )
            .is_ok()
    }
    pub(super) fn enroll(&self, key: &str) -> io::Result<Value> {
        valid_key(key)?;
        let _provisioning = self.lock()?;
        let router = self.config.snapshot(&self.config.interface)?;
        self.enroll_with(key, &router, |key, address| {
            self.config.add(&self.config.interface, key, address)
        })
    }
    pub(super) fn enroll_native(&self, key: &str) -> io::Result<Value> {
        let profile = self.enroll(key)?;
        let Some(vpn) = &self.config.vpn else {
            return Ok(profile);
        };
        let _provisioning = self.lock()?;
        let router = self.config.snapshot(&vpn.interface)?;
        self.native_profile_with(profile, &router, |key, address| {
            self.config.add(&vpn.interface, key, address)
        })
    }
    fn native_profile_with(
        &self,
        mut profile: Value,
        router: &Router,
        add: impl FnOnce(&str, Ipv4Addr) -> io::Result<()>,
    ) -> io::Result<Value> {
        use rusqlite::OptionalExtension;
        let vpn = self
            .config
            .vpn
            .as_ref()
            .ok_or_else(|| io::Error::other("Native VPN is not configured"))?;
        let key = profile["public_key"]
            .as_str()
            .ok_or_else(|| io::Error::other("Missing device key"))?;
        if !self.owns(profile["token"].as_str().unwrap_or(""), key) {
            return Err(io::Error::new(
                io::ErrorKind::PermissionDenied,
                "This device has been revoked",
            ));
        }
        let db = self.db.lock().unwrap();
        let saved: Option<String> = db
            .query_row(
                "SELECT address FROM vpn_devices WHERE public_key=?1",
                [key],
                |row| row.get(0),
            )
            .optional()
            .map_err(io::Error::other)?;
        let address = if let Some(saved) = saved {
            saved.parse().map_err(io::Error::other)?
        } else {
            if router.peers.iter().any(|(peer, _)| peer == key) {
                return Err(io::Error::other(
                    "This WireGuard key is already managed outside Conversations",
                ));
            }
            let start = u32::from(router.address) & (u32::MAX << (32 - router.prefix));
            let end = start | (u32::MAX >> router.prefix);
            let address = (start + 1..end)
                .map(Ipv4Addr::from)
                .find(|address| {
                    router.available(*address, key)
                        && !db
                            .query_row(
                                "SELECT EXISTS(SELECT 1 FROM vpn_devices WHERE address=?1)",
                                [address.to_string()],
                                |row| row.get::<_, bool>(0),
                            )
                            .unwrap_or(true)
                })
                .ok_or_else(|| io::Error::other("WireGuard subnet has no free phone addresses"))?;
            db.execute(
                "INSERT INTO vpn_devices VALUES (?1,?2)",
                [key, &address.to_string()],
            )
            .map_err(io::Error::other)?;
            address
        };
        router.check(address, key)?;
        drop(db);
        if !router.peers.iter().any(|(peer, _)| peer == key) {
            add(key, address)?;
        }
        profile["vpn"] = json!({"endpoint":vpn.endpoint,"router_public_key":router.public_key,"tunnel_address":address});
        Ok(profile)
    }
    fn enroll_with(
        &self,
        key: &str,
        router: &Router,
        add: impl FnOnce(&str, Ipv4Addr) -> io::Result<()>,
    ) -> io::Result<Value> {
        use rusqlite::OptionalExtension;
        let db = self.db.lock().unwrap();
        let saved: Option<(String, String)> = db
            .query_row(
                "SELECT address, token FROM devices WHERE public_key=?1",
                [key],
                |row| Ok((row.get(0)?, row.get(1)?)),
            )
            .optional()
            .map_err(io::Error::other)?;
        let (address, token) = if let Some((address, token)) = saved {
            if token.starts_with("revoked:") {
                return Err(io::Error::new(
                    io::ErrorKind::PermissionDenied,
                    "This browser has been revoked",
                ));
            }
            (
                address.parse::<Ipv4Addr>().map_err(io::Error::other)?,
                token,
            )
        } else {
            // Never adopt an externally managed peer or change its AllowedIPs.
            if router.peers.iter().any(|(peer, _)| peer == key) {
                return Err(io::Error::other(
                    "This WireGuard key is already managed outside Conversations",
                ));
            }
            let start = u32::from(router.address) & (u32::MAX << (32 - router.prefix));
            let end = start | (u32::MAX >> router.prefix);
            let address = (start + 1..end)
                .map(Ipv4Addr::from)
                .find(|address| {
                    router.available(*address, key)
                        && !db
                            .query_row(
                                "SELECT EXISTS(SELECT 1 FROM devices WHERE address=?1)",
                                [address.to_string()],
                                |r| r.get::<_, bool>(0),
                            )
                            .unwrap_or(true)
                })
                .ok_or_else(|| io::Error::other("WireGuard subnet has no free phone addresses"))?;
            let mut random = [0u8; 32];
            fs::File::open("/dev/urandom")?.read_exact(&mut random)?;
            let token = random
                .iter()
                .map(|b| format!("{b:02x}"))
                .collect::<String>();
            // Save before touching the router, so a lost response or restart reuses the allocation.
            db.execute(
                "INSERT INTO devices VALUES (?1,?2,?3)",
                [key, &address.to_string(), &token],
            )
            .map_err(io::Error::other)?;
            (address, token)
        };
        router.check(address, key)?;
        drop(db);
        if !router.peers.iter().any(|(peer, _)| peer == key) {
            add(key, address)?;
        }
        let mut profile = json!({"public_key":key,"bridge_url":self.config.bridge_url,"router_public_key":router.public_key,"tunnel_address":address,"backend_address":self.config.backend_address,"backend_url":self.backend_url,"token":token});
        if let Some(ca) = &self.ca_certificate {
            profile["ca_certificate"] = json!(ca);
        }
        if let Some(local) = &self.config.local_url {
            profile["local_url"] = json!(local);
        }
        Ok(profile)
    }
    pub(super) fn reconcile(&self) -> io::Result<()> {
        let _provisioning = self.lock()?;
        let db = self.db.lock().unwrap();
        let mut statement = db
            .prepare("SELECT public_key, address, token FROM devices")
            .map_err(io::Error::other)?;
        let devices = statement
            .query_map([], |row| {
                Ok((
                    row.get::<_, String>(0)?,
                    row.get::<_, String>(1)?,
                    row.get::<_, String>(2)?,
                ))
            })
            .map_err(io::Error::other)?
            .collect::<Result<Vec<_>, _>>()
            .map_err(io::Error::other)?;
        drop(statement);
        let mut interfaces = vec![(self.config.interface.as_str(), devices)];
        if let Some(vpn) = &self.config.vpn {
            let mut statement = db.prepare("SELECT d.public_key, v.address, d.token FROM devices d JOIN vpn_devices v USING(public_key)").map_err(io::Error::other)?;
            let devices = statement
                .query_map([], |row| {
                    Ok((
                        row.get::<_, String>(0)?,
                        row.get::<_, String>(1)?,
                        row.get::<_, String>(2)?,
                    ))
                })
                .map_err(io::Error::other)?
                .collect::<Result<Vec<_>, _>>()
                .map_err(io::Error::other)?;
            interfaces.push((vpn.interface.as_str(), devices));
        }
        drop(db);
        let mut failures = Vec::new();
        for (interface, devices) in interfaces {
            if devices.is_empty() {
                continue;
            }
            let router = self.config.snapshot(interface)?;
            for (key, address, token) in devices {
                let result = (|| {
                    if token.starts_with("revoked:") {
                        return if router.peers.iter().any(|(peer, _)| peer == &key) {
                            self.config.remove(interface, &key)
                        } else {
                            Ok(())
                        };
                    }
                    let address = address.parse().map_err(io::Error::other)?;
                    router.check(address, &key)?;
                    if !router.peers.iter().any(|(peer, _)| peer == &key) {
                        self.config.add(interface, &key, address)?;
                    }
                    Ok::<_, io::Error>(())
                })();
                if let Err(error) = result {
                    failures.push(format!("{address}: {error}"));
                }
            }
        }
        if failures.is_empty() {
            Ok(())
        } else {
            Err(io::Error::other(failures.join("; ")))
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn key(byte: u8) -> String {
        STANDARD.encode([byte; 32])
    }
    fn fixture() -> (tempfile::TempDir, Enrollment) {
        let directory = tempfile::tempdir_in(".").unwrap();
        fs::write(directory.path().join("router.json"), br#"{"bridge_url":"wss://bridge.example/tunnel","router_ssh":"root@router","backend_address":"192.168.1.20"}"#).unwrap();
        fs::write(directory.path().join("Hey Boss Wi-Fi.cer"), b"fixture").unwrap();
        let enrollment = Enrollment::open(directory.path(), "mac.local:4785")
            .unwrap()
            .unwrap();
        (directory, enrollment)
    }
    fn router(peers: &str) -> Router {
        Router::parse(&format!(
            "{}\n5: wg0 inet 10.77.0.1/24 scope global wg0\n\nPEERS\n{peers}",
            key(1)
        ))
        .unwrap()
    }
    #[test]
    fn native_vpn_preserves_browser_identity_and_retries_allocation() {
        let (_directory, mut enrollment) = fixture();
        enrollment.config.vpn = Some(Vpn {
            interface: "wghome".into(),
            endpoint: "udp://vpn.example:59347".into(),
        });
        let browser = enrollment
            .enroll_with(&key(2), &router(""), |_, _| Ok(()))
            .unwrap();
        let native = Router::parse(&format!(
            "{}\n5: wghome inet 10.78.0.1/24 scope global wghome\n\nPEERS\n{} 10.78.0.2/32\n",
            key(8),
            key(9)
        ))
        .unwrap();
        assert!(
            enrollment
                .native_profile_with(browser.clone(), &native, |_, _| Err(io::Error::other(
                    "router temporarily offline"
                )))
                .is_err()
        );
        let profile = enrollment
            .native_profile_with(browser.clone(), &native, |peer, address| {
                assert_eq!(peer, key(2));
                assert_eq!(address, Ipv4Addr::new(10, 78, 0, 3));
                Ok(())
            })
            .unwrap();
        assert_eq!(
            profile["vpn"],
            json!({"endpoint":"udp://vpn.example:59347","router_public_key":key(8),"tunnel_address":"10.78.0.3"})
        );
        let mut original = profile.clone();
        original.as_object_mut().unwrap().remove("vpn");
        assert_eq!(
            original, browser,
            "Adding native access must preserve the token, WSS peer, and cache identity"
        );
        let configured = Router::parse(&format!(
            "{}\n5: wghome inet 10.78.0.1/24 scope global wghome\n\nPEERS\n{} 10.78.0.3/32\n",
            key(8),
            key(2)
        ))
        .unwrap();
        assert_eq!(
            enrollment
                .native_profile_with(browser.clone(), &configured, |_, _| panic!(
                    "existing peer must be reused"
                ))
                .unwrap(),
            profile
        );
        enrollment.revoke_with(&key(2), || Ok(())).unwrap();
        assert!(
            enrollment
                .native_profile_with(browser, &native, |_, _| panic!(
                    "revoked peer must not return"
                ))
                .is_err()
        );
    }
    #[test]
    fn native_vpn_does_not_adopt_external_peers_or_conflicting_addresses() {
        let (_directory, mut enrollment) = fixture();
        enrollment.config.vpn = Some(Vpn {
            interface: "wghome".into(),
            endpoint: "udp://vpn.example:59347".into(),
        });
        let profile = enrollment
            .enroll_with(&key(2), &router(""), |_, _| Ok(()))
            .unwrap();
        let existing = router(&format!("{} 10.77.0.8/32", key(2)));
        assert!(
            enrollment
                .native_profile_with(profile.clone(), &existing, |_, _| panic!(
                    "external peer must not change"
                ))
                .is_err()
        );
        let first = enrollment
            .native_profile_with(profile.clone(), &router(""), |_, _| Ok(()))
            .unwrap();
        let conflict = router(&format!(
            "{} {}/32",
            key(9),
            first["vpn"]["tunnel_address"].as_str().unwrap()
        ));
        assert!(
            enrollment
                .native_profile_with(profile, &conflict, |_, _| panic!(
                    "address owner must not change"
                ))
                .is_err()
        );
    }
    #[test]
    fn native_vpn_configuration_requires_udp_and_a_separate_interface() {
        let (directory, _) = fixture();
        let path = directory.path().join("router.json");
        let mut config: Value = serde_json::from_slice(&fs::read(&path).unwrap()).unwrap();
        for endpoint in [
            "https://vpn.example:59347",
            "udp://vpn.example",
            "udp://vpn.example:0",
            "udp://user@vpn.example:59347",
            "udp://vpn.example:59347/tunnel",
            "udp://vpn.example:59347?key=secret",
        ] {
            config["vpn"] = json!({"endpoint":endpoint,"interface":"wghome"});
            fs::write(&path, serde_json::to_vec(&config).unwrap()).unwrap();
            assert!(Config::read(&path).is_err(), "{endpoint}");
        }
        config["vpn"] = json!({"endpoint":"udp://vpn.example:59347","interface":"wg0"});
        fs::write(&path, serde_json::to_vec(&config).unwrap()).unwrap();
        assert!(Config::read(&path).is_err());
        config["vpn"]["interface"] = json!("wghome");
        fs::write(&path, serde_json::to_vec(&config).unwrap()).unwrap();
        assert!(Config::read(&path).is_ok());
    }
    #[test]
    fn app_codes_expire_replace_and_consume_once_across_connections() {
        let (directory, enrollment) = fixture();
        let old = enrollment.issue_app_code(1000).unwrap();
        assert_eq!(old.len(), 8);
        assert!(
            old.bytes()
                .all(|b| b"0123456789ABCDEFGHJKMNPQRSTVWXYZ".contains(&b))
        );
        let code = enrollment.issue_app_code(1000).unwrap();
        assert!(!enrollment.consume_app_code(&old, 1001).unwrap());
        assert!(!enrollment.consume_app_code("invalid", 1001).unwrap());
        assert!(
            !fs::read(directory.path().join("devices.sqlite"))
                .unwrap()
                .windows(code.len())
                .any(|window| window == code.as_bytes())
        );
        assert!(!enrollment.consume_app_code(&code, 1600).unwrap());
        let code = enrollment.issue_app_code(2000).unwrap();
        let connections: Vec<_> = (0..8)
            .map(|_| {
                Enrollment::open(directory.path(), "mac.local:4785")
                    .unwrap()
                    .unwrap()
            })
            .collect();
        let barrier = std::sync::Barrier::new(connections.len());
        let successes = std::thread::scope(|scope| {
            let threads: Vec<_> = connections
                .iter()
                .map(|e| {
                    scope.spawn(|| {
                        barrier.wait();
                        e.consume_app_code(&code, 2599).unwrap()
                    })
                })
                .collect();
            threads
                .into_iter()
                .map(|thread| usize::from(thread.join().unwrap()))
                .sum::<usize>()
        });
        assert_eq!(successes, 1);
        assert!(!enrollment.consume_app_code(&code, 2599).unwrap());
        assert_eq!(
            fs::metadata(directory.path().join("devices.sqlite"))
                .unwrap()
                .permissions()
                .mode()
                & 0o777,
            0o600
        );
    }
    #[test]
    fn app_rate_limit_survives_issuance_and_restart() {
        let (directory, enrollment) = fixture();
        for _ in 0..10 {
            assert!(enrollment.app_attempt(1000).unwrap());
        }
        enrollment.issue_app_code(1000).unwrap();
        assert!(!enrollment.app_attempt(1059).unwrap());
        let reopened = Enrollment::open(directory.path(), "mac.local:4785")
            .unwrap()
            .unwrap();
        assert!(!reopened.app_attempt(1059).unwrap());
        assert!(reopened.app_attempt(1060).unwrap());
    }
    #[test]
    fn app_exchange_rejects_public_peers_before_consuming_or_counting() {
        let (_directory, enrollment) = fixture();
        let code = enrollment
            .issue_app_code(super::super::pair_app::now())
            .unwrap();
        for peer in [
            "203.0.113.2:3456",
            "[2001:db8::1]:3456",
            "[::ffff:203.0.113.2]:3456",
        ] {
            let req = tiny_http::TestRequest::new()
                .with_https()
                .with_method(Method::Post)
                .with_path("/exchange")
                .with_remote_addr(peer.parse().unwrap())
                .with_header(header("Host", "mac.local:4785"))
                .with_header(header("Origin", "https://mac.local:4785"))
                .with_header(header("Content-Type", "application/json"));
            super::super::pair_app::exchange(req.into(), "mac.local:4785", &enrollment, |_| {
                panic!("Public peer reached enrollment")
            })
            .unwrap();
        }
        let attempts: i64 = enrollment
            .db
            .lock()
            .unwrap()
            .query_row("SELECT attempts FROM app_pairing", [], |row| row.get(0))
            .unwrap();
        assert_eq!(attempts, 0);
        assert!(
            enrollment
                .consume_app_code(&code, super::super::pair_app::now())
                .unwrap()
        );
    }
    #[test]
    fn app_exchange_http_checks_and_matching_profile() {
        let (_directory, enrollment) = fixture();
        let code = enrollment
            .issue_app_code(super::super::pair_app::now())
            .unwrap();
        let body = json!({"code":code,"public_key":key(2)}).to_string();
        let bad_code = json!({"code":"00000000","public_key":key(2)}).to_string();
        let invalid_key = json!({"code":code,"public_key":"invalid"}).to_string();
        let oversized = " ".repeat(4097);
        let host = "mac.local:4785";
        let origin = "https://mac.local:4785";
        let cases = [
            (
                "wrong.local:4785",
                origin,
                "application/json",
                body.as_str(),
                403,
            ),
            (
                "MAC.local:4785",
                origin,
                "application/json",
                body.as_str(),
                403,
            ),
            (
                host,
                "https://other.local:4785",
                "application/json",
                body.as_str(),
                403,
            ),
            (host, "", "application/json", body.as_str(), 403),
            (host, origin, "text/plain", body.as_str(), 415),
            (host, origin, "application/json", oversized.as_str(), 413),
            (host, origin, "application/json", "{}", 400),
            (host, origin, "application/json", invalid_key.as_str(), 400),
            (host, origin, "application/json", bad_code.as_str(), 403),
            (
                host,
                origin,
                "application/json; charset=utf-8",
                body.as_str(),
                200,
            ),
            (host, origin, "application/json", body.as_str(), 403),
            (host, origin, "application/json", body.as_str(), 403),
            (host, origin, "application/json", body.as_str(), 403),
            (host, origin, "application/json", body.as_str(), 403),
            (host, origin, "application/json", body.as_str(), 429),
        ];
        let server = Server::http("127.0.0.1:0").unwrap();
        let url = format!("http://{}/exchange", server.server_addr());
        std::thread::scope(|scope| {
            scope.spawn(|| {
                for _ in 0..cases.len() {
                    let req = server
                        .recv_timeout(Duration::from_secs(5))
                        .unwrap()
                        .unwrap();
                    super::super::pair_app::exchange(req, host, &enrollment, |key| {
                        valid_key(key)?;
                        enrollment.enroll_with(key, &router(""), |added_key, address| {
                            assert_eq!(added_key, key);
                            assert_eq!(address.to_string(), "10.77.0.2");
                            Ok(())
                        })
                    })
                    .unwrap();
                }
            });
            let client = reqwest::blocking::Client::builder()
                .timeout(Duration::from_secs(3))
                .build()
                .unwrap();
            for (host, origin, mime, body, status) in cases {
                let response = client
                    .post(&url)
                    .header("Host", host)
                    .header("Origin", origin)
                    .header("Content-Type", mime)
                    .body(body.to_owned())
                    .send()
                    .unwrap();
                assert_eq!(response.status().as_u16(), status);
                assert!(response.headers().get("Set-Cookie").is_none());
                assert!(
                    response
                        .headers()
                        .get("Access-Control-Allow-Origin")
                        .is_none()
                );
                let bytes = response.bytes().unwrap();
                if status == 200 {
                    assert!(bytes.len() <= 65536);
                    let profile: Value = serde_json::from_slice(&bytes).unwrap();
                    assert_eq!(profile["public_key"], key(2));
                    assert!(profile.get("private_key").is_none());
                    assert!(enrollment.owns(profile["token"].as_str().unwrap(), &key(2)));
                }
            }
        });
    }
    #[test]
    fn app_exchange_failures_require_a_fresh_code() {
        for oversized in [false, true] {
            let (_directory, enrollment) = fixture();
            let code = enrollment
                .issue_app_code(super::super::pair_app::now())
                .unwrap();
            let body = json!({"code":code,"public_key":key(2)}).to_string();
            let server = Server::http("127.0.0.1:0").unwrap();
            let url = format!("http://{}/exchange", server.server_addr());
            std::thread::scope(|scope| {
                scope.spawn(|| {
                    for _ in 0..2 {
                        let req = server
                            .recv_timeout(Duration::from_secs(5))
                            .unwrap()
                            .unwrap();
                        super::super::pair_app::exchange(
                            req,
                            "mac.local:4785",
                            &enrollment,
                            |_| {
                                if oversized {
                                    Ok(json!({"value":"x".repeat(65536)}))
                                } else {
                                    Err(io::Error::other("router failure with sensitive detail"))
                                }
                            },
                        )
                        .unwrap();
                    }
                });
                let client = reqwest::blocking::Client::builder()
                    .timeout(Duration::from_secs(3))
                    .build()
                    .unwrap();
                for status in [503, 403] {
                    let response = client
                        .post(&url)
                        .header("Host", "mac.local:4785")
                        .header("Origin", "https://mac.local:4785")
                        .header("Content-Type", "application/json")
                        .body(body.clone())
                        .send()
                        .unwrap();
                    assert_eq!(response.status().as_u16(), status);
                    let text = response.text().unwrap();
                    assert!(!text.contains("sensitive detail"));
                    if status == 503 {
                        assert!(text.contains("--pair-app for a fresh code"));
                    }
                }
            });
        }
    }
    #[test]
    fn managed_https_omits_legacy_private_root() {
        let (dir, old) = fixture();
        let router = router("");
        let make = |e: &Enrollment| e.enroll_with(&key(2), &router, |_, _| Ok(())).unwrap();
        assert!(make(&old)["ca_certificate"].is_string());
        drop(old);
        fs::create_dir(dir.path().join("https")).unwrap();
        let new = Enrollment::open(dir.path(), "chat.example.com:4785")
            .unwrap()
            .unwrap();
        let profile = make(&new);
        assert_eq!(profile["backend_url"], "https://chat.example.com:4785/");
        assert!(profile.get("ca_certificate").is_none());
    }
    #[test]
    fn revocation_survives_router_failure_restart_and_reenrollment() {
        let (directory, enrollment) = fixture();
        let router = router("");
        let first = enrollment
            .enroll_with(&key(2), &router, |_, _| Ok(()))
            .unwrap();
        let second = enrollment
            .enroll_with(&key(3), &router, |_, _| Ok(()))
            .unwrap();
        assert!(
            enrollment
                .revoke_with(&key(2), || Err(io::Error::other("Router offline")))
                .is_err()
        );
        assert!(!enrollment.authenticated(first["token"].as_str().unwrap()));
        assert!(enrollment.authenticated(second["token"].as_str().unwrap()));
        drop(enrollment);
        let reopened = Enrollment::open(directory.path(), "mac.local:4785")
            .unwrap()
            .unwrap();
        let error = reopened
            .enroll_with(&key(2), &router, |_, _| panic!("Revoked peer restored"))
            .unwrap_err();
        assert_eq!(error.kind(), io::ErrorKind::PermissionDenied);
        reopened.revoke_with(&key(2), || Ok(())).unwrap();
        reopened.revoke_with(&key(3), || Ok(())).unwrap();
        assert!(!reopened.authenticated(second["token"].as_str().unwrap()));
        assert!(
            reopened
                .revoke_with(&key(4), || panic!("Unmanaged peer removed"))
                .is_err()
        );
    }
    #[test]
    fn durable_enrollment_reuses_identity_after_router_failure_and_restart() {
        let (directory, enrollment) = fixture();
        let router = router("");
        assert!(
            enrollment
                .enroll_with(&key(2), &router, |_, _| Err(io::Error::other(
                    "SSH disconnected"
                )))
                .is_err()
        );
        let first = enrollment
            .enroll_with(&key(2), &router, |_, address| {
                assert_eq!(address.to_string(), "10.77.0.2");
                Ok(())
            })
            .unwrap();
        let second = enrollment
            .enroll_with(&key(3), &router, |_, _| Ok(()))
            .unwrap();
        assert_eq!(second["tunnel_address"], "10.77.0.3");
        assert_ne!(first["token"], second["token"]);
        assert!(enrollment.authenticated(first["token"].as_str().unwrap()));
        assert!(!enrollment.authenticated(&"0".repeat(64)));
        assert!(enrollment.owns(first["token"].as_str().unwrap(), &key(2)));
        assert!(!enrollment.owns(first["token"].as_str().unwrap(), &key(3)));
        drop(enrollment);
        let reopened = Enrollment::open(directory.path(), "mac.local:4785")
            .unwrap()
            .unwrap();
        assert_eq!(
            first,
            reopened
                .enroll_with(&key(2), &router, |_, _| Ok(()))
                .unwrap()
        );
        assert_eq!(
            fs::metadata(directory.path().join("devices.sqlite"))
                .unwrap()
                .permissions()
                .mode()
                & 0o777,
            0o600
        );
    }
    #[test]
    fn allocation_respects_other_peers_and_rejects_changed_allowed_ips() {
        let (_directory, enrollment) = fixture();
        let peer = key(8);
        let snapshot = router(&format!("{peer}\t10.77.0.0/29, fd77::2/128\n"));
        let saved = enrollment
            .enroll_with(&key(2), &snapshot, |_, _| Ok(()))
            .unwrap();
        assert_eq!(saved["tunnel_address"], "10.77.0.8");
        let conflict = router(&format!("{peer}\t10.77.0.8/32\n"));
        assert!(
            enrollment
                .enroll_with(&key(2), &conflict, |_, _| panic!("must not mutate router"))
                .is_err()
        );
        let changed = router(&format!("{}\t10.77.0.8/32 10.77.0.9/32\n", key(2)));
        assert!(
            enrollment
                .enroll_with(&key(2), &changed, |_, _| panic!(
                    "must not replace AllowedIPs"
                ))
                .is_err()
        );
        assert!(
            enrollment
                .enroll_with(&peer, &snapshot, |_, _| panic!(
                    "must not adopt external peer"
                ))
                .is_err()
        );
        let full = router(&format!("{peer}\t0.0.0.0/0\n"));
        assert!(
            enrollment
                .enroll_with(&key(3), &full, |_, _| panic!("no free addresses"))
                .is_err()
        );
    }
    #[test]
    fn invalid_router_input_cannot_become_a_shell_command() {
        for input in [
            "'; touch bad",
            "$(echo injected)",
            "AAAA",
            "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=",
        ] {
            assert!(valid_key(input).is_err());
        }
        for input in [
            "",
            "bad\nPEERS\n",
            &format!("{}\n5: wg0 inet 10.77.0.1/32\n\nPEERS\n", key(1)),
        ] {
            assert!(Router::parse(input).is_err());
        }
        let (directory, _) = fixture();
        for (name, value) in [
            ("local_url", "https://other.example:8443"),
            ("local_url", "https://bridge.example:8443/api"),
            ("local_url", "http://bridge.example:8443"),
            ("router_ssh", "-oProxyCommand=bad"),
            ("interface", "wg0;bad"),
            ("bridge_url", "ws://insecure.example/tunnel"),
            ("bridge_url", "wss://203.0.113.9/tunnel"),
            ("bridge_url", "wss://[2001:db8::1]/tunnel"),
            ("bridge_url", "wss://YOUR_BRIDGE_HOST/tunnel"),
        ] {
            let mut config = json!({"bridge_url":"wss://bridge.example/tunnel","router_ssh":"root@router","backend_address":"192.168.1.20"});
            config[name] = value.into();
            let path = directory.path().join("bad.json");
            fs::write(&path, config.to_string()).unwrap();
            assert!(Config::read(&path).is_err());
        }
    }
    #[test]
    fn lan_route_is_opt_in_and_private_backend_stays_unchanged() {
        let (directory, mut enrollment) = fixture();
        let profile = enrollment
            .enroll_with(&key(2), &router(""), |_, _| Ok(()))
            .unwrap();
        assert!(profile.get("local_url").is_none());
        let path = directory.path().join("router.json");
        let mut config = serde_json::to_value(&enrollment.config).unwrap();
        config["local_url"] = json!("https://bridge.example:8443");
        fs::write(&path, config.to_string()).unwrap();
        enrollment.config = Config::read(&path).unwrap();
        let updated = enrollment
            .enroll_with(&key(2), &router(""), |_, _| Ok(()))
            .unwrap();
        assert_eq!(updated["local_url"], config["local_url"]);
        assert_eq!(updated["backend_url"], profile["backend_url"]);
        assert_eq!(updated["token"], profile["token"]);
    }
    #[test]
    fn device_bearer_authentication_is_bound_to_local_origin_and_private_routes() {
        let (_directory, enrollment) = fixture();
        let profile = enrollment
            .enroll_with(&key(2), &router(""), |_, _| Ok(()))
            .unwrap();
        let bearer = format!("Bearer {}", profile["token"].as_str().unwrap());
        let cookie = format!(
            "__Host-conversations={}",
            profile["token"].as_str().unwrap()
        );
        let revoked = enrollment
            .enroll_with(&key(4), &router(""), |_, _| Ok(()))
            .unwrap();
        enrollment.revoke_with(&key(4), || Ok(())).unwrap();
        let revoked_cookie = format!(
            "__Host-conversations={}",
            revoked["token"].as_str().unwrap()
        );
        assert_eq!(profile["public_key"], key(2));
        let server = Server::http("127.0.0.1:0").unwrap();
        let url = format!("http://{}", server.server_addr());
        let cases = [
            ("/api", "https://mac.local:4785", "", cookie.as_str(), 500),
            (
                "/api",
                "https://mac.local:4785",
                "",
                revoked_cookie.as_str(),
                403,
            ),
            ("/api", "https://bridge.example", "", cookie.as_str(), 403),
            (
                "/api",
                "https://mac.local:4785",
                "Bearer wrong",
                "__Host-conversations=secret",
                403,
            ),
            (
                "/enroll",
                "https://mac.local:4785",
                bearer.as_str(),
                "",
                403,
            ),
            (
                "/enroll",
                "https://mac.local:4785",
                "",
                "__Host-conversations=secret",
                503,
            ),
            ("/enroll", "https://mac.local:4785", "", "", 403),
            ("/enroll", "https://wrong.example", bearer.as_str(), "", 403),
            (
                "/enroll",
                "https://mac.local:4785",
                "Bearer secret",
                "",
                403,
            ),
            ("/api", "https://mac.local:4785", bearer.as_str(), "", 500),
            ("/api", "https://wrong.example", bearer.as_str(), "", 403),
            ("/api", "https://bridge.example", bearer.as_str(), "", 500),
            (
                "/api",
                "https://bridge.example",
                "",
                "__Host-conversations=secret",
                403,
            ),
            (
                "/api",
                "https://bridge.example",
                "Bearer wrong",
                "__Host-conversations=secret",
                403,
            ),
            ("/api", "https://bridge.example/", bearer.as_str(), "", 403),
            (
                "/api",
                "https://bridge.example:444",
                bearer.as_str(),
                "",
                403,
            ),
            ("/api", "http://bridge.example", bearer.as_str(), "", 403),
            (
                "/api",
                "https://bridge.example.attacker.test",
                bearer.as_str(),
                "",
                403,
            ),
            (
                "/enroll",
                "https://bridge.example",
                bearer.as_str(),
                "__Host-conversations=secret",
                403,
            ),
            (
                "/pair",
                "https://bridge.example",
                bearer.as_str(),
                "__Host-conversations=secret",
                403,
            ),
        ];
        std::thread::scope(|scope| {
            scope.spawn(|| {
                for _ in 0..cases.len() {
                    let request = server
                        .recv_timeout(Duration::from_secs(5))
                        .unwrap()
                        .unwrap();
                    let _ = super::super::handle(
                        request,
                        "mac.local:4785",
                        "secret",
                        Path::new("absent-daemon.sock"),
                        Some(&enrollment),
                        &super::super::Release::new(b"{}", false),
                    );
                }
            });
            let client = reqwest::blocking::Client::builder()
                .timeout(Duration::from_secs(3))
                .build()
                .unwrap();
            for (path, origin, authorization, cookie, code) in cases {
                let response = client
                    .post(format!("{url}{path}"))
                    .header("Host", "mac.local:4785")
                    .header("Origin", origin)
                    .header("Authorization", authorization)
                    .header("Cookie", cookie)
                    .body(r#"{"public_key":"invalid","action":"state"}"#)
                    .send()
                    .unwrap();
                assert_eq!(response.status().as_u16(), code, "{path} {origin}");
                assert!(
                    !response
                        .text()
                        .unwrap()
                        .contains(profile["token"].as_str().unwrap())
                );
            }
        });
    }
}
