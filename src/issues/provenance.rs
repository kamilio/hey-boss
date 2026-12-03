//! Immutable creation context. Never infer a caller from a project's newest run.
use super::{Actor, Result};
use crate::database::Connection;
use rusqlite::{OptionalExtension, TransactionBehavior, params};
use serde_json::{Value, json};

pub(super) fn migrate(db: &Connection) -> Result<()> {
    let mut missing = Vec::new();
    for table in ["issues", "artifacts"] {
        if !db.query_row(
            "SELECT EXISTS(SELECT 1 FROM pragma_table_info(?1) WHERE name='origin')",
            [table],
            |r| r.get::<_, bool>(0),
        )? {
            missing.push(table);
        }
    }
    if missing.is_empty() {
        return Ok(());
    }
    let tx = crate::database::Transaction::new_unchecked(db, TransactionBehavior::Immediate)?;
    for table in missing {
        if !tx.query_row(
            "SELECT EXISTS(SELECT 1 FROM pragma_table_info(?1) WHERE name='origin')",
            [table],
            |r| r.get::<_, bool>(0),
        )? {
            tx.execute_batch(&format!("ALTER TABLE {table} ADD COLUMN origin TEXT CHECK(origin IS NULL OR json_valid(origin));"))?;
            if table == "issues" {
                // Retain capture during migration and update existing triggers
                // atomically; IF NOT EXISTS would keep the old column list.
                let triggers = tx.prepare("SELECT name,sql FROM sqlite_master WHERE type='trigger' AND name LIKE 'fleet_capture_issues_%'")?.query_map([],|r|Ok((r.get::<_,String>(0)?,r.get::<_,String>(1)?)))?.collect::<rusqlite::Result<Vec<_>>>()?;
                for (name, sql) in triggers {
                    let sql = sql
                        .replace(
                            "json_object('project_id',NEW.",
                            "json_object('origin',NEW.origin,'project_id',NEW.",
                        )
                        .replace(
                            "json_object('project_id',OLD.",
                            "json_object('origin',OLD.origin,'project_id',OLD.",
                        );
                    tx.execute_batch(&format!("DROP TRIGGER {name}; {sql}"))?;
                }
            }
            tx.execute_batch(&format!("CREATE INDEX IF NOT EXISTS {table}_origin_session ON {table}(json_extract(origin,'$.session_id'),json_extract(origin,'$.host')); CREATE INDEX IF NOT EXISTS {table}_origin_run ON {table}(json_extract(origin,'$.run.id'),json_extract(origin,'$.host'));"))?;
        }
    }
    tx.execute_batch("CREATE INDEX IF NOT EXISTS worker_origin_session ON worker_runs(session_id,started_at DESC);")?;
    tx.commit()?;
    Ok(())
}

fn has_table(db: &Connection, name: &str) -> bool {
    db.query_row(
        "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type='table' AND name=?1)",
        [name],
        |r| r.get::<_, bool>(0),
    )
    .unwrap_or(false)
}

fn has_column(db: &Connection, table: &str, column: &str) -> bool {
    db.query_row(
        "SELECT EXISTS(SELECT 1 FROM pragma_table_info(?1) WHERE name=?2)",
        params![table, column],
        |r| r.get::<_, bool>(0),
    )
    .unwrap_or(false)
}

/// Exact durable run identity, independent of the worker's recent activity window.
pub(crate) fn saved_attempt(db: &Connection, machine: &str, run: &str) -> Result<Option<Value>> {
    if !has_table(db, "distributed_attempts") {
        return Ok(None);
    }
    Ok(db.query_row("SELECT d.id,d.project_id,p.name,d.issue_number,i.title,d.state,d.started_at,d.finished_at,d.payload
        FROM distributed_attempts d JOIN projects p ON p.id=d.project_id
        LEFT JOIN issues i ON i.project_id=d.project_id AND i.number=d.issue_number
        WHERE d.id=?1 AND d.machine=?2 AND p.hidden_at IS NULL", params![run,machine], |r| {
        let payload: String = r.get(8)?;
        let payload: Value = serde_json::from_str(&payload).map_err(|e| rusqlite::Error::FromSqlConversionFailure(8,rusqlite::types::Type::Text,Box::new(e)))?;
        Ok(json!({"id":r.get::<_,String>(0)?,"project_id":r.get::<_,String>(1)?,"project_name":r.get::<_,String>(2)?,"number":r.get::<_,i64>(3)?,"title":r.get::<_,Option<String>>(4)?,"state":r.get::<_,String>(5)?,"started_at":r.get::<_,i64>(6)?,"finished_at":r.get::<_,Option<i64>>(7)?,"session_id":payload["session_id"],"actor_id":payload["actor_id"],"model":payload["model"]}))
    }).optional()?)
}

/// Authorize a historical reference against persisted, visible resources.
pub(crate) fn referenced(db: &Connection, host: &str, run: &str) -> Result<Option<Value>> {
    let (field, key) = run
        .strip_prefix("session:")
        .map(|s| ("session_id", s))
        .unwrap_or(("run.id", run));
    for table in ["issues", "artifacts", "issue_commits"] {
        if table == "issue_commits" && !has_table(db, "issue_commits") {
            continue;
        }
        let origin: Option<String> = db.query_row(&format!("SELECT origin FROM {table} r JOIN projects p ON p.id=r.project_id WHERE json_extract(origin,'$.{field}')=?1 AND json_extract(origin,'$.host')=?2 AND p.hidden_at IS NULL LIMIT 1"),params![key,host],|r|r.get(0)).optional()?;
        if let Some(origin) = origin {
            return Ok(Some(serde_json::from_str(&origin)?));
        }
    }
    let session = match run.strip_prefix("session:") {
        Some(session) => Some(session.to_owned()),
        None => db
            .query_row(
                "SELECT session_id FROM worker_runs WHERE id=?1",
                [run],
                |r| r.get::<_, Option<String>>(0),
            )
            .optional()?
            .flatten(),
    };
    if let Some(session) = session
        && let Some(assigned) = assigned_session(db, &session)?
        && assigned["id"] == run
        && (assigned["host"] == host
            || (host == "local" && assigned["machine"] == super::identity::machine()?))
    {
        return Ok(Some(assigned));
    }
    Ok(None)
}

/// The task shortcut follows its current or most recent saved conversation.
pub(crate) fn latest_run(db: &Connection, project: &str, number: i64) -> Result<Option<Value>> {
    let latest = db.query_row("SELECT r.id,r.machine,coalesce(json_extract(a.metadata,'$.host'),r.machine) FROM (
        SELECT id,machine,actor_id,started_at,finished_at FROM worker_runs WHERE project_id=?1 AND issue_number=?2 AND session_id IS NOT NULL
        UNION ALL
        SELECT id,machine,json_extract(payload,'$.actor_id'),started_at,finished_at FROM distributed_attempts WHERE project_id=?1 AND issue_number=?2 AND json_extract(payload,'$.session_id') IS NOT NULL
        ) r JOIN projects p ON p.id=?1 AND p.hidden_at IS NULL
        JOIN issues i ON i.project_id=?1 AND i.number=?2 AND i.deleted_at IS NULL
        LEFT JOIN agents a ON a.id=r.actor_id
        ORDER BY r.finished_at IS NULL DESC,r.started_at DESC,r.id DESC LIMIT 1",params![project,number],|r| Ok((r.get::<_,String>(0)?,r.get::<_,String>(1)?,r.get::<_,String>(2)?))).optional()?;
    let Some((id, machine, host)) = latest else {
        return Ok(None);
    };
    let saved = match saved_attempt(db, &machine, &id)? {
        Some(saved) => Some(saved),
        None => saved_run(db, &id)?,
    };
    Ok(saved.map(|mut run| {
        run["machine"] = json!(machine);
        run["host"] = json!(host);
        run
    }))
}

/// Resolve only the exact current assignment, independently of recent activity.
pub(crate) fn assigned_run(
    db: &Connection,
    project: &str,
    number: i64,
    agent: &str,
) -> Result<Option<Value>> {
    // The web server observes runs on every worker machine. A replicated run is
    // sufficient provenance even though its claim is not a local session claim.
    if has_table(db, "distributed_attempts") {
        let remote=db.query_row("SELECT d.id,d.machine,d.state,d.started_at,d.finished_at,json_extract(d.payload,'$.session_id'),i.title,p.name,a.metadata
            FROM distributed_attempts d JOIN issues i ON i.project_id=d.project_id AND i.number=d.issue_number
            JOIN projects p ON p.id=d.project_id JOIN agents a ON a.id=?3
            WHERE d.project_id=?1 AND d.issue_number=?2 AND json_extract(d.payload,'$.actor_id')=?3 AND i.deleted_at IS NULL AND p.hidden_at IS NULL
            ORDER BY d.started_at DESC,d.id DESC LIMIT 1",params![project,number,agent],|r|{
            let metadata:String=r.get(8)?;
            let actor:Value=serde_json::from_str(&metadata).map_err(|e|rusqlite::Error::FromSqlConversionFailure(8,rusqlite::types::Type::Text,Box::new(e)))?;
            Ok(json!({"id":r.get::<_,String>(0)?,"machine":r.get::<_,String>(1)?,"state":r.get::<_,String>(2)?,"started_at":r.get::<_,i64>(3)?,"finished_at":r.get::<_,Option<i64>>(4)?,"session_id":r.get::<_,Option<String>>(5)?,"title":r.get::<_,String>(6)?,"project_name":r.get::<_,String>(7)?,"project_id":project,"number":number,"actor_id":agent,"host":actor["host"],"model":actor["model"]}))
        }).optional()?;
        if remote.is_some() {
            return Ok(remote);
        }
    }
    let mut saved = db.query_row("SELECT i.title,p.name,a.metadata FROM issues i JOIN projects p ON p.id=i.project_id JOIN agents a ON a.id=i.assignee WHERE i.project_id=?1 AND i.number=?2 AND i.assignee=?3 AND i.deleted_at IS NULL AND p.hidden_at IS NULL", params![project,number,agent], |r| Ok((r.get::<_,String>(0)?,r.get::<_,String>(1)?,r.get::<_,String>(2)?))).optional()?;
    if saved.is_none() {
        let mut linked = false;
        if has_column(db, "issues", "closed_by") {
            linked |= db.query_row("SELECT EXISTS(SELECT 1 FROM issues WHERE project_id=?1 AND number=?2 AND closed_by=?3 AND deleted_at IS NULL)", params![project, number, agent], |r| r.get::<_, bool>(0)).unwrap_or(false);
        }
        if !linked && has_table(db, "issue_commits") {
            linked |= db.query_row("SELECT EXISTS(SELECT 1 FROM issue_commits WHERE project_id=?1 AND issue_number=?2 AND added_by=?3)", params![project, number, agent], |r| r.get::<_, bool>(0)).unwrap_or(false);
        }
        if !linked && has_table(db, "issue_pull_requests") {
            linked |= db.query_row("SELECT EXISTS(SELECT 1 FROM issue_pull_requests WHERE project_id=?1 AND issue_number=?2 AND added_by=?3)", params![project, number, agent], |r| r.get::<_, bool>(0)).unwrap_or(false);
        }
        if !linked && has_table(db, "worker_runs") {
            linked |= db.query_row("SELECT EXISTS(SELECT 1 FROM worker_runs WHERE project_id=?1 AND issue_number=?2 AND actor_id=?3)", params![project, number, agent], |r| r.get::<_, bool>(0)).unwrap_or(false);
        }
        if linked {
            saved = db.query_row("SELECT i.title,p.name,a.metadata FROM issues i JOIN projects p ON p.id=i.project_id JOIN agents a ON a.id=?3 WHERE i.project_id=?1 AND i.number=?2 AND i.deleted_at IS NULL AND p.hidden_at IS NULL", params![project,number,agent], |r| Ok((r.get::<_,String>(0)?,r.get::<_,String>(1)?,r.get::<_,String>(2)?))).optional()?;
        }
    }
    let Some((title, name, metadata)) = saved else {
        return Ok(None);
    };
    let actor: Actor = serde_json::from_str(&metadata)?;
    if !matches!(actor.kind.as_str(), "codex" | "claude" | "pi") {
        return Ok(None);
    }
    let Some(session) = actor.session_id.as_deref() else {
        return Ok(None);
    };
    let run: Option<String> = db.query_row("SELECT id FROM worker_runs WHERE project_id=?1 AND issue_number=?2 AND session_id=?3 ORDER BY started_at DESC LIMIT 1",params![project,number,session],|r|r.get(0)).optional()?;
    if let Some(run) = run {
        let mut saved = saved_run(db, &run)?
            .ok_or_else(|| super::Error::invalid("Saved assignment is unavailable"))?;
        saved["host"] = json!(actor.host);
        saved["machine"] = json!(actor.machine);
        return Ok(Some(saved));
    }
    let stale = super::identity::presence(&actor, &super::identity::machine()?) == "stale";
    Ok(Some(
        json!({"id":format!("session:{session}"),"project_id":project,"project_name":name,"number":number,"title":title,"session_id":session,"actor_id":agent,"model":actor.model,"host":actor.host,"machine":actor.machine,"state":if stale {"stopped"} else {"running"},"started_at":null,"finished_at":if stale {Some(0)} else {None},"standalone":true}),
    ))
}

fn assigned_session(db: &Connection, session: &str) -> Result<Option<Value>> {
    let assignment = db.query_row("SELECT i.project_id,i.number,i.assignee FROM issues i JOIN projects p ON p.id=i.project_id JOIN agents a ON a.id=i.assignee WHERE json_extract(a.metadata,'$.session_id')=?1 AND i.deleted_at IS NULL AND p.hidden_at IS NULL ORDER BY i.project_id,i.number LIMIT 1",[session],|r|Ok((r.get::<_,String>(0)?,r.get::<_,i64>(1)?,r.get::<_,String>(2)?))).optional()?;
    match assignment {
        Some((project, number, agent)) => assigned_run(db, &project, number, &agent),
        None => Ok(None),
    }
}

pub(crate) fn saved_run(db: &Connection, run: &str) -> Result<Option<Value>> {
    if run.starts_with("job:") {
        return crate::jobs::conversation::saved(db, run);
    }
    if run.starts_with("chief:") {
        let owner: Option<String> = db.query_row("SELECT c.worker_id FROM project_chiefs c JOIN projects p ON p.id=c.project_id WHERE 'chief:'||c.machine||':'||c.project_id=?1 AND p.hidden_at IS NULL", [run], |r| r.get(0)).optional()?.flatten();
        return Ok(super::chief::status(db, owner.as_deref())?
            .into_iter()
            .find(|r| r["id"] == run));
    }
    let saved = db.query_row("SELECT r.id,r.project_id,p.name,r.issue_number,CASE WHEN json_valid(r.job) THEN json_extract(r.job,'$.issue.title') END,r.session_id,r.state,r.started_at,r.finished_at,r.actor_id FROM worker_runs r JOIN projects p ON p.id=r.project_id WHERE r.id=?1 AND p.hidden_at IS NULL",[run],|r|Ok(json!({"id":r.get::<_,String>(0)?,"project_id":r.get::<_,String>(1)?,"project_name":r.get::<_,String>(2)?,"number":r.get::<_,i64>(3)?,"title":r.get::<_,Option<String>>(4)?,"session_id":r.get::<_,Option<String>>(5)?,"state":r.get::<_,String>(6)?,"started_at":r.get::<_,i64>(7)?,"finished_at":r.get::<_,Option<i64>>(8)?,"actor_id":r.get::<_,String>(9)?}))).optional()?;
    if saved.is_some() {
        return Ok(saved);
    }
    let Some(session) = run.strip_prefix("session:") else {
        return Ok(None);
    };
    if let Some(assigned) = assigned_session(db, session)? {
        return Ok(Some(assigned));
    }
    for table in ["issues", "artifacts", "issue_commits"] {
        if table == "issue_commits" && !has_table(db, "issue_commits") {
            continue;
        }
        let saved: Option<Value> = db.query_row(&format!("SELECT r.project_id,p.name,r.title,r.origin FROM {table} r JOIN projects p ON p.id=r.project_id WHERE json_extract(origin,'$.session_id')=?1 AND p.hidden_at IS NULL LIMIT 1"),[session],|r|{
            let raw:String=r.get(3)?;
            let origin:Value=serde_json::from_str(&raw).map_err(|e|rusqlite::Error::FromSqlConversionFailure(3,rusqlite::types::Type::Text,Box::new(e)))?;
            Ok(json!({"id":run,"project_id":r.get::<_,String>(0)?,"project_name":r.get::<_,String>(1)?,"title":r.get::<_,String>(2)?,"session_id":session,"state":"completed","started_at":origin["created_at"],"finished_at":origin["created_at"],"actor_id":origin["actor_id"],"model":origin["model"],"standalone":true}))
        }).optional()?;
        if saved.is_some() {
            return Ok(saved);
        }
    }
    Ok(None)
}

pub(crate) fn enrich_conversation(db: &Connection, run: &str, result: &mut Value) -> Result<()> {
    let (field, key) = run
        .strip_prefix("session:")
        .map(|s| ("session_id", s))
        .unwrap_or(("run.id", run));
    let mut resources = Vec::new();
    let mut more = false;
    for (table, kind, id) in [
        ("issues", "issue", "number"),
        ("artifacts", "artifact", "id"),
        ("issue_commits", "commit", "sha"),
    ] {
        if table == "issue_commits" && !has_table(db, "issue_commits") {
            continue;
        }
        let mut stmt=db.prepare(&format!("SELECT r.project_id,r.{id},r.title FROM {table} r JOIN projects p ON p.id=r.project_id WHERE json_extract(origin,'$.{field}')=?1 AND p.hidden_at IS NULL ORDER BY r.created_at,r.{id} LIMIT 51"))?;
        let mut rows=stmt.query_map([key],|r|Ok(json!({"project_id":r.get::<_,String>(0)?,"kind":kind,"id":if kind=="issue" {r.get::<_,i64>(1)?.to_string()} else {r.get::<_,String>(1)?},"title":r.get::<_,String>(2)?})))?.collect::<rusqlite::Result<Vec<_>>>()?;
        more |= rows.len() > 50;
        rows.truncate(50);
        resources.extend(rows);
    }
    result["created_resources"] = json!(resources);
    result["more_created_resources"] = json!(more);
    Ok(())
}

pub(crate) fn source_run(
    db: &Connection,
    actor: &Actor,
    now: i64,
) -> Result<Option<super::CreationRun>> {
    Ok(if let Some(session) = &actor.session_id {
        db.query_row("SELECT r.id,r.project_id,r.issue_number,json_extract(r.job,'$.issue.title'),r.started_at FROM worker_runs r WHERE r.session_id=?1 AND r.machine=?2 AND r.started_at<=?3 AND (r.finished_at IS NULL OR r.finished_at>=?3) ORDER BY r.started_at DESC,r.id DESC LIMIT 1",params![session,actor.machine,now],|r|Ok(super::CreationRun{id:r.get(0)?,project_id:r.get(1)?,number:r.get(2)?,title:r.get(3)?,started_at:r.get(4)?})).optional()?
    } else {
        None
    })
}

pub(super) fn capture(db: &Connection, actor: &Actor, now: i64) -> Result<String> {
    let run = if actor.creation_run.is_some() {
        actor.creation_run.clone()
    } else {
        source_run(db, actor, now)?
    };
    Ok(json!({"actor_id":actor.id,"kind":actor.kind,"session_id":actor.session_id,"machine":actor.machine,"host":actor.host,"cwd":actor.cwd,"source":actor.source,"created_at":now,"invocation":actor.invocation,"run":run,"model":actor.model}).to_string())
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn replicated_assignment_resolves_exact_actor_and_visible_issue() {
        let root = crate::admin::Temporary::new().unwrap();
        let db = crate::issues::Store::open(&root.0.join("issues.db"))
            .unwrap()
            .into_database();
        db.execute_batch(r#"CREATE TABLE distributed_attempts(id TEXT PRIMARY KEY,machine TEXT,project_id TEXT,issue_number INTEGER,state TEXT,started_at INTEGER,finished_at INTEGER,summary TEXT,payload TEXT);
            INSERT INTO projects(id,name,next_number) VALUES('p','Project',3);
            INSERT INTO agents VALUES('human:test','{}',0);
            INSERT INTO agents VALUES('codex:a','{"host":"devbox","model":"model-a"}',0);
            INSERT INTO agents VALUES('codex:b','{}',0);
            INSERT INTO issues(project_id,number,title,body,state,created_by,created_at,updated_at,version,labels) VALUES('p',1,'Task','','open','human:test',1,1,1,'[]');"#).unwrap();
        for (id, actor, started) in [("a", "codex:a", 10), ("b", "codex:b", 20)] {
            db.execute("INSERT INTO distributed_attempts VALUES(?1,'machine-id','p',1,'running',?2,NULL,'',?3)",params![id,started,json!({"actor_id":actor,"session_id":id}).to_string()]).unwrap();
        }
        let run = assigned_run(&db, "p", 1, "codex:a").unwrap().unwrap();
        assert_eq!(run["id"], "a");
        assert_eq!(run["started_at"], 10);
        assert_eq!(run["machine"], "machine-id");
        assert!(assigned_run(&db, "p", 2, "codex:a").unwrap().is_none());
        assert!(
            assigned_run(&db, "p", 1, "codex:unrelated")
                .unwrap()
                .is_none()
        );
        db.execute("UPDATE issues SET deleted_at=1", []).unwrap();
        assert!(assigned_run(&db, "p", 1, "codex:a").unwrap().is_none());
        db.execute("UPDATE issues SET deleted_at=NULL", []).unwrap();
        db.execute("UPDATE projects SET hidden_at=1", []).unwrap();
        assert!(assigned_run(&db, "p", 1, "codex:a").unwrap().is_none());
    }
    #[test]
    fn assignment_resolves_standalone_session_without_recent_runs() {
        let db = Connection::open_in_memory().unwrap();
        db.execute_batch("CREATE TABLE projects(id TEXT,name TEXT,hidden_at INTEGER); INSERT INTO projects VALUES('Atlas','Atlas',NULL); CREATE TABLE issues(project_id TEXT,number INTEGER,title TEXT,assignee TEXT,closed_by TEXT,deleted_at INTEGER,origin TEXT); CREATE TABLE artifacts(project_id TEXT,title TEXT,origin TEXT); CREATE TABLE agents(id TEXT,metadata TEXT); CREATE TABLE worker_runs(id TEXT,project_id TEXT,issue_number INTEGER,session_id TEXT,started_at INTEGER,job TEXT,state TEXT,finished_at INTEGER,actor_id TEXT); CREATE TABLE events(id TEXT PRIMARY KEY,project_id TEXT,issue_number INTEGER,actor TEXT,action TEXT,data TEXT,created_at INTEGER); CREATE TABLE issue_pull_requests(project_id TEXT,issue_number INTEGER,url TEXT,added_by TEXT,purpose TEXT,created_at INTEGER); INSERT INTO issues VALUES('Atlas',4,'Repair','codex:exact',NULL,NULL,NULL);").unwrap();
        crate::issues::commits::migrate(&db).unwrap();
        let actor = json!({"id":"codex:exact","kind":"codex","session_id":"exact","machine":"remote","host":"mac.local","pid":null,"process_start":null,"cwd":"/work","source":"test"});
        db.execute(
            "INSERT INTO agents VALUES('codex:exact',?1)",
            [actor.to_string()],
        )
        .unwrap();
        let run = assigned_run(&db, "Atlas", 4, "codex:exact")
            .unwrap()
            .unwrap();
        assert_eq!(run["id"], "session:exact");
        assert_eq!(run["number"], 4);
        assert_eq!(run["standalone"], true);
        assert!(
            assigned_run(&db, "Atlas", 4, "codex:other")
                .unwrap()
                .is_none()
        );
        assert!(
            assigned_run(&db, "Atlas", 5, "codex:exact")
                .unwrap()
                .is_none()
        );
        assert!(
            referenced(&db, "mac.local", "session:exact")
                .unwrap()
                .is_some()
        );
        assert!(
            referenced(&db, "other.local", "session:exact")
                .unwrap()
                .is_none()
        );
        assert_eq!(
            saved_run(&db, "session:exact").unwrap().unwrap()["actor_id"],
            "codex:exact"
        );
        db.execute_batch("INSERT INTO worker_runs VALUES('old','Atlas',4,'exact',1,'{}','completed',2,'worker:old'); INSERT INTO worker_runs VALUES('latest','Atlas',4,'exact',3,'{}','running',NULL,'worker:latest');").unwrap();
        assert_eq!(
            assigned_run(&db, "Atlas", 4, "codex:exact")
                .unwrap()
                .unwrap()["id"],
            "latest"
        );
        assert!(referenced(&db, "mac.local", "latest").unwrap().is_some());
        assert!(referenced(&db, "other.local", "latest").unwrap().is_none());
        db.execute("UPDATE projects SET hidden_at=1", []).unwrap();
        assert!(
            assigned_run(&db, "Atlas", 4, "codex:exact")
                .unwrap()
                .is_none()
        );
        assert!(
            referenced(&db, "mac.local", "session:exact")
                .unwrap()
                .is_none()
        );
    }
    #[test]
    fn old_capture_triggers_migrate_atomically_without_inventing_origins() {
        let db = Connection::open_in_memory().unwrap();
        db.execute_batch("CREATE TABLE issues(project_id TEXT,number INTEGER); CREATE TABLE artifacts(project_id TEXT,id TEXT); CREATE TABLE worker_runs(session_id TEXT,started_at INTEGER); CREATE TABLE fleet_outbox(after_json TEXT); CREATE TRIGGER fleet_capture_issues_INSERT AFTER INSERT ON issues BEGIN INSERT INTO fleet_outbox VALUES(json_object('project_id',NEW.\"project_id\",'number',NEW.\"number\")); END; INSERT INTO issues VALUES('Old',1);").unwrap();
        migrate(&db).unwrap();
        migrate(&db).unwrap();
        assert!(
            db.query_row("SELECT origin FROM issues WHERE number=1", [], |r| r
                .get::<_, Option<String>>(0))
                .unwrap()
                .is_none()
        );
        db.execute(
            "INSERT INTO issues VALUES('New',2,?1)",
            [json!({"session_id":"exact-session"}).to_string()],
        )
        .unwrap();
        let origin:String=db.query_row("SELECT json_extract(after_json,'$.origin') FROM fleet_outbox ORDER BY rowid DESC LIMIT 1",[],|r|r.get(0)).unwrap();
        assert_eq!(
            serde_json::from_str::<Value>(&origin).unwrap()["session_id"],
            "exact-session"
        );
    }

    #[test]
    fn commit_origin_and_closed_by_resolve_agent_traces() {
        let db = Connection::open_in_memory().unwrap();
        db.execute_batch("CREATE TABLE projects(id TEXT,name TEXT,hidden_at INTEGER); INSERT INTO projects VALUES('Atlas','Atlas',NULL); CREATE TABLE issues(project_id TEXT,number INTEGER,title TEXT,assignee TEXT,closed_by TEXT,deleted_at INTEGER,origin TEXT); CREATE TABLE artifacts(project_id TEXT,title TEXT,origin TEXT); CREATE TABLE agents(id TEXT,metadata TEXT); CREATE TABLE worker_runs(id TEXT,project_id TEXT,issue_number INTEGER,session_id TEXT,started_at INTEGER,job TEXT,state TEXT,finished_at INTEGER,actor_id TEXT); CREATE TABLE events(id TEXT PRIMARY KEY,project_id TEXT,issue_number INTEGER,actor TEXT,action TEXT,data TEXT,created_at INTEGER); CREATE TABLE issue_pull_requests(project_id TEXT,issue_number INTEGER,url TEXT,added_by TEXT,purpose TEXT,created_at INTEGER);").unwrap();
        crate::issues::commits::migrate(&db).unwrap();
        let actor = json!({"id":"codex:commit-agent","kind":"codex","session_id":"commit-agent","machine":"remote","host":"mac.local","pid":null,"process_start":null,"cwd":"/work","source":"test"});
        db.execute(
            "INSERT INTO agents VALUES('codex:commit-agent',?1)",
            [actor.to_string()],
        )
        .unwrap();
        db.execute(
            "INSERT INTO issues VALUES('Atlas',10,'Main commit trace',NULL,'codex:commit-agent',NULL,NULL)",
            [],
        )
        .unwrap();
        db.execute(
            "INSERT INTO issue_commits(project_id,issue_number,sha,url,title,added_by,created_at,origin) VALUES('Atlas',10,'1111111111111111111111111111111111111111','https://github.com/o/r/commit/1111111111111111111111111111111111111111','feat: direct to main','codex:commit-agent',2,?1)",
            [json!({"session_id":"commit-agent","host":"mac.local","offset":512}).to_string()],
        )
        .unwrap();

        assert!(
            referenced(&db, "mac.local", "session:commit-agent")
                .unwrap()
                .is_some()
        );
        assert_eq!(
            assigned_run(&db, "Atlas", 10, "codex:commit-agent")
                .unwrap()
                .unwrap()["id"],
            "session:commit-agent"
        );
    }
}
