//! Durable project issues. SQLite transactions arbitrate ownership; Markdown is text.
pub(crate) mod allocations;
pub(crate) mod archive;
pub(crate) mod authority;
mod discovery;
pub(crate) use store::chief;
pub(crate) mod blockers;
pub mod code_reviews;
mod comment_limits;
pub mod commit_reviews;
pub mod commits;
mod dependency_notices;
mod fleet;
pub mod shelf;
pub(crate) use fleet::INDEXES as FLEET_INDEXES;
pub mod config_files;
pub(crate) mod drafts;
mod global_settings;
pub mod identity;
pub(crate) mod model_recovery;
pub mod project_config;
pub(crate) mod project_features;
mod project_pause;
pub(crate) mod provenance;
pub mod remote;
mod reviewed_evidence;
pub mod saved_filters;
pub mod search;
mod store;
pub mod vocabulary;
pub mod web;
pub mod worker;
mod worker_approvals;
pub(crate) mod worker_history;
mod worker_infrastructure;
mod worker_results;
pub(crate) mod worker_retry;
pub mod worktree_ownership;

use serde::{Deserialize, Serialize};
use std::path::PathBuf;
pub use store::Store;
pub(crate) use store::TrackedPullRequest;
pub use store::attempts::{AttemptEvidence, AttemptReport};
pub use store::coordination::{Coordinate, coordinate};

pub const BODY_LIMIT: usize = 1024 * 1024;
pub const WIRE_LIMIT: usize = 16 * 1024 * 1024;
pub const REVIEWED_EVIDENCE_LIMIT: usize = 64 * 1024 * 1024;
/// Full, unprojected evidence explicitly reconciled by the handoff caller.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ReviewedGithubEvidence {
    pub report: hey_gh::Report,
    pub policy: hey_gh::RequiredChecksReport,
}
pub type Result<T> = std::result::Result<T, Error>;

#[derive(Debug, Clone, Copy, Default, Serialize, Deserialize, clap::ValueEnum)]
#[serde(rename_all = "kebab-case")]
pub enum PrPurpose {
    #[default]
    Unspecified,
    Fix,
    Prerequisite,
    SupportingEvidence,
}
impl PrPurpose {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Unspecified => "unspecified",
            Self::Fix => "fix",
            Self::Prerequisite => "prerequisite",
            Self::SupportingEvidence => "supporting-evidence",
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Error {
    pub code: String,
    pub message: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub details: Option<serde_json::Value>,
}
impl Error {
    pub fn new(code: &str, message: impl Into<String>) -> Self {
        Self {
            code: code.into(),
            message: message.into(),
            details: None,
        }
    }
    pub fn invalid(message: impl Into<String>) -> Self {
        Self::new("invalid_input", message)
    }
    pub fn conflict(message: impl Into<String>) -> Self {
        Self::new("conflict", message)
    }
    pub fn exit_code(&self) -> i32 {
        match self.code.as_str() {
            "invalid_input" | "identity_unavailable" | "comment_too_long" => 2,
            "not_found" => 3,
            "conflict"
            | "project_paused"
            | "subtask_claim_conflict"
            | "fleet_reserved"
            | "fleet_allocation_missing"
            | "fleet_allocation_expired" => 4,
            _ => 1,
        }
    }
}
impl std::fmt::Display for Error {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.message)
    }
}
impl std::error::Error for Error {}
impl From<std::io::Error> for Error {
    fn from(value: std::io::Error) -> Self {
        Self::new("io_error", value.to_string())
    }
}
impl From<rusqlite::Error> for Error {
    fn from(value: rusqlite::Error) -> Self {
        if let rusqlite::Error::ToSqlConversionFailure(source) = &value
            && let Some(domain) = source.downcast_ref::<Self>()
        {
            return domain.clone();
        }
        let code = match &value {
            rusqlite::Error::SqliteFailure(error, _)
                if matches!(
                    error.code,
                    rusqlite::ErrorCode::DatabaseBusy | rusqlite::ErrorCode::DatabaseLocked
                ) =>
            {
                "database_busy"
            }
            _ => "database_error",
        };
        let mut result = Self::new(code, value.to_string());
        if let rusqlite::Error::SqliteFailure(sqlite, _) = &value {
            result.message = format!("{} (SQLite {})", result.message, sqlite.extended_code);
            result.details = Some(serde_json::json!({
                "sqlite_code": sqlite.extended_code & 0xff,
                "sqlite_extended_code": sqlite.extended_code,
            }));
        }
        result
    }
}
impl From<serde_json::Error> for Error {
    fn from(value: serde_json::Error) -> Self {
        Self::invalid(value.to_string())
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct Project {
    pub id: String,
    pub name: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Actor {
    pub id: String,
    pub kind: String,
    pub session_id: Option<String>,
    pub machine: String,
    pub host: String,
    pub pid: Option<u32>,
    pub process_start: Option<String>,
    pub cwd: PathBuf,
    pub source: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub invocation: Option<Invocation>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub creation_run: Option<CreationRun>,
    /// Model observed on the creating caller's device, never a config default.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct CreationRun {
    pub id: String,
    pub project_id: String,
    pub number: i64,
    pub title: Option<String>,
    pub started_at: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Invocation {
    pub offset: u64,
    pub call_id: Option<String>,
}

/// Snapshot read with the issue; reservation fingerprint binds worker attempt identities.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ReadyGuard {
    pub if_version: i64,
    #[serde(deserialize_with = "required_assignee")]
    pub expected_assignee: Option<String>,
    pub expected_reservation: String,
}

/// A guarded triage entry. The owner guard must be present, including null.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct BatchEdit {
    pub number: i64,
    pub if_version: i64,
    #[serde(deserialize_with = "required_assignee")]
    pub expected_assignee: Option<String>,
    #[serde(default)]
    pub add_labels: Vec<String>,
    #[serde(default)]
    pub remove_labels: Vec<String>,
    #[serde(default)]
    pub assignment: BatchAssignment,
}
fn required_assignee<'de, D: serde::Deserializer<'de>>(
    d: D,
) -> std::result::Result<Option<String>, D::Error> {
    Option::<String>::deserialize(d)
}
#[derive(Debug, Clone, Copy, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum BatchAssignment {
    #[default]
    Keep,
    Unassign,
    Boss,
}

/// The same selectors as issue list, evaluated once in the write transaction.
#[derive(Debug, Clone, Default, Serialize, Deserialize, clap::Args)]
#[serde(deny_unknown_fields)]
pub struct IssueMatcher {
    #[arg(long = "match-state", value_parser = ["active", "open", "blocked", "ready", "closed", "all", "deleted"])]
    pub state: Option<String>,
    #[serde(default)]
    #[arg(long = "match-label")]
    pub labels: Vec<String>,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    #[arg(id = "match_draft", long = "match-draft")]
    pub draft: bool,
    #[arg(long = "match-search")]
    pub search: Option<String>,
    #[arg(long = "match-assignee", conflicts_with = "unassigned")]
    pub assignee: Option<String>,
    #[serde(default)]
    #[arg(long = "match-unassigned")]
    pub unassigned: bool,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    #[arg(skip)]
    pub numbers: Vec<i64>,
}
impl IssueMatcher {
    pub fn is_empty(&self) -> bool {
        !self.draft
            && self.state.is_none()
            && self.labels.is_empty()
            && self.search.is_none()
            && self.assignee.is_none()
            && !self.unassigned
            && self.numbers.is_empty()
    }
    pub fn list(&self) -> Operation {
        Operation::List {
            compact: true,
            state: self.state.clone().unwrap_or_else(|| "open".into()),
            mine: false,
            unassigned: self.unassigned,
            assignee: self
                .assignee
                .as_deref()
                .map(|v| if v == "boss" { "human:boss" } else { v }.into()),
            labels: self.labels.clone(),
            search: self.search.clone(),
            limit: 1,
            offset: 0,
            all: false,
        }
    }
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize, clap::ValueEnum)]
#[serde(rename_all = "snake_case")]
pub enum QueueEnd {
    Top,
    Bottom,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "action", rename_all = "snake_case", deny_unknown_fields)]
pub enum MatchingChange {
    Move {
        to: QueueEnd,
    },
    Edit {
        draft: bool,
    },
    Labels {
        add_labels: Vec<String>,
        remove_labels: Vec<String>,
    },
    Delete,
    Restore,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "action", rename_all = "snake_case", deny_unknown_fields)]
pub enum Operation {
    Job {
        operation: crate::jobs::Operation,
    },
    Attachment {
        operation: crate::attachments::Operation,
    },
    Batch {
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        edits: Vec<BatchEdit>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        matching: Option<IssueMatcher>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        change: Option<MatchingChange>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        if_order_version: Option<i64>,
    },
    Artifact {
        operation: crate::artifacts::Operation,
    },
    Projects {
        #[serde(default)]
        include_hidden: bool,
    },
    MergedPullRequests {
        limit: u32,
        offset: u32,
    },
    HideProject,
    RestoreProject,
    Workers {
        worker_id: Option<String>,
    },
    ConfigureWorker {
        worker_id: Option<String>,
        config: worker::Settings,
        if_version: Option<i64>,
    },
    ControlWorker {
        worker_id: String,
        command: String,
        run_id: Option<String>,
    },
    PreviewWorker {
        config: worker::Settings,
        number: Option<i64>,
        /// Unsaved project permission, used only by the read-only settings preview.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        worktree_allowed: Option<bool>,
        /// Read-only task preview; omitted for ordinary worker candidate previews.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        task_kind: Option<String>,
    },
    GlobalSettings,
    DictationVocabulary {
        operation: vocabulary::Operation,
    },
    RequestStatus {
        id: String,
    },
    ConfigureGlobal {
        #[serde(default, skip_serializing_if = "Option::is_none")]
        quiet_hours: Option<crate::quiet_hours::QuietHours>,
        boss_name: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        auto_close_merged_prs: Option<bool>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        selected_skills: Option<Vec<String>>,
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        sync_skills: bool,
        if_version: Option<i64>,
    },
    /// Preview with no settings; only an explicit save may register a project.
    ProjectInit {
        settings: Option<ProjectInitSettings>,
    },
    ProjectSettings,
    SavedFilters {
        operation: saved_filters::Operation,
    },
    ProjectConfig {
        operation: project_config::Operation,
    },
    ConfigureProject {
        #[serde(default, skip_serializing_if = "Option::is_none")]
        worker_model: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        worker_reasoning: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        worker_permissions: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        paused: Option<bool>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        pause_reason: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        subtask_scheduling: Option<String>,
        prompt: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        chief_enabled: Option<bool>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        chief_prompt: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        boss_name: Option<String>,
        prs_enabled: Option<bool>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        worktree_enabled: Option<bool>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        prompt_overrides: Option<worker::PromptOverrides>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        drafts_enabled: Option<bool>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        artifacts_enabled: Option<bool>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        code_reviews_enabled: Option<bool>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        track_config: Option<bool>,
        if_version: Option<i64>,
    },
    PullRequests {
        number: i64,
    },
    AddPullRequest {
        number: i64,
        url: String,
        #[serde(default)]
        purpose: PrPurpose,
    },
    ClassifyPullRequest {
        number: i64,
        url: String,
        purpose: PrPurpose,
    },
    RemovePullRequest {
        number: i64,
        url: String,
    },
    Commits {
        number: i64,
    },
    AddCommit {
        #[serde(default, skip_serializing_if = "Option::is_none")]
        review: Option<commit_reviews::Snapshot>,
        number: i64,
        commit: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        title: Option<String>,
    },
    CodeReview {
        operation: code_reviews::Operation,
    },
    Shelf {
        operation: shelf::Operation,
    },
    CommitReview {
        number: i64,
        commit: String,
        operation: commit_reviews::Operation,
    },
    Rework {
        number: i64,
        if_version: i64,
    },
    RemoveCommit {
        number: i64,
        commit: String,
    },
    WorkerStatus,
    WorkerPreview {
        config: worker::ProjectConfig,
        number: Option<i64>,
    },
    WorkerRun {
        run_id: String,
    },
    WorkerConfigure {
        config: worker::ProjectConfig,
        if_version: Option<i64>,
    },
    WorkerPool {
        concurrency: u32,
    },
    WorkerControl {
        run_id: Option<String>,
        command: String,
    },
    Whoami,
    /// Machine-local preference; never replicated or routed as an issue write.
    SearchIndex {
        enabled: Option<bool>,
    },
    Search {
        #[serde(flatten)]
        options: search::Options,
    },
    List {
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        compact: bool,
        state: String,
        mine: bool,
        unassigned: bool,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        assignee: Option<String>,
        labels: Vec<String>,
        search: Option<String>,
        limit: u32,
        offset: u32,
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        all: bool,
    },
    Transfer {
        number: i64,
        destination: String,
        if_version: i64,
    },
    Move {
        number: i64,
        before: Option<i64>,
        after: Option<i64>,
        if_order_version: Option<i64>,
    },
    View {
        number: i64,
    },
    // A separate wire operation prevents old stores from ignoring the projection
    // and silently returning unbounded history.
    ViewCompact {
        number: i64,
        limit: u32,
        offset: u32,
    },
    HoldAttempt {
        number: i64,
        if_version: i64,
        report: AttemptReport,
    },
    InspectAttempt {
        number: i64,
    },
    ReconcileAttempt {
        number: i64,
        if_version: i64,
        evidence: AttemptEvidence,
        outcome: String,
    },
    Allocation {
        number: i64,
        machine: String,
    },
    RefreshGithub {
        number: i64,
    },
    Assign {
        number: i64,
        target: String,
        if_version: i64,
        #[serde(
            default,
            skip_serializing_if = "Option::is_none",
            with = "reviewed_evidence"
        )]
        reviewed_evidence: Option<Vec<ReviewedGithubEvidence>>,
    },
    ReleaseAllocation {
        number: i64,
        expected_machine: String,
        if_version: i64,
    },
    Subtasks {
        number: i64,
        #[serde(default)]
        include_deleted: bool,
    },
    CreateSubtask {
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        force: bool,
        number: i64,
        title: String,
        body: String,
        labels: Vec<String>,
        #[serde(default)]
        at_top: bool,
        if_version: Option<i64>,
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        blockers: Vec<i64>,
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        then_titles: Vec<String>,
    },
    AddSubtask {
        number: i64,
        child: i64,
        if_version: Option<i64>,
        if_child_version: Option<i64>,
    },
    RemoveSubtask {
        number: i64,
        child: i64,
        if_version: Option<i64>,
        if_child_version: Option<i64>,
    },
    Timeline {
        number: i64,
        limit: u32,
        before: Option<[i64; 3]>,
    },
    History {
        number: i64,
        limit: u32,
        offset: u32,
    },
    Comments {
        number: i64,
        limit: u32,
        offset: u32,
        #[serde(default)]
        sort: CommentSort,
    },
    Create {
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        force: bool,
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        attachments: Vec<crate::attachments::NewAttachment>,
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        draft: bool,
        title: String,
        body: String,
        labels: Vec<String>,
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        at_top: bool,
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        blockers: Vec<i64>,
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        then_titles: Vec<String>,
    },
    Edit {
        #[serde(default, skip_serializing_if = "Option::is_none")]
        draft: Option<bool>,
        number: i64,
        title: Option<String>,
        body: Option<String>,
        add_labels: Vec<String>,
        remove_labels: Vec<String>,
        if_version: Option<i64>,
    },
    SetYolo {
        number: i64,
        enabled: bool,
        if_version: i64,
    },
    Undraft {
        number: i64,
        #[serde(default)]
        if_version: Option<i64>,
    },
    Claim {
        number: i64,
        force: bool,
    },
    Ready {
        number: i64,
        force: bool,
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        acknowledge_requirements: bool,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        guard: Option<ReadyGuard>,
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        clear_manual_hold: bool,
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        keep_draft: bool,
    },
    AssignBoss {
        number: i64,
        force: bool,
    },
    FinishPlan {
        number: i64,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        guard: Option<ReadyGuard>,
    },
    Unassign {
        number: i64,
        force: bool,
    },
    Comment {
        number: i64,
        body: String,
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        allow_long_comment: bool,
    },
    Status {
        number: i64,
        level: StatusLevel,
        comment: String,
    },
    StatusHistory {
        number: i64,
        limit: u32,
        offset: u32,
        #[serde(default)]
        before: Option<i64>,
    },
    StatusView {
        number: i64,
    },
    ResolveComment {
        number: i64,
        comment_id: i64,
        resolved: bool,
    },
    Close {
        number: i64,
        comment: Option<String>,
        force: bool,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        guard: Option<ReadyGuard>,
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        allow_long_comment: bool,
    },
    SetBlockers {
        number: i64,
        blockers: Vec<i64>,
        #[serde(default)]
        if_version: Option<i64>,
        #[serde(default)]
        force: bool,
    },
    Block {
        number: i64,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        blockers: Option<Vec<i64>>,
        comment: Option<String>,
        force: bool,
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        allow_long_comment: bool,
    },
    Reopen {
        number: i64,
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        clear_manual_hold: bool,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        if_version: Option<i64>,
    },
    Delete {
        number: i64,
        force: bool,
    },
    Restore {
        number: i64,
    },
}
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ProjectInitSettings {
    pub prs_enabled: bool,
    pub worktree_enabled: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub drafts_enabled: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub artifacts_enabled: Option<bool>,
    pub if_version: i64,
}

impl Operation {
    pub fn writes(&self) -> bool {
        if let Self::SavedFilters { operation } = self {
            return !matches!(operation, saved_filters::Operation::List);
        }
        if let Self::ProjectConfig { operation } = self {
            return operation.writes();
        }
        if let Self::DictationVocabulary { operation } = self {
            return !matches!(operation, vocabulary::Operation::Show);
        }
        if let Self::Job { operation } = self {
            return operation.writes();
        }
        if let Self::ProjectInit { settings } = self {
            return settings.is_some();
        }
        if let Self::CodeReview { operation } = self {
            return operation.writes();
        }
        if let Self::Shelf { operation } = self {
            return operation.writes();
        }
        if let Self::CommitReview { operation, .. } = self {
            return operation.writes();
        }
        if let Self::Attachment { operation } = self {
            return operation.writes();
        }
        if let Self::Artifact { operation } = self {
            return operation.writes();
        }
        !matches!(
            self,
            Self::Projects { .. }
                | Self::MergedPullRequests { .. }
                | Self::Workers { .. }
                | Self::PreviewWorker { .. }
                | Self::GlobalSettings
                | Self::RequestStatus { .. }
                | Self::ProjectSettings
                | Self::PullRequests { .. }
                | Self::Commits { .. }
                | Self::WorkerStatus
                | Self::WorkerPreview { .. }
                | Self::WorkerRun { .. }
                | Self::Whoami
                | Self::List { .. }
                | Self::SearchIndex { .. }
                | Self::Search { .. }
                | Self::View { .. }
                | Self::ViewCompact { .. }
                | Self::InspectAttempt { .. }
                | Self::Allocation { .. }
                | Self::Subtasks { .. }
                | Self::History { .. }
                | Self::Timeline { .. }
                | Self::Comments { .. }
                | Self::StatusHistory { .. }
                | Self::StatusView { .. }
        )
    }
    pub fn needs_actor(&self) -> bool {
        if let Self::Search { options } = self {
            return options.mine;
        }
        if let Self::SearchIndex { enabled } = self {
            return enabled.is_some();
        }
        self.writes()
            || matches!(
                self,
                Self::Whoami | Self::List { mine: true, .. } | Self::RequestStatus { .. }
            )
    }
    pub fn number(&self) -> Option<i64> {
        match self {
            Self::CommitReview { number: 0, .. } => None,
            Self::CodeReview { .. }
            | Self::Shelf { .. }
            | Self::Attachment { .. }
            | Self::Job { .. }
            | Self::Artifact { .. }
            | Self::Batch { .. }
            | Self::Projects { .. }
            | Self::MergedPullRequests { .. }
            | Self::HideProject
            | Self::RestoreProject
            | Self::Workers { .. }
            | Self::ConfigureWorker { .. }
            | Self::ControlWorker { .. }
            | Self::PreviewWorker { .. }
            | Self::GlobalSettings
            | Self::DictationVocabulary { .. }
            | Self::RequestStatus { .. }
            | Self::ConfigureGlobal { .. }
            | Self::ProjectInit { .. }
            | Self::ProjectSettings
            | Self::SavedFilters { .. }
            | Self::ProjectConfig { .. }
            | Self::ConfigureProject { .. }
            | Self::WorkerStatus
            | Self::WorkerPreview { .. }
            | Self::WorkerRun { .. }
            | Self::WorkerConfigure { .. }
            | Self::WorkerPool { .. }
            | Self::WorkerControl { .. }
            | Self::Whoami
            | Self::List { .. }
            | Self::SearchIndex { .. }
            | Self::Search { .. }
            | Self::Create { .. } => None,
            Self::PullRequests { number }
            | Self::AddPullRequest { number, .. }
            | Self::ClassifyPullRequest { number, .. }
            | Self::RemovePullRequest { number, .. }
            | Self::Commits { number }
            | Self::AddCommit { number, .. }
            | Self::CommitReview { number, .. }
            | Self::Rework { number, .. }
            | Self::RemoveCommit { number, .. }
            | Self::Move { number, .. }
            | Self::Transfer { number, .. }
            | Self::View { number }
            | Self::ViewCompact { number, .. }
            | Self::HoldAttempt { number, .. }
            | Self::InspectAttempt { number }
            | Self::ReconcileAttempt { number, .. }
            | Self::Allocation { number, .. }
            | Self::Assign { number, .. }
            | Self::RefreshGithub { number }
            | Self::ReleaseAllocation { number, .. }
            | Self::Subtasks { number, .. }
            | Self::CreateSubtask { number, .. }
            | Self::AddSubtask { number, .. }
            | Self::RemoveSubtask { number, .. }
            | Self::History { number, .. }
            | Self::Timeline { number, .. }
            | Self::Comments { number, .. }
            | Self::Edit { number, .. }
            | Self::SetYolo { number, .. }
            | Self::Undraft { number, .. }
            | Self::Claim { number, .. }
            | Self::Ready { number, .. }
            | Self::AssignBoss { number, .. }
            | Self::FinishPlan { number, .. }
            | Self::Unassign { number, .. }
            | Self::Comment { number, .. }
            | Self::Status { number, .. }
            | Self::StatusHistory { number, .. }
            | Self::StatusView { number }
            | Self::ResolveComment { number, .. }
            | Self::Close { number, .. }
            | Self::Block { number, .. }
            | Self::SetBlockers { number, .. }
            | Self::Reopen { number, .. }
            | Self::Delete { number, .. }
            | Self::Restore { number } => Some(*number),
        }
    }
}

#[derive(Debug, Clone, Copy, Default, Serialize, Deserialize, clap::ValueEnum)]
#[serde(rename_all = "lowercase")]
pub enum CommentSort {
    #[default]
    Newest,
    Oldest,
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize, clap::ValueEnum)]
#[serde(rename_all = "lowercase")]
pub enum StatusLevel {
    Green,
    Orange,
    Red,
}
impl StatusLevel {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Green => "green",
            Self::Orange => "orange",
            Self::Red => "red",
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Request {
    pub version: u32,
    pub project: Project,
    pub project_override: Option<String>,
    pub actor: Option<Actor>,
    pub operation: Operation,
    pub request_id: Option<String>,
}

pub fn identifier(value: &str, name: &str, max: usize) -> Result<()> {
    if value.trim().is_empty() || value.len() > max || value.chars().any(char::is_control) {
        return Err(Error::invalid(format!(
            "{name} must be nonblank, at most {max} bytes, and contain no control characters"
        )));
    }
    Ok(())
}

pub fn database_path() -> Result<PathBuf> {
    database_path_for_installation(&std::env::current_exe()?)
}

/// Resolve a staged upgrade's database using the installed CLI's state pointer.
/// Environment overrides follow the same precedence as ordinary commands.
pub fn database_path_for_installation(exe: &std::path::Path) -> Result<PathBuf> {
    if let Some(path) = std::env::var_os("HEY_BOSS_ISSUE_DB").filter(|p| !p.is_empty()) {
        let path = PathBuf::from(path);
        if !path.is_absolute() {
            return Err(Error::invalid("HEY_BOSS_ISSUE_DB must be absolute"));
        }
        return Ok(path);
    }
    if let Some(path) = std::env::var_os("HEY_BOSS_STATE_DIR").filter(|p| !p.is_empty()) {
        let path = PathBuf::from(path);
        if !path.is_absolute() {
            return Err(Error::invalid("HEY_BOSS_STATE_DIR must be absolute"));
        }
        return Ok(path.join("issues.db"));
    }
    // Linux current_exe() names the unlinked inode after CLI replacement.
    // Explicit database overrides must work while that worker drains.
    let exe = exe.canonicalize()?;
    match std::fs::read_to_string(exe.with_file_name("hey-boss.state")) {
        Ok(value) => {
            let path = PathBuf::from(value.trim());
            if !path.is_absolute() {
                return Err(Error::invalid(
                    "hey-boss.state must contain an absolute state directory",
                ));
            }
            return Ok(path.join("issues.db"));
        }
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
        Err(e) => return Err(e.into()),
    }
    let home = std::env::var_os("HOME")
        .filter(|p| !p.is_empty())
        .ok_or_else(|| Error::invalid("HOME is unavailable"))?;
    let root = PathBuf::from(home);
    if !root.is_absolute() {
        return Err(Error::invalid("HOME must be absolute"));
    }
    #[cfg(target_os = "macos")]
    let root = root.join("Library/Application Support/hey-boss");
    #[cfg(not(target_os = "macos"))]
    let root = match std::env::var_os("XDG_DATA_HOME").filter(|p| !p.is_empty()) {
        Some(path) => {
            let path = PathBuf::from(path);
            if !path.is_absolute() {
                return Err(Error::invalid("XDG_DATA_HOME must be absolute"));
            }
            path.join("hey-boss")
        }
        None => root.join(".local/share/hey-boss"),
    };
    Ok(root.join("issues.db"))
}
