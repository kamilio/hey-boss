use super::{Actor, BODY_LIMIT, Error, Operation, Project, Request, Result, identifier};
use crate::database::Connection;
#[path = "../jobs/store.rs"]
mod jobs;
use rusqlite::{OptionalExtension, TransactionBehavior, params};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::collections::BTreeSet;
use std::fs::{self, OpenOptions};
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::{DirBuilderExt, MetadataExt, OpenOptionsExt};
use std::path::Path;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};
#[path = "actor_labels.rs"]
pub(crate) mod actor_labels;
#[path = "agent_launches.rs"]
mod agent_launches;
#[path = "chief.rs"]
pub(crate) mod chief;
#[path = "claim_recovery.rs"]
mod claim_recovery;
#[path = "compact.rs"]
mod compact;
#[path = "compact_detail.rs"]
mod compact_detail;
#[path = "coordination.rs"]
pub(crate) mod coordination;
#[path = "origin_reader.rs"]
mod origin_reader;
#[path = "worker_registry.rs"]
pub(super) mod registry;
#[path = "search/execute.rs"]
mod search_execute;
#[path = "steering.rs"]
mod steering;
#[path = "subtasks.rs"]
mod subtasks;
#[path = "worker_store.rs"]
mod workers;

#[path = "artifact_publishing.rs"]
mod artifact_publishing;
#[path = "artifacts.rs"]
mod artifacts;
#[path = "assignments.rs"]
mod assignments;
#[path = "attempts.rs"]
pub(super) mod attempts;
#[path = "batch.rs"]
mod batch;
#[path = "matching.rs"]
mod matching;
#[path = "ordering.rs"]
mod ordering;
#[path = "pr_monitor.rs"]
mod pr_monitor;
pub(crate) use pr_monitor::TrackedPullRequest;
#[path = "project_names.rs"]
pub(super) mod project_names;
#[path = "ready.rs"]
mod ready;
#[path = "status.rs"]
mod status;
#[path = "timeline.rs"]
mod timeline;
#[path = "title_content.rs"]
mod title_content;
#[path = "transfer.rs"]
mod transfer;
use super::provenance;

const APPLICATION_ID: i64 = 0x48424953;
const SCHEMA_VERSION: i64 = 16;
const CONTENTION_BUDGET: Duration = Duration::from_secs(6);

fn cached_response(
    db: &Connection,
    project: &Project,
    request: &Request,
    payload: &str,
) -> Result<Option<Value>> {
    if matches!(
        request.operation,
        Operation::GlobalSettings
            | Operation::ConfigureGlobal { .. }
            | Operation::DictationVocabulary { .. }
    ) {
        return super::global_settings::cached_response(db, request, payload);
    }
    let (Some(key), Some(actor)) = (&request.request_id, &request.actor) else {
        return Ok(None);
    };
    identifier(&project.id, "project ID", 8192)?;
    identifier(&project.name, "project name", 1024)?;
    let previous: Option<(String, String, Option<String>, Option<String>)> = db.query_row(
        "SELECT payload,response,archive_key,payload_hash FROM requests WHERE project_id=?1 AND actor=?2 AND request_id=?3",
        params![project.id, actor.id, key], |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?,row.get(3)?))).optional()?;
    let Some((old, response, archive_key, payload_hash)) = previous else {
        if matches!(
            request.operation,
            Operation::ConfigureWorker { .. } | Operation::ControlWorker { .. }
        ) {
            return super::global_settings::cached_response(db, request, payload);
        }
        return Ok(None);
    };
    let matches = if archive_key.is_some() {
        payload_hash.as_deref().ok_or_else(|| {
            Error::new(
                "archive_unavailable",
                "Archived receipt identity is missing",
            )
        })? == super::archive::receipt_payload_hash(payload)
    } else {
        old == payload
    };
    if !matches {
        return Err(Error::conflict(
            "Request ID was already used for a different operation",
        ));
    }
    let response = super::archive::receipt_response(db, &response, archive_key.as_deref())?;
    // Retain request identity so an old create cannot recreate a deleted
    // document, but never replay a saved document after permanent deletion.
    if matches!(request.operation, Operation::Artifact { .. })
        && let Some(id) = response["artifact"]["id"].as_str()
        && !db.query_row(
            "SELECT EXISTS(SELECT 1 FROM artifacts WHERE project_id=?1 AND id=?2)",
            params![project.id, id],
            |r| r.get::<_, bool>(0),
        )?
    {
        return Err(Error::new("not_found", "Artifact was permanently deleted"));
    }
    Ok(Some(response))
}

// Only repeat operations with no externally visible effects: opening a store,
// reads, and acquiring a transaction before any mutation or file operation.
fn retry_contention<T>(deadline: Instant, mut operation: impl FnMut() -> Result<T>) -> Result<T> {
    loop {
        match operation() {
            Err(mut error) if error.code == "database_busy" => {
                if Instant::now() >= deadline {
                    error.message = format!(
                        "Issue database is busy after bounded retries; retry the command. For guarded edits, read the latest version before retrying. No concurrent edit was overwritten. {}",
                        error.message
                    );
                    return Err(error);
                }
                std::thread::sleep(Duration::from_millis(50));
            }
            result => return result,
        }
    }
}

// These additive migrations shipped independently. Verify the actual columns,
// not just user_version, so a partial upgrade can be repaired without data loss.
const ADDITIVE_COLUMNS: &[(&str, &str, &str)] = &[
    ("issues", "job_run_id", "TEXT"),
    ("requests", "created_at", "INTEGER NOT NULL DEFAULT 0"),
    ("requests", "archive_key", "TEXT"),
    ("requests", "payload_hash", "TEXT"),
    ("worker_runs", "archive_key", "TEXT"),
    ("worker_runs", "events_archive_key", "TEXT"),
    (
        "worker_runs",
        "archive_event_id",
        "INTEGER NOT NULL DEFAULT 0",
    ),
    (
        "worker_runs",
        "archive_pending",
        "INTEGER NOT NULL DEFAULT 1",
    ),
    (
        "worker_runs",
        "archive_cleanup",
        "INTEGER NOT NULL DEFAULT 0",
    ),
    ("issues", "archive_key", "TEXT"),
    ("issues", "archived_comments", "INTEGER NOT NULL DEFAULT 0"),
    ("issues", "archive_restoring", "INTEGER NOT NULL DEFAULT 0"),
    ("issues", "archive_cleanup", "INTEGER NOT NULL DEFAULT 0"),
    ("issues", "archive_touched_at", "INTEGER NOT NULL DEFAULT 0"),
    (
        "issues",
        "attempt_hold",
        "TEXT CHECK(attempt_hold IS NULL OR json_valid(attempt_hold))",
    ),
    ("issues", "assignment_target", "TEXT"),
    ("issues", "github_ack_event", "TEXT"),
    (
        "project_settings",
        "paused",
        "INTEGER NOT NULL DEFAULT 0 CHECK(paused IN (0,1))",
    ),
    (
        "project_settings",
        "pause_reason",
        "TEXT NOT NULL DEFAULT ''",
    ),
    (
        "project_settings",
        "subtask_scheduling",
        "TEXT NOT NULL DEFAULT 'explicit' CHECK(subtask_scheduling IN ('sequential','explicit'))",
    ),
    ("worker_runs", "retry_at", "INTEGER"),
    ("worker_runs", "retry_count", "INTEGER NOT NULL DEFAULT 0"),
    (
        "global_settings",
        "auto_close_merged_prs",
        "INTEGER NOT NULL DEFAULT 1",
    ),
    (
        "issue_pull_requests",
        "status",
        "TEXT NOT NULL DEFAULT 'unknown' CHECK(status IN ('unknown','open','closed','merged'))",
    ),
    ("issue_pull_requests", "checked_at", "INTEGER"),
    ("issue_pull_requests", "error", "TEXT"),
    ("issue_pull_requests", "merged_at", "INTEGER"),
    ("issue_pull_requests", "pr_title", "TEXT"),
    ("issue_pull_requests", "author_id", "INTEGER"),
    ("global_settings", "github_user_id", "INTEGER"),
    ("global_settings", "quiet_hours", "TEXT"),
    (
        "issue_pull_requests",
        "purpose",
        "TEXT NOT NULL DEFAULT 'unspecified' CHECK(purpose IN ('unspecified','fix','prerequisite','supporting-evidence'))",
    ),
    (
        "project_settings",
        "chief_enabled",
        "INTEGER NOT NULL DEFAULT 0",
    ),
    ("project_settings", "chief_prompt", "TEXT"),
    (
        "project_settings",
        "worker_execution",
        "TEXT NOT NULL DEFAULT '{}'",
    ),
    ("issues", "draft", "INTEGER NOT NULL DEFAULT 0"),
    ("issues", "plan", "TEXT"),
    ("project_settings", "track_config", "INTEGER NOT NULL DEFAULT 0"),
    (
        "project_settings",
        "code_reviews_enabled",
        "INTEGER NOT NULL DEFAULT 0",
    ),
    (
        "project_settings",
        "artifacts_enabled",
        "INTEGER NOT NULL DEFAULT 1",
    ),
    (
        "project_settings",
        "drafts_enabled",
        "INTEGER NOT NULL DEFAULT 1",
    ),
    (
        "project_settings",
        "plan_template",
        "TEXT NOT NULL DEFAULT 'plans/{timestamp}-{number}.md'",
    ),
    (
        "project_settings",
        "worktree_enabled",
        "INTEGER NOT NULL DEFAULT 0",
    ),
    (
        "project_settings",
        "prompt_overrides",
        "TEXT NOT NULL DEFAULT '{}'",
    ),
];

fn missing_additive_columns(
    db: &Connection,
) -> Result<Vec<(&'static str, &'static str, &'static str)>> {
    let mut missing = Vec::new();
    for table in ADDITIVE_COLUMNS
        .iter()
        .map(|(table, _, _)| *table)
        .collect::<BTreeSet<_>>()
    {
        let mut statement = db.prepare("SELECT name FROM pragma_table_info(?1)")?;
        let columns = statement
            .query_map([table], |r| r.get::<_, String>(0))?
            .collect::<rusqlite::Result<BTreeSet<_>>>()?;
        for &(target, column, definition) in ADDITIVE_COLUMNS {
            if target == table && !columns.contains(column) {
                missing.push((target, column, definition));
            }
        }
    }
    Ok(missing)
}

fn migration_error(error: Error, path: &Path) -> Error {
    if matches!(error.code.as_str(), "invalid_input" | "database_busy") {
        return error;
    }
    Error::new(
        "migration_error",
        format!(
            "Could not migrate issue database {}: {}. No migration changes were committed; resolve the cause and retry with this hey-boss build. Preserve the store; do not delete or recreate it.",
            path.display(),
            error.message
        ),
    )
}

// Rebuild only the constrained table, retaining every column, index and fleet
// journal trigger. Foreign keys are disabled outside this atomic transaction;
// copying rows must not emit changes or rewrite child references.
fn migrate_issue_states(db: &Connection) -> Result<()> {
    let sql: String = db.query_row(
        "SELECT sql FROM sqlite_master WHERE type='table' AND name='issues'",
        [],
        |r| r.get(0),
    )?;
    let objects = {
        let mut query = db.prepare("SELECT sql FROM sqlite_master WHERE tbl_name='issues' AND type IN ('index','trigger') AND sql IS NOT NULL")?;
        query
            .query_map([], |r| r.get::<_, String>(0))?
            .collect::<rusqlite::Result<Vec<_>>>()?
    };
    db.execute_batch(
        "CREATE TEMP TABLE blocked_migration AS SELECT * FROM issues; DROP TABLE issues;",
    )?;
    db.execute_batch(
        &sql.replace("'open','closed'", "'open','blocked','closed'")
            .replace(
                "'open','blocked','closed'",
                "'open','blocked','ready','closed'",
            )
            .replace(
                "state='open' OR assignee IS NULL",
                "state IN ('open','ready') OR assignee IS NULL",
            ),
    )?;
    db.execute_batch(
        "INSERT INTO issues SELECT * FROM blocked_migration; DROP TABLE blocked_migration;",
    )?;
    for sql in objects {
        db.execute_batch(&sql)?;
    }
    let violation: Option<String> = db
        .query_row(
            "SELECT \"table\" FROM pragma_foreign_key_check LIMIT 1",
            [],
            |r| r.get(0),
        )
        .optional()?;
    if let Some(table) = violation {
        return Err(Error::invalid(format!(
            "Foreign key violation in {table}; migration rolled back"
        )));
    }
    Ok(())
}
const COMMENT_RESOLUTION_INDEX: &str = "CREATE INDEX IF NOT EXISTS issue_comment_resolution ON events(project_id,issue_number,json_extract(data,'$.comment_id'),created_at DESC,id DESC) WHERE action IN ('comment_resolved','comment_unresolved')";
const PAGE_BYTES: usize = 16 * 1024 * 1024;

fn comment_page(
    db: &Connection,
    project: &Project,
    number: i64,
    limit: u32,
    offset: u32,
    sort: super::CommentSort,
    bytes: usize,
) -> Result<Value> {
    comment_page_budget(
        db,
        project,
        number,
        limit,
        offset,
        sort,
        (bytes, PAGE_BYTES),
    )
}

fn comment_page_budget(
    db: &Connection,
    project: &Project,
    number: i64,
    limit: u32,
    offset: u32,
    sort: super::CommentSort,
    (mut bytes, byte_target): (usize, usize),
) -> Result<Value> {
    let total: i64 = db.query_row(
        "SELECT CASE WHEN archive_key IS NOT NULL THEN archived_comments ELSE (SELECT count(*) FROM comments WHERE project_id=?1 AND issue_number=?2) END FROM issues WHERE project_id=?1 AND number=?2",
        params![project.id, number],
        |r| r.get(0),
    )?;
    let cold = super::archive::history_connection(db, &project.id, number)?;
    let db = cold.as_ref().unwrap_or(db);
    let order = match sort {
        super::CommentSort::Newest => "DESC",
        super::CommentSort::Oldest => "ASC",
    };
    // Read bodies one at a time so a page of large comments stays bounded.
    let mut stmt = db.prepare(&format!("SELECT id,author,body,created_at FROM comments WHERE project_id=?1 AND issue_number=?2 ORDER BY id {order} LIMIT ?3 OFFSET ?4"))?;
    let mut rows = stmt.query(params![project.id, number, limit, offset])?;
    let mut comments = Vec::new();
    while let Some(row) = rows.next()? {
        let comment = json!({"id":row.get::<_,i64>(0)?,"author":row.get::<_,String>(1)?,"body":row.get::<_,String>(2)?,"created_at":row.get::<_,i64>(3)?});
        bytes += serde_json::to_vec(&comment)?.len();
        if bytes > byte_target && !comments.is_empty() {
            break;
        }
        comments.push(comment);
    }
    // Fetch one latest resolution per displayed comment, independently of how
    // much history belongs to other comments on this issue.
    if !comments.is_empty() {
        let visible: Vec<i64> = comments
            .iter()
            .map(|comment| comment["id"].as_i64().unwrap())
            .collect();
        let mut stmt = db.prepare("SELECT visible.value,coalesce((SELECT action='comment_resolved' FROM events WHERE project_id=?1 AND issue_number=?2 AND action IN ('comment_resolved','comment_unresolved') AND json_extract(data,'$.comment_id')=visible.value ORDER BY created_at DESC,id DESC LIMIT 1),0) FROM json_each(?3) visible")?;
        let states = stmt
            .query_map(
                params![project.id, number, serde_json::to_string(&visible)?],
                |row| Ok((row.get::<_, i64>(0)?, row.get::<_, bool>(1)?)),
            )?
            .collect::<rusqlite::Result<std::collections::HashMap<_, _>>>()?;
        for comment in &mut comments {
            comment["resolved"] = json!(states[&comment["id"].as_i64().unwrap()]);
        }
    }
    let next = u64::from(offset) + comments.len() as u64;
    Ok(
        json!({"ok":true,"project":project,"number":number,"comments":comments,"comment_count":total,"sort":sort,"next_offset":if next < total as u64 { Some(next) } else { None }}),
    )
}
const COLUMNS: &str = "number,title,body,state,assignee,created_by,closed_by,created_at,updated_at,closed_at,deleted_at,version,labels,sort_order,draft,plan,(SELECT count(*) FROM issue_agent_launches launches WHERE launches.project_id=issues.project_id AND launches.issue_number=issues.number) AS agent_launch_count,(SELECT json_object('id',id,'author',author,'level',level,'comment',comment,'created_at',created_at) FROM issue_status_updates s WHERE s.project_id=issues.project_id AND s.issue_number=issues.number ORDER BY created_at DESC,id DESC LIMIT 1) AS status,origin,manual_blocked,blockers,attempt_hold,archive_key,job_run_id";

// Keep list/registry reads off issue records whose bodies can span hundreds of
// overflow pages. All persisted summary fields fit in this covering index.
const SUMMARY_INDEX: &str = "CREATE INDEX IF NOT EXISTS issue_list_summary ON issues(project_id,sort_order,number,title,state,assignee,created_by,closed_by,created_at,updated_at,closed_at,deleted_at,version,labels,draft,plan,origin,manual_blocked,blockers,attempt_hold,assignment_target,archive_key,archived_comments,job_run_id)";

#[cfg(test)]
fn list_query(search: bool, owner: Option<&str>, unassigned: bool) -> String {
    list_query_projection(search, owner, unassigned, false)
}
fn list_query_projection(
    search: bool,
    owner: Option<&str>,
    unassigned: bool,
    compact: bool,
) -> String {
    let summary_columns = if compact {
        compact::COLUMNS.to_owned()
    } else {
        COLUMNS.replacen("body,", "'' AS body,", 1)
    };
    let predicate = list_predicate(search, owner, unassigned);
    format!(
        "SELECT {summary_columns},CASE WHEN archive_key IS NOT NULL THEN archived_comments ELSE (SELECT count(*) FROM comments c WHERE c.project_id=issues.project_id AND c.issue_number=issues.number) END AS comment_count FROM issues WHERE {predicate} ORDER BY sort_order,number LIMIT ?7 OFFSET ?8"
    )
}

fn list_predicate(search: bool, owner: Option<&str>, unassigned: bool) -> String {
    let body_search = if search {
        " OR instr(lower(body),lower(?5))>0"
    } else {
        ""
    };
    let owner_filter = if owner == Some("watcher:github") {
        "assignment_target='github' AND ?3 IS NOT NULL"
    } else if owner.is_some_and(|o| o.starts_with("machine:")) {
        "(assignment_target=?3 OR EXISTS(SELECT 1 FROM fleet_allocations a WHERE a.project_id=issues.project_id AND a.issue_number=issues.number AND a.node=substr(?3,9)))"
    } else {
        "(?3 IS NULL OR assignee=?3)"
    };
    let unassigned_filter = if unassigned {
        "(?4=0 OR (assignee IS NULL AND assignment_target IS NULL AND NOT EXISTS(SELECT 1 FROM fleet_allocations a WHERE a.project_id=issues.project_id AND a.issue_number=issues.number)))"
    } else {
        "?4=0"
    };
    format!("project_id=?1
        AND ((?2='deleted' AND deleted_at IS NOT NULL AND NOT EXISTS(SELECT 1 FROM events e WHERE e.project_id=issues.project_id AND e.issue_number=issues.number AND e.action='moved_to')) OR (?2!='deleted' AND deleted_at IS NULL AND (?2='all' OR state=?2 OR (?2='active' AND state IN ('open','ready','blocked')))))
        AND {owner_filter} AND {unassigned_filter}
        AND (?5 IS NULL OR instr(lower(title),lower(?5))>0{body_search} OR number IN (SELECT value FROM json_each(?9)))
        AND NOT EXISTS (SELECT 1 FROM json_each(?6) wanted WHERE NOT EXISTS (SELECT 1 FROM json_each(issues.labels) existing WHERE existing.value=wanted.value))")
}

#[derive(Debug, Serialize, Deserialize)]
pub(super) struct Issue {
    #[serde(skip)]
    archive_key: Option<String>,
    number: i64,
    title: String,
    body: String,
    state: String,
    assignee: Option<String>,
    created_by: String,
    closed_by: Option<String>,
    created_at: i64,
    updated_at: i64,
    closed_at: Option<i64>,
    deleted_at: Option<i64>,
    version: i64,
    labels: Vec<String>,
    sort_order: i64,
    draft: bool,
    // Retain legacy metadata for rolling fleet upgrades; it has no runtime behavior.
    #[serde(skip_serializing)]
    plan: Option<Value>,
    #[serde(default)]
    agent_launch_count: i64,
    #[serde(default)]
    status: Option<Value>,
    #[serde(default, flatten)]
    creation_context: origin_reader::Metadata,
    #[serde(default)]
    manual_blocked: bool,
    #[serde(default)]
    blocker_numbers: Vec<i64>,
    #[serde(default)]
    attempt_hold: Option<Value>,
    #[serde(default)]
    job_run_id: Option<String>,
}
fn row_issue(row: &crate::database::Row<'_>) -> rusqlite::Result<Issue> {
    let labels: String = row.get(12)?;
    Ok(Issue {
        job_run_id: row.get("job_run_id")?,
        archive_key: row.get("archive_key")?,
        attempt_hold: row
            .get::<_, Option<String>>("attempt_hold")?
            .map(|s| serde_json::from_str(&s))
            .transpose()
            .map_err(|e| {
                rusqlite::Error::FromSqlConversionFailure(
                    0,
                    rusqlite::types::Type::Text,
                    Box::new(e),
                )
            })?,
        manual_blocked: row.get("manual_blocked")?,
        blocker_numbers: serde_json::from_str(&row.get::<_, String>("blockers")?).map_err(|e| {
            rusqlite::Error::FromSqlConversionFailure(20, rusqlite::types::Type::Text, Box::new(e))
        })?,
        creation_context: origin_reader::Metadata::read(row)?,
        agent_launch_count: row.get(16)?,
        status: row
            .get::<_, Option<String>>(17)?
            .map(|s| serde_json::from_str(&s))
            .transpose()
            .map_err(|e| {
                rusqlite::Error::FromSqlConversionFailure(
                    17,
                    rusqlite::types::Type::Text,
                    Box::new(e),
                )
            })?,
        sort_order: row.get(13)?,
        draft: row.get(14)?,
        plan: row
            .get::<_, Option<String>>(15)?
            .map(|s| serde_json::from_str(&s))
            .transpose()
            .map_err(|e| {
                rusqlite::Error::FromSqlConversionFailure(
                    15,
                    rusqlite::types::Type::Text,
                    Box::new(e),
                )
            })?,
        number: row.get(0)?,
        title: row.get(1)?,
        body: row.get(2)?,
        state: row.get(3)?,
        assignee: row.get(4)?,
        created_by: row.get(5)?,
        closed_by: row.get(6)?,
        created_at: row.get(7)?,
        updated_at: row.get(8)?,
        closed_at: row.get(9)?,
        deleted_at: row.get(10)?,
        version: row.get(11)?,
        labels: serde_json::from_str(&labels).map_err(|e| {
            rusqlite::Error::FromSqlConversionFailure(12, rusqlite::types::Type::Text, Box::new(e))
        })?,
    })
}
pub(super) fn get_issue(
    db: &Connection,
    project: &str,
    number: i64,
    deleted: bool,
) -> Result<Issue> {
    let issue = db
        .query_row(
            &format!("SELECT {COLUMNS} FROM issues WHERE project_id=?1 AND number=?2"),
            params![project, number],
            row_issue,
        )
        .optional()?;
    let mut issue = issue
        .filter(|i| deleted || i.deleted_at.is_none())
        .ok_or_else(|| {
            Error::new(
                "not_found",
                format!("Issue #{number} was not found in {project}"),
            )
        })?;
    if let Some(key) = &issue.archive_key {
        issue.body = super::archive::issue_body(db, project, number, key)?;
    }
    Ok(issue)
}
fn body(value: &str, nonempty: bool) -> Result<()> {
    if value.len() > BODY_LIMIT || (nonempty && value.trim().is_empty()) {
        return Err(Error::invalid(
            "Markdown must be UTF-8 text up to 1 MiB; comments must not be blank",
        ));
    }
    Ok(())
}
fn labels(values: &[String]) -> Result<()> {
    if values.len() > 50 {
        return Err(Error::invalid("Use at most 50 labels"));
    }
    for value in values {
        identifier(value, "label", 64)?;
    }
    Ok(())
}
fn page(limit: u32) -> Result<()> {
    if !(1..=100).contains(&limit) {
        return Err(Error::invalid("--limit must be between 1 and 100"));
    }
    Ok(())
}
fn validate(r: &Request) -> Result<()> {
    if let Operation::Search { options } = &r.operation {
        let mut list = r.clone();
        list.operation = options.list(true);
        return validate(&list);
    }
    if let Operation::Create { attachments, .. } = &r.operation {
        crate::attachments::validate_new(attachments)?;
    }
    if r.version != 1 {
        return Err(Error::invalid(
            "Unsupported issue protocol version; upgrade hey-boss on both machines",
        ));
    }
    identifier(&r.project.id, "project ID", 8192)?;
    identifier(&r.project.name, "project name", 1024)?;
    if let Some(value) = &r.project_override {
        identifier(value, "project", 8192)?;
    }
    if let Some(actor) = &r.actor {
        if serde_json::to_vec(actor)?.len() > 32 * 1024 {
            return Err(Error::invalid("Agent metadata exceeds 32 KiB"));
        }
        identifier(&actor.id, "agent ID", 512)?;
        identifier(&actor.machine, "machine ID", 256)?;
        identifier(&actor.host, "host", 256)?;
        identifier(&actor.kind, "agent kind", 64)?;
        if actor.pid.is_some_and(|p| p < 2 || p > i32::MAX as u32) {
            return Err(Error::invalid("Invalid agent PID"));
        }
        if let Some(id) = &actor.session_id {
            identifier(id, "session ID", 256)?;
        }
        if let Some(id) = actor.invocation.as_ref().and_then(|i| i.call_id.as_ref()) {
            identifier(id, "invocation ID", 256)?;
        }
        if let Some(run) = &actor.creation_run {
            identifier(&run.id, "origin run ID", 256)?;
            identifier(&run.project_id, "origin project ID", 8192)?;
            if run.number <= 0 || actor.session_id.is_none() {
                return Err(Error::invalid("Invalid creation run"));
            }
        }
    }
    if r.operation.needs_actor() && r.actor.is_none() {
        return Err(Error::new(
            "identity_unavailable",
            "This operation requires an agent identity",
        ));
    }
    super::comment_limits::validate(r)?;
    if let Some(key) = &r.request_id {
        identifier(key, "request ID", 256)?;
        if !r.operation.writes() {
            return Err(Error::invalid("--request-id applies only to mutations"));
        }
    }
    if let Operation::RequestStatus { id } = &r.operation {
        identifier(id, "request ID", 256)?;
    }
    if let Operation::FinishPlan { guard, .. } = &r.operation {
        let guard = guard.as_ref().ok_or_else(|| {
            Error::invalid("Finishing a plan requires version, assignee and reservation guards")
        })?;
        if guard.if_version < 1 || r.request_id.is_none() {
            return Err(Error::invalid(
                "Finishing a plan requires a positive version and --request-id",
            ));
        }
    }
    if let Operation::Ready {
        guard,
        clear_manual_hold,
        keep_draft,
        ..
    } = &r.operation
    {
        if *keep_draft && guard.is_none() {
            return Err(Error::invalid(
                "--keep-draft requires version, assignee and reservation guards; it records development usability without enabling workers",
            ));
        }
        if *clear_manual_hold && guard.is_none() {
            return Err(Error::invalid(
                "Clearing a manual hold for Ready requires version, assignee and reservation guards",
            ));
        }
        if let Some(guard) = guard {
            if guard.if_version < 1 || r.request_id.is_none() {
                return Err(Error::invalid(
                    "Guarded Ready requires a positive version and --request-id",
                ));
            }
            if let Some(owner) = &guard.expected_assignee {
                identifier(owner, "expected assignee", 512)?;
            }
            identifier(&guard.expected_reservation, "expected reservation", 128)?;
        }
    }
    if let Operation::Close {
        guard: Some(guard),
        force,
        ..
    } = &r.operation
    {
        if *force || guard.if_version < 1 || r.request_id.is_none() {
            return Err(Error::invalid(
                "Guarded close requires a positive version and --request-id, and does not support --force",
            ));
        }
        if let Some(owner) = &guard.expected_assignee {
            identifier(owner, "expected assignee", 512)?;
        }
        identifier(&guard.expected_reservation, "expected reservation", 128)?;
    }
    if r.operation.number().is_some_and(|n| n <= 0) {
        return Err(Error::invalid("Issue number must be positive"));
    }
    match &r.operation {
        Operation::ReleaseAllocation {
            expected_machine,
            if_version,
            ..
        } => {
            if !r.actor.as_ref().is_some_and(|actor| {
                actor.id == "human:boss"
                    && actor.kind == "human"
                    && matches!(actor.source.as_str(), "web interface" | "phone")
            }) {
                return Err(Error::new(
                    "forbidden",
                    "Only Boss in the web UI can release a fleet reservation",
                ));
            }
            identifier(expected_machine, "reserved machine ID", 256)?;
            if *if_version < 1 {
                return Err(Error::invalid("Issue version must be positive"));
            }
        }
        Operation::SetYolo { if_version, .. } => {
            if *if_version < 1 {
                return Err(Error::invalid("Issue version must be positive"));
            }
        }
        _ => {}
    }
    match &r.operation {
        Operation::Batch {
            edits,
            matching: matcher,
            change,
            if_order_version,
        } => {
            if let Some(matcher) = matcher {
                matching::validate(r, matcher, edits, change.as_ref(), *if_order_version)?;
            } else {
                if change.is_some() || if_order_version.is_some() {
                    return Err(Error::invalid(
                        "A matching change requires matching filters",
                    ));
                }
                batch::validate(edits)?;
            }
            if r.request_id.is_none() {
                return Err(Error::invalid("issue batch requires --request-id"));
            }
        }
        Operation::ResolveComment { comment_id, .. } if *comment_id <= 0 => {
            return Err(Error::invalid("Comment ID must be positive"));
        }
        Operation::Attachment { operation } => operation.validate()?,
        Operation::Artifact { operation } => operation.validate()?,
        Operation::Create {
            title,
            body: text,
            labels: values,
            then_titles,
            ..
        }
        | Operation::CreateSubtask {
            title,
            body: text,
            labels: values,
            then_titles,
            ..
        } => {
            title_content::split(title, text)?;
            for next in then_titles {
                title_content::split(next, "")?;
            }
            labels(values)?;
        }
        Operation::Edit {
            title,
            body: text,
            add_labels,
            remove_labels,
            if_version,
            ..
        } => {
            if matches!(&r.operation, Operation::Edit { draft: None, .. })
                && title.is_none()
                && text.is_none()
                && add_labels.is_empty()
                && remove_labels.is_empty()
            {
                return Err(Error::invalid(
                    "edit requires --title, --body, --file, --label, or --remove-label",
                ));
            }
            if let Some(title) = title {
                title_content::split(title, text.as_deref().unwrap_or_default())?;
            }
            if let Some(text) = text {
                body(text, false)?;
            }
            labels(add_labels)?;
            labels(remove_labels)?;
            if if_version.is_some_and(|v| v < 1) {
                return Err(Error::invalid("Revision guard must be positive"));
            }
            if add_labels.iter().any(|l| remove_labels.contains(l)) {
                return Err(Error::invalid("Cannot add and remove the same label"));
            }
        }
        Operation::Move {
            number,
            before,
            after,
            if_order_version,
        } => {
            if before.is_some() && after.is_some()
                || before.is_some_and(|n| n < 1 || n == *number)
                || after.is_some_and(|n| n < 1 || n == *number)
                || if_order_version.is_some_and(|v| v < 0)
            {
                return Err(Error::invalid(
                    "Use one different positive issue as --before or --after; order version must be nonnegative",
                ));
            }
        }
        Operation::Comment { body: text, .. } => body(text, true)?,
        Operation::Block {
            comment: Some(text),
            ..
        }
        | Operation::Close {
            comment: Some(text),
            ..
        } => body(text, true)?,
        Operation::List {
            state,
            mine,
            unassigned,
            assignee,
            labels: values,
            limit,
            search,
            ..
        } => {
            if ![
                "active", "open", "blocked", "ready", "closed", "all", "deleted",
            ]
            .contains(&state.as_str())
            {
                return Err(Error::invalid(
                    "State must be active, open, blocked, ready, closed, all, or deleted",
                ));
            }
            if assignee.is_some() && (*mine || *unassigned) {
                return Err(Error::invalid(
                    "--assignee conflicts with --mine and --unassigned",
                ));
            }
            if let Some(id) = assignee {
                identifier(id, "assignee", 512)?;
            }
            if *mine && *unassigned {
                return Err(Error::invalid("--mine conflicts with --unassigned"));
            }
            labels(values)?;
            page(*limit)?;
            if let Some(text) = search {
                identifier(text, "search", 1024)?;
            }
        }
        Operation::Status { comment, .. } => status::validate(comment)?,
        Operation::MergedPullRequests { limit, .. }
        | Operation::History { limit, .. }
        | Operation::Timeline { limit, .. }
        | Operation::StatusHistory { limit, .. }
        | Operation::Comments { limit, .. } => page(*limit)?,
        Operation::ViewCompact { limit, .. } => page(*limit)?,
        _ => {}
    }
    match &r.operation {
        Operation::CreateSubtask { if_version, .. } => {
            if if_version.is_some_and(|v| v < 1) {
                return Err(Error::invalid("Revision guard must be positive"));
            }
        }
        Operation::AddSubtask {
            number,
            child,
            if_version,
            if_child_version,
        }
        | Operation::RemoveSubtask {
            number,
            child,
            if_version,
            if_child_version,
        } => {
            if *child < 1 || child == number {
                return Err(Error::invalid(
                    "Use a different positive issue number as the subtask",
                ));
            }
            if if_version.is_some_and(|v| v < 1) || if_child_version.is_some_and(|v| v < 1) {
                return Err(Error::invalid("Issue versions must be positive"));
            }
        }
        _ => {}
    }
    Ok(())
}

fn resolve_project(
    db: &Connection,
    detected: &Project,
    override_id: Option<&str>,
) -> Result<Project> {
    let project = project_candidate(db, detected, override_id)?;
    if !db.query_row(
        "SELECT EXISTS(SELECT 1 FROM projects WHERE id=?1)",
        [&project.id],
        |r| r.get::<_, bool>(0),
    )? {
        return Err(Error::new(
            "project_not_initialized",
            format!(
                "Project {:?} is not initialized. Use --project <name-or-id> to select an existing project, or run `hey-boss project init` in the project directory.",
                project.name
            ),
        ));
    }
    Ok(project)
}

fn request_project(db: &Connection, r: &Request) -> Result<Project> {
    if matches!(
        r.operation,
        Operation::ProjectInit { .. }
            | Operation::Projects { .. }
            | Operation::GlobalSettings
            | Operation::DictationVocabulary { .. }
            | Operation::ConfigureGlobal { .. }
            | Operation::Whoami
            | Operation::Workers { .. }
            | Operation::WorkerStatus
            | Operation::ControlWorker { .. }
            | Operation::ConfigureWorker { .. }
    ) {
        project_candidate(db, &r.project, r.project_override.as_deref())
    } else {
        resolve_project(db, &r.project, r.project_override.as_deref())
    }
}

fn project_candidate(
    db: &Connection,
    detected: &Project,
    override_id: Option<&str>,
) -> Result<Project> {
    let Some(value) = override_id else {
        if let Some(existing) = db
            .query_row(
                "SELECT id,name FROM projects WHERE id=?1",
                [&detected.id],
                |r| {
                    Ok(Project {
                        id: r.get(0)?,
                        name: r.get(1)?,
                    })
                },
            )
            .optional()?
        {
            return project_names::canonical(db, existing);
        }
        if let Some(legacy) = project_names::saved_metadata(db, detected)? {
            return Ok(legacy);
        }
        if let Some(parent) = project_names::parent(db, detected)? {
            return Ok(parent);
        }
        // An unrelated directory with the same basename is not this project.
        return Ok(detected.clone());
    };
    if let Some(project) = project_names::by_name(db, value)? {
        return Ok(project);
    }
    let exact = db
        .query_row("SELECT id,name FROM projects WHERE id=?1", [value], |row| {
            Ok(Project {
                id: row.get(0)?,
                name: row.get(1)?,
            })
        })
        .optional()?;
    if let Some(project) = exact {
        return Ok(project);
    }
    if value == detected.id || value == detected.name {
        return project_names::canonical(db, detected.clone());
    }
    // Keep repository IDs and custom selectors compatible, then resolve their
    // name to the existing destination before registration.
    project_names::canonical(
        db,
        Project {
            id: if value.contains('/') || value.starts_with("local:") || value.starts_with("named:")
            {
                value.into()
            } else {
                format!("named:{value}")
            },
            name: value
                .rsplit('/')
                .next()
                .unwrap_or(value)
                .strip_prefix("named:")
                .unwrap_or_else(|| value.rsplit('/').next().unwrap_or(value))
                .into(),
        },
    )
}

pub struct Store {
    pub(super) db: Connection,
    attachment_root: std::path::PathBuf,
}

fn validate_sidecar_metadata(metadata: &fs::Metadata) -> Result<()> {
    // A concurrent last SQLite connection can unlink a sidecar after the path
    // lookup but before stat reads its link count. Zero links means that inode
    // is already detached; only multiple links create an aliasing hazard.
    if !metadata.is_file() || metadata.nlink() > 1 {
        return Err(Error::invalid(
            "Issue database sidecar must be a regular file without hard links",
        ));
    }
    Ok(())
}

// Publish without replacing a concurrent creator, and without a transient
// second hard link that another opener could mistake for an unsafe DB alias.
fn publish_database(staged: &Path, path: &Path) -> std::io::Result<()> {
    let staged = std::ffi::CString::new(staged.as_os_str().as_bytes())?;
    let path = std::ffi::CString::new(path.as_os_str().as_bytes())?;
    #[cfg(target_os = "macos")]
    let result = unsafe {
        libc::renameatx_np(
            libc::AT_FDCWD,
            staged.as_ptr(),
            libc::AT_FDCWD,
            path.as_ptr(),
            libc::RENAME_EXCL,
        )
    };
    #[cfg(target_os = "linux")]
    let result = unsafe {
        libc::renameat2(
            libc::AT_FDCWD,
            staged.as_ptr(),
            libc::AT_FDCWD,
            path.as_ptr(),
            libc::RENAME_NOREPLACE,
        )
    };
    #[cfg(not(any(target_os = "macos", target_os = "linux")))]
    let result = {
        let _ = (staged, path);
        return Err(std::io::Error::new(
            std::io::ErrorKind::Unsupported,
            "Exclusive database publication requires macOS or Linux",
        ));
    };
    if result == 0 {
        Ok(())
    } else {
        Err(std::io::Error::last_os_error())
    }
}

impl Store {
    pub fn code_review_projects(&self) -> Result<Vec<String>> {
        Ok(self.db.query_collect(
            "SELECT project_id FROM project_settings WHERE code_reviews_enabled=1",
            [],
            |r| r.get(0),
        )?)
    }
    pub(crate) fn schema_version() -> i64 {
        SCHEMA_VERSION
    }
    pub(crate) fn into_database(self) -> Connection {
        self.db
    }

    pub(crate) fn open_read_connection(path: &Path) -> Result<Connection> {
        Self::validated_connection(path, rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY)
    }

    pub(crate) fn open_connection(path: &Path) -> Result<Connection> {
        Self::validated_connection(path, rusqlite::OpenFlags::SQLITE_OPEN_READ_WRITE)
    }

    fn validated_connection(path: &Path, mode: rusqlite::OpenFlags) -> Result<Connection> {
        let path = Self::validate_database_path(path)?;
        Ok(Connection::open_with_flags(
            path,
            mode | rusqlite::OpenFlags::SQLITE_OPEN_NO_MUTEX
                | rusqlite::OpenFlags::SQLITE_OPEN_NOFOLLOW,
        )?)
    }

    pub(crate) fn validate_database_path(path: &Path) -> Result<std::path::PathBuf> {
        let metadata = fs::symlink_metadata(path)?;
        if !metadata.is_file() {
            return Err(Error::invalid("Issue database must be a regular file"));
        }
        if metadata.nlink() != 1 {
            return Err(Error::invalid(
                "Issue database must not have hard links; aliases can split SQLite WAL state",
            ));
        }
        let path = path.canonicalize()?;
        // SQLite can resize or overwrite a sidecar before validating its
        // contents. NOFOLLOW alone does not protect hard-linked sidecars.
        for suffix in ["-wal", "-shm", "-journal"] {
            let mut sidecar = path.as_os_str().to_os_string();
            sidecar.push(suffix);
            match fs::symlink_metadata(Path::new(&sidecar)) {
                Ok(metadata) => validate_sidecar_metadata(&metadata)?,
                Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
                Err(error) => return Err(error.into()),
            }
        }
        Ok(path)
    }

    fn finish_replay(&self, request: &Request, response: Value) -> Result<Value> {
        if matches!(
            &request.operation,
            Operation::Artifact {
                operation: crate::artifacts::Operation::Delete { .. }
            }
        ) {
            for id in response["removed_files"].as_array().into_iter().flatten() {
                crate::attachments::delete_file(
                    &self.attachment_root.join(
                        id.as_str()
                            .ok_or_else(|| Error::invalid("Invalid deleted attachment receipt"))?,
                    ),
                )?;
            }
        }
        if let Operation::Attachment {
            operation: crate::attachments::Operation::Remove { id },
        } = &request.operation
        {
            crate::attachments::delete_file(&self.attachment_root.join(id))?;
        }
        Ok(response)
    }
    pub fn open(path: &Path) -> Result<Self> {
        retry_contention(Instant::now() + CONTENTION_BUDGET, || {
            Self::open_once(path, false)
        })
    }

    #[cfg(test)]
    pub(crate) fn replace_connection_for_test(&mut self, connection: Connection) {
        self.db = connection;
    }

    /// Staged installers run their own migration code through the existing
    /// owner's writer, before replacing any executable or restarting services.
    pub fn migrate(path: &Path) -> Result<()> {
        // On a first upgrade, host the writer only for this preflight's lifetime.
        // Never leave the staged executable running as the installed service.
        let _owner = if crate::database::remote_enabled() {
            crate::database::Owner::start(path)?
        } else {
            None
        };
        drop(retry_contention(
            Instant::now() + CONTENTION_BUDGET,
            || Self::open_once(path, true),
        )?);
        Ok(())
    }

    pub(crate) fn create_database_if_missing(path: &Path) -> Result<()> {
        if let Some(parent) = path.parent().filter(|p| !p.as_os_str().is_empty()) {
            fs::DirBuilder::new()
                .recursive(true)
                .mode(0o700)
                .create(parent)?;
        }
        // Never open/close a raw descriptor for a live database: POSIX close()
        // releases this process's SQLite locks, including other connections'.
        // Publish a closed private empty inode only when the database is absent.
        if matches!(fs::symlink_metadata(path), Err(error) if error.kind() == std::io::ErrorKind::NotFound)
        {
            let staged = path.with_extension(format!("create-{}", super::worker::random_id()?));
            drop(
                OpenOptions::new()
                    .write(true)
                    .create_new(true)
                    .mode(0o600)
                    .open(&staged)?,
            );
            let publish = publish_database(&staged, path);
            if publish.is_err() {
                fs::remove_file(&staged)?;
            }
            match publish {
                Ok(()) => {}
                Err(error) if error.kind() == std::io::ErrorKind::AlreadyExists => {}
                Err(error) => return Err(error.into()),
            }
        }
        Ok(())
    }

    fn open_once(path: &Path, migrate: bool) -> Result<Self> {
        if crate::database::remote_enabled() && !migrate {
            if !path.exists() {
                crate::database::owner::ensure(path)?;
            }
            let db = Self::open_connection(path)?;
            let (app, version) = db.check_schema()?;
            if app != APPLICATION_ID || version != SCHEMA_VERSION {
                return Err(Error::invalid(
                    "Incompatible issue database; use the matching hey-boss version",
                ));
            }
            crate::event_log::install(&db)?;
            return Ok(Self {
                db,
                attachment_root: path.with_extension("attachments"),
            });
        }
        Self::create_database_if_missing(path)?;
        let mut db = Self::open_connection(path)?;
        if migrate {
            db.exclusive_session()?;
        }
        // Short attempts limit how far the final wait can overrun the overall
        // contention deadline. Safe retry boundaries retain the six-second budget.
        db.busy_timeout(Duration::from_millis(250))?;
        db.pragma_update(None, "foreign_keys", true)?;
        let app: i64 = db.pragma_query_value(None, "application_id", |r| r.get(0))?;
        let version: i64 = db.pragma_query_value(None, "user_version", |r| r.get(0))?;
        if app != 0 && app != APPLICATION_ID
            || version > SCHEMA_VERSION
            || version > 0 && app != APPLICATION_ID
        {
            return Err(Error::invalid(
                "Incompatible issue database; use the matching hey-boss version",
            ));
        }
        // Healthy opens never take a writer lock. Recheck under the lock before
        // repairing, since another startup may have completed the migration.
        let prior_readiness: Option<String> = db
            .query_row(
                "SELECT sql FROM sqlite_master WHERE name='issue_pickup_ready'",
                [],
                |r| r.get(0),
            )
            .optional()?;
        let needs_sequence = prior_readiness
            .as_ref()
            .is_none_or(|sql| !sql.contains("ready_dependencies"));
        let needs_readiness_refresh = prior_readiness
            .as_ref()
            .is_none_or(|sql| !sql.contains("ready_task_pickup"));
        let archive_guard: Option<String> = db
            .query_row(
                "SELECT sql FROM sqlite_master WHERE name='issue_archive_mutation_guard'",
                [],
                |r| r.get(0),
            )
            .optional()?;
        let stale_archive_guard = archive_guard
            .as_ref()
            .is_some_and(|sql| sql.contains("NEW.version IS NOT OLD.version OR "));
        let needs_repair = version >= 10
            && (stale_archive_guard
                || !missing_additive_columns(&db)
                    .map_err(|e| migration_error(e, path))?
                    .is_empty()
                || registry::stale_pr_capture(&db).map_err(|e| migration_error(e, path))?
                || prior_readiness.as_ref().is_none_or(|sql| {
                    !sql.contains("worker_retry_history") || !sql.contains("project_pause")
                }));
        if version < SCHEMA_VERSION || needs_repair {
            db.pragma_update(None, "foreign_keys", false)?;
            let mut migrate = || -> Result<()> {
                let tx = db.transaction_with_behavior(TransactionBehavior::Immediate)?;
                let app: i64 = tx.pragma_query_value(None, "application_id", |r| r.get(0))?;
                let version: i64 = tx.pragma_query_value(None, "user_version", |r| r.get(0))?;
                if app != 0 && app != APPLICATION_ID || version > SCHEMA_VERSION {
                    return Err(Error::invalid(
                        "Incompatible issue database; use the matching hey-boss version",
                    ));
                }
                if version == 0 {
                    let tables: i64 = tx.query_row("SELECT count(*) FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%'", [], |r| r.get(0))?;
                    if tables != 0 {
                        return Err(Error::invalid("Refusing to use a non-issue database"));
                    }
                    tx.execute_batch(SCHEMA)?;
                    tx.pragma_update(None, "application_id", APPLICATION_ID)?;
                    tx.pragma_update(None, "user_version", 1)?;
                } else if app != APPLICATION_ID {
                    return Err(Error::invalid("Refusing to use a non-issue database"));
                }
                if version < 2 {
                    tx.execute_batch("ALTER TABLE projects ADD COLUMN created_at INTEGER NOT NULL DEFAULT 0;
                    ALTER TABLE projects ADD COLUMN activity_at INTEGER NOT NULL DEFAULT 0;
                    ALTER TABLE projects ADD COLUMN hidden_at INTEGER;
                    UPDATE projects SET created_at=coalesce((SELECT min(created_at) FROM issues WHERE project_id=projects.id),0);
                    UPDATE projects SET activity_at=coalesce((SELECT max(updated_at) FROM issues WHERE project_id=projects.id),created_at);
                    CREATE INDEX project_activity ON projects(hidden_at,activity_at DESC);")?;
                    tx.pragma_update(None, "user_version", 2)?;
                }
                if version < 3 {
                    tx.execute_batch(workers::SCHEMA)?;
                    tx.pragma_update(None, "user_version", 3)?;
                }
                if version < 4 {
                    tx.execute_batch(registry::SCHEMA)?;
                    tx.pragma_update(None, "user_version", 4)?;
                }
                if version < 5 {
                    tx.execute_batch("ALTER TABLE issues ADD COLUMN sort_order INTEGER NOT NULL DEFAULT 0;
                    UPDATE issues SET sort_order=number;
                    ALTER TABLE projects ADD COLUMN issue_order_version INTEGER NOT NULL DEFAULT 0;
                    CREATE INDEX issue_sort_order ON issues(project_id,sort_order,number);
                    CREATE INDEX worker_sort_order ON issues(sort_order,created_at,project_id,number) WHERE deleted_at IS NULL AND state='open' AND assignee IS NULL;")?;
                    tx.pragma_update(None, "user_version", 5)?;
                }
                if version < 6 {
                    tx.execute_batch("ALTER TABLE project_settings ADD COLUMN boss_name TEXT NOT NULL DEFAULT 'Boss';")?;
                    tx.pragma_update(None, "user_version", 6)?;
                }
                if version < 7 {
                    tx.execute_batch(super::global_settings::SCHEMA)?;
                    tx.pragma_update(None, "user_version", 7)?;
                }
                if version < 8 {
                    tx.execute_batch(subtasks::SCHEMA)?;
                    tx.pragma_update(None, "user_version", 8)?;
                }
                if version < 9 {
                    tx.execute_batch(super::fleet::SCHEMA)?;
                    subtasks::migrate_sync(&tx)?;
                    tx.pragma_update(None, "user_version", 9)?;
                }
                if version < 10 {
                    tx.pragma_update(None, "user_version", 10)?;
                }
                for (table, column, definition) in missing_additive_columns(&tx)? {
                    tx.execute_batch(&format!(
                        "ALTER TABLE {table} ADD COLUMN {column} {definition};"
                    ))?;
                }
                if version > 0 && version < 15 {
                    migrate_issue_states(&tx)?;
                }
                registry::repair_pr_capture(&tx)?;
                if needs_sequence {
                    // Publish the new readiness view only with its reconciled
                    // states below, after additive blocker columns exist.
                    tx.execute_batch("DROP VIEW issue_pickup_ready;")?;
                    let fallback = format!(
                        "CREATE VIEW{}",
                        subtasks::SCHEMA.split_once("CREATE VIEW").unwrap().1
                    );
                    tx.execute_batch(prior_readiness.as_deref().unwrap_or(&fallback))?;
                } else {
                    super::worker_retry::install_readiness(&tx)?;
                }
                // Legacy receipts have no reliable creation timestamp. Start
                // their grace period here rather than guessing from a response.
                if !tx.query_row("SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE name='request_archive_candidates')", [], |r| r.get::<_,bool>(0))? {
                    tx.execute("UPDATE requests SET created_at=?1 WHERE created_at=0", [super::worker::now()])?;
                    tx.execute_batch("CREATE INDEX request_archive_candidates ON requests(created_at,project_id,actor,request_id) WHERE archive_key IS NULL")?;
                }
                tx.pragma_update(None, "user_version", SCHEMA_VERSION)?;
                if stale_archive_guard {
                    // Version/order metadata is hot. Keep the enrolled
                    // projector exception and all content/lifecycle guards.
                    let guard: String = tx.query_row(
                        "SELECT sql FROM sqlite_master WHERE name='issue_archive_mutation_guard'",
                        [],
                        |r| r.get(0),
                    )?;
                    tx.execute_batch("DROP TRIGGER issue_archive_mutation_guard")?;
                    tx.execute_batch(&guard.replace("NEW.version IS NOT OLD.version OR ", ""))?;
                }
                tx.execute_batch("CREATE INDEX IF NOT EXISTS worker_archive_pending ON worker_runs(finished_at,id) WHERE archive_pending=1 AND finished_at IS NOT NULL;
                    CREATE INDEX IF NOT EXISTS worker_archive_cleanup ON worker_runs(id) WHERE archive_cleanup=1 AND finished_at IS NOT NULL;
                    CREATE TRIGGER IF NOT EXISTS worker_archive_late_event AFTER INSERT ON worker_events WHEN EXISTS(SELECT 1 FROM worker_runs WHERE id=NEW.run_id AND archive_pending=0) BEGIN UPDATE worker_runs SET archive_pending=1 WHERE id=NEW.run_id; END;
                    CREATE TRIGGER IF NOT EXISTS worker_archive_changed_payload AFTER UPDATE OF archive_key ON worker_runs WHEN NEW.archive_key IS NULL AND OLD.archive_key IS NOT NULL BEGIN UPDATE worker_runs SET archive_pending=1 WHERE id=NEW.id; END;")?;
                tx.execute_batch("CREATE INDEX IF NOT EXISTS issue_archive_cleanup ON issues(project_id,number) WHERE archive_cleanup=1 AND archive_restoring=0;
                    CREATE INDEX IF NOT EXISTS issue_archive_restoring ON issues(project_id,number) WHERE archive_restoring=1;
                    CREATE INDEX IF NOT EXISTS issue_archive_candidates ON issues(max(updated_at,coalesce(closed_at,0),coalesce(deleted_at,0),archive_touched_at),project_id,number) WHERE archive_key IS NULL AND (state='closed' OR deleted_at IS NOT NULL);
                    CREATE TRIGGER IF NOT EXISTS issue_archive_mutation_guard BEFORE UPDATE ON issues WHEN OLD.archive_key IS NOT NULL AND NEW.archive_key IS OLD.archive_key AND (NEW.body IS NOT OLD.body OR NEW.state IS NOT OLD.state OR NEW.deleted_at IS NOT OLD.deleted_at) BEGIN SELECT RAISE(ABORT,'Restore archived issue before changing it'); END;")?;
                tx.commit()?;
                Ok(())
            };
            let result = migrate().map_err(|e| migration_error(e, path));
            db.pragma_update(None, "foreign_keys", true)?;
            result?;
        }
        let journal: String = db.pragma_query_value(None, "journal_mode", |r| r.get(0))?;
        if !journal.eq_ignore_ascii_case("wal") {
            db.pragma_update(None, "journal_mode", "WAL")?;
        }
        db.pragma_update(None, "synchronous", "FULL")?;
        // The additive fleet schema is installed as one batch. Its final trigger
        // marks completion; repeated opens must not acquire the writer lock.
        if !db.query_row("SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE name='fleet_worker_deadline_updated' AND type='trigger')", [], |r| r.get::<_, bool>(0))? {
            db.execute_batch(super::fleet::SCHEMA)?;
        }
        if db.query_row("SELECT count(*) FROM sqlite_master WHERE type='index' AND name IN ('issue_pr_canonical_url','worker_issue_history','worker_finished_history','issue_redirect','worker_project_queue','worker_legacy_runtime','issue_pr_origin','issue_pr_origin_url','issue_comment_resolution','issue_attempt_recovery','worker_control_status','issue_timeline_events','issue_timeline_comments','issue_timeline_comment_models','issue_retained_worktree_holds')", [], |r| r.get::<_, i64>(0))? < 15 {
            db.execute_batch("CREATE INDEX IF NOT EXISTS issue_pr_canonical_url ON issue_pull_requests(rtrim(url,'/'),project_id,issue_number);")?;
            db.execute_batch(workers::HISTORY_INDEX)?;
            db.execute_batch(workers::CONTROL_INDEX)?;
            db.execute_batch(registry::FINISHED_HISTORY_INDEX)?;
            db.execute_batch(registry::PROJECT_QUEUE_INDEX)?;
            db.execute_batch(registry::LEGACY_RUNTIME_INDEX)?;
            db.execute_batch(registry::PR_ORIGIN_INDEX)?;
            db.execute_batch(COMMENT_RESOLUTION_INDEX)?;
            db.execute_batch(timeline::INDEXES)?;
            db.execute_batch(attempts::INDEX)?;
            db.execute_batch("CREATE INDEX IF NOT EXISTS issue_retained_worktree_holds ON issues(attempt_hold) WHERE attempt_hold IS NOT NULL;")?;
            db.execute_batch(transfer::INDEX)?;
        }
        // An early updater persisted runtime state inside strict Settings JSON.
        // Normalize it without terminating workers that are still draining.
        if db.query_row("SELECT EXISTS(SELECT 1 FROM issue_workers WHERE json_type(config,'$.upgrading') IS NOT NULL)", [], |r| r.get::<_, bool>(0))? {
            let tx = db.transaction_with_behavior(TransactionBehavior::Immediate)?;
            registry::migrate_runtime(&tx)?;
            tx.commit()?;
        }
        if !db.query_row("SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE name='dictation_vocabulary' AND type='table')", [], |r|r.get::<_,bool>(0))? { db.execute_batch(super::vocabulary::SCHEMA)?; }
        artifact_publishing::migrate(&db)?;
        if !db.query_row("SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE name='artifact_link_target' AND type='index')", [], |r|r.get::<_,bool>(0))? { db.execute_batch(artifacts::SCHEMA)?; }
        if db.query_row("SELECT count(*) FROM sqlite_master WHERE name IN ('fleet_row_local','fleet_outbox_retention','fleet_conflicts_pending') AND type='index'", [], |r|r.get::<_,i64>(0))? < 3 {
            db.execute_batch(super::fleet::INDEXES)?;
        }
        if !db.query_row("SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE name='project_chiefs' AND type='table')", [], |r|r.get::<_,bool>(0))? {
            db.execute_batch(super::chief::SCHEMA)?;
        }
        super::chief::migrate(&db)?;
        jobs::migrate(&db)?;
        if !db.query_row("SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE name='project_config_history' AND type='index')", [], |r|r.get::<_,bool>(0))? { db.execute_batch(super::project_config::SCHEMA)?; }
        if !db.query_row("SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE name='project_issue_filters' AND type='table')", [], |r|r.get::<_,bool>(0))? { db.execute_batch(super::saved_filters::SCHEMA)?; }
        crate::event_log::install(&db)?;
        crate::pages::migrate(&db)?;
        if !db.query_row("SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE name='project_chiefs_worker' AND type='index')", [], |r| r.get::<_,bool>(0))? {
            db.execute_batch(super::chief::ACTIVITY_INDEX)?;
        }
        agent_launches::migrate(&db)?;
        status::migrate(&db)?;
        provenance::migrate(&db)?;
        super::commits::migrate(&db)?;
        if !db.query_row(
            "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE name='pr_code_reviews_pending')",
        artifacts::migrate(&db)?;
            [],
            |r| r.get::<_, bool>(0),
        )? {
            db.execute_batch(super::code_reviews::SCHEMA)?;
        }
        steering::migrate(&db)?;
        assignments::migrate(&db)?;
        super::allocations::migrate(&db)?;
        if db.query_row("SELECT count(*) FROM sqlite_master WHERE name IN ('issue_pr_merged_history','issue_pr_url') AND type='index'", [], |r|r.get::<_,i64>(0))? < 2 {
            db.execute_batch("CREATE INDEX IF NOT EXISTS issue_pr_merged_history ON issue_pull_requests(project_id,status,url,merged_at);
                CREATE INDEX IF NOT EXISTS issue_pr_url ON issue_pull_requests(url,project_id,issue_number)")?;
        }
        if !db.query_row("SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE name='file_attachment_target' AND type='index')", [], |r|r.get::<_,bool>(0))? { db.execute_batch(crate::attachments::SCHEMA)?; }
        project_names::migrate(&db)?;
        project_names::reconcile_git_metadata(&db)?;
        super::worker_retry::migrate(&db)?;
        super::blockers::migrate(&mut db)?;
        super::dependency_notices::migrate(&db)?;
        if needs_readiness_refresh {
            let tx = db.transaction_with_behavior(TransactionBehavior::Immediate)?;
            tx.execute_batch("DROP INDEX IF EXISTS worker_project_queue; DROP INDEX IF EXISTS worker_sort_order; CREATE INDEX worker_sort_order ON issues(sort_order,created_at,project_id,number) WHERE deleted_at IS NULL AND state IN ('open','ready') AND assignee IS NULL;")?;
            tx.execute_batch(registry::PROJECT_QUEUE_INDEX)?;
            tx.execute("UPDATE project_settings SET subtask_scheduling='explicit',version=version+1 WHERE subtask_scheduling<>'explicit'", [])?;
            super::blockers::reconcile_upgrade(&tx)?;
            super::worker_retry::install_readiness(&tx)?;
            tx.commit()?;
        }
        if !db.query_row("SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE name='issue_list_summary' AND type='index' AND instr(sql,'attempt_hold')>0 AND instr(sql,'assignment_target')>0 AND instr(sql,'archived_comments')>0 AND instr(sql,'job_run_id')>0)", [], |r| r.get::<_,bool>(0))? {
            let tx = db.transaction_with_behavior(TransactionBehavior::Immediate)?;
            tx.execute_batch("DROP INDEX IF EXISTS issue_list_summary")?;
            tx.execute_batch(SUMMARY_INDEX)?;
            tx.commit()?;
        }
        super::search::install(&db)?;
        Ok(Self {
            db,
            attachment_root: path.with_extension("attachments"),
        })
    }

    /// Resolve notification headings through the same project registry as issues.
    /// Unknown directories must be initialized before sending a notification.
    pub fn notification_project(
        &mut self,
        detected: &Project,
        override_id: Option<&str>,
    ) -> Result<Project> {
        if let Some(value) = override_id {
            identifier(value, "project override", 8192)?;
        }
        let tx = self
            .db
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        let project = resolve_project(&tx, detected, override_id)?;
        if override_id.is_none() && super::identity::is_home_project(detected) {
            return Err(Error::invalid(
                "The home directory is not a project. Use --project or run from a project directory.",
            ));
        }
        identifier(&project.id, "project ID", 8192)?;
        identifier(&project.name, "project name", 1024)?;
        let now = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap_or_default()
            .as_millis() as i64;
        tx.execute(
            "UPDATE projects SET activity_at=max(activity_at,?2) WHERE id=?1",
            params![project.id, now],
        )?;
        tx.commit()?;
        Ok(project)
    }

    /// Explicit online issue path. Never falls back to replica mutation.
    pub fn execute_supervisor(&mut self, r: &Request) -> Result<Value> {
        validate(r)?;
        super::authority::validate(r)?;
        let companion: bool = self.db.query_row(
            "SELECT role='agent' FROM fleet_meta WHERE id=1",
            [],
            |row| row.get(0),
        )?;
        if companion {
            // Do not hold a transaction or resolve projects against stale data.
            let path = self.db.path().ok_or_else(|| {
                Error::invalid("Supervisor routing requires a persistent issue database")
            })?;
            return crate::fleet::authoritative_metadata(r, Path::new(path));
        }
        if matches!(
            r.operation,
            Operation::Reopen { .. } | Operation::SetBlockers { .. } | Operation::Undraft { .. }
        ) {
            self.execute_once(r, Instant::now() + CONTENTION_BUDGET, true)
        } else {
            self.execute(r)
        }
    }

    pub fn execute(&mut self, r: &Request) -> Result<Value> {
        if let Operation::SearchIndex { enabled } = &r.operation {
            validate(r)?;
            let path = self.db.path().map(Path::new).ok_or_else(|| {
                Error::invalid("Search indexing requires a persistent issue database")
            })?;
            return super::search::settings(path, *enabled);
        }
        if let Operation::Search { options } = &r.operation {
            validate(r)?;
            let path = self
                .db
                .path()
                .map(Path::new)
                .ok_or_else(|| Error::invalid("Search requires a persistent issue database"))?;
            if !super::search::enabled(path) {
                let mut literal = r.clone();
                literal.operation = options.list(true);
                let mut value = self.execute(&literal)?;
                value["search"] = json!({"enabled":false,"mode":"literal","semantic":"disabled","indexing":false});
                return Ok(value);
            }
            return self.execute_search(r, options);
        }
        // Status must be durable at the authority before acknowledging it:
        // Ready bypasses the outbox and would make a delayed status ineligible.
        if matches!(
            r.operation,
            Operation::RefreshGithub { .. } | Operation::Status { .. }
        ) {
            validate(r)?;
            let companion: bool =
                self.db
                    .query_row("SELECT role='agent' FROM fleet_meta WHERE id=1", [], |r| {
                        r.get(0)
                    })?;
            if companion {
                let mut request = r.clone();
                if request.request_id.is_none() {
                    request.request_id = Some(super::worker::random_id()?);
                }
                let mut result = self.execute_supervisor(&request)?;
                result["store"] = json!({"host":"supervisor"});
                result["request_id"] = json!(request.request_id);
                return Ok(result);
            }
        }
        if let Operation::Ready { guard, .. }
        | Operation::FinishPlan { guard, .. }
        | Operation::Close {
            guard: guard @ Some(_),
            ..
        } = &r.operation
        {
            validate(r)?;
            let replica: bool = self.db.query_row(
                "SELECT role='agent' FROM fleet_meta WHERE id=1",
                [],
                |row| row.get(0),
            )?;
            if replica {
                if guard.is_none() {
                    return Err(Error::conflict(
                        "Ready on a companion requires a current supervisor view and version, assignee and reservation guards; no local change was saved",
                    ));
                }
                let mut result = self.execute_supervisor(r)?;
                result["store"] = json!({"host":"supervisor"});
                result["request_id"] = json!(r.request_id);
                return Ok(result);
            }
        }
        // Drafting, assignment and queue moves require the online authority.
        // Never acknowledge a replica edit the supervisor cannot accept on replay.
        if matches!(
            r.operation,
            Operation::Edit {
                draft: Some(true),
                ..
            } | Operation::Assign { .. }
                | Operation::Undraft { .. }
                | Operation::Rework { .. }
                | Operation::Move { .. }
                | Operation::Batch {
                    matching: Some(_),
                    ..
                }
        ) {
            validate(r)?;
            let companion: bool = self.db.query_row(
                "SELECT role='agent' FROM fleet_meta WHERE id=1",
                [],
                |row| row.get(0),
            )?;
            if companion {
                let mut request = r.clone();
                if request.request_id.is_none() {
                    use sha2::{Digest, Sha256};
                    // Stable across CLI invocations; exclude transient actor
                    // provenance while retaining project, actor and exact edit.
                    let key = serde_json::to_vec(&json!([
                        request.project,
                        request.project_override,
                        request.actor.as_ref().map(|a| &a.id),
                        request.operation
                    ]))?;
                    let prefix = match request.operation {
                        Operation::Assign { .. } | Operation::Rework { .. } => "assign",
                        Operation::Move { .. }
                        | Operation::Batch {
                            matching: Some(_), ..
                        } => "move",
                        _ => "draft",
                    };
                    request.request_id = Some(format!("{prefix}-{:x}", Sha256::digest(key)));
                }
                let mut result = self.execute_supervisor(&request)?;
                result["store"] = json!({"host":"supervisor"});
                result["request_id"] = json!(request.request_id);
                return Ok(result);
            }
        }
        if matches!(
            r.operation,
            Operation::Create { .. } | Operation::CreateSubtask { .. }
        ) && !matches!(&r.operation, Operation::Create { attachments, .. } if !attachments.is_empty())
        {
            validate(r)?;
            self.refresh_issue_numbers(r)?;
        }
        if matches!(
            r.operation,
            Operation::CodeReview { .. }
                | Operation::Artifact { .. }
                | Operation::Attachment { .. }
                | Operation::Job { .. }
                | Operation::Shelf { .. }
                | Operation::AddCommit { .. }
                | Operation::RemoveCommit { .. }
        ) || matches!(&r.operation, Operation::CommitReview { operation, .. } if operation.writes())
            || matches!(&r.operation, Operation::Create { attachments, .. } if !attachments.is_empty())
        {
            validate(r)?;
            let companion: bool = self.db.query_row(
                "SELECT role='agent' FROM fleet_meta WHERE id=1",
                [],
                |row| row.get(0),
            )?;
            if companion {
                // Route before opening a transaction or resolving against the
                // replica. Only the authority may register projects and cache
                // mutation receipts for documents, files, and jobs.
                let path = self.db.path().ok_or_else(|| {
                    Error::invalid("Resource routing requires a persistent issue database")
                })?;
                let response = crate::fleet::authoritative_resource(r, Path::new(path))?;
                if matches!(r.operation, Operation::Job { .. }) {
                    self.cache_job_response(&response)?;
                }
                return Ok(response);
            }
        }
        if let Operation::Artifact { operation } = &r.operation {
            if matches!(
                operation,
                crate::artifacts::Operation::Providers
                    | crate::artifacts::Operation::Share { .. }
                    | crate::artifacts::Operation::Sync { .. }
            ) {
                validate(r)?;
                let project = request_project(&self.db, r)?;
                return artifact_publishing::execute(&self.db, &project, operation);
            }
        }
        let deadline = Instant::now() + CONTENTION_BUDGET;
        if matches!(r.operation, Operation::Job { .. }) {
            return self.execute_job_at(r, super::worker::now());
        }
        if r.operation.writes() {
            self.execute_once(r, deadline, false)
        } else {
            // Failed read transactions are rolled back before retrying with a
            // fresh WAL snapshot. Never replay mutation or attachment effects.
            retry_contention(deadline, || self.execute_once(r, deadline, false))
        }
    }

    fn refresh_issue_numbers(&mut self, request: &Request) -> Result<()> {
        if !self
            .db
            .query_row("SELECT role='agent' FROM fleet_meta WHERE id=1", [], |r| {
                r.get::<_, bool>(0)
            })?
        {
            return Ok(());
        }
        let project = resolve_project(
            &self.db,
            &request.project,
            request.project_override.as_deref(),
        )?;
        let next = self
            .db
            .query_row(
                "SELECT next_number FROM projects WHERE id=?1",
                [&project.id],
                |r| r.get::<_, i64>(0),
            )
            .optional()?
            .unwrap_or(1);
        let path = self.db.path().ok_or_else(|| {
            Error::invalid("Number reservations require a persistent issue database")
        })?;
        // No transaction is held across the network. A lost reply reserves only
        // numbers; the local creation and its request receipt still commit once.
        let response = match crate::fleet::issue_numbers(Path::new(path), &project, next) {
            Ok(response) => response,
            Err(error) if error.code == "fleet_unavailable" => return Ok(()),
            Err(error) => return Err(error),
        };
        let first = response["range"]["first_number"]
            .as_i64()
            .filter(|n| *n > 0);
        let last = response["range"]["last_number"]
            .as_i64()
            .filter(|n| *n < i64::MAX);
        let (Some(first), Some(last)) = (first, last) else {
            return Err(Error::invalid("Invalid fleet number reservation"));
        };
        if last < first || response["project"]["id"] != project.id {
            return Err(Error::invalid(
                "Fleet number reservation does not match the project",
            ));
        }
        self.notification_project(&project, None)?;
        let tx = self
            .db
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        let newer: bool = tx.query_row("SELECT EXISTS(SELECT 1 FROM fleet_number_ranges WHERE project_id=?1 AND first_number>?2)", params![project.id, first], |r| r.get(0))?;
        if !newer {
            tx.execute("INSERT INTO fleet_number_ranges VALUES(?1,?2,?3) ON CONFLICT(project_id) DO UPDATE SET first_number=excluded.first_number,last_number=excluded.last_number", params![project.id, first, last])?;
            tx.execute("UPDATE projects SET next_number=max(CASE WHEN next_number BETWEEN ?2 AND ?3+1 THEN next_number ELSE ?2 END,(SELECT coalesce(max(number),?2-1)+1 FROM issues WHERE project_id=?1 AND number BETWEEN ?2 AND ?3)) WHERE id=?1", params![project.id, first, last])?;
        }
        tx.commit()?;
        Ok(())
    }

    fn execute_once(
        &mut self,
        r: &Request,
        deadline: Instant,
        supervisor_unowned: bool,
    ) -> Result<Value> {
        validate(r)?;
        if let Operation::RequestStatus { id } = &r.operation {
            let snapshot = self.db.read_transaction()?;
            let project = project_candidate(&snapshot, &r.project, r.project_override.as_deref())?;
            let actor = &r.actor.as_ref().unwrap().id;
            let saved: Option<(String, String, Option<String>)> = snapshot.query_row(
                "SELECT payload,response,archive_key FROM requests WHERE project_id=?1 AND actor=?2 AND request_id=?3",
                params![project.id, actor, id], |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?))).optional()?;
            let saved = match saved {
    Some(saved) => Some(saved),
    None => snapshot.query_row(
        "SELECT payload,response,NULL FROM global_settings_requests WHERE actor=?1 AND request_id=?2",
        params![actor,id], |row| Ok((row.get(0)?,row.get(1)?,row.get(2)?)),
    ).optional()?,
};
            if saved.is_none() {
                resolve_project(&snapshot, &r.project, r.project_override.as_deref())?;
            }
            let (operation, response) = match saved {
                Some((payload, response, archive_key)) => super::archive::receipt_contents(
                    &snapshot,
                    &payload,
                    &response,
                    archive_key.as_deref(),
                )?,
                None => (Value::Null, Value::Null),
            };
            let recorded = !response.is_null();
            let replica: bool = snapshot.query_row(
                "SELECT role='agent' FROM fleet_meta WHERE id=1",
                [],
                |row| row.get(0),
            )?;
            return Ok(json!({"ok":true,"project":project,"request":{
                "id":id,"actor":actor,"state":if recorded {"recorded"} else {"not_recorded"},
                "replica":replica,"operation":operation,"response":response,
                "guidance":if recorded {"Saved mutation result. Retry only the identical operation with the original project, actor and request ID."} else {"No receipt in this store snapshot. This does not prove the mutation was not saved: check the original host, project and actor, then retry only the identical request with its original ID."}
            }}));
        }
        let payload = if let Operation::Attachment { operation } = &r.operation {
            serde_json::to_string(
                &json!({"action":"attachment","operation":operation.fingerprint()?}),
            )?
        } else if let Operation::Artifact {
            operation: crate::artifacts::Operation::Import { operation, files },
        } = &r.operation
        {
            use sha2::{Digest, Sha256};
            let files = files.iter().map(|file| Ok(json!({"destination":file.destination,"name":file.name,"sha256":format!("{:x}",Sha256::digest(crate::attachments::decode(&file.data)?))}))).collect::<Result<Vec<_>>>()?;
            serde_json::to_string(
                &json!({"action":"artifact","operation":{"command":"import","operation":operation,"files":files}}),
            )?
        } else if let Operation::Create { attachments, .. } = &r.operation
            && !attachments.is_empty()
        {
            let mut operation = r.operation.clone();
            if let Operation::Create { attachments, .. } = &mut operation {
                attachments.clear();
            }
            let mut value = serde_json::to_value(operation)?;
            value["attachments"] = json!(
                attachments
                    .iter()
                    .map(crate::attachments::NewAttachment::fingerprint)
                    .collect::<Result<Vec<_>>>()?
            );
            serde_json::to_string(&value)?
        } else {
            serde_json::to_string(&r.operation)?
        };
        let write = r.operation.writes();
        // Existing-project reads use a WAL snapshot and do not compete with
        // worker reservations, event writes, or replica synchronization.
        let detected = retry_contention(deadline, || request_project(&self.db, r))?;
        let home = r.project_override.is_none() && super::identity::is_home_project(&r.project);
        if write
            && home
            && !matches!(
                r.operation,
                Operation::ConfigureGlobal { .. }
                    | Operation::DictationVocabulary { .. }
                    | Operation::ControlWorker { .. }
                    | Operation::ConfigureWorker { .. }
            )
        {
            return Err(Error::invalid(
                "The home directory is not a project. Use --project or run from a project directory.",
            ));
        }
        if r.request_id.is_some()
            && r.actor.is_some()
            && let Some(response) = retry_contention(deadline, || {
                let snapshot = self.db.read_transaction()?;
                let project = request_project(&snapshot, r)?;
                cached_response(&snapshot, &project, r, &payload)
            })?
        {
            return self.finish_replay(r, response);
        }
        let mut archive_targets = super::archive::mutation_targets(&r.operation);
        if let Operation::Batch {
            matching: Some(matcher),
            change: Some(change),
            ..
        } = &r.operation
            && !matches!(change, super::MatchingChange::Move { .. })
        {
            archive_targets.extend(
                matching::select(&self.db, &detected, matcher, true)?
                    .into_iter()
                    .map(|row| row.0),
            );
        }
        for number in &archive_targets {
            super::archive::restore_issue(&self.db, &detected.id, *number, super::worker::now())?;
        }
        let register = matches!(r.operation, Operation::ProjectInit { settings: Some(_) })
            && !home
            && !retry_contention(deadline, || {
                Ok(self.db.query_row(
                    "SELECT EXISTS(SELECT 1 FROM projects WHERE id=?1)",
                    [&detected.id],
                    |row| row.get::<_, bool>(0),
                )?)
            })?;
        let legacy_runtime = retry_contention(deadline, || {
            Ok(self.db.query_row("SELECT EXISTS(SELECT 1 FROM issue_workers WHERE json_type(config,'$.upgrading') IS NOT NULL)", [], |row| row.get::<_, bool>(0))?)
        })?;
        let behavior = if write || register || legacy_runtime {
            TransactionBehavior::Immediate
        } else {
            TransactionBehavior::Deferred
        };
        let attempt_hold = match &r.operation {
            Operation::HoldAttempt {
                number,
                if_version,
                report,
            } => Some(attempts::prepare_hold(
                &self.db,
                &detected,
                *number,
                *if_version,
                report,
            )),
            _ => None,
        };
        let attempt_reconcile = match &r.operation {
            Operation::ReconcileAttempt {
                number,
                if_version,
                evidence,
                outcome,
            } => Some(attempts::prepare_reconciliation(
                &self.db,
                &detected,
                *number,
                *if_version,
                evidence,
                outcome,
            )),
            _ => None,
        };
        // Declare cleanup before the transaction: on failure, release the writer
        // before removing any staged files. Preparation errors yield to receipts.
        let mut attachment_files = crate::attachments::DiskChange::default();
        let mut issue_uploads = Vec::new();
        let prepared_import = (|| -> Result<Option<artifacts::PreparedImport>> {
            match &r.operation {
                Operation::Create { attachments, .. } if !attachments.is_empty() => {
                    crate::attachments::check_authority(&self.db)?;
                    for file in attachments {
                        issue_uploads.push(crate::attachments::prepare_upload(
                            &self.attachment_root,
                            &file.name,
                            &crate::attachments::decode(&file.data)?,
                            &mut attachment_files,
                        )?);
                    }
                    Ok(None)
                }
                Operation::Attachment {
                    operation: crate::attachments::Operation::Upload { target, name, data },
                } => {
                    crate::attachments::check_upload(&self.db, &detected, target)?;
                    let bytes = crate::attachments::decode(data)?;
                    attachment_files.upload = Some(crate::attachments::prepare_upload(
                        &self.attachment_root,
                        name,
                        &bytes,
                        &mut attachment_files,
                    )?);
                    Ok(None)
                }
                Operation::Artifact { operation } => artifacts::prepare_import(
                    &self.db,
                    &self.attachment_root,
                    &detected,
                    operation,
                    &mut attachment_files,
                ),
                _ => Ok(None),
            }
        })();
        // BEGIN IMMEDIATE is the safe retry boundary: mutation guards are
        // checked under the writer, and the mutation executes exactly once.
        let begin = || {
            retry_contention(deadline, || {
                Ok(if matches!(behavior, TransactionBehavior::Deferred) {
                    self.db.read_transaction()?
                } else {
                    crate::database::Transaction::new_unchecked(&self.db, behavior)?
                })
            })
        };
        let mut tx = begin()?;
        if matches!(
            r.operation,
            Operation::GlobalSettings
                | Operation::ConfigureGlobal { .. }
                | Operation::DictationVocabulary { .. }
        ) {
            let result = super::global_settings::execute(&tx, r)?;
            tx.commit()?;
            return Ok(result);
        }
        let mut project = request_project(&tx, r)?;
        identifier(&project.id, "project ID", 8192)?;
        identifier(&project.name, "project name", 1024)?;
        let actor = r.actor.as_ref();
        // A preflight miss can race a successful copy of this request. Recheck
        // only after acquiring the mutation lock to preserve exactly-once writes.
        if let Some(response) = cached_response(&tx, &project, r, &payload)? {
            // Replayed deletions may touch disk; the saved receipt needs no writer.
            drop(tx);
            return self.finish_replay(r, response);
        }
        if !archive_targets.is_empty() && tx.query_row("SELECT EXISTS(SELECT 1 FROM issues WHERE project_id=?1 AND number IN (SELECT value FROM json_each(?2)) AND archive_key IS NOT NULL)",params![project.id,serde_json::to_string(&archive_targets)?],|row|row.get::<_,bool>(0))? {
            // Archival may have won between preflight and BEGIN IMMEDIATE.
            // No mutation has run yet, so release the lease and restore safely.
            drop(tx);
            if Instant::now() >= deadline { return Err(Error::conflict("Issue storage changed during the request; retry the same operation")); }
            return self.execute_once(r, deadline, supervisor_unowned);
        }
        // A duplicate may finish while Git is being inspected. Its durable
        // receipt takes precedence even if those files disappeared meanwhile.
        let attempt_hold = attempt_hold.transpose()?;
        let mut attempt_reconcile = attempt_reconcile.transpose()?;
        let prepared_import = prepared_import?;
        if supervisor_unowned {
            super::authority::guard_unowned(&tx, &project.id, r.operation.number().unwrap())?;
        }
        if let Some(prepared) = attempt_reconcile.as_mut()
            && let Operation::ReconcileAttempt {
                number,
                if_version,
                evidence,
                ..
            } = &r.operation
            && prepared.request_stop(&tx, &project, *number, *if_version)?
        {
            // Commit only the worker's stop intent. Keep its reservation and
            // the issue hold until shutdown and evidence validation finish.
            tx.commit()?;
            let stopped = prepared.stop_worker(evidence);
            tx = begin()?;
            project = request_project(&tx, r)?;
            if let Some(response) = cached_response(&tx, &project, r, &payload)? {
                drop(tx);
                return self.finish_replay(r, response);
            }
            stopped?;
            if supervisor_unowned {
                super::authority::guard_unowned(&tx, &project.id, r.operation.number().unwrap())?;
            }
        }
        let now = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap_or_default()
            .as_millis() as i64;
        if register {
            tx.execute("INSERT INTO projects(id,name,next_number,created_at,activity_at) VALUES(?1,?2,1,?3,?3) ON CONFLICT(id) DO NOTHING", params![project.id,project.name,now])?;
        }
        if write {
            let actor = actor.unwrap();
            tx.execute("INSERT INTO agents(id,metadata,last_seen) VALUES(?1,?2,?3) ON CONFLICT(id) DO UPDATE SET metadata=json_set(excluded.metadata,'$.model',coalesce(json_extract(excluded.metadata,'$.model'),json_extract(agents.metadata,'$.model'))),last_seen=excluded.last_seen",
                params![actor.id, serde_json::to_string(actor)?, now])?;
        }
        let config_before = if matches!(
            r.operation,
            Operation::ConfigureProject { .. }
                | Operation::ProjectInit { settings: Some(_) }
                | Operation::ProjectConfig { .. }
        ) && write
        {
            Some(super::project_config::snapshot(
                &registry::project_settings(&tx, &project)?,
            ))
        } else {
            None
        };
        let mut result = match &r.operation {
            Operation::SavedFilters { operation } => {
                super::saved_filters::execute(&tx, &project, operation)?
            }
            Operation::ProjectConfig { operation } => {
                super::project_config::execute(&tx, &project, operation, actor)?
            }
            Operation::SearchIndex { .. } | Operation::Search { .. } => {
                unreachable!("Search runs outside source transactions")
            }
            Operation::Job { .. } => unreachable!("Jobs use their own guarded transaction"),
            Operation::ProjectInit { settings } => {
                let operation = match settings {
                    None => Operation::ProjectSettings,
                    Some(settings) => serde_json::from_value(json!({
                        "action":"configure_project", "prs_enabled":settings.prs_enabled,
                        "worktree_enabled":settings.worktree_enabled, "drafts_enabled":settings.drafts_enabled,
                        "artifacts_enabled":settings.artifacts_enabled,
                        "if_version":settings.if_version
                    }))?,
                };
                registry::execute(&tx, &project, &operation, actor)?
            }
            Operation::RefreshGithub { number } => {
                assignments::fetch::request(&tx, &project, *number, now)?
            }
            Operation::Attachment { operation } => crate::attachments::execute(
                &tx,
                &self.attachment_root,
                &project,
                operation,
                actor.map(|a| a.id.as_str()).unwrap_or(""),
                now,
                &mut attachment_files,
            )?,
            Operation::Batch {
                matching: Some(matcher),
                change: Some(change),
                if_order_version,
                ..
            } => matching::execute(
                &tx,
                &project,
                actor.unwrap(),
                matcher,
                change,
                *if_order_version,
                now,
            )?,
            Operation::CodeReview { operation } => {
                super::code_reviews::execute(&tx, &project, operation, now)?
            }
            Operation::Shelf { operation } => {
                super::shelf::execute(&tx, &project, operation, actor, now)?
            }
            Operation::CommitReview {
                number,
                commit,
                operation,
            } => {
                if *number != 0 {
                    get_issue(&tx, &project.id, *number, false)?;
                }
                super::commit_reviews::execute(
                    &tx, &project, *number, commit, operation, actor, now,
                )?
            }
            Operation::Rework { number, if_version } => {
                let issue = get_issue(&tx, &project.id, *number, false)?;
                if issue.version != *if_version {
                    return Err(Error::conflict(
                        "Issue changed; reload before sending it back",
                    ));
                }
                mutate(
                    &tx,
                    &project,
                    actor.unwrap(),
                    &Operation::Reopen {
                        number: *number,
                        if_version: Some(*if_version),
                        clear_manual_hold: false,
                    },
                    now,
                )?;
                mutate(
                    &tx,
                    &project,
                    actor.unwrap(),
                    &Operation::AssignBoss {
                        number: *number,
                        force: false,
                    },
                    now,
                )?
            }
            Operation::Batch { edits, .. } => batch::execute(&tx, &project, actor, edits, now)?,
            Operation::Artifact { operation } => artifacts::execute_import(
                &tx,
                &project,
                operation,
                actor,
                now,
                prepared_import.as_ref(),
            )?,
            Operation::Workers { .. }
            | Operation::ConfigureWorker { .. }
            | Operation::ControlWorker { .. }
            | Operation::PreviewWorker { .. }
            | Operation::ProjectSettings
            | Operation::ConfigureProject { .. }
            | Operation::PullRequests { .. }
            | Operation::AddPullRequest { .. }
            | Operation::ClassifyPullRequest { .. }
            | Operation::RemovePullRequest { .. }
            | Operation::Commits { .. }
            | Operation::AddCommit { .. }
            | Operation::RemoveCommit { .. } => {
                registry::execute(&tx, &project, &r.operation, actor)?
            }
            Operation::WorkerConfigure { .. }
            | Operation::WorkerPool { .. }
            | Operation::WorkerControl { .. } => {
                return Err(Error::invalid(
                    "Use independent worker operations or hey-boss worker; project and global worker limits are no longer supported",
                ));
            }
            Operation::WorkerStatus => registry::execute(
                &tx,
                &project,
                &Operation::Workers { worker_id: None },
                actor,
            )?,
            Operation::WorkerPreview { .. } | Operation::WorkerRun { .. } => {
                workers::execute(&tx, &project, &r.operation, now)?
            }
            Operation::MergedPullRequests { limit, offset } => {
                pr_monitor::merged_history(&tx, &project.id, *limit, *offset)?
            }
            Operation::Projects { include_hidden } => {
                let mut query = tx.prepare("SELECT p.id,p.name,
                    coalesce(sum(i.state='open' AND i.deleted_at IS NULL),0),
                    coalesce(sum(i.state='closed' AND i.deleted_at IS NULL),0),
                    coalesce(sum(i.deleted_at IS NOT NULL),0),
                    coalesce(sum(i.state IN ('open','ready') AND i.assignee IS NULL AND i.assignment_target IS NULL AND i.deleted_at IS NULL AND NOT EXISTS(SELECT 1 FROM fleet_allocations a WHERE a.project_id=i.project_id AND a.issue_number=i.number)),0),
                    p.activity_at,p.hidden_at,p.created_at,
                    coalesce(sum(i.state='blocked' AND i.deleted_at IS NULL),0),
                    coalesce(sum(i.state='ready' AND i.deleted_at IS NULL),0),
                    EXISTS(SELECT 1 FROM project_settings s WHERE s.project_id=p.id AND s.prs_enabled=1),
                    coalesce((SELECT s.artifacts_enabled FROM project_settings s WHERE s.project_id=p.id),1),
                    coalesce((SELECT s.drafts_enabled FROM project_settings s WHERE s.project_id=p.id),1),
                    coalesce((SELECT s.paused FROM project_settings s WHERE s.project_id=p.id),0),
                    coalesce((SELECT s.pause_reason FROM project_settings s WHERE s.project_id=p.id),''),
                    coalesce((SELECT s.code_reviews_enabled FROM project_settings s WHERE s.project_id=p.id),0),
                    EXISTS(SELECT 1 FROM commit_shelf s WHERE s.project_id=p.id)
                    FROM projects p LEFT JOIN issues i ON i.project_id=p.id AND NOT (i.deleted_at IS NOT NULL AND EXISTS(SELECT 1 FROM events e WHERE e.project_id=i.project_id AND e.issue_number=i.number AND e.action='moved_to'))
                    WHERE EXISTS(SELECT 1 FROM project_name_keys k WHERE k.project_id=p.id) AND (?1 OR p.hidden_at IS NULL) GROUP BY p.id ORDER BY p.activity_at DESC,lower(p.name),p.id")?;
                let projects = query.query_map([include_hidden], |row| Ok(json!({
                    "id":row.get::<_,String>(0)?,"name":row.get::<_,String>(1)?,
                    "open":row.get::<_,i64>(2)?,"closed":row.get::<_,i64>(3)?,"deleted":row.get::<_,i64>(4)?,"unassigned":row.get::<_,i64>(5)?,
                    "activity_at":row.get::<_,i64>(6)?,"hidden_at":row.get::<_,Option<i64>>(7)?,"created_at":row.get::<_,i64>(8)?,"blocked":row.get::<_,i64>(9)?,"ready":row.get::<_,i64>(10)?,"prs_enabled":row.get::<_,bool>(11)?,
                    "artifacts_enabled":row.get::<_,bool>(12)?,"drafts_enabled":row.get::<_,bool>(13)?,"paused":row.get::<_,bool>(14)?,"pause_reason":row.get::<_,String>(15)?,"code_reviews_enabled":row.get::<_,bool>(16)?,"has_shelf":row.get::<_,bool>(17)?
                })))?.collect::<rusqlite::Result<Vec<_>>>()?;
                // Discovery and read-only commands do not enroll a project in
                // Builder. Explicit settings or saved work do, without deleting
                // legacy identities. Check all IDs in one indexed batch.
                let ids: Vec<_> = projects.iter().filter_map(|p| p["id"].as_str()).collect();
                let saved_work = project_names::saved_work(&tx, &ids)?;
                let mut listed_projects = Vec::with_capacity(projects.len());
                let warnings = project_names::warnings(&tx, None)?;
                for mut p in projects {
                    let id = p["id"].as_str().unwrap();
                    if saved_work.contains(id) {
                        p["name_collisions"] = json!(
                            warnings
                                .as_array()
                                .unwrap()
                                .iter()
                                .filter(|w| w["project_id"] == p["id"])
                                .collect::<Vec<_>>()
                        );
                        listed_projects.push(p);
                    }
                }
                let mut query = tx.prepare("SELECT DISTINCT j.value FROM issues i,json_each(i.labels) j WHERE i.project_id=?1 AND i.deleted_at IS NULL ORDER BY j.value")?;
                let labels = query
                    .query_map([&project.id], |r| r.get::<_, String>(0))?
                    .collect::<rusqlite::Result<Vec<_>>>()?;
                let mut query = tx.prepare("SELECT DISTINCT assignee FROM issues WHERE project_id=?1 AND assignee IS NOT NULL AND deleted_at IS NULL ORDER BY assignee")?;
                let assignees = query
                    .query_map([&project.id], |r| r.get::<_, String>(0))?
                    .collect::<rusqlite::Result<Vec<_>>>()?;
                json!({"ok":true,"project":project,"projects":listed_projects,"project_warnings":warnings,"labels":labels,"assignees":assignees})
            }
            Operation::HideProject | Operation::RestoreProject => {
                let changed = if matches!(r.operation, Operation::HideProject) {
                    tx.execute(
                        "UPDATE projects SET hidden_at=?2 WHERE id=?1 AND hidden_at IS NULL",
                        params![project.id, now],
                    )?
                } else {
                    tx.execute(
                        "UPDATE projects SET hidden_at=NULL WHERE id=?1 AND hidden_at IS NOT NULL",
                        [&project.id],
                    )?
                };
                let hidden_at: Option<i64> = tx.query_row(
                    "SELECT hidden_at FROM projects WHERE id=?1",
                    [&project.id],
                    |r| r.get(0),
                )?;
                json!({"ok":true,"project":project,"changed":changed>0,"hidden_at":hidden_at})
            }
            Operation::Whoami => json!({"ok":true,"project":project,"agent":actor}),
            Operation::List {
                compact,
                state,
                mine,
                unassigned,
                assignee,
                labels,
                search,
                limit,
                offset,
                all,
            } => {
                let owner = if *mine {
                    actor.map(|a| a.id.as_str())
                } else {
                    assignee.as_deref()
                };
                let archived_matches =
                    super::archive::search_bodies(&tx, &project.id, state, search.as_deref())?;
                let mut found = tx.query_collect::<_, _, rusqlite::Error>(
                    &list_query_projection(search.is_some(), owner, *unassigned, *compact),
                    params![
                        project.id,
                        state,
                        owner,
                        unassigned,
                        search,
                        serde_json::to_string(labels)?,
                        if *all { -1_i64 } else { i64::from(*limit) + 1 },
                        if *all { 0 } else { *offset },
                        serde_json::to_string(&archived_matches)?
                    ],
                    |row| {
                        let value = if *compact {
                            compact::row(row)?
                        } else {
                            serde_json::to_value(row_issue(row)?)
                                .map_err(|e| rusqlite::Error::ToSqlConversionFailure(Box::new(e)))?
                        };
                        Ok((value, row.get::<_, i64>("comment_count")?))
                    },
                )?;
                let more = !*all && found.len() > *limit as usize;
                if !*all {
                    found.truncate(*limit as usize);
                }
                let mut items = Vec::new();
                for (issue, comment_count) in found {
                    let mut value = issue;
                    value.as_object_mut().unwrap().remove("body");
                    value["comment_count"] = json!(comment_count);
                    items.push(value);
                }
                let order_version: i64 = tx.query_row(
                    "SELECT issue_order_version FROM projects WHERE id=?1",
                    [&project.id],
                    |r| r.get(0),
                )?;
                let mut result = json!({"ok":true,"project":project,"order_version":order_version,"issues":items,"next_offset":if more { Some(u64::from(*offset) + u64::from(*limit)) } else { None }});
                if *compact {
                    compact::enrich(&tx, &project.id, result["issues"].as_array_mut().unwrap())?;
                    compact::metadata(&tx, &mut result)?;
                    tx.commit()?;
                    return Ok(result);
                }
                result
            }
            Operation::Move {
                number,
                before,
                after,
                if_order_version,
            } => {
                let order_version: i64 = tx.query_row(
                    "SELECT issue_order_version FROM projects WHERE id=?1",
                    [&project.id],
                    |r| r.get(0),
                )?;
                if if_order_version.is_some_and(|v| v != order_version) {
                    return Err(Error::conflict(
                        "Issue order changed. Refresh the list and try again.",
                    ));
                }
                let issue = get_issue(&tx, &project.id, *number, true)?;
                let old = issue.sort_order;
                let target = if let Some(anchor) = before {
                    let anchor = get_issue(&tx, &project.id, *anchor, true)?.sort_order;
                    anchor - i64::from(anchor > old)
                } else if let Some(anchor) = after {
                    let anchor = get_issue(&tx, &project.id, *anchor, true)?.sort_order;
                    anchor + i64::from(anchor < old)
                } else {
                    tx.query_row(
                        "SELECT max(sort_order) FROM issues WHERE project_id=?1",
                        [&project.id],
                        |r| r.get(0),
                    )?
                };
                let changed = old != target;
                if changed {
                    ordering::rotate(&tx, &project.id, *number, old, target)?;
                    tx.execute("UPDATE issues SET updated_at=?3,version=version+1 WHERE project_id=?1 AND number=?2",params![project.id,number,now])?;
                    tx.execute(
                        "UPDATE projects SET issue_order_version=issue_order_version+1 WHERE id=?1",
                        [&project.id],
                    )?;
                    event(
                        &tx,
                        &project.id,
                        *number,
                        &actor.unwrap().id,
                        "reordered",
                        now,
                        &json!({"before":before,"after":after,"from":old,"to":target}),
                    )?;
                }
                json!({"ok":true,"project":project,"issue":get_issue(&tx,&project.id,*number,true)?,"changed":changed,"order_version":order_version+i64::from(changed)})
            }
            Operation::Status {
                number,
                level,
                comment,
            } => status::update(&tx, &project, actor.unwrap(), *number, *level, comment, now)?,
            Operation::StatusHistory {
                number,
                limit,
                offset,
                before,
            } => status::history(&tx, &project, *number, *limit, *offset, *before)?,
            Operation::StatusView { number } => status::current(&tx, &project, *number)?,
            Operation::Allocation { number, machine } => {
                get_issue(&tx, &project.id, *number, true)?;
                identifier(machine, "machine ID", 256)?;
                json!({"ok":true,"project":project,"allocation":super::fleet::allocation(&tx,&project.id,*number,Some(machine))?})
            }
            Operation::ReleaseAllocation {
                number,
                expected_machine,
                if_version,
            } => release_allocation(
                &tx,
                &project,
                actor.unwrap(),
                *number,
                expected_machine,
                *if_version,
                now,
            )?,
            Operation::HoldAttempt {
                number, if_version, ..
            } => attempts::hold(
                &tx,
                &project,
                actor.unwrap(),
                *number,
                *if_version,
                attempt_hold.as_ref().unwrap(),
                now,
            )?,
            Operation::InspectAttempt { number } => attempts::inspect(&tx, &project, *number)?,
            Operation::ReconcileAttempt {
                number,
                if_version,
                outcome,
                ..
            } => attempts::reconcile(
                &tx,
                &project,
                actor.unwrap(),
                *number,
                *if_version,
                attempt_reconcile.as_ref().unwrap(),
                outcome,
                now,
            )?,
            Operation::ViewCompact {
                number,
                limit,
                offset,
            } => compact_detail::read(&tx, &project, *number, *limit, *offset, actor)?,
            Operation::View { number } => {
                // Forwarded reads retain the initiating actor. Actorless internal
                // reads continue to inspect from this store's native machine.
                let caller = actor.map(|actor| actor.machine.as_str());
                let issue = get_issue(&tx, &project.id, *number, true)?;
                if issue.deleted_at.is_some()
                    && let Some(destination) = transfer::destination(&tx, &project.id, *number)?
                {
                    tx.commit()?;
                    return Ok(
                        json!({"ok":true,"project":project,"issue":issue,"moved_to":destination}),
                    );
                }
                let mut page = comment_page(
                    &tx,
                    &project,
                    *number,
                    20,
                    0,
                    super::CommentSort::Newest,
                    serde_json::to_vec(&issue)?.len(),
                )?;
                page["comments"].as_array_mut().unwrap().reverse();
                let assignee: Option<Actor> = if let Some(id) = &issue.assignee {
                    let raw: String =
                        tx.query_row("SELECT metadata FROM agents WHERE id=?1", [id], |r| {
                            r.get(0)
                        })?;
                    Some(serde_json::from_str(&raw)?)
                } else {
                    None
                };
                json!({"ok":true,"project":project,"issue":issue,"allocation":super::fleet::allocation(&tx,&project.id,*number,caller)?,"ready_guard":ready::snapshot(&tx,&project.id,&issue)?,"comments":page["comments"],"comment_count":page["comment_count"],"more_comments":!page["next_offset"].is_null(),"next_comment_offset":page["next_offset"],"assignee_agent":assignee,"code_reviews":super::code_reviews::issue_links(&tx,&project.id,*number)?,"artifacts":artifacts::links(&tx,&project,Some(*number))?["artifacts"]})
            }
            Operation::Comments {
                number,
                limit,
                offset,
                sort,
            } => {
                get_issue(&tx, &project.id, *number, true)?;
                comment_page(&tx, &project, *number, *limit, *offset, *sort, 0)?
            }
            Operation::Timeline {
                number,
                limit,
                before,
            } => timeline::page(&tx, &project, *number, *limit, *before)?,
            Operation::History {
                number,
                limit,
                offset,
            } => {
                get_issue(&tx, &project.id, *number, true)?;
                let cold = super::archive::history_connection(&tx, &project.id, *number)?;
                let history = cold.as_ref().unwrap_or(&tx);
                let mut stmt = history.prepare("SELECT id,actor,action,created_at,data FROM events WHERE project_id=?1 AND issue_number=?2 ORDER BY id LIMIT ?3 OFFSET ?4")?;
                let rows = stmt
                    .query_map(params![project.id, number, limit + 1, offset], |row| {
                        let data: String = row.get(4)?;
                        Ok((
                            row.get::<_, i64>(0)?,
                            row.get::<_, String>(1)?,
                            row.get::<_, String>(2)?,
                            row.get::<_, i64>(3)?,
                            data,
                        ))
                    })?
                    .collect::<rusqlite::Result<Vec<_>>>()?;
                let mut more = rows.len() > *limit as usize;
                let mut events = Vec::new();
                let mut bytes = 0;
                for (id, actor, action, at, data) in rows.into_iter().take(*limit as usize) {
                    let event = json!({"id":id,"actor":actor,"action":action,"created_at":at,"data":serde_json::from_str::<Value>(&data)?});
                    bytes += serde_json::to_vec(&event)?.len();
                    if bytes > PAGE_BYTES && !events.is_empty() {
                        more = true;
                        break;
                    }
                    events.push(event);
                }
                json!({"ok":true,"project":project,"events":events,"next_offset":if more { Some(u64::from(*offset) + events.len() as u64) } else { None }})
            }
            Operation::Subtasks { .. }
            | Operation::CreateSubtask { .. }
            | Operation::AddSubtask { .. }
            | Operation::RemoveSubtask { .. } => {
                subtasks::execute(&tx, &project, &r.operation, actor, now)?
            }
            Operation::Transfer {
                number,
                destination,
                if_version,
            } => transfer::execute(
                &tx,
                &project,
                actor.unwrap(),
                *number,
                destination,
                *if_version,
                now,
            )?,
            Operation::Create {
                force,
                draft,
                labels,
                then_titles,
                at_top,
                ..
            } => {
                let issue = create_issue(&tx, &project, actor.unwrap(), &r.operation, now)?;
                for upload in &issue_uploads {
                    crate::attachments::insert_upload(
                        &tx,
                        &project,
                        &crate::attachments::Target {
                            kind: crate::attachments::Kind::Issue,
                            id: issue.number.to_string(),
                        },
                        upload,
                        &actor.unwrap().id,
                        now,
                    )?;
                }
                let mut created_chain = vec![serde_json::to_value(&issue)?];
                let mut prev_number = issue.number;
                for next_title in then_titles {
                    let next_op = Operation::Create {
                        force: *force,
                        attachments: Vec::new(),
                        draft: *draft,
                        title: next_title.clone(),
                        body: String::new(),
                        labels: labels.clone(),
                        at_top: false,
                        blockers: vec![prev_number],
                        then_titles: Vec::new(),
                    };
                    let next_issue = create_issue(&tx, &project, actor.unwrap(), &next_op, now)?;
                    prev_number = next_issue.number;
                    created_chain.push(serde_json::to_value(&next_issue)?);
                }
                let mut out = json!({"ok":true,"project":project,"issue":issue,"changed":true,"placement":if *at_top { "top" } else { "bottom" }});
                if !then_titles.is_empty() {
                    out["created_chain"] = json!(created_chain);
                }
                out
            }
            operation => mutate(&tx, &project, actor.unwrap(), operation, now)?,
        };
        if let Some(before) = config_before {
            let after =
                super::project_config::snapshot(&registry::project_settings(&tx, &project)?);
            result["revision"] = super::project_config::record(
                &tx,
                &project,
                actor.unwrap(),
                &r.operation,
                &before,
                &after,
                now,
            )?
            .into();
            result["changed"] = json!(before != after);
        }
        let response_project = if matches!(r.operation, Operation::Transfer { .. }) {
            serde_json::from_value::<Project>(result["project"].clone())?
        } else {
            project.clone()
        };
        if matches!(
            r.operation,
            Operation::Create { .. }
                | Operation::CreateSubtask { .. }
                | Operation::AddSubtask { .. }
                | Operation::RemoveSubtask { .. }
                | Operation::Move { .. }
                | Operation::Unassign { .. }
                | Operation::Batch {
                    matching: Some(_),
                    ..
                }
                | Operation::Block { .. }
                | Operation::SetBlockers { .. }
                | Operation::Ready { .. }
                | Operation::ConfigureProject { .. }
                | Operation::Close { .. }
                | Operation::Reopen { .. }
                | Operation::Rework { .. }
                | Operation::Delete { .. }
                | Operation::Restore { .. }
                | Operation::Transfer { .. }
                | Operation::Edit { draft: Some(_), .. }
                | Operation::Undraft { .. }
        ) || (write && matches!(r.operation, Operation::ProjectConfig { .. }))
            || matches!(&r.operation, Operation::Assign { target, .. } if target == "unassigned")
        {
            let reconcile = if matches!(
                r.operation,
                Operation::CreateSubtask { .. }
                    | Operation::AddSubtask { .. }
                    | Operation::RemoveSubtask { .. }
            ) {
                super::blockers::reconcile_subtasks
            } else if matches!(
                r.operation,
                Operation::Reopen { .. }
                    | Operation::Rework { .. }
                    | Operation::ConfigureProject { .. }
                    | Operation::ProjectConfig { .. }
            ) && result["changed"] != false
            {
                super::blockers::reconcile_rework
            } else {
                super::blockers::reconcile
            };
            reconcile(&tx, &response_project.id, actor.map(|a| a.id.as_str()), now)?;
            for key in ["issue", "parent_issue", "child_issue"] {
                if let Some(number) = result[key]["number"].as_i64() {
                    result[key] =
                        serde_json::to_value(get_issue(&tx, &response_project.id, number, true)?)?;
                }
            }
            if let Some(chain) = result["created_chain"].as_array_mut() {
                for item in chain {
                    if let Some(number) = item["number"].as_i64() {
                        *item = serde_json::to_value(get_issue(
                            &tx,
                            &response_project.id,
                            number,
                            true,
                        )?)?;
                    }
                }
            }
        }
        let project_settings = registry::project_settings(&tx, &response_project)?;
        if matches!(r.operation, Operation::List { .. }) {
            result["saved_filters"] = json!(super::saved_filters::list(&tx, &response_project.id)?);
        }
        // Worker previews may disable PR delivery for artifact-only tasks.
        result
            .as_object_mut()
            .unwrap()
            .entry("prs_enabled")
            .or_insert_with(|| project_settings["prs_enabled"].clone());
        result["drafts_enabled"] = project_settings["drafts_enabled"].clone();
        result["code_reviews_enabled"] = project_settings["code_reviews_enabled"].clone();
        if project_settings["code_reviews_enabled"] == true
            && matches!(
                r.operation,
                Operation::List { .. }
                    | Operation::View { .. }
                    | Operation::RefreshGithub { .. }
                    | Operation::MergedPullRequests { .. }
            )
        {
            result["pending_reviews"] =
                super::code_reviews::pending_links(&tx, &response_project.id)?;
        }
        result["artifacts_enabled"] = project_settings["artifacts_enabled"].clone();
        result["has_shelf"] = json!(tx.query_row(
            "SELECT EXISTS(SELECT 1 FROM commit_shelf WHERE project_id=?1)",
            [&response_project.id],
            |r| r.get::<_, bool>(0),
        )?);
        result["paused"] = project_settings["paused"].clone();
        result["pause_reason"] = project_settings["pause_reason"].clone();
        let settings = super::global_settings::read(&tx)?;
        result["boss"] =
            json!({"id":"human:boss","name":settings["boss_name"],"version":settings["version"]});
        if let Some(issue) = result.get_mut("issue")
            && let Some(number) = issue["number"].as_i64()
        {
            if !matches!(r.operation, Operation::ViewCompact { .. }) {
                issue["pull_requests"] =
                    json!(registry::pull_requests(&tx, &response_project.id, number)?);
                issue["commits"] = json!(super::commits::list(&tx, &response_project.id, number)?);
            }
            if issue["assignee"] == "human:boss" {
                issue["assignee_name"] = settings["boss_name"].clone();
            }
        }
        if let Some(issues) = result["issues"].as_array_mut() {
            let numbers: Vec<_> = issues
                .iter()
                .filter_map(|issue| issue["number"].as_i64())
                .collect();
            let mut commits_by_issue = super::commits::list_for_issues(&tx, &project.id, &numbers)?;
            let mut prs_by_issue = registry::pull_requests_for_issues(&tx, &project.id, &numbers)?;
            for issue in issues {
                if let Some(number) = issue["number"].as_i64() {
                    issue["pull_requests"] =
                        json!(prs_by_issue.remove(&number).unwrap_or_default());
                    issue["commits"] = json!(commits_by_issue.remove(&number).unwrap_or_default());
                    if issue["assignee"] == "human:boss" {
                        issue["assignee_name"] = settings["boss_name"].clone();
                    }
                }
            }
        }
        if !matches!(
            r.operation,
            Operation::Attachment { .. }
                | Operation::Shelf { .. }
                | Operation::CommitReview { .. }
                | Operation::Artifact { .. }
                | Operation::Batch { .. }
                | Operation::Comments { .. }
                | Operation::Timeline { .. }
        ) {
            subtasks::enrich(&tx, &response_project.id, &mut result)?;
        }
        super::blockers::enrich(&tx, &response_project.id, &mut result)?;
        assignments::enrich_result(&tx, &response_project.id, &mut result, actor)?;
        actor_labels::enrich(&tx, &mut result)?;
        if let Some(issue) = result.get_mut("issue") {
            attempts::enrich(&tx, &response_project.id, issue)?;
            if tx.query_row("SELECT role='peer' FROM fleet_meta WHERE id=1", [], |r| {
                r.get::<_, bool>(0)
            })? {
                issue["attempts"]=json!(tx.query_collect("WITH attempts AS (
                    SELECT id,machine,state,started_at,finished_at,summary,actor_id FROM worker_runs WHERE project_id=?1 AND issue_number=?2
                    UNION ALL SELECT id,machine,state,started_at,finished_at,summary,json_extract(payload,'$.actor_id') FROM distributed_attempts d WHERE project_id=?1 AND issue_number=?2 AND NOT EXISTS(SELECT 1 FROM worker_runs w WHERE w.id=d.id))
                    SELECT t.id,t.machine,t.state,t.started_at,t.finished_at,t.summary,coalesce(json_extract(a.metadata,'$.host'),t.machine),count(*) OVER() FROM attempts t LEFT JOIN agents a ON a.id=t.actor_id ORDER BY t.started_at DESC,t.id DESC LIMIT 50",params![response_project.id,issue["number"].as_i64()],|row|Ok::<_,rusqlite::Error>(json!({"id":row.get::<_,String>(0)?,"machine":row.get::<_,String>(1)?,"state":row.get::<_,String>(2)?,"started_at":row.get::<_,i64>(3)?,"finished_at":row.get::<_,Option<i64>>(4)?,"summary":row.get::<_,String>(5)?,"host":row.get::<_,String>(6)?,"total":row.get::<_,i64>(7)?})))?);
                issue["sync_conflicts"]=json!(tx.query_collect("SELECT reason FROM distributed_rejections WHERE table_name IN ('issues','issue_blockers') AND json_extract(entity,'$.project_id')=?1 AND json_extract(entity,'$.number')=?2",params![response_project.id,issue["number"].as_i64()],|row|row.get::<_,String>(0))?);
            }
        }
        if matches!(r.operation, Operation::Claim { .. }) {
            result["instructions"] = json!(registry::claim_instructions(
                &tx,
                &project,
                &result["issue"],
                actor.unwrap()
            )?);
        }
        if write
            && (r.operation.number().is_some()
                || matches!(
                    r.operation,
                    Operation::Create { .. }
                        | Operation::Batch { .. }
                        | Operation::Attachment { .. }
                ))
            && result["changed"] == true
        {
            tx.execute(
                "UPDATE projects SET activity_at=max(activity_at,?2) WHERE id=?1",
                params![project.id, now],
            )?;
        }
        if (write || register) && result.get("project_warnings").is_none() {
            let warnings = project_names::warnings(&tx, Some(&project.id))?;
            if !warnings.as_array().unwrap().is_empty() {
                result["project_warnings"] = warnings;
            }
        }
        if matches!(
            r.operation,
            Operation::Status { .. } | Operation::Comment { .. }
        ) {
            let actor = actor.unwrap();
            let owner = result["issue"]["assignee"].as_str().map(str::to_owned);
            if owner.as_deref() != Some(&actor.id) {
                result["ownership_warning"] = json!(match owner.as_deref() {
                    Some(owner) => format!(
                        "You are not the owner; this issue is assigned to {owner}. Consider claiming it before starting work."
                    ),
                    None => "This issue is unassigned. Consider claiming it before starting work."
                        .into(),
                });
                if let Some(owner) = owner {
                    let raw: String =
                        tx.query_row("SELECT metadata FROM agents WHERE id=?1", [&owner], |r| {
                            r.get(0)
                        })?;
                    result["assignee_agent"] = serde_json::from_str::<Value>(&raw)?;
                }
            }
        }
        if let (Some(key), Some(actor)) = (&r.request_id, actor) {
            if matches!(
                r.operation,
                Operation::ConfigureWorker { .. } | Operation::ControlWorker { .. }
            ) {
                tx.execute("INSERT INTO global_settings_requests(actor,request_id,payload,response) VALUES(?1,?2,?3,?4)", params![actor.id,key,payload,serde_json::to_string(&result)?])?;
            } else {
                tx.execute("INSERT INTO requests(project_id,actor,request_id,payload,response,created_at) VALUES(?1,?2,?3,?4,?5,?6)",
                params![project.id,actor.id,key,payload,serde_json::to_string(&result)?,now])?;
                if tx.last_insert_rowid() % 50 == 0 {
                    let _ = tx.execute(
                        "DELETE FROM requests WHERE rowid <= (SELECT max(rowid) - 500 FROM requests)",
                        [],
                    );
                }
            }
        }
        tx.commit()?;
        attachment_files.new.clear();
        if let Operation::Artifact { operation } = &r.operation {
            let edited = match operation {
                crate::artifacts::Operation::Import { operation, .. } => operation.as_ref(),
                operation => operation,
            };
            if matches!(edited, crate::artifacts::Operation::Edit { .. }) {
                if let Some(id) = result["artifact"]["id"].as_str() {
                    artifact_publishing::synchronize(&self.db, &project, id, true)?;
                    result["artifact"]["publications"] = artifact_publishing::list(&self.db, &project.id, id, &result["artifact"])?;
                }
            }
        }
        if let Some(path) = attachment_files.removed.take() {
            crate::attachments::delete_file(&path)?;
        }
        if matches!(
            &r.operation,
            Operation::Artifact {
                operation: crate::artifacts::Operation::Delete { .. }
            }
        ) {
            return self.finish_replay(r, result);
        }
        if matches!(&r.operation, Operation::ControlWorker { command, .. } if command == "stop_worker" || command == "stop")
        {
            // No process inspection or termination while holding the writer lock.
            // A dead worker cannot observe its durable stop request itself.
            super::worker::recover(self, &super::identity::machine()?)?;
        }
        Ok(result)
    }

    /// Update activity only for projects already registered by explicit setup.
    /// Repeated observations use the source's event time, never polling time.
    pub fn discover_projects(&mut self, projects: &[(Project, i64)]) -> Result<()> {
        let now = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap_or_default()
            .as_millis() as i64;
        let mut observations = Vec::with_capacity(projects.len());
        for (project, activity) in projects {
            if super::identity::is_home_project(project)
                || super::identity::is_temporary_project(&project.id)
                || super::identity::is_git_metadata_project(&project.id)
            {
                continue;
            }
            identifier(&project.id, "project ID", 8192)?;
            identifier(&project.name, "project name", 1024)?;
            observations.push((project.clone(), (*activity).clamp(0, now)));
        }
        if observations.is_empty() {
            return Ok(());
        }
        let pending = {
            let snapshot = self.db.read_transaction()?;
            project_names::pending_discoveries(&snapshot, &observations)?
        };
        if pending.is_empty() {
            return Ok(());
        }
        let tx = self
            .db
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        for (project, at) in pending {
            // Another poll may have registered this name after the snapshot.
            // Resolve it under the writer; the update also rechecks activity.
            let project = project_names::canonical(&tx, project)?;
            tx.execute(
                "UPDATE projects SET activity_at=?2 WHERE id=?1 AND activity_at<?2",
                params![project.id, at],
            )?;
        }
        tx.commit()?;
        Ok(())
    }
}

fn create_issue(
    db: &Connection,
    project: &Project,
    actor: &Actor,
    operation: &Operation,
    now: i64,
) -> Result<Issue> {
    let (title, body, labels, at_top, blockers, force) = match operation {
        Operation::Create {
            force,
            title,
            body,
            labels,
            at_top,
            blockers,
            ..
        }
        | Operation::CreateSubtask {
            force,
            title,
            body,
            labels,
            at_top,
            blockers,
            ..
        } => (title, body, labels, at_top, blockers, force),
        _ => unreachable!(),
    };
    super::project_pause::check_create(db, project, actor, *force)?;
    let (title, body) = title_content::split(title, body)?;
    let draft = matches!(operation, Operation::Create { draft: true, .. });
    if draft {
        super::drafts::drafts_allowed(db, project)?;
    }
    let any_unfinished = super::blockers::validate_new_links(db, &project.id, blockers)?;
    let initial_state = if !draft && any_unfinished {
        "blocked"
    } else {
        "open"
    };
    let number: i64 = db.query_row(
        "SELECT next_number FROM projects WHERE id=?1",
        [&project.id],
        |r| r.get(0),
    )?;
    super::fleet::check_create(db, &project.id, number)?;
    db.execute(
        "UPDATE projects SET next_number=next_number+1 WHERE id=?1",
        [&project.id],
    )?;
    let labels: BTreeSet<_> = labels.iter().collect();
    let sort_order: i64 = db.query_row(
        "SELECT CASE WHEN ?2 THEN coalesce(min(sort_order),1)-1 ELSE coalesce(max(sort_order),0)+1 END FROM issues WHERE project_id=?1",
        params![project.id,at_top],
        |r| r.get(0),
    )?;
    db.execute("INSERT INTO issues(project_id,number,title,body,state,created_by,created_at,updated_at,version,labels,sort_order,draft,origin,blockers) VALUES(?1,?2,?3,?4,?5,?6,?7,?7,1,?8,?9,?10,?11,?12)",
        params![project.id,number,title,body,initial_state,actor.id,now,serde_json::to_string(&labels)?,sort_order,draft,provenance::capture(db,actor,now)?,serde_json::to_string(blockers)?])?;
    if initial_state == "open" && !draft {
        db.execute("INSERT OR IGNORE INTO fleet_allocations(project_id,issue_number,node) SELECT ?1,?2,node FROM fleet_meta WHERE id=1 AND role='agent'", params![project.id,number])?;
    }
    db.execute(
        "UPDATE projects SET issue_order_version=issue_order_version+1 WHERE id=?1",
        [&project.id],
    )?;
    let issue = get_issue(db, &project.id, number, false)?;
    event(
        db,
        &project.id,
        number,
        &actor.id,
        "created",
        now,
        &json!({"issue":issue,"placement":if *at_top { "top" } else { "bottom" },"sort_order":sort_order}),
    )?;
    Ok(issue)
}

/// Executed in the store's immediate transaction; the confirmed reservation and
/// issue revision must both still match before opening pickup to another device.
fn release_allocation(
    db: &Connection,
    project: &Project,
    actor: &Actor,
    number: i64,
    expected_machine: &str,
    version: i64,
    now: i64,
) -> Result<Value> {
    let supervisor: bool = db.query_row(
        "SELECT role='controller' FROM fleet_meta WHERE id=1",
        [],
        |r| r.get(0),
    )?;
    if !supervisor {
        return Err(Error::conflict(
            "Release fleet reservations on the supervisor; a replica cannot release them",
        ));
    }
    let issue = get_issue(db, &project.id, number, false)?;
    if issue.version != version {
        return Err(Error::conflict(
            "Issue changed; refresh before releasing its reservation",
        ));
    }
    let active: bool = db.query_row("SELECT EXISTS(SELECT 1 FROM worker_runs WHERE project_id=?1 AND issue_number=?2 AND finished_at IS NULL)", params![project.id, number], |r| r.get(0))?;
    if issue.assignee.is_some() || active {
        return Err(Error::conflict(
            "Stop the active worker attempt and unassign the issue before releasing its reservation",
        ));
    }
    let changed = db.execute(
        "DELETE FROM fleet_allocations WHERE project_id=?1 AND issue_number=?2 AND node=?3",
        params![project.id, number, expected_machine],
    )?;
    if changed == 0 {
        return Err(Error::conflict(
            "Fleet reservation changed; refresh before releasing it",
        ));
    }
    db.execute("UPDATE issues SET version=version+1,updated_at=max(updated_at,?3) WHERE project_id=?1 AND number=?2", params![project.id, number, now])?;
    event(
        db,
        &project.id,
        number,
        &actor.id,
        "allocation_released",
        now,
        &json!({"machine":expected_machine}),
    )?;
    Ok(
        json!({"ok":true,"project":project,"changed":true,"issue":get_issue(db,&project.id,number,false)?,"allocation":super::fleet::allocation(db,&project.id,number,None)?}),
    )
}

pub(super) fn event(
    db: &Connection,
    project: &str,
    number: i64,
    actor: &str,
    action: &str,
    now: i64,
    data: &Value,
) -> Result<()> {
    let mut data = data.clone();
    let model: Option<String> = if ["codex:", "claude:", "worker:", "agent:"]
        .iter()
        .any(|prefix| actor.starts_with(prefix))
    {
        db.query_row(
            "SELECT json_extract(metadata,'$.model') FROM agents WHERE id=?1",
            [actor],
            |row| row.get(0),
        )
        .optional()?
        .flatten()
    } else {
        None
    };
    if let Some(model) = model {
        data["actor_model"] = json!(model);
    }
    db.execute("INSERT INTO events(project_id,issue_number,actor,action,created_at,data) VALUES(?1,?2,?3,?4,?5,?6)",
        params![project,number,actor,action,now,serde_json::to_string(&data)?])?;
    Ok(())
}
fn ownership(issue: &Issue, actor: &Actor, force: bool) -> Result<()> {
    if !force
        && issue
            .assignee
            .as_ref()
            .is_some_and(|id| id != &actor.id && id != "watcher:github")
    {
        return Err(Error::conflict(format!(
            "Issue #{} is claimed by {}; use --force for an intentional takeover or removal",
            issue.number,
            issue.assignee.as_deref().unwrap()
        )));
    }
    Ok(())
}
fn comment(
    db: &Connection,
    project: &str,
    number: i64,
    actor: &Actor,
    body: &str,
    now: i64,
) -> Result<i64> {
    db.execute("INSERT INTO comments(project_id,issue_number,author,body,created_at) VALUES(?1,?2,?3,?4,?5)", params![project,number,actor.id,body,now])?;
    let id = db.last_insert_rowid();
    event(
        db,
        project,
        number,
        &actor.id,
        "commented",
        now,
        &json!({"comment_id":id,"body":body}),
    )?;
    Ok(id)
}
fn mutate(
    db: &Connection,
    project: &Project,
    actor: &Actor,
    operation: &Operation,
    now: i64,
) -> Result<Value> {
    let number = operation.number().unwrap();
    let mut issue = get_issue(
        db,
        &project.id,
        number,
        matches!(
            operation,
            Operation::Delete { .. } | Operation::Restore { .. }
        ),
    )?;
    if issue.deleted_at.is_some() && transfer::destination(db, &project.id, number)?.is_some() {
        return Err(Error::conflict(
            "This issue moved to another project; open its destination to make changes",
        ));
    }
    // Claims and handoffs retain their dedicated registry/ownership checks.
    // Append-only comments do not require an issue allocation during replay.
    if matches!(
        operation,
        Operation::Edit { .. }
            | Operation::SetYolo { .. }
            | Operation::Undraft { .. }
            | Operation::Close { .. }
            | Operation::Block { .. }
            | Operation::SetBlockers { .. }
            | Operation::Reopen { .. }
            | Operation::Delete { .. }
            | Operation::Restore { .. }
    ) {
        super::fleet::check_mutation(db, &project.id, number)?;
    }
    if matches!(
        operation,
        Operation::Claim { .. }
            | Operation::Ready { .. }
            | Operation::FinishPlan { .. }
            | Operation::Close { .. }
            | Operation::Reopen { .. }
            | Operation::Delete { .. }
    ) {
        attempts::guard(db, &project.id, number)?;
    }
    let before = serde_json::to_value(&issue)?;
    let mut action = "";
    let mut data = json!({});
    let mut comment_id = None;
    let mut preserved_version = false;
    match operation {
        Operation::Assign {
            target,
            if_version,
            reviewed_evidence,
            ..
        } => {
            // A retained process protects pickup independently of its agent’s claim.
            let releases_own_claim = target == "unassigned"
                && actor.id != "human:boss"
                && issue.assignee.as_deref() == Some(actor.id.as_str())
                && issue
                    .attempt_hold
                    .as_ref()
                    .is_some_and(|hold| hold["owner"] == actor.id);
            if !releases_own_claim {
                attempts::guard(db, &project.id, number)?;
            }
            data = assignments::assign(
                db,
                project,
                actor,
                &mut issue,
                target,
                *if_version,
                reviewed_evidence.as_deref(),
                now,
            )?;
            action = "assigned";
        }
        Operation::SetYolo {
            enabled,
            if_version,
            ..
        } => {
            if *if_version != issue.version {
                return Err(Error::conflict(format!(
                    "Issue changed; current version is {}. Refresh and retry.",
                    issue.version
                )));
            }
            let was_enabled = issue.labels.iter().any(|label| label == "yolo");
            if was_enabled != *enabled {
                issue.labels.retain(|label| label != "yolo");
                if *enabled {
                    issue.labels.push("yolo".into());
                }
                issue.labels.sort();
                labels(&issue.labels)?;
                action = "edited";
                data = json!({"before":{"labels":before["labels"]},"after":{"labels":issue.labels},"yolo":enabled});
            }
        }
        Operation::Edit {
            draft,
            title,
            body,
            add_labels,
            remove_labels,
            if_version,
            ..
        } => {
            if if_version.is_some_and(|v| v != issue.version) {
                return Err(Error::conflict(format!(
                    "Issue changed; current version is {}",
                    issue.version
                )));
            }
            if let Some(draft) = draft {
                if *draft && (!issue.draft || issue.state == "blocked") {
                    super::drafts::can_draft(
                        db,
                        project,
                        number,
                        &issue.state,
                        issue.assignee.as_deref(),
                    )?;
                    // Pause pickup in the same transaction that clears the block.
                    // Dependency links remain; marking ready reconciles them again.
                    if issue.state == "blocked" {
                        db.execute("UPDATE worker_runs SET retry_allowed=1 WHERE project_id=?1 AND issue_number=?2 AND finished_at IS NOT NULL", params![project.id,number])?;
                    }
                    issue.state = "open".into();
                    issue.manual_blocked = false;
                }
                issue.draft = *draft;
            }
            if let Some(body) = body {
                issue.body = body.clone();
            }
            if let Some(title) = title {
                let (title, body) = title_content::split(title, &issue.body)?;
                issue.title = title.to_owned();
                issue.body = body.into_owned();
            }
            let mut values: BTreeSet<_> = issue.labels.iter().cloned().collect();
            values.extend(add_labels.iter().cloned());
            for value in remove_labels {
                values.remove(value);
            }
            issue.labels = values.into_iter().collect();
            labels(&issue.labels)?;
            if serde_json::to_value(&issue)? != before {
                action = "edited";
                data = json!({"before":{"title":before["title"],"body":before["body"],"labels":before["labels"],"state":before["state"],"draft":before["draft"]},"after":{"title":issue.title,"body":issue.body,"labels":issue.labels,"state":issue.state,"draft":issue.draft}});
            }
        }
        Operation::Undraft { if_version, .. } => {
            if if_version.is_some_and(|version| version != issue.version) {
                return Err(Error::conflict(format!(
                    "Issue changed; current version is {}. Refresh and retry.",
                    issue.version
                )));
            }
            if issue.draft {
                issue.draft = false;
                action = "undrafted";
            }
        }
        Operation::Ready { .. } => {
            if let Some(handoff) = ready::handoff(db, project, &mut issue, actor, operation, now)? {
                action = "ready";
                data = handoff;
            }
        }
        Operation::FinishPlan { guard, .. } => {
            data =
                ready::finish_plan(db, project, &mut issue, actor, guard.as_ref().unwrap(), now)?;
            action = "claimed";
        }
        Operation::Claim { force, .. } | Operation::AssignBoss { force, .. } => {
            if issue.draft {
                return Err(Error::conflict("Undraft the issue before claiming it"));
            }
            registry::claim_lock(db, project, number, actor, *force)?;
            if !matches!(issue.state.as_str(), "open" | "ready") {
                return Err(Error::conflict("Reopen the issue before claiming it"));
            }
            if issue.assignee.is_none()
                && super::blockers::has_dependencies(db, &project.id, number)?
            {
                return Err(Error::conflict(
                    "This issue is blocked by unfinished issues. Complete earlier subtasks and other dependencies before claiming it.",
                ));
            }
            let target = if matches!(operation, Operation::AssignBoss { .. }) {
                "human:boss"
            } else {
                &actor.id
            };
            if issue.assignee.as_deref() != Some(target) {
                ownership(&issue, actor, *force)?;
            }
            if matches!(operation, Operation::Claim { .. }) {
                super::fleet::reserve_manual_claim(db, &project.id, number, &actor.machine)?;
            }
            if target == "human:boss" {
                ready::register_boss(db, actor, now)?;
                assignments::clear(db, &project.id, number)?;
            }
            if issue.assignee.as_deref() != Some(target) {
                action = "claimed";
                data = json!({"previous_assignee":issue.assignee,"assignee":target,"forced":force});
                issue.assignee = Some(target.into());
                // A repeated claim by the same thread cannot acknowledge a later watcher event.
                if matches!(operation, Operation::Claim { .. }) {
                    assignments::acknowledge_claim(db, &project.id, number, actor)?;
                }
            }
        }
        Operation::Unassign { force: false, .. }
            if issue.assignee.as_deref() == Some("human:boss") =>
        {
            // Older RPC callers get the same explicit Boss release as the CLI,
            // including protection for surviving attempts and running workers.
            attempts::guard(db, &project.id, number)?;
            let version = issue.version;
            data = assignments::assign(
                db,
                project,
                actor,
                &mut issue,
                "unassigned",
                version,
                None,
                now,
            )?;
            data["forced"] = json!(false);
            action = "unassigned";
        }
        Operation::Unassign { force, .. } => {
            ownership(&issue, actor, *force)?;
            assignments::clear(db, &project.id, number)?;
            if issue.assignee.is_some() {
                action = "unassigned";
                data = json!({"previous_assignee":issue.assignee,"forced":force});
                issue.assignee = None;
            }
        }
        Operation::Comment { body, .. } => {
            preserved_version = Store::preserve_requirements_handoff(
                db,
                &project.id,
                number,
                Some(&actor.id),
                now,
            )?;
            comment_id = Some(comment(db, &project.id, number, actor, body, now)?);
        }
        Operation::ResolveComment {
            comment_id: id,
            resolved,
            ..
        } => {
            let exists: bool = db.query_row("SELECT EXISTS(SELECT 1 FROM comments WHERE project_id=?1 AND issue_number=?2 AND id=?3)", params![project.id,number,id], |row| row.get(0))?;
            if !exists {
                return Err(Error::new("not_found", "Comment not found on this issue"));
            }
            let previous: Option<String> = db.query_row("SELECT action FROM events WHERE project_id=?1 AND issue_number=?2 AND action IN ('comment_resolved','comment_unresolved') AND json_extract(data,'$.comment_id')=?3 ORDER BY created_at DESC,id DESC LIMIT 1", params![project.id,number,id], |row| row.get(0)).optional()?;
            if (previous.as_deref() == Some("comment_resolved")) != *resolved {
                action = if *resolved {
                    "comment_resolved"
                } else {
                    "comment_unresolved"
                };
                // A comment can originate on a different fleet machine than this
                // event. Preserve that identity when the offline journal replays.
                let reference: Option<(String,i64)> = db.query_row("SELECT origin,origin_id FROM fleet_row_ids WHERE table_name='comments' AND local_id=?1 ORDER BY rowid LIMIT 1", [id], |row| Ok((row.get(0)?,row.get(1)?))).optional()?;
                let (origin, origin_id) = match reference {
                    Some(reference) => reference,
                    None => (
                        db.query_row("SELECT node FROM fleet_meta WHERE id=1", [], |row| {
                            row.get::<_, String>(0)
                        })?,
                        *id,
                    ),
                };
                data =
                    json!({"comment_id":id,"comment_origin":origin,"comment_origin_id":origin_id});
            }
        }
        Operation::Close {
            comment: text,
            force,
            guard,
            ..
        } => {
            if let Some(guard) = guard {
                ready::guard_close(db, project, &issue, actor, guard)?;
            } else {
                ownership(&issue, actor, *force)?;
            }
            if issue.state == "closed" && text.is_some() {
                return Err(Error::conflict(
                    "Issue is already closed; use comment to add further findings",
                ));
            }
            if issue.state != "closed" {
                if let Some(body) = text {
                    comment_id = Some(comment(db, &project.id, number, actor, body, now)?);
                }
                action = "closed";
                data = json!({"previous_assignee":issue.assignee,"forced":force});
                issue.state = "closed".into();
                issue.assignee = None;
                issue.closed_by = Some(actor.id.clone());
                issue.closed_at = Some(now);
            }
        }
        Operation::SetBlockers {
            blockers,
            if_version,
            force,
            ..
        } => {
            ownership(&issue, actor, *force)?;
            if if_version.is_some_and(|v| v != issue.version) {
                return Err(Error::conflict(
                    "Issue changed. Refresh before changing its blockers.",
                ));
            }
            super::blockers::validate_links(db, &project.id, number, blockers)?;
            if issue.blocker_numbers != *blockers {
                action = "blockers_changed";
                data = json!({"previous_blockers":issue.blocker_numbers,"blockers":blockers});
                issue.blocker_numbers = blockers.clone();
                // Linking a manual block gives it a concrete resolution condition.
                if !blockers.is_empty() {
                    issue.manual_blocked = false;
                }
            }
        }
        Operation::Block {
            comment: text,
            force,
            blockers,
            ..
        } => {
            ownership(&issue, actor, *force)?;
            if issue.state == "closed" {
                return Err(Error::conflict(
                    "Reopen the closed issue before blocking it",
                ));
            }
            if let Some(links) = blockers {
                if links.is_empty() {
                    return Err(Error::invalid("Use blocked-by to remove blocker links"));
                }
                super::blockers::validate_links(db, &project.id, number, links)?;
            }
            if issue.state == "blocked" && text.is_some() && blockers.is_none() {
                return Err(Error::conflict(
                    "Issue is already blocked; use comment to add further findings",
                ));
            }
            let manual = blockers.is_none();
            let changed_links = blockers
                .as_ref()
                .is_some_and(|links| issue.blocker_numbers != *links);
            if issue.state != "blocked" || issue.manual_blocked != manual || changed_links {
                if let Some(body) = text {
                    comment_id = Some(comment(db, &project.id, number, actor, body, now)?);
                }
                action = "blocked";
                data =
                    json!({"previous_assignee":issue.assignee,"forced":force,"blockers":blockers});
                issue.state = "blocked".into();
                issue.manual_blocked = manual;
                if let Some(links) = blockers {
                    issue.blocker_numbers = links.clone();
                }
                issue.assignee = None;
                issue.closed_at = None;
                issue.closed_by = None;
            }
        }
        Operation::Reopen {
            if_version,
            clear_manual_hold,
            ..
        } => {
            if if_version.is_some_and(|v| v != issue.version) {
                return Err(Error::conflict(format!(
                    "Issue changed; current version is {}",
                    issue.version
                )));
            }
            let blockers = super::blockers::reopen_blockers(db, &project.id, number)?;
            if *clear_manual_hold && issue.state != "blocked" {
                return Err(Error::invalid(
                    "--clear-manual-hold requires a blocked issue; use ordinary reopen for ready or closed issues",
                ));
            }
            // Reopening a closed lifecycle does not release dependency blocking.
            // Reconciliation below keeps the issue ineligible until blockers finish.
            if !*clear_manual_hold && issue.state != "closed" && !blockers.is_empty() {
                let summary = blockers
                    .iter()
                    .map(|b| format!("#{} ({})", b["number"], b["source"].as_str().unwrap()))
                    .collect::<Vec<_>>()
                    .join(", ");
                let hold_help = if issue.manual_blocked {
                    " To clear a reconciled manual hold while retaining dependency blocking, use --clear-manual-hold."
                } else {
                    ""
                };
                let mut error = Error::conflict(format!(
                    "This issue is blocked by unfinished issues: {summary}. Resolve these dependencies before reopening.{hold_help}"
                ));
                error.details =
                    Some(json!({"blocked_by":blockers,"manual_blocked":issue.manual_blocked}));
                return Err(error);
            }
            if *clear_manual_hold && issue.assignee.is_some() {
                return Err(Error::conflict(
                    "Cannot clear a manual hold on a claimed issue; its claim is preserved",
                ));
            }
            let retry_hold = issue.assignee.is_none() && db.query_row(
                "SELECT EXISTS(SELECT 1 FROM worker_retry_history WHERE id=(SELECT id FROM worker_retry_history WHERE project_id=?1 AND issue_number=?2 ORDER BY finished_at DESC,started_at DESC,id DESC LIMIT 1) AND state!='completed' AND retry_allowed=0) AND NOT EXISTS(SELECT 1 FROM worker_runs WHERE project_id=?1 AND issue_number=?2 AND finished_at IS NULL)",
                params![project.id, number], |r| r.get(0),
            )?;
            if *clear_manual_hold {
                if issue.manual_blocked {
                    action = "manual_hold_cleared";
                    data = json!({"blocked_by":blockers});
                    issue.manual_blocked = false;
                    if blockers.is_empty() {
                        issue.state = "open".into();
                    }
                    db.execute("UPDATE worker_runs SET retry_allowed=1 WHERE project_id=?1 AND issue_number=?2 AND finished_at IS NOT NULL", params![project.id,number])?;
                }
            } else if issue.state != "open" || retry_hold {
                if issue.state == "blocked" || retry_hold {
                    // Explicitly reopening a blocker also releases old approval
                    // holds and cooldowns; it must actually resume eligibility.
                    db.execute("UPDATE worker_runs SET retry_allowed=1 WHERE project_id=?1 AND issue_number=?2 AND finished_at IS NOT NULL", params![project.id,number])?;
                }
                action = "reopened";
                data = json!({"previous_state":issue.state,"previous_closed_by":issue.closed_by,"previous_closed_at":issue.closed_at});
                issue.manual_blocked = false;
                issue.state = "open".into();
                issue.assignee = None;
                issue.closed_by = None;
                issue.closed_at = None;
            }
        }
        Operation::Delete { force, .. } => {
            ownership(&issue, actor, *force)?;
            if issue.deleted_at.is_none() {
                action = "deleted";
                data = json!({"previous_assignee":issue.assignee,"forced":force});
                issue.deleted_at = Some(now);
                issue.assignee = None;
            }
        }
        Operation::Restore { .. } => {
            if issue.deleted_at.is_some() {
                action = "restored";
                issue.deleted_at = None;
            }
        }
        _ => unreachable!(),
    }
    let changed = !action.is_empty() || comment_id.is_some();
    if changed {
        issue.version += i64::from(!preserved_version);
        issue.updated_at = now;
        db.execute("UPDATE issues SET title=?3,body=?4,state=?5,assignee=?6,closed_by=?7,updated_at=?8,closed_at=?9,deleted_at=?10,version=?11,labels=?12,draft=?13,plan=?14,manual_blocked=?15,blockers=?16 WHERE project_id=?1 AND number=?2",
            params![project.id,number,issue.title,issue.body,issue.state,issue.assignee,issue.closed_by,now,issue.closed_at,issue.deleted_at,issue.version,serde_json::to_string(&issue.labels)?,issue.draft,issue.plan.as_ref().map(serde_json::to_string).transpose()?,issue.manual_blocked,serde_json::to_string(&issue.blocker_numbers)?])?;
        if !action.is_empty() {
            event(db, &project.id, number, &actor.id, action, now, &data)?;
        }
    }
    Ok(json!({"ok":true,"project":project,"issue":issue,"changed":changed,"comment_id":comment_id}))
}

const SCHEMA: &str = "
CREATE TABLE projects(id TEXT PRIMARY KEY, name TEXT NOT NULL, next_number INTEGER NOT NULL CHECK(next_number>0));
CREATE INDEX project_names ON projects(name);
CREATE TABLE agents(id TEXT PRIMARY KEY, metadata TEXT NOT NULL CHECK(json_valid(metadata)), last_seen INTEGER NOT NULL);
CREATE TABLE issues(
 project_id TEXT NOT NULL REFERENCES projects(id), number INTEGER NOT NULL CHECK(number>0),
 title TEXT NOT NULL, body TEXT NOT NULL, state TEXT NOT NULL CHECK(state IN ('open','blocked','ready','closed')),
 assignee TEXT REFERENCES agents(id), created_by TEXT NOT NULL REFERENCES agents(id), closed_by TEXT REFERENCES agents(id),
 created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL, closed_at INTEGER, deleted_at INTEGER,
 version INTEGER NOT NULL CHECK(version>0), labels TEXT NOT NULL CHECK(json_valid(labels)),
 PRIMARY KEY(project_id,number), CHECK(state IN ('open','ready') OR assignee IS NULL), CHECK(deleted_at IS NULL OR assignee IS NULL)
);
CREATE INDEX issue_queue ON issues(project_id,state,assignee,number) WHERE deleted_at IS NULL;
CREATE TABLE comments(id INTEGER PRIMARY KEY AUTOINCREMENT, project_id TEXT NOT NULL, issue_number INTEGER NOT NULL,
 author TEXT NOT NULL REFERENCES agents(id), body TEXT NOT NULL, created_at INTEGER NOT NULL,
 FOREIGN KEY(project_id,issue_number) REFERENCES issues(project_id,number));
CREATE INDEX issue_comments ON comments(project_id,issue_number,id);
CREATE TABLE events(id INTEGER PRIMARY KEY AUTOINCREMENT, project_id TEXT NOT NULL, issue_number INTEGER NOT NULL,
 actor TEXT NOT NULL REFERENCES agents(id), action TEXT NOT NULL, created_at INTEGER NOT NULL, data TEXT NOT NULL CHECK(json_valid(data)),
 FOREIGN KEY(project_id,issue_number) REFERENCES issues(project_id,number));
CREATE INDEX issue_events ON events(project_id,issue_number,id);
CREATE TABLE requests(project_id TEXT NOT NULL REFERENCES projects(id), actor TEXT NOT NULL REFERENCES agents(id), request_id TEXT NOT NULL,
 payload TEXT NOT NULL, response TEXT NOT NULL, PRIMARY KEY(project_id,actor,request_id));
";

#[cfg(test)]
mod contention_tests {
    use super::*;

    #[test]
    fn sidecar_validation_handles_unlinked_regular_files_without_accepting_aliases() {
        let root = std::env::temp_dir().join(format!(
            "hb-sidecar-metadata-{}",
            super::super::worker::random_id().unwrap()
        ));
        fs::create_dir(&root).unwrap();
        let path = root.join("wal");
        let file = fs::File::create(&path).unwrap();
        validate_sidecar_metadata(&file.metadata().unwrap()).unwrap();
        fs::hard_link(&path, root.join("alias")).unwrap();
        assert!(validate_sidecar_metadata(&file.metadata().unwrap()).is_err());
        fs::remove_file(root.join("alias")).unwrap();
        fs::remove_file(&path).unwrap();
        let removed = file.metadata().unwrap();
        assert_eq!(removed.nlink(), 0);
        assert!(validate_sidecar_metadata(&fs::metadata(&root).unwrap()).is_err());
        std::os::unix::fs::symlink(&path, root.join("symbolic")).unwrap();
        assert!(
            validate_sidecar_metadata(&fs::symlink_metadata(root.join("symbolic")).unwrap())
                .is_err()
        );
        fs::remove_dir_all(root).unwrap();
        validate_sidecar_metadata(&removed).unwrap();
    }

    #[test]
    fn discovery_rechecks_names_and_activity_after_its_read_snapshot() {
        let root = std::env::temp_dir().join(format!(
            "hb-discovery-race-{}",
            super::super::worker::random_id().unwrap()
        ));
        let path = root.join("issues.db");
        let mut store = Store::open(&path).unwrap();
        store.db.execute_batch("INSERT INTO projects(id,name,next_number,activity_at) VALUES('named:Winner','SHARED',1,0),('named:Future','Future',1,0),('named:Negative','Negative',1,0)").unwrap();
        let mut owner = crate::database::Owner::start(&path).unwrap().unwrap();
        let (entered, waiting) = std::sync::mpsc::channel();
        let (release, released) = std::sync::mpsc::channel();
        let (db, transport) = crate::database::tests::pause_before_writer(&path, entered, released);
        store.replace_connection_for_test(db);
        let observing = std::thread::spawn(move || {
            let observations = [
                ("github.com/example/first", "Shared", 100),
                ("github.com/example/second", "shared", 200),
                ("named:Future", "Future", i64::MAX),
                ("named:Negative", "Negative", -100),
            ]
            .map(|(id, name, at)| {
                (
                    Project {
                        id: id.into(),
                        name: name.into(),
                    },
                    at,
                )
            });
            store.discover_projects(&observations).unwrap();
        });
        waiting.recv_timeout(Duration::from_secs(5)).unwrap();
        let db = Connection::connect(&path).unwrap();
        db.execute(
            "UPDATE projects SET activity_at=300,hidden_at=42 WHERE id='named:Winner'",
            [],
        )
        .unwrap();
        release.send(()).unwrap();
        observing.join().unwrap();
        transport.join().unwrap();
        let mut query = db
            .prepare("SELECT id,activity_at,hidden_at FROM projects ORDER BY id")
            .unwrap();
        let projects = query
            .query_map([], |r| {
                Ok((
                    r.get::<_, String>(0)?,
                    r.get::<_, i64>(1)?,
                    r.get::<_, Option<i64>>(2)?,
                ))
            })
            .unwrap()
            .collect::<rusqlite::Result<Vec<_>>>()
            .unwrap();
        assert_eq!(projects.len(), 3);
        assert_eq!(projects[0].0, "named:Future");
        assert!((1..i64::MAX).contains(&projects[0].1));
        assert_eq!(projects[1], ("named:Negative".into(), 0, None));
        assert_eq!(projects[2], ("named:Winner".into(), 300, Some(42)));
        drop(query);
        drop(db);
        owner.stop();
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn unchanged_discovery_batches_aliases_without_waiting_for_the_writer() {
        let mut measurements = Vec::new();
        for count in [16, 128] {
            let root = std::env::temp_dir().join(format!(
                "hb-idle-discovery-{}",
                super::super::worker::random_id().unwrap()
            ));
            let path = root.join("issues.db");
            let mut store = Store::open(&path).unwrap();
            store
                .db
                .execute_batch(&format!(
                    "
                WITH RECURSIVE n(id) AS (VALUES(1) UNION ALL SELECT id+1 FROM n WHERE id<{count})
                INSERT INTO projects(id,name,next_number,activity_at,hidden_at)
                SELECT 'named:Project '||id,'Project '||id,1,100,42 FROM n;
            "
                ))
                .unwrap();
            let observations: Vec<_> = (1..=count)
                .map(|n| {
                    (
                        Project {
                            id: format!("github.com/example/project-{n}"),
                            name: format!("project {n}"),
                        },
                        100,
                    )
                })
                .collect();
            let mut owner = crate::database::Owner::start(&path).unwrap().unwrap();
            let (db, transport) = crate::database::tests::measured_connection(&path);
            store.replace_connection_for_test(db);
            store.discover_projects(&observations).unwrap();
            store.replace_connection_for_test(Connection::connect(&path).unwrap());
            let (commands, steps) = transport.join().unwrap();
            let writer = Connection::connect(&path).unwrap();
            writer.execute_batch("BEGIN IMMEDIATE").unwrap();
            let (send, receive) = std::sync::mpsc::channel();
            let discovering = std::thread::spawn(move || {
                let result = store.discover_projects(&observations);
                send.send(result).unwrap();
                store
            });
            let without_writer = receive.recv_timeout(Duration::from_secs(1));
            writer.execute_batch("ROLLBACK").unwrap();
            let store = discovering.join().unwrap();
            assert_eq!(
                store
                    .db
                    .query_row(
                        "SELECT count(*) FROM projects WHERE activity_at=100 AND hidden_at=42",
                        [],
                        |r| r.get::<_, i64>(0)
                    )
                    .unwrap(),
                count
            );
            drop(store);
            drop(writer);
            owner.stop();
            fs::remove_dir_all(root).unwrap();
            eprintln!("{count} unchanged observations: {commands} RPCs/{steps} steps");
            measurements.push((count, commands, without_writer));
        }
        for (count, commands, without_writer) in measurements {
            assert!(
                without_writer.is_ok_and(|r| r.is_ok()),
                "Unchanged discovery waited for the writer"
            );
            assert!(commands < 15, "{count} observations used {commands} RPCs");
        }
    }

    #[test]
    fn comment_resolution_lookup_skips_hidden_history() {
        let root = std::env::temp_dir().join(format!(
            "hb-comment-resolution-{}",
            super::super::worker::random_id().unwrap()
        ));
        let path = root.join("issues.db");
        let store = Store::open(&path).unwrap();
        store.db.execute_batch("INSERT INTO projects(id,name,next_number) VALUES('named:Comments','Comments',3);
                INSERT INTO agents VALUES('creator','{}',0);
                INSERT INTO issues(project_id,number,title,body,state,created_by,created_at,updated_at,version,labels)
                VALUES('named:Comments',1,'One','','open','creator',0,0,1,'[]'),('named:Comments',2,'Two','','open','creator',0,0,1,'[]');
                INSERT INTO comments(id,project_id,issue_number,author,body,created_at) VALUES
                (1,'named:Comments',1,'creator','Hidden',1),(2,'named:Comments',1,'creator','Resolved',2),
                (3,'named:Comments',1,'creator','Reopened',3),(4,'named:Comments',1,'creator','Never resolved',4);
                INSERT INTO events(project_id,issue_number,actor,action,created_at,data) VALUES
                ('named:Comments',1,'creator','comment_resolved',20,'{\"comment_id\":2}'),
                ('named:Comments',1,'creator','comment_unresolved',10,'{\"comment_id\":2}'),
                ('named:Comments',1,'creator','comment_resolved',30,'{\"comment_id\":3}'),
                ('named:Comments',1,'creator','comment_unresolved',30,'{\"comment_id\":3}'),
                ('named:Comments',2,'creator','comment_unresolved',40,'{\"comment_id\":2}');
                WITH RECURSIVE n(id) AS (VALUES(1) UNION ALL SELECT id+1 FROM n WHERE id<8192)
                INSERT INTO events(project_id,issue_number,actor,action,created_at,data)
                SELECT 'named:Comments',1,'creator','comment_resolved',id,json_object('comment_id',1) FROM n;
                WITH RECURSIVE n(id) AS (VALUES(1) UNION ALL SELECT id+1 FROM n WHERE id<8192)
                INSERT INTO events(project_id,issue_number,actor,action,created_at,data)
                SELECT 'named:Comments',1,'creator','commented',id,'{}' FROM n;").unwrap();
        let mut owner = crate::database::Owner::start(&path).unwrap().unwrap();
        let (db, transport) = crate::database::tests::measured_connection(&path);
        let project = Project {
            id: "named:Comments".into(),
            name: "Comments".into(),
        };
        let started = Instant::now();
        let newest =
            comment_page(&db, &project, 1, 3, 0, super::super::CommentSort::Newest, 0).unwrap();
        let oldest =
            comment_page(&db, &project, 1, 3, 0, super::super::CommentSort::Oldest, 0).unwrap();
        let empty = comment_page(
            &db,
            &project,
            1,
            3,
            10,
            super::super::CommentSort::Newest,
            0,
        )
        .unwrap();
        let elapsed = started.elapsed();
        drop(db);
        let (commands, steps) = transport.join().unwrap();
        owner.stop();
        drop(store);
        fs::remove_dir_all(root).unwrap();
        assert_eq!(
            newest["comments"]
                .as_array()
                .unwrap()
                .iter()
                .map(|c| (c["id"].as_i64().unwrap(), c["resolved"].as_bool().unwrap()))
                .collect::<Vec<_>>(),
            vec![(4, false), (3, false), (2, true)]
        );
        assert_eq!(
            oldest["comments"]
                .as_array()
                .unwrap()
                .iter()
                .map(|c| (c["id"].as_i64().unwrap(), c["resolved"].as_bool().unwrap()))
                .collect::<Vec<_>>(),
            vec![(1, true), (2, true), (3, false)]
        );
        assert_eq!(newest["comment_count"], 4);
        assert_eq!(newest["next_offset"], 3);
        assert!(empty["comments"].as_array().unwrap().is_empty());
        assert!(empty["next_offset"].is_null());
        eprintln!("Comment resolution: {commands} RPCs, {steps} query steps, {elapsed:?}");
        assert!(
            steps < 1000,
            "Hidden resolution history caused {steps} query steps"
        );
    }

    #[test]
    fn attempt_recovery_skips_unrelated_event_history() {
        let root = std::env::temp_dir().join(format!(
            "hb-attempt-recovery-{}",
            super::super::worker::random_id().unwrap()
        ));
        let path = root.join("issues.db");
        let store = Store::open(&path).unwrap();
        store.db.execute_batch("INSERT INTO projects(id,name,next_number) VALUES('named:Recovery','Recovery',3),('named:Other','Other',2);
            INSERT INTO agents VALUES('creator','{}',0);
            INSERT INTO issues(project_id,number,title,body,state,created_by,created_at,updated_at,version,labels,sort_order)
            VALUES('named:Recovery',1,'One','','open','creator',0,0,1,'[]',1),('named:Recovery',2,'Two','','open','creator',0,0,1,'[]',2),('named:Other',1,'Other','','open','creator',0,0,1,'[]',1);
            INSERT INTO events(project_id,issue_number,actor,action,created_at,data) VALUES
            ('named:Recovery',1,'creator','attempt_reconciled',20,'{\"attempt_id\":\"old\"}'),
            ('named:Recovery',1,'creator','attempt_reconciled',10,'{\"attempt_id\":\"latest-id\"}'),
            ('named:Other',1,'creator','attempt_reconciled',30,'{\"attempt_id\":\"other-project\"}');
            WITH RECURSIVE n(id) AS (VALUES(1) UNION ALL SELECT id+1 FROM n WHERE id<8192)
            INSERT INTO events(project_id,issue_number,actor,action,created_at,data)
            SELECT 'named:Recovery',1+id%2,'creator','commented',id,'{}' FROM n;").unwrap();
        // Existing installations acquire the additive index on migration too.
        store
            .db
            .execute_batch("DROP INDEX IF EXISTS issue_attempt_recovery")
            .unwrap();
        drop(store);
        let store = Store::open(&path).unwrap();
        let mut owner = crate::database::Owner::start(&path).unwrap().unwrap();
        let (db, transport) = crate::database::tests::measured_connection(&path);
        let mut recovered = json!({"number":1});
        let mut untouched = json!({"number":2});
        let mut other = json!({"number":1});
        attempts::enrich(&db, "named:Recovery", &mut recovered).unwrap();
        attempts::enrich(&db, "named:Recovery", &mut untouched).unwrap();
        attempts::enrich(&db, "named:Other", &mut other).unwrap();
        drop(db);
        let (commands, steps) = transport.join().unwrap();
        owner.stop();
        drop(store);
        fs::remove_dir_all(root).unwrap();
        assert_eq!(recovered["attempt_recovery"]["attempt_id"], "latest-id");
        assert!(untouched.get("attempt_recovery").is_none());
        assert_eq!(other["attempt_recovery"]["attempt_id"], "other-project");
        eprintln!("Attempt recovery: {commands} RPCs, {steps} query steps");
        assert!(
            steps < 100,
            "Unrelated event history caused {steps} query steps"
        );
    }

    #[test]
    fn pull_request_origins_skip_unrelated_event_history() {
        let root = std::env::temp_dir().join(format!(
            "hb-pr-origin-{}",
            super::super::worker::random_id().unwrap()
        ));
        let path = root.join("issues.db");
        let store = Store::open(&path).unwrap();
        store.db.execute_batch("INSERT INTO projects(id,name,next_number) VALUES('named:Origins','Origins',3);
            INSERT INTO agents VALUES('creator','{}',0);
            INSERT INTO issues(project_id,number,title,body,state,created_by,created_at,updated_at,version,labels,sort_order)
            VALUES('named:Origins',1,'One','','open','creator',0,0,1,'[]',1),('named:Origins',2,'Two','','open','creator',0,0,1,'[]',2);
            INSERT INTO issue_pull_requests(project_id,issue_number,url,added_by,created_at) VALUES
            ('named:Origins',1,'https://github.com/o/r/pull/1','creator',1),
            ('named:Origins',1,'https://github.com/o/r/pull/2','creator',2),
            ('named:Origins',2,'https://github.com/o/r/pull/1','creator',1);
            INSERT INTO events(project_id,issue_number,actor,action,created_at,data) VALUES
            ('named:Origins',1,'creator','pr_attached',1,'{\"url\":\"https://github.com/o/r/pull/1\",\"origin\":{\"host\":\"first\"}}'),
            ('named:Origins',1,'creator','pr_attached',2,'{\"url\":\"https://github.com/o/r/pull/1\",\"origin\":{\"host\":\"latest\"}}'),
            ('named:Origins',1,'creator','pr_attached',3,'{\"url\":\"https://github.com/o/r/pull/1\",\"origin\":\"invalid\"}'),
            ('named:Origins',2,'creator','pr_attached',4,'{\"url\":\"https://github.com/o/r/pull/1\",\"origin\":{\"host\":\"other-issue\"}}');
            WITH RECURSIVE n(id) AS (VALUES(1) UNION ALL SELECT id+1 FROM n WHERE id<8192)
            INSERT INTO events(project_id,issue_number,actor,action,created_at,data)
            SELECT 'named:Origins',1,'creator','commented',id,json_object('body',printf('%04096d',id)) FROM n;").unwrap();
        let mut owner = crate::database::Owner::start(&path).unwrap().unwrap();
        let (db, transport) = crate::database::tests::measured_connection(&path);
        let started = Instant::now();
        let found = registry::pull_requests_for_issues(&db, "named:Origins", &[1, 2]).unwrap();
        let elapsed = started.elapsed();
        drop(db);
        let (commands, steps) = transport.join().unwrap();
        owner.stop();
        drop(store);
        fs::remove_dir_all(root).unwrap();
        assert_eq!(found[&1][0]["origin"]["host"], "latest");
        assert!(found[&1][1].get("origin").is_none());
        assert_eq!(found[&2][0]["origin"]["host"], "other-issue");
        eprintln!("PR origins: {commands} RPCs, {steps} steps, {elapsed:?}");
        assert!(steps < 1000, "Unrelated history added query work: {steps}");
    }

    #[test]
    fn pull_request_origins_seek_by_url_in_large_issue_histories() {
        let root = std::env::temp_dir().join(format!(
            "hb-pr-origin-urls-{}",
            super::super::worker::random_id().unwrap()
        ));
        let path = root.join("issues.db");
        let store = Store::open(&path).unwrap();
        store.db.execute_batch("DROP INDEX IF EXISTS issue_pr_origin_url;
            CREATE INDEX IF NOT EXISTS issue_pr_origin ON events(project_id,issue_number,id DESC) WHERE action='pr_attached';
            INSERT INTO projects(id,name,next_number) VALUES('named:Origins','Origins',3),('named:Other','Other',2);
            INSERT INTO agents VALUES('creator','{}',0);
            INSERT INTO issues(project_id,number,title,body,state,created_by,created_at,updated_at,version,labels,sort_order)
            VALUES('named:Origins',1,'One','','open','creator',0,0,1,'[]',1),('named:Origins',2,'Two','','open','creator',0,0,1,'[]',2),('named:Other',1,'Other','','open','creator',0,0,1,'[]',1);
            WITH RECURSIVE n(id) AS (VALUES(1) UNION ALL SELECT id+1 FROM n WHERE id<300)
            INSERT INTO issue_pull_requests(project_id,issue_number,url,added_by,created_at)
            SELECT 'named:Origins',1,'https://github.com/o/r/pull/'||id,'creator',id FROM n;
            INSERT INTO issue_pull_requests(project_id,issue_number,url,added_by,created_at) VALUES
            ('named:Origins',2,'https://github.com/o/r/pull/1','creator',1),
            ('named:Other',1,'https://github.com/o/r/pull/1','creator',1);
            INSERT INTO events(project_id,issue_number,actor,action,created_at,data)
            SELECT project_id,issue_number,'creator','pr_attached',created_at,json_object('url',url,'origin',json_object('host',project_id||':'||issue_number||':'||created_at))
            FROM issue_pull_requests WHERE created_at<>2;
            INSERT INTO events(project_id,issue_number,actor,action,created_at,data) VALUES
            ('named:Origins',1,'creator','pr_attached',0,'{\"url\":\"https://github.com/o/r/pull/1\",\"origin\":{\"host\":\"latest-id\"}}'),
            ('named:Origins',1,'creator','pr_attached',999,'{\"url\":\"https://github.com/o/r/pull/1\",\"origin\":\"invalid\"}'),
            ('named:Origins',1,'creator','pr_attached',999,'{}');").unwrap();
        drop(store);
        // Exercise additive migration over the old index and incomplete origins.
        let store = Store::open(&path).unwrap();
        let mut owner = crate::database::Owner::start(&path).unwrap().unwrap();
        let (db, transport) = crate::database::tests::measured_connection(&path);
        let found = registry::pull_requests_for_issues(&db, "named:Origins", &[1, 2]).unwrap();
        let other = registry::pull_requests_for_issues(&db, "named:Other", &[1]).unwrap();
        drop(db);
        let (commands, steps) = transport.join().unwrap();
        owner.stop();
        drop(store);
        fs::remove_dir_all(root).unwrap();
        assert_eq!(found[&1].len(), 300);
        assert_eq!(found[&1][0]["origin"]["host"], "latest-id");
        assert!(found[&1][1].get("origin").is_none());
        assert_eq!(found[&1][299]["origin"]["host"], "named:Origins:1:300");
        assert_eq!(found[&2][0]["origin"]["host"], "named:Origins:2:1");
        assert_eq!(other[&1][0]["origin"]["host"], "named:Other:1:1");
        eprintln!("300 PR origins: {commands} RPCs, {steps} query steps");
        assert!(steps < 30_000, "PR origins scanned other URLs: {steps}");
    }

    #[test]
    fn issue_lists_batch_pull_request_metadata_without_losing_origins_or_order() {
        let mut measurements = Vec::new();
        for count in [16, 128] {
            let root = std::env::temp_dir().join(format!(
                "hb-list-prs-{}",
                super::super::worker::random_id().unwrap()
            ));
            let path = root.join("issues.db");
            let mut store = Store::open(&path).unwrap();
            store.db.execute_batch(&format!(
                "INSERT INTO projects(id,name,next_number) VALUES('named:List PRs','List PRs',1000);
                 INSERT INTO agents VALUES('creator','{{}}',0);
                 WITH RECURSIVE n(id) AS (VALUES(1) UNION ALL SELECT id+1 FROM n WHERE id<{count})
                 INSERT INTO issues(project_id,number,title,body,state,created_by,created_at,updated_at,version,labels,sort_order)
                 SELECT 'named:List PRs',id,'Task '||id,'Body','open','creator',0,0,1,'[]',id FROM n;
                 INSERT INTO issue_pull_requests(project_id,issue_number,url,added_by,created_at)
                 SELECT project_id,number,'https://github.com/o/r/pull/1','creator',20 FROM issues WHERE number%2=0;
                 INSERT INTO issue_pull_requests(project_id,issue_number,url,added_by,created_at)
                 SELECT project_id,number,'https://github.com/o/r/pull/2','creator',10 FROM issues WHERE number%2=0;
                 INSERT INTO events(project_id,issue_number,actor,action,created_at,data)
                 SELECT project_id,number,'creator','pr_attached',1,json_object('url','https://github.com/o/r/pull/1','origin',json_object('host','first')) FROM issues WHERE number%2=0;
                 INSERT INTO events(project_id,issue_number,actor,action,created_at,data)
                 SELECT project_id,number,'creator','pr_attached',2,json_object('url','https://github.com/o/r/pull/1','origin',json_object('host','newest')) FROM issues WHERE number%2=0;
                 INSERT INTO events(project_id,issue_number,actor,action,created_at,data)
                 SELECT project_id,number,'creator','pr_attached',3,json_object('url','https://github.com/o/r/pull/1','origin','invalid') FROM issues WHERE number%2=0;"
            )).unwrap();
            let request: Request = serde_json::from_value(json!({"version":1,"project":{"id":"named:List PRs","name":"List PRs"},"actor":null,
                "operation":{"action":"list","state":"open","mine":false,"unassigned":false,"labels":[],"search":null,"limit":50,"offset":0,"all":true}})).unwrap();
            let expected = store.execute(&request).unwrap();
            let mut owner = crate::database::Owner::start(&path).unwrap().unwrap();
            let (db, transport) = crate::database::tests::measured_connection(&path);
            store.replace_connection_for_test(db);
            let started = Instant::now();
            let actual = store.execute(&request).unwrap();
            let elapsed = started.elapsed();
            drop(store);
            let (commands, steps) = transport.join().unwrap();
            owner.stop();
            fs::remove_dir_all(root).unwrap();
            eprintln!(
                "{count} listed issues: {commands} RPCs, {steps} query VM steps in {elapsed:?}"
            );
            assert_eq!(actual, expected);
            assert_eq!(actual["issues"].as_array().unwrap().len(), count);
            assert!(actual["next_offset"].is_null());
            for issue in actual["issues"].as_array().unwrap() {
                let prs = issue["pull_requests"].as_array().unwrap();
                if issue["number"].as_i64().unwrap() % 2 == 0 {
                    assert_eq!(prs.len(), 2);
                    assert_eq!(prs[0]["url"], "https://github.com/o/r/pull/2");
                    assert_eq!(prs[1]["origin"]["host"], "newest");
                    assert!(prs[0].get("origin").is_none());
                } else {
                    assert!(prs.is_empty());
                }
            }
            measurements.push((count, commands));
        }
        for (count, commands) in measurements {
            assert!(
                commands <= 26,
                "{count} listed issues used {commands} owner RPCs"
            );
        }
    }

    #[test]
    fn issue_lists_do_not_read_commits_for_excluded_issues() {
        let root = std::env::temp_dir().join(format!(
            "hb-list-commits-{}",
            super::super::worker::random_id().unwrap()
        ));
        let path = root.join("issues.db");
        let mut store = Store::open(&path).unwrap();
        store.db.execute_batch("INSERT INTO projects(id,name,next_number) VALUES('named:Commits','Commits',100);
            INSERT INTO agents VALUES('creator','{}',0);
            WITH RECURSIVE n(id) AS (VALUES(1) UNION ALL SELECT id+1 FROM n WHERE id<33)
            INSERT INTO issues(project_id,number,title,body,state,created_by,created_at,updated_at,version,labels,sort_order)
            SELECT 'named:Commits',id,'Task '||id,'',CASE WHEN id IN (1,33) THEN 'open' ELSE 'closed' END,'creator',0,0,1,'[]',id FROM n;
            INSERT INTO issue_commits VALUES
              ('named:Commits',1,'abcdef0','short','Short','creator',10,'{\"host\":\"original\"}'),
              ('named:Commits',1,'abcdef0123456789abcdef0123456789abcdef0123','full','Full','creator',20,NULL),
              ('named:Commits',1,'1234567890123456789012345678901234567890','first','First','creator',5,NULL),
              ('named:Commits',33,'abcdef0','other','Other issue','creator',30,NULL);").unwrap();
        let request: Request = serde_json::from_value(json!({"version":1,"project":{"id":"named:Commits","name":"Commits"},"actor":null,
            "operation":{"action":"list","state":"open","mine":false,"unassigned":false,"labels":[],"search":null,"limit":50,"offset":0,"all":true}})).unwrap();
        let expected = store.execute(&request).unwrap();
        let commits = expected["issues"][0]["commits"].as_array().unwrap();
        assert_eq!(commits.len(), 2);
        assert_eq!(commits[0]["title"], "First");
        assert_eq!(commits[1]["title"], "Full");
        assert_eq!(commits[1]["created_at"], 10);
        assert_eq!(commits[1]["origin"]["host"], "original");
        assert_eq!(expected["issues"].as_array().unwrap().len(), 2);
        assert_eq!(expected["issues"][1]["commits"][0]["title"], "Other issue");
        let mut owner = crate::database::Owner::start(&path).unwrap().unwrap();
        let mut work = Vec::new();
        for extra in [false, true] {
            if extra {
                store.db.execute_batch("WITH RECURSIVE n(id) AS (VALUES(1) UNION ALL SELECT id+1 FROM n WHERE id<8192)
                    INSERT INTO issue_commits SELECT 'named:Commits',2+id%31,printf('%040x',id),'unrelated','Archived commit','creator',id,NULL FROM n").unwrap();
            }
            let (db, transport) = crate::database::tests::measured_connection(&path);
            let mut reader = Store::open(&path).unwrap();
            reader.replace_connection_for_test(db);
            assert_eq!(reader.execute(&request).unwrap(), expected);
            drop(reader);
            work.push(transport.join().unwrap());
        }
        owner.stop();
        drop(store);
        fs::remove_dir_all(root).unwrap();
        eprintln!("Listed commits with 0/8192 excluded attachments: {work:?} (RPCs, VM steps)");
        assert_eq!(work[0].0, work[1].0);
        assert!(
            work[1].1 <= work[0].1 + 100,
            "Excluded commit history increased query work: {work:?}"
        );
    }

    #[test]
    fn fleet_conflict_pages_use_ordered_index_after_upgrade() {
        let root = std::env::temp_dir().join(format!(
            "hb-conflict-index-{}",
            super::super::worker::random_id().unwrap()
        ));
        let path = root.join("issues.db");
        let store = Store::open(&path).unwrap();
        store.db.execute_batch("DROP INDEX IF EXISTS fleet_conflicts_pending;
            WITH RECURSIVE n(id) AS (VALUES(1) UNION ALL SELECT id+1 FROM n WHERE id<1000)
            INSERT INTO fleet_conflicts(id,node,seq,table_name,data,reason,created_at,resolved)
            SELECT printf('%04d',id),'peer',id,'issues',hex(zeroblob(1024)),'Conflict',id,id%2 FROM n;").unwrap();
        drop(store);
        let store = Store::open(&path).unwrap();
        for query in [
            "SELECT id,node,seq,table_name,reason,created_at FROM fleet_conflicts WHERE resolved=0 ORDER BY created_at DESC LIMIT 100",
            "SELECT id,node,seq,table_name,data,reason,created_at,resolved FROM fleet_conflicts WHERE resolved=0 ORDER BY created_at DESC,id DESC LIMIT 20 OFFSET 100",
            "SELECT count(*) FROM fleet_conflicts WHERE resolved=0",
        ] {
            let plan = store
                .db
                .prepare(&format!("EXPLAIN QUERY PLAN {query}"))
                .unwrap()
                .query_map([], |row| row.get::<_, String>(3))
                .unwrap()
                .collect::<rusqlite::Result<Vec<_>>>()
                .unwrap()
                .join("\n");
            assert!(plan.contains("fleet_conflicts_pending"), "{plan}");
            assert!(!plan.contains("TEMP B-TREE"), "{plan}");
        }
        let (count, newest): (i64, i64) = store
            .db
            .query_row(
                "SELECT count(*),max(created_at) FROM fleet_conflicts WHERE resolved=0",
                [],
                |row| Ok((row.get(0)?, row.get(1)?)),
            )
            .unwrap();
        assert_eq!((count, newest), (500, 1000));
        drop(store);
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn assignment_filtered_lists_do_not_read_body_pages_after_index_migration() {
        let root = std::env::temp_dir().join(format!(
            "hb-filtered-list-index-{}",
            super::super::worker::random_id().unwrap()
        ));
        let path = root.join("issues.db");
        let store = Store::open(&path).unwrap();
        store.db.execute_batch("INSERT INTO projects(id,name,next_number) VALUES('named:Filters','Filters',17);
            INSERT INTO agents VALUES('creator','{}',0);
            WITH RECURSIVE n(id) AS (VALUES(1) UNION ALL SELECT id+1 FROM n WHERE id<16)
            INSERT INTO issues(project_id,number,title,body,state,created_by,created_at,updated_at,version,labels,sort_order,assignment_target)
            SELECT 'named:Filters',id,'Task '||id,'','open','creator',0,0,1,'[]',17-id,
                CASE id%4 WHEN 0 THEN 'machine:remote' WHEN 1 THEN 'github' WHEN 2 THEN 'boss' ELSE NULL END FROM n;
            DROP INDEX issue_list_summary;").unwrap();
        store
            .db
            .execute_batch(&SUMMARY_INDEX.replace(",assignment_target", ""))
            .unwrap();
        drop(store);
        let store = Store::open(&path).unwrap();
        let db = &store.db;
        let filters = [
            (None, false),
            (Some("watcher:github"), false),
            (Some("machine:remote"), false),
            (None, true),
        ];
        let read_pages = || {
            filters
                .iter()
                .map(|(owner, unassigned)| {
                    db.execute_batch("PRAGMA cache_size=-64; PRAGMA shrink_memory")
                        .unwrap();
                    let mut pages = 0;
                    let mut high = 0;
                    unsafe {
                        assert_eq!(
                            rusqlite::ffi::sqlite3_db_status(
                                db.handle(),
                                rusqlite::ffi::SQLITE_DBSTATUS_CACHE_MISS,
                                &mut pages,
                                &mut high,
                                1
                            ),
                            rusqlite::ffi::SQLITE_OK
                        );
                    }
                    let found = db
                        .prepare(&list_query(false, *owner, *unassigned))
                        .unwrap()
                        .query_map(
                            params![
                                "named:Filters",
                                "open",
                                owner,
                                unassigned,
                                Option::<String>::None,
                                "[]",
                                -1,
                                0,
                                "[]"
                            ],
                            |r| {
                                assert_eq!(r.get::<_, String>(2)?, "");
                                r.get::<_, i64>(0)
                            },
                        )
                        .unwrap()
                        .collect::<rusqlite::Result<Vec<_>>>()
                        .unwrap();
                    let expected: Vec<i64> = (1..=16)
                        .rev()
                        .filter(|number| match (*owner, *unassigned) {
                            (Some("watcher:github"), _) => number % 4 == 1,
                            (Some("machine:remote"), _) => number % 4 == 0,
                            (_, true) => number % 4 == 3,
                            _ => true,
                        })
                        .collect();
                    assert_eq!(found, expected);
                    unsafe {
                        assert_eq!(
                            rusqlite::ffi::sqlite3_db_status(
                                db.handle(),
                                rusqlite::ffi::SQLITE_DBSTATUS_CACHE_MISS,
                                &mut pages,
                                &mut high,
                                0
                            ),
                            rusqlite::ffi::SQLITE_OK
                        );
                    }
                    pages
                })
                .collect::<Vec<_>>()
        };
        let small = read_pages();
        db.execute("UPDATE issues SET body=?1", ["x".repeat(1024 * 1024)])
            .unwrap();
        let large = read_pages();
        drop(store);
        fs::remove_dir_all(root).unwrap();
        eprintln!(
            "All/GitHub/machine/unassigned list cache misses for empty/1-MiB bodies: {small:?}/{large:?}"
        );
        for (small, large) in small.iter().zip(&large) {
            assert!(
                large <= &(small + 16),
                "Assignment filter read body overflow pages: {small} -> {large}"
            );
        }
    }

    #[test]
    fn ordinary_lists_read_metadata_without_loading_issue_bodies() {
        let root = std::env::temp_dir().join(format!(
            "hb-list-index-{}",
            super::super::worker::random_id().unwrap()
        ));
        let store = Store::open(&root.join("issues.db")).unwrap();
        let plan = store
            .db
            .prepare(&format!(
                "EXPLAIN QUERY PLAN {}",
                list_query(false, None, false)
            ))
            .unwrap()
            .query_map(
                params![
                    "named:test",
                    "open",
                    Option::<String>::None,
                    false,
                    Option::<String>::None,
                    "[]",
                    50,
                    0,
                    "[]"
                ],
                |r| r.get::<_, String>(3),
            )
            .unwrap()
            .collect::<rusqlite::Result<Vec<_>>>()
            .unwrap();
        assert!(
            plan.iter()
                .any(|step| step.contains("SEARCH issues USING COVERING INDEX")),
            "Summary queries must not read body overflow pages: {plan:?}"
        );
        drop(store);
        std::fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn project_visibility_and_mutation_warnings_batch_legacy_identities() {
        let mut measurements = Vec::new();
        for count in [16, 128] {
            let root = std::env::temp_dir().join(format!(
                "hb-project-visibility-{}",
                super::super::worker::random_id().unwrap()
            ));
            let path = root.join("issues.db");
            let mut store = Store::open(&path).unwrap();
            store.db.execute_batch(&format!("
                INSERT INTO projects(id,name,next_number) VALUES('named:Visibility','Visibility',1);
                WITH RECURSIVE n(id) AS (VALUES(1) UNION ALL SELECT id+1 FROM n WHERE id<{count})
                INSERT INTO projects(id,name,next_number) SELECT 'local:machine:/workspace/p'||id||'/.git','Project '||id,1 FROM n;
                UPDATE fleet_meta SET syncing=1 WHERE id=1;
                WITH RECURSIVE n(id) AS (VALUES(1) UNION ALL SELECT id+1 FROM n WHERE id<{count})
                INSERT INTO projects(id,name,next_number) SELECT 'local:machine:/workspace/legacy'||id||'/.git','Project '||id,1 FROM n;
                UPDATE fleet_meta SET syncing=0 WHERE id=1;
                INSERT INTO artifacts(project_id,id,title,body,created_at,updated_at)
                SELECT id,'a-saved','Saved work','Preserve this',0,0 FROM projects WHERE id LIKE 'local:%';
                WITH RECURSIVE n(id) AS (VALUES(1) UNION ALL SELECT id+1 FROM n WHERE id<{count})
                INSERT INTO projects(id,name,next_number) SELECT 'local:machine:/tmp/empty'||id,'Empty '||id,1 FROM n;
            ")).unwrap();
            let listing: Request = serde_json::from_value(json!({"version":1,"project":{"id":"named:Visibility","name":"Visibility"},"actor":null,"operation":{"action":"projects","include_hidden":true}})).unwrap();
            let expected = store.execute(&listing).unwrap();
            assert_eq!(expected["projects"].as_array().unwrap().len(), count);
            assert_eq!(
                expected["project_warnings"].as_array().unwrap().len(),
                count
            );
            store
                .db
                .execute_batch("DROP INDEX IF EXISTS project_collision_scope")
                .unwrap();
            let mut owner = crate::database::Owner::start(&path).unwrap().unwrap();
            let (db, transport) = crate::database::tests::measured_connection(&path);
            store.replace_connection_for_test(db);
            assert_eq!(store.execute(&listing).unwrap(), expected);
            store.replace_connection_for_test(Connection::connect(&path).unwrap());
            let (listing_commands, listing_steps) = transport.join().unwrap();
            let (db, transport) = crate::database::tests::measured_connection(&path);
            store.replace_connection_for_test(db);
            let create: Request = serde_json::from_value(json!({"version":1,"project":{"id":"named:Visibility","name":"Visibility"},"actor":{"id":"human:boss","kind":"human","machine":"test","host":"test","cwd":"/tmp","source":"test"},"operation":{"action":"create","title":"New task","body":"","labels":[]}})).unwrap();
            let created = store.execute(&create).unwrap();
            assert_eq!(created["issue"]["title"], "New task");
            assert!(created.get("project_warnings").is_none());
            store.replace_connection_for_test(Connection::connect(&path).unwrap());
            let (mutation_commands, mutation_steps) = transport.join().unwrap();
            let mut scoped = create.clone();
            scoped.project = Project {
                id: "local:machine:/workspace/p1/.git".into(),
                name: "Project 1".into(),
            };
            let warned = store.execute(&scoped).unwrap();
            let expected_warnings: Vec<_> = expected["project_warnings"]
                .as_array()
                .unwrap()
                .iter()
                .filter(|w| w["project_id"] == scoped.project.id)
                .cloned()
                .collect();
            assert_eq!(warned["project_warnings"], json!(expected_warnings));
            assert_eq!(expected_warnings.len(), 1);
            drop(store);
            owner.stop();
            fs::remove_dir_all(root).unwrap();
            eprintln!(
                "{count} legacy projects: listing {listing_commands} RPCs/{listing_steps} steps, mutation {mutation_commands} RPCs/{mutation_steps} steps"
            );
            measurements.push((count, listing_commands, mutation_commands, mutation_steps));
        }
        for (count, listing, mutation, mutation_steps) in measurements {
            assert!(
                listing < 50,
                "{count} legacy projects used {listing} listing RPCs"
            );
            assert!(
                mutation < 100,
                "{count} unrelated legacy projects used {mutation} mutation RPCs"
            );
            assert!(
                mutation_steps < 3_000,
                "Mutation scanned unrelated project warnings: {mutation_steps}"
            );
        }
    }

    #[test]
    fn an_exhausted_retry_retains_the_sqlite_failure_code() {
        let cause = Error::from(rusqlite::Error::SqliteFailure(
            rusqlite::ffi::Error::new(rusqlite::ffi::SQLITE_BUSY_SNAPSHOT),
            Some("database is locked".into()),
        ));
        let mut attempts = 0;
        let error = retry_contention(Instant::now(), || {
            attempts += 1;
            Err::<(), _>(cause.clone())
        })
        .unwrap_err();
        assert_eq!(
            attempts, 1,
            "An expired retry must not start another attempt"
        );
        assert_eq!(error.code, "database_busy");
        assert_eq!(error.details, cause.details);
        assert!(error.message.contains("bounded retries"));
        assert!(error.message.contains("SQLite 517"));
    }
}
