use clap::{Args, Subcommand};
use hey_boss::issues::{self, Error, Operation, Request, Result, Store};
use serde_json::{Value, json};
use std::io::Read;
use std::path::PathBuf;

#[derive(Args)]
#[command(
    after_help = "Project defaults to the registered Git repository (shared by worktrees), or nearest registered parent directory.\nIf none exists, use --project <name-or-id> or run `hey-boss project init`.\nMarkdown bodies and comments are stored in SQLite. Use --body - for stdin.\nUse --agent ID or HEY_BOSS_AGENT_ID if your session cannot be detected.\nConnected companions use the supervisor tunnel for status updates, assignment and drafting.\nUse --supervisor for remote metadata edits; no SSH hostname or work claim is needed.\nRun `hey-boss issue <command> --help` for details."
)]
pub struct Options {
    /// Full project ID or an unambiguous short name; defaults to this checkout.
    #[arg(long, global = true)]
    project: Option<String>,
    /// Stable session identity (also HEY_BOSS_AGENT_ID).
    #[arg(long, global = true)]
    agent: Option<String>,
    /// Authoritative SSH host (also HEY_BOSS_ISSUE_HOST); never falls back locally.
    #[arg(long, global = true)]
    host: Option<String>,
    /// Use the connected supervisor for guarded metadata, Ready, close or reopen (no SSH or work claim).
    #[arg(long, global = true, conflicts_with = "host")]
    supervisor: bool,
    /// Print structured results and operational errors.
    #[arg(long, global = true)]
    pub json: bool,
    /// Deduplicate a retried mutation; reuse only for the identical operation.
    #[arg(long, global = true)]
    request_id: Option<String>,
    #[command(subcommand)]
    action: Action,
}

#[derive(Args)]
pub struct GlobalOptions {
    #[arg(long, global = true)]
    pub json: bool,
    /// Authoritative issue store; omit for this machine.
    #[arg(long, global = true)]
    host: Option<String>,
    #[arg(long, global = true)]
    request_id: Option<String>,
    #[command(subcommand)]
    action: GlobalSettingsAction,
}
#[derive(Subcommand)]
enum GlobalSettingsAction {
    Show,
    /// Shared dictation hints; quote phrases containing spaces.
    Vocabulary {
        #[command(subcommand)]
        action: Option<VocabularyAction>,
    },
    Set {
        #[arg(long)]
        boss_name: Option<String>,
        #[arg(long, action = clap::ArgAction::Set)]
        auto_close_merged_prs: Option<bool>,
        #[arg(long = "selected-skill")]
        selected_skills: Option<Vec<String>>,
        #[arg(long)]
        sync_skills: bool,
        #[arg(long, hide = true)]
        if_version: Option<i64>,
    },
}
#[derive(Subcommand)]
enum VocabularyAction {
    Rename {
        old: String,
        new: String,
    },
    Add {
        #[arg(required = true, num_args = 1..)]
        words: Vec<String>,
    },
    Remove {
        #[arg(required = true, num_args = 1..)]
        words: Vec<String>,
    },
    #[command(hide = true)]
    Initialize {
        #[arg(long)]
        file: PathBuf,
    },
}
pub fn run_global(options: &GlobalOptions) -> Result<()> {
    let operation = match &options.action {
        GlobalSettingsAction::Show => Operation::GlobalSettings,
        GlobalSettingsAction::Vocabulary { action } => Operation::DictationVocabulary {
            operation: match action {
                None => issues::vocabulary::Operation::Show,
                Some(VocabularyAction::Add { words }) => issues::vocabulary::Operation::Add {
                    words: words.clone(),
                },
                Some(VocabularyAction::Remove { words }) => issues::vocabulary::Operation::Remove {
                    words: words.clone(),
                },
                Some(VocabularyAction::Rename { old, new }) => {
                    issues::vocabulary::Operation::Rename {
                        old: old.clone(),
                        new: new.clone(),
                    }
                }
                Some(VocabularyAction::Initialize { file }) => {
                    let text = read_text(std::fs::File::open(file)?, 65_792)?;
                    issues::vocabulary::Operation::Initialize {
                        words: text
                            .lines()
                            .filter(|line| !line.trim().is_empty())
                            .map(str::to_owned)
                            .collect(),
                    }
                }
            },
        },
        GlobalSettingsAction::Set {
            boss_name,
            auto_close_merged_prs,
            selected_skills,
            sync_skills,
            if_version,
        } => Operation::ConfigureGlobal {
            quiet_hours: None,
            boss_name: boss_name.clone(),
            auto_close_merged_prs: *auto_close_merged_prs,
            selected_skills: selected_skills.clone(),
            sync_skills: *sync_skills,
            if_version: *if_version,
        },
    };
    run(&Options {
        project: None,
        agent: Some("human:boss".into()),
        host: options.host.clone(),
        supervisor: false,
        json: options.json,
        request_id: options.request_id.clone(),
        action: Action::GlobalSettings {
            operation: Box::new(operation),
        },
    })
}

#[derive(Args)]
struct Body {
    /// Markdown or HTML source; '-' reads UTF-8 from stdin (up to 1 MiB).
    #[arg(long, conflicts_with = "file")]
    body: Option<String>,
    /// Import a UTF-8 Markdown or HTML file; '-' reads stdin.
    #[arg(long, visible_alias = "markdown-file", conflicts_with = "body")]
    file: Option<PathBuf>,
}
impl Body {
    fn read(&self) -> Result<Option<String>> {
        let value = if self.body.as_deref() == Some("-")
            || self.file.as_deref() == Some(std::path::Path::new("-"))
        {
            Some(read_text(std::io::stdin(), issues::BODY_LIMIT)?)
        } else if let Some(path) = &self.file {
            use std::os::unix::fs::OpenOptionsExt;
            let file = std::fs::OpenOptions::new()
                .read(true)
                .custom_flags(libc::O_NONBLOCK)
                .open(path)?;
            if !file.metadata()?.is_file() {
                return Err(Error::invalid("Document path must be a regular file"));
            }
            Some(read_text(file, issues::BODY_LIMIT)?)
        } else {
            self.body.clone()
        };
        if value.as_ref().is_some_and(|s| s.len() > issues::BODY_LIMIT) {
            return Err(Error::invalid("Document exceeds 1 MiB"));
        }
        Ok(value)
    }
}

#[derive(Args)]
struct ListFilters {
    /// Return paginated summary fields without bodies, commits or provenance.
    #[arg(long, requires = "json")]
    compact: bool,
    #[arg(long, conflicts_with = "unassigned")]
    mine: bool,
    #[arg(long)]
    unassigned: bool,
    /// Filter by an exact session ID, or boss.
    #[arg(long, conflicts_with_all = ["mine", "unassigned"])]
    assignee: Option<String>,
    /// Require each supplied label (repeatable).
    #[arg(long = "label")]
    labels: Vec<String>,
    /// Retrieve every matching issue in queue order, without pagination.
    #[arg(long, conflicts_with_all = ["limit", "offset"])]
    all: bool,
    #[arg(long, default_value_t = 50, value_parser = clap::value_parser!(u32).range(1..=100))]
    limit: u32,
    #[arg(long, default_value_t = 0)]
    offset: u32,
}

impl ListFilters {
    fn operation(&self, state: &str, search: Option<&str>) -> Operation {
        Operation::List {
            compact: self.compact,
            state: state.into(),
            mine: self.mine,
            unassigned: self.unassigned,
            assignee: self.assignee.as_ref().map(|id| {
                if id == "boss" {
                    "human:boss".into()
                } else {
                    id.clone()
                }
            }),
            labels: self.labels.clone(),
            search: search.map(str::to_owned),
            limit: self.limit,
            offset: self.offset,
            all: self.all,
        }
    }
}

#[derive(Subcommand)]
enum Action {
    /// Inspect a worktree's live session or link it to an existing draft issue.
    Session {
        worktree: PathBuf,
        #[arg(long)]
        issue: Option<i64>,
        #[arg(long, requires = "issue")]
        link: bool,
    },
    /// Inspect a saved mutation receipt without retrying it. Use the original --agent and --project.
    Request {
        /// Original request ID (not --request-id).
        id: String,
    },
    /// Protect and reconcile a reported task process on the machine that owns it.
    Attempt {
        #[command(subcommand)]
        command: AttemptAction,
    },
    /// Atomically update guarded labels and ownership; the entire array is one group.
    #[command(
        after_help = "JSON array (up to 100 issues / 1 MiB):\n  [{\"number\":1,\"expected_assignee\":\"codex:session\",\"add_labels\":[\"rework needed\"],\"remove_labels\":[\"PR ready\"],\"assignment\":\"unassign\"}]\nexpected_assignee defaults to null (unassigned). assignment: keep (default), unassign, boss.\nUse --request-id for explicit retries.\nGuard rejection returns applied:false and per-issue rejected/blocked results; no issue changes.\nThe caller assesses readiness; this command never closes issues or controls workers."
    )]
    Batch {
        /// JSON array file; '-' reads stdin.
        #[arg(long)]
        file: PathBuf,
    },
    /// Upgrade preflight; use the destination installation's state directory.
    #[command(hide = true)]
    Migrate {
        #[arg(long)]
        installation: PathBuf,
    },
    /// Import GitHub issues and delete the originals only after verifying the copy.
    DrainGithub {
        /// Source GitHub repository; defaults to this checkout's GitHub repository.
        #[arg(long)]
        repo: Option<String>,
        /// GitHub login of the creator; defaults to the authenticated gh user.
        #[arg(long, conflicts_with = "all_authors")]
        author: Option<String>,
        /// Include issues created by anyone instead of the default author filter.
        #[arg(long)]
        all_authors: bool,
        #[arg(long, default_value = "open", value_parser = ["open", "closed", "all"])]
        state: String,
    },
    #[command(skip)]
    GlobalSettings { operation: Box<Operation> },
    /// Save named issue-list filters as project shortcuts.
    Filter {
        #[command(subcommand)]
        command: FilterAction,
    },
    /// Shared and conditional project prompts, worktree choices, and PR behavior.
    Settings {
        #[command(subcommand)]
        command: SettingsAction,
    },
    /// Project shelf transport used by the g terminal client (JSON on stdin).
    #[command(hide = true)]
    Shelf,
    #[command(hide = true)]
    CodeReview,
    #[command(hide = true)]
    CodeReviewProjects,
    /// Read recent verdict comments or link a saved code review to an issue.
    Review {
        #[command(subcommand)]
        command: ReviewAction,
    },
    /// Attach, list, or remove first-class pull request links.
    Pr {
        #[command(subcommand)]
        command: PrAction,
    },
    /// Attach, list, or remove deduplicated Git commits and agent trace links.
    Commit {
        #[command(subcommand)]
        command: CommitAction,
    },
    /// Create, link, list, or unlink full issues as subtasks.
    #[command(visible_alias = "subtasks", after_help = SUBTASK_SCHEDULING_HELP)]
    Subtask {
        #[command(subcommand)]
        command: SubtaskAction,
    },
    /// Serve the fast issue web app on localhost. Ctrl+C stops the server.
    Web {
        /// Local HTTP port; use 0 to pick an available port.
        #[arg(long, default_value_t = 4781)]
        port: u16,
        /// Disable background discovery of projects used by running local agents.
        #[arg(long)]
        no_discovery: bool,
        /// Private Tailscale Serve HTTPS origin, e.g. https://mac.tailnet.ts.net:8443.
        /// Keeps the listener on loopback; configure Tailscale Serve separately.
        #[arg(long)]
        mobile_origin: Option<String>,
        /// Allow direct private-subnet access while a cached check matches this public IPv4.
        #[arg(long, value_name = "IP", conflicts_with = "mobile_origin")]
        allow_public_ip: Option<std::net::Ipv4Addr>,
    },
    /// List projects by recent activity, with issue state counts.
    Projects {
        /// Include hidden projects.
        #[arg(long)]
        all: bool,
    },
    /// Configure and control automatic Codex issue workers.
    Worker {
        #[command(subcommand)]
        command: WorkerAction,
    },
    /// Hide this project from the switcher; keep all issues and history.
    HideProject,
    /// Show a hidden project again.
    RestoreProject,
    /// List open issues in the current project.
    #[command(
        after_help = "Compact JSON: identity, lifecycle, assignment/allocation health, labels, parent/dependency IDs and PR URL/purpose/status. Bodies, commits, provenance and evidence are not loaded. Follow next_offset until null; omitted does not mean absent. Details: docs/compact-reads.md."
    )]
    List {
        #[arg(long, default_value = "open", value_parser = ["active", "open", "blocked", "ready", "closed", "all", "deleted"])]
        state: String,
        /// Literal substring in the title or body.
        #[arg(long)]
        search: Option<String>,
        #[command(flatten)]
        filters: ListFilters,
    },
    /// Opt in to background search indexing on this machine; no key is requested.
    SearchIndex {
        #[arg(long, conflicts_with = "disable")]
        enable: bool,
        #[arg(long)]
        disable: bool,
    },
    /// Find active issues; opt in with search-index --enable for ranked search.
    Search {
        /// Words or a description of what you want to find.
        query: String,
        /// Use the original literal title/body filter and queue order, without an API call.
        #[arg(long)]
        literal: bool,
        /// Active includes open, ready, and blocked; all also includes closed.
        #[arg(long, default_value = "active", value_parser = ["active", "open", "blocked", "ready", "closed", "all", "deleted"])]
        state: String,
        #[command(flatten)]
        filters: ListFilters,
    },
    /// Move an inactive issue to an existing project, preserving its history.
    Transfer {
        number: i64,
        #[arg(long)]
        destination: String,
        #[arg(long, hide = true, default_value_t = 0)]
        if_version: i64,
    },
    /// Move an issue, or all matches to the top/bottom while preserving their order.
    #[command(
        after_help = "Example: issue move --match-label e2e-case --to bottom\nMatchers select every match (open by default), not just the first page.\nSingle moves use issue_move; matching changes use issue_matching on the supervisor tunnel.\nThe CLI captures the queue version. Concurrent moves conflict; disconnection never saves locally.\nRetry uncertain results with the identical command and the same --request-id."
    )]
    Move {
        number: Option<i64>,
        #[command(flatten)]
        matching: issues::IssueMatcher,
        /// Move to an end of the queue, preserving the order of matching issues.
        #[arg(long, value_enum, conflicts_with_all = ["before", "after"])]
        to: Option<issues::QueueEnd>,
        #[arg(long, conflicts_with = "after")]
        before: Option<i64>,
        #[arg(long)]
        after: Option<i64>,
        #[arg(long, hide = true)]
        if_order_version: Option<i64>,
    },
    /// Show the complete Markdown body and the latest 20 comments.
    #[command(
        after_help = "Use --compact --json for full requirements, current guards, dependencies and PR links without commit/provenance or attachment histories.\nComments page from newest to oldest, displayed chronologically within each page.\nThe comment page targets 64 KiB; a single larger comment is returned whole. Bodies are never truncated.\nRead completeness and next_offset; omitted evidence is not absent evidence. Pages may shift as comments arrive.\nWorks with --supervisor; both ends must support issue_detail_compact."
    )]
    View {
        number: i64,
        /// Return bounded detail with explicit omissions and comment pagination.
        #[arg(long)]
        compact: bool,
        /// Maximum comments in a compact page (also limited by its byte target).
        #[arg(long, requires = "compact", value_parser = clap::value_parser!(u32).range(1..=100))]
        comments_limit: Option<u32>,
        /// Skip this many newest comments in compact detail.
        #[arg(long, requires = "compact")]
        comments_offset: Option<u32>,
    },
    /// Inspect fleet allocation without claiming, synchronizing, or changing workers.
    Allocation { number: i64 },
    /// Read comments without audit events; newest first by default.
    Comments {
        number: i64,
        #[arg(long, default_value_t = 20, value_parser = clap::value_parser!(u32).range(1..=100))]
        limit: u32,
        #[arg(long, default_value_t = 0)]
        offset: u32,
        #[arg(long, value_enum, default_value = "newest")]
        sort: issues::CommentSort,
    },
    /// Show the audit trail, including every comment and previous body revisions.
    History {
        number: i64,
        #[arg(long, default_value_t = 20, value_parser = clap::value_parser!(u32).range(1..=100))]
        limit: u32,
        #[arg(long, default_value_t = 0)]
        offset: u32,
    },
    /// Create an open, unassigned issue. The body defaults to empty.
    Create {
        /// Create in a paused project despite its pause reason; pickup stays paused.
        #[arg(long)]
        force: bool,
        /// Save files with the issue atomically (up to eight, 10 MiB total).
        #[arg(long = "attachment", value_name = "PATH")]
        attachments: Vec<PathBuf>,
        /// Explicitly place the new issue first (default only for human: identities).
        #[arg(long, conflicts_with = "at_bottom")]
        at_top: bool,
        /// Append the new issue to the project queue (the agent default).
        #[arg(long)]
        at_bottom: bool,
        #[arg(long)]
        draft: bool,
        #[arg(long)]
        title: String,
        #[command(flatten)]
        body: Body,
        #[arg(long = "label")]
        labels: Vec<String>,
        /// Issues that block this new issue; starts in Blocked state immediately.
        #[arg(long = "blocked-by", visible_alias = "by", value_delimiter = ',')]
        blocked_by: Vec<i64>,
        /// Atomically create follow-up issues in sequence, each blocked by the previous one.
        #[arg(long = "then")]
        then_titles: Vec<String>,
    },
    /// Replace supplied fields; omitted fields are preserved.
    #[command(
        after_help = "Example: issue edit --match-label e2e-case --draft\nExample: issue edit --match-draft --label 'migration bug findings'\nOn a companion, --draft uses the existing supervisor tunnel.\nInspect supported operations with `hey-boss fleet capabilities`; no SSH hostname or claim is needed."
    )]
    Edit {
        #[arg(long)]
        draft: bool,
        number: Option<i64>,
        #[command(flatten)]
        matching: issues::IssueMatcher,
        #[arg(long)]
        title: Option<String>,
        #[command(flatten)]
        body: Body,
        #[arg(long = "label")]
        add_labels: Vec<String>,
        #[arg(long = "remove-label")]
        remove_labels: Vec<String>,
        /// Reject the edit if another writer has changed this version.
        #[arg(long, hide = true)]
        if_version: Option<i64>,
    },
    /// Make a draft runnable.
    #[command(
        after_help = "Uses the supervisor tunnel on companions. Requires unassigned, unreserved work and issue_undraft support. The CLI captures the current version; reuse --request-id after an uncertain response."
    )]
    Undraft {
        number: i64,
        #[arg(long, hide = true)]
        if_version: Option<i64>,
    },

    /// Show the calling session identity and resolved project.
    Whoami,
    /// Atomically assign an open issue to this session.
    #[command(
        visible_alias = "assign-to-myself",
        after_help = "To resume a released manual claim, retain its saved --agent ID.\nInspect first with `hey-boss issue allocation NUMBER` (add --json for structured reasons).\nCompanions sync automatically. With missing local allocation, inspect the supervisor using\n`hey-boss issue allocation NUMBER --host SUPERVISOR`; if unreserved or reserved for your\nmachine, claim using `hey-boss issue claim NUMBER --host SUPERVISOR --agent SAVED_ID`.\nThe supervisor reserves unallocated work atomically. Wait for local allocation before offline work.\nFor another machine's reservation, resume there or ask Boss for a handoff.\n--force is an explicit takeover override, never an allocation or synchronization recovery step."
    )]
    Claim {
        number: i64,
        /// Explicitly take over another session's claim.
        #[arg(long)]
        force: bool,
    },
    /// Assign to github, boss, unassigned, or machine:MACHINE_ID.
    #[command(
        after_help = "After handing your claimed task to Ready, run `hey-boss issue assign NUMBER github` to enable its watcher while preserving Ready and dependent usability.\nThe CLI guards the current version and uses the supervisor tunnel on companions.\nAnother owner's handoff requires Boss to assign GitHub in the web UI. Boss-owned work can return to the queue with `hey-boss issue unassign NUMBER`.\nFor uncertain results, retry the identical command with the same --request-id."
    )]
    Assign {
        number: i64,
        target: String,
        /// Full {report, policy} JSON array (up to 64 MiB; losslessly compressed for transport, 4 MiB compressed limit). GitHub only; CI may still be running or missing.
        #[arg(long, value_name = "PATH")]
        reviewed_evidence: Option<PathBuf>,
        /// Current issue version from issue view.
        #[arg(long, hide = true, default_value_t = 0)]
        if_version: i64,
    },
    /// Hand an attached PR to Boss and unblock dependents; caller assesses usability.
    #[command(
        after_help = "Ready records development usability, not passing CI, merge, completion, or production approval.\nFor a draft source, --keep-draft preserves its no-worker scope while unblocking eligible dependents.\nIt requires an unreserved draft; the CLI captures the handoff state automatically.\nIt never undrafts or launches a worker. Ordinary drafts remain unschedulable.\nReopen the source to withdraw its handoff; the draft flag is retained."
    )]
    Ready {
        number: i64,
        /// Acknowledge the current requirements for your owning run; later edits invalidate it.
        #[arg(long)]
        acknowledge_requirements: bool,
        /// Legacy flag; never overrides a Ready ownership or reservation guard.
        #[arg(long)]
        force: bool,
        /// Version from issue view --json; supply all three guards together.
        #[arg(long, hide = true, requires_all = ["expected_assignee", "expected_reservation", "request_id"])]
        if_version: Option<i64>,
        /// Exact assignee from ready_guard; use unassigned for null.
        #[arg(long, hide = true, requires = "if_version")]
        expected_assignee: Option<String>,
        /// Opaque ready_guard.expected_reservation from the same view.
        #[arg(long, hide = true, requires = "if_version")]
        expected_reservation: Option<String>,
        /// Reconcile a manual hold atomically; dependencies retained.
        #[arg(long)]
        clear_manual_hold: bool,
        /// Record a development handoff while retaining draft/no-worker scope.
        #[arg(long)]
        keep_draft: bool,
    },
    /// Assign an open issue to Boss.
    #[command(visible_alias = "assign-boss")]
    AssignToBoss {
        number: i64,
        #[arg(long)]
        force: bool,
    },
    /// Finish your planning run, convert the issue to Implement and assign it to Boss.
    #[command(
        after_help = "Save the plan in the issue description first. The issue stays Open and its dependents stay blocked.\nRequires the owning worker run and a Plan task; captures version, owner and reservation guards automatically.\nRetry uncertain results with the same --request-id."
    )]
    FinishPlan { number: i64 },
    /// Remove your or Boss's assignment, leaving the issue open.
    Unassign {
        number: i64,
        /// Explicitly remove another session's claim.
        #[arg(long)]
        force: bool,
    },
    /// Append a Markdown comment.
    Comment {
        number: i64,
        #[command(flatten)]
        body: Body,
        /// Override the agent comment limit of 2 lines and 300 characters.
        #[arg(long)]
        allow_long_comment: bool,
    },
    /// Publish a short progress update (green=on track, orange=at risk, red=in trouble).
    #[command(
        after_help = "Companions save through the connected supervisor before acknowledging status. Offline writes are rejected.\nRetry an uncertain write with the same --request-id."
    )]
    Status {
        number: i64,
        #[arg(value_enum)]
        level: issues::StatusLevel,
        /// One line of simple human language, up to 500 characters.
        #[arg(long)]
        comment: String,
    },
    /// Read progress updates, newest first, separately from durable comments.
    StatusHistory {
        number: i64,
        #[arg(long, default_value_t = 20)]
        limit: u32,
        #[arg(long, default_value_t = 0)]
        offset: u32,
    },
    /// Resolve a comment while preserving its content.
    ResolveComment { number: i64, comment_id: i64 },
    /// Reopen a resolved comment.
    UnresolveComment { number: i64, comment_id: i64 },
    /// Complete an issue and clear its claim, preserving attribution.
    #[command(
        after_help = "Use --supervisor to close an eligible completed handoff through the connected fleet tunnel.\nThe CLI captures version, owner and reservation guards; --force is not supported on this route.\nFor uncertain results, retry the identical command with the same --request-id."
    )]
    Close {
        number: i64,
        /// Save a final Markdown comment in the same transaction.
        #[arg(long)]
        comment: Option<String>,
        /// Override the agent comment limit of 2 lines and 300 characters.
        #[arg(long, requires = "comment")]
        allow_long_comment: bool,
        /// Close even when another session owns the claim.
        #[arg(long)]
        force: bool,
    },
    /// Set the issues blocking this issue; omit blockers to remove all links.
    /// With --supervisor, requires issue_dependencies support. Only unassigned, unreserved work is eligible; --force is not
    /// supported and there is no local fallback.
    BlockedBy {
        number: i64,
        blockers: Vec<i64>,
        #[arg(long, hide = true)]
        if_version: Option<i64>,
        #[arg(long)]
        force: bool,
    },
    /// Block an issue and clear its claim. Use rarely: make every effort to resolve
    /// it first, ask the user for help via hey-boss notif ask, and describe the blocker.
    Block {
        number: i64,
        /// Issue that must be Ready (PR projects) or Closed first; repeat for multiple blockers.
        #[arg(long = "by")]
        blockers: Vec<i64>,
        #[arg(long)]
        comment: Option<String>,
        /// Override the agent comment limit of 2 lines and 300 characters.
        #[arg(long, requires = "comment")]
        allow_long_comment: bool,
        #[arg(long)]
        force: bool,
    },
    /// Reopen a blocked, ready, or closed issue without assigning it.
    Reopen {
        number: i64,
        /// Clear only a reconciled manual hold; unresolved dependencies keep the issue Blocked.
        #[arg(long)]
        clear_manual_hold: bool,
        /// Reject reopening if another writer has changed this version.
        #[arg(long, hide = true)]
        if_version: Option<i64>,
    },
    /// Soft-delete an issue; its number and history are retained.
    Delete {
        number: Option<i64>,
        #[command(flatten)]
        matching: issues::IssueMatcher,
        /// Delete even when another session owns the claim.
        #[arg(long)]
        force: bool,
    },
    /// Recover a deleted issue without restoring its former claim.
    Restore {
        number: Option<i64>,
        #[command(flatten)]
        matching: issues::IssueMatcher,
    },
    #[command(hide = true)]
    Rpc,
}

#[derive(Subcommand)]
enum AttemptAction {
    /// Save original owner, attempt ID, PID/start identity, log_path and worktree from JSON.
    Hold {
        number: i64,
        #[arg(long)]
        file: PathBuf,
        #[arg(long, hide = true, default_value_t = 0)]
        if_version: i64,
    },
    /// Read current process, log and Git evidence; save JSON for review before reconciliation.
    Inspect { number: i64 },
    /// Release only after terminal evidence matches the reviewed inspect JSON.
    Reconcile {
        number: i64,
        #[arg(long)]
        file: PathBuf,
        /// Reviewed success/failure and retained Git/log outcome.
        #[arg(long)]
        outcome: String,
        #[arg(long, hide = true, default_value_t = 0)]
        if_version: i64,
    },
}

#[derive(Subcommand)]
enum SubtaskAction {
    /// List immediate subtasks in the project queue order.
    List {
        number: i64,
        /// Include deleted subtasks so they can be unlinked.
        #[arg(long)]
        all: bool,
    },
    /// Create and link a child issue atomically.
    #[command(after_help = SUBTASK_SCHEDULING_HELP)]
    Create {
        /// Create in a paused project despite its pause reason; pickup stays paused.
        #[arg(long)]
        force: bool,
        number: i64,
        #[arg(long)]
        title: String,
        #[command(flatten)]
        body: Body,
        #[arg(long = "label")]
        labels: Vec<String>,
        #[arg(long, hide = true)]
        if_version: Option<i64>,
        /// Issues that block this new subtask; starts in Blocked state immediately.
        #[arg(long = "blocked-by", visible_alias = "by", value_delimiter = ',')]
        blocked_by: Vec<i64>,
        /// Atomically create follow-up subtasks in sequence, each blocked by the previous one.
        #[arg(long = "then")]
        then_titles: Vec<String>,
    },
    /// Link an existing issue; unlink its previous parent first.
    #[command(after_help = SUBTASK_SCHEDULING_HELP)]
    Add {
        number: i64,
        child: i64,
        #[arg(long, hide = true)]
        if_version: Option<i64>,
        #[arg(long, hide = true)]
        if_child_version: Option<i64>,
    },
    /// Unlink a subtask while preserving its issue and history.
    #[command(after_help = SUBTASK_SCHEDULING_HELP)]
    Remove {
        number: i64,
        child: i64,
        #[arg(long, hide = true)]
        if_version: Option<i64>,
        #[arg(long, hide = true)]
        if_child_version: Option<i64>,
    },
}

const SUBTASK_SCHEDULING_HELP: &str = "Declare intentional sequences with `issue blocked-by CHILD PREDECESSOR`.\nReady handoff and parent completion are unchanged.\nSubtasks affect scheduling: unfinished descendants put the parent in Blocked.\nChanges that would release an existing parent or ancestor claim are rejected atomically,\neven for the claim owner.\nFor a scheduling dependency, have the owner explicitly unassign the affected issue first.";

#[derive(Subcommand)]
enum CommitAction {
    /// Attach a commit (defaults to HEAD); duplicate SHAs and prefixes are deduplicated.
    Add {
        number: i64,
        #[arg(default_value = "HEAD")]
        commit: String,
        #[arg(long)]
        title: Option<String>,
    },
    /// Show a stored review, including its complete patch and comments.
    Show { number: i64, commit: String },
    /// Export the stored commit as a git-am mail patch (with the edited message).
    Patch { number: i64, commit: String },
    /// Read review comments with file, line range and exact source context.
    Comments { number: i64, commit: String },
    /// Remove an attached commit by SHA, prefix, or URL.
    Remove { number: i64, commit: String },
    /// List commits attached to an issue.
    List { number: i64 },
}

#[derive(Subcommand)]
enum ReviewAction {
    /// Show the project's last 20 nonempty verdict comments, newest first.
    History,
    Add {
        number: i64,
        id: i64,
    },
    Remove {
        number: i64,
        id: i64,
    },
}
#[derive(Subcommand)]
enum PrAction {
    /// Attach a PR; existing links keep their recorded purpose. Supports --supervisor without a work claim.
    Add {
        number: i64,
        url: String,
        #[arg(long, value_enum, default_value = "unspecified")]
        purpose: issues::PrPurpose,
    },
    /// Change an attached PR's purpose without removing its history.
    Classify {
        number: i64,
        url: String,
        #[arg(long, value_enum)]
        purpose: issues::PrPurpose,
    },
    Remove {
        number: i64,
        url: String,
    },
    /// Read attached PRs; --supervisor reads the authoritative store.
    List {
        number: i64,
    },
}
#[derive(Subcommand)]
enum FilterAction {
    /// Save or replace a named shortcut. The URL supplies the project and filters.
    Save { name: String, url: String },
    /// List this project's saved shortcuts.
    List,
    /// Remove a named shortcut from this project.
    Delete { name: String },
}

#[derive(Subcommand)]
enum SettingsAction {
    /// Compose a Markdown sequence against saved prompt sections without running it.
    Compose {
        /// Markdown file, or - for stdin.
        file: PathBuf,
    },
    Show,
    Set {
        /// Codex model ID; an empty value inherits the machine's configuration.
        #[arg(long)]
        worker_model: Option<String>,
        /// Codex reasoning level; an empty value inherits the machine's configuration.
        #[arg(long)]
        worker_reasoning: Option<String>,
        /// Stop new worker pickup for this project on every machine.
        #[arg(long, conflicts_with = "resume")]
        pause: bool,
        /// Resume worker pickup for this project.
        #[arg(long)]
        resume: bool,
        /// Explain the pause to agents creating issues (required when pausing).
        #[arg(long, conflicts_with = "resume")]
        reason: Option<String>,
        /// Legacy spelling; global profile settings own this value.
        #[arg(long, hide = true)]
        boss_name: Option<String>,
        #[arg(long)]
        prompt: Option<String>,
        #[arg(long, conflicts_with = "no_worktree")]
        worktree: bool,
        #[arg(long)]
        no_worktree: bool,
        #[arg(long, conflicts_with = "no_prs")]
        prs_enabled: bool,
        #[arg(long)]
        no_prs: bool,
        #[arg(long, conflicts_with = "no_drafts")]
        drafts_enabled: bool,
        #[arg(long)]
        no_drafts: bool,
        #[arg(long, conflicts_with = "no_artifacts")]
        artifacts_enabled: bool,
        #[arg(long)]
        no_artifacts: bool,
        #[arg(long, conflicts_with = "no_code_reviews")]
        code_reviews_enabled: bool,
        #[arg(long)]
        no_code_reviews: bool,
        /// Make project config, prompts and job definitions available to Git.
        #[arg(long)]
        track_config: Option<bool>,
    },
}
#[derive(Subcommand)]
enum WorkerAction {
    /// List independent workers. Prefer `hey-boss worker status`.
    Status,
}

fn read_text(reader: impl Read, limit: usize) -> Result<String> {
    let mut bytes = Vec::new();
    reader.take(limit as u64 + 1).read_to_end(&mut bytes)?;
    if bytes.len() > limit {
        return Err(Error::invalid(format!("Input exceeds {limit} bytes")));
    }
    String::from_utf8(bytes).map_err(|_| Error::invalid("Input must be UTF-8"))
}

impl Options {
    pub fn json_output(&self) -> bool {
        self.json || matches!(self.action, Action::Rpc)
    }
    fn operation(&self) -> Result<Operation> {
        Ok(match &self.action {
            Action::Session { .. } => unreachable!("handled before issue dispatch"),
            Action::Request { id } => Operation::RequestStatus { id: id.clone() },
            Action::Attempt { command } => match command {
                AttemptAction::Hold {
                    number,
                    file,
                    if_version,
                } => Operation::HoldAttempt {
                    number: *number,
                    if_version: *if_version,
                    report: serde_json::from_str(
                        &Body {
                            body: None,
                            file: Some(file.clone()),
                        }
                        .read()?
                        .unwrap(),
                    )?,
                },
                AttemptAction::Inspect { number } => Operation::InspectAttempt { number: *number },
                AttemptAction::Reconcile {
                    number,
                    file,
                    if_version,
                    outcome,
                } => {
                    let value: Value = serde_json::from_str(
                        &Body {
                            body: None,
                            file: Some(file.clone()),
                        }
                        .read()?
                        .unwrap(),
                    )?;
                    Operation::ReconcileAttempt {
                        number: *number,
                        if_version: *if_version,
                        evidence: serde_json::from_value(
                            value.get("evidence").cloned().unwrap_or(value),
                        )?,
                        outcome: outcome.clone(),
                    }
                }
            },
            Action::Batch { file } => {
                let raw = Body {
                    body: None,
                    file: Some(file.clone()),
                }
                .read()?
                .unwrap();
                let mut edits: Vec<Value> = serde_json::from_str(&raw)?;
                for edit in &mut edits {
                    if let Some(object) = edit.as_object_mut() {
                        object.entry("if_version").or_insert(json!(0));
                        object.entry("expected_assignee").or_insert(Value::Null);
                    }
                }
                Operation::Batch {
                    edits: serde_json::from_value(json!(edits))?,
                    matching: None,
                    change: None,
                    if_order_version: None,
                }
            }
            Action::Subtask { command } => match command {
                SubtaskAction::List { number, all } => Operation::Subtasks {
                    number: *number,
                    include_deleted: *all,
                },
                SubtaskAction::Create {
                    force,
                    number,
                    title,
                    body,
                    labels,
                    if_version,
                    blocked_by,
                    then_titles,
                } => Operation::CreateSubtask {
                    force: *force,
                    number: *number,
                    title: title.clone(),
                    body: body.read()?.unwrap_or_default(),
                    labels: labels.clone(),
                    at_top: false,
                    if_version: *if_version,
                    blockers: blocked_by.clone(),
                    then_titles: then_titles.clone(),
                },
                SubtaskAction::Add {
                    number,
                    child,
                    if_version,
                    if_child_version,
                } => Operation::AddSubtask {
                    number: *number,
                    child: *child,
                    if_version: *if_version,
                    if_child_version: *if_child_version,
                },
                SubtaskAction::Remove {
                    number,
                    child,
                    if_version,
                    if_child_version,
                } => Operation::RemoveSubtask {
                    number: *number,
                    child: *child,
                    if_version: *if_version,
                    if_child_version: *if_child_version,
                },
            },
            Action::Pr { command } => match command {
                PrAction::Add {
                    number,
                    url,
                    purpose,
                } => Operation::AddPullRequest {
                    number: *number,
                    url: url.clone(),
                    purpose: *purpose,
                },
                PrAction::Classify {
                    number,
                    url,
                    purpose,
                } => Operation::ClassifyPullRequest {
                    number: *number,
                    url: url.clone(),
                    purpose: *purpose,
                },
                PrAction::Remove { number, url } => Operation::RemovePullRequest {
                    number: *number,
                    url: url.clone(),
                },
                PrAction::List { number } => Operation::PullRequests { number: *number },
            },
            Action::Commit { command } => match command {
                CommitAction::Add {
                    number,
                    commit,
                    title,
                } => Operation::AddCommit {
                    review: None,
                    number: *number,
                    commit: commit.clone(),
                    title: title.clone(),
                },
                CommitAction::Remove { number, commit } => Operation::RemoveCommit {
                    number: *number,
                    commit: commit.clone(),
                },
                CommitAction::List { number } => Operation::Commits { number: *number },
                CommitAction::Show { number, commit }
                | CommitAction::Patch { number, commit }
                | CommitAction::Comments { number, commit } => Operation::CommitReview {
                    number: *number,
                    commit: commit.clone(),
                    operation: match command {
                        CommitAction::Show { .. } => issues::commit_reviews::Operation::View,
                        CommitAction::Patch { .. } => issues::commit_reviews::Operation::Patch,
                        _ => issues::commit_reviews::Operation::Comments,
                    },
                },
            },
            Action::Review { command } => Operation::CodeReview {
                operation: match command {
                    ReviewAction::History => issues::code_reviews::Operation::History,
                    ReviewAction::Add { number, id } => issues::code_reviews::Operation::Link {
                        issue: *number,
                        id: *id,
                    },
                    ReviewAction::Remove { number, id } => {
                        issues::code_reviews::Operation::Unlink {
                            issue: *number,
                            id: *id,
                        }
                    }
                },
            },
            Action::CodeReview => Operation::CodeReview {
                operation: serde_json::from_str(&read_text(std::io::stdin(), issues::WIRE_LIMIT)?)?,
            },
            Action::Shelf => Operation::Shelf {
                operation: serde_json::from_str(&read_text(std::io::stdin(), issues::WIRE_LIMIT)?)?,
            },
            Action::GlobalSettings { operation } => operation.as_ref().clone(),
            Action::Filter { command } => Operation::SavedFilters {
                operation: match command {
                    FilterAction::Save { name, url } => issues::saved_filters::Operation::Save {
                        name: name.clone(),
                        url: url.clone(),
                    },
                    FilterAction::List => issues::saved_filters::Operation::List,
                    FilterAction::Delete { name } => {
                        issues::saved_filters::Operation::Delete { name: name.clone() }
                    }
                },
            },
            Action::Settings { command } => match command {
                SettingsAction::Show | SettingsAction::Compose { .. } => Operation::ProjectSettings,
                SettingsAction::Set {
                    worker_model,
                    worker_reasoning,
                    pause,
                    resume,
                    reason,
                    boss_name,
                    prompt,
                    prs_enabled,
                    no_prs,
                    worktree,
                    no_worktree,
                    drafts_enabled,
                    no_drafts,
                    artifacts_enabled,
                    no_artifacts,
                    code_reviews_enabled,
                    no_code_reviews,
                    track_config,
                } => {
                    if boss_name.is_none()
                        && worker_model.is_none()
                        && worker_reasoning.is_none()
                        && !pause
                        && !resume
                        && reason.is_none()
                        && prompt.is_none()
                        && !worktree
                        && !no_worktree
                        && !prs_enabled
                        && !no_prs
                        && !drafts_enabled
                        && !no_drafts
                        && !artifacts_enabled
                        && !code_reviews_enabled
                        && track_config.is_none()
                        && !no_code_reviews
                        && !no_artifacts
                    {
                        return Err(Error::invalid(
                            "Specify a setting to change; see `hey-boss issue settings set --help`",
                        ));
                    }
                    Operation::ConfigureProject {
                        worker_model: worker_model.clone(),
                        worker_reasoning: worker_reasoning.clone(),
                        worker_permissions: None,
                        paused: if *pause {
                            Some(true)
                        } else if *resume {
                            Some(false)
                        } else {
                            None
                        },
                        pause_reason: reason.clone(),
                        subtask_scheduling: None,
                        chief_enabled: None,
                        chief_prompt: None,
                        track_config: *track_config,
                        code_reviews_enabled: if *code_reviews_enabled {
                            Some(true)
                        } else if *no_code_reviews {
                            Some(false)
                        } else {
                            None
                        },
                        artifacts_enabled: if *artifacts_enabled {
                            Some(true)
                        } else if *no_artifacts {
                            Some(false)
                        } else {
                            None
                        },
                        drafts_enabled: if *drafts_enabled {
                            Some(true)
                        } else if *no_drafts {
                            Some(false)
                        } else {
                            None
                        },
                        worktree_enabled: if *worktree {
                            Some(true)
                        } else if *no_worktree {
                            Some(false)
                        } else {
                            None
                        },
                        prompt_overrides: None,
                        boss_name: boss_name.clone(),
                        prompt: prompt.clone(),
                        prs_enabled: if *prs_enabled {
                            Some(true)
                        } else if *no_prs {
                            Some(false)
                        } else {
                            None
                        },
                        if_version: None,
                    }
                }
            },
            Action::Worker { command } => match command {
                WorkerAction::Status => Operation::Workers { worker_id: None },
            },
            Action::Projects { all } => Operation::Projects {
                include_hidden: *all,
            },
            Action::HideProject => Operation::HideProject,
            Action::RestoreProject => Operation::RestoreProject,
            Action::Whoami => Operation::Whoami,
            Action::List {
                state,
                search,
                filters,
            } => filters.operation(state, search.as_deref()),
            Action::SearchIndex { enable, disable } => Operation::SearchIndex {
                enabled: if *enable {
                    Some(true)
                } else if *disable {
                    Some(false)
                } else {
                    None
                },
            },
            Action::Search {
                query,
                state,
                filters,
                literal,
            } => {
                if *literal {
                    filters.operation(state, Some(query))
                } else {
                    let mut options = serde_json::to_value(filters.operation(state, None))?;
                    options.as_object_mut().unwrap().remove("action");
                    options.as_object_mut().unwrap().remove("search");
                    options["query"] = json!(query);
                    Operation::Search {
                        options: serde_json::from_value(options)?,
                    }
                }
            }
            Action::Move {
                number,
                matching,
                to,
                before,
                after,
                if_order_version,
            } => {
                if matching.is_empty() && to.is_none() {
                    Operation::Move {
                        number: number.ok_or_else(|| {
                            Error::invalid("Supply an issue number or matching filters")
                        })?,
                        before: *before,
                        after: *after,
                        if_order_version: *if_order_version,
                    }
                } else {
                    if before.is_some()
                        || after.is_some()
                        || number.is_some() && !matching.is_empty()
                    {
                        return Err(Error::invalid(
                            "Use an issue number or matching filters, with --to top|bottom",
                        ));
                    }
                    let mut matching = matching.clone();
                    matching.numbers.extend(number);
                    if number.is_some() {
                        matching.state = Some("all".into());
                    }
                    Operation::Batch {
                        edits: vec![],
                        matching: Some(matching),
                        change: Some(issues::MatchingChange::Move {
                            to: to.ok_or_else(|| {
                                Error::invalid("Matching moves require --to top|bottom")
                            })?,
                        }),
                        if_order_version: *if_order_version,
                    }
                }
            }
            Action::Transfer {
                number,
                destination,
                if_version,
            } => Operation::Transfer {
                number: *number,
                destination: destination.clone(),
                if_version: *if_version,
            },
            Action::View {
                number,
                compact,
                comments_limit,
                comments_offset,
            } => {
                if *compact {
                    if !self.json {
                        return Err(Error::invalid("--compact requires --json"));
                    }
                    Operation::ViewCompact {
                        number: *number,
                        limit: comments_limit.unwrap_or(20),
                        offset: comments_offset.unwrap_or(0),
                    }
                } else {
                    Operation::View { number: *number }
                }
            }
            Action::Allocation { number } => Operation::Allocation {
                number: *number,
                machine: issues::identity::machine()?,
            },
            Action::Comments {
                number,
                limit,
                offset,
                sort,
            } => Operation::Comments {
                number: *number,
                limit: *limit,
                offset: *offset,
                sort: *sort,
            },
            Action::History {
                number,
                limit,
                offset,
            } => Operation::History {
                number: *number,
                limit: *limit,
                offset: *offset,
            },
            Action::Create {
                force,
                attachments,
                at_top,
                at_bottom: _,
                title,
                body,
                labels,
                draft,
                blocked_by,
                then_titles,
            } => Operation::Create {
                force: *force,
                attachments: attachments
                    .iter()
                    .map(|path| {
                        use base64::Engine;
                        Ok(hey_boss::attachments::NewAttachment {
                            name: path
                                .file_name()
                                .and_then(|name| name.to_str())
                                .ok_or_else(|| Error::invalid("Attachment needs a UTF-8 filename"))?
                                .into(),
                            data: base64::engine::general_purpose::STANDARD
                                .encode(hey_boss::attachments::read_file(path)?),
                        })
                    })
                    .collect::<Result<Vec<_>>>()?,
                draft: *draft,
                title: title.clone(),
                body: body.read()?.unwrap_or_default(),
                labels: labels.clone(),
                at_top: *at_top,
                blockers: blocked_by.clone(),
                then_titles: then_titles.clone(),
            },
            Action::Edit {
                number,
                matching,
                title,
                body,
                add_labels,
                remove_labels,
                if_version,
                draft,
            } => {
                let body = body.read()?;
                if matching.is_empty() {
                    Operation::Edit {
                        draft: if *draft { Some(true) } else { None },
                        number: number.ok_or_else(|| {
                            Error::invalid("Supply an issue number or matching filters")
                        })?,
                        title: title.clone(),
                        body,
                        add_labels: add_labels.clone(),
                        remove_labels: remove_labels.clone(),
                        if_version: *if_version,
                    }
                } else {
                    if number.is_some()
                        || title.is_some()
                        || body.is_some()
                        || *draft == (!add_labels.is_empty() || !remove_labels.is_empty())
                        || if_version.is_some()
                    {
                        return Err(Error::invalid(
                            "Use matching filters with --draft or with --label / --remove-label",
                        ));
                    }
                    Operation::Batch {
                        edits: vec![],
                        matching: Some(matching.clone()),
                        change: Some(if *draft {
                            issues::MatchingChange::Edit { draft: true }
                        } else {
                            issues::MatchingChange::Labels {
                                add_labels: add_labels.clone(),
                                remove_labels: remove_labels.clone(),
                            }
                        }),
                        if_order_version: None,
                    }
                }
            }
            Action::Undraft { number, if_version } => Operation::Undraft {
                number: *number,
                if_version: *if_version,
            },
            Action::Claim { number, force } => Operation::Claim {
                number: *number,
                force: *force,
            },
            Action::Assign {
                number,
                target,
                if_version,
                reviewed_evidence,
            } => Operation::Assign {
                number: *number,
                target: target.clone(),
                if_version: *if_version,
                reviewed_evidence: reviewed_evidence
                    .as_ref()
                    .map(|path| {
                        if target != "github" {
                            return Err(Error::invalid(
                                "--reviewed-evidence requires the github target",
                            ));
                        }
                        let text =
                            read_text(std::fs::File::open(path)?, issues::REVIEWED_EVIDENCE_LIMIT)?;
                        Ok(serde_json::from_str(&text)?)
                    })
                    .transpose()?,
            },
            Action::Ready {
                number,
                acknowledge_requirements,
                force,
                if_version,
                expected_assignee,
                expected_reservation,
                clear_manual_hold,
                keep_draft,
            } => Operation::Ready {
                number: *number,
                acknowledge_requirements: *acknowledge_requirements,
                force: *force,
                guard: if_version.map(|version| issues::ReadyGuard {
                    if_version: version,
                    expected_assignee: expected_assignee.clone().filter(|v| v != "unassigned"),
                    expected_reservation: expected_reservation.clone().unwrap(),
                }),
                clear_manual_hold: *clear_manual_hold,
                keep_draft: *keep_draft,
            },
            Action::AssignToBoss { number, force } => Operation::AssignBoss {
                number: *number,
                force: *force,
            },
            Action::FinishPlan { number } => Operation::FinishPlan {
                number: *number,
                guard: None,
            },
            Action::Unassign { number, force } => Operation::Unassign {
                number: *number,
                force: *force,
            },
            Action::Comment {
                number,
                body,
                allow_long_comment,
            } => Operation::Comment {
                number: *number,
                allow_long_comment: *allow_long_comment,
                body: body
                    .read()?
                    .ok_or_else(|| Error::invalid("comment requires --body or --file"))?,
            },
            Action::Status {
                number,
                level,
                comment,
            } => Operation::Status {
                number: *number,
                level: *level,
                comment: comment.clone(),
            },
            Action::StatusHistory {
                number,
                limit,
                offset,
            } => Operation::StatusHistory {
                number: *number,
                limit: *limit,
                offset: *offset,
                before: None,
            },
            Action::ResolveComment { number, comment_id }
            | Action::UnresolveComment { number, comment_id } => Operation::ResolveComment {
                number: *number,
                comment_id: *comment_id,
                resolved: matches!(self.action, Action::ResolveComment { .. }),
            },
            Action::Close {
                number,
                comment,
                force,
                allow_long_comment,
            } => Operation::Close {
                number: *number,
                comment: comment.clone(),
                force: *force,
                guard: None,
                allow_long_comment: *allow_long_comment,
            },
            Action::BlockedBy {
                number,
                blockers,
                if_version,
                force,
            } => Operation::SetBlockers {
                number: *number,
                blockers: blockers.clone(),
                if_version: *if_version,
                force: *force,
            },
            Action::Block {
                number,
                blockers,
                comment,
                force,
                allow_long_comment,
            } => {
                eprintln!(
                    "Warning: blocking should be rare. Make every effort to resolve the issue first; raise questions and ask the user for help via hey-boss notif ask. Explain the blocker in --comment. Reopen when it can proceed."
                );
                Operation::Block {
                    number: *number,
                    allow_long_comment: *allow_long_comment,
                    blockers: if blockers.is_empty() {
                        None
                    } else {
                        Some(blockers.clone())
                    },
                    comment: comment.clone(),
                    force: *force,
                }
            }
            Action::Reopen {
                number,
                if_version,
                clear_manual_hold,
            } => Operation::Reopen {
                clear_manual_hold: *clear_manual_hold,
                number: *number,
                if_version: *if_version,
            },
            Action::Delete {
                number,
                matching,
                force,
            } => {
                if matching.is_empty() {
                    Operation::Delete {
                        number: number.ok_or_else(|| {
                            Error::invalid("Supply an issue number or matching filters")
                        })?,
                        force: *force,
                    }
                } else {
                    if number.is_some() || *force {
                        return Err(Error::invalid(
                            "Matching deletion preserves assigned and reserved work; use matching filters without a number or --force",
                        ));
                    }
                    Operation::Batch {
                        edits: vec![],
                        matching: Some(matching.clone()),
                        change: Some(issues::MatchingChange::Delete),
                        if_order_version: None,
                    }
                }
            }
            Action::Restore { number, matching } => {
                if matching.is_empty() {
                    Operation::Restore {
                        number: number.ok_or_else(|| {
                            Error::invalid("Supply an issue number or matching filters")
                        })?,
                    }
                } else {
                    if number.is_some()
                        || matching
                            .state
                            .as_deref()
                            .is_some_and(|state| state != "deleted")
                    {
                        return Err(Error::invalid(
                            "Matching restore selects deleted issues; omit the number and use filters such as --match-label",
                        ));
                    }
                    let mut matching = matching.clone();
                    matching.state = Some("deleted".into());
                    Operation::Batch {
                        edits: vec![],
                        matching: Some(matching),
                        change: Some(issues::MatchingChange::Restore),
                        if_order_version: None,
                    }
                }
            }
            Action::CodeReviewProjects
            | Action::Rpc
            | Action::Web { .. }
            | Action::DrainGithub { .. }
            | Action::Migrate { .. } => unreachable!(),
        })
    }
}

pub fn run(options: &Options) -> Result<()> {
    if let Action::Session {
        worktree,
        issue,
        link,
    } = &options.action
    {
        if options.host.is_some() || options.supervisor {
            return Err(Error::invalid("Inspect sessions on their owning machine"));
        }
        return crate::issue_session_cli::run(
            &issues::Coordinate {
                worktree: worktree.clone(),
                issue: *issue,
                link: *link,
                agent: options.agent.clone(),
                json: options.json,
            },
            options.json,
        )
        .map_err(|e| Error::invalid(e.to_string()));
    }

    if matches!(options.action, Action::CodeReviewProjects) {
        let projects = Store::open(&issues::database_path()?)?.code_review_projects()?;
        println!("{}", serde_json::to_string(&projects)?);
        return Ok(());
    }
    if options.supervisor {
        if std::env::var_os("HEY_BOSS_ISSUE_HOST").is_some_and(|v| !v.is_empty()) {
            return Err(Error::invalid(
                "--supervisor conflicts with HEY_BOSS_ISSUE_HOST; choose one authority route",
            ));
        }
        if !matches!(
            options.action,
            Action::View { .. }
                | Action::Status { .. }
                | Action::StatusHistory { .. }
                | Action::Move { .. }
                | Action::Request { .. }
                | Action::Allocation { .. }
                | Action::Assign { .. }
                | Action::Unassign { force: false, .. }
                | Action::Ready { .. }
                | Action::FinishPlan { .. }
                | Action::Close { .. }
                | Action::Reopen { .. }
                | Action::BlockedBy { .. }
                | Action::Batch { .. }
                | Action::Restore { number: None, .. }
                | Action::Delete {
                    number: None,
                    force: false,
                    ..
                }
                | Action::Pr {
                    command: PrAction::Add { .. } | PrAction::List { .. },
                }
                | Action::Edit { .. }
                | Action::Undraft { .. }
        ) {
            return Err(Error::invalid(
                "--supervisor supports view, status, status-history, request, allocation, PR add/list, guarded moves, guarded metadata edits, guarded undrafting, guarded blocked-by edits, guarded Ready, close, reopen and label-only batches; this command is not supported",
            ));
        }
    }
    if let Action::Migrate { installation } = &options.action {
        let path = issues::database_path_for_installation(&installation.canonicalize()?)?;
        Store::migrate(&path)?;
        issues::commits::retire_git_hooks()?;
        crate::agent_permissions::configure_codex_settings()?;
        if options.json {
            println!("{}", json!({"ok": true}));
        }
        return Ok(());
    }
    if let Action::DrainGithub {
        repo,
        author,
        all_authors,
        state,
    } = &options.action
    {
        if options.request_id.is_some() {
            return Err(Error::invalid(
                "drain-github generates stable per-source request IDs; omit --request-id",
            ));
        }
        let mut command = std::process::Command::new("python3");
        command.args(["-c", include_str!("../tools/drain_github_issues.py")]);
        command.env("HEY_BOSS_DRAIN_BINARY", std::env::current_exe()?);
        for (flag, value) in [
            ("--repo", repo.as_deref()),
            ("--author", author.as_deref()),
            ("--project", options.project.as_deref()),
            ("--host", options.host.as_deref()),
        ] {
            if let Some(value) = value {
                command.arg(flag).arg(value);
            }
        }
        if options.project.is_none()
            && let Some(project) = worker_project()
        {
            command.arg("--project").arg(project);
        }
        command.arg("--state").arg(state);
        for (enabled, flag) in [(*all_authors, "--all-authors"), (options.json, "--json")] {
            if enabled {
                command.arg(flag);
            }
        }
        std::process::exit(command.status()?.code().unwrap_or(1));
    }
    if let Action::Web {
        port,
        no_discovery,
        ref mobile_origin,
        allow_public_ip,
    } = options.action
    {
        return issues::web::serve(issues::web::Config {
            port,
            mobile_origin: mobile_origin.clone(),
            allow_public_ip,
            discover: !no_discovery,
            project: options.project.clone().or_else(worker_project),
            actor: options.agent.clone(),
            host: options.host.clone().or_else(|| {
                std::env::var("HEY_BOSS_ISSUE_HOST")
                    .ok()
                    .filter(|s| !s.is_empty())
            }),
            json: options.json,
        });
    }
    let rpc = matches!(options.action, Action::Rpc);
    let mut value = if rpc {
        let raw = read_text(std::io::stdin(), issues::WIRE_LIMIT)?;
        let request: Request = serde_json::from_str(&raw)?;
        Store::open(&issues::database_path()?)?.execute(&request)?
    } else {
        let mut operation = options.operation()?;
        let filter_route = if let Operation::SavedFilters {
            operation: issues::saved_filters::Operation::Save { url, .. },
        } = &operation
        {
            Some(hey_boss::routes::resolve(url)?)
        } else {
            None
        };
        let cwd = std::env::current_dir()?.canonicalize()?;
        let machine = issues::identity::machine()?;
        let project_override = options
            .project
            .clone()
            .or_else(|| {
                filter_route
                    .as_ref()
                    .and_then(|route| route.project.clone())
            })
            .or_else(worker_project);
        // Full IDs already provide the request context. Keep the override so
        // the store still resolves saved names and canonical destinations.
        let project = if let Some(id) = project_override
            .as_deref()
            .filter(|id| id.contains('/') || id.starts_with("named:") || id.starts_with("local:"))
        {
            let name = id.rsplit('/').next().unwrap_or(id);
            issues::Project {
                id: id.into(),
                name: name.strip_prefix("named:").unwrap_or(name).into(),
            }
        } else {
            issues::identity::project(&cwd, &machine)?
        };
        let inspection = matches!(
            operation,
            Operation::View { .. } | Operation::ViewCompact { .. }
        );
        let mut actor = if operation.needs_actor() || inspection {
            Some(if inspection {
                issues::identity::resolve_inspection(options.agent.as_deref(), &machine, &cwd)?
            } else {
                issues::identity::resolve(options.agent.as_deref(), &machine, &cwd)?
            })
        } else {
            None
        };
        // Resolve on the initiating device, before SSH/fleet transport. Explicit
        // placement always wins; custom agent identities use the safe default too.
        if let Action::Create {
            at_top: false,
            at_bottom: false,
            ..
        } = &options.action
            && let Operation::Create { at_top, .. } = &mut operation
        {
            *at_top = actor
                .as_ref()
                .is_some_and(|actor| actor.id.starts_with("human:"));
        }
        if matches!(
            operation,
            Operation::Create { .. }
                | Operation::CreateSubtask { .. }
                | Operation::AddCommit { .. }
                | Operation::AddPullRequest { .. }
                | Operation::Close { .. }
        ) && let Some(actor) = actor.as_mut()
        {
            issues::identity::creation_context(actor);
        } else if operation.writes()
            && let Some(actor) = actor.as_mut()
        {
            issues::identity::model_context(actor);
        }
        if let Operation::AddCommit {
            commit,
            title,
            review,
            ..
        } = &mut operation
        {
            let target_project = project_override
                .clone()
                .unwrap_or_else(|| project.id.clone());
            let resolved = issues::commits::resolve_commit_input(
                commit,
                &target_project,
                Some(&cwd),
                title.as_deref(),
            )?;
            *review = issues::commit_reviews::capture(&cwd, &resolved.sha, &target_project)?;
            *commit = resolved.url;
            if title.is_none() && !resolved.title.is_empty() {
                *title = Some(resolved.title);
            }
        }
        if let Operation::Shelf {
            operation: issues::shelf::Operation::Save { sha, snapshot, .. },
        } = &mut operation
        {
            *snapshot = issues::commit_reviews::capture(&cwd, sha, &project.id)?;
        }
        if let Operation::Shelf {
            operation: issues::shelf::Operation::Review { sha, snapshot },
        } = &mut operation
        {
            let resolved = std::process::Command::new("git")
                .arg("-C")
                .arg(&cwd)
                .args(["rev-parse", "--verify", &format!("{sha}^{{commit}}")])
                .output()?;
            if resolved.status.success() {
                *sha = String::from_utf8_lossy(&resolved.stdout).trim().into();
                *snapshot = issues::commit_reviews::capture(&cwd, sha, &project.id)?;
            }
        }
        let request = Request {
            version: 1,
            project,
            project_override,
            actor,
            operation,
            request_id: options.request_id.clone(),
        };
        let host = options
            .host
            .clone()
            .or_else(|| filter_route.as_ref().and_then(|route| route.host.clone()))
            .or_else(|| {
                std::env::var("HEY_BOSS_ISSUE_HOST")
                    .ok()
                    .filter(|s| !s.is_empty())
            });
        let mut value = crate::cli_request::execute(&request, host.as_deref(), options.supervisor)
            .map_err(|mut error| {
                if let Some(info) = &mut error.details {
                    let original = info["inspect_command"].as_str().map(str::to_owned);
                    if let Some(host) = &host {
                        scope_allocation(info, host);
                    }
                    if let Some(original) = original {
                        error.message = error.message.replace(
                            &format!("Inspect: {original}\n"),
                            &format!("Inspect: {}\n", info["inspect_command"].as_str().unwrap()),
                        );
                    }
                }
                error
            })?;
        if matches!(options.action, Action::View { .. }) {
            crate::issue_attachments::enrich(&mut value, &request, host.as_deref());
        }
        if let Some(host) = &host
            && let Some(info) = value.get_mut("allocation")
        {
            scope_allocation(info, host);
        }
        value["store"] = if options.supervisor || value["store"]["host"] == "supervisor" {
            json!({"host":"supervisor"})
        } else if let Some(host) = host {
            json!({"host":host})
        } else {
            json!({"host":"local","database":issues::database_path()?})
        };
        value
    };
    if let Action::Settings {
        command: SettingsAction::Compose { file },
    } = &options.action
    {
        let source = if file == std::path::Path::new("-") {
            read_text(std::io::stdin(), 32000)?
        } else {
            read_text(std::fs::File::open(file)?, 32000)?
        };
        let steps = issues::worker::compose_sequence(&source, &value)?;
        let result = json!({"ok":true, "steps":steps});
        if options.json {
            println!("{}", serde_json::to_string(&result)?);
        } else {
            println!("{}", serde_json::to_string_pretty(&result)?);
        }
        return Ok(());
    }
    if let Some(actor) = value.get("assignee_agent").filter(|a| !a.is_null()) {
        let actor: issues::Actor = serde_json::from_value(actor.clone())?;
        value["assignee_presence"] = json!(issues::identity::presence(
            &actor,
            &issues::identity::machine()?
        ));
    }
    if options.json_output() {
        println!("{}", serde_json::to_string(&value)?);
    } else {
        print_text(&value);
    }
    if !rpc && value["accepted"] == false && value.get("results").is_some() {
        // Preserve the compact group result instead of replacing it with the
        // ordinary single-error envelope. RPC carries this result successfully.
        std::process::exit(4);
    }
    Ok(())
}

fn text(value: &Value) -> &str {
    value.as_str().unwrap_or("")
}
fn line(value: &Value) -> String {
    text(value)
        .chars()
        .map(|c| if c.is_control() { ' ' } else { c })
        .collect()
}
fn markdown(value: &Value) -> String {
    text(value)
        .chars()
        .filter(|c| !c.is_control() || *c == '\n' || *c == '\t')
        .collect()
}
fn command_context(value: &Value) -> String {
    let quote = |v: &Value| format!("'{}'", line(v).replace('\'', "'\\''"));
    let mut context = String::new();
    if value["project"]["id"].is_string() {
        context.push_str(&format!(" --project {}", quote(&value["project"]["id"])));
    }
    if let Some(host) = value["store"]["host"]
        .as_str()
        .filter(|host| *host != "local")
    {
        context.push_str(&format!(" --host {}", quote(&json!(host))));
    }
    context
}
fn scope_allocation(info: &mut Value, host: &str) {
    let scope = format!(" --host '{}'", host.replace('\'', "'\\''"));
    if let Some(command) = info["inspect_command"].as_str() {
        info["inspect_command"] = json!(format!("{command}{scope}"));
    }
    if matches!(
        info["reason"].as_str(),
        Some("allocated_here" | "unallocated")
    ) && let Some(recovery) = info["recovery"].as_str()
    {
        info["recovery"] = json!(recovery.replace(" --agent ", &format!("{scope} --agent ")));
    }
    info["store_host"] = json!(host);
}

pub(crate) fn print_text(value: &Value) {
    if value["issues"].is_null()
        && let Some(filters) = value["saved_filters"].as_array()
    {
        if filters.is_empty() {
            println!("No saved filters.");
        }
        for filter in filters {
            println!("{}\n  {}", line(&filter["name"]), filter["filters"]);
        }
        return;
    }
    if let Some(history) = value["verdict_comments"].as_array() {
        if history.is_empty() {
            println!("No verdict comments yet.");
        }
        for entry in history {
            println!(
                "PR #{} · {}\n{}\n",
                entry["number"],
                text(&entry["verdict"]),
                text(&entry["body"])
            );
        }
        return;
    }
    if let Some(patch) = value["patch"].as_str() {
        print!("{patch}");
        return;
    }
    if value["sha"].is_string() && (value["review"].is_object() || value["comments"].is_array()) {
        if let Some(review) = value.get("review") {
            println!("{}\n{}", text(&review["message"]), text(&review["patch"]));
        }
        if let Some(comments) = value["comments"].as_array() {
            for comment in comments {
                let at = &comment["location"];
                if at.is_null() {
                    println!(
                        "Entire commit · {}\n{}\n",
                        text(&comment["id"]),
                        text(&comment["body"])
                    );
                    continue;
                }
                println!(
                    "{}:{}–{} ({}) · {}\n{}\n\n{}\n",
                    text(&at["file"]),
                    at["line"],
                    at.get("endLine").unwrap_or(&at["line"]),
                    text(&at["side"]),
                    text(&comment["id"]),
                    text(&comment["source"]),
                    text(&comment["body"])
                );
            }
        }
        return;
    }
    if let Some(count) = value["matched_count"].as_u64() {
        println!(
            "{count} matched · {} changed · {} skipped",
            value["changed_count"], value["skipped_count"]
        );
        if let Some(skipped) = value["skipped"].as_array() {
            for item in skipped {
                println!(
                    "#{}: {}",
                    item["number"],
                    item["reason"].as_str().unwrap_or("Unavailable")
                );
            }
        }
        return;
    }
    if let Some(words) = value["vocabulary"].as_array() {
        for word in words {
            println!("{}", word.as_str().unwrap_or(""));
        }
        if words.is_empty() {
            println!("No vocabulary hints.");
        }
        return;
    }
    if let Some(index) = value.get("search_index") {
        println!(
            "Smart search on this machine: {}",
            if index["enabled"] == true {
                "enabled"
            } else {
                "disabled"
            }
        );
        if index["enabled"] == true {
            println!(
                "{} passages · {} awaiting embeddings. Indexing runs in the background through hey-proxy.",
                index["passages"], index["pending"]
            );
        }
        return;
    }
    if let Some(search) = value.get("search") {
        if search["enabled"] == false {
            eprintln!(
                "Literal search. Opt in on this machine: hey-boss issue search-index --enable"
            );
        } else {
            eprintln!(
                "{}{}",
                if search["mode"] == "hybrid" {
                    "Smart search"
                } else {
                    "Keyword search"
                },
                if search["indexing"] == true {
                    " · indexing in the background"
                } else if search["semantic"] == "unavailable" {
                    " · semantic search temporarily unavailable"
                } else {
                    ""
                }
            );
        }
    }
    if let Some(warning) = value["ownership_warning"].as_str() {
        eprintln!("Warning: {}", line(&json!(warning)));
        if let Some(presence) = value["assignee_presence"].as_str() {
            eprintln!("Assignee process: {presence}.");
        }
    }
    if let Some(warnings) = value["project_warnings"].as_array() {
        for warning in warnings {
            eprintln!("Warning: {}", line(&warning["message"]));
        }
    }
    if let Some(destination) = value.get("moved_to") {
        println!(
            "Issue moved to {} ({}) #{}. Open it with --project {}.",
            destination["project"]["name"].as_str().unwrap_or(""),
            destination["project"]["id"].as_str().unwrap_or(""),
            destination["number"],
            destination["project"]["id"].as_str().unwrap_or("")
        );
        return;
    }
    let project = &value["project"];
    if value["instructions"].is_string() {
        let issue = &value["issue"];
        println!(
            "Task {} in {} was claimed.\n\n---\n",
            issue["number"],
            line(&project["name"])
        );
        println!(
            "#{} [{}] {}",
            issue["number"],
            line(&issue["state"]),
            line(&issue["title"])
        );
        if !text(&issue["body"]).is_empty() {
            println!("\n{}", markdown(&issue["body"]));
        }
        if let Some(labels) = issue["labels"].as_array().filter(|v| !v.is_empty()) {
            println!(
                "\nLabels: {}",
                labels.iter().map(line).collect::<Vec<_>>().join(", ")
            );
        }
        print_issue_links(issue, "");
        return;
    }
    if value["scope"] != "global" {
        println!("{} ({})", line(&project["name"]), line(&project["id"]));
    }
    if let Some(receipt) = value.get("request") {
        println!(
            "Request: {}\nActor: {}\nStatus: {}",
            line(&receipt["id"]),
            line(&receipt["actor"]),
            if receipt["state"] == "recorded" {
                "Recorded"
            } else {
                "No saved receipt"
            }
        );
        if receipt["replica"] == true {
            println!("Store: companion snapshot; use --supervisor to inspect the supervisor.");
        }
        if let Some(issue) = receipt["response"].get("issue") {
            println!(
                "Saved result: #{} {}",
                issue["number"],
                line(&issue["title"])
            );
        }
        if receipt["state"] == "recorded" {
            println!("Inspect the original operation with --json.");
        } else {
            println!("No receipt in this store snapshot.");
            println!("This does not prove non-creation.");
            println!("Check the original host, project and actor.");
        }
        println!("Retry only the identical command and request ID.");
        return;
    }
    if value.get("issue").is_none()
        && let Some(allocation) = value.get("allocation")
    {
        println!(
            "{}\nStore: {} · machine {}\nInspect: {}\n{}",
            line(&allocation["summary"]),
            line(&allocation["role"]),
            line(&allocation["store_machine"]),
            line(&allocation["inspect_command"]),
            line(&allocation["recovery"])
        );
        return;
    }
    if let Some(results) = value["results"].as_array() {
        println!(
            "Batch: {}",
            if value["accepted"] != true {
                "rejected; no issue changes"
            } else {
                "applied"
            }
        );
        for result in results {
            println!(
                "#{} {}{}",
                result["number"],
                line(&result["status"]),
                result["error"]["message"]
                    .as_str()
                    .map(|m| format!(": {m}"))
                    .unwrap_or_default()
            );
            if let Some(after) = result.get("after") {
                println!(
                    "  v{} → v{}; assignee: {}; labels: {}",
                    result["before"]["version"],
                    after["version"],
                    after["assignee"].as_str().unwrap_or("unassigned"),
                    after["labels"]
                );
            }
        }
        return;
    }
    if value.get("workers").is_some() {
        issues::worker::print_status(value, false);
        return;
    }
    if let Some(placement) = value["placement"].as_str() {
        println!(
            "Queue placement: {placement} (use --at-top or --at-bottom to choose explicitly)."
        );
    }
    if let Some(prs) = value["pull_requests"].as_array() {
        for pr in prs {
            println!(
                "PR [{}]: {}",
                pr["purpose"].as_str().unwrap_or("unspecified"),
                line(&pr["url"])
            );
        }
    }
    if let Some(commits) = value["commits"].as_array() {
        for c in commits {
            let short = c["short_sha"]
                .as_str()
                .unwrap_or_else(|| c["sha"].as_str().unwrap_or(""));
            let title = c["title"].as_str().unwrap_or("");
            if title.is_empty() {
                println!("Commit [{short}]: {}", line(&c["url"]));
            } else {
                println!(
                    "Commit [{short}]: {} · {}",
                    line(&c["url"]),
                    line(&c["title"])
                );
            }
        }
    }
    if value["scope"] == "global" {
        println!(
            "Boss: {} (human:boss)\nRevision: {}",
            value["boss_name"].as_str().unwrap_or("Boss"),
            value["version"]
        );
        return;
    }
    for (key, label) in [
        // Project permission does not imply that a worker selected a worktree.
        ("worktree_enabled", "Worktrees allowed"),
        ("prs_enabled", "PRs enabled"),
    ] {
        if value[key] == true {
            println!("{label}: true");
        }
    }
    if value["paused"] == true {
        println!(
            "Project paused: {}",
            value["pause_reason"].as_str().unwrap_or_default()
        );
    }
    if value.get("prompt").is_some() {
        for (key, label) in [
            ("worker_model", "Worker model"),
            ("worker_reasoning", "Worker reasoning"),
            ("worker_permissions", "Worker permissions"),
        ] {
            if let Some(setting) = value[key].as_str() {
                println!(
                    "{label}: {}",
                    if setting.is_empty() {
                        "inherit"
                    } else {
                        setting
                    }
                );
            }
        }
        for (key, label) in [
            ("drafts_enabled", "Drafts enabled"),
            ("artifacts_enabled", "Artifacts enabled"),
            ("track_config", "Track project config in Git"),
            ("code_reviews_enabled", "Code Reviews enabled"),
        ] {
            if let Some(enabled) = value[key].as_bool() {
                println!("{label}: {enabled}");
            }
        }
    }
    let prompt = markdown(&value["prompt"]);
    if !prompt.trim().is_empty() {
        println!("Shared prompt: {prompt}");
    }
    if let Some(config) = value.get("config") {
        println!(
            "Worker: {} · project limit {} · global {}/{} · {} eligible\nDirectory: {}\nRequired labels: {}\n/goal: {}",
            if config["enabled"] == true {
                "enabled"
            } else {
                "paused"
            },
            config["concurrency"],
            value["pool"]["active"],
            value["pool"]["concurrency"],
            value["eligible"],
            line(&config["cwd"]),
            config["labels"],
            config["use_goal"]
        );
        if let Some(runs) = value["runs"].as_array() {
            for run in runs {
                println!(
                    "{} · #{} · {} · {}",
                    line(&run["id"]),
                    run["number"],
                    line(&run["state"]),
                    line(&run["last_event"])
                );
            }
        }
    }
    if let Some(projects) = value["projects"].as_array() {
        println!(
            "{:<28} {:>6} {:>8} {:>10} {:>8} {:>7} {:>7} {:>8}  PROJECT",
            "NAME", "OPEN", "CLAIMED", "UNASSIGNED", "BLOCKED", "READY", "CLOSED", "DELETED"
        );
        for project in projects {
            let name = format!(
                "{}{}",
                line(&project["name"]),
                if project["hidden_at"].is_null() {
                    ""
                } else {
                    " [hidden]"
                }
            );
            let open = project["open"].as_i64().unwrap_or(0);
            let unassigned = project["unassigned"].as_i64().unwrap_or(0);
            println!(
                "{:<28} {:>6} {:>8} {:>10} {:>8} {:>7} {:>7} {:>8}  {}",
                name,
                open,
                open - unassigned,
                unassigned,
                project["blocked"].as_i64().unwrap_or(0),
                project["ready"].as_i64().unwrap_or(0),
                project["closed"].as_i64().unwrap_or(0),
                project["deleted"].as_i64().unwrap_or(0),
                line(&project["id"])
            );
        }
    }

    if let Some(agent) = value.get("agent") {
        println!(
            "Agent: {}\nSource: {}\nHost: {}",
            line(&agent["id"]),
            line(&agent["source"]),
            line(&agent["host"])
        );
        if !agent["pid"].is_null() {
            println!("PID: {}", agent["pid"]);
        }
    }
    if let Some(issues) = value["issues"].as_array() {
        if let Some(parent) = value.get("parent_issue") {
            println!(
                "Subtasks of #{}: {}",
                parent["number"],
                line(&parent["title"])
            );
        }
        if issues.is_empty() {
            println!("No matching issues.");
        }
        for issue in issues {
            print_issue_line(issue);
            if let Some(matched) = issue.get("match") {
                println!(
                    "  {}{}: {}",
                    line(&matched["field"]),
                    if matched["kind"] == "semantic" {
                        " · related meaning"
                    } else {
                        ""
                    },
                    line(&matched["excerpt"])
                );
            }
        }
    }
    if let Some(issue) = value.get("issue") {
        print_issue_line(issue);
        if let Some(hold) = issue.get("attempt_hold").filter(|v| v.is_object()) {
            println!(
                "Task attempt protected · pickup paused\nOwner: {} · Attempt: {}\nProcess: {} · {} · {}\nSource: {} · {}\nLog: {}",
                line(&hold["owner"]),
                line(&hold["attempt_id"]),
                hold["pid"],
                line(&hold["process_start"]),
                line(&hold["host"]),
                line(&hold["worktree"]),
                line(&hold["git_branch"]),
                line(&hold["log_path"])
            );
            println!(
                "Inspect on the process host: hey-boss issue attempt inspect {} --json{}",
                issue["number"],
                command_context(value)
            );
        }
        if let Some(evidence) = value.get("evidence") {
            println!(
                "Evidence:\n{}",
                serde_json::to_string_pretty(evidence).unwrap()
            );
        }
        if let Some(recovery) = issue.get("attempt_recovery") {
            println!(
                "Last reconciled attempt: {} · {}\nRetained source: {} · {}\nLog: {}\nOutcome: {}",
                line(&recovery["hold"]["attempt_id"]),
                line(&recovery["hold"]["owner"]),
                line(&recovery["hold"]["worktree"]),
                line(&recovery["evidence"]["git_branch"]),
                line(&recovery["hold"]["log_path"]),
                line(&recovery["outcome"])
            );
        }
        if let Some(chain) = value["created_chain"].as_array() {
            for item in chain.iter().skip(1) {
                print_issue_line(item);
            }
        }
        if value.get("changed").is_none() {
            println!(
                "Version: {} · Created by: {}",
                issue["version"],
                line(&issue["created_by"])
            );
            println!(
                "Created: {} · Updated: {}",
                status_datetime(&issue["created_at"]),
                status_datetime(&issue["updated_at"])
            );
            if let Some(labels) = issue["labels"]
                .as_array()
                .filter(|labels| !labels.is_empty())
            {
                println!(
                    "Labels: {}",
                    labels.iter().map(line).collect::<Vec<_>>().join(", ")
                );
            }
            if let Some(origin) = issue["origin"].as_object() {
                if origin.get("model").is_some_and(Value::is_string) {
                    println!("Creator model: {}", line(&origin["model"]));
                }
                println!(
                    "Origin: {} · {}",
                    line(&origin["host"]),
                    line(&origin["cwd"])
                );
                if origin["session_id"].is_string() {
                    println!("Creator session: {}", line(&origin["session_id"]));
                }
            }
            if let Some(presence) = value.get("assignee_presence") {
                println!(
                    "Assignee process: {} (claims persist until explicitly cleared)",
                    text(presence)
                );
            }
            if !issue["closed_by"].is_null() {
                println!("Closed by: {}", line(&issue["closed_by"]));
            }
            if !text(&issue["body"]).is_empty() {
                println!("\n{}", markdown(&issue["body"]));
            }
        } else if value["changed"] == false {
            println!("Already in the requested state.");
        }
    }
    if let Some(children) = value["subtasks"].as_array()
        && !children.is_empty()
    {
        println!("\nSubtasks:");
        for child in children {
            print_issue_line(child);
        }
    }
    if let Some(error) = value["attachments_error"].as_str() {
        println!("\nAttachments unavailable: {}", line(&json!(error)));
    }
    if let Some(files) = value["attachments"]
        .as_array()
        .filter(|files| !files.is_empty())
    {
        println!("\nAttachments:");
        for file in files {
            println!(
                "  {} · {} bytes · {}",
                line(&file["name"]),
                file["size"],
                line(&file["id"])
            );
            if let Some(path) = file["path"].as_str() {
                println!("    {path}");
            } else {
                println!("    Unavailable: {}", line(&file["error"]));
            }
        }
    }
    if let Some(reviews) = value["code_reviews"].as_array().filter(|r| !r.is_empty()) {
        println!("\nLinked code reviews:");
        for r in reviews {
            println!(
                "  PR #{} · {} · {} · review {}",
                r["number"],
                line(&r["title"]),
                line(&r["stage"]),
                r["id"]
            );
        }
    }
    if let Some(artifacts) = value["artifacts"]
        .as_array()
        .filter(|items| !items.is_empty())
    {
        println!("\nLinked artifacts:");
        for artifact in artifacts {
            println!(
                "  {} · {}{}",
                line(&artifact["id"]),
                line(&artifact["title"]),
                if artifact["archived"] == true {
                    " · archived"
                } else {
                    ""
                }
            );
        }
        println!(
            "Read: hey-boss artifact view ID{}\nSave Markdown: hey-boss artifact export ID --output PATH.md{}",
            command_context(value),
            command_context(value)
        );
    }
    if let Some(comments) = value["comments"].as_array() {
        println!(
            "\nComments: {} shown · {} total",
            comments.len(),
            value["comment_count"]
                .as_u64()
                .unwrap_or(comments.len() as u64)
        );
        for comment in comments {
            println!(
                "\nComment {} · {} · {}{}\n{}",
                comment["id"],
                line(&comment["author"]),
                status_datetime(&comment["created_at"]),
                if comment["resolved"] == true {
                    " · resolved"
                } else {
                    ""
                },
                markdown(&comment["body"])
            );
        }
        if value["more_comments"] == true {
            println!(
                "\nEarlier comments: hey-boss issue comments {}{} --offset {}",
                value["issue"]["number"],
                command_context(value),
                value["next_comment_offset"]
            );
        }
        if let Some(offset) = value["next_offset"].as_u64() {
            println!(
                "\nMore comments: hey-boss issue comments {}{} --offset {offset} --sort {}",
                value["number"],
                command_context(value),
                line(&value["sort"])
            );
        }
    }
    if let Some(updates) = value["updates"].as_array() {
        if updates.is_empty() {
            println!("No status updates yet.");
        }
        for update in updates {
            println!(
                "{} · {} · {}\n{}",
                line(&update["level"]),
                line(&update["author"]),
                status_datetime(&update["created_at"]),
                line(&update["comment"])
            );
        }
        if let Some(offset) = value["next_offset"].as_u64() {
            println!("More updates: use --offset {offset}");
        }
    }
    if let Some(events) = value["events"].as_array() {
        for event in events {
            println!(
                "\n{} · {} · {}\n{}",
                event["id"],
                line(&event["action"]),
                line(&event["actor"]),
                serde_json::to_string_pretty(&event["data"]).unwrap()
            );
        }
    }
    if let Some(offset) = value
        .get("next_offset")
        .filter(|n| !n.is_null() && value.get("comments").is_none())
    {
        println!("More results: --offset {offset}");
    }
    if let Some(id) = value.get("comment_id").filter(|n| !n.is_null()) {
        println!("Saved comment {id}.");
    }
}
fn status_datetime(value: &Value) -> String {
    let seconds = value.as_i64().unwrap_or(0) / 1000;
    let mut time = std::mem::MaybeUninit::<libc::tm>::uninit();
    let mut text = [0_u8; 64];
    // localtime_r writes the tm before strftime reads it; the output is bounded
    // and local to this call, so concurrent CLI requests share no static buffer.
    unsafe {
        if libc::localtime_r(&seconds, time.as_mut_ptr()).is_null() {
            return "Unknown time".into();
        }
        let size = libc::strftime(
            text.as_mut_ptr().cast(),
            text.len(),
            c"%Y-%m-%d %H:%M %Z".as_ptr(),
            time.as_ptr(),
        );
        String::from_utf8_lossy(&text[..size]).into_owned()
    }
}
fn issue_owner_label(issue: &Value) -> String {
    if let Some(owner) = issue["assignee_name"]
        .as_str()
        .or_else(|| issue["assignee"].as_str())
    {
        return line(&json!(owner));
    }
    let assignment = &issue["assignment"];
    if issue["state"] == "open"
        && issue["deleted_at"].is_null()
        && matches!(
            assignment["kind"].as_str(),
            None | Some("unassigned" | "machine")
        )
        && let Some(attempts) = issue["remote_attempts"].as_array()
        && let Some(attempt) = attempts
            .iter()
            .find(|attempt| attempt["machine"] == assignment["machine"])
            .or_else(|| attempts.first())
    {
        let host = attempt["host"]
            .as_str()
            .or_else(|| attempt["machine"].as_str())
            .unwrap_or("another device");
        let actor = attempt["actor"]
            .as_str()
            .map(|actor| format!(" ({})", line(&json!(actor))))
            .unwrap_or_default();
        let others = if attempts.len() > 1 {
            format!(" · {} remote attempts", attempts.len())
        } else {
            String::new()
        };
        return format!("working on {}{actor}{others}", line(&json!(host)));
    }
    if assignment["kind"] == "machine" {
        let machine = assignment["machine_name"]
            .as_str()
            .or_else(|| assignment["machine"].as_str())
            .unwrap_or("another device");
        return format!("assigned to {}", line(&json!(machine)));
    }
    "unassigned".into()
}

fn print_issue_line(issue: &Value) {
    if issue["draft"] == true {
        print!("Draft · ");
    }
    if let Some(path) = issue["plan"]["path"].as_str() {
        println!("Plan: {path}");
    }
    let state = if issue["deleted_at"].is_null() {
        text(&issue["state"])
    } else {
        "deleted"
    };
    let owner = issue_owner_label(issue);
    println!(
        "#{} [{}] {} · {} · {} agent launch{}{}",
        issue["number"],
        state,
        line(&issue["title"]),
        owner,
        issue["agent_launch_count"].as_u64().unwrap_or(0),
        if issue["agent_launch_count"] == 1 {
            ""
        } else {
            "es"
        },
        issue["origin"]["model"]
            .as_str()
            .filter(|model| issue["origin"]["kind"] == "codex" && !model.trim().is_empty())
            .map(|_| format!(" · created by Codex · {}", line(&issue["origin"]["model"])))
            .unwrap_or_default()
    );
    if issue["origin_error"]["message"].is_string() {
        println!(
            "  Origin unavailable: {}",
            line(&issue["origin_error"]["message"])
        );
    }
    if issue["draft"] == true && issue["state"] == "ready" {
        println!(
            "  Development handoff · draft retained · no worker pickup. Eligible dependents can start; CI, merge and production approval remain separate."
        );
    }
    if let Some(status) = issue["status"].as_object() {
        println!(
            "  Status [{}]: {}",
            line(&status["level"]),
            line(&status["comment"])
        );
    }
    if let Some(blockers) = issue["blocked_by"].as_array() {
        for blocker in blockers {
            let prs = blocker["pull_requests"]
                .as_array()
                .filter(|p| !p.is_empty())
                .map(|p| {
                    let urls: Vec<_> = p.iter().filter_map(|x| x["url"].as_str()).collect();
                    format!(" · PR {}", urls.join(", "))
                })
                .unwrap_or_default();
            println!(
                "  Blocked by: #{} {} [{}]{prs}",
                blocker["number"],
                line(&blocker["title"]),
                line(&blocker["state"])
            );
        }
    }
    if let Some(links) = issue["blocker_links"].as_array() {
        for link in links.iter().filter(|l| l["satisfied"] == true) {
            let prs = link["pull_requests"]
                .as_array()
                .filter(|p| !p.is_empty())
                .map(|p| {
                    let urls: Vec<_> = p.iter().filter_map(|x| x["url"].as_str()).collect();
                    format!(" · PR {}", urls.join(", "))
                })
                .unwrap_or_default();
            println!(
                "  Depends on: #{} {} [{}]{prs}",
                link["number"],
                line(&link["title"]),
                line(&link["state"])
            );
        }
    }
    if let Some(dependents) = issue["blocking"].as_array() {
        for dep in dependents {
            let note = if dep["unblocks_on_release"] == true {
                " · unblocks on Ready/Close"
            } else if dep["actively_blocked"] == true {
                " · waiting on multiple blockers"
            } else {
                ""
            };
            println!(
                "  Blocking: #{} {} [{}]{note}",
                dep["number"],
                line(&dep["title"]),
                line(&dep["state"])
            );
        }
    }
    if let Some(number) = issue["parent"]["number"].as_i64() {
        println!(
            "  Parent: #{} {}{}",
            number,
            line(&issue["parent"]["title"]),
            if issue["parent"]["deleted_at"].is_null() {
                ""
            } else {
                " [deleted]"
            }
        );
    }
    if let Some(context) = issue["subtask_context"].as_object() {
        println!(
            "  Subtask {} of {} · {}",
            context["position"],
            context["total"],
            if context.get("scheduling").is_some_and(|v| v == "explicit") {
                "explicit dependencies"
            } else {
                "runs sequentially"
            }
        );
        for (key, label) in [("previous", "Previous"), ("next", "Next")] {
            let sibling = &context[key];
            if sibling["number"].is_number() {
                println!(
                    "  {label}: #{} {} [{}]",
                    sibling["number"],
                    line(&sibling["title"]),
                    line(&sibling["state"])
                );
            }
        }
        if context.get("scheduling").is_some_and(|v| v == "explicit") {
            println!(
                "  Read the parent requirements and declared prerequisite notes/PRs. Sibling order is context only; leave a handoff before completing your scope."
            );
        } else {
            println!(
                "  Read the parent and previous subtask with `hey-boss issue view NUMBER` for requirements, completion notes, and PRs. Leave a handoff before marking Ready (PR projects) or closing; later subtasks wait for this one."
            );
        }
    }
    if let Some(total) = issue["subtasks"]["total"].as_u64() {
        println!(
            "  Subtasks: {}/{} closed · {} open descendants",
            issue["subtasks"]["closed"], total, issue["subtasks"]["open_descendants"]
        );
    }
    print_issue_links(issue, "  ");
}

fn print_issue_links(issue: &Value, indent: &str) {
    if let Some(links) = issue["pull_requests"].as_array() {
        for link in links {
            let url = line(&link["url"]);
            let base = url.split(['?', '#']).next().unwrap_or(&url);
            if hey_gh::watcher::pull_request_selector(base).is_some() {
                match text(&link["purpose"]) {
                    "" | "unspecified" => println!("{indent}PR: {url}"),
                    purpose => println!("{indent}PR [{purpose}]: {url}"),
                }
            } else if url.starts_with("https://app.asana.com/") {
                println!("{indent}Asana task: {url}");
            } else {
                println!("{indent}Reference: {url}");
            }
        }
    }
    if let Some(commits) = issue["commits"].as_array() {
        for c in commits {
            let short = c["short_sha"]
                .as_str()
                .unwrap_or_else(|| c["sha"].as_str().unwrap_or(""));
            let title = c["title"].as_str().unwrap_or("");
            if title.is_empty() {
                println!("{indent}Commit [{short}]: {}", line(&c["url"]));
            } else {
                println!(
                    "{indent}Commit [{short}]: {} · {}",
                    line(&c["url"]),
                    line(&c["title"])
                );
            }
        }
    }
}

fn worker_project() -> Option<String> {
    std::env::var("HEY_BOSS_ISSUE_PROJECT")
        .ok()
        .filter(|v| !v.is_empty())
}
