//! Authoritative definitions, durable receipts and runner transaction boundaries.
use super::*;
use crate::jobs::{
    Occurrence, Operation as JobOperation, Run, Snapshot, files, schedule::Schedule,
};
use std::path::PathBuf;
#[path = "calendar_store.rs"]
mod calendar;
#[path = "runner_store.rs"]
mod runner;

const SCHEMA:&str="
CREATE TABLE IF NOT EXISTS scheduled_jobs(
 id TEXT PRIMARY KEY,project_id TEXT NOT NULL REFERENCES projects(id),revision INTEGER NOT NULL CHECK(revision>0),
 enabled INTEGER NOT NULL CHECK(enabled IN(0,1)),deleted_at INTEGER,schedule_from INTEGER NOT NULL,next_at INTEGER,
 snapshot TEXT NOT NULL CHECK(json_valid(snapshot)),created_at INTEGER NOT NULL,updated_at INTEGER NOT NULL,
 CHECK((enabled=1 AND deleted_at IS NULL AND next_at IS NOT NULL) OR (enabled=0 AND next_at IS NULL)));
CREATE INDEX IF NOT EXISTS scheduled_jobs_due ON scheduled_jobs(next_at,id) WHERE enabled=1 AND deleted_at IS NULL;
CREATE INDEX IF NOT EXISTS scheduled_jobs_project ON scheduled_jobs(project_id,id);
CREATE TABLE IF NOT EXISTS scheduled_job_revisions(
 job_id TEXT NOT NULL REFERENCES scheduled_jobs(id),revision INTEGER NOT NULL,snapshot TEXT NOT NULL CHECK(json_valid(snapshot)),created_at INTEGER NOT NULL,
 PRIMARY KEY(job_id,revision));
CREATE TABLE IF NOT EXISTS scheduled_job_runs(
 sequence INTEGER PRIMARY KEY AUTOINCREMENT,id TEXT NOT NULL UNIQUE,job_id TEXT NOT NULL,job_revision INTEGER NOT NULL,
 project_id TEXT NOT NULL,scheduled_at INTEGER NOT NULL,trigger TEXT NOT NULL CHECK(trigger IN('scheduled','manual')),request_key TEXT,
 state TEXT NOT NULL CHECK(state IN('pending','running','skipped','succeeded','failed','cancelled')),reason TEXT,
 task_number INTEGER,machine TEXT,session_id TEXT,created_at INTEGER NOT NULL,started_at INTEGER,finished_at INTEGER,worker_id TEXT,
 snapshot TEXT NOT NULL CHECK(json_valid(snapshot)),
 FOREIGN KEY(job_id,job_revision) REFERENCES scheduled_job_revisions(job_id,revision),
 FOREIGN KEY(project_id,task_number) REFERENCES issues(project_id,number),
 CHECK((trigger='scheduled' AND request_key IS NULL) OR (trigger='manual' AND request_key IS NOT NULL)),
 CHECK(state<>'skipped' OR (task_number IS NULL AND finished_at IS NOT NULL)));
CREATE UNIQUE INDEX IF NOT EXISTS scheduled_job_occurrence ON scheduled_job_runs(job_id,scheduled_at) WHERE trigger='scheduled';
CREATE UNIQUE INDEX IF NOT EXISTS scheduled_job_manual ON scheduled_job_runs(job_id,request_key) WHERE trigger='manual';
CREATE UNIQUE INDEX IF NOT EXISTS scheduled_job_active ON scheduled_job_runs(job_id) WHERE state IN('pending','running');
CREATE INDEX IF NOT EXISTS scheduled_job_history ON scheduled_job_runs(job_id,sequence DESC);
CREATE TABLE IF NOT EXISTS scheduled_job_requests(project_id TEXT NOT NULL,actor TEXT NOT NULL,request_id TEXT NOT NULL,fingerprint TEXT NOT NULL,response TEXT NOT NULL,
 PRIMARY KEY(project_id,actor,request_id));
CREATE TABLE IF NOT EXISTS scheduled_job_revision_copies(job_id TEXT NOT NULL,revision INTEGER NOT NULL,snapshot TEXT NOT NULL,PRIMARY KEY(job_id,revision));
CREATE TABLE IF NOT EXISTS scheduled_job_run_copies(id TEXT PRIMARY KEY,job_id TEXT NOT NULL,revision INTEGER NOT NULL,
 FOREIGN KEY(job_id,revision) REFERENCES scheduled_job_revision_copies(job_id,revision));
";
pub(super) fn migrate(db: &Connection) -> Result<()> {
    if !db.query_row("SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type='table' AND name='scheduled_job_run_copies')",[],|r|r.get::<_,bool>(0))? {
        let tx=crate::database::Transaction::new_unchecked(db,TransactionBehavior::Immediate)?;
        tx.execute_batch(SCHEMA)?; tx.commit()?;
    }
    migrate_worker_runs(db)?;
    migrate_fanout(db)?;
    if !db.query_row(
        "SELECT EXISTS(SELECT 1 FROM pragma_table_info('scheduled_job_runs') WHERE name='arrival')",
        [],
        |r| r.get::<_, bool>(0),
    )? {
        let tx = crate::database::Transaction::new_unchecked(db, TransactionBehavior::Immediate)?;
        tx.execute_batch("ALTER TABLE scheduled_job_runs ADD COLUMN arrival TEXT;
            DROP INDEX scheduled_job_active;
            CREATE UNIQUE INDEX scheduled_job_active ON scheduled_job_runs(job_id) WHERE state IN ('pending','running') AND parent_run_id IS NULL AND arrival IS NULL;
            CREATE INDEX directory_jobs_queue ON scheduled_job_runs(job_id,sequence) WHERE arrival IS NOT NULL AND state IN ('pending','running');
            CREATE INDEX directory_jobs_enabled ON scheduled_jobs(id) WHERE enabled=1 AND json_extract(snapshot,'$.definition.directory') IS NOT NULL;
            CREATE TABLE directory_job_status(job_id TEXT PRIMARY KEY,revision INTEGER NOT NULL,error TEXT);
            CREATE TABLE directory_job_seen(job_id TEXT PRIMARY KEY,revision INTEGER NOT NULL,files TEXT NOT NULL,generation INTEGER NOT NULL);")?;
        tx.commit()?;
    }
    if !db.query_row(
        "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE name='scheduled_job_definitions')",
        [],
        |r| r.get::<_, bool>(0),
    )? {
        db.execute_batch("CREATE INDEX IF NOT EXISTS scheduled_job_definitions ON scheduled_jobs(project_id,id) WHERE deleted_at IS NULL AND json_extract(snapshot,'$.definition.execution') IS NULL")?;
    }
    if !db.query_row("SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type='index' AND name='scheduled_job_calendar')",[],|r|r.get::<_,bool>(0))? {
        let tx=crate::database::Transaction::new_unchecked(db,TransactionBehavior::Immediate)?;
        tx.execute_batch("CREATE INDEX IF NOT EXISTS scheduled_job_calendar ON scheduled_job_runs(project_id,scheduled_at,id); CREATE INDEX IF NOT EXISTS scheduled_job_calendar_job ON scheduled_job_runs(project_id,job_id,scheduled_at,id);")?;
        tx.commit()?;
    }
    runner::migrate(db)?;
    if !db.query_row(
        "SELECT EXISTS(SELECT 1 FROM pragma_table_info('scheduled_job_runs') WHERE name='watch')",
        [],
        |r| r.get::<_, bool>(0),
    )? {
        db.execute_batch("ALTER TABLE scheduled_job_runs ADD COLUMN watch TEXT")?;
    }
    if !db.query_row(
        "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE name='local_job_workers')",
        [],
        |r| r.get::<_, bool>(0),
    )? {
        let tx = crate::database::Transaction::new_unchecked(db, TransactionBehavior::Immediate)?;
        tx.execute_batch("CREATE TABLE IF NOT EXISTS local_job_workers(worker_id TEXT PRIMARY KEY,owner_pid INTEGER NOT NULL,owner_start TEXT NOT NULL);
            CREATE INDEX IF NOT EXISTS local_jobs_worker_active ON local_job_executions(json_extract(dispatch,'$.run.worker_id')) WHERE json_extract(report,'$.state') IN ('pending','running');")?;
        tx.commit()?;
    }
    if !db.query_row(
        "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE name='scheduled_job_logs')",
        [],
        |r| r.get::<_, bool>(0),
    )? {
        let tx = crate::database::Transaction::new_unchecked(db, TransactionBehavior::Immediate)?;
        if !tx.query_row("SELECT EXISTS(SELECT 1 FROM pragma_table_info('local_job_workers') WHERE name='scripts')",[],|r|r.get::<_,bool>(0))? {
            tx.execute_batch("ALTER TABLE local_job_workers ADD COLUMN scripts INTEGER NOT NULL DEFAULT 0;")?;
        }
        tx.execute_batch("CREATE TABLE IF NOT EXISTS scheduled_job_logs(run_id TEXT NOT NULL,offset INTEGER NOT NULL,output TEXT NOT NULL,next_offset INTEGER,PRIMARY KEY(run_id,offset));")?;
        tx.commit()?;
    }
    if !db.query_row(
        "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE name='scheduled_exec_results')",
        [],
        |r| r.get::<_, bool>(0),
    )? {
        db.execute_batch("CREATE TABLE IF NOT EXISTS scheduled_exec_results(run_id TEXT PRIMARY KEY, result TEXT NOT NULL);")?;
    }
    if !db.query_row("SELECT EXISTS(SELECT 1 FROM pragma_table_info('local_job_workers') WHERE name='readiness')", [], |r|r.get::<_,bool>(0))? {
        db.execute_batch("ALTER TABLE local_job_workers ADD COLUMN readiness TEXT;")?;
    }
    if !db.query_row("SELECT EXISTS(SELECT 1 FROM pragma_table_info('local_job_workers') WHERE name='directory_jobs')", [], |r|r.get::<_,bool>(0))? {
        db.execute_batch("ALTER TABLE local_job_workers ADD COLUMN directory_jobs INTEGER NOT NULL DEFAULT 0")?;
    }
    Ok(())
}

fn migrate_worker_runs(db: &Connection) -> Result<()> {
    if db.query_row("SELECT EXISTS(SELECT 1 FROM pragma_table_info('scheduled_job_runs') WHERE name='worker_id')", [], |r| r.get::<_, bool>(0))? {
        return Ok(());
    }
    let tx = crate::database::Transaction::new_unchecked(db, TransactionBehavior::Immediate)?;
    let sequence: Option<i64> = tx
        .query_row(
            "SELECT seq FROM sqlite_sequence WHERE name='scheduled_job_runs'",
            [],
            |r| r.get(0),
        )
        .optional()?;
    // Owners are the only incoming foreign key. Preserve their fences while
    // replacing the old constraint that required every run to have an issue.
    let owners = tx.query_row(
        "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE name='scheduled_job_owners')",
        [],
        |r| r.get::<_, bool>(0),
    )?;
    if owners {
        tx.execute_batch("CREATE TEMP TABLE saved_job_owners AS SELECT * FROM scheduled_job_owners; DROP TABLE scheduled_job_owners;")?;
    }
    let start = SCHEMA
        .find("CREATE TABLE IF NOT EXISTS scheduled_job_runs(")
        .unwrap();
    let end = SCHEMA[start..].find("CREATE UNIQUE INDEX").unwrap() + start;
    tx.execute_batch(
        &SCHEMA[start..end].replace("scheduled_job_runs(", "scheduled_job_runs_new("),
    )?;
    tx.execute_batch("INSERT INTO scheduled_job_runs_new(sequence,id,job_id,job_revision,project_id,scheduled_at,trigger,request_key,state,reason,task_number,machine,session_id,created_at,started_at,finished_at,snapshot) SELECT sequence,id,job_id,job_revision,project_id,scheduled_at,trigger,request_key,state,reason,task_number,machine,session_id,created_at,started_at,finished_at,snapshot FROM scheduled_job_runs; DROP TABLE scheduled_job_runs; ALTER TABLE scheduled_job_runs_new RENAME TO scheduled_job_runs;")?;
    tx.execute_batch(SCHEMA)?;
    if let Some(sequence) = sequence {
        tx.execute("INSERT INTO sqlite_sequence(name,seq) SELECT 'scheduled_job_runs',?1 WHERE NOT EXISTS(SELECT 1 FROM sqlite_sequence WHERE name='scheduled_job_runs')", [sequence])?;
        tx.execute(
            "UPDATE sqlite_sequence SET seq=max(seq,?1) WHERE name='scheduled_job_runs'",
            [sequence],
        )?;
    }
    if owners {
        tx.execute_batch("CREATE TABLE scheduled_job_owners(run_id TEXT PRIMARY KEY REFERENCES scheduled_job_runs(id),node TEXT,generation INTEGER NOT NULL,revoking INTEGER NOT NULL DEFAULT 0,stop_requested INTEGER NOT NULL DEFAULT 0); INSERT INTO scheduled_job_owners SELECT * FROM saved_job_owners; DROP TABLE saved_job_owners;")?;
    }
    tx.commit()?;
    Ok(())
}
fn authority(db: &Connection) -> Result<()> {
    if db.query_row("SELECT role='agent' FROM fleet_meta WHERE id=1", [], |r| {
        r.get::<_, bool>(0)
    })? {
        return Err(Error::new(
            "fleet_unavailable",
            "Jobs require the authoritative supervisor; no replica write was made",
        ));
    }
    Ok(())
}
#[derive(Clone, serde::Serialize)]
struct Job {
    id: String,
    project_id: String,
    revision: i64,
    enabled: bool,
    deleted_at: Option<i64>,
    schedule_from: i64,
    next_at: Option<i64>,
    snapshot: Snapshot,
    created_at: i64,
    updated_at: i64,
}
const JOB_COLUMNS: &str = "id,project_id,revision,enabled,deleted_at,schedule_from,next_at,snapshot,created_at,updated_at";
fn snapshot_column(r: &crate::database::Row<'_>, index: usize) -> rusqlite::Result<Snapshot> {
    serde_json::from_str(&r.get::<_, String>(index)?).map_err(|e| {
        rusqlite::Error::FromSqlConversionFailure(index, rusqlite::types::Type::Text, Box::new(e))
    })
}
fn job_row(r: &crate::database::Row<'_>) -> rusqlite::Result<Job> {
    Ok(Job {
        id: r.get(0)?,
        project_id: r.get(1)?,
        revision: r.get(2)?,
        enabled: r.get(3)?,
        deleted_at: r.get(4)?,
        schedule_from: r.get(5)?,
        next_at: r.get::<_, Option<i64>>(6)?.filter(|v| *v != i64::MAX),
        snapshot: snapshot_column(r, 7)?,
        created_at: r.get(8)?,
        updated_at: r.get(9)?,
    })
}
fn get_job(db: &Connection, project: &str, id: &str) -> Result<Job> {
    db.query_row(
        &format!("SELECT {JOB_COLUMNS} FROM scheduled_jobs WHERE project_id=?1 AND id=?2"),
        params![project, id],
        job_row,
    )
    .optional()?
    .ok_or_else(|| Error::new("not_found", "Job not found in this project"))
}
const RUN_COLUMNS: &str = "sequence,id,snapshot,scheduled_at,trigger,request_key,state,reason,task_number,machine,session_id,created_at,started_at,finished_at,worker_id,parent_run_id,target_machine,arrival,watch";
fn run_row(r: &crate::database::Row<'_>) -> rusqlite::Result<Run> {
    Ok(Run {
        watch: r
            .get::<_, Option<String>>(18)?
            .map(|s| serde_json::from_str(&s))
            .transpose()
            .map_err(|e| {
                rusqlite::Error::FromSqlConversionFailure(
                    18,
                    rusqlite::types::Type::Text,
                    Box::new(e),
                )
            })?,
        arrival: r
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
        sequence: r.get(0)?,
        id: r.get(1)?,
        snapshot: snapshot_column(r, 2)?,
        scheduled_at: r.get(3)?,
        trigger: if r.get::<_, Option<String>>(17)?.is_some() {
            "file_created".into()
        } else {
            r.get(4)?
        },
        request_key: r.get(5)?,
        state: r.get(6)?,
        reason: r.get(7)?,
        task_number: r.get(8)?,
        worker_id: r.get(14)?,
        parent_run_id: r.get(15)?,
        target_machine: r.get(16)?,
        machine: r.get(9)?,
        session_id: r.get(10)?,
        created_at: r.get(11)?,
        started_at: r.get(12)?,
        finished_at: r.get(13)?,
    })
}
fn get_run(db: &Connection, id: &str) -> Result<Run> {
    db.query_row(
        &format!("SELECT {RUN_COLUMNS} FROM scheduled_job_runs WHERE id=?1"),
        [id],
        run_row,
    )
    .optional()?
    .ok_or_else(|| Error::new("not_found", "Job run not found"))
}
// Observation history includes every machine's attempt. Execution paths keep
// using scheduled_job_runs, so a received result cannot become runnable work.
fn history_table(db: &Connection) -> Result<&'static str> {
    Ok(
        if db.query_row("SELECT role='peer' FROM fleet_meta WHERE id=1", [], |r| {
            r.get::<_, bool>(0)
        })? {
            "distributed_job_runs"
        } else {
            "scheduled_job_runs"
        },
    )
}
fn observed_run(db: &Connection, id: &str) -> Result<Run> {
    db.query_row(
        &format!(
            "SELECT {RUN_COLUMNS} FROM {} WHERE id=?1",
            history_table(db)?
        ),
        [id],
        run_row,
    )
    .optional()?
    .ok_or_else(|| Error::new("not_found", "Job run not found"))
}
// A non-target peer can wait or skip locally without executing the job. Prefer
// execution evidence for that exact occurrence without hiding any history.
fn execution_for_observation(db: &Connection, last: &Run) -> Result<Option<Run>> {
    let definition = &last.snapshot.definition;
    if !matches!(last.state.as_str(), "pending" | "skipped")
        || last.machine.is_some()
        || last.started_at.is_some()
        || last.session_id.is_some()
        || definition.machines.is_empty()
        || definition.fans_out()
    {
        return Ok(None);
    }
    let origin: Option<String> = db.query_row(
        "SELECT origin FROM distributed_fields WHERE table_name='scheduled_job_runs' AND entity=?1 AND field='@row'",
        [json!({"id":last.id}).to_string()], |r| r.get(0),
    ).optional()?;
    let Some(origin) = origin else {
        return Ok(None);
    };
    // Baseline imports suffix the node ID with their capture identity.
    let node = origin.split(':').next().unwrap_or(&origin);
    if definition.machines.iter().any(|machine| machine == node) {
        return Ok(None);
    }
    // Materialize the occurrence first so SQLite uses distributed_job_calendar
    // instead of scanning the job's full history to satisfy sequence ordering.
    let candidates = db.query_collect(
        &format!("WITH occurrence AS MATERIALIZED (SELECT * FROM distributed_job_runs WHERE project_id=?1 AND scheduled_at=?2) SELECT {RUN_COLUMNS} FROM occurrence WHERE job_id=?3 AND parent_run_id IS NULL AND trigger=?4 AND request_key IS ?5 AND machine IS NOT NULL AND state IN ('running','succeeded','failed','cancelled','skipped') ORDER BY sequence DESC"),
        params![last.snapshot.project_id,last.scheduled_at,last.snapshot.job_id,last.trigger,last.request_key],
        run_row,
    )?;
    Ok(candidates.into_iter().find(|run| {
        run.snapshot == last.snapshot
            && run
                .machine
                .as_ref()
                .is_some_and(|machine| definition.machines.contains(machine))
    }))
}
// Indexed, bounded lookups keep controls truthful even when the latest
// occurrence was skipped while an older execution still owns the job.
fn job_summary(db: &Connection, job: Job) -> Result<Value> {
    let history = history_table(db)?;
    let mut last: Option<Run> = db
        .query_row(
            &format!(
                "SELECT {RUN_COLUMNS} FROM {history} WHERE job_id=?1 AND parent_run_id IS NULL ORDER BY sequence DESC LIMIT 1"
            ),
            [&job.id],
            run_row,
        )
        .optional()?;
    if history == "distributed_job_runs"
        && let Some(observation) = &last
        && let Some(execution) = execution_for_observation(db, observation)?
    {
        last = Some(execution);
    }
    let active: Option<Run> = db.query_row(
        &format!("SELECT {RUN_COLUMNS} FROM scheduled_job_runs WHERE job_id=?1 AND parent_run_id IS NULL AND state IN ('pending','running') ORDER BY sequence LIMIT 1"),
        [&job.id], run_row,
    ).optional()?;
    // A peer outside a pinned job's placement can report a pending run forever.
    // Use the target's last actual attempt for display, retaining local run controls.
    let target_run = if history == "distributed_job_runs"
        && job.snapshot.definition.machines.len() == 1
    {
        let target = &job.snapshot.definition.machines[0];
        db.query_row(&format!("SELECT {RUN_COLUMNS} FROM distributed_job_runs r
            WHERE project_id=?1 AND job_id=?2 AND parent_run_id IS NULL
            AND NOT (state='skipped' AND reason IS 'overlap')
            AND (machine=?3 OR (machine IS NULL AND EXISTS (
              SELECT 1 FROM distributed_fields f WHERE f.table_name='scheduled_job_runs' AND f.entity=json_object('id',r.id)
              AND f.field='@row' AND (f.origin=?3 OR substr(f.origin,1,length(?3)+1)=?3||':'))))
            ORDER BY scheduled_at DESC,id DESC LIMIT 1"), params![job.project_id,job.id,target],run_row).optional()?
    } else {
        None
    };
    let status = target_run.as_ref().or(active.as_ref()).or(last.as_ref());
    let observer = if job.enabled && job.snapshot.definition.directory.is_some() {
        db.query_row(
            "SELECT error FROM directory_job_status WHERE job_id=?1 AND revision=?2",
            params![job.id, job.revision],
            |r| r.get::<_, Option<String>>(0),
        )
        .optional()?
        .map(|error| json!({"error":error}))
    } else {
        None
    };
    let mut value = serde_json::to_value(job)?;
    if let Some(observer) = observer {
        value["observer"] = observer;
    }
    value["status"] = status.map(|r| json!({"state":r.state,"at":r.started_at.unwrap_or(r.created_at),"reason":r.reason,"finished_at":r.finished_at})).unwrap_or(Value::Null);
    value["last_run"] = serde_json::to_value(last)?;
    value["active_run"] = serde_json::to_value(active)?;
    Ok(value)
}
fn existing(db: &Connection, o: &Occurrence) -> Result<Option<Run>> {
    let sql = if o.request_key.is_some() {
        format!(
            "SELECT {RUN_COLUMNS} FROM scheduled_job_runs WHERE job_id=?1 AND request_key=?2 AND trigger='manual' AND parent_run_id IS NULL"
        )
    } else {
        format!(
            "SELECT {RUN_COLUMNS} FROM scheduled_job_runs WHERE job_id=?1 AND scheduled_at=?2 AND trigger='scheduled' AND parent_run_id IS NULL"
        )
    };
    if let Some(key) = &o.request_key {
        Ok(db
            .query_row(&sql, params![o.snapshot.job_id, key], run_row)
            .optional()?)
    } else {
        Ok(db
            .query_row(&sql, params![o.snapshot.job_id, o.scheduled_at], run_row)
            .optional()?)
    }
}
fn receipt(
    db: &Connection,
    project: &str,
    actor: &str,
    key: &str,
    fingerprint: &str,
) -> Result<Option<Value>> {
    let saved:Option<(String,String)>=db.query_row("SELECT fingerprint,response FROM scheduled_job_requests WHERE project_id=?1 AND actor=?2 AND request_id=?3",params![project,actor,key],|r|Ok((r.get(0)?,r.get(1)?))).optional()?;
    match saved {
        None => Ok(None),
        Some((old, response)) if old == fingerprint => Ok(Some(serde_json::from_str(&response)?)),
        Some(_) => Err(Error::conflict(
            "Request ID was already used with different job content",
        )),
    }
}
fn bundle(root: &Path, snapshot: &Snapshot) -> Result<Value> {
    if snapshot.definition.executable.is_some() {
        return Ok(Value::Null);
    }
    Ok(
        json!({"digest":snapshot.instruction_digest,"markdown":files::load(root,&snapshot.instruction_digest)?}),
    )
}
impl Store {
    pub(crate) fn cache_job_response(&self, response: &Value) -> Result<()> {
        if response.get("instructions").is_none() {
            return Ok(());
        }
        let snapshot: Snapshot = serde_json::from_value(
            response
                .get("snapshot")
                .unwrap_or(&response["run"]["snapshot"])
                .clone(),
        )?;
        if snapshot.definition.executable.is_none() {
            if response["instructions"]["digest"] != snapshot.instruction_digest {
                return Err(Error::invalid(
                    "Instruction transfer does not match its revision",
                ));
            }
            files::cache_response(&self.job_root()?, response)?;
        }
        let encoded = serde_json::to_string(&snapshot)?;
        let tx =
            crate::database::Transaction::new_unchecked(&self.db, TransactionBehavior::Immediate)?;
        tx.execute(
            "INSERT INTO scheduled_job_revision_copies VALUES(?1,?2,?3) ON CONFLICT DO NOTHING",
            params![snapshot.job_id, snapshot.revision, encoded],
        )?;
        let stored: String = tx.query_row(
            "SELECT snapshot FROM scheduled_job_revision_copies WHERE job_id=?1 AND revision=?2",
            params![snapshot.job_id, snapshot.revision],
            |r| r.get(0),
        )?;
        if stored != encoded {
            return Err(Error::conflict("An immutable cached revision changed"));
        }
        if let Some(id) = response["run"]["id"].as_str() {
            tx.execute(
                "INSERT INTO scheduled_job_run_copies VALUES(?1,?2,?3) ON CONFLICT DO NOTHING",
                params![id, snapshot.job_id, snapshot.revision],
            )?;
            let matches: bool = tx.query_row(
                "SELECT job_id=?2 AND revision=?3 FROM scheduled_job_run_copies WHERE id=?1",
                params![id, snapshot.job_id, snapshot.revision],
                |r| r.get(0),
            )?;
            if !matches {
                return Err(Error::conflict(
                    "A cached run changed its immutable revision",
                ));
            }
        }
        tx.commit()?;
        Ok(())
    }
    /// Offline execution prerequisite, populated by an authoritative run read.
    pub fn cached_job_run(&self, id: &str) -> Result<Snapshot> {
        let raw:String=self.db.query_row("SELECT c.snapshot FROM scheduled_job_run_copies r JOIN scheduled_job_revision_copies c ON c.job_id=r.job_id AND c.revision=r.revision WHERE r.id=?1",[id],|r|r.get(0)).optional()?.ok_or_else(||Error::new("not_found","Job run has not been synchronized to this machine"))?;
        let snapshot = serde_json::from_str(&raw)?;
        self.job_instructions(&snapshot)?;
        Ok(snapshot)
    }
    pub(crate) fn job_root(&self) -> Result<PathBuf> {
        Ok(Path::new(
            self.db
                .path()
                .ok_or_else(|| Error::invalid("Jobs require a persistent store"))?,
        )
        .with_extension("jobs"))
    }
    pub(super) fn execute_job_at(&mut self, request: &Request, now: i64) -> Result<Value> {
        validate(request)?;
        let Operation::Job { operation } = &request.operation else {
            return Err(Error::invalid("Expected job operation"));
        };
        operation.validate()?;
        authority(&self.db)?;
        let project = request_project(&self.db, request)?;
        let root = self.job_root()?;
        match operation {
            JobOperation::WatchRun { id, batch } => {
                let key = request
                    .request_id
                    .as_deref()
                    .ok_or_else(|| Error::invalid("Watch submission requires request_id"))?;
                let mut occurrence = self.manual_job(&project.id, id, key, now)?;
                if !occurrence.snapshot.definition.on_demand {
                    return Err(Error::invalid("Use an on-demand job with job watch"));
                }
                occurrence.watch = Some(batch.clone());
                let run = self.enqueue_job(&occurrence)?;
                return Ok(with_project(json!({"run":run}), &project));
            }
            JobOperation::FilePut { blob, offset, data } => {
                return Ok(with_project(
                    crate::jobs::command::put(&root, &project.id, blob, *offset, data)?,
                    &project,
                ));
            }
            JobOperation::FileGet { blob, offset } => {
                return Ok(with_project(
                    crate::jobs::command::get(&root, &project.id, blob, *offset)?,
                    &project,
                ));
            }
            JobOperation::Submit {
                id,
                machine,
                execution,
            } => {
                let key = request
                    .request_id
                    .as_deref()
                    .ok_or_else(|| Error::invalid("Submission requires request_id"))?;
                if let Some(blob) = &execution.input {
                    let path = crate::jobs::command::blob_path(&root, &project.id, blob)?;
                    if !path.is_file() || std::fs::metadata(path)?.len() != blob.size {
                        return Err(Error::invalid(
                            "Upload the complete input before submission",
                        ));
                    }
                }
                let definition = crate::jobs::Definition {
                    on_demand: false,
                    debounce_seconds: None,
                    auto_pull: false,
                    branch: None,
                    directory: None,
                    name: id.clone(),
                    cron: String::new(),
                    timezone: "UTC".into(),
                    executable: Some(execution.program.clone()),
                    condition: None,
                    execution: Some(execution.clone()),
                    harness: String::new(),
                    model: String::new(),
                    thread_mode: Default::default(),
                    machines: machine.iter().cloned().collect(),
                    all_machines: false,
                    each_machine: false,
                };
                match get_job(&self.db, &project.id, id) {
                    Ok(old) => {
                        if old.snapshot.definition != definition {
                            return Err(Error::conflict(
                                "Execution ID was already used with different content",
                            ));
                        }
                    }
                    Err(e) if e.code == "not_found" => {
                        // Definition and run each have stable receipts. A crash between them is safe to retry.
                        let mut create = request.clone();
                        create.request_id = Some(format!("{key}-definition"));
                        create.operation = Operation::Job {
                            operation: JobOperation::Create {
                                id: id.clone(),
                                definition,
                                markdown: String::new(),
                                enabled: false,
                            },
                        };
                        self.execute_job_at(&create, now)?;
                    }
                    Err(e) => return Err(e),
                }
                let occurrence = self.manual_job(&project.id, id, key, now)?;
                return Ok(with_project(
                    json!({"run":self.enqueue_job(&occurrence)?}),
                    &project,
                ));
            }
            JobOperation::Execution { run_id } | JobOperation::CancelExecution { run_id } => {
                let run = observed_run(&self.db, run_id)?;
                if run.snapshot.project_id != project.id
                    || run.snapshot.definition.execution.is_none()
                {
                    return Err(Error::new(
                        "not_found",
                        "Execution not found in this project",
                    ));
                }
                if matches!(operation, JobOperation::CancelExecution { .. }) {
                    self.stop_scheduled_job(&project.id, &run.snapshot.job_id, run_id, now)?;
                }
                let mut request = request.clone();
                request.request_id = None;
                request.operation = Operation::Job {
                    operation: JobOperation::Run {
                        id: run.snapshot.job_id,
                        run_id: run_id.clone(),
                    },
                };
                return self.execute_job_at(&request, now);
            }
            _ => {}
        }
        if let JobOperation::RunNow { id } = operation {
            let key = request
                .request_id
                .as_deref()
                .ok_or_else(|| Error::invalid("Run now requires a stable request_id"))?;
            let occurrence = self.manual_job(&project.id, id, key, now)?;
            if occurrence.snapshot.definition.on_demand {
                return Err(Error::invalid(
                    "Start this job in a checkout with hey-boss job watch NAME",
                ));
            }
            let run = self.enqueue_job(&occurrence)?;
            return Ok(with_project(json!({"run":run}), &project));
        }
        if let JobOperation::Stop { id, run_id } = operation {
            self.stop_scheduled_job(&project.id, id, run_id, now)?;
            return Ok(with_project(
                json!({"run":get_run(&self.db, run_id)?,"stop_requested":true}),
                &project,
            ));
        }
        if !operation.writes() {
            let tx = self.db.read_transaction()?;
            let response = match operation {
                JobOperation::Calendar { query } => {
                    calendar::read(&tx, &project.id, query, now, false)?
                }
                JobOperation::CalendarEntries { query } => {
                    calendar::read(&tx, &project.id, query, now, true)?
                }
                JobOperation::View { id } => {
                    json!({"job":job_summary(&tx,get_job(&tx,&project.id,id)?)?})
                }
                JobOperation::List {
                    after,
                    limit,
                    include_deleted,
                } => {
                    let jobs=tx.query_collect(&format!("SELECT {JOB_COLUMNS} FROM scheduled_jobs WHERE project_id=?1 AND id>?2 AND json_extract(snapshot,'$.definition.execution') IS NULL AND (?3 OR deleted_at IS NULL) ORDER BY id LIMIT ?4"),params![project.id,after.as_deref().unwrap_or(""),include_deleted,limit+1],job_row)?;
                    let next = (jobs.len() > *limit).then(|| jobs[limit - 1].id.clone());
                    let summaries = jobs
                        .into_iter()
                        .take(*limit)
                        .map(|job| job_summary(&tx, job))
                        .collect::<Result<Vec<_>>>()?;
                    json!({"jobs":summaries,"next_cursor":next})
                }
                JobOperation::Preview {
                    cron,
                    timezone,
                    after,
                    through,
                    limit,
                } => {
                    json!({"occurrences":Schedule::parse(cron,timezone)?.preview(*after,*through,*limit)?})
                }
                JobOperation::Next {
                    id,
                    after,
                    through,
                    limit,
                } => {
                    let job = get_job(&tx, &project.id, id)?;
                    let after = (*after).max(job.schedule_from);
                    let dates = if job.snapshot.definition.directory.is_none()
                        && !job.snapshot.definition.on_demand
                        && job.enabled
                        && after <= *through
                    {
                        Schedule::parse(
                            &job.snapshot.definition.cron,
                            &job.snapshot.definition.timezone,
                        )?
                        .preview(after, *through, *limit)?
                    } else {
                        Vec::new()
                    };
                    json!({"job_id":id,"revision":job.revision,"occurrences":dates})
                }
                JobOperation::Runs { before, limit } => {
                    let history = history_table(&tx)?;
                    let (at, id) = before
                        .as_ref()
                        .map_or((i64::MAX, ""), |(at, id)| (*at, id.as_str()));
                    let runs=tx.query_collect(&format!("SELECT {RUN_COLUMNS} FROM {history} WHERE project_id=?1 AND (scheduled_at,id)<(?2,?3) ORDER BY scheduled_at DESC,id DESC LIMIT ?4"),params![project.id,at,id,limit+1],run_row)?;
                    let next = (runs.len() > *limit)
                        .then(|| (runs[limit - 1].scheduled_at, &runs[limit - 1].id));
                    json!({"next_cursor":next,"runs":&runs[..runs.len().min(*limit)]})
                }
                JobOperation::History { id, before, limit } => {
                    get_job(&tx, &project.id, id)?;
                    let history = history_table(&tx)?;
                    let runs=tx.query_collect(&format!("SELECT {RUN_COLUMNS} FROM {history} WHERE job_id=?1 AND sequence<?2 ORDER BY sequence DESC LIMIT ?3"),params![id,before.unwrap_or(i64::MAX),limit+1],run_row)?;
                    let next = (runs.len() > *limit).then(|| runs[limit - 1].sequence);
                    json!({"runs":runs.into_iter().take(*limit).collect::<Vec<_>>(),"next_cursor":next})
                }
                JobOperation::Revision { id, revision } => {
                    get_job(&tx, &project.id, id)?;
                    let raw:String=tx.query_row("SELECT snapshot FROM scheduled_job_revisions WHERE job_id=?1 AND revision=?2",params![id,revision],|r|r.get(0)).optional()?.ok_or_else(||Error::new("not_found","Job revision not found"))?;
                    let snapshot: Snapshot = serde_json::from_str(&raw)?;
                    json!({"snapshot":snapshot,"instructions":bundle(&root,&snapshot)?})
                }
                JobOperation::Run { id, run_id } | JobOperation::Log { id, run_id, .. } => {
                    get_job(&tx, &project.id, id)?;
                    let run = observed_run(&tx, run_id)?;
                    if run.snapshot.job_id != *id {
                        return Err(Error::new("not_found", "Run does not belong to this job"));
                    }
                    if let JobOperation::Log { offset, .. } = operation {
                        let page = tx.query_row(
                            "SELECT output,next_offset FROM scheduled_job_logs WHERE run_id=?1 AND offset=?2",
                            params![run_id,offset], |r| Ok((r.get::<_,String>(0)?,r.get::<_,Option<i64>>(1)?))
                        ).optional()?;
                        match page {
                            Some((output, next)) => json!({"log":output,"next_log_offset":next}),
                            None => json!({"log":null,"reason":run.reason}),
                        }
                    } else {
                        {
                            let result: Option<String> = tx
                                .query_row(
                                    "SELECT result FROM scheduled_exec_results WHERE run_id=?1",
                                    [run_id],
                                    |r| r.get(0),
                                )
                                .optional()?;
                            json!({"instructions":bundle(&root,&run.snapshot)?,"run":run,"result":result.map(|s|serde_json::from_str::<Value>(&s)).transpose()?})
                        }
                    }
                }
                _ => unreachable!(),
            };
            return Ok(with_project(response, &project));
        }
        let actor = request.actor.as_ref().unwrap();
        let key=request.request_id.as_deref().ok_or_else(||Error::invalid("Job mutations require a stable request_id; retry the identical request after an uncertain response"))?;
        use sha2::{Digest, Sha256};
        let fingerprint = format!("{:x}", Sha256::digest(serde_json::to_vec(operation)?));
        if let Some(saved) = receipt(&self.db, &project.id, &actor.id, key, &fingerprint)? {
            return Ok(saved);
        }
        // Preflight validation, calendar work and disk fsync never hold the writer.
        let (id, expected, definition, markdown, enabled, deleted) = match operation {
            JobOperation::Create {
                id,
                definition,
                markdown,
                enabled,
            } => (
                id,
                None,
                Some(definition),
                Some(markdown),
                Some(*enabled),
                false,
            ),
            JobOperation::Edit {
                id,
                if_revision,
                definition,
                markdown,
            } => (
                id,
                Some(*if_revision),
                Some(definition),
                markdown.as_ref(),
                None,
                false,
            ),
            JobOperation::SetEnabled {
                id,
                if_revision,
                enabled,
            } => (id, Some(*if_revision), None, None, Some(*enabled), false),
            JobOperation::Delete { id, if_revision } => {
                (id, Some(*if_revision), None, None, Some(false), true)
            }
            _ => unreachable!(),
        };
        let old = if let Some(expected) = expected {
            let old = get_job(&self.db, &project.id, id)?;
            if old.revision != expected || old.deleted_at.is_some() {
                return Err(Error::conflict(
                    "Job changed or was deleted; use hey-boss job view ID to review its current state before retrying with --if-revision",
                ));
            }
            Some(old)
        } else {
            None
        };
        let definition = definition
            .cloned()
            .unwrap_or_else(|| old.as_ref().unwrap().snapshot.definition.clone());
        let enabled = enabled.unwrap_or_else(|| old.as_ref().unwrap().enabled);
        if enabled && definition.execution.is_some() {
            return Err(Error::invalid("One-shot commands cannot be scheduled"));
        }
        // The legacy table requires a non-null cursor for every enabled definition.
        let next_at = if enabled && (definition.directory.is_some() || definition.on_demand) {
            Some(i64::MAX)
        } else if enabled {
            Some(Schedule::parse(&definition.cron, &definition.timezone)?.next(now)?)
        } else {
            None
        };
        let instruction_digest = if definition.executable.is_some() {
            String::new()
        } else {
            match markdown {
                Some(markdown) => files::persist(&root, markdown)?,
                None => {
                    let sha = &old.as_ref().unwrap().snapshot.instruction_digest;
                    if sha.is_empty() {
                        return Err(Error::invalid(
                            "Switching to an agent requires instructions; supply --instructions FILE.md",
                        ));
                    }
                    files::load(&root, sha)?;
                    sha.clone()
                }
            }
        };
        let revision = if self.db.query_row(
            "SELECT role='peer' FROM fleet_meta WHERE id=1",
            [],
            |r| r.get::<_, bool>(0),
        )? {
            let slot: i64 =
                self.db
                    .query_row("SELECT slot FROM distributed_meta WHERE id=1", [], |r| {
                        r.get(0)
                    })?;
            let base = slot << 32;
            let next:i64=self.db.query_row("SELECT coalesce(max(revision),?2)+1 FROM scheduled_job_revisions WHERE job_id=?1 AND revision>?2 AND revision<?3",params![id,base,base+(1i64<<32)],|r|r.get(0))?;
            if next >= base + (1i64 << 32) {
                return Err(Error::conflict(
                    "This machine's job revision namespace is exhausted",
                ));
            }
            next
        } else {
            expected.unwrap_or(0) + 1
        };
        let snapshot = Snapshot {
            job_id: id.clone(),
            project_id: project.id.clone(),
            revision,
            definition,
            instruction_digest,
        };
        let encoded = serde_json::to_string(&snapshot)?;
        let tx =
            crate::database::Transaction::new_unchecked(&self.db, TransactionBehavior::Immediate)?;
        if let Some(saved) = receipt(&tx, &project.id, &actor.id, key, &fingerprint)? {
            return Ok(saved);
        }
        if let Some(expected) = expected {
            let changed=tx.execute("UPDATE scheduled_jobs SET revision=?3,enabled=?4,deleted_at=?5,schedule_from=?6,next_at=?7,snapshot=?8,updated_at=?6 WHERE project_id=?1 AND id=?2 AND revision=?9 AND deleted_at IS NULL",params![project.id,id,revision,enabled,deleted.then_some(now),now,next_at,encoded,expected])?;
            if changed != 1 {
                return Err(Error::conflict(
                    "Job changed or was deleted; use hey-boss job view ID to review its current state before retrying with --if-revision",
                ));
            }
        } else {
            let changed=tx.execute("INSERT INTO scheduled_jobs(id,project_id,revision,enabled,schedule_from,next_at,snapshot,created_at,updated_at) VALUES(?1,?2,1,?3,?4,?5,?6,?4,?4) ON CONFLICT(id) DO NOTHING",params![id,project.id,enabled,now,next_at,encoded])?;
            if changed != 1 {
                return Err(Error::conflict(
                    "Job ID already exists; choose a new --id or use hey-boss job edit to change the existing job",
                ));
            }
        }
        tx.execute(
            "INSERT INTO scheduled_job_revisions VALUES(?1,?2,?3,?4)",
            params![id, revision, encoded, now],
        )?;
        tx.execute(
            "INSERT INTO agents(id,metadata,last_seen) VALUES(?1,?2,?3) ON CONFLICT(id) DO NOTHING",
            params![actor.id, serde_json::to_string(actor)?, now],
        )?;
        let response = with_project(
            json!({"job":get_job(&tx,&project.id,id)?,"changed":true}),
            &project,
        );
        tx.execute(
            "INSERT INTO scheduled_job_requests VALUES(?1,?2,?3,?4,?5)",
            params![
                project.id,
                actor.id,
                key,
                fingerprint,
                serde_json::to_string(&response)?
            ],
        )?;
        tx.commit()?;
        Ok(response)
    }
    /// Indexed, bounded read; no occurrences/tasks are pre-created by previews or a timer.
    pub fn due_jobs(&self, now: i64, limit: usize) -> Result<Vec<Occurrence>> {
        authority(&self.db)?;
        crate::jobs::page(limit)?;
        let jobs=self.db.query_collect(&format!("SELECT {JOB_COLUMNS} FROM scheduled_jobs WHERE enabled=1 AND deleted_at IS NULL AND next_at<=?1 ORDER BY next_at,id LIMIT ?2"),params![now,limit],job_row)?;
        jobs.into_iter()
            .map(|job| {
                let schedule = Schedule::parse(
                    &job.snapshot.definition.cron,
                    &job.snapshot.definition.timezone,
                )?;
                let after = job.next_at.unwrap() - 1;
                let scheduled_at = schedule
                    .latest(after, now)?
                    .ok_or_else(|| Error::invalid("Due cursor has no occurrence"))?;
                Ok(Occurrence {
                    watch: None,
                    arrival: None,
                    snapshot: job.snapshot,
                    scheduled_at,
                    observed_at: now,
                    expected_next: job.next_at,
                    next_at: Some(schedule.next(now)?),
                    request_key: None,
                })
            })
            .collect()
    }
    /// Manual deduplication is scoped to the stable job ID, including after edits/deletion.
    pub fn manual_job(&self, project: &str, id: &str, key: &str, now: i64) -> Result<Occurrence> {
        authority(&self.db)?;
        identifier(key, "Run now request key", 256)?;
        let job = get_job(&self.db, project, id)?;
        let saved=self.db.query_row(&format!("SELECT {RUN_COLUMNS} FROM scheduled_job_runs WHERE job_id=?1 AND request_key=?2 AND trigger='manual' AND parent_run_id IS NULL"),params![id,key],run_row).optional()?;
        let snapshot = if let Some(saved) = saved {
            saved.snapshot
        } else {
            if job.deleted_at.is_some() {
                return Err(Error::conflict("Job was deleted"));
            }
            job.snapshot
        };
        if snapshot.definition.directory.is_some() {
            return Err(Error::invalid("This job requires an arriving file"));
        }
        Ok(Occurrence {
            watch: None,
            arrival: None,
            snapshot,
            scheduled_at: now,
            observed_at: now,
            expected_next: None,
            next_at: None,
            request_key: Some(key.into()),
        })
    }
    /// Publish one execution and its ownership fence, without changing issues.
    pub fn enqueue_job(&mut self, o: &Occurrence) -> Result<Run> {
        authority(&self.db)?;
        if let Some(saved) = existing(&self.db, o)? {
            if saved.watch != o.watch {
                return Err(Error::conflict(
                    "Watch request was reused with a different batch",
                ));
            }
            return Ok(saved);
        }
        // Verify runtime instructions before acquiring the writer.
        self.job_instructions(&o.snapshot)?;
        let id = super::super::worker::random_id()?;
        let tx =
            crate::database::Transaction::new_unchecked(&self.db, TransactionBehavior::Immediate)?;
        if let Some(saved) = existing(&tx, o)? {
            if saved.watch != o.watch {
                return Err(Error::conflict(
                    "Watch request was reused with a different batch",
                ));
            }
            return Ok(saved);
        }
        let job = get_job(&tx, &o.snapshot.project_id, &o.snapshot.job_id)?;
        if o.snapshot.definition.on_demand != o.watch.is_some() {
            return Err(Error::invalid(
                "On-demand jobs require a captured watch batch",
            ));
        }
        if let Some(batch) = &o.watch {
            if !job.enabled {
                return Err(Error::conflict("Watch job is paused"));
            }
            let busy: bool = tx.query_row("SELECT EXISTS(SELECT 1 FROM scheduled_job_runs WHERE state IN ('pending','running') AND json_extract(watch,'$.machine')=?1 AND json_extract(watch,'$.checkout')=?2)", params![batch.machine,batch.checkout.to_string_lossy()], |r| r.get(0))?;
            if busy {
                return Err(Error::conflict(
                    "This checkout already has an active publishing batch",
                ));
            }
        }
        if job.deleted_at.is_some()
            || (o.arrival.is_some() && !job.enabled)
            || job.snapshot != o.snapshot
            || (o.request_key.is_none() && (!job.enabled || job.next_at != o.expected_next))
        {
            return Err(Error::conflict(
                "Job changed after the occurrence was prepared",
            ));
        }
        let overlap:bool=o.arrival.is_none() && tx.query_row("SELECT EXISTS(SELECT 1 FROM scheduled_job_runs WHERE job_id=?1 AND state IN('pending','running'))",[&o.snapshot.job_id],|r|r.get(0))?;
        if o.watch.is_some() && overlap {
            return Err(Error::conflict(
                "This watch job already has an active batch",
            ));
        }
        let state = if overlap { "skipped" } else { "pending" };
        tx.execute("INSERT INTO scheduled_job_runs(id,job_id,job_revision,project_id,scheduled_at,trigger,request_key,state,reason,created_at,finished_at,snapshot,arrival) VALUES(?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11,?12,?13)",params![id,o.snapshot.job_id,o.snapshot.revision,o.snapshot.project_id,o.scheduled_at,if o.request_key.is_some(){"manual"}else{"scheduled"},o.request_key,state,overlap.then_some("overlap"),o.observed_at,overlap.then_some(o.observed_at),serde_json::to_string(&o.snapshot)?,o.arrival.as_ref().map(serde_json::to_string).transpose()?])?;
        if let Some(batch) = &o.watch {
            tx.execute(
                "UPDATE scheduled_job_runs SET watch=?2,target_machine=?3 WHERE id=?1",
                params![id, serde_json::to_string(batch)?, batch.machine],
            )?;
        }
        if !overlap {
            tx.execute(
                "INSERT INTO scheduled_job_owners(run_id,generation) VALUES(?1,1)",
                [&id],
            )?;
        }
        if o.request_key.is_none() {
            tx.execute(
                "UPDATE scheduled_jobs SET next_at=?2 WHERE id=?1",
                params![o.snapshot.job_id, o.next_at],
            )?;
        }
        let run = get_run(&tx, &id)?;
        crate::event_log::producers::job(&tx, &run)?;
        tx.commit()?;
        Ok(run)
    }
    pub fn start_job_run(
        &mut self,
        id: &str,
        machine: &str,
        session: &str,
        now: i64,
    ) -> Result<Run> {
        authority(&self.db)?;
        identifier(machine, "execution machine", 256)?;
        identifier(session, "execution session", 256)?;
        let tx =
            crate::database::Transaction::new_unchecked(&self.db, TransactionBehavior::Immediate)?;
        let run = get_run(&tx, id)?;
        if run.state == "running"
            && run.machine.as_deref() == Some(machine)
            && run.session_id.as_deref() == Some(session)
        {
            return Ok(run);
        }
        if run.state != "pending" || now < run.created_at {
            return Err(Error::conflict(
                "Only a pending run can start, at or after its creation",
            ));
        }
        tx.execute("UPDATE scheduled_job_runs SET state='running',machine=?2,session_id=?3,started_at=?4 WHERE id=?1",params![id,machine,session,now])?;
        let run = get_run(&tx, id)?;
        crate::event_log::producers::job(&tx, &run)?;
        tx.commit()?;
        Ok(run)
    }
    pub fn finish_job_run(
        &mut self,
        id: &str,
        state: &str,
        reason: Option<&str>,
        now: i64,
    ) -> Result<Run> {
        authority(&self.db)?;
        if !matches!(state, "succeeded" | "failed" | "cancelled") {
            return Err(Error::invalid("Invalid terminal run state"));
        }
        if let Some(reason) = reason {
            identifier(reason, "run reason", 4096)?;
        }
        let tx =
            crate::database::Transaction::new_unchecked(&self.db, TransactionBehavior::Immediate)?;
        let run = get_run(&tx, id)?;
        if run.state == state && run.reason.as_deref() == reason {
            return Ok(run);
        }
        if !matches!(run.state.as_str(), "pending" | "running")
            || (state == "succeeded" && run.state != "running")
            || now < run.started_at.unwrap_or(run.created_at)
        {
            return Err(Error::conflict("Invalid job run completion transition"));
        }
        tx.execute(
            "UPDATE scheduled_job_runs SET state=?2,reason=?3,finished_at=?4 WHERE id=?1",
            params![id, state, reason, now],
        )?;
        let run = get_run(&tx, id)?;
        crate::event_log::producers::job(&tx, &run)?;
        tx.commit()?;
        Ok(run)
    }
    /// Works offline for revisions already durably synchronized to this machine.
    pub fn job_instructions(&self, snapshot: &Snapshot) -> Result<String> {
        if snapshot.definition.executable.is_some() {
            return Ok(String::new());
        }
        files::load(&self.job_root()?, &snapshot.instruction_digest)
    }
}
fn with_project(mut response: Value, project: &Project) -> Value {
    response["ok"] = json!(true);
    response["project"] = json!(project);
    response
}

#[cfg(test)]
#[path = "tests.rs"]
mod tests;

fn migrate_fanout(db: &Connection) -> Result<()> {
    if db.query_row("SELECT EXISTS(SELECT 1 FROM pragma_table_info('scheduled_job_runs') WHERE name='parent_run_id')", [], |r| r.get::<_,bool>(0))? { return Ok(()); }
    let tx = crate::database::Transaction::new_unchecked(db, TransactionBehavior::Immediate)?;
    tx.execute_batch("ALTER TABLE scheduled_job_runs ADD COLUMN parent_run_id TEXT;
        ALTER TABLE scheduled_job_runs ADD COLUMN target_machine TEXT;
        DROP INDEX scheduled_job_occurrence; DROP INDEX scheduled_job_manual; DROP INDEX scheduled_job_active;
        CREATE UNIQUE INDEX scheduled_job_occurrence ON scheduled_job_runs(job_id,scheduled_at) WHERE trigger='scheduled' AND parent_run_id IS NULL;
        CREATE UNIQUE INDEX scheduled_job_manual ON scheduled_job_runs(job_id,request_key) WHERE trigger='manual' AND parent_run_id IS NULL;
        CREATE UNIQUE INDEX scheduled_job_active ON scheduled_job_runs(job_id) WHERE state IN('pending','running') AND parent_run_id IS NULL;
        CREATE UNIQUE INDEX scheduled_job_machine ON scheduled_job_runs(parent_run_id,target_machine) WHERE parent_run_id IS NOT NULL;")?;
    tx.commit()?;
    Ok(())
}
