mod browser;
mod checkout;
mod tui;
use base64::{Engine, engine::general_purpose::STANDARD};
use clap::{Parser, Subcommand};
use serde_json::{Value, json};
use std::{
    error::Error,
    io::{IsTerminal, Write},
    process::{Command, Stdio},
};

type Result<T> = std::result::Result<T, Box<dyn Error>>;
#[derive(Parser)]
#[command(
    name = "g", version=env!("GIT_SHELF_VERSION"),
    about = "Browse, review and restore this project's commit shelf"
)]
struct Cli {
    #[command(subcommand)]
    command: Option<Action>,
}
#[derive(Subcommand)]
enum Action {
    /// Browse the project shelf without opening the terminal UI.
    List,
    /// Open a shelved or local commit in the connected Mac's browser.
    Open { sha: String },
    /// Shelve the current branch tip. Linking its task is recommended.
    #[command(alias = "stash")]
    StashCommit {
        /// Refuse to shelve if the displayed branch tip has changed.
        sha: Option<String>,
        #[arg(long)]
        task: Option<i64>,
    },
    /// Cherry-pick a shelf entry into this checkout; keep the saved review.
    #[command(alias = "unstash")]
    ApplyCommit { sha: String },
    /// Restore a shelf entry and remove it from the shelf after a successful cherry-pick.
    Pop { sha: String },
    /// Attach an existing shelf entry and its discussion to a task.
    Link {
        sha: String,
        #[arg(long)]
        task: i64,
    },
    /// List all commit-wide and inline review comments.
    Comments { sha: String },
    /// Comment on the whole commit, or use --file and --line for an inline note.
    #[command(
        after_help = "Examples:\n  g comment SHA --body 'Ready for review'\n  g comment SHA --file src/main.rs --line 42 --body 'Handle empty input'\nAdd --old for a removed line. Read all notes with g comments SHA."
    )]
    Comment {
        sha: String,
        #[arg(long, requires = "line")]
        file: Option<String>,
        #[arg(long, requires = "file")]
        line: Option<u32>,
        #[arg(long, requires = "file")]
        old: bool,
        #[arg(long)]
        body: String,
    },
}

fn rpc(operation: Value) -> Result<Value> {
    let mut command = Command::new("hey-boss");
    if std::io::stdin().is_terminal()
        && std::env::var_os("HEY_BOSS_AGENT_ID").is_none()
        && std::env::var_os("CODEX_THREAD_ID").is_none()
        && std::env::var_os("CLAUDECODE").is_none()
    {
        let user = std::env::var("USER")?;
        command.env("HEY_BOSS_AGENT_ID", format!("human:{user}"));
    }
    let mut child = command
        .args(["issue", "shelf", "--json"])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .map_err(|e| format!("Cannot start hey-boss: {e}"))?;
    let sent = serde_json::to_writer(child.stdin.take().unwrap(), &operation);
    let out = child.wait_with_output()?;
    if !out.status.success() {
        let error = serde_json::from_slice::<Value>(&out.stdout)
            .ok()
            .and_then(|v| v["error"]["message"].as_str().map(str::to_owned))
            .unwrap_or_else(|| String::from_utf8_lossy(&out.stderr).trim().to_string());
        return Err(format!("Hey Boss: {error}").into());
    }
    sent?;
    let data: Value = serde_json::from_slice(&out.stdout)?;
    if data["ok"] != true {
        return Err(format!("Hey Boss: {}", data["error"]).into());
    }
    Ok(data)
}
fn field<'a>(v: &'a Value, key: &str) -> Result<&'a str> {
    v[key]
        .as_str()
        .ok_or_else(|| format!("Incomplete shelf response: missing {key}").into())
}
fn clean(s: &str) -> String {
    s.chars()
        .map(|c| {
            if c.is_control() && c != '\n' && c != '\t' {
                '�'
            } else {
                c
            }
        })
        .collect()
}
fn entries() -> Result<Vec<Value>> {
    rpc(json!({"command":"list"}))?["entries"]
        .as_array()
        .cloned()
        .ok_or("Missing project shelf".into())
}
fn open(sha: &str) -> Result<Value> {
    rpc(json!({"command":"open","sha":sha}))
}
fn comment_location(comment: &Value) -> String {
    let location = &comment["location"];
    if location.is_null() {
        "Entire commit".into()
    } else {
        format!(
            "{}:{} ({})",
            location["file"].as_str().unwrap_or_default(),
            location["line"],
            location["side"].as_str().unwrap_or_default()
        )
    }
}
fn run() -> Result<()> {
    let cli = Cli::parse();
    checkout::to_root()?;
    match cli.command {
        None if std::io::stdout().is_terminal() && std::io::stdin().is_terminal() => tui::browse()?,
        Some(Action::List) | None => {
            let rows = entries()?;
            println!("Checkout: {}", checkout::tip()?);
            let active = checkout::active(&checkout::head().unwrap_or_default())?;
            if !active.is_empty() {
                println!("Active:");
                for e in active {
                    println!(
                        "{}  {}",
                        &field(&e, "sha")?[..10],
                        clean(field(&e, "title")?)
                    );
                }
            }
            if !rows.is_empty() {
                println!("Shelf:");
            }

            if rows.is_empty() {
                println!("Shelf is empty. Save a commit with g stash-commit SHA --task NUMBER.");
            }
            for e in rows {
                let task = e["task"]
                    .as_i64()
                    .filter(|v| *v > 0)
                    .map(|v| format!("   #{v}"))
                    .unwrap_or_default();
                println!(
                    "{}  {}{}",
                    field(&e, "sha")?.chars().take(10).collect::<String>(),
                    clean(field(&e, "title")?),
                    task
                );
            }
        }
        Some(Action::Open { sha }) => {
            if sha != "HEAD" && !(sha.len() >= 4 && sha.bytes().all(|c| c.is_ascii_hexdigit())) {
                return Err("Use HEAD or a commit SHA".into());
            }
            browser::open(&sha)?;
        }
        Some(Action::Comments { sha }) => {
            for comment in open(&sha)?["comments"]
                .as_array()
                .ok_or("Missing review comments")?
            {
                println!(
                    "{} · {}\n{}\n",
                    clean(&comment_location(comment)),
                    clean(field(comment, "author")?),
                    clean(field(comment, "body")?)
                );
            }
        }
        Some(Action::StashCommit { sha, task }) => {
            println!("{}", checkout::stash(sha.as_deref(), task)?)
        }
        Some(Action::ApplyCommit { sha }) => println!("{}", checkout::unstash(&sha, false)?),
        Some(Action::Pop { sha }) => println!("{}", checkout::unstash(&sha, true)?),
        Some(Action::Link { sha, task }) => {
            rpc(json!({"command":"link","sha":sha,"task":task}))?;
            println!("Linked to task #{task}");
        }
        Some(Action::Comment {
            sha,
            file,
            line,
            old,
            body,
        }) => {
            let location =
                file.map(|file| json!({"file":file,"side":if old {"old"}else{"new"},"line":line}));
            rpc(json!({"command":"comment","sha":sha,"location":location,"body":body}))?;
            println!("Comment saved");
        }
    }
    Ok(())
}
fn main() {
    if let Err(e) = run() {
        eprintln!("g: {e}");
        std::process::exit(1);
    }
}
