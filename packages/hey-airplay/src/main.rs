use clap::{Parser, Subcommand};
use hey_airplay::{Request, directory, options, request};
use serde_json::{Value, json};
use std::{
    fs,
    io::{self, BufRead, Read, Write},
    net::Shutdown,
    os::{
        fd::FromRawFd,
        unix::{net::UnixStream, process::CommandExt},
    },
    path::PathBuf,
    process::{Command, Stdio},
    time::{Duration, Instant},
};

#[derive(Parser)]
#[command(
    version,
    about = "Project conversation images to an AirPlay TV. Off until enabled per thread.",
    after_help = "Use the exact receiver name from discover. --thread defaults to HEY_BOSS_CHAT_ID; otherwise supply the actual Hey Boss conversation ID. Enabling a thread projects new show_media images; it never replays earlier images."
)]
struct Cli {
    #[command(subcommand)]
    action: Action,
}

#[derive(Subcommand)]
enum Action {
    /// Discover receivers on this machine's local network.
    Discover,
    /// Pair once. Hey Boss requests the code privately; standalone use reads stdin.
    #[command(
        after_help = "Pair when projection reports pairing is required. Hey Boss opens a private dialog after the receiver requests its code; enter it there, never in arguments or chat. Wait for paired: true before retrying the image. Cancellation ends the attempt; do not automatically ask again."
    )]
    Pair { target: String },
    /// Enable or switch this thread's receiver. Does not project old images.
    On {
        target: String,
        #[arg(long, env = "HEY_BOSS_CHAT_ID")]
        thread: String,
    },
    /// Stop projection and return to screen-only display for this thread.
    #[command(visible_alias = "stop")]
    Off {
        #[arg(long, env = "HEY_BOSS_CHAT_ID")]
        thread: String,
    },
    /// Show this thread's configuration and live projection state.
    Status {
        #[arg(long, env = "HEY_BOSS_CHAT_ID")]
        thread: String,
    },
    /// Display a PNG, JPEG or SVG file (or - for stdin) in an enabled thread.
    Show {
        file: PathBuf,
        #[arg(long, env = "HEY_BOSS_CHAT_ID")]
        thread: String,
    },
    /// Clear the TV; leave this thread enabled for its next image.
    Hide {
        #[arg(long, env = "HEY_BOSS_CHAT_ID")]
        thread: String,
    },
    /// Stop all live sessions and the local service. Retain thread configuration.
    Shutdown,
    #[command(hide = true)]
    Serve,
}

fn main() {
    if let Err(e) = run() {
        eprintln!("hey-airplay: {e}");
        std::process::exit(1);
    }
}

fn run() -> io::Result<()> {
    let cli = Cli::parse();
    let root = directory()?;
    let result = match cli.action {
        Action::Serve => return hey_airplay::serve(&root),
        Action::Discover => {
            let devices = tvpipe::discover_with(&options(&root), Duration::from_secs(3))
                .map_err(io::Error::other)?;
            let devices: Vec<Value> = devices
                .iter()
                .filter(|d| d.airplay.is_some())
                .map(|d| serde_json::from_str(&d.to_json()))
                .collect::<Result<_, _>>()?;
            json!(devices)
        }
        Action::Pair { target } => {
            let limit = libc::rlimit {
                rlim_cur: 0,
                rlim_max: 0,
            };
            unsafe {
                libc::setrlimit(libc::RLIMIT_CORE, &limit);
            }
            let mut channel = pairing_channel()?;
            hey_airplay::private_directory(&root)?;
            let devices = tvpipe::discover_with(&options(&root), Duration::from_secs(3))
                .map_err(io::Error::other)?;
            let target = hey_airplay::select(&devices, &target)?.name;
            let mut input_error = None;
            let paired = tvpipe::pair_with(&target, &options(&root), |pin| {
                let input = if let Some(channel) = channel.as_mut() {
                    private_pin(channel, &target, pin.password)
                } else {
                    eprintln!(
                        "{} for {}: ",
                        if pin.password {
                            "AirPlay password"
                        } else {
                            "PIN shown on the TV"
                        },
                        target
                    );
                    read_pin()
                };
                match input {
                    Ok(pin) => Some(pin),
                    Err(e) => {
                        input_error = Some(e);
                        None
                    }
                }
            });
            if let Some(e) = input_error {
                return Err(e);
            }
            paired.map_err(io::Error::other)?;
            json!({"paired":true,"target":target})
        }
        action => {
            let (req, bytes) = match action {
                Action::On { target, thread } => (
                    Request::On {
                        target,
                        thread: checked_thread(thread)?,
                    },
                    Vec::new(),
                ),
                Action::Off { thread } => (
                    Request::Off {
                        thread: checked_thread(thread)?,
                    },
                    Vec::new(),
                ),
                Action::Status { thread } => (
                    Request::Status {
                        thread: checked_thread(thread)?,
                    },
                    Vec::new(),
                ),
                Action::Hide { thread } => (
                    Request::Hide {
                        thread: checked_thread(thread)?,
                    },
                    Vec::new(),
                ),
                Action::Show { file, thread } => {
                    let mut bytes = Vec::new();
                    let input: Box<dyn Read> = if file.as_os_str() == "-" {
                        Box::new(io::stdin())
                    } else {
                        Box::new(fs::File::open(file)?)
                    };
                    input
                        .take(hey_airplay::render::LIMIT as u64 + 1)
                        .read_to_end(&mut bytes)?;
                    if bytes.len() > hey_airplay::render::LIMIT {
                        return Err(io::Error::other("Image exceeds 12 MiB"));
                    }
                    (
                        Request::Show {
                            thread: checked_thread(thread)?,
                        },
                        bytes,
                    )
                }
                Action::Shutdown => (Request::Shutdown, Vec::new()),
                _ => unreachable!(),
            };
            // First contact boots a single service; competing starts lose its file lock.
            match request(&root, &req, &bytes) {
                Ok(value) => value,
                Err(e)
                    if matches!(
                        e.kind(),
                        io::ErrorKind::NotFound | io::ErrorKind::ConnectionRefused
                    ) =>
                {
                    if matches!(req, Request::Shutdown) {
                        return Ok(());
                    }
                    hey_airplay::private_directory(&root)?;
                    // Surface invalid saved configuration before detaching a service whose
                    // stderr is intentionally closed.
                    let _ = hey_airplay::Controller::open(&root)?;
                    let mut child = Command::new(std::env::current_exe()?)
                        .arg("serve")
                        .process_group(0)
                        .stdin(Stdio::null())
                        .stdout(Stdio::null())
                        .stderr(Stdio::null())
                        .spawn()?;
                    let deadline = Instant::now() + Duration::from_secs(5);
                    loop {
                        match request(&root, &req, &bytes) {
                            Ok(value) => break value,
                            Err(e)
                                if matches!(
                                    e.kind(),
                                    io::ErrorKind::NotFound | io::ErrorKind::ConnectionRefused
                                ) && Instant::now() < deadline =>
                            {
                                // Another client may have started the winning service.
                                let _ = child.try_wait()?;
                                std::thread::sleep(Duration::from_millis(50));
                            }
                            Err(e) => return Err(e),
                        }
                    }
                }
                Err(e) => return Err(e),
            }
        }
    };
    println!("{}", serde_json::to_string_pretty(&result)?);
    Ok(())
}

fn pairing_channel() -> io::Result<Option<UnixStream>> {
    let Some(fd) = std::env::var_os("HEY_AIRPLAY_PAIR_FD") else {
        return Ok(None);
    };
    let invalid = || io::Error::other("Invalid private pairing channel");
    let fd: i32 = fd
        .to_str()
        .ok_or_else(invalid)?
        .parse()
        .map_err(|_| invalid())?;
    if fd < 3 || unsafe { libc::fcntl(fd, libc::F_SETFD, libc::FD_CLOEXEC) } == -1 {
        return Err(invalid());
    }
    Ok(Some(unsafe { UnixStream::from_raw_fd(fd) }))
}

fn private_pin(channel: &mut UnixStream, target: &str, password: bool) -> io::Result<String> {
    // The receiver has already requested its code. The parent can now show the private dialog.
    serde_json::to_writer(&mut *channel, &json!({"target":target,"password":password}))?;
    channel.shutdown(Shutdown::Write)?;
    let mut bytes = Vec::new();
    Read::by_ref(channel)
        .take(6 * 65536 + 3)
        .read_to_end(&mut bytes)?;
    let invalid = || {
        io::Error::other("No valid pairing code received; do not retry without user authorization")
    };
    let pin: String = serde_json::from_slice(&bytes).map_err(|_| invalid())?;
    if pin.is_empty() || pin.len() > 65536 || pin.contains('\0') {
        return Err(invalid());
    }
    Ok(pin)
}

fn checked_thread(thread: String) -> io::Result<String> {
    if thread.trim().is_empty() || thread.len() > 256 {
        return Err(io::Error::other(
            "A nonempty thread ID (at most 256 bytes) is required",
        ));
    }
    Ok(thread)
}

fn read_pin() -> io::Result<String> {
    // Keep interactive credentials out of terminal scrollback. Piped secret files work too.
    let mut saved = std::mem::MaybeUninit::<libc::termios>::uninit();
    let terminal = unsafe { libc::tcgetattr(0, saved.as_mut_ptr()) == 0 };
    let original = terminal.then(|| unsafe { saved.assume_init() });
    if let Some(mut hidden) = original {
        hidden.c_lflag &= !libc::ECHO;
        if unsafe { libc::tcsetattr(0, libc::TCSANOW, &hidden) } == -1 {
            return Err(io::Error::last_os_error());
        }
    }
    let mut line = String::new();
    let result = io::stdin().lock().take(65539).read_line(&mut line);
    if let Some(original) = original {
        unsafe {
            libc::tcsetattr(0, libc::TCSANOW, &original);
        }
        eprintln!();
    }
    result?;
    io::stderr().flush()?;
    let pin = line.trim_end_matches(['\r', '\n']);
    if pin.is_empty() || pin.len() > 65536 || pin.contains('\0') {
        return Err(io::Error::other(
            "Pairing code must be nonempty, without NUL, and at most 64 KiB",
        ));
    }
    Ok(pin.to_owned())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn private_pairing_preserves_leading_zeros_and_password_bytes() {
        for (pin, password) in [("007042", false), ("  p'\"$word\\\n雪  ", true)] {
            let (mut channel, mut parent) = UnixStream::pair().unwrap();
            let worker = std::thread::spawn(move || {
                let request: Value = serde_json::from_reader(&mut parent).unwrap();
                assert_eq!(
                    request,
                    json!({"target":"Living Room (2)","password":password})
                );
                serde_json::to_writer(&mut parent, pin).unwrap();
                parent.shutdown(Shutdown::Write).unwrap();
            });
            assert_eq!(
                private_pin(&mut channel, "Living Room (2)", password).unwrap(),
                pin
            );
            worker.join().unwrap();
        }
    }

    #[test]
    fn private_pairing_rejects_cancellation_and_malformed_secrets_without_echoing() {
        for reply in [
            "",
            "007042",
            "\"\"",
            "\"private-value\\u0000\"",
            "{\"code\":\"private-value\"}",
        ] {
            let (mut channel, mut parent) = UnixStream::pair().unwrap();
            let worker = std::thread::spawn(move || {
                let _: Value = serde_json::from_reader(&mut parent).unwrap();
                parent.write_all(reply.as_bytes()).unwrap();
                parent.shutdown(Shutdown::Write).unwrap();
            });
            let error = private_pin(&mut channel, "TV", false)
                .unwrap_err()
                .to_string();
            assert!(!error.contains("private-value"));
            assert!(!error.contains("007042"));
            assert!(error.contains("do not retry"));
            worker.join().unwrap();
        }
    }
}
