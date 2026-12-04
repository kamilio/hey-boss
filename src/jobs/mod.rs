//! Durable schedules, immutable instructions and fenced execution.
pub mod calendar;
pub mod command;
pub(crate) mod conversation;
pub(crate) mod execution;
pub(crate) mod files;
pub mod ready;
pub mod schedule;
pub mod watch;
pub(crate) mod web;

use crate::issues::{Error, Result, identifier};
use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Copy, Default, Serialize, Deserialize, PartialEq, Eq, clap::ValueEnum)]
#[serde(rename_all = "snake_case")]
pub enum ThreadMode {
    #[default]
    New,
    Resume,
}
impl ThreadMode {
    fn is_new(&self) -> bool {
        *self == Self::New
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct Directory {
    pub path: String,
    #[serde(default)]
    pub patterns: Vec<String>,
}
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct Arrival {
    pub name: String,
    pub blob: command::Blob,
}
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct Definition {
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub on_demand: bool,
    /// Quiet interval for watch jobs. Omitted definitions retain the five-minute default.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub debounce_seconds: Option<u64>,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub auto_pull: bool,
    /// Checkout and publication branch for watch jobs; defaults to main.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub branch: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub directory: Option<Directory>,
    pub name: String,
    #[serde(default)]
    pub cron: String,
    pub timezone: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub harness: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub executable: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub condition: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub execution: Option<command::Spec>,
    /// Empty Codex model inherits the project's current execution settings.
    #[serde(default)]
    pub model: String,
    #[serde(default, skip_serializing_if = "ThreadMode::is_new")]
    pub thread_mode: ThreadMode,
    /// Ordered fleet node IDs. Empty preserves automatic placement.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub machines: Vec<String>,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub all_machines: bool,
    /// Run independently on every node in machines instead of falling back.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub each_machine: bool,
}
impl Definition {
    pub(crate) fn fans_out(&self) -> bool {
        self.all_machines || self.each_machine
    }
    pub fn validate(&self) -> Result<()> {
        identifier(&self.name, "job name", 256)?;
        if let Some(branch) = &self.branch {
            if !self.on_demand {
                return Err(Error::invalid(
                    "Branch is available on on-demand watch jobs",
                ));
            }
            watch::validate_branch(branch)?;
        }
        if self.auto_pull && !self.on_demand {
            return Err(Error::invalid(
                "Auto-pull is available on on-demand watch jobs",
            ));
        }
        if let Some(seconds) = self.debounce_seconds {
            if !self.on_demand || seconds == 0 || seconds > 9_007_199_254_740_991 {
                return Err(Error::invalid(
                    "Debounce must be a positive whole number of seconds on an on-demand job",
                ));
            }
        }
        if self.on_demand {
            jiff::tz::db()
                .get(&self.timezone)
                .map_err(|_| Error::invalid("Use an IANA display timezone such as UTC"))?;
        }
        if self.on_demand
            && (self.directory.is_some()
                || !self.cron.is_empty()
                || self.execution.is_some()
                || self.executable.is_some()
                || self.condition.is_some()
                || !self.machines.is_empty()
                || self.fans_out()
                || self.thread_mode != ThreadMode::New)
        {
            return Err(Error::invalid(
                "On-demand watch jobs use a fresh local agent, without schedules, scripts, conditions or machine placement",
            ));
        }
        if let Some(condition) = &self.condition {
            identifier(condition, "condition executable", 4096)?;
            if self.execution.is_some() {
                return Err(Error::invalid("One-shot commands cannot have a condition"));
            }
        }
        if let Some(executable) = &self.executable {
            identifier(executable, "executable", 4096)?;
            if !self.harness.is_empty()
                || !self.model.is_empty()
                || self.thread_mode != ThreadMode::New
            {
                return Err(Error::invalid("Script jobs cannot use agent settings"));
            }
        } else if self.harness == "hey-boss" {
            if !self.model.is_empty() && self.model != "gpt-6.2-sol" {
                return Err(Error::invalid(
                    "Hey Boss uses gpt-6.2-sol. Omit --model or select gpt-6.2-sol.",
                ));
            }
        } else if !self.model.is_empty() || self.harness != "codex" {
            if self.model.trim().is_empty() {
                return Err(Error::invalid(
                    "This harness needs an explicit model. Supply --model with a model supported by the selected harness.",
                ));
            }
            identifier(&self.model, "logical model", 256)?;
        }
        if self.all_machines && !self.machines.is_empty() {
            return Err(Error::invalid(
                "All machines cannot be combined with an ordered machine list",
            ));
        }
        if self.each_machine && (self.all_machines || self.machines.is_empty()) {
            return Err(Error::invalid(
                "Each machine requires a nonempty machine list and cannot be combined with all machines",
            ));
        }
        let mut seen = std::collections::HashSet::new();
        for machine in &self.machines {
            identifier(machine, "machine node ID", 128)?;
            if machine.trim() != machine
                || machine.chars().any(char::is_whitespace)
                || !seen.insert(machine)
            {
                return Err(Error::invalid(
                    "Machine node IDs must be unique and contain no whitespace",
                ));
            }
        }
        if self.executable.is_none() && self.harness != "hey-boss" {
            serde_json::from_value::<crate::agent_runtime::Provider>(serde_json::json!(
                self.harness
            ))
            .map_err(|_| Error::invalid("Job harness must be codex, claude, pi, or hey-boss"))?;
        }
        if let Some(exec) = &self.execution {
            exec.validate()?;
            if self.executable.as_deref() != Some(exec.program.as_str())
                || self.directory.is_some()
                || !self.cron.is_empty()
                || self.fans_out()
            {
                return Err(Error::invalid(
                    "One-shot commands cannot have a schedule or fanout",
                ));
            }
        } else if let Some(dir) = &self.directory {
            identifier(&dir.path, "directory path", 4096)?;
            if !std::path::Path::new(&dir.path).is_absolute() {
                return Err(Error::invalid(
                    "Use an absolute directory on the main Mac, e.g. /Users/me/Inbox. Put filename globs in --match.",
                ));
            }
            if !self.cron.is_empty() {
                return Err(Error::invalid(
                    "Choose one trigger: remove cron for file arrivals, or remove the directory for a schedule.",
                ));
            }
            if self.fans_out() {
                return Err(Error::invalid(
                    "Each file starts one execution. Remove --all-machines or --each-machine; use --machine for ordered fallbacks, or omit it for automatic placement.",
                ));
            }
            if dir.patterns.len() > 32 {
                return Err(Error::invalid(
                    "Use at most 32 --match patterns. Omit --match to accept all filenames.",
                ));
            }
            for pattern in &dir.patterns {
                if pattern.is_empty()
                    || pattern.len() > 256
                    || pattern.contains('/')
                    || glob::Pattern::new(pattern).is_err()
                {
                    return Err(Error::invalid(
                        "Invalid filename glob. Use a nonempty glob of at most 256 bytes without '/', e.g. --match '*.pdf'. Put the folder in --directory.",
                    ));
                }
            }
            jiff::tz::db().get(&self.timezone).map_err(|_| {
                Error::invalid("Use an IANA display timezone such as UTC or America/Chicago")
            })?;
        } else if !self.on_demand {
            schedule::Schedule::parse(&self.cron, &self.timezone)?;
        }
        Ok(())
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct Snapshot {
    pub job_id: String,
    pub project_id: String,
    pub revision: i64,
    pub definition: Definition,
    /// SHA-256 of the exact UTF-8 bytes in the managed .md file.
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub instruction_digest: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "command", rename_all = "snake_case", deny_unknown_fields)]
pub enum Operation {
    WatchRun {
        id: String,
        batch: watch::Batch,
    },
    Submit {
        id: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        machine: Option<String>,
        execution: command::Spec,
    },
    FilePut {
        blob: command::Blob,
        offset: u64,
        data: String,
    },
    FileGet {
        blob: command::Blob,
        offset: u64,
    },
    Execution {
        run_id: String,
    },
    CancelExecution {
        run_id: String,
    },

    Calendar {
        #[serde(flatten)]
        query: calendar::Query,
    },
    CalendarEntries {
        #[serde(flatten)]
        query: calendar::Query,
    },
    Create {
        id: String,
        definition: Definition,
        #[serde(default)]
        markdown: String,
        enabled: bool,
    },
    Edit {
        id: String,
        if_revision: i64,
        definition: Definition,
        markdown: Option<String>,
    },
    SetEnabled {
        id: String,
        if_revision: i64,
        enabled: bool,
    },
    Delete {
        id: String,
        if_revision: i64,
    },
    View {
        id: String,
    },
    List {
        after: Option<String>,
        limit: usize,
        #[serde(default)]
        include_deleted: bool,
    },
    Preview {
        cron: String,
        timezone: String,
        after: i64,
        through: i64,
        limit: usize,
    },
    Next {
        id: String,
        after: i64,
        through: i64,
        limit: usize,
    },
    Runs {
        before: Option<(i64, String)>,
        limit: usize,
    },
    History {
        id: String,
        before: Option<i64>,
        limit: usize,
    },
    Revision {
        id: String,
        revision: i64,
    },
    Run {
        id: String,
        run_id: String,
    },
    Log {
        id: String,
        run_id: String,
        #[serde(default)]
        offset: u64,
    },
    RunNow {
        id: String,
    },
    Stop {
        id: String,
        run_id: String,
    },
}
impl Operation {
    pub fn writes(&self) -> bool {
        matches!(
            self,
            Self::Submit { .. }
                | Self::WatchRun { .. }
                | Self::FilePut { .. }
                | Self::CancelExecution { .. }
                | Self::Create { .. }
                | Self::Edit { .. }
                | Self::SetEnabled { .. }
                | Self::Delete { .. }
                | Self::RunNow { .. }
                | Self::Stop { .. }
        )
    }
    pub fn validate(&self) -> Result<()> {
        match self {
            Self::WatchRun { id, batch } => {
                validate_id(id)?;
                batch.validate()?;
            }
            Self::Submit { id, execution, .. } => {
                validate_id(id)?;
                execution.validate()?;
            }
            Self::FilePut { blob, data, offset } => {
                blob.validate()?;
                if data.len() > command::CHUNK.div_ceil(3) * 4 || *offset > blob.size {
                    return Err(Error::invalid("Invalid file chunk"));
                }
            }
            Self::FileGet { blob, offset } => {
                blob.validate()?;
                if *offset > blob.size {
                    return Err(Error::invalid("Invalid file offset"));
                }
            }
            Self::Execution { run_id } | Self::CancelExecution { run_id } => validate_id(run_id)?,
            Self::Calendar { query } => query.validate(false)?,
            Self::CalendarEntries { query } => query.validate(true)?,
            Self::Create {
                id,
                definition,
                markdown,
                ..
            } => {
                validate_id(id)?;
                definition.validate()?;
                if definition.executable.is_none() {
                    files::validate(markdown)?;
                } else if !markdown.is_empty() {
                    return Err(Error::invalid("Script jobs cannot use instructions"));
                }
            }
            Self::Edit {
                id,
                if_revision,
                definition,
                markdown,
            } => {
                validate_id(id)?;
                revision(*if_revision)?;
                definition.validate()?;
                if definition.executable.is_some() && markdown.is_some() {
                    return Err(Error::invalid("Script jobs cannot use instructions"));
                }
                if let Some(markdown) = markdown {
                    files::validate(markdown)?;
                }
            }
            Self::SetEnabled {
                id, if_revision, ..
            }
            | Self::Delete { id, if_revision } => {
                validate_id(id)?;
                revision(*if_revision)?;
            }
            Self::View { id } | Self::RunNow { id } => validate_id(id)?,
            Self::List { after, limit, .. } => {
                page(*limit)?;
                if let Some(id) = after {
                    validate_id(id)?;
                }
            }
            Self::Preview {
                cron,
                timezone,
                after,
                through,
                limit,
            } => {
                schedule::Schedule::parse(cron, timezone)?.preview(*after, *through, *limit)?;
            }
            Self::Next {
                id,
                after,
                through,
                limit,
            } => {
                validate_id(id)?;
                range(*after, *through, *limit)?;
            }
            Self::Runs { before, limit } => {
                page(*limit)?;
                if let Some((_, id)) = before {
                    validate_id(id)?;
                }
            }
            Self::History { id, before, limit } => {
                validate_id(id)?;
                page(*limit)?;
                if before.is_some_and(|v| v <= 0) {
                    return Err(Error::invalid("Invalid history cursor"));
                }
            }
            Self::Revision { id, revision: r } => {
                validate_id(id)?;
                revision(*r)?;
            }
            Self::Run { id, run_id } | Self::Log { id, run_id, .. } | Self::Stop { id, run_id } => {
                validate_id(id)?;
                validate_id(run_id)?;
            }
        }
        Ok(())
    }
}
fn revision(value: i64) -> Result<()> {
    if value <= 0 || value == i64::MAX {
        Err(Error::invalid(
            "Revision must be positive and incrementable",
        ))
    } else {
        Ok(())
    }
}
pub(crate) fn page(limit: usize) -> Result<()> {
    if !(1..=100).contains(&limit) {
        Err(Error::invalid("Page limit must be 1–100"))
    } else {
        Ok(())
    }
}
fn range(after: i64, through: i64, limit: usize) -> Result<()> {
    if !(1..=schedule::MAX_PREVIEW).contains(&limit)
        || through
            .checked_sub(after)
            .is_none_or(|n| !(0..=schedule::MAX_RANGE_MS).contains(&n))
    {
        return Err(Error::invalid("Invalid preview bounds"));
    }
    Ok(())
}
pub(crate) fn validate_id(id: &str) -> Result<()> {
    if id.is_empty()
        || id.len() > 128
        || !id
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_'))
    {
        return Err(Error::invalid(
            "Job/run ID must contain 1–128 ASCII letters, digits, hyphens or underscores",
        ));
    }
    Ok(())
}

/// Prepared outside the writer; the commit checks the revision and cursor again.
#[derive(Debug, Clone)]
pub struct Occurrence {
    pub(crate) watch: Option<watch::Batch>,
    pub(crate) arrival: Option<Arrival>,
    pub snapshot: Snapshot,
    pub scheduled_at: i64,
    pub observed_at: i64,
    pub(crate) expected_next: Option<i64>,
    pub(crate) next_at: Option<i64>,
    pub(crate) request_key: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Run {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub watch: Option<watch::Batch>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub arrival: Option<Arrival>,
    pub sequence: i64,
    pub id: String,
    pub snapshot: Snapshot,
    pub scheduled_at: i64,
    pub trigger: String,
    pub request_key: Option<String>,
    pub state: String,
    pub reason: Option<String>,
    pub task_number: Option<i64>,
    #[serde(default)]
    pub worker_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub parent_run_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub target_machine: Option<String>,
    pub machine: Option<String>,
    pub session_id: Option<String>,
    pub created_at: i64,
    pub started_at: Option<i64>,
    pub finished_at: Option<i64>,
}
