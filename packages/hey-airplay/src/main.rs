use clap::{Parser, Subcommand};
use hey_airplay::{Request, directory, options, request};
use serde_json::{Value, json};
use std::{
    fs,
    io::{self, Read, Write},
    os::unix::process::CommandExt,
    path::PathBuf,
    process::{Command, Stdio},
    time::{Duration, Instant},
};

#[derive(Parser)]
#[command(
    version,
    about = "Project conversation images to an AirPlay TV. Off until enabled per thread."
)]
struct Cli {
    #[command(subcommand)]
    action: Action,
}

#[derive(Subcommand)]
enum Action {
    /// Discover receivers on this machine's local network.
    Discover,
    /// Pair once. Enter the TV's PIN (or AirPlay password) on stdin.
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
            hey_airplay::private_directory(&root)?;
            let devices = tvpipe::discover_with(&options(&root), Duration::from_secs(3))
                .map_err(io::Error::other)?;
            let target = hey_airplay::select(&devices, &target)?.name;
            let mut input_error = None;
            let paired = tvpipe::pair_with(&target, &options(&root), |pin| {
                eprintln!(
                    "{} for {}: ",
                    if pin.password {
                        "AirPlay password"
                    } else {
                        "PIN shown on the TV"
                    },
                    target
                );
                match read_pin() {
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
        unsafe {
            libc::tcsetattr(0, libc::TCSANOW, &hidden);
        }
    }
    let mut line = String::new();
    let result = io::stdin().read_line(&mut line);
    if let Some(original) = original {
        unsafe {
            libc::tcsetattr(0, libc::TCSANOW, &original);
        }
        eprintln!();
    }
    result?;
    io::stderr().flush()?;
    if line.is_empty() {
        return Err(io::Error::other("No pairing PIN received"));
    }
    Ok(line.trim_end_matches(['\r', '\n']).to_owned())
}
