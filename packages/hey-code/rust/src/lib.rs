//! Indexed, paged conversation storage. A handle belongs to one serial Swift actor.
use rusqlite::{Connection, OptionalExtension, params};
use serde_json::{Value, json};
use std::collections::{HashMap, HashSet};
use std::ffi::{CStr, CString, c_char};
use std::os::unix::fs::OpenOptionsExt;
use std::path::Path;
pub mod agent;
mod execution;
mod highlight;
mod import;
mod project_choices;
mod project_query;
mod rollout;
mod snippets;
mod t3;
mod workspace;
use project_query::ProjectQuery;

pub struct Store {
    db: Connection,
    snippets: snippets::Snippets,
}
type Result<T> = std::result::Result<T, Box<dyn std::error::Error>>;
fn string<'a>(v: &'a Value, key: &str) -> Result<&'a str> {
    v[key]
        .as_str()
        .filter(|s| !s.is_empty())
        .ok_or_else(|| format!("Missing {key}").into())
}
fn limit(v: &Value) -> usize {
    v["limit"].as_u64().unwrap_or(80).clamp(1, 200) as usize
}
fn project_ids(v: &Value) -> Result<Vec<&str>> {
    let Some(value) = v.get("projectIds").filter(|value| !value.is_null()) else {
        return Ok(Vec::new());
    };
    if v.get("projectId").is_some_and(|value| !value.is_null()) {
        return Err("Use either projectId or projectIds, not both".into());
    }
    let values = value
        .as_array()
        .ok_or("projectIds must be an array of nonempty strings")?;
    let mut seen = HashSet::new();
    let mut ids = Vec::with_capacity(values.len());
    for value in values {
        let id = value
            .as_str()
            .filter(|id| !id.is_empty())
            .ok_or("projectIds must contain only nonempty strings")?;
        if seen.insert(id) {
            ids.push(id);
        }
    }
    Ok(ids)
}
fn resolve_project_ids(db: &Connection, ids: &[&str]) -> Result<Vec<String>> {
    // Seek the next mapping; DISTINCT alone still visits every migrated chat.
    let mut stmt = db.prepare_cached(
        "WITH RECURSIVE input(id) AS (SELECT DISTINCT value FROM json_each(?1)), mappings(origin,current) AS (
            SELECT id,(SELECT min(project_id) FROM threads WHERE origin_project_id=input.id AND origin_project_id IS NOT NULL) FROM input
            UNION ALL SELECT origin,(SELECT min(project_id) FROM threads WHERE origin_project_id=mappings.origin AND origin_project_id IS NOT NULL AND project_id>mappings.current)
            FROM mappings WHERE current IS NOT NULL
        ), resolved(id) AS (
            SELECT id FROM input WHERE EXISTS(SELECT 1 FROM threads WHERE project_id=input.id)
                OR NOT EXISTS(SELECT 1 FROM threads WHERE origin_project_id=input.id AND origin_project_id IS NOT NULL)
            UNION SELECT current FROM mappings WHERE current IS NOT NULL
        ) SELECT id FROM resolved",
    )?;
    Ok(stmt
        .query_map([serde_json::to_string(ids)?], |r| r.get(0))?
        .collect::<rusqlite::Result<_>>()?)
}
fn search(value: &Value) -> String {
    value
        .as_str()
        .unwrap_or("")
        .chars()
        .take(256)
        .collect::<String>()
        .split_whitespace()
        .take(12)
        .map(|word| format!("\"{}\"*", word.replace('"', "\"\"")))
        .collect::<Vec<_>>()
        .join(" AND ")
}
impl Store {
    pub fn open(path: &Path) -> Result<Self> {
        if path != Path::new(":memory:") {
            match std::fs::OpenOptions::new()
                .write(true)
                .create_new(true)
                .mode(0o600)
                .open(path)
            {
                Ok(_) => {}
                Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => {}
                Err(e) => return Err(e.into()),
            }
        }
        let mut db = Connection::open(path)?;
        db.busy_timeout(std::time::Duration::from_secs(2))?;
        db.execute_batch("PRAGMA journal_mode=WAL; PRAGMA foreign_keys=ON;")?;
        let tx = db.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        tx.execute_batch("
          CREATE TABLE IF NOT EXISTS imports(path TEXT PRIMARY KEY,provider TEXT NOT NULL,device INTEGER NOT NULL,inode INTEGER NOT NULL,offset INTEGER NOT NULL,length INTEGER NOT NULL,modified INTEGER NOT NULL,nanos INTEGER NOT NULL,anchor BLOB NOT NULL,thread_id TEXT UNIQUE,title_set INTEGER NOT NULL DEFAULT 0);
          CREATE TABLE IF NOT EXISTS projects(id TEXT PRIMARY KEY,title TEXT NOT NULL,path TEXT NOT NULL DEFAULT '',environment TEXT NOT NULL DEFAULT '',icon_path TEXT);
          CREATE TABLE IF NOT EXISTS project_selection(project_id TEXT PRIMARY KEY);
          CREATE TABLE IF NOT EXISTS threads(id TEXT PRIMARY KEY,project_id TEXT NOT NULL REFERENCES projects(id),title TEXT NOT NULL,provider TEXT NOT NULL,status TEXT NOT NULL,updated_at INTEGER NOT NULL,goal TEXT,parent_id TEXT,model TEXT,effort TEXT,model_override INTEGER NOT NULL DEFAULT 0);
          CREATE TABLE IF NOT EXISTS drafts(thread_id TEXT PRIMARY KEY REFERENCES threads(id) ON DELETE CASCADE,text TEXT NOT NULL);
          CREATE INDEX IF NOT EXISTS thread_root_order ON threads(project_id,updated_at DESC,id) WHERE parent_id IS NULL;
          DROP INDEX IF EXISTS thread_order;
          CREATE INDEX IF NOT EXISTS thread_parent ON threads(parent_id);
          CREATE INDEX IF NOT EXISTS thread_activity_order ON threads(updated_at DESC,id);
          CREATE INDEX IF NOT EXISTS thread_project ON threads(project_id,id);
          CREATE TABLE IF NOT EXISTS messages(seq INTEGER PRIMARY KEY AUTOINCREMENT,thread_id TEXT NOT NULL REFERENCES threads(id),item_id TEXT NOT NULL,kind TEXT NOT NULL,text TEXT NOT NULL,text_chars INTEGER NOT NULL,status TEXT NOT NULL DEFAULT '',revision INTEGER NOT NULL DEFAULT 0,UNIQUE(thread_id,item_id));
          CREATE VIRTUAL TABLE IF NOT EXISTS project_search USING fts5(id UNINDEXED,title,path,environment);
          CREATE VIRTUAL TABLE IF NOT EXISTS thread_search USING fts5(id UNINDEXED,title,project_key,parent_key);
          CREATE TRIGGER IF NOT EXISTS project_insert AFTER INSERT ON projects BEGIN INSERT INTO project_search(rowid,id,title,path,environment) VALUES(new.rowid,new.id,new.title,new.path,new.environment); END;
          CREATE TRIGGER IF NOT EXISTS project_update AFTER UPDATE ON projects BEGIN DELETE FROM project_search WHERE rowid=old.rowid; INSERT INTO project_search(rowid,id,title,path,environment) VALUES(new.rowid,new.id,new.title,new.path,new.environment); END;")?;
        let has_sidebar_time: bool = tx.query_row(
            "SELECT EXISTS(SELECT 1 FROM pragma_table_info('threads') WHERE name='sidebar_at')",
            [],
            |r| r.get(0),
        )?;
        if !has_sidebar_time {
            tx.execute_batch(
                "ALTER TABLE threads ADD COLUMN sidebar_at INTEGER NOT NULL DEFAULT 0;
                UPDATE threads SET sidebar_at=updated_at;",
            )?;
        }
        let has_message_time: bool = tx.query_row(
            "SELECT EXISTS(SELECT 1 FROM pragma_table_info('messages') WHERE name='created_at')",
            [],
            |r| r.get(0),
        )?;
        if !has_message_time {
            tx.execute_batch(
                "ALTER TABLE messages ADD COLUMN created_at INTEGER;
                ALTER TABLE messages ADD COLUMN completed_at INTEGER;
                ALTER TABLE messages ADD COLUMN tool_name TEXT;
                ALTER TABLE messages ADD COLUMN tool_input TEXT;
                ALTER TABLE messages ADD COLUMN turn_id TEXT;",
            )?;
        }
        tx.execute_batch("CREATE TABLE IF NOT EXISTS work_turns(thread_id TEXT NOT NULL,id TEXT NOT NULL,started_at INTEGER,completed_at INTEGER,status TEXT NOT NULL DEFAULT 'running',PRIMARY KEY(thread_id,id));
            CREATE INDEX IF NOT EXISTS work_turn_active ON work_turns(thread_id,started_at DESC) WHERE completed_at IS NULL;
            CREATE TRIGGER IF NOT EXISTS thread_sidebar_insert AFTER INSERT ON threads BEGIN
            UPDATE threads SET sidebar_at=new.updated_at WHERE id=new.id;
            END;
            CREATE TRIGGER IF NOT EXISTS thread_sidebar_user AFTER INSERT ON messages WHEN new.kind='user' AND new.created_at IS NOT NULL BEGIN
            UPDATE threads SET sidebar_at=new.created_at WHERE id=new.thread_id;
            END;")?;
        let has_source_length: bool = tx.query_row(
            "SELECT EXISTS(SELECT 1 FROM pragma_table_info('imports') WHERE name='source_length')",
            [],
            |r| r.get(0),
        )?;
        if !has_source_length {
            tx.execute_batch(
                "ALTER TABLE imports ADD COLUMN source_length INTEGER NOT NULL DEFAULT 0",
            )?;
        }
        tx.execute_batch(
            "CREATE INDEX IF NOT EXISTS import_file_identity ON imports(provider,device,inode)",
        )?;
        let has_icon: bool = tx.query_row(
            "SELECT EXISTS(SELECT 1 FROM pragma_table_info('projects') WHERE name='icon_path')",
            [],
            |r| r.get(0),
        )?;
        if !has_icon {
            tx.execute_batch("ALTER TABLE projects ADD COLUMN icon_path TEXT")?;
        }
        tx.execute_batch("CREATE INDEX IF NOT EXISTS project_catalog ON projects(title COLLATE NOCASE,id,path,environment,icon_path);
            DROP INDEX IF EXISTS project_order;")?;
        tx.execute_batch("CREATE TABLE IF NOT EXISTS project_revisions(id TEXT PRIMARY KEY,revision INTEGER NOT NULL UNIQUE);
            CREATE TRIGGER IF NOT EXISTS project_revision_insert AFTER INSERT ON projects BEGIN
                INSERT INTO project_revisions(id,revision) VALUES(new.id,(SELECT COALESCE(MAX(revision),0)+1 FROM project_revisions)) ON CONFLICT(id) DO UPDATE SET revision=excluded.revision;
            END;
            CREATE TRIGGER IF NOT EXISTS project_revision_update AFTER UPDATE OF title,path,environment,icon_path ON projects
            WHEN old.title IS NOT new.title OR old.path IS NOT new.path OR old.environment IS NOT new.environment OR old.icon_path IS NOT new.icon_path BEGIN
                INSERT INTO project_revisions(id,revision) VALUES(new.id,(SELECT COALESCE(MAX(revision),0)+1 FROM project_revisions)) ON CONFLICT(id) DO UPDATE SET revision=excluded.revision;
            END;")?;
        let has_model: bool = tx.query_row(
            "SELECT EXISTS(SELECT 1 FROM pragma_table_info('threads') WHERE name='model')",
            [],
            |r| r.get(0),
        )?;
        if !has_model {
            tx.execute_batch(
                "ALTER TABLE threads ADD COLUMN model TEXT;
                ALTER TABLE threads ADD COLUMN effort TEXT;
                ALTER TABLE threads ADD COLUMN model_override INTEGER NOT NULL DEFAULT 0;",
            )?;
        }
        let has_origin: bool = tx.query_row(
            "SELECT EXISTS(SELECT 1 FROM pragma_table_info('threads') WHERE name='origin_project_id')",
            [], |r| r.get(0),
        )?;
        if !has_origin {
            tx.execute_batch(
                "ALTER TABLE threads ADD COLUMN origin_project_id TEXT;
                DROP TRIGGER IF EXISTS message_search_insert;
                DROP TRIGGER IF EXISTS message_search_update;
                DROP TRIGGER IF EXISTS message_search_delete;
                DROP TRIGGER IF EXISTS message_search_project_update;
                DROP VIEW IF EXISTS message_search_content;",
            )?;
        }
        tx.execute_batch("CREATE INDEX IF NOT EXISTS thread_project_origin ON threads(project_id,origin_project_id) WHERE origin_project_id IS NOT NULL;
            CREATE INDEX IF NOT EXISTS thread_origin_project ON threads(origin_project_id,project_id) WHERE origin_project_id IS NOT NULL;")?;
        // Only a visibility transition of a proven origin changes its catalog revision.
        tx.execute_batch("CREATE TRIGGER IF NOT EXISTS project_origin_insert AFTER INSERT ON threads
            WHEN new.origin_project_id IS NOT NULL OR EXISTS(SELECT 1 FROM threads WHERE origin_project_id=new.project_id AND origin_project_id IS NOT NULL) BEGIN
            INSERT INTO project_revisions(id,revision)
            SELECT id,(SELECT COALESCE(MAX(revision),0) FROM project_revisions)+row_number() OVER ()
            FROM (SELECT new.project_id AS id UNION SELECT new.origin_project_id WHERE new.origin_project_id IS NOT NULL) AS affected
            WHERE ((NOT EXISTS(SELECT 1 FROM threads WHERE origin_project_id=affected.id AND origin_project_id IS NOT NULL AND id!=new.id)) OR EXISTS(SELECT 1 FROM threads WHERE project_id=affected.id AND id!=new.id))
                != ((NOT EXISTS(SELECT 1 FROM threads WHERE origin_project_id=affected.id AND origin_project_id IS NOT NULL)) OR EXISTS(SELECT 1 FROM threads WHERE project_id=affected.id))
            ON CONFLICT(id) DO UPDATE SET revision=excluded.revision; END;
            CREATE TRIGGER IF NOT EXISTS project_origin_delete AFTER DELETE ON threads
            WHEN old.origin_project_id IS NOT NULL OR EXISTS(SELECT 1 FROM threads WHERE origin_project_id=old.project_id AND origin_project_id IS NOT NULL) BEGIN
            INSERT INTO project_revisions(id,revision)
            SELECT id,(SELECT COALESCE(MAX(revision),0) FROM project_revisions)+row_number() OVER ()
            FROM (SELECT old.project_id AS id UNION SELECT old.origin_project_id WHERE old.origin_project_id IS NOT NULL) AS affected
            WHERE ((old.origin_project_id IS NOT affected.id AND NOT EXISTS(SELECT 1 FROM threads WHERE origin_project_id=affected.id AND origin_project_id IS NOT NULL)) OR old.project_id=affected.id OR EXISTS(SELECT 1 FROM threads WHERE project_id=affected.id))
                != ((NOT EXISTS(SELECT 1 FROM threads WHERE origin_project_id=affected.id AND origin_project_id IS NOT NULL)) OR EXISTS(SELECT 1 FROM threads WHERE project_id=affected.id))
            ON CONFLICT(id) DO UPDATE SET revision=excluded.revision; END;
            CREATE TRIGGER IF NOT EXISTS project_origin_update AFTER UPDATE OF project_id,origin_project_id ON threads
            WHEN (old.project_id!=new.project_id OR old.origin_project_id IS NOT new.origin_project_id)
                AND (old.origin_project_id IS NOT NULL OR new.origin_project_id IS NOT NULL OR EXISTS(SELECT 1 FROM threads WHERE origin_project_id IN (old.project_id,new.project_id) AND origin_project_id IS NOT NULL)) BEGIN
            INSERT INTO project_revisions(id,revision)
            SELECT id,(SELECT COALESCE(MAX(revision),0) FROM project_revisions)+row_number() OVER ()
            FROM (SELECT old.project_id AS id UNION SELECT new.project_id UNION SELECT old.origin_project_id WHERE old.origin_project_id IS NOT NULL UNION SELECT new.origin_project_id WHERE new.origin_project_id IS NOT NULL) AS affected
            WHERE ((old.origin_project_id IS NOT affected.id AND NOT EXISTS(SELECT 1 FROM threads WHERE origin_project_id=affected.id AND origin_project_id IS NOT NULL AND id!=new.id)) OR old.project_id=affected.id OR EXISTS(SELECT 1 FROM threads WHERE project_id=affected.id AND id!=new.id))
                != ((NOT EXISTS(SELECT 1 FROM threads WHERE origin_project_id=affected.id AND origin_project_id IS NOT NULL)) OR EXISTS(SELECT 1 FROM threads WHERE project_id=affected.id))
            ON CONFLICT(id) DO UPDATE SET revision=excluded.revision; END;")?;
        let scoped_search: bool = tx.query_row("SELECT EXISTS(SELECT 1 FROM pragma_table_info('thread_search') WHERE name='parent_key')", [], |r| r.get(0))?;
        if !scoped_search {
            tx.execute_batch("DROP TRIGGER IF EXISTS thread_insert; DROP TRIGGER IF EXISTS thread_update;
                DROP TABLE thread_search;
                CREATE VIRTUAL TABLE thread_search USING fts5(id UNINDEXED,title,project_key,parent_key);
                INSERT INTO thread_search(rowid,id,title,project_key,parent_key) SELECT rowid,id,title,hex(project_id),hex(parent_id) FROM threads;")?;
        }
        // Hex keeps arbitrary owner IDs in one exact FTS token, including punctuation-only IDs.
        tx.execute_batch("CREATE TRIGGER IF NOT EXISTS thread_insert AFTER INSERT ON threads BEGIN INSERT INTO thread_search(rowid,id,title,project_key,parent_key) VALUES(new.rowid,new.id,new.title,hex(new.project_id),hex(new.parent_id)); END;
            CREATE TRIGGER IF NOT EXISTS thread_update AFTER UPDATE OF title,project_id,parent_id ON threads WHEN old.title != new.title OR old.project_id != new.project_id OR old.parent_id IS NOT new.parent_id BEGIN DELETE FROM thread_search WHERE rowid=old.rowid; INSERT INTO thread_search(rowid,id,title,project_key,parent_key) VALUES(new.rowid,new.id,new.title,hex(new.project_id),hex(new.parent_id)); END;")?;
        let has_revision: bool = tx.query_row(
            "SELECT EXISTS(SELECT 1 FROM pragma_table_info('messages') WHERE name='revision')",
            [],
            |r| r.get(0),
        )?;
        if !has_revision {
            tx.execute_batch(
                "ALTER TABLE messages ADD COLUMN revision INTEGER NOT NULL DEFAULT 0",
            )?;
        }
        // Serve transcript pages from bounded excerpts without reading large message bodies.
        let old_excerpt_index: bool = tx.query_row("SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE name='message_excerpt_page' AND instr(sql,'created_at')=0)",[],|r|r.get(0))?;
        if old_excerpt_index {
            tx.execute_batch("DROP INDEX message_excerpt_page")?;
        }
        tx.execute_batch("CREATE INDEX IF NOT EXISTS message_excerpt_page ON messages(thread_id,seq,item_id,kind,status,text_chars,revision,substr(text,1,8192),created_at,completed_at,tool_name,substr(tool_input,1,8192),turn_id); DROP INDEX IF EXISTS message_page;")?;
        // Full-text hits need only the owner, without loading large message bodies.
        tx.execute_batch(
            "CREATE INDEX IF NOT EXISTS message_thread_lookup ON messages(seq,thread_id)",
        )?;
        let scoped_message_search: bool = tx.query_row(
            "SELECT EXISTS(SELECT 1 FROM pragma_table_info('message_search') WHERE name='project_key')",
            [],
            |r| r.get(0),
        )?;
        if !scoped_message_search {
            tx.execute_batch("DROP TRIGGER IF EXISTS message_search_insert; DROP TRIGGER IF EXISTS message_search_update; DROP TRIGGER IF EXISTS message_search_delete;
                DROP TABLE IF EXISTS message_search;")?;
        }
        // External content keeps full message bodies in one place while FTS intersects project and text hits.
        tx.execute_batch("CREATE VIEW IF NOT EXISTS message_search_content AS SELECT m.seq,m.text,hex(COALESCE(t.origin_project_id,t.project_id)) AS project_key FROM messages m JOIN threads t ON t.id=m.thread_id;
            CREATE VIRTUAL TABLE IF NOT EXISTS message_search USING fts5(text,project_key,content='message_search_content',content_rowid='seq');
            CREATE TRIGGER IF NOT EXISTS message_search_insert AFTER INSERT ON messages BEGIN INSERT INTO message_search(rowid,text,project_key) SELECT new.seq,new.text,hex(COALESCE(origin_project_id,project_id)) FROM threads WHERE id=new.thread_id; END;
            CREATE TRIGGER IF NOT EXISTS message_search_update AFTER UPDATE OF text,thread_id ON messages WHEN old.text IS NOT new.text OR old.thread_id != new.thread_id BEGIN
                INSERT INTO message_search(message_search,rowid,text,project_key) SELECT 'delete',old.seq,old.text,hex(COALESCE(origin_project_id,project_id)) FROM threads WHERE id=old.thread_id;
                INSERT INTO message_search(rowid,text,project_key) SELECT new.seq,new.text,hex(COALESCE(origin_project_id,project_id)) FROM threads WHERE id=new.thread_id;
            END;
            CREATE TRIGGER IF NOT EXISTS message_search_delete AFTER DELETE ON messages BEGIN INSERT INTO message_search(message_search,rowid,text,project_key) SELECT 'delete',old.seq,old.text,hex(COALESCE(origin_project_id,project_id)) FROM threads WHERE id=old.thread_id; END;
            CREATE TRIGGER IF NOT EXISTS message_search_project_update AFTER UPDATE OF project_id,origin_project_id ON threads WHEN COALESCE(old.origin_project_id,old.project_id) IS NOT COALESCE(new.origin_project_id,new.project_id) BEGIN
                INSERT INTO message_search(message_search,rowid,text,project_key) SELECT 'delete',seq,text,hex(COALESCE(old.origin_project_id,old.project_id)) FROM messages WHERE thread_id=old.id;
                INSERT INTO message_search(rowid,text,project_key) SELECT seq,text,hex(COALESCE(new.origin_project_id,new.project_id)) FROM messages WHERE thread_id=new.id;
            END;")?;
        if !scoped_message_search {
            tx.execute_batch("INSERT INTO message_search(message_search) VALUES('rebuild')")?;
        }
        execution::schema(&tx)?;
        tx.execute_batch("CREATE TABLE IF NOT EXISTS t3_imports(source_id TEXT PRIMARY KEY,thread_id TEXT NOT NULL REFERENCES threads(id),position INTEGER NOT NULL DEFAULT -1,through INTEGER NOT NULL)")?;
        let has_workspace: bool = tx.query_row(
            "SELECT EXISTS(SELECT 1 FROM pragma_table_info('threads') WHERE name='workspace')",
            [],
            |r| r.get(0),
        )?;
        if !has_workspace {
            tx.execute_batch("ALTER TABLE threads ADD COLUMN workspace INTEGER NOT NULL DEFAULT 1;
                ALTER TABLE projects ADD COLUMN workspace INTEGER NOT NULL DEFAULT 1;
                UPDATE threads SET workspace=0 WHERE id IN (SELECT thread_id FROM imported_sessions)
                    AND id NOT IN (SELECT thread_id FROM executions) AND id NOT IN (SELECT thread_id FROM drafts WHERE text!='');
                UPDATE projects SET workspace=0 WHERE (id LIKE 'local:%' OR id LIKE 'remote:project:%')
                    AND EXISTS(SELECT 1 FROM threads WHERE project_id=projects.id AND workspace=0)
                    AND NOT EXISTS(SELECT 1 FROM threads WHERE project_id=projects.id AND workspace=1)
                    AND id NOT IN (SELECT project_id FROM project_selection);")?;
            import::repair_context_titles(&tx)?;
        }
        tx.execute_batch("CREATE INDEX IF NOT EXISTS workspace_sidebar_order ON threads(sidebar_at DESC,id) WHERE parent_id IS NULL AND workspace=1; CREATE INDEX IF NOT EXISTS workspace_sidebar_project ON threads(project_id,sidebar_at DESC,id) WHERE parent_id IS NULL AND workspace=1;")?;
        tx.execute_batch("CREATE INDEX IF NOT EXISTS workspace_thread_order ON threads(project_id,updated_at DESC,id) WHERE parent_id IS NULL AND workspace=1;
            CREATE INDEX IF NOT EXISTS workspace_project_catalog ON projects(title COLLATE NOCASE,id) WHERE workspace=1;")?;
        snippets::schema(&tx)?;
        let migrate_workspace: bool =
        tx.execute_batch("CREATE INDEX IF NOT EXISTS rollout_busy_threads ON threads(id) WHERE workspace=1 AND (status IN ('running','waiting') OR json_extract(goal,'$.status')='active')")?;
            tx.query_row("PRAGMA user_version", [], |r| Ok(r.get::<_, i64>(0)? < 1))?;
        let pruned = migrate_workspace && workspace::prune(&tx)?;
        tx.commit()?;
        if migrate_workspace {
        project_choices::install(&tx)?;
            if pruned || db.query_row("PRAGMA freelist_count", [], |r| r.get::<_, i64>(0))? > 0 {
                db.execute_batch("VACUUM")?;
            }
            db.pragma_update(None, "user_version", 1)?;
        }
        snippets::register(&db)?;
        Ok(Self {
            db,
            snippets: snippets::Snippets::new(path),
        })
    }
    pub fn call(&mut self, request: &Value) -> Result<Value> {
        match string(request, "op")? {
            "executionTargets"
            | "executionTarget"
            | "createExecutionThread"
            | "bindExecution"
            | "threadExecution"
            | "enqueueExecution"
            | "executionCommands"
            | "executionReceipt"
            | "executionDraftCommand"
            | "acknowledgeExecution"
            | "executionActive"
            | "configureExecutionProvider"
            | "configureExecutionModel"
            | "applyExecutionEvents"
            | "pendingExecutionTitles"
            | "completeExecutionTitle" => self.execution(request),
            "write" => self.write(request),
            "import" => self.import(request),
            "searchT3Threads" => self.search_t3_threads(request),
            "importT3Thread" => self.import_t3_thread(request),
            "prepareImport" => self.prepare_import(request),
            "applyImport" => self.apply_import(request),
            "importSource" => self.import_source(request),
            "projects" | "projectChoices" => self.projects(request),
            "projectSelection" => self.project_selection(),
            "resolveProjectSelection" => {
                let revision = self.project_revision()?;
                let mut result = self
                    .selected_projects(&resolve_project_ids(&self.db, &project_ids(request)?)?)?;
                result["revision"] = json!(revision);
                Ok(result)
            }
            "projectChanges" | "projectChoiceChanges" => self.project_changes(request),
            "project" => {
                let revision = self.project_revision()?;
                let mut project = self.db.query_row("SELECT id,title,path,environment,icon_path FROM projects WHERE id=?1", [string(request, "id")?], |r| Ok(json!({"id":r.get::<_,String>(0)?,"title":r.get::<_,String>(1)?,"path":r.get::<_,String>(2)?,"environment":r.get::<_,String>(3)?,"iconPath":r.get::<_,Option<String>>(4)?}))).optional()?;
                if let Some(project) = &mut project {
                    self.project_local_files(project, "id")?;
                }
                Ok(json!({"project":project,"revision":revision}))
            }
            "threads" => self.threads(request),
            "rolloutStatus" => self.rollout_status(),
            "sidebarThreads" => self.sidebar_threads(request),
            "searchThreads" => self.search_threads(request, limit(request)),
            "searchSnippets" => self.snippets.call(&mut self.db, request),
            "refreshSearchThreads" => {
                let retained = request["retainedCount"]
                    .as_u64()
                    .and_then(|count| usize::try_from(count).ok())
                    .filter(|count| {
                        *count > 0
                            && count
                                .checked_add(1)
                                .is_some_and(|page| i64::try_from(page).is_ok())
                    })
                    .ok_or("retainedCount must be a positive supported integer")?;
                self.search_threads(&json!({"query":request["query"]}), retained)
            }
            "subagents" => self.subagents(request),
            "messages" => self.messages(request),
            "draft" => {
                let text: Option<String> = self
                    .db
                    .query_row(
                        "SELECT text FROM drafts WHERE thread_id=?1",
                        [string(request, "threadId")?],
                        |r| r.get(0),
                    )
                    .optional()?;
                Ok(json!({"text":text.unwrap_or_default()}))
            }
            "openThread" => {
                let id = string(request, "id")?;
                let tx = self.db.transaction()?;
                workspace::open(&tx, id)?;
                tx.commit()?;
                self.thread(id)
            }
            "thread" => self.thread(string(request, "id")?),
            "item" => {
                let item = self.db.query_row("SELECT substr(text,1,1048576),text_chars>1048576 FROM messages WHERE thread_id=?1 AND item_id=?2",params![string(request,"threadId")?, string(request,"itemId")?], |row| Ok(json!({"text":row.get::<_,String>(0)?,"truncated":row.get::<_,bool>(1)?}))).optional()?;
                Ok(json!({"item":item}))
            }
            "stats" => Ok(
                json!({"projects":self.db.query_row("SELECT count(*) FROM projects",[],|r|r.get::<_,i64>(0))?,"threads":self.db.query_row("SELECT count(*) FROM threads",[],|r|r.get::<_,i64>(0))?,"messages":self.db.query_row("SELECT count(*) FROM messages",[],|r|r.get::<_,i64>(0))?}),
            ),
            _ => Err("Unknown operation".into()),
        }
    }
    fn write(&mut self, v: &Value) -> Result<Value> {
        let tx = self.db.transaction()?;
        if let Some(selection) = v.get("projectSelection") {
            let ids = selection
                .as_array()
                .ok_or("projectSelection must be an array of nonempty strings")?;
            let ids = ids
                .iter()
                .map(|value| {
                    value
                        .as_str()
                        .filter(|id| !id.is_empty())
                        .ok_or("projectSelection must contain only nonempty strings")
                })
                .collect::<std::result::Result<Vec<_>, _>>()?;
            let ids = resolve_project_ids(&tx, &ids)?;
            tx.execute("DELETE FROM project_selection", [])?;
            let mut insert = tx
                .prepare_cached("INSERT OR IGNORE INTO project_selection(project_id) VALUES(?1)")?;
            for id in ids {
                insert.execute([id])?;
            }
        }
        for p in v["projects"].as_array().into_iter().flatten() {
            if let Some(value) = p.get("iconPath")
                && !value.is_null()
                && !value.is_string()
            {
                return Err("iconPath must be a string or null".into());
            }
            tx.execute("INSERT INTO projects(id,title,path,environment,icon_path) VALUES(?1,?2,?3,?4,?7) ON CONFLICT(id) DO UPDATE SET title=excluded.title,path=CASE WHEN ?5 THEN excluded.path ELSE projects.path END,environment=CASE WHEN ?6 THEN excluded.environment ELSE projects.environment END,icon_path=CASE WHEN ?8 THEN excluded.icon_path ELSE projects.icon_path END",params![string(p,"id")?,string(p,"title")?,p["path"].as_str().unwrap_or(""),p["environment"].as_str().unwrap_or(""),p.get("path").is_some(),p.get("environment").is_some(),p["iconPath"].as_str(),p.get("iconPath").is_some()])?;
        }
        for t in v["threads"].as_array().into_iter().flatten() {
            let provider = string(t, "provider")?;
            if !["codex", "claude"].contains(&provider) {
                return Err("Unknown provider".into());
            }
            let bound_change: bool = tx.query_row("SELECT EXISTS(SELECT 1 FROM threads t JOIN executions e ON e.thread_id=t.id WHERE t.id=?1 AND (t.project_id!=?2 OR t.provider!=?3 OR (?4 AND t.model IS NOT ?5) OR (?6 AND t.effort IS NOT ?7)))",params![string(t,"id")?,string(t,"projectId")?,provider,t.get("model").is_some(),t["model"].as_str(),t.get("effort").is_some(),t["effort"].as_str()],|r|r.get(0))?;
            if bound_change {
                return Err(
                    "An execution thread keeps its original project, provider, and model".into(),
                );
            }
            let imported_change:bool=tx.query_row("SELECT EXISTS(SELECT 1 FROM threads t WHERE t.id=?1 AND t.provider!=?2 AND (EXISTS(SELECT 1 FROM imported_sessions i WHERE i.thread_id=t.id) OR EXISTS(SELECT 1 FROM imports i WHERE i.thread_id=t.id)))",params![string(t,"id")?,provider],|r|r.get(0))?;
            if imported_change {
                return Err("An imported conversation keeps its original provider".into());
            }
            for key in ["model", "effort"] {
                if let Some(value) = t.get(key)
                    && !value.is_null()
                    && !value.is_string()
                {
                    return Err(format!("{key} must be a string or null").into());
                }
            }
            tx.execute("INSERT INTO threads(id,project_id,title,provider,status,updated_at,goal,parent_id,model,effort,model_override)
                VALUES(?1,?2,?3,?4,?5,?6,?7,?8,?13,?14,?17)
                ON CONFLICT(id) DO UPDATE SET project_id=excluded.project_id,title=excluded.title,provider=excluded.provider,
                status=CASE WHEN ?11 THEN excluded.status ELSE threads.status END,
                updated_at=CASE WHEN ?12 THEN excluded.updated_at ELSE threads.updated_at END,
                goal=CASE WHEN ?9 THEN excluded.goal ELSE threads.goal END,
                parent_id=CASE WHEN ?10 THEN excluded.parent_id ELSE threads.parent_id END,
                model=CASE WHEN ?15 THEN excluded.model WHEN threads.provider!=excluded.provider THEN NULL ELSE threads.model END,
                effort=CASE WHEN ?16 THEN excluded.effort WHEN threads.provider!=excluded.provider THEN NULL ELSE threads.effort END,
                model_override=CASE WHEN ?17 OR threads.provider!=excluded.provider THEN 1 ELSE threads.model_override END",
                params![string(t,"id")?,string(t,"projectId")?,string(t,"title")?,provider,t["status"].as_str().unwrap_or("idle"),t["updatedAt"].as_i64().unwrap_or(0),t.get("goal").filter(|g|!g.is_null()).map(Value::to_string),t["parentId"].as_str(),t.get("goal").is_some(),t.get("parentId").is_some(),t.get("status").is_some(),t.get("updatedAt").is_some(),t["model"].as_str(),t["effort"].as_str(),t.get("model").is_some(),t.get("effort").is_some(),t.get("model").is_some()||t.get("effort").is_some()])?;
        }
        let messages = v["messages"].as_array().map(Vec::as_slice).unwrap_or(&[]);
        if messages.len() > 1000 {
            return Err("Write at most 1000 messages per batch".into());
        }
        for m in messages {
            tx.execute("INSERT INTO messages(thread_id,item_id,kind,text,status,text_chars,created_at,completed_at,tool_name,tool_input,turn_id) VALUES(?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11) ON CONFLICT(thread_id,item_id) DO UPDATE SET kind=excluded.kind,text=excluded.text,status=excluded.status,text_chars=excluded.text_chars,created_at=coalesce(excluded.created_at,messages.created_at),completed_at=coalesce(excluded.completed_at,messages.completed_at),tool_name=coalesce(excluded.tool_name,messages.tool_name),tool_input=coalesce(excluded.tool_input,messages.tool_input),turn_id=coalesce(excluded.turn_id,messages.turn_id),revision=messages.revision+1",params![string(m,"threadId")?,string(m,"id")?,string(m,"kind")?,m["text"].as_str().unwrap_or(""),m["status"].as_str().unwrap_or(""),m["text"].as_str().unwrap_or("").chars().count() as i64,m["createdAt"].as_i64(),m["completedAt"].as_i64(),m["toolName"].as_str(),m["toolInput"].as_str(),m["turnId"].as_str()])?;
        }
        for draft in v["drafts"].as_array().into_iter().flatten() {
            let id = string(draft, "threadId")?;
            let text = draft["text"]
                .as_str()
                .ok_or("Draft text must be a string")?;
            if text.is_empty() {
                tx.execute("DELETE FROM drafts WHERE thread_id=?1", [id])?;
            } else {
                tx.execute("DELETE FROM execution_drafts WHERE thread_id=?1 AND EXISTS(SELECT 1 FROM drafts WHERE thread_id=?1 AND text IS NOT ?2)",params![id,text])?;
                tx.execute("INSERT INTO drafts(thread_id,text) VALUES(?1,?2) ON CONFLICT(thread_id) DO UPDATE SET text=excluded.text WHERE drafts.text IS NOT excluded.text", params![id,text])?;
            }
        }
        tx.commit()?;
        Ok(json!({"written":messages.len()}))
    }
    fn project_revision(&self) -> Result<i64> {
        Ok(self.db.query_row(
            "SELECT COALESCE(MAX(revision),0) FROM project_revisions",
            [],
            |r| r.get(0),
        )?)
    }
    fn project_selection(&self) -> Result<Value> {
        let ids = self
            .db
            .prepare_cached("SELECT project_id FROM project_selection")?
            .query_map([], |r| r.get::<_, String>(0))?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        self.selected_projects(&resolve_project_ids(
            &self.db,
            &ids.iter().map(String::as_str).collect::<Vec<_>>(),
        )?)
    }
    fn selected_projects(&self, ids: &[String]) -> Result<Value> {
        let mut stmt = self.db.prepare_cached(
            "SELECT s.value,COALESCE(p.title,s.value) AS title,COALESCE(p.path,''),COALESCE(p.environment,''),p.icon_path
            FROM json_each(?1) s LEFT JOIN projects p ON p.id=s.value
        let ids = ids
            .iter()
            .map(|id| self.choice_id(id))
            .collect::<Result<HashSet<_>>>()?;
            ORDER BY title COLLATE NOCASE,s.value",
        )?;
        let mut items = stmt.query_map([serde_json::to_string(&ids)?], |r| Ok(json!({"id":r.get::<_,String>(0)?,"title":r.get::<_,String>(1)?,"path":r.get::<_,String>(2)?,"environment":r.get::<_,String>(3)?,"iconPath":r.get::<_,Option<String>>(4)?})))?.collect::<std::result::Result<Vec<_>,_>>()?;
        for item in &mut items {
            self.project_local_files(item, "id")?;
        }
        Ok(json!({"items":items}))
    }
            self.choice_members(item)?;
    fn projects(&self, v: &Value) -> Result<Value> {
        let ids = project_ids(v)?;
        let scope = if ids.is_empty() {
            None
        let choices = v["op"] == "projectChoices";
        } else {
            Some(serde_json::to_string(&ids)?)
        };
        // Sample first: a concurrent write may be returned again, but cannot be skipped.
        let revision = self.project_revision()?;
        let mut query = ProjectQuery::new(v["query"].as_str().unwrap_or(""))?;
        let thread_query = search(&v["threadQuery"]);
        let max = limit(v);
        // Collation on the cursor lets SQLite seek both columns of the covering index.
        let sql = if scope.is_some() {
            "SELECT p.id,p.title,p.path,p.environment,p.icon_path
            FROM json_each(?4) AS scope CROSS JOIN projects p ON p.id=scope.value
            WHERE (?3='' OR EXISTS(SELECT 1 FROM thread_search CROSS JOIN threads t ON t.rowid=thread_search.rowid WHERE thread_search MATCH ('project_key: \"'||hex(scope.value)||'\" AND title: ('||?3||')') AND t.parent_id IS NULL))
            AND (NOT EXISTS(SELECT 1 FROM threads WHERE origin_project_id=p.id AND origin_project_id IS NOT NULL) OR EXISTS(SELECT 1 FROM threads WHERE project_id=p.id))
            AND (p.title,p.id)>(?1 COLLATE NOCASE,?2) ORDER BY p.title COLLATE NOCASE,p.id"
        } else {
            "SELECT id,title,path,environment,icon_path FROM projects WHERE ?4 IS NULL AND (?3='' OR id IN(SELECT t.project_id FROM thread_search JOIN threads AS t ON t.rowid=thread_search.rowid WHERE thread_search MATCH ('title: ('||?3||')') AND t.parent_id IS NULL)) AND (NOT EXISTS(SELECT 1 FROM threads WHERE origin_project_id=projects.id AND origin_project_id IS NOT NULL) OR EXISTS(SELECT 1 FROM threads WHERE project_id=projects.id)) AND (title,id)>(?1 COLLATE NOCASE,?2) ORDER BY title COLLATE NOCASE,id"
        };
        // A literal predicate lets SQLite seek the workspace-only partial index.
        let sql = if v["workspace"].as_bool().unwrap_or(false) {
            sql.replacen(
                "WHERE ",
                if scope.is_some() {
                    "WHERE p.workspace=1 AND "
                } else {
                    "WHERE workspace=1 AND "
                },
                1,
            )
        } else {
            sql.to_owned()
        };
        let mut stmt = self.db.prepare_cached(&sql)?;
        let mut rows = stmt.query(params![
            v["afterTitle"].as_str().unwrap_or(""),
        let sql = if choices {
            sql.replace("FROM projects", "FROM project_choices AS projects")
                .replace("JOIN projects p", "JOIN project_choices p")
        } else {
            sql
        };
            v["afterId"].as_str().unwrap_or(""),
            thread_query,
            scope
        ])?;
        let mut items = Vec::with_capacity(max + 1);
        while let Some(row) = rows.next()? {
            if !query.contains(row.get_ref(1)?.as_str()?)
                && !query.contains(row.get_ref(2)?.as_str()?)
                && !query.contains(row.get_ref(3)?.as_str()?)
            {
                continue;
            }
                && !(choices && self.choice_matches(row.get_ref(0)?.as_str()?, &mut query)?)
            items.push(json!({"id":row.get_ref(0)?.as_str()?,"title":row.get_ref(1)?.as_str()?,"path":row.get_ref(2)?.as_str()?,"environment":row.get_ref(3)?.as_str()?,"iconPath":row.get::<_,Option<String>>(4)?}));
            self.project_local_files(items.last_mut().unwrap(), "id")?;
            if items.len() > max {
                break;
            }
            if choices {
                self.choice_members(items.last_mut().unwrap())?;
            }
        }
        let more = items.len() > max;
        Ok(
            json!({"items":items.into_iter().take(max).collect::<Vec<_>>(),"hasMore":more,"revision":revision}),
        )
    }
    fn project_changes(&self, v: &Value) -> Result<Value> {
        let revision = self.project_revision()?;
        let mut query = ProjectQuery::new(v["query"].as_str().unwrap_or(""))?;
        let max = limit(v);
        let mut stmt = self.db.prepare_cached(
            "SELECT p.id,p.title,p.path,p.environment,p.icon_path,c.revision,
            (p.title COLLATE NOCASE<?3 OR (p.title COLLATE NOCASE=?3 AND p.id<=?4)),
            ((?6=0 OR p.workspace=1) AND (NOT EXISTS(SELECT 1 FROM threads WHERE origin_project_id=p.id AND origin_project_id IS NOT NULL) OR EXISTS(SELECT 1 FROM threads WHERE project_id=p.id)))
            FROM project_revisions AS c CROSS JOIN projects AS p ON p.id=c.id
            WHERE c.revision>?1 AND c.revision<=?2 ORDER BY c.revision LIMIT ?5",
        )?;
        let mut items = stmt.query_map(params![v["afterRevision"].as_i64().unwrap_or(0),revision,v["afterTitle"].as_str().unwrap_or(""),v["afterId"].as_str().unwrap_or(""),(max+1) as i64,v["workspace"].as_bool().unwrap_or(false)], |r| Ok(json!({
            "project":{"id":r.get::<_,String>(0)?,"title":r.get::<_,String>(1)?,"path":r.get::<_,String>(2)?,"environment":r.get::<_,String>(3)?,"iconPath":r.get::<_,Option<String>>(4)?},
            "revision":r.get::<_,i64>(5)?,"eligible":r.get::<_,bool>(7)?,"matches":r.get::<_,bool>(7)? && (query.contains(r.get_ref(1)?.as_str()?) || query.contains(r.get_ref(2)?.as_str()?) || query.contains(r.get_ref(3)?.as_str()?)),"beforeCursor":r.get::<_,bool>(6)?
        })))?.collect::<std::result::Result<Vec<_>,_>>()?;
        for item in &mut items {
            self.project_local_files(&mut item["project"], "id")?;
        }
        let more = items.len() > max;
        Ok(
            if v["op"] == "projectChoiceChanges" {
                let id = string(&item["project"], "id")?;
                let visible = self.choice_id(id)? == id;
                item["matches"] = json!(
                    visible
                        && item["eligible"] == true
                        && (item["matches"] == true || self.choice_matches(id, &mut query)?)
                );
                self.choice_members(&mut item["project"])?;
            }
            item.as_object_mut().unwrap().remove("eligible");
            json!({"items":items.into_iter().take(max).collect::<Vec<_>>(),"hasMore":more,"revision":revision}),
        )
    }
    fn sidebar_threads(&self, v: &Value) -> Result<Value> {
        let max = v["limit"].as_u64().unwrap_or(80).clamp(1, 100_000) as usize;
        let ids = project_ids(v)?;
        let scope = if ids.is_empty() {
            None
        } else {
            Some(serde_json::to_string(&ids)?)
        };
        let source = if scope.is_some() {
            "json_each(?1) scope CROSS JOIN threads t INDEXED BY workspace_sidebar_project ON t.project_id=scope.value"
        } else {
            "threads t INDEXED BY workspace_sidebar_order"
        };
        let sql = format!("SELECT t.id,t.title,t.provider,t.status,t.updated_at,t.project_id,t.sidebar_at,
            CASE WHEN json_type(t.goal,'$.status')='text' THEN json_extract(t.goal,'$.status') END,
            p.title,p.path,p.environment,p.icon_path FROM {source} JOIN projects p ON p.id=t.project_id
            WHERE t.workspace=1 AND t.parent_id IS NULL AND (t.sidebar_at<?2 OR (t.sidebar_at=?2 AND t.id>?3))
            ORDER BY t.sidebar_at DESC,t.id LIMIT ?4");
        let mut stmt = self.db.prepare_cached(&sql)?;
        let mut items = stmt.query_map(params![scope,v["afterTime"].as_i64().unwrap_or(i64::MAX),v["afterId"].as_str().unwrap_or(""),(max+1) as i64], |r| Ok(json!({
            "thread":{"id":r.get::<_,String>(0)?,"title":r.get::<_,String>(1)?,"provider":r.get::<_,String>(2)?,"status":r.get::<_,String>(3)?,"updatedAt":r.get::<_,i64>(4)?,"projectId":r.get::<_,String>(5)?,"sidebarAt":r.get::<_,i64>(6)?,"goalStatus":r.get::<_,Option<String>>(7)?},
            "project":{"id":r.get::<_,String>(5)?,"title":r.get::<_,String>(8)?,"path":r.get::<_,String>(9)?,"environment":r.get::<_,String>(10)?,"iconPath":r.get::<_,Option<String>>(11)?}
        })))?.collect::<std::result::Result<Vec<_>,_>>()?;
        let more = items.len() > max;
        items.truncate(max);
        for item in &mut items {
            self.project_local_files(&mut item["project"], "id")?;
        }
        Ok(json!({"items":items,"hasMore":more}))
    }
    fn threads(&self, v: &Value) -> Result<Value> {
        let query = search(&v["query"]);
        let max = limit(v);
        let sql = if query.is_empty() {
            "SELECT id,title,provider,status,updated_at,project_id,CASE WHEN json_type(goal,'$.status')='text' THEN json_extract(goal,'$.status') END FROM threads WHERE project_id=?1 AND parent_id IS NULL AND (updated_at<?3 OR (updated_at=?3 AND id>?4)) ORDER BY updated_at DESC,id LIMIT ?5"
        } else {
            "SELECT t.id,t.title,t.provider,t.status,t.updated_at,t.project_id,CASE WHEN json_type(t.goal,'$.status')='text' THEN json_extract(t.goal,'$.status') END FROM thread_search CROSS JOIN threads AS t ON t.rowid=thread_search.rowid WHERE thread_search MATCH ('project_key: \"'||hex(?1)||'\" AND title: ('||?2||')') AND t.project_id=?1 AND t.parent_id IS NULL AND (t.updated_at<?3 OR (t.updated_at=?3 AND t.id>?4)) ORDER BY t.updated_at DESC,t.id LIMIT ?5"
        };
        let sql = if v["workspace"].as_bool().unwrap_or(false) {
            sql.replace("WHERE project_id=?1", "WHERE workspace=1 AND project_id=?1")
                .replace(
                    "AND t.project_id=?1",
                    "AND t.workspace=1 AND t.project_id=?1",
                )
        } else {
            sql.to_owned()
        };
        let mut stmt = self.db.prepare_cached(&sql)?;
        let items=stmt.query_map(params![string(v,"projectId")?,query,v["afterTime"].as_i64().unwrap_or(i64::MAX),v["afterId"].as_str().unwrap_or(""),(max+1) as i64],|r|Ok(json!({"id":r.get::<_,String>(0)?,"title":r.get::<_,String>(1)?,"provider":r.get::<_,String>(2)?,"status":r.get::<_,String>(3)?,"updatedAt":r.get::<_,i64>(4)?,"projectId":r.get::<_,String>(5)?,"goalStatus":r.get::<_,Option<String>>(6)?})))?.collect::<std::result::Result<Vec<_>,_>>()?;
        let more = items.len() > max;
        Ok(json!({"items":items.into_iter().take(max).collect::<Vec<_>>(),"hasMore":more}))
    }
    fn search_threads(&self, v: &Value, max: usize) -> Result<Value> {
        let revision = self.project_revision()?;
        let query = search(&v["query"]);
        let mut ids = project_ids(v)?;
        if let Some(project) = v
            .get("projectId")
            .filter(|id| !id.is_null())
            .map(|_| string(v, "projectId"))
            .transpose()?
        {
            ids.push(project);
        }
        let scope = if ids.is_empty() {
            None
        } else {
            Some(serde_json::to_string(&ids)?)
        };
        let sql = if query.is_empty() && scope.is_some() {
            "SELECT t.id,t.title,t.provider,t.status,t.updated_at,t.project_id,p.title,p.path,p.environment,p.icon_path,3,p.rowid
            FROM json_each(?5) AS scope CROSS JOIN threads t INDEXED BY thread_project ON t.project_id=scope.value
            JOIN projects p ON p.id=t.project_id
            WHERE t.workspace=1 AND (t.updated_at<?2 OR (t.updated_at=?2 AND t.id>?3)) ORDER BY t.updated_at DESC,t.id LIMIT ?4"
        } else if query.is_empty() {
            "SELECT t.id,t.title,t.provider,t.status,t.updated_at,t.project_id,p.title,p.path,p.environment,p.icon_path,3,p.rowid FROM threads t JOIN projects p ON p.id=t.project_id WHERE t.workspace=1 AND (?5 IS NULL OR t.project_id=?5) AND (t.updated_at<?2 OR (t.updated_at=?2 AND t.id>?3)) ORDER BY t.updated_at DESC,t.id LIMIT ?4"
        } else if scope.is_some() {
            // A stable message partition can serve many chats; visit each origin only once.
            // Look up each hit by thread ID before filtering, avoiding a probe per selected project.
            "WITH RECURSIVE scope(id) AS MATERIALIZED (SELECT value FROM json_each(?5)), origins(project_id,key) AS (
                SELECT id,(SELECT min(origin_project_id) FROM threads WHERE project_id=scope.id AND origin_project_id IS NOT NULL) FROM scope
                UNION ALL SELECT project_id,(SELECT min(origin_project_id) FROM threads WHERE project_id=origins.project_id AND origin_project_id>origins.key)
                FROM origins WHERE key IS NOT NULL
            ), body_scope(key) AS (
                SELECT id FROM scope UNION SELECT key FROM origins WHERE key IS NOT NULL
            ), body_hits AS MATERIALIZED (
                SELECT t.rowid AS thread_rowid,m.seq,hc_first_hit(message_search) AS token FROM body_scope CROSS JOIN message_search
                CROSS JOIN messages m INDEXED BY message_thread_lookup ON m.seq=message_search.rowid
                CROSS JOIN threads t INDEXED BY sqlite_autoindex_threads_1 ON t.id=m.thread_id
                WHERE message_search MATCH ('project_key: \"'||hex(body_scope.key)||'\" AND text: ('||?1||')') AND t.project_id IN (SELECT id FROM scope)
            ), matched(rowid,source,seq) AS (
                SELECT thread_search.rowid,0,NULL FROM scope CROSS JOIN thread_search
                WHERE thread_search MATCH ('project_key: \"'||hex(scope.id)||'\" AND title: ('||?1||')')
                UNION SELECT t.rowid,1,NULL FROM scope CROSS JOIN projects p ON p.id=scope.id
                CROSS JOIN project_search ON project_search.rowid=p.rowid
                CROSS JOIN threads t INDEXED BY thread_project ON t.project_id=scope.id WHERE project_search MATCH ?1
                UNION ALL SELECT thread_rowid,2,seq FROM body_hits
            ), page AS MATERIALIZED (
                SELECT t.rowid,min(matched.source) AS source,min(matched.seq) AS seq FROM matched CROSS JOIN threads t ON t.rowid=matched.rowid
                WHERE t.workspace=1 AND (t.updated_at<?2 OR (t.updated_at=?2 AND t.id>?3)) GROUP BY t.rowid ORDER BY t.updated_at DESC,t.id LIMIT ?4
            ) SELECT t.id,t.title,t.provider,t.status,t.updated_at,t.project_id,p.title,p.path,p.environment,p.icon_path,page.source,p.rowid,page.seq,body_hits.token,coalesce(s.generation,0) FROM page CROSS JOIN threads t ON t.rowid=page.rowid JOIN projects p ON p.id=t.project_id LEFT JOIN body_hits ON body_hits.seq=page.seq AND page.source=2 LEFT JOIN message_snippets s ON s.seq=page.seq AND page.source=2 ORDER BY t.updated_at DESC,t.id"
        } else {
            "WITH body_hits AS MATERIALIZED (
                SELECT t.rowid AS thread_rowid,m.seq,hc_first_hit(message_search) AS token FROM message_search
                CROSS JOIN messages m INDEXED BY message_thread_lookup ON m.seq=message_search.rowid
                CROSS JOIN threads t INDEXED BY sqlite_autoindex_threads_1 ON t.id=m.thread_id
                WHERE message_search MATCH ('text: ('||?1||')')
            ), matched(rowid,source,seq) AS (
                SELECT rowid,0,NULL FROM thread_search WHERE thread_search MATCH ('title: ('||?1||')')
                UNION SELECT t.rowid,1,NULL FROM project_search CROSS JOIN threads t ON t.project_id=project_search.id WHERE project_search MATCH ?1
                UNION ALL SELECT thread_rowid,2,seq FROM body_hits
            ), page AS MATERIALIZED (
                SELECT t.rowid,min(matched.source) AS source,min(matched.seq) AS seq FROM matched CROSS JOIN threads t ON t.rowid=matched.rowid
                WHERE t.workspace=1 AND (?5 IS NULL OR t.project_id=?5) AND (t.updated_at<?2 OR (t.updated_at=?2 AND t.id>?3)) GROUP BY t.rowid ORDER BY t.updated_at DESC,t.id LIMIT ?4
            ) SELECT t.id,t.title,t.provider,t.status,t.updated_at,t.project_id,p.title,p.path,p.environment,p.icon_path,page.source,p.rowid,page.seq,body_hits.token,coalesce(s.generation,0) FROM page CROSS JOIN threads t ON t.rowid=page.rowid JOIN projects p ON p.id=t.project_id LEFT JOIN body_hits ON body_hits.seq=page.seq AND page.source=2 LEFT JOIN message_snippets s ON s.seq=page.seq AND page.source=2 ORDER BY t.updated_at DESC,t.id"
        };
        let mut stmt = self.db.prepare_cached(sql)?;
        let mut items = stmt.query_map(params![query,v["afterTime"].as_i64().unwrap_or(i64::MAX),v["afterId"].as_str().unwrap_or(""),(max+1) as i64,scope], |r| {
            let mut item=json!({"id":r.get::<_,String>(0)?,"title":r.get::<_,String>(1)?,"provider":r.get::<_,String>(2)?,"status":r.get::<_,String>(3)?,"updatedAt":r.get::<_,i64>(4)?,"projectId":r.get::<_,String>(5)?,"projectTitle":r.get::<_,String>(6)?,"path":r.get::<_,String>(7)?,"environment":r.get::<_,String>(8)?,"iconPath":r.get::<_,Option<String>>(9)?});
            if !query.is_empty() {
                item["matchSource"]=json!(match r.get::<_,i64>(10)? {0=>"title",1=>"context",_=>"message"});
                if r.get::<_,i64>(10)? == 2 {
                    item["bodyMatch"]=json!({"seq":r.get::<_,i64>(12)?,"token":r.get::<_,i64>(13)?,"generation":r.get::<_,i64>(14)?});
                }
            }
            Ok((item,r.get::<_,i64>(11)?))
        })?.collect::<std::result::Result<Vec<_>,_>>()?;
        let mut project_sources = HashMap::new();
        let fields = [
            ("title", "project"),
            ("environment", "environment"),
            ("path", "path"),
        ]
        .map(|(field, source)| (format!("{field}: ({query})"), source));
        let mut field_match = self.db.prepare_cached("SELECT EXISTS(SELECT 1 FROM project_search WHERE rowid=?1 AND project_search MATCH ?2)")?;
        for (item, project_rowid) in &mut items {
            if item["matchSource"] == "context" {
                let source = if let Some(source) = project_sources.get(project_rowid) {
                    *source
                } else {
                    let mut source = "context";
                    for (query, matched) in &fields {
                        if field_match
                            .query_row(params![*project_rowid, query], |r| r.get::<_, bool>(0))?
                        {
                            source = matched;
                            break;
                        }
                    }
                    project_sources.insert(*project_rowid, source);
                    source
                };
                item["matchSource"] = json!(source);
            }
            self.project_local_files(item, "projectId")?;
        }
        let more = items.len() > max;
        Ok(
            json!({"items":items.into_iter().take(max).map(|(item,_)|item).collect::<Vec<_>>(),"hasMore":more,"revision":revision}),
        )
    }
    fn thread(&self, id: &str) -> Result<Value> {
        let (mut value, mut project, parent_title)=self.db.query_row("SELECT t.id,t.project_id,t.title,t.provider,t.status,t.updated_at,t.goal,t.parent_id,t.model,t.effort,p.id,p.title,p.path,p.environment,p.icon_path,parent.title,t.sidebar_at FROM threads AS t LEFT JOIN projects AS p ON p.id=t.project_id LEFT JOIN threads AS parent ON parent.id=t.parent_id WHERE t.id=?1",[id],|r|{
            let goal:Option<String>=r.get(6)?;
            let project=if let Some(project_id)=r.get::<_,Option<String>>(10)? {
                json!({"id":project_id,"title":r.get::<_,String>(11)?,"path":r.get::<_,String>(12)?,"environment":r.get::<_,String>(13)?,"iconPath":r.get::<_,Option<String>>(14)?})
            } else { Value::Null };
            Ok((json!({"id":r.get::<_,String>(0)?,"projectId":r.get::<_,String>(1)?,"title":r.get::<_,String>(2)?,"provider":r.get::<_,String>(3)?,"status":r.get::<_,String>(4)?,"updatedAt":r.get::<_,i64>(5)?,"sidebarAt":r.get::<_,i64>(16)?,"goal":goal.and_then(|g|serde_json::from_str::<Value>(&g).ok()),"parentId":r.get::<_,Option<String>>(7)?,"model":r.get::<_,Option<String>>(8)?,"effort":r.get::<_,Option<String>>(9)?}),project,r.get::<_,Option<String>>(15)?))
        }).optional()?.unwrap_or((Value::Null, Value::Null, None));
        if !value.is_null() {
            value["canExecute"]=json!(self.db.query_row("SELECT (parent_id IS NULL OR EXISTS(SELECT 1 FROM imported_sessions i WHERE i.thread_id=t.id AND i.reference IS NOT NULL)) AND NOT EXISTS(SELECT 1 FROM imported_sessions i WHERE i.thread_id=t.id AND (i.ready=0 OR i.reference IS NULL)) FROM threads t WHERE id=?1",[id],|r|r.get::<_,bool>(0))?);
            value["canConfigureProvider"] = json!(execution::can_configure_provider(&self.db, id)?);
        }
        self.project_local_files(&mut project, "id")?;
        let children = self.subagents(&json!({"parentId":id,"limit":2}))?;
        Ok(
            json!({"thread":value,"project":project,"parentTitle":parent_title,"subagents":children["items"],"hasMoreSubagents":children["hasMore"]}),
        )
    }
    fn subagents(&self, v: &Value) -> Result<Value> {
        let max = limit(v);
        let query = search(&v["query"]);
        // The parent index includes rowid. Creation order stays stable during status updates.
        let sql = if query.is_empty() {
            "SELECT rowid,id,project_id,title,provider,status,updated_at FROM threads WHERE parent_id=?1 AND rowid<?2 ORDER BY rowid DESC LIMIT ?4"
        } else {
            "SELECT t.rowid,t.id,t.project_id,t.title,t.provider,t.status,t.updated_at FROM thread_search CROSS JOIN threads AS t ON t.rowid=thread_search.rowid WHERE thread_search MATCH ('parent_key: \"'||hex(?1)||'\" AND title: ('||?3||')') AND t.parent_id=?1 AND thread_search.rowid<?2 ORDER BY thread_search.rowid DESC LIMIT ?4"
        };
        let mut stmt = self.db.prepare_cached(sql)?;
        let items = stmt.query_map(params![string(v,"parentId")?,v["before"].as_i64().unwrap_or(i64::MAX),query,(max+1) as i64], |r| Ok(json!({"sequence":r.get::<_,i64>(0)?,"id":r.get::<_,String>(1)?,"projectId":r.get::<_,String>(2)?,"title":r.get::<_,String>(3)?,"provider":r.get::<_,String>(4)?,"status":r.get::<_,String>(5)?,"updatedAt":r.get::<_,i64>(6)?})))?.collect::<std::result::Result<Vec<_>,_>>()?;
        let more = items.len() > max;
        Ok(json!({"items":items.into_iter().take(max).collect::<Vec<_>>(),"hasMore":more}))
    }
    fn messages(&self, v: &Value) -> Result<Value> {
        let id = string(v, "threadId")?;
        let tx = self.db.unchecked_transaction()?;
        let max = limit(v);
        let after = v["after"].as_i64();
        let known = v["known"].as_object().map_or_else(
            || "{}".to_owned(),
            |known| Value::Object(known.clone()).to_string(),
        );
        let sql = if after.is_some() {
            "SELECT seq,item_id,kind,CASE WHEN revision=json_extract(?4,'$.\"'||seq||'\"') THEN NULL ELSE substr(text,1,8192) END,status,text_chars>8192,revision,created_at,completed_at,tool_name,substr(tool_input,1,8192),turn_id FROM messages WHERE thread_id=?1 AND seq>?2 ORDER BY seq LIMIT ?3"
        } else {
            "SELECT seq,item_id,kind,CASE WHEN revision=json_extract(?4,'$.\"'||seq||'\"') THEN NULL ELSE substr(text,1,8192) END,status,text_chars>8192,revision,created_at,completed_at,tool_name,substr(tool_input,1,8192),turn_id FROM messages WHERE thread_id=?1 AND seq<?2 ORDER BY seq DESC LIMIT ?3"
        };
        let mut stmt = tx.prepare_cached(sql)?;
        let mut rows = stmt.query_map(params![id,after.unwrap_or_else(||v["before"].as_i64().unwrap_or(i64::MAX)),max as i64,known], |r| {
            let sequence: i64 = r.get(0)?;
            let text: Option<String> = r.get(3)?;
            let item = if let Some(text) = text { Some(json!({"sequence":sequence,"id":r.get::<_,String>(1)?,"kind":r.get::<_,String>(2)?,"text":text,"status":r.get::<_,String>(4)?,"truncated":r.get::<_,bool>(5)?,"revision":r.get::<_,i64>(6)?,"createdAt":r.get::<_,Option<i64>>(7)?,"completedAt":r.get::<_,Option<i64>>(8)?,"toolName":r.get::<_,Option<String>>(9)?,"toolInput":r.get::<_,Option<String>>(10)?,"turnId":r.get::<_,Option<String>>(11)?})) } else { None };
            Ok((sequence, item))
        })?.collect::<std::result::Result<Vec<_>,_>>()?;
        if after.is_none() {
            rows.reverse();
        }
        let mut older = false;
        let mut newer = false;
        if let (Some(first), Some(last)) = (rows.first(), rows.last()) {
            older = tx.query_row(
                "SELECT EXISTS(SELECT 1 FROM messages WHERE thread_id=?1 AND seq<?2)",
                params![id, first.0],
                |r| r.get(0),
            )?;
            newer = tx.query_row(
                "SELECT EXISTS(SELECT 1 FROM messages WHERE thread_id=?1 AND seq>?2)",
                params![id, last.0],
                |r| r.get(0),
            )?;
        }
        let order: Vec<_> = rows.iter().map(|r| r.0).collect();
        let items: Vec<_> = rows.into_iter().filter_map(|r| r.1).collect();
        let turns = {
            let mut statement = tx.prepare_cached("SELECT id,started_at,completed_at,status FROM work_turns WHERE thread_id=?1 AND (id IN (SELECT turn_id FROM messages WHERE thread_id=?1 AND seq>=?2 AND seq<=?3) OR (completed_at IS NULL AND status='running'))")?;
            statement.query_map(params![id,order.first().copied().unwrap_or(0),order.last().copied().unwrap_or(0)], |r| Ok(json!({"id":r.get::<_,String>(0)?,"startedAt":r.get::<_,Option<i64>>(1)?,"completedAt":r.get::<_,Option<i64>>(2)?,"status":r.get::<_,String>(3)?})))?.collect::<std::result::Result<Vec<_>,_>>()?
        };
        drop(stmt);
        tx.commit()?;
        Ok(json!({"items":items,"order":order,"hasOlder":older,"hasNewer":newer,"turns":turns}))
    }
}
fn response(result: Result<Value>) -> *mut c_char {
    let value = match result {
        Ok(v) => json!({"ok":true,"result":v}),
        Err(e) => json!({"ok":false,"error":e.to_string()}),
    };
    CString::new(value.to_string()).unwrap().into_raw()
}
/// # Safety
/// `path` is a valid null-terminated UTF-8 path. The returned handle is single-owner.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn hc_open(path: *const c_char) -> *mut Store {
    if path.is_null() {
        return std::ptr::null_mut();
    }
    std::panic::catch_unwind(|| {
        let path = unsafe { CStr::from_ptr(path) }.to_str().ok()?;
        Store::open(Path::new(path))
            .ok()
            .map(|s| Box::into_raw(Box::new(s)))
    })
    .ok()
    .flatten()
    .unwrap_or(std::ptr::null_mut())
}
/// # Safety
/// Call serially with a live handle and valid JSON C string. Free the response with hc_free.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn hc_call(store: *mut Store, request: *const c_char) -> *mut c_char {
    if store.is_null() || request.is_null() {
        return response(Err("Invalid core handle".into()));
    }
    std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        let input = unsafe { CStr::from_ptr(request) }.to_bytes();
        if input.len() > 24 * 1024 * 1024 {
            return response(Err("Request exceeds 24 MiB".into()));
        }
        response(
            serde_json::from_slice::<Value>(input)
                .map_err(Into::into)
                .and_then(|v| {
                    if input.len() > 16 * 1024 * 1024 && v["op"] != "applyImport" {
                        return Err("Request exceeds 16 MiB".into());
                    }
                    unsafe { &mut *store }.call(&v)
                }),
        )
    }))
    .unwrap_or_else(|_| response(Err("Core operation failed".into())))
}
/// # Safety
/// Close exactly once after all calls finish.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn hc_close(store: *mut Store) {
    if !store.is_null() {
        drop(unsafe { Box::from_raw(store) });
    }
}
/// # Safety
/// Free exactly once, only responses from hc_call or hc_highlight.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn hc_free(value: *mut c_char) {
    if !value.is_null() {
        drop(unsafe { CString::from_raw(value) });
    }
}

/// # Safety
/// `request` is a valid null-terminated UTF-8 JSON string. Free the response with hc_free.
/// Calls serialize independently of every history store and must run off the UI thread.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn hc_highlight(request: *const c_char) -> *mut c_char {
    if request.is_null() {
        return response(Err("Missing highlight request".into()));
    }
    std::panic::catch_unwind(|| {
        // Bound the C-string scan too; an oversized request need not be read in full.
        for length in 0..=highlight::MAX_REQUEST_BYTES {
            if unsafe { *request.add(length) } == 0 {
                let input = unsafe { std::slice::from_raw_parts(request.cast::<u8>(), length) };
                return response(highlight::call(input));
            }
        }
        response(Err("Highlight request exceeds 128 KiB".into()))
    })
    .unwrap_or_else(|_| response(Err("Highlight operation failed".into())))
}

#[cfg(test)]
mod tests {
    use super::*;
    fn store() -> Store {
        let mut s = Store::open(Path::new(":memory:")).unwrap();
        s.call(&json!({"op":"write","projects":[{"id":"p","title":"Project","path":"/work/rust"}],"threads":[{"id":"t","projectId":"p","title":"Long conversation","provider":"codex","updatedAt":1}]})).unwrap();
        s
    }
    #[test]
    fn drafts_are_private_to_threads_and_do_not_change_history_or_activity() {
        let mut s = store();
        let before = s.call(&json!({"op":"thread","id":"t"})).unwrap();
        s.call(&json!({"op":"write","drafts":[{"threadId":"t","text":"Draftsecret λ\nUnfinished reply"}]})).unwrap();
        assert_eq!(
            s.call(&json!({"op":"draft","threadId":"t"})).unwrap()["text"],
            "Draftsecret λ\nUnfinished reply"
        );
        assert_eq!(s.call(&json!({"op":"thread","id":"t"})).unwrap(), before);
        assert_eq!(s.call(&json!({"op":"stats"})).unwrap()["messages"], 0);
        assert_eq!(
            s.call(&json!({"op":"searchThreads","query":"Draftsecret"}))
                .unwrap()["items"],
            json!([])
        );
        assert!(s.call(&json!({"op":"write","drafts":[{"threadId":"t","text":"Replacement"},{"threadId":"missing","text":"Cannot save"}]})).is_err());
        assert!(
            s.call(&json!({"op":"write","drafts":[{"threadId":"t","text":null}]}))
                .is_err()
        );
        assert_eq!(
            s.call(&json!({"op":"draft","threadId":"t"})).unwrap()["text"],
            "Draftsecret λ\nUnfinished reply"
        );
        s.call(&json!({"op":"write","drafts":[{"threadId":"t","text":""}]}))
            .unwrap();
        assert_eq!(
            s.call(&json!({"op":"draft","threadId":"t"})).unwrap()["text"],
            ""
        );
        assert_eq!(
            s.db.query_row("SELECT count(*) FROM drafts", [], |r| r.get::<_, i64>(0))
                .unwrap(),
            0
        );
    }
    #[test]
    fn command_search_sources_use_fts_semantics_and_title_context_message_precedence() {
        let mut s = Store::open(Path::new(":memory:")).unwrap();
        s.call(&json!({"op":"write","projects":[
            {"id":"p","title":"Needle Café Orchard","environment":"Needle Remote Ω","path":"/work/needle/kebab-case"},
            {"id":"body","title":"Unrelated","environment":"Elsewhere","path":"/unrelated"}
        ],"threads":[
            {"id":"title","projectId":"p","title":"Needle title","provider":"codex","updatedAt":4},
            {"id":"project","projectId":"p","title":"Plain conversation","provider":"codex","updatedAt":3},
            {"id":"mixed-title","projectId":"p","title":"Café Remote","provider":"claude","updatedAt":2},
            {"id":"message","projectId":"body","title":"Another conversation","provider":"claude","updatedAt":1}
        ],"messages":[
            {"threadId":"title","id":"m","kind":"assistant","text":"needle"},
            {"threadId":"project","id":"m","kind":"assistant","text":"needle"},
            {"threadId":"message","id":"m1","kind":"tool","text":"Needle Café Orchard Remote Ω work kebab-case"},
            {"threadId":"message","id":"m2","kind":"assistant","text":format!("Needle {}", "private-body-sentinel ".repeat(30000))}
        ]})).unwrap();
        let first = s
            .call(&json!({"op":"searchThreads","query":"needle"}))
            .unwrap();
        assert_eq!(
            first["items"]
                .as_array()
                .unwrap()
                .iter()
                .map(|item| (
                    item["id"].as_str().unwrap(),
                    item["matchSource"].as_str().unwrap()
                ))
                .collect::<Vec<_>>(),
            [
                ("title", "title"),
                ("project", "project"),
                ("mixed-title", "project"),
                ("message", "message")
            ]
        );
        for (query, source) in [
            ("cafe", "project"),
            ("NEEDLE Café", "project"),
            ("Remote Ω", "environment"),
            ("Ω", "environment"),
            ("kebab-case", "path"),
            ("work kebab-case", "path"),
            ("Orchard Remote", "context"),
            ("Café Remote", "context"),
        ] {
            let page = s
                .call(&json!({"op":"searchThreads","query":query}))
                .unwrap();
            let items = page["items"].as_array().unwrap();
            assert_eq!(
                items.iter().find(|item| item["id"] == "project").unwrap()["matchSource"],
                source,
                "{query}"
            );
            assert_eq!(
                items.iter().find(|item| item["id"] == "message").unwrap()["matchSource"],
                "message",
                "{query}"
            );
            if query == "Café Remote" {
                assert_eq!(
                    items
                        .iter()
                        .find(|item| item["id"] == "mixed-title")
                        .unwrap()["matchSource"],
                    "title"
                );
            }
            assert!(
                items
                    .iter()
                    .all(|item| item.get("text").is_none() && item.get("snippet").is_none())
            );
            assert!(page.to_string().len() < 4096);
            assert!(!page.to_string().contains("private-body-sentinel"));
        }
        for request in [
            json!({"op":"searchThreads","query":" \n\t "}),
            json!({"op":"searchThreads","projectId":"p"}),
            json!({"op":"refreshSearchThreads","query":"","retainedCount":80}),
        ] {
            let recent = s.call(&request).unwrap();
            assert!(
                recent["items"]
                    .as_array()
                    .unwrap()
                    .iter()
                    .all(|item| item.get("matchSource").is_none())
            );
        }
        assert_eq!(
            s.call(&json!({"op":"searchThreads","query":"---"}))
                .unwrap()["items"],
            json!([])
        );
        s.call(&json!({"op":"write","projects":[{"id":"p","title":"Renamed","environment":"Elsewhere","path":"/changed"}]})).unwrap();
        let refreshed = s
            .call(&json!({"op":"refreshSearchThreads","query":"needle","retainedCount":80}))
            .unwrap();
        assert_eq!(
            refreshed["items"]
                .as_array()
                .unwrap()
                .iter()
                .map(|item| (
                    item["id"].as_str().unwrap(),
                    item["matchSource"].as_str().unwrap()
                ))
                .collect::<Vec<_>>(),
            [
                ("title", "title"),
                ("project", "message"),
                ("message", "message")
            ]
        );
    }
    #[test]
    fn command_search_sources_survive_scopes_reconciled_origins_and_deep_cursor_pages() {
        let mut s = Store::open(Path::new(":memory:")).unwrap();
        s.call(&json!({"op":"write","projects":[{"id":"titles","title":"Title owners"},{"id":"projects","title":"Needle project"},{"id":"body","title":"History"},{"id":"body-destination","title":"Configured"}],
            "threads":(0..230).map(|i|json!({"id":format!("t-{i:03}"),"projectId":(["titles","projects","body"][i%3]),"title":if i%3==0 {"Needle conversation"}else{"Plain conversation"},"provider":"codex","updatedAt":i/3})).collect::<Vec<_>>(),
            "messages":(0..230).filter(|i|i%3==2).map(|i|json!({"threadId":format!("t-{i:03}"),"id":"m","kind":"assistant","text":"needle"})).collect::<Vec<_>>()
        })).unwrap();
        s.db.execute("UPDATE threads SET origin_project_id=project_id,project_id='body-destination' WHERE project_id='body'",[]).unwrap();
        let retained = s
            .call(&json!({"op":"refreshSearchThreads","query":"needle","retainedCount":230}))
            .unwrap();
        assert_eq!(retained["items"].as_array().unwrap().len(), 230);
        assert_eq!(retained["hasMore"], false);
        for scope in [
            json!(["titles", "projects", "body-destination"]),
            json!(["titles", "body-destination"]),
            json!(["body-destination"]),
        ] {
            let expected = retained["items"]
                .as_array()
                .unwrap()
                .iter()
                .filter(|item| scope.as_array().unwrap().contains(&item["projectId"]))
                .cloned()
                .collect::<Vec<_>>();
            let mut request =
                json!({"op":"searchThreads","query":"needle","projectIds":scope,"limit":17});
            let mut items = vec![];
            loop {
                let page = s.call(&request).unwrap();
                let rows = page["items"].as_array().unwrap();
                assert!(rows.len() <= 17);
                for row in rows {
                    let index: usize = row["id"]
                        .as_str()
                        .unwrap()
                        .trim_start_matches("t-")
                        .parse()
                        .unwrap();
                    assert_eq!(
                        row["matchSource"],
                        ["title", "project", "message"][index % 3]
                    );
                }
                items.extend(rows.iter().cloned());
                if page["hasMore"] == false {
                    break;
                }
                let last = rows.last().unwrap();
                request["afterTime"] = last["updatedAt"].clone();
                request["afterId"] = last["id"].clone();
            }
            assert_eq!(items, expected);
            assert_eq!(
                items
                    .iter()
                    .map(|row| row["id"].as_str().unwrap())
                    .collect::<HashSet<_>>()
                    .len(),
                items.len()
            );
        }
    }
    #[test]
    fn command_search_finds_titles_projects_messages_and_subagents_without_duplicates() {
        let mut s = store();
        s.call(&json!({"op":"write","projects":[{"id":"other","title":"Other project","path":"/work/special","environment":"Studio"}],"threads":[
            {"id":"title","projectId":"p","title":"Needle title","provider":"codex","updatedAt":4},
            {"id":"body","projectId":"p","title":"Unrelated title","provider":"claude","updatedAt":3},
            {"id":"child","projectId":"other","title":"Nested worker","provider":"claude","parentId":"t","updatedAt":2}
        ],"messages":[
            {"threadId":"title","id":"m","kind":"assistant","text":"needle in both title and body"},
            {"threadId":"body","id":"m1","kind":"tool","text":"needle from a tool"},
            {"threadId":"body","id":"m2","kind":"assistant","text":"another needle"},
            {"threadId":"child","id":"m","kind":"assistant","text":"needle from a subagent"}
        ]})).unwrap();
        let first = s
            .call(&json!({"op":"searchThreads","query":"needle","limit":2}))
            .unwrap();
        assert_eq!(
            first["items"]
                .as_array()
                .unwrap()
                .iter()
                .map(|t| t["id"].as_str().unwrap())
                .collect::<Vec<_>>(),
            ["title", "body"]
        );
        assert_eq!(first["hasMore"], true);
        let second = s.call(&json!({"op":"searchThreads","query":"needle","limit":2,"afterTime":3,"afterId":"body"})).unwrap();
        assert_eq!(second["items"][0]["id"], "child");
        assert_eq!(second["items"][0]["projectTitle"], "Other project");
        assert_eq!(second["items"][0]["environment"], "Studio");
        assert_eq!(second["hasMore"], false);
        for query in ["special", "Studio", "Other project"] {
            let result = s
                .call(&json!({"op":"searchThreads","query":query}))
                .unwrap();
            assert_eq!(result["items"].as_array().unwrap().len(), 1);
            assert_eq!(result["items"][0]["id"], "child");
        }
        s.call(&json!({"op":"write","messages":[{"threadId":"child","id":"m","kind":"assistant","text":"Replacement content"}]})).unwrap();
        assert_eq!(
            s.call(&json!({"op":"searchThreads","query":"needle"}))
                .unwrap()["items"]
                .as_array()
                .unwrap()
                .len(),
            2
        );
        assert_eq!(
            s.call(&json!({"op":"searchThreads","query":"Replacement"}))
                .unwrap()["items"][0]["id"],
            "child"
        );
        assert_eq!(
            s.call(&json!({"op":"searchThreads","query":"no such content"}))
                .unwrap()["items"],
            json!([])
        );
        assert_eq!(
            s.call(&json!({"op":"searchThreads","limit":1})).unwrap()["items"][0]["id"],
            "title"
        );
    }
    #[test]
    fn command_search_pages_tied_matches_and_searches_complete_messages() {
        let mut s = store();
        s.call(&json!({"op":"write","projects":[{"id":"matched","title":"Needle project"}],
            "threads":(0..120).map(|i|json!({"id":format!("thread-{i:03}"),"projectId":if i%3==2 {"matched"} else {"p"},"title":if i%3==0 {"Needle title"} else {"Saved chat"},"provider":"codex","updatedAt":7,"parentId":if i%5==0 {Some("t")} else {None}})).collect::<Vec<_>>(),
            "messages":(0..120).flat_map(|i|(0..2).map(move |j|json!({"threadId":format!("thread-{i:03}"),"id":format!("m{j}"),"kind":"assistant","text":format!("{}needle", "padding ".repeat(if i==1 {2048} else {1}))}))).collect::<Vec<_>>()
        })).unwrap();
        let mut request = json!({"op":"searchThreads","query":"needle","limit":17});
        let mut found = Vec::new();
        for _ in 0..10 {
            let page = s.call(&request).unwrap();
            let items = page["items"].as_array().unwrap();
            assert!(items.len() <= 17);
            found.extend(items.iter().map(|t| t["id"].as_str().unwrap().to_owned()));
            if page["hasMore"] == false {
                break;
            }
            let last = items.last().unwrap();
            request["afterTime"] = last["updatedAt"].clone();
            request["afterId"] = last["id"].clone();
        }
        assert_eq!(
            found,
            (0..120)
                .map(|i| format!("thread-{i:03}"))
                .collect::<Vec<_>>()
        );
        s.call(&json!({"op":"write","messages":[{"threadId":"thread-001","id":"tail","kind":"tool","text":format!("{}farendtoken", "padding ".repeat(2048))}]})).unwrap();
        assert_eq!(
            s.call(&json!({"op":"searchThreads","query":"farendtoken"}))
                .unwrap()["items"][0]["id"],
            "thread-001"
        );
        // Terms in different messages must not become a single matching document.
        s.call(&json!({"op":"write","messages":[{"threadId":"thread-001","id":"other","kind":"assistant","text":"secondtoken"}]})).unwrap();
        assert_eq!(
            s.call(&json!({"op":"searchThreads","query":"farendtoken secondtoken"}))
                .unwrap()["items"],
            json!([])
        );
    }
    fn steps(s: &Store) -> i64 {
        // Include cached FTS statements, not just the outer SELECT, and reset each counter.
        unsafe {
            let mut statement =
                rusqlite::ffi::sqlite3_next_stmt(s.db.handle(), std::ptr::null_mut());
            let mut total = 0;
            while !statement.is_null() {
                total += i64::from(rusqlite::ffi::sqlite3_stmt_status(
                    statement,
                    rusqlite::ffi::SQLITE_STMTSTATUS_VM_STEP,
                    1,
                ));
                statement = rusqlite::ffi::sqlite3_next_stmt(s.db.handle(), statement);
            }
            total
        }
    }
    #[test]
    fn retained_search_refresh_recomputes_project_membership_and_owner_metadata() {
        let mut s = store();
        s.call(&json!({"op":"executionTargets","items":[{"id":"configured","host":"server","node_id":"owner-node","cwd":"/srv/repo","repository":"owner/repo","title":"Cedar","local":false,"icon":"assets/brand.svg"}]})).unwrap();
        s.call(&json!({"op":"write","projects":[{"id":"local:/legacy","title":"Orchard","iconPath":"legacy.svg"}],"threads":[{"id":"saved","projectId":"local:/legacy","title":"Saved conversation","provider":"codex","updatedAt":7}],"messages":[{"threadId":"saved","id":"m","kind":"assistant","text":"bodyneedle"}]})).unwrap();
        let before = s
            .call(&json!({"op":"refreshSearchThreads","query":"Orchard","retainedCount":80}))
            .unwrap();
        assert_eq!(before["items"][0]["projectId"], "local:/legacy");
        let tx = s.db.transaction().unwrap();
        execution::reconcile_import_project(&tx, "saved", "configured").unwrap();
        tx.commit().unwrap();
        let gone = s
            .call(&json!({"op":"refreshSearchThreads","query":"Orchard","retainedCount":80}))
            .unwrap();
        assert_eq!(gone["items"], json!([]));
        assert!(gone["revision"].as_i64().unwrap() > before["revision"].as_i64().unwrap());
        for query in ["Saved", "bodyneedle"] {
            let page = s
                .call(&json!({"op":"refreshSearchThreads","query":query,"retainedCount":80}))
                .unwrap();
            assert_eq!(page["items"].as_array().unwrap().len(), 1);
            assert_eq!(page["items"][0]["id"], "saved");
            assert_eq!(page["items"][0]["projectId"], "configured");
            assert_eq!(page["items"][0]["path"], "/srv/repo");
            assert_eq!(page["items"][0]["localFilesAvailable"], false);
            assert_eq!(page["items"][0]["iconSource"]["nodeId"], "owner-node");
        }
        s.call(&json!({"op":"write","projects":[{"id":"configured","title":"Orchard renamed","environment":"Server","iconPath":"new.svg"}]})).unwrap();
        let renamed = s
            .call(&json!({"op":"refreshSearchThreads","query":"Orchard","retainedCount":80}))
            .unwrap();
        assert_eq!(renamed["items"][0]["projectTitle"], "Orchard renamed");
        assert_eq!(renamed["items"][0]["environment"], "Server");
        assert_eq!(renamed["items"][0]["iconPath"], "new.svg");
        s.call(&json!({"op":"write","threads":[{"id":"newer","projectId":"p","title":"Orchard newly matching","provider":"claude","updatedAt":9}]})).unwrap();
        let prefix = s
            .call(&json!({"op":"refreshSearchThreads","query":"Orchard","retainedCount":1}))
            .unwrap();
        assert_eq!(prefix["items"][0]["id"], "newer");
        assert_eq!(prefix["hasMore"], true);
    }
    #[test]
    fn retained_search_refresh_preserves_current_prefix_and_normal_page_limit() {
        let mut s = store();
        s.call(&json!({"op":"write","threads":(0..450).map(|i|json!({"id":format!("saved-{i:03}"),"projectId":"p","title":"Saved","provider":"codex","updatedAt":10+i/3})).collect::<Vec<_>>() })).unwrap();
        for query in ["", "Saved"] {
            let first = s
                .call(&json!({"op":"searchThreads","query":query,"limit":10000}))
                .unwrap();
            assert_eq!(first["items"].as_array().unwrap().len(), 200);
            assert_eq!(first["revision"], s.project_revision().unwrap());
            let last = first["items"].as_array().unwrap().last().unwrap();
            let second = s.call(&json!({"op":"searchThreads","query":query,"limit":101,"afterTime":last["updatedAt"],"afterId":last["id"]})).unwrap();
            let expected = first["items"]
                .as_array()
                .unwrap()
                .iter()
                .chain(second["items"].as_array().unwrap())
                .cloned()
                .collect::<Vec<_>>();
            let refreshed = s.call(&json!({"op":"refreshSearchThreads","query":query,"retainedCount":301,"afterTime":0,"afterId":"ignored","projectId":"ignored"})).unwrap();
            assert_eq!(refreshed["items"], json!(expected));
            assert_eq!(refreshed["hasMore"], true);
            let all = s
                .call(&json!({"op":"refreshSearchThreads","query":query,"retainedCount":10000}))
                .unwrap();
            let items = all["items"].as_array().unwrap();
            assert_eq!(items.len(), if query.is_empty() { 451 } else { 450 });
            assert_eq!(
                items
                    .iter()
                    .map(|item| item["id"].as_str().unwrap())
                    .collect::<HashSet<_>>()
                    .len(),
                items.len()
            );
            assert_eq!(all["hasMore"], false);
        }
    }
    #[test]
    fn retained_search_refresh_validates_count_without_truncating_valid_prefixes() {
        let mut s = store();
        for count in [
            Value::Null,
            json!(0),
            json!(-1),
            json!(1.5),
            json!(true),
            json!("80"),
            json!([]),
            json!({}),
            json!(u64::MAX),
            json!(i64::MAX),
        ] {
            assert!(
                s.call(&json!({"op":"refreshSearchThreads","retainedCount":count}))
                    .is_err(),
                "{count}"
            );
        }
        assert!(s.call(&json!({"op":"refreshSearchThreads"})).is_err());
        let result = s
            .call(&json!({"op":"refreshSearchThreads","retainedCount":i64::MAX-1}))
            .unwrap();
        assert_eq!(result["items"].as_array().unwrap().len(), 1);
        assert_eq!(result["hasMore"], false);
    }
    #[test]
    fn retained_search_refresh_measures_ten_thousand_rows_through_ffi() {
        let mut s = Store::open(Path::new(":memory:")).unwrap();
        s.call(
            &json!({"op":"write","projects":[{"id":"p","title":"Workspace","path":"/work/repo"}]}),
        )
        .unwrap();
        for batch in 0..12 {
            s.call(&json!({"op":"write","threads":(0..1000).map(|i|json!({"id":format!("saved-{:05}",batch*1000+i),"projectId":"p","title":"Saved conversation","provider":"codex","updatedAt":batch*1000+i})).collect::<Vec<_>>(),"messages":(0..1000).map(|i|json!({"threadId":format!("saved-{:05}",batch*1000+i),"id":"m","kind":"assistant","text":if batch==0 && i==0 {format!("{}bodyneedle","padding ".repeat(128*1024))} else {"bodyneedle".to_owned()}})).collect::<Vec<_>>() })).unwrap();
        }
        s.call(&json!({"op":"write","projects":[{"id":"p","title":"Workspace renamed","environment":"Studio"}]})).unwrap();
        for query in ["", "Saved", "Workspace", "bodyneedle"] {
            let request = json!({"op":"refreshSearchThreads","query":query,"retainedCount":10000});
            let start = std::time::Instant::now();
            let page = s.call(&request).unwrap();
            let core_micros = start.elapsed().as_micros();
            assert_eq!(page["items"].as_array().unwrap().len(), 10000);
            assert_eq!(page["items"][0]["id"], "saved-11999");
            assert_eq!(page["items"][9999]["id"], "saved-02000");
            assert_eq!(page["items"][0]["projectTitle"], "Workspace renamed");
            assert_eq!(page["hasMore"], true);
            if query.is_empty() {
                assert!(
                    page["items"]
                        .as_array()
                        .unwrap()
                        .iter()
                        .all(|item| item.get("matchSource").is_none())
                );
            }
            let request = CString::new(request.to_string()).unwrap();
            let mut samples = Vec::new();
            let mut bytes = 0;
            for _ in 0..5 {
                let start = std::time::Instant::now();
                let raw = unsafe { hc_call(&mut s, request.as_ptr()) };
                samples.push(start.elapsed().as_micros());
                let output = unsafe { CStr::from_ptr(raw) };
                bytes = output.to_bytes().len();
                let response: Value = serde_json::from_slice(output.to_bytes()).unwrap();
                unsafe {
                    hc_free(raw);
                }
                assert_eq!(response["ok"], true);
                assert_eq!(response["result"]["items"].as_array().unwrap().len(), 10000);
            }
            samples.sort_unstable();
            println!(
                "RETAINED_SEARCH_REFRESH {}",
                json!({"profile":if cfg!(debug_assertions) {"debug"} else {"release"},"query":query,"storedThreads":12000,"retainedThreads":10000,"coreMicros":core_micros,"ffiMedianMicros":samples[2],"ffiMaxMicros":samples[4],"samples":samples.len(),"responseBytes":bytes})
            );
        }
        let mut sql = None;
        unsafe {
            let mut statement =
                rusqlite::ffi::sqlite3_next_stmt(s.db.handle(), std::ptr::null_mut());
            while !statement.is_null() {
                let source = rusqlite::ffi::sqlite3_sql(statement);
                if !source.is_null() {
                    let source = CStr::from_ptr(source).to_string_lossy();
                    if source.starts_with("WITH body_hits AS MATERIALIZED") {
                        sql = Some(source.into_owned());
                        break;
                    }
                }
                statement = rusqlite::ffi::sqlite3_next_stmt(s.db.handle(), statement);
            }
        }
        let plans =
            s.db.prepare(&format!("EXPLAIN QUERY PLAN {}", sql.unwrap()))
                .unwrap()
                .query_map(
                    params![
                        search(&json!("bodyneedle")),
                        i64::MAX,
                        "",
                        10001,
                        Option::<String>::None
                    ],
                    |r| r.get::<_, String>(3),
                )
                .unwrap()
                .collect::<rusqlite::Result<Vec<_>>>()
                .unwrap();
        assert!(
            plans
                .iter()
                .any(|plan| plan.contains("SEARCH m USING COVERING INDEX message_thread_lookup")),
            "{plans:?}"
        );
    }
    #[test]
    fn reconciled_history_origin_visibility_changes_are_revisioned_only_at_boundaries() {
        let mut s = store();
        s.call(&json!({"op":"write","projects":[{"id":"local:/legacy","title":"Legacy"},{"id":"configured","title":"Configured"}],"threads":[{"id":"receipt","projectId":"local:/legacy","title":"Saved","provider":"codex"},{"id":"remaining","projectId":"local:/legacy","title":"Remaining","provider":"claude"}]})).unwrap();
        let tx = s.db.transaction().unwrap();
        execution::reconcile_import_project(&tx, "receipt", "configured").unwrap();
        tx.commit().unwrap();
        let revision = s.project_revision().unwrap();
        s.db.execute_batch("DELETE FROM thread_search WHERE rowid=(SELECT rowid FROM threads WHERE id='remaining'); DELETE FROM threads WHERE id='remaining'")
            .unwrap();
        let changes = s
            .call(&json!({"op":"projectChanges","afterRevision":revision}))
            .unwrap();
        assert_eq!(changes["items"].as_array().unwrap().len(), 1);
        assert_eq!(changes["items"][0]["project"]["id"], "local:/legacy");
        assert_eq!(changes["items"][0]["matches"], false);
        let revision = s.project_revision().unwrap();
        s.call(&json!({"op":"write","threads":[{"id":"new-first","projectId":"local:/legacy","title":"New unverified history","provider":"codex"}]})).unwrap();
        let changes = s
            .call(&json!({"op":"projectChanges","afterRevision":revision}))
            .unwrap();
        assert_eq!(changes["items"].as_array().unwrap().len(), 1);
        assert_eq!(changes["items"][0]["matches"], true);
        let revision = s.project_revision().unwrap();
        s.call(&json!({"op":"write","threads":[{"id":"new-second","projectId":"local:/legacy","title":"More history","provider":"claude"}]})).unwrap();
        s.db.execute_batch("DELETE FROM thread_search WHERE rowid=(SELECT rowid FROM threads WHERE id='new-first'); DELETE FROM threads WHERE id='new-first'")
            .unwrap();
        assert_eq!(
            s.project_revision().unwrap(),
            revision,
            "Intermediate membership must not churn catalog revisions"
        );
        s.db.execute_batch("DELETE FROM thread_search WHERE rowid=(SELECT rowid FROM threads WHERE id='new-second'); DELETE FROM threads WHERE id='new-second'")
            .unwrap();
        assert_eq!(
            s.call(&json!({"op":"projectChanges","afterRevision":revision}))
                .unwrap()["items"][0]["matches"],
            false
        );
        let revision = s.project_revision().unwrap();
        s.call(&json!({"op":"write","threads":[{"id":"ordinary","projectId":"p","title":"Ordinary","provider":"codex"}]})).unwrap();
        assert_eq!(s.project_revision().unwrap(), revision);
        s.call(&json!({"op":"write","threads":[{"id":"ordinary","projectId":"local:/legacy","title":"Ordinary","provider":"codex"}]})).unwrap();
        assert_eq!(
            s.call(&json!({"op":"projectChanges","afterRevision":revision}))
                .unwrap()["items"][0]["matches"],
            true
        );
        let revision = s.project_revision().unwrap();
        s.call(&json!({"op":"write","threads":[{"id":"ordinary","projectId":"p","title":"Ordinary","provider":"codex"}]})).unwrap();
        assert_eq!(
            s.call(&json!({"op":"projectChanges","afterRevision":revision}))
                .unwrap()["items"][0]["matches"],
            false
        );
        let revision = s.project_revision().unwrap();
        s.db.execute_batch("DELETE FROM thread_search WHERE rowid=(SELECT rowid FROM threads WHERE id='receipt'); DELETE FROM threads WHERE id='receipt'")
            .unwrap();
        let changes = s
            .call(&json!({"op":"projectChanges","afterRevision":revision}))
            .unwrap();
        assert_eq!(changes["items"].as_array().unwrap().len(), 1);
        assert_eq!(changes["items"][0]["project"]["id"], "local:/legacy");
        assert_eq!(
            changes["items"][0]["matches"], true,
            "Without a surviving receipt the legacy project is no longer proven hidden"
        );
    }
    #[test]
    fn reconciled_history_search_visits_shared_origin_once_across_selected_destinations() {
        let mut s = store();
        let destinations = (0..8)
            .map(|i| format!("destination-{i}"))
            .collect::<Vec<_>>();
        let projects = std::iter::once(json!({"id":"local:/shared","title":"Legacy"}))
            .chain(destinations.iter().map(|id| json!({"id":id,"title":id})))
            .collect::<Vec<_>>();
        s.call(&json!({"op":"write","projects":projects,"threads":(0..32).map(|i|json!({"id":format!("moved-{i:02}"),"projectId":"local:/shared","title":"Saved chat","provider":"codex"})).collect::<Vec<_>>(),"messages":(0..32).map(|i|json!({"threadId":format!("moved-{i:02}"),"id":"m","kind":"assistant","text":if i<4 {"sharedbodyneedle"} else {"other body"}})).collect::<Vec<_>>() })).unwrap();
        let tx = s.db.transaction().unwrap();
        for i in 0..32 {
            assert!(
                execution::reconcile_import_project(
                    &tx,
                    &format!("moved-{i:02}"),
                    &destinations[i / 4]
                )
                .unwrap()
            );
        }
        tx.commit().unwrap();
        s.call(&json!({"op":"write","threads":(0..1000).map(|i|json!({"id":format!("unmoved-{i:04}"),"projectId":"local:/shared","title":"Unmoved chat","provider":"claude"})).collect::<Vec<_>>(),"messages":(0..1000).map(|i|json!({"threadId":format!("unmoved-{i:04}"),"id":"m","kind":"assistant","text":"sharedbodyneedle"})).collect::<Vec<_>>() })).unwrap();
        let measure = |s: &mut Store, ids: &[String]| {
            steps(s);
            let result = s
                .call(&json!({"op":"searchThreads","projectIds":ids,"query":"sharedbodyneedle"}))
                .unwrap();
            let work = steps(s);
            assert_eq!(
                result["items"].as_array().unwrap().len(),
                if ids.contains(&destinations[0]) { 4 } else { 0 }
            );
            assert_eq!(result["hasMore"], false);
            for item in result["items"].as_array().unwrap() {
                assert!(ids.iter().any(|id| item["projectId"] == *id));
                assert!(item["id"].as_str().unwrap().starts_with("moved-"));
            }
            work
        };
        let one = measure(&mut s, &destinations[..1]);
        let all = measure(&mut s, &destinations);
        let subset = measure(&mut s, &destinations[2..5]);
        println!(
            "SHARED_ORIGIN_SEARCH_WORK {}",
            json!({"oneDestinationSteps":one,"eightDestinationSteps":all,"threeDestinationSteps":subset,"sharedBodyPostings":1004,"returnedMatches":4})
        );
        assert!(
            all < one * 2 + 2000,
            "Selecting eight destinations rescanned their shared partition: {one} -> {all}"
        );
        let original = s.call(&json!({"op":"searchThreads","projectIds":["local:/shared"],"query":"sharedbodyneedle","limit":200})).unwrap();
        assert!(
            original["items"]
                .as_array()
                .unwrap()
                .iter()
                .all(|item| item["projectId"] == "local:/shared"
                    && item["id"].as_str().unwrap().starts_with("unmoved-"))
        );
    }
    #[test]
    fn reconciled_history_resolves_distinct_origins_without_scanning_every_receipt() {
        let mut s = store();
        s.call(&json!({"op":"write","projects":[{"id":"local:/legacy","title":"Legacy"},{"id":"configured","title":"Configured"}],"threads":[{"id":"saved","projectId":"local:/legacy","title":"Saved","provider":"codex"}],"messages":[{"threadId":"saved","id":"m","kind":"assistant","text":"rarebodyneedle"}],"projectSelection":["local:/legacy"]})).unwrap();
        let tx = s.db.transaction().unwrap();
        execution::reconcile_import_project(&tx, "saved", "configured").unwrap();
        tx.commit().unwrap();
        let requests = [
            json!({"op":"resolveProjectSelection","projectIds":["local:/legacy"]}),
            json!({"op":"searchThreads","projectId":"configured","query":"rarebodyneedle"}),
        ];
        let before = requests
            .iter()
            .map(|request| {
                steps(&s);
                s.call(request).unwrap();
                steps(&s)
            })
            .collect::<Vec<_>>();
        s.db.execute_batch(
            "WITH RECURSIVE n(i) AS (VALUES(0) UNION ALL SELECT i+1 FROM n WHERE i<9999)
            INSERT INTO threads(id,project_id,origin_project_id,title,provider,status,updated_at)
            SELECT 'receipt-'||i,'configured','local:/legacy','Other','codex','idle',0 FROM n;",
        )
        .unwrap();
        for (request, before) in requests.iter().zip(before) {
            steps(&s);
            let result = s.call(request).unwrap();
            let after = steps(&s);
            assert_eq!(result["items"].as_array().unwrap().len(), 1);
            println!(
                "RECONCILED_ORIGIN_WORK {}",
                json!({"request":request,"beforeSteps":before,"afterSteps":after,"duplicateReceipts":10000})
            );
            assert!(
                after < before * 3 + 2000,
                "{request}: work grew from {before} to {after}"
            );
        }
    }
    #[test]
    fn reconciled_history_keeps_body_index_and_filters_actual_project_ownership() {
        let mut s = store();
        s.call(&json!({"op":"write","projects":[{"id":"local:/legacy","title":"Legacy"},{"id":"configured-a","title":"First"},{"id":"configured-b","title":"Second"}],"threads":[{"id":"moved","projectId":"local:/legacy","title":"Saved chat","provider":"codex"},{"id":"remaining","projectId":"local:/legacy","title":"Other saved chat","provider":"claude"}],"messages":[{"threadId":"moved","id":"m","kind":"assistant","text":format!("{}sharedneedle", "padding ".repeat(128*1024))},{"threadId":"remaining","id":"m","kind":"assistant","text":"sharedneedle"}]})).unwrap();
        unsafe extern "C" fn count_body_writes(
            context: *mut std::ffi::c_void,
            _: i32,
            _: *const c_char,
            table: *const c_char,
            _: i64,
        ) {
            if unsafe { CStr::from_ptr(table) }
                .to_bytes()
                .starts_with(b"message_search_")
            {
                unsafe {
                    *(context as *mut usize) += 1;
                }
            }
        }
        let mut writes = 0usize;
        unsafe {
            rusqlite::ffi::sqlite3_update_hook(
                s.db.handle(),
                Some(count_body_writes),
                (&mut writes as *mut usize).cast(),
            );
        }
        let tx = s.db.transaction().unwrap();
        let changed = execution::reconcile_import_project(&tx, "moved", "configured-a");
        tx.commit().unwrap();
        unsafe {
            rusqlite::ffi::sqlite3_update_hook(s.db.handle(), None, std::ptr::null_mut());
        }
        assert!(changed.unwrap());
        assert_eq!(
            writes, 0,
            "Reconciliation must not write any message FTS shadow rows"
        );
        for (project, expected) in [("local:/legacy", "remaining"), ("configured-a", "moved")] {
            let page = s
                .call(&json!({"op":"searchThreads","projectId":project,"query":"sharedneedle"}))
                .unwrap();
            assert_eq!(page["items"].as_array().unwrap().len(), 1);
            assert_eq!(page["items"][0]["id"], expected);
        }
        assert_eq!(s.call(&json!({"op":"searchThreads","projectIds":["configured-a","local:/legacy"],"query":"sharedneedle"})).unwrap()["items"].as_array().unwrap().len(),2);
        s.call(&json!({"op":"write","messages":[{"threadId":"moved","id":"m","kind":"assistant","text":"replacementneedle"},{"threadId":"moved","id":"new","kind":"assistant","text":"newneedle"}]})).unwrap();
        assert_eq!(
            s.call(
                &json!({"op":"searchThreads","projectId":"configured-a","query":"sharedneedle"})
            )
            .unwrap()["items"],
            json!([])
        );
        for query in ["replacementneedle", "newneedle"] {
            assert_eq!(
                s.call(&json!({"op":"searchThreads","projectId":"configured-a","query":query}))
                    .unwrap()["items"][0]["id"],
                "moved"
            );
        }
        // Ordinary moves of a reconciled thread retain its partition and still change visible ownership.
        s.call(&json!({"op":"write","threads":[{"id":"moved","projectId":"configured-b","title":"Saved chat","provider":"codex"}]})).unwrap();
        assert_eq!(s.call(&json!({"op":"searchThreads","projectId":"configured-a","query":"replacementneedle"})).unwrap()["items"],json!([]));
        assert_eq!(s.call(&json!({"op":"searchThreads","projectId":"configured-b","query":"replacementneedle"})).unwrap()["items"][0]["id"],"moved");
        // Changing the effective partition, moving a message, and deleting it must maintain FTS integrity.
        s.db.execute(
            "UPDATE threads SET origin_project_id=NULL WHERE id='moved'",
            [],
        )
        .unwrap();
        s.db.execute(
            "UPDATE messages SET thread_id='t' WHERE thread_id='moved' AND item_id='new'",
            [],
        )
        .unwrap();
        assert_eq!(
            s.call(&json!({"op":"searchThreads","projectId":"p","query":"newneedle"}))
                .unwrap()["items"][0]["id"],
            "t"
        );
        assert_eq!(
            s.call(&json!({"op":"searchThreads","projectId":"configured-b","query":"newneedle"}))
                .unwrap()["items"],
            json!([])
        );
        s.db.execute("DELETE FROM messages WHERE thread_id='moved'", [])
            .unwrap();
        assert_eq!(
            s.call(&json!({"op":"searchThreads","query":"replacementneedle"}))
                .unwrap()["items"],
            json!([])
        );
        s.db.execute(
            "INSERT INTO message_search(message_search,rank) VALUES('integrity-check',1)",
            [],
        )
        .unwrap();
    }
    #[test]
    fn reconciled_history_upgrade_preserves_existing_fts_storage_without_rebuild() {
        let directory = Path::new(env!("CARGO_MANIFEST_DIR")).join("../.build");
        std::fs::create_dir_all(&directory).unwrap();
        let path = directory.join(format!(
            "origin-migration-{}-{}.db",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        let mut s = Store::open(&path).unwrap();
        s.call(&json!({"op":"write","projects":[{"id":"local:/legacy","title":"Saved"},{"id":"configured","title":"Configured"}],"threads":[{"id":"saved","projectId":"local:/legacy","title":"Saved chat","provider":"claude"}],"messages":[{"threadId":"saved","id":"m","kind":"assistant","text":"oldbodyneedle"}]})).unwrap();
        s.db.execute_batch("DROP INDEX thread_project_origin; DROP INDEX thread_origin_project;
            DROP TRIGGER project_origin_insert; DROP TRIGGER project_origin_update; DROP TRIGGER project_origin_delete;
            DROP TRIGGER message_search_insert; DROP TRIGGER message_search_update; DROP TRIGGER message_search_delete; DROP TRIGGER message_search_project_update;
            DROP VIEW message_search_content; ALTER TABLE threads DROP COLUMN origin_project_id;
            CREATE VIEW message_search_content AS SELECT m.seq,m.text,hex(t.project_id) AS project_key FROM messages m JOIN threads t ON t.id=m.thread_id;
            CREATE TRIGGER message_search_insert AFTER INSERT ON messages BEGIN INSERT INTO message_search(rowid,text,project_key) SELECT new.seq,new.text,hex(project_id) FROM threads WHERE id=new.thread_id; END;
            CREATE TRIGGER message_search_update AFTER UPDATE OF text,thread_id ON messages WHEN old.text IS NOT new.text OR old.thread_id != new.thread_id BEGIN
                INSERT INTO message_search(message_search,rowid,text,project_key) SELECT 'delete',old.seq,old.text,hex(project_id) FROM threads WHERE id=old.thread_id;
                INSERT INTO message_search(rowid,text,project_key) SELECT new.seq,new.text,hex(project_id) FROM threads WHERE id=new.thread_id; END;
            CREATE TRIGGER message_search_delete AFTER DELETE ON messages BEGIN INSERT INTO message_search(message_search,rowid,text,project_key) SELECT 'delete',old.seq,old.text,hex(project_id) FROM threads WHERE id=old.thread_id; END;
            CREATE TRIGGER message_search_project_update AFTER UPDATE OF project_id ON threads WHEN old.project_id != new.project_id BEGIN
                INSERT INTO message_search(message_search,rowid,text,project_key) SELECT 'delete',seq,text,hex(old.project_id) FROM messages WHERE thread_id=old.id;
                INSERT INTO message_search(rowid,text,project_key) SELECT seq,text,hex(new.project_id) FROM messages WHERE thread_id=new.id; END;").unwrap();
        let storage =
            s.db.prepare("SELECT id,block FROM message_search_data ORDER BY id")
                .unwrap()
                .query_map([], |r| Ok((r.get::<_, i64>(0)?, r.get::<_, Vec<u8>>(1)?)))
                .unwrap()
                .collect::<rusqlite::Result<Vec<_>>>()
                .unwrap();
        drop(s);
        let mut s = Store::open(&path).unwrap();
        assert_eq!(
            s.db.total_changes(),
            0,
            "Opening the old schema must not rewrite messages or FTS data"
        );
        let upgraded =
            s.db.prepare("SELECT id,block FROM message_search_data ORDER BY id")
                .unwrap()
                .query_map([], |r| Ok((r.get::<_, i64>(0)?, r.get::<_, Vec<u8>>(1)?)))
                .unwrap()
                .collect::<rusqlite::Result<Vec<_>>>()
                .unwrap();
        assert_eq!(upgraded, storage);
        let tx = s.db.transaction().unwrap();
        assert!(execution::reconcile_import_project(&tx, "saved", "configured").unwrap());
        tx.commit().unwrap();
        assert_eq!(
            s.call(&json!({"op":"searchThreads","projectId":"configured","query":"oldbodyneedle"}))
                .unwrap()["items"][0]["id"],
            "saved"
        );
        s.call(&json!({"op":"write","messages":[{"threadId":"saved","id":"m","kind":"assistant","text":"updatedbodyneedle"}]})).unwrap();
        s.db.execute(
            "INSERT INTO message_search(message_search,rank) VALUES('integrity-check',1)",
            [],
        )
        .unwrap();
        drop(s);
        std::fs::remove_file(path).unwrap();
    }
    #[test]
    fn reconciled_history_canonicalizes_partial_stale_selections_and_catalog_revisions() {
        let directory = Path::new(env!("CARGO_MANIFEST_DIR")).join("../.build");
        std::fs::create_dir_all(&directory).unwrap();
        let path = directory.join(format!(
            "origin-selection-{}-{}.db",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        let mut s = Store::open(&path).unwrap();
        s.call(&json!({"op":"write","projects":[{"id":"local:/legacy","title":"Legacy custom name","iconPath":"custom.svg"},{"id":"configured-a","title":"Configured A"},{"id":"configured-b","title":"Configured B","iconPath":"keep.svg"}],"threads":[{"id":"first","projectId":"local:/legacy","title":"First","provider":"codex"},{"id":"second","projectId":"local:/legacy","title":"Second","provider":"claude"}],"projectSelection":["local:/legacy"]})).unwrap();
        let revision = s.project_revision().unwrap();
        let tx = s.db.transaction().unwrap();
        assert!(execution::reconcile_import_project(&tx, "first", "configured-a").unwrap());
        assert!(!execution::reconcile_import_project(&tx, "first", "configured-b").unwrap());
        tx.commit().unwrap();
        let partial = s.call(&json!({"op":"resolveProjectSelection","projectIds":["local:/legacy","configured-a","local:/legacy"]})).unwrap();
        assert!(partial["revision"].as_i64().unwrap() > revision);
        assert_eq!(
            partial["items"]
                .as_array()
                .unwrap()
                .iter()
                .map(|item| item["id"].as_str().unwrap())
                .collect::<Vec<_>>(),
            ["configured-a", "local:/legacy"]
        );
        assert_eq!(partial["items"][0]["iconPath"], "custom.svg");
        assert_eq!(
            s.call(&json!({"op":"projectSelection"})).unwrap()["items"],
            partial["items"]
        );
        s.call(&json!({"op":"write","projectSelection":["local:/legacy"]}))
            .unwrap();
        assert_eq!(
            s.db.query_row("SELECT count(*) FROM project_selection", [], |r| r
                .get::<_, i64>(0))
                .unwrap(),
            2
        );
        assert_eq!(
            s.call(&json!({"op":"projects"})).unwrap()["items"]
                .as_array()
                .unwrap()
                .len(),
            3
        );
        let before_last = s.project_revision().unwrap();
        let tx = s.db.transaction().unwrap();
        assert!(execution::reconcile_import_project(&tx, "second", "configured-b").unwrap());
        tx.commit().unwrap();
        let resolved = s
            .call(&json!({"op":"resolveProjectSelection","projectIds":["local:/legacy"]}))
            .unwrap();
        assert_eq!(
            resolved["items"]
                .as_array()
                .unwrap()
                .iter()
                .map(|item| item["id"].as_str().unwrap())
                .collect::<Vec<_>>(),
            ["configured-a", "configured-b"]
        );
        assert_eq!(resolved["items"][1]["iconPath"], "keep.svg");
        let catalog = s.call(&json!({"op":"projects"})).unwrap();
        assert_eq!(catalog["items"], resolved["items"]);
        assert_eq!(
            s.call(&json!({"op":"projects","projectIds":["local:/legacy"]}))
                .unwrap()["items"],
            json!([])
        );
        let changes = s
            .call(&json!({"op":"projectChanges","afterRevision":before_last}))
            .unwrap();
        let changes = changes["items"].as_array().unwrap();
        assert_eq!(changes.len(), 2);
        assert!(
            changes
                .iter()
                .any(|item| item["project"]["id"] == "local:/legacy" && item["matches"] == false)
        );
        assert!(
            changes
                .iter()
                .any(|item| item["project"]["id"] == "configured-b" && item["matches"] == true)
        );
        let legacy = s
            .call(&json!({"op":"project","id":"local:/legacy"}))
            .unwrap();
        assert_eq!(legacy["project"]["title"], "Legacy custom name");
        assert_eq!(legacy["project"]["iconPath"], "custom.svg");
        s.call(&json!({"op":"write","projectSelection":["local:/legacy"]}))
            .unwrap();
        assert_eq!(
            s.call(&json!({"op":"projectSelection"})).unwrap()["items"],
            resolved["items"]
        );
        drop(s);
        let mut s = Store::open(&path).unwrap();
        assert_eq!(
            s.call(&json!({"op":"projectSelection"})).unwrap()["items"],
            resolved["items"]
        );
        s.call(&json!({"op":"write","projectSelection":[]}))
            .unwrap();
        assert_eq!(
            s.call(&json!({"op":"projectSelection"})).unwrap()["items"],
            json!([])
        );
        let resolved_again = s
            .call(&json!({"op":"resolveProjectSelection","projectIds":["local:/legacy"]}))
            .unwrap();
        assert_eq!(resolved_again["items"], resolved["items"]);
        assert_eq!(
            s.call(&json!({"op":"projectSelection"})).unwrap()["items"],
            json!([]),
            "Resolving an in-memory scope must not overwrite saved All"
        );
        assert_eq!(
            s.call(&json!({"op":"resolveProjectSelection","projectIds":[]}))
                .unwrap()["items"],
            json!([])
        );
        drop(s);
        std::fs::remove_file(path).unwrap();
    }
    #[test]
    fn project_selection_persists_all_ids_and_all_clears_after_reopen() {
        let directory = Path::new(env!("CARGO_MANIFEST_DIR")).join("../.build");
        std::fs::create_dir_all(&directory).unwrap();
        let path = directory.join(format!(
            "selection-{}-{}.db",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        let ids = (0..250)
            .map(|i| format!("offline-{i:03}"))
            .collect::<Vec<_>>();
        {
            let mut s = Store::open(&path).unwrap();
            assert_eq!(
                s.call(&json!({"op":"projectSelection"})).unwrap(),
                json!({"items":[]})
            );
            s.call(&json!({"op":"write","projectSelection":ids}))
                .unwrap();
        }
        {
            let mut s = Store::open(&path).unwrap();
            let selected = s.call(&json!({"op":"projectSelection"})).unwrap();
            assert_eq!(
                selected["items"]
                    .as_array()
                    .unwrap()
                    .iter()
                    .map(|item| item["id"].as_str().unwrap())
                    .collect::<Vec<_>>(),
                ids
            );
            s.call(&json!({"op":"write","projectSelection":[]}))
                .unwrap();
        }
        {
            let mut s = Store::open(&path).unwrap();
            assert_eq!(
                s.call(&json!({"op":"projectSelection"})).unwrap(),
                json!({"items":[]})
            );
        }
        std::fs::remove_file(path).unwrap();
    }
    #[test]
    fn project_selection_is_atomic_and_never_changes_catalog_or_history() {
        let mut s = store();
        let catalog = s.call(&json!({"op":"projects"})).unwrap();
        let thread = s.call(&json!({"op":"thread","id":"t"})).unwrap();
        let stats = s.call(&json!({"op":"stats"})).unwrap();
        s.call(&json!({"op":"write","projectSelection":["p","offline"]}))
            .unwrap();
        let selection = s.call(&json!({"op":"projectSelection"})).unwrap();
        s.call(&json!({"op":"write"})).unwrap();
        assert_eq!(
            s.call(&json!({"op":"projectSelection"})).unwrap(),
            selection
        );
        for invalid in [
            Value::Null,
            json!("p"),
            json!({}),
            json!(false),
            json!([""]),
            json!(["partial", false]),
            json!(["partial", null]),
            json!(["partial", 42]),
        ] {
            assert!(s.call(&json!({"op":"write","projectSelection":invalid,"projects":[{"id":"bad","title":"Bad"}]})).is_err());
            assert_eq!(
                s.call(&json!({"op":"projectSelection"})).unwrap(),
                selection
            );
        }
        assert!(s.call(&json!({"op":"write","projectSelection":["replacement"],"projects":[{"id":"bad","title":"Bad"}],"threads":[{"id":"bad","projectId":"bad","title":"Bad","provider":"unsupported"}]})).is_err());
        assert_eq!(
            s.call(&json!({"op":"projectSelection"})).unwrap(),
            selection
        );
        assert_eq!(s.call(&json!({"op":"projects"})).unwrap(), catalog);
        assert_eq!(s.call(&json!({"op":"thread","id":"t"})).unwrap(), thread);
        assert_eq!(s.call(&json!({"op":"stats"})).unwrap(), stats);
        s.call(&json!({"op":"write","projectSelection":[]}))
            .unwrap();
        assert_eq!(s.call(&json!({"op":"projects"})).unwrap(), catalog);
        assert_eq!(s.call(&json!({"op":"thread","id":"t"})).unwrap(), thread);
    }
    #[test]
    fn project_selection_retains_exact_missing_owners_and_reads_fresh_metadata() {
        let mut s = store();
        let ids = ["scope/A-b", "scope/A/b", "scope/a-b", "日本/🔧", "!!!"];
        let mut selected = ids.to_vec();
        selected.extend(ids);
        s.call(&json!({"op":"write","projectSelection":selected}))
            .unwrap();
        let missing = s.call(&json!({"op":"projectSelection"})).unwrap();
        assert_eq!(missing["items"].as_array().unwrap().len(), ids.len());
        for id in ids {
            assert!(
                missing["items"].as_array().unwrap().contains(
                    &json!({"id":id,"title":id,"path":"","environment":"","iconPath":null})
                )
            );
        }
        for local in [false, true] {
            s.call(&json!({"op":"executionTargets","items":[{"id":ids[0],"host":if local {"local"} else {"remote-alias"},"node_id":"owner-node","cwd":"/srv/repo","repository":"owner/repo","title":if local {"ALPHA"} else {"Alpha"},"local":local,"icon":"assets/brand.svg"}]})).unwrap();
            s.call(&json!({"op":"write","projects":[{"id":ids[0],"title":if local {"ALPHA"} else {"Alpha"},"environment":"Studio","iconPath":"/Users/viewer/brand.png"},{"id":ids[1],"title":"alpha"}]})).unwrap();
            let selection = s.call(&json!({"op":"projectSelection"})).unwrap();
            assert_eq!(selection["items"].as_array().unwrap().len(), ids.len());
            assert_eq!(
                selection["items"]
                    .as_array()
                    .unwrap()
                    .iter()
                    .map(|item| item["id"].as_str().unwrap())
                    .collect::<Vec<_>>(),
                ["!!!", ids[0], ids[1], ids[2], ids[3]]
            );
            let owner = &selection["items"][1];
            assert_eq!(owner["title"], if local { "ALPHA" } else { "Alpha" });
            assert_eq!(owner["path"], "/srv/repo");
            assert_eq!(owner["environment"], "Studio");
            assert_eq!(owner["iconPath"], "/Users/viewer/brand.png");
            assert_eq!(owner["localFilesAvailable"], local);
            assert_eq!(
                owner["iconSource"],
                json!({"nodeId":"owner-node","repository":"owner/repo","cwd":"/srv/repo","icon":"assets/brand.svg"})
            );
        }
        // An absent cached project must not erase the user's selection.
        s.db.execute("DELETE FROM projects WHERE id=?1", [ids[1]])
            .unwrap();
        let selection = s.call(&json!({"op":"projectSelection"})).unwrap();
        assert!(selection["items"].as_array().unwrap().contains(
            &json!({"id":ids[1],"title":ids[1],"path":"","environment":"","iconPath":null})
        ));
    }
    #[test]
    fn project_selection_reads_only_selected_projects() {
        let mut s = store();
        s.call(&json!({"op":"write","projectSelection":["p","offline"]}))
            .unwrap();
        steps(&s);
        let expected = s.call(&json!({"op":"projectSelection"})).unwrap();
        let before = steps(&s);
        s.call(&json!({"op":"write","projects":(0..10000).map(|i|json!({"id":format!("unrelated-{i}"),"title":"Unrelated"})).collect::<Vec<_>>()})).unwrap();
        steps(&s);
        assert_eq!(s.call(&json!({"op":"projectSelection"})).unwrap(), expected);
        let after = steps(&s);
        println!(
            "PROJECT_SELECTION_WORK {}",
            json!({"beforeSteps":before,"afterSteps":after,"unrelatedProjectsAdded":10000})
        );
        assert!(
            after < before + 100,
            "Selection work grew from {before} to {after}"
        );
    }
    #[test]
    fn multi_project_scopes_validate_and_preserve_unfiltered_and_singular_queries() {
        let mut s = store();
        for op in ["projects", "searchThreads"] {
            let unfiltered = s.call(&json!({"op":op})).unwrap();
            for scope in [Value::Null, json!([])] {
                assert_eq!(
                    s.call(&json!({"op":op,"projectIds":scope})).unwrap(),
                    unfiltered
                );
            }
            assert_eq!(
                s.call(&json!({"op":op,"projectIds":["p","p"]})).unwrap(),
                unfiltered
            );
            assert_eq!(
                s.call(&json!({"op":op,"projectIds":["missing"]})).unwrap()["items"],
                json!([])
            );
            for scope in [
                json!("p"),
                json!(false),
                json!(1),
                json!({}),
                json!([""]),
                json!([null]),
                json!(["p", 42]),
                json!([["p"]]),
            ] {
                assert!(
                    s.call(&json!({"op":op,"projectIds":scope})).is_err(),
                    "{op}: {scope}"
                );
            }
            for scope in [json!([]), json!(["p"])] {
                assert!(
                    s.call(&json!({"op":op,"projectId":"p","projectIds":scope}))
                        .is_err()
                );
            }
            assert_eq!(
                s.call(&json!({"op":op,"projectId":null,"projectIds":["p"]}))
                    .unwrap(),
                unfiltered
            );
        }
        for query in ["", "Long", "rust"] {
            let singular = s
                .call(&json!({"op":"searchThreads","projectId":"p","query":query}))
                .unwrap();
            assert_eq!(
                s.call(
                    &json!({"op":"searchThreads","projectId":"p","projectIds":null,"query":query})
                )
                .unwrap(),
                singular
            );
            assert_eq!(
                s.call(&json!({"op":"searchThreads","projectIds":["p"],"query":query}))
                    .unwrap(),
                singular
            );
        }
    }
    #[test]
    fn multi_project_scopes_page_exact_ids_and_preserve_owner_metadata() {
        let mut s = store();
        let ids = ["scope/A-b", "scope/A/b", "scope/a-b", "!!!", "日本/🔧"];
        s.call(&json!({"op":"executionTargets","items":ids.iter().enumerate().map(|(i,id)|json!({"id":id,"host":if i==0 {"local"} else {"remote-alias"},"node_id":format!("node-{i}"),"cwd":"/srv/café","repository":"owner/repo","title":if i%2==0 {"Workspace"} else {"workspace"},"local":i==0,"icon":"assets/brand.svg"})).collect::<Vec<_>>()})).unwrap();
        s.call(&json!({"op":"write","threads":ids.iter().enumerate().map(|(i,id)|json!({"id":format!("thread-{i}"),"projectId":id,"title":"Needle title","provider":"codex","updatedAt":7,"parentId":if i==4 {Some("t")} else {None}})).collect::<Vec<_>>(),"messages":(0..5).flat_map(|i|(0..2).map(move |j|json!({"threadId":format!("thread-{i}"),"id":format!("m{j}"),"kind":"assistant","text":format!("{}needle messageonly", "padding ".repeat(if i==4 {2048} else {1}))}))).collect::<Vec<_>>() })).unwrap();
        let selected = [ids[0], ids[3], ids[4], ids[0]];
        for query in ["", "needle", "messageonly", "workspace", "cafe"] {
            let mut request =
                json!({"op":"searchThreads","query":query,"projectIds":selected,"limit":2});
            let mut found = Vec::new();
            for count in [2, 1] {
                let page = s.call(&request).unwrap();
                let items = page["items"].as_array().unwrap();
                assert_eq!(items.len(), count, "{query}: {page}");
                assert_eq!(page["hasMore"], count == 2);
                for item in items {
                    let i = ids.iter().position(|id| item["projectId"] == *id).unwrap();
                    assert_eq!(item["localFilesAvailable"], i == 0);
                    assert_eq!(
                        item["iconSource"],
                        json!({"nodeId":format!("node-{i}"),"repository":"owner/repo","cwd":"/srv/café","icon":"assets/brand.svg"})
                    );
                    found.push(item["id"].as_str().unwrap().to_owned());
                }
                let last = items.last().unwrap();
                request["afterTime"] = last["updatedAt"].clone();
                request["afterId"] = last["id"].clone();
            }
            assert_eq!(found, ["thread-0", "thread-3", "thread-4"]);
        }
        let mut request = json!({"op":"projects","query":"CAFÉ","projectIds":selected,"limit":1});
        let mut found = Vec::new();
        for _ in 0..3 {
            let page = s.call(&request).unwrap();
            let item = &page["items"][0];
            assert!(item["iconSource"].is_object());
            found.push(item["id"].as_str().unwrap().to_owned());
            request["afterTitle"] = item["title"].clone();
            request["afterId"] = item["id"].clone();
        }
        assert_eq!(found, ["!!!", "scope/A-b", "日本/🔧"]);
        let roots = s.call(&json!({"op":"projects","projectIds":selected,"query":"CAFÉ","threadQuery":"Needle"})).unwrap();
        assert_eq!(
            roots["items"]
                .as_array()
                .unwrap()
                .iter()
                .map(|item| item["id"].as_str().unwrap())
                .collect::<Vec<_>>(),
            ["!!!", "scope/A-b"]
        );
        assert_eq!(
            s.call(&json!({"op":"projects","projectIds":selected,"threadQuery":"messageonly"}))
                .unwrap()["items"],
            json!([])
        );
        assert_eq!(
            s.call(&json!({"op":"projects","projectIds":selected,"query":"unmatched"}))
                .unwrap()["items"],
            json!([])
        );
    }
    #[test]
    fn multi_project_scopes_accept_thousands_of_ids_without_sql_expression_limits() {
        let mut s = store();
        let ids = (0..1500)
            .map(|i| format!("scope-{i:04}"))
            .collect::<Vec<_>>();
        s.call(&json!({"op":"write","projects":ids.iter().map(|id|json!({"id":id,"title":"Workspace"})).collect::<Vec<_>>(),"threads":ids.iter().map(|id|json!({"id":id,"projectId":id,"title":"Needle","provider":"codex","updatedAt":7})).collect::<Vec<_>>() })).unwrap();
        for (op, query) in [
            ("projects", ""),
            ("searchThreads", ""),
            ("searchThreads", "needle"),
            ("searchThreads", "workspace"),
        ] {
            let mut request = json!({"op":op,"query":query,"projectIds":ids,"limit":200});
            let mut found = Vec::new();
            loop {
                let page = s.call(&request).unwrap();
                let items = page["items"].as_array().unwrap();
                found.extend(
                    items
                        .iter()
                        .map(|item| item["id"].as_str().unwrap().to_owned()),
                );
                if page["hasMore"] == false {
                    break;
                }
                let last = items.last().unwrap();
                request["afterTitle"] = last["title"].clone();
                request["afterTime"] = last["updatedAt"].clone();
                request["afterId"] = last["id"].clone();
            }
            assert_eq!(found, ids, "{op}: {query}");
        }
    }
    #[test]
    fn multi_project_scopes_work_is_bounded_by_selected_projects() {
        let mut s = store();
        s.call(&json!({"op":"write","projects":[{"id":"selected-a","title":"Workspace"},{"id":"selected-b","title":"Workspace"}],"threads":(0..6).map(|i|json!({"id":format!("inside-{i}"),"projectId":if i%2==0 {"selected-a"} else {"selected-b"},"title":"Needle","provider":"codex"})).collect::<Vec<_>>(),"messages":(0..6).map(|i|json!({"threadId":format!("inside-{i}"),"id":"m","kind":"assistant","text":"messageonly"})).collect::<Vec<_>>() })).unwrap();
        let mut requests = vec![
            json!({"op":"projects"}),
            json!({"op":"projects","threadQuery":"needle"}),
        ];
        requests.extend(
            ["", "needle", "workspace", "messageonly"]
                .map(|query| json!({"op":"searchThreads","query":query})),
        );
        for request in &mut requests {
            request["projectIds"] = json!(["selected-a", "selected-b"]);
        }
        let before = requests
            .iter()
            .map(|request| {
                steps(&s);
                s.call(request).unwrap();
                steps(&s)
            })
            .collect::<Vec<_>>();
        for batch in 0..10 {
            s.call(&json!({"op":"write","projects":(0..1000).map(|i|json!({"id":format!("outside-{}",batch*1000+i),"title":"Workspace"})).collect::<Vec<_>>(),"threads":(0..1000).map(|i|json!({"id":format!("outside-{}",batch*1000+i),"projectId":format!("outside-{}",batch*1000+i),"title":"Needle","provider":"codex"})).collect::<Vec<_>>(),"messages":(0..1000).map(|i|json!({"threadId":format!("outside-{}",batch*1000+i),"id":"m","kind":"assistant","text":"messageonly"})).collect::<Vec<_>>() })).unwrap();
        }
        for (request, before) in requests.iter().zip(before) {
            steps(&s);
            let result = s.call(request).unwrap();
            let after = steps(&s);
            assert_eq!(
                result["items"].as_array().unwrap().len(),
                if request["op"] == "projects" { 2 } else { 6 }
            );
            println!(
                "MULTI_PROJECT_WORK {}",
                json!({"request":request,"beforeSteps":before,"afterSteps":after,"unrelatedProjectsAdded":10000})
            );
            assert!(
                after < before * 3 + 2000,
                "{request}: work grew from {before} to {after}"
            );
        }
    }
    #[test]
    fn command_search_source_classification_is_once_per_returned_project_and_seeks_its_row() {
        let mut s = Store::open(Path::new(":memory:")).unwrap();
        s.call(&json!({"op":"write","projects":[{"id":"selected","title":"Workspace selected"}],
            "threads":(0..200).map(|i|json!({"id":format!("t-{i:03}"),"projectId":"selected","title":"Conversation","provider":"codex"})).collect::<Vec<_>>()
        })).unwrap();
        let mut before = 0;
        for populated in [false, true] {
            if populated {
                s.call(&json!({"op":"write","projects":(0..10000).map(|i|json!({"id":format!("unrelated-{i}"),"title":"Workspace unrelated"})).collect::<Vec<_>>() })).unwrap();
            }
            steps(&s);
            let page=s.call(&json!({"op":"searchThreads","query":"Workspace","projectId":"selected","limit":200})).unwrap();
            let work = steps(&s);
            assert_eq!(page["items"].as_array().unwrap().len(), 200);
            assert!(
                page["items"]
                    .as_array()
                    .unwrap()
                    .iter()
                    .all(|item| item["matchSource"] == "project")
            );
            if populated {
                println!(
                    "SEARCH_SOURCE_POINT_WORK {}",
                    json!({"beforeSteps":before,"afterSteps":work,"unrelatedMatchingProjects":10000})
                );
                assert!(
                    work < before * 3 + 2000,
                    "Project classification scanned unrelated matches: {before} -> {work}"
                );
            } else {
                before = work;
            }
            let mut found = false;
            unsafe {
                let mut statement =
                    rusqlite::ffi::sqlite3_next_stmt(s.db.handle(), std::ptr::null_mut());
                while !statement.is_null() {
                    let sql = rusqlite::ffi::sqlite3_sql(statement);
                    if !sql.is_null()
                        && CStr::from_ptr(sql)
                            .to_string_lossy()
                            .starts_with("SELECT EXISTS(SELECT 1 FROM project_search WHERE rowid=")
                    {
                        assert_eq!(
                            rusqlite::ffi::sqlite3_stmt_status(
                                statement,
                                rusqlite::ffi::SQLITE_STMTSTATUS_RUN,
                                1
                            ),
                            1,
                            "Two hundred rows sharing a project need one source classification"
                        );
                        found = true;
                    }
                    statement = rusqlite::ffi::sqlite3_next_stmt(s.db.handle(), statement);
                }
            }
            assert!(found);
        }
    }
    #[test]
    fn scoped_search_work_does_not_grow_with_unrelated_matches() {
        let mut s = store();
        s.call(&json!({"op":"write","projects":[{"id":"scope/A-b","title":"Workspace chosen"},{"id":"scope/A/b","title":"Workspace unrelated"}],
            "threads":(0..5).map(|i|json!({"id":format!("inside-{i}"),"projectId":"scope/A-b","title":"Needle chat","provider":"codex"})).collect::<Vec<_>>(),
            "messages":(0..5).map(|i|json!({"threadId":format!("inside-{i}"),"id":"m","kind":"assistant","text":"messageonly"})).collect::<Vec<_>>()
        })).unwrap();
        let queries = ["needle", "workspace", "messageonly"];
        let before = queries.map(|query| {
            steps(&s);
            let result = s
                .call(&json!({"op":"searchThreads","query":query,"projectId":"scope/A-b"}))
                .unwrap();
            assert_eq!(result["items"].as_array().unwrap().len(), 5);
            steps(&s)
        });
        for batch in 0..20 {
            s.call(&json!({"op":"write",
                "threads":(0..1000).map(|i|json!({"id":format!("outside-{}",batch*1000+i),"projectId":"scope/A/b","title":"Needle chat","provider":"codex"})).collect::<Vec<_>>(),
                "messages":(0..1000).map(|i|json!({"threadId":format!("outside-{}",batch*1000+i),"id":"m","kind":"assistant","text":"messageonly"})).collect::<Vec<_>>()
            })).unwrap();
        }
        for (query, before) in queries.into_iter().zip(before) {
            steps(&s);
            let started = std::time::Instant::now();
            let result = s
                .call(&json!({"op":"searchThreads","query":query,"projectId":"scope/A-b"}))
                .unwrap();
            let after = steps(&s);
            assert_eq!(result["items"].as_array().unwrap().len(), 5);
            assert_eq!(result["hasMore"], false);
            println!(
                "SCOPED_SEARCH_WORK {}",
                json!({"query":query,"beforeSteps":before,"afterSteps":after,"unrelatedChatsAdded":20000,"elapsedMicros":started.elapsed().as_micros()})
            );
            assert!(
                after < before * 3 + 2000,
                "Scoped {query} search grew from {before} to {after} VM steps after adding unrelated chats"
            );
        }
    }
    #[test]
    fn subagent_search_work_does_not_grow_with_unrelated_matches() {
        let mut s = store();
        s.call(&json!({"op":"write","threads":(0..5).map(|i|json!({"id":format!("inside-{i}"),"projectId":"p","parentId":"small","title":"Worker needle","provider":"codex"})).collect::<Vec<_>>()})).unwrap();
        for batch in 0..12 {
            s.call(&json!({"op":"write","threads":(0..1000).map(|i|json!({"id":format!("large-{}",batch*1000+i),"projectId":"p","parentId":"large","title":format!("Worker {:05}",batch*1000+i),"provider":"claude"})).collect::<Vec<_>>()})).unwrap();
        }
        let request = json!({"op":"subagents","parentId":"small","query":"Worker"});
        steps(&s);
        let expected = s.call(&request).unwrap();
        let before = steps(&s);
        assert_eq!(expected["items"].as_array().unwrap().len(), 5);
        assert_eq!(expected["hasMore"], false);
        for batch in 0..20 {
            s.call(&json!({"op":"write","threads":(0..1000).map(|i|json!({"id":format!("outside-{}",batch*1000+i),"projectId":"p","parentId":"unrelated","title":"Worker needle","provider":"codex"})).collect::<Vec<_>>()})).unwrap();
        }
        steps(&s);
        assert_eq!(s.call(&request).unwrap(), expected);
        let after = steps(&s);
        println!(
            "SUBAGENT_SCOPED_WORK {}",
            json!({"beforeSteps":before,"afterSteps":after,"unrelatedChatsAdded":20000})
        );
        for (query, count) in [("Worker", 80), ("Worker 00007", 1), ("missing", 0)] {
            let mut samples = Vec::new();
            for _ in 0..30 {
                let start = std::time::Instant::now();
                let result = s
                    .call(&json!({"op":"subagents","parentId":"large","query":query}))
                    .unwrap();
                samples.push(start.elapsed().as_micros());
                assert_eq!(result["items"].as_array().unwrap().len(), count);
            }
            samples.sort_unstable();
            println!(
                "SUBAGENT_LARGE_SEARCH {}",
                json!({"query":query,"children":12000,"p95Micros":samples[28]})
            );
        }
        assert!(
            after < before + 2000,
            "Subagent search grew from {before} to {after} VM steps after adding unrelated chats"
        );
        assert!(
            before < 2000,
            "Small subagent group searched unrelated titles: {before} VM steps"
        );
    }
    #[test]
    fn command_search_scopes_before_paging_titles_and_full_message_matches() {
        let mut s = store();
        s.call(&json!({"op":"write","projects":[{"id":"scope/A-b","title":"Target workspace","iconPath":"branding/project.svg"},{"id":"scope/A/b","title":"Other workspace"}],
            "threads":(0..120).map(|i|json!({"id":format!("outside-{i:03}"),"projectId":"scope/A/b","title":"Needle title","provider":"codex","updatedAt":100+i})).chain((0..5).map(|i|json!({"id":format!("inside-{i:03}"),"projectId":"scope/A-b","title":if i==0 {"Needle title"} else {"Saved chat"},"provider":"claude","updatedAt":7,"parentId":if i==4 {Some("t")} else {None}}))).collect::<Vec<_>>(),
            "messages":(0..5).flat_map(|i|(0..2).map(move |j|json!({"threadId":format!("inside-{i:03}"),"id":format!("m{j}"),"kind":"assistant","text":format!("{}needle", "padding ".repeat(if i==1 {2048} else {1}))}))).collect::<Vec<_>>()
        })).unwrap();
        for query in ["", "needle"] {
            let unscoped = s
                .call(&json!({"op":"searchThreads","query":query}))
                .unwrap();
            assert_eq!(unscoped["items"].as_array().unwrap().len(), 80);
            assert!(
                unscoped["items"]
                    .as_array()
                    .unwrap()
                    .iter()
                    .all(|t| t["projectId"] == "scope/A/b")
            );
            let mut request =
                json!({"op":"searchThreads","query":query,"projectId":"scope/A-b","limit":2});
            let mut found = Vec::new();
            for count in [2, 2, 1] {
                let page = s.call(&request).unwrap();
                let items = page["items"].as_array().unwrap();
                assert_eq!(items.len(), count);
                assert_eq!(page["hasMore"], count == 2);
                assert!(items.iter().all(|t| t["projectId"] == "scope/A-b"));
                assert!(
                    items
                        .iter()
                        .all(|t| t["iconPath"] == "branding/project.svg")
                );
                found.extend(items.iter().map(|t| t["id"].as_str().unwrap().to_owned()));
                let last = items.last().unwrap();
                request["afterTime"] = last["updatedAt"].clone();
                request["afterId"] = last["id"].clone();
            }
            assert_eq!(
                found,
                (0..5).map(|i| format!("inside-{i:03}")).collect::<Vec<_>>()
            );
            let missing = s
                .call(&json!({"op":"searchThreads","query":query,"projectId":"unknown"}))
                .unwrap();
            assert_eq!(missing["items"], json!([]));
            assert_eq!(missing["hasMore"], false);
            assert_eq!(
                s.call(&json!({"op":"searchThreads","query":query,"projectId":null}))
                    .unwrap(),
                unscoped
            );
        }
        assert!(
            s.call(&json!({"op":"searchThreads","query":"needle","projectId":false}))
                .is_err()
        );
        assert!(
            s.call(&json!({"op":"searchThreads","query":"needle","projectId":""}))
                .is_err()
        );
    }
    #[test]
    fn message_search_follows_project_moves_and_message_changes() {
        let mut s = store();
        s.call(&json!({"op":"write","projects":[{"id":"A-b","title":"First"},{"id":"A/b","title":"Second"}],
            "threads":[{"id":"moved","projectId":"A-b","title":"Chat","provider":"codex"}],
            "messages":[{"threadId":"moved","id":"m","kind":"assistant","text":"originneedle"}]
        })).unwrap();
        let original = s
            .call(&json!({"op":"messages","threadId":"moved"}))
            .unwrap();
        assert_eq!(
            s.call(&json!({"op":"searchThreads","query":"originneedle","projectId":"A-b"}))
                .unwrap()["items"][0]["id"],
            "moved"
        );
        // Internal scope tokens never become user-visible text matches.
        for scope in [Value::Null, json!("A-b")] {
            assert_eq!(
                s.call(&json!({"op":"searchThreads","query":"412D62","projectId":scope}))
                    .unwrap()["items"],
                json!([])
            );
        }
        s.call(&json!({"op":"write","threads":[{"id":"moved","projectId":"A/b","title":"Chat","provider":"codex"}]})).unwrap();
        assert_eq!(
            s.call(&json!({"op":"messages","threadId":"moved"}))
                .unwrap(),
            original
        );
        assert_eq!(
            s.call(&json!({"op":"searchThreads","query":"originneedle","projectId":"A-b"}))
                .unwrap()["items"],
            json!([])
        );
        assert_eq!(
            s.call(&json!({"op":"searchThreads","query":"originneedle","projectId":"A/b"}))
                .unwrap()["items"][0]["id"],
            "moved"
        );
        s.call(&json!({"op":"write","messages":[{"threadId":"moved","id":"m","kind":"assistant","text":"replacementneedle"}]})).unwrap();
        assert_eq!(
            s.call(&json!({"op":"searchThreads","query":"originneedle"}))
                .unwrap()["items"],
            json!([])
        );
        assert_eq!(
            s.call(&json!({"op":"searchThreads","query":"replacementneedle","projectId":"A/b"}))
                .unwrap()["items"][0]["id"],
            "moved"
        );
        s.db.execute(
            "UPDATE messages SET thread_id='t' WHERE thread_id='moved'",
            [],
        )
        .unwrap();
        assert_eq!(
            s.call(&json!({"op":"searchThreads","query":"replacementneedle","projectId":"A/b"}))
                .unwrap()["items"],
            json!([])
        );
        assert_eq!(
            s.call(&json!({"op":"searchThreads","query":"replacementneedle","projectId":"p"}))
                .unwrap()["items"][0]["id"],
            "t"
        );
        s.db.execute_batch("INSERT INTO message_search(message_search,rank) VALUES('integrity-check',1); DELETE FROM messages WHERE thread_id='t';").unwrap();
        assert_eq!(
            s.call(&json!({"op":"searchThreads","query":"replacementneedle"}))
                .unwrap()["items"],
            json!([])
        );
    }
    #[test]
    fn pages_are_bounded_and_upserts_preserve_sequence() {
        let mut s = store();
        for batch in 0..12 {
            s.call(&json!({"op":"write","messages":(0..1000).map(|i|json!({"threadId":"t","id":format!("m{}",batch*1000+i),"kind":"assistant","text":"hello"})).collect::<Vec<_>>()})).unwrap();
        }
        let page = s
            .call(&json!({"op":"messages","threadId":"t","limit":999999}))
            .unwrap();
        assert_eq!(page["items"].as_array().unwrap().len(), 200);
        assert_eq!(page["items"][199]["id"], "m11999");
        assert_eq!(page["hasOlder"], true);
        let seq = page["items"][199]["sequence"].clone();
        s.call(&json!({"op":"write","messages":[{"threadId":"t","id":"m11999","kind":"assistant","text":"updated"}]})).unwrap();
        let latest = s
            .call(&json!({"op":"messages","threadId":"t","limit":1}))
            .unwrap();
        assert_eq!(latest["items"][0]["sequence"], seq);
        assert_eq!(latest["items"][0]["text"], "updated");
        let earlier=s.call(&json!({"op":"messages","threadId":"t","before":page["items"][0]["sequence"],"limit":80})).unwrap();
        assert_eq!(earlier["items"][79]["id"], "m11799");
        assert_eq!(earlier["hasNewer"], true);
    }
    #[test]
    fn refresh_returns_only_changed_text_and_preserves_page_membership() {
        let mut s = store();
        s.call(&json!({"op":"write","messages":(0..200).map(|i|json!({"threadId":"t","id":format!("m{i}"),"kind":"assistant","text":"x".repeat(8192)})).collect::<Vec<_>>()})).unwrap();
        let initial = s.call(&json!({"op":"messages","threadId":"t"})).unwrap();
        let known: serde_json::Map<String, Value> = initial["items"]
            .as_array()
            .unwrap()
            .iter()
            .map(|item| (item["sequence"].to_string(), item["revision"].clone()))
            .collect();
        let unchanged = s
            .call(&json!({"op":"messages","threadId":"t","known":known}))
            .unwrap();
        assert_eq!(unchanged["items"], json!([]));
        assert_eq!(unchanged["order"], initial["order"]);
        assert_eq!(unchanged["hasOlder"], true);
        assert!(unchanged.to_string().len() < 1024);
        s.call(&json!({"op":"write","messages":[
            {"threadId":"t","id":"m199","kind":"assistant","text":"y".repeat(8192)},
            {"threadId":"t","id":"m150","kind":"tool","status":"failed","text":"x".repeat(8192)},
            {"threadId":"t","id":"m200","kind":"assistant","text":""}
        ]}))
        .unwrap();
        let refreshed = s
            .call(&json!({"op":"messages","threadId":"t","known":known}))
            .unwrap();
        assert_eq!(refreshed["items"].as_array().unwrap().len(), 3);
        assert_eq!(refreshed["items"][0]["status"], "failed");
        assert_eq!(refreshed["items"][1]["text"], "y".repeat(8192));
        assert_eq!(refreshed["items"][1]["revision"], 1);
        assert_eq!(refreshed["items"][2]["text"], "");
        assert!(refreshed.to_string().len() < initial.to_string().len() / 30);
        let mut cached: std::collections::HashMap<i64, Value> = initial["items"]
            .as_array()
            .unwrap()
            .iter()
            .map(|item| (item["sequence"].as_i64().unwrap(), item.clone()))
            .collect();
        for item in refreshed["items"].as_array().unwrap() {
            cached.insert(item["sequence"].as_i64().unwrap(), item.clone());
        }
        let merged: Vec<_> = refreshed["order"]
            .as_array()
            .unwrap()
            .iter()
            .map(|seq| cached[&seq.as_i64().unwrap()].clone())
            .collect();
        assert_eq!(
            json!(merged),
            s.call(&json!({"op":"messages","threadId":"t"})).unwrap()["items"]
        );
        let pinned = s.call(&json!({"op":"messages","threadId":"t","known":known,"after":initial["order"][0].as_i64().unwrap()-1})).unwrap();
        assert_eq!(pinned["order"], initial["order"]);
        assert_eq!(pinned["items"].as_array().unwrap().len(), 2);
        assert_eq!(pinned["hasNewer"], true);
    }
    #[test]
    fn schema_migrations_preserve_existing_history_and_sequence() {
        let path = Path::new(env!("CARGO_MANIFEST_DIR")).join(format!(
            "../.build/revision-migration-{}-{}.db",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        let mut original = Store::open(&path).unwrap();
        original.call(&json!({"op":"write","projects":[{"id":"p","title":"Saved project"}],"threads":[{"id":"t","projectId":"p","title":"Saved chat","provider":"codex"}],"messages":[{"threadId":"t","id":"m","kind":"assistant","text":"Saved history"}]})).unwrap();
        let old_page = original
            .call(&json!({"op":"messages","threadId":"t"}))
            .unwrap();
        original
            .db
            .execute_batch("DROP TABLE drafts; DROP INDEX message_excerpt_page; DROP INDEX message_thread_lookup; CREATE INDEX message_page ON messages(thread_id,seq);
                DROP TABLE execution_targets;
                DROP TRIGGER project_revision_insert; DROP TRIGGER project_revision_update;
                DROP TRIGGER project_origin_insert; DROP TRIGGER project_origin_update; DROP TRIGGER project_origin_delete;
                DROP TABLE project_revisions;
                DROP VIEW project_choices; DROP TRIGGER project_choice_metadata_update;
                DROP INDEX project_catalog; CREATE INDEX project_order ON projects(title COLLATE NOCASE,id);
                ALTER TABLE projects DROP COLUMN icon_path;
                ALTER TABLE messages DROP COLUMN revision;
                ALTER TABLE threads DROP COLUMN model;
                ALTER TABLE threads DROP COLUMN effort;
                ALTER TABLE threads DROP COLUMN model_override;
                DROP TABLE message_search; DROP TRIGGER message_search_insert; DROP TRIGGER message_search_update; DROP TRIGGER message_search_delete;
                DROP TRIGGER message_search_project_update; DROP VIEW message_search_content;
                CREATE VIRTUAL TABLE message_search USING fts5(text,content='messages',content_rowid='seq');
                INSERT INTO message_search(message_search) VALUES('rebuild');
                CREATE TRIGGER message_search_insert AFTER INSERT ON messages BEGIN INSERT INTO message_search(rowid,text) VALUES(new.seq,new.text); END;
                CREATE TRIGGER message_search_update AFTER UPDATE OF text ON messages WHEN old.text IS NOT new.text BEGIN INSERT INTO message_search(message_search,rowid,text) VALUES('delete',old.seq,old.text); INSERT INTO message_search(rowid,text) VALUES(new.seq,new.text); END;
                CREATE TRIGGER message_search_delete AFTER DELETE ON messages BEGIN INSERT INTO message_search(message_search,rowid,text) VALUES('delete',old.seq,old.text); END;
                DROP INDEX thread_root_order; CREATE INDEX thread_order ON threads(project_id,updated_at DESC,id);
                DROP TRIGGER thread_insert; DROP TRIGGER thread_update; DROP TABLE thread_search;
                CREATE VIRTUAL TABLE thread_search USING fts5(id UNINDEXED,title);
                INSERT INTO thread_search(rowid,id,title) SELECT rowid,id,title FROM threads;
                CREATE TRIGGER thread_insert AFTER INSERT ON threads BEGIN INSERT INTO thread_search(rowid,id,title) VALUES(new.rowid,new.id,new.title); END;
                CREATE TRIGGER thread_update AFTER UPDATE OF title ON threads WHEN old.title != new.title BEGIN DELETE FROM thread_search WHERE rowid=old.rowid; INSERT INTO thread_search(rowid,id,title) VALUES(new.rowid,new.id,new.title); END;")
            .unwrap();
        drop(original);
        let mut upgraded = Store::open(&path).unwrap();
        assert!(
            upgraded.call(&json!({"op":"project","id":"p"})).unwrap()["project"]["iconPath"]
                .is_null()
        );
        upgraded.call(&json!({"op":"write","projects":[{"id":"p","title":"Saved project","iconPath":"assets/icon.png"}]})).unwrap();
        let new_page = upgraded
            .call(&json!({"op":"messages","threadId":"t"}))
            .unwrap();
        assert_eq!(old_page, new_page);
        assert_eq!(
            upgraded
                .call(&json!({"op":"searchThreads","query":"history","projectId":"p"}))
                .unwrap()["items"][0]["id"],
            "t"
        );
        assert!(
            upgraded.call(&json!({"op":"thread","id":"t"})).unwrap()["thread"]["model"].is_null()
        );
        upgraded.call(&json!({"op":"write","threads":[{"id":"t","projectId":"p","title":"Saved chat","provider":"codex","model":"test-model","effort":"high"}]})).unwrap();
        assert_eq!(
            upgraded
                .call(&json!({"op":"searchThreads","query":"history"}))
                .unwrap()["items"][0]["id"],
            "t"
        );
        let found = upgraded
            .call(&json!({"op":"threads","projectId":"p","query":"Saved"}))
            .unwrap();
        assert_eq!(found["items"][0]["id"], "t");
        upgraded.call(&json!({"op":"write","threads":[{"id":"t","projectId":"p","title":"Renamed chat","provider":"codex"}]})).unwrap();
        assert_eq!(
            upgraded
                .call(&json!({"op":"threads","projectId":"p","query":"Saved"}))
                .unwrap()["items"],
            json!([])
        );
        assert_eq!(
            upgraded
                .call(&json!({"op":"threads","projectId":"p","query":"Renamed"}))
                .unwrap()["items"][0]["id"],
            "t"
        );
        upgraded.call(&json!({"op":"write","messages":[{"threadId":"t","id":"m","kind":"assistant","text":"Updated history"}]})).unwrap();
        upgraded
            .call(&json!({"op":"write","drafts":[{"threadId":"t","text":"Keep after reopening"}]}))
            .unwrap();
        drop(upgraded);
        let mut reopened = Store::open(&path).unwrap();
        assert_eq!(
            reopened.call(&json!({"op":"project","id":"p"})).unwrap()["project"]["iconPath"],
            "assets/icon.png"
        );
        assert_eq!(
            reopened
                .call(&json!({"op":"draft","threadId":"t"}))
                .unwrap()["text"],
            "Keep after reopening"
        );
        assert_eq!(
            reopened.call(&json!({"op":"thread","id":"t"})).unwrap()["thread"]["model"],
            "test-model"
        );
        let updated = reopened
            .call(&json!({"op":"messages","threadId":"t"}))
            .unwrap();
        assert_eq!(updated["order"], old_page["order"]);
        assert_eq!(updated["items"][0]["revision"], 1);
        assert_eq!(
            reopened
                .call(&json!({"op":"searchThreads","query":"updated history","projectId":"p"}))
                .unwrap()["items"][0]["id"],
            "t"
        );
        reopened
            .db
            .execute_batch(
                "INSERT INTO message_search(message_search,rank) VALUES('integrity-check',1)",
            )
            .unwrap();
        assert_eq!(updated["items"][0]["text"], "Updated history");
        drop(reopened);
        std::fs::remove_file(path).unwrap();
    }
    #[test]
    fn subagent_index_migration_preserves_saved_children() {
        let path = Path::new(env!("CARGO_MANIFEST_DIR")).join(format!(
            "../.build/subagent-migration-{}.db",
            std::process::id()
        ));
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        let mut original = Store::open(&path).unwrap();
        original.call(&json!({"op":"write","projects":[{"id":"p","title":"Project"}],"threads":[{"id":"c","projectId":"p","parentId":"parent","title":"Saved worker","provider":"claude"}]})).unwrap();
        let request = json!({"op":"subagents","parentId":"parent","query":"Saved"});
        let expected = original.call(&request).unwrap();
        original.db.execute_batch("DROP TRIGGER thread_insert; DROP TRIGGER thread_update; DROP TABLE thread_search;
            CREATE VIRTUAL TABLE thread_search USING fts5(id UNINDEXED,title,project_key);
            INSERT INTO thread_search(rowid,id,title,project_key) SELECT rowid,id,title,hex(project_id) FROM threads;
            CREATE TRIGGER thread_insert AFTER INSERT ON threads BEGIN INSERT INTO thread_search(rowid,id,title,project_key) VALUES(new.rowid,new.id,new.title,hex(new.project_id)); END;
            CREATE TRIGGER thread_update AFTER UPDATE OF title,project_id ON threads WHEN old.title != new.title OR old.project_id != new.project_id BEGIN DELETE FROM thread_search WHERE rowid=old.rowid; INSERT INTO thread_search(rowid,id,title,project_key) VALUES(new.rowid,new.id,new.title,hex(new.project_id)); END;").unwrap();
        drop(original);
        let mut upgraded = Store::open(&path).unwrap();
        assert_eq!(upgraded.call(&request).unwrap(), expected);
        upgraded.call(&json!({"op":"write","threads":[{"id":"c","projectId":"p","parentId":"other","title":"Saved worker","provider":"claude"}]})).unwrap();
        assert_eq!(upgraded.call(&request).unwrap()["items"], json!([]));
        drop(upgraded);
        let mut reopened = Store::open(&path).unwrap();
        assert_eq!(
            reopened
                .call(&json!({"op":"subagents","parentId":"other","query":"Saved"}))
                .unwrap(),
            expected
        );
        reopened.call(&json!({"op":"write","threads":[{"id":"new","projectId":"p","parentId":"other","title":"Saved child","provider":"codex"}]})).unwrap();
        assert_eq!(
            reopened
                .call(&json!({"op":"subagents","parentId":"other","query":"Saved"}))
                .unwrap()["items"]
                .as_array()
                .unwrap()
                .len(),
            2
        );
        drop(reopened);
        std::fs::remove_file(path).unwrap();
    }
    #[test]
    fn title_search_preserves_exact_project_ownership_and_paging() {
        let mut s = store();
        let ids = ["A-b", "A/b", "!!!", "日本/🔧"];
        for (i, id) in ids.iter().enumerate() {
            s.call(&json!({"op":"write","projects":[{"id":id,"title":format!("Project {i}")}],"threads":[{"id":format!("s{i}"),"projectId":id,"title":"Shared topic","provider":"codex"}],"messages":[{"threadId":format!("s{i}"),"id":"m","kind":"assistant","text":"Saved message"}]})).unwrap();
            let page = s
                .call(&json!({"op":"threads","projectId":id,"query":"Sha top"}))
                .unwrap();
            assert_eq!(page["items"].as_array().unwrap().len(), 1);
            assert_eq!(page["items"][0]["id"], format!("s{i}"));
            let messages = s
                .call(&json!({"op":"searchThreads","projectId":id,"query":"saved message"}))
                .unwrap();
            assert_eq!(messages["items"].as_array().unwrap().len(), 1);
            assert_eq!(messages["items"][0]["id"], format!("s{i}"));
        }
        s.call(&json!({"op":"write","threads":[{"id":"child","projectId":"A-b","parentId":"s0","title":"Worker","provider":"claude"}]})).unwrap();
        assert_eq!(
            s.call(&json!({"op":"threads","projectId":"A-b","query":"412D62"}))
                .unwrap()["items"],
            json!([])
        );
        assert_eq!(
            s.call(&json!({"op":"projects","threadQuery":"412D62"}))
                .unwrap()["items"],
            json!([])
        );
        assert_eq!(
            s.call(&json!({"op":"subagents","parentId":"s0","query":"412D62"}))
                .unwrap()["items"],
            json!([])
        );
        s.call(&json!({"op":"write","threads":[{"id":"s0","projectId":"A/b","title":"Shared topic","provider":"codex"}]})).unwrap();
        assert_eq!(
            s.call(&json!({"op":"threads","projectId":"A-b","query":"Shared"}))
                .unwrap()["items"],
            json!([])
        );
        assert_eq!(
            s.call(&json!({"op":"threads","projectId":"A/b","query":"Shared"}))
                .unwrap()["items"]
                .as_array()
                .unwrap()
                .len(),
            2
        );
        s.call(&json!({"op":"write","threads":(0..300).map(|i|json!({"id":format!("page{i}"),"projectId":"!!!","title":format!("Paged match {i}"),"provider":"claude","updatedAt":i/3})).collect::<Vec<_>>()})).unwrap();
        let mut request = json!({"op":"threads","projectId":"!!!","query":"Paged mat","limit":37});
        let mut seen = std::collections::HashSet::new();
        loop {
            let page = s.call(&request).unwrap();
            for item in page["items"].as_array().unwrap() {
                assert!(seen.insert(item["id"].as_str().unwrap().to_owned()));
            }
            if page["hasMore"] != true {
                break;
            }
            let last = page["items"].as_array().unwrap().last().unwrap();
            request["afterTime"] = last["updatedAt"].clone();
            request["afterId"] = last["id"].clone();
        }
        assert_eq!(seen.len(), 300);
    }
    #[test]
    fn search_and_transaction_failure() {
        let mut s = store();
        assert_eq!(
            s.call(&json!({"op":"project","id":"p"})).unwrap()["project"],
            json!({"id":"p","title":"Project","path":"/work/rust","environment":"","iconPath":null})
        );
        assert!(s.call(&json!({"op":"project","id":"p*"})).unwrap()["project"].is_null());
        assert_eq!(
            s.call(&json!({"op":"projects","query":"rus"})).unwrap()["items"]
                .as_array()
                .unwrap()
                .len(),
            1
        );
        assert_eq!(
            s.call(&json!({"op":"threads","projectId":"p","query":"long conv"}))
                .unwrap()["items"]
                .as_array()
                .unwrap()
                .len(),
            1
        );
        assert!(s.call(&json!({"op":"write","projects":[{"id":"bad","title":"Bad"}],"threads":[{"id":"bad","projectId":"bad","title":"Bad","provider":"other"}]})).is_err());
        assert_eq!(s.call(&json!({"op":"stats"})).unwrap()["projects"], 1);
    }
    #[test]
    fn paging_large_messages_reads_only_bounded_excerpts_from_disk() {
        let path = Path::new(env!("CARGO_MANIFEST_DIR")).join(format!(
            "../.build/excerpt-paging-{}-{}.db",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        let mut s = Store::open(&path).unwrap();
        s.call(&json!({"op":"write","projects":[{"id":"p","title":"Project"}],"threads":[{"id":"t","projectId":"p","title":"Large outputs","provider":"codex"}]})).unwrap();
        for i in 0..80 {
            s.call(&json!({"op":"write","messages":[{"threadId":"t","id":format!("m{i}"),"kind":"tool","text":"λ".repeat(128*1024)}]})).unwrap();
        }
        let page_size: i64 =
            s.db.query_row("PRAGMA page_size", [], |r| r.get(0))
                .unwrap();
        let mut disk_bytes = Vec::new();
        for request in [
            json!({"op":"messages","threadId":"t"}),
            json!({"op":"messages","threadId":"t","after":0}),
        ] {
            // Evict SQLite's cache: timing warm OS reads alone can hide full-body I/O.
            s.db.execute_batch("PRAGMA shrink_memory").unwrap();
            let (mut misses, mut high) = (0, 0);
            assert_eq!(
                unsafe {
                    rusqlite::ffi::sqlite3_db_status(
                        s.db.handle(),
                        rusqlite::ffi::SQLITE_DBSTATUS_CACHE_MISS,
                        &mut misses,
                        &mut high,
                        1,
                    )
                },
                rusqlite::ffi::SQLITE_OK
            );
            let page = s.call(&request).unwrap();
            assert_eq!(
                unsafe {
                    rusqlite::ffi::sqlite3_db_status(
                        s.db.handle(),
                        rusqlite::ffi::SQLITE_DBSTATUS_CACHE_MISS,
                        &mut misses,
                        &mut high,
                        0,
                    )
                },
                rusqlite::ffi::SQLITE_OK
            );
            disk_bytes.push(i64::from(misses) * page_size);
            assert_eq!(page["items"].as_array().unwrap().len(), 80);
            assert_eq!(page["items"][0]["text"], "λ".repeat(8192));
            assert_eq!(page["items"][79]["id"], "m79");
            assert_eq!(page["items"][79]["truncated"], true);
        }
        drop(s);
        std::fs::remove_file(path).unwrap();
        for bytes in disk_bytes {
            assert!(
                bytes < 4 * 1024 * 1024,
                "An excerpt page read {bytes} bytes from a 20 MiB transcript"
            );
        }
    }
    #[test]
    fn giant_messages_are_bounded_without_losing_stored_text() {
        let mut s = store();
        s.call(&json!({"op":"write","messages":[{"threadId":"t","id":"giant","kind":"tool","text":"λ".repeat(100_000)}]})).unwrap();
        let page = s.call(&json!({"op":"messages","threadId":"t"})).unwrap();
        assert_eq!(
            page["items"][0]["text"].as_str().unwrap().chars().count(),
            8192
        );
        assert_eq!(page["items"][0]["truncated"], true);
        assert_eq!(
            s.call(&json!({"op":"item","threadId":"t","itemId":"giant"}))
                .unwrap()["item"]["text"]
                .as_str()
                .unwrap()
                .chars()
                .count(),
            100_000
        );
    }
}

#[cfg(test)]
mod metadata_tests {
    use super::*;
    #[test]
    fn thread_breadcrumbs_follow_metadata_without_requiring_related_rows() {
        let mut store = Store::open(Path::new(":memory:")).unwrap();
        store.call(&json!({"op":"write","projects":[{"id":"p","title":"Project","path":"/work/native","environment":"Mac","iconPath":"icons/project.png"},{"id":"q","title":"Moved project"}],"threads":[{"id":"parent","projectId":"p","title":"Parent title","provider":"codex"},{"id":"child","projectId":"p","title":"Child","provider":"claude","parentId":"parent"}]})).unwrap();
        let root = store.call(&json!({"op":"thread","id":"parent"})).unwrap();
        assert_eq!(
            root["project"],
            json!({"id":"p","title":"Project","path":"/work/native","environment":"Mac","iconPath":"icons/project.png"})
        );
        assert!(root["parentTitle"].is_null());
        let child = store.call(&json!({"op":"thread","id":"child"})).unwrap();
        assert_eq!(child["project"], root["project"]);
        assert_eq!(child["parentTitle"], "Parent title");

        store.call(&json!({"op":"write","projects":[{"id":"p","title":"Renamed project"}],"threads":[{"id":"parent","projectId":"p","title":"Renamed parent","provider":"codex"}]})).unwrap();
        let renamed = store.call(&json!({"op":"thread","id":"child"})).unwrap();
        assert_eq!(renamed["project"]["title"], "Renamed project");
        assert_eq!(renamed["project"]["iconPath"], "icons/project.png");
        assert_eq!(renamed["parentTitle"], "Renamed parent");
        store.call(&json!({"op":"write","threads":[{"id":"child","projectId":"q","title":"Child","provider":"claude"}]})).unwrap();
        let moved = store.call(&json!({"op":"thread","id":"child"})).unwrap();
        assert_eq!(moved["project"]["id"], "q");
        assert_eq!(moved["project"]["title"], "Moved project");
        assert_eq!(moved["parentTitle"], "Renamed parent");

        store.call(&json!({"op":"write","threads":[{"id":"child","projectId":"q","title":"Child","provider":"claude","parentId":"missing-parent"}]})).unwrap();
        let missing_parent = store.call(&json!({"op":"thread","id":"child"})).unwrap();
        assert_eq!(missing_parent["thread"]["id"], "child");
        assert!(missing_parent["parentTitle"].is_null());
        // Imported or older indexes may contain a dangling project reference.
        store.db.execute_batch("PRAGMA foreign_keys=OFF; UPDATE threads SET project_id='missing-project' WHERE id='child';").unwrap();
        let missing_project = store.call(&json!({"op":"thread","id":"child"})).unwrap();
        assert_eq!(missing_project["thread"]["id"], "child");
        assert_eq!(missing_project["thread"]["projectId"], "missing-project");
        assert!(missing_project["project"].is_null());
        assert!(missing_project["parentTitle"].is_null());
        let missing = store
            .call(&json!({"op":"thread","id":"missing-thread"}))
            .unwrap();
        assert!(missing["thread"].is_null());
        assert!(missing["project"].is_null());
        assert!(missing["parentTitle"].is_null());
    }
    #[test]
    fn subagent_search_preserves_parent_ownership_updates_and_paging() {
        let mut s = Store::open(Path::new(":memory:")).unwrap();
        s.call(&json!({"op":"write","projects":[{"id":"p","title":"Project"}]}))
            .unwrap();
        let parents = ["A-b", "A/b", "!!!", "日本/🔧"];
        for (i, parent) in parents.iter().enumerate() {
            s.call(&json!({"op":"write","threads":(0..7).map(|j|json!({"id":format!("c{i}-{j}"),"projectId":"p","parentId":parent,"title":"Shared worker","provider":"claude"})).collect::<Vec<_>>()})).unwrap();
            let mut request =
                json!({"op":"subagents","parentId":parent,"query":"Sha work","limit":3});
            let mut ids = Vec::new();
            for count in [3, 3, 1] {
                let page = s.call(&request).unwrap();
                let items = page["items"].as_array().unwrap();
                assert_eq!(items.len(), count);
                assert_eq!(page["hasMore"], count == 3);
                ids.extend(items.iter().map(|t| t["id"].as_str().unwrap().to_owned()));
                request["before"] = items.last().unwrap()["sequence"].clone();
            }
            assert_eq!(
                ids,
                (0..7)
                    .rev()
                    .map(|j| format!("c{i}-{j}"))
                    .collect::<Vec<_>>()
            );
        }
        for parent in [Some("A/b"), None, Some("!!!")] {
            s.call(&json!({"op":"write","threads":[{"id":"c0-0","projectId":"p","parentId":parent,"title":"Moved worker","provider":"claude"}]})).unwrap();
            for owner in parents {
                let page = s
                    .call(&json!({"op":"subagents","parentId":owner,"query":"Moved"}))
                    .unwrap();
                assert_eq!(
                    page["items"].as_array().unwrap().len(),
                    usize::from(parent == Some(owner))
                );
            }
        }
        // An omitted parent retains ownership; ownership tokens never match title searches.
        s.call(&json!({"op":"write","threads":[{"id":"c0-0","projectId":"p","title":"Renamed worker","provider":"claude","status":"running"}]})).unwrap();
        assert_eq!(
            s.call(&json!({"op":"subagents","parentId":"!!!","query":"Renamed"}))
                .unwrap()["items"][0]["id"],
            "c0-0"
        );
        for query in ["Moved", "212121"] {
            assert_eq!(
                s.call(&json!({"op":"subagents","parentId":"!!!","query":query}))
                    .unwrap()["items"],
                json!([])
            );
        }
        s.db.execute_batch("INSERT INTO thread_search(thread_search) VALUES('integrity-check')")
            .unwrap();
    }
    #[test]
    fn all_subagents_are_reachable_with_stable_bounded_pages() {
        let mut store = Store::open(Path::new(":memory:")).unwrap();
        store.call(&json!({"op":"write","projects":[{"id":"p","title":"Project"}],"threads":[{"id":"parent","projectId":"p","title":"Parent","provider":"codex"}]})).unwrap();
        store.call(&json!({"op":"write","threads":(0..1000).map(|i|json!({"id":format!("child{i}"),"projectId":"p","parentId":"parent","title":if i==7 {"Needle".into()} else {format!("Worker {i}")},"provider":"claude","updatedAt":i})).collect::<Vec<_>>()})).unwrap();
        store.call(&json!({"op":"write","threads":[{"id":"grandchild","projectId":"p","parentId":"child7","title":"Needle grandchild","provider":"codex"}]})).unwrap();
        let detail = store.call(&json!({"op":"thread","id":"parent"})).unwrap();
        assert_eq!(detail["subagents"].as_array().unwrap().len(), 2);
        assert_eq!(detail["hasMoreSubagents"], true);
        assert_eq!(
            store.call(&json!({"op":"thread","id":"child7"})).unwrap()["thread"]["parentId"],
            "parent"
        );
        let mut before = i64::MAX;
        let mut ids = std::collections::HashSet::new();
        loop {
            let page = store
                .call(&json!({"op":"subagents","parentId":"parent","before":before,"limit":37}))
                .unwrap();
            let items = page["items"].as_array().unwrap();
            assert!(items.len() <= 37);
            for item in items {
                assert!(ids.insert(item["id"].as_str().unwrap().to_owned()));
            }
            if before == i64::MAX {
                store.call(&json!({"op":"write","threads":[{"id":"child500","projectId":"p","title":"Worker 500","provider":"claude","status":"running","updatedAt":999999}]})).unwrap();
            }
            if page["hasMore"] != true {
                break;
            }
            before = items.last().unwrap()["sequence"].as_i64().unwrap();
        }
        assert_eq!(ids.len(), 1000);
        assert!(!ids.contains("grandchild"));
        let search = store
            .call(&json!({"op":"subagents","parentId":"parent","query":"Needle"}))
            .unwrap();
        assert_eq!(search["items"].as_array().unwrap().len(), 1);
        assert_eq!(search["items"][0]["id"], "child7");
        assert_eq!(
            store
                .call(&json!({"op":"subagents","parentId":"parent","limit":99999}))
                .unwrap()["items"]
                .as_array()
                .unwrap()
                .len(),
            200
        );
    }
    #[test]
    fn model_settings_preserve_omitted_values_and_accept_explicit_nulls() {
        let mut s = Store::open(Path::new(":memory:")).unwrap();
        s.call(&json!({"op":"write","projects":[{"id":"p","title":"Project"}]}))
            .unwrap();
        s.call(&json!({"op":"write","threads":[{"id":"t","projectId":"p","title":"Chat","provider":"codex","status":"running","updatedAt":42,"model":"first","effort":"high"}]})).unwrap();
        s.call(&json!({"op":"write","threads":[{"id":"t","projectId":"p","title":"Chat","provider":"codex","goal":{"objective":"Finish","status":"active"}}]})).unwrap();
        let t = s.call(&json!({"op":"thread","id":"t"})).unwrap();
        assert_eq!(t["thread"]["model"], "first");
        assert_eq!(t["thread"]["effort"], "high");
        assert!(s.call(&json!({"op":"write","threads":[{"id":"t","projectId":"p","title":"Invalid","provider":"codex","model":false}]})).is_err());
        assert_eq!(
            s.call(&json!({"op":"thread","id":"t"})).unwrap()["thread"]["title"],
            "Chat"
        );
        s.call(&json!({"op":"write","threads":[{"id":"t","projectId":"p","title":"Chat","provider":"codex","model":"second","effort":null}]})).unwrap();
        let t = s.call(&json!({"op":"thread","id":"t"})).unwrap();
        assert_eq!(t["thread"]["model"], "second");
        assert!(t["thread"]["effort"].is_null());
        assert_eq!(t["thread"]["status"], "running");
        assert_eq!(t["thread"]["updatedAt"], 42);
        assert_eq!(t["thread"]["goal"]["status"], "active");
        s.call(&json!({"op":"write","threads":[{"id":"t","projectId":"p","title":"Chat","provider":"claude"}]})).unwrap();
        assert!(s.call(&json!({"op":"thread","id":"t"})).unwrap()["thread"]["model"].is_null());
    }
    #[test]
    fn project_substrings_page_and_update_membership_without_changing_chat_search() {
        let mut s = Store::open(Path::new(":memory:")).unwrap();
        s.call(&json!({"op":"write","projects":[
            {"id":"a","title":"Alpha Beta"}, {"id":"b","title":"Alpha-Beta"},
            {"id":"c","title":"Beta Alpha"}, {"id":"d","title":"Other","path":"/work/native-tools"},
            {"id":"e","title":"Elsewhere","environment":"Studio desktop"}
        ],"threads":[{"id":"chat","projectId":"a","title":"Project navigation","provider":"codex"}]})).unwrap();
        let first = s
            .call(&json!({"op":"projects","query":"  ha be  ","limit":1}))
            .unwrap();
        assert_eq!(first["items"][0]["id"], "a");
        assert_eq!(first["hasMore"], true);
        let next = s.call(&json!({"op":"projects","query":"ha be","limit":1,"afterTitle":first["items"][0]["title"],"afterId":"a"})).unwrap();
        assert_eq!(next["items"][0]["id"], "b");
        assert_eq!(next["hasMore"], false);
        assert_eq!(
            s.call(&json!({"op":"projects","query":"al be"})).unwrap()["items"],
            json!([])
        );
        assert_eq!(
            s.call(&json!({"op":"projects","query":"ive-tools"}))
                .unwrap()["items"][0]["id"],
            "d"
        );
        assert_eq!(
            s.call(&json!({"op":"projects","query":"dio des"})).unwrap()["items"][0]["id"],
            "e"
        );
        let revision = first["revision"].as_i64().unwrap();
        s.call(&json!({"op":"write","projects":[{"id":"a","title":"No longer matches"},{"id":"c","title":"Another Alpha Beta"}]})).unwrap();
        let changes = s
            .call(&json!({"op":"projectChanges","afterRevision":revision,"query":"ha be"}))
            .unwrap();
        assert_eq!(changes["items"][0]["project"]["id"], "a");
        assert_eq!(changes["items"][0]["matches"], false);
        assert_eq!(changes["items"][1]["project"]["id"], "c");
        assert_eq!(changes["items"][1]["matches"], true);
        assert_eq!(
            s.call(&json!({"op":"threads","projectId":"a","query":"roj"}))
                .unwrap()["items"],
            json!([])
        );
        assert_eq!(
            s.call(&json!({"op":"threads","projectId":"a","query":"nav pro"}))
                .unwrap()["items"][0]["id"],
            "chat"
        );
        assert_eq!(
            s.call(&json!({"op":"projects","threadQuery":"nav pro"}))
                .unwrap()["items"][0]["id"],
            "a"
        );
    }

    #[test]
    fn project_catalog_migration_preserves_metadata_and_seeks_covering_pages() {
        let path = Path::new(env!("CARGO_MANIFEST_DIR")).join(format!(
            "../.build/project-catalog-{}-{}.db",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        let mut original = Store::open(&path).unwrap();
        original.call(&json!({"op":"write","projects":[
            {"id":"a","title":"Alpha","path":"/work/a","environment":"Studio","iconPath":"brand.svg"},
            {"id":"b","title":"aLPHa"}, {"id":"c","title":"Beta"}
        ]})).unwrap();
        original.db.execute_batch("DROP INDEX project_catalog; CREATE INDEX project_order ON projects(title COLLATE NOCASE,id)").unwrap();
        drop(original);
        let mut upgraded = Store::open(&path).unwrap();
        let first = upgraded.call(&json!({"op":"projects","limit":1})).unwrap();
        assert_eq!(
            first["items"][0],
            json!({"id":"a","title":"Alpha","path":"/work/a","environment":"Studio","iconPath":"brand.svg"})
        );
        let next = upgraded
            .call(&json!({"op":"projects","afterTitle":"ALPHA","afterId":"a","limit":1}))
            .unwrap();
        assert_eq!(next["items"][0]["id"], "b");
        assert_eq!(next["hasMore"], true);
        let plan: Vec<String> = upgraded.db.prepare("EXPLAIN QUERY PLAN SELECT id,title,path,environment,icon_path FROM projects WHERE (title,id)>(?1 COLLATE NOCASE,?2) ORDER BY title COLLATE NOCASE,id").unwrap().query_map(params!["ALPHA","a"],|r|r.get(3)).unwrap().map(|r|r.unwrap()).collect();
        assert!(
            plan.iter()
                .any(|line| line.contains("SEARCH projects USING COVERING INDEX project_catalog")),
            "{plan:?}"
        );
        assert_eq!(
            upgraded
                .db
                .query_row(
                    "SELECT COUNT(*) FROM sqlite_master WHERE name='project_order'",
                    [],
                    |r| r.get::<_, i64>(0)
                )
                .unwrap(),
            0
        );
        drop(upgraded);
        for suffix in ["", "-wal", "-shm"] {
            let _ = std::fs::remove_file(format!("{}{suffix}", path.display()));
        }
    }

    #[test]
    fn project_changes_track_only_changed_metadata_and_keep_search_nonmatches() {
        let mut s = Store::open(Path::new(":memory:")).unwrap();
        assert_eq!(s.call(&json!({"op":"projects"})).unwrap()["revision"], 0);
        s.call(&json!({"op":"write","projects":[{"id":"p","title":"Needle project","path":"/work","environment":"Studio"}],"threads":[{"id":"t","projectId":"p","title":"Chat","provider":"codex"}]})).unwrap();
        let baseline = s.call(&json!({"op":"projects"})).unwrap()["revision"]
            .as_i64()
            .unwrap();
        assert_eq!(baseline, 1);
        assert_eq!(
            s.call(&json!({"op":"project","id":"p"})).unwrap()["revision"],
            baseline
        );
        s.call(&json!({"op":"write","projects":[{"id":"p","title":"Needle project","path":"/work","environment":"Studio","iconPath":null}],"threads":[{"id":"t","projectId":"p","title":"Renamed chat","provider":"codex"}],"messages":[{"threadId":"t","id":"m","kind":"assistant","text":"Reply"}]})).unwrap();
        let unchanged = s
            .call(&json!({"op":"projectChanges","afterRevision":baseline}))
            .unwrap();
        assert_eq!(unchanged["revision"], baseline);
        assert_eq!(unchanged["items"], json!([]));
        s.call(&json!({"op":"write","projects":[{"id":"p","title":"Needle project","iconPath":"brand.svg"}]})).unwrap();
        let icon = s.call(&json!({"op":"projectChanges","afterRevision":baseline,"query":"needle","threadQuery":"does not match"})).unwrap();
        assert_eq!(icon["revision"], baseline + 1);
        assert_eq!(icon["items"][0]["project"]["iconPath"], "brand.svg");
        assert_eq!(icon["items"][0]["matches"], true);
        s.call(&json!({"op":"write","projects":[{"id":"p","title":"Renamed","path":"/work/Needle","environment":"Laptop"}]})).unwrap();
        let path = s
            .call(&json!({"op":"projectChanges","afterRevision":baseline,"query":"needle"}))
            .unwrap();
        assert_eq!(
            path["items"].as_array().unwrap().len(),
            1,
            "Repeated edits coalesce to the latest project"
        );
        assert_eq!(path["items"][0]["matches"], true);
        assert_eq!(path["items"][0]["project"]["title"], "Renamed");
        assert_eq!(path["items"][0]["project"]["environment"], "Laptop");
        s.call(&json!({"op":"write","projects":[{"id":"p","title":"Renamed","path":"/other","iconPath":null}]})).unwrap();
        let lost = s
            .call(&json!({"op":"projectChanges","afterRevision":baseline,"query":"needle"}))
            .unwrap();
        assert_eq!(lost["items"].as_array().unwrap().len(), 1);
        assert_eq!(
            lost["items"][0]["matches"], false,
            "A renamed nonmatch must remove its previously loaded row"
        );
        assert!(lost["items"][0]["project"]["iconPath"].is_null());
        let revision = lost["revision"].as_i64().unwrap();
        s.call(
            &json!({"op":"write","projects":[{"id":"p","title":"Renamed","environment":"Remote"}]}),
        )
        .unwrap();
        assert_eq!(
            s.call(&json!({"op":"projectChanges","afterRevision":revision,"query":"remote"}))
                .unwrap()["items"][0]["matches"],
            true
        );
        assert!(s.call(&json!({"op":"write","projects":[{"id":"p","title":"Rolled back"},{"id":"bad","title":"Bad","iconPath":false}]})).is_err());
        assert_eq!(
            s.call(&json!({"op":"project","id":"p"})).unwrap()["revision"],
            revision + 1
        );
        assert_eq!(
            s.db.query_row("SELECT count(*) FROM project_revisions", [], |r| r
                .get::<_, i64>(0))
                .unwrap(),
            1
        );
    }

    #[test]
    fn project_changes_page_by_revision_and_use_catalog_cursor_collation() {
        let mut s = Store::open(Path::new(":memory:")).unwrap();
        s.call(&json!({"op":"write","projects":[
            {"id":"z","title":"aLPHa"},{"id":"a","title":"Alpha"},{"id":"b","title":"alpha"},
            {"id":"first","title":"Aardvark"},{"id":"last","title":"Beta"}
        ]}))
        .unwrap();
        let page = s
            .call(&json!({"op":"projectChanges","afterTitle":"ALPHA","afterId":"b","limit":2}))
            .unwrap();
        assert_eq!(page["revision"], 5);
        assert_eq!(page["hasMore"], true);
        assert_eq!(page["items"][0]["project"]["id"], "z");
        assert_eq!(page["items"][0]["beforeCursor"], false);
        assert_eq!(page["items"][1]["beforeCursor"], true);
        let next = s.call(&json!({"op":"projectChanges","afterRevision":page["items"][1]["revision"],"afterTitle":"ALPHA","afterId":"b","limit":2})).unwrap();
        assert_eq!(next["items"][0]["project"]["id"], "b");
        assert_eq!(
            next["items"][0]["beforeCursor"], true,
            "The cursor itself belongs to the loaded range"
        );
        assert_eq!(next["items"][1]["beforeCursor"], true);
        let last = s.call(&json!({"op":"projectChanges","afterRevision":next["items"][1]["revision"],"afterTitle":"ALPHA","afterId":"b","limit":2})).unwrap();
        assert_eq!(last["hasMore"], false);
        assert_eq!(last["items"][0]["beforeCursor"], false);
        assert_eq!(last["items"][0]["matches"], true);
        assert_eq!(
            s.call(&json!({"op":"projectChanges","afterRevision":last["revision"]}))
                .unwrap()["items"],
            json!([])
        );
        s.call(&json!({"op":"write","projects":(0..300).map(|i|json!({"id":format!("p{i}"),"title":format!("Project {i}")})).collect::<Vec<_>>()})).unwrap();
        let bounded = s
            .call(&json!({"op":"projectChanges","afterRevision":5,"limit":99999}))
            .unwrap();
        assert_eq!(bounded["items"].as_array().unwrap().len(), 200);
        assert_eq!(bounded["hasMore"], true);
        assert!(
            bounded["items"]
                .as_array()
                .unwrap()
                .iter()
                .all(|p| p["revision"].as_i64().unwrap() <= bounded["revision"].as_i64().unwrap())
        );
        let plan: Vec<String> = s.db.prepare("EXPLAIN QUERY PLAN SELECT id,revision FROM project_revisions WHERE revision>?1 AND revision<=?2 ORDER BY revision LIMIT 201").unwrap().query_map(params![5,305], |r|r.get(3)).unwrap().map(|r|r.unwrap()).collect();
        assert!(
            plan.iter()
                .any(|line| line.contains("SEARCH project_revisions USING INDEX")
                    && line.contains("revision>")),
            "{plan:?}"
        );
    }

    #[test]
    fn project_revision_migration_starts_without_backfill_and_persists_bounded_changes() {
        let path = Path::new(env!("CARGO_MANIFEST_DIR")).join(format!(
            "../.build/project-revisions-{}-{}.db",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        let mut original = Store::open(&path).unwrap();
        original
            .call(
                &json!({"op":"write","projects":[{"id":"p","title":"Saved","iconPath":"old.svg"}]}),
            )
            .unwrap();
        original.db.execute_batch("DROP TRIGGER project_revision_insert; DROP TRIGGER project_revision_update; DROP TABLE project_revisions").unwrap();
        drop(original);
        let mut upgraded = Store::open(&path).unwrap();
        let initial = upgraded.call(&json!({"op":"projects"})).unwrap();
        assert_eq!(initial["revision"], 0);
        assert_eq!(initial["items"][0]["iconPath"], "old.svg");
        assert_eq!(
            upgraded.call(&json!({"op":"projectChanges"})).unwrap()["items"],
            json!([])
        );
        for i in 0..100 {
            upgraded.call(&json!({"op":"write","projects":[{"id":"p","title":"Saved","iconPath":format!("brand-{i}.svg")}]})).unwrap();
        }
        assert_eq!(
            upgraded
                .db
                .query_row("SELECT count(*) FROM project_revisions", [], |r| r
                    .get::<_, i64>(0))
                .unwrap(),
            1
        );
        drop(upgraded);
        let mut reopened = Store::open(&path).unwrap();
        let changes = reopened
            .call(&json!({"op":"projectChanges","afterRevision":99}))
            .unwrap();
        assert_eq!(changes["revision"], 100);
        assert_eq!(changes["items"][0]["project"]["iconPath"], "brand-99.svg");
        drop(reopened);
        std::fs::remove_file(path).unwrap();
    }

    #[test]
    fn project_icons_preserve_paths_and_survive_imports() {
        let mut s = Store::open(Path::new(":memory:")).unwrap();
        for path in ["assets/project icon.png", "/Users/example/图标.ico"] {
            s.call(
                &json!({"op":"write","projects":[{"id":"p","title":"Project","iconPath":path}]}),
            )
            .unwrap();
            s.call(&json!({"op":"write","projects":[{"id":"p","title":"Renamed"}]}))
                .unwrap();
            assert_eq!(
                s.call(&json!({"op":"project","id":"p"})).unwrap()["project"]["iconPath"],
                path
            );
            assert_eq!(
                s.call(&json!({"op":"projects","query":"Renamed","limit":1}))
                    .unwrap()["items"][0]["iconPath"],
                path
            );
        }
        assert!(s.call(&json!({"op":"write","projects":[{"id":"p","title":"Should roll back","iconPath":false}]})).is_err());
        let project = s.call(&json!({"op":"project","id":"p"})).unwrap();
        assert_eq!(project["project"]["title"], "Renamed");
        assert_eq!(project["project"]["iconPath"], "/Users/example/图标.ico");
        s.call(&json!({"op":"write","projects":[{"id":"p","title":"Renamed","iconPath":null}]}))
            .unwrap();
        assert!(
            s.call(&json!({"op":"project","id":"p"})).unwrap()["project"]["iconPath"].is_null()
        );

        let source = Path::new(env!("CARGO_MANIFEST_DIR")).join(format!(
            "../.build/icon-import-{}-{}.jsonl",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        std::fs::create_dir_all(source.parent().unwrap()).unwrap();
        std::fs::write(&source, "{\"type\":\"session_meta\",\"payload\":{\"id\":\"icon-test\",\"cwd\":\"/work/icon-test\"}}\n").unwrap();
        s.call(&json!({"op":"write","projects":[{"id":"local:/work/icon-test","title":"Host project","path":"/work/icon-test","iconPath":"brand.png"}]})).unwrap();
        let imported = s.call(&json!({"op":"import","provider":"codex","path":source}));
        std::fs::remove_file(source).unwrap();
        imported.unwrap();
        assert_eq!(
            s.call(&json!({"op":"project","id":"local:/work/icon-test"}))
                .unwrap()["project"]["iconPath"],
            "brand.png"
        );
    }
    #[test]
    fn thread_pages_project_goal_phase_without_objectives_or_invalid_types() {
        let mut store = Store::open(Path::new(":memory:")).unwrap();
        store
            .call(&json!({"op":"write","projects":[{"id":"p","title":"Project"}]}))
            .unwrap();
        for phase in [
            json!("active"),
            json!("paused"),
            Value::Null,
            json!(1),
            json!({"phase":"active"}),
        ] {
            store.call(&json!({"op":"write","threads":[{"id":"t","projectId":"p","title":"Chat","provider":"codex","status":"running","updatedAt":42,"goal":{"objective":"g".repeat(8192),"status":phase}}]})).unwrap();
            for query in ["", "Chat"] {
                let page = store
                    .call(&json!({"op":"threads","projectId":"p","query":query}))
                    .unwrap();
                assert_eq!(page["items"][0]["goalStatus"], json!(phase.as_str()));
                assert_eq!(page["items"][0]["updatedAt"], 42);
                assert!(page["items"][0].get("goal").is_none());
                assert!(page.to_string().len() < 512);
            }
        }
        store.call(&json!({"op":"write","threads":[{"id":"t","projectId":"p","title":"Chat","provider":"codex","goal":null}]})).unwrap();
        let page = store
            .call(&json!({"op":"threads","projectId":"p"}))
            .unwrap();
        assert!(page["items"][0]["goalStatus"].is_null());
        assert_eq!(page["items"][0]["status"], "running");
    }
    #[test]
    fn omitted_metadata_is_preserved_and_explicit_defaults_still_replace_it() {
        let mut store = Store::open(Path::new(":memory:")).unwrap();
        store.call(&json!({"op":"write","projects":[{"id":"p","title":"Project","path":"/work/native","environment":"Mac"}],"threads":[{"id":"t","projectId":"p","title":"Chat","provider":"codex","status":"running","updatedAt":42}]})).unwrap();
        store.call(&json!({"op":"write","projects":[{"id":"p","title":"Renamed"}],"threads":[{"id":"t","projectId":"p","title":"Chat","provider":"codex","goal":{"objective":"Finish","status":"paused"}}]})).unwrap();
        let project = store.call(&json!({"op":"project","id":"p"})).unwrap();
        assert_eq!(project["project"]["title"], "Renamed");
        assert_eq!(project["project"]["path"], "/work/native");
        assert_eq!(project["project"]["environment"], "Mac");
        assert_eq!(
            store
                .call(&json!({"op":"projects","query":"native"}))
                .unwrap()["items"]
                .as_array()
                .unwrap()
                .len(),
            1
        );
        let thread = store.call(&json!({"op":"thread","id":"t"})).unwrap();
        assert_eq!(thread["thread"]["status"], "running");
        assert_eq!(thread["thread"]["updatedAt"], 42);
        assert_eq!(thread["thread"]["goal"]["status"], "paused");
        store.call(&json!({"op":"write","projects":[{"id":"p","title":"Renamed","path":"","environment":""}],"threads":[{"id":"t","projectId":"p","title":"Chat","provider":"codex","status":"idle","updatedAt":0}]})).unwrap();
        let project = store.call(&json!({"op":"project","id":"p"})).unwrap();
        assert_eq!(project["project"]["path"], "");
        assert_eq!(project["project"]["environment"], "");
        assert_eq!(
            store
                .call(&json!({"op":"projects","query":"native"}))
                .unwrap()["items"],
            json!([])
        );
        let thread = store.call(&json!({"op":"thread","id":"t"})).unwrap();
        assert_eq!(thread["thread"]["status"], "idle");
        assert_eq!(thread["thread"]["updatedAt"], 0);
        assert_eq!(thread["thread"]["goal"]["status"], "paused");
        store.call(&json!({"op":"write","projects":[{"id":"new","title":"New project"}],"threads":[{"id":"new","projectId":"new","title":"New chat","provider":"claude"}]})).unwrap();
        let thread = store.call(&json!({"op":"thread","id":"new"})).unwrap();
        assert_eq!(thread["thread"]["status"], "idle");
        assert_eq!(thread["thread"]["updatedAt"], 0);
    }
    #[test]
    fn status_updates_preserve_goals_and_subagent_identity() {
        let mut store = Store::open(Path::new(":memory:")).unwrap();
        store.call(&json!({"op":"write","projects":[{"id":"p","title":"Project"}],"threads":[{"id":"child","projectId":"p","title":"Child","provider":"claude","parentId":"parent","goal":{"objective":"Finish","status":"active"}}]})).unwrap();
        store.call(&json!({"op":"write","threads":[{"id":"child","projectId":"p","title":"Child","provider":"claude","status":"interrupted"}]})).unwrap();
        assert_eq!(
            store.call(&json!({"op":"thread","id":"child"})).unwrap()["thread"]["goal"]["status"],
            "active"
        );
        assert_eq!(
            store.call(&json!({"op":"thread","id":"parent"})).unwrap()["subagents"][0]["id"],
            "child"
        );
        store.call(&json!({"op":"write","threads":[{"id":"child","projectId":"p","title":"Child","provider":"claude","goal":null,"parentId":null}]})).unwrap();
        assert!(
            store.call(&json!({"op":"thread","id":"child"})).unwrap()["thread"]["goal"].is_null()
        );
        assert_eq!(
            store.call(&json!({"op":"thread","id":"parent"})).unwrap()["subagents"],
            json!([])
        );
    }
}
