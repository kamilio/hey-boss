use super::*;
use crate::jobs::Definition;
const ORIGINAL: &str = include_str!("fixtures/original.md");
const REVISED: &str = include_str!("fixtures/revised.md");

#[test]
fn operational_job_events_follow_idempotent_transitions_and_overlap() {
    let mut f = Fixture::new();
    f.create("events", 1000);
    let occurrence = f
        .store
        .manual_job("named:Jobs", "events", "one", 2000)
        .unwrap();
    let run = f.store.enqueue_job(&occurrence).unwrap();
    f.store.enqueue_job(&occurrence).unwrap();
    f.store
        .start_job_run(&run.id, "machine", "session", 3000)
        .unwrap();
    f.store
        .start_job_run(&run.id, "machine", "session", 3000)
        .unwrap();
    let overlap = f
        .store
        .manual_job("named:Jobs", "events", "two", 4000)
        .unwrap();
    f.store.enqueue_job(&overlap).unwrap();
    f.store
        .finish_job_run(
            &run.id,
            "failed",
            Some("No space left on device: private"),
            5000,
        )
        .unwrap();
    f.store
        .finish_job_run(
            &run.id,
            "failed",
            Some("No space left on device: private"),
            5000,
        )
        .unwrap();
    let page = crate::event_log::read(&f.store.db, &Default::default(), None, 100).unwrap();
    assert_eq!(
        page.events
            .iter()
            .map(|r| r.event.kind.as_str())
            .collect::<Vec<_>>(),
        ["job.queued", "job.started", "job.skipped", "job.finished"]
    );
    assert_eq!(page.events[3].event.data["state"], "failed");
    assert_eq!(page.events[3].event.data["error_code"], "disk_full");
    assert!(!serde_json::to_string(&page).unwrap().contains("private"));
}

#[test]
fn exec_submission_preserves_model_and_is_idempotent() {
    let mut f = Fixture::new();
    let value = json!({"command":"submit","id":"exec-fixture","execution":{
        "program":"agent-eval","args":["trial","--input","input.tar.gz","--output","result/"],
        "harness":"claude","model":"claude-opus-5-5","effort":"high"
    }});
    let op: JobOperation = serde_json::from_value(value.clone()).unwrap();
    let first = f.op(op, 1000).unwrap();
    let again = f
        .op(serde_json::from_value(value.clone()).unwrap(), 2000)
        .unwrap();
    assert_eq!(first["run"]["id"], again["run"]["id"]);
    assert_eq!(
        first["run"]["snapshot"]["definition"]["execution"]["model"],
        "claude-opus-5-5"
    );
    assert!(f.store.due_jobs(H, 100).unwrap().is_empty());
    let mut changed = value;
    changed["execution"]["model"] = json!("other-model");
    assert!(
        f.op(serde_json::from_value(changed).unwrap(), 3000)
            .is_err()
    );
}

#[test]
fn file_submissions_keep_their_machine_and_retry_independently() {
    let mut f = Fixture::new();
    let submit = |id: &str, machine: &str| {
        serde_json::from_value(json!({
            "command":"submit","id":id,"machine":machine,
            "execution":{"program":"process-file","args":[format!("/inbox/{id}")]}
        }))
        .unwrap()
    };
    let first = f.op(submit("file-a", "main-mac"), 1000).unwrap();
    let second = f.op(submit("file-b", "main-mac"), 1001).unwrap();
    for result in [&first, &second] {
        assert_eq!(
            result["run"]["snapshot"]["definition"]["machines"],
            json!(["main-mac"])
        );
        assert_eq!(result["run"]["state"], "pending");
    }
    assert_ne!(first["run"]["id"], second["run"]["id"]);
    assert_eq!(
        first["run"]["id"],
        f.op(submit("file-a", "main-mac"), 1002).unwrap()["run"]["id"]
    );
    assert!(f.op(submit("file-a", "another-mac"), 1003).is_err());
}

#[test]
fn legacy_job_definitions_keep_fresh_threads_and_immutable_serialization() {
    let original = serde_json::to_value(definition()).unwrap();
    assert!(original.get("thread_mode").is_none());
    let decoded: Definition = serde_json::from_value(original.clone()).unwrap();
    assert_eq!(decoded.thread_mode, crate::jobs::ThreadMode::New);
    assert_eq!(serde_json::to_value(decoded).unwrap(), original);
    let mut invalid = original;
    invalid["thread_mode"] = json!("latest");
    assert!(serde_json::from_value::<Definition>(invalid).is_err());
}
struct Fixture {
    store: Store,
    root: PathBuf,
}
impl Fixture {
    fn new() -> Self {
        let root = std::env::temp_dir().join(format!(
            "scheduled-jobs-test-{}",
            super::super::super::worker::random_id().unwrap()
        ));
        fs::create_dir(&root).unwrap();
        let store = Store::open(&root.join("issues.db")).unwrap();
        store
            .db
            .execute(
                "INSERT INTO projects(id,name,next_number) VALUES('named:Jobs','Jobs',1)",
                [],
            )
            .unwrap();
        Self { store, root }
    }
    fn reopen(&mut self) {
        self.store = Store::open(&self.root.join("issues.db")).unwrap();
    }
    fn op(&mut self, op: JobOperation, now: i64) -> Result<Value> {
        self.store.execute_job_at(&request(op), now)
    }
    fn create(&mut self, id: &str, now: i64) -> Value {
        self.op(
            JobOperation::Create {
                id: id.into(),
                definition: definition(),
                markdown: ORIGINAL.into(),
                enabled: true,
            },
            now,
        )
        .unwrap()
    }
}
impl Drop for Fixture {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.root);
    }
}
fn definition() -> Definition {
    Definition {
        on_demand: false,
        debounce_seconds: None,
        auto_pull: false,
        branch: None,
        directory: None,
        name: "Schedule fixture".into(),
        cron: "0 * * * *".into(),
        timezone: "UTC".into(),
        executable: None,
        condition: None,
        execution: None,
        harness: "codex".into(),
        model: "gpt-6-astra".into(),
        machines: Vec::new(),
        all_machines: false,
        each_machine: false,
        thread_mode: Default::default(),
    }
}
fn request(op: JobOperation) -> Request {
    serde_json::from_value(json!({"version":1,"project":{"id":"named:Jobs","name":"Jobs"},"actor":{"id":"human:fixture","kind":"human","machine":"test","host":"test","cwd":"/tmp","source":"test"},"request_id":if op.writes(){Some(format!("{:x}",sha2::Sha256::digest(serde_json::to_vec(&op).unwrap())))}else{None},"operation":{"action":"job","operation":op}})).unwrap()
}
fn task(db: &Connection, s: &Snapshot, _run: &str) -> Result<i64> {
    let n: i64 = db.query_row(
        "SELECT next_number FROM projects WHERE id=?1",
        [&s.project_id],
        |r| r.get(0),
    )?;
    db.execute(
        "UPDATE projects SET next_number=next_number+1 WHERE id=?1",
        [&s.project_id],
    )?;
    db.execute("INSERT INTO issues(project_id,number,title,body,state,created_by,created_at,updated_at,version,labels,draft) VALUES(?1,?2,?3,'','open','human:fixture',0,0,1,'[]',1)",params![s.project_id,n,s.definition.name])?;
    Ok(n)
}
fn reserve(f: &mut Fixture, now: i64) -> Run {
    let due = f.store.due_jobs(now, 100).unwrap();
    assert_eq!(due.len(), 1);
    f.store.enqueue_job(&due[0]).unwrap()
}
use sha2::Digest;
use std::path::PathBuf;
const H: i64 = 3_600_000;

#[test]
fn scheduled_and_manual_runs_do_not_create_issues_or_consume_issue_numbers() {
    let mut f = Fixture::new();
    f.create("scheduled", 0);
    let occurrence = f.store.due_jobs(H, 10).unwrap().remove(0);
    let run = f.store.enqueue_job(&occurrence).unwrap();
    assert!(run.task_number.is_none());
    f.create("manual", 0);
    let manual = f
        .op(
            JobOperation::RunNow {
                id: "manual".into(),
            },
            H,
        )
        .unwrap();
    assert!(manual["run"]["task_number"].is_null());
    assert_eq!(
        f.store
            .db
            .query_row("SELECT count(*) FROM issues", [], |r| r.get::<_, i64>(0))
            .unwrap(),
        0
    );
    assert_eq!(
        f.store
            .db
            .query_row(
                "SELECT next_number FROM projects WHERE id='named:Jobs'",
                [],
                |r| r.get::<_, i64>(0)
            )
            .unwrap(),
        1
    );
    assert_eq!(
        f.store
            .db
            .query_row("SELECT count(*) FROM scheduled_job_owners", [], |r| r
                .get::<_, i64>(0))
            .unwrap(),
        2
    );
}

#[test]
fn old_job_history_and_ownership_survive_migration_without_new_tasks() {
    let mut f = Fixture::new();
    f.create("legacy", 0);
    let occurrence = f.store.due_jobs(H, 10).unwrap().remove(0);
    let number = task(&f.store.db, &occurrence.snapshot, "legacy").unwrap();
    let run = f.store.enqueue_job(&occurrence).unwrap();
    f.store
        .db
        .execute(
            "UPDATE scheduled_job_runs SET task_number=?2 WHERE id=?1",
            params![run.id, number],
        )
        .unwrap();
    f.store.assign_job(&run.id, "remote", Some("pool")).unwrap();
    let columns = RUN_COLUMNS
        .replace(",worker_id", "")
        .replace(",parent_run_id,target_machine,arrival,watch", "");
    // Recreate the pre-change table, including its issue-required CHECK.
    f.store.db.execute_batch("DROP TABLE directory_job_seen; DROP TABLE directory_job_status; DROP INDEX directory_jobs_enabled; CREATE TEMP TABLE old_runs AS SELECT * FROM scheduled_job_runs; CREATE TEMP TABLE old_owners AS SELECT * FROM scheduled_job_owners; DROP TABLE scheduled_job_owners; DROP TABLE scheduled_job_runs;").unwrap();
    let old_schema = SCHEMA.replace(",worker_id TEXT", "").replace("CHECK(state<>'skipped' OR (task_number IS NULL AND finished_at IS NOT NULL))", "CHECK((state='skipped' AND task_number IS NULL AND finished_at IS NOT NULL) OR (state<>'skipped' AND task_number IS NOT NULL))");
    f.store.db.execute_batch(&old_schema).unwrap();
    f.store.db.execute_batch(&format!("INSERT INTO scheduled_job_runs({columns},job_id,job_revision,project_id) SELECT {columns},job_id,job_revision,project_id FROM old_runs; CREATE TABLE scheduled_job_owners(run_id TEXT PRIMARY KEY REFERENCES scheduled_job_runs(id),node TEXT,generation INTEGER NOT NULL,revoking INTEGER NOT NULL DEFAULT 0,stop_requested INTEGER NOT NULL DEFAULT 0); INSERT INTO scheduled_job_owners SELECT * FROM old_owners; DROP TABLE old_runs; DROP TABLE old_owners;")).unwrap();
    f.reopen();
    let saved = get_run(&f.store.db, &run.id).unwrap();
    assert_eq!(saved.task_number, Some(number));
    assert_eq!(saved.snapshot, run.snapshot);
    assert_eq!(
        f.store.job_owner(&run.id).unwrap(),
        Some(("remote".into(), 1, false))
    );
    assert!(
        f.store
            .db
            .prepare("PRAGMA foreign_key_check")
            .unwrap()
            .query([])
            .unwrap()
            .next()
            .unwrap()
            .is_none()
    );
    f.create("new", H);
    let next = f
        .store
        .manual_job("named:Jobs", "new", "manual", H + 1)
        .unwrap();
    assert!(f.store.enqueue_job(&next).unwrap().task_number.is_none());
    assert_eq!(
        f.store
            .db
            .query_row("SELECT count(*) FROM issues", [], |r| r.get::<_, i64>(0))
            .unwrap(),
        1
    );
}

#[test]
fn scheduled_tasks_never_enter_regular_pickup_after_unassignment_or_restart() {
    let mut f = Fixture::new();
    f.create("job", 0);
    let run = reserve(&mut f, H);
    f.store
        .db
        .execute("UPDATE issues SET draft=0,assignee=NULL", [])
        .unwrap();
    f.reopen();
    assert!(
        !f.store
            .db
            .query_row(
                "SELECT EXISTS(SELECT 1 FROM issue_pickup_ready WHERE project_id=?1 AND number=?2)",
                params![run.snapshot.project_id, run.task_number],
                |r| r.get::<_, bool>(0)
            )
            .unwrap(),
        "a dedicated job task must never enter the ordinary worker pool"
    );
    // New work created by the session is ordinary work.
    let followup = task(&f.store.db, &run.snapshot, "followup").unwrap();
    f.store
        .db
        .execute("UPDATE issues SET draft=0 WHERE number=?1", [followup])
        .unwrap();
    assert!(
        f.store
            .db
            .query_row(
                "SELECT EXISTS(SELECT 1 FROM issue_pickup_ready WHERE number=?1)",
                [followup],
                |r| r.get::<_, bool>(0)
            )
            .unwrap()
    );
}

#[test]
fn edits_pause_resume_delete_schedule_forward_and_keep_revisions() {
    let mut f = Fixture::new();
    let created = f.create("job", 0);
    assert_eq!(created["job"]["revision"], 1);
    assert!(f.store.due_jobs(H - 1, 10).unwrap().is_empty());
    let prepared = f.store.due_jobs(H, 10).unwrap().remove(0);
    let edited = f
        .op(
            JobOperation::Edit {
                id: "job".into(),
                if_revision: 1,
                definition: definition(),
                markdown: Some(REVISED.into()),
            },
            H + 1,
        )
        .unwrap();
    assert_eq!(edited["job"]["next_at"], 2 * H);
    assert!(f.store.enqueue_job(&prepared).is_err());
    assert!(
        f.op(
            JobOperation::SetEnabled {
                id: "job".into(),
                if_revision: 1,
                enabled: false
            },
            H + 2
        )
        .is_err()
    );
    f.op(
        JobOperation::SetEnabled {
            id: "job".into(),
            if_revision: 2,
            enabled: false,
        },
        H + 2,
    )
    .unwrap();
    assert!(f.store.due_jobs(10 * H, 10).unwrap().is_empty());
    f.op(
        JobOperation::SetEnabled {
            id: "job".into(),
            if_revision: 3,
            enabled: true,
        },
        10 * H,
    )
    .unwrap();
    assert!(f.store.due_jobs(10 * H, 10).unwrap().is_empty());
    let run = reserve(&mut f, 11 * H);
    f.op(
        JobOperation::Delete {
            id: "job".into(),
            if_revision: 4,
        },
        12 * H,
    )
    .unwrap();
    assert!(f.store.due_jobs(20 * H, 10).unwrap().is_empty());
    f.reopen();
    assert_eq!(f.store.job_instructions(&run.snapshot).unwrap(), REVISED);
    let old = f
        .op(
            JobOperation::Revision {
                id: "job".into(),
                revision: 1,
            },
            20 * H,
        )
        .unwrap();
    assert_eq!(old["instructions"]["markdown"], ORIGINAL);
    assert_eq!(
        f.op(
            JobOperation::History {
                id: "job".into(),
                before: None,
                limit: 10
            },
            20 * H
        )
        .unwrap()["runs"][0]["id"],
        run.id
    );
    f.store
        .start_job_run(&run.id, "companion", "session", 20 * H)
        .unwrap();
    f.store
        .finish_job_run(&run.id, "succeeded", None, 21 * H)
        .unwrap();
}
#[test]
fn downtime_coalesces_overlap_is_recorded_and_other_jobs_remain_independent() {
    let mut f = Fixture::new();
    f.create("job", 0);
    let first = reserve(&mut f, 100 * H + 123);
    assert_eq!(first.scheduled_at, 100 * H);
    assert_eq!(first.state, "pending");
    assert!(f.store.due_jobs(100 * H + 124, 10).unwrap().is_empty());
    f.create("other", 100 * H + 200);
    let due = f.store.due_jobs(101 * H, 10).unwrap();
    assert_eq!(due.len(), 2);
    let mut runs = Vec::new();
    for occurrence in due {
        runs.push(f.store.enqueue_job(&occurrence).unwrap());
    }
    assert_eq!(runs.iter().filter(|r| r.state == "skipped").count(), 1);
    let skipped = runs.iter().find(|r| r.state == "skipped").unwrap();
    assert_eq!(skipped.reason.as_deref(), Some("overlap"));
    assert!(skipped.task_number.is_none());
    f.store
        .start_job_run(&first.id, "peer", "one", 101 * H + 1)
        .unwrap();
    assert!(
        f.store
            .start_job_run(&first.id, "peer", "two", 101 * H + 2)
            .is_err()
    );
    f.store
        .finish_job_run(&first.id, "succeeded", None, 101 * H + 3)
        .unwrap();
    let due = f.store.due_jobs(102 * H, 10).unwrap();
    let job = due.iter().find(|d| d.snapshot.job_id == "job").unwrap();
    assert_eq!(f.store.enqueue_job(job).unwrap().state, "pending");
}
#[test]
fn atomic_creation_retries_manual_keys_and_immutable_execution_snapshot() {
    let mut f = Fixture::new();
    f.create("job", 0);
    let occurrence = f.store.due_jobs(H, 10).unwrap().remove(0);
    f.store.db.execute_batch("CREATE TEMP TRIGGER reject_job_owner BEFORE INSERT ON scheduled_job_owners BEGIN SELECT RAISE(ABORT,'Synthetic rollback'); END;").unwrap();
    assert!(f.store.enqueue_job(&occurrence).is_err());
    assert_eq!(
        f.store
            .db
            .query_row("SELECT count(*) FROM scheduled_job_runs", [], |r| r
                .get::<_, i64>(0))
            .unwrap(),
        0
    );
    f.store
        .db
        .execute_batch("DROP TRIGGER reject_job_owner")
        .unwrap();
    let a = f.store.enqueue_job(&occurrence).unwrap();
    let b = f.store.enqueue_job(&occurrence).unwrap();
    assert_eq!(a.id, b.id);
    f.store
        .finish_job_run(&a.id, "cancelled", Some("fixture"), H + 1)
        .unwrap();
    let manual = f
        .store
        .manual_job("named:Jobs", "job", "button-1", H + 2)
        .unwrap();
    let m = f.store.enqueue_job(&manual).unwrap();
    assert_eq!(m.trigger, "manual");
    f.op(
        JobOperation::Edit {
            id: "job".into(),
            if_revision: 1,
            definition: definition(),
            markdown: Some(REVISED.into()),
        },
        H + 3,
    )
    .unwrap();
    let retry = f
        .store
        .manual_job("named:Jobs", "job", "button-1", H + 4)
        .unwrap();
    assert_eq!(f.store.enqueue_job(&retry).unwrap().id, m.id);
    f.reopen();
    assert_eq!(f.store.job_instructions(&m.snapshot).unwrap(), ORIGINAL);
    let loaded = f
        .op(
            JobOperation::Run {
                id: "job".into(),
                run_id: m.id.clone(),
            },
            H + 5,
        )
        .unwrap();
    assert_eq!(loaded["run"]["snapshot"]["revision"], 1);
    assert_eq!(loaded["instructions"]["markdown"], ORIGINAL);
    assert!(
        f.store
            .finish_job_run(&m.id, "succeeded", None, H + 6)
            .is_err()
    );
}
#[test]
fn concurrent_occurrence_commits_create_one_execution_without_a_task() {
    let mut f = Fixture::new();
    f.create("job", 0);
    let occurrence = f.store.due_jobs(H, 10).unwrap().remove(0);
    let path = f.root.join("issues.db");
    let barrier = std::sync::Arc::new(std::sync::Barrier::new(4));
    let threads: Vec<_> = (0..4)
        .map(|_| {
            let path = path.clone();
            let o = occurrence.clone();
            let b = barrier.clone();
            std::thread::spawn(move || {
                let mut s = Store::open(&path).unwrap();
                b.wait();
                s.enqueue_job(&o).unwrap().id
            })
        })
        .collect();
    let ids: Vec<_> = threads.into_iter().map(|t| t.join().unwrap()).collect();
    assert!(ids.iter().all(|id| id == &ids[0]));
    assert_eq!(
        f.store
            .db
            .query_row("SELECT count(*) FROM issues", [], |r| r.get::<_, i64>(0))
            .unwrap(),
        0
    );
}
#[test]
fn exact_markdown_sync_survives_restart_without_authority_and_detects_corruption() {
    let mut authority = Fixture::new();
    authority.create("job", 0);
    let run = reserve(&mut authority, H);
    let response = authority
        .op(
            JobOperation::Run {
                id: "job".into(),
                run_id: run.id.clone(),
            },
            H,
        )
        .unwrap();
    let mut companion = Fixture::new();
    let root = companion.root.join("issues.jobs");
    companion.store.cache_job_response(&response).unwrap();
    drop(authority);
    companion.reopen();
    let cached = companion.store.cached_job_run(&run.id).unwrap();
    assert_eq!(companion.store.job_instructions(&cached).unwrap(), ORIGINAL);
    let mut corrupt = response.clone();
    corrupt["instructions"]["digest"] = json!("0".repeat(64));
    assert!(files::cache_response(&root, &corrupt).is_err());
    assert!(!root.join(format!("{}.md", "0".repeat(64))).exists());
}
#[test]
fn revisions_round_trip_crlf_trailing_spaces_and_reject_symlinks() {
    use std::os::unix::fs::symlink;
    let mut f = Fixture::new();
    let exact = ORIGINAL.replace('\n', "\r\n") + "  \r\n";
    f.op(
        JobOperation::Create {
            id: "bytes".into(),
            definition: definition(),
            markdown: exact.clone(),
            enabled: true,
        },
        0,
    )
    .unwrap();
    let value = f
        .op(
            JobOperation::Revision {
                id: "bytes".into(),
                revision: 1,
            },
            0,
        )
        .unwrap();
    assert_eq!(
        value["instructions"]["markdown"]
            .as_str()
            .unwrap()
            .as_bytes(),
        exact.as_bytes()
    );
    let sha = value["instructions"]["digest"].as_str().unwrap();
    let root = f.root.join("issues.jobs");
    let path = root.join(format!("{sha}.md"));
    fs::remove_file(&path).unwrap();
    symlink(f.root.join("issues.db"), &path).unwrap();
    assert!(files::load(&root, sha).is_err());
    assert_eq!(
        f.store
            .db
            .query_row("SELECT count(*) FROM scheduled_jobs", [], |r| r
                .get::<_, i64>(0))
            .unwrap(),
        1
    );
}
#[test]
fn preview_and_reads_do_not_create_tasks_and_invalid_edits_do_not_change_jobs() {
    let mut f = Fixture::new();
    f.create("job", 0);
    let invalid = Definition {
        cron: "0 0 31 2 *".into(),
        ..definition()
    };
    assert!(
        f.op(
            JobOperation::Edit {
                id: "job".into(),
                if_revision: 1,
                definition: invalid,
                markdown: Some(REVISED.into())
            },
            H
        )
        .is_err()
    );
    let dates = f
        .op(
            JobOperation::Next {
                id: "job".into(),
                after: 0,
                through: 4 * H,
                limit: 3,
            },
            0,
        )
        .unwrap();
    assert_eq!(dates["occurrences"], json!([H, 2 * H, 3 * H]));
    assert_eq!(dates["revision"], 1);
    assert_eq!(
        f.store
            .db
            .query_row("SELECT count(*) FROM issues", [], |r| r.get::<_, i64>(0))
            .unwrap(),
        0
    );
    assert_eq!(
        f.store
            .db
            .query_row("SELECT count(*) FROM project_chiefs", [], |r| r
                .get::<_, i64>(0))
            .unwrap(),
        0
    );
    f.op(
        JobOperation::SetEnabled {
            id: "job".into(),
            if_revision: 1,
            enabled: false,
        },
        H,
    )
    .unwrap();
    assert_eq!(
        f.op(
            JobOperation::Next {
                id: "job".into(),
                after: 0,
                through: 4 * H,
                limit: 3
            },
            H
        )
        .unwrap()["occurrences"],
        json!([])
    );
    let manual = f
        .store
        .manual_job("named:Jobs", "job", "paused-manual", 2 * H)
        .unwrap();
    assert_eq!(f.store.enqueue_job(&manual).unwrap().state, "pending");
}
#[test]
fn companion_storage_rejects_direct_mutations_and_request_content_reuse() {
    let mut f = Fixture::new();
    f.create("job", 0);
    let op = JobOperation::SetEnabled {
        id: "job".into(),
        if_revision: 1,
        enabled: false,
    };
    let mut first = request(op.clone());
    first.request_id = Some("same-key".into());
    f.store.execute_job_at(&first, H).unwrap();
    first.operation = Operation::Job {
        operation: JobOperation::Delete {
            id: "job".into(),
            if_revision: 2,
        },
    };
    assert_eq!(
        f.store.execute_job_at(&first, 2 * H).unwrap_err().code,
        "conflict"
    );
    f.store
        .db
        .execute("UPDATE fleet_meta SET role='agent'", [])
        .unwrap();
    assert_eq!(f.op(op, 3 * H).unwrap_err().code, "fleet_unavailable");
    assert!(f.store.due_jobs(3 * H, 10).is_err());
}
#[test]
fn receipts_are_durable_and_queries_use_due_and_history_indexes() {
    let mut f = Fixture::new();
    let saved = f.create("job", 0);
    f.reopen();
    assert_eq!(f.create("job", H)["job"], saved["job"]);
    f.create("another", 0);
    let query = |sql: &str| {
        f.store
            .db
            .query_collect(sql, [], |r| r.get::<_, String>(3))
            .unwrap()
            .join(" ")
    };
    assert!(query("EXPLAIN QUERY PLAN SELECT id FROM scheduled_jobs WHERE enabled=1 AND deleted_at IS NULL AND next_at<=100 ORDER BY next_at,id LIMIT 10").contains("scheduled_jobs_due"));
    assert!(query("EXPLAIN QUERY PLAN SELECT id FROM scheduled_job_runs WHERE job_id='job' AND sequence<100 ORDER BY sequence DESC LIMIT 10").contains("scheduled_job_history"));
    assert!(f.store.due_jobs(H, 0).is_err());
    assert!(f.store.due_jobs(H, 101).is_err());
}

#[test]
fn history_pages_keep_stable_cursors_across_new_runs_and_restart() {
    let mut f = Fixture::new();
    f.create("job", 0);
    let mut ids = Vec::new();
    for n in 1..=4 {
        let occurrence = f
            .store
            .manual_job("named:Jobs", "job", &format!("click-{n}"), n * H)
            .unwrap();
        let run = f.store.enqueue_job(&occurrence).unwrap();
        f.store
            .finish_job_run(&run.id, "cancelled", None, n * H + 1)
            .unwrap();
        ids.push(run.id);
    }
    let first = f
        .op(
            JobOperation::History {
                id: "job".into(),
                before: None,
                limit: 2,
            },
            5 * H,
        )
        .unwrap();
    assert_eq!(first["runs"][0]["id"], ids[3]);
    assert_eq!(first["runs"][1]["id"], ids[2]);
    let before = first["next_cursor"].as_i64().unwrap();
    let occurrence = f
        .store
        .manual_job("named:Jobs", "job", "another-click", 5 * H)
        .unwrap();
    f.store.enqueue_job(&occurrence).unwrap();
    f.reopen();
    let second = f
        .op(
            JobOperation::History {
                id: "job".into(),
                before: Some(before),
                limit: 2,
            },
            6 * H,
        )
        .unwrap();
    assert_eq!(second["runs"][0]["id"], ids[1]);
    assert_eq!(second["runs"][1]["id"], ids[0]);
    assert!(second["next_cursor"].is_null());
}

#[test]
fn runner_fences_handoff_and_late_reports_without_changing_issues() {
    use crate::jobs::execution::Report;
    let mut f = Fixture::new();
    f.create("job", 0);
    let old = task(
        &f.store.db,
        &f.store.due_jobs(H, 10).unwrap()[0].snapshot,
        "old",
    )
    .unwrap();
    let occurrence = f.store.due_jobs(H, 10).unwrap().remove(0);
    let run = f.store.enqueue_job(&occurrence).unwrap();
    assert!(run.task_number.is_none());
    assert_eq!(old, 1);
    assert!(f.store.assign_job(&run.id, "first", Some("pool")).unwrap());
    assert!(!f.store.assign_job(&run.id, "second", Some("pool")).unwrap());
    f.reopen();
    assert!(
        !f.store.assign_job(&run.id, "second", Some("pool")).unwrap(),
        "restart/disconnect never releases an owner"
    );
    let dispatch = f.store.job_dispatches("first").unwrap().remove(0);
    let mut ack = Report::pending(&dispatch);
    ack.state = "released".into();
    ack.finished_at = Some(H + 1);
    assert!(
        f.store.accept_job_report("first", &ack).is_err(),
        "release needs an explicit revoke"
    );
    f.store.revoke_job(&run.id, "first", 1).unwrap();
    assert!(
        !f.store.assign_job(&run.id, "second", Some("pool")).unwrap(),
        "revoke is not acknowledgement"
    );
    assert!(f.store.accept_job_report("first", &ack).unwrap());
    assert!(f.store.assign_job(&run.id, "second", Some("pool")).unwrap());
    let second = f.store.job_dispatches("second").unwrap().remove(0);
    assert_eq!(second.generation, 2);
    ack.state = "running".into();
    ack.started_at = Some(H + 2);
    ack.finished_at = None;
    ack.session_id = Some("old-session".into());
    assert!(!f.store.accept_job_report("first", &ack).unwrap());
    let mut report = Report::pending(&second);
    report.state = "running".into();
    report.started_at = Some(H + 3);
    report.session_id = Some("exact-session".into());
    f.store.accept_job_report("second", &report).unwrap();
    report.state = "succeeded".into();
    report.finished_at = Some(H + 4);
    f.store.accept_job_report("second", &report).unwrap();
    assert_eq!(
        get_run(&f.store.db, &run.id).unwrap().session_id.as_deref(),
        Some("exact-session")
    );
    assert_eq!(get_run(&f.store.db, &run.id).unwrap().state, "succeeded");
    assert_eq!(
        f.store
            .db
            .query_row("SELECT count(*) FROM issues", [], |r| r.get::<_, i64>(0))
            .unwrap(),
        1
    );
    assert_eq!(
        f.store
            .db
            .query_row("SELECT count(*) FROM worker_runs", [], |r| r
                .get::<_, i64>(0))
            .unwrap(),
        0
    );
}

#[test]
fn manual_overlap_stop_pause_and_failure_keep_honest_run_status() {
    use crate::jobs::execution::Report;
    let mut f = Fixture::new();
    f.create("job", 0);
    f.op(
        JobOperation::SetEnabled {
            id: "job".into(),
            if_revision: 1,
            enabled: false,
        },
        1,
    )
    .unwrap();
    let run = f.op(JobOperation::RunNow { id: "job".into() }, H).unwrap()["run"].clone();
    assert_eq!(
        f.op(JobOperation::RunNow { id: "job".into() }, H + 1)
            .unwrap()["run"]["id"],
        run["id"]
    );
    let occurrence = f
        .store
        .manual_job("named:Jobs", "job", "other", H + 1)
        .unwrap();
    assert_eq!(f.store.enqueue_job(&occurrence).unwrap().state, "skipped");
    let id = run["id"].as_str().unwrap();
    f.store.assign_job(id, "local", Some("pool")).unwrap();
    let dispatch = f.store.job_dispatches("local").unwrap().remove(0);
    f.op(
        JobOperation::Stop {
            id: "job".into(),
            run_id: id.into(),
        },
        H + 2,
    )
    .unwrap();
    assert!(f.store.job_dispatches("local").unwrap()[0].revoke);
    assert_eq!(
        get_run(&f.store.db, id).unwrap().state,
        "pending",
        "stop waits for the process acknowledgement"
    );
    let mut report = Report::pending(&dispatch);
    report.state = "released".into();
    report.finished_at = Some(H + 3);
    f.store.accept_job_report("local", &report).unwrap();
    assert_eq!(get_run(&f.store.db, id).unwrap().state, "cancelled");
    assert!(!get_job(&f.store.db, "named:Jobs", "job").unwrap().enabled);
    assert!(run["task_number"].is_null());
    let occurrence = f
        .store
        .manual_job("named:Jobs", "job", "failed", H + 4)
        .unwrap();
    let run = f.store.enqueue_job(&occurrence).unwrap();
    f.store.assign_job(&run.id, "local", Some("pool")).unwrap();
    let mut report = Report::pending(&f.store.job_dispatches("local").unwrap().remove(0));
    report.state = "failed".into();
    report.finished_at = Some(H + 5);
    report.reason = Some("Chosen model is unavailable".into());
    f.store.accept_job_report("local", &report).unwrap();
    assert_eq!(get_run(&f.store.db, &run.id).unwrap().state, "failed");
    assert_eq!(
        f.store
            .db
            .query_row("SELECT count(*) FROM issues", [], |r| r.get::<_, i64>(0))
            .unwrap(),
        0
    );
    assert!(
        !f.store
            .db
            .query_row(
                "SELECT EXISTS(SELECT 1 FROM issue_pickup_ready WHERE number=?1)",
                [run.task_number],
                |r| r.get::<_, bool>(0)
            )
            .unwrap()
    );
}

#[test]
fn job_list_includes_latest_and_active_even_after_overlap_and_deletion() {
    let mut f = Fixture::new();
    f.create("overview", 0);
    let run = f
        .op(
            JobOperation::RunNow {
                id: "overview".into(),
            },
            1,
        )
        .unwrap()["run"]
        .clone();
    let list = f
        .op(
            JobOperation::List {
                after: None,
                limit: 10,
                include_deleted: true,
            },
            2,
        )
        .unwrap();
    assert_eq!(list["jobs"][0]["last_run"]["id"], run["id"]);
    assert_eq!(list["jobs"][0]["active_run"]["id"], run["id"]);
    f.op(
        JobOperation::Stop {
            id: "overview".into(),
            run_id: run["id"].as_str().unwrap().into(),
        },
        3,
    )
    .unwrap();
    f.op(
        JobOperation::Delete {
            id: "overview".into(),
            if_revision: 1,
        },
        4,
    )
    .unwrap();
    let list = f
        .op(
            JobOperation::List {
                after: None,
                limit: 10,
                include_deleted: true,
            },
            5,
        )
        .unwrap();
    assert_eq!(list["jobs"][0]["last_run"]["state"], "cancelled");
    assert!(list["jobs"][0]["active_run"].is_null());
}

#[test]
fn job_conversations_use_saved_execution_identity_and_hide_hidden_projects() {
    let mut f = Fixture::new();
    f.create("conversation", 0);
    let run = f
        .op(
            JobOperation::RunNow {
                id: "conversation".into(),
            },
            1,
        )
        .unwrap()["run"]
        .clone();
    let id = run["id"].as_str().unwrap();
    f.store.db.execute("UPDATE scheduled_job_runs SET session_id='aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee',machine='node-one',state='running',started_at=2 WHERE id=?1",[id]).unwrap();
    let reference = format!("job:{id}");
    let saved = crate::issues::provenance::saved_run(&f.store.db, &reference)
        .unwrap()
        .unwrap();
    assert_eq!(saved["machine"], "node-one");
    assert_eq!(
        saved["actor_id"],
        "codex:aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
    );
    assert_eq!(saved["standalone"], true);
    assert_eq!(saved["number"], run["task_number"]);
    let path = f
        .root
        .join("sessions/2026/10/09/rollout-test-aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee.jsonl");
    fs::create_dir_all(path.parent().unwrap()).unwrap();
    fs::write(&path, json!({"type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"Synthetic result"}]}}).to_string()+"\n").unwrap();
    let page = crate::agent_conversations::window_page(
        &f.store.db,
        &f.root,
        &reference,
        &Default::default(),
    )
    .unwrap();
    assert_eq!(page["messages"][0]["text"], "Synthetic result");
    let peer = Fixture::new();
    peer.store.db.execute("INSERT INTO local_job_executions(run_id,generation,dispatch,report) VALUES(?1,1,?2,?3)",params![id,json!({"run":run,"node":"node-one"}).to_string(),json!({"session_id":"aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee","state":"succeeded","started_at":2,"finished_at":3}).to_string()]).unwrap();
    let remote = crate::jobs::conversation::saved(&peer.store.db, &reference)
        .unwrap()
        .unwrap();
    assert_eq!(remote["session_id"], saved["session_id"]);
    assert_eq!(remote["machine"], "node-one");
    assert_eq!(remote["state"], "succeeded");
    f.store
        .db
        .execute("UPDATE projects SET hidden_at=3 WHERE id='named:Jobs'", [])
        .unwrap();
    assert!(
        crate::issues::provenance::saved_run(&f.store.db, &reference)
            .unwrap()
            .is_none()
    );
}

fn calendar(
    f: &mut Fixture,
    command: &str,
    start: &str,
    days: usize,
    zone: &str,
    now: i64,
    cursor: Value,
) -> Result<Value> {
    let operation: JobOperation = serde_json::from_value(json!({"command":command,"start":start,"days":days,"timezone":zone,"job_id":null,"cursor":cursor})).unwrap();
    f.op(operation, now)
}
fn timestamp(s: &str) -> i64 {
    s.parse::<jiff::Timestamp>().unwrap().as_millisecond()
}

#[test]
fn calendar_uses_preview_across_zones_boundaries_and_dst() {
    for (cron, zone, start, now) in [
        (
            "0 8 * * *",
            "America/Chicago",
            "2026-12-28",
            "2026-12-01T00:00:00Z",
        ),
        (
            "0 * * * *",
            "Asia/Kathmandu",
            "2026-12-28",
            "2026-12-01T00:00:00Z",
        ),
        (
            "0 * * * *",
            "America/New_York",
            "2026-03-07",
            "2026-03-01T00:00:00Z",
        ),
        (
            "0 * * * *",
            "America/New_York",
            "2026-10-31",
            "2026-10-01T00:00:00Z",
        ),
        (
            "30 2 * * *",
            "America/New_York",
            "2026-03-07",
            "2026-03-01T00:00:00Z",
        ),
        (
            "30 1 * * *",
            "America/New_York",
            "2026-10-31",
            "2026-10-01T00:00:00Z",
        ),
        (
            "45 1 * * *",
            "Australia/Lord_Howe",
            "2026-04-04",
            "2026-04-01T00:00:00Z",
        ),
    ] {
        let mut f = Fixture::new();
        let now = timestamp(now);
        f.op(
            JobOperation::Create {
                id: "job".into(),
                definition: Definition {
                    cron: cron.into(),
                    timezone: zone.into(),
                    ..definition()
                },
                markdown: ORIGINAL.into(),
                enabled: true,
            },
            now,
        )
        .unwrap();
        let result = calendar(&mut f, "calendar", start, 7, zone, now, Value::Null).unwrap();
        let mut actual = vec![];
        for day in result["days"].as_array().unwrap() {
            let expected_items = usize::from(day["count"].as_u64().unwrap() > 0);
            assert_eq!(day["item_count"], expected_items);
            assert_eq!(day["entries"].as_array().unwrap().len(), expected_items);
            if expected_items > 0 {
                assert_eq!(day["entries"][0]["occurrence_count"], day["count"]);
            }
            let detail = calendar(
                &mut f,
                "calendar_entries",
                day["date"].as_str().unwrap(),
                1,
                zone,
                now,
                Value::Null,
            )
            .unwrap();
            assert_eq!(
                day["count"].as_u64().unwrap() as usize,
                detail["entries"].as_array().unwrap().len()
            );
            actual.extend(
                detail["entries"]
                    .as_array()
                    .unwrap()
                    .iter()
                    .map(|e| e["scheduled_at"].as_i64().unwrap()),
            );
        }
        let expected = Schedule::parse(cron, zone)
            .unwrap()
            .preview(
                result["start_at"].as_i64().unwrap() - 1,
                result["end_at"].as_i64().unwrap() - 1,
                1000,
            )
            .unwrap();
        assert_eq!(actual, expected, "{cron} {zone}");
        assert_eq!(
            f.store
                .db
                .query_row("SELECT COUNT(*) FROM scheduled_job_runs", [], |r| r
                    .get::<_, i64>(0))
                .unwrap(),
            0
        );
    }
}

#[test]
fn calendar_keeps_history_snapshots_and_actual_times_after_edit_pause_delete() {
    let mut f = Fixture::new();
    f.create("job", 0);
    let first = reserve(&mut f, 2 * H + 1234);
    let skipped = reserve(&mut f, 3 * H);
    assert_eq!(skipped.state, "skipped");
    f.store
        .db
        .execute(
            "UPDATE scheduled_job_runs SET reason='Runtime unavailable' WHERE id=?1",
            [&first.id],
        )
        .unwrap();
    f.op(
        JobOperation::Edit {
            id: "job".into(),
            if_revision: 1,
            definition: Definition {
                on_demand: false,
                debounce_seconds: None,
                auto_pull: false,
                branch: None,
                name: "Changed".into(),
                cron: "0 8 * * *".into(),
                ..definition()
            },
            markdown: None,
        },
        4 * H,
    )
    .unwrap();
    let mixed = calendar(
        &mut f,
        "calendar_entries",
        "1970-01-01",
        1,
        "UTC",
        4 * H,
        Value::Null,
    )
    .unwrap();
    let entries = mixed["entries"].as_array().unwrap();
    assert_eq!(entries.len(), 3);
    assert_eq!(entries[0]["scheduled_at"], 2 * H);
    assert_eq!(entries[0]["run"]["created_at"], 2 * H + 1234);
    assert_eq!(entries[0]["run"]["reason"], "Runtime unavailable");
    assert_eq!(entries[1]["state"], "skipped");
    assert_eq!(entries[1]["run"]["reason"], "overlap");
    assert_eq!(entries[2]["snapshot"]["definition"]["name"], "Changed");
    f.op(
        JobOperation::SetEnabled {
            id: "job".into(),
            if_revision: 2,
            enabled: false,
        },
        5 * H,
    )
    .unwrap();
    f.op(
        JobOperation::Delete {
            id: "job".into(),
            if_revision: 3,
        },
        6 * H,
    )
    .unwrap();
    f.reopen();
    let history = calendar(
        &mut f,
        "calendar_entries",
        "1970-01-01",
        1,
        "UTC",
        6 * H,
        Value::Null,
    )
    .unwrap();
    assert_eq!(history["entries"].as_array().unwrap().len(), 2);
    assert_eq!(
        history["entries"][0]["snapshot"]["definition"]["name"],
        "Schedule fixture"
    );
    let summary = calendar(
        &mut f,
        "calendar",
        "1970-01-01",
        1,
        "UTC",
        6 * H,
        Value::Null,
    )
    .unwrap();
    assert_eq!(summary["days"][0]["item_count"], 1);
    assert_eq!(summary["days"][0]["entries"][0]["occurrence_count"], 2);
    assert_eq!(
        summary["days"][0]["entries"][0]["state_counts"],
        json!({"pending":1,"skipped":1})
    );
}

#[test]
fn calendar_dense_days_are_counted_and_paginated_without_gaps() {
    let mut f = Fixture::new();
    for id in ["a", "b"] {
        f.op(
            JobOperation::Create {
                id: id.into(),
                definition: Definition {
                    cron: "* * * * *".into(),
                    ..definition()
                },
                markdown: ORIGINAL.into(),
                enabled: true,
            },
            0,
        )
        .unwrap();
    }
    let summary = calendar(&mut f, "calendar", "1970-01-02", 1, "UTC", 0, Value::Null).unwrap();
    assert_eq!(summary["days"][0]["count"], 2880);
    assert_eq!(summary["days"][0]["item_count"], 2);
    let items = summary["days"][0]["entries"].as_array().unwrap();
    assert_eq!(items.len(), 2);
    assert!(items.iter().all(|entry| entry["occurrence_count"] == 1440));
    let mut cursor = Value::Null;
    let mut keys = std::collections::BTreeSet::new();
    loop {
        let page = calendar(
            &mut f,
            "calendar_entries",
            "1970-01-02",
            1,
            "UTC",
            0,
            cursor,
        )
        .unwrap();
        let entries = page["entries"].as_array().unwrap();
        assert!(entries.len() <= 100);
        for e in entries {
            assert!(keys.insert((
                e["scheduled_at"].as_i64().unwrap(),
                e["key"].as_str().unwrap().to_string()
            )));
        }
        cursor = page["next_cursor"].clone();
        if cursor.is_null() {
            break;
        }
    }
    assert_eq!(keys.len(), 2880);
    assert!(calendar(&mut f, "calendar", "1970-01-01", 43, "UTC", 0, Value::Null).is_err());
    assert!(
        calendar(
            &mut f,
            "calendar",
            "1970-01-01",
            1,
            "Invalid/Zone",
            0,
            Value::Null
        )
        .is_err()
    );
}

#[test]
fn calendar_groups_history_and_upcoming_by_job_without_hiding_other_jobs() {
    let mut f = Fixture::new();
    f.create("hourly", 0);
    let first = reserve(&mut f, H);
    reserve(&mut f, 2 * H); // Skipped because the first execution is still pending.
    f.store
        .db
        .execute(
            "UPDATE scheduled_job_runs SET state='failed' WHERE id=?1",
            [&first.id],
        )
        .unwrap();
    f.create("other", 2 * H);
    let result = calendar(
        &mut f,
        "calendar",
        "1970-01-01",
        1,
        "UTC",
        2 * H,
        Value::Null,
    )
    .unwrap();
    let day = &result["days"][0];
    assert_eq!(day["count"], 44);
    assert_eq!(day["item_count"], 2);
    let items = day["entries"].as_array().unwrap();
    assert_eq!(items.len(), 2);
    let hourly = items
        .iter()
        .find(|item| item["snapshot"]["job_id"] == "hourly")
        .unwrap();
    assert_eq!(hourly["occurrence_count"], 23);
    assert_eq!(
        hourly["state_counts"],
        json!({"failed":1,"skipped":1,"scheduled":21})
    );
    assert_eq!(hourly["scheduled_at"], H);
    assert_eq!(hourly["last_at"], 23 * H);
    let detail = calendar(
        &mut f,
        "calendar_entries",
        "1970-01-01",
        1,
        "UTC",
        2 * H,
        Value::Null,
    )
    .unwrap();
    assert_eq!(detail["entries"].as_array().unwrap().len(), 44);
    f.create("third", 2 * H);
    f.create("fourth", 2 * H);
    let summary = calendar(
        &mut f,
        "calendar",
        "1970-01-01",
        1,
        "UTC",
        2 * H,
        Value::Null,
    )
    .unwrap();
    assert_eq!(summary["days"][0]["item_count"], 4);
    assert_eq!(summary["days"][0]["entries"].as_array().unwrap().len(), 3);
}

#[test]
fn calendar_filters_are_read_only_scoped_and_history_range_is_indexed() {
    let mut f = Fixture::new();
    f.create("a", 0);
    f.create("b", 0);
    let op = |id: &str| {
        serde_json::from_value::<JobOperation>(json!({"command":"calendar","start":"1970-01-02","days":1,"timezone":"UTC","job_id":id,"cursor":null})).unwrap()
    };
    assert_eq!(f.op(op("a"), 0).unwrap()["days"][0]["count"], 24);
    f.store
        .db
        .execute(
            "INSERT INTO projects(id,name,next_number) VALUES('named:Elsewhere','Elsewhere',1)",
            [],
        )
        .unwrap();
    f.store
        .db
        .execute(
            "UPDATE scheduled_jobs SET project_id='named:Elsewhere' WHERE id='b'",
            [],
        )
        .unwrap();
    assert!(f.op(op("b"), 0).is_err());
    assert_eq!(
        calendar(&mut f, "calendar", "1970-01-02", 1, "UTC", 0, Value::Null).unwrap()["days"][0]["count"],
        24
    );
    let plan=f.store.db.query_collect("EXPLAIN QUERY PLAN SELECT id FROM scheduled_job_runs WHERE project_id='named:Jobs' AND scheduled_at>=0 AND scheduled_at<86400000 ORDER BY scheduled_at,id LIMIT 101",[],|r|r.get::<_,String>(3)).unwrap().join(" ");
    assert!(plan.contains("scheduled_job_calendar"), "{plan}");
    assert!(!plan.contains("TEMP B-TREE"), "{plan}");
    assert!(!op("a").writes());
}

#[test]
fn calendar_history_cursor_handles_equal_times_and_deleted_jobs() {
    let mut f = Fixture::new();
    f.create("job", 0);
    for i in 0..205 {
        let occurrence = f
            .store
            .manual_job("named:Jobs", "job", &format!("manual-{i}"), H)
            .unwrap();
        let run = f.store.enqueue_job(&occurrence).unwrap();
        f.store.db.execute("UPDATE scheduled_job_runs SET state='succeeded',started_at=?2,finished_at=?3 WHERE id=?1",params![run.id,H+500,H+1500]).unwrap();
    }
    f.op(
        JobOperation::Delete {
            id: "job".into(),
            if_revision: 1,
        },
        2 * H,
    )
    .unwrap();
    let mut cursor = Value::Null;
    let mut ids = std::collections::BTreeSet::new();
    for expected in [100, 100, 5] {
        let page = calendar(
            &mut f,
            "calendar_entries",
            "1970-01-01",
            1,
            "UTC",
            2 * H,
            cursor,
        )
        .unwrap();
        let entries = page["entries"].as_array().unwrap();
        assert_eq!(entries.len(), expected);
        for e in entries {
            assert_eq!(e["run"]["started_at"], H + 500);
            assert_eq!(e["run"]["finished_at"], H + 1500);
            assert!(ids.insert(e["key"].as_str().unwrap().to_owned()));
        }
        cursor = page["next_cursor"].clone();
    }
    assert!(cursor.is_null());
    assert_eq!(ids.len(), 205);
}

#[test]
fn machine_targets_are_optional_ordered_and_validated() {
    let legacy = serde_json::to_value(definition()).unwrap();
    assert!(legacy.get("all_machines").is_none());
    let mut conflicting = legacy.clone();
    conflicting["all_machines"] = json!(true);
    conflicting["machines"] = json!(["node-a"]);
    assert!(
        serde_json::from_value::<Definition>(conflicting)
            .unwrap()
            .validate()
            .is_err()
    );
    assert!(legacy.get("machines").is_none());
    for machines in [json!(["node-a", "node-b"]), json!([])] {
        let mut value = legacy.clone();
        value["machines"] = machines.clone();
        let d: Definition = serde_json::from_value(value).unwrap();
        d.validate().unwrap();
        if machines.as_array().unwrap().len() > 0 {
            assert_eq!(serde_json::to_value(d).unwrap()["machines"], machines);
        }
    }
    for machines in [
        json!(["same", "same"]),
        json!([""]),
        json!([" padded "]),
        json!(["bad\nnode"]),
    ] {
        let mut value = legacy.clone();
        value["machines"] = machines;
        let d: Definition = serde_json::from_value(value).unwrap();
        assert!(d.validate().is_err());
    }
}

#[test]
fn selected_machine_mode_requires_an_explicit_nonempty_subset() {
    let legacy = serde_json::to_value(definition()).unwrap();
    assert!(legacy.get("each_machine").is_none());
    for (machines, all, valid) in [
        (json!([]), false, false),
        (json!(["a", "b"]), false, true),
        (json!(["a"]), true, false),
        (json!(["a", "a"]), false, false),
    ] {
        let mut value = legacy.clone();
        value["each_machine"] = json!(true);
        value["machines"] = machines;
        value["all_machines"] = json!(all);
        let definition: Definition = serde_json::from_value(value).unwrap();
        assert_eq!(definition.validate().is_ok(), valid);
    }
}

#[test]
fn runs_include_commands_and_schedules_but_only_schedules_appear_in_jobs_and_calendar() {
    let mut f = Fixture::new();
    f.create("schedule", 0);
    let read = |v| serde_json::from_value(v).unwrap();
    f.op(
        read(
            json!({"command":"submit","id":"probe","execution":{"program":"uname","args":["-s"]}}),
        ),
        H,
    )
    .unwrap();
    f.op(
        JobOperation::RunNow {
            id: "schedule".into(),
        },
        H,
    )
    .unwrap();
    let jobs = f.op(read(json!({"command":"list","limit":1})), H).unwrap();
    assert_eq!(jobs["jobs"][0]["id"], "schedule");
    assert!(jobs["next_cursor"].is_null());
    let first = f.op(read(json!({"command":"runs","limit":1})), H).unwrap();
    let second = f
        .op(
            read(json!({"command":"runs","limit":1,"before":first["next_cursor"]})),
            H,
        )
        .unwrap();
    let ids: Vec<_> = [&first, &second]
        .into_iter()
        .map(|page| page["runs"][0]["snapshot"]["job_id"].as_str().unwrap())
        .collect();
    assert!(ids.contains(&"schedule") && ids.contains(&"probe"));
    assert_ne!(first["runs"][0]["id"], second["runs"][0]["id"]);
    assert!(second["next_cursor"].is_null());
    for command in ["calendar", "calendar_entries"] {
        let calendar = f
            .op(
                read(json!({"command":command,"start":"1970-01-01","days":1,"timezone":"UTC"})),
                H,
            )
            .unwrap();
        assert!(!calendar.to_string().contains("probe"), "{calendar}");
    }
}

#[test]
fn watch_jobs_are_named_unscheduled_pinned_and_content_bound() {
    let mut f = Fixture::new();
    let mut definition = definition();
    definition.on_demand = true;
    definition.cron.clear();
    f.op(
        JobOperation::Create {
            id: "watch-docs".into(),
            definition: definition.clone(),
            markdown: crate::jobs::watch::PROMPT.into(),
            enabled: true,
        },
        1000,
    )
    .unwrap();
    assert!(f.store.due_jobs(H, 100).unwrap().is_empty());
    let next = f
        .op(
            JobOperation::Next {
                id: "watch-docs".into(),
                after: 1000,
                through: H,
                limit: 10,
            },
            1001,
        )
        .unwrap();
    assert_eq!(next["occurrences"], json!([]));
    assert!(
        f.op(
            JobOperation::RunNow {
                id: "watch-docs".into()
            },
            1002
        )
        .is_err()
    );
    let batch = crate::jobs::watch::Batch {
        machine: "this-machine".into(),
        checkout: "/checkout".into(),
        scope: "docs".into(),
        branch: "refs/heads/main".into(),
        head: "a".repeat(40),
        tree: "b".repeat(40),
        index: "c".repeat(64),
    };
    let first = f
        .op(
            JobOperation::WatchRun {
                id: "watch-docs".into(),
                batch: batch.clone(),
            },
            1003,
        )
        .unwrap();
    let again = f
        .op(
            JobOperation::WatchRun {
                id: "watch-docs".into(),
                batch: batch.clone(),
            },
            1004,
        )
        .unwrap();
    assert_eq!(first["run"]["id"], again["run"]["id"]);
    assert_eq!(first["run"]["target_machine"], "this-machine");
    assert_eq!(first["run"]["watch"]["scope"], "docs");
    let mut changed = batch;
    changed.tree = "d".repeat(40);
    let mut req = request(JobOperation::WatchRun {
        id: "watch-docs".into(),
        batch: changed,
    });
    req.request_id = request(JobOperation::WatchRun {
        id: "watch-docs".into(),
        batch: serde_json::from_value(first["run"]["watch"].clone()).unwrap(),
    })
    .request_id;
    assert!(f.store.execute_job_at(&req, 1005).is_err());
    definition.cron = "* * * * *".into();
    assert!(definition.validate().is_err());
}

#[test]
fn watch_batches_wait_for_the_previous_execution_to_finish() {
    let mut f = Fixture::new();
    let mut definition = definition();
    definition.on_demand = true;
    definition.cron.clear();
    for id in ["first-watch", "second-watch"] {
        f.op(
            JobOperation::Create {
                id: id.into(),
                definition: definition.clone(),
                markdown: crate::jobs::watch::PROMPT.into(),
                enabled: true,
            },
            1000,
        )
        .unwrap();
    }
    let batch = crate::jobs::watch::Batch {
        machine: "this-machine".into(),
        checkout: "/checkout".into(),
        scope: "docs".into(),
        branch: "refs/heads/main".into(),
        head: "a".repeat(40),
        tree: "b".repeat(40),
        index: "c".repeat(64),
    };
    let first = f
        .op(
            JobOperation::WatchRun {
                id: "first-watch".into(),
                batch: batch.clone(),
            },
            1001,
        )
        .unwrap();
    let run = first["run"]["id"].as_str().unwrap();
    let mut next = batch;
    next.tree = "d".repeat(40);
    for at in [1002, 1004] {
        for id in ["first-watch", "second-watch"] {
            assert!(
                f.op(
                    JobOperation::WatchRun {
                        id: id.into(),
                        batch: next.clone()
                    },
                    at
                )
                .is_err()
            );
        }
        if at == 1002 {
            f.store
                .start_job_run(run, "this-machine", "session", 1003)
                .unwrap();
        }
    }
    f.store
        .finish_job_run(run, "succeeded", None, 1005)
        .unwrap();
    let second = f
        .op(
            JobOperation::WatchRun {
                id: "second-watch".into(),
                batch: next,
            },
            1006,
        )
        .unwrap();
    assert_eq!(second["run"]["state"], "pending");
    assert_ne!(second["run"]["id"], run);
}

#[test]
fn watch_debounce_setting_is_validated_and_revisioned() {
    let mut f = Fixture::new();
    let mut d = definition();
    assert!(
        serde_json::to_value(&d)
            .unwrap()
            .get("debounce_seconds")
            .is_none()
    );
    d.branch = Some("main".into());
    assert!(d.validate().is_err());
    d.branch = None;
    d.auto_pull = true;
    assert!(d.validate().is_err());
    d.auto_pull = false;
    d.debounce_seconds = Some(420);
    assert!(d.validate().is_err(), "Debounce belongs to watch jobs");
    d.on_demand = true;
    d.auto_pull = true;
    d.cron.clear();
    for branch in [
        "",
        "--detach",
        "HEAD",
        "../main",
        "bad branch",
        "refs/heads/main",
    ] {
        d.branch = Some(branch.into());
        assert!(d.validate().is_err(), "{branch}");
    }
    d.branch = Some("main".into());
    d.validate().unwrap();
    f.op(
        JobOperation::Create {
            id: "saved-debounce".into(),
            definition: d.clone(),
            markdown: crate::jobs::watch::PROMPT.into(),
            enabled: true,
        },
        1000,
    )
    .unwrap();
    d.debounce_seconds = Some(0);
    assert!(d.validate().is_err());
    d.debounce_seconds = Some(600);
    d.branch = Some("release/docs".into());
    d.auto_pull = false;
    f.op(
        JobOperation::Edit {
            id: "saved-debounce".into(),
            if_revision: 1,
            definition: d,
            markdown: None,
        },
        1001,
    )
    .unwrap();
    f.reopen();
    let current = f
        .op(
            JobOperation::View {
                id: "saved-debounce".into(),
            },
            1002,
        )
        .unwrap();
    assert_eq!(
        current["job"]["snapshot"]["definition"]["debounce_seconds"],
        600
    );
    assert!(
        current["job"]["snapshot"]["definition"]
            .get("auto_pull")
            .is_none()
    );
    let original = f
        .op(
            JobOperation::Revision {
                id: "saved-debounce".into(),
                revision: 1,
            },
            1003,
        )
        .unwrap();
    assert_eq!(original["snapshot"]["definition"]["debounce_seconds"], 420);
    assert_eq!(original["snapshot"]["definition"]["auto_pull"], true);
    assert_eq!(original["snapshot"]["definition"]["branch"], "main");
    assert_eq!(
        current["job"]["snapshot"]["definition"]["branch"],
        "release/docs"
    );
}
