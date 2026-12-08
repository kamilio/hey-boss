use clap::{Args, Subcommand};
use hey_boss::{
    agent_runtime::{ModelSelection, Provider},
    agent_tasks,
};
use serde_json::Value;
use std::{
    io::{self, IsTerminal, Read, Write},
    path::PathBuf,
    time::Duration,
};

#[derive(Subcommand)]
pub enum Action {
    /// Start a detached assignment; returns JSON with its durable task handle.
    Start(Start),
    /// Read a task's state, pending input and final result as JSON.
    Status { task: String },
    /// Read cursor-based JSON event pages; --follow emits one page per line.
    Events {
        task: String,
        #[arg(long, default_value_t = 0)]
        after: u64,
        #[arg(long, default_value_t = 100, value_parser = clap::value_parser!(u32).range(1..=200), conflicts_with = "follow")]
        limit: u32,
        /// Wait for events for up to this many seconds. Does not stop the task.
        #[arg(long, default_value_t = 0, value_parser = clap::value_parser!(u64).range(0..=30), conflicts_with = "follow")]
        wait: u64,
        #[arg(long)]
        follow: bool,
    },
    /// Wait for a result or required input; timeout leaves the task running.
    Wait {
        task: String,
        #[arg(long, default_value_t = 30, value_parser = clap::value_parser!(u64).range(0..=30))]
        timeout: u64,
    },
    /// Stop this assignment. A cancelling response requires a later status/wait.
    Cancel { task: String },
    /// Answer pending input in the harness's native text format, or decline it.
    Respond {
        task: String,
        #[arg(long)]
        request_id: String,
        #[arg(long)]
        input_id: String,
        #[arg(long, conflicts_with = "decline", required_unless_present = "decline")]
        answer: Option<String>,
        #[arg(long)]
        decline: bool,
    },
    /// Explicitly allow or deny one pending tool approval.
    Decide {
        task: String,
        #[arg(long)]
        request_id: String,
        #[arg(long)]
        approval_id: String,
        #[arg(long, conflicts_with = "deny", required_unless_present = "deny")]
        allow: bool,
        #[arg(long)]
        deny: bool,
    },
}

#[derive(Args)]
pub struct Start {
    /// Stable key on the target host. Reuse exactly after a lost response.
    #[arg(long)]
    request_id: String,
    #[arg(long, value_enum)]
    harness: Provider,
    #[arg(long, default_value = "local")]
    target: String,
    /// Existing absolute working directory on the target host.
    #[arg(long)]
    cwd: PathBuf,
    /// Assignment text; use - to read it from stdin.
    #[arg(long)]
    task: String,
    /// Exact model ID; otherwise inherit a managed parent's model or harness config.
    #[arg(long)]
    model: Option<String>,
    /// Pi's configured provider entry point; required with an explicit Pi model.
    #[arg(long, requires = "model")]
    route: Option<String>,
}

fn text(value: &str) -> io::Result<String> {
    if value != "-" {
        return Ok(value.into());
    }
    if io::stdin().is_terminal() {
        return Err(io::Error::other(
            "Pipe assignment or answer text into stdin",
        ));
    }
    let mut bytes = Vec::new();
    io::stdin()
        .take(8 * 1024 * 1024 + 1)
        .read_to_end(&mut bytes)?;
    if bytes.len() > 8 * 1024 * 1024 {
        return Err(io::Error::other("Task input exceeds 8 MiB"));
    }
    String::from_utf8(bytes).map_err(io::Error::other)
}
fn print(value: &Value) -> io::Result<()> {
    let mut out = io::stdout().lock();
    writeln!(out, "{value}")?;
    out.flush()
}
impl Action {
    pub fn run(&self) -> io::Result<()> {
        let result = match self {
            Self::Start(input) => {
                if input.model.is_some() && (input.harness == Provider::Pi) != input.route.is_some()
                {
                    return Err(io::Error::other(
                        "Pi models require --route; Codex and Claude use their configured route",
                    ));
                }
                agent_tasks::start(&agent_tasks::Start {
                    request_id: input.request_id.clone(),
                    task: text(&input.task)?,
                    harness: input.harness,
                    target: input.target.clone(),
                    cwd: input.cwd.clone(),
                    model: input.model.as_ref().map(|id| ModelSelection {
                        id: id.clone(),
                        route: input.route.clone(),
                    }),
                })?
            }
            Self::Status { task } => agent_tasks::get(task)?,
            Self::Events {
                task,
                after,
                limit,
                wait,
                follow,
            } => {
                if *follow {
                    return agent_tasks::follow(task, *after, |page| {
                        print(page)?;
                        Ok(true)
                    });
                }
                agent_tasks::events(task, *after, *limit, Duration::from_secs(*wait))?
            }
            Self::Wait { task, timeout } => agent_tasks::wait(task, Duration::from_secs(*timeout))?,
            Self::Cancel { task } => agent_tasks::cancel(task)?,
            Self::Respond {
                task,
                request_id,
                input_id,
                answer,
                ..
            } => {
                let answer = answer.as_deref().map(text).transpose()?;
                agent_tasks::respond(task, request_id, input_id, answer.as_deref())?
            }
            Self::Decide {
                task,
                request_id,
                approval_id,
                allow,
                ..
            } => agent_tasks::decide(task, request_id, approval_id, *allow)?,
        };
        print(&result)
    }
}
