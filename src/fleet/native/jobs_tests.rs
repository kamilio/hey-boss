use super::*;
use crate::jobs::{Definition, Operation};
use std::{fs, process::Command, time::Instant};
const PROJECT: &str = "named:Scheduled";
const MARKDOWN: &str = include_str!("../../jobs/fixtures/original.md");

#[test]
fn scheduled_jobs_follow_project_execution_on_new_and_resumed_runs() {
    if isolated(
        "scheduled_jobs_follow_project_execution_on_new_and_resumed_runs",
        &[("HEY_BOSS_FIXTURE_FRESH_THREADS", "1")],
    ) {
        return;
    }
    let mut f = Fixture::new();
    let first = f.run("project-execution");
    let mut definition = first.run.snapshot.definition.clone();
    definition.thread_mode = crate::jobs::ThreadMode::Resume;
    f.op(Operation::Edit {
        id: "project-execution".into(),
        if_revision: 1,
        definition,
        markdown: None,
    });
    let mut previous = None;
    for (permissions, effort) in [("yolo", "high"), ("auto", "medium"), ("", "")] {
        // Isolated test process: children see the expectation for this run.
        unsafe {
            std::env::set_var(
                "HEY_BOSS_FIXTURE_PERMISSIONS",
                if permissions.is_empty() {
                    "inherit"
                } else {
                    permissions
                },
            );
            std::env::set_var("HEY_BOSS_FIXTURE_EFFORT", effort);
        }
        let d = if previous.is_none() {
            first.clone()
        } else {
            let run = f.op(Operation::RunNow {
                id: "project-execution".into(),
            })["run"]["id"]
                .as_str()
                .unwrap()
                .to_owned();
            f.store.assign_job(&run, &f.ctx.node, Some("pool")).unwrap();
            f.store
                .job_dispatches(&f.ctx.node)
                .unwrap()
                .into_iter()
                .find(|d| d.run.id == run)
                .unwrap()
        };
        // A queued job must use the project choice current at launch time.
        f.ctx.db().unwrap().execute("INSERT INTO project_settings(project_id,prompt,version,worker_execution) VALUES(?1,'',1,?2) ON CONFLICT(project_id) DO UPDATE SET worker_execution=excluded.worker_execution", params![PROJECT,json!({"model":"project-default","reasoning":effort,"permissions":permissions}).to_string()]).unwrap();
        receive(&f.ctx, &d, MARKDOWN).unwrap();
        execute(&f.ctx, &d).unwrap();
        let report = f.report(&d);
        assert_eq!(report.state, "succeeded", "{report:?}");
        f.store.accept_job_report(&f.ctx.node, &report).unwrap();
        if let Some(session) = previous {
            assert_eq!(
                report.session_id,
                Some(session),
                "permissions and reasoning changes preserve the resumed thread"
            );
        }
        previous = report.session_id;
    }
}

#[test]
fn scheduled_job_model_can_inherit_project_or_machine_configuration() {
    if isolated(
        "scheduled_job_model_can_inherit_project_or_machine_configuration",
        &[("HEY_BOSS_FIXTURE_FRESH_THREADS", "1")],
    ) {
        return;
    }
    let mut f = Fixture::new();
    let first = f.run_model("inherited-model", "");
    let mut definition = first.run.snapshot.definition.clone();
    definition.thread_mode = crate::jobs::ThreadMode::Resume;
    f.op(Operation::Edit {
        id: "inherited-model".into(),
        if_revision: 1,
        definition,
        markdown: None,
    });
    let mut previous = None;
    for model in ["exact-model", ""] {
        unsafe {
            std::env::set_var(
                "HEY_BOSS_FIXTURE_EXPECT_MODEL",
                if model.is_empty() {
                    "default-model"
                } else {
                    model
                },
            );
        }
        f.ctx.db().unwrap().execute("INSERT INTO project_settings(project_id,prompt,version,worker_execution) VALUES(?1,'',1,?2) ON CONFLICT(project_id) DO UPDATE SET worker_execution=excluded.worker_execution", params![PROJECT,json!({"model":model,"reasoning":"","permissions":"auto"}).to_string()]).unwrap();
        let d = if previous.is_none() {
            first.clone()
        } else {
            let run = f.op(Operation::RunNow {
                id: "inherited-model".into(),
            })["run"]["id"]
                .as_str()
                .unwrap()
                .to_owned();
            f.store.assign_job(&run, &f.ctx.node, Some("pool")).unwrap();
            f.store
                .job_dispatches(&f.ctx.node)
                .unwrap()
                .into_iter()
                .find(|d| d.run.id == run)
                .unwrap()
        };
        receive(&f.ctx, &d, MARKDOWN).unwrap();
        execute(&f.ctx, &d).unwrap();
        let report = f.report(&d);
        assert_eq!(report.state, "succeeded", "{report:?}");
        f.store.accept_job_report(&f.ctx.node, &report).unwrap();
        assert_ne!(
            report.session_id, previous,
            "A changed inherited model must start fresh instead of failing or keeping the old pin"
        );
        previous = report.session_id;
    }
}

#[test]
fn resumed_job_threads_are_local_terminal_and_provider_scoped() {
    let mut f = Fixture::new();
    let previous = f.run("resume-boundaries");
    receive(&f.ctx, &previous, MARKDOWN).unwrap();
    let session = SessionRef {
        provider: Provider::Pi,
        id: "saved-session".into(),
        path: Some(f.root.join("saved.jsonl")),
        model: None,
    };
    remember_thread(&f.ctx, &previous, &session).unwrap();
    let mut next = previous.clone();
    next.run.id = "later-run".into();
    next.run.snapshot.definition.thread_mode = crate::jobs::ThreadMode::Resume;
    assert_eq!(
        previous_thread(&f.ctx, &next, Provider::Pi).unwrap(),
        None,
        "Active execution cannot be resumed"
    );
    let mut report = f.report(&previous);
    report.state = "succeeded".into();
    report.finished_at = Some(now());
    save(&f.ctx, &report).unwrap();
    assert_eq!(
        previous_thread(&f.ctx, &next, Provider::Pi).unwrap(),
        Some(session),
        "Exact Pi path survives durable storage"
    );
    assert_eq!(
        previous_thread(&f.ctx, &next, Provider::Codex).unwrap(),
        None
    );
    next.run.snapshot.job_id = "different-job".into();
    assert_eq!(previous_thread(&f.ctx, &next, Provider::Pi).unwrap(), None);
    next.run.snapshot.job_id = previous.run.snapshot.job_id.clone();
    next.run.snapshot.project_id = "different-project".into();
    assert_eq!(previous_thread(&f.ctx, &next, Provider::Pi).unwrap(), None);
}

#[test]
fn job_thread_mode_starts_fresh_by_default_and_resumes_only_when_selected() {
    if isolated(
        "job_thread_mode_starts_fresh_by_default_and_resumes_only_when_selected",
        &[("HEY_BOSS_FIXTURE_FRESH_THREADS", "1")],
    ) {
        return;
    }
    let mut f = Fixture::new();
    let first = f.run("threads");
    let complete = |f: &mut Fixture, d: &Dispatch| {
        receive(&f.ctx, d, MARKDOWN).unwrap();
        execute(&f.ctx, d).unwrap();
        let report = f.report(d);
        assert_eq!(report.state, "succeeded", "{report:?}");
        f.store.accept_job_report(&f.ctx.node, &report).unwrap();
        report.session_id.unwrap()
    };
    let next = |f: &mut Fixture| {
        let run = f.op(Operation::RunNow {
            id: "threads".into(),
        })["run"]["id"]
            .as_str()
            .unwrap()
            .to_owned();
        f.store.assign_job(&run, &f.ctx.node, Some("pool")).unwrap();
        f.store
            .job_dispatches(&f.ctx.node)
            .unwrap()
            .into_iter()
            .find(|d| d.run.id == run)
            .unwrap()
    };
    let a = complete(&mut f, &first);
    let second = next(&mut f);
    let b = complete(&mut f, &second);
    assert_ne!(a, b, "Default occurrences must create independent threads");
    let mut definition = serde_json::to_value(&first.run.snapshot.definition).unwrap();
    definition["thread_mode"] = json!("resume");
    f.op(Operation::Edit {
        id: "threads".into(),
        if_revision: 1,
        definition: serde_json::from_value(definition.clone()).unwrap(),
        markdown: None,
    });
    let third = next(&mut f);
    assert_eq!(
        complete(&mut f, &third),
        b,
        "Explicit resume continues the previous thread"
    );
    definition["thread_mode"] = json!("new");
    f.op(Operation::Edit {
        id: "threads".into(),
        if_revision: 2,
        definition: serde_json::from_value(definition).unwrap(),
        markdown: None,
    });
    let fourth = next(&mut f);
    assert_ne!(
        complete(&mut f, &fourth),
        b,
        "Switching back to new discards thread continuity"
    );
}

mod worker_fixtures {
    include!(concat!(
        env!("CARGO_MANIFEST_DIR"),
        "/tests/support/worker_fixtures.rs"
    ));
}

fn isolated(name: &str, extra: &[(&str, &str)]) -> bool {
    if std::env::var("HEY_BOSS_JOB_TEST").as_deref() == Ok(name) {
        return false;
    }
    let fixture = worker_fixtures::binary("agent-runtime");
    let output = Command::new(std::env::current_exe().unwrap())
        .args([
            "--exact",
            &format!("fleet::native::jobs::tests::{name}"),
            "--nocapture",
        ])
        .env("HEY_BOSS_JOB_TEST", name)
        .env("HEY_BOSS_CODEX", &fixture)
        .env("HEY_BOSS_CLAUDE", &fixture)
        .env("HEY_BOSS_PI", &fixture)
        .env("HEY_BOSS_FIXTURE_PROVIDER", "codex")
        .env("HEY_BOSS_FIXTURE_EXPECT_MODEL", "exact-model")
        .envs(extra.iter().copied())
        .output()
        .unwrap();
    assert!(
        output.status.success(),
        "{}{}",
        String::from_utf8_lossy(&output.stdout),
        String::from_utf8_lossy(&output.stderr)
    );
    true
}
struct Fixture {
    root: PathBuf,
    ctx: Context,
    store: Store,
}
impl Fixture {
    fn new() -> Self {
        let (root, ctx, mut store) = super::super::context::tests::test_context();
        let db = ctx.db().unwrap();
        db.execute(
            "INSERT INTO projects(id,name,next_number) VALUES(?1,'Scheduled',1)",
            [PROJECT],
        )
        .unwrap();
        replica::install_capture(&db, "controller", &ctx.node).unwrap();
        store
            .register_worker(
                Some("pool"),
                &crate::issues::worker::Settings {
                    directory: root.to_string_lossy().into_owned(),
                    projects: vec![PROJECT.into()],
                    enabled: true,
                    ..Default::default()
                },
                &ctx.node,
            )
            .unwrap();
        advertise_worker(&ctx, "pool").unwrap();
        Self { root, ctx, store }
    }
    fn op(&mut self, operation: Operation) -> Value {
        let request=serde_json::from_value(json!({"version":1,"project":{"id":PROJECT,"name":"Scheduled"},"actor":{"id":"human:test","kind":"human","machine":"test","host":"test","cwd":self.root,"source":"test"},"request_id":operation.writes().then(||super::super::context::id().unwrap()),"operation":{"action":"job","operation":operation}})).unwrap();
        self.store.execute(&request).unwrap()
    }
    fn run(&mut self, id: &str) -> Dispatch {
        self.run_model(id, "exact-model")
    }
    fn run_model(&mut self, id: &str, model: &str) -> Dispatch {
        self.op(Operation::Create {
            id: id.into(),
            definition: Definition {
                on_demand: false,
                debounce_seconds: None,
                auto_pull: false,
                branch: None,
                directory: None,
                name: id.into(),
                cron: "* * * * *".into(),
                timezone: "UTC".into(),
                executable: None,
                condition: None,
                execution: None,
                harness: "codex".into(),
                model: model.into(),
                machines: Vec::new(),
                all_machines: false,
                each_machine: false,
                thread_mode: Default::default(),
            },
            markdown: MARKDOWN.into(),
            enabled: false,
        });
        let run = self.op(Operation::RunNow { id: id.into() })["run"]["id"]
            .as_str()
            .unwrap()
            .to_owned();
        self.store
            .assign_job(&run, &self.ctx.node, Some("pool"))
            .unwrap();
        self.store
            .job_dispatches(&self.ctx.node)
            .unwrap()
            .into_iter()
            .find(|d| d.run.id == run)
            .unwrap()
    }
    fn machines(&self) -> Vec<Value> {
        vec![
            json!({"node":self.ctx.node,"state":"connected","heartbeat":super::super::context::now(),"jobs":capability(&self.ctx).unwrap()}),
        ]
    }
    fn report(&self, d: &Dispatch) -> Report {
        serde_json::from_str(
            &self
                .ctx
                .db()
                .unwrap()
                .query_row(
                    "SELECT report FROM local_job_executions WHERE run_id=?1",
                    [&d.run.id],
                    |r| r.get::<_, String>(0),
                )
                .unwrap(),
        )
        .unwrap()
    }
}
impl Drop for Fixture {
    fn drop(&mut self) {
        self.ctx
            .stop
            .store(true, std::sync::atomic::Ordering::Release);
        let _ = fs::remove_dir_all(&self.root);
    }
}
fn wait(mut check: impl FnMut() -> bool) {
    let deadline = Instant::now() + Duration::from_secs(10);
    while !check() {
        assert!(Instant::now() < deadline, "timed out");
        std::thread::sleep(Duration::from_millis(25));
    }
}

#[test]
fn checkout_without_a_running_worker_keeps_job_pending() {
    let mut f = Fixture::new();
    let d = f.run("no-worker");
    f.store.unregister_worker("pool").unwrap();
    f.ctx
        .db()
        .unwrap()
        .execute(
            "UPDATE scheduled_job_owners SET node=NULL WHERE run_id=?1",
            [&d.run.id],
        )
        .unwrap();
    schedule(&f.ctx, &f.machines()).unwrap();
    assert!(f.store.job_owner(&d.run.id).unwrap().is_none());
    let result = f.op(Operation::Run {
        id: "no-worker".into(),
        run_id: d.run.id,
    });
    assert!(result["run"]["reason"].as_str().unwrap().contains("worker"));
}

#[test]
fn paused_stopped_and_other_project_workers_cannot_receive_jobs() {
    let mut f = Fixture::new();
    let d = f.run("waiting");
    f.ctx
        .db()
        .unwrap()
        .execute(
            "UPDATE scheduled_job_owners SET node=NULL WHERE run_id=?1",
            [&d.run.id],
        )
        .unwrap();
    for sql in [
        "UPDATE issue_workers SET config=json_set(config,'$.enabled',json('false'))",
        "UPDATE issue_workers SET config=json_set(config,'$.enabled',json('true')),stop_requested=1",
        "UPDATE issue_workers SET stop_requested=0,config=json_set(config,'$.projects',json('[\"named:Other\"]'))",
    ] {
        f.ctx.db().unwrap().execute_batch(sql).unwrap();
        schedule(&f.ctx, &f.machines()).unwrap();
        assert!(f.store.job_owner(&d.run.id).unwrap().is_none());
    }
}

#[test]
fn worker_jobs_survive_fleet_shutdown_and_use_isolated_worktrees() {
    if isolated(
        "worker_jobs_survive_fleet_shutdown_and_use_isolated_worktrees",
        &[("HEY_BOSS_FIXTURE_JOB_HOLD", "1")],
    ) {
        return;
    }
    let mut f = Fixture::new();
    let checkout = f.root.join("checkout");
    fs::create_dir(&checkout).unwrap();
    let git = |args: &[&str]| {
        let output = Command::new("git")
            .current_dir(&checkout)
            .args(args)
            .output()
            .unwrap();
        assert!(
            output.status.success(),
            "{}",
            String::from_utf8_lossy(&output.stderr)
        );
    };
    git(&["init", "-q", "--initial-branch=legacy"]);
    fs::write(checkout.join("file"), "committed").unwrap();
    git(&["add", "file"]);
    git(&[
        "-c",
        "user.name=Fixture",
        "-c",
        "user.email=fixture@example.invalid",
        "-c",
        "core.hooksPath=/dev/null",
        "commit",
        "-qm",
        "fixture",
    ]);
    fs::write(checkout.join("file"), "uncommitted").unwrap();
    let config = crate::issues::worker::Settings {
        directory: checkout.to_string_lossy().into_owned(),
        projects: vec![PROJECT.into()],
        enabled: true,
        worktree_enabled: Some(true),
        ..Default::default()
    };
    f.ctx
        .db()
        .unwrap()
        .execute(
            "UPDATE issue_workers SET config=?1 WHERE id='pool'",
            [serde_json::to_string(&config).unwrap()],
        )
        .unwrap();
    f.ctx.db().unwrap().execute("INSERT INTO project_settings(project_id,prompt,prs_enabled,version,worktree_enabled) VALUES(?1,?2,0,1,1)", params![PROJECT,MARKDOWN]).unwrap();
    let d = f.run("worktree");
    receive(&f.ctx, &d, MARKDOWN).unwrap();
    let mut worker_ctx = f.ctx.clone();
    worker_ctx.stop = std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false));
    let mut jobs = WorkerJobs {
        ctx: worker_ctx,
        worker: "pool".into(),
        handles: vec![],
        checked: std::time::Instant::now(),
    };
    jobs.tick().unwrap();
    wait(|| f.report(&d).state == "running");
    let workspace = PathBuf::from(f.report(&d).cwd.unwrap());
    assert_ne!(workspace, checkout);
    assert_eq!(
        fs::read_to_string(workspace.join("file")).unwrap(),
        "committed"
    );
    assert_eq!(
        fs::read_to_string(checkout.join("file")).unwrap(),
        "uncommitted"
    );
    assert!(!jobs.idle(), "worker upgrade must wait for the job");
    f.ctx.stop.store(true, std::sync::atomic::Ordering::Release);
    reconcile(&f.ctx).unwrap();
    assert_eq!(
        f.report(&d).state,
        "running",
        "fleet shutdown does not own the agent"
    );
    f.store
        .revoke_job(&d.run.id, &f.ctx.node, d.generation)
        .unwrap();
    receive(
        &f.ctx,
        &f.store.job_dispatches(&f.ctx.node).unwrap().remove(0),
        MARKDOWN,
    )
    .unwrap();
    wait(|| f.report(&d).state == "cancelled");
    wait(|| jobs.idle());
    let mut disabled = f
        .store
        .job_worker_projects("pool")
        .unwrap()
        .remove(PROJECT)
        .unwrap();
    disabled.worktree_enabled = false;
    assert_eq!(job_workspace(&disabled, "existing").unwrap(), checkout);
    f.ctx
        .db()
        .unwrap()
        .execute("UPDATE project_settings SET worktree_enabled=0", [])
        .unwrap();
    assert!(!f.store.job_worker_projects("pool").unwrap()[PROJECT].worktree_enabled);
}

#[test]
fn saturated_worker_launches_jobs_once_without_using_task_slots() {
    if isolated(
        "saturated_worker_launches_jobs_once_without_using_task_slots",
        &[],
    ) {
        return;
    }
    let mut f = Fixture::new();
    for mode in ["saturated"] {
        let d = f.run(mode);
        let db = f.ctx.db().unwrap();
        db.execute("INSERT INTO issues(project_id,number,title,body,state,created_by,created_at,updated_at,version,labels) VALUES(?1,1,'Task','', 'open','human:test',1,1,1,'[]')",[PROJECT]).unwrap();
        db.execute("INSERT INTO worker_runs(id,project_id,issue_number,job,actor_id,state,owner_pid,owner_start,machine,started_at,updated_at,worker_id) VALUES('ordinary',?1,1,'{}','human:test','running',?2,'fixture',?3,1,1,'pool')",params![PROJECT,std::process::id(),f.ctx.node]).unwrap();
        f.ctx
            .db()
            .unwrap()
            .execute(
                "UPDATE scheduled_job_owners SET node=NULL WHERE run_id=?1",
                [&d.run.id],
            )
            .unwrap();
        // The scheduler is given adversarial pool reports, never a free slot.
        let mut machines = f.machines();
        machines[0]["workers"] = match mode {
            "absent" => json!([]),
            _ => {
                json!([{"id":"pool","state":mode,"active":10,"free":0,"config":{"enabled":false,"concurrency":10}}])
            }
        };
        schedule(&f.ctx, &machines).unwrap();
        assert_eq!(f.store.job_owner(&d.run.id).unwrap().unwrap().0, f.ctx.node);
        let ctx = f.ctx.clone();
        let first = d.clone();
        let lock = ctx
            .lock(&format!("job-{}.lock", first.run.id), false)
            .unwrap()
            .unwrap();
        let thread = std::thread::spawn(move || {
            let _lock = lock;
            execute(&ctx, &first).unwrap()
        });
        // Racing delivery and ticks cannot overwrite custody or launch twice.
        for _ in 0..5 {
            receive(&f.ctx, &d, MARKDOWN).unwrap();
            for handle in tick_worker(&f.ctx, "pool").unwrap() {
                drop(handle);
            }
        }
        thread.join().unwrap();
        wait(|| f.report(&d).state == "succeeded");
        schedule(&f.ctx, &machines).unwrap();
        assert_eq!(
            f.ctx
                .db()
                .unwrap()
                .query_row("SELECT count(*) FROM worker_runs", [], |r| r
                    .get::<_, i64>(0))
                .unwrap(),
            1
        );
        assert!(
            f.ctx
                .db()
                .unwrap()
                .query_row(
                    "SELECT NOT EXISTS(SELECT 1 FROM issue_pickup_ready WHERE number=?1)",
                    [d.run.task_number],
                    |r| r.get::<_, bool>(0)
                )
                .unwrap()
        );
    }
}

#[test]
fn companion_sync_preserves_snapshot_exact_model_and_terminal_ack() {
    if isolated(
        "companion_sync_preserves_snapshot_exact_model_and_terminal_ack",
        &[],
    ) {
        return;
    }
    let mut supervisor = Fixture::new();
    let mut companion = Fixture::new();
    companion.ctx.node = "companion".into();
    replica::install_capture(&companion.ctx.db().unwrap(), "agent", "companion").unwrap();
    companion
        .ctx
        .db()
        .unwrap()
        .execute(
            "UPDATE issue_workers SET machine='companion' WHERE id='pool'",
            [],
        )
        .unwrap();
    let mut dispatch = supervisor.run("remote");
    supervisor
        .store
        .revoke_job(&dispatch.run.id, "test", dispatch.generation)
        .unwrap();
    let mut ack = Report::pending(&dispatch);
    ack.state = "released".into();
    ack.finished_at = Some(now());
    supervisor.store.accept_job_report("test", &ack).unwrap();
    supervisor
        .store
        .assign_job(&dispatch.run.id, "companion", Some("pool"))
        .unwrap();
    dispatch = supervisor
        .store
        .job_dispatches("companion")
        .unwrap()
        .remove(0);
    replica::apply_pull(
        &companion.ctx.db().unwrap(),
        "companion",
        &replica::snapshot(&supervisor.ctx.db().unwrap(), "companion").unwrap(),
        &[],
    )
    .unwrap();
    assert!(dispatch.run.task_number.is_none());
    receive(&companion.ctx, &dispatch, MARKDOWN).unwrap();
    assert!(
        receive(&companion.ctx, &dispatch, "corrupt transfer").is_ok(),
        "identical already-verified dispatch is a no-op"
    );
    let pending = Report::pending(&dispatch);
    execute(&companion.ctx, &dispatch).unwrap();
    let terminal = companion.report(&dispatch);
    assert_eq!(terminal.state, "succeeded", "{terminal:?}");
    assert!(terminal.session_id.is_some());
    acknowledge(&companion.ctx, &pending).unwrap();
    assert_eq!(
        reports(&companion.ctx.db().unwrap(), "test").unwrap().len(),
        1,
        "stale pending acknowledgement must not hide completion"
    );
    supervisor
        .store
        .accept_job_report("companion", &terminal)
        .unwrap();
    replica::apply_pull(
        &companion.ctx.db().unwrap(),
        "companion",
        &replica::snapshot(&supervisor.ctx.db().unwrap(), "companion").unwrap(),
        &[],
    )
    .unwrap();
    assert_eq!(
        supervisor.op(Operation::Run {
            id: "remote".into(),
            run_id: dispatch.run.id.clone()
        })["run"]["state"],
        "succeeded"
    );
    assert_eq!(
        companion
            .ctx
            .db()
            .unwrap()
            .query_row("SELECT count(*) FROM issues", [], |r| r.get::<_, i64>(0))
            .unwrap(),
        0
    );
    acknowledge(&companion.ctx, &terminal).unwrap();
    assert!(
        reports(&companion.ctx.db().unwrap(), "test")
            .unwrap()
            .is_empty()
    );
    receive(&companion.ctx, &dispatch, MARKDOWN).unwrap();
    execute(&companion.ctx, &dispatch).unwrap();
    assert_eq!(
        companion.report(&dispatch),
        terminal,
        "a retried completed assignment is a tombstone, never a new session"
    );
    assert_eq!(
        companion
            .store
            .job_instructions(&dispatch.run.snapshot)
            .unwrap(),
        MARKDOWN
    );
}

#[test]
fn stop_cancels_only_its_process_and_schedule_deletion_retains_execution() {
    if isolated(
        "stop_cancels_only_its_process_and_schedule_deletion_retains_execution",
        &[("HEY_BOSS_FIXTURE_JOB_HOLD", "1")],
    ) {
        return;
    }
    let mut f = Fixture::new();
    let first = f.run("first");
    let second = f.run("second");
    for d in [&first, &second] {
        receive(&f.ctx, d, MARKDOWN).unwrap();
    }
    for handle in tick_worker(&f.ctx, "pool").unwrap() {
        drop(handle);
    }
    wait(|| f.report(&first).state == "running" && f.report(&second).state == "running");
    f.op(Operation::Delete {
        id: "second".into(),
        if_revision: 1,
    });
    f.op(Operation::Stop {
        id: "first".into(),
        run_id: first.run.id.clone(),
    });
    schedule(&f.ctx, &f.machines()).unwrap();
    wait(|| f.report(&first).state == "cancelled");
    assert_eq!(
        f.report(&second).state,
        "running",
        "deleting a schedule does not cancel its session"
    );
    f.op(Operation::Stop {
        id: "second".into(),
        run_id: second.run.id.clone(),
    });
    schedule(&f.ctx, &f.machines()).unwrap();
    wait(|| f.report(&second).state == "cancelled");
    for d in [&first, &second] {
        let pid = f
            .ctx
            .db()
            .unwrap()
            .query_row(
                "SELECT pid FROM local_job_executions WHERE run_id=?1",
                [&d.run.id],
                |r| r.get::<_, u32>(0),
            )
            .unwrap();
        assert!(group_empty(pid).unwrap());
    }
}

#[test]
fn crash_executor() {
    let Some(root) = std::env::var_os("HEY_BOSS_JOB_CRASH_ROOT") else {
        return;
    };
    let root = PathBuf::from(root);
    let ctx = Context {
        home: root.clone(),
        state: root.join("state"),
        desired: root.join("fleet.json"),
        binary: std::env::current_exe().unwrap(),
        path: root.join("issues.db"),
        node: "test".into(),
        stop: std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false)),
    };
    let dispatch: Dispatch = serde_json::from_str(
        &ctx.db()
            .unwrap()
            .query_row(
                "SELECT dispatch FROM local_job_executions LIMIT 1",
                [],
                |r| r.get::<_, String>(0),
            )
            .unwrap(),
    )
    .unwrap();
    let _lock = ctx
        .lock(&format!("job-{}.lock", dispatch.run.id), false)
        .unwrap()
        .unwrap();
    execute(&ctx, &dispatch).unwrap();
}

#[test]
fn service_crashes_before_and_after_launch_ack_never_replay_instructions() {
    if isolated(
        "service_crashes_before_and_after_launch_ack_never_replay_instructions",
        &[],
    ) {
        return;
    }
    for phase in ["initializing", "ack_lost", "acknowledged"] {
        let mut f = Fixture::new();
        let dispatch = f.run(phase);
        receive(&f.ctx, &dispatch, MARKDOWN).unwrap();
        let audit = f.root.join("launches.jsonl");
        let mut command = Command::new(std::env::current_exe().unwrap());
        command
            .args([
                "--exact",
                "fleet::native::jobs::tests::crash_executor",
                "--nocapture",
            ])
            .env("HEY_BOSS_JOB_CRASH_ROOT", &f.root)
            .env("HEY_BOSS_FIXTURE_JOB_AUDIT", &audit)
            .env("HEY_BOSS_FIXTURE_JOB_HOLD", "1")
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null());
        if phase == "initializing" {
            command.env("HEY_BOSS_FIXTURE_JOB_HOLD_INIT", "1");
        }
        if phase == "ack_lost" {
            command.env("HEY_BOSS_FIXTURE_JOB_ACK_LOST", "1");
        }
        let mut child = command.spawn().unwrap();
        wait(|| {
            if phase == "initializing" {
                f.ctx
                    .db()
                    .unwrap()
                    .query_row(
                        "SELECT pid IS NOT NULL FROM local_job_executions",
                        [],
                        |r| r.get::<_, bool>(0),
                    )
                    .unwrap()
            } else {
                audit.exists()
            }
        });
        let pid = f
            .ctx
            .db()
            .unwrap()
            .query_row("SELECT pid FROM local_job_executions", [], |r| {
                r.get::<_, u32>(0)
            })
            .unwrap();
        child.kill().unwrap();
        child.wait().unwrap();
        execute(&f.ctx, &dispatch).unwrap();
        assert_eq!(f.report(&dispatch).state, "failed");
        assert!(
            group_empty(pid).unwrap(),
            "surviving runtime must be conclusively stopped"
        );
        receive(&f.ctx, &dispatch, MARKDOWN).unwrap();
        execute(&f.ctx, &dispatch).unwrap();
        assert_eq!(
            fs::read_to_string(&audit)
                .unwrap_or_default()
                .lines()
                .count(),
            usize::from(phase != "initializing")
        );
    }
}

#[test]
fn unavailable_runtime_or_model_is_visible_without_false_success() {
    if isolated(
        "unavailable_runtime_or_model_is_visible_without_false_success",
        &[("HEY_BOSS_FIXTURE_MODEL_FAILURE", "ignore")],
    ) {
        return;
    }
    let mut f = Fixture::new();
    let dispatch = f.run("model_failure");
    receive(&f.ctx, &dispatch, MARKDOWN).unwrap();
    execute(&f.ctx, &dispatch).unwrap();
    let report = f.report(&dispatch);
    assert_eq!(report.state, "failed");
    assert!(
        report.reason.as_deref().unwrap().contains("model"),
        "{report:?}"
    );
    assert!(report.started_at.is_none());
    schedule(&f.ctx, &f.machines()).unwrap();
    let view = f.op(Operation::Run {
        id: "model_failure".into(),
        run_id: dispatch.run.id.clone(),
    });
    assert_eq!(view["run"]["state"], "failed");
    assert_eq!(
        f.ctx
            .db()
            .unwrap()
            .query_row("SELECT count(*) FROM issues", [], |r| r.get::<_, i64>(0))
            .unwrap(),
        0
    );
}

#[test]
fn ordered_machine_targets_control_dispatch_and_fallback() {
    for (targets, failure, expected) in [
        (vec![], "", Some("other")),
        (vec!["preferred", "other"], "", Some("preferred")),
        (vec!["preferred", "other"], "offline", Some("other")),
        (vec!["preferred", "other"], "stale", Some("other")),
        (vec!["preferred", "other"], "runtime", Some("other")),
        (vec!["preferred", "other"], "worker", Some("other")),
        (vec!["preferred"], "offline", None),
        (vec!["missing"], "", None),
    ] {
        let mut f = Fixture::new();
        f.op(Operation::Create {
            id: "targeted".into(),
            definition: serde_json::from_value(json!({"name":"Targeted","cron":"* * * * *","timezone":"UTC","harness":"codex","model":"exact-model","machines":targets})).unwrap(),
            markdown: MARKDOWN.into(),
            enabled: false,
        });
        let run = f.op(Operation::RunNow {
            id: "targeted".into(),
        })["run"]["id"]
            .as_str()
            .unwrap()
            .to_owned();
        let mut machines = vec![
            json!({"node":"other","state":"connected","heartbeat":super::super::context::now(),"jobs":{"available":true,"workers":[{"id":"other-worker","projects":[PROJECT]}],"runtimes":{"codex":{"available":true}}}}),
        ];
        let mut preferred = machines[0].clone();
        preferred["node"] = json!("preferred");
        match failure {
            "offline" => preferred["state"] = json!("disconnected"),
            "stale" => preferred["heartbeat"] = json!(0),
            "runtime" => preferred["jobs"]["runtimes"]["codex"]["available"] = json!(false),
            "worker" => preferred["jobs"]["workers"] = json!([]),
            _ => {}
        }
        machines.push(preferred);
        schedule(&f.ctx, &machines).unwrap();
        assert_eq!(
            f.store.job_owner(&run).unwrap().map(|o| o.0),
            expected.map(str::to_owned),
            "targets={targets:?}, failure={failure}"
        );
    }
}

#[test]
fn all_machines_fans_out_once_pins_offline_targets_and_stops_as_a_group() {
    let mut f = Fixture::new();
    f.op(Operation::Create {
        id: "maintenance".into(),
        definition: serde_json::from_value(json!({"name":"Maintenance","cron":"* * * * *","timezone":"UTC","harness":"codex","model":"exact-model","all_machines":true})).unwrap(),
        markdown: MARKDOWN.into(), enabled: false,
    });
    let root = f.op(Operation::RunNow {
        id: "maintenance".into(),
    })["run"]["id"]
        .as_str()
        .unwrap()
        .to_owned();
    let mut machines = f.machines();
    let mut remote = machines[0].clone();
    remote["node"] = json!("offline");
    remote["state"] = json!("disconnected");
    machines.push(remote);
    schedule(&f.ctx, &machines).unwrap();
    schedule(&f.ctx, &machines).unwrap();
    let history = f.op(Operation::History {
        id: "maintenance".into(),
        before: None,
        limit: 100,
    });
    let runs = history["runs"].as_array().unwrap();
    assert_eq!(
        runs.len(),
        3,
        "one occurrence plus two machine executions; ticks cannot duplicate them"
    );
    let children: Vec<_> = runs.iter().filter(|r| r["parent_run_id"] == root).collect();
    assert_eq!(children.len(), 2);
    let offline = children
        .iter()
        .find(|r| r["target_machine"] == "offline")
        .unwrap();
    assert!(
        f.store
            .job_owner(offline["id"].as_str().unwrap())
            .unwrap()
            .is_none()
    );
    assert_eq!(
        children
            .iter()
            .filter(|r| f
                .store
                .job_owner(r["id"].as_str().unwrap())
                .unwrap()
                .is_some())
            .count(),
        1
    );
    let overlap = f.op(Operation::RunNow {
        id: "maintenance".into(),
    });
    assert_eq!(overlap["run"]["reason"], "overlap");
    let mut newcomer = machines[0].clone();
    newcomer["node"] = json!("newcomer");
    machines.push(newcomer);
    machines[1]["state"] = json!("connected");
    schedule(&f.ctx, &machines).unwrap();
    assert_eq!(
        f.store
            .job_owner(offline["id"].as_str().unwrap())
            .unwrap()
            .unwrap()
            .0,
        "offline"
    );
    let history = f.op(Operation::History {
        id: "maintenance".into(),
        before: None,
        limit: 100,
    });
    assert_eq!(
        history["runs"].as_array().unwrap().len(),
        4,
        "new machines do not join an existing occurrence"
    );
    f.op(Operation::Stop {
        id: "maintenance".into(),
        run_id: root.clone(),
    });
    for child in children {
        let id = child["id"].as_str().unwrap();
        let (node, generation, revoking) = f.store.job_owner(id).unwrap().unwrap();
        assert!(revoking);
        f.store
            .accept_job_report(
                &node,
                &Report {
                    run_id: id.into(),
                    generation,
                    state: "released".into(),
                    session_id: None,
                    cwd: None,
                    started_at: None,
                    finished_at: Some(now()),
                    log: None,
                    result: None,
                    reason: None,
                },
            )
            .unwrap();
    }
    schedule(&f.ctx, &machines).unwrap();
    let run = f.op(Operation::Run {
        id: "maintenance".into(),
        run_id: root,
    });
    assert_eq!(run["run"]["state"], "cancelled");
}

#[test]
fn all_machines_aggregates_independent_outcomes_and_preserves_execution_snapshots() {
    for (failure, selected) in [(false, false), (true, false), (false, true), (true, true)] {
        let mut f = Fixture::new();
        let definition:Definition=serde_json::from_value(json!({"name":"Maintenance","cron":"* * * * *","timezone":"UTC","harness":"codex","model":"exact-model","all_machines":true})).unwrap();
        let definition = if selected {
            Definition {
                all_machines: false,
                each_machine: true,
                machines: vec![f.ctx.node.clone(), "other".into()],
                ..definition
            }
        } else {
            definition
        };
        f.op(Operation::Create {
            id: "all".into(),
            definition: definition.clone(),
            markdown: MARKDOWN.into(),
            enabled: false,
        });
        let root = f.op(Operation::RunNow { id: "all".into() })["run"]["id"]
            .as_str()
            .unwrap()
            .to_owned();
        schedule(&f.ctx, &[]).unwrap();
        let mut machines = f.machines();
        let mut other = machines[0].clone();
        other["node"] = json!("other");
        machines.push(other);
        schedule(&f.ctx, &machines).unwrap();
        f.op(Operation::Edit {
            id: "all".into(),
            if_revision: 1,
            definition: Definition {
                all_machines: false,
                each_machine: false,
                thread_mode: Default::default(),
                ..definition
            },
            markdown: None,
        });
        let children = f
            .store
            .active_job_runs()
            .unwrap()
            .into_iter()
            .filter(|r| r.parent_run_id.as_deref() == Some(&root))
            .collect::<Vec<_>>();
        assert_eq!(children.len(), 2);
        for (i, child) in children.iter().enumerate() {
            assert_eq!(child.snapshot.definition.all_machines, !selected);
            assert_eq!(child.snapshot.definition.each_machine, selected);
            let (node, generation, _) = f.store.job_owner(&child.id).unwrap().unwrap();
            f.store
                .accept_job_report(
                    &node,
                    &Report {
                        run_id: child.id.clone(),
                        generation,
                        state: if failure && i == 0 {
                            "failed"
                        } else {
                            "succeeded"
                        }
                        .into(),
                        session_id: Some(format!("session-{i}")),
                        cwd: None,
                        started_at: Some(now()),
                        finished_at: Some(now() + 1),
                        log: None,
                        result: None,
                        reason: None,
                    },
                )
                .unwrap();
            if i == 0 {
                f.store.reconcile_job_groups().unwrap();
                assert_eq!(
                    f.op(Operation::Run {
                        id: "all".into(),
                        run_id: root.clone()
                    })["run"]["state"],
                    "running"
                );
            }
        }
        f.store.reconcile_job_groups().unwrap();
        let job = f.op(Operation::View { id: "all".into() });
        assert!(job["job"]["active_run"].is_null());
        assert_eq!(job["job"]["last_run"]["id"], root);
        assert_eq!(
            job["job"]["last_run"]["state"],
            if failure { "failed" } else { "succeeded" }
        );
        assert_eq!(job["job"]["last_run"]["reason"], "2 of 2 machines finished");
    }
}

#[test]
fn stopping_all_machines_before_dispatch_cancels_every_waiting_execution() {
    let mut f = Fixture::new();
    f.op(Operation::Create{id:"waiting-all".into(),definition:serde_json::from_value(json!({"name":"Maintenance","cron":"* * * * *","timezone":"UTC","harness":"codex","model":"exact-model","all_machines":true})).unwrap(),markdown:MARKDOWN.into(),enabled:false});
    let root = f.op(Operation::RunNow {
        id: "waiting-all".into(),
    })["run"]["id"]
        .as_str()
        .unwrap()
        .to_owned();
    f.store
        .expand_job_machines(&root, &["down".into(), "down".into(), "also-down".into()])
        .unwrap();
    let stopped = f.op(Operation::Stop {
        id: "waiting-all".into(),
        run_id: root,
    });
    assert_eq!(stopped["run"]["state"], "cancelled");
    let page =
        crate::event_log::read(&f.ctx.db().unwrap(), &Default::default(), None, 100).unwrap();
    assert_eq!(
        page.events
            .iter()
            .filter(|r| r.event.kind == "job.queued")
            .count(),
        3
    );
    assert_eq!(
        page.events
            .iter()
            .filter(|r| r.event.kind == "job.finished" && r.event.data["state"] == "cancelled")
            .count(),
        3
    );
    let history = f.op(Operation::History {
        id: "waiting-all".into(),
        before: None,
        limit: 100,
    });
    assert_eq!(history["runs"].as_array().unwrap().len(), 3);
    assert!(
        history["runs"]
            .as_array()
            .unwrap()
            .iter()
            .all(|r| r["state"] == "cancelled")
    );
}

#[test]
fn all_machines_launches_one_real_session_per_machine_and_never_replays() {
    if isolated(
        "all_machines_launches_one_real_session_per_machine_and_never_replays",
        &[],
    ) {
        return;
    }
    let mut supervisor = Fixture::new();
    let mut companion = Fixture::new();
    companion.ctx.node = "other".into();
    companion
        .ctx
        .db()
        .unwrap()
        .execute(
            "UPDATE issue_workers SET machine='other' WHERE id='pool'",
            [],
        )
        .unwrap();
    supervisor.op(Operation::Create{id:"fanout-runtime".into(),definition:serde_json::from_value(json!({"name":"Maintenance","cron":"* * * * *","timezone":"UTC","harness":"codex","model":"exact-model","all_machines":true})).unwrap(),markdown:MARKDOWN.into(),enabled:false});
    let root = supervisor.op(Operation::RunNow {
        id: "fanout-runtime".into(),
    })["run"]["id"]
        .as_str()
        .unwrap()
        .to_owned();
    let mut machines = supervisor.machines();
    machines.extend(companion.machines());
    schedule(&supervisor.ctx, &machines).unwrap();
    for ctx in [&supervisor.ctx, &companion.ctx] {
        let dispatch = supervisor
            .store
            .job_dispatches(&ctx.node)
            .unwrap()
            .remove(0);
        assert_eq!(dispatch.run.parent_run_id.as_deref(), Some(root.as_str()));
        assert_eq!(
            dispatch.run.target_machine.as_deref(),
            Some(ctx.node.as_str())
        );
        receive(ctx, &dispatch, MARKDOWN).unwrap();
        execute(ctx, &dispatch).unwrap();
        let saved = reports(&ctx.db().unwrap(), "test").unwrap();
        assert_eq!(saved.len(), 1);
        assert_eq!(saved[0].state, "succeeded");
        assert!(saved[0].session_id.is_some());
        let before = saved[0].clone();
        execute(ctx, &dispatch).unwrap();
        assert_eq!(reports(&ctx.db().unwrap(), "test").unwrap()[0], before);
        supervisor
            .store
            .accept_job_report(&ctx.node, &before)
            .unwrap();
        acknowledge(ctx, &before).unwrap();
    }
    schedule(&supervisor.ctx, &machines).unwrap();
    assert_eq!(
        supervisor.op(Operation::Run {
            id: "fanout-runtime".into(),
            run_id: root
        })["run"]["state"],
        "succeeded"
    );
    assert!(supervisor.store.active_job_runs().unwrap().is_empty());
}

#[test]
fn selected_machines_fan_out_only_to_selected_nodes_and_stop_together() {
    let mut f = Fixture::new();
    let mut machines = f.machines();
    let local = machines[0]["node"].as_str().unwrap().to_owned();
    let mut excluded = machines[0].clone();
    excluded["node"] = json!("excluded");
    machines.push(excluded);
    f.op(Operation::Create {
        id: "selected".into(),
        definition: serde_json::from_value(json!({"name":"Maintenance","cron":"* * * * *","timezone":"UTC","harness":"codex","model":"exact-model","machines":[local,"offline"],"each_machine":true})).unwrap(),
        markdown: MARKDOWN.into(), enabled: false,
    });
    let root = f.op(Operation::RunNow {
        id: "selected".into(),
    })["run"]["id"]
        .as_str()
        .unwrap()
        .to_owned();
    for _ in 0..2 {
        schedule(&f.ctx, &machines).unwrap();
    }
    let history = f.op(Operation::History {
        id: "selected".into(),
        before: None,
        limit: 100,
    });
    let children: Vec<_> = history["runs"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|r| r["parent_run_id"] == root)
        .collect();
    assert_eq!(children.len(), 2);
    assert!(children.iter().any(|r| r["target_machine"] == local));
    let offline = children
        .iter()
        .find(|r| r["target_machine"] == "offline")
        .unwrap();
    assert_eq!(offline["state"], "pending");
    assert!(
        f.store
            .job_owner(offline["id"].as_str().unwrap())
            .unwrap()
            .is_none()
    );
    assert!(!children.iter().any(|r| r["target_machine"] == "excluded"));
    f.op(Operation::Stop {
        id: "selected".into(),
        run_id: root.clone(),
    });
    for child in &children {
        let id = child["id"].as_str().unwrap();
        if let Some((node, generation, _)) = f.store.job_owner(id).unwrap() {
            f.store
                .accept_job_report(
                    &node,
                    &Report {
                        run_id: id.into(),
                        generation,
                        state: "released".into(),
                        session_id: None,
                        cwd: None,
                        started_at: None,
                        finished_at: Some(now()),
                        log: None,
                        result: None,
                        reason: None,
                    },
                )
                .unwrap();
        }
    }
    schedule(&f.ctx, &machines).unwrap();
    let history = f.op(Operation::History {
        id: "selected".into(),
        before: None,
        limit: 100,
    });
    assert!(
        history["runs"]
            .as_array()
            .unwrap()
            .iter()
            .all(|r| r["state"] == "cancelled")
    );
}

#[test]
fn script_runs_in_checkout_and_keeps_output_after_worker_stops() {
    let mut f = Fixture::new();
    let outside = f.root.join("tools with spaces");
    fs::create_dir(&outside).unwrap();
    let script = outside.join("maintenance");
    fs::write(&script, "#!/bin/sh\npwd\necho diagnostic >&2\nawk 'BEGIN {for(i=0;i<50000;i++)printf \"界\"}'\nexit 7\n").unwrap();
    use std::os::unix::fs::PermissionsExt;
    fs::set_permissions(&script, fs::Permissions::from_mode(0o700)).unwrap();
    let op = serde_json::from_value(json!({"command":"create","id":"script","enabled":false,
        "definition":{"name":"Maintenance","cron":"* * * * *","timezone":"UTC","executable":script}})).unwrap();
    f.op(op);
    let run = f.op(Operation::RunNow {
        id: "script".into(),
    })["run"]["id"]
        .as_str()
        .unwrap()
        .to_owned();
    let mut machines = f.machines();
    machines[0]["jobs"]["runtimes"] = json!({});
    schedule(&f.ctx, &machines).unwrap();
    for handle in tick_worker(&f.ctx, "pool").unwrap() {
        handle.join().unwrap();
    }
    // Lost acknowledgements retransmit the same page; stale acks must never skip a page.
    while let Some(report) = reports(&f.ctx.db().unwrap(), "test")
        .unwrap()
        .into_iter()
        .next()
    {
        for _ in 0..2 {
            assert!(f.store.accept_job_report(&f.ctx.node, &report).unwrap());
        }
        for _ in 0..2 {
            acknowledge(&f.ctx, &report).unwrap();
        }
    }
    f.store.unregister_worker("pool").unwrap();
    let detail = f.op(Operation::Run {
        id: "script".into(),
        run_id: run.clone(),
    });
    assert_eq!(detail["run"]["state"], "failed", "{detail}");
    assert!(detail["run"]["session_id"].is_null());
    assert!(detail["run"]["reason"].as_str().unwrap().contains('7'));
    let detail = f.op(Operation::Log {
        id: "script".into(),
        run_id: run.clone(),
        offset: 0,
    });
    let log = detail["log"].as_str().unwrap();
    assert!(log.contains("diagnostic"), "{log}");
    assert!(log.contains(f.root.to_str().unwrap()), "{log}");
    let mut text = log.to_owned();
    let mut next = detail["next_log_offset"].as_u64();
    assert!(next.is_some());
    while let Some(offset) = next {
        let page = f.op(Operation::Log {
            id: "script".into(),
            run_id: run.clone(),
            offset,
        });
        text.push_str(page["log"].as_str().unwrap());
        next = page["next_log_offset"].as_u64();
    }
    assert!(text.ends_with(&"界".repeat(50000)));
}

#[test]
fn exec_command_isolated_files_arguments_model_and_output_roundtrip() {
    let mut f = Fixture::new();
    let op:Operation=serde_json::from_value(json!({"command":"submit","id":"exec-roundtrip","execution":{
        "program":"/bin/sh","args":["-c","printf '%s\\n' \"$HEY_BOSS_EXEC_HARNESS\" \"$HEY_BOSS_EXEC_MODEL\" \"$HEY_BOSS_EXEC_EFFORT\" \"$1\" > result/settings; printf 'command log\\n'","fixture","literal $(touch unwanted)"],
        "harness":"claude","model":"exact-model","effort":"high"
    }})).unwrap();
    let id = f.op(op)["run"]["id"].as_str().unwrap().to_owned();
    f.store.assign_job(&id, &f.ctx.node, Some("pool")).unwrap();
    let d = f
        .store
        .job_dispatches(&f.ctx.node)
        .unwrap()
        .into_iter()
        .find(|d| d.run.id == id)
        .unwrap();
    receive(&f.ctx, &d, "").unwrap();
    execute(&f.ctx, &d).unwrap();
    let report = f.report(&d);
    assert_eq!(report.state, "succeeded", "{report:?}");
    assert_ne!(report.cwd.as_deref(), f.root.to_str());
    assert_eq!(report.result.as_ref().unwrap()["exit_code"], 0);
    f.store.accept_job_report(&f.ctx.node, &report).unwrap();
    let result = f.op(Operation::Execution { run_id: id });
    let blob: crate::jobs::command::Blob =
        serde_json::from_value(result["result"]["output"].clone()).unwrap();
    let archive = f.root.join("collected.tar.gz");
    crate::jobs::command::download(&blob, &archive, |op| Ok(f.op(op))).unwrap();
    let output = f.root.join("collected");
    crate::jobs::command::unpack(&archive, &output).unwrap();
    assert_eq!(
        fs::read_to_string(output.join("settings")).unwrap(),
        "claude\nexact-model\nhigh\nliteral $(touch unwanted)\n"
    );
    assert!(!f.root.join("unwanted").exists());
}

#[test]
fn exec_cancellation_allows_saving_output_before_stopping() {
    let mut f = Fixture::new();
    let op:Operation=serde_json::from_value(json!({"command":"submit","id":"exec-cancel","execution":{
        "program":"/bin/sh","args":["-c","trap 'printf saved > result/cancelled; exit 0' TERM; printf ready > result/ready; while :; do sleep 1; done"]
    }})).unwrap();
    let id = f.op(op)["run"]["id"].as_str().unwrap().to_owned();
    f.store.assign_job(&id, &f.ctx.node, Some("pool")).unwrap();
    let d = f
        .store
        .job_dispatches(&f.ctx.node)
        .unwrap()
        .into_iter()
        .find(|d| d.run.id == id)
        .unwrap();
    receive(&f.ctx, &d, "").unwrap();
    let ctx = f.ctx.clone();
    let dispatch = d.clone();
    let running = std::thread::spawn(move || execute(&ctx, &dispatch).unwrap());
    wait(|| {
        f.ctx
            .state
            .join("executions")
            .join(&id)
            .join("result/ready")
            .is_file()
    });
    let mut revoked = d.clone();
    revoked.revoke = true;
    receive(&f.ctx, &revoked, "").unwrap();
    running.join().unwrap();
    let report = f.report(&d);
    assert_eq!(report.state, "cancelled", "{report:?}");
    assert_eq!(
        fs::read_to_string(
            f.ctx
                .state
                .join("executions")
                .join(&id)
                .join("result/cancelled")
        )
        .unwrap(),
        "saved"
    );
    assert!(report.result.as_ref().unwrap()["output"].is_object());
}

#[test]
fn exec_scheduler_reserves_capacity_and_skips_full_workers() {
    let mut f = Fixture::new();
    for id in ["exec-first", "exec-second"] {
        f.op(serde_json::from_value(
            json!({"command":"submit","id":id,"execution":{"program":"/bin/true","args":[]}}),
        )
        .unwrap());
    }
    schedule(&f.ctx, &f.machines()).unwrap();
    let runs = f.store.active_job_runs().unwrap();
    assert_eq!(runs.iter().filter(|r| r.worker_id.is_some()).count(), 1);
    let d = f.store.job_dispatches(&f.ctx.node).unwrap().remove(0);
    execute(&f.ctx, &d).unwrap();
    f.store
        .accept_job_report(&f.ctx.node, &f.report(&d))
        .unwrap();
    schedule(&f.ctx, &f.machines()).unwrap();
    assert_eq!(
        f.store
            .active_job_runs()
            .unwrap()
            .iter()
            .filter(|r| r.worker_id.is_some())
            .count(),
        1
    );
}

#[test]
fn peer_schedules_explicit_commands_remotely_but_keeps_scheduled_jobs_local() {
    let mut f = Fixture::new();
    let ordinary = f.run("ordinary");
    f.ctx
        .db()
        .unwrap()
        .execute(
            "UPDATE scheduled_job_owners SET node=NULL WHERE run_id=?1",
            [&ordinary.run.id],
        )
        .unwrap();
    f.ctx
        .db()
        .unwrap()
        .execute(
            "UPDATE scheduled_job_runs SET worker_id=NULL WHERE id=?1",
            [&ordinary.run.id],
        )
        .unwrap();
    let command = f.op(serde_json::from_value(json!({"command":"submit","id":"remote-command","execution":{"program":"/bin/true","args":[]}})).unwrap());
    let remote = json!({"node":"remote","state":"connected","heartbeat":super::super::context::now(),"jobs":capability(&f.ctx).unwrap()});
    f.ctx
        .db()
        .unwrap()
        .execute("UPDATE fleet_meta SET role='peer'", [])
        .unwrap();
    schedule(&f.ctx, &[remote]).unwrap();
    assert!(f.store.job_owner(&ordinary.run.id).unwrap().is_none());
    assert_eq!(
        f.store
            .job_owner(command["run"]["id"].as_str().unwrap())
            .unwrap()
            .unwrap()
            .0,
        "remote"
    );
}

#[test]
fn exec_cancellation_returns_terminal_status_and_can_be_repeated() {
    let mut f = Fixture::new();
    let submitted = f.op(serde_json::from_value(json!({"command":"submit","id":"cancel-response","execution":{"program":"/bin/true","args":[]}})).unwrap());
    for _ in 0..2 {
        let cancelled = f.op(Operation::CancelExecution {
            run_id: submitted["run"]["id"].as_str().unwrap().into(),
        });
        assert_eq!(cancelled["run"]["state"], "cancelled");
    }
}

#[test]
fn exec_file_reads_use_the_submitting_owner_after_peer_replication() {
    let mut f = Fixture::new();
    let d = f.run("file-owner");
    let input = f.root.join("input");
    fs::write(&input, "input bytes").unwrap();
    let blob = crate::jobs::command::upload(&input, |op| Ok(f.op(op))).unwrap();
    let read = Operation::FileGet { blob, offset: 0 };
    let local = command::call(&f.ctx, &d, read.clone()).unwrap();
    assert_eq!(
        local["ok"], true,
        "File replies must pass the authority protocol"
    );
    assert_eq!(local["data"], "aW5wdXQgYnl0ZXM=");
    f.ctx
        .db()
        .unwrap()
        .execute(
            "DELETE FROM scheduled_job_owners WHERE run_id=?1",
            [&d.run.id],
        )
        .unwrap();
    let output = std::sync::Arc::new(std::sync::Mutex::new(Vec::<u8>::new()));
    let state = std::env::temp_dir().join(format!(
        "relay-{}",
        &super::super::context::id().unwrap()[..8]
    ));
    fs::create_dir(&state).unwrap();
    f.ctx.state = state.clone();
    let relay = super::super::authority::Relay::start(&f.ctx, output.clone()).unwrap();
    relay.configure(
        &json!({"capabilities":{"authority_rpc":true,"scheduled_jobs":true,"exec_v1":true}}),
    );
    let ctx = f.ctx.clone();
    let client = std::thread::spawn(move || command::call(&ctx, &d, read));
    wait(|| !output.lock().unwrap().is_empty() || client.is_finished());
    assert!(
        !output.lock().unwrap().is_empty(),
        "Remote execution must use its owner's file relay"
    );
    let envelope: Value = serde_json::from_slice(&output.lock().unwrap()).unwrap();
    assert_eq!(envelope["request"]["kind"], "resource");
    assert!(envelope["request"]["request"]["request_id"].is_null());
    relay.receive(json!({"id":envelope["id"],"result":local}));
    assert_eq!(client.join().unwrap().unwrap()["data"], "aW5wdXQgYnl0ZXM=");
    drop(relay);
    fs::remove_dir_all(state).unwrap();
}

#[test]
fn condition_controls_agent_launch_and_saved_history() {
    if isolated("condition_controls_agent_launch_and_saved_history", &[]) {
        return;
    }
    let mut f = Fixture::new();
    use std::os::unix::fs::PermissionsExt;
    let check = f.root.join("check-build");
    for (id, body, expected) in [
        ("healthy", "echo false", "skipped"),
        ("broken", "echo true", "succeeded"),
        ("numeric", "echo 1", "failed"),
        ("zero", "echo 0", "failed"),
        ("empty", "exit 0", "failed"),
        ("bad-exit", "echo true; exit 1", "failed"),
    ] {
        fs::write(&check, format!("#!/bin/sh\necho checking >&2\n{body}\n")).unwrap();
        fs::set_permissions(&check, fs::Permissions::from_mode(0o700)).unwrap();
        f.op(
            serde_json::from_value(json!({"command":"create","id":id,"enabled":false,
            "definition":{"name":id,"cron":"*/5 * * * *","timezone":"UTC","harness":"codex",
            "model":"exact-model","condition":"./check-build"}, "markdown":MARKDOWN}))
            .unwrap(),
        );
        let run = f.op(Operation::RunNow { id: id.into() })["run"]["id"]
            .as_str()
            .unwrap()
            .to_owned();
        f.store.assign_job(&run, &f.ctx.node, Some("pool")).unwrap();
        let dispatch = f
            .store
            .job_dispatches(&f.ctx.node)
            .unwrap()
            .into_iter()
            .find(|d| d.run.id == run)
            .unwrap();
        receive(&f.ctx, &dispatch, MARKDOWN).unwrap();
        execute(&f.ctx, &dispatch).unwrap();
        let report = f.report(&dispatch);
        assert_eq!(report.state, expected, "{id}: {report:?}");
        assert_eq!(report.session_id.is_some(), expected == "succeeded");
        f.store.accept_job_report(&f.ctx.node, &report).unwrap();
        assert_eq!(
            f.op(Operation::Run {
                id: id.into(),
                run_id: run
            })["run"]["state"],
            expected
        );
    }
}

#[test]
fn checkout_runs_scheduled_script_without_task_workers() {
    let mut f = Fixture::new();
    f.store.unregister_worker("pool").unwrap();
    f.ctx
        .atomic_json(
            &f.ctx.state.join("project-checkouts.json"),
            &json!({(PROJECT): {"path": f.root, "key":"test"}}),
        )
        .unwrap();
    f.op(serde_json::from_value(json!({"command":"create","id":"workerless","enabled":false,
        "definition":{"name":"Check checkout","cron":"* * * * *","timezone":"UTC","executable":"/bin/pwd"}})).unwrap());
    let run = f.op(Operation::RunNow {
        id: "workerless".into(),
    })["run"]["id"]
        .as_str()
        .unwrap()
        .to_owned();
    schedule(&f.ctx, &f.machines()).unwrap();
    reconcile(&f.ctx).unwrap();
    let started = Instant::now();
    loop {
        if let Some(report) = reports(&f.ctx.db().unwrap(), "test")
            .unwrap()
            .into_iter()
            .find(|r| r.run_id == run && r.state == "succeeded")
        {
            assert!(
                report
                    .log
                    .unwrap()
                    .output
                    .contains(f.root.to_str().unwrap())
            );
            break;
        }
        assert!(
            started.elapsed() < Duration::from_secs(3),
            "Script did not run without a task worker"
        );
        std::thread::sleep(Duration::from_millis(20));
    }
}

#[test]
fn directory_arrivals_survive_restart_and_queue_each_matching_file() {
    use std::{
        os::unix::fs::{PermissionsExt, symlink},
        sync::atomic::Ordering,
    };
    let mut f = Fixture::new();
    let inbox = f.root.join("inbox");
    fs::create_dir(&inbox).unwrap();
    fs::write(inbox.join("existing.txt"), "old").unwrap();
    std::thread::sleep(Duration::from_millis(10));
    let script = f.root.join("show-input");
    fs::write(&script, "#!/bin/sh\ncat \"$HEY_BOSS_JOB_FILE\"\n").unwrap();
    fs::set_permissions(&script, fs::Permissions::from_mode(0o700)).unwrap();
    f.op(serde_json::from_value(json!({"command":"create","id":"arrivals","enabled":true,"definition":{"name":"Inbox","timezone":"UTC","directory":{"path":inbox,"patterns":["*.txt"]},"executable":script}})).unwrap());
    let start = |ctx: Context| std::thread::spawn(move || super::super::directory_jobs::run(ctx));
    let thread = start(f.ctx.clone());
    let db = f.ctx.db().unwrap();
    wait(|| {
        db.query_row("SELECT count(*) FROM directory_job_seen", [], |r| {
            r.get::<_, i64>(0)
        })
        .unwrap()
            == 1
    });
    fs::write(inbox.join("one file.txt"), "first payload").unwrap();
    fs::write(inbox.join("ignored.csv"), "ignored").unwrap();
    symlink(&script, inbox.join("link.txt")).unwrap();
    fs::write(inbox.join("two.txt"), "second payload").unwrap();
    let count = || {
        db.query_row("SELECT count(*) FROM scheduled_job_runs", [], |r| {
            r.get::<_, i64>(0)
        })
        .unwrap()
    };
    wait(|| count() == 2);
    f.ctx.stop.store(true, Ordering::Release);
    thread.join().unwrap();
    fs::write(inbox.join("one file.txt"), "edited after capture").unwrap();
    fs::write(inbox.join("offline.txt"), "third payload").unwrap();
    f.ctx.stop.store(false, Ordering::Release);
    let thread = start(f.ctx.clone());
    wait(|| count() == 3);
    f.ctx.stop.store(true, Ordering::Release);
    thread.join().unwrap();
    assert!(f.store.due_jobs(now(), 10).unwrap().is_empty());
    let mut outputs = Vec::new();
    for _ in 0..3 {
        schedule(&f.ctx, &f.machines()).unwrap();
        let dispatch = f.store.job_dispatches(&f.ctx.node).unwrap().pop().unwrap();
        f.ctx.stop.store(false, Ordering::Release);
        execute(&f.ctx, &dispatch).unwrap();
        let report = f.report(&dispatch);
        assert_eq!(report.state, "succeeded", "{report:?}");
        assert!(f.store.accept_job_report(&f.ctx.node, &report).unwrap());
        outputs.push(report.log.unwrap().output);
    }
    for expected in ["first payload", "second payload", "third payload"] {
        assert!(
            outputs.iter().any(|output| output.ends_with(expected)),
            "{outputs:?}"
        );
    }
    assert_eq!(count(), 3);
}

#[test]
fn directory_job_agent_can_read_the_staged_input() {
    if isolated("directory_job_agent_can_read_the_staged_input", &[]) {
        return;
    }
    let mut f = Fixture::new();
    let wrapper = f.root.join("agent-with-file");
    fs::write(&wrapper,"#!/bin/sh\ncat \"$HEY_BOSS_JOB_FILE\" > \"$ARRIVAL_AUDIT\" || exit 1\nexec \"$ARRIVAL_AGENT\" \"$@\"\n").unwrap();
    use std::os::unix::fs::PermissionsExt;
    fs::set_permissions(&wrapper, fs::Permissions::from_mode(0o700)).unwrap();
    let audit = f.root.join("agent-read");
    unsafe {
        std::env::set_var("ARRIVAL_AGENT", std::env::var_os("HEY_BOSS_CODEX").unwrap());
        std::env::set_var("ARRIVAL_AUDIT", &audit);
        std::env::set_var("HEY_BOSS_CODEX", &wrapper);
    }
    let saved=f.op(serde_json::from_value(json!({"command":"create","id":"agent-arrival","enabled":true,"markdown":MARKDOWN,"definition":{"name":"Inbox","timezone":"UTC","directory":{"path":f.root},"harness":"codex","model":"exact-model"}})).unwrap());
    let input = f.root.join("new file.txt");
    fs::write(&input, "agent input bytes").unwrap();
    let blob = crate::jobs::command::upload(&input, |op| Ok(f.op(op))).unwrap();
    let run = f
        .store
        .enqueue_job(&crate::jobs::Occurrence {
            watch: None,
            snapshot: serde_json::from_value(saved["job"]["snapshot"].clone()).unwrap(),
            scheduled_at: now(),
            observed_at: now(),
            expected_next: None,
            next_at: None,
            request_key: Some("receipt".into()),
            arrival: Some(crate::jobs::Arrival {
                name: "new file.txt".into(),
                blob,
            }),
        })
        .unwrap();
    fs::remove_file(input).unwrap();
    f.store
        .assign_job(&run.id, &f.ctx.node, Some("pool"))
        .unwrap();
    let d = f.store.job_dispatches(&f.ctx.node).unwrap().remove(0);
    receive(&f.ctx, &d, MARKDOWN).unwrap();
    execute(&f.ctx, &d).unwrap();
    let report = f.report(&d);
    assert_eq!(report.state, "succeeded", "{report:?}");
    assert_eq!(fs::read(audit).unwrap(), b"agent input bytes");
}

#[test]
fn hey_boss_jobs_require_a_capable_worker_and_preserve_their_notebook() {
    use std::os::unix::fs::PermissionsExt;
    let mut f = Fixture::new();
    let path = f.root.join("conversation-job");
    fs::write(
        &path,
        r#"#!/bin/sh
set -eu
IFS= read -r turn
printf '%s' "$turn" > request.json
mkdir -p "$(dirname "$1")"
touch "${1%.json}.jsonl"
test -f "$HEY_BOSS_JOB_FILE"
printf '%s\n' '{"AgentAccepted":{}}' '{"TurnCompleted":{"status":"Completed","output":"Finished"}}'
"#,
    )
    .unwrap();
    fs::set_permissions(&path, fs::Permissions::from_mode(0o700)).unwrap();
    let mut definition:Definition=serde_json::from_value(json!({"name":"Native","cron":"0 9 * * *","timezone":"UTC","harness":"hey-boss","thread_mode":"resume"})).unwrap();
    definition.validate().unwrap();
    definition.model = "other-model".into();
    assert!(
        definition
            .validate()
            .unwrap_err()
            .message
            .contains("Omit --model")
    );
    definition.model.clear();
    f.op(Operation::Create {
        id: "native".into(),
        definition,
        markdown: MARKDOWN.into(),
        enabled: false,
    });
    let mut first = None;
    for _ in 0..2 {
        let id = f.op(Operation::RunNow {
            id: "native".into(),
        })["run"]["id"]
            .as_str()
            .unwrap()
            .to_owned();
        f.store.assign_job(&id, &f.ctx.node, Some("pool")).unwrap();
        let d = f
            .store
            .job_dispatches(&f.ctx.node)
            .unwrap()
            .into_iter()
            .find(|d| d.run.id == id)
            .unwrap();
        let mut machine = f.machines().remove(0);
        machine["jobs"]["runtimes"]["hey-boss"]["available"] = true.into();
        assert!(eligible_workers(&machine, &d.run).next().is_none());
        machine["jobs"]["workers"][0]["readiness"]["hey_boss_job"] = true.into();
        assert_eq!(eligible_workers(&machine, &d.run).next(), Some("pool"));
        receive(&f.ctx, &d, MARKDOWN).unwrap();
        let mut report = f.report(&d);
        let (state, reason) =
            hey_boss_agent::run(&f.ctx, &d, &mut report, &f.root, Some(&path), &path).unwrap();
        assert_eq!(state, "succeeded", "{reason:?}");
        let request: Value =
            serde_json::from_slice(&fs::read(f.root.join("request.json")).unwrap()).unwrap();
        assert_eq!(request["turn"], MARKDOWN);
        assert_eq!(
            report.session_id.as_ref(),
            Some(first.get_or_insert(id.clone()) as &String)
        );
        finish(&f.ctx, &d, &mut report, &state, reason).unwrap();
        f.store.accept_job_report(&f.ctx.node, &report).unwrap();
        assert_eq!(
            f.op(Operation::Log {
                id: "native".into(),
                run_id: id,
                offset: 0
            })["log"],
            "Finished\n"
        );
    }
}

#[test]
fn watch_batches_dispatch_without_workers_only_to_the_initiating_capable_machine() {
    let mut f = Fixture::new();
    let definition: Definition = serde_json::from_value(
        json!({"on_demand":true,"name":"Watch","timezone":"UTC","harness":"codex"}),
    )
    .unwrap();
    f.op(Operation::Create {
        id: "watch".into(),
        definition,
        markdown: crate::jobs::watch::PROMPT.into(),
        enabled: true,
    });
    let batch = crate::jobs::watch::Batch {
        machine: f.ctx.node.clone(),
        checkout: f.root.clone(),
        scope: "docs".into(),
        branch: "refs/heads/main".into(),
        head: "a".repeat(40),
        tree: "b".repeat(40),
        index: "c".repeat(64),
    };
    let result = f.op(Operation::WatchRun {
        id: "watch".into(),
        batch,
    });
    let id = result["run"]["id"].as_str().unwrap();
    let mut machines = f.machines();
    machines[0]["jobs"]["workers"] = json!([]);
    machines[0]["jobs"]["runtimes"]["codex"]["available"] = json!(true);
    machines[0]["jobs"]["watch_jobs"] = json!(false);
    let mut elsewhere = machines[0].clone();
    elsewhere["node"] = json!("elsewhere");
    elsewhere["jobs"]["watch_jobs"] = json!(true);
    machines.push(elsewhere);
    schedule(&f.ctx, &machines).unwrap();
    assert!(f.store.job_owner(id).unwrap().is_none());
    machines[0]["jobs"]["watch_jobs"] = json!(true);
    schedule(&f.ctx, &machines).unwrap();
    let d = f.store.job_dispatches(&f.ctx.node).unwrap().pop().unwrap();
    assert_eq!(d.run.id, id);
    assert!(d.run.worker_id.is_none());
    assert!(d.run.watch.is_some());
}

#[test]
fn watch_agent_commits_in_place_and_keeps_new_edits_for_the_next_batch() {
    if isolated(
        "watch_agent_commits_in_place_and_keeps_new_edits_for_the_next_batch",
        &[],
    ) {
        return;
    }
    use crate::jobs::watch::{Session, git};
    use std::os::unix::fs::PermissionsExt;
    let mut f = Fixture::new();
    git(&f.root, &["init", "-b", "release/docs"]).unwrap();
    for (key, value) in [
        ("user.name", "Fixture"),
        ("user.email", "fixture@example.com"),
        ("commit.gpgsign", "false"),
        ("core.hooksPath", "/dev/null"),
    ] {
        git(&f.root, &["config", key, value]).unwrap();
    }
    fs::create_dir(f.root.join("docs")).unwrap();
    fs::write(f.root.join("docs/note.md"), "initial\n").unwrap();
    git(&f.root, &["add", "docs"]).unwrap();
    git(&f.root, &["commit", "-m", "Initial"]).unwrap();
    let program = f.root.join("commit-fixture");
    fs::write(
        &program,
        r#"#!/bin/sh
set -eu
test "$PWD" = "$WATCH_SOURCE/docs"
git add note.md
git commit --only -m 'Commit documents' -- note.md
printf 'newer edit\n' >> note.md
"#,
    )
    .unwrap();
    fs::set_permissions(&program, fs::Permissions::from_mode(0o755)).unwrap();
    unsafe {
        std::env::set_var("WATCH_SOURCE", &f.root);
        std::env::set_var("HEY_BOSS_FIXTURE_JOB_ACTION", &program);
    }
    let definition:Definition=serde_json::from_value(json!({"on_demand":true,"name":"Commit docs","timezone":"UTC","harness":"codex","model":"exact-model"})).unwrap();
    f.op(Operation::Create {
        id: "docs".into(),
        definition,
        markdown: crate::jobs::watch::PROMPT.into(),
        enabled: true,
    });
    fs::write(f.root.join("docs/note.md"), "captured batch\n").unwrap();
    let mut source = Session::open(&f.root.join("docs")).unwrap();
    let mut batch = source.capture(&f.ctx.node).unwrap();
    for _ in 0..2 {
        source.begin("docs", batch.clone()).unwrap();
        let run = f.op(Operation::WatchRun {
            id: "docs".into(),
            batch,
        })["run"]["id"]
            .as_str()
            .unwrap()
            .to_owned();
        f.store.assign_job(&run, &f.ctx.node, None).unwrap();
        let d = f.store.job_dispatches(&f.ctx.node).unwrap().pop().unwrap();
        receive(&f.ctx, &d, crate::jobs::watch::PROMPT).unwrap();
        execute(&f.ctx, &d).unwrap();
        let report = f.report(&d);
        assert_eq!(report.state, "succeeded", "{report:?}");
        assert_eq!(
            PathBuf::from(report.cwd.as_ref().unwrap()),
            f.root.join("docs")
        );
        assert_eq!(
            git(&f.root, &["symbolic-ref", "--short", "HEAD"]).unwrap(),
            "release/docs"
        );
        assert_eq!(
            git(&f.root, &["worktree", "list", "--porcelain"])
                .unwrap()
                .lines()
                .filter(|line| line.starts_with("worktree "))
                .count(),
            1
        );
        f.store.accept_job_report(&f.ctx.node, &report).unwrap();
        source.complete().unwrap();
        assert_eq!(
            fs::read_to_string(f.root.join("docs/note.md")).unwrap(),
            format!(
                "{}\nnewer edit\n",
                git(&f.root, &["show", "HEAD:docs/note.md"]).unwrap()
            )
        );
        assert_eq!(
            git(&f.root, &["diff", "--name-only"]).unwrap(),
            "docs/note.md"
        );
        assert!(
            git(&f.root, &["diff", "--cached", "--name-only"])
                .unwrap()
                .is_empty()
        );
        let next = source.capture(&f.ctx.node).unwrap();
        assert!(source.dirty(&next).unwrap());
        batch = next;
    }
}

#[test]
fn report_log_batches_rotate_past_live_jobs_and_retry_unacknowledged_reports() {
    let db = crate::database::Connection::open_in_memory().unwrap();
    db.execute_batch("CREATE TABLE fleet_state(key TEXT PRIMARY KEY,value TEXT NOT NULL);
        CREATE TABLE local_job_executions(run_id TEXT PRIMARY KEY,report TEXT NOT NULL,acknowledged INTEGER NOT NULL DEFAULT 0);").unwrap();
    for index in 0..12 {
        let report = Report {
            run_id: format!("report-{index}"),
            generation: 1,
            state: if index == 8 { "succeeded" } else { "running" }.into(),
            session_id: None,
            cwd: None,
            started_at: Some(1),
            finished_at: (index == 8).then_some(2),
            reason: None,
            log: (index != 10).then(|| crate::jobs::execution::LogChunk {
                offset: 0,
                output: "x".repeat(65536),
                next: Some(65536),
            }),
            result: None,
        };
        db.execute(
            "INSERT INTO local_job_executions(run_id,report,acknowledged) VALUES(?1,?2,?3)",
            params![
                report.run_id,
                serde_json::to_string(&report).unwrap(),
                index == 11
            ],
        )
        .unwrap();
    }
    let mut seen = std::collections::BTreeSet::new();
    for _ in 0..2 {
        let batch = reports(&db, "test").unwrap();
        // A local scheduler must not consume the remote transport's next batch.
        for _ in 0..4 {
            reports(&db, "local").unwrap();
        }
        assert_eq!(batch.iter().filter(|r| r.log.is_some()).count(), 8);
        assert!(
            batch.iter().any(|r| r.run_id == "report-10"),
            "metadata is not gated by log transfer"
        );
        assert!(!batch.iter().any(|r| r.run_id == "report-11"));
        assert!(
            batch
                .iter()
                .filter_map(|r| r.log.as_ref())
                .all(|log| log.output.len() == 65536 && log.next == Some(65536))
        );
        seen.extend(batch.into_iter().map(|r| r.run_id));
    }
    assert_eq!(
        seen.len(),
        11,
        "eight live jobs cannot hide later terminal or live reports"
    );
    // A lost response must be retried, without changing its saved log page.
    let retry = (0..2)
        .flat_map(|_| reports(&db, "test").unwrap())
        .find(|r| r.run_id == "report-8")
        .unwrap();
    assert_eq!(retry.state, "succeeded");
    assert_eq!(retry.log.unwrap().offset, 0);
    db.execute(
        "UPDATE local_job_executions SET acknowledged=1 WHERE run_id='report-8'",
        [],
    )
    .unwrap();
    for _ in 0..2 {
        assert!(
            !reports(&db, "test")
                .unwrap()
                .iter()
                .any(|r| r.run_id == "report-8")
        );
    }
    // Deletion or a cursor beyond the current tail must wrap to retained rows.
    replica::state_set(&db, "job_report_cursor_test", &json!(999)).unwrap();
    assert_eq!(reports(&db, "test").unwrap()[0].run_id, "report-0");
}
