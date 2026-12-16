use super::*;

#[path = "event_log_tests.rs"]
mod event_log;
#[path = "job_summary_tests.rs"]
mod job_summary;
#[path = "publishing_tests.rs"]
mod publishing;
#[path = "retention_tests.rs"]
mod retention_tests;

struct Fixture(std::path::PathBuf);
impl Fixture {
    fn new() -> Self {
        let root = std::env::temp_dir().join(format!(
            "hb-distributed-{}",
            crate::issues::worker::random_id().unwrap()
        ));
        std::fs::create_dir_all(&root).unwrap();
        Self(root)
    }
    fn db(&self) -> Connection {
        crate::issues::Store::open(&self.0.join("issues.db"))
            .unwrap()
            .into_database()
    }
    fn context(&self, node: &str) -> super::super::context::Context {
        super::super::context::Context {
            home: self.0.clone(),
            state: self.0.clone(),
            desired: self.0.join("desired.json"),
            binary: std::env::current_exe().unwrap(),
            path: self.0.join("issues.db"),
            node: node.into(),
            stop: std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false)),
        }
    }
}
impl Drop for Fixture {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

type EventHistory = std::collections::BTreeMap<String, Value>;

fn event_history(db: &Connection) -> EventHistory {
    // Old peer-only rows can need creation aliases; avoid one durable commit
    // per row while collecting the private rehearsal's history snapshot.
    let snapshot = db.unchecked_transaction().unwrap();
    let mut history = EventHistory::new();
    for row in replica::rows(&snapshot, "SELECT * FROM events", &[]).unwrap() {
        let mut fact = Revision {
            protocol: PROTOCOL,
            origin: String::new(),
            clock: 0,
            table: "events".into(),
            before: None,
            after: Some(row),
            resource: None,
            archive: None,
        };
        identity::normalize(&snapshot, &mut fact).unwrap();
        let row = fact.after.unwrap();
        let id = row["id"].as_str().unwrap().to_owned();
        assert!(
            history.insert(id, row).is_none(),
            "Duplicate event identity"
        );
    }
    snapshot.commit().unwrap();
    history
}

fn expected_event_history(db: &Connection) -> EventHistory {
    // Peers can legitimately gain controller history missing from their legacy
    // copy. Retain local history and reconcile each known canonical event.
    let mut history = event_history(db);
    for saved in replica::rows(
        db,
        "SELECT entity FROM distributed_fields WHERE table_name='events' AND field='@alive'",
        &[],
    )
    .unwrap()
    {
        let key: Value = serde_json::from_str(saved["entity"].as_str().unwrap()).unwrap();
        let id = key["id"].as_str().unwrap().to_owned();
        match projection::row(db, "events", &key).unwrap() {
            Some(row) => {
                history.insert(id, row);
            }
            None => {
                history.remove(&id);
            }
        }
    }
    history
}

fn assert_event_history(db: &Connection, expected: &EventHistory) {
    let actual = event_history(db);
    let changed: Vec<_> = expected
        .iter()
        .filter(|(id, row)| actual.get(*id) != Some(*row))
        .take(5)
        .map(|(id, _)| id)
        .collect();
    let unexpected: Vec<_> = actual
        .keys()
        .filter(|id| !expected.contains_key(*id))
        .take(5)
        .collect();
    assert!(
        changed.is_empty() && unexpected.is_empty(),
        "Event history differs: expected {}, actual {}; missing/changed {changed:?}; unexpected {unexpected:?}",
        expected.len(),
        actual.len()
    );
}

#[test]
#[ignore = "Preflight an explicitly supplied database using a private local backup"]
fn preflight_existing_store_without_changing_the_source() {
    use std::os::unix::fs::PermissionsExt;
    use std::path::Path;
    fn copy_resources(source: &Path, destination: &Path) {
        if !source.exists() {
            return;
        }
        std::fs::create_dir_all(destination).unwrap();
        std::fs::set_permissions(destination, std::fs::Permissions::from_mode(0o700)).unwrap();
        for entry in std::fs::read_dir(source).unwrap() {
            let entry = entry.unwrap();
            let target = destination.join(entry.file_name());
            let kind = entry.file_type().unwrap();
            if kind.is_dir() {
                copy_resources(&entry.path(), &target);
            } else if kind.is_file() {
                std::fs::hard_link(entry.path(), target).unwrap();
            } else {
                panic!("Unexpected resource file type");
            }
        }
    }
    let source = std::path::PathBuf::from(
        std::env::var_os("HEY_BOSS_SYNC_PREFLIGHT_DB").expect("Set HEY_BOSS_SYNC_PREFLIGHT_DB"),
    );
    let f = Fixture::new();
    std::fs::set_permissions(&f.0, std::fs::Permissions::from_mode(0o700)).unwrap();
    let original = crate::issues::Store::open_read_connection(&source).unwrap();
    let snapshot = original.read_transaction().unwrap();
    // BEGIN DEFERRED alone does not pin a WAL snapshot. Read first so ongoing
    // production writes cannot repeatedly restart the private backup.
    snapshot
        .query_row("SELECT count(*) FROM sqlite_master", [], |r| {
            r.get::<_, i64>(0)
        })
        .unwrap();
    crate::issues::archive::backup_store(&snapshot, &f.0.join("issues.db")).unwrap();
    snapshot.commit().unwrap();
    drop(original);
    // A saved shadow rehearsal can resume without repeating its full backfill.
    // Copy the append-only journal after the application snapshot so it covers
    // every already-exported checkpoint, just as independent recovery requires.
    let journal = source.with_extension("sync.db");
    if journal.exists() {
        let saved =
            Connection::open_with_flags(&journal, rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY)
                .unwrap();
        let snapshot = saved.read_transaction().unwrap();
        snapshot
            .query_row("SELECT count(*) FROM sqlite_master", [], |r| {
                r.get::<_, i64>(0)
            })
            .unwrap();
        snapshot
            .backup("main", f.0.join("issues.sync.db"), None)
            .unwrap();
        snapshot.commit().unwrap();
    }
    eprintln!("Preflight private snapshot copied");
    for extension in ["attachments", "jobs"] {
        copy_resources(
            &source.with_extension(extension),
            &f.0.join("issues.db").with_extension(extension),
        );
    }
    let db = f.db();
    let node: String = db
        .query_row("SELECT node FROM fleet_meta", [], |r| r.get(0))
        .unwrap();
    let count = |table| {
        db.query_row(&format!("SELECT count(*) FROM {table}"), [], |r| {
            r.get::<_, i64>(0)
        })
        .unwrap()
    };
    let before = [
        count("projects"),
        count("issues"),
        count("comments"),
        count("events"),
    ];
    install(&db, &node).unwrap();
    // Refresh capture/index additions when validating a prepared shadow copy.
    db.execute_batch(SCHEMA).unwrap();
    capture::install(&db).unwrap();
    let ctx = f.context(&node);
    let controller: String = db
        .query_row(
            "SELECT controller FROM distributed_meta WHERE id=1",
            [],
            |r| r.get(0),
        )
        .unwrap();
    let is_controller = controller == node;
    let slot: u16 = db
        .query_row(
            "SELECT coalesce((SELECT slot FROM distributed_members WHERE node=?1),0)",
            [&node],
            |r| r.get(0),
        )
        .unwrap();
    assert!(
        is_controller || slot != 0,
        "Peer rehearsal requires its existing enrollment"
    );
    activation::enroll(&ctx, &node, slot).unwrap();
    let mut engine = hey_boss_sync::Engine::open(&ctx.path.with_extension("sync.db")).unwrap();
    let start = std::time::Instant::now();
    for page in 0..100_000 {
        archives::prepare(&db, &mut engine).unwrap();
        let done = baseline(&db, &mut engine, is_controller).unwrap();
        capture_all(&db, &mut engine);
        if page % 100 == 0 {
            eprintln!(
                "Preflight page {page}, {} records, {:?}",
                engine.head().unwrap(),
                start.elapsed()
            );
        }
        if done {
            break;
        }
        assert!(page < 99_999, "Preflight did not converge");
    }
    if is_controller {
        db.execute(
            "UPDATE distributed_members SET ready=1 WHERE node=?1",
            [&node],
        )
        .unwrap();
    }
    capture_all(&db, &mut engine);
    drop(engine);
    let expected_events = expected_event_history(&db);
    let probe = db.unchecked_transaction().unwrap();
    probe
        .execute("UPDATE distributed_meta SET active=1", [])
        .unwrap();
    materialize::apply(&probe).unwrap();
    let rejected = replica::rows(&probe, "SELECT table_name,reason,count(*) AS affected FROM distributed_rejections GROUP BY table_name,reason LIMIT 10", &[]).unwrap();
    if !rejected.is_empty() {
        eprintln!(
            "Preflight initial projection diagnostics: {}",
            serde_json::to_string(&rejected).unwrap()
        );
    }
    probe.rollback().unwrap();
    let cutover = std::time::Instant::now();
    eprintln!("Preflight starting activation after {:?}", start.elapsed());
    activation::activate(&ctx).unwrap();
    eprintln!("Preflight activation completed in {:?}", cutover.elapsed());
    let after = [
        count("projects"),
        count("issues"),
        count("comments"),
        count("events"),
    ];
    assert_eq!(&before[..3], &after[..3]);
    assert_event_history(&db, &expected_events);
    eprintln!(
        "Preflight passed in {:?}; projects/tasks/comments/events: {after:?}",
        start.elapsed()
    );
}

fn seed(db: &Connection) {
    db.execute_batch("INSERT INTO projects(id,name,next_number) VALUES('p','Project',2);
        INSERT INTO agents VALUES('human:test','{}',0);
        INSERT INTO issues(project_id,number,title,body,state,created_by,created_at,updated_at,version,labels)
        VALUES('p',1,'Task','Original requirements','open','human:test',1,1,1,'[]');").unwrap();
}

#[test]
fn worker_execution_upgrade_republishes_settings_and_captures_resets() {
    let fa = Fixture::new();
    let a = fa.db();
    install(&a, "a").unwrap();
    let fb = Fixture::new();
    let b = fb.db();
    install(&b, "b").unwrap();
    for (db, node) in [(&a, "a"), (&b, "b")] {
        db.execute("UPDATE fleet_meta SET node=?1,role='peer'", [node])
            .unwrap();
        db.execute("UPDATE distributed_meta SET active=1", [])
            .unwrap();
        // Reproduce enrolled machines whose triggers predate this column.
        for operation in ["INSERT", "UPDATE", "DELETE"] {
            let name = format!("distributed_capture_project_settings_{operation}");
            let sql: String = db
                .query_row(
                    "SELECT sql FROM sqlite_master WHERE name=?1",
                    [&name],
                    |r| r.get(0),
                )
                .unwrap();
            let sql = sql
                .replace(",'worker_execution',NEW.\"worker_execution\"", "")
                .replace(",'worker_execution',OLD.\"worker_execution\"", "")
                .replace(
                    " AND OLD.\"worker_execution\" IS NEW.\"worker_execution\"",
                    "",
                );
            db.execute_batch(&format!("DROP TRIGGER {name}; {sql};"))
                .unwrap();
        }
    }
    let mut ea = hey_boss_sync::Engine::open(&fa.0.join("sync.db")).unwrap();
    let mut eb = hey_boss_sync::Engine::open(&fb.0.join("sync.db")).unwrap();
    seed(&a);
    a.execute(
        "INSERT INTO project_settings(project_id,prompt,version) VALUES('p','Instructions',18)",
        [],
    )
    .unwrap();
    capture_all(&a, &mut ea);
    transfer(&ea, &mut eb);
    capture_all(&b, &mut eb);
    let execution = r#"{"model":"gpt-6-astra","reasoning":"medium","permissions":"yolo"}"#;
    a.execute(
        "UPDATE project_settings SET worker_execution=?1 WHERE project_id='p'",
        [execution],
    )
    .unwrap();
    install(&a, "a").unwrap();
    let pending: i64 = a.query_row("SELECT count(*) FROM distributed_outbox WHERE clock>(SELECT exported FROM distributed_meta)", [], |r| r.get(0)).unwrap();
    assert_eq!(
        pending, 1,
        "upgrade must publish the previously omitted choice"
    );
    install(&a, "a").unwrap();
    assert_eq!(a.query_row("SELECT count(*) FROM distributed_outbox WHERE clock>(SELECT exported FROM distributed_meta)", [], |r| r.get::<_,i64>(0)).unwrap(), pending, "repair is idempotent");
    // The unconfigured peer upgrades later; its default must not undo YOLO.
    b.execute("UPDATE distributed_meta SET clock=clock+1000", [])
        .unwrap();
    install(&b, "b").unwrap();
    capture_all(&b, &mut eb);
    capture_all(&a, &mut ea);
    transfer(&ea, &mut eb);
    capture_all(&b, &mut eb);
    transfer(&eb, &mut ea);
    capture_all(&a, &mut ea);
    for db in [&a, &b] {
        assert_eq!(
            db.query_row(
                "SELECT worker_execution FROM project_settings WHERE project_id='p'",
                [],
                |r| r.get::<_, String>(0)
            )
            .unwrap(),
            execution
        );
    }
    let inherited = r#"{"model":"","reasoning":"","permissions":""}"#;
    b.execute(
        "UPDATE project_settings SET worker_execution=?1 WHERE project_id='p'",
        [inherited],
    )
    .unwrap();
    capture_all(&b, &mut eb);
    transfer(&eb, &mut ea);
    capture_all(&a, &mut ea);
    assert_eq!(
        a.query_row(
            "SELECT worker_execution FROM project_settings WHERE project_id='p'",
            [],
            |r| r.get::<_, String>(0)
        )
        .unwrap(),
        inherited
    );
}

#[test]
fn remote_retry_cooldown_follows_the_attempt_between_machines() {
    let fa = Fixture::new();
    let a = fa.db();
    install(&a, "a").unwrap();
    let fb = Fixture::new();
    let b = fb.db();
    install(&b, "b").unwrap();
    for (db, node) in [(&a, "a"), (&b, "b")] {
        db.execute("UPDATE fleet_meta SET node=?1,role='peer'", [node])
            .unwrap();
        db.execute("UPDATE distributed_meta SET active=1", [])
            .unwrap();
    }
    let mut ea = hey_boss_sync::Engine::open(&fa.0.join("sync.db")).unwrap();
    let mut eb = hey_boss_sync::Engine::open(&fb.0.join("sync.db")).unwrap();
    seed(&a);
    let finished = crate::issues::worker::now();
    a.execute("INSERT INTO worker_runs(id,project_id,issue_number,job,actor_id,state,owner_pid,owner_start,machine,started_at,updated_at,finished_at,retry_at,retry_count) VALUES('retry-a','p',1,'{}','human:test','blocked',100,'synthetic','a',?1,?1,?1,?2,4)", rusqlite::params![finished,finished+240_000]).unwrap();
    capture_all(&a, &mut ea);
    transfer(&ea, &mut eb);
    capture_all(&b, &mut eb);
    let ready = |db: &Connection| {
        db.query_row(
            "SELECT EXISTS(SELECT 1 FROM issue_pickup_ready WHERE project_id='p' AND number=1)",
            [],
            |r| r.get::<_, bool>(0),
        )
        .unwrap()
    };
    assert!(!ready(&a));
    assert!(!ready(&b), "moving to another host must not bypass backoff");
    assert_eq!(
        b.query_row("SELECT count(*) FROM worker_runs", [], |r| r
            .get::<_, i64>(0))
            .unwrap(),
        0,
        "history must not import process ownership"
    );
    let retry: (i64, i64) = b.query_row("SELECT json_extract(payload,'$.retry_at'),json_extract(payload,'$.retry_count') FROM distributed_attempts WHERE id='retry-a'", [], |r| Ok((r.get(0)?,r.get(1)?))).unwrap();
    assert_eq!(retry, (finished + 240_000, 4));

    // Only retry metadata changes; the terminal attempt itself is unchanged.
    a.execute("UPDATE worker_runs SET retry_at=0 WHERE id='retry-a'", [])
        .unwrap();
    capture_all(&a, &mut ea);
    transfer(&ea, &mut eb);
    capture_all(&b, &mut eb);
    assert!(ready(&a));
    assert!(ready(&b), "an expired deadline must release remote pickup");
    a.execute(
        "UPDATE worker_runs SET retry_at=?1 WHERE id='retry-a'",
        [finished + 3_600_000],
    )
    .unwrap();
    capture_all(&a, &mut ea);
    transfer(&ea, &mut eb);
    capture_all(&b, &mut eb);
    assert!(
        !ready(&b),
        "provider retry deadlines must survive replication"
    );

    // Explicitly reopening on the receiving host releases the remote cooldown.
    let project = crate::issues::Project {
        id: "p".into(),
        name: "Project".into(),
    };
    let actor = crate::issues::identity::resolve(Some("human:boss"), "b", &fb.0).unwrap();
    let mut store = crate::issues::Store::open(&fb.0.join("issues.db")).unwrap();
    store.execute(&serde_json::from_value(serde_json::json!({"version":1,"project":project,"actor":actor,"request_id":"remote-reopen","operation":{"action":"reopen","number":1}})).unwrap()).unwrap();
    assert!(
        ready(&b),
        "explicit reopen must release a remote retry hold"
    );
    capture_all(&b, &mut eb);
    transfer(&eb, &mut ea);
    capture_all(&a, &mut ea);
    assert!(ready(&a), "reopen must release the originating host too");
}

#[test]
fn remote_retry_cooldown_upgrade_preserves_pending_deadlines() {
    let f = Fixture::new();
    let db = f.db();
    install(&db, "a").unwrap();
    seed(&db);
    // An enrolled store with the old trigger has no retry fields in its history.
    db.execute_batch("DROP TRIGGER distributed_capture_worker_runs_UPDATE;
        CREATE TRIGGER distributed_capture_worker_runs_UPDATE AFTER UPDATE OF state ON worker_runs BEGIN SELECT 1; END;").unwrap();
    db.execute("INSERT INTO worker_runs(id,project_id,issue_number,job,actor_id,state,owner_pid,owner_start,machine,started_at,updated_at,finished_at,retry_at,retry_count) VALUES('pending','p',1,'{}','human:test','failed',100,'synthetic','a',1,1,1,9000000000000,7)", []).unwrap();
    db.execute("DELETE FROM distributed_outbox", []).unwrap();
    install(&db, "a").unwrap();
    let row: Value = serde_json::from_str(
        &db.query_row(
            "SELECT after_json FROM distributed_outbox WHERE table_name='worker_runs'",
            [],
            |r| r.get::<_, String>(0),
        )
        .unwrap(),
    )
    .unwrap();
    assert_eq!(row["retry_at"], 9_000_000_000_000_i64);
    assert_eq!(row["retry_count"], 7);
    assert_eq!(row["retry_allowed"], 0);
    db.execute("DELETE FROM distributed_outbox", []).unwrap();
    install(&db, "a").unwrap();
    assert_eq!(
        db.query_row("SELECT count(*) FROM distributed_outbox", [], |r| r
            .get::<_, i64>(0))
            .unwrap(),
        0,
        "migration is idempotent"
    );
    db.execute(
        "UPDATE worker_runs SET retry_allowed=1 WHERE id='pending'",
        [],
    )
    .unwrap();
    let row: Value = serde_json::from_str(
        &db.query_row(
            "SELECT after_json FROM distributed_outbox WHERE table_name='worker_runs'",
            [],
            |r| r.get::<_, String>(0),
        )
        .unwrap(),
    )
    .unwrap();
    assert_eq!(
        row["retry_allowed"], 1,
        "retry-only changes must be captured after upgrade"
    );
}

#[test]
fn remote_retry_cooldown_uses_latest_history_and_legacy_defaults() {
    let f = Fixture::new();
    let db = f.db();
    install(&db, "a").unwrap();
    seed(&db);
    let finished = crate::issues::worker::now();
    db.execute("INSERT INTO distributed_attempts VALUES('remote','b','p',1,'blocked',?1,?1,'Waiting for a prerequisite','{}')", [finished]).unwrap();
    let ready = || {
        db.query_row(
            "SELECT EXISTS(SELECT 1 FROM issue_pickup_ready WHERE project_id='p' AND number=1)",
            [],
            |r| r.get::<_, bool>(0),
        )
        .unwrap()
    };
    assert!(
        !ready(),
        "old peers still get the existing five-minute fallback"
    );
    db.execute("UPDATE distributed_attempts SET state='cancelled'", [])
        .unwrap();
    assert!(
        ready(),
        "old-peer cancellations must not acquire a new cooldown"
    );
    db.execute("UPDATE distributed_attempts SET state='blocked',finished_at=1,summary='Codex needs input or approval: confirm'", []).unwrap();
    assert!(!ready(), "approval waits are not released by time alone");
    db.execute("INSERT INTO worker_runs(id,project_id,issue_number,job,actor_id,state,owner_pid,owner_start,machine,started_at,updated_at,finished_at,retry_at) VALUES('local','p',1,'{}','human:test','failed',100,'synthetic','a',?1,?1,?1,0)", [finished+1]).unwrap();
    assert!(
        ready(),
        "newer local history supersedes an older remote hold"
    );
    db.execute(
        "INSERT INTO distributed_attempts VALUES('local','a','p',1,'failed',?1,?1,'','{}')",
        [finished + 1],
    )
    .unwrap();
    assert!(ready(), "a local row wins over its stale replicated copy");
    assert_eq!(
        db.query_row(
            "SELECT count(*) FROM worker_retry_history WHERE id='local'",
            [],
            |r| r.get::<_, i64>(0)
        )
        .unwrap(),
        1
    );
}

fn capture_all(db: &Connection, engine: &mut hey_boss_sync::Engine) {
    while export(db, engine).unwrap() > 0 {}
    while import(db, engine).unwrap() > 0 {}
}

#[test]
fn reused_logical_revision_converges_and_does_not_block_the_journal() {
    use serde_json::json;
    let fact = |clock, metadata: &str, last_seen| Revision {
        protocol: PROTOCOL,
        origin: "same-machine".into(),
        clock,
        table: "agents".into(),
        before: None,
        after: Some(json!({"id":"human:resume-test","metadata":metadata,"last_seen":last_seen})),
        resource: None,
        archive: None,
    };
    let first = fact(5, r#"{"name":"A"}"#, 1);
    let second = fact(5, r#"{"name":"Z"}"#, 2);
    let newer = fact(6, r#"{"name":"B"}"#, 3);
    for order in [[&first, &second], [&second, &first]] {
        let fixture = Fixture::new();
        let db = fixture.db();
        install(&db, "test").unwrap();
        db.execute_batch("UPDATE distributed_meta SET active=1; UPDATE fleet_meta SET role='peer'")
            .unwrap();
        let mut engine = hey_boss_sync::Engine::open(&fixture.0.join("sync.db")).unwrap();
        // One side has already projected its own revision when the conflicting
        // revision arrives, as on the live fleet. Replaying either is harmless.
        for revision in order {
            engine
                .put(&serde_json::to_string(revision).unwrap())
                .unwrap();
            while import(&db, &engine).unwrap() > 0 {}
        }
        for revision in [&first, &second] {
            projection::reduce(&db, revision).unwrap();
        }
        let row = projection::row(&db, "agents", &json!({"id":"human:resume-test"}))
            .unwrap()
            .unwrap();
        assert_eq!(row["metadata"], second.after.as_ref().unwrap()["metadata"]);
        assert_eq!(row["last_seen"], 2);
        engine.put(&serde_json::to_string(&newer).unwrap()).unwrap();
        while import(&db, &engine).unwrap() > 0 {}
        assert_eq!(
            db.query_row(
                "SELECT metadata FROM agents WHERE id='human:resume-test'",
                [],
                |r| r.get::<_, String>(0)
            )
            .unwrap(),
            r#"{"name":"B"}"#
        );
        assert_eq!(
            db.query_row("SELECT projected FROM distributed_meta", [], |r| r
                .get::<_, i64>(0))
                .unwrap(),
            engine.head().unwrap()
        );
    }
}

#[test]
fn distributed_reservations_precede_agent_claims() {
    use rusqlite::OptionalExtension;
    let fa = Fixture::new();
    let a = fa.db();
    install(&a, "a").unwrap();
    a.execute("UPDATE fleet_meta SET node='a',role='peer'", [])
        .unwrap();
    a.execute("UPDATE distributed_meta SET active=1", [])
        .unwrap();
    seed(&a);
    a.execute("INSERT INTO worker_runs(id,project_id,issue_number,job,actor_id,state,owner_pid,owner_start,machine,started_at,updated_at) VALUES('attempt-a','p',1,'{}','a','reserved',100,'synthetic','a',2,2)", []).unwrap();
    let fb = Fixture::new();
    let b = fb.db();
    install(&b, "b").unwrap();
    b.execute("UPDATE fleet_meta SET node='b',role='peer'", [])
        .unwrap();
    b.execute("UPDATE distributed_meta SET active=1", [])
        .unwrap();
    let mut ea = hey_boss_sync::Engine::open(&fa.0.join("sync.db")).unwrap();
    let mut eb = hey_boss_sync::Engine::open(&fb.0.join("sync.db")).unwrap();
    capture_all(&a, &mut ea);
    transfer(&ea, &mut eb);
    capture_all(&b, &mut eb);
    assert_eq!(
        b.query_row(
            "SELECT node FROM fleet_allocations WHERE project_id='p' AND issue_number=1",
            [],
            |r| r.get::<_, String>(0)
        )
        .optional()
        .unwrap(),
        Some("a".into()),
        "An unclaimed remote reservation must already exclude pickup"
    );
}

#[test]
fn companion_setup_waiting_for_cutover_cannot_restore_legacy_role() {
    use std::sync::mpsc;
    use std::time::Duration;
    let f = Fixture::new();
    let db = f.db();
    let node = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";
    let controller = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    seed(&db);
    replica::install_capture(&db, "agent", node).unwrap();
    install(&db, node).unwrap();
    db.execute("UPDATE distributed_meta SET controller=?1", [controller])
        .unwrap();
    let ctx = f.context(node);
    activation::enroll(&ctx, node, 1).unwrap();
    activation::enroll(&ctx, controller, 0).unwrap();
    db.execute(
        "UPDATE distributed_members SET ready=1 WHERE node=?1",
        [controller],
    )
    .unwrap();
    let mut engine = hey_boss_sync::Engine::open(&ctx.path.with_extension("sync.db")).unwrap();
    while !baseline(&db, &mut engine, true).unwrap() {}
    capture_all(&db, &mut engine);
    drop(engine);
    let mut owner = crate::database::Owner::start(&ctx.path).unwrap().unwrap();
    let (entered, waiting) = mpsc::channel();
    let (release, resume) = mpsc::channel();
    let (setup, transport) =
        crate::database::tests::pause_before_batch(&ctx.path, "BEGIN DEFERRED", entered, resume);
    let setup =
        std::thread::spawn(move || replica::install_capture(&setup, "agent", node).unwrap());
    waiting.recv_timeout(Duration::from_secs(5)).unwrap();
    activation::activate(&ctx).unwrap();
    release.send(()).unwrap();
    setup.join().unwrap();
    transport.join().unwrap();
    owner.stop();
    assert_eq!(
        db.query_row("SELECT role FROM fleet_meta", [], |r| r.get::<_, String>(0))
            .unwrap(),
        "peer"
    );
    // An older process can still send the stale update after a binary upgrade.
    db.execute("UPDATE fleet_meta SET role='agent' WHERE id=1", [])
        .unwrap();
    assert_eq!(
        db.query_row("SELECT role FROM fleet_meta", [], |r| r.get::<_, String>(0))
            .unwrap(),
        "peer"
    );
    let before: i64 = db
        .query_row("SELECT count(*) FROM fleet_outbox", [], |r| r.get(0))
        .unwrap();
    db.execute(
        "UPDATE issues SET title='Offline edit' WHERE project_id='p' AND number=1",
        [],
    )
    .unwrap();
    assert_eq!(
        db.query_row("SELECT count(*) FROM fleet_outbox", [], |r| r
            .get::<_, i64>(0))
            .unwrap(),
        before
    );
}

#[test]
fn installing_capture_repairs_previously_activated_legacy_role() {
    let f = Fixture::new();
    let db = f.db();
    install(&db, "peer").unwrap();
    db.execute_batch(
        "DROP TRIGGER IF EXISTS distributed_peer_role;
        UPDATE distributed_meta SET active=1;
        UPDATE fleet_meta SET role='agent';",
    )
    .unwrap();
    install(&db, "peer").unwrap();
    assert_eq!(
        db.query_row("SELECT role FROM fleet_meta", [], |r| r.get::<_, String>(0))
            .unwrap(),
        "peer"
    );
    db.execute("UPDATE fleet_meta SET role='controller' WHERE id=1", [])
        .unwrap();
    assert_eq!(
        db.query_row("SELECT role FROM fleet_meta", [], |r| r.get::<_, String>(0))
            .unwrap(),
        "peer"
    );
}

#[test]
fn preflight_accepts_missing_controller_history_without_changing_the_source() {
    use serde_json::json;
    let f = Fixture::new();
    let db = f.db();
    let node = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";
    let controller = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    seed(&db);
    db.execute("UPDATE fleet_meta SET node=?1,role='agent'", [node])
        .unwrap();
    db.execute("DELETE FROM fleet_outbox", []).unwrap();
    install(&db, node).unwrap();
    db.execute("UPDATE distributed_meta SET controller=?1", [controller])
        .unwrap();
    let ctx = f.context(node);
    activation::enroll(&ctx, node, 1).unwrap();
    activation::enroll(&ctx, controller, 0).unwrap();
    db.execute(
        "UPDATE distributed_members SET ready=1 WHERE node=?1",
        [controller],
    )
    .unwrap();
    db.execute_batch(
        "INSERT INTO events(id,project_id,issue_number,actor,action,data,created_at)
        VALUES(7,'p',1,'human:test','opened','{}',1);",
    )
    .unwrap();
    let original = replica::rows(&db, "SELECT * FROM events", &[]).unwrap();
    let mut engine = hey_boss_sync::Engine::open(&ctx.path.with_extension("sync.db")).unwrap();
    while !baseline(&db, &mut engine, true).unwrap() {}
    engine
        .put(
            &serde_json::to_string(&Revision {
                protocol: PROTOCOL,
                origin: controller.into(),
                clock: 1,
                table: "events".into(),
                before: None,
                after: Some(
                    json!({"id":format!("{controller}:8"),"project_id":"p","issue_number":1,
            "actor":"human:test","action":"blocked","data":"{}","created_at":2}),
                ),
                resource: None,
                archive: None,
            })
            .unwrap(),
        )
        .unwrap();
    capture_all(&db, &mut engine);
    drop(engine);
    let output = std::process::Command::new(std::env::current_exe().unwrap())
        .args(["fleet::native::distributed::tests::preflight_existing_store_without_changing_the_source",
            "--exact", "--ignored", "--nocapture"])
        .env("HEY_BOSS_SYNC_PREFLIGHT_DB", &ctx.path)
        .output().unwrap();
    assert!(
        output.status.success(),
        "{}\n{}",
        String::from_utf8_lossy(&output.stdout),
        String::from_utf8_lossy(&output.stderr)
    );
    assert_eq!(
        replica::rows(&db, "SELECT * FROM events", &[]).unwrap(),
        original
    );
    assert_eq!(
        db.query_row("SELECT active FROM distributed_meta", [], |r| r
            .get::<_, i64>(0))
            .unwrap(),
        0
    );
}
fn transfer(from: &hey_boss_sync::Engine, to: &mut hey_boss_sync::Engine) {
    loop {
        let batch = from.batch(to.received(from.id()).unwrap()).unwrap();
        if batch.records.is_empty() {
            break;
        }
        to.ingest(&batch).unwrap();
    }
}

#[test]
fn saved_filters_sync_independent_names_replacements_and_deletions() {
    use crate::issues::saved_filters::{Operation, execute, list};
    let fa = Fixture::new();
    let fb = Fixture::new();
    let a = fa.db();
    let b = fb.db();
    for (db, node) in [(&a, "a"), (&b, "b")] {
        seed(db);
        install(db, node).unwrap();
        db.execute("UPDATE distributed_meta SET active=1", [])
            .unwrap();
    }
    let project = crate::issues::Project {
        id: "p".into(),
        name: "Project".into(),
    };
    let mut ea = hey_boss_sync::Engine::open(&fa.0.join("sync.db")).unwrap();
    let mut eb = hey_boss_sync::Engine::open(&fb.0.join("sync.db")).unwrap();
    execute(
        &a,
        &project,
        &Operation::Save {
            name: "Work".into(),
            url: "http://hey-boss.test/#project=p&state=all&states=open,blocked,ready".into(),
        },
    )
    .unwrap();
    execute(
        &b,
        &project,
        &Operation::Save {
            name: "Review".into(),
            url: "http://hey-boss.test/#project=p&state=ready".into(),
        },
    )
    .unwrap();
    capture_all(&a, &mut ea);
    capture_all(&b, &mut eb);
    transfer(&ea, &mut eb);
    transfer(&eb, &mut ea);
    capture_all(&a, &mut ea);
    capture_all(&b, &mut eb);
    assert_eq!(list(&a, "p").unwrap(), list(&b, "p").unwrap());
    assert_eq!(list(&b, "p").unwrap().len(), 2);
    execute(
        &b,
        &project,
        &Operation::Save {
            name: "Work".into(),
            url: "http://hey-boss.test/#project=p&state=blocked&label=review".into(),
        },
    )
    .unwrap();
    execute(
        &b,
        &project,
        &Operation::Delete {
            name: "Review".into(),
        },
    )
    .unwrap();
    capture_all(&b, &mut eb);
    transfer(&eb, &mut ea);
    capture_all(&a, &mut ea);
    let saved = list(&a, "p").unwrap();
    assert_eq!(saved.len(), 1);
    assert_eq!(saved[0]["filters"]["state"], "blocked");
    assert_eq!(saved[0]["filters"]["label"], "review");

    for action in ["INSERT", "UPDATE", "DELETE"] {
        a.execute_batch(&format!(
            "DROP TRIGGER distributed_capture_project_issue_filters_{action}"
        ))
        .unwrap();
    }
    install(&a, "a").unwrap();
    execute(
        &a,
        &project,
        &Operation::Delete {
            name: "Work".into(),
        },
    )
    .unwrap();
    capture_all(&a, &mut ea);
    transfer(&ea, &mut eb);
    capture_all(&b, &mut eb);
    assert!(list(&b, "p").unwrap().is_empty());
}

#[test]
fn dictation_vocabulary_merges_offline_edits_and_late_imports() {
    use crate::issues::vocabulary::{Operation as VocabularyOperation, execute};
    use serde_json::json;
    let fa = Fixture::new();
    let fb = Fixture::new();
    let a = fa.db();
    let b = fb.db();
    for (db, node) in [(&a, "a"), (&b, "b")] {
        install(db, node).unwrap();
        db.execute("UPDATE distributed_meta SET active=1", [])
            .unwrap();
    }
    let mut ea = hey_boss_sync::Engine::open(&fa.0.join("sync.db")).unwrap();
    let mut eb = hey_boss_sync::Engine::open(&fb.0.join("sync.db")).unwrap();
    let edit = |db: &Connection, operation| {
        let tx = db.unchecked_transaction().unwrap();
        let result = execute(&tx, &operation).unwrap();
        tx.commit().unwrap();
        result
    };
    edit(
        &a,
        VocabularyOperation::Initialize {
            words: vec!["Nova".into(), "Kamil".into()],
        },
    );
    edit(
        &a,
        VocabularyOperation::Remove {
            words: vec!["Nova".into()],
        },
    );
    edit(
        &a,
        VocabularyOperation::Add {
            words: vec!["ans".into()],
        },
    );
    // The second Mac was offline during the removal and imports its old list.
    edit(
        &b,
        VocabularyOperation::Initialize {
            words: vec!["Nova".into(), "Kamil".into()],
        },
    );
    edit(
        &b,
        VocabularyOperation::Add {
            words: vec!["Vercel".into()],
        },
    );
    capture_all(&a, &mut ea);
    capture_all(&b, &mut eb);
    transfer(&ea, &mut eb);
    transfer(&eb, &mut ea);
    capture_all(&a, &mut ea);
    capture_all(&b, &mut eb);
    for db in [&a, &b] {
        assert_eq!(
            execute(db, &VocabularyOperation::Show).unwrap()["vocabulary"],
            json!(["Kamil", "Vercel", "ans"])
        );
    }
    edit(
        &b,
        VocabularyOperation::Add {
            words: vec!["NOVA".into()],
        },
    );
    capture_all(&b, &mut eb);
    transfer(&eb, &mut ea);
    capture_all(&a, &mut ea);
    assert_eq!(
        execute(&a, &VocabularyOperation::Show).unwrap()["vocabulary"],
        json!(["Kamil", "NOVA", "Vercel", "ans"])
    );
}

#[test]
fn dictation_vocabulary_upgrades_capture_and_backfills_existing_peers() {
    let fixture = Fixture::new();
    let db = fixture.db();
    install(&db, "a").unwrap();
    for action in ["INSERT", "UPDATE", "DELETE"] {
        db.execute_batch(&format!(
            "DROP TRIGGER distributed_capture_dictation_vocabulary_{action}"
        ))
        .unwrap();
    }
    // A newer CLI can save words before the older background service restarts.
    db.execute(
        "INSERT INTO dictation_vocabulary VALUES(0,'ans','ans',1)",
        [],
    )
    .unwrap();
    install(&db, "a").unwrap();
    db.execute(
        "INSERT INTO dictation_vocabulary VALUES(1,'nova','Nova',1)",
        [],
    )
    .unwrap();
    assert_eq!(
        db.query_row(
            "SELECT count(*) FROM distributed_outbox WHERE table_name='dictation_vocabulary'",
            [],
            |r| r.get::<_, i64>(0)
        )
        .unwrap(),
        1
    );
    let mut engine = hey_boss_sync::Engine::open(&fixture.0.join("sync.db")).unwrap();
    while !baseline(&db, &mut engine, false).unwrap() {}
    assert_eq!(db.query_row("SELECT count(*) FROM distributed_baseline WHERE table_name='dictation_vocabulary' AND complete=1", [], |r| r.get::<_, i64>(0)).unwrap(), 1);
}

#[test]
fn archive_preparation_shares_one_page_budget_across_small_archives() {
    let f = Fixture::new();
    let db = f.db();
    db.execute("UPDATE fleet_meta SET node='a'", []).unwrap();
    seed(&db);
    db.execute_batch("WITH RECURSIVE n(x) AS (VALUES(2) UNION ALL SELECT x+1 FROM n WHERE x<12)
        INSERT INTO issues(project_id,number,title,body,state,created_by,created_at,updated_at,version,labels)
        SELECT 'p',x,'Small task '||x,'Requirements '||x,'open','human:test',1,1,1,'[]' FROM n;
        UPDATE issues SET state='closed',closed_by='human:test',closed_at=2;").unwrap();
    for number in 1..=12 {
        assert!(crate::issues::archive::archive_issue(&db, "p", number, 10_000_000_000).unwrap());
    }
    install(&db, "a").unwrap();
    let mut engine = hey_boss_sync::Engine::open(&f.0.join("sync.db")).unwrap();
    let complete = || {
        db.query_row(
            "SELECT count(*) FROM distributed_archives WHERE complete=1",
            [],
            |r| r.get::<_, i64>(0),
        )
        .unwrap()
    };
    archives::prepare(&db, &mut engine).unwrap();
    assert_eq!(
        complete(),
        8,
        "Small archives should share the existing eight-page allowance"
    );
    assert_eq!(
        engine.head().unwrap(),
        8,
        "One cycle must stay within its page budget"
    );
    drop(engine);
    let mut engine = hey_boss_sync::Engine::open(&f.0.join("sync.db")).unwrap();
    archives::prepare(&db, &mut engine).unwrap();
    assert_eq!(complete(), 12);
    assert_eq!(engine.head().unwrap(), 12);
    archives::prepare(&db, &mut engine).unwrap();
    assert_eq!(
        engine.head().unwrap(),
        12,
        "Completed archives must not be exported again"
    );
}

#[test]
fn archive_preparation_keeps_large_archives_bounded_and_resumable() {
    let f = Fixture::new();
    let db = f.db();
    db.execute("UPDATE fleet_meta SET node='a'", []).unwrap();
    seed(&db);
    db.execute(
        "WITH RECURSIVE n(x) AS (VALUES(1) UNION ALL SELECT x+1 FROM n WHERE x<1200)
        INSERT INTO comments(id,project_id,issue_number,author,body,created_at)
        SELECT x,'p',1,'human:test',?1,1 FROM n",
        ["x".repeat(4096)],
    )
    .unwrap();
    db.execute_batch("UPDATE issues SET state='closed',closed_by='human:test',closed_at=2;")
        .unwrap();
    assert!(crate::issues::archive::archive_issue(&db, "p", 1, 10_000_000_000).unwrap());
    install(&db, "a").unwrap();
    let mut engine = hey_boss_sync::Engine::open(&f.0.join("sync.db")).unwrap();
    archives::prepare(&db, &mut engine).unwrap();
    assert_eq!(engine.head().unwrap(), 8);
    assert_eq!(
        db.query_row("SELECT complete FROM distributed_archives", [], |r| r
            .get::<_, i64>(0))
            .unwrap(),
        0
    );
    drop(engine);
    let mut engine = hey_boss_sync::Engine::open(&f.0.join("sync.db")).unwrap();
    archives::prepare(&db, &mut engine).unwrap();
    assert_eq!(engine.head().unwrap(), 16);
    assert_eq!(
        db.query_row(
            "SELECT json_array_length(pages) FROM distributed_archives",
            [],
            |r| r.get::<_, i64>(0)
        )
        .unwrap(),
        16
    );
}

#[test]
fn baseline_bounds_large_documents_without_skipping_rows() {
    let f = Fixture::new();
    let db = f.db();
    seed(&db);
    let body = "x".repeat(hey_boss_sync::PAGE_BYTES * 3 / 4);
    db.execute("UPDATE issues SET body=?1", [&body]).unwrap();
    for number in 2..=3 {
        db.execute("INSERT INTO issues(project_id,number,title,body,state,created_by,created_at,updated_at,version,labels) VALUES('p',?1,'Large document',?2,'open','human:test',1,1,1,'[]')", rusqlite::params![number, body]).unwrap();
    }
    install(&db, "a").unwrap();
    let mut engine = hey_boss_sync::Engine::open(&f.0.join("sync.db")).unwrap();
    for _ in 0..2 {
        baseline(&db, &mut engine, true).unwrap();
    }
    for number in 1..=3 {
        let before = engine.head().unwrap();
        baseline(&db, &mut engine, true).unwrap();
        assert_eq!(
            engine.head().unwrap() - before,
            1,
            "Each page should hold only one large document"
        );
        assert_eq!(
            db.query_row(
                "SELECT after_rowid FROM distributed_baseline WHERE table_name='issues'",
                [],
                |r| r.get::<_, i64>(0)
            )
            .unwrap(),
            number
        );
        assert_eq!(
            db.query_row(
                "SELECT complete FROM distributed_baseline WHERE table_name='issues'",
                [],
                |r| r.get::<_, bool>(0)
            )
            .unwrap(),
            number == 3
        );
    }
}

#[test]
fn cutover_refuses_unacknowledged_edits_that_predate_shadow_capture() {
    let f = Fixture::new();
    let db = f.db();
    let node = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";
    db.execute("UPDATE fleet_meta SET node=?1,role='agent'", [node])
        .unwrap();
    db.execute_batch(
        "INSERT INTO fleet_outbox(table_name,after_json,created_at) VALUES('projects','{}',1);",
    )
    .unwrap();
    let ctx = f.context(node);
    activation::enroll(&ctx, node, 1).unwrap();
    let error = activation::activate(&ctx).unwrap_err().to_string();
    assert!(error.contains("Legacy edits"), "{error}");
    assert_eq!(activation::status(&ctx).unwrap()["legacy_pending"], 1);
    assert_eq!(
        db.query_row("SELECT role FROM fleet_meta", [], |r| r.get::<_, String>(0))
            .unwrap(),
        "agent"
    );
}

#[test]
fn cutover_requires_caught_up_membership_and_keeps_offline_number_namespaces() {
    let f = Fixture::new();
    let db = f.db();
    let node = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    let ctx = f.context(node);
    db.execute("UPDATE fleet_meta SET node=?1", [node]).unwrap();
    seed(&db);
    assert!(activation::activate(&ctx).is_err());
    activation::enroll(&ctx, node, 1).unwrap();
    assert!(activation::enroll(&ctx, "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", 1).is_err());
    assert!(activation::enroll(&ctx, node, 2).is_err());
    assert!(activation::activate(&ctx).is_err());
    let mut engine = hey_boss_sync::Engine::open(&ctx.path.with_extension("sync.db")).unwrap();
    while !baseline(&db, &mut engine, true).unwrap() {}
    db.execute("UPDATE distributed_members SET ready=1", [])
        .unwrap();
    capture_all(&db, &mut engine);
    drop(engine);
    activation::activate(&ctx).unwrap();
    assert_eq!(
        db.query_row("SELECT next_number FROM projects WHERE id='p'", [], |r| r
            .get::<_, i64>(
            0
        ))
        .unwrap(),
        (1i64 << 32) + 1
    );
    db.execute(
        "INSERT INTO projects(id,name,next_number) VALUES('new','Offline project',1)",
        [],
    )
    .unwrap();
    assert_eq!(
        db.query_row("SELECT next_number FROM projects WHERE id='new'", [], |r| r
            .get::<_, i64>(0))
            .unwrap(),
        (1i64 << 32) + 1
    );
    // Reject exhausted/wrong namespaces even when an older worker writes SQL.
    assert!(db.execute_batch("INSERT INTO issues(project_id,number,title,body,state,created_by,created_at,updated_at,version,labels) VALUES('p',8589934592,'Overflow','','open','human:test',1,1,1,'[]')").is_err());
    // Retrying activation must not discard pending edits or renumber tasks.
    activation::activate(&ctx).unwrap();
    assert_eq!(
        db.query_row("SELECT role FROM fleet_meta", [], |r| r.get::<_, String>(0))
            .unwrap(),
        "peer"
    );
}

#[test]
fn on_demand_jobs_replicate_without_a_cron_schedule() {
    use crate::jobs::{Definition, Operation as Job};
    use serde_json::json;
    let fa = Fixture::new();
    let a = fa.db();
    install(&a, "a").unwrap();
    seed(&a);
    let fb = Fixture::new();
    let b = fb.db();
    install(&b, "b").unwrap();
    for (db, node, slot) in [(&a, "a", 0), (&b, "b", 1)] {
        db.execute("UPDATE fleet_meta SET role='peer',node=?1", [node])
            .unwrap();
        db.execute("UPDATE distributed_meta SET active=1,slot=?1", [slot])
            .unwrap();
    }
    let mut store = crate::issues::Store::open(&fa.0.join("issues.db")).unwrap();
    let mut ea = hey_boss_sync::Engine::open(&fa.0.join("sync.db")).unwrap();
    let mut eb = hey_boss_sync::Engine::open(&fb.0.join("sync.db")).unwrap();
    let definition: Definition = serde_json::from_value(json!({
        "name":"On-demand docs", "on_demand":true, "auto_pull":true,
        "timezone":"UTC", "harness":"codex"
    }))
    .unwrap();
    let operations = [
        Job::Create {
            id: "docs".into(),
            definition: definition.clone(),
            markdown: include_str!("../../../jobs/fixtures/original.md").into(),
            enabled: true,
        },
        Job::Edit {
            id: "docs".into(),
            if_revision: 1,
            definition,
            markdown: None,
        },
        Job::SetEnabled {
            id: "docs".into(),
            if_revision: 2,
            enabled: false,
        },
        Job::SetEnabled {
            id: "docs".into(),
            if_revision: 3,
            enabled: true,
        },
    ];
    for (index, operation) in operations.into_iter().enumerate() {
        let request = serde_json::from_value(json!({
            "version":1, "project":{"id":"p","name":"Project"},
            "actor":{"id":"human:test","kind":"human","machine":"a","host":"test","cwd":fa.0,"source":"test"},
            "request_id":format!("on-demand-{index}"), "operation":{"action":"job","operation":operation}
        })).unwrap();
        store.execute(&request).unwrap();
        capture_all(&a, &mut ea);
        transfer(&ea, &mut eb);
        capture_all(&b, &mut eb);
        assert_eq!(
            replica::rows(&b, "SELECT * FROM distributed_conflicts", &[]).unwrap(),
            Vec::<Value>::new()
        );
        assert_eq!(
            replica::rows(
                &b,
                "SELECT revision,enabled,next_at,snapshot FROM scheduled_jobs",
                &[]
            )
            .unwrap(),
            replica::rows(
                &a,
                "SELECT revision,enabled,next_at,snapshot FROM scheduled_jobs",
                &[]
            )
            .unwrap()
        );
        assert_eq!(
            b.query_row("SELECT count(*) FROM scheduled_job_revisions", [], |r| r
                .get::<_, i64>(0))
                .unwrap(),
            index as i64 + 1
        );
    }
}

#[test]
fn job_history_keeps_overlapping_runs_without_importing_executable_ownership() {
    check_job_history_replication(false);
}
#[test]
fn script_job_logs_remain_readable_on_other_peers() {
    check_job_history_replication(true);
}
fn check_job_history_replication(script: bool) {
    use crate::jobs::{Definition, Operation as Job};
    use serde_json::json;
    let fa = Fixture::new();
    let a = fa.db();
    install(&a, "a").unwrap();
    seed(&a);
    a.execute_batch(
        "UPDATE fleet_meta SET role='peer',node='a'; UPDATE distributed_meta SET active=1,slot=0;",
    )
    .unwrap();
    let fb = Fixture::new();
    let b = fb.db();
    install(&b, "b").unwrap();
    b.execute_batch("UPDATE fleet_meta SET role='peer',node='b'; UPDATE distributed_meta SET active=1,slot=1,controller='a';").unwrap();
    let request = |operation: Job| -> crate::issues::Request {
        serde_json::from_value(json!({"version":1,"project":{"id":"p","name":"Project"},"actor":{"id":"human:test","kind":"human","machine":"a","host":"test","cwd":"/tmp","source":"test"},"request_id":operation.writes().then(||hey_boss_sync::digest(serde_json::to_string(&operation).unwrap().as_bytes())),"operation":{"action":"job","operation":operation}})).unwrap()
    };
    let mut sa = crate::issues::Store::open(&fa.0.join("issues.db")).unwrap();
    let mut sb = crate::issues::Store::open(&fb.0.join("issues.db")).unwrap();
    sa.execute(&request(Job::Create {
        id: "test-job".into(),
        definition: Definition {
            on_demand: false,
            debounce_seconds: None,
            auto_pull: false,
            branch: None,
            directory: None,
            name: "Schedule fixture".into(),
            cron: "0 * * * *".into(),
            timezone: "UTC".into(),
            executable: script.then(|| "maintenance".into()),
            condition: None,
            execution: None,
            harness: if script { "" } else { "codex" }.into(),
            model: if script { "" } else { "gpt-6-astra" }.into(),
            machines: Vec::new(),
            all_machines: false,
            each_machine: false,
            thread_mode: Default::default(),
        },
        markdown: if script {
            ""
        } else {
            include_str!("../../../jobs/fixtures/original.md")
        }
        .into(),
        enabled: true,
    }))
    .unwrap();
    let mut ea = hey_boss_sync::Engine::open(&fa.0.join("sync.db")).unwrap();
    let mut eb = hey_boss_sync::Engine::open(&fb.0.join("sync.db")).unwrap();
    capture_all(&a, &mut ea);
    transfer(&ea, &mut eb);
    capture_all(&b, &mut eb);
    let ra = sa
        .execute(&request(Job::RunNow {
            id: "test-job".into(),
        }))
        .unwrap()["run"]
        .clone();
    let rb = sb
        .execute(&request(Job::RunNow {
            id: "test-job".into(),
        }))
        .unwrap()["run"]
        .clone();
    assert_ne!(ra["id"], rb["id"]);
    // The local observation appears immediately, before its first export.
    assert_eq!(
        sb.execute(&request(Job::History {
            id: "test-job".into(),
            before: None,
            limit: 10
        }))
        .unwrap()["runs"]
            .as_array()
            .unwrap()
            .len(),
        1
    );
    if script {
        b.execute(
            "INSERT INTO scheduled_job_logs VALUES(?1,0,\'output from b\',NULL)",
            [rb["id"].as_str()],
        )
        .unwrap();
    }
    for (db, id) in [(&a, &ra["id"]), (&b, &rb["id"])] {
        db.execute(
            "UPDATE scheduled_job_runs SET state='succeeded',finished_at=created_at+1 WHERE id=?1",
            [id.as_str()],
        )
        .unwrap();
    }
    capture_all(&a, &mut ea);
    capture_all(&b, &mut eb);
    transfer(&ea, &mut eb);
    transfer(&eb, &mut ea);
    capture_all(&a, &mut ea);
    capture_all(&b, &mut eb);
    for (db, store) in [(&a, &mut sa), (&b, &mut sb)] {
        let history = store
            .execute(&request(Job::History {
                id: "test-job".into(),
                before: None,
                limit: 10,
            }))
            .unwrap();
        assert_eq!(history["runs"].as_array().unwrap().len(), 2);
        assert!(
            history["runs"]
                .as_array()
                .unwrap()
                .iter()
                .all(|r| r["state"] == "succeeded")
        );
        assert_eq!(
            db.query_row("SELECT count(*) FROM scheduled_job_runs", [], |r| r
                .get::<_, i64>(0))
                .unwrap(),
            1
        );
        let remote = store
            .execute(&request(Job::Run {
                id: "test-job".into(),
                run_id: rb["id"].as_str().unwrap().into(),
            }))
            .unwrap();
        assert_eq!(remote["run"]["id"], rb["id"]);
        if script {
            assert_eq!(
                store
                    .execute(&request(Job::Log {
                        id: "test-job".into(),
                        run_id: rb["id"].as_str().unwrap().into(),
                        offset: 0
                    }))
                    .unwrap()["log"],
                "output from b"
            );
        }
    }
}

#[test]
fn disconnected_status_preserves_companion_configuration_after_cutover() {
    let f = Fixture::new();
    let db = f.db();
    install(&db, "b").unwrap();
    db.execute_batch("UPDATE fleet_meta SET node='b',role='peer'; UPDATE distributed_meta SET active=1,controller='a',slot=1;").unwrap();
    let ctx = f.context("b");
    assert_eq!(ctx.service_role().unwrap(), "agent");
    let status =
        local::request(&ctx, &serde_json::json!({"kind":"status","view":"summary"})).unwrap();
    assert_eq!(status["machines"][0]["node"], "b");
    assert_eq!(status["sync"]["mode"], "distributed");
}

#[test]
fn deleted_attachments_keep_bytes_until_disconnected_peers_replay_their_facts() {
    let fa = Fixture::new();
    let a = fa.db();
    install(&a, "a").unwrap();
    seed(&a);
    let fb = Fixture::new();
    let b = fb.db();
    install(&b, "b").unwrap();
    b.execute_batch("UPDATE distributed_meta SET active=1,controller='a'; UPDATE fleet_meta SET role='peer',node='b';").unwrap();
    let bytes = b"Offline attachment content";
    let mut files = crate::attachments::DiskChange::default();
    let upload = crate::attachments::prepare_upload(
        &fa.0.join("issues.attachments"),
        "finding.txt",
        bytes,
        &mut files,
    )
    .unwrap();
    a.execute("INSERT INTO file_attachments VALUES(?1,'p','issue','1','finding.txt',?2,?3,'human:test',1)", rusqlite::params![upload.id,bytes.len(),hey_boss_sync::digest(bytes)]).unwrap();
    a.execute("DELETE FROM file_attachments WHERE id=?1", [&upload.id])
        .unwrap();
    drop(files); // Same file removal as a committed user deletion, before export.
    assert!(!fa.0.join("issues.attachments").join(&upload.id).exists());
    let mut ea = hey_boss_sync::Engine::open(&fa.0.join("sync.db")).unwrap();
    let mut eb = hey_boss_sync::Engine::open(&fb.0.join("sync.db")).unwrap();
    capture_all(&a, &mut ea);
    retention_tests::compact(&fa, &a, &mut ea);
    transfer(&ea, &mut eb);
    capture_all(&b, &mut eb);
    assert_eq!(
        b.query_row("SELECT count(*) FROM file_attachments", [], |r| r
            .get::<_, i64>(0))
            .unwrap(),
        0
    );
    assert_eq!(
        std::fs::read(
            fb.0.join("issues.attachments/.replication")
                .join(hey_boss_sync::digest(bytes))
        )
        .unwrap(),
        bytes
    );
    // Replay after a projection-checkpoint loss neither resurrects metadata nor
    // loses the bytes needed to interpret the earlier immutable creation.
    b.execute("UPDATE distributed_meta SET projected=0", [])
        .unwrap();
    capture_all(&b, &mut eb);
    assert_eq!(
        b.query_row("SELECT count(*) FROM file_attachments", [], |r| r
            .get::<_, i64>(0))
            .unwrap(),
        0
    );
}

#[test]
fn removed_commit_links_stay_removed_when_history_ids_sort_out_of_order() {
    let fa = Fixture::new();
    let a = fa.db();
    install(&a, "a").unwrap();
    seed(&a);
    let fb = Fixture::new();
    let b = fb.db();
    install(&b, "b").unwrap();
    b.execute_batch("UPDATE distributed_meta SET active=1,controller='a'; UPDATE fleet_meta SET role='peer',node='b';").unwrap();
    // Canonical identities a:10 and a:2 sort differently from event chronology.
    a.execute_batch("INSERT INTO events(id,project_id,issue_number,actor,action,created_at,data)
        VALUES(2,'p',1,'human:test','commit_attached',1,'{\"sha\":\"abcdef0123456789\",\"url\":\"https://example.invalid/commit/abcdef0123456789\",\"title\":\"Old result\"}');
        INSERT INTO events(id,project_id,issue_number,actor,action,created_at,data)
        VALUES(10,'p',1,'human:test','commit_removed',2,'{\"sha\":\"abcdef0123456789\"}');").unwrap();
    let mut ea = hey_boss_sync::Engine::open(&fa.0.join("sync.db")).unwrap();
    let mut eb = hey_boss_sync::Engine::open(&fb.0.join("sync.db")).unwrap();
    capture_all(&a, &mut ea);
    transfer(&ea, &mut eb);
    capture_all(&b, &mut eb);
    for db in [&a, &b] {
        assert_eq!(
            db.query_row("SELECT count(*) FROM issue_commits", [], |r| r
                .get::<_, i64>(0))
                .unwrap(),
            0
        );
        assert_eq!(
            db.query_row("SELECT count(*) FROM events", [], |r| r.get::<_, i64>(0))
                .unwrap(),
            2
        );
    }
    a.execute_batch("INSERT INTO events(id,project_id,issue_number,actor,action,created_at,data)
        VALUES(11,'p',1,'human:test','commit_attached',3,'{\"sha\":\"abcdef0123456789\",\"url\":\"https://example.invalid/commit/abcdef0123456789\",\"title\":\"Reattached result\"}');").unwrap();
    capture_all(&a, &mut ea);
    transfer(&ea, &mut eb);
    capture_all(&b, &mut eb);
    assert_eq!(
        b.query_row("SELECT title FROM issue_commits", [], |r| r
            .get::<_, String>(0))
            .unwrap(),
        "Reattached result"
    );
    b.execute("UPDATE distributed_meta SET projected=0", [])
        .unwrap();
    capture_all(&b, &mut eb);
    assert_eq!(
        b.query_row("SELECT title FROM issue_commits", [], |r| r
            .get::<_, String>(0))
            .unwrap(),
        "Reattached result"
    );
}

#[test]
fn github_handoff_stays_parked_across_peers_until_a_new_event() {
    let supervisor = Fixture::new();
    let companion = Fixture::new();
    let a = supervisor.db();
    let b = companion.db();
    for (db, node) in [(&a, "a"), (&b, "b")] {
        install(db, node).unwrap();
        db.execute("UPDATE fleet_meta SET node=?1,role='peer'", [node])
            .unwrap();
        db.execute("UPDATE distributed_meta SET active=1", [])
            .unwrap();
    }
    let mut ea = hey_boss_sync::Engine::open(&supervisor.0.join("sync.db")).unwrap();
    let mut eb = hey_boss_sync::Engine::open(&companion.0.join("sync.db")).unwrap();
    seed(&a);
    a.execute_batch(r#"INSERT INTO agents VALUES('watcher:github','{"machine":"a"}',1);
        UPDATE issues SET assignment_target='github',assignee='watcher:github',github_ack_event='seen';"#).unwrap();
    let owner = || {
        b.query_row("SELECT assignee FROM issues WHERE number=1", [], |r| {
            r.get::<_, Option<String>>(0)
        })
        .unwrap()
    };
    capture_all(&a, &mut ea);
    transfer(&ea, &mut eb);
    capture_all(&b, &mut eb);
    assert_eq!(owner().as_deref(), Some("watcher:github"));
    a.execute("UPDATE issues SET title='Updated',version=version+1", [])
        .unwrap();
    capture_all(&a, &mut ea);
    transfer(&ea, &mut eb);
    capture_all(&b, &mut eb);
    assert_eq!(owner().as_deref(), Some("watcher:github"));
    a.execute("UPDATE issues SET assignee=NULL,version=version+1", [])
        .unwrap();
    capture_all(&a, &mut ea);
    transfer(&ea, &mut eb);
    capture_all(&b, &mut eb);
    assert_eq!(owner(), None);
}

#[test]
fn remote_dependencies_release_waiting_tasks_without_stealing_local_claims() {
    use serde_json::json;
    let fa = Fixture::new();
    let a = fa.db();
    install(&a, "a").unwrap();
    let fb = Fixture::new();
    let b = fb.db();
    install(&b, "b").unwrap();
    for (db, node) in [(&a, "a"), (&b, "b")] {
        db.execute("UPDATE fleet_meta SET node=?1,role='peer'", [node])
            .unwrap();
        db.execute("UPDATE distributed_meta SET active=1", [])
            .unwrap();
    }
    seed(&a);
    a.execute_batch("INSERT INTO issues(project_id,number,title,body,state,created_by,created_at,updated_at,version,labels,blockers)
        VALUES('p',2,'Waiting task','','blocked','human:test',1,1,1,'[]','[1]');").unwrap();
    let mut ea = hey_boss_sync::Engine::open(&fa.0.join("sync.db")).unwrap();
    let mut eb = hey_boss_sync::Engine::open(&fb.0.join("sync.db")).unwrap();
    capture_all(&a, &mut ea);
    transfer(&ea, &mut eb);
    capture_all(&b, &mut eb);
    a.execute_batch(
        "UPDATE issues SET state='closed',closed_by='human:test',closed_at=3 WHERE number=1;",
    )
    .unwrap();
    capture_all(&a, &mut ea);
    transfer(&ea, &mut eb);
    capture_all(&b, &mut eb);
    let task =
        || replica::current_row(&b, "issues", &json!({"project_id":"p","number":2})).unwrap();
    assert_eq!(task()["state"], "open");
    b.execute_batch("INSERT INTO agents VALUES('worker:b','{\"machine\":\"b\"}',1);
        UPDATE issues SET assignee='worker:b' WHERE number=2;
        INSERT INTO worker_runs(id,project_id,issue_number,job,actor_id,state,owner_pid,owner_start,machine,started_at,updated_at,claimed_at)
        VALUES('attempt-b','p',2,'{}','worker:b','running',100,'synthetic','b',4,4,4);").unwrap();
    capture_all(&b, &mut eb);
    a.execute_batch("UPDATE issues SET state='open',closed_by=NULL,closed_at=NULL WHERE number=1;")
        .unwrap();
    capture_all(&a, &mut ea);
    transfer(&ea, &mut eb);
    capture_all(&b, &mut eb);
    assert_eq!(task()["state"], "open");
    assert_eq!(task()["assignee"], "worker:b");
    assert_eq!(
        b.query_row(
            "SELECT stop_requested FROM worker_runs WHERE id='attempt-b'",
            [],
            |r| r.get::<_, i64>(0)
        )
        .unwrap(),
        0
    );
    assert_eq!(
        b.query_row("SELECT count(*) FROM comments", [], |r| r.get::<_, i64>(0))
            .unwrap(),
        0
    );
    let version = task()["version"].clone();
    capture_all(&b, &mut eb);
    assert_eq!(task()["version"], version);
}

#[test]
fn remote_completion_preserves_history_and_reaches_the_owning_worker() {
    use serde_json::json;
    let fa = Fixture::new();
    let a = fa.db();
    install(&a, "a").unwrap();
    let fb = Fixture::new();
    let b = fb.db();
    install(&b, "b").unwrap();
    for (db, node) in [(&a, "a"), (&b, "b")] {
        db.execute("UPDATE fleet_meta SET node=?1,role='peer'", [node])
            .unwrap();
        db.execute("UPDATE distributed_meta SET active=1", [])
            .unwrap();
    }
    let mut ea = hey_boss_sync::Engine::open(&fa.0.join("sync.db")).unwrap();
    let mut eb = hey_boss_sync::Engine::open(&fb.0.join("sync.db")).unwrap();
    seed(&a);
    capture_all(&a, &mut ea);
    transfer(&ea, &mut eb);
    capture_all(&b, &mut eb);
    for (db, node) in [(&a, "a"), (&b, "b")] {
        db.execute(
            "INSERT INTO agents VALUES(?1,?2,1)",
            rusqlite::params![node, json!({"machine":node}).to_string()],
        )
        .unwrap();
        db.execute("INSERT INTO worker_runs(id,project_id,issue_number,job,actor_id,state,owner_pid,owner_start,machine,started_at,updated_at,claimed_at) VALUES(?1,'p',1,'{}',?1,'running',100,'synthetic',?1,2,2,2)",[node]).unwrap();
        db.execute("UPDATE issues SET assignee=?1,version=2", [node])
            .unwrap();
    }
    // A completes while B is disconnected and still owns its process.
    a.execute_batch(
        "UPDATE issues SET state='closed',assignee=NULL,closed_by='a',closed_at=3,version=3;
        UPDATE worker_runs SET state='completed',finished_at=3,summary='Result A';",
    )
    .unwrap();
    capture_all(&a, &mut ea);
    capture_all(&b, &mut eb);
    transfer(&ea, &mut eb);
    capture_all(&b, &mut eb);
    let issue = replica::current_row(&b, "issues", &json!({"project_id":"p","number":1})).unwrap();
    assert_eq!(issue["state"], "closed");
    assert!(issue["assignee"].is_null());
    assert_eq!(
        b.query_row(
            "SELECT stop_requested FROM worker_runs WHERE id='b'",
            [],
            |r| r.get::<_, i64>(0)
        )
        .unwrap(),
        0
    );
    assert_eq!(
        b.query_row("SELECT count(*) FROM distributed_attempts", [], |r| r
            .get::<_, i64>(0))
            .unwrap(),
        2
    );
    b.execute_batch(
        "UPDATE issues SET state='closed',assignee=NULL,closed_by='b',closed_at=4,version=4;
        UPDATE worker_runs SET state='completed',finished_at=4,summary='Result B';",
    )
    .unwrap();
    capture_all(&b, &mut eb);
    transfer(&eb, &mut ea);
    capture_all(&a, &mut ea);
    assert_eq!(
        a.query_row("SELECT count(*) FROM worker_runs", [], |r| r
            .get::<_, i64>(0))
            .unwrap(),
        1
    );
    assert_eq!(
        a.query_row(
            "SELECT count(*) FROM distributed_attempts WHERE finished_at IS NOT NULL",
            [],
            |r| r.get::<_, i64>(0)
        )
        .unwrap(),
        2
    );
    assert_eq!(
        a.query_row("SELECT count(*) FROM distributed_rejections", [], |r| r
            .get::<_, i64>(0))
            .unwrap(),
        0
    );
    assert_eq!(
        b.query_row("SELECT count(*) FROM distributed_rejections", [], |r| r
            .get::<_, i64>(0))
            .unwrap(),
        0
    );
}

#[test]
fn metadata_edits_preserve_explicit_lifecycle_in_either_delivery_order() {
    use serde_json::json;
    let original = json!({"project_id":"p","number":1,"title":"Task","body":"Old","labels":"[]","state":"open","assignee":null,"closed_by":null,"closed_at":null});
    for state in ["ready", "closed"] {
        for (field, value) in [
            ("title", "Renamed"),
            ("body", "New"),
            ("labels", "[\"push-blocked\"]"),
        ] {
            let mut completed = original.clone();
            completed["state"] = json!(state);
            if state == "ready" {
                completed["assignee"] = json!("human:boss");
            } else {
                completed["closed_by"] = json!("a");
                completed["closed_at"] = json!(3);
            }
            // Cover concurrent edits and edits made after the lifecycle change.
            for base in [&original, &completed] {
                let mut edited = base.clone();
                edited[field] = json!(value);
                let create = Revision {
                    protocol: PROTOCOL,
                    origin: "seed".into(),
                    clock: 0,
                    table: "issues".into(),
                    before: None,
                    after: Some(original.clone()),
                    resource: None,
                    archive: None,
                };
                let done = Revision {
                    origin: "a".into(),
                    clock: 5,
                    before: Some(original.clone()),
                    after: Some(completed.clone()),
                    ..create.clone()
                };
                let edit = Revision {
                    origin: "b".into(),
                    clock: 6,
                    before: Some(base.clone()),
                    after: Some(edited),
                    ..create.clone()
                };
                for order in [[&create, &done, &edit], [&edit, &done, &create]] {
                    let f = Fixture::new();
                    let db = f.db();
                    install(&db, "test").unwrap();
                    for fact in order {
                        projection::reduce(&db, fact).unwrap();
                    }
                    let key = json!({"project_id":"p","number":1});
                    // Older persisted snapshots must not restore the removed rule.
                    db.execute("UPDATE distributed_fields SET value=json_set(value,'$.@requirements',json(?1)) WHERE table_name='issues' AND field='@lifecycle'", [json!([original["title"], original["body"], original["labels"]]).to_string()]).unwrap();
                    let row = projection::row(&db, "issues", &key).unwrap().unwrap();
                    assert_eq!(row[field], value);
                    for key in ["state", "assignee", "closed_by", "closed_at"] {
                        assert_eq!(row[key], completed[key]);
                    }
                    assert!(row.get("@requirements").is_none());

                    let mut reopened = row.clone();
                    reopened["state"] = json!("open");
                    reopened["assignee"] = Value::Null;
                    reopened["closed_by"] = Value::Null;
                    reopened["closed_at"] = Value::Null;
                    projection::reduce(
                        &db,
                        &Revision {
                            clock: 7,
                            before: Some(row),
                            after: Some(reopened),
                            ..done.clone()
                        },
                    )
                    .unwrap();
                    let row = projection::row(&db, "issues", &key).unwrap().unwrap();
                    assert_eq!(row["state"], "open");
                    assert!(row["assignee"].is_null());
                }
            }
        }
    }
}

#[test]
fn incoming_pages_wait_for_local_revisions_at_the_end_of_the_journal() {
    let fa = Fixture::new();
    let a = fa.db();
    install(&a, "a").unwrap();
    seed(&a);
    let fb = Fixture::new();
    let b = fb.db();
    install(&b, "b").unwrap();
    b.execute_batch("UPDATE distributed_meta SET active=1,controller='a'; UPDATE fleet_meta SET role='peer',node='b';").unwrap();
    let mut ea = hey_boss_sync::Engine::open(&fa.0.join("sync.db")).unwrap();
    let mut eb = hey_boss_sync::Engine::open(&fb.0.join("sync.db")).unwrap();
    capture_all(&a, &mut ea);
    transfer(&ea, &mut eb);
    capture_all(&b, &mut eb);
    a.execute("UPDATE issues SET title='Remote edit'", [])
        .unwrap();
    a.execute_batch("WITH RECURSIVE n(x) AS (VALUES(1) UNION ALL SELECT x+1 FROM n WHERE x<140) INSERT INTO agents SELECT 'padding:'||x,'{}',0 FROM n;").unwrap();
    capture_all(&a, &mut ea);
    b.execute("UPDATE issues SET title='Local edit'", [])
        .unwrap();
    transfer(&ea, &mut eb);
    while export(&b, &mut eb).unwrap() > 0 {}
    assert_eq!(import(&b, &eb).unwrap(), 128);
    assert_eq!(
        b.query_row("SELECT title FROM issues", [], |r| r.get::<_, String>(0))
            .unwrap(),
        "Local edit"
    );
    while import(&b, &eb).unwrap() > 0 {}
    assert_eq!(
        b.query_row("SELECT title FROM issues", [], |r| r.get::<_, String>(0))
            .unwrap(),
        "Local edit"
    );
}

#[test]
fn paged_cold_history_resumes_after_restart_and_keeps_deletions() {
    use serde_json::json;
    let f = Fixture::new();
    let db = f.db();
    db.execute("UPDATE fleet_meta SET node='a'", []).unwrap();
    seed(&db);
    db.execute_batch("WITH RECURSIVE n(x) AS (VALUES(1) UNION ALL SELECT x+1 FROM n WHERE x<70)
        INSERT INTO comments(id,project_id,issue_number,author,body,created_at) SELECT x,'p',1,'human:test','Cold finding '||x,1 FROM n;
        UPDATE issues SET state='closed',closed_by='human:test',closed_at=2;").unwrap();
    let removed = replica::rows(&db, "SELECT * FROM comments WHERE id=7", &[])
        .unwrap()
        .remove(0);
    assert!(crate::issues::archive::archive_issue(&db, "p", 1, 10_000_000_000).unwrap());
    while crate::issues::archive::cleanup_history(&db).unwrap() > 0 {}
    install(&db, "a").unwrap();
    let mut engine = hey_boss_sync::Engine::open(&f.0.join("sync.db")).unwrap();
    loop {
        archives::prepare(&db, &mut engine).unwrap();
        if baseline(&db, &mut engine, true).unwrap() {
            break;
        }
    }
    capture_all(&db, &mut engine);
    db.execute_batch("UPDATE distributed_meta SET active=1; UPDATE fleet_meta SET role='peer';")
        .unwrap();
    let mut deleted = Revision {
        protocol: PROTOCOL,
        origin: "b".into(),
        clock: 20,
        table: "comments".into(),
        before: Some(removed),
        after: None,
        resource: None,
        archive: None,
    };
    identity::normalize(&db, &mut deleted).unwrap();
    let tx = db.unchecked_transaction().unwrap();
    projection::reduce(&tx, &deleted).unwrap();
    materialize::apply(&tx).unwrap();
    tx.commit().unwrap();
    assert!(
        db.query_row("SELECT archive_key IS NOT NULL FROM issues", [], |r| r
            .get::<_, bool>(0))
            .unwrap()
    );
    assert!(
        db.query_row("SELECT count(*) FROM comments", [], |r| r.get::<_, i64>(0))
            .unwrap()
            < 69
    );
    drop(db);
    drop(engine);
    let db = f.db();
    let tx = db.unchecked_transaction().unwrap();
    materialize::drain(&tx).unwrap();
    tx.commit().unwrap();
    assert_eq!(
        db.query_row("SELECT count(*) FROM comments", [], |r| r.get::<_, i64>(0))
            .unwrap(),
        69
    );
    assert!(
        db.query_row("SELECT archive_key IS NULL FROM issues", [], |r| r
            .get::<_, bool>(0))
            .unwrap()
    );
    assert!(
        projection::row(&db, "comments", &json!({"id":"a:7"}))
            .unwrap()
            .is_none()
    );
    let key: String = db
        .query_row("SELECT key FROM distributed_archive_history", [], |r| {
            r.get(0)
        })
        .unwrap();
    // Reusing a cooled copy invalidates its old hydration checkpoint.
    db.execute(
        "UPDATE issues SET archive_key=?1,body='',archive_cleanup=1",
        [&key],
    )
    .unwrap();
    assert_eq!(
        db.query_row(
            "SELECT complete FROM distributed_archive_history",
            [],
            |r| r.get::<_, i64>(0)
        )
        .unwrap(),
        0
    );
    while crate::issues::archive::cleanup_history(&db).unwrap() > 0 {}
    crate::issues::archive::restore_issue(&db, "p", 1, 10_000_000_001).unwrap();
    assert_eq!(
        db.query_row("SELECT count(*) FROM comments", [], |r| r.get::<_, i64>(0))
            .unwrap(),
        69
    );
}

#[test]
fn cold_history_before_images_supply_birth_without_reviving_deleted_comments() {
    use serde_json::json;
    let before = json!({"id":"a:7","project_id":"p","issue_number":1,"author":"human:test","body":"Before enrollment","created_at":1});
    let mut after = before.clone();
    after["body"] = json!("Edited offline");
    let edit = Revision {
        protocol: PROTOCOL,
        origin: "b".into(),
        clock: 5,
        table: "comments".into(),
        before: Some(before.clone()),
        after: Some(after.clone()),
        resource: None,
        archive: None,
    };
    let deleted = Revision {
        protocol: PROTOCOL,
        origin: "c".into(),
        clock: 6,
        table: "comments".into(),
        before: Some(before.clone()),
        after: None,
        resource: None,
        archive: None,
    };
    let key = json!({"id":"a:7"});
    for order in [[&edit, &deleted], [&deleted, &edit]] {
        let f = Fixture::new();
        let db = f.db();
        install(&db, "a").unwrap();
        projection::reduce(&db, &edit).unwrap();
        assert_eq!(
            projection::row(&db, "comments", &key).unwrap(),
            Some(after.clone())
        );
        for fact in order {
            projection::reduce(&db, fact).unwrap();
        }
        projection::seed_history(&db, "comments", &before, "archive").unwrap();
        assert!(projection::row(&db, "comments", &key).unwrap().is_none());
    }
}

#[test]
fn storage_transitions_cannot_overwrite_concurrent_requirements() {
    use serde_json::json;
    let original = json!({"project_id":"p","number":1,"title":"Task","body":"Original","labels":"[]","archive_key":null,"archived_comments":0,"state":"closed","assignee":null,"closed_by":"human:test","closed_at":1});
    let mut archived = original.clone();
    archived["archive_key"] = json!("cold-copy");
    archived["archived_comments"] = json!(2);
    let mut edited = original.clone();
    edited["body"] = json!("New requirements");
    let fact = |origin: &str, clock, before, after| Revision {
        protocol: PROTOCOL,
        origin: origin.into(),
        clock,
        table: "issues".into(),
        before,
        after: Some(after),
        resource: None,
        archive: None,
    };
    let seed = fact("seed", 0, None, original.clone());
    let cool = fact("a", 10, Some(original.clone()), archived.clone());
    let warm = fact("a", 11, Some(archived.clone()), original.clone());
    let edit = fact("b", 2, Some(original), edited);
    for order in [
        vec![&seed, &edit, &cool],
        vec![&cool, &seed, &edit],
        vec![&seed, &edit, &cool, &warm],
        vec![&warm, &cool, &edit, &seed],
    ] {
        let f = Fixture::new();
        let db = f.db();
        install(&db, "a").unwrap();
        for fact in order {
            projection::reduce(&db, fact).unwrap();
        }
        let row = projection::row(&db, "issues", &json!({"project_id":"p","number":1}))
            .unwrap()
            .unwrap();
        assert_eq!(row["body"], "New requirements");
        assert_eq!(row["state"], "closed");
        assert!(row["archive_key"].is_null());
    }
}

#[test]
fn archived_headers_replay_without_hydration_and_accept_merged_requirement_changes() {
    use serde_json::json;
    let f = Fixture::new();
    let db = f.db();
    db.execute("UPDATE fleet_meta SET node='a'", []).unwrap();
    seed(&db);
    db.execute_batch("INSERT INTO comments(project_id,issue_number,author,body,created_at) VALUES('p',1,'human:test','Retained history',1);
        UPDATE issues SET state='closed',closed_by='human:test',closed_at=2;").unwrap();
    assert!(crate::issues::archive::archive_issue(&db, "p", 1, 10_000_000_000).unwrap());
    while crate::issues::archive::cleanup_history(&db).unwrap() > 0 {}
    install(&db, "a").unwrap();
    let mut engine = hey_boss_sync::Engine::open(&f.0.join("sync.db")).unwrap();
    loop {
        archives::prepare(&db, &mut engine).unwrap();
        if baseline(&db, &mut engine, true).unwrap() {
            break;
        }
    }
    capture_all(&db, &mut engine);
    let key = json!({"project_id":"p","number":1});
    let before = replica::current_row(&db, "issues", &key).unwrap();
    db.execute_batch("UPDATE distributed_meta SET active=1; UPDATE fleet_meta SET role='peer';")
        .unwrap();
    materialize::drain(&db).unwrap();
    assert_eq!(
        db.query_row("SELECT count(*) FROM distributed_dirty", [], |r| r
            .get::<_, i64>(0))
            .unwrap(),
        0
    );
    let replayed = replica::current_row(&db, "issues", &key).unwrap();
    assert_eq!(replayed["body"], before["body"]);
    assert_eq!(replayed["version"], before["version"]);
    // Ordinary mutations still have to restore an archive first.
    assert!(
        db.execute("UPDATE issues SET body='Invalid direct mutation'", [])
            .is_err()
    );
    let mut original = projection::row(&db, "issues", &key).unwrap().unwrap();
    original["archive_key"] = Value::Null;
    original["archived_comments"] = json!(0);
    let mut edited = original.clone();
    edited["title"] = json!("Updated requirements from an offline peer");
    let tx = db.unchecked_transaction().unwrap();
    projection::reduce(
        &tx,
        &Revision {
            protocol: PROTOCOL,
            origin: "offline".into(),
            clock: 1,
            table: "issues".into(),
            before: Some(original),
            after: Some(edited),
            resource: None,
            archive: None,
        },
    )
    .unwrap();
    materialize::drain(&tx).unwrap();
    tx.commit().unwrap();
    let merged = replica::current_row(&db, "issues", &key).unwrap();
    assert_eq!(merged["state"], "closed");
    assert_eq!(merged["archive_key"], before["archive_key"]);
    crate::issues::archive::restore_issue(&db, "p", 1, 10_000_000_001).unwrap();
    assert_eq!(
        db.query_row("SELECT body FROM comments", [], |r| r.get::<_, String>(0))
            .unwrap(),
        "Retained history"
    );
    assert_eq!(
        replica::current_row(&db, "issues", &key).unwrap()["body"],
        "Original requirements"
    );
}

#[test]
fn archived_inputs_remain_readable_after_relay_and_hot_history_cleanup() {
    use serde_json::json;
    let source = Fixture::new();
    let a = source.db();
    a.execute("UPDATE fleet_meta SET node='a'", []).unwrap();
    seed(&a);
    a.execute_batch("INSERT INTO comments(project_id,issue_number,author,body,created_at) VALUES('p',1,'human:test','Archived finding',1);
        UPDATE issues SET state='closed',closed_by='human:test',closed_at=2;").unwrap();
    assert!(crate::issues::archive::archive_issue(&a, "p", 1, 10_000_000_000).unwrap());
    while crate::issues::archive::cleanup_history(&a).unwrap() > 0 {}
    install(&a, "a").unwrap();
    let target = Fixture::new();
    let b = target.db();
    install(&b, "b").unwrap();
    b.execute("UPDATE fleet_meta SET node='b',role='peer'", [])
        .unwrap();
    b.execute("UPDATE distributed_meta SET active=1,controller='a'", [])
        .unwrap();
    let mut ea = hey_boss_sync::Engine::open(&source.0.join("sync.db")).unwrap();
    let mut eb = hey_boss_sync::Engine::open(&target.0.join("sync.db")).unwrap();
    for _ in 0..100 {
        archives::prepare(&a, &mut ea).unwrap();
        if baseline(&a, &mut ea, true).unwrap() {
            break;
        }
    }
    capture_all(&a, &mut ea);
    retention_tests::compact(&source, &a, &mut ea);
    transfer(&ea, &mut eb);
    capture_all(&b, &mut eb);
    let row = replica::current_row(&b, "issues", &json!({"project_id":"p","number":1})).unwrap();
    assert_eq!(row["state"], "closed");
    assert_eq!(
        crate::issues::archive::issue_body(&b, "p", 1, row["archive_key"].as_str().unwrap())
            .unwrap(),
        "Original requirements"
    );
    let history = crate::issues::archive::history_connection(&b, "p", 1)
        .unwrap()
        .unwrap();
    assert_eq!(
        history
            .query_row("SELECT body FROM comments", [], |r| r.get::<_, String>(0))
            .unwrap(),
        "Archived finding"
    );
    drop(history);
    crate::issues::archive::restore_issue(&b, "p", 1, 10_000_000_001).unwrap();
    assert_eq!(
        b.query_row("SELECT count(*) FROM comments", [], |r| r.get::<_, i64>(0))
            .unwrap(),
        1
    );
    b.execute("UPDATE comments SET body='Edited after enrollment'", [])
        .unwrap();
    capture_all(&b, &mut eb);
    transfer(&eb, &mut ea);
    a.execute_batch("UPDATE distributed_meta SET active=1; UPDATE fleet_meta SET role='peer';")
        .unwrap();
    capture_all(&a, &mut ea);
    for _ in 0..10 {
        import(&a, &ea).unwrap();
    }
    assert_eq!(
        a.query_row("SELECT archive_key IS NULL FROM issues", [], |r| r
            .get::<_, bool>(0))
            .unwrap(),
        true
    );
    assert_eq!(
        a.query_row("SELECT body FROM comments", [], |r| r.get::<_, String>(0))
            .unwrap(),
        "Edited after enrollment"
    );
    assert_eq!(
        a.query_row("SELECT count(*) FROM distributed_dirty", [], |r| r
            .get::<_, i64>(0))
            .unwrap(),
        0
    );
    // A fresh replica may reduce the archive birth and hot restore in one page.
    let third = Fixture::new();
    let c = third.db();
    install(&c, "c").unwrap();
    c.execute_batch("UPDATE fleet_meta SET node='c',role='peer'; UPDATE distributed_meta SET active=1,controller='a';").unwrap();
    let mut ec = hey_boss_sync::Engine::open(&third.0.join("sync.db")).unwrap();
    transfer(&eb, &mut ec);
    capture_all(&c, &mut ec);
    for _ in 0..10 {
        import(&c, &ec).unwrap();
    }
    assert_eq!(
        c.query_row("SELECT body FROM comments", [], |r| r.get::<_, String>(0))
            .unwrap(),
        "Edited after enrollment"
    );
    assert_eq!(
        c.query_row(
            "SELECT archive_key IS NULL AND draft=0 FROM issues",
            [],
            |r| r.get::<_, bool>(0)
        )
        .unwrap(),
        true
    );
    assert_eq!(
        c.query_row("SELECT count(*) FROM distributed_dirty", [], |r| r
            .get::<_, i64>(0))
            .unwrap(),
        0
    );
}

#[test]
fn shadow_identity_upgrade_preserves_application_data_and_rebuilds_derived_state() {
    let f = Fixture::new();
    let db = f.db();
    seed(&db);
    install(&db, "a").unwrap();
    if db.query_row("SELECT EXISTS(SELECT 1 FROM pragma_table_info('distributed_meta') WHERE name='format')", [], |r| r.get::<_,bool>(0)).unwrap() {
        db.execute_batch("ALTER TABLE distributed_meta DROP COLUMN format;").unwrap();
    }
    db.execute_batch(
        "INSERT INTO distributed_members VALUES('a',0,1);
        INSERT INTO distributed_members VALUES('b',1,0);
        INSERT INTO distributed_aliases VALUES('comments','wrong:1',1);
        INSERT INTO distributed_baseline VALUES('issues',1,1);
        INSERT INTO distributed_fields VALUES('issues','{}','@alive',1,'a','true');
        INSERT INTO distributed_dirty VALUES('issues','{}');
        INSERT INTO worker_runs(id,project_id,issue_number,job,actor_id,state,owner_pid,owner_start,machine,started_at,updated_at,pid)
            VALUES('preserved-run','p',1,'{}','human:test','running',1,'test','a',1,1,12345);
        UPDATE issues SET body='Keep current work';
        UPDATE distributed_meta SET exported=1,projected=99;",
    )
    .unwrap();
    let pending: i64 = db
        .query_row(
            "SELECT count(*) FROM distributed_outbox WHERE table_name!='distributed_members'",
            [],
            |r| r.get(0),
        )
        .unwrap();
    assert!(pending > 0);
    install(&db, "a").unwrap();
    assert_eq!(
        db.query_row("SELECT count(*) FROM distributed_issue_graph", [], |r| r
            .get::<_, i64>(0))
            .unwrap(),
        0
    );
    assert_eq!(db.query_row("SELECT count(*) FROM sqlite_master WHERE type='trigger' AND name LIKE 'distributed_issue_graph_%'", [], |r| r.get::<_, i64>(0)).unwrap(), 3);
    assert_eq!(
        db.query_row(
            "SELECT state,pid,finished_at FROM worker_runs WHERE id='preserved-run'",
            [],
            |r| Ok((
                r.get::<_, String>(0)?,
                r.get::<_, i64>(1)?,
                r.get::<_, Option<i64>>(2)?
            ))
        )
        .unwrap(),
        ("running".into(), 12345, None)
    );
    assert_eq!(
        db.query_row("SELECT body FROM issues WHERE number=1", [], |r| r
            .get::<_, String>(0))
            .unwrap(),
        "Keep current work"
    );
    assert_eq!(
        db.query_row("SELECT count(*) FROM distributed_outbox", [], |r| r
            .get::<_, i64>(0))
            .unwrap(),
        pending
    );
    assert_eq!(
        db.query_row(
            "SELECT count(*) FROM distributed_members WHERE ready=0",
            [],
            |r| r.get::<_, i64>(0)
        )
        .unwrap(),
        2
    );
    assert_eq!(
        db.query_row(
            "SELECT slot FROM distributed_members WHERE node='b'",
            [],
            |r| r.get::<_, i64>(0)
        )
        .unwrap(),
        1
    );
    assert_eq!(
        db.query_row("SELECT count(*) FROM distributed_fields", [], |r| r
            .get::<_, i64>(0))
            .unwrap(),
        0
    );
    assert_eq!(
        db.query_row("SELECT count(*) FROM distributed_aliases", [], |r| r
            .get::<_, i64>(0))
            .unwrap(),
        0
    );
    assert_eq!(
        db.query_row("SELECT count(*) FROM distributed_baseline", [], |r| r
            .get::<_, i64>(0))
            .unwrap(),
        0
    );
    assert_eq!(
        db.query_row("SELECT exported+projected FROM distributed_meta", [], |r| r
            .get::<_, i64>(0))
            .unwrap(),
        0
    );
    db.execute("UPDATE issues SET body='Capture still works'", [])
        .unwrap();
    assert_eq!(
        db.query_row("SELECT count(*) FROM distributed_outbox", [], |r| r
            .get::<_, i64>(0))
            .unwrap(),
        pending + 1
    );
    install(&db, "a").unwrap();
    assert_eq!(
        db.query_row("SELECT count(*) FROM distributed_outbox", [], |r| r
            .get::<_, i64>(0))
            .unwrap(),
        pending + 1
    );
}

#[test]
fn shadow_identity_upgrade_distinguishes_controller_log_from_pending_peer_edits() {
    for (origin, expected) in [("a", 0), ("b", 123)] {
        let f = Fixture::new();
        let db = f.db();
        install(&db, origin).unwrap();
        db.execute_batch("UPDATE distributed_meta SET controller='a';
            ALTER TABLE distributed_meta DROP COLUMN format;
            INSERT INTO fleet_outbox(seq,table_name,after_json,created_at) VALUES(123,'issues','{}',1);").unwrap();
        install(&db, origin).unwrap();
        assert_eq!(
            db.query_row("SELECT legacy_cutoff FROM distributed_meta", [], |r| r
                .get::<_, i64>(0))
                .unwrap(),
            expected
        );
    }
}

#[test]
fn shadow_identity_upgrade_refuses_to_reset_an_active_store() {
    let f = Fixture::new();
    let db = f.db();
    install(&db, "a").unwrap();
    if db.query_row("SELECT EXISTS(SELECT 1 FROM pragma_table_info('distributed_meta') WHERE name='format')", [], |r| r.get::<_,bool>(0)).unwrap() {
        db.execute_batch("ALTER TABLE distributed_meta DROP COLUMN format;").unwrap();
    }
    db.execute_batch("UPDATE distributed_meta SET active=1; INSERT INTO distributed_aliases VALUES('comments','keep:1',1);").unwrap();
    assert!(install(&db, "a").is_err());
    assert_eq!(
        db.query_row("SELECT count(*) FROM distributed_aliases", [], |r| r
            .get::<_, i64>(0))
            .unwrap(),
        1
    );
}

#[test]
fn shadow_identity_upgrade_ignores_obsolete_payloads_and_rejects_future_formats() {
    assert!(
        archives::revision(r#"{"protocol":1,"kind":"archive_page","page":{}}"#)
            .unwrap()
            .is_none()
    );
    assert!(archives::revision(r#"{"protocol":1,"origin":"old","clock":1,"table":"comments","before":null,"after":{"id":"wrong:1"}}"#).unwrap().is_none());
    assert!(archives::revision(r#"{"protocol":3,"kind":"archive_page","page":{}}"#).is_err());
}

#[test]
fn obsolete_shadow_journal_history_stays_retained_without_reappearing() {
    use serde_json::json;
    let f = Fixture::new();
    let db = f.db();
    seed(&db);
    install(&db, "a").unwrap();
    db.execute_batch("INSERT INTO comments(id,project_id,issue_number,author,body,created_at) VALUES(7,'p',1,'human:test','One comment',1);
        INSERT INTO fleet_row_ids VALUES('b','comments',17,7);
        INSERT INTO distributed_aliases VALUES('comments','a:7',7);
        ALTER TABLE distributed_meta DROP COLUMN format;").unwrap();
    let path = f.0.join("issues.sync.db");
    let mut engine = hey_boss_sync::Engine::open(&path).unwrap();
    let mut row = replica::rows(&db, "SELECT * FROM comments", &[])
        .unwrap()
        .remove(0);
    row["id"] = json!("wrong:7");
    let obsolete = serde_json::to_string(&Revision {
        protocol: 1,
        origin: "old".into(),
        clock: 999,
        table: "comments".into(),
        before: None,
        after: Some(row),
        resource: None,
        archive: None,
    })
    .unwrap();
    let retained = engine.put(&obsolete).unwrap();
    install(&db, "a").unwrap();
    while !baseline(&db, &mut engine, true).unwrap() {}
    capture_all(&db, &mut engine);
    db.execute_batch("UPDATE distributed_meta SET active=1; UPDATE fleet_meta SET role='peer';")
        .unwrap();
    materialize::drain(&db).unwrap();
    assert_eq!(
        replica::rows(&db, "SELECT id,body FROM comments", &[]).unwrap(),
        vec![json!({"id":7,"body":"One comment"})]
    );
    assert_eq!(identity::canonical(&db, "comments", 7).unwrap(), "b:17");
    assert_eq!(engine.payload(&retained).unwrap(), Some(obsolete.clone()));
    drop(engine);
    let mut engine = hey_boss_sync::Engine::open(&path).unwrap();
    capture_all(&db, &mut engine);
    assert_eq!(
        db.query_row("SELECT count(*) FROM comments", [], |r| r.get::<_, i64>(0))
            .unwrap(),
        1
    );
    assert_eq!(engine.payload(&retained).unwrap(), Some(obsolete));
}

#[test]
fn received_history_reuses_existing_legacy_rows_after_shadow_upgrade() {
    use serde_json::json;
    let f = Fixture::new();
    let db = f.db();
    seed(&db);
    install(&db, "c").unwrap();
    db.execute_batch("UPDATE distributed_meta SET controller='a';
        INSERT INTO comments(id,project_id,issue_number,author,body,created_at) VALUES(27,'p',1,'human:test','One comment',1);
        INSERT INTO events(id,project_id,issue_number,actor,action,data,created_at) VALUES(28,'p',1,'human:test','commented','{\"comment_id\":27}',1);
        INSERT INTO fleet_row_ids VALUES('b','comments',17,27);
        INSERT INTO fleet_row_ids VALUES('b','events',18,28);
        INSERT INTO distributed_aliases VALUES('comments','c:27',27);
        ALTER TABLE distributed_meta DROP COLUMN format;").unwrap();
    install(&db, "c").unwrap();
    for (table, entity) in [("comments", "b:17"), ("events", "b:18")] {
        let mut row = replica::rows(&db, &format!("SELECT * FROM {table}"), &[])
            .unwrap()
            .remove(0);
        row["id"] = json!(entity);
        if table == "events" {
            row["data"] = json!(json!({"comment_id":"b:17"}).to_string());
        }
        projection::reduce(
            &db,
            &Revision {
                protocol: PROTOCOL,
                origin: "a:baseline".into(),
                clock: 0,
                table: table.into(),
                before: None,
                after: Some(row),
                resource: None,
                archive: None,
            },
        )
        .unwrap();
    }
    db.execute_batch("UPDATE distributed_meta SET active=1; UPDATE fleet_meta SET role='peer';")
        .unwrap();
    materialize::drain(&db).unwrap();
    assert_eq!(
        replica::rows(&db, "SELECT id,body FROM comments", &[]).unwrap(),
        vec![json!({"id":27,"body":"One comment"})]
    );
    assert_eq!(
        replica::rows(
            &db,
            "SELECT id,json_extract(data,'$.comment_id') AS comment_id FROM events",
            &[]
        )
        .unwrap(),
        vec![json!({"id":28,"comment_id":27})]
    );
}

#[test]
fn forwarded_legacy_history_keeps_its_creation_identity_during_shadow_capture() {
    use serde_json::json;
    for (machine, comment, event) in [("a", 7, 8), ("b", 17, 18), ("c", 27, 28)] {
        let f = Fixture::new();
        let db = f.db();
        db.execute("UPDATE fleet_meta SET node=?1", [machine])
            .unwrap();
        seed(&db);
        install(&db, machine).unwrap();
        db.execute("UPDATE distributed_meta SET controller='a'", [])
            .unwrap();
        db.execute("INSERT INTO comments(id,project_id,issue_number,author,body,created_at) VALUES(?1,'p',1,'human:test','One original comment',1)", [comment]).unwrap();
        db.execute("INSERT INTO events(id,project_id,issue_number,actor,action,data,created_at) VALUES(?1,'p',1,'human:test','commented',?2,1)", rusqlite::params![event,json!({"comment_id":comment}).to_string()]).unwrap();
        if machine != "b" {
            db.execute(
                "INSERT INTO fleet_row_ids VALUES('b','comments',17,?1)",
                [comment],
            )
            .unwrap();
            db.execute(
                "INSERT INTO fleet_row_ids VALUES('b','events',18,?1)",
                [event],
            )
            .unwrap();
        }
        for (table, id, expected) in [("comments", comment, "b:17"), ("events", event, "b:18")] {
            let mut fact = Revision {
                protocol: PROTOCOL,
                origin: machine.into(),
                clock: 1,
                table: table.into(),
                before: None,
                after: Some(
                    replica::rows(
                        &db,
                        &format!("SELECT * FROM {table} WHERE id=?1"),
                        &[json!(id)],
                    )
                    .unwrap()
                    .remove(0),
                ),
                resource: None,
                archive: None,
            };
            identity::normalize(&db, &mut fact).unwrap();
            let row = fact.after.unwrap();
            assert_eq!(row["id"], expected, "{machine} {table}");
            if table == "events" {
                assert_eq!(
                    serde_json::from_str::<Value>(row["data"].as_str().unwrap()).unwrap()["comment_id"],
                    "b:17"
                );
            }
        }
    }
}

#[test]
fn legacy_companion_comment_keeps_identity_across_hot_sync_archive_and_restore() {
    let source = Fixture::new();
    let a = source.db();
    a.execute("UPDATE fleet_meta SET node='a'", []).unwrap();
    seed(&a);
    a.execute_batch("INSERT INTO comments(id,project_id,issue_number,author,body,created_at) VALUES(7,'p',1,'human:test','From companion',1);
        INSERT INTO fleet_row_ids(origin,table_name,origin_id,local_id) VALUES('legacy-companion','comments',17,7);").unwrap();
    install(&a, "a").unwrap();
    let target = Fixture::new();
    let b = target.db();
    install(&b, "b").unwrap();
    b.execute_batch("UPDATE fleet_meta SET node='b',role='peer'; UPDATE distributed_meta SET active=1,controller='a';").unwrap();
    let mut ea = hey_boss_sync::Engine::open(&source.0.join("sync.db")).unwrap();
    let mut eb = hey_boss_sync::Engine::open(&target.0.join("sync.db")).unwrap();
    while !baseline(&a, &mut ea, true).unwrap() {}
    transfer(&ea, &mut eb);
    capture_all(&b, &mut eb);
    let original: i64 = b
        .query_row("SELECT id FROM comments", [], |r| r.get(0))
        .unwrap();
    a.execute_batch("UPDATE issues SET state='closed',closed_by='human:test',closed_at=2;")
        .unwrap();
    assert!(crate::issues::archive::archive_issue(&a, "p", 1, 10_000_000_000).unwrap());
    while crate::issues::archive::cleanup_history(&a).unwrap() > 0 {}
    archives::prepare(&a, &mut ea).unwrap();
    capture_all(&a, &mut ea);
    transfer(&ea, &mut eb);
    capture_all(&b, &mut eb);
    crate::issues::archive::restore_issue(&b, "p", 1, 10_000_000_001).unwrap();
    assert_eq!(
        replica::rows(&b, "SELECT id,body FROM comments ORDER BY id", &[]).unwrap(),
        vec![serde_json::json!({"id":original,"body":"From companion"})]
    );
    capture_all(&b, &mut eb);
    transfer(&eb, &mut ea);
    a.execute_batch("UPDATE distributed_meta SET active=1; UPDATE fleet_meta SET role='peer';")
        .unwrap();
    capture_all(&a, &mut ea);
    assert_eq!(
        a.query_row("SELECT body FROM comments", [], |r| r.get::<_, String>(0))
            .unwrap(),
        "From companion"
    );
    assert_eq!(
        a.query_row(
            "SELECT count(*) FROM distributed_aliases WHERE table_name='comments'",
            [],
            |r| r.get::<_, i64>(0)
        )
        .unwrap(),
        1
    );
}

#[test]
fn independent_task_creation_does_not_reproject_the_project_history() {
    use serde_json::json;
    let f = Fixture::new();
    let db = f.db();
    install(&db, "a").unwrap();
    seed(&db);
    let mut template = replica::rows(&db, "SELECT * FROM issues WHERE number=1", &[])
        .unwrap()
        .remove(0);
    let columns = capture::columns(&db, "issues").unwrap();
    template
        .as_object_mut()
        .unwrap()
        .retain(|name, _| columns.contains(name));
    let tx = db.unchecked_transaction().unwrap();
    let mut fact = Revision {
        protocol: PROTOCOL,
        origin: "a".into(),
        clock: 1,
        table: "issues".into(),
        before: None,
        after: Some(template),
        resource: None,
        archive: None,
    };
    for number in 1..=256 {
        fact.after.as_mut().unwrap()["number"] = json!(number);
        projection::reduce(&tx, &fact).unwrap();
    }
    tx.execute("DELETE FROM distributed_dirty", []).unwrap();
    fact.after.as_mut().unwrap()["number"] = json!(257);
    projection::reduce(&tx, &fact).unwrap();
    let dirty = || {
        tx.query_row(
            "SELECT count(*) FROM distributed_dirty WHERE table_name='issues'",
            [],
            |r| r.get::<_, i64>(0),
        )
        .unwrap()
    };
    assert_eq!(
        dirty(),
        1,
        "Creating an independent task must not rewrite the project history"
    );

    // A dependency edit can affect cycle resolution, but independent tasks
    // cannot acquire or lose edges. Keep both sides of a cycle eligible.
    for (number, blockers) in [(1, "[2]"), (2, "[1]")] {
        tx.execute("DELETE FROM distributed_dirty", []).unwrap();
        fact.clock += 1;
        fact.after.as_mut().unwrap()["number"] = json!(number);
        fact.after.as_mut().unwrap()["blockers"] = json!("[]");
        fact.before = fact.after.clone();
        fact.after.as_mut().unwrap()["blockers"] = json!(blockers);
        projection::reduce(&tx, &fact).unwrap();
        assert_eq!(dirty(), number);
    }
    let graph = graph::blockers(&tx, "p").unwrap();
    assert_eq!(graph[&1], vec![2]);
    assert_eq!(graph[&2], Vec::<i64>::new());
    tx.execute("DELETE FROM distributed_dirty", []).unwrap();
    fact.clock += 1;
    fact.before = Some(
        projection::row(&tx, "issues", &json!({"project_id":"p", "number":1}))
            .unwrap()
            .unwrap(),
    );
    fact.after = fact.before.clone();
    fact.after.as_mut().unwrap()["blockers"] = json!("[]");
    projection::reduce(&tx, &fact).unwrap();
    assert_eq!(
        dirty(),
        2,
        "Removing an edge must reconsider the previously rejected cycle edge"
    );
    assert_eq!(graph::blockers(&tx, "p").unwrap()[&2], vec![1]);
    tx.rollback().unwrap();
}

#[test]
fn dependency_projection_does_not_load_large_requirement_bodies() {
    let f = Fixture::new();
    let db = f.db();
    install(&db, "a").unwrap();
    seed(&db);
    db.execute("UPDATE issues SET body=?1", ["x".repeat(1_500_000)])
        .unwrap();
    let mut engine = hey_boss_sync::Engine::open(&f.0.join("sync.db")).unwrap();
    capture_all(&db, &mut engine);
    let (dependencies, bytes) =
        crate::test_allocations::measure(|| graph::blockers(&db, "p").unwrap());
    assert_eq!(dependencies[&1], Vec::<i64>::new());
    assert!(
        bytes < 256 * 1024,
        "Dependency projection loaded document bodies: {bytes} bytes"
    );
}

#[test]
fn enrolled_replicas_gain_the_compact_dependency_graph_without_reenrollment() {
    let f = Fixture::new();
    let db = f.db();
    install(&db, "a").unwrap();
    seed(&db);
    let mut engine = hey_boss_sync::Engine::open(&f.0.join("sync.db")).unwrap();
    capture_all(&db, &mut engine);
    let dependencies = graph::blockers(&db, "p").unwrap();
    let before = replica::rows(&db, "SELECT * FROM distributed_meta", &[]).unwrap();
    let fields: i64 = db
        .query_row("SELECT count(*) FROM distributed_fields", [], |r| r.get(0))
        .unwrap();
    db.execute_batch("DROP TABLE IF EXISTS distributed_issue_graph")
        .unwrap();
    install(&db, "a").unwrap();
    assert_eq!(graph::blockers(&db, "p").unwrap(), dependencies);
    assert!(
        db.query_row(
            "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE name='distributed_issue_graph')",
            [],
            |r| r.get::<_, bool>(0)
        )
        .unwrap()
    );
    assert_eq!(
        replica::rows(&db, "SELECT * FROM distributed_meta", &[]).unwrap(),
        before
    );
    assert_eq!(
        db.query_row("SELECT count(*) FROM distributed_fields", [], |r| r
            .get::<_, i64>(0))
            .unwrap(),
        fields
    );
    let schema: i64 = db
        .query_row("PRAGMA schema_version", [], |r| r.get(0))
        .unwrap();
    install(&db, "a").unwrap();
    assert_eq!(
        db.query_row("PRAGMA schema_version", [], |r| r.get::<_, i64>(0))
            .unwrap(),
        schema
    );
}

#[test]
fn cutover_does_not_stop_at_a_full_page_of_pending_comment_parents() {
    let fa = Fixture::new();
    let a = fa.db();
    install(&a, "a").unwrap();
    seed(&a);
    a.execute_batch("INSERT INTO artifacts(project_id,id,title,body,created_at,updated_at) VALUES('p','doc','Document','',1,1);").unwrap();
    let fb = Fixture::new();
    let b = fb.db();
    install(&b, "b").unwrap();
    b.execute_batch("UPDATE distributed_meta SET active=1,controller='a'; UPDATE fleet_meta SET role='peer',node='b';").unwrap();
    let mut ea = hey_boss_sync::Engine::open(&fa.0.join("sync.db")).unwrap();
    let mut eb = hey_boss_sync::Engine::open(&fb.0.join("sync.db")).unwrap();
    capture_all(&a, &mut ea);
    transfer(&ea, &mut eb);
    capture_all(&b, &mut eb);
    a.execute_batch("INSERT INTO artifact_comments(id,project_id,artifact_id,author,body,created_at) VALUES(2000,'p','doc','human:test','Parent',1);
        WITH RECURSIVE numbers(n) AS (VALUES(1000) UNION ALL SELECT n+1 FROM numbers WHERE n<1129)
        INSERT INTO artifact_comments(id,project_id,artifact_id,parent,author,body,created_at) SELECT n,'p','doc',2000,'human:test','Reply',2 FROM numbers;").unwrap();
    b.execute("UPDATE distributed_meta SET active=0", [])
        .unwrap();
    capture_all(&a, &mut ea);
    transfer(&ea, &mut eb);
    capture_all(&b, &mut eb);
    let tx = b.unchecked_transaction().unwrap();
    tx.execute("UPDATE distributed_meta SET active=1", [])
        .unwrap();
    materialize::drain(&tx).unwrap();
    tx.commit().unwrap();
    assert_eq!(
        b.query_row("SELECT count(*) FROM artifact_comments", [], |r| r
            .get::<_, i64>(0))
            .unwrap(),
        131
    );
    assert_eq!(b.query_row("SELECT count(*) FROM artifact_comments c JOIN artifact_comments p ON c.parent=p.id WHERE p.body='Parent'", [], |r| r.get::<_,i64>(0)).unwrap(), 130);
}

#[test]
fn shadow_cutover_retries_relationships_after_later_task_pages_materialize() {
    let fa = Fixture::new();
    let a = fa.db();
    install(&a, "a").unwrap();
    seed(&a);
    a.execute_batch("WITH RECURSIVE numbers(n) AS (VALUES(2) UNION ALL SELECT n+1 FROM numbers WHERE n<130)
        INSERT INTO issues(project_id,number,title,body,state,created_by,created_at,updated_at,version,labels)
        SELECT 'p',n,'Task','','open','human:test',1,1,1,'[]' FROM numbers;
        INSERT INTO issue_subtasks(project_id,parent_number,child_number,created_by,created_at) VALUES('p',99,98,'human:test',1);").unwrap();
    let fb = Fixture::new();
    let b = fb.db();
    install(&b, "b").unwrap();
    let mut ea = hey_boss_sync::Engine::open(&fa.0.join("sync.db")).unwrap();
    let mut eb = hey_boss_sync::Engine::open(&fb.0.join("sync.db")).unwrap();
    capture_all(&a, &mut ea);
    transfer(&ea, &mut eb);
    capture_all(&b, &mut eb);
    let tx = b.unchecked_transaction().unwrap();
    tx.execute("UPDATE distributed_meta SET active=1", [])
        .unwrap();
    materialize::drain(&tx).unwrap();
    tx.commit().unwrap();
    assert_eq!(
        b.query_row("SELECT count(*) FROM issues", [], |r| r.get::<_, i64>(0))
            .unwrap(),
        130
    );
    assert_eq!(
        b.query_row(
            "SELECT parent_number FROM issue_subtasks WHERE child_number=98",
            [],
            |r| r.get::<_, i64>(0)
        )
        .unwrap(),
        99
    );
}

#[test]
fn subtask_received_before_its_parent_is_retried_when_the_task_arrives() {
    use serde_json::json;
    let f = Fixture::new();
    let db = f.db();
    install(&db, "a").unwrap();
    seed(&db);
    let edge = Revision {
        protocol: PROTOCOL,
        origin: "a".into(),
        clock: 1,
        table: "issue_subtasks".into(),
        before: None,
        after: Some(
            json!({"project_id":"p","parent_number":2,"child_number":1,"created_at":1,"created_by":"human:test"}),
        ),
        resource: None,
        archive: None,
    };
    projection::reduce(&db, &edge).unwrap();
    materialize::apply(&db).unwrap();
    assert_eq!(
        db.query_row("SELECT count(*) FROM issue_subtasks", [], |r| r
            .get::<_, i64>(0))
            .unwrap(),
        0
    );
    let mut parent =
        replica::current_row(&db, "issues", &json!({"project_id":"p","number":1})).unwrap();
    parent["number"] = json!(2);
    let allowed = capture::columns(&db, "issues").unwrap();
    parent
        .as_object_mut()
        .unwrap()
        .retain(|k, _| allowed.contains(k));
    projection::reduce(
        &db,
        &Revision {
            protocol: PROTOCOL,
            origin: "b".into(),
            clock: 2,
            table: "issues".into(),
            before: None,
            after: Some(parent),
            resource: None,
            archive: None,
        },
    )
    .unwrap();
    materialize::apply(&db).unwrap();
    assert_eq!(
        db.query_row("SELECT count(*) FROM issue_subtasks", [], |r| r
            .get::<_, i64>(0))
            .unwrap(),
        1
    );
    assert_eq!(
        db.query_row(
            "SELECT count(*) FROM distributed_rejections WHERE table_name='issue_subtasks'",
            [],
            |r| r.get::<_, i64>(0)
        )
        .unwrap(),
        0
    );
}

#[test]
fn concurrent_dependency_edges_converge_to_an_acyclic_graph() {
    use serde_json::json;
    let first = Fixture::new();
    let a = first.db();
    install(&a, "a").unwrap();
    seed(&a);
    let second = Fixture::new();
    let b = second.db();
    install(&b, "b").unwrap();
    seed(&b);
    for db in [&a, &b] {
        db.execute_batch("INSERT INTO issues(project_id,number,title,body,state,created_by,created_at,updated_at,version,labels) VALUES('p',2,'Other','','open','human:test',1,1,1,'[]');").unwrap();
        db.execute("UPDATE distributed_meta SET active=1", [])
            .unwrap();
    }
    let edge = |origin: &str, parent, child| Revision {
        protocol: PROTOCOL,
        origin: origin.into(),
        clock: 1,
        table: "issue_subtasks".into(),
        before: None,
        after: Some(
            json!({"project_id":"p","parent_number":parent,"child_number":child,"created_at":1,"created_by":"human:test"}),
        ),
        resource: None,
        archive: None,
    };
    let e1 = edge("a", 1, 2);
    let e2 = edge("b", 2, 1);
    for (db, facts) in [(&a, [&e1, &e2]), (&b, [&e2, &e1])] {
        for fact in facts {
            let tx = db.unchecked_transaction().unwrap();
            projection::reduce(&tx, fact).unwrap();
            materialize::apply(&tx).unwrap();
            tx.commit().unwrap();
        }
    }
    let rows = |db: &Connection| {
        replica::rows(
            db,
            "SELECT parent_number,child_number FROM issue_subtasks ORDER BY child_number",
            &[],
        )
        .unwrap()
    };
    assert_eq!(rows(&a), rows(&b));
    assert_eq!(rows(&a).len(), 1);
}

#[test]
fn field_merges_converge_without_losing_independent_edits_or_reviving_deletions() {
    use serde_json::json;
    let first = Fixture::new();
    let a = first.db();
    install(&a, "a").unwrap();
    let second = Fixture::new();
    let b = second.db();
    install(&b, "b").unwrap();
    let initial = json!({"id":"p","name":"Initial","hidden_at":null});
    let renamed = json!({"id":"p","name":"Renamed","hidden_at":null});
    let hidden = json!({"id":"p","name":"Initial","hidden_at":100});
    let fact = |origin: &str, clock, before, after| Revision {
        protocol: PROTOCOL,
        origin: origin.into(),
        clock,
        table: "projects".into(),
        before,
        after,
        resource: None,
        archive: None,
    };
    let create = fact("seed", 0, None, Some(initial.clone()));
    let rename = fact("a", 1, Some(initial.clone()), Some(renamed.clone()));
    let hide = fact("b", 1, Some(initial.clone()), Some(hidden));
    for f in [&create, &rename, &hide] {
        projection::reduce(&a, f).unwrap();
    }
    for f in [&hide, &rename, &create, &rename] {
        projection::reduce(&b, f).unwrap();
    }
    let key = json!({"id":"p"});
    let expected = json!({"id":"p","name":"Renamed","hidden_at":100});
    assert_eq!(
        projection::row(&a, "projects", &key).unwrap(),
        Some(expected.clone())
    );
    assert_eq!(
        projection::row(&b, "projects", &key).unwrap(),
        Some(expected)
    );
    let delete = fact("a", 2, Some(renamed.clone()), None);
    let late_edit = fact(
        "b",
        10,
        Some(renamed),
        Some(json!({"id":"p","name":"Late","hidden_at":null})),
    );
    for f in [&delete, &late_edit] {
        projection::reduce(&a, f).unwrap();
    }
    for f in [&late_edit, &delete] {
        projection::reduce(&b, f).unwrap();
    }
    assert_eq!(projection::row(&a, "projects", &key).unwrap(), None);
    assert_eq!(projection::row(&b, "projects", &key).unwrap(), None);
}

#[test]
fn capture_commits_with_local_edits_and_retries_after_storage_restart() {
    let f = Fixture::new();
    let db = f.db();
    install(&db, "node-a").unwrap();
    db.execute(
        "INSERT INTO projects(id,name,next_number) VALUES('p','Before',1)",
        [],
    )
    .unwrap();
    {
        let tx = db.unchecked_transaction().unwrap();
        tx.execute("UPDATE projects SET activity_at=100", [])
            .unwrap();
    }
    db.execute("UPDATE projects SET activity_at=200", [])
        .unwrap();
    let mut engine = hey_boss_sync::Engine::open(&f.0.join("sync.db")).unwrap();
    assert_eq!(export(&db, &mut engine).unwrap(), 2);
    assert_eq!(export(&db, &mut engine).unwrap(), 0);
    let facts = engine.pending(0).unwrap();
    assert_eq!(facts.len(), 2);
    let last: Revision = serde_json::from_str(&facts[1].2).unwrap();
    assert_eq!(last.after.unwrap()["activity_at"], 200);
    // Simulate a crash after the engine commit, before the app checkpoint.
    db.execute("UPDATE distributed_meta SET exported=0", [])
        .unwrap();
    drop(engine);
    let mut engine = hey_boss_sync::Engine::open(&f.0.join("sync.db")).unwrap();
    assert_eq!(export(&db, &mut engine).unwrap(), 2);
    assert_eq!(engine.head().unwrap(), 2);
    assert!(install(&db, "different-node").is_err());
}

#[test]
fn upgrading_job_history_view_refreshes_machine_metadata_capture() {
    let f = Fixture::new();
    let db = f.db();
    install(&db, "a").unwrap();
    db.execute_batch("DROP VIEW distributed_job_runs; CREATE VIEW distributed_job_runs AS SELECT sequence,id FROM distributed_job_attempts;
        DROP TRIGGER distributed_capture_scheduled_job_runs_INSERT;
        CREATE TRIGGER distributed_capture_scheduled_job_runs_INSERT AFTER INSERT ON scheduled_job_runs BEGIN SELECT 1; END;") .unwrap();
    install(&db, "a").unwrap();
    let columns = replica::rows(&db, "PRAGMA table_info(distributed_job_runs)", &[]).unwrap();
    assert!(columns.iter().any(|c| c["name"] == "parent_run_id"));
    assert!(columns.iter().any(|c| c["name"] == "target_machine"));
    let trigger:String=db.query_row("SELECT sql FROM sqlite_master WHERE name='distributed_capture_scheduled_job_runs_INSERT'",[],|r|r.get(0)).unwrap();
    assert!(trigger.contains("parent_run_id"));
    assert!(trigger.contains("target_machine"));
    assert!(columns.iter().any(|c| c["name"] == "arrival"));
    assert!(trigger.contains("arrival"));
    assert!(columns.iter().any(|c| c["name"] == "watch"));
    assert!(trigger.contains("watch"));
}

#[test]
fn partitioned_launches_converge_and_only_the_losing_owner_cancels() {
    use crate::issues::allocations::{self, Clock};
    for both_launch in [false, true] {
        for reverse in [false, true] {
            let fa = Fixture::new();
            let a = fa.db();
            install(&a, "a").unwrap();
            let fb = Fixture::new();
            let b = fb.db();
            install(&b, "b").unwrap();
            let mut ea = hey_boss_sync::Engine::open(&fa.0.join("sync.db")).unwrap();
            let mut eb = hey_boss_sync::Engine::open(&fb.0.join("sync.db")).unwrap();
            for (db, node) in [(&a, "a"), (&b, "b")] {
                db.execute("UPDATE fleet_meta SET node=?1,role='peer'", [node])
                    .unwrap();
                db.execute("UPDATE distributed_meta SET active=1", [])
                    .unwrap();
            }
            seed(&a);
            capture_all(&a, &mut ea);
            transfer(&ea, &mut eb);
            capture_all(&b, &mut eb);
            for (db, node) in [(&a, "a"), (&b, "b")] {
                db.execute("INSERT INTO worker_runs(id,project_id,issue_number,job,actor_id,state,owner_pid,owner_start,machine,started_at,updated_at) VALUES(?1,'p',1,'{}',?1,'reserved',?2,?3,?1,2,2)",rusqlite::params![node,std::process::id(),crate::agents::process_identity(std::process::id()).unwrap()]).unwrap();
                allocations::maintain(db).unwrap();
                assert!(allocations::launch(db, node).unwrap().is_some());
                db.execute("UPDATE worker_allocation_observations SET ready_tick=0", [])
                    .unwrap();
            }
            allocations::launch(&a, "a").unwrap();
            if both_launch {
                allocations::launch(&b, "b").unwrap();
            }
            capture_all(&a, &mut ea);
            capture_all(&b, &mut eb);
            for _ in 0..2 {
                if reverse {
                    transfer(&eb, &mut ea);
                    capture_all(&a, &mut ea);
                }
                transfer(&ea, &mut eb);
                capture_all(&b, &mut eb);
                transfer(&eb, &mut ea);
                capture_all(&a, &mut ea);
            }
            for db in [&a, &b] {
                allocations::reconcile(db, &Clock::read().unwrap()).unwrap();
                assert!(allocations::owns(db, "a", "p", 1).unwrap());
                assert!(!allocations::owns(db, "b", "p", 1).unwrap());
                assert_eq!(
                    db.query_row("SELECT node FROM fleet_allocations", [], |r| r
                        .get::<_, String>(0))
                        .unwrap(),
                    "a"
                );
                assert_eq!(
                    db.query_row("SELECT count(*) FROM worker_runs", [], |r| r
                        .get::<_, i64>(0))
                        .unwrap(),
                    1,
                    "Never import executable process ownership"
                );
            }
            assert_eq!(allocations::launch(&b, "b").unwrap_err().code, "cancelled");
            b.execute("UPDATE worker_runs SET finished_at=3,state='cancelled'", [])
                .unwrap();
            capture_all(&b, &mut eb);
            transfer(&eb, &mut ea);
            capture_all(&a, &mut ea);
            assert!(allocations::owns(&a, "a", "p", 1).unwrap());
            assert_eq!(
                a.query_row("SELECT count(*) FROM distributed_attempts", [], |r| r
                    .get::<_, i64>(0))
                    .unwrap(),
                2,
                "Keep both histories"
            );
        }
    }
}

#[test]
fn conflicting_archive_does_not_block_other_tasks_and_retries_after_repair() {
    use serde_json::json;
    for superseded in [false, true] {
        let source = Fixture::new();
        let a = source.db();
        a.execute("UPDATE fleet_meta SET node='a'", []).unwrap();
        seed(&a);
        a.execute_batch("INSERT INTO comments(id,project_id,issue_number,author,body,created_at) VALUES(1,'p',1,'human:test','Archived finding',1); UPDATE issues SET state='closed',closed_by='human:test',closed_at=2;").unwrap();
        assert!(crate::issues::archive::archive_issue(&a, "p", 1, 10_000_000_000).unwrap());
        while crate::issues::archive::cleanup_history(&a).unwrap() > 0 {}
        install(&a, "a").unwrap();
        let target = Fixture::new();
        let b = target.db();
        seed(&b);
        b.execute_batch("INSERT INTO issues(project_id,number,title,body,state,created_by,created_at,updated_at,version,labels) VALUES('p',2,'Another task','Unrelated work','open','human:test',1,1,1,'[]'); INSERT INTO comments(id,project_id,issue_number,author,body,created_at) VALUES(99,'p',2,'human:test','Keep this unrelated comment',1); INSERT INTO fleet_row_ids VALUES('a','comments',1,99); UPDATE fleet_meta SET node='b',role='peer';").unwrap();
        install(&b, "b").unwrap();
        b.execute("UPDATE distributed_meta SET active=1,controller='a'", [])
            .unwrap();
        b.execute("DROP TABLE distributed_archive_failures", [])
            .unwrap();
        install(&b, "b").unwrap(); // Additive migration on an enrolled database.
        let mut ea = hey_boss_sync::Engine::open(&source.0.join("sync.db")).unwrap();
        let mut eb = hey_boss_sync::Engine::open(&target.0.join("sync.db")).unwrap();
        for _ in 0..100 {
            archives::prepare(&a, &mut ea).unwrap();
            if baseline(&a, &mut ea, true).unwrap() {
                break;
            }
        }
        let mut task =
            replica::current_row(&b, "issues", &json!({"project_id":"p","number":2})).unwrap();
        task["title"] = json!("Unrelated task update arrived");
        let columns = capture::columns(&b, "issues").unwrap();
        task.as_object_mut()
            .unwrap()
            .retain(|column, _| columns.contains(column));
        ea.put(
            &serde_json::to_string(&Revision {
                protocol: PROTOCOL,
                origin: "a".into(),
                clock: 100,
                table: "issues".into(),
                before: None,
                after: Some(task),
                archive: None,
                resource: None,
            })
            .unwrap(),
        )
        .unwrap();
        transfer(&ea, &mut eb);
        for _ in 0..20 {
            import(&b, &eb).unwrap();
        }
        assert_eq!(
            b.query_row("SELECT projected FROM distributed_meta", [], |r| r
                .get::<_, i64>(0))
                .unwrap(),
            eb.head().unwrap()
        );
        assert_eq!(
            b.query_row("SELECT title FROM issues WHERE number=2", [], |r| r
                .get::<_, String>(0))
                .unwrap(),
            "Unrelated task update arrived"
        );
        assert_eq!(
            b.query_row("SELECT body FROM comments WHERE id=99", [], |r| r
                .get::<_, String>(0))
                .unwrap(),
            "Keep this unrelated comment"
        );
        assert_eq!(
            b.query_row(
                "SELECT count(*) FROM distributed_archive_failures",
                [],
                |r| r.get::<_, i64>(0)
            )
            .unwrap(),
            1
        );
        assert!(
            b.query_row("SELECT count(*) FROM distributed_rejections", [], |r| r
                .get::<_, i64>(0))
                .unwrap()
                > 0
        );
        drop(b);
        let b = target.db(); // Retained repair state survives an owner restart.
        if superseded {
            crate::issues::archive::restore_issue(&a, "p", 1, 10_000_000_001).unwrap();
            a.execute_batch("DELETE FROM fleet_row_ids WHERE table_name='comments'; DELETE FROM distributed_aliases WHERE table_name='comments'; INSERT INTO fleet_row_ids VALUES('correct','comments',1,1); UPDATE issues SET title='Verified newer copy';").unwrap();
            assert!(crate::issues::archive::archive_issue(&a, "p", 1, 20_000_000_000).unwrap());
            archives::prepare(&a, &mut ea).unwrap();
            let mut row =
                replica::current_row(&a, "issues", &json!({"project_id":"p","number":1})).unwrap();
            let columns = capture::columns(&a, "issues").unwrap();
            row.as_object_mut()
                .unwrap()
                .retain(|name, _| columns.contains(name));
            let mut fact = Revision {
                protocol: PROTOCOL,
                origin: "a".into(),
                clock: 1000,
                table: "issues".into(),
                before: None,
                after: Some(row),
                archive: None,
                resource: None,
            };
            assert!(archives::capture(&a, &mut fact).unwrap());
            ea.put(&serde_json::to_string(&fact).unwrap()).unwrap();
            transfer(&ea, &mut eb);
            for _ in 0..20 {
                import(&b, &eb).unwrap();
            }
            b.execute("UPDATE distributed_archive_failures SET attempted_at=0", [])
                .unwrap();
        } else {
            b.execute_batch("DELETE FROM fleet_row_ids WHERE origin='a' AND table_name='comments'; DELETE FROM distributed_aliases WHERE table_name='comments' AND entity='a:1'; UPDATE distributed_archive_failures SET attempted_at=0;").unwrap();
        }
        for _ in 0..20 {
            import(&b, &eb).unwrap();
        }
        assert_eq!(
            b.query_row(
                "SELECT count(*) FROM distributed_archive_failures",
                [],
                |r| r.get::<_, i64>(0)
            )
            .unwrap(),
            0
        );
        assert_eq!(
            b.query_row("SELECT count(*) FROM distributed_rejections", [], |r| r
                .get::<_, i64>(0))
                .unwrap(),
            0
        );
        assert_eq!(
            b.query_row(
                "SELECT count(*) FROM comments WHERE issue_number=1 AND body='Archived finding'",
                [],
                |r| r.get::<_, i64>(0)
            )
            .unwrap(),
            1
        );
        assert_eq!(
            b.query_row("SELECT body FROM comments WHERE id=99", [], |r| r
                .get::<_, String>(0))
                .unwrap(),
            "Keep this unrelated comment"
        );
        assert_eq!(
            b.query_row(
                "SELECT count(*) FROM distributed_archive_supersessions",
                [],
                |r| r.get::<_, i64>(0)
            )
            .unwrap(),
            i64::from(superseded)
        );
    }
}

#[test]
fn secret_revisions_are_not_issue_revisions() {
    assert!(
        archives::revision(
            r#"{"protocol":2,"kind":"secret_revision_v1","revision":{"encrypted":"synthetic"}}"#
        )
        .unwrap()
        .is_none()
    );
}

#[test]
fn retired_map_records_do_not_block_sync_or_recreate_schema() {
    let f = Fixture::new();
    let db = f.db();
    install(&db, "a").unwrap();
    let mut engine = hey_boss_sync::Engine::open(&f.0.join("sync.db")).unwrap();
    for (clock, table) in ["mindmaps", "mindmap_nodes", "mindmap_links", "projects"]
        .into_iter()
        .enumerate()
    {
        let fact = Revision {
            protocol: PROTOCOL,
            origin: "old-peer".into(),
            clock: clock as i64 + 1,
            table: table.into(),
            before: None,
            after: Some(serde_json::json!({"id":"p","name":"Surviving project"})),
            resource: None,
            archive: None,
        };
        engine.put(&serde_json::to_string(&fact).unwrap()).unwrap();
    }
    assert_eq!(import(&db, &engine).unwrap(), 4);
    assert_eq!(import(&db, &engine).unwrap(), 0);
    assert!(
        projection::row(&db, "projects", &serde_json::json!({"id":"p"}))
            .unwrap()
            .is_some()
    );
    assert_eq!(
        db.query_row(
            "SELECT count(*) FROM sqlite_master WHERE name LIKE 'mindmap%'",
            [],
            |r| r.get::<_, i64>(0)
        )
        .unwrap(),
        0
    );
}

#[test]
fn upgrade_retires_map_capture_and_accepts_legacy_project_settings() {
    use serde_json::json;
    let f = Fixture::new();
    let db = f.db();
    install(&db, "a").unwrap();
    seed(&db);
    db.execute_batch("ALTER TABLE project_settings ADD COLUMN mindmaps_enabled INTEGER NOT NULL DEFAULT 1;
        CREATE TABLE mindmap_nodes(id TEXT PRIMARY KEY);
        INSERT INTO mindmap_nodes VALUES('saved');
        CREATE TRIGGER distributed_capture_mindmap_nodes_INSERT AFTER INSERT ON mindmap_nodes BEGIN
          UPDATE distributed_meta SET clock=clock+1;
          INSERT INTO distributed_outbox SELECT clock,'mindmap_nodes',NULL,json_object('id',NEW.id) FROM distributed_meta;
        END;
        INSERT INTO mindmap_nodes VALUES('pending');
        INSERT INTO distributed_dirty VALUES('mindmap_nodes','{}');
        INSERT INTO distributed_rejections VALUES('mindmap_nodes','{}','old conflict');").unwrap();
    install(&db, "a").unwrap();
    assert_eq!(db.query_row("SELECT count(*) FROM sqlite_master WHERE name='distributed_capture_mindmap_nodes_INSERT'", [], |r| r.get::<_, i64>(0)).unwrap(), 0);
    for table in [
        "distributed_outbox",
        "distributed_dirty",
        "distributed_rejections",
    ] {
        assert_eq!(
            db.query_row(
                &format!("SELECT count(*) FROM {table} WHERE table_name='mindmap_nodes'"),
                [],
                |r| r.get::<_, i64>(0)
            )
            .unwrap(),
            0
        );
    }
    assert_eq!(
        db.query_row("SELECT count(*) FROM mindmap_nodes", [], |r| r
            .get::<_, i64>(0))
            .unwrap(),
        2,
        "keep saved data dormant"
    );
    let fact = Revision {
        protocol: PROTOCOL,
        origin: "old-peer".into(),
        clock: 100,
        table: "project_settings".into(),
        before: None,
        after: Some(json!({"project_id":"p","artifacts_enabled":0,"mindmaps_enabled":0})),
        resource: None,
        archive: None,
    };
    projection::reduce(&db, &fact).unwrap();
    let row = projection::row(&db, "project_settings", &json!({"project_id":"p"}))
        .unwrap()
        .unwrap();
    assert_eq!(row["artifacts_enabled"], 0);
    assert!(row.get("mindmaps_enabled").is_none());
    assert!(
        !capture::columns(&db, "project_settings")
            .unwrap()
            .iter()
            .any(|c| c == "mindmaps_enabled")
    );
}

#[test]
fn commit_review_snapshots_and_laptop_feedback_sync_without_a_checkout() {
    let fa = Fixture::new();
    let a = fa.db();
    install(&a, "a").unwrap();
    seed(&a);
    a.execute_batch(
        "UPDATE distributed_meta SET active=1; UPDATE fleet_meta SET role='peer',node='a';",
    )
    .unwrap();
    let fb = Fixture::new();
    let b = fb.db();
    install(&b, "b").unwrap();
    b.execute_batch("UPDATE distributed_meta SET active=1,controller='a'; UPDATE fleet_meta SET role='peer',node='b';").unwrap();
    a.execute_batch("INSERT INTO commit_shelf VALUES('p','abcdef0123456789','raw',1,100);
        INSERT INTO commit_reviews VALUES('p',1,'abcdef0123456789','{\"patch\":\"whole patch\\n\"}','Original message');
        INSERT INTO commit_review_comments VALUES('comment-a','p',1,'abcdef0123456789','{\"file\":\"x.rs\",\"side\":\"new\",\"line\":1}','exact source','Please fix','human:boss',1,1);").unwrap();
    let mut ea = hey_boss_sync::Engine::open(&fa.0.join("sync.db")).unwrap();
    let mut eb = hey_boss_sync::Engine::open(&fb.0.join("sync.db")).unwrap();
    capture_all(&a, &mut ea);
    transfer(&ea, &mut eb);
    capture_all(&b, &mut eb);
    assert_eq!(
        b.query_row(
            "SELECT json_extract(snapshot,'$.patch') FROM commit_reviews",
            [],
            |r| r.get::<_, String>(0)
        )
        .unwrap(),
        "whole patch\n"
    );
    assert_eq!(
        b.query_row(
            "SELECT raw_commit FROM commit_shelf WHERE project_id='p' AND issue_number=1",
            [],
            |r| r.get::<_, String>(0)
        )
        .unwrap(),
        "raw"
    );
    b.execute_batch("UPDATE commit_reviews SET message='Edited on laptop'; UPDATE commit_review_comments SET body='Changed on laptop',updated_at=2;").unwrap();
    capture_all(&b, &mut eb);
    transfer(&eb, &mut ea);
    capture_all(&a, &mut ea);
    assert_eq!(
        a.query_row("SELECT message FROM commit_reviews", [], |r| r
            .get::<_, String>(0))
            .unwrap(),
        "Edited on laptop"
    );
    assert_eq!(
        a.query_row("SELECT body FROM commit_review_comments", [], |r| r
            .get::<_, String>(0))
            .unwrap(),
        "Changed on laptop"
    );
    // Older peers detached shelf reviews by updating their composite key in place.
    b.execute_batch("UPDATE commit_reviews SET issue_number=0;
        UPDATE commit_review_comments SET issue_number=0;
        UPDATE commit_shelf SET issue_number=0;
        UPDATE issues SET state='closed',closed_by='human:test',closed_at=101 WHERE project_id='p' AND number=1;").unwrap();
    capture_all(&b, &mut eb);
    transfer(&eb, &mut ea);
    capture_all(&a, &mut ea);
    assert_eq!(
        a.query_row("SELECT count(*) FROM commit_reviews", [], |r| r
            .get::<_, i64>(0))
            .unwrap(),
        1
    );
    assert_eq!(
        a.query_row("SELECT message FROM commit_reviews JOIN commit_shelf USING(project_id,issue_number,sha) JOIN commit_review_comments USING(project_id,issue_number,sha) WHERE issue_number=0", [], |r| r.get::<_, String>(0)).unwrap(),
        "Edited on laptop"
    );
    assert_eq!(
        a.query_row(
            "SELECT state FROM issues WHERE project_id='p' AND number=1",
            [],
            |r| r.get::<_, String>(0)
        )
        .unwrap(),
        "closed"
    );
    b.execute("DELETE FROM commit_review_comments", []).unwrap();
    capture_all(&b, &mut eb);
    transfer(&eb, &mut ea);
    capture_all(&a, &mut ea);
    assert_eq!(
        a.query_row("SELECT count(*) FROM commit_review_comments", [], |r| r
            .get::<_, i64>(0))
            .unwrap(),
        0
    );
}

#[test]
fn project_configuration_offline_history_survives_conflicts_and_remote_undo() {
    use serde_json::json;
    let fa = Fixture(std::env::current_dir().unwrap().join(format!(
        ".config-replica-a-{}",
        crate::issues::worker::random_id().unwrap()
    )));
    let fb = Fixture(std::env::current_dir().unwrap().join(format!(
        ".config-replica-b-{}",
        crate::issues::worker::random_id().unwrap()
    )));
    for f in [&fa, &fb] {
        std::fs::create_dir(&f.0).unwrap();
    }
    let a = fa.db();
    let b = fb.db();
    for (db, node) in [(&a, "a"), (&b, "b")] {
        install(db, node).unwrap();
        db.execute("UPDATE distributed_meta SET active=1", [])
            .unwrap();
        db.execute("UPDATE fleet_meta SET node=?1,role='peer'", [node])
            .unwrap();
    }
    seed(&a);
    let mut ea = hey_boss_sync::Engine::open(&fa.0.join("sync.db")).unwrap();
    let mut eb = hey_boss_sync::Engine::open(&fb.0.join("sync.db")).unwrap();
    capture_all(&a, &mut ea);
    transfer(&ea, &mut eb);
    capture_all(&b, &mut eb);
    let call = |fixture: &Fixture, node: &str, operation: Value| {
        let request = serde_json::from_value(json!({"version":1,"project":{"id":"p","name":"Project"},"actor":{"id":format!("human:{node}"),"kind":"human","machine":node,"host":node,"cwd":fixture.0,"source":"test"},"operation":operation})).unwrap();
        crate::issues::Store::open(&fixture.0.join("issues.db"))
            .unwrap()
            .execute(&request)
            .unwrap()
    };
    // Both replicas edit the same prompt while disconnected.
    let first = call(
        &fa,
        "a",
        json!({"action":"configure_project","prompt":include_str!("../../../issues/prompts/workspace-checkout.md")}),
    );
    let second = call(
        &fb,
        "b",
        json!({"action":"configure_project","prompt":include_str!("../../../issues/prompts/delivery-main.md")}),
    );
    assert_ne!(first["revision"], second["revision"]);
    capture_all(&a, &mut ea);
    capture_all(&b, &mut eb);
    transfer(&ea, &mut eb);
    transfer(&eb, &mut ea);
    capture_all(&a, &mut ea);
    capture_all(&b, &mut eb);
    let settings = json!({"action":"project_settings"});
    assert_eq!(
        call(&fa, "a", settings.clone())["prompt"],
        call(&fb, "b", settings.clone())["prompt"]
    );
    let history = json!({"action":"project_config","operation":{"command":"history"}});
    let left = call(&fa, "a", history.clone());
    let right = call(&fb, "b", history.clone());
    assert_eq!(left["revisions"], right["revisions"]);
    assert_eq!(left["revisions"].as_array().unwrap().len(), 2);
    // Undo a revision authored on the other machine, then deliver it twice.
    call(
        &fb,
        "b",
        json!({"action":"project_config","operation":{"command":"undo","revision":first["revision"]}}),
    );
    capture_all(&b, &mut eb);
    transfer(&eb, &mut ea);
    transfer(&eb, &mut ea);
    capture_all(&a, &mut ea);
    assert_eq!(
        call(&fa, "a", settings.clone())["prompt"],
        call(&fb, "b", settings)["prompt"]
    );
    assert_eq!(
        call(&fa, "a", history)["revisions"]
            .as_array()
            .unwrap()
            .len(),
        3
    );
    assert_eq!(
        a.query_row("SELECT count(*) FROM distributed_rejections", [], |r| r
            .get::<_, i64>(0))
            .unwrap(),
        0
    );
    assert_eq!(
        b.query_row("SELECT count(*) FROM distributed_rejections", [], |r| r
            .get::<_, i64>(0))
            .unwrap(),
        0
    );
}

#[test]
fn pr_review_comments_and_edited_wording_replicate() {
    let fa = Fixture::new();
    let a = fa.db();
    install(&a, "a").unwrap();
    seed(&a);
    let fb = Fixture::new();
    let b = fb.db();
    install(&b, "b").unwrap();
    a.execute_batch("UPDATE distributed_meta SET active=1; UPDATE fleet_meta SET role='peer',node='a'; INSERT INTO pr_code_reviews VALUES(45,'p',8,'abc','Fix timezone','submitted','APPROVE','Looks good',2,1,2,'',''); INSERT INTO pr_code_comments VALUES(43,'p',45,1,'{}','context line','Check timezone'); INSERT INTO issue_code_reviews VALUES('p',1,45);").unwrap();
    b.execute_batch("UPDATE distributed_meta SET active=1,controller='a'; UPDATE fleet_meta SET role='peer',node='b';").unwrap();
    let mut ea = hey_boss_sync::Engine::open(&fa.0.join("sync.db")).unwrap();
    let mut eb = hey_boss_sync::Engine::open(&fb.0.join("sync.db")).unwrap();
    capture_all(&a, &mut ea);
    transfer(&ea, &mut eb);
    capture_all(&b, &mut eb);
    assert_eq!(
        b.query_row("SELECT count(*) FROM issue_code_reviews WHERE project_id='p' AND issue_number=1 AND review_id=45", [], |r| r.get::<_, i64>(0)).unwrap(),
        1
    );
    assert_eq!(
        b.query_row(
            "SELECT body FROM pr_code_comments WHERE review_id=45",
            [],
            |r| r.get::<_, String>(0)
        )
        .unwrap(),
        "Check timezone"
    );
    b.execute_batch("UPDATE pr_code_comments SET body='Please cover midnight' WHERE id=43; UPDATE pr_code_reviews SET version=3 WHERE id=45").unwrap();
    capture_all(&b, &mut eb);
    transfer(&eb, &mut ea);
    capture_all(&a, &mut ea);
    assert_eq!(
        a.query_row(
            "SELECT body FROM pr_code_comments WHERE review_id=45",
            [],
            |r| r.get::<_, String>(0)
        )
        .unwrap(),
        "Please cover midnight"
    );
}

#[path = "resilience_tests.rs"]
mod resilience;
