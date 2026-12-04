use clap::{Args, Subcommand};
use hey_boss::{
    issues::{self, Error, Result},
    jobs::{Definition, Operation},
};
use serde_json::{Value, json};
use std::{
    io::Read,
    path::{Path, PathBuf},
};

#[derive(Args)]
pub struct Options {
    /// Existing project name or full ID; defaults to this checkout.
    #[arg(long, global = true)]
    project: Option<String>,
    /// Stable caller identity used for mutation receipts.
    #[arg(long, global = true)]
    agent: Option<String>,
    /// Reuse with identical content after an uncertain response.
    #[arg(long, global = true)]
    request_id: Option<String>,
    #[arg(long, global = true)]
    pub json: bool,
    #[command(subcommand)]
    action: Action,
}
#[derive(Args)]
struct Fields {
    /// Save an on-demand job, started locally with job watch NAME.
    #[arg(long, help_heading = "When")]
    on_demand: bool,
    /// Saved quiet interval for an on-demand job, e.g. 30s, 5m, or 1h.
    #[arg(long, help_heading = "When", value_parser = watch::debounce)]
    debounce: Option<std::time::Duration>,
    /// Save automatic rebased pulls while this watch job is clean and idle.
    #[arg(long, help_heading = "When")]
    auto_pull: bool,
    /// Checkout and publication branch for watch jobs (default: main).
    #[arg(long, help_heading = "When")]
    branch: Option<String>,
    #[arg(long)]
    name: String,
    /// Quoted five-field schedule, e.g. '0 9 * * *'. Pair with --timezone.
    #[arg(long, help_heading = "When")]
    cron: Option<String>,
    /// Watch an absolute folder on the main Mac instead of a schedule.
    #[arg(long, help_heading = "When")]
    directory: Option<String>,
    /// Filename glob, e.g. '*.pdf'; repeat for alternatives, omit for all files.
    #[arg(long = "match", help_heading = "When")]
    patterns: Vec<String>,
    /// IANA timezone, e.g. America/Chicago. Required for cron; display only for files.
    #[arg(long, help_heading = "When")]
    timezone: Option<String>,
    /// Agent runtime. Pair with --instructions when creating an agent job.
    #[arg(long, help_heading = "Do", value_parser = ["codex", "claude", "pi", "hey-boss"])]
    harness: Option<String>,
    /// Run this executable in the project checkout (absolute path, relative path, or name on PATH).
    #[arg(long, help_heading = "Do")]
    executable: Option<String>,
    /// Check this executable in the project checkout first: print JSON true to run or false to skip.
    #[arg(long, help_heading = "Do")]
    condition: Option<String>,
    /// Exact model. Omit for the project Codex model or the built-in Hey Boss model.
    #[arg(long, help_heading = "Do")]
    model: Option<String>,
    /// Start a new thread (default), or resume this job's previous thread on this machine.
    #[arg(long, help_heading = "Do", value_enum)]
    thread_mode: Option<hey_boss::jobs::ThreadMode>,
    /// Restrict to these fleet node IDs in fallback order; repeat for each machine.
    #[arg(long = "machine", help_heading = "Where", value_name = "NODE_ID")]
    machines: Vec<String>,
    /// Run once on every known fleet machine; unavailable machines wait.
    #[arg(long, help_heading = "Where", conflicts_with = "machines")]
    all_machines: bool,
    /// Run independently on each --machine, rather than in fallback order.
    #[arg(
        long,
        help_heading = "Where",
        requires = "machines",
        conflicts_with = "all_machines"
    )]
    each_machine: bool,
}
impl Fields {
    fn definition(&self, instructions: Option<&Path>) -> Result<Definition> {
        match (&self.cron, &self.directory) {
            (Some(_), Some(_)) => {
                return Err(Error::invalid(
                    "Choose one trigger: keep --cron and --timezone for a schedule, or keep --directory for file arrivals. Create two jobs if you need both.",
                ));
            }
            (None, None) if !self.on_demand => {
                return Err(Error::invalid(
                    "Missing trigger: supply --directory /absolute/folder for file arrivals, or --cron '0 9 * * *' with --timezone UTC for a schedule.",
                ));
            }
            _ => {}
        }
        if self.directory.is_none() && !self.patterns.is_empty() {
            return Err(Error::invalid(
                "--match filters filenames: remove it from the schedule, or replace --cron with --directory /absolute/folder.",
            ));
        }
        if self.cron.is_some() && self.timezone.is_none() {
            return Err(Error::invalid(
                "A cron schedule needs a timezone: add --timezone UTC or an IANA name such as America/Chicago.",
            ));
        }
        if self.executable.is_some()
            && (self.harness.is_some()
                || self.model.is_some()
                || self.thread_mode.is_some()
                || instructions.is_some())
        {
            return Err(Error::invalid(
                "Choose one action: for a script keep --executable and remove --harness, --model, --thread-mode and --instructions. For an agent remove --executable and supply --harness.",
            ));
        }
        if self.executable.is_none() && self.harness.is_none() {
            return Err(Error::invalid(
                "Missing action: supply --executable ./script for a script, or --harness codex for an agent. New agent jobs also need --instructions FILE.md.",
            ));
        }
        Ok(Definition {
            on_demand: self.on_demand,
            debounce_seconds: self.debounce.map(|duration| duration.as_secs()),
            auto_pull: self.auto_pull,
            branch: self.branch.clone(),
            name: self.name.clone(),
            directory: self
                .directory
                .as_ref()
                .map(|path| hey_boss::jobs::Directory {
                    path: path.clone(),
                    patterns: self.patterns.clone(),
                }),
            cron: self.cron.clone().unwrap_or_default(),
            timezone: self.timezone.clone().unwrap_or_else(|| "UTC".into()),
            executable: self.executable.clone(),
            condition: self.condition.clone(),
            execution: None,
            harness: self.harness.clone().unwrap_or_default(),
            model: self.model.clone().unwrap_or_default(),
            thread_mode: self.thread_mode.unwrap_or_default(),
            machines: self.machines.clone(),
            all_machines: self.all_machines,
            each_machine: self.each_machine,
        })
    }
}
#[derive(Args)]
struct Window {
    /// Exclusive RFC3339 UTC/offset timestamp (defaults to now).
    #[arg(long)]
    after: Option<String>,
    /// Inclusive RFC3339 timestamp (defaults to one year after --after).
    #[arg(long)]
    through: Option<String>,
    #[arg(long, default_value_t = 10)]
    limit: usize,
}
impl Window {
    fn bounds(&self) -> Result<(i64, i64, usize)> {
        let parse = |s: &str| {
            s.parse::<jiff::Timestamp>()
                .map(|t| t.as_millisecond())
                .map_err(|e| Error::invalid(e.to_string()))
        };
        let after = self
            .after
            .as_deref()
            .map(parse)
            .transpose()?
            .unwrap_or_else(|| jiff::Timestamp::now().as_millisecond());
        let through = self
            .through
            .as_deref()
            .map(parse)
            .transpose()?
            .unwrap_or(after.saturating_add(366 * 86_400_000));
        Ok((after, through, self.limit))
    }
}
#[derive(Subcommand)]
enum Action {
    /// Watch this directory until Ctrl-C. On first use, choose a prompt for the named job.
    Watch {
        name: String,
        /// Override this job's saved debounce for this run, e.g. 30s, 5m, or 1h.
        #[arg(long, value_parser = watch::debounce)]
        debounce: Option<std::time::Duration>,
        /// Enable automatic rebased pulls for this session without changing the saved setting.
        #[arg(long)]
        auto_pull: bool,
        /// Override the saved watch branch for this session (default: main).
        #[arg(long)]
        branch: Option<String>,
        /// Prompt for a new job; existing jobs retain their saved instructions.
        #[arg(long)]
        instructions: Option<PathBuf>,
    },
    /// Choose one trigger (When) and one action (Do). Retry uncertain saves with the same IDs.
    Create {
        #[arg(long)]
        id: String,
        #[command(flatten)]
        fields: Fields,
        /// User-written UTF-8 Markdown file; copied exactly into managed storage.
        #[arg(long, help_heading = "Do")]
        instructions: Option<PathBuf>,
        #[arg(long)]
        paused: bool,
    },
    /// Replace the trigger, action and placement. Omit --instructions to keep existing agent text.
    Edit {
        id: String,
        #[arg(long)]
        if_revision: i64,
        #[command(flatten)]
        fields: Fields,
        #[arg(long, help_heading = "Do")]
        instructions: Option<PathBuf>,
    },
    /// Show the current definition, revision and next scheduled time.
    View { id: String },
    /// List this project's job definitions, with bounded pagination.
    List {
        #[arg(long)]
        after: Option<String>,
        #[arg(long, default_value_t = 50)]
        limit: usize,
        #[arg(long)]
        include_deleted: bool,
    },
    /// Suppress future occurrences while allowing active work to finish.
    Pause {
        id: String,
        #[arg(long)]
        if_revision: i64,
    },
    /// Schedule forward from now, skipping the paused interval.
    Resume {
        id: String,
        #[arg(long)]
        if_revision: i64,
    },
    /// Disable future scheduling; retain active runs and history.
    Delete {
        id: String,
        #[arg(long)]
        if_revision: i64,
    },
    /// Preview a cron expression without creating tasks or saving a job.
    Preview {
        #[arg(long)]
        cron: String,
        #[arg(long)]
        timezone: String,
        #[command(flatten)]
        window: Window,
    },
    /// Project future occurrences for an enabled job.
    Next {
        id: String,
        #[command(flatten)]
        window: Window,
    },
    /// Read durable run history, newest first.
    History {
        id: String,
        #[arg(long)]
        before: Option<i64>,
        #[arg(long, default_value_t = 50)]
        limit: usize,
    },
    /// Read and durably cache an immutable Markdown revision on this machine.
    Revision { id: String, revision: i64 },
    /// Read an execution snapshot and durably cache its required Markdown.
    Run { id: String, run_id: String },
    /// Print a script log or the reply from a Hey Boss agent run.
    Logs { id: String, run_id: String },
    /// Queue one execution, including when the schedule is paused.
    RunNow { id: String },
    /// Stop this exact owned execution; leaves the schedule unchanged.
    Stop { id: String, run_id: String },
    /// Execute one Jobs operation read as JSON from stdin.
    Rpc,
}
fn markdown(path: &Path) -> Result<String> {
    if path.extension().and_then(|s| s.to_str()) != Some("md") {
        return Err(Error::invalid("Instructions must come from a .md file"));
    }
    let bytes = hey_boss::attachments::read_file(path).map_err(|e| {
        Error::invalid(format!(
            "Cannot read --instructions {}: {}. Supply a readable Markdown file (at most 1 MiB).",
            path.display(),
            e.message
        ))
    })?;
    String::from_utf8(bytes).map_err(|_| Error::invalid("Instructions must be UTF-8"))
}
pub fn run(options: &Options) -> Result<()> {
    let operation = match &options.action {
        Action::Watch {
            name,
            debounce,
            auto_pull,
            branch,
            instructions,
        } => {
            return watch::run(
                options,
                name,
                *debounce,
                *auto_pull,
                branch.as_deref(),
                instructions.as_deref(),
            );
        }
        Action::Create {
            id,
            fields,
            instructions,
            paused,
        } => Operation::Create {
            id: id.clone(),
            definition: fields.definition(instructions.as_deref())?,
            markdown: match instructions {
                Some(path) => markdown(path)?,
                None if fields.executable.is_some() => String::new(),
                None => {
                    return Err(Error::invalid(
                        "New agent jobs need instructions: add --instructions PATH.md pointing to your UTF-8 Markdown file.",
                    ));
                }
            },
            enabled: !*paused,
        },
        Action::Edit {
            id,
            if_revision,
            fields,
            instructions,
        } => Operation::Edit {
            id: id.clone(),
            if_revision: *if_revision,
            definition: fields.definition(instructions.as_deref())?,
            markdown: instructions.as_deref().map(markdown).transpose()?,
        },
        Action::View { id } => Operation::View { id: id.clone() },
        Action::RunNow { id } => Operation::RunNow { id: id.clone() },
        Action::Stop { id, run_id } => Operation::Stop {
            id: id.clone(),
            run_id: run_id.clone(),
        },
        Action::List {
            after,
            limit,
            include_deleted,
        } => Operation::List {
            after: after.clone(),
            limit: *limit,
            include_deleted: *include_deleted,
        },
        Action::Pause { id, if_revision } => Operation::SetEnabled {
            id: id.clone(),
            if_revision: *if_revision,
            enabled: false,
        },
        Action::Resume { id, if_revision } => Operation::SetEnabled {
            id: id.clone(),
            if_revision: *if_revision,
            enabled: true,
        },
        Action::Delete { id, if_revision } => Operation::Delete {
            id: id.clone(),
            if_revision: *if_revision,
        },
        Action::Preview {
            cron,
            timezone,
            window,
        } => {
            let (after, through, limit) = window.bounds()?;
            if options.request_id.is_some() {
                return Err(Error::invalid("--request-id applies only to mutations"));
            }
            let dates = hey_boss::jobs::schedule::Schedule::parse(cron, timezone)?
                .preview(after, through, limit)?;
            return print(&json!({"ok":true,"occurrences":dates}), options.json);
        }
        Action::Next { id, window } => {
            let (after, through, limit) = window.bounds()?;
            Operation::Next {
                id: id.clone(),
                after,
                through,
                limit,
            }
        }
        Action::History { id, before, limit } => Operation::History {
            id: id.clone(),
            before: *before,
            limit: *limit,
        },
        Action::Revision { id, revision } => Operation::Revision {
            id: id.clone(),
            revision: *revision,
        },
        Action::Run { id, run_id } => Operation::Run {
            id: id.clone(),
            run_id: run_id.clone(),
        },
        Action::Logs { id, run_id } => Operation::Log {
            id: id.clone(),
            run_id: run_id.clone(),
            offset: 0,
        },
        Action::Rpc => {
            let mut bytes = Vec::new();
            std::io::stdin()
                .take(issues::WIRE_LIMIT as u64 + 1)
                .read_to_end(&mut bytes)?;
            if bytes.len() > issues::WIRE_LIMIT {
                return Err(Error::invalid("Jobs request exceeds 16 MiB"));
            }
            serde_json::from_slice(&bytes)?
        }
    };
    operation.validate()?;
    let cwd = std::env::current_dir()?.canonicalize()?;
    let machine = issues::identity::machine()?;
    let actor = if operation.writes() {
        Some(issues::identity::resolve(
            options.agent.as_deref(),
            &machine,
            &cwd,
        )?)
    } else {
        None
    };
    let fresh_run_id =
        if options.request_id.is_none() && matches!(operation, Operation::RunNow { .. }) {
            let mut bytes = [0u8; 16];
            std::fs::File::open("/dev/urandom")?.read_exact(&mut bytes)?;
            Some(format!(
                "job-run-{}",
                bytes.iter().map(|b| format!("{b:02x}")).collect::<String>()
            ))
        } else {
            None
        };
    let run_now = matches!(operation, Operation::RunNow { .. });
    let request_id = options.request_id.clone().or(fresh_run_id).or_else(|| {
        use sha2::{Digest, Sha256};
        operation.writes().then(|| {
            format!(
                "job-{:x}",
                Sha256::digest(serde_json::to_vec(&operation).expect("serializable operation"))
            )
        })
    });
    let mut request = issues::Request {
        version: 1,
        project: issues::identity::project(&cwd, &machine)?,
        project_override: options
            .project
            .clone()
            .or_else(|| std::env::var("HEY_BOSS_ISSUE_PROJECT").ok()),
        actor,
        request_id,
        operation: issues::Operation::Job { operation },
    };
    let value = crate::cli_request::execute(&request, None, false).map_err(|mut error| {
        if run_now {
            error.message.push_str(&format!(
                ". Retry this run with --request-id {}",
                request.request_id.as_deref().unwrap()
            ));
        }
        error
    })?;
    if let Action::Logs { id, run_id } = &options.action {
        let mut page = value;
        let mut combined = String::new();
        loop {
            let Some(output) = page["log"].as_str() else {
                return Err(Error::invalid("No log available for this run yet"));
            };
            if options.json {
                combined.push_str(output);
            } else {
                print!("{output}");
            }
            let Some(offset) = page["next_log_offset"].as_u64() else {
                if options.json {
                    println!("{}", json!({"log":combined}));
                }
                return Ok(());
            };
            request.operation = issues::Operation::Job {
                operation: Operation::Log {
                    id: id.clone(),
                    run_id: run_id.clone(),
                    offset,
                },
            };
            page = crate::cli_request::execute(&request, None, false)?;
        }
    }
    print(
        &value,
        options.json || matches!(options.action, Action::Rpc),
    )
}
fn print(value: &Value, json_output: bool) -> Result<()> {
    if json_output {
        println!("{}", serde_json::to_string_pretty(value)?);
        return Ok(());
    }
    if let Some(dates) = value["occurrences"].as_array() {
        for date in dates {
            let timestamp = jiff::Timestamp::from_millisecond(date.as_i64().unwrap())
                .map_err(|e| Error::invalid(e.to_string()))?;
            println!("{timestamp}");
        }
        if dates.is_empty() {
            println!("No occurrences in this range.");
        }
    } else if let Some(jobs) = value["jobs"].as_array() {
        for job in jobs {
            print_job(job);
        }
        if jobs.is_empty() {
            println!("No jobs.");
        }
        if let Some(cursor) = value["next_cursor"].as_str() {
            println!("Next page: --after {cursor}");
        }
    } else if value["job"].is_object() {
        print_job(&value["job"]);
    } else if let Some(runs) = value["runs"].as_array() {
        for run in runs {
            println!(
                "{} · {} · {} · {}",
                run["id"].as_str().unwrap_or(""),
                run["trigger"].as_str().unwrap_or(""),
                run["state"].as_str().unwrap_or(""),
                run["scheduled_at"]
                    .as_i64()
                    .and_then(|ms| jiff::Timestamp::from_millisecond(ms).ok())
                    .map(|ts| ts.to_string())
                    .unwrap_or_default()
            );
        }
        if runs.is_empty() {
            println!("No runs.");
        }
        if let Some(cursor) = value["next_cursor"].as_i64() {
            println!("Next page: --before {cursor}");
        }
    } else {
        println!("{}", serde_json::to_string_pretty(value)?);
    }
    Ok(())
}
fn print_job(job: &Value) {
    let d = &job["snapshot"]["definition"];
    println!(
        "{} · {} · revision {} · {}",
        job["id"].as_str().unwrap_or(""),
        d["name"].as_str().unwrap_or(""),
        job["revision"],
        if !job["deleted_at"].is_null() {
            "deleted"
        } else if job["enabled"] == true {
            "enabled"
        } else {
            "paused"
        }
    );
    if d["on_demand"] == true {
        println!("  Branch: {}", d["branch"].as_str().unwrap_or("main"));
        println!(
            "  Auto-pull: {}",
            if d["auto_pull"] == true {
                "enabled · rebase and restore local edits"
            } else {
                "disabled"
            }
        );
        println!(
            "  Debounce: {} seconds",
            d["debounce_seconds"].as_u64().unwrap_or(300)
        );
        println!(
            "  When: on demand · hey-boss job watch {}",
            job["id"].as_str().unwrap_or("")
        );
    } else if let Some(folder) = d["directory"]["path"].as_str() {
        let patterns = d["directory"]["patterns"]
            .as_array()
            .into_iter()
            .flatten()
            .filter_map(Value::as_str)
            .collect::<Vec<_>>();
        println!(
            "  When: file created in {folder} on the main Mac ({})",
            if patterns.is_empty() {
                "all filenames".into()
            } else {
                patterns.join(", ")
            }
        );
    } else if let Some(cron) = d["cron"].as_str().filter(|cron| !cron.is_empty()) {
        println!("  When: {cron} · {}", d["timezone"].as_str().unwrap_or(""));
    }
    if let Some(condition) = d["condition"].as_str() {
        println!("  Condition: {condition}");
    }
    if let Some(executable) = d["executable"].as_str() {
        println!("  Do: script {executable}");
    } else {
        println!(
            "  Do: agent {} / {}",
            d["harness"].as_str().unwrap_or(""),
            d["model"].as_str().filter(|m| !m.is_empty()).unwrap_or(
                if d["harness"] == "hey-boss" {
                    "gpt-6.2-sol"
                } else {
                    "project model"
                }
            )
        );
        println!(
            "  Thread: {}",
            if d["thread_mode"] == "resume" {
                "resume previous"
            } else {
                "new for every run"
            }
        );
    }
    if d["all_machines"] == true {
        println!("  Machines: all fleet machines (one execution each)");
    }
    if let Some(machines) = d["machines"].as_array().filter(|m| !m.is_empty()) {
        println!(
            "  Machines: {}",
            machines
                .iter()
                .filter_map(Value::as_str)
                .collect::<Vec<_>>()
                .join(if d["each_machine"] == true {
                    ", "
                } else {
                    " → "
                })
        );
    }
    if let Some(next) = job["next_at"]
        .as_i64()
        .and_then(|n| jiff::Timestamp::from_millisecond(n).ok())
    {
        println!("  Next: {next}");
    }
}

#[path = "job_watch_cli.rs"]
mod watch;
