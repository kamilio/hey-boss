//! Worker-owned job execution, driven by durable supervisor assignments.
use super::{Context, Result, replica};
use crate::{
    agent_runtime::{
        AgentSession, Event, Launch, ModelSelection, Provider, SessionRef, TurnStatus,
    },
    issues::Store,
    jobs::execution::{Dispatch, Report},
};
use rusqlite::{OptionalExtension, TransactionBehavior, params};
use serde_json::{Value, json};
use std::{collections::BTreeMap, path::PathBuf, time::Duration};

fn now() -> i64 {
    crate::issues::worker::now()
}

fn advertise_worker(ctx: &Context, worker: &str) -> Result<()> {
    ctx.db()?.execute("INSERT OR REPLACE INTO local_job_workers(worker_id,owner_pid,owner_start,scripts,directory_jobs) SELECT id,owner_pid,owner_start,1,1 FROM issue_workers WHERE id=?1 AND owner_pid=?2", params![worker,std::process::id()])?;
    Ok(())
}

/// Advertise live workers; task capacity does not gate scheduled execution.
pub(super) fn capability(ctx: &Context) -> Result<Value> {
    let db = ctx.db()?;
    let ids = db.query_collect(
        "SELECT w.id,b.scripts,b.directory_jobs FROM issue_workers w JOIN local_job_workers b ON b.worker_id=w.id AND b.owner_pid=w.owner_pid AND b.owner_start=w.owner_start WHERE w.machine=?1 ORDER BY w.id",
        [&ctx.node], |r| Ok::<_,rusqlite::Error>((r.get::<_,String>(0)?, r.get::<_,bool>(1)?,r.get::<_,bool>(2)?)))?;
    let store = Store::open(&ctx.path)?;
    let mut workers = Vec::new();
    for (id, scripts, directory_jobs) in ids {
        let projects = store.job_worker_projects(&id)?;
        if !projects.is_empty() {
            workers.push(
                {
                    let (capacity, active, readiness):(i64,i64,Option<String>)=db.query_row("SELECT json_extract(w.config,'$.concurrency'),(SELECT count(*) FROM worker_runs r WHERE r.worker_id=w.id AND r.finished_at IS NULL),b.readiness FROM issue_workers w JOIN local_job_workers b ON b.worker_id=w.id WHERE w.id=?1", [&id],|r|Ok((r.get(0)?,r.get(1)?,r.get(2)?)))?;
                    json!({"id":id,"directory_jobs":directory_jobs,"scripts":scripts,"projects":projects.keys().collect::<Vec<_>>(),"exec_v1":true,"capacity":capacity,"issue_active":active,"readiness":readiness.and_then(|s|serde_json::from_str::<Value>(&s).ok())})
                },
            );
        }
    }
    let mut runtimes: BTreeMap<_, _> = [Provider::Codex, Provider::Claude, Provider::Pi]
        .into_iter()
        .map(|p| {
            (
                p.name(),
                match p.binary() {
                    Ok(_) => json!({"available":true}),
                    Err(e) => json!({"available":false,"reason":e.to_string()}),
                },
            )
        })
        .collect();
    runtimes.insert(
        "hey-boss",
        json!({"available":hey_boss_agent::binary().is_ok()}),
    );
    let checkouts = super::projects::resolved(ctx)?;
    let script_projects = checkouts
        .as_object()
        .into_iter()
        .flat_map(|o| o.keys())
        .collect::<Vec<_>>();
    Ok(
        json!({"watch_jobs":true,"directory_jobs":true,"script_projects":script_projects,"available":true,"workers":workers,"runtimes":runtimes}),
    )
}

pub(super) fn reports(db: &crate::database::Connection, receiver: &str) -> Result<Vec<Report>> {
    let key = format!("job_report_cursor_{receiver}");
    let cursor = replica::state_get(db, &key, json!(0))?
        .as_i64()
        .unwrap_or(0);
    // Live reports remain unacknowledged. Rotate the bounded log allowance so
    // neither later completions nor other live logs wait for them to finish.
    let rows = db.query_collect(
        "SELECT rowid,report FROM local_job_executions WHERE acknowledged=0 AND (json_type(report,'$.log') IS NULL OR rowid IN (SELECT rowid FROM local_job_executions WHERE acknowledged=0 AND json_type(report,'$.log') IS NOT NULL ORDER BY rowid<=?1,rowid LIMIT 8)) ORDER BY rowid<=?1,rowid",
        [cursor],
        |r| Ok::<_, rusqlite::Error>((r.get::<_, i64>(0)?, r.get::<_, String>(1)?)),
    )?;
    let mut selected = Vec::with_capacity(rows.len());
    let mut next = cursor;
    for (rowid, encoded) in rows {
        let report: Report = serde_json::from_str(&encoded)?;
        if report.log.is_some() {
            next = rowid;
        }
        selected.push(report);
    }
    replica::state_set(db, &key, &json!(next))?;
    Ok(selected)
}

/// The transfer is repeatable and fenced. Never overwrite a newer generation or
/// regress a revocation. Instructions are verified/fsynced before publication.
pub(super) fn receive(ctx: &Context, dispatch: &Dispatch, markdown: &str) -> Result<()> {
    crate::jobs::validate_id(&dispatch.run.id)?;
    if dispatch.node != ctx.node || dispatch.generation < 1 {
        return Err(replica::invalid(
            "Job dispatch addressed to another machine",
        ));
    };
    if let Some((generation, saved)) = ctx
        .db()?
        .query_row(
            "SELECT generation,dispatch FROM local_job_executions WHERE run_id=?1",
            [&dispatch.run.id],
            |r| Ok((r.get::<_, i64>(0)?, r.get::<_, String>(1)?)),
        )
        .optional()?
    {
        let saved: Dispatch = serde_json::from_str(&saved)?;
        if generation > dispatch.generation
            || (generation == dispatch.generation
                && saved.run.arrival == dispatch.run.arrival
                && saved.run.watch == dispatch.run.watch
                && saved.run.snapshot == dispatch.run.snapshot
                && (saved.revoke || !dispatch.revoke))
        {
            return Ok(());
        };
    }
    let store = Store::open(&ctx.path)?;
    store.cache_job_response(&json!({"run":dispatch.run,"instructions":{"digest":dispatch.run.snapshot.instruction_digest,"markdown":markdown}}))?;
    let db = ctx.db()?;
    let tx = crate::database::Transaction::new_unchecked(&db, TransactionBehavior::Immediate)?;
    let previous: Option<(i64, String)> = tx
        .query_row(
            "SELECT generation,dispatch FROM local_job_executions WHERE run_id=?1",
            [&dispatch.run.id],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .optional()?;
    if let Some((generation, old)) = previous {
        let old: Dispatch = serde_json::from_str(&old)?;
        if generation > dispatch.generation {
            return Ok(());
        };
        if generation == dispatch.generation {
            if old.run.arrival != dispatch.run.arrival
                || old.run.watch != dispatch.run.watch
                || old.run.snapshot != dispatch.run.snapshot
            {
                return Err(replica::invalid(
                    "Job snapshot changed within its generation",
                ));
            };
            if dispatch.revoke && !old.revoke {
                tx.execute(
                    "UPDATE local_job_executions SET dispatch=?2 WHERE run_id=?1",
                    params![dispatch.run.id, serde_json::to_string(dispatch)?],
                )?;
            }
            tx.commit()?;
            return Ok(());
        }
        let report: Report = serde_json::from_str(&tx.query_row(
            "SELECT report FROM local_job_executions WHERE run_id=?1",
            [&dispatch.run.id],
            |r| r.get::<_, String>(0),
        )?)?;
        if report.state != "released" {
            return Err(replica::invalid(
                "Previous job generation has not acknowledged release",
            ));
        };
    }
    tx.execute("INSERT INTO local_job_executions(run_id,generation,dispatch,report) VALUES(?1,?2,?3,?4) ON CONFLICT(run_id) DO UPDATE SET generation=excluded.generation,dispatch=excluded.dispatch,report=excluded.report,owner_pid=NULL,owner_start=NULL,pid=NULL,process_start=NULL,submitted=0,acknowledged=0",params![dispatch.run.id,dispatch.generation,serde_json::to_string(dispatch)?,serde_json::to_string(&Report::pending(dispatch))?])?;
    tx.commit()?;
    Ok(())
}
fn save(ctx: &Context, report: &Report) -> Result<()> {
    let changed=ctx.db()?.execute("UPDATE local_job_executions SET report=?3,acknowledged=0 WHERE run_id=?1 AND generation=?2",params![report.run_id,report.generation,serde_json::to_string(report)?])?;
    if changed != 1 {
        return Err(replica::invalid("Job execution generation was fenced"));
    };
    Ok(())
}
fn revoked(ctx: &Context, d: &Dispatch) -> Result<bool> {
    let current: Option<(i64, String)> = ctx
        .db()?
        .query_row(
            "SELECT generation,dispatch FROM local_job_executions WHERE run_id=?1",
            [&d.run.id],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .optional()?;
    Ok(match current {
        Some((g, s)) if g == d.generation => serde_json::from_str::<Dispatch>(&s)?.revoke,
        _ => true,
    })
}
fn finish(
    ctx: &Context,
    d: &Dispatch,
    report: &mut Report,
    state: &str,
    reason: Option<String>,
) -> Result<()> {
    report.state = state.into();
    report.reason = reason.map(|r| r.chars().take(4096).collect());
    if d.run.snapshot.definition.executable.is_some()
        || d.run.snapshot.definition.harness == "hey-boss"
        || d.run.watch.is_some()
    {
        report.log = script::read_log(ctx, report, 0)?;
    }
    report.finished_at = Some(now().max(report.started_at.unwrap_or(0)));
    save(ctx, report)?;
    if d.run.arrival.is_some() {
        let _ = std::fs::remove_dir_all(ctx.state.join("job-inputs").join(&d.run.id));
    }
    Ok(())
}

/// Owned by the worker process; fleet restarts cannot cancel its sessions.
pub(crate) struct WorkerJobs {
    ctx: Context,
    worker: String,
    handles: Vec<std::thread::JoinHandle<()>>,
    checked: std::time::Instant,
}
impl WorkerJobs {
    pub(crate) fn new(
        path: &std::path::Path,
        worker: &str,
        stop: std::sync::Arc<std::sync::atomic::AtomicBool>,
    ) -> Result<Self> {
        let mut ctx = Context::with_database(Some(path))?;
        ctx.stop = stop;
        advertise_worker(&ctx, worker)?;
        Ok(Self {
            ctx,
            worker: worker.into(),
            handles: Vec::new(),
            checked: std::time::Instant::now() - Duration::from_secs(60),
        })
    }
    pub(crate) fn idle(&mut self) -> bool {
        let mut running = Vec::new();
        for handle in self.handles.drain(..) {
            if handle.is_finished() {
                let _ = handle.join();
            } else {
                running.push(handle);
            }
        }
        self.handles = running;
        self.handles.is_empty()
    }
    pub(crate) fn tick(&mut self) -> Result<()> {
        self.idle();
        if self.checked.elapsed() >= Duration::from_secs(60) {
            // Authentication helpers may wait on the network. Keep worker
            // heartbeats and dispatch responsive while they run.
            let ctx = self.ctx.clone();
            let worker = self.worker.clone();
            self.handles.push(std::thread::spawn(move || {
                let mut readiness = crate::jobs::ready::inspect();
                readiness["hey_boss_job"] = json!(hey_boss_agent::binary().is_ok());
                let readiness = readiness.to_string();
                let result = (|| -> Result<()> {
                    ctx.db()?.execute(
                        "UPDATE local_job_workers SET readiness=?2 WHERE worker_id=?1",
                        params![worker, readiness],
                    )?;
                    Ok(())
                })();
                if let Err(error) = result {
                    eprintln!("Worker readiness check failed: {error}");
                }
            }));
            self.checked = std::time::Instant::now();
        }
        self.handles.extend(tick_worker(&self.ctx, &self.worker)?);
        Ok(())
    }
}
impl Drop for WorkerJobs {
    fn drop(&mut self) {
        self.ctx
            .stop
            .store(true, std::sync::atomic::Ordering::Release);
        for handle in self.handles.drain(..) {
            let _ = handle.join();
        }
    }
}
fn tick_worker(ctx: &Context, worker: &str) -> Result<Vec<std::thread::JoinHandle<()>>> {
    let db = ctx.db()?;
    let rows = db.query_collect("SELECT dispatch FROM local_job_executions WHERE json_extract(dispatch,'$.run.worker_id')=?1 AND json_extract(report,'$.state') IN ('pending','running') ORDER BY rowid", [worker], |r| r.get::<_,String>(0))?;
    let mut handles = Vec::new();
    for dispatch in rows {
        let d: Dispatch = serde_json::from_str(&dispatch)?;
        let Some(lock) = ctx.lock(&format!("job-{}.lock", d.run.id), false)? else {
            continue;
        };
        if !d.revoke
            && !Store::open(&ctx.path)?
                .job_worker_projects(worker)?
                .contains_key(&d.run.snapshot.project_id)
        {
            continue;
        }
        let ctx = ctx.clone();
        handles.push(std::thread::spawn(move || {
            let _lock = lock;
            if let Err(error) = execute(&ctx, &d) {
                let _ = ctx.atomic_json(
                    &ctx.state.join("jobs-error.json"),
                    &json!({"run":d.run.id,"error":error.to_string(),"at":now()}),
                );
            }
        }));
    }
    Ok(handles)
}

/// Services reconcile dead owners and revoked, unsubmitted deliveries only.
/// Agent sessions are launched exclusively by their assigned worker.
pub(super) fn reconcile(ctx: &Context) -> Result<()> {
    let rows = ctx.db()?.query_collect("SELECT dispatch,owner_pid,owner_start FROM local_job_executions WHERE json_extract(report,'$.state') IN ('pending','running')", [], |r| Ok::<_,rusqlite::Error>((r.get::<_,String>(0)?,r.get::<_,Option<u32>>(1)?,r.get::<_,Option<String>>(2)?)))?;
    for (raw, owner, start) in rows {
        let dispatch: Dispatch = serde_json::from_str(&raw)?;
        if owner.is_some_and(|pid| crate::agents::process_identity(pid) == start) {
            continue;
        }
        if owner.is_none()
            && !dispatch.revoke
            && !(dispatch.run.worker_id.is_none()
                && (dispatch.run.snapshot.definition.executable.is_some()
                    || dispatch.run.watch.is_some()))
        {
            continue;
        }
        let Some(_lock) = ctx.lock(&format!("job-{}.lock", dispatch.run.id), false)? else {
            continue;
        };
        if owner.is_none() && !dispatch.revoke {
            let ctx = ctx.clone();
            std::thread::spawn(move || {
                let _lock = _lock;
                if let Err(e) = execute(&ctx, &dispatch) {
                    eprintln!("Script execution failed: {e}");
                }
            });
        } else {
            execute(ctx, &dispatch)?;
        }
    }
    Ok(())
}

fn group_empty(pid: u32) -> Result<bool> {
    let output = std::process::Command::new("ps")
        .args(["-axo", "pgid=,stat="])
        .output()?;
    if !output.status.success() {
        return Err(replica::invalid(
            "Cannot verify the surviving job process group",
        ));
    };
    for line in String::from_utf8_lossy(&output.stdout).lines() {
        let mut columns = line.split_whitespace();
        if columns.next().and_then(|s| s.parse::<u32>().ok()) == Some(pid)
            && columns.next().is_some_and(|s| !s.starts_with('Z'))
        {
            return Ok(false);
        }
    }
    Ok(true)
}
fn recover_group(pid: u32, identity: &str) -> Result<bool> {
    // Only signal a still-matching leader. If tools survived its disappearance,
    // hold the run rather than risk killing an unrelated reused process group.
    if crate::agents::process_identity(pid).as_deref() == Some(identity) {
        unsafe {
            libc::kill(-(pid as i32), libc::SIGKILL);
        }
        for _ in 0..20 {
            if group_empty(pid)? {
                return Ok(true);
            }
            std::thread::sleep(Duration::from_millis(50));
        }
    }
    group_empty(pid)
}
fn execute(ctx: &Context, d: &Dispatch) -> Result<()> {
    let db = ctx.db()?;
    // A queued tick may have observed pending just before the preceding executor
    // committed completion. Re-read under the run lock.
    let mut report: Report = serde_json::from_str(&db.query_row(
        "SELECT report FROM local_job_executions WHERE run_id=?1",
        [&d.run.id],
        |r| r.get::<_, String>(0),
    )?)?;
    if !matches!(report.state.as_str(), "pending" | "running") {
        return Ok(());
    };
    let custody:(Option<u32>,Option<String>,Option<u32>,Option<String>)=db.query_row("SELECT owner_pid,owner_start,pid,process_start FROM local_job_executions WHERE run_id=?1 AND generation=?2",params![d.run.id,d.generation],|r|Ok((r.get(0)?,r.get(1)?,r.get(2)?,r.get(3)?)))?;
    if let Some(owner) = custody.0 {
        // The lock is ours, but an older service may still have a live executor.
        if owner != std::process::id() && crate::agents::process_identity(owner) == custody.1 {
            return Ok(());
        };
        if let (Some(pid), Some(start)) = (custody.2, custody.3)
            && !recover_group(pid, &start)?
        {
            report.reason=Some("Execution owner exited; waiting for surviving job processes to stop before reconciliation".into());
            return save(ctx, &report);
        }
        return finish(ctx,d,&mut report,if revoked(ctx,d)?{"cancelled"}else{"failed"},Some("Execution service restarted; interrupted attempt was stopped and will not be replayed".into()));
    }
    if revoked(ctx, d)? {
        return finish(
            ctx,
            d,
            &mut report,
            "released",
            Some("Revoked before launch".into()),
        );
    };
    let owner = std::process::id();
    let start = crate::agents::process_identity(owner)
        .ok_or_else(|| replica::invalid("Cannot verify job service process identity"))?;
    {
        let tx = crate::database::Transaction::new_unchecked(&db, TransactionBehavior::Immediate)?;
        if d.run.snapshot.definition.execution.is_some() {
            let worker = d
                .run
                .worker_id
                .as_deref()
                .ok_or_else(|| replica::invalid("Command has no worker"))?;
            let (capacity, active):(i64,i64)=tx.query_row("SELECT json_extract(config,'$.concurrency'),(SELECT count(*) FROM worker_runs WHERE worker_id=?1 AND finished_at IS NULL)+(SELECT count(*) FROM local_job_executions WHERE json_extract(dispatch,'$.run.worker_id')=?1 AND json_type(dispatch,'$.run.snapshot.definition.execution')='object' AND owner_pid IS NOT NULL AND json_extract(report,'$.state') IN ('pending','running')) FROM issue_workers WHERE id=?1",[worker],|r|Ok((r.get(0)?,r.get(1)?)))?;
            if active >= capacity {
                return Ok(());
            }
        }
        tx.execute("UPDATE local_job_executions SET owner_pid=?3,owner_start=?4 WHERE run_id=?1 AND generation=?2",params![d.run.id,d.generation,owner,start])?;
        tx.commit()?;
    }
    let result = run_session(ctx, d, &mut report);
    match result {
        Ok((state, reason)) => finish(ctx, d, &mut report, &state, reason),
        Err(error) => {
            // AgentSession drops its owned group on all normal errors. Recovery
            // still verifies no live descendants before the terminal report.
            let process:Option<(u32,String)>=db.query_row("SELECT pid,process_start FROM local_job_executions WHERE run_id=?1 AND pid IS NOT NULL",[&d.run.id],|r|Ok((r.get(0)?,r.get(1)?))).optional()?;
            if let Some((pid, start)) = process
                && !recover_group(pid, &start)?
            {
                return Err(error);
            }
            finish(
                ctx,
                d,
                &mut report,
                if revoked(ctx, d)? {
                    "cancelled"
                } else {
                    "failed"
                },
                Some(error.to_string()),
            )
        }
    }
}
fn stop_agent(agent: &mut AgentSession) -> Result<()> {
    let pid = agent.pid();
    agent.stop()?;
    for _ in 0..40 {
        if group_empty(pid)? {
            return Ok(());
        }
        std::thread::sleep(Duration::from_millis(50));
    }
    Err(replica::invalid(
        "Waiting for the owned job process group to stop",
    ))
}

fn previous_thread(ctx: &Context, d: &Dispatch, provider: Provider) -> Result<Option<SessionRef>> {
    Ok(previous_session(ctx, d, provider.name())?
        .map(|s| serde_json::from_str(&s))
        .transpose()?)
}

fn previous_session(ctx: &Context, d: &Dispatch, provider: &str) -> Result<Option<String>> {
    if d.run.snapshot.definition.thread_mode != crate::jobs::ThreadMode::Resume {
        return Ok(None);
    }
    // References are machine-local and become eligible only once the owned
    // process group has stopped. Never resume a thread from another job/provider.
    let saved: Option<String> = ctx.db()?.query_row(
        "SELECT t.session FROM local_job_threads t JOIN local_job_executions e ON e.run_id=t.run_id WHERE t.project_id=?1 AND t.job_id=?2 AND t.run_id<>?3 AND json_extract(t.session,'$.provider')=?4 AND json_extract(e.report,'$.state') IN ('succeeded','failed','cancelled')",
        params![d.run.snapshot.project_id, d.run.snapshot.job_id, d.run.id,provider],
        |r| r.get(0),
    ).optional()?;
    Ok(saved)
}

fn remember_thread(ctx: &Context, d: &Dispatch, session: &impl serde::Serialize) -> Result<()> {
    ctx.db()?.execute(
        "INSERT INTO local_job_threads(project_id,job_id,run_id,session) VALUES(?1,?2,?3,?4) ON CONFLICT(project_id,job_id) DO UPDATE SET run_id=excluded.run_id,session=excluded.session",
        params![d.run.snapshot.project_id, d.run.snapshot.job_id, d.run.id, serde_json::to_string(session)?],
    )?;
    Ok(())
}

fn run_session(
    ctx: &Context,
    d: &Dispatch,
    report: &mut Report,
) -> Result<(String, Option<String>)> {
    let project = &d.run.snapshot.project_id;
    let config = if let Some(batch) = &d.run.watch {
        batch.validate()?;
        if batch.machine != ctx.node
            || !crate::issues::worker::checkout_matches_project(&batch.checkout, project)?
        {
            return Err(replica::invalid(
                "Watch batch does not match this machine and project checkout",
            ));
        }
        let execution: Option<String> = ctx
            .db()?
            .query_row(
                "SELECT worker_execution FROM project_settings WHERE project_id=?1",
                [project],
                |r| r.get(0),
            )
            .optional()?
            .flatten();
        crate::issues::worker::ProjectConfig {
            cwd: batch.checkout.to_string_lossy().into_owned(),
            execution: execution
                .map(|s| serde_json::from_str(&s))
                .transpose()?
                .unwrap_or_default(),
            ..Default::default()
        }
    } else if let Some(worker) = &d.run.worker_id {
        Store::open(&ctx.path)?
            .job_worker_projects(worker)?
            .remove(project)
            .ok_or_else(|| {
                replica::invalid(
                    "Assigned worker is paused, stopped, or no longer has this project checkout",
                )
            })?
    } else {
        let checkouts = super::projects::resolved(ctx)?;
        let cwd = checkouts[project]["path"]
            .as_str()
            .filter(|_| {
                d.run.snapshot.definition.executable.is_some()
                    && d.run.snapshot.definition.execution.is_none()
            })
            .ok_or_else(|| replica::invalid("Script has no project checkout on this machine"))?;
        if !crate::issues::worker::checkout_matches_project(std::path::Path::new(cwd), project)? {
            return Err(replica::invalid(
                "Script checkout no longer matches the project",
            ));
        }
        crate::issues::worker::ProjectConfig {
            cwd: cwd.into(),
            ..Default::default()
        }
    };
    if d.run.snapshot.definition.execution.is_some() {
        return command::run(ctx, d, report);
    }
    let input = if let Some(arrival) = &d.run.arrival {
        if std::path::Path::new(&arrival.name)
            .file_name()
            .and_then(|s| s.to_str())
            != Some(arrival.name.as_str())
        {
            return Err(replica::invalid("Invalid incoming filename"));
        }
        let dir = ctx.state.join("job-inputs").join(&d.run.id);
        std::fs::create_dir_all(&dir)?;
        let path = dir.join(&arrival.name);
        crate::jobs::command::download(&arrival.blob, &path, |op| command::call(ctx, d, op))?;
        Some(path)
    } else {
        None
    };
    if let Some(condition) = &d.run.snapshot.definition.condition {
        let outcome = script::run(
            ctx,
            d,
            report,
            &config.cwd,
            script::Program::Condition(condition),
        )?;
        if outcome.0 != "succeeded" {
            return Ok(outcome);
        }
        if revoked(ctx, d)? || ctx.stopped() {
            return Ok((
                "cancelled".into(),
                Some("Stopped after condition check".into()),
            ));
        }
        report.reason = None;
    }
    if let Some(executable) = &d.run.snapshot.definition.executable {
        report.cwd = Some(config.cwd.clone());
        return script::run(
            ctx,
            d,
            report,
            &config.cwd,
            script::Program::Job(executable),
        );
    }
    let cwd = if let Some(batch) = &d.run.watch {
        if crate::jobs::watch::git(&batch.checkout, &["symbolic-ref", "HEAD"])? != batch.branch {
            return Err(replica::invalid(
                "Watch checkout changed branches before the job started",
            ));
        }
        batch.checkout.join(&batch.scope)
    } else {
        job_workspace(&config, &d.run.id)?
    };
    report.cwd = Some(cwd.to_string_lossy().into_owned());
    if d.run.snapshot.definition.harness == "hey-boss" {
        return hey_boss_agent::run(
            ctx,
            d,
            report,
            &cwd,
            input.as_deref(),
            &hey_boss_agent::binary()?,
        );
    }
    let provider: Provider = serde_json::from_value(json!(d.run.snapshot.definition.harness))?;
    let model = &d.run.snapshot.definition.model;
    let model = if provider == Provider::Codex && model.is_empty() {
        &config.execution.model
    } else {
        model
    };
    let model = if model.is_empty() {
        None
    } else if provider == Provider::Pi {
        let (route, id) = model
            .split_once('/')
            .ok_or_else(|| replica::invalid("Pi model requires the configured route/model ID"))?;
        Some(ModelSelection {
            id: id.into(),
            route: Some(route.into()),
        })
    } else {
        Some(ModelSelection {
            id: model.clone(),
            route: None,
        })
    };
    let instructions = Store::open(&ctx.path)?.job_instructions(&d.run.snapshot)?;
    let mut env = BTreeMap::new();
    env.insert("HEY_BOSS_JOB_RUN".into(), d.run.id.clone().into());
    env.insert(
        "HEY_BOSS_ISSUE_PROJECT".into(),
        d.run.snapshot.project_id.clone().into(),
    );
    if let Some(path) = input {
        env.insert("HEY_BOSS_JOB_FILE".into(), path.into_os_string());
    }
    let launch = Launch {
        codex_execution: config.execution.clone(),
        provider,
        model: model.clone(),
        binary: None,
        cwd: cwd.clone(),
        // A changed model starts fresh; permission/reasoning changes can resume.
        resume: previous_thread(ctx, d, provider)?.filter(|saved| saved.model == model),
        env,
        output_schema: None,
    };
    let mut agent = AgentSession::launch_recorded(launch, |pid| {
        let start = crate::agents::process_identity(pid)
            .ok_or_else(|| std::io::Error::other("Cannot verify job runtime identity"))?;
        ctx.db().and_then(|db|Ok(db.execute("UPDATE local_job_executions SET pid=?3,process_start=?4 WHERE run_id=?1 AND generation=?2",params![d.run.id,d.generation,pid,start])?)).map_err(std::io::Error::other)?;
        Ok(())
    })?;
    if revoked(ctx, d)? || ctx.stopped() {
        stop_agent(&mut agent)?;
        return Ok((
            if revoked(ctx, d)? {
                "released"
            } else {
                "cancelled"
            }
            .into(),
            Some("Stopped before instructions were submitted".into()),
        ));
    };
    // Persist intent before the potentially ambiguous prompt write. Recovery must
    // never submit a second turn after a crash around prompt acknowledgement.
    report.started_at = Some(now().max(d.run.created_at));
    if let Some(session) = agent.state().session {
        remember_thread(ctx, d, &session)?;
    }
    report.session_id = agent.state().session.map(|s| s.id);
    report.state = if report.session_id.is_some() {
        "running"
    } else {
        "pending"
    }
    .into();
    ctx.db()?.execute(
        "UPDATE local_job_executions SET submitted=1 WHERE run_id=?1 AND generation=?2",
        params![d.run.id, d.generation],
    )?;
    save(ctx, report)?;
    agent.prompt(&instructions, None)?;
    loop {
        let revoked = revoked(ctx, d)?;
        if revoked || ctx.stopped() {
            stop_agent(&mut agent)?;
            if !revoked && d.run.watch.is_some() {
                return Ok((
                    "failed".into(),
                    Some("Watch agent interrupted by service shutdown".into()),
                ));
            }
            return Ok((
                "cancelled".into(),
                Some(
                    if revoked && d.run.watch.is_some() {
                        "Watch agent explicitly stopped"
                    } else {
                        "Owned job execution stopped"
                    }
                    .into(),
                ),
            ));
        }
        match agent.receive(Duration::from_millis(250))? {
            Some(Event::Message { role, text }) if d.run.watch.is_some() && role == "assistant" => {
                use std::io::Write;
                let path = script::log_path(ctx, report);
                std::fs::create_dir_all(path.parent().unwrap())?;
                let mut log = std::fs::OpenOptions::new()
                    .create(true)
                    .append(true)
                    .open(path)?;
                writeln!(log, "{text}")?;
            }
            Some(Event::Session(session)) => {
                remember_thread(ctx, d, &session)?;
                report.session_id = Some(session.id);
                report.state = "running".into();
                save(ctx, report)?;
            }
            Some(Event::TurnCompleted { status, .. }) => {
                if let Some(session) = agent.state().session {
                    remember_thread(ctx, d, &session)?;
                }
                report.session_id = agent
                    .state()
                    .session
                    .map(|s| s.id)
                    .or(report.session_id.take());
                stop_agent(&mut agent)?;
                return Ok(match status {
                    TurnStatus::Completed => ("succeeded".into(), None),
                    TurnStatus::Interrupted => (
                        "cancelled".into(),
                        Some("Harness interrupted the job".into()),
                    ),
                    TurnStatus::Failed => (
                        "failed".into(),
                        Some("Harness reported a failed turn; inspect the linked session".into()),
                    ),
                });
            }
            Some(Event::Approval { .. } | Event::Input { .. }) => {
                stop_agent(&mut agent)?;
                return Ok(("failed".into(),Some("Harness requires interactive input or approval; inspect the linked session and run again after resolving it".into())));
            }
            _ => {}
        }
    }
}

pub(super) fn acknowledge(ctx: &Context, report: &Report) -> Result<()> {
    if let Some(next) = report.log.as_ref().and_then(|c| c.next) {
        if !ctx.db()?.query_row("SELECT EXISTS(SELECT 1 FROM local_job_executions WHERE run_id=?1 AND generation=?2 AND report=?3 AND acknowledged=0)",params![report.run_id,report.generation,serde_json::to_string(report)?],|r|r.get::<_,bool>(0))? {return Ok(());}
        let mut following = report.clone();
        following.log = Some(
            script::read_log(ctx, report, next)?
                .ok_or_else(|| replica::invalid("Missing script log during transfer"))?,
        );
        ctx.db()?.execute("UPDATE local_job_executions SET report=?4 WHERE run_id=?1 AND generation=?2 AND report=?3 AND acknowledged=0",params![report.run_id,report.generation,serde_json::to_string(report)?,serde_json::to_string(&following)?])?;
        return Ok(());
    }
    let changed=ctx.db()?.execute("UPDATE local_job_executions SET acknowledged=1 WHERE run_id=?1 AND generation=?2 AND report=?3 AND json_extract(report,'$.state') NOT IN ('pending','running')",params![report.run_id,report.generation,serde_json::to_string(report)?])?;
    if changed > 0 && report.log.is_some() {
        let _ = std::fs::remove_file(script::log_path(ctx, report));
    }
    Ok(())
}

pub(super) fn schedule(ctx: &Context, machines: &[Value]) -> Result<()> {
    let mut store = Store::open(&ctx.path)?;
    let peer = ctx
        .db()?
        .query_row("SELECT role='peer' FROM fleet_meta WHERE id=1", [], |r| {
            r.get::<_, bool>(0)
        })?;
    for report in reports(&ctx.db()?, &ctx.node)? {
        if store.accept_job_report(&ctx.node, &report)? {
            acknowledge(ctx, &report)?;
        }
    }
    store.reconcile_job_groups()?;
    for occurrence in store.due_jobs(now(), 100)? {
        if let Err(error) = store.enqueue_job(&occurrence)
            && error.code != "conflict"
        {
            return Err(error.into());
        }
    }
    for run in store.active_job_runs()? {
        if run.snapshot.definition.fans_out() && run.parent_run_id.is_none() {
            let nodes = if run.snapshot.definition.each_machine {
                run.snapshot.definition.machines.clone()
            } else {
                machines
                    .iter()
                    .filter(|m| !peer || m["node"] == ctx.node)
                    .filter_map(|m| m["node"].as_str().map(str::to_owned))
                    .collect::<Vec<_>>()
            };
            store.expand_job_machines(&run.id, &nodes)?;
        }
    }
    let mut occupied = std::collections::HashMap::<String, i64>::new();
    for run in store.active_job_runs()? {
        if run.snapshot.definition.execution.is_some()
            && let Some(worker) = run.worker_id
        {
            *occupied.entry(worker).or_default() += 1;
        }
    }
    for run in store.active_job_runs()? {
        if run.snapshot.definition.fans_out() && run.parent_run_id.is_none() {
            continue;
        }
        if let Some((node, generation, revoking)) = store.job_owner(&run.id)? {
            if !revoking
                && run.started_at.is_none()
                && let Some(machine) = machines.iter().find(|m| m["node"] == node && connected(m))
                && !run.worker_id.as_deref().map_or_else(
                    || machine_script(machine, &run) || machine_watch(machine, &run),
                    |worker| eligible_workers(machine, &run).any(|id| id == worker),
                )
            {
                store.revoke_job(&run.id, &node, generation)?;
            }
            continue;
        }
        let worker_fits = |m: &Value, id: &str| {
            if run.snapshot.definition.execution.is_none() {
                return true;
            }
            let Some(w) = m["jobs"]["workers"]
                .as_array()
                .and_then(|ws| ws.iter().find(|w| w["id"] == id))
            else {
                return false;
            };
            w["capacity"].as_i64().unwrap_or(0)
                > w["issue_active"].as_i64().unwrap_or(0) + occupied.get(id).copied().unwrap_or(0)
        };
        // Scheduled definitions replicate and execute locally on each peer.
        // Commands and file arrivals have one submitting owner and may use its fleet.
        let eligible = |m: &Value| {
            (!peer
                || run.arrival.is_some()
                || run.snapshot.definition.execution.is_some()
                || run.watch.is_some()
                || m["node"] == ctx.node)
                && connected(m)
                && (run.arrival.is_none() || m["jobs"]["directory_jobs"] == true)
                && (machine_watch(m, &run)
                    || machine_script(m, &run)
                    || eligible_workers(m, &run).any(|id| worker_fits(m, id)))
        };
        let targets = &run.snapshot.definition.machines;
        let machine = if let Some(node) = &run.target_machine {
            machines.iter().find(|m| m["node"] == *node && eligible(*m))
        } else if targets.is_empty() {
            machines.iter().find(|m| eligible(*m))
        } else {
            targets
                .iter()
                .find_map(|node| machines.iter().find(|m| m["node"] == *node && eligible(*m)))
        };
        if let Some(machine) = machine {
            let worker = if machine_watch(machine, &run) || machine_script(machine, &run) {
                None
            } else {
                eligible_workers(machine, &run).find(|id| worker_fits(machine, id))
            };
            let assigned = store.assign_job(
                &run.id,
                machine["node"]
                    .as_str()
                    .ok_or_else(|| replica::invalid("Missing worker machine"))?,
                worker,
            )?;
            if assigned
                && run.snapshot.definition.execution.is_some()
                && let Some(worker) = worker
            {
                *occupied.entry(worker.to_owned()).or_default() += 1;
            }
        } else {
            let reason = if let Some(batch) = &run.watch {
                format!(
                    "Waiting for machine {} with watch jobs and the {} harness. Update Hey Boss there if needed.",
                    batch.machine, run.snapshot.definition.harness
                )
            } else if run.snapshot.definition.executable.is_some()
                && run.snapshot.definition.execution.is_none()
            {
                let placement = run
                    .target_machine
                    .clone()
                    .unwrap_or_else(|| targets.join(" → "));
                if placement.is_empty() {
                    "Waiting for a connected machine with this project checkout.".to_owned()
                } else {
                    format!(
                        "Waiting for this project checkout on the selected machines ({placement})."
                    )
                }
            } else if let Some(node) = &run.target_machine {
                format!(
                    "Waiting for an eligible worker on machine {node}. This execution cannot move to another machine."
                )
            } else if targets.is_empty() {
                "Waiting for a running worker with this project checkout and the selected harness. Job runs do not use task slots.".to_owned()
            } else {
                format!(
                    "Waiting for an eligible worker on the selected machines ({}). No other machines will be used.",
                    targets.join(" → ")
                )
            };
            store.unavailable_job(&run.id, &reason)?;
        }
    }
    store.reconcile_job_groups()?;
    for dispatch in store.job_dispatches(&ctx.node)? {
        let markdown = store.job_instructions(&dispatch.run.snapshot)?;
        receive(ctx, &dispatch, &markdown)?;
    }
    Ok(())
}

fn connected(machine: &Value) -> bool {
    machine["state"] == "connected"
        && super::context::now() - machine["heartbeat"].as_f64().unwrap_or(0.0) < 15.0
        && machine["jobs"]["available"] == true
}
fn machine_watch(machine: &Value, run: &crate::jobs::Run) -> bool {
    run.watch
        .as_ref()
        .is_some_and(|batch| machine["node"] == batch.machine)
        && machine["jobs"]["watch_jobs"] == true
        && machine["jobs"]["runtimes"][&run.snapshot.definition.harness]["available"] == true
}
fn machine_script(machine: &Value, run: &crate::jobs::Run) -> bool {
    run.snapshot.definition.executable.is_some()
        && run.snapshot.definition.execution.is_none()
        && machine["jobs"]["script_projects"]
            .as_array()
            .is_some_and(|p| p.iter().any(|id| id == &run.snapshot.project_id))
}
fn eligible_workers<'a>(
    machine: &'a Value,
    run: &'a crate::jobs::Run,
) -> impl Iterator<Item = &'a str> {
    machine["jobs"]["workers"]
        .as_array()
        .into_iter()
        .flatten()
        .filter(move |w| {
            run.watch.is_none()
                && (run.arrival.is_none() || w["directory_jobs"] == true)
                && (run.snapshot.definition.harness != "hey-boss"
                    || w["readiness"]["hey_boss_job"] == true)
                && run
                    .snapshot
                    .definition
                    .execution
                    .as_ref()
                    .is_none_or(|spec| {
                        w["exec_v1"] == true
                            && spec
                                .harness
                                .as_ref()
                                .is_none_or(|h| w["readiness"]["harnesses"][h]["ready"] == true)
                    })
                && (if run.snapshot.definition.executable.is_some() {
                    w["scripts"] == true
                } else {
                    machine["jobs"]["runtimes"][&run.snapshot.definition.harness]["available"]
                        == true
                })
                && w["projects"]
                    .as_array()
                    .is_some_and(|p| p.iter().any(|p| p == &run.snapshot.project_id))
        })
        .filter_map(|w| w["id"].as_str())
}
fn job_workspace(config: &crate::issues::worker::ProjectConfig, run: &str) -> Result<PathBuf> {
    let checkout = PathBuf::from(&config.cwd);
    if !config.worktree_enabled {
        return Ok(checkout);
    }
    crate::jobs::validate_id(run)?;
    let name = format!("job-{run}");
    let path = checkout
        .parent()
        .ok_or_else(|| replica::invalid("Checkout has no parent directory"))?
        .join(&name);
    let output = std::process::Command::new("git")
        .current_dir(&checkout)
        .args(["worktree", "add", "-b", &name])
        .arg(&path)
        .arg("HEAD")
        .output()?;
    if !output.status.success() {
        return Err(replica::invalid(&format!(
            "Could not prepare job worktree: {}",
            String::from_utf8_lossy(&output.stderr).trim()
        )));
    }
    Ok(path)
}

#[path = "job_command.rs"]
mod command;

#[path = "job_hey_boss.rs"]
mod hey_boss_agent;

#[path = "job_script.rs"]
mod script;

#[cfg(test)]
#[path = "jobs_tests.rs"]
mod tests;
