use clap::{Args, Subcommand};
use serde_json::{Value, json};
use std::{
    fs,
    io::{self, BufRead, BufReader, IsTerminal, Read, Write},
    net::Shutdown,
    os::unix::net::UnixStream,
    path::Path,
};

#[derive(Args)]
pub struct Exec {
    /// Message to send. Use - or omit to read stdin.
    prompt: Option<String>,
    /// Continue a saved Sol chat by ID.
    #[arg(long)]
    resume: Option<String>,
    /// Stream Codex-style JSON Lines to stdout.
    #[arg(long)]
    json: bool,
}

#[path = "conversation_web.rs"]
mod web;

fn request(body: Value) -> io::Result<BufReader<UnixStream>> {
    let exe = std::env::current_exe()?.canonicalize()?;
    super::initialize(&exe)?;
    let state = fs::read_to_string(exe.with_file_name("hey-boss.state"))?;
    let state = Path::new(state.trim_end());
    let mut stream = if exe.with_file_name("hey-boss.companion").exists() {
        super::broker::connect_bridge(state, true).map_err(io::Error::other)?
    } else {
        UnixStream::connect(state.join("daemon.sock"))?
    };
    serde_json::to_writer(&mut stream, &body)?;
    stream.shutdown(Shutdown::Write)?;
    Ok(BufReader::new(stream))
}
impl Exec {
    pub fn run(&self) -> io::Result<()> {
        let mut prompt = self.prompt.clone().filter(|s| s != "-").unwrap_or_default();
        if !io::stdin().is_terminal() || self.prompt.as_deref() == Some("-") {
            let mut input = String::new();
            io::stdin().read_to_string(&mut input)?;
            if !input.is_empty() {
                if !prompt.is_empty() {
                    prompt.push_str("\n\n");
                }
                prompt.push_str(&input);
            }
        }
        if prompt.trim().is_empty() {
            return Err(io::Error::other("Supply a message or pipe it on stdin"));
        }
        let reader = request(
            json!({"command":"chat_exec","sync":true,"chat_id":self.resume,"question":prompt}),
        )?;
        let mut last = String::new();
        for line in reader.lines() {
            let line = line?;
            let event: Value = serde_json::from_str(&line)?;
            if let Some(error) = event["error"].as_str() {
                return Err(io::Error::other(error.to_string()));
            }
            if self.json {
                writeln!(io::stdout().lock(), "{line}")?;
            }
            match event["type"].as_str() {
                Some("thread.started") if !self.json => {
                    eprintln!("Chat {}", event["thread_id"].as_str().unwrap_or(""))
                }
                Some("item.started") if !self.json => eprintln!(
                    "{}",
                    event["item"]["command"].as_str().unwrap_or("Using tool…")
                ),
                Some("item.completed") if event["item"]["type"] == "agent_message" => {
                    last = event["item"]["text"].as_str().unwrap_or("").into()
                }
                Some("turn.completed") => {
                    if !self.json {
                        writeln!(io::stdout().lock(), "{last}")?;
                    }
                    return Ok(());
                }
                Some("turn.failed") => {
                    return Err(io::Error::other(
                        event["error"]["message"]
                            .as_str()
                            .unwrap_or("Turn failed")
                            .to_owned(),
                    ));
                }
                _ => {}
            }
        }
        Err(io::Error::other(
            "Desktop disconnected before the turn finished",
        ))
    }
}

#[derive(Subcommand)]
pub enum Chats {
    /// Project diagrams to an AirPlay TV, enabled separately for each thread.
    Airplay,
    /// Get or change synthesizer settings for this conversation or the global default.
    Speech {
        /// Conversation ID. Defaults to HEY_BOSS_CHAT_ID, then the selected chat.
        #[arg(long, conflicts_with = "global")]
        thread: Option<String>,
        /// Get or change the default for conversations without an override.
        #[arg(long)]
        global: bool,
        /// Installed voice name or absolute path to a compatible .safetensors voice on the Mac.
        #[arg(long, conflicts_with = "reset")]
        voice: Option<String>,
        /// Inherit the global voice again; with --global, use the model's default voice.
        #[arg(long)]
        reset: bool,
        #[arg(long)]
        json: bool,
    },
    /// Send a turn to a desktop Sol conversation.
    Send(Exec),
    /// List every live session, including background chats that block an upgrade.
    Sessions {
        #[arg(long)]
        json: bool,
    },
    /// End this session without deleting its saved conversation.
    Stop {
        id: String,
    },
    /// Serve Conversations over paired HTTPS on this Mac.
    Web {
        /// Set up Wi-Fi HTTPS and start the service at login.
        #[arg(long)]
        install: bool,
        /// Print the existing pairing code without restarting the service.
        #[arg(long, conflicts_with = "install")]
        pairing_code: bool,
        /// Copy a link that signs Safari in automatically to this Mac's clipboard.
        #[arg(long, conflicts_with_all = ["install", "pairing_code"])]
        copy_link: bool,
        /// Configure automatic phone enrollment from a router infrastructure JSON file.
        #[arg(long, conflicts_with_all = ["install", "pairing_code", "copy_link"])]
        tunnel_config: Option<std::path::PathBuf>,
        /// Export the website-only static shell into a new directory.
        #[arg(long, conflicts_with_all = ["install", "pairing_code", "copy_link", "tunnel_config", "pair_browser"])]
        export_site: Option<std::path::PathBuf>,
        /// Enroll this browser's public key and copy its private profile to the clipboard.
        #[arg(long, conflicts_with_all = ["install", "pairing_code", "copy_link", "tunnel_config", "export_site"])]
        pair_browser: Option<String>,
        /// Revoke a browser public key and remove its router peer permanently.
        #[arg(long, conflicts_with_all = ["install", "pairing_code", "copy_link", "tunnel_config", "export_site", "pair_browser"])]
        revoke_browser: Option<String>,
        /// Print a one-use code and link for Hey Conversation, valid for ten minutes.
        #[arg(long, conflicts_with_all = ["install", "pairing_code", "copy_link", "tunnel_config", "export_site", "pair_browser", "revoke_browser"])]
        pair_app: bool,
    },
    /// Show one page, newest first.
    List {
        #[arg(long)]
        archived: bool,
        /// Start after the last ID of the previous page.
        #[arg(long)]
        after: Option<String>,
        #[arg(long)]
        json: bool,
    },
    /// Print the chat transcript without switching the desktop window.
    Read {
        id: String,
    },
    Rename {
        id: String,
        title: String,
    },
    Archive {
        id: String,
    },
    Restore {
        id: String,
    },
    /// Permanently delete this chat and its local recordings and media.
    Delete {
        id: String,
    },
}

impl Chats {
    pub fn run(&self) -> io::Result<()> {
        let body = match self {
            Self::Airplay => return super::airplay_cli::run(std::env::args_os().skip(3)),
            Self::Speech {
                thread,
                global,
                voice,
                reset,
                ..
            } => {
                let thread = if *global {
                    None
                } else {
                    thread
                        .clone()
                        .or_else(|| std::env::var("HEY_BOSS_CHAT_ID").ok())
                };
                json!({"command":"chat_speech", "chat_id":thread, "speech":{
                    "global":global, "voice":voice,
                    "reset":reset
                }})
            }
            Self::Send(exec) => return exec.run(),
            Self::Sessions { .. } => json!({"command":"chat_sessions"}),
            Self::Stop { id } => json!({"command":"chat_stop","chat_id":id}),
            Self::Web {
                install,
                pairing_code,
                copy_link,
                tunnel_config,
                export_site,
                pair_browser,
                revoke_browser,
                pair_app,
            } => {
                return web::run(
                    *install,
                    *pairing_code,
                    *copy_link,
                    tunnel_config.as_deref(),
                    export_site.as_deref(),
                    pair_browser.as_deref(),
                    revoke_browser.as_deref(),
                    *pair_app,
                );
            }
            Self::List {
                archived, after, ..
            } => {
                json!({"command":"chat_list","archived":archived,"chat_id":after})
            }
            Self::Read { id } => json!({"command":"chat_read","chat_id":id}),
            Self::Rename { id, title } => {
                json!({"command":"chat_rename","chat_id":id.to_string(),"title":title})
            }
            Self::Archive { id } => json!({"command":"chat_archive","chat_id":id.to_string()}),
            Self::Restore { id } => json!({"command":"chat_restore","chat_id":id.to_string()}),
            Self::Delete { id } => json!({"command":"chat_delete","chat_id":id.to_string()}),
        };
        let mut body = body;
        body["sync"] = false.into();
        let result: Value = serde_json::from_reader(request(body)?)?;
        if result["status"] != "ok" {
            return Err(io::Error::other(
                result["error"]
                    .as_str()
                    .unwrap_or("Desktop chat request failed")
                    .to_owned(),
            ));
        }
        if let Self::Speech { json, .. } = self {
            if *json {
                println!("{result}");
            } else {
                println!(
                    "Voice: {} ({})",
                    result["voice"].as_str().unwrap_or(""),
                    result["source"].as_str().unwrap_or("")
                );
                println!("Model: {}", result["model"].as_str().unwrap_or(""));
                if let Some(voices) = result["voices"].as_array() {
                    println!(
                        "Installed voices: {}",
                        voices
                            .iter()
                            .filter_map(Value::as_str)
                            .collect::<Vec<_>>()
                            .join(", ")
                    );
                }
            }
        } else if let Self::Sessions { json } = self {
            if *json {
                println!("{result}");
            } else {
                let sessions = result["sessions"]
                    .as_array()
                    .ok_or_else(|| io::Error::other("Missing sessions"))?;
                if sessions.is_empty() {
                    println!("No active conversation sessions.");
                }
                for session in sessions {
                    println!(
                        "{}  {}  {}  {}",
                        session["id"].as_str().unwrap_or(""),
                        session["source"].as_str().unwrap_or(""),
                        session["message"].as_str().unwrap_or(""),
                        session["title"].as_str().unwrap_or("")
                    );
                }
            }
        } else if let Self::Read { .. } = self {
            println!(
                "{}",
                result["transcript"]
                    .as_str()
                    .ok_or_else(|| io::Error::other("Missing transcript"))?
            );
        } else if let Self::List { json, .. } = self {
            if *json {
                println!("{result}");
            } else {
                for chat in result["chats"]
                    .as_array()
                    .ok_or_else(|| io::Error::other("Missing chats"))?
                {
                    println!(
                        "{}  {}",
                        chat["id"].as_str().unwrap_or(""),
                        chat["title"].as_str().unwrap_or("")
                    );
                }
                if let Some(after) = result["next"].as_str() {
                    eprintln!("More chats: --after {after}");
                }
            }
        }
        Ok(())
    }
}
