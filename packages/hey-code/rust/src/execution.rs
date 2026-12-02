//! Durable execution bindings, command receipts, and bounded transcript projection.
use super::*;
use rusqlite::Transaction;

// The importer verifies fallback identity, owner and cwd before calling this.
pub(super) fn reconcile_import_project(
    tx: &Transaction<'_>,
    thread: &str,
    target: &str,
) -> Result<bool> {
    let origin: Option<String> = tx.query_row(
        "SELECT project_id FROM threads WHERE id=?1 AND project_id!=?2 AND origin_project_id IS NULL",
        params![thread,target], |r| r.get(0),
    ).optional()?;
    let Some(origin) = origin else {
        return Ok(false);
    };
    tx.execute(
        "UPDATE threads SET origin_project_id=project_id,project_id=?2 WHERE id=?1",
        params![thread, target],
    )?;
    tx.execute("UPDATE projects SET icon_path=(SELECT icon_path FROM projects WHERE id=?2) WHERE id=?1 AND icon_path IS NULL AND (SELECT icon_path FROM projects WHERE id=?2) IS NOT NULL", params![target,origin])?;
    for project in [origin.as_str(), target] {
        tx.execute("INSERT INTO project_revisions(id,revision) VALUES(?1,(SELECT COALESCE(MAX(revision),0)+1 FROM project_revisions)) ON CONFLICT(id) DO UPDATE SET revision=excluded.revision", [project])?;
    }
    Ok(true)
}

pub(super) fn schema(tx: &Transaction<'_>) -> Result<()> {
    let has_titles: bool = tx.query_row(
        "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type='table' AND name='execution_titles')",
        [],
        |r| r.get(0),
    )?;
    tx.execute_batch("CREATE TABLE IF NOT EXISTS execution_titles (
        thread_id TEXT PRIMARY KEY REFERENCES threads(id), message TEXT NOT NULL, fallback TEXT NOT NULL, finished INTEGER NOT NULL DEFAULT 0);
        CREATE INDEX IF NOT EXISTS execution_titles_pending ON execution_titles(thread_id) WHERE finished=0;
        CREATE TABLE IF NOT EXISTS execution_targets (
        project_id TEXT PRIMARY KEY REFERENCES projects(id), host TEXT NOT NULL,
        node_id TEXT NOT NULL, cwd TEXT NOT NULL, repository TEXT NOT NULL,
        available INTEGER NOT NULL DEFAULT 1, error TEXT, local_files INTEGER NOT NULL DEFAULT 0, icon TEXT);
        CREATE TABLE IF NOT EXISTS imported_sessions (
        thread_id TEXT PRIMARY KEY REFERENCES threads(id), cwd TEXT NOT NULL, reference TEXT);
        CREATE TABLE IF NOT EXISTS executions (
        thread_id TEXT PRIMARY KEY REFERENCES threads(id), host TEXT NOT NULL, node_id TEXT NOT NULL,
        session TEXT NOT NULL, launch TEXT NOT NULL, state TEXT NOT NULL DEFAULT '{}',
        cursor INTEGER NOT NULL DEFAULT 0, assistant_id TEXT, final_id TEXT,
        requests TEXT NOT NULL DEFAULT '[]', phase TEXT, error TEXT, active INTEGER NOT NULL DEFAULT 0,
        has_more INTEGER NOT NULL DEFAULT 0, receipt_revision INTEGER NOT NULL DEFAULT 0,
        turn_failed INTEGER NOT NULL DEFAULT 0,
        UNIQUE(node_id,host,session));
        CREATE INDEX IF NOT EXISTS execution_active ON executions(thread_id) WHERE active=1;
        CREATE INDEX IF NOT EXISTS execution_provider_reference ON executions(node_id,
            coalesce(json_extract(state,'$.session.provider'),json_extract(launch,'$.resume.provider')),
            coalesce(json_extract(state,'$.session.id'),json_extract(launch,'$.resume.id')));
        CREATE TABLE IF NOT EXISTS execution_commands (
        sequence INTEGER PRIMARY KEY AUTOINCREMENT, thread_id TEXT NOT NULL REFERENCES executions(thread_id),
        request_id TEXT NOT NULL, action TEXT NOT NULL, payload TEXT NOT NULL,
        status TEXT NOT NULL DEFAULT 'pending', receipt TEXT, UNIQUE(thread_id,request_id));
        CREATE TABLE IF NOT EXISTS execution_drafts (
        thread_id TEXT PRIMARY KEY REFERENCES drafts(thread_id) ON DELETE CASCADE, request_id TEXT NOT NULL,
        FOREIGN KEY(thread_id,request_id) REFERENCES execution_commands(thread_id,request_id));
        CREATE TABLE IF NOT EXISTS execution_subagents (
        thread_id TEXT NOT NULL REFERENCES executions(thread_id), provider_id TEXT NOT NULL,
        child_id TEXT NOT NULL UNIQUE REFERENCES threads(id), parent_provider_id TEXT, run_id TEXT,
        PRIMARY KEY(thread_id,provider_id));
        CREATE INDEX IF NOT EXISTS execution_subagent_parent ON execution_subagents(thread_id,parent_provider_id);
        CREATE INDEX IF NOT EXISTS execution_subagent_provider ON execution_subagents(provider_id,thread_id);
        CREATE INDEX IF NOT EXISTS execution_pending ON execution_commands(sequence)
        WHERE status IN ('pending','queued','running','uncertain');
        CREATE INDEX IF NOT EXISTS execution_thread_pending ON execution_commands(thread_id,sequence)
        WHERE status IN ('pending','queued','running','uncertain');
        CREATE TRIGGER IF NOT EXISTS execution_target_insert AFTER INSERT ON execution_targets BEGIN
            INSERT INTO project_revisions(id,revision) VALUES(new.project_id,(SELECT COALESCE(MAX(revision),0)+1 FROM project_revisions)) ON CONFLICT(id) DO UPDATE SET revision=excluded.revision;
        END;
        CREATE TRIGGER IF NOT EXISTS execution_target_local_update AFTER UPDATE OF local_files ON execution_targets WHEN old.local_files IS NOT new.local_files BEGIN
            INSERT INTO project_revisions(id,revision) VALUES(new.project_id,(SELECT COALESCE(MAX(revision),0)+1 FROM project_revisions)) ON CONFLICT(id) DO UPDATE SET revision=excluded.revision;
        END;")?;
    let has_icon: bool = tx.query_row(
        "SELECT EXISTS(SELECT 1 FROM pragma_table_info('execution_targets') WHERE name='icon')",
        [],
        |r| r.get(0),
    )?;
    if !has_icon {
        tx.execute_batch("ALTER TABLE execution_targets ADD COLUMN icon TEXT")?;
    }
    for (column, definition) in [
        ("node_id", "TEXT NOT NULL DEFAULT ''"),
        ("ready", "INTEGER NOT NULL DEFAULT 1"),
    ] {
        let present: bool = tx.query_row(
            "SELECT EXISTS(SELECT 1 FROM pragma_table_info('imported_sessions') WHERE name=?1)",
            [column],
            |r| r.get(0),
        )?;
        if !present {
            tx.execute_batch(&format!(
                "ALTER TABLE imported_sessions ADD COLUMN {column} {definition}"
            ))?;
        }
    }
    tx.execute_batch(
        "CREATE INDEX IF NOT EXISTS execution_target_owner_cwd ON execution_targets(node_id,cwd)",
    )?;
    tx.execute_batch("CREATE TRIGGER IF NOT EXISTS execution_target_icon_update AFTER UPDATE OF icon,node_id,repository,cwd ON execution_targets
        WHEN old.icon IS NOT new.icon OR old.node_id IS NOT new.node_id OR old.repository IS NOT new.repository OR old.cwd IS NOT new.cwd BEGIN
            INSERT INTO project_revisions(id,revision) VALUES(new.project_id,(SELECT COALESCE(MAX(revision),0)+1 FROM project_revisions)) ON CONFLICT(id) DO UPDATE SET revision=excluded.revision;
        END;")?;
    let has_more: bool = tx.query_row(
        "SELECT EXISTS(SELECT 1 FROM pragma_table_info('executions') WHERE name='has_more')",
        [],
        |r| r.get(0),
    )?;
    if !has_more {
        tx.execute_batch("ALTER TABLE executions ADD COLUMN has_more INTEGER NOT NULL DEFAULT 0")?;
    }
    let receipt_revision:bool=tx.query_row("SELECT EXISTS(SELECT 1 FROM pragma_table_info('executions') WHERE name='receipt_revision')",[],|r|r.get(0))?;
    if !receipt_revision {
        tx.execute_batch(
            "ALTER TABLE executions ADD COLUMN receipt_revision INTEGER NOT NULL DEFAULT 0",
        )?;
    }
    let turn_failed: bool = tx.query_row(
        "SELECT EXISTS(SELECT 1 FROM pragma_table_info('executions') WHERE name='turn_failed')",
        [],
        |r| r.get(0),
    )?;
    if !turn_failed {
        tx.execute_batch(
            "ALTER TABLE executions ADD COLUMN turn_failed INTEGER NOT NULL DEFAULT 0",
        )?;
    }
    if !has_titles {
        let mut stmt = tx.prepare("SELECT t.id,(SELECT substr(text,1,8000) FROM messages WHERE thread_id=t.id AND kind='user' ORDER BY seq LIMIT 1) FROM executions e JOIN threads t ON t.id=e.thread_id WHERE t.title='New conversation' AND t.parent_id IS NULL")?;
        let rows = stmt
            .query_map([], |r| {
                Ok((r.get::<_, String>(0)?, r.get::<_, Option<String>>(1)?))
            })?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        for (id, text) in rows {
            if let Some(text) = text {
                first_message_title(tx, &id, &text)?;
            }
        }
    }
    Ok(())
}
fn parse(text: String) -> Value {
    serde_json::from_str(&text).unwrap_or(Value::Null)
}
fn binding(db: &Connection, id: &str) -> Result<Option<Value>> {
    Ok(db.query_row("SELECT host,node_id,session,launch,state,cursor,requests,phase,error,active,has_more,receipt_revision FROM executions WHERE thread_id=?1", [id], |r| Ok(json!({
        "threadId":id,"host":r.get::<_,String>(0)?,"nodeId":r.get::<_,String>(1)?,"session":r.get::<_,String>(2)?,
        "launch":parse(r.get(3)?),"state":parse(r.get(4)?),"cursor":r.get::<_,i64>(5)?,"requests":parse(r.get(6)?),
        "phase":r.get::<_,Option<String>>(7)?,"error":r.get::<_,Option<String>>(8)?,"active":r.get::<_,bool>(9)?,"hasMore":r.get::<_,bool>(10)?,"receiptRevision":r.get::<_,i64>(11)?
    }))).optional()?)
}
fn command(r: &rusqlite::Row<'_>) -> rusqlite::Result<Value> {
    Ok(
        json!({"threadId":r.get::<_,String>(0)?,"requestId":r.get::<_,String>(1)?,"action":r.get::<_,String>(2)?,"payload":parse(r.get(3)?),"status":r.get::<_,String>(4)?,"receipt":r.get::<_,Option<String>>(5)?.map(parse),"sequence":r.get::<_,i64>(6)?}),
    )
}
fn target(db: &Connection, id: &str) -> Result<Option<Value>> {
    Ok(db.query_row("SELECT host,node_id,cwd,repository,available,error,local_files FROM execution_targets WHERE project_id=?1",[id],|r| Ok(json!({"host":r.get::<_,String>(0)?,"nodeId":r.get::<_,String>(1)?,"cwd":r.get::<_,String>(2)?,"repository":r.get::<_,String>(3)?,"available":r.get::<_,bool>(4)?,"error":r.get::<_,Option<String>>(5)?,"localFilesAvailable":r.get::<_,bool>(6)?}))).optional()?)
}
const CONFIGURABLE_PROVIDER: &str = "SELECT EXISTS(SELECT 1 FROM threads t WHERE t.id=?1
    AND t.parent_id IS NULL AND t.status NOT IN ('starting','running','queued','waiting')
    AND coalesce(json_extract(t.goal,'$.status'),'')!='active'
    AND EXISTS(SELECT 1 FROM execution_targets e WHERE e.project_id=t.project_id)
    AND NOT EXISTS(SELECT 1 FROM executions e WHERE e.thread_id=t.id AND
        (e.phase IS NOT 'rejected' OR t.goal IS NOT NULL
        OR EXISTS(SELECT 1 FROM threads child WHERE child.parent_id=t.id)))
    AND NOT EXISTS(SELECT 1 FROM imported_sessions i WHERE i.thread_id=t.id)
    AND NOT EXISTS(SELECT 1 FROM imports i WHERE i.thread_id=t.id)
    AND NOT EXISTS(SELECT 1 FROM messages m WHERE m.thread_id=t.id))";
pub(super) fn can_configure_provider(db: &Connection, id: &str) -> Result<bool> {
    let configurable = db
        .prepare_cached(CONFIGURABLE_PROVIDER)?
        .query_row([id], |r| r.get::<_, bool>(0))?;
    if !configurable {
        return Ok(false);
    }
    let bound: bool = db.query_row(
        "SELECT EXISTS(SELECT 1 FROM executions WHERE thread_id=?1)",
        [id],
        |r| r.get(0),
    )?;
    Ok(!bound || rejected_start(db, id)?)
}
fn rejected_start(db: &Connection, id: &str) -> Result<bool> {
    Ok(db.query_row("SELECT EXISTS(SELECT 1 FROM executions e WHERE e.thread_id=?1
        AND e.state='{}' AND e.cursor=0 AND e.requests='[]' AND e.assistant_id IS NULL AND e.final_id IS NULL
        AND (e.phase IS NULL OR e.phase='rejected')
        AND NOT EXISTS(SELECT 1 FROM execution_subagents WHERE thread_id=?1)
        AND NOT EXISTS(SELECT 1 FROM execution_drafts WHERE thread_id=?1)
        AND EXISTS(SELECT 1 FROM execution_commands WHERE thread_id=?1 AND action='start')
        AND NOT EXISTS(SELECT 1 FROM execution_commands c WHERE c.thread_id=?1 AND
            (c.status!='failed' OR json_extract(c.receipt,'$.request_id') IS NOT c.request_id
            OR json_extract(c.receipt,'$.result.rejected') IS NOT 1 OR json_extract(c.receipt,'$.result.session_created') IS NOT 0)))", [id], |r| r.get(0))?)
}
fn reset_rejected_start(tx: &Transaction<'_>, id: &str) -> Result<()> {
    let exists: bool = tx.query_row(
        "SELECT EXISTS(SELECT 1 FROM executions WHERE thread_id=?1)",
        [id],
        |r| r.get(0),
    )?;
    if exists {
        if !rejected_start(tx, id)? {
            return Err("This conversation may already have an execution session".into());
        }
        // Only never-admitted commands are cached here; their authoritative
        // rejection receipts remain on the owner. Preserve the thread and its draft.
        tx.execute("DELETE FROM execution_commands WHERE thread_id=?1", [id])?;
        tx.execute("DELETE FROM executions WHERE thread_id=?1", [id])?;
        tx.execute(
            "UPDATE threads SET status='idle' WHERE id=?1 AND status!='idle'",
            [id],
        )?;
    }
    Ok(())
}
impl Store {
    pub(super) fn project_local_files(&self, project: &mut Value, id_key: &str) -> Result<()> {
        if let Some(id) = project[id_key].as_str() {
            let target: Option<(bool, Option<Value>)> = self
                .db
                .prepare_cached("SELECT local_files,node_id,repository,cwd,icon FROM execution_targets WHERE project_id=?1")?
                .query_row([id], |r| {
                    let node: String = r.get(1)?;
                    let repository: String = r.get(2)?;
                    let source = if node.is_empty() || repository.is_empty() {
                        None
                    } else {
                        Some(json!({"nodeId":node,"repository":repository,"cwd":r.get::<_,String>(3)?,"icon":r.get::<_,Option<String>>(4)?}))
                    };
                    Ok((r.get(0)?, source))
                })
                .optional()?;
            if let Some((local, source)) = target {
                project["localFilesAvailable"] = json!(local);
                if let Some(source) = source {
                    project["iconSource"] = source;
                }
            }
        }
        Ok(())
    }
    pub(super) fn execution(&mut self, v: &Value) -> Result<Value> {
        match string(v, "op")? {
            "createExecutionThread" => {
                let id = string(v, "threadId")?;
                let requested = string(v, "projectId")?;
                let updated = v["updatedAt"]
                    .as_i64()
                    .ok_or("Missing or invalid updatedAt")?;
                let tx = self
                    .db
                    .transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
                let resolved = resolve_project_ids(&tx, &[requested])?;
                let project = if resolved.iter().any(|project| project == requested) {
                    requested
                } else if resolved.len() == 1 {
                    &resolved[0]
                } else {
                    return Err("This project now belongs to multiple checkouts. Choose the project again before creating a conversation.".into());
                };
                let available:bool=tx.query_row("SELECT EXISTS(SELECT 1 FROM execution_targets WHERE project_id=?1 AND available=1)",[project],|r|r.get(0))?;
                if !available {
                    return Err("This project has no available execution host. Configure it with hey-boss first.".into());
                }
                tx.execute("INSERT INTO threads(id,project_id,title,provider,status,updated_at) VALUES(?1,?2,'New conversation','codex','idle',?3)",params![id,project,updated])?;
                tx.commit()?;
                Ok(json!({"threadId":id}))
            }
            "configureExecutionModel" => {
                let id = string(v, "threadId")?;
                let provider = string(v, "provider")?;
                let expected_provider = match v.get("expectedProvider") {
                    None => provider,
                    Some(value) => value
                        .as_str()
                        .filter(|value| ["codex", "claude"].contains(value))
                        .ok_or("Invalid expected provider")?,
                };
                let model = string(v, "model")?;
                let effort = v["effort"].as_str();
                let supported: &[&str] = if provider == "codex" {
                    &[
                        "none", "minimal", "low", "medium", "high", "xhigh", "max", "ultra",
                    ]
                } else {
                    &["low", "medium", "high", "xhigh", "max"]
                };
                // Imported local projects deliberately have no fleet node identity.
                let node = v["nodeId"].as_str().ok_or("Missing nodeId")?;
                let cwd = string(v, "cwd")?;
                if !["codex", "claude"].contains(&provider)
                    || model.is_empty()
                    || model.len() > 512
                    || model.starts_with('-')
                    || model.chars().any(|c| c.is_whitespace() || c.is_control())
                    || !v["route"].is_null()
                    || !v["effort"].is_null()
                        && !effort.is_some_and(|value| supported.contains(&value))
                {
                    return Err(
                        "Choose an exact model ID without a route and a supported reasoning effort"
                            .into(),
                    );
                }
                let tx = self
                    .db
                    .transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
                if !can_configure_provider(&tx, id)? {
                    return Err(
                        "Only a fresh, inactive chat in an execution project can change model"
                            .into(),
                    );
                }
                let current: String =
                    tx.query_row("SELECT provider FROM threads WHERE id=?1", [id], |r| {
                        r.get(0)
                    })?;
                if current != expected_provider {
                    return Err(
                        "The chat provider changed; reload its models before selecting".into(),
                    );
                }
                let same_target: bool = tx.query_row("SELECT EXISTS(SELECT 1 FROM threads t JOIN execution_targets e ON e.project_id=t.project_id WHERE t.id=?1 AND e.node_id=?2 AND e.cwd=?3 AND (e.node_id!='' OR e.host='local'))",params![id,node,cwd],|r|r.get(0))?;
                if !same_target {
                    return Err(
                        "The chat owning checkout changed; reload its models before selecting"
                            .into(),
                    );
                }
                reset_rejected_start(&tx, id)?;
                tx.execute("UPDATE threads SET provider=?2,model=?3,effort=?4,model_override=1 WHERE id=?1 AND (provider IS NOT ?2 OR model IS NOT ?3 OR effort IS NOT ?4)",params![id,provider,model,effort])?;
                tx.commit()?;
                self.thread(id)
            }
            "configureExecutionProvider" => {
                let id = string(v, "threadId")?;
                let provider = string(v, "provider")?;
                if !["codex", "claude"].contains(&provider) {
                    return Err("Unknown provider".into());
                }
                let tx = self
                    .db
                    .transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
                if !can_configure_provider(&tx, id)? {
                    return Err(
                        "Only a fresh, inactive chat in an execution project can change provider"
                            .into(),
                    );
                }
                reset_rejected_start(&tx, id)?;
                tx.execute("UPDATE threads SET provider=?2,model=NULL,effort=NULL,model_override=1 WHERE id=?1 AND provider!=?2",params![id,provider])?;
                tx.commit()?;
                self.thread(id)
            }
            "executionTargets" => {
                let items = v["items"]
                    .as_array()
                    .or_else(|| v["targets"].as_array())
                    .ok_or("Missing targets")?;
                if items.len() > 1000 {
                    return Err("Write at most 1000 targets per batch".into());
                }
                let current_ids = if let Some(value) = v.get("currentIds") {
                    let values = value
                        .as_array()
                        .ok_or("Current target identities must be an array")?;
                    let mut ids = std::collections::HashSet::with_capacity(values.len());
                    for value in values {
                        let id = value
                            .as_str()
                            .filter(|id| !id.is_empty())
                            .ok_or("Invalid current target identity")?;
                        if !ids.insert(id) {
                            return Err("Duplicate current target identity".into());
                        }
                    }
                    if items
                        .iter()
                        .any(|item| item["id"].as_str().is_none_or(|id| !ids.contains(id)))
                    {
                        return Err("Current target identities must include this batch".into());
                    }
                    Some(value.to_string())
                } else {
                    None
                };
                let tx = self.db.transaction()?;
                let mut ids = Vec::with_capacity(items.len());
                for t in items {
                    let id = string(t, "id")?;
                    let host = string(t, "host")?;
                    let node = string(t, "node_id")?;
                    let cwd = string(t, "cwd")?;
                    if !Path::new(cwd).is_absolute() {
                        return Err("Target cwd must be resolved on its owning machine".into());
                    }
                    if let Some(icon) = t.get("icon")
                        && !icon.is_null()
                        && !icon.is_string()
                    {
                        return Err("Target icon must be a string or null".into());
                    }
                    let title = t["title"].as_str().filter(|s| !s.is_empty()).unwrap_or(cwd);
                    tx.execute("INSERT INTO projects(id,title,path,environment) VALUES(?1,?2,?3,?4) ON CONFLICT(id) DO UPDATE SET title=excluded.title,path=excluded.path,environment=excluded.environment,workspace=1 WHERE title IS NOT excluded.title OR path IS NOT excluded.path OR environment IS NOT excluded.environment OR workspace=0",params![id,title,cwd,if host=="local" {""} else {host}])?;
                    tx.execute("INSERT INTO execution_targets(project_id,host,node_id,cwd,repository,available,error,local_files,icon) VALUES(?1,?2,?3,?4,?5,?6,?7,?8,?9) ON CONFLICT(project_id) DO UPDATE SET host=excluded.host,node_id=excluded.node_id,cwd=excluded.cwd,repository=excluded.repository,available=excluded.available,error=excluded.error,local_files=excluded.local_files,icon=excluded.icon WHERE host IS NOT excluded.host OR node_id IS NOT excluded.node_id OR cwd IS NOT excluded.cwd OR repository IS NOT excluded.repository OR available IS NOT excluded.available OR error IS NOT excluded.error OR local_files IS NOT excluded.local_files OR icon IS NOT excluded.icon",params![id,host,node,cwd,t["repository"].as_str().unwrap_or(""),t["available"].as_bool().unwrap_or(true),t["error"].as_str(),t["local"].as_bool().unwrap_or(false),t["icon"].as_str()])?;
                    ids.push(id);
                }
                if let Some(current_ids) = current_ids {
                    // Imported local chats have no fleet node and are independent of this inventory.
                    // Keep cached projects and immutable session bindings; only new launches are disabled.
                    tx.execute("UPDATE execution_targets SET available=0,error=?2 WHERE node_id!='' AND project_id NOT IN (SELECT value FROM json_each(?1)) AND (available!=0 OR error IS NOT ?2)",params![current_ids,"This checkout is absent from the current execution inventory."])?;
                }
                tx.commit()?;
                Ok(json!({"ids":ids}))
            }
            "executionTarget" => Ok(json!({"target":target(&self.db,string(v,"projectId")?)?})),
            "threadExecution" => {
                let id = string(v, "threadId")?;
                let owner: Option<String> = self
                    .db
                    .query_row(
                        "SELECT thread_id FROM execution_subagents WHERE child_id=?1",
                        [id],
                        |r| r.get(0),
                    )
                    .optional()?;
                Ok(json!({"execution":binding(&self.db,id)?,"ownerThreadId":owner}))
            }
            "bindExecution" => self.bind_execution(v),
            "enqueueExecution" => self.enqueue_execution(v),
            "executionCommands" => {
                let mut stmt=self.db.prepare_cached("SELECT thread_id,request_id,action,payload,status,receipt,sequence FROM execution_commands WHERE status IN ('pending','queued','running','uncertain') AND (?1 IS NULL OR thread_id=?1) AND sequence>?3 ORDER BY sequence LIMIT ?2")?;
                let rows = stmt
                    .query_map(
                        params![
                            v["threadId"].as_str(),
                            (limit(v) + 1) as i64,
                            v["after"].as_i64().unwrap_or(0)
                        ],
                        command,
                    )?
                    .collect::<std::result::Result<Vec<_>, _>>()?;
                Ok(
                    json!({"hasMore":rows.len()>limit(v),"commands":rows.into_iter().take(limit(v)).collect::<Vec<_>>()}),
                )
            }
            "executionActive" => {
                let mut stmt=self.db.prepare_cached("SELECT thread_id FROM executions WHERE active=1 AND thread_id>?1 ORDER BY thread_id LIMIT ?2")?;
                let ids = stmt
                    .query_map(
                        params![
                            v["afterThreadId"].as_str().unwrap_or(""),
                            (limit(v) + 1) as i64
                        ],
                        |r| r.get::<_, String>(0),
                    )?
                    .collect::<std::result::Result<Vec<_>, _>>()?;
                let more = ids.len() > limit(v);
                let executions = ids
                    .into_iter()
                    .take(limit(v))
                    .map(|id| binding(&self.db, &id))
                    .collect::<Result<Vec<_>>>()?;
                Ok(json!({"executions":executions,"hasMore":more}))
            }
            "executionReceipt" => {
                let id = string(v, "threadId")?;
                let request = string(v, "requestId")?;
                let tx = self.db.transaction()?;
                let known: bool = tx.query_row("SELECT EXISTS(SELECT 1 FROM execution_commands WHERE thread_id=?1 AND request_id=?2)", params![id,request], |r| r.get(0))?;
                if !known {
                    return Ok(json!({"execution":binding(&tx,id)?}));
                }
                let session: String = tx.query_row(
                    "SELECT session FROM executions WHERE thread_id=?1",
                    [id],
                    |r| r.get(0),
                )?;
                if let Some(received) = v.get("session") {
                    if received.as_str() != Some(session.as_str()) {
                        return Err("Execution receipt belongs to a different session".into());
                    }
                }
                if let Some(state) = v.get("state") {
                    if !state.is_object()
                        || v["session"] != session
                        || !v["phase"]
                            .as_str()
                            .is_some_and(|phase| !phase.is_empty() && phase != "rejected")
                    {
                        return Err(
                            "Execution receipt has an invalid current session snapshot".into()
                        );
                    }
                    // A historical rejection cannot erase a session started since then.
                    // Only seed an empty cache; event pages own subsequent state updates.
                    tx.execute("UPDATE executions SET state=?2,phase=?3,error=?4 WHERE thread_id=?1 AND state='{}'", params![id,state.to_string(),v["phase"].as_str(),v["error"].as_str()])?;
                }
                let rejected = v["receipt"]["result"]["rejected"] == true
                    && v["receipt"]["result"]["session_created"] == false;
                if rejected
                    && (v["session"] != session
                        || v["receipt"]["request_id"] != request
                        || v["receipt"]["status"] != "failed")
                {
                    return Err(
                        "Startup rejection must identify its saved request and execution session"
                            .into(),
                    );
                }
                apply_receipt(&tx, id, request, &v["receipt"])?;
                if rejected && rejected_start(&tx, id)? {
                    let error: Option<String> = tx.query_row("SELECT json_extract(receipt,'$.error') FROM execution_commands WHERE thread_id=?1 AND action='start' ORDER BY sequence DESC LIMIT 1", [id], |r| r.get(0))?;
                    tx.execute("UPDATE executions SET phase='rejected',error=?2,has_more=0,receipt_revision=receipt_revision+1 WHERE thread_id=?1", params![id,error.as_deref().unwrap_or("The execution host rejected startup")])?;
                } else {
                    tx.execute("UPDATE executions SET has_more=1,receipt_revision=receipt_revision+1 WHERE thread_id=?1",[id])?;
                }
                refresh_activity(&tx, id)?;
                tx.commit()?;
                Ok(json!({"execution":binding(&self.db,id)?}))
            }
            "executionDraftCommand" => Ok(
                json!({"command":draft_command(&self.db,string(v,"threadId")?,v["text"].as_str())?}),
            ),
            "acknowledgeExecution" => {
                let id = string(v, "threadId")?;
                let request = string(v, "requestId")?;
                let tx = self.db.transaction()?;
                let accepted:bool=tx.query_row("SELECT EXISTS(SELECT 1 FROM execution_commands WHERE thread_id=?1 AND request_id=?2 AND status IN ('queued','running','completed'))",params![id,request],|r|r.get(0))?;
                if !accepted {
                    return Err("The draft command has not been accepted".into());
                }
                let cleared = if v["clearDraft"] != false {
                    tx.execute("DELETE FROM drafts WHERE thread_id=?1 AND EXISTS(SELECT 1 FROM execution_drafts WHERE thread_id=?1 AND request_id=?2)",params![id,request])?>0
                } else {
                    false
                };
                tx.execute(
                    "DELETE FROM execution_drafts WHERE thread_id=?1 AND request_id=?2",
                    params![id, request],
                )?;
                tx.commit()?;
                Ok(json!({"cleared":cleared}))
            }
            "pendingExecutionTitles" => {
                let mut stmt = self.db.prepare_cached("SELECT j.thread_id,j.message,p.title,e.host,e.node_id FROM execution_titles j JOIN threads t ON t.id=j.thread_id JOIN projects p ON p.id=t.project_id JOIN executions e ON e.thread_id=t.id WHERE j.finished=0 ORDER BY j.thread_id LIMIT ?1")?;
                let items = stmt.query_map([limit(v) as i64], |r| Ok(json!({"threadId":r.get::<_,String>(0)?,"text":r.get::<_,String>(1)?,"projectTitle":r.get::<_,String>(2)?,"host":r.get::<_,String>(3)?,"nodeId":r.get::<_,String>(4)?})))?.collect::<rusqlite::Result<Vec<_>>>()?;
                Ok(json!({"items":items}))
            }
            "completeExecutionTitle" => {
                let id = string(v, "threadId")?;
                let tx = self.db.transaction()?;
                if let Some(title) = v["title"].as_str() {
                    let title = title.split_whitespace().collect::<Vec<_>>().join(" ");
                    if title.is_empty() || title.chars().count() > 120 {
                        return Err("Invalid generated title".into());
                    }
                    tx.execute("UPDATE threads SET title=?2 WHERE id=?1 AND title=(SELECT fallback FROM execution_titles WHERE thread_id=?1 AND finished=0)", params![id,title])?;
                }
                tx.execute(
                    "UPDATE execution_titles SET finished=1,message='' WHERE thread_id=?1",
                    [id],
                )?;
                tx.commit()?;
                self.thread(id)
            }
            "applyExecutionEvents" => self.apply_execution_events(v),
            _ => unreachable!(),
        }
    }
    fn bind_execution(&mut self, v: &Value) -> Result<Value> {
        let id = string(v, "threadId")?;
        if let Some(execution) = binding(&self.db, id)? {
            return Ok(json!({"execution":execution}));
        }
        let session = string(v, "session")?;
        if session.len() > 512 || session.chars().any(char::is_control) {
            return Err("Invalid execution session".into());
        }
        let tx = self
            .db
            .transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let (project, provider, model, effort, overridden,parent): (
            String,
            String,
            Option<String>,
            Option<String>,
            bool,
            Option<String>,
        ) = tx.query_row(
            "SELECT project_id,provider,model,effort,model_override,parent_id FROM threads WHERE id=?1",
            [id],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?,r.get(5)?)),
        )?;
        if effort.is_some() && overridden && !["codex", "claude"].contains(&provider.as_str()) {
            return Err("This provider does not support a reasoning effort selection".into());
        }
        let imported: Option<(String, Option<String>, String, bool)> = tx
            .query_row(
                "SELECT cwd,reference,node_id,ready FROM imported_sessions WHERE thread_id=?1",
                [id],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
            )
            .optional()?;
        if parent.is_some() && imported.is_none() {
            return Err("This subagent has no independently verified resume identity".into());
        }
        let (host, node, cwd, resume) = if let Some((cwd, reference, node, ready)) = imported {
            if !ready {
                return Err("This conversation is still importing its history. Finish the import before resuming it.".into());
            }
            let reference = reference
                .ok_or("This imported subagent cannot be resumed as its parent session")?;
            (
                if node.is_empty() {
                    "local".to_owned()
                } else {
                    node.clone()
                },
                node,
                cwd,
                parse(reference),
            )
        } else {
            let t = target(&tx, &project)?
                .ok_or("Select a configured execution project before starting this chat")?;
            if !t["available"].as_bool().unwrap_or(false) {
                return Err(t["error"]
                    .as_str()
                    .unwrap_or("The execution host is unavailable")
                    .into());
            }
            let node = t["nodeId"].as_str().unwrap_or("");
            let host = if node.is_empty() {
                string(&t, "host")?
            } else {
                node
            };
            (
                host.to_owned(),
                node.to_owned(),
                string(&t, "cwd")?.to_owned(),
                Value::Null,
            )
        };
        if !Path::new(&cwd).is_absolute() {
            return Err("Execution cwd must be absolute on its owning machine".into());
        }
        let mut launch = json!({"provider":provider,"cwd":cwd});
        if let Some(model) = model {
            launch["model"] = json!({"id":model});
        }
        if provider == "codex" || provider == "claude" && overridden {
            if let Some(effort) = effort {
                launch["effort"] = json!(effort);
            }
        }
        if !resume.is_null() {
            launch["resume"] = resume;
        }
        tx.execute(
            "INSERT INTO executions(thread_id,host,node_id,session,launch) VALUES(?1,?2,?3,?4,?5)",
            params![id, host, node, session, launch.to_string()],
        )?;
        tx.commit()?;
        Ok(json!({"execution":binding(&self.db,id)?}))
    }
    fn enqueue_execution(&mut self, v: &Value) -> Result<Value> {
        let id = string(v, "threadId")?;
        let request = string(v, "requestId")?;
        let action = string(v, "action")?;
        if ![
            "start",
            "prompt",
            "steer",
            "queue",
            "interrupt",
            "decide",
            "input",
            "goal",
            "stop",
        ]
        .contains(&action)
        {
            return Err("Unknown execution action".into());
        }
        let payload = v["payload"]
            .as_object()
            .ok_or("Command payload must be an object")?;
        if ["kind", "host", "session", "action", "request_id", "id"]
            .iter()
            .any(|k| payload.contains_key(*k))
        {
            return Err("Command payload contains reserved routing fields".into());
        }
        let payload = Value::Object(payload.clone()).to_string();
        if payload.len() > 8 * 1024 * 1024 {
            return Err("Command payload exceeds 8 MiB".into());
        }
        let tx = self
            .db
            .transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let old=tx.query_row("SELECT thread_id,request_id,action,payload,status,receipt,sequence FROM execution_commands WHERE thread_id=?1 AND request_id=?2",params![id,request],command).optional()?;
        if let Some(old) = old {
            if old["action"] != action || old["payload"].to_string() != payload {
                return Err("Request identity already belongs to a different command".into());
            }
            return Ok(json!({"command":old}));
        }
        let user_command = ["prompt", "steer", "queue"].contains(&action);
        if user_command
            && let Some(text) = v["payload"]["text"].as_str()
            && let Some(saved) = draft_command(&tx, id, Some(text))?
        {
            return Ok(json!({"command":saved}));
        }
        tx.execute("INSERT INTO execution_commands(thread_id,request_id,action,payload) VALUES(?1,?2,?3,?4)",params![id,request,action,payload])?;
        if action == "start" {
            tx.execute("UPDATE executions SET phase=NULL,error=NULL WHERE thread_id=?1 AND phase='rejected'", [id])?;
        }
        if user_command && let Some(text) = v["payload"]["text"].as_str() {
            tx.execute("INSERT INTO execution_drafts(thread_id,request_id) SELECT thread_id,?2 FROM drafts WHERE thread_id=?1 AND text=?3 ON CONFLICT(thread_id) DO NOTHING",params![id,request,text])?;
        }
        if user_command && let Some(text) = v["payload"]["text"].as_str() {
            first_message_title(&tx, id, text)?;
        }
        refresh_activity(&tx, id)?;
        let result=tx.query_row("SELECT thread_id,request_id,action,payload,status,receipt,sequence FROM execution_commands WHERE thread_id=?1 AND request_id=?2",params![id,request],command)?;
        tx.commit()?;
        Ok(json!({"command":result}))
    }
    fn apply_execution_events(&mut self, v: &Value) -> Result<Value> {
        let id = string(v, "threadId")?;
        let response = &v["response"];
        let events = response["events"]
            .as_array()
            .ok_or("Missing execution events")?;
        if events.len() > 200 {
            return Err("Apply at most 200 execution events per batch".into());
        }
        if events.is_empty() && response["has_more"] == false && response["state"].is_object() {
            // A quiet poll must not compete with writers. Read the returned binding and
            // its reconciliation inputs from one snapshot; never upgrade this transaction.
            let tx = self
                .db
                .transaction_with_behavior(rusqlite::TransactionBehavior::Deferred)?;
            if let Some(current) = binding(&tx, id)?
                && current["hasMore"] == false
                && response["cursor"].as_i64().is_some()
                && ["session", "cursor", "state", "phase", "error"]
                    .iter()
                    .all(|key| response[*key] == current[*key])
                && let (Some(requests), Some(pending)) = (
                    current["requests"].as_array(),
                    response["state"]["pending_requests"].as_array(),
                )
                && requests
                    .iter()
                    .all(|request| pending.contains(&request["id"]))
                && !(session_model(&response["state"]["session"]).is_some()
                    && tx
                        .query_row(
                            "SELECT model IS NULL AND provider=?2 FROM threads WHERE id=?1",
                            params![id, response["state"]["session"]["provider"].as_str()],
                            |r| r.get::<_, Option<bool>>(0),
                        )?
                        .unwrap_or(false))
            {
                tx.commit()?;
                return Ok(json!({"execution":current,"applied":0}));
            }
        }
        let tx = self
            .db
            .transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let session: String = tx.query_row(
            "SELECT session FROM executions WHERE thread_id=?1",
            [id],
            |r| r.get(0),
        )?;
        if response["session"] != session {
            return Err("Execution response belongs to a different session".into());
        }
        let (mut cursor, mut assistant, mut final_id, requests,receipt_revision): (
            i64,
            Option<String>,
            Option<String>,
            String,
            i64,
        ) = tx.query_row(
            "SELECT cursor,assistant_id,final_id,requests,receipt_revision FROM executions WHERE thread_id=?1",
            [id],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?,r.get(4)?)),
        )?;
        let saved_cursor = cursor;
        let mut requests = serde_json::from_str::<Vec<Value>>(&requests)?;
        let mut applied = 0;
        let mut delta: Option<(i64, String)> = None;
        for envelope in events {
            let sequence = envelope["sequence"]
                .as_i64()
                .filter(|s| *s > 0)
                .ok_or("Invalid event sequence")?;
            if sequence <= cursor {
                continue;
            }
            if sequence != cursor + 1 {
                return Err("Execution events contain a gap; fetch from the saved cursor".into());
            }
            if let Some(text) = envelope["event"]["TextDelta"]["text"].as_str() {
                delta
                    .get_or_insert_with(|| (sequence, String::new()))
                    .1
                    .push_str(text);
            } else {
                if let Some((first, text)) = delta.take() {
                    let event = &envelope["event"];
                    if event.as_object().is_some_and(|fields| fields.len() == 1)
                        && event["Message"]["role"] == "assistant"
                        && event["Message"]["text"].is_string()
                    {
                        // The full message replaces these fragments in this transaction.
                        // Reserve the same block ID without indexing an unseen intermediate body.
                        assistant.get_or_insert_with(|| format!("execution:assistant:{first}"));
                    } else {
                        project_event(
                            &tx,
                            id,
                            first,
                            None,
                            &json!({"TextDelta":{"text":text}}),
                            &mut assistant,
                            &mut final_id,
                            &mut requests,
                        )?;
                    }
                }
                project_event(
                    &tx,
                    id,
                    sequence,
                    envelope["timestamp"].as_i64(),
                    &envelope["event"],
                    &mut assistant,
                    &mut final_id,
                    &mut requests,
                )?;
            }
            cursor = sequence;
            applied += 1;
        }
        if let Some((first, text)) = delta {
            project_event(
                &tx,
                id,
                first,
                None,
                &json!({"TextDelta":{"text":text}}),
                &mut assistant,
                &mut final_id,
                &mut requests,
            )?;
        }
        if let Some(remote_cursor) = response["cursor"].as_i64() {
            if remote_cursor > cursor {
                return Err("Event cursor advances beyond supplied events".into());
            }
        }
        let previous: String = tx.query_row(
            "SELECT state FROM executions WHERE thread_id=?1",
            [id],
            |r| r.get(0),
        )?;
        let fresh = response["cursor"]
            .as_i64()
            .is_none_or(|c| c >= saved_cursor);
        let state = response
            .get("state")
            .filter(|s| s.is_object() && fresh)
            .cloned()
            .unwrap_or_else(|| parse(previous));
        // Snapshot state can be ahead of this bounded page. Keep payloads only while
        // their request still exists; later pages will supply any unseen live request.
        if response["has_more"] != true
            && fresh
            && let Some(pending) = state["pending_requests"].as_array()
        {
            requests.retain(|r| pending.contains(&r["id"]));
        }
        // Only an event page fetched after the latest external receipt can acknowledge
        // its recovery marker. Journal Command events already belong to this page.
        let receipts_observed = match v.get("receiptRevision") {
            None => receipt_revision == 0,
            Some(revision) => revision.as_i64() == Some(receipt_revision),
        };
        let has_more = response["cursor"]
            .as_i64()
            .and(response["has_more"].as_bool())
            .filter(|more| *more || receipts_observed);
        tx.execute("UPDATE executions SET cursor=?2,assistant_id=?3,final_id=?4,requests=?5,state=?6,phase=CASE WHEN ?9 THEN coalesce(?7,phase) ELSE phase END,error=CASE WHEN ?9 THEN ?8 ELSE error END,has_more=CASE WHEN ?9 THEN coalesce(?10,has_more) ELSE has_more END WHERE thread_id=?1",params![id,cursor,assistant,final_id,serde_json::to_string(&requests)?,state.to_string(),response["phase"].as_str(),response["error"].as_str(),fresh,has_more])?;
        project_session_model(&tx, id, &state["session"])?;
        refresh_activity(&tx, id)?;
        if let Some(goal) = state.get("goal").filter(|g| g.is_object()) {
            tx.execute(
                "UPDATE threads SET goal=?2 WHERE id=?1 AND goal IS NOT ?2",
                params![id, goal.to_string()],
            )?;
        }
        if applied > 0 {
            tx.execute(
                "UPDATE threads SET updated_at=unixepoch() WHERE id=?1",
                [id],
            )?;
        }
        tx.commit()?;
        Ok(json!({"execution":binding(&self.db,id)?,"applied":applied}))
    }
}
fn draft_command(db: &Connection, id: &str, text: Option<&str>) -> Result<Option<Value>> {
    Ok(db.query_row("SELECT c.thread_id,c.request_id,c.action,c.payload,c.status,c.receipt,c.sequence FROM execution_drafts d JOIN drafts draft ON draft.thread_id=d.thread_id JOIN execution_commands c ON c.thread_id=d.thread_id AND c.request_id=d.request_id WHERE d.thread_id=?1 AND (?2 IS NULL OR draft.text=?2)",params![id,text],command).optional()?)
}
fn refresh_activity(tx: &Transaction<'_>, id: &str) -> Result<()> {
    let (state, waiting, has_more, turn_failed, rejected): (String, bool, bool, bool, bool) = tx.query_row(
        "SELECT state,json_array_length(requests)>0,has_more,turn_failed,phase IS 'rejected' FROM executions WHERE thread_id=?1",
        [id],
        |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?)),
    )?;
    let state = parse(state);
    // Preserve the exact partial-index predicate, then exclude uncertain deliveries.
    let queued:bool=tx.query_row("SELECT EXISTS(SELECT 1 FROM execution_commands WHERE thread_id=?1 AND status IN ('pending','queued','running','uncertain') AND status!='uncertain')",[id],|r|r.get(0))?;
    let active = has_more
        || queued
        || (state["outcome_uncertain"] != true
            && state["stopped"] != true
            && (state["turn"].is_string() || waiting || state["goal"]["status"] == "active"));
    let status = if rejected || state["outcome_uncertain"] == true {
        "failed"
    } else if waiting {
        "waiting"
    } else if state["turn"].is_string() {
        "running"
    } else if queued {
        "queued"
    } else if turn_failed {
        "failed"
    } else {
        "idle"
    };
    tx.execute(
        "UPDATE executions SET active=?2 WHERE thread_id=?1 AND active IS NOT ?2",
        params![id, active],
    )?;
    tx.execute(
        "UPDATE threads SET status=?2 WHERE id=?1 AND status IS NOT ?2",
        params![id, status],
    )?;
    Ok(())
}
fn put(
    tx: &Transaction<'_>,
    thread: &str,
    id: &str,
    kind: &str,
    text: &str,
    status: &str,
    timestamp: Option<i64>,
) -> Result<()> {
    tx.execute("INSERT INTO messages(thread_id,item_id,kind,text,text_chars,status,created_at,turn_id) VALUES(?1,?2,?3,?4,?5,?6,?7,(SELECT id FROM work_turns WHERE thread_id=?1 ORDER BY rowid DESC LIMIT 1)) ON CONFLICT(thread_id,item_id) DO UPDATE SET kind=excluded.kind,text=excluded.text,text_chars=excluded.text_chars,status=excluded.status,revision=messages.revision+1 WHERE kind IS NOT excluded.kind OR text IS NOT excluded.text OR status IS NOT excluded.status",params![thread,id,kind,text,text.chars().count() as i64,status,timestamp])?;
    Ok(())
}
fn apply_receipt(tx: &Transaction<'_>, id: &str, request: &str, receipt: &Value) -> Result<()> {
    let status = string(receipt, "status")?;
    if ![
        "pending",
        "queued",
        "running",
        "completed",
        "failed",
        "uncertain",
        "cancelled",
    ]
    .contains(&status)
    {
        return Err("Invalid command receipt status".into());
    }
    if let Some(receipt_id) = receipt["request_id"].as_str() {
        if receipt_id != request {
            return Err("Receipt belongs to a different request".into());
        }
    }
    let previous: Option<String> = tx
        .query_row(
            "SELECT status FROM execution_commands WHERE thread_id=?1 AND request_id=?2",
            params![id, request],
            |r| r.get(0),
        )
        .optional()?;
    if previous
        .as_deref()
        .is_some_and(|old| ["completed", "failed", "cancelled"].contains(&old) && old != status)
    {
        return Ok(());
    }
    tx.execute("UPDATE execution_commands SET status=?3,receipt=?4 WHERE thread_id=?1 AND request_id=?2 AND (status NOT IN ('completed','failed','cancelled') OR status=?3)",params![id,request,status,receipt.to_string()])?;
    if ["failed", "cancelled"].contains(&status) {
        tx.execute(
            "DELETE FROM execution_drafts WHERE thread_id=?1 AND request_id=?2",
            params![id, request],
        )?;
    }
    tx.execute("UPDATE messages SET status=?3,revision=revision+1 WHERE thread_id=?1 AND item_id=?2 AND status IS NOT ?3 AND status NOT IN ('','failed','cancelled')",params![id,format!("execution:user:{request}"),if status=="completed" {""} else {status}])?;
    Ok(())
}
fn first_message_title(tx: &Transaction<'_>, id: &str, text: &str) -> Result<()> {
    let title: String = text
        .split_whitespace()
        .flat_map(|word| word.chars().chain(std::iter::once(' ')))
        .take(120)
        .collect::<String>()
        .trim_end()
        .to_owned();
    if title.is_empty() {
        return Ok(());
    }
    let changed = tx.execute("UPDATE threads SET title=?2 WHERE id=?1 AND title='New conversation' AND parent_id IS NULL AND NOT EXISTS(SELECT 1 FROM imported_sessions WHERE thread_id=?1) AND NOT EXISTS(SELECT 1 FROM execution_titles WHERE thread_id=?1)",params![id,title])?;
    if changed > 0 {
        tx.execute(
            "INSERT INTO execution_titles(thread_id,message,fallback) VALUES(?1,?2,?3)",
            params![id, text.chars().take(8000).collect::<String>(), title],
        )?;
    }
    Ok(())
}

fn session_model(reference: &Value) -> Option<&str> {
    if !reference["model"]["route"].is_null() {
        return None;
    }
    reference["model"]["id"].as_str().filter(|id| {
        !id.is_empty()
            && id.len() <= 512
            && !id.starts_with('-')
            && !id.chars().any(|c| c.is_whitespace() || c.is_control())
    })
}
fn project_session_model(tx: &Transaction<'_>, thread: &str, reference: &Value) -> Result<()> {
    if let Some(model) = session_model(reference) {
        tx.execute(
            "UPDATE threads SET model=?2 WHERE id=?1 AND model IS NULL AND provider=?3",
            params![thread, model, reference["provider"].as_str()],
        )?;
    }
    Ok(())
}
fn project_event(
    tx: &Transaction<'_>,
    thread: &str,
    sequence: i64,
    timestamp: Option<i64>,
    event: &Value,
    assistant: &mut Option<String>,
    final_id: &mut Option<String>,
    requests: &mut Vec<Value>,
) -> Result<()> {
    if let Some(reference) = event.get("Session").filter(|r| r.is_object()) {
        project_session_model(tx, thread, reference)?;
        tx.execute(
            "UPDATE executions SET state=json_set(state,'$.session',json(?2)) WHERE thread_id=?1",
            params![thread, reference.to_string()],
        )?;
    }
    if let Some(child) = event.get("Subagent") {
        project_subagent(tx, thread, child)?;
    }
    if let Some(turn) = event.get("TurnStarted") {
        tx.execute("INSERT INTO work_turns(thread_id,id,started_at) VALUES(?1,?2,?3) ON CONFLICT DO NOTHING",params![thread,turn["id"].as_str().map(str::to_owned).unwrap_or_else(||format!("execution:turn:{sequence}")),timestamp])?;
        *assistant = None;
        *final_id = None;
        tx.execute(
            "UPDATE executions SET turn_failed=0 WHERE thread_id=?1 AND turn_failed!=0",
            [thread],
        )?;
    }
    if let Some(delta) = event.get("TextDelta") {
        let id = assistant.get_or_insert_with(|| format!("execution:assistant:{sequence}"));
        let text = delta["text"].as_str().ok_or("Invalid text delta")?;
        tx.execute("INSERT INTO messages(thread_id,item_id,kind,text,text_chars,status,created_at,turn_id) VALUES(?1,?2,'assistant',?3,?4,'streaming',?5,(SELECT id FROM work_turns WHERE thread_id=?1 ORDER BY rowid DESC LIMIT 1)) ON CONFLICT(thread_id,item_id) DO UPDATE SET text=text||excluded.text,text_chars=text_chars+excluded.text_chars,revision=revision+1",params![thread,id.as_str(),text,text.chars().count() as i64,timestamp])?;
        *final_id = Some(id.clone());
    }
    if let Some(message) = event.get("Message") {
        let role = string(message, "role")?;
        let text = message["text"].as_str().ok_or("Invalid message text")?;
        if role == "assistant" {
            let id = assistant
                .take()
                .unwrap_or_else(|| format!("execution:assistant:{sequence}"));
            put(tx, thread, &id, "assistant", text, "", timestamp)?;
            *final_id = Some(id);
        } else if role == "user" {
            let id = message["request_id"]
                .as_str()
                .map(|r| format!("execution:user:{r}"))
                .unwrap_or_else(|| format!("execution:user:{sequence}"));
            put(
                tx,
                thread,
                &id,
                "user",
                text,
                message["status"].as_str().unwrap_or(""),
                timestamp,
            )?;
        }
    }
    if let Some(tool) = event.get("ToolStarted") {
        let id = format!("execution:tool:{}", string(tool, "id")?);
        let text = format!(
            "{}\n{}",
            tool["name"].as_str().unwrap_or("Tool"),
            tool["input"]
        );
        tx.execute("INSERT INTO messages(thread_id,item_id,kind,text,text_chars,status,created_at,turn_id,tool_name,tool_input) VALUES(?1,?2,'tool',?3,?4,'running',?5,(SELECT id FROM work_turns WHERE thread_id=?1 ORDER BY rowid DESC LIMIT 1),?6,?7)
            ON CONFLICT(thread_id,item_id) DO UPDATE SET text=excluded.text,text_chars=excluded.text_chars,status=excluded.status,tool_name=excluded.tool_name,tool_input=excluded.tool_input,revision=messages.revision+1",params![thread,id,text,text.chars().count() as i64,timestamp,tool["name"].as_str(),tool["input"].to_string()])?;
        *assistant = None;
    }
    if let Some(tool) = event.get("ToolCompleted") {
        let id = format!("execution:tool:{}", string(tool, "id")?);
        let text = tool["output"]
            .as_str()
            .map(str::to_owned)
            .unwrap_or_else(|| tool["output"].to_string());
        put(
            tx,
            thread,
            &id,
            "tool",
            &text,
            if tool["failed"] == true {
                "failed"
            } else {
                "completed"
            },
            timestamp,
        )?;
    }
    for (tag, kind) in [("Approval", "approval"), ("Input", "input")] {
        if let Some(request) = event.get(tag) {
            let id = string(request, "id")?;
            requests.retain(|r| r["id"] != id);
            requests.push(json!({"id":id,"kind":kind,"payload":request["payload"],"approvalKind":request["kind"]}));
        }
    }
    if let Some(cancelled) = event.get("RequestCancelled") {
        requests.retain(|r| r["id"] != cancelled["id"]);
    }
    if let Some(turn) = event.get("TurnCompleted") {
        tx.execute("UPDATE work_turns SET completed_at=?3,status=?4 WHERE thread_id=?1 AND id=coalesce(?2,(SELECT id FROM work_turns WHERE thread_id=?1 ORDER BY rowid DESC LIMIT 1))",params![thread,turn["id"].as_str(),timestamp,turn["status"].as_str().unwrap_or("Completed").to_lowercase()])?;
        let failed = turn["status"] == "Failed";
        let status = if failed { "failed" } else { "" };
        let mut output = turn["output"].as_str().unwrap_or("");
        let block = assistant.take().or_else(|| final_id.clone());
        if failed && output.is_empty() {
            let has_text = if let Some(block) = &block {
                tx.query_row(
                    "SELECT text_chars>0 FROM messages WHERE thread_id=?1 AND item_id=?2",
                    params![thread, block],
                    |r| r.get::<_, bool>(0),
                )?
            } else {
                false
            };
            if !has_text {
                output = "Agent turn failed.";
            }
        }
        tx.execute(
            "UPDATE executions SET turn_failed=?2 WHERE thread_id=?1 AND turn_failed IS NOT ?2",
            params![thread, failed],
        )?;
        if let Some(block) = block {
            if !output.is_empty() {
                put(tx, thread, &block, "assistant", output, status, timestamp)?;
            } else {
                tx.execute("UPDATE messages SET status=?3,revision=revision+1 WHERE thread_id=?1 AND item_id=?2 AND status IS NOT ?3",params![thread,block,status])?;
            }
        } else if !output.is_empty() {
            put(
                tx,
                thread,
                &format!("execution:assistant:{sequence}"),
                "assistant",
                output,
                status,
                timestamp,
            )?;
        }
        if let Some(id) = final_id.as_ref() {
            tx.execute("UPDATE messages SET completed_at=?3,revision=revision+1 WHERE thread_id=?1 AND item_id=?2 AND completed_at IS NOT ?3",params![thread,id,timestamp])?;
        }
        *final_id = None;
        requests.clear();
    }
    if let Some(goal) = event.get("Goal") {
        if goal.is_object() {
            tx.execute(
                "UPDATE threads SET goal=?2 WHERE id=?1",
                params![thread, goal.to_string()],
            )?;
        }
    }
    if let Some(receipt) = event.get("Command") {
        if let Some(request) = receipt["request_id"].as_str() {
            apply_receipt(tx, thread, request, receipt)?;
        }
    }
    if let Some(tool) = event.get("ToolCompleted") {
        tx.execute("UPDATE messages SET completed_at=?3,revision=revision+1 WHERE thread_id=?1 AND item_id=?2 AND completed_at IS NOT ?3",params![thread,format!("execution:tool:{}",string(tool,"id")?),timestamp])?;
    }
    if event.get("Message").is_some() || event.get("TurnCompleted").is_some() {
        if let Some(id) = final_id.as_ref() {
            tx.execute("UPDATE messages SET completed_at=?3,revision=revision+1 WHERE thread_id=?1 AND item_id=?2 AND completed_at IS NOT ?3",params![thread,id,timestamp])?;
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    fn creation_store(local: bool) -> (Store, String) {
        let mut s = Store::open(Path::new(":memory:")).unwrap();
        let origin = if local {
            "local:/work/repo".to_owned()
        } else {
            format!("remote:project:{}", json!(["owner", "/work/repo"]))
        };
        s.call(&json!({"op":"executionTargets","items":[{"id":"canonical","host":if local {"local"} else {"server"},"node_id":"owner","cwd":"/work/repo","local":local}]})).unwrap();
        s.call(&json!({"op":"write","projects":[{"id":origin,"title":"Saved project","path":"/work/repo"}],"threads":[{"id":"saved","projectId":origin,"title":"Saved history","provider":"claude"}],"drafts":[{"threadId":"saved","text":"Unsent draft"}]})).unwrap();
        s.db.execute("INSERT INTO execution_targets(project_id,host,node_id,cwd,repository,local_files) VALUES(?1,?2,?3,'/work/repo','',?4)",params![origin,if local {"local"} else {"server"},if local {""} else {"owner"},local]).unwrap();
        let tx = s.db.transaction().unwrap();
        assert!(reconcile_import_project(&tx, "saved", "canonical").unwrap());
        tx.commit().unwrap();
        (s, origin)
    }
    #[test]
    fn create_execution_thread_resolves_hidden_local_and_remote_origins_without_binding() {
        for local in [true, false] {
            let (mut s, origin) = creation_store(local);
            assert_eq!(s.call(&json!({"op":"createExecutionThread","threadId":"new","projectId":origin,"updatedAt":123})).unwrap(),json!({"threadId":"new"}));
            let actual:(String,String,String,String,i64,Option<String>)=s.db.query_row("SELECT project_id,title,provider,status,updated_at,origin_project_id FROM threads WHERE id='new'",[],|r|Ok((r.get(0)?,r.get(1)?,r.get(2)?,r.get(3)?,r.get(4)?,r.get(5)?))).unwrap();
            assert_eq!(
                actual,
                (
                    "canonical".into(),
                    "New conversation".into(),
                    "codex".into(),
                    "idle".into(),
                    123,
                    None
                )
            );
            for table in ["executions", "execution_commands", "execution_subagents"] {
                assert_eq!(
                    s.db.query_row(&format!("SELECT count(*) FROM {table}"), [], |r| r
                        .get::<_, i64>(0))
                        .unwrap(),
                    0
                );
            }
            assert_eq!(
                s.db.query_row(
                    "SELECT count(*) FROM threads WHERE project_id=?1",
                    [origin],
                    |r| r.get::<_, i64>(0)
                )
                .unwrap(),
                0,
                "Creating a chat cannot resurrect the hidden fallback"
            );
        }
    }
    #[test]
    fn create_execution_thread_rejects_offline_canonical_instead_of_using_legacy_local_target() {
        let (mut s, origin) = creation_store(true);
        s.db.execute(
            "UPDATE execution_targets SET available=0 WHERE project_id='canonical'",
            [],
        )
        .unwrap();
        let error=s.call(&json!({"op":"createExecutionThread","threadId":"new","projectId":origin,"updatedAt":1})).unwrap_err().to_string();
        assert_eq!(
            error,
            "This project has no available execution host. Configure it with hey-boss first."
        );
        assert_eq!(
            s.db.query_row("SELECT count(*) FROM threads WHERE id='new'", [], |r| r
                .get::<_, i64>(0))
                .unwrap(),
            0
        );
        assert_eq!(target(&s.db, &origin).unwrap().unwrap()["available"], true);
    }
    #[test]
    fn create_execution_thread_requires_unambiguous_destination_but_retains_partial_origin() {
        let (mut s, origin) = creation_store(true);
        s.call(&json!({"op":"executionTargets","items":[{"id":"other","host":"server","node_id":"other-owner","cwd":"/other/repo"}]})).unwrap();
        s.call(&json!({"op":"write","threads":[{"id":"second","projectId":origin,"title":"Other owner's history","provider":"codex"}]})).unwrap();
        let tx = s.db.transaction().unwrap();
        assert!(reconcile_import_project(&tx, "second", "other").unwrap());
        tx.commit().unwrap();
        let request = json!({"op":"createExecutionThread","threadId":"new","projectId":origin,"updatedAt":99});
        assert!(
            s.call(&request)
                .unwrap_err()
                .to_string()
                .contains("Choose the project again")
        );
        assert_eq!(
            s.db.query_row("SELECT count(*) FROM threads WHERE id='new'", [], |r| r
                .get::<_, i64>(0))
                .unwrap(),
            0
        );
        s.call(&json!({"op":"write","threads":[{"id":"remaining","projectId":origin,"title":"Unverified history","provider":"codex"}]})).unwrap();
        s.call(&request).unwrap();
        assert_eq!(
            s.db.query_row("SELECT project_id FROM threads WHERE id='new'", [], |r| {
                r.get::<_, String>(0)
            })
            .unwrap(),
            origin
        );
    }
    #[test]
    fn create_execution_thread_collision_and_invalid_input_preserve_existing_chat() {
        let (mut s, origin) = creation_store(true);
        let before = s.call(&json!({"op":"thread","id":"saved"})).unwrap();
        let count = s.db.total_changes();
        assert!(s.call(&json!({"op":"createExecutionThread","threadId":"saved","projectId":origin,"updatedAt":999})).is_err());
        assert_eq!(s.db.total_changes(), count);
        assert_eq!(
            s.call(&json!({"op":"thread","id":"saved"})).unwrap(),
            before
        );
        assert_eq!(
            s.call(&json!({"op":"draft","threadId":"saved"})).unwrap()["text"],
            "Unsent draft"
        );
        assert!(s.call(&json!({"op":"createExecutionThread","threadId":"bad","projectId":origin,"updatedAt":"today"})).is_err());
        assert!(s.call(&json!({"op":"createExecutionThread","threadId":"missing","projectId":"missing","updatedAt":1})).is_err());
        assert_eq!(
            s.db.query_row("SELECT count(*) FROM threads", [], |r| r.get::<_, i64>(0))
                .unwrap(),
            1
        );
    }
    fn setup() -> Store {
        let mut s = Store::open(Path::new(":memory:")).unwrap();
        s.call(&json!({"op":"executionTargets","items":[{"id":"target","host":"local","node_id":"server-node","cwd":"/srv/repo","repository":"owner/repo","title":"Repo"}]})).unwrap();
        s.call(&json!({"op":"write","threads":[{"id":"t","projectId":"target","provider":"codex","title":"Chat"}]})).unwrap();
        s.call(&json!({"op":"bindExecution","threadId":"t","session":"owned-chat"}))
            .unwrap();
        s
    }
    fn startup_rejection() -> Value {
        json!({"op":"executionReceipt","threadId":"t","session":"owned-chat","requestId":"start","receipt":{"request_id":"start","status":"failed","result":{"rejected":true,"session_created":false},"error":"The checkout is missing"}})
    }
    #[test]
    fn first_sent_message_titles_once_and_generated_results_preserve_later_renames() {
        for outcome in ["success", "failure", "renamed"] {
            let mut s = setup();
            s.db.execute("UPDATE threads SET title='New conversation'", [])
                .unwrap();
            let send = json!({"op":"enqueueExecution","threadId":"t","requestId":"first","action":"prompt","payload":{"text":"  Make long\nchats faster  "}});
            s.call(&send).unwrap();
            s.call(&send).unwrap();
            assert_eq!(
                s.call(&json!({"op":"thread","id":"t"})).unwrap()["thread"]["title"],
                "Make long chats faster"
            );
            let pending = s.call(&json!({"op":"pendingExecutionTitles"})).unwrap();
            assert_eq!(pending["items"].as_array().unwrap().len(), 1);
            assert_eq!(pending["items"][0]["text"], "  Make long\nchats faster  ");
            s.call(&json!({"op":"enqueueExecution","threadId":"t","requestId":"second","action":"prompt","payload":{"text":"Different follow-up"}})).unwrap();
            if outcome == "renamed" {
                s.db.execute("UPDATE threads SET title='My title'", [])
                    .unwrap();
            }
            let mut complete = json!({"op":"completeExecutionTitle","threadId":"t"});
            if outcome != "failure" {
                complete["title"] = json!("Faster Long Conversations");
            }
            let result = s.call(&complete).unwrap();
            assert_eq!(
                result["thread"]["title"],
                match outcome {
                    "success" => "Faster Long Conversations",
                    "failure" => "Make long chats faster",
                    _ => "My title",
                }
            );
            assert_eq!(
                s.call(&json!({"op":"pendingExecutionTitles"})).unwrap()["items"],
                json!([])
            );
            assert_eq!(
                s.db.query_row("SELECT message FROM execution_titles", [], |r| r
                    .get::<_, String>(0))
                    .unwrap(),
                ""
            );
            // A replayed completion cannot rename the finished job again.
            complete["title"] = json!("A late result");
            assert_eq!(
                s.call(&complete).unwrap()["thread"]["title"],
                result["thread"]["title"]
            );
        }
        let mut s = setup();
        s.call(&json!({"op":"enqueueExecution","threadId":"t","requestId":"first","action":"prompt","payload":{"text":"Keep the existing title"}})).unwrap();
        assert_eq!(
            s.call(&json!({"op":"thread","id":"t"})).unwrap()["thread"]["title"],
            "Chat"
        );
        assert_eq!(
            s.call(&json!({"op":"pendingExecutionTitles"})).unwrap()["items"],
            json!([])
        );
    }
    #[test]
    fn resolved_default_model_reaches_threads_from_events_and_quiet_snapshots() {
        for provider in ["codex", "claude"] {
            for event in [true, false] {
                let mut s = setup();
                s.db.execute("UPDATE threads SET provider=?1", [provider])
                    .unwrap();
                let reference = json!({"provider":provider,"id":"provider-session","model":{"id":"actual-default"}});
                let state = json!({"provider":provider,"session":reference,"pending_requests":[]});
                if !event {
                    // Recover a pre-upgrade binding whose unchanged snapshot already has a model.
                    s.db.execute("UPDATE executions SET state=?1", [state.to_string()])
                        .unwrap();
                }
                let events = if event {
                    json!([{"sequence":1,"event":{"Session":reference}}])
                } else {
                    json!([])
                };
                let request = json!({"op":"applyExecutionEvents","threadId":"t","response":{"session":"owned-chat","events":events,"cursor":if event {1} else {0},"has_more":false,"state":state}});
                s.call(&request).unwrap();
                let detail = s.call(&json!({"op":"thread","id":"t"})).unwrap();
                assert_eq!(detail["thread"]["model"], "actual-default");
                assert_eq!(
                    binding(&s.db, "t").unwrap().unwrap()["launch"]["model"],
                    Value::Null
                );
                s.db.execute("UPDATE threads SET model='explicit-choice'", [])
                    .unwrap();
                s.call(&request).unwrap();
                assert_eq!(
                    s.call(&json!({"op":"thread","id":"t"})).unwrap()["thread"]["model"],
                    "explicit-choice"
                );
            }
        }
    }
    fn enqueue_start(s: &mut Store) {
        s.call(&json!({"op":"enqueueExecution","threadId":"t","requestId":"start","action":"start","payload":{"launch":{"provider":"codex","cwd":"/srv/repo"}}})).unwrap();
    }
    #[test]
    fn rejected_start_can_reconfigure_without_losing_draft_or_accepting_old_receipts() {
        for model in [false, true] {
            let mut s = setup();
            s.call(&json!({"op":"write","drafts":[{"threadId":"t","text":"Keep my prompt"}]}))
                .unwrap();
            enqueue_start(&mut s);
            let rejected = s.call(&startup_rejection()).unwrap();
            assert_eq!(rejected["execution"]["phase"], "rejected");
            assert_eq!(rejected["execution"]["active"], false);
            assert_eq!(rejected["execution"]["hasMore"], false);
            assert_eq!(
                s.call(&json!({"op":"thread","id":"t"})).unwrap()["thread"]["status"],
                "failed"
            );
            assert_eq!(
                s.call(&json!({"op":"thread","id":"t"})).unwrap()["thread"]["canConfigureProvider"],
                true
            );
            assert_eq!(
                s.call(&json!({"op":"executionCommands","threadId":"t"}))
                    .unwrap()["commands"],
                json!([])
            );
            assert_eq!(
                s.db.query_row("SELECT count(*) FROM execution_commands", [], |r| r
                    .get::<_, i64>(0))
                    .unwrap(),
                1
            );
            let configure = if model {
                json!({"op":"configureExecutionModel","threadId":"t","expectedProvider":"codex","provider":"claude","model":"corrected","effort":"high","nodeId":"server-node","cwd":"/srv/repo"})
            } else {
                json!({"op":"configureExecutionProvider","threadId":"t","provider":"claude"})
            };
            let configured = s.call(&configure).unwrap();
            assert_eq!(configured["thread"]["status"], "idle");
            assert!(binding(&s.db, "t").unwrap().is_none());
            assert_eq!(
                s.call(&json!({"op":"draft","threadId":"t"})).unwrap()["text"],
                "Keep my prompt"
            );
            s.call(&json!({"op":"bindExecution","threadId":"t","session":"replacement-session"}))
                .unwrap();
            let before = binding(&s.db, "t").unwrap();
            assert_eq!(before.as_ref().unwrap()["launch"]["provider"], "claude");
            let changes = s.db.total_changes();
            s.call(&startup_rejection()).unwrap();
            assert_eq!(
                s.db.total_changes(),
                changes,
                "A delayed receipt must not touch the replacement binding"
            );
            assert_eq!(binding(&s.db, "t").unwrap(), before);
        }
    }
    #[test]
    fn startup_rejection_requires_exact_request_and_bound_session() {
        for invalid in [
            "missing-session",
            "other-session",
            "missing-request",
            "other-request",
            "not-failed",
        ] {
            let mut s = setup();
            enqueue_start(&mut s);
            let before = binding(&s.db, "t").unwrap();
            let mut receipt = startup_rejection();
            match invalid {
                "missing-session" => {
                    receipt.as_object_mut().unwrap().remove("session");
                }
                "other-session" => receipt["session"] = json!("other-session"),
                "missing-request" => {
                    receipt["receipt"]
                        .as_object_mut()
                        .unwrap()
                        .remove("request_id");
                }
                "other-request" => receipt["receipt"]["request_id"] = json!("other-request"),
                _ => receipt["receipt"]["status"] = json!("queued"),
            }
            assert!(s.call(&receipt).is_err(), "{invalid}");
            assert_eq!(binding(&s.db, "t").unwrap(), before);
            assert!(!can_configure_provider(&s.db, "t").unwrap());
        }
    }
    #[test]
    fn rejected_start_does_not_unlock_imported_active_or_previously_admitted_chats() {
        for protected in [
            "accepted",
            "spawn-failed",
            "uncertain",
            "state",
            "cursor",
            "history",
            "imported",
            "child",
            "goal",
            "pending",
        ] {
            let mut s = setup();
            enqueue_start(&mut s);
            let mut receipt = startup_rejection();
            match protected {
                "accepted" | "uncertain" | "spawn-failed" => {
                    receipt["receipt"]["status"] = json!(match protected {
                        "accepted" => "completed",
                        "uncertain" => "uncertain",
                        _ => "failed",
                    });
                    receipt["receipt"]["result"] = Value::Null;
                }
                "state" => {
                    s.db.execute(
                        "UPDATE executions SET state=?1",
                        [json!({"provider":"codex"}).to_string()],
                    )
                    .unwrap();
                }
                "cursor" => {
                    s.db.execute("UPDATE executions SET cursor=1", []).unwrap();
                }
                "history" => {
                    s.call(&json!({"op":"write","messages":[{"threadId":"t","id":"old","kind":"assistant","text":"Keep history"}]})).unwrap();
                }
                "imported" => {
                    s.db.execute("INSERT INTO imported_sessions(thread_id,cwd,reference) VALUES('t','/srv/repo','{}')", []).unwrap();
                }
                "child" => {
                    s.call(&json!({"op":"write","threads":[{"id":"child","projectId":"target","provider":"codex","title":"Child","parentId":"t"}]})).unwrap();
                }
                "goal" => {
                    s.db.execute(
                        "UPDATE threads SET goal=?1",
                        [json!({"status":"paused","objective":"Keep goal"}).to_string()],
                    )
                    .unwrap();
                }
                "pending" => {
                    s.call(&json!({"op":"enqueueExecution","threadId":"t","requestId":"another","action":"start","payload":{}})).unwrap();
                }
                _ => unreachable!(),
            }
            s.call(&receipt).unwrap();
            let before = binding(&s.db, "t").unwrap();
            assert!(!can_configure_provider(&s.db, "t").unwrap(), "{protected}");
            assert!(
                s.call(
                    &json!({"op":"configureExecutionProvider","threadId":"t","provider":"claude"})
                )
                .is_err(),
                "{protected}"
            );
            assert_eq!(binding(&s.db, "t").unwrap(), before);
        }
    }
    #[test]
    fn retrying_rejected_start_clears_local_rejection_and_keeps_original_owner() {
        let mut s = setup();
        enqueue_start(&mut s);
        s.call(&startup_rejection()).unwrap();
        s.call(&json!({"op":"enqueueExecution","threadId":"t","requestId":"retry","action":"start","payload":{}})).unwrap();
        let bound = binding(&s.db, "t").unwrap().unwrap();
        assert!(bound["phase"].is_null());
        assert!(bound["error"].is_null());
        assert_eq!(bound["session"], "owned-chat");
        assert_eq!(bound["nodeId"], "server-node");
        assert_eq!(
            s.call(&json!({"op":"thread","id":"t"})).unwrap()["thread"]["status"],
            "queued"
        );
        assert!(!can_configure_provider(&s.db, "t").unwrap());
        // A repeated old failure cannot hide a newer start whose outcome is still unknown.
        s.call(&startup_rejection()).unwrap();
        assert!(binding(&s.db, "t").unwrap().unwrap()["phase"].is_null());
    }
    #[test]
    fn rejected_start_and_interrupt_settle_in_both_receipt_orders_without_losing_draft() {
        for order in [["start", "interrupt"], ["interrupt", "start"]] {
            let mut s = setup();
            s.call(
                &json!({"op":"write","drafts":[{"threadId":"t","text":"Keep the unsent prompt"}]}),
            )
            .unwrap();
            enqueue_start(&mut s);
            s.call(&json!({"op":"enqueueExecution","threadId":"t","requestId":"interrupt","action":"interrupt","payload":{}})).unwrap();
            let start = startup_rejection();
            let mut interrupt = start.clone();
            interrupt["requestId"] = json!("interrupt");
            interrupt["receipt"]["request_id"] = json!("interrupt");
            interrupt["receipt"]["error"] = json!("Session is not started");
            for (index, request) in order.into_iter().enumerate() {
                let result = s
                    .call(if request == "start" {
                        &start
                    } else {
                        &interrupt
                    })
                    .unwrap();
                assert_eq!(result["execution"]["active"], index == 0);
                assert_eq!(can_configure_provider(&s.db, "t").unwrap(), index == 1);
            }
            let rejected = binding(&s.db, "t").unwrap().unwrap();
            assert_eq!(rejected["phase"], "rejected");
            assert_eq!(rejected["hasMore"], false);
            assert_eq!(rejected["error"], "The checkout is missing");
            assert_eq!(
                s.call(&json!({"op":"thread","id":"t"})).unwrap()["thread"]["status"],
                "failed"
            );
            let configured = s
                .call(
                    &json!({"op":"configureExecutionProvider","threadId":"t","provider":"claude"}),
                )
                .unwrap();
            assert_eq!(configured["thread"]["status"], "idle");
            assert_eq!(
                s.call(&json!({"op":"draft","threadId":"t"})).unwrap()["text"],
                "Keep the unsent prompt"
            );
            s.call(&json!({"op":"bindExecution","threadId":"t","session":"replacement"}))
                .unwrap();
            let replacement = binding(&s.db, "t").unwrap();
            let changes = s.db.total_changes();
            s.call(&start).unwrap();
            s.call(&interrupt).unwrap();
            assert_eq!(binding(&s.db, "t").unwrap(), replacement);
            assert_eq!(s.db.total_changes(), changes);
        }
    }
    #[test]
    fn rejected_start_cannot_settle_a_pending_admitted_or_uncertain_interrupt() {
        for status in ["pending", "completed", "uncertain", "failed"] {
            let mut s = setup();
            enqueue_start(&mut s);
            s.call(&json!({"op":"enqueueExecution","threadId":"t","requestId":"interrupt","action":"interrupt","payload":{}})).unwrap();
            s.call(&startup_rejection()).unwrap();
            if status != "pending" {
                s.call(&json!({"op":"executionReceipt","threadId":"t","session":"owned-chat","requestId":"interrupt","receipt":{"request_id":"interrupt","status":status}})).unwrap();
            }
            assert!(
                binding(&s.db, "t").unwrap().unwrap()["phase"].is_null(),
                "{status}"
            );
            assert!(!can_configure_provider(&s.db, "t").unwrap(), "{status}");
            assert!(
                s.call(
                    &json!({"op":"configureExecutionProvider","threadId":"t","provider":"claude"})
                )
                .is_err(),
                "{status}"
            );
        }
    }
    #[test]
    fn latest_rejected_start_error_survives_later_control_rejection() {
        let mut s = setup();
        enqueue_start(&mut s);
        s.call(&startup_rejection()).unwrap();
        s.call(&json!({"op":"enqueueExecution","threadId":"t","requestId":"retry","action":"start","payload":{}})).unwrap();
        s.call(&json!({"op":"enqueueExecution","threadId":"t","requestId":"interrupt","action":"interrupt","payload":{}})).unwrap();
        let mut receipt = startup_rejection();
        receipt["requestId"] = json!("retry");
        receipt["receipt"]["request_id"] = json!("retry");
        receipt["receipt"]["error"] = json!("Choose a supported reasoning effort");
        s.call(&receipt).unwrap();
        receipt["requestId"] = json!("interrupt");
        receipt["receipt"]["request_id"] = json!("interrupt");
        receipt["receipt"]["error"] = json!("Session is not started");
        let settled = s.call(&receipt).unwrap();
        assert_eq!(settled["execution"]["phase"], "rejected");
        assert_eq!(settled["execution"]["active"], false);
        assert_eq!(
            settled["execution"]["error"],
            "Choose a supported reasoning effort"
        );
    }
    #[test]
    fn historical_rejection_cannot_reset_a_session_observed_since_that_request() {
        for old_first in [false, true] {
            let mut s = setup();
            enqueue_start(&mut s);
            let historical = startup_rejection();
            if old_first {
                s.call(&historical).unwrap();
            }
            let state = json!({"provider":"codex","session":{"provider":"codex","id":"provider-b"},"turn":"current-turn","pending_requests":[]});
            let mut current = historical.clone();
            current["state"] = state.clone();
            current["phase"] = json!("ready");
            let observed = s.call(&current).unwrap();
            assert_eq!(observed["execution"]["state"], state);
            assert_eq!(observed["execution"]["phase"], "ready");
            assert_eq!(observed["execution"]["hasMore"], true);
            assert_eq!(observed["execution"]["cursor"], 0);
            s.call(&historical).unwrap();
            assert!(!can_configure_provider(&s.db, "t").unwrap());
            assert!(
                s.call(
                    &json!({"op":"configureExecutionProvider","threadId":"t","provider":"claude"})
                )
                .is_err()
            );
            // A later arriving receipt snapshot must not overwrite the state already observed.
            current["state"]["turn"] = json!("older-turn");
            current["phase"] = json!("stopped");
            s.call(&current).unwrap();
            let bound = binding(&s.db, "t").unwrap().unwrap();
            assert_eq!(bound["state"], state);
            assert_eq!(bound["phase"], "ready");
            let receipt: String =
                s.db.query_row(
                    "SELECT receipt FROM execution_commands WHERE request_id='start'",
                    [],
                    |r| r.get(0),
                )
                .unwrap();
            assert_eq!(parse(receipt), historical["receipt"]);
            let mut finished = state;
            finished["turn"] = Value::Null;
            let page = json!({"op":"applyExecutionEvents","threadId":"t","receiptRevision":bound["receiptRevision"],"response":{"session":"owned-chat","cursor":1,"events":[{"sequence":1,"event":{"Message":{"role":"assistant","text":"Current session output"}}}],"has_more":false,"phase":"ready","state":finished}});
            let caught_up = s.call(&page).unwrap();
            assert_eq!(caught_up["execution"]["hasMore"], false);
            assert_eq!(caught_up["execution"]["active"], false);
            assert_eq!(items(&mut s)[0]["text"], "Current session output");
            assert!(!can_configure_provider(&s.db, "t").unwrap());
        }
    }
    #[test]
    fn observed_owner_phase_vetoes_later_historical_absence_even_with_empty_state() {
        for phase in ["starting", "future-owner-phase"] {
            let mut s = setup();
            enqueue_start(&mut s);
            let mut current = startup_rejection();
            current["state"] = json!({});
            current["phase"] = json!(phase);
            s.call(&current).unwrap();
            s.call(&startup_rejection()).unwrap();
            let bound = binding(&s.db, "t").unwrap().unwrap();
            assert_eq!(bound["phase"], phase);
            assert_eq!(bound["hasMore"], true);
            assert!(!can_configure_provider(&s.db, "t").unwrap());
        }
    }
    #[test]
    fn target_inventory_removal_preserves_local_imports_and_bound_history() {
        let mut s = setup();
        s.call(&json!({"op":"write","projects":[{"id":"imported","title":"Imported local chat"}],"messages":[{"threadId":"t","id":"saved","kind":"assistant","text":"Keep this history"}]})).unwrap();
        s.db.execute("INSERT INTO execution_targets(project_id,host,node_id,cwd,repository,local_files) VALUES('imported','local','','/local/imported','',1)",[]).unwrap();
        let binding = binding(&s.db, "t").unwrap();
        s.call(&json!({"op":"executionTargets","items":[{"id":"remote","host":"remote","node_id":"remote-node","cwd":"/remote/project","available":true}]})).unwrap();
        s.call(&json!({"op":"executionTargets","items":[{"id":"remote","host":"remote","node_id":"remote-node","cwd":"/remote/project","available":true}],"currentIds":["remote"]})).unwrap();
        assert_eq!(
            target(&s.db, "target").unwrap().unwrap()["available"],
            false
        );
        assert_eq!(target(&s.db, "remote").unwrap().unwrap()["available"], true);
        assert_eq!(
            target(&s.db, "imported").unwrap().unwrap()["available"],
            true
        );
        s.call(&json!({"op":"executionTargets","items":[],"currentIds":[]}))
            .unwrap();
        assert_eq!(
            target(&s.db, "remote").unwrap().unwrap()["available"],
            false
        );
        assert_eq!(
            target(&s.db, "imported").unwrap().unwrap()["available"],
            true
        );
        assert_eq!(super::binding(&s.db, "t").unwrap(), binding);
        assert_eq!(items(&mut s)[0]["text"], "Keep this history");
        assert_eq!(
            s.call(&json!({"op":"projects"})).unwrap()["items"]
                .as_array()
                .unwrap()
                .len(),
            3
        );
        s.call(&json!({"op":"write","threads":[{"id":"fresh","projectId":"target","provider":"codex","title":"Fresh"}]})).unwrap();
        assert!(
            s.call(&json!({"op":"bindExecution","threadId":"fresh","session":"must-not-start"}))
                .is_err()
        );
        let changes = s.db.total_changes();
        s.call(&json!({"op":"executionTargets","items":[],"currentIds":[]}))
            .unwrap();
        assert_eq!(
            s.db.total_changes(),
            changes,
            "Unchanged absent targets must not cause repeated writes"
        );
    }
    #[test]
    fn target_inventory_batches_reconcile_only_after_the_complete_inventory() {
        let mut s = setup();
        let current:Vec<_>=(0..2001).map(|i|json!({"id":format!("target-{i}"),"host":"remote","node_id":"remote-node","cwd":format!("/remote/{i}")})).collect();
        let ids: Vec<_> = current.iter().map(|target| target["id"].clone()).collect();
        for (index, batch) in current.chunks(1000).enumerate() {
            let mut request = json!({"op":"executionTargets","items":batch});
            if index == 2 {
                request["currentIds"] = json!(ids);
            }
            s.call(&request).unwrap();
            assert_eq!(
                target(&s.db, "target").unwrap().unwrap()["available"],
                index < 2
            );
        }
        for id in &ids {
            assert_eq!(
                target(&s.db, id.as_str().unwrap()).unwrap().unwrap()["available"],
                true
            );
        }
    }
    #[test]
    fn target_inventory_malformed_final_batch_never_disables_cached_targets() {
        let mut s = setup();
        for current in [
            Value::Null,
            json!({}),
            json!([null]),
            json!([""]),
            json!(["target", "target"]),
        ] {
            assert!(
                s.call(&json!({"op":"executionTargets","items":[],"currentIds":current}))
                    .is_err()
            );
            assert_eq!(target(&s.db, "target").unwrap().unwrap()["available"], true);
        }
        for items in [
            json!([{"id":"new","host":"remote","node_id":"remote-node","cwd":"/remote/new"}]),
            json!([{"id":"target","host":"local","node_id":"server-node","cwd":"relative"}]),
        ] {
            assert!(
                s.call(&json!({"op":"executionTargets","items":items,"currentIds":["target"]}))
                    .is_err()
            );
            assert_eq!(target(&s.db, "target").unwrap().unwrap()["available"], true);
        }
        assert!(target(&s.db, "new").unwrap().is_none());
    }
    fn project(s: &mut Store, events: Value) -> Value {
        let events = events.as_array().unwrap();
        let cursor = events.last().unwrap()["sequence"].clone();
        let revision = binding(&s.db, "t").unwrap().unwrap()["receiptRevision"].clone();
        s.call(&json!({"op":"applyExecutionEvents","threadId":"t","receiptRevision":revision,"response":{"session":"owned-chat","events":events,"cursor":cursor}})).unwrap()
    }
    fn items(s: &mut Store) -> Vec<Value> {
        s.call(&json!({"op":"messages","threadId":"t"})).unwrap()["items"]
            .as_array()
            .unwrap()
            .clone()
    }
    #[test]
    fn binding_routes_by_node_and_freezes_project_provider_model() {
        let mut s = setup();
        let e = s
            .call(&json!({"op":"threadExecution","threadId":"t"}))
            .unwrap()["execution"]
            .clone();
        assert_eq!(e["host"], "server-node");
        assert_eq!(e["launch"], json!({"provider":"codex","cwd":"/srv/repo"}));
        s.call(&json!({"op":"executionTargets","items":[{"id":"target","host":"new-alias","node_id":"new-node","cwd":"/other","repository":"owner/repo","title":"Repo","available":false,"error":"Offline"}]})).unwrap();
        assert_eq!(
            s.call(&json!({"op":"bindExecution","threadId":"t","session":"other"}))
                .unwrap()["execution"],
            e
        );
        assert!(s.call(&json!({"op":"write","threads":[{"id":"t","projectId":"target","provider":"claude","title":"Chat"}]})).is_err());
        assert!(s.call(&json!({"op":"write","threads":[{"id":"t","projectId":"target","provider":"codex","model":"other","title":"Chat"}]})).is_err());
        s.call(&json!({"op":"write","threads":[{"id":"other","projectId":"target","provider":"codex","title":"New"}]})).unwrap();
        assert!(
            s.call(&json!({"op":"bindExecution","threadId":"other","session":"other"}))
                .is_err()
        );
    }
    #[test]
    fn fresh_local_and_remote_chats_select_provider_without_losing_drafts() {
        let mut s = setup();
        s.call(&json!({"op":"executionTargets","items":[{"id":"local-project","host":"local","node_id":"local-node","cwd":"/work/local","repository":"owner/local","title":"Local","local":true}]})).unwrap();
        for (id, project) in [("local-fresh", "local-project"), ("remote-fresh", "target")] {
            s.call(&json!({"op":"write","threads":[{"id":id,"projectId":project,"title":"Keep this title","provider":"codex","model":"selected-model","effort":"high","updatedAt":123}],"drafts":[{"threadId":id,"text":"Keep my draft\nExactly"}]})).unwrap();
            let before = s.call(&json!({"op":"thread","id":id})).unwrap();
            assert_eq!(before["thread"]["canConfigureProvider"], true);
            let writes = s.db.total_changes();
            assert_eq!(
                s.call(
                    &json!({"op":"configureExecutionProvider","threadId":id,"provider":"codex"})
                )
                .unwrap(),
                before
            );
            assert_eq!(s.db.total_changes(), writes);
            let changed = s
                .call(&json!({"op":"configureExecutionProvider","threadId":id,"provider":"claude"}))
                .unwrap();
            assert_eq!(changed["thread"]["provider"], "claude");
            assert_eq!(changed["thread"]["title"], "Keep this title");
            assert_eq!(changed["thread"]["updatedAt"], 123);
            assert_eq!(changed["thread"]["canConfigureProvider"], true);
            assert!(changed["thread"]["model"].is_null());
            assert!(changed["thread"]["effort"].is_null());
            assert_eq!(
                s.call(&json!({"op":"draft","threadId":id})).unwrap()["text"],
                "Keep my draft\nExactly"
            );
            assert!(
                s.call(&json!({"op":"messages","threadId":id})).unwrap()["items"]
                    .as_array()
                    .unwrap()
                    .is_empty()
            );
            s.call(&json!({"op":"configureExecutionProvider","threadId":id,"provider":"codex"}))
                .unwrap();
            s.call(&json!({"op":"configureExecutionProvider","threadId":id,"provider":"claude"}))
                .unwrap();
            let launch = s
                .call(&json!({"op":"bindExecution","threadId":id,"session":id}))
                .unwrap()["execution"]
                .clone();
            assert_eq!(launch["launch"]["provider"], "claude");
            assert!(launch["launch"]["model"].is_null());
            assert!(launch["launch"]["effort"].is_null());
            assert_eq!(
                launch["host"],
                if id == "local-fresh" {
                    "local-node"
                } else {
                    "server-node"
                }
            );
            assert_eq!(
                s.call(&json!({"op":"thread","id":id})).unwrap()["thread"]["canConfigureProvider"],
                false
            );
            assert!(
                s.call(
                    &json!({"op":"configureExecutionProvider","threadId":id,"provider":"codex"})
                )
                .is_err()
            );
        }
    }
    #[test]
    fn fresh_models_preserve_drafts_and_freeze_when_bound() {
        let mut s = setup();
        s.call(&json!({"op":"executionTargets","items":[{"id":"local-model","host":"local","node_id":"local-node","cwd":"/work/local","repository":"owner/local","title":"Local","local":true}]})).unwrap();
        s.call(&json!({"op":"write","projects":[{"id":"import-project","title":"Local history"}]}))
            .unwrap();
        s.db.execute("INSERT INTO execution_targets(project_id,host,node_id,cwd,repository,local_files) VALUES('import-project','local','','/local/history','',1)",[]).unwrap();
        for (id, project, node, cwd) in [
            ("local-model", "local-model", "local-node", "/work/local"),
            ("remote-model", "target", "server-node", "/srv/repo"),
            ("import-model", "import-project", "", "/local/history"),
        ] {
            s.call(&json!({"op":"write","threads":[{"id":id,"projectId":project,"title":"Unchanged","provider":"codex","model":"old","effort":"high","updatedAt":123}],"drafts":[{"threadId":id,"text":"Exact draft\n"}]})).unwrap();
            for request in [
                json!({"provider":"claude","model":"other"}),
                json!({"provider":"codex","model":"bad model"}),
                json!({"provider":"codex","model":"-flag"}),
                json!({"provider":"codex","model":"new","route":"other"}),
                json!({"provider":"codex","model":"new","effort":"unsupported"}),
            ] {
                let mut request = request;
                request["op"] = json!("configureExecutionModel");
                request["threadId"] = json!(id);
                request["nodeId"] = json!(node);
                request["cwd"] = json!(cwd);
                assert!(s.call(&request).is_err());
            }
            let request = json!({"op":"configureExecutionModel","threadId":id,"provider":"codex","model":"exact-new","nodeId":node,"cwd":cwd});
            if node.is_empty() {
                s.db.execute(
                    "UPDATE execution_targets SET host='unidentified-remote' WHERE project_id=?1",
                    [project],
                )
                .unwrap();
                assert!(s.call(&request).is_err());
                s.db.execute(
                    "UPDATE execution_targets SET host='local' WHERE project_id=?1",
                    [project],
                )
                .unwrap();
            } else {
                let mut unidentified = request.clone();
                unidentified["nodeId"] = json!("");
                assert!(s.call(&unidentified).is_err());
            }
            for (field, replacement) in [("nodeId", "replaced-node"), ("cwd", "/replaced/cwd")] {
                let mut stale = request.clone();
                stale[field] = json!(replacement);
                assert!(
                    s.call(&stale)
                        .unwrap_err()
                        .to_string()
                        .contains("checkout changed")
                );
            }
            let changed = s.call(&request).unwrap();
            assert_eq!(changed["thread"]["title"], "Unchanged");
            assert_eq!(changed["thread"]["updatedAt"], 123);
            assert_eq!(changed["thread"]["model"], "exact-new");
            assert!(changed["thread"]["effort"].is_null());
            assert_eq!(
                s.call(&json!({"op":"draft","threadId":id})).unwrap()["text"],
                "Exact draft\n"
            );
            let writes = s.db.total_changes();
            assert_eq!(s.call(&request).unwrap(), changed);
            assert_eq!(s.db.total_changes(), writes);
            let execution = s
                .call(&json!({"op":"bindExecution","threadId":id,"session":id}))
                .unwrap();
            assert_eq!(
                execution["execution"]["launch"]["model"],
                json!({"id":"exact-new"})
            );
            assert!(s.call(&request).is_err());
        }
    }
    #[test]
    fn provider_and_model_selection_is_atomic_and_guards_the_previous_provider() {
        let mut s = setup();
        s.call(&json!({"op":"executionTargets","items":[{"id":"local-model","host":"local","node_id":"local-node","cwd":"/work/local","local":true}]})).unwrap();
        s.call(&json!({"op":"write","projects":[{"id":"import-project","title":"Local history"}]}))
            .unwrap();
        s.db.execute("INSERT INTO execution_targets(project_id,host,node_id,cwd,repository,local_files) VALUES('import-project','local','','/local/history','',1)",[]).unwrap();
        for (project, node, cwd) in [
            ("local-model", "local-node", "/work/local"),
            ("target", "server-node", "/srv/repo"),
            ("import-project", "", "/local/history"),
        ] {
            for (previous, provider) in [("codex", "claude"), ("claude", "codex")] {
                let id = format!("{project}-{provider}");
                s.call(&json!({"op":"write","threads":[{"id":id,"projectId":project,"title":"Keep this title","provider":previous,"model":"exact-model","effort":"high","updatedAt":123}],"drafts":[{"threadId":id,"text":"Keep my draft\nExactly"}]})).unwrap();
                let before = s.call(&json!({"op":"thread","id":id})).unwrap();
                let request = json!({"op":"configureExecutionModel","threadId":id,"expectedProvider":previous,"provider":provider,"model":"exact-model","effort":"high","nodeId":node,"cwd":cwd});
                let writes = s.db.total_changes();
                for (field, value) in [
                    ("expectedProvider", Value::Null),
                    ("expectedProvider", json!(false)),
                    ("expectedProvider", json!(1)),
                    ("expectedProvider", json!([])),
                    ("expectedProvider", json!({})),
                    ("expectedProvider", json!("")),
                    ("expectedProvider", json!("pi")),
                    ("expectedProvider", json!(provider)),
                    ("provider", json!("unknown")),
                    ("model", json!("bad model")),
                    ("effort", json!("unsupported")),
                    ("nodeId", json!("changed-node")),
                    ("cwd", json!("/changed/checkout")),
                ] {
                    let mut rejected = request.clone();
                    rejected[field] = value;
                    assert!(s.call(&rejected).is_err(), "{rejected}");
                    assert_eq!(s.call(&json!({"op":"thread","id":id})).unwrap(), before);
                    assert_eq!(s.db.total_changes(), writes);
                }
                let mut legacy = request.clone();
                legacy.as_object_mut().unwrap().remove("expectedProvider");
                assert!(
                    s.call(&legacy)
                        .unwrap_err()
                        .to_string()
                        .contains("provider changed")
                );
                assert_eq!(s.db.total_changes(), writes);

                let selected = s.call(&request).unwrap();
                assert_eq!(selected["thread"]["provider"], provider);
                assert_eq!(selected["thread"]["model"], "exact-model");
                assert_eq!(selected["thread"]["effort"], "high");
                assert_eq!(selected["thread"]["title"], "Keep this title");
                assert_eq!(selected["thread"]["updatedAt"], 123);
                assert!(
                    s.db.query_row(
                        "SELECT model_override FROM threads WHERE id=?1",
                        [&id],
                        |r| r.get::<_, bool>(0)
                    )
                    .unwrap()
                );
                assert_eq!(
                    s.call(&json!({"op":"draft","threadId":id})).unwrap()["text"],
                    "Keep my draft\nExactly"
                );
                let writes = s.db.total_changes();
                assert!(
                    s.call(&request)
                        .unwrap_err()
                        .to_string()
                        .contains("provider changed"),
                    "A delayed click from the old provider must not overwrite the new choice"
                );
                assert_eq!(s.call(&legacy).unwrap(), selected);
                let mut repeated = request.clone();
                repeated["expectedProvider"] = json!(provider);
                assert_eq!(s.call(&repeated).unwrap(), selected);
                assert_eq!(s.db.total_changes(), writes);
                let bound = s
                    .call(&json!({"op":"bindExecution","threadId":id,"session":id}))
                    .unwrap();
                assert_eq!(bound["execution"]["nodeId"], node);
                assert_eq!(
                    bound["execution"]["launch"],
                    json!({"provider":provider,"cwd":cwd,"model":{"id":"exact-model"},"effort":"high"})
                );
                assert!(s.call(&repeated).is_err());
            }
        }
    }
    #[test]
    fn provider_capability_and_operation_reject_history_imports_children_and_activity() {
        let mut s = setup();
        s.call(&json!({"op":"write","projects":[{"id":"not-configured","title":"Plain project"}],"threads":[
            {"id":"plain","projectId":"not-configured","provider":"codex","title":"Plain"},
            {"id":"imported","projectId":"target","provider":"codex","title":"Imported"},
            {"id":"legacy-import","projectId":"target","provider":"codex","title":"Legacy import"},
            {"id":"child","projectId":"target","provider":"codex","title":"Child","parentId":"t"},
            {"id":"history","projectId":"target","provider":"codex","title":"History"},
            {"id":"goal","projectId":"target","provider":"codex","title":"Goal","goal":{"objective":"Existing goal","status":"active"}}
        ],"messages":[{"threadId":"history","id":"m","kind":"assistant","text":"Preserve history"}]})).unwrap();
        s.db.execute("INSERT INTO imported_sessions(thread_id,cwd,reference) VALUES('imported','/srv/repo',?1)",[json!({"provider":"codex","id":"raw-provider-id","path":null}).to_string()]).unwrap();
        s.db.execute("INSERT INTO imports(path,provider,device,inode,offset,length,modified,nanos,anchor,thread_id) VALUES('legacy-source','codex',0,0,0,0,0,0,X'','legacy-import')",[]).unwrap();
        for status in ["starting", "running", "queued", "waiting"] {
            s.call(&json!({"op":"write","threads":[{"id":status,"projectId":"target","provider":"codex","title":"Active chat","status":status}]})).unwrap();
        }
        for id in [
            "t",
            "plain",
            "imported",
            "legacy-import",
            "child",
            "history",
            "goal",
            "starting",
            "running",
            "queued",
            "waiting",
        ] {
            let before = s.call(&json!({"op":"thread","id":id})).unwrap();
            assert_eq!(before["thread"]["canConfigureProvider"], false, "{id}");
            assert!(s.call(&json!({"op":"configureExecutionModel","threadId":id,"provider":"codex","model":"new","nodeId":"server-node","cwd":"/srv/repo"})).is_err(), "{id}");
            assert!(s.call(&json!({"op":"configureExecutionModel","threadId":id,"expectedProvider":"codex","provider":"claude","model":"new","nodeId":"server-node","cwd":"/srv/repo"})).is_err(), "{id}");
            assert!(
                s.call(
                    &json!({"op":"configureExecutionProvider","threadId":id,"provider":"claude"})
                )
                .is_err(),
                "{id}"
            );
            assert_eq!(
                s.call(&json!({"op":"thread","id":id})).unwrap(),
                before,
                "{id}"
            );
        }
        for id in ["imported", "legacy-import"] {
            assert!(s.call(&json!({"op":"write","threads":[{"id":id,"projectId":"target","provider":"claude","title":"Incorrect relabel"}]})).is_err());
            s.call(&json!({"op":"write","threads":[{"id":id,"projectId":"target","provider":"codex","title":"Allowed rename"}]})).unwrap();
        }
        assert_eq!(
            s.call(&json!({"op":"messages","threadId":"history"}))
                .unwrap()["items"][0]["text"],
            "Preserve history"
        );
        s.call(&json!({"op":"write","threads":[{"id":"goal","projectId":"target","provider":"codex","title":"Paused goal","goal":{"objective":"Existing goal","status":"paused"}}]})).unwrap();
        assert_eq!(
            s.call(&json!({"op":"thread","id":"goal"})).unwrap()["thread"]["canConfigureProvider"],
            true
        );
        for provider in ["pi", "invalid", ""] {
            assert!(s.call(&json!({"op":"configureExecutionProvider","threadId":"goal","provider":provider})).is_err());
        }
        assert!(
            s.call(
                &json!({"op":"configureExecutionProvider","threadId":"missing","provider":"claude"})
            )
            .is_err()
        );
        let plan =
            s.db.prepare(&format!("EXPLAIN QUERY PLAN {CONFIGURABLE_PROVIDER}"))
                .unwrap()
                .query_map(["goal"], |r| r.get::<_, String>(3))
                .unwrap()
                .collect::<std::result::Result<Vec<_>, _>>()
                .unwrap();
        assert!(
            plan.iter()
                .all(|line| !line.starts_with("SCAN ") || line == "SCAN CONSTANT ROW"),
            "{plan:?}"
        );
        assert!(
            plan.iter()
                .any(|line| line.contains("SEARCH m") && line.contains("thread_id=?")),
            "{plan:?}"
        );
    }
    #[test]
    fn outbox_deduplicates_identity_and_preserves_intentional_repeated_prompts() {
        let mut s = setup();
        let enqueue = |request: &str| json!({"op":"enqueueExecution","threadId":"t","requestId":request,"action":"prompt","payload":{"text":"again"}});
        let command = s.call(&enqueue("one")).unwrap()["command"].clone();
        assert_eq!(command["status"], "pending");
        assert_eq!(s.call(&enqueue("one")).unwrap()["command"], command);
        assert!(s.call(&json!({"op":"enqueueExecution","threadId":"t","requestId":"one","action":"prompt","payload":{"text":"different"}})).is_err());
        s.call(&json!({"op":"executionReceipt","threadId":"t","requestId":"one","receipt":{"request_id":"one","status":"uncertain"}})).unwrap();
        assert_eq!(
            s.call(&enqueue("one")).unwrap()["command"]["requestId"],
            "one"
        );
        assert_eq!(
            s.call(&json!({"op":"executionCommands"})).unwrap()["commands"]
                .as_array()
                .unwrap()
                .len(),
            1
        );
        s.call(&json!({"op":"executionReceipt","threadId":"t","requestId":"one","receipt":{"request_id":"one","status":"completed"}})).unwrap();
        assert_eq!(
            s.call(&enqueue("two")).unwrap()["command"]["requestId"],
            "two"
        );
        // Delayed queued receipt cannot resurrect a terminal command.
        s.call(&json!({"op":"executionReceipt","threadId":"t","requestId":"one","receipt":{"request_id":"one","status":"queued"}})).unwrap();
        assert_eq!(
            s.call(&json!({"op":"executionCommands"})).unwrap()["commands"]
                .as_array()
                .unwrap()
                .len(),
            1
        );
    }
    #[test]
    fn tool_metadata_and_turn_times_survive_completion_and_replay() {
        let mut s = setup();
        let events = json!([
            {"sequence":1,"timestamp":100,"event":{"TurnStarted":{"id":"run"}}},
            {"sequence":2,"timestamp":101,"event":{"ToolStarted":{"id":"read","name":"Read","input":{"path":"main.rs"}}}},
            {"sequence":3,"timestamp":110,"event":{"ToolCompleted":{"id":"read","output":"contents","failed":false}}},
            {"sequence":4,"timestamp":7300,"event":{"TurnCompleted":{"id":"run","status":"Completed","output":"Done"}}}
        ]);
        project(&mut s, events.clone());
        let page = s.call(&json!({"op":"messages","threadId":"t"})).unwrap();
        assert_eq!(page["items"][0]["toolName"], "Read");
        assert_eq!(page["items"][0]["toolInput"], r#"{"path":"main.rs"}"#);
        assert_eq!(page["items"][0]["text"], "contents");
        assert_eq!(page["items"][0]["createdAt"], 101);
        assert_eq!(page["items"][0]["completedAt"], 110);
        assert_eq!(page["items"][0]["turnId"], "run");
        assert_eq!(page["turns"][0]["startedAt"], 100);
        assert_eq!(page["turns"][0]["completedAt"], 7300);
        project(&mut s, events);
        assert_eq!(
            page,
            s.call(&json!({"op":"messages","threadId":"t"})).unwrap()
        );
    }
    #[test]
    fn event_pages_deduplicate_streaming_messages_tools_and_turn_output() {
        let mut s = setup();
        let page = json!([
            {"sequence":1,"event":{"Message":{"role":"user","text":"Hello","request_id":"prompt-1","status":"queued"}}},
            {"sequence":2,"event":{"TurnStarted":{"id":"turn-1"}}},
            {"sequence":3,"event":{"TextDelta":{"text":"First"}}}
        ]);
        assert_eq!(project(&mut s, page.clone())["applied"], 3);
        assert_eq!(project(&mut s, page)["applied"], 0);
        project(
            &mut s,
            json!([
                {"sequence":4,"event":{"TextDelta":{"text":" reply"}}},
                {"sequence":5,"event":{"Message":{"role":"assistant","text":"First reply"}}},
                {"sequence":6,"event":{"ToolStarted":{"id":"tool","name":"Read","input":{"file":"a"}}}},
                {"sequence":7,"event":{"ToolCompleted":{"id":"tool","output":"contents","failed":false}}},
                {"sequence":8,"event":{"TextDelta":{"text":"Final"}}}
            ]),
        );
        project(
            &mut s,
            json!([
                {"sequence":9,"event":{"Message":{"role":"assistant","text":"Final answer"}}},
                {"sequence":10,"event":{"TurnCompleted":{"id":"turn-1","status":"Completed","output":"Final answer"}}},
                {"sequence":11,"event":{"Command":{"request_id":"prompt-1","status":"completed"}}}
            ]),
        );
        let result = items(&mut s);
        assert_eq!(result.len(), 4);
        assert_eq!(result[0]["status"], "");
        assert_eq!(result[1]["text"], "First reply");
        assert_eq!(result[2]["text"], "contents");
        assert_eq!(result[3]["text"], "Final answer");
    }
    #[test]
    fn failed_turn_survives_quiet_poll_and_reopen_but_does_not_block_next_turn() {
        let mut s = setup();
        let error = "API Error: 529 — provider overloaded";
        let mut page = json!({"op":"applyExecutionEvents","threadId":"t","receiptRevision":0,"response":{"session":"owned-chat","cursor":3,"events":[
            {"sequence":1,"event":{"TurnStarted":{"id":"failed-turn"}}},
            {"sequence":2,"event":{"Message":{"role":"assistant","text":error}}},
            {"sequence":3,"event":{"TurnCompleted":{"id":"failed-turn","status":"Failed","output":error}}}
        ],"has_more":false,"state":{"turn":null,"pending_requests":[],"stopped":false,"outcome_uncertain":false},"phase":"ready","error":null}});
        let result = s.call(&page).unwrap();
        assert_eq!(
            s.call(&json!({"op":"thread","id":"t"})).unwrap()["thread"]["status"],
            "failed"
        );
        assert_eq!(result["execution"]["state"]["stopped"], false);
        assert_eq!(result["execution"]["state"]["outcome_uncertain"], false);
        let messages = items(&mut s);
        assert_eq!(messages.len(), 1);
        assert_eq!(messages[0]["id"], "execution:assistant:2");
        assert_eq!(messages[0]["text"], error);
        assert_eq!(messages[0]["status"], "failed");
        page["response"]["events"] = json!([]);
        let writes = s.db.total_changes();
        s.call(&page).unwrap();
        assert_eq!(s.db.total_changes(), writes);
        assert_eq!(
            s.call(&json!({"op":"thread","id":"t"})).unwrap()["thread"]["status"],
            "failed"
        );
        let directory = Path::new(env!("CARGO_MANIFEST_DIR")).join(format!(
            "../.build/execution-tests/failed-turn-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        std::fs::create_dir_all(&directory).unwrap();
        let path = directory.join("index.db");
        s.db.execute("VACUUM INTO ?1", [path.to_str().unwrap()])
            .unwrap();
        s = Store::open(&path).unwrap();
        assert_eq!(
            s.call(&json!({"op":"thread","id":"t"})).unwrap()["thread"]["status"],
            "failed"
        );
        s.call(&json!({"op":"enqueueExecution","threadId":"t","requestId":"next","action":"prompt","payload":{"text":"Try again"}})).unwrap();
        assert_eq!(
            s.call(&json!({"op":"thread","id":"t"})).unwrap()["thread"]["status"],
            "queued"
        );
        page["response"]["cursor"] = json!(5);
        page["response"]["events"] = json!([
            {"sequence":4,"event":{"TurnStarted":{"id":"next"}}},
            {"sequence":5,"event":{"Command":{"request_id":"next","status":"completed"}}}
        ]);
        page["response"]["state"]["turn"] = json!("next");
        s.call(&page).unwrap();
        assert_eq!(
            s.call(&json!({"op":"thread","id":"t"})).unwrap()["thread"]["status"],
            "running"
        );
        page["response"]["cursor"] = json!(6);
        page["response"]["events"] = json!([{ "sequence":6,"event":{"TurnCompleted":{"id":"next","status":"Interrupted","output":"Partial recovery"}} }]);
        page["response"]["state"]["turn"] = Value::Null;
        s.call(&page).unwrap();
        assert_eq!(
            s.call(&json!({"op":"thread","id":"t"})).unwrap()["thread"]["status"],
            "idle"
        );
        page["response"]["cursor"] = json!(9);
        page["response"]["events"] = json!([
            {"sequence":7,"event":{"TurnStarted":{"id":"partial"}}},
            {"sequence":8,"event":{"TextDelta":{"text":"Keep partial output"}}},
            {"sequence":9,"event":{"TurnCompleted":{"id":"partial","status":"Failed","output":""}}}
        ]);
        s.call(&page).unwrap();
        assert_eq!(items(&mut s)[2]["text"], "Keep partial output");
        assert_eq!(items(&mut s)[2]["status"], "failed");
        page["response"]["cursor"] = json!(12);
        page["response"]["events"] = json!([
            {"sequence":10,"event":{"TurnStarted":{"id":"recovered"}}},
            {"sequence":11,"event":{"Message":{"role":"assistant","text":"Recovered"}}},
            {"sequence":12,"event":{"TurnCompleted":{"id":"recovered","status":"Completed","output":"Recovered"}}}
        ]);
        s.call(&page).unwrap();
        assert_eq!(
            s.call(&json!({"op":"thread","id":"t"})).unwrap()["thread"]["status"],
            "idle"
        );
        let messages = items(&mut s);
        assert_eq!(messages[0]["text"], error);
        assert_eq!(messages[0]["status"], "failed");
        assert_eq!(messages[3]["text"], "Recovered");
        assert_eq!(messages[3]["status"], "");
        drop(s);
        std::fs::remove_dir_all(directory).unwrap();
    }
    #[test]
    fn empty_failed_turn_has_a_visible_failure_message() {
        let mut s = setup();
        project(
            &mut s,
            json!([{ "sequence":1,"event":{"TurnCompleted":{"id":"failed","status":"Failed","output":""}} }]),
        );
        let messages = items(&mut s);
        assert_eq!(messages.len(), 1);
        assert_eq!(messages[0]["text"], "Agent turn failed.");
        assert_eq!(messages[0]["status"], "failed");
        project(
            &mut s,
            json!([
                {"sequence":2,"event":{"TurnStarted":{"id":"empty"}}},
                {"sequence":3,"event":{"Message":{"role":"assistant","text":""}}},
                {"sequence":4,"event":{"TurnCompleted":{"id":"empty","status":"Failed","output":""}}}
            ]),
        );
        let messages = items(&mut s);
        assert_eq!(messages.len(), 2);
        assert_eq!(messages[1]["id"], "execution:assistant:3");
        assert_eq!(messages[1]["text"], "Agent turn failed.");
        assert_eq!(messages[1]["status"], "failed");
    }
    #[test]
    fn authoritative_message_indexes_once_and_preserves_stream_ids_and_boundaries() {
        let mut s = setup();
        // Count message writes and the body changes that drive the FTS triggers.
        s.db.execute_batch("CREATE TEMP TABLE message_writes(item_id TEXT,body_changed INTEGER);
            CREATE TEMP TRIGGER count_message_insert AFTER INSERT ON messages BEGIN INSERT INTO message_writes VALUES(new.item_id,1); END;
            CREATE TEMP TRIGGER count_message_update AFTER UPDATE ON messages BEGIN INSERT INTO message_writes VALUES(new.item_id,old.text IS NOT new.text); END;").unwrap();
        project(
            &mut s,
            json!([
                {"sequence":1,"event":{"TextDelta":{"text":"Temporary"}}},
                {"sequence":2,"event":{"TextDelta":{"text":" draft"}}},
                {"sequence":3,"event":{"Message":{"role":"assistant","text":"Authoritative body"}}}
            ]),
        );
        let first = items(&mut s)[0].clone();
        assert_eq!(first["id"], "execution:assistant:1");
        assert_eq!(first["text"], "Authoritative body");
        assert_eq!(first["status"], "");
        assert_eq!(
            s.db.query_row(
                "SELECT count(*),sum(body_changed) FROM message_writes",
                [],
                |r| Ok((r.get::<_, i64>(0)?, r.get::<_, i64>(1)?))
            )
            .unwrap(),
            (1, 1)
        );
        assert_eq!(first["revision"], 0);
        project(
            &mut s,
            json!([{ "sequence":4,"event":{"TextDelta":{"text":"Previously displayed"}} }]),
        );
        let before = items(&mut s)[1].clone();
        s.db.execute("DELETE FROM message_writes", []).unwrap();
        project(
            &mut s,
            json!([
                {"sequence":5,"event":{"TextDelta":{"text":" intermediate text"}}},
                {"sequence":6,"event":{"Message":{"role":"assistant","text":"Final corrected body"}}}
            ]),
        );
        let after = items(&mut s)[1].clone();
        assert_eq!(after["id"], before["id"]);
        assert_eq!(after["sequence"], before["sequence"]);
        assert_eq!(after["text"], "Final corrected body");
        assert_eq!(
            after["revision"].as_i64().unwrap(),
            before["revision"].as_i64().unwrap() + 1
        );
        assert_eq!(
            s.db.query_row(
                "SELECT count(*),sum(body_changed) FROM message_writes",
                [],
                |r| Ok((r.get::<_, i64>(0)?, r.get::<_, i64>(1)?))
            )
            .unwrap(),
            (1, 1)
        );
        assert_eq!(
            s.call(&json!({"op":"searchThreads","query":"corrected"}))
                .unwrap()["items"][0]["id"],
            "t"
        );
        assert!(
            s.call(&json!({"op":"searchThreads","query":"intermediate"}))
                .unwrap()["items"]
                .as_array()
                .unwrap()
                .is_empty()
        );
        s.db.execute("DELETE FROM message_writes", []).unwrap();
        project(
            &mut s,
            json!([
                {"sequence":7,"event":{"TextDelta":{"text":"Before tool"}}},
                {"sequence":8,"event":{"ToolStarted":{"id":"tool","name":"Read","input":{}}}},
                {"sequence":9,"event":{"Message":{"role":"assistant","text":"After tool"}}}
            ]),
        );
        let messages = items(&mut s);
        assert_eq!(messages[2]["id"], "execution:assistant:7");
        assert_eq!(messages[2]["text"], "Before tool");
        assert_eq!(messages[3]["kind"], "tool");
        assert_eq!(messages[4]["id"], "execution:assistant:9");
        assert_eq!(messages[4]["text"], "After tool");
        assert_eq!(
            s.db.query_row("SELECT count(*) FROM message_writes", [], |r| r
                .get::<_, i64>(0))
                .unwrap(),
            3
        );
        s.db.execute("DELETE FROM message_writes", []).unwrap();
        project(
            &mut s,
            json!([
                {"sequence":10,"event":{"TextDelta":{"text":"Before user"}}},
                {"sequence":11,"event":{"Message":{"role":"user","text":"Interleaved input"}}},
                {"sequence":12,"event":{"TextDelta":{"text":" continuation"}}},
                {"sequence":13,"event":{"Message":{"role":"assistant","text":"Corrected continuation"}}}
            ]),
        );
        let messages = items(&mut s);
        assert_eq!(messages[5]["id"], "execution:assistant:10");
        assert_eq!(messages[5]["text"], "Corrected continuation");
        assert_eq!(messages[6]["id"], "execution:user:11");
        let writes =
            s.db.prepare("SELECT item_id FROM message_writes ORDER BY rowid")
                .unwrap()
                .query_map([], |r| r.get::<_, String>(0))
                .unwrap()
                .collect::<std::result::Result<Vec<_>, _>>()
                .unwrap();
        assert_eq!(
            writes,
            [
                "execution:assistant:10",
                "execution:user:11",
                "execution:assistant:10"
            ]
        );
    }
    #[test]
    fn combined_event_tags_and_empty_turn_completion_still_flush_deltas() {
        let mut s = setup();
        project(
            &mut s,
            json!([
                {"sequence":1,"event":{"TextDelta":{"text":"Previous turn fragment"}}},
                {"sequence":2,"event":{"TurnStarted":{"id":"next"},"Message":{"role":"assistant","text":"New turn message"}}},
                {"sequence":3,"event":{"TextDelta":{"text":"Keep unfinished output"}}},
                {"sequence":4,"event":{"TurnCompleted":{"output":"","status":"Interrupted"}}}
            ]),
        );
        let messages = items(&mut s);
        assert_eq!(messages.len(), 3);
        assert_eq!(messages[0]["id"], "execution:assistant:1");
        assert_eq!(messages[0]["text"], "Previous turn fragment");
        assert_eq!(messages[1]["id"], "execution:assistant:2");
        assert_eq!(messages[1]["text"], "New turn message");
        assert_eq!(messages[2]["id"], "execution:assistant:3");
        assert_eq!(messages[2]["text"], "Keep unfinished output");
        assert_eq!(messages[2]["status"], "");
    }
    #[test]
    fn event_gap_rolls_back_messages_and_cursor_together() {
        let mut s = setup();
        assert!(
            s.call(
                &json!({"op":"applyExecutionEvents","threadId":"t","response":{"session":"owned-chat","events":[
            {"sequence":1,"event":{"TextDelta":{"text":"Must roll back"}}},
            {"sequence":3,"event":{"TextDelta":{"text":"Gap"}}}
        ],"cursor":3}})
            )
            .is_err()
        );
        assert!(items(&mut s).is_empty());
        assert_eq!(
            s.call(&json!({"op":"threadExecution","threadId":"t"}))
                .unwrap()["execution"]["cursor"],
            0
        );
        assert!(s.call(&json!({"op":"applyExecutionEvents","threadId":"t","response":{"session":"owned-chat","events":[],"cursor":1}})).is_err());
    }
    #[test]
    fn pending_controls_and_exact_provider_reference_survive_page_boundaries() {
        let mut s = setup();
        let reference = json!({"provider":"codex","id":"opaque:/not-a-ui-id","path":null,"model":{"id":"m","route":"proxy"}});
        let response = json!({"session":"owned-chat","events":[{"sequence":1,"event":{"Approval":{"id":"a","kind":"command","payload":{"command":"pwd"}}}}],"cursor":1,"state":{"session":reference,"pending_requests":["a"],"turn":"turn"},"phase":"ready"});
        let e = s
            .call(&json!({"op":"applyExecutionEvents","threadId":"t","response":response}))
            .unwrap()["execution"]
            .clone();
        assert_eq!(e["state"]["session"], reference);
        assert_eq!(e["requests"][0]["payload"]["command"], "pwd");
        let e=s.call(&json!({"op":"applyExecutionEvents","threadId":"t","response":{"session":"owned-chat","events":[],"cursor":1,"state":{"session":reference,"pending_requests":[],"turn":"turn"}}})).unwrap()["execution"].clone();
        assert_eq!(e["requests"], json!([]));
    }
    #[test]
    fn unchanged_empty_poll_reads_while_another_connection_owns_writer_lock() {
        let mut source = setup();
        let poll = json!({"op":"applyExecutionEvents","threadId":"t","response":{"session":"owned-chat","cursor":0,"events":[],"has_more":false,"state":{"pending_requests":[],"turn":null},"phase":"ready","error":null}});
        let expected = source.call(&poll).unwrap();
        let directory = Path::new(env!("CARGO_MANIFEST_DIR")).join(format!(
            "../.build/execution-tests/quiet-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        std::fs::create_dir_all(&directory).unwrap();
        let path = directory.join("index.db");
        source
            .db
            .execute("VACUUM INTO ?1", [path.to_str().unwrap()])
            .unwrap();
        let mut reader = Store::open(&path).unwrap();
        reader.db.busy_timeout(std::time::Duration::ZERO).unwrap();
        let writer = Connection::open(&path).unwrap();
        writer.execute_batch("BEGIN IMMEDIATE").unwrap();
        let before = reader.db.total_changes();
        assert_eq!(reader.call(&poll).unwrap(), expected);
        assert_eq!(reader.db.total_changes(), before);
        // Changed metadata still needs the normal writer transaction.
        let mut changed = poll.clone();
        changed["response"]["phase"] = json!("stopped");
        changed["response"]["error"] = json!("Disconnected");
        assert!(reader.call(&changed).is_err());
        writer.execute_batch("ROLLBACK").unwrap();
        let applied = reader.call(&changed).unwrap();
        assert_eq!(applied["execution"]["phase"], "stopped");
        assert_eq!(applied["execution"]["error"], "Disconnected");
        reader.call(&json!({"op":"enqueueExecution","threadId":"t","requestId":"pending","action":"prompt","payload":{"text":"Next"}})).unwrap();
        writer.execute_batch("BEGIN IMMEDIATE").unwrap();
        let before = reader.db.total_changes();
        assert_eq!(reader.call(&changed).unwrap()["execution"]["active"], true);
        assert_eq!(reader.db.total_changes(), before);
        assert_eq!(
            reader.call(&json!({"op":"thread","id":"t"})).unwrap()["thread"]["status"],
            "queued"
        );
        writer.execute_batch("ROLLBACK").unwrap();
        drop(reader);
        drop(writer);
        std::fs::remove_dir_all(directory).unwrap();
    }
    #[test]
    fn equal_empty_poll_still_reconciles_requests_and_changed_state() {
        let mut s = setup();
        let mut poll = json!({"op":"applyExecutionEvents","threadId":"t","response":{"session":"owned-chat","cursor":1,"events":[{"sequence":1,"event":{"Approval":{"id":"done","kind":"command","payload":{"command":"pwd"}}}}],"has_more":true,"state":{"pending_requests":[],"turn":null},"phase":"ready","error":null}});
        let initial = s.call(&poll).unwrap();
        assert_eq!(
            initial["execution"]["requests"].as_array().unwrap().len(),
            1
        );
        poll["response"]["events"] = json!([]);
        poll["response"]["has_more"] = json!(false);
        let reconciled = s.call(&poll).unwrap();
        assert_eq!(reconciled["execution"]["requests"], json!([]));
        assert_eq!(reconciled["execution"]["active"], false);
        assert_eq!(
            s.call(&json!({"op":"thread","id":"t"})).unwrap()["thread"]["status"],
            "idle"
        );
        let changes = s.db.total_changes();
        assert_eq!(s.call(&poll).unwrap(), reconciled);
        assert_eq!(s.db.total_changes(), changes);
        poll["response"]["state"]["turn"] = json!("new-turn");
        let running = s.call(&poll).unwrap();
        assert_eq!(running["execution"]["active"], true);
        assert_eq!(
            s.call(&json!({"op":"thread","id":"t"})).unwrap()["thread"]["status"],
            "running"
        );
        // Stale and invalid responses still take normal validation paths.
        poll["response"]["cursor"] = json!(0);
        poll["response"]["state"]["turn"] = Value::Null;
        assert_eq!(
            s.call(&poll).unwrap()["execution"]["state"]["turn"],
            "new-turn"
        );
        poll["response"]["session"] = json!("wrong-session");
        assert!(s.call(&poll).is_err());
        poll["response"]["session"] = json!("owned-chat");
        poll["response"]["events"] = Value::Null;
        assert!(s.call(&poll).is_err());
    }
    #[test]
    fn native_model_effort_updates_preserve_drafts_and_launch_on_the_owning_host() {
        let mut s = setup();
        s.call(&json!({"op":"executionTargets","items":[{"id":"local","host":"local","node_id":"local-node","cwd":"/work/local","local":true}]})).unwrap();
        for (project, node, cwd) in [
            ("target", "server-node", "/srv/repo"),
            ("local", "local-node", "/work/local"),
        ] {
            for provider in ["codex", "claude"] {
                let id = format!("{project}-{provider}");
                s.call(&json!({"op":"write","threads":[{"id":id,"projectId":project,"provider":provider,"title":"Chat","model":"m","updatedAt":123}],"drafts":[{"threadId":id,"text":"Keep this draft"}]})).unwrap();
                let mut request = json!({"op":"configureExecutionModel","threadId":id,"provider":provider,"model":"m","effort":"high","nodeId":node,"cwd":cwd});
                for effort in [json!("high"), json!("low"), Value::Null, json!("high")] {
                    request["effort"] = effort.clone();
                    let changed = s.call(&request).unwrap();
                    assert_eq!(changed["thread"]["effort"], effort);
                    assert_eq!(changed["thread"]["updatedAt"], 123);
                    assert_eq!(
                        s.call(&json!({"op":"draft","threadId":id})).unwrap()["text"],
                        "Keep this draft"
                    );
                    let writes = s.db.total_changes();
                    assert_eq!(s.call(&request).unwrap(), changed);
                    assert_eq!(s.db.total_changes(), writes);
                }
                for effort in [json!("unsupported"), json!(""), json!(5), json!(["high"])] {
                    request["effort"] = effort;
                    assert!(s.call(&request).is_err());
                }
                let execution = s
                    .call(&json!({"op":"bindExecution","threadId":id,"session":id}))
                    .unwrap();
                assert_eq!(execution["execution"]["launch"]["effort"], "high");
                assert_eq!(execution["execution"]["nodeId"], node);
                request["effort"] = json!("low");
                assert!(s.call(&request).is_err());
            }
        }
    }
    #[test]
    fn deltas_are_coalesced_before_fts_writes_and_stale_snapshots_do_not_regress_state() {
        let mut s = setup();
        let events: Vec<_> = (1..=200)
            .map(|sequence| json!({"sequence":sequence,"event":{"TextDelta":{"text":"word "}}}))
            .collect();
        let page = json!({"session":"owned-chat","events":events,"cursor":200,"state":{"turn":"current","pending_requests":[]},"phase":"ready"});
        s.call(&json!({"op":"applyExecutionEvents","threadId":"t","response":page}))
            .unwrap();
        assert_eq!(items(&mut s)[0]["revision"], 0);
        assert_eq!(items(&mut s)[0]["text"].as_str().unwrap().len(), 1000);
        let stale = json!({"session":"owned-chat","events":[{"sequence":1,"event":{"TextDelta":{"text":"word "}}}],"cursor":1,"state":{"turn":null},"phase":"stopped"});
        let result = s
            .call(&json!({"op":"applyExecutionEvents","threadId":"t","response":stale}))
            .unwrap();
        assert_eq!(result["execution"]["state"]["turn"], "current");
        assert_eq!(result["execution"]["phase"], "ready");
        assert_eq!(items(&mut s)[0]["revision"], 0);
        assert!(s.call(&json!({"op":"applyExecutionEvents","threadId":"t","response":{"session":"another-chat","events":[],"cursor":200}})).is_err());
    }
    #[test]
    fn pending_command_pages_reach_later_chats_without_settling_old_receipts() {
        let mut s = setup();
        for n in 0..205 {
            s.call(&json!({"op":"enqueueExecution","threadId":"t","requestId":format!("r{n}"),"action":"queue","payload":{"text":"same intentional text"}})).unwrap();
        }
        let mut after = 0;
        let mut count = 0;
        loop {
            let page = s
                .call(&json!({"op":"executionCommands","after":after,"limit":80}))
                .unwrap();
            let commands = page["commands"].as_array().unwrap();
            assert!(commands.len() <= 80);
            after = commands.last().unwrap()["sequence"].as_i64().unwrap();
            count += commands.len();
            if page["hasMore"] == false {
                break;
            }
        }
        assert_eq!(count, 205);
    }
    #[test]
    fn remote_icon_paths_are_not_treated_as_local_and_locality_changes_are_revisioned() {
        let mut s = setup();
        let before = s.call(&json!({"op":"projects"})).unwrap();
        assert_eq!(before["items"][0]["localFilesAvailable"], false);
        s.call(&json!({"op":"executionTargets","items":[{"id":"target","host":"local","node_id":"server-node","cwd":"/srv/repo","repository":"owner/repo","title":"Repo","local":true}]})).unwrap();
        let changes = s
            .call(&json!({"op":"projectChanges","afterRevision":before["revision"]}))
            .unwrap();
        assert_eq!(changes["items"][0]["project"]["localFilesAvailable"], true);
        assert_eq!(
            s.call(&json!({"op":"thread","id":"t"})).unwrap()["project"]["localFilesAvailable"],
            true
        );
        assert_eq!(
            s.call(&json!({"op":"searchThreads","query":"Chat"}))
                .unwrap()["items"][0]["localFilesAvailable"],
            true
        );
    }
    #[test]
    fn configured_icon_sources_reach_project_routes_without_changing_local_overrides() {
        let mut s = setup();
        for (host, local, icon) in [
            ("local", true, "assets/brand.svg"),
            ("remote-alias", false, "/srv/private/brand.png"),
        ] {
            s.call(&json!({"op":"write","projects":[{"id":"target","title":"Repo","iconPath":"/Users/viewer/custom.png"}],"threads":[{"id":"child","projectId":"target","provider":"codex","title":"Child","parentId":"t"}],"drafts":[{"threadId":"t","text":"Unsent reply"}]})).unwrap();
            let before = s.call(&json!({"op":"projects"})).unwrap();
            let inventory = json!({"op":"executionTargets","items":[{"id":"target","host":host,"node_id":"server-node","cwd":"/srv/repo","repository":"owner/repo","title":"Repo","local":local,"icon":icon}]});
            s.call(&inventory).unwrap();
            let source = json!({"nodeId":"server-node","repository":"owner/repo","cwd":"/srv/repo","icon":icon});
            let routes = [
                s.call(&json!({"op":"project","id":"target"})).unwrap()["project"].clone(),
                s.call(&json!({"op":"projects"})).unwrap()["items"][0].clone(),
                s.call(&json!({"op":"projectChanges","afterRevision":before["revision"]}))
                    .unwrap()["items"][0]["project"]
                    .clone(),
                s.call(&json!({"op":"searchThreads","query":"Chat"}))
                    .unwrap()["items"][0]
                    .clone(),
                s.call(&json!({"op":"thread","id":"t"})).unwrap()["project"].clone(),
                s.call(&json!({"op":"thread","id":"child"})).unwrap()["project"].clone(),
            ];
            for route in routes {
                assert_eq!(route["iconSource"], source);
                assert_eq!(route["localFilesAvailable"], local);
                assert_eq!(route["iconPath"], "/Users/viewer/custom.png");
            }
            let saved = s.call(&json!({"op":"project","id":"target"})).unwrap();
            assert_eq!(saved["project"]["id"], "target");
            assert_eq!(saved["project"]["title"], "Repo");
            assert_eq!(
                s.call(&json!({"op":"draft","threadId":"t"})).unwrap()["text"],
                "Unsent reply"
            );
            let writes = s.db.total_changes();
            s.call(&inventory).unwrap();
            assert_eq!(s.db.total_changes(), writes);
            assert_eq!(
                s.call(&json!({"op":"project","id":"target"})).unwrap(),
                saved
            );
        }
        let plan: String = s.db.query_row("EXPLAIN QUERY PLAN SELECT local_files,node_id,repository,cwd,icon FROM execution_targets WHERE project_id=?1", ["target"], |r| r.get(3)).unwrap();
        assert!(
            plan.contains(
                "SEARCH execution_targets USING INDEX sqlite_autoindex_execution_targets_1"
            ),
            "{plan}"
        );
        let plan: String = s.db.query_row("EXPLAIN QUERY PLAN SELECT id,title,path,environment,icon_path FROM projects WHERE (title,id)>(?1 COLLATE NOCASE,?2) ORDER BY title COLLATE NOCASE,id", params!["Repo", "target"], |r| r.get(3)).unwrap();
        assert!(
            plan.contains("SEARCH projects USING COVERING INDEX project_catalog"),
            "{plan}"
        );
    }
    #[test]
    fn icon_only_sync_revisions_and_clears_owner_path_without_touching_project_identity() {
        let mut s = setup();
        s.call(&json!({"op":"write","projects":[{"id":"target","title":"Repo","iconPath":"viewer.svg"}],"drafts":[{"threadId":"t","text":"Keep this draft"}]})).unwrap();
        let mut inventory = json!({"op":"executionTargets","items":[{"id":"target","host":"local","node_id":"server-node","cwd":"/srv/repo","repository":"owner/repo","title":"Repo","icon":"owner.svg"}]});
        for icon in [json!("owner.svg"), json!("/srv/another.png"), Value::Null] {
            let before = s.call(&json!({"op":"projects"})).unwrap();
            inventory["items"][0]["icon"] = icon.clone();
            s.call(&inventory).unwrap();
            let changes = s
                .call(&json!({"op":"projectChanges","afterRevision":before["revision"]}))
                .unwrap();
            assert!(changes["revision"].as_i64().unwrap() > before["revision"].as_i64().unwrap());
            assert_eq!(changes["items"].as_array().unwrap().len(), 1);
            let updated = &changes["items"][0]["project"];
            assert_eq!(updated["iconSource"]["icon"], icon);
            assert_eq!(updated["iconPath"], "viewer.svg");
            assert_eq!(updated["id"], "target");
            assert_eq!(updated["title"], "Repo");
            assert_eq!(
                s.call(&json!({"op":"draft","threadId":"t"})).unwrap()["text"],
                "Keep this draft"
            );
        }
        inventory["items"][0]["icon"] = json!("owner.svg");
        s.call(&inventory).unwrap();
        inventory["items"][0]
            .as_object_mut()
            .unwrap()
            .remove("icon");
        s.call(&inventory).unwrap();
        let updated = s.call(&json!({"op":"project","id":"target"})).unwrap();
        assert!(updated["project"]["iconSource"]["icon"].is_null());
        assert_eq!(updated["project"]["iconPath"], "viewer.svg");
        let writes = s.db.total_changes();
        s.call(&inventory).unwrap();
        assert_eq!(s.db.total_changes(), writes);
    }
    #[test]
    fn icon_sources_require_routing_and_invalid_metadata_rolls_back_inventory() {
        let mut s = setup();
        s.call(&json!({"op":"write","projects":[{"id":"ordinary","title":"Ordinary"}]}))
            .unwrap();
        assert!(
            s.call(&json!({"op":"project","id":"ordinary"})).unwrap()["project"]
                .get("iconSource")
                .is_none()
        );
        s.call(&json!({"op":"executionTargets","items":[{"id":"target","host":"local","node_id":"server-node","cwd":"/srv/repo","title":"Repo","icon":"owner.svg"}]})).unwrap();
        assert!(
            s.call(&json!({"op":"project","id":"target"})).unwrap()["project"]
                .get("iconSource")
                .is_none()
        );
        s.db.execute("UPDATE execution_targets SET node_id='',repository='owner/repo' WHERE project_id='target'", []).unwrap();
        assert!(
            s.call(&json!({"op":"project","id":"target"})).unwrap()["project"]
                .get("iconSource")
                .is_none()
        );
        let before = s.call(&json!({"op":"projects"})).unwrap();
        for bad in [json!(42), json!(false), json!({"path":"brand.svg"})] {
            assert!(s.call(&json!({"op":"executionTargets","items":[
                {"id":"target","host":"local","node_id":"server-node","cwd":"/srv/repo","repository":"owner/repo","title":"Changed","icon":"changed.svg"},
                {"id":"invalid","host":"local","node_id":"server-node","cwd":"/srv/invalid","repository":"owner/invalid","icon":bad}
            ]})).is_err());
            assert_eq!(s.call(&json!({"op":"projects"})).unwrap(), before);
        }
    }
    #[test]
    fn owner_icon_migration_preserves_local_icon_draft_and_revision_updates() {
        let mut s = setup();
        s.call(&json!({"op":"write","projects":[{"id":"target","title":"Repo","iconPath":"viewer.svg"}],"drafts":[{"threadId":"t","text":"Saved draft"}]})).unwrap();
        s.db.execute_batch("DROP TRIGGER project_choice_target_update; DROP TRIGGER execution_target_icon_update; ALTER TABLE execution_targets DROP COLUMN icon").unwrap();
        let directory = Path::new(env!("CARGO_MANIFEST_DIR")).join(format!(
            "../.build/execution-tests/icon-migration-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        std::fs::create_dir_all(&directory).unwrap();
        let path = directory.join("index.db");
        s.db.execute("VACUUM INTO ?1", [path.to_str().unwrap()])
            .unwrap();
        let mut reopened = Store::open(&path).unwrap();
        let before = reopened
            .call(&json!({"op":"project","id":"target"}))
            .unwrap();
        assert_eq!(
            before["project"]["iconSource"],
            json!({"nodeId":"server-node","repository":"owner/repo","cwd":"/srv/repo","icon":null})
        );
        assert_eq!(before["project"]["iconPath"], "viewer.svg");
        assert_eq!(before["project"]["title"], "Repo");
        assert_eq!(
            reopened
                .call(&json!({"op":"draft","threadId":"t"}))
                .unwrap()["text"],
            "Saved draft"
        );
        reopened.call(&json!({"op":"executionTargets","items":[{"id":"target","host":"local","node_id":"server-node","cwd":"/srv/repo","repository":"owner/repo","title":"Repo","icon":"owner.svg"}]})).unwrap();
        let changes = reopened
            .call(&json!({"op":"projectChanges","afterRevision":before["revision"]}))
            .unwrap();
        assert_eq!(
            changes["items"][0]["project"]["iconSource"]["icon"],
            "owner.svg"
        );
        assert_eq!(changes["items"][0]["project"]["iconPath"], "viewer.svg");
        drop(reopened);
        std::fs::remove_dir_all(directory).unwrap();
    }
    #[test]
    fn reopened_index_continues_one_assistant_block_and_same_pending_command() {
        let mut s = setup();
        s.call(&json!({"op":"enqueueExecution","threadId":"t","requestId":"durable-id","action":"prompt","payload":{"text":"remember"}})).unwrap();
        project(
            &mut s,
            json!([{"sequence":1,"event":{"TextDelta":{"text":"Partial "}}}]),
        );
        let directory = Path::new(env!("CARGO_MANIFEST_DIR")).join(format!(
            "../.build/execution-tests/{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        std::fs::create_dir_all(&directory).unwrap();
        let path = directory.join("index.db");
        s.db.execute("VACUUM INTO ?1", [path.to_str().unwrap()])
            .unwrap();
        let mut reopened = Store::open(&path).unwrap();
        assert_eq!(
            reopened.call(&json!({"op":"executionCommands"})).unwrap()["commands"][0]["requestId"],
            "durable-id"
        );
        project(
            &mut reopened,
            json!([
                {"sequence":2,"event":{"TextDelta":{"text":"answer"}}},
                {"sequence":3,"event":{"Message":{"role":"assistant","text":"Partial answer"}}},
                {"sequence":4,"event":{"TurnCompleted":{"output":"Partial answer","status":"Completed"}}}
            ]),
        );
        let messages = items(&mut reopened);
        assert_eq!(messages.len(), 1);
        assert_eq!(messages[0]["id"], "execution:assistant:1");
        assert_eq!(messages[0]["text"], "Partial answer");
        drop(reopened);
        std::fs::remove_dir_all(directory).unwrap();
    }
    #[test]
    fn live_subagents_require_owned_spawn_keep_nested_parent_and_are_read_only() {
        let mut s = setup();
        project(
            &mut s,
            json!([
                {"sequence":1,"event":{"Session":{"provider":"codex","id":"provider-root","path":null}}},
                {"sequence":2,"event":{"Subagent":{"id":"unrelated","status":"completed"}}},
                {"sequence":3,"event":{"Subagent":{"id":"grandchild","parent_id":"child","title":"Nested research","status":"running"}}},
                {"sequence":4,"event":{"Subagent":{"id":"child","parent_id":"provider-root","title":"Research","status":"running"}}},
                {"sequence":5,"event":{"Subagent":{"id":"grandchild","status":"completed","output":"Found result"}}}
            ]),
        );
        let children = s.call(&json!({"op":"subagents","parentId":"t"})).unwrap()["items"].clone();
        assert_eq!(children.as_array().unwrap().len(), 1);
        let child = children[0]["id"].clone();
        let nested = s.call(&json!({"op":"subagents","parentId":child})).unwrap()["items"].clone();
        assert_eq!(nested.as_array().unwrap().len(), 1);
        assert_eq!(nested[0]["title"], "Nested research");
        assert_eq!(nested[0]["status"], "completed");
        let grandchild = nested[0]["id"].clone();
        assert_eq!(
            s.call(&json!({"op":"threadExecution","threadId":grandchild}))
                .unwrap()["ownerThreadId"],
            "t"
        );
        assert_eq!(
            s.call(&json!({"op":"thread","id":grandchild})).unwrap()["thread"]["canExecute"],
            false
        );
        assert!(
            s.call(
                &json!({"op":"bindExecution","threadId":grandchild,"session":"must-not-launch"})
            )
            .is_err()
        );
        assert_eq!(
            s.call(&json!({"op":"messages","threadId":grandchild}))
                .unwrap()["items"][0]["text"],
            "Found result"
        );
        assert!(items(&mut s).is_empty());
    }
    #[test]
    fn older_claude_subagent_runs_cannot_overwrite_latest_output() {
        let mut s = setup();
        s.db.execute("UPDATE threads SET provider='claude' WHERE id='t'", [])
            .unwrap();
        project(
            &mut s,
            json!([
                {"sequence":1,"event":{"Subagent":{"id":"child","parent_id":"root","run_id":"002","status":"completed","output":"Latest"}}},
                {"sequence":2,"event":{"Subagent":{"id":"child","parent_id":"root","run_id":"001","status":"running","output":"Stale"}}}
            ]),
        );
        let child = s.call(&json!({"op":"subagents","parentId":"t"})).unwrap()["items"][0].clone();
        assert_eq!(child["status"], "completed");
        assert_eq!(
            s.call(&json!({"op":"messages","threadId":child["id"]}))
                .unwrap()["items"][0]["text"],
            "Latest"
        );
    }
    #[test]
    fn active_execution_pages_use_index_and_stop_tracking_completed_chats() {
        let mut s = setup();
        let response = |state| json!({"op":"applyExecutionEvents","threadId":"t","response":{"session":"owned-chat","events":[],"cursor":0,"state":state}});
        assert_eq!(
            s.call(&json!({"op":"executionActive"})).unwrap()["executions"],
            json!([])
        );
        s.call(&response(json!({"turn":"turn"}))).unwrap();
        assert_eq!(
            s.call(&json!({"op":"executionActive"})).unwrap()["executions"][0]["threadId"],
            "t"
        );
        assert_eq!(
            s.call(&json!({"op":"executionActive","afterThreadId":"t"}))
                .unwrap()["executions"],
            json!([])
        );
        let plan:String=s.db.query_row("EXPLAIN QUERY PLAN SELECT thread_id FROM executions WHERE active=1 AND thread_id>'a' ORDER BY thread_id LIMIT 20",[],|r|r.get(3)).unwrap();
        assert!(plan.contains("execution_active"), "{plan}");
        s.call(&response(json!({"turn":null}))).unwrap();
        assert_eq!(
            s.call(&json!({"op":"executionActive"})).unwrap()["executions"],
            json!([])
        );
        s.call(&response(json!({"goal":{"status":"active"}})))
            .unwrap();
        assert_eq!(
            s.call(&json!({"op":"executionActive"})).unwrap()["executions"][0]["threadId"],
            "t"
        );
        s.call(&response(
            json!({"goal":{"status":"active"},"outcome_uncertain":true}),
        ))
        .unwrap();
        assert_eq!(
            s.call(&json!({"op":"executionActive"})).unwrap()["executions"],
            json!([])
        );
    }
    #[test]
    fn completed_command_keeps_unread_event_pages_active_without_marking_chat_running() {
        let mut s = setup();
        s.call(&json!({"op":"enqueueExecution","threadId":"t","requestId":"prompt","action":"prompt","payload":{"text":"hello"}})).unwrap();
        let mut page = json!({"op":"applyExecutionEvents","threadId":"t","response":{"session":"owned-chat","cursor":1,"events":[{"sequence":1,"event":{"Command":{"request_id":"prompt","status":"completed"}}}],"has_more":true,"state":{"turn":null,"pending_requests":[],"stopped":true},"phase":"stopped","error":null}});
        assert_eq!(s.call(&page).unwrap()["execution"]["active"], true);
        assert_eq!(
            s.call(&json!({"op":"thread","id":"t"})).unwrap()["thread"]["status"],
            "idle"
        );
        assert!(
            s.call(&json!({"op":"executionCommands"})).unwrap()["commands"]
                .as_array()
                .unwrap()
                .is_empty()
        );
        assert_eq!(
            s.call(&json!({"op":"executionActive"})).unwrap()["executions"][0]["threadId"],
            "t"
        );
        let mut stale = page.clone();
        stale["response"]["events"] = json!([]);
        stale["response"]["cursor"] = json!(0);
        stale["response"]["has_more"] = json!(false);
        assert_eq!(s.call(&stale).unwrap()["execution"]["hasMore"], true);
        let mut without_cursor = stale.clone();
        without_cursor["response"]
            .as_object_mut()
            .unwrap()
            .remove("cursor");
        assert_eq!(
            s.call(&without_cursor).unwrap()["execution"]["hasMore"],
            true
        );
        // Neither new local commands nor their receipts can discard an unread-page marker.
        s.call(&json!({"op":"enqueueExecution","threadId":"t","requestId":"interrupt","action":"interrupt","payload":{}})).unwrap();
        let receipt=s.call(&json!({"op":"executionReceipt","threadId":"t","requestId":"interrupt","receipt":{"status":"completed"}})).unwrap();
        assert_eq!(receipt["execution"]["hasMore"], true);
        assert_eq!(receipt["execution"]["active"], true);
        page["receiptRevision"] = receipt["execution"]["receiptRevision"].clone();
        page["response"]["cursor"] = json!(2);
        page["response"]["events"] = json!([{ "sequence":2,"event":{"Message":{"role":"assistant","text":"Previously unread output"}} }]);
        assert_eq!(s.call(&page).unwrap()["execution"]["active"], true);
        assert_eq!(items(&mut s)[0]["text"], "Previously unread output");
        // An invalid page must leave both its saved cursor and backlog flag intact.
        let mut gap = page.clone();
        gap["response"]["cursor"] = json!(4);
        gap["response"]["events"] = json!([{ "sequence":4,"event":{"TextDelta":{"text":"Gap"}} }]);
        gap["response"]["has_more"] = json!(false);
        assert!(s.call(&gap).is_err());
        assert_eq!(
            s.call(&json!({"op":"threadExecution","threadId":"t"}))
                .unwrap()["execution"]["cursor"],
            2
        );
        page["response"]["events"] = json!([]);
        page["response"]["has_more"] = json!(false);
        let done = s.call(&page).unwrap();
        assert_eq!(done["applied"], 0);
        assert_eq!(done["execution"]["hasMore"], false);
        assert_eq!(done["execution"]["active"], false);
        assert!(
            s.call(&json!({"op":"executionActive"})).unwrap()["executions"]
                .as_array()
                .unwrap()
                .is_empty()
        );
        let writes = s.db.total_changes();
        assert_eq!(s.call(&page).unwrap(), done);
        assert_eq!(s.db.total_changes(), writes);
    }
    #[test]
    fn unread_event_pages_survive_reopen_and_older_execution_schema_migrates() {
        let mut s = setup();
        let mut page = json!({"op":"applyExecutionEvents","threadId":"t","response":{"session":"owned-chat","cursor":1,"events":[{"sequence":1,"event":{"Message":{"role":"assistant","text":"Saved output"}}}],"has_more":true,"state":{"turn":null,"pending_requests":[]},"phase":"ready","error":null}});
        s.call(&page).unwrap();
        let directory = Path::new(env!("CARGO_MANIFEST_DIR")).join(format!(
            "../.build/execution-tests/backlog-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        std::fs::create_dir_all(&directory).unwrap();
        let path = directory.join("index.db");
        s.db.execute("VACUUM INTO ?1", [path.to_str().unwrap()])
            .unwrap();
        let mut reopened = Store::open(&path).unwrap();
        let resumed = reopened.call(&json!({"op":"executionActive"})).unwrap();
        assert_eq!(resumed["executions"][0]["threadId"], "t");
        assert_eq!(resumed["executions"][0]["hasMore"], true);
        assert_eq!(resumed["executions"][0]["cursor"], 1);
        // Model a pre-backlog schema with an ordinary active runtime session.
        page["response"]["events"] = json!([]);
        page["response"]["state"]["turn"] = json!("live-turn");
        reopened.call(&page).unwrap();
        reopened
            .db
            .execute_batch("ALTER TABLE executions DROP COLUMN has_more; ALTER TABLE executions DROP COLUMN receipt_revision; ALTER TABLE executions DROP COLUMN turn_failed")
            .unwrap();
        drop(reopened);
        let mut migrated = Store::open(&path).unwrap();
        let saved = migrated
            .call(&json!({"op":"threadExecution","threadId":"t"}))
            .unwrap()["execution"]
            .clone();
        assert_eq!(saved["hasMore"], false);
        assert_eq!(saved["receiptRevision"], 0);
        assert_eq!(
            migrated
                .db
                .query_row(
                    "SELECT turn_failed FROM executions WHERE thread_id='t'",
                    [],
                    |r| r.get::<_, bool>(0)
                )
                .unwrap(),
            false
        );
        assert_eq!(saved["active"], true);
        assert_eq!(saved["session"], "owned-chat");
        assert_eq!(saved["cursor"], 1);
        assert_eq!(saved["state"]["turn"], "live-turn");
        assert_eq!(items(&mut migrated)[0]["text"], "Saved output");
        drop(migrated);
        std::fs::remove_dir_all(directory).unwrap();
    }
    #[test]
    fn receipt_fence_survives_reopen_and_requires_a_subsequent_event_page() {
        let mut s = setup();
        s.call(&json!({"op":"enqueueExecution","threadId":"t","requestId":"prompt","action":"prompt","payload":{"text":"hello"}})).unwrap();
        let mut page = json!({"op":"applyExecutionEvents","threadId":"t","receiptRevision":0,"response":{"session":"owned-chat","cursor":0,"events":[],"has_more":false,"state":{"turn":null,"pending_requests":[]},"phase":"ready","error":null}});
        let receipt=s.call(&json!({"op":"executionReceipt","threadId":"t","requestId":"prompt","receipt":{"status":"completed"}})).unwrap();
        assert_eq!(receipt["execution"]["receiptRevision"], 1);
        assert_eq!(receipt["execution"]["hasMore"], true);
        assert_eq!(receipt["execution"]["active"], true);
        assert_eq!(
            s.call(&json!({"op":"thread","id":"t"})).unwrap()["thread"]["status"],
            "idle"
        );
        assert_eq!(s.call(&page).unwrap()["execution"]["hasMore"], true);
        for token in [None, Some(json!(null)), Some(json!("1"))] {
            let mut invalid = page.clone();
            if let Some(token) = token {
                invalid["receiptRevision"] = token;
            } else {
                invalid.as_object_mut().unwrap().remove("receiptRevision");
            }
            assert_eq!(s.call(&invalid).unwrap()["execution"]["hasMore"], true);
        }
        let directory = Path::new(env!("CARGO_MANIFEST_DIR")).join(format!(
            "../.build/execution-tests/receipt-fence-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        std::fs::create_dir_all(&directory).unwrap();
        let path = directory.join("index.db");
        s.db.execute("VACUUM INTO ?1", [path.to_str().unwrap()])
            .unwrap();
        let mut reopened = Store::open(&path).unwrap();
        let saved =
            reopened.call(&json!({"op":"executionActive"})).unwrap()["executions"][0].clone();
        assert_eq!(saved["receiptRevision"], 1);
        assert_eq!(saved["hasMore"], true);
        // A fresh event page settles the marker; its journal receipt must not create another fence.
        page["receiptRevision"] = json!(1);
        page["response"]["cursor"] = json!(1);
        page["response"]["events"] = json!([{ "sequence":1,"event":{"Command":{"request_id":"prompt","status":"completed"}} }]);
        let drained = reopened.call(&page).unwrap();
        assert_eq!(drained["execution"]["receiptRevision"], 1);
        assert_eq!(drained["execution"]["hasMore"], false);
        assert_eq!(drained["execution"]["active"], false);
        reopened.call(&json!({"op":"executionReceipt","threadId":"t","requestId":"prompt","receipt":{"status":"completed"}})).unwrap();
        page["response"]["events"] = json!([]);
        assert_eq!(reopened.call(&page).unwrap()["execution"]["hasMore"], true);
        page["receiptRevision"] = json!(2);
        let done = reopened.call(&page).unwrap();
        assert_eq!(done["execution"]["receiptRevision"], 2);
        assert_eq!(done["execution"]["hasMore"], false);
        assert_eq!(done["execution"]["active"], false);
        drop(reopened);
        std::fs::remove_dir_all(directory).unwrap();
    }
    #[test]
    fn delayed_submit_receipt_cannot_restore_queued_bubble_after_completion() {
        let mut s = setup();
        for local in [true, false] {
            let request = if local { "local" } else { "external" };
            if local {
                s.call(&json!({"op":"enqueueExecution","threadId":"t","requestId":request,"action":"prompt","payload":{"text":"hello"}})).unwrap();
            }
            let sequence = if local { 1 } else { 3 };
            project(
                &mut s,
                json!([
                    {"sequence":sequence,"event":{"Message":{"role":"user","request_id":request,"text":"hello","status":"queued"}}},
                    {"sequence":sequence+1,"event":{"Command":{"request_id":request,"status":"completed"}}}
                ]),
            );
            s.call(&json!({"op":"executionReceipt","threadId":"t","requestId":request,"receipt":{"request_id":request,"status":"queued"}})).unwrap();
            assert!(items(&mut s).iter().all(|message| message["status"] == ""));
        }
    }
    #[test]
    fn unhandled_prompt_stays_queued_until_receipt_completes_and_uncertain_is_not_queued() {
        let mut s = setup();
        let enqueue = |request: &str| json!({"op":"enqueueExecution","threadId":"t","requestId":request,"action":"prompt","payload":{"text":"hello"}});
        s.call(&enqueue("one")).unwrap();
        assert_eq!(
            s.call(&json!({"op":"thread","id":"t"})).unwrap()["thread"]["status"],
            "queued"
        );
        let observed=s.call(&json!({"op":"applyExecutionEvents","threadId":"t","response":{"session":"owned-chat","cursor":0,"events":[],"state":{"turn":null,"pending_requests":[]}}})).unwrap();
        assert_eq!(observed["execution"]["active"], true);
        assert_eq!(
            s.call(&json!({"op":"thread","id":"t"})).unwrap()["thread"]["status"],
            "queued"
        );
        let receipt=s.call(&json!({"op":"executionReceipt","threadId":"t","requestId":"one","receipt":{"status":"completed"}})).unwrap();
        assert_eq!(
            s.call(&json!({"op":"thread","id":"t"})).unwrap()["thread"]["status"],
            "idle"
        );
        assert_eq!(receipt["execution"]["active"], true);
        s.call(&json!({"op":"applyExecutionEvents","threadId":"t","receiptRevision":receipt["execution"]["receiptRevision"],"response":{"session":"owned-chat","cursor":0,"events":[],"has_more":false,"state":{"turn":null,"pending_requests":[]}}})).unwrap();
        assert_eq!(
            s.call(&json!({"op":"threadExecution","threadId":"t"}))
                .unwrap()["execution"]["active"],
            false
        );
        s.call(&enqueue("two")).unwrap();
        let receipt=s.call(&json!({"op":"executionReceipt","threadId":"t","requestId":"two","receipt":{"status":"uncertain"}})).unwrap();
        s.call(&json!({"op":"applyExecutionEvents","threadId":"t","receiptRevision":receipt["execution"]["receiptRevision"],"response":{"session":"owned-chat","cursor":0,"events":[],"has_more":false,"state":{"turn":null,"pending_requests":[]}}})).unwrap();
        assert_eq!(
            s.call(&json!({"op":"threadExecution","threadId":"t"}))
                .unwrap()["execution"]["active"],
            false
        );
        let plan:String=s.db.query_row("EXPLAIN QUERY PLAN SELECT 1 FROM execution_commands WHERE thread_id='t' AND status IN ('pending','queued','running','uncertain') AND status!='uncertain'",[],|r|r.get(3)).unwrap();
        assert!(plan.contains("execution_thread_pending"), "{plan}");
    }
    #[test]
    fn draft_retry_retains_completed_identity_until_ack_and_preserves_newer_edits() {
        let mut s = setup();
        let draft = |text: &str| json!({"op":"write","drafts":[{"threadId":"t","text":text}]});
        let enqueue = |request: &str| json!({"op":"enqueueExecution","threadId":"t","requestId":request,"action":"prompt","payload":{"text":"hello"}});
        s.call(&draft("hello")).unwrap();
        s.call(&enqueue("first")).unwrap();
        // Reply was lost; background recovery learns completion before the user retries.
        s.call(&json!({"op":"executionReceipt","threadId":"t","requestId":"first","receipt":{"status":"completed"}})).unwrap();
        let retry = s
            .call(&json!({"op":"executionDraftCommand","threadId":"t","text":"hello"}))
            .unwrap();
        assert_eq!(retry["command"]["requestId"], "first");
        assert_eq!(retry["command"]["status"], "completed");
        assert_eq!(
            s.call(&enqueue("accidental-new-id")).unwrap()["command"]["requestId"],
            "first"
        );
        let acknowledged = s
            .call(&json!({"op":"acknowledgeExecution","threadId":"t","requestId":"first"}))
            .unwrap();
        assert_eq!(acknowledged["cleared"], true);
        assert_eq!(
            s.call(&json!({"op":"draft","threadId":"t"})).unwrap()["text"],
            ""
        );
        s.call(&draft("hello")).unwrap();
        assert_eq!(
            s.call(&enqueue("second")).unwrap()["command"]["requestId"],
            "second"
        );
        s.call(&json!({"op":"executionReceipt","threadId":"t","requestId":"second","receipt":{"status":"queued"}})).unwrap();
        s.call(&draft("newer text")).unwrap();
        assert_eq!(
            s.call(&json!({"op":"acknowledgeExecution","threadId":"t","requestId":"second"}))
                .unwrap()["cleared"],
            false
        );
        assert_eq!(
            s.call(&json!({"op":"draft","threadId":"t"})).unwrap()["text"],
            "newer text"
        );
        // Editing away and back is a fresh intent, even when the text repeats.
        s.call(&draft("hello")).unwrap();
        assert!(
            s.call(&json!({"op":"executionDraftCommand","threadId":"t"}))
                .unwrap()["command"]
                .is_null()
        );
        assert_eq!(
            s.call(&enqueue("third")).unwrap()["command"]["requestId"],
            "third"
        );
        s.call(&json!({"op":"executionReceipt","threadId":"t","requestId":"third","receipt":{"status":"failed"}})).unwrap();
        assert_eq!(
            s.call(&json!({"op":"draft","threadId":"t"})).unwrap()["text"],
            "hello"
        );
        assert!(
            s.call(&json!({"op":"executionDraftCommand","threadId":"t"}))
                .unwrap()["command"]
                .is_null()
        );
    }
}

fn project_subagent(tx: &Transaction<'_>, root: &str, event: &Value) -> Result<()> {
    let provider_id = string(event, "id")?;
    let (project, provider): (String, String) = tx.query_row(
        "SELECT project_id,provider FROM threads WHERE id=?1",
        [root],
        |r| Ok((r.get(0)?, r.get(1)?)),
    )?;
    let existing:Option<(String,Option<String>,Option<String>)>=tx.query_row("SELECT child_id,parent_provider_id,run_id FROM execution_subagents WHERE thread_id=?1 AND provider_id=?2",params![root,provider_id],|r|Ok((r.get(0)?,r.get(1)?,r.get(2)?))).optional()?;
    // Wait/send/list references alone do not prove that a session is this chat's child.
    if existing.is_none() && event["parent_id"].as_str().is_none() {
        return Ok(());
    }
    let root_provider_id:Option<String>=tx.query_row("SELECT coalesce(json_extract(state,'$.session.id'),json_extract(launch,'$.resume.id')) FROM executions WHERE thread_id=?1",[root],|r|r.get(0))?;
    if root_provider_id.as_deref() == Some(provider_id) {
        return Ok(());
    }
    let next_run = event["run_id"].as_str();
    if provider == "claude"
        && let Some((_, _, Some(previous))) = &existing
        && next_run.is_some_and(|next| next < previous.as_str())
    {
        return Ok(());
    }
    let child = existing
        .as_ref()
        .map(|e| e.0.clone())
        .unwrap_or_else(|| format!("execution:subagent:{}", json!([root, provider_id])));
    let parent_provider = event["parent_id"]
        .as_str()
        .filter(|p| *p != provider_id)
        .map(str::to_owned)
        .or_else(|| existing.as_ref().and_then(|e| e.1.clone()));
    let parent = parent_provider
        .as_ref()
        .map(|p| {
            tx.query_row(
                "SELECT child_id FROM execution_subagents WHERE thread_id=?1 AND provider_id=?2",
                params![root, p],
                |r| r.get::<_, String>(0),
            )
            .optional()
        })
        .transpose()?
        .flatten()
        .unwrap_or_else(|| root.to_owned());
    let title = event["title"].as_str().filter(|s| !s.is_empty()).map(|s| {
        s.split_whitespace()
            .collect::<Vec<_>>()
            .join(" ")
            .chars()
            .take(120)
            .collect::<String>()
    });
    let status = event["status"].as_str().filter(|s| {
        [
            "starting",
            "running",
            "completed",
            "failed",
            "interrupted",
            "idle",
        ]
        .contains(s)
    });
    tx.execute("INSERT INTO threads(id,project_id,title,provider,status,updated_at,parent_id) VALUES(?1,?2,?3,?4,?5,unixepoch(),?6) ON CONFLICT(id) DO UPDATE SET title=CASE WHEN ?7 THEN excluded.title ELSE threads.title END,status=CASE WHEN ?8 THEN excluded.status ELSE threads.status END,parent_id=excluded.parent_id,updated_at=excluded.updated_at",params![child,project,title.as_deref().unwrap_or("Subagent"),provider,status.unwrap_or("starting"),parent,title.is_some(),status.is_some()])?;
    tx.execute("INSERT INTO execution_subagents(thread_id,provider_id,child_id,parent_provider_id,run_id) VALUES(?1,?2,?3,?4,?5) ON CONFLICT(thread_id,provider_id) DO UPDATE SET parent_provider_id=excluded.parent_provider_id,run_id=coalesce(excluded.run_id,execution_subagents.run_id)",params![root,provider_id,child,parent_provider,next_run])?;
    // A nested spawn can arrive before its parent's summary.
    tx.execute("UPDATE threads SET parent_id=?2 WHERE id IN(SELECT child_id FROM execution_subagents WHERE thread_id=?1 AND parent_provider_id=?3) AND id!=?2 AND parent_id IS NOT ?2",params![root,child,provider_id])?;
    if let Some(output) = event["output"].as_str().filter(|s| !s.is_empty()) {
        let run = next_run
            .or_else(|| existing.as_ref().and_then(|e| e.2.as_deref()))
            .unwrap_or("");
        put(
            tx,
            &child,
            &format!("execution:subagent:output:{run}"),
            "assistant",
            output,
            "",
            None,
        )?;
    }
    Ok(())
}
