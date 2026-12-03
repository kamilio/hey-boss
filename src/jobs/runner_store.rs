//! Supervisor-only ownership and task lifecycle. No process I/O inside transactions.
use super::*;
use crate::jobs::execution::{Dispatch, Report};

pub(super) fn migrate(db: &Connection) -> Result<()> {
    if db.query_row(
        "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE name='job_task_marker_immutable') AND EXISTS(SELECT 1 FROM sqlite_master WHERE name='local_job_threads')",
        [],
        |r| r.get::<_, bool>(0),
    )? {
        return Ok(());
    }
    let tx = crate::database::Transaction::new_unchecked(db, TransactionBehavior::Immediate)?;
    tx.execute_batch("CREATE TABLE IF NOT EXISTS scheduled_job_owners(
        run_id TEXT PRIMARY KEY REFERENCES scheduled_job_runs(id),node TEXT,generation INTEGER NOT NULL,
        revoking INTEGER NOT NULL DEFAULT 0,stop_requested INTEGER NOT NULL DEFAULT 0);
        CREATE TABLE IF NOT EXISTS local_job_executions(run_id TEXT PRIMARY KEY,generation INTEGER NOT NULL,dispatch TEXT NOT NULL,report TEXT NOT NULL,
        owner_pid INTEGER,owner_start TEXT,pid INTEGER,process_start TEXT,submitted INTEGER NOT NULL DEFAULT 0,acknowledged INTEGER NOT NULL DEFAULT 0);
        CREATE TABLE IF NOT EXISTS local_job_threads(project_id TEXT NOT NULL,job_id TEXT NOT NULL,run_id TEXT NOT NULL,session TEXT NOT NULL,PRIMARY KEY(project_id,job_id));
        CREATE INDEX IF NOT EXISTS local_jobs_active ON local_job_executions(run_id) WHERE json_extract(report,'$.state') IN ('pending','running');
        CREATE INDEX IF NOT EXISTS local_jobs_unacknowledged ON local_job_executions(run_id) WHERE acknowledged=0;
        CREATE TRIGGER IF NOT EXISTS job_task_marker_immutable BEFORE UPDATE OF job_run_id ON issues
        WHEN OLD.job_run_id IS NOT NULL AND NEW.job_run_id IS NOT OLD.job_run_id
        BEGIN SELECT RAISE(ABORT,'Scheduled task execution ownership is immutable'); END;")?;
    tx.commit()?;
    Ok(())
}

fn progress(db: &Connection, run: &Run, state: &str, reason: Option<&str>, now: i64) -> Result<()> {
    if run.task_number.is_none() {
        return Ok(());
    }
    let actor = format!("job:{}", run.id);
    let metadata = json!({"id":actor,"kind":"job","machine":"scheduled-service","session_id":run.session_id,"host":"","cwd":"/","source":"scheduled-job"});
    db.execute("INSERT INTO agents(id,metadata,last_seen) VALUES(?1,?2,?3) ON CONFLICT(id) DO UPDATE SET metadata=excluded.metadata,last_seen=excluded.last_seen",params![actor,metadata.to_string(),now])?;
    let comment = format!(
        "Job {state}{}",
        reason.map(|r| format!(": {r}")).unwrap_or_default()
    );
    let comment: String = comment
        .chars()
        .map(|c| if c.is_control() { ' ' } else { c })
        .take(500)
        .collect();
    db.execute("INSERT INTO issue_status_updates(id,project_id,issue_number,author,level,comment,created_at) VALUES(lower(hex(randomblob(16))),?1,?2,?3,?4,?5,max(?6,coalesce((SELECT max(created_at)+1 FROM issue_status_updates WHERE project_id=?1 AND issue_number=?2),?6)))",params![run.snapshot.project_id,run.task_number,actor,match state {"succeeded"=>"green","failed"|"cancelled"=>"red",_=>"orange"},comment,now])?;
    Ok(())
}

impl Store {
    pub(crate) fn active_job_runs(&self) -> Result<Vec<Run>> {
        authority(&self.db)?;
        Ok(self.db.query_collect(&format!("SELECT {RUN_COLUMNS} FROM scheduled_job_runs r WHERE state IN('pending','running') AND (arrival IS NULL OR sequence=(SELECT min(sequence) FROM scheduled_job_runs q WHERE q.job_id=r.job_id AND q.arrival IS NOT NULL AND q.state IN('pending','running'))) ORDER BY sequence"),[],run_row)?)
    }
    /// A generation is never reassigned on timeout. Only an acknowledged revoke
    /// before submission can release its owner; submitted work completes once.
    pub(crate) fn assign_job(&self, id: &str, node: &str, worker: Option<&str>) -> Result<bool> {
        authority(&self.db)?;
        let tx =
            crate::database::Transaction::new_unchecked(&self.db, TransactionBehavior::Immediate)?;
        let changed = tx.execute("UPDATE scheduled_job_owners SET node=?2 WHERE run_id=?1 AND node IS NULL AND stop_requested=0 AND EXISTS(SELECT 1 FROM scheduled_job_runs r WHERE id=?1 AND state='pending' AND (arrival IS NULL OR NOT EXISTS(SELECT 1 FROM scheduled_job_runs busy JOIN scheduled_job_owners o ON o.run_id=busy.id WHERE busy.job_id=r.job_id AND busy.state IN ('pending','running') AND o.node IS NOT NULL)))",params![id,node])? == 1;
        if changed {
            tx.execute(
                "UPDATE scheduled_job_runs SET worker_id=?2,reason=NULL WHERE id=?1",
                params![id, worker],
            )?;
        }
        tx.commit()?;
        Ok(changed)
    }
    pub(crate) fn job_dispatches(&self, node: &str) -> Result<Vec<Dispatch>> {
        authority(&self.db)?;
        let owners=self.db.query_collect("SELECT o.run_id,o.generation,o.revoking FROM scheduled_job_owners o JOIN scheduled_job_runs r ON r.id=o.run_id WHERE o.node=?1 AND r.state IN('pending','running') ORDER BY r.sequence",[node],|r|Ok::<_,rusqlite::Error>((r.get::<_,String>(0)?,r.get::<_,i64>(1)?,r.get::<_,bool>(2)?)))?;
        owners
            .into_iter()
            .map(|(id, generation, revoke)| {
                Ok(Dispatch {
                    run: get_run(&self.db, &id)?,
                    node: node.into(),
                    generation,
                    revoke,
                })
            })
            .collect()
    }
    pub(crate) fn job_owner(&self, id: &str) -> Result<Option<(String, i64, bool)>> {
        Ok(self.db.query_row("SELECT node,generation,revoking FROM scheduled_job_owners WHERE run_id=?1 AND node IS NOT NULL",[id],|r|Ok((r.get(0)?,r.get(1)?,r.get(2)?))).optional()?)
    }
    pub(crate) fn revoke_job(&self, id: &str, node: &str, generation: i64) -> Result<()> {
        authority(&self.db)?;
        self.db.execute("UPDATE scheduled_job_owners SET revoking=1 WHERE run_id=?1 AND node=?2 AND generation=?3",params![id,node,generation])?;
        Ok(())
    }
    pub(crate) fn unavailable_job(&self, id: &str, reason: &str) -> Result<()> {
        let tx =
            crate::database::Transaction::new_unchecked(&self.db, TransactionBehavior::Immediate)?;
        let run = get_run(&tx, id)?;
        if run.state == "pending" && run.reason.as_deref() != Some(reason) {
            tx.execute(
                "UPDATE scheduled_job_runs SET reason=?2 WHERE id=?1",
                params![id, reason],
            )?;
            progress(
                &tx,
                &run,
                "pending",
                Some(reason),
                super::super::super::worker::now(),
            )?;
        }
        tx.commit()?;
        Ok(())
    }
    pub(super) fn stop_scheduled_job(
        &self,
        project: &str,
        job: &str,
        id: &str,
        now: i64,
    ) -> Result<()> {
        let tx =
            crate::database::Transaction::new_unchecked(&self.db, TransactionBehavior::Immediate)?;
        let run = get_run(&tx, id)?;
        if run.snapshot.project_id != project || run.snapshot.job_id != job {
            return Err(Error::new("not_found", "Run does not belong to this job"));
        }
        let runs = tx.query_collect(
            &format!(
                "SELECT {RUN_COLUMNS} FROM scheduled_job_runs WHERE id=?1 OR parent_run_id=?1"
            ),
            [id],
            run_row,
        )?;
        for run in runs {
            let id = &run.id;
            if matches!(run.state.as_str(), "pending" | "running") {
                tx.execute(
                    "UPDATE scheduled_job_owners SET revoking=1,stop_requested=1 WHERE run_id=?1",
                    [id],
                )?;
                let assigned: bool = tx.query_row(
                    "SELECT node IS NOT NULL FROM scheduled_job_owners WHERE run_id=?1",
                    [id],
                    |r| r.get(0),
                )?;
                let group: bool = tx.query_row(
                    "SELECT EXISTS(SELECT 1 FROM scheduled_job_runs WHERE parent_run_id=?1)",
                    [id],
                    |r| r.get(0),
                )?;
                if !assigned && !group {
                    complete(&tx, &run, "cancelled", Some("Stopped before dispatch"), now)?;
                }
            }
        }
        tx.commit()?;
        self.reconcile_job_groups()?;
        Ok(())
    }
    pub(crate) fn accept_job_report(&self, node: &str, report: &Report) -> Result<bool> {
        authority(&self.db)?;
        let tx =
            crate::database::Transaction::new_unchecked(&self.db, TransactionBehavior::Immediate)?;
        let owner:Option<(bool,bool)>=tx.query_row("SELECT revoking,stop_requested FROM scheduled_job_owners WHERE run_id=?1 AND node=?2 AND generation=?3",params![report.run_id,node,report.generation],|r|Ok((r.get(0)?,r.get(1)?))).optional()?;
        let Some((revoking, stop_requested)) = owner else {
            return Ok(false);
        };
        let mut run = get_run(&tx, &report.run_id)?;
        if !matches!(run.state.as_str(), "pending" | "running") {
            return Ok(true);
        };
        if report.state == "pending" {
            if run.reason != report.reason && report.reason.is_some() {
                tx.execute(
                    "UPDATE scheduled_job_runs SET reason=?2 WHERE id=?1",
                    params![run.id, report.reason],
                )?;
                progress(
                    &tx,
                    &run,
                    "pending",
                    report.reason.as_deref(),
                    super::super::super::worker::now(),
                )?;
            }
            tx.commit()?;
            return Ok(true);
        };
        if !matches!(
            report.state.as_str(),
            "running" | "succeeded" | "failed" | "cancelled" | "released" | "skipped"
        ) {
            return Err(Error::invalid("Invalid execution report"));
        };
        if report.state == "skipped"
            && (run.snapshot.definition.condition.is_none()
                || report.started_at.is_some()
                || report.session_id.is_some()
                || run.state != "pending")
        {
            return Err(Error::invalid("Only an unstarted conditional job can skip"));
        }
        if run.session_id.is_some() && run.session_id != report.session_id {
            return Err(Error::conflict("Job session cannot change"));
        };
        if report.state == "released"
            && (!revoking
                || report.started_at.is_some()
                || report.session_id.is_some()
                || run.started_at.is_some())
        {
            return Err(Error::conflict(
                "Only a revoked, unsubmitted job may release ownership",
            ));
        };
        if (report.state == "running" || report.state == "succeeded")
            && (report.started_at.is_none()
                || (run.snapshot.definition.executable.is_none()
                    && report.session_id.as_deref().is_none_or(str::is_empty)))
        {
            return Err(Error::invalid(
                "Running job requires its exact session and start timestamp",
            ));
        };
        if report.started_at.is_some_and(|at| at < run.created_at)
            || report
                .finished_at
                .is_some_and(|at| at < report.started_at.unwrap_or(run.created_at))
        {
            return Err(Error::invalid("Invalid execution timestamps"));
        };
        if report.state != "running" && report.finished_at.is_none() {
            return Err(Error::invalid("Terminal report requires a stop timestamp"));
        };
        if report.state == "released" && !stop_requested {
            tx.execute("UPDATE scheduled_job_owners SET node=NULL,generation=generation+1,revoking=0 WHERE run_id=?1",[&report.run_id])?;
        } else {
            if run.started_at.is_none()
                && let Some(started_at) = report.started_at
            {
                tx.execute("UPDATE scheduled_job_runs SET state='running',machine=?2,session_id=?3,started_at=?4,reason=NULL WHERE id=?1",params![run.id,node,report.session_id,report.started_at])?;
                if run.task_number.is_some() {
                    tx.execute("INSERT OR IGNORE INTO issue_agent_launches(run_id,project_id,issue_number,launched_at) VALUES(?1,?2,?3,?4)",params![run.id,run.snapshot.project_id,run.task_number,report.started_at])?;
                }
                if let Some(session) = &report.session_id {
                    // Use the exact harness session for task ownership; the job marker
                    // remains authoritative even if a user later clears the assignee.
                    let actor = format!("{}:{}", run.snapshot.definition.harness, session);
                    tx.execute("INSERT INTO agents(id,metadata,last_seen) VALUES(?1,?2,?3) ON CONFLICT(id) DO NOTHING",params![actor,json!({"id":actor,"kind":run.snapshot.definition.harness,"session_id":report.session_id,"machine":node,"host":"","cwd":report.cwd.as_deref().unwrap_or("/"),"source":"scheduled-job","model":run.snapshot.definition.model}).to_string(),report.started_at])?;
                    tx.execute("UPDATE issues SET assignee=?3,version=version+1,updated_at=?4 WHERE project_id=?1 AND number=?2",params![run.snapshot.project_id,run.task_number,actor,report.started_at])?;
                }
                run = get_run(&tx, &run.id)?;
                crate::event_log::producers::job(&tx, &run)?;
                progress(&tx, &run, "running", None, started_at)?;
            }
            if let Some(log) = &report.log {
                if run.snapshot.definition.executable.is_none()
                    && run.snapshot.definition.harness != "hey-boss"
                    && run.watch.is_none()
                {
                    return Err(Error::invalid("Unexpected job log"));
                }
                tx.execute("INSERT INTO scheduled_job_logs(run_id,offset,output,next_offset) VALUES(?1,?2,?3,?4) ON CONFLICT(run_id,offset) DO UPDATE SET output=excluded.output,next_offset=excluded.next_offset WHERE length(excluded.output)>=length(scheduled_job_logs.output)",params![run.id,log.offset,log.output,log.next])?;
                if log.next.is_some() {
                    tx.commit()?;
                    return Ok(true);
                }
            }
            if report.state == "skipped" {
                tx.execute(
                    "UPDATE scheduled_job_runs SET machine=?2 WHERE id=?1",
                    params![run.id, node],
                )?;
            }
            if report.state != "running" {
                let state = if stop_requested {
                    "cancelled"
                } else {
                    report.state.as_str()
                };
                if let Some(result) = &report.result {
                    tx.execute("INSERT INTO scheduled_exec_results(run_id,result) VALUES(?1,?2) ON CONFLICT(run_id) DO UPDATE SET result=excluded.result", params![run.id,serde_json::to_string(result)?])?;
                }
                complete(
                    &tx,
                    &run,
                    state,
                    report.reason.as_deref(),
                    report.finished_at.unwrap(),
                )?;
            } else if report.reason != run.reason {
                tx.execute(
                    "UPDATE scheduled_job_runs SET reason=?2 WHERE id=?1",
                    params![run.id, report.reason],
                )?;
            }
        }
        tx.commit()?;
        Ok(true)
    }
}
fn complete(db: &Connection, run: &Run, state: &str, reason: Option<&str>, now: i64) -> Result<()> {
    db.execute(
        "UPDATE scheduled_job_runs SET state=?2,reason=?3,finished_at=?4 WHERE id=?1",
        params![run.id, state, reason, now],
    )?;
    crate::event_log::producers::job(db, &get_run(db, &run.id)?)?;
    if run.task_number.is_none() {
        return Ok(());
    }
    db.execute("UPDATE issues SET state=?3,closed_at=?4,closed_by=?5,assignee=NULL,version=version+1,updated_at=?6 WHERE project_id=?1 AND number=?2",params![run.snapshot.project_id,run.task_number,if state=="succeeded"{"closed"}else{"open"},(state=="succeeded").then_some(now),(state=="succeeded").then(||format!("job:{}",run.id)),now])?;
    progress(db, run, state, reason, now)?;
    let actor = format!("job:{}", run.id);
    event(
        db,
        &run.snapshot.project_id,
        run.task_number.unwrap(),
        &actor,
        if state == "succeeded" {
            "closed"
        } else {
            "job_finished"
        },
        now,
        &json!({"job_id":run.snapshot.job_id,"job_run_id":run.id,"state":state,"reason":reason,"session_id":run.session_id}),
    )?;
    super::super::super::blockers::reconcile(db, &run.snapshot.project_id, Some(&actor), now)?;
    Ok(())
}

impl Store {
    /// Freeze the fleet once per occurrence. The transaction publishes every
    /// child together; retries and supervisor restarts cannot duplicate targets.
    pub(crate) fn expand_job_machines(&self, id: &str, nodes: &[String]) -> Result<()> {
        authority(&self.db)?;
        let tx =
            crate::database::Transaction::new_unchecked(&self.db, TransactionBehavior::Immediate)?;
        let run = get_run(&tx, id)?;
        if run.parent_run_id.is_some()
            || !run.snapshot.definition.fans_out()
            || run.state != "pending"
        {
            return Ok(());
        }
        let expanded: bool = tx.query_row(
            "SELECT EXISTS(SELECT 1 FROM scheduled_job_runs WHERE parent_run_id=?1)",
            [id],
            |r| r.get(0),
        )?;
        if expanded || nodes.is_empty() {
            return Ok(());
        }
        let stopped: bool = tx.query_row(
            "SELECT stop_requested FROM scheduled_job_owners WHERE run_id=?1",
            [id],
            |r| r.get(0),
        )?;
        if stopped {
            return Ok(());
        }
        for node in nodes {
            identifier(node, "machine node ID", 128)?;
            let child = super::super::super::worker::random_id()?;
            let inserted = tx.execute("INSERT OR IGNORE INTO scheduled_job_runs(id,job_id,job_revision,project_id,scheduled_at,trigger,request_key,state,created_at,snapshot,parent_run_id,target_machine) SELECT ?2,job_id,job_revision,project_id,scheduled_at,trigger,request_key,'pending',created_at,snapshot,id,?3 FROM scheduled_job_runs WHERE id=?1",params![id,child,node])?;
            tx.execute("INSERT OR IGNORE INTO scheduled_job_owners(run_id,generation) SELECT id,1 FROM scheduled_job_runs WHERE id=?1",[&child])?;
            if inserted > 0 {
                crate::event_log::producers::job(&tx, &get_run(&tx, &child)?)?;
            }
        }
        tx.commit()?;
        Ok(())
    }
    pub(crate) fn reconcile_job_groups(&self) -> Result<()> {
        authority(&self.db)?;
        let tx =
            crate::database::Transaction::new_unchecked(&self.db, TransactionBehavior::Immediate)?;
        let roots=tx.query_collect("SELECT id FROM scheduled_job_runs WHERE parent_run_id IS NULL AND state IN('pending','running') AND (json_extract(snapshot,'$.definition.all_machines')=1 OR json_extract(snapshot,'$.definition.each_machine')=1)",[],|r|r.get::<_,String>(0))?;
        for id in roots {
            let previous = get_run(&tx, &id)?;
            let children = tx.query_collect(
                &format!("SELECT {RUN_COLUMNS} FROM scheduled_job_runs WHERE parent_run_id=?1"),
                [&id],
                run_row,
            )?;
            if children.is_empty() {
                continue;
            }
            let done = children
                .iter()
                .filter(|r| !matches!(r.state.as_str(), "pending" | "running"))
                .count();
            let reason = format!("{} of {} machines finished", done, children.len());
            let started = children.iter().filter_map(|r| r.started_at).min();
            if done == children.len() {
                let stopped: bool = tx.query_row(
                    "SELECT stop_requested FROM scheduled_job_owners WHERE run_id=?1",
                    [&id],
                    |r| r.get(0),
                )?;
                let state = if stopped {
                    "cancelled"
                } else if children.iter().any(|r| r.state == "failed") {
                    "failed"
                } else if children.iter().any(|r| r.state == "cancelled") {
                    "cancelled"
                } else if children.iter().all(|r| r.state == "skipped") {
                    "skipped"
                } else {
                    "succeeded"
                };
                let finished = children.iter().filter_map(|r| r.finished_at).max().unwrap();
                tx.execute("UPDATE scheduled_job_runs SET state=?2,reason=?3,started_at=?4,finished_at=?5 WHERE id=?1",params![id,state,reason,started,finished])?;
            } else {
                tx.execute("UPDATE scheduled_job_runs SET state=?2,reason=?3,started_at=?4 WHERE id=?1 AND (state<>?2 OR reason IS NOT ?3 OR started_at IS NOT ?4)",params![id,if started.is_some(){"running"}else{"pending"},reason,started])?;
            }
            let current = get_run(&tx, &id)?;
            if previous.state != current.state {
                crate::event_log::producers::job(&tx, &current)?;
            }
        }
        tx.commit()?;
        Ok(())
    }
}
