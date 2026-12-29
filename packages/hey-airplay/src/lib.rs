//! Authenticated AirPlay mirroring of still images, scoped to conversation IDs.
pub mod render;

use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::{
    collections::BTreeMap,
    fs::{self, OpenOptions},
    io::{self, BufRead, BufReader, Read, Write},
    net::Shutdown,
    os::{
        fd::AsRawFd,
        unix::{
            fs::{DirBuilderExt, OpenOptionsExt, PermissionsExt},
            net::{UnixListener, UnixStream},
        },
    },
    path::{Path, PathBuf},
    sync::{Arc, Mutex, mpsc},
    thread::{self, JoinHandle},
    time::Duration,
};

pub fn directory() -> io::Result<PathBuf> {
    Ok(
        PathBuf::from(std::env::var_os("HOME").ok_or_else(|| io::Error::other("HOME is missing"))?)
            .join(".hey-boss/airplay"),
    )
}

pub fn options(root: &Path) -> tvpipe::Options {
    tvpipe::Options::new().storage(tvpipe::Storage::dir(root.join("pairings")))
}

#[derive(Clone, Debug, Deserialize, Serialize, PartialEq, Eq)]
pub struct Target {
    pub name: String,
    pub id: String,
}

/// Select an exact, unambiguous friendly name. Audio-only receivers cannot project.
pub fn select(devices: &[tvpipe::Device], name: &str) -> io::Result<Target> {
    let matches: Vec<_> = devices
        .iter()
        .filter(|d| d.name.eq_ignore_ascii_case(name))
        .collect();
    if matches.len() != 1 {
        return Err(io::Error::other(format!(
            "Expected one receiver named {name:?}, found {}. Run discover for exact names.",
            matches.len()
        )));
    }
    let device = matches[0];
    let airplay = device
        .airplay
        .as_ref()
        .filter(|a| a.mirroring)
        .ok_or_else(|| {
            io::Error::other("This receiver does not advertise AirPlay screen mirroring")
        })?;
    if airplay.home_only {
        return Err(io::Error::other(
            "This receiver restricts AirPlay to Apple Home members",
        ));
    }
    Ok(Target {
        name: device.name.clone(),
        id: airplay
            .deviceid
            .clone()
            .unwrap_or_else(|| airplay.endpoint.instance.clone()),
    })
}

struct Update {
    frame: Vec<u8>,
    reply: mpsc::Sender<Result<(), String>>,
}

struct Projection {
    frames: mpsc::SyncSender<Update>,
    stop: tvpipe::Stopper,
    worker: Option<JoinHandle<()>>,
    error: Arc<Mutex<Option<String>>>,
}

impl Projection {
    fn start(root: &Path, target: &Target, frame: Vec<u8>) -> io::Result<Self> {
        let mut stream = tvpipe::stream(
            options(root)
                .to(format!("airplay:{}", target.name))
                .video(render::WIDTH, render::HEIGHT, 2, tvpipe::PixelFormat::Rgba)
                .reconnect(Duration::ZERO),
        )
        .map_err(|e| {
            if e.code() == Some("pairing-required") {
                io::Error::other(format!(
                    "{} requires pairing. In Hey Boss, run hey-boss chat airplay pair {:?} for private code entry, then resend this image.",
                    target.name, target.name
                ))
            } else {
                io::Error::other(e)
            }
        })?;
        if stream
            .write_video(&frame, stream.elapsed())
            .map_err(io::Error::other)?
            != tvpipe::Written::Queued
        {
            return Err(io::Error::other(
                "Receiver stopped accepting video before the first image",
            ));
        }
        let stop = stream.stopper();
        let error = Arc::new(Mutex::new(None));
        let errors = error.clone();
        let (frames, receiver) = mpsc::sync_channel::<Update>(1);
        let worker = thread::Builder::new()
            .name("airplay-image".into())
            .spawn(move || {
                let mut frame = frame;
                let mut pending: Option<mpsc::Sender<Result<(), String>>> = None;
                let result: io::Result<()> = (|| {
                    loop {
                        if stream.stopper().stopped()
                            || stream.state() == tvpipe::SessionState::Ended
                        {
                            break;
                        }
                        let written = stream
                            .write_video(&frame, stream.elapsed())
                            .map_err(io::Error::other)?;
                        if written == tvpipe::Written::Queued
                            && let Some(reply) = pending.take()
                        {
                            let _ = reply.send(Ok(()));
                        }
                        match receiver.recv_timeout(Duration::from_millis(500)) {
                            Ok(update) => {
                                frame = update.frame;
                                pending = Some(update.reply);
                            }
                            Err(mpsc::RecvTimeoutError::Timeout) => {}
                            Err(mpsc::RecvTimeoutError::Disconnected) => break,
                        }
                    }
                    stream.stop().map_err(io::Error::other)?;
                    Ok(())
                })();
                let error = match result {
                    Ok(()) => "Projection ended; send another image to reconnect".into(),
                    Err(e) => e.to_string(),
                };
                *errors.lock().unwrap() = Some(error.clone());
                if let Some(reply) = pending {
                    let _ = reply.send(Err(error));
                }
            })?;
        Ok(Self {
            frames,
            stop,
            worker: Some(worker),
            error,
        })
    }

    fn error(&self) -> Option<String> {
        self.error.lock().unwrap().clone().or_else(|| {
            self.worker
                .as_ref()
                .is_some_and(|worker| worker.is_finished())
                .then(|| "Projection worker stopped unexpectedly".into())
        })
    }

    fn update(&self, frame: Vec<u8>) -> io::Result<()> {
        let (reply, received) = mpsc::channel();
        self.frames
            .send(Update { frame, reply })
            .map_err(io::Error::other)?;
        received
            .recv_timeout(Duration::from_secs(5))
            .map_err(io::Error::other)?
            .map_err(io::Error::other)
    }
}

impl Drop for Projection {
    fn drop(&mut self) {
        self.stop.stop();
        if let Some(worker) = self.worker.take() {
            let _ = worker.join();
        }
    }
}

/// Persistent thread configuration and live sessions. Construction never projects.
pub struct Controller {
    root: PathBuf,
    targets: BTreeMap<String, Target>,
    sessions: BTreeMap<String, Projection>,
}

impl Controller {
    pub fn open(root: &Path) -> io::Result<Self> {
        let targets = match fs::read(root.join("threads.json")) {
            Ok(bytes) => serde_json::from_slice(&bytes)?,
            Err(e) if e.kind() == io::ErrorKind::NotFound => BTreeMap::new(),
            Err(e) => return Err(e),
        };
        Ok(Self {
            root: root.into(),
            targets,
            sessions: BTreeMap::new(),
        })
    }

    fn configure(&mut self, thread: &str, target: Option<Target>) -> io::Result<Value> {
        if let Some(target) = &target {
            if self
                .targets
                .iter()
                .any(|(id, other)| id != thread && other.id == target.id)
            {
                return Err(io::Error::other(
                    "This TV is enabled in another thread; turn that thread off first",
                ));
            }
            if self.targets.get(thread) == Some(target) {
                return Ok(self.status(thread));
            }
        }
        let mut targets = self.targets.clone();
        match target {
            Some(target) => {
                targets.insert(thread.into(), target);
            }
            None => {
                targets.remove(thread);
            }
        }
        private_directory(&self.root)?;
        let pending = self.root.join("threads.json.new");
        let mut file = OpenOptions::new()
            .create(true)
            .truncate(true)
            .write(true)
            .mode(0o600)
            .open(&pending)?;
        serde_json::to_writer(&mut file, &targets)?;
        file.sync_all()?;
        fs::rename(pending, self.root.join("threads.json"))?;
        self.targets = targets;
        self.sessions.remove(thread);
        Ok(self.status(thread))
    }

    pub fn enable(&mut self, thread: &str, name: &str) -> io::Result<Value> {
        let devices = tvpipe::discover_with(&options(&self.root), Duration::from_secs(3))
            .map_err(io::Error::other)?;
        self.configure(thread, Some(select(&devices, name)?))
    }

    pub fn disable(&mut self, thread: &str) -> io::Result<Value> {
        // A full disk must not keep the TV projecting when the user asks to stop.
        self.sessions.remove(thread);
        self.configure(thread, None).map_err(|e| {
            io::Error::other(format!(
                "Projection stopped, but the saved target could not be disabled: {e}"
            ))
        })
    }

    pub fn status(&self, thread: &str) -> Value {
        let error = self.sessions.get(thread).and_then(Projection::error);
        json!({"thread":thread,"enabled":self.targets.contains_key(thread),"target":self.targets.get(thread),
            "projecting":self.sessions.contains_key(thread) && error.is_none(),"error":error})
    }

    /// Update the same mirroring session. Disabled threads do no rendering or networking.
    pub fn show(&mut self, thread: &str, bytes: &[u8]) -> io::Result<Value> {
        let Some(target) = self.targets.get(thread) else {
            return Ok(self.status(thread));
        };
        let frame = render::render(bytes)?;
        if self
            .sessions
            .get(thread)
            .is_some_and(|s| s.error().is_some())
        {
            self.sessions.remove(thread);
        }
        if let Some(session) = self.sessions.get(thread) {
            session.update(frame)?;
        } else {
            // Check the saved identity against fresh discovery before connecting.
            let devices = tvpipe::discover_with(&options(&self.root), Duration::from_secs(3))
                .map_err(io::Error::other)?;
            let current = select(&devices, &target.name)?;
            if current.id != target.id {
                return Err(io::Error::other(
                    "Receiver identity changed; enable the target again",
                ));
            }
            self.sessions
                .insert(thread.into(), Projection::start(&self.root, target, frame)?);
        }
        Ok(self.status(thread))
    }

    /// Clear the TV but keep this thread enabled for its next image.
    pub fn hide(&mut self, thread: &str) -> Value {
        self.sessions.remove(thread);
        self.status(thread)
    }
}

#[derive(Debug, Serialize, Deserialize)]
#[serde(tag = "command", rename_all = "snake_case", deny_unknown_fields)]
pub enum Request {
    On { thread: String, target: String },
    Off { thread: String },
    Status { thread: String },
    Show { thread: String },
    Hide { thread: String },
    Shutdown,
}

pub fn private_directory(root: &Path) -> io::Result<()> {
    fs::DirBuilder::new()
        .recursive(true)
        .mode(0o700)
        .create(root)?;
    fs::set_permissions(root, fs::Permissions::from_mode(0o700))
}

pub fn request(root: &Path, request: &Request, bytes: &[u8]) -> io::Result<Value> {
    let mut socket = UnixStream::connect(root.join("control.sock"))?;
    socket.set_read_timeout(Some(Duration::from_secs(60)))?;
    socket.set_write_timeout(Some(Duration::from_secs(15)))?;
    serde_json::to_writer(&mut socket, request)?;
    socket.write_all(b"\n")?;
    socket.write_all(bytes)?;
    socket.shutdown(Shutdown::Write)?;
    let response: Value = serde_json::from_reader(socket.take(64 * 1024))?;
    if let Some(error) = response["failure"].as_str() {
        return Err(io::Error::other(error.to_owned()));
    }
    Ok(response)
}

/// Local, user-private IPC service. The process lock prevents competing owners.
pub fn serve(root: &Path) -> io::Result<()> {
    private_directory(root)?;
    let lock = OpenOptions::new()
        .create(true)
        .truncate(false)
        .write(true)
        .mode(0o600)
        .open(root.join("service.lock"))?;
    if unsafe { libc::flock(lock.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) } != 0 {
        return Err(io::Error::other("AirPlay service is already running"));
    }
    let path = root.join("control.sock");
    if path.exists() {
        fs::remove_file(&path)?;
    }
    let mut controller = Controller::open(root)?;
    let listener = UnixListener::bind(&path)?;
    let result = (|| {
        for socket in listener.incoming() {
            let mut socket = socket?;
            socket.set_read_timeout(Some(Duration::from_secs(10)))?;
            socket.set_write_timeout(Some(Duration::from_secs(10)))?;
            let mut shutdown = false;
            let result = (|| -> io::Result<Value> {
                let mut reader = BufReader::new(&socket);
                let mut header = String::new();
                reader.by_ref().take(8192).read_line(&mut header)?;
                if !header.ends_with('\n') {
                    return Err(io::Error::other("Invalid request header"));
                }
                let request: Request = serde_json::from_str(&header)?;
                match request {
                    Request::On { thread, target } => controller.enable(&thread, &target),
                    Request::Off { thread } => controller.disable(&thread),
                    Request::Status { thread } => Ok(controller.status(&thread)),
                    Request::Hide { thread } => Ok(controller.hide(&thread)),
                    Request::Show { thread } => {
                        let mut bytes = Vec::new();
                        reader
                            .take(render::LIMIT as u64 + 1)
                            .read_to_end(&mut bytes)?;
                        if bytes.len() > render::LIMIT {
                            return Err(io::Error::other("Image exceeds 12 MiB"));
                        }
                        controller.show(&thread, &bytes)
                    }
                    Request::Shutdown => {
                        shutdown = true;
                        Ok(json!({"stopped":true}))
                    }
                }
            })();
            let response = result.unwrap_or_else(|e| json!({"failure":e.to_string()}));
            if shutdown {
                controller.sessions.clear();
            }
            let _ = serde_json::to_writer(&mut socket, &response);
            if shutdown {
                break;
            }
        }
        Ok(())
    })();
    drop(controller);
    let _ = fs::remove_file(path);
    result
}

#[cfg(test)]
mod tests {
    use super::*;
    fn target(name: &str) -> Target {
        Target {
            name: name.into(),
            id: name.into(),
        }
    }

    #[test]
    fn discovery_requires_an_exact_unique_display() {
        let json = json!({"name":"Living Room TV", "addresses":["192.0.2.1"], "airplay":{
            "instance":"Living Room TV", "host":"tv.local", "address":"192.0.2.1", "port":7000,
            "deviceid":"AA:BB", "mirroring":true, "home_only":false,
            "password":false, "password_pin":false, "pin":true
        }});
        let device = tvpipe::Device::from_json(&json.to_string()).unwrap();
        assert_eq!(
            select(std::slice::from_ref(&device), "living room tv")
                .unwrap()
                .id,
            "AA:BB"
        );
        assert!(select(std::slice::from_ref(&device), "Living").is_err());
        assert!(select(&[device.clone(), device.clone()], "Living Room TV").is_err());
        let mut speaker = device.clone();
        speaker.airplay.as_mut().unwrap().mirroring = false;
        assert!(select(&[speaker], "Living Room TV").is_err());
        let mut restricted = device;
        restricted.airplay.as_mut().unwrap().home_only = true;
        assert!(select(&[restricted], "Living Room TV").is_err());
    }

    #[test]
    fn failed_save_retains_previous_configuration() {
        let dir = tempfile::tempdir_in(std::env::current_dir().unwrap()).unwrap();
        let mut controller = Controller::open(dir.path()).unwrap();
        controller.configure("chat", Some(target("TV"))).unwrap();
        fs::create_dir(dir.path().join("threads.json.new")).unwrap();
        assert!(controller.disable("chat").is_err());
        assert_eq!(controller.status("chat")["target"]["name"], "TV");
        assert_eq!(
            Controller::open(dir.path()).unwrap().status("chat")["enabled"],
            true
        );
    }

    #[test]
    fn defaults_off_and_isolates_threads() {
        let dir = tempfile::tempdir_in(std::env::current_dir().unwrap()).unwrap();
        let mut c = Controller::open(dir.path()).unwrap();
        assert_eq!(c.show("a", b"not even decoded").unwrap()["enabled"], false);
        c.configure("a", Some(target("TV"))).unwrap();
        assert_eq!(c.status("a")["enabled"], true);
        assert_eq!(c.show("b", b"not decoded").unwrap()["enabled"], false);
        assert!(c.configure("b", Some(target("TV"))).is_err());
        c.configure("a", Some(target("Bedroom"))).unwrap();
        c.configure("b", Some(target("TV"))).unwrap();
        c.disable("a").unwrap();
        assert_eq!(c.status("b")["enabled"], true);
        let restored = Controller::open(dir.path()).unwrap();
        assert_eq!(restored.status("a")["enabled"], false);
        assert_eq!(restored.status("b")["enabled"], true);
        assert_eq!(restored.status("b")["projecting"], false);
        assert_eq!(
            fs::metadata(dir.path().join("threads.json"))
                .unwrap()
                .permissions()
                .mode()
                & 0o777,
            0o600
        );
    }

    #[test]
    fn broken_configuration_is_not_silently_overwritten() {
        let dir = tempfile::tempdir_in(std::env::current_dir().unwrap()).unwrap();
        fs::write(dir.path().join("threads.json"), "broken").unwrap();
        assert!(Controller::open(dir.path()).is_err());
    }
}
