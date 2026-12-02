//! Read-only, append-only provider logs. Cursor and messages commit together.
use super::*;
use base64::{Engine, engine::general_purpose::STANDARD};
use std::fs::File;
use std::io::{BufRead, BufReader, Read, Seek, SeekFrom};
use std::os::unix::fs::MetadataExt;

const MAX_RECORD: u64 = 16 * 1024 * 1024;
const BATCH_BYTES: u64 = 8 * 1024 * 1024;
const BATCH_RECORDS: usize = 128;

struct Cursor {
    device: u64,
    inode: u64,
    offset: u64,
    length: u64,
    source_length: u64,
    modified: i64,
    nanos: i64,
    anchor: Vec<u8>,
    thread: Option<String>,
    title_set: bool,
}

struct RemoteSource<'a> {
    node: &'a str,
    provider: &'a str,
    path: &'a str,
    key: String,
    device: u64,
    inode: u64,
    length: u64,
    modified: i64,
    nanos: i64,
}
impl<'a> RemoteSource<'a> {
    fn new(request: &'a Value) -> Result<Self> {
        let node = string(request, "nodeId")?;
        let provider = string(request, "provider")?;
        let path = string(request, "path")?;
        if node.len() > 256
            || node.chars().any(char::is_control)
            || !["codex", "claude"].contains(&provider)
            || !Path::new(path).is_absolute()
            || path.len() > 4096
        {
            return Err("Invalid owning node, provider or canonical history path".into());
        }
        let unsigned = |key| {
            request[key]
                .as_u64()
                .ok_or_else(|| format!("Missing or invalid {key}"))
        };
        let length = unsigned("length")?;
        if length > i64::MAX as u64 {
            return Err("Source length exceeds supported cursor range".into());
        }
        Ok(Self {
            node,
            provider,
            path,
            key: json!([node, provider, path]).to_string(),
            device: unsigned("device")?,
            inode: unsigned("inode")?,
            length,
            modified: request["modified"]
                .as_i64()
                .ok_or("Missing modified time")?,
            nanos: request["nanos"]
                .as_i64()
                .ok_or("Missing modified nanoseconds")?,
        })
    }
    fn validate(&self, cursor: &Cursor) -> Result<()> {
        if self.device != cursor.device
            || self.inode != cursor.inode
            || self.length < cursor.length.max(cursor.source_length)
        {
            return Err("Source was replaced or truncated; existing history was preserved. Import the replacement into a new index.".into());
        }
        Ok(())
    }
    fn empty_cursor(&self) -> Cursor {
        Cursor {
            device: self.device,
            inode: self.inode,
            offset: 0,
            length: 0,
            source_length: 0,
            modified: 0,
            nanos: 0,
            anchor: Vec::new(),
            thread: None,
            title_set: false,
        }
    }
    fn saved(&self, db: &Connection) -> Result<(String, Option<Cursor>)> {
        if let Some(cursor) = saved_cursor(db, &self.key, self.provider)? {
            return Ok((self.key.clone(), Some(cursor)));
        }
        // Archiving normally renames the same file. Scope device/inode to the
        // immutable owner; equal inode numbers on different machines are unrelated.
        let renamed: Option<String> = db.query_row("SELECT path FROM imports WHERE provider=?1 AND device=?2 AND inode=?3 AND CASE WHEN json_valid(path) THEN json_extract(path,'$[0]') END=?4 ORDER BY rowid DESC LIMIT 1",params![self.provider,self.device as i64,self.inode as i64,self.node],|r|r.get(0)).optional()?;
        if let Some(key) = renamed {
            let cursor = saved_cursor(db, &key, self.provider)?;
            Ok((key, cursor))
        } else {
            Ok((self.key.clone(), None))
        }
    }
}

fn saved_cursor(db: &Connection, key: &str, provider: &str) -> Result<Option<Cursor>> {
    let saved = db.query_row("SELECT provider,device,inode,offset,length,modified,nanos,anchor,thread_id,title_set,source_length FROM imports WHERE path=?1", [key], |r| Ok((r.get::<_,String>(0)?, Cursor { device:r.get::<_,i64>(1)? as u64,inode:r.get::<_,i64>(2)? as u64,offset:r.get::<_,i64>(3)? as u64,length:r.get::<_,i64>(4)? as u64,modified:r.get(5)?,nanos:r.get(6)?,anchor:r.get(7)?,thread:r.get(8)?,title_set:r.get(9)?,source_length:r.get::<_,i64>(10)? as u64 }))).optional()?;
    if let Some((saved_provider, cursor)) = saved {
        if provider != saved_provider {
            return Err("This source was indexed with a different provider".into());
        }
        Ok(Some(cursor))
    } else {
        Ok(None)
    }
}
fn bound(db: &Connection, cursor: &Cursor) -> Result<bool> {
    Ok(db.query_row(
        "SELECT EXISTS(SELECT 1 FROM executions WHERE thread_id=?1)",
        [&cursor.thread],
        |r| r.get(0),
    )?)
}
fn backfill_model(db: &Connection, thread: &Option<String>) -> Result<()> {
    // Older imports stored the observed model only on the thread. A user
    // override is not evidence of the model saved in the provider session.
    db.execute("UPDATE imported_sessions SET reference=json_set(reference,'$.model',json_object('id',(SELECT model FROM threads WHERE id=?1))) WHERE thread_id=?1 AND reference IS NOT NULL AND json_extract(reference,'$.model') IS NULL AND EXISTS(SELECT 1 FROM threads WHERE id=?1 AND model IS NOT NULL AND model_override=0) AND NOT EXISTS(SELECT 1 FROM executions WHERE thread_id=?1)", [thread])?;
    Ok(())
}

fn reconciliation_target(
    db: &Connection,
    cursor: &Cursor,
    provider: &str,
    node: &str,
    owner: &str,
) -> Result<Option<String>> {
    if owner.is_empty() {
        return Ok(None);
    }
    let saved: Option<(String, String, String, Option<String>)> = db.query_row(
        "SELECT t.project_id,i.cwd,t.provider,i.reference FROM threads t JOIN imported_sessions i ON i.thread_id=t.id WHERE t.id=?1 AND i.node_id=?2 AND t.origin_project_id IS NULL",
        params![cursor.thread,node], |r| Ok((r.get(0)?,r.get(1)?,r.get(2)?,r.get(3)?)),
    ).optional()?;
    let Some((project, cwd, saved_provider, reference)) = saved else {
        return Ok(None);
    };
    let fallback = if node.is_empty() {
        format!("local:{cwd}")
    } else {
        format!("remote:project:{}", json!([node, cwd]))
    };
    if project != fallback || saved_provider != provider || !Path::new(&cwd).is_absolute() {
        return Ok(None);
    }
    let target:Option<String>=db.query_row("SELECT project_id FROM execution_targets WHERE node_id=?1 AND cwd=?2 AND project_id!=?3 AND (?4=0 OR local_files=1) ORDER BY available DESC,project_id LIMIT 1",params![owner,cwd,project,node.is_empty()],|r|r.get(0)).optional()?;
    if target.is_none() {
        return Ok(None);
    }
    if let Some(reference) = reference {
        let reference: Value = serde_json::from_str(&reference)?;
        if reference["provider"] != provider || reference["id"].as_str().is_none_or(str::is_empty) {
            return Err("Saved provider reference does not match its imported source".into());
        }
        let raw = format!("{provider}:{}", reference["id"].as_str().unwrap());
        let expected = if node.is_empty() {
            raw
        } else {
            format!("remote:thread:{}", json!([node, raw]))
        };
        if cursor.thread.as_deref() != Some(&expected)
            && native_thread(
                db,
                owner,
                provider,
                reference["id"].as_str().unwrap(),
                None,
                None,
            )?
            .as_ref()
                != cursor.thread.as_ref()
        {
            return Err("Saved provider reference does not match its imported thread".into());
        }
    }
    Ok(target)
}

fn verify_local_reconciliation(
    tx: &rusqlite::Transaction<'_>,
    file: &mut File,
    path: &Path,
    provider: &str,
    owner: &str,
    cursor: &Cursor,
) -> Result<u64> {
    let meta = file.metadata()?;
    if meta.dev() != cursor.device
        || meta.ino() != cursor.inode
        || meta.len() < cursor.length.max(cursor.source_length)
    {
        return Err("Source was replaced or truncated; existing history was preserved. Import the replacement into a new index.".into());
    }
    file.seek(SeekFrom::Start(
        cursor
            .offset
            .checked_sub(cursor.anchor.len() as u64)
            .ok_or("Invalid saved source anchor")?,
    ))?;
    let mut anchor = vec![0; cursor.anchor.len()];
    file.read_exact(&mut anchor)?;
    if anchor != cursor.anchor {
        return Err(
            "Source changed before its saved cursor; existing history was preserved".into(),
        );
    }
    let (cwd, reference): (String, Option<String>) = tx.query_row(
        "SELECT cwd,reference FROM imported_sessions WHERE thread_id=?1",
        [&cursor.thread],
        |r| Ok((r.get(0)?, r.get(1)?)),
    )?;
    file.seek(SeekFrom::Start(0))?;
    // A Claude identity can share its first record with a large message. Keep
    // the same maximum record bound as importing, without scanning the log.
    let mut prefix = BufReader::new(file.take(MAX_RECORD));
    let mut line = Vec::new();
    let mut bytes = anchor.len() as u64;
    for _ in 0..BATCH_RECORDS {
        line.clear();
        let read = prefix.read_until(b'\n', &mut line)?;
        bytes += read as u64;
        if read == 0 || line.last() != Some(&b'\n') {
            break;
        }
        let record: Value = serde_json::from_slice(&line)?;
        if let Some((found, actual_cwd, _)) = identity(provider, &record, path) {
            let raw = if provider == "codex" {
                record["payload"]["id"].as_str()
            } else {
                record["sessionId"].as_str()
            }
            .ok_or("Missing provider session identity")?;
            let child = (provider == "claude")
                .then(|| claude_child(&record, path))
                .flatten();
            let parent = if provider == "codex" {
                record["payload"]["source"]["subagent"]["thread_spawn"]["parent_thread_id"].as_str()
            } else {
                child.map(|_| raw)
            };
            if actual_cwd != cwd
                || Some(&found) != cursor.thread.as_ref()
                    && native_thread(tx, owner, provider, raw, child, parent)?.as_ref()
                        != cursor.thread.as_ref()
            {
                return Err(
                    "Imported source no longer matches its saved identity or working directory"
                        .into(),
                );
            }
            if let Some(reference) = reference {
                let reference: Value = serde_json::from_str(&reference)?;
                let raw = if provider == "codex" {
                    &record["payload"]["id"]
                } else {
                    &record["sessionId"]
                };
                if reference["provider"] != provider || &reference["id"] != raw {
                    return Err(
                        "Imported source no longer matches its saved provider reference".into(),
                    );
                }
            }
            return Ok(bytes);
        }
    }
    Err("The bounded source prefix does not contain its saved session identity".into())
}

impl Store {
    pub(super) fn import_source(&self, request: &Value) -> Result<Value> {
        let saved: Option<(String, String)> = self
            .db
            .query_row(
                "SELECT path,provider FROM imports WHERE thread_id=?1",
                [string(request, "threadId")?],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .optional()?;
        let Some((key, provider)) = saved else {
            return Ok(json!({"source":null}));
        };
        let cursor = saved_cursor(&self.db, &key, &provider)?.ok_or("Saved import disappeared")?;
        let (node, path) = if Path::new(&key).is_absolute() {
            (String::new(), key)
        } else {
            let parts: Vec<String> = serde_json::from_str(&key)?;
            if parts.len() != 3 || parts[1] != provider {
                return Err("Saved remote source identity is invalid".into());
            }
            (parts[0].clone(), parts[2].clone())
        };
        Ok(
            json!({"source":{"nodeId":node,"provider":provider,"path":path,"device":cursor.device,"inode":cursor.inode,"length":cursor.length.max(cursor.source_length),"modified":cursor.modified,"nanos":cursor.nanos,"offset":cursor.offset,"minimumLength":cursor.length.max(cursor.source_length),"anchor":STANDARD.encode(cursor.anchor)}}),
        )
    }
    pub(super) fn prepare_import(&self, request: &Value) -> Result<Value> {
        let source = RemoteSource::new(request)?;
        let (saved_key, saved) = source.saved(&self.db)?;
        let exists = saved.is_some();
        let cursor = saved.unwrap_or_else(|| source.empty_cursor());
        backfill_model(&self.db, &cursor.thread)?;
        let stopped = bound(&self.db, &cursor)?;
        let reconcile =
            reconciliation_target(&self.db, &cursor, source.provider, source.node, source.node)?
                .is_some();
        if !stopped || reconcile {
            source.validate(&cursor)?;
        }
        Ok(
            json!({"threadId":cursor.thread,"offset":cursor.offset,"minimumLength":cursor.length.max(cursor.source_length),"anchor":STANDARD.encode(cursor.anchor),"unchanged":exists && saved_key==source.key && source.length==cursor.length && source.modified==cursor.modified && source.nanos==cursor.nanos,"stopped":stopped,"reconcile":reconcile}),
        )
    }
    pub(super) fn apply_import(&mut self, request: &Value) -> Result<Value> {
        let source = RemoteSource::new(request)?;
        let offset = request["offset"].as_u64().ok_or("Missing import offset")?;
        let observed = request["observedLength"]
            .as_u64()
            .ok_or("Missing observed length")?;
        let anchor = request["anchor"].as_str().ok_or("Missing cursor anchor")?;
        if anchor.len() > 172 {
            return Err("Cursor anchor exceeds 128 bytes".into());
        }
        let anchor = STANDARD.decode(anchor)?;
        if anchor.len() > 128 {
            return Err("Cursor anchor exceeds 128 bytes".into());
        }
        let encoded = request["data"]
            .as_str()
            .ok_or("Missing complete JSONL records")?;
        if encoded.len() > (MAX_RECORD as usize).div_ceil(3) * 4 {
            return Err("Import batch exceeds 16 MiB".into());
        }
        let data = STANDARD.decode(encoded)?;
        let reconcile_only = request["reconcile"].as_bool().unwrap_or(false);
        if reconcile_only && !data.is_empty() {
            return Err("A source reconciliation must not replay history".into());
        }
        if data.len() as u64 > MAX_RECORD || !data.is_empty() && data.last() != Some(&b'\n') {
            return Err("Send complete JSONL records in a batch of at most 16 MiB".into());
        }
        let next = offset
            .checked_add(data.len() as u64)
            .ok_or("Invalid import offset")?;
        if next > observed || observed > source.length {
            return Err("Observed source length does not cover the imported records".into());
        }
        let mut records = Vec::new();
        let mut position = offset;
        for line in data.split_inclusive(|byte| *byte == b'\n') {
            if records.len() >= BATCH_RECORDS
                || records.len() > 0 && data.len() as u64 > BATCH_BYTES
            {
                return Err(
                    "Import at most 128 records and 8 MiB per batch, or one record up to 16 MiB"
                        .into(),
                );
            }
            let record: Value = serde_json::from_slice(line).map_err(|_| {
                format!("Invalid JSON at byte {position}; this batch was not committed")
            })?;
            records.push((position, line, record));
            position += line.len() as u64;
        }
        // Remote reads and JSON decoding have finished before taking the writer.
        let tx = self
            .db
            .transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let (saved_key, saved) = source.saved(&tx)?;
        let mut cursor = saved.unwrap_or_else(|| source.empty_cursor());
        let target =
            reconciliation_target(&tx, &cursor, source.provider, source.node, source.node)?;
        let stopped_before = bound(&tx, &cursor)?;
        if stopped_before && target.is_none() && !reconcile_only {
            return Ok(
                json!({"threadId":cursor.thread,"records":0,"messages":0,"offset":cursor.offset,"hasMore":false,"stopped":true}),
            );
        }
        source.validate(&cursor)?;
        if cursor.offset != offset || cursor.anchor != anchor {
            return Err("The import cursor changed; prepare this source again".into());
        }
        if observed < cursor.length {
            return Err("Observed source length moved behind the saved cursor".into());
        }
        let changed = if let Some(target) = target {
            execution::reconcile_import_project(
                &tx,
                cursor.thread.as_deref().ok_or("Missing imported thread")?,
                &target,
            )?
        } else {
            false
        };
        if stopped_before && !data.is_empty() {
            return Err("A bound source reconciliation must not replay history".into());
        }
        if stopped_before || reconcile_only || changed && data.is_empty() {
            // A verified move does not acknowledge unread appended/partial
            // records or change the native owner's immutable resume cursor.
            tx.commit()?;
            return Ok(
                json!({"threadId":cursor.thread,"records":0,"messages":0,"offset":cursor.offset,"hasMore":!stopped_before && cursor.offset<source.length,"stopped":stopped_before,"changed":changed}),
            );
        }
        let mut messages = 0;
        let mut imported_model = None;
        let mut stopped = false;
        for (position, line, record) in &records {
            cursor.offset = *position;
            stopped = project_record(
                &tx,
                source.provider,
                record,
                Path::new(source.path),
                source.node,
                source.node,
                source.modified,
                &mut cursor,
                &mut messages,
                &mut imported_model,
            )?;
            if stopped {
                break;
            }
            cursor
                .anchor
                .extend_from_slice(&line[line.len().saturating_sub(128)..]);
            if cursor.anchor.len() > 128 {
                cursor.anchor.drain(..cursor.anchor.len() - 128);
            }
        }
        cursor.offset = next;
        if let Some(id) = &cursor.thread {
            if let Some((model, effort)) = imported_model {
                tx.execute("UPDATE imported_sessions SET reference=json_set(reference,'$.model',json_object('id',?2)) WHERE thread_id=?1 AND reference IS NOT NULL",params![id,model])?;
                tx.execute("UPDATE threads SET model=?2,effort=?3 WHERE id=?1 AND model_override=0 AND NOT EXISTS(SELECT 1 FROM executions WHERE thread_id=?1) AND (model IS NOT ?2 OR effort IS NOT ?3)",params![id,model,effort])?;
            }
            if !records.is_empty() {
                tx.execute(
                    "UPDATE threads SET updated_at=max(updated_at,?2) WHERE id=?1",
                    params![id, source.modified],
                )?;
            }
            tx.execute(
                "UPDATE imported_sessions SET ready=?2 WHERE thread_id=?1",
                params![id, next == source.length],
            )?;
        }
        if saved_key != source.key {
            tx.execute(
                "UPDATE imports SET path=?2 WHERE path=?1",
                params![saved_key, source.key],
            )?;
        }
        tx.execute("INSERT INTO imports(path,provider,device,inode,offset,length,modified,nanos,anchor,thread_id,title_set,source_length) VALUES(?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11,?12) ON CONFLICT(path) DO UPDATE SET offset=excluded.offset,length=excluded.length,modified=excluded.modified,nanos=excluded.nanos,anchor=excluded.anchor,thread_id=excluded.thread_id,title_set=excluded.title_set,source_length=excluded.source_length",params![source.key,source.provider,source.device as i64,source.inode as i64,next as i64,observed as i64,source.modified,source.nanos,cursor.anchor,cursor.thread,cursor.title_set,source.length as i64])?;
        tx.commit()?;
        Ok(
            json!({"threadId":cursor.thread,"records":records.len(),"messages":messages,"offset":next,"hasMore":!stopped && observed<source.length,"stopped":stopped,"changed":changed}),
        )
    }
    pub(super) fn import(&mut self, request: &Value) -> Result<Value> {
        let provider = string(request, "provider")?;
        if !["codex", "claude"].contains(&provider) {
            return Err("Unknown provider".into());
        }
        let owner = request["ownerNodeId"].as_str().unwrap_or("");
        if owner.len() > 256
            || owner.chars().any(char::is_control)
            || request
                .get("ownerNodeId")
                .is_some_and(|value| !value.is_string())
        {
            return Err("Invalid local history owner identity".into());
        }
        let path = std::fs::canonicalize(string(request, "path")?)?;
        let path_string = path.to_str().ok_or("Source path must be UTF-8")?;
        let mut file = File::open(&path)?;
        // Other importer processes must not replay an older cursor over newer data.
        let tx = self
            .db
            .transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let meta = file.metadata()?;
        if !meta.is_file() {
            return Err("Import requires a regular JSONL file".into());
        }
        let mut saved_key = path_string.to_owned();
        let mut saved = saved_cursor(&tx, path_string, provider)?;
        if saved.is_none() {
            let renamed: Option<String>=tx.query_row("SELECT path FROM imports WHERE provider=?1 AND device=?2 AND inode=?3 AND substr(path,1,1)='/' ORDER BY rowid DESC LIMIT 1",params![provider,meta.dev() as i64,meta.ino() as i64],|r|r.get(0)).optional()?;
            if let Some(key) = renamed {
                saved = saved_cursor(&tx, &key, provider)?;
                saved_key = key;
            }
        }
        let mut bytes_read = 0;
        let mut changed = false;
        let mut cursor = if let Some(c) = saved {
            if let Some(target) = reconciliation_target(&tx, &c, provider, "", owner)? {
                bytes_read +=
                    verify_local_reconciliation(&tx, &mut file, &path, provider, owner, &c)?;
                changed = execution::reconcile_import_project(
                    &tx,
                    c.thread.as_deref().ok_or("Missing imported thread")?,
                    &target,
                )?;
            }
            if bound(&tx, &c)? {
                tx.commit()?;
                return Ok(
                    json!({"threadId":c.thread,"records":0,"messages":0,"bytesRead":bytes_read,"offset":c.offset,"hasMore":false,"stopped":true,"changed":changed}),
                );
            }
            if c.device != meta.dev() || c.inode != meta.ino() || meta.len() < c.length {
                return Err("Source was replaced or truncated; existing history was preserved. Import the replacement into a new index.".into());
            }
            // Older indexes did not retain the raw resume identity. Read only the bounded
            // source prefix once; never reconstruct a provider ID from a display ID.
            if let Some(id) = &c.thread
                && !tx.query_row(
                    "SELECT EXISTS(SELECT 1 FROM imported_sessions WHERE thread_id=?1)",
                    [id],
                    |r| r.get::<_, bool>(0),
                )?
            {
                let mut prefix = BufReader::new(file.by_ref().take(BATCH_BYTES));
                let mut line = Vec::new();
                for _ in 0..BATCH_RECORDS {
                    line.clear();
                    let read = prefix.read_until(b'\n', &mut line)?;
                    bytes_read += read as u64;
                    if read == 0 || line.last() != Some(&b'\n') {
                        break;
                    }
                    let record: Value = serde_json::from_slice(&line)?;
                    if let Some((found, cwd, parent)) = identity(provider, &record, &path) {
                        if &found != id {
                            return Err(
                                "Imported source no longer matches its saved identity".into()
                            );
                        }
                        remember_session(&tx, provider, id, cwd, parent.as_deref(), &record, "")?;
                        break;
                    }
                }
            }
            backfill_model(&tx, &c.thread)?;
            // A complete unchanged source, including a pending partial line, needs no reads.
            if saved_key == path_string
                && meta.len() == c.length
                && meta.mtime() == c.modified
                && meta.mtime_nsec() == c.nanos
            {
                tx.commit()?;
                return Ok(
                    json!({"threadId":c.thread,"records":0,"messages":0,"bytesRead":bytes_read,"offset":c.offset,"hasMore":false,"changed":changed}),
                );
            }
            file.seek(SeekFrom::Start(c.offset - c.anchor.len() as u64))?;
            let mut anchor = vec![0; c.anchor.len()];
            file.read_exact(&mut anchor)?;
            bytes_read += anchor.len() as u64;
            if anchor != c.anchor {
                return Err("Source changed before its saved cursor; existing history was preserved. Import the replacement into a new index.".into());
            }
            c
        } else {
            Cursor {
                device: meta.dev(),
                inode: meta.ino(),
                offset: 0,
                length: 0,
                source_length: 0,
                modified: 0,
                nanos: 0,
                anchor: Vec::new(),
                thread: None,
                title_set: false,
            }
        };
        file.seek(SeekFrom::Start(cursor.offset))?;
        // Snapshot the length so an actively growing log cannot monopolize this call.
        let mut reader = BufReader::with_capacity(64 * 1024, file.take(meta.len() - cursor.offset));
        let start = cursor.offset;
        let mut records = 0;
        let mut messages = 0;
        let mut pending = false;
        let mut imported_model = None;
        let mut stopped = false;
        let mut line = Vec::new();
        while records < BATCH_RECORDS && cursor.offset - start < BATCH_BYTES {
            line.clear();
            let size = reader
                .by_ref()
                .take(MAX_RECORD + 1)
                .read_until(b'\n', &mut line)?;
            bytes_read += size as u64;
            if size == 0 {
                break;
            }
            if size as u64 > MAX_RECORD {
                return Err(format!("Record at byte {} exceeds 16 MiB", cursor.offset).into());
            }
            if line.last() != Some(&b'\n') {
                pending = true;
                break;
            }
            let record: Value = serde_json::from_slice(&line).map_err(|_| {
                format!(
                    "Invalid JSON at byte {}; this batch was not committed",
                    cursor.offset
                )
            })?;
            stopped = project_record(
                &tx,
                provider,
                &record,
                &path,
                "",
                owner,
                meta.mtime(),
                &mut cursor,
                &mut messages,
                &mut imported_model,
            )?;
            cursor.offset += size as u64;
            cursor
                .anchor
                .extend_from_slice(&line[line.len().saturating_sub(128)..]);
            if cursor.anchor.len() > 128 {
                cursor.anchor.drain(..cursor.anchor.len() - 128);
            }
            records += 1;
            if stopped {
                break;
            }
        }
        // length represents bytes examined, not bytes present when a bounded batch stopped.
        let more = !stopped && !pending && cursor.offset < meta.len();
        let observed = if more { cursor.offset } else { meta.len() };
        if let Some(id) = &cursor.thread
            && records > 0
        {
            // Publish once per bounded batch. A host choice is authoritative over imported logs.
            if let Some((model, effort)) = imported_model {
                tx.execute("UPDATE imported_sessions SET reference=json_set(reference,'$.model',json_object('id',?2)) WHERE thread_id=?1 AND reference IS NOT NULL",params![id,model])?;
                tx.execute("UPDATE threads SET model=?2,effort=?3 WHERE id=?1 AND model_override=0 AND NOT EXISTS(SELECT 1 FROM executions WHERE thread_id=?1) AND (model IS NOT ?2 OR effort IS NOT ?3)", params![id,model,effort])?;
            }
            tx.execute(
                "UPDATE threads SET updated_at=max(updated_at,?2) WHERE id=?1",
                params![id, meta.mtime()],
            )?;
        }
        if saved_key != path_string {
            tx.execute(
                "UPDATE imports SET path=?2 WHERE path=?1",
                params![saved_key, path_string],
            )?;
        }
        tx.execute("INSERT INTO imports(path,provider,device,inode,offset,length,modified,nanos,anchor,thread_id,title_set) VALUES(?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11) ON CONFLICT(path) DO UPDATE SET offset=excluded.offset,length=excluded.length,modified=excluded.modified,nanos=excluded.nanos,anchor=excluded.anchor,thread_id=excluded.thread_id,title_set=excluded.title_set",params![path_string,provider,cursor.device as i64,cursor.inode as i64,cursor.offset as i64,observed as i64,meta.mtime(),meta.mtime_nsec(),cursor.anchor,cursor.thread,cursor.title_set])?;
        tx.commit()?;
        Ok(
            json!({"threadId":cursor.thread,"records":records,"messages":messages,"bytesRead":bytes_read,"offset":cursor.offset,"hasMore":more,"stopped":stopped,"changed":changed}),
        )
    }
}

fn owned_identity<'a>(
    provider: &str,
    record: &'a Value,
    path: &Path,
    node: &str,
) -> Option<(String, &'a str, Option<String>)> {
    identity(provider, record, path).map(|(id, cwd, parent)| {
        let owned = |id| {
            if node.is_empty() {
                id
            } else {
                format!("remote:thread:{}", json!([node, id]))
            }
        };
        (owned(id), cwd, parent.map(owned))
    })
}

fn native_thread(
    db: &Connection,
    owner: &str,
    provider: &str,
    raw: &str,
    child: Option<&str>,
    parent: Option<&str>,
) -> Result<Option<String>> {
    let mut matches = Vec::new();
    if child.is_none() {
        matches = db.prepare_cached("SELECT thread_id FROM executions WHERE node_id=?1 AND coalesce(json_extract(state,'$.session.provider'),json_extract(launch,'$.resume.provider'))=?2 AND coalesce(json_extract(state,'$.session.id'),json_extract(launch,'$.resume.id'))=?3 LIMIT 2")?.query_map(params![owner,provider,raw],|r|r.get::<_,String>(0))?.collect::<rusqlite::Result<_>>()?;
    }
    if provider == "codex" || child.is_some() {
        let children=db.prepare_cached("SELECT s.child_id FROM execution_subagents s JOIN executions e ON e.thread_id=s.thread_id JOIN threads t ON t.id=e.thread_id WHERE s.provider_id=?3 AND e.node_id=?1 AND t.provider=?2 AND (?4 IS NULL OR CASE WHEN ?2='claude' THEN coalesce(json_extract(e.state,'$.session.id'),json_extract(e.launch,'$.resume.id')) ELSE s.parent_provider_id END=?4) LIMIT 2")?.query_map(params![owner,provider,child.unwrap_or(raw),if child.is_some() { Some(raw) } else {parent}],|r|r.get::<_,String>(0))?.collect::<rusqlite::Result<Vec<_>>>()?;
        matches.extend(children);
    }
    matches.sort();
    matches.dedup();
    if matches.len() > 1 {
        return Err(
            "This owner provider session has multiple native bindings; history was not merged"
                .into(),
        );
    }
    Ok(matches.pop())
}

fn project_record(
    tx: &rusqlite::Transaction<'_>,
    provider: &str,
    record: &Value,
    path: &Path,
    node: &str,
    owner: &str,
    modified: i64,
    cursor: &mut Cursor,
    messages: &mut usize,
    imported_model: &mut Option<(String, Option<String>)>,
) -> Result<bool> {
    let mut identity = owned_identity(provider, record, path, node);
    if let Some((id, _, parent)) = &mut identity {
        // Preserve an existing import's identity. A late native confirmation
        // does not authorize moving its history, draft or user metadata.
        if cursor.thread.as_deref() != Some(id) {
            let raw = if provider == "codex" {
                record["payload"]["id"].as_str()
            } else {
                record["sessionId"].as_str()
            }
            .ok_or("Missing provider session identity")?;
            let child = (provider == "claude")
                .then(|| claude_child(record, path))
                .flatten();
            let raw_parent = if provider == "codex" {
                record["payload"]["source"]["subagent"]["thread_spawn"]["parent_thread_id"].as_str()
            } else {
                child.map(|_| raw)
            };
            if let Some(found) = native_thread(tx, owner, provider, raw, child, raw_parent)? {
                *id = found;
            }
            if let Some(raw_parent) = raw_parent
                && let Some(found) = native_thread(tx, owner, provider, raw_parent, None, None)?
            {
                *parent = Some(found);
            }
        }
    }
    if let (Some(existing), Some((found, _, _))) = (&cursor.thread, &identity)
        && existing != found
    {
        return Err(format!(
            "Session identity changed at byte {}; this batch was not committed",
            cursor.offset
        )
        .into());
    }
    if cursor.thread.is_none()
        && let Some((id, cwd, parent)) = identity
    {
        if tx.query_row(
            "SELECT EXISTS(SELECT 1 FROM executions WHERE thread_id=?1)",
            [&id],
            |r| r.get::<_, bool>(0),
        )? {
            cursor.thread = Some(id);
            return Ok(true);
        }
        if !node.is_empty() && !Path::new(cwd).is_absolute() {
            return Err("Imported working directory must be absolute on its owning machine".into());
        }
        if !node.is_empty()
            && tx.query_row(
                "SELECT EXISTS(SELECT 1 FROM imports WHERE thread_id=?1)",
                [&id],
                |r| r.get::<_, bool>(0),
            )?
        {
            return Err("This owner session already belongs to a different history file; existing history was preserved.".into());
        }
        let existing_project: Option<String> = tx
            .query_row("SELECT project_id FROM threads WHERE id=?1", [&id], |r| {
                r.get(0)
            })
            .optional()?;
        let project = if let Some(project) = existing_project {
            cursor.title_set = true;
            project
        } else if node.is_empty() {
            let configured = if owner.is_empty() {
                None
            } else {
                tx.query_row("SELECT project_id FROM execution_targets WHERE node_id=?1 AND cwd=?2 AND local_files=1 ORDER BY available DESC,project_id LIMIT 1", params![owner,cwd], |r| r.get::<_,String>(0)).optional()?
            };
            configured.unwrap_or_else(|| format!("local:{cwd}"))
        } else {
            tx.query_row("SELECT project_id FROM execution_targets WHERE node_id=?1 AND cwd=?2 ORDER BY available DESC,project_id LIMIT 1", params![node,cwd], |r| r.get::<_,String>(0)).optional()?.unwrap_or_else(|| format!("remote:project:{}", json!([node,cwd])))
        };
        let title = Path::new(cwd)
            .file_name()
            .and_then(|s| s.to_str())
            .unwrap_or(cwd);
        tx.execute("INSERT INTO projects(id,title,path,environment,workspace) VALUES(?1,?2,?3,?4,0) ON CONFLICT(id) DO NOTHING", params![project,title,cwd,node])?;
        tx.execute("INSERT INTO threads(id,project_id,title,provider,status,updated_at,parent_id,workspace) VALUES(?1,?2,?3,?4,'idle',?5,?6,0) ON CONFLICT(id) DO NOTHING", params![id,project,format!("{} conversation",if provider=="codex" {"Codex"} else {"Claude"}),provider,modified,parent])?;
        remember_session(tx, provider, &id, cwd, parent.as_deref(), record, node)?;
        cursor.thread = Some(id);
    }
    if let Some(id) = &cursor.thread {
        let configuration = if provider == "codex" && record["type"] == "turn_context" {
            Some((&record["payload"]["model"], &record["payload"]["effort"]))
        } else if provider == "claude"
            && record["type"] == "assistant"
            && record["parent_tool_use_id"].is_null()
        {
            Some((&record["message"]["model"], &record["effort"]))
        } else {
            None
        };
        if let Some((model, effort)) = configuration
            && let Some(model) = model
                .as_str()
                .filter(|s| !s.is_empty() && !s.starts_with('<'))
        {
            *imported_model = Some((model.to_owned(), effort.as_str().map(str::to_owned)));
        }
        if provider == "claude"
            && record["type"] == "custom-title"
            && let Some(title) = record["customTitle"].as_str().filter(|s| !s.is_empty())
        {
            tx.execute(
                "UPDATE threads SET title=?2 WHERE id=?1",
                params![id, short_title(title)],
            )?;
            cursor.title_set = true;
        }
        if record["type"] == "session_meta" || record["type"] == "system" {
            tx.execute("UPDATE threads SET sidebar_at=coalesce(unixepoch(?2),sidebar_at) WHERE id=?1 AND NOT EXISTS(SELECT 1 FROM messages WHERE thread_id=?1 AND kind='user')",params![id,record["timestamp"].as_str()])?;
        }
        for (index, (kind, text)) in items(provider, record).into_iter().enumerate() {
            let timestamp: Option<i64> = tx.query_row(
                "SELECT unixepoch(?1)",
                [record["timestamp"].as_str()],
                |r| r.get(0),
            )?;
            if text.is_empty() {
                continue;
            }
            if !cursor.title_set && kind == "user" && !context_message(&text) {
                tx.execute(
                    "UPDATE threads SET title=?2 WHERE id=?1",
                    params![id, short_title(&text)],
                )?;
                cursor.title_set = true;
            }
            let native_id = if provider == "claude" {
                record["uuid"].as_str()
            } else {
                record["payload"]["id"].as_str()
            };
            let item_id = native_id
                .map(|s| format!("history:id:{s}:{index}"))
                .unwrap_or_else(|| format!("history:offset:{}:{index}", cursor.offset));
            let block = if provider == "codex" {
                &record["payload"]
            } else {
                record["message"]["content"]
                    .as_array()
                    .and_then(|blocks| {
                        blocks
                            .iter()
                            .filter(|b| {
                                matches!(
                                    b["type"].as_str(),
                                    Some(
                                        "text" | "thinking" | "tool_use" | "tool_result" | "image"
                                    )
                                )
                            })
                            .nth(index)
                    })
                    .unwrap_or(&Value::Null)
            };
            let call = block["call_id"]
                .as_str()
                .or(block["tool_use_id"].as_str())
                .or_else(|| {
                    (block["type"] == "tool_use")
                        .then(|| block["id"].as_str())
                        .flatten()
                });
            let item_id = if kind == "tool" {
                call.map(|id| format!("history:tool:{id}"))
                    .unwrap_or(item_id)
            } else {
                item_id
            };
            let output = matches!(
                block["type"].as_str(),
                Some("function_call_output" | "custom_tool_call_output" | "tool_result")
            );
            let tool_name = block["name"].as_str();
            let input = block
                .get("input")
                .or(block.get("arguments"))
                .map(|value| match value {
                    Value::String(s) => s.clone(),
                    value => value.to_string(),
                });
            tx.execute("INSERT INTO messages(thread_id,item_id,kind,text,text_chars,created_at,completed_at,tool_name,tool_input,status) VALUES(?1,?2,?3,?4,?5,?6,CASE WHEN ?9 THEN ?6 END,?7,?8,?10)
                ON CONFLICT(thread_id,item_id) DO UPDATE SET kind=excluded.kind,text=excluded.text,text_chars=excluded.text_chars,
                completed_at=coalesce(excluded.completed_at,messages.completed_at),tool_name=coalesce(excluded.tool_name,messages.tool_name),tool_input=coalesce(excluded.tool_input,messages.tool_input),status=excluded.status,revision=messages.revision+1",
                params![id,item_id,kind,text,text.chars().count() as i64,timestamp,tool_name,input,output,if block["is_error"]==true {"failed"} else if output {"completed"} else {""}])?;
            *messages += 1;
        }
    } else if !items(provider, record).is_empty() {
        return Err(format!(
            "Missing session identity or working directory at byte {}",
            cursor.offset
        )
        .into());
    }
    Ok(false)
}

fn remember_session(
    tx: &rusqlite::Transaction<'_>,
    provider: &str,
    id: &str,
    cwd: &str,
    parent: Option<&str>,
    record: &Value,
    node: &str,
) -> Result<()> {
    let raw = if provider == "codex" {
        record["payload"]["id"].as_str()
    } else {
        record["sessionId"].as_str()
    };
    let reference = raw
        .filter(|_| provider != "claude" || parent.is_none())
        .map(|id| json!({"provider":provider,"id":id,"path":null}).to_string());
    tx.execute("INSERT INTO imported_sessions(thread_id,cwd,reference,node_id,ready) VALUES(?1,?2,?3,?4,?5) ON CONFLICT(thread_id) DO NOTHING",params![id,cwd,reference,node,node.is_empty()])?;
    if Path::new(cwd).is_absolute() {
        tx.execute("INSERT INTO execution_targets(project_id,host,node_id,cwd,repository,local_files) SELECT project_id,?3,?4,?2,'',?5 FROM threads WHERE id=?1 ON CONFLICT(project_id) DO NOTHING",params![id,cwd,if node.is_empty() { "local" } else { node },node,node.is_empty()])?;
    }
    Ok(())
}

fn identity<'a>(
    provider: &str,
    record: &'a Value,
    path: &Path,
) -> Option<(String, &'a str, Option<String>)> {
    if provider == "codex" {
        if record["type"] != "session_meta" {
            return None;
        }
        let meta = &record["payload"];
        let id = meta["id"].as_str()?;
        let cwd = meta["cwd"].as_str()?;
        let parent = meta["source"]["subagent"]["thread_spawn"]["parent_thread_id"]
            .as_str()
            .map(|s| format!("codex:{s}"));
        Some((format!("codex:{id}"), cwd, parent))
    } else {
        let id = record["sessionId"].as_str()?;
        let cwd = record["cwd"].as_str()?;
        // Claude subagent files share their parent's sessionId; never mix those messages.
        let child = claude_child(record, path);
        if let Some(child) = child {
            Some((
                format!("claude:{id}:agent:{child}"),
                cwd,
                Some(format!("claude:{id}")),
            ))
        } else {
            Some((format!("claude:{id}"), cwd, None))
        }
    }
}

fn claude_child<'a>(record: &'a Value, path: &'a Path) -> Option<&'a str> {
    record["agentId"].as_str().or_else(|| {
        (path.parent()?.file_name()? == "subagents")
            .then(|| path.file_stem()?.to_str()?.strip_prefix("agent-"))
            .flatten()
    })
}

fn context_message(text: &str) -> bool {
    let text = text.trim_start();
    [
        "# AGENTS.md instructions",
        "<environment_context>",
        "<INSTRUCTIONS>",
        "<permissions instructions>",
        "<turn_aborted>",
        "<system-reminder>",
    ]
    .iter()
    .any(|prefix| text.starts_with(prefix))
}

// Repair only importer-generated context titles. Read a bounded prefix of the
// first user records; leave message bodies, custom titles, and execution IDs alone.
pub(super) fn repair_context_titles(tx: &rusqlite::Transaction<'_>) -> Result<()> {
    let mut stmt = tx.prepare("SELECT t.id,t.title,t.provider FROM threads t JOIN imports i ON i.thread_id=t.id WHERE NOT EXISTS(SELECT 1 FROM executions e WHERE e.thread_id=t.id)")?;
    let candidates = stmt
        .query_map([], |r| {
            Ok((
                r.get::<_, String>(0)?,
                r.get::<_, String>(1)?,
                r.get::<_, String>(2)?,
            ))
        })?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    let mut messages = tx.prepare("SELECT substr(text,1,16384) FROM messages WHERE thread_id=?1 AND kind='user' ORDER BY seq LIMIT 64")?;
    for (id, title, provider) in candidates {
        if !context_message(&title) {
            continue;
        }
        let mut rows = messages.query([&id])?;
        let mut replacement = None;
        let mut original = None;
        while let Some(row) = rows.next()? {
            let text: String = row.get(0)?;
            if original.is_none() {
                original = Some(short_title(&text));
            }
            if !text.trim().is_empty() && !context_message(&text) {
                replacement = Some(short_title(&text));
                break;
            }
        }
        if original.as_deref() != Some(title.as_str()) {
            continue;
        }
        let title_set = replacement.is_some();
        let title = replacement.unwrap_or_else(|| {
            format!(
                "{} conversation",
                if provider == "codex" {
                    "Codex"
                } else {
                    "Claude"
                }
            )
        });
        tx.execute(
            "UPDATE threads SET title=?2 WHERE id=?1",
            params![id, title],
        )?;
        tx.execute(
            "UPDATE imports SET title_set=?2 WHERE thread_id=?1",
            params![id, title_set],
        )?;
    }
    Ok(())
}

fn short_title(text: &str) -> String {
    text.split_whitespace()
        .flat_map(|word| word.chars().chain(std::iter::once(' ')))
        .take(120)
        .collect::<String>()
        .trim_end()
        .to_owned()
}
fn text(value: &Value) -> String {
    match value {
        Value::Null => String::new(),
        Value::String(s) => s.clone(),
        _ => value.to_string(),
    }
}
fn blocks(value: &Value) -> String {
    if let Some(s) = value.as_str() {
        return s.to_owned();
    }
    value
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(|b| {
            b["text"].as_str().map(str::to_owned).or_else(|| {
                matches!(b["type"].as_str(), Some("image" | "input_image"))
                    .then(|| "[Image attachment]".into())
            })
        })
        .collect::<Vec<_>>()
        .join("\n")
}
fn items(provider: &str, record: &Value) -> Vec<(&'static str, String)> {
    if provider == "codex" {
        // event_msg repeats response_item messages and must not create duplicate rows.
        if record["type"] != "response_item" {
            return Vec::new();
        }
        let p = &record["payload"];
        let item = match p["type"].as_str().unwrap_or("") {
            "message" if p["role"] == "user" => ("user", blocks(&p["content"])),
            "message" if p["role"] == "assistant" => ("assistant", blocks(&p["content"])),
            "reasoning" => ("reasoning", blocks(&p["summary"])),
            "function_call" | "custom_tool_call" => (
                "tool",
                format!(
                    "{}\n{}",
                    p["name"].as_str().unwrap_or("Tool"),
                    text(
                        p.get("arguments")
                            .or(p.get("input"))
                            .unwrap_or(&Value::Null)
                    )
                ),
            ),
            "function_call_output" | "custom_tool_call_output" => ("tool", text(&p["output"])),
            "web_search_call" => ("tool", text(&p["action"])),
            _ => return Vec::new(),
        };
        return vec![item];
    }
    // Forwarded child results are not parent assistant messages.
    if !record["parent_tool_use_id"].is_null() {
        return Vec::new();
    }
    let role = match record["type"].as_str() {
        Some("user") => "user",
        Some("assistant") => "assistant",
        _ => return Vec::new(),
    };
    let content = &record["message"]["content"];
    if let Some(s) = content.as_str() {
        return vec![(role, s.to_owned())];
    }
    content
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(|b| {
            Some(match b["type"].as_str()? {
                "text" => (role, text(&b["text"])),
                "thinking" => ("reasoning", text(&b["thinking"])),
                "tool_use" => (
                    "tool",
                    format!(
                        "{}\n{}",
                        b["name"].as_str().unwrap_or("Tool"),
                        text(&b["input"])
                    ),
                ),
                "tool_result" => (
                    "tool",
                    if b["content"].is_array() {
                        blocks(&b["content"])
                    } else {
                        text(&b["content"])
                    },
                ),
                "image" => (role, "[Image attachment]".into()),
                _ => return None,
            })
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write;
    use std::path::PathBuf;
    use std::sync::atomic::{AtomicU64, Ordering};

    struct Fixture(PathBuf);
    impl Fixture {
        fn new() -> Self {
            static NEXT: AtomicU64 = AtomicU64::new(0);
            let path = Path::new(env!("CARGO_MANIFEST_DIR")).join(format!(
                "../.build/import-tests/{}-{}",
                std::process::id(),
                NEXT.fetch_add(1, Ordering::Relaxed)
            ));
            std::fs::create_dir_all(&path).unwrap();
            Self(path)
        }
        fn path(&self, name: &str) -> PathBuf {
            self.0.join(name)
        }
        fn append(&self, name: &str, text: &str) {
            std::fs::create_dir_all(self.path(name).parent().unwrap()).unwrap();
            let mut file = std::fs::OpenOptions::new()
                .create(true)
                .append(true)
                .open(self.path(name))
                .unwrap();
            file.write_all(text.as_bytes()).unwrap();
        }
        fn record(&self, name: &str, value: Value) {
            self.append(name, &format!("{value}\n"));
        }
        fn import(&self, store: &mut Store, provider: &str, name: &str) -> Result<Value> {
            store.call(&json!({"op":"import","provider":provider,"path":self.path(name)}))
        }
    }
    impl Drop for Fixture {
        fn drop(&mut self) {
            std::fs::remove_dir_all(&self.0).unwrap();
        }
    }
    fn header(id: &str) -> Value {
        json!({"type":"session_meta","payload":{"id":id,"cwd":"/work/native"}})
    }
    fn message(role: &str, text: &str) -> Value {
        json!({"type":"response_item","payload":{"type":"message","role":role,"content":[{"type":"output_text","text":text}]}})
    }
    fn count(store: &mut Store) -> Value {
        store.call(&json!({"op":"stats"})).unwrap()["messages"].clone()
    }

    #[test]
    fn imported_history_stays_hidden_until_explicitly_opened() {
        let fixture = Fixture::new();
        fixture.record("chat.jsonl", header("past"));
        fixture.record("chat.jsonl", message("user", "# AGENTS.md instructions for /work/native\n<INSTRUCTIONS>Be careful</INSTRUCTIONS>"));
        fixture.record(
            "chat.jsonl",
            message(
                "user",
                "<environment_context>cwd=/work/native</environment_context>",
            ),
        );
        fixture.record("chat.jsonl", message("user", "Fix the native window"));
        let mut store = Store::open(Path::new(":memory:")).unwrap();
        fixture.import(&mut store, "codex", "chat.jsonl").unwrap();
        assert_eq!(
            store
                .call(&json!({"op":"projects","workspace":true}))
                .unwrap()["items"],
            json!([])
        );
        let hits = store
            .call(&json!({"op":"searchThreads","query":"native window"}))
            .unwrap();
        assert_eq!(hits["items"], json!([]));
        let id = "codex:past";
        let detail = store.call(&json!({"op":"thread","id":id})).unwrap();
        assert_eq!(detail["thread"]["title"], "Fix the native window");
        let project = detail["thread"]["projectId"].as_str().unwrap();
        assert_eq!(
            store
                .call(&json!({"op":"threads","projectId":project,"workspace":true}))
                .unwrap()["items"],
            json!([])
        );
        let before = count(&mut store);
        let revision = store
            .call(&json!({"op":"projects","workspace":true}))
            .unwrap()["revision"]
            .clone();
        store.call(&json!({"op":"executionTargets","items":[{"id":project,"host":"local","node_id":"local-node","cwd":"/work/native","title":"Configured project","local":true}]})).unwrap();
        let changes = store
            .call(&json!({"op":"projectChanges","workspace":true,"afterRevision":revision}))
            .unwrap();
        assert!(
            changes["items"]
                .as_array()
                .unwrap()
                .iter()
                .any(|item| item["project"]["id"] == project && item["matches"] == true)
        );
        assert_eq!(
            store
                .call(&json!({"op":"threads","projectId":project,"workspace":true}))
                .unwrap()["items"],
            json!([])
        );
        store.call(&json!({"op":"openThread","id":id})).unwrap();
        assert_eq!(
            store
                .call(&json!({"op":"projects","workspace":true}))
                .unwrap()["items"]
                .as_array()
                .unwrap()
                .len(),
            1
        );
        assert_eq!(
            store
                .call(&json!({"op":"threads","projectId":project,"workspace":true}))
                .unwrap()["items"][0]["id"],
            id
        );
        assert_eq!(count(&mut store), before);
        assert_eq!(
            store
                .db
                .query_row("SELECT count(*) FROM executions", [], |r| r
                    .get::<_, i64>(0))
                .unwrap(),
            0
        );
        fixture.record(
            "chat.jsonl",
            message("assistant", "Preserve opened history through live import"),
        );
        fixture.import(&mut store, "codex", "chat.jsonl").unwrap();
        assert_eq!(
            store
                .call(&json!({"op":"threads","projectId":project,"workspace":true}))
                .unwrap()["items"][0]["id"],
            id
        );
    }

    #[test]
    fn migration_preserves_history_and_drafts_and_repairs_context_titles() {
        let fixture = Fixture::new();
        let path = fixture.path("history.db");
        let context =
            "# AGENTS.md instructions for /work/native\n<INSTRUCTIONS>Be careful</INSTRUCTIONS>";
        let mut store = Store::open(&path).unwrap();
        for id in ["past", "draft"] {
            fixture.record(&format!("{id}.jsonl"), header(id));
            fixture.record(&format!("{id}.jsonl"), message("user", context));
            fixture.record(&format!("{id}.jsonl"), message("user", "Repair the layout"));
            fixture
                .import(&mut store, "codex", &format!("{id}.jsonl"))
                .unwrap();
        }
        store
            .db
            .execute("UPDATE threads SET title=?1", [short_title(context)])
            .unwrap();
        store
            .db
            .execute(
                "INSERT INTO drafts SELECT id,'Unsent text' FROM threads WHERE id LIKE '%draft'",
                [],
            )
            .unwrap();
        store.db.execute_batch("DROP TRIGGER project_choice_metadata_update; DROP INDEX workspace_thread_order; DROP INDEX workspace_sidebar_order; DROP INDEX workspace_sidebar_project; DROP INDEX workspace_project_catalog; ALTER TABLE threads DROP COLUMN workspace; ALTER TABLE projects DROP COLUMN workspace;").unwrap();
        let before = count(&mut store);
        drop(store);
        let mut store = Store::open(&path).unwrap();
        assert_eq!(count(&mut store), before);
        assert_eq!(
            store
                .db
                .query_row(
                    "SELECT count(*) FROM threads WHERE title='Repair the layout'",
                    [],
                    |r| r.get::<_, i64>(0)
                )
                .unwrap(),
            2
        );
        assert_eq!(
            store
                .db
                .query_row("SELECT count(*) FROM threads WHERE workspace=1", [], |r| {
                    r.get::<_, i64>(0)
                })
                .unwrap(),
            1
        );
        assert_eq!(
            store
                .db
                .query_row("SELECT text FROM drafts", [], |r| r.get::<_, String>(0))
                .unwrap(),
            "Unsent text"
        );
        let id: String = store
            .db
            .query_row("SELECT id FROM threads WHERE workspace=0", [], |r| r.get(0))
            .unwrap();
        store.call(&json!({"op":"openThread","id":id})).unwrap();
        drop(store);
        let store = Store::open(&path).unwrap();
        assert_eq!(
            store
                .db
                .query_row("SELECT count(*) FROM threads WHERE workspace=1", [], |r| {
                    r.get::<_, i64>(0)
                })
                .unwrap(),
            2
        );
    }

    fn remote(node: &str, provider: &str, path: &str, length: usize) -> Value {
        let inode = path.bytes().fold(11_u64, |value, byte| {
            value.wrapping_mul(31).wrapping_add(byte as u64)
        });
        json!({"nodeId":node,"provider":provider,"path":path,"device":7,"inode":inode,"length":length,"modified":123,"nanos":456})
    }
    fn jsonl(records: &[Value]) -> Vec<u8> {
        records
            .iter()
            .flat_map(|record| format!("{record}\n").into_bytes())
            .collect()
    }
    fn prepare(store: &mut Store, source: &Value) -> Value {
        let mut request = source.clone();
        request["op"] = json!("prepareImport");
        store.call(&request).unwrap()
    }
    fn apply(
        store: &mut Store,
        source: &Value,
        cursor: &Value,
        data: &[u8],
        observed: usize,
    ) -> Result<Value> {
        let mut request = source.clone();
        request["op"] = json!("applyImport");
        request["offset"] = cursor["offset"].clone();
        request["anchor"] = cursor["anchor"].clone();
        request["data"] = json!(STANDARD.encode(data));
        request["observedLength"] = json!(observed);
        store.call(&request)
    }

    fn native(store: &mut Store, node: &str, provider: &str, id: &str, raw: &str) {
        store.call(&json!({"op":"executionTargets","items":[{"id":id,"host":"local","node_id":node,"cwd":"/work/native","title":"Native project"}]})).unwrap();
        store.call(&json!({"op":"write","threads":[{"id":id,"projectId":id,"provider":provider,"title":"Native title"}]})).unwrap();
        store
            .call(&json!({"op":"bindExecution","threadId":id,"session":id}))
            .unwrap();
        store.call(&json!({"op":"applyExecutionEvents","threadId":id,"response":{"session":id,"cursor":1,"events":[{"sequence":1,"event":{"Message":{"role":"assistant","text":"Native reply"}}}],"state":{"provider":provider,"session":{"provider":provider,"id":raw},"pending_requests":[]},"phase":"ready"}})).unwrap();
    }

    #[test]
    fn local_and_remote_imports_reuse_their_configured_owner_project() {
        for provider in ["codex", "claude"] {
            let f = Fixture::new();
            let mut store = Store::open(&f.path("index.db")).unwrap();
            store.call(&json!({"op":"executionTargets","items":[
                {"id":"configured-local","host":"local","node_id":"local-owner","cwd":"/work/native","repository":"owner/repo","title":"Local checkout","local":true,"icon":"brand.svg"},
                {"id":"configured-remote","host":"server","node_id":"remote-owner","cwd":"/work/native","repository":"owner/repo","title":"Remote checkout","local":false,"icon":"brand.svg"}
            ]})).unwrap();
            let records = if provider == "codex" {
                vec![header("same"), message("user", "Saved history")]
            } else {
                vec![
                    json!({"type":"user","uuid":"first","sessionId":"same","cwd":"/work/native","message":{"content":"Saved history"}}),
                ]
            };
            for record in &records {
                f.record("session.jsonl", record.clone());
            }
            let local = store.call(&json!({"op":"import","provider":provider,"path":f.path("session.jsonl"),"ownerNodeId":"local-owner"})).unwrap();
            let data = jsonl(&records);
            let source = remote("remote-owner", provider, "/logs/session.jsonl", data.len());
            let cursor = prepare(&mut store, &source);
            let remote = apply(&mut store, &source, &cursor, &data, data.len()).unwrap();
            assert_ne!(local["threadId"], remote["threadId"]);
            for (result, project, local) in [
                (&local, "configured-local", true),
                (&remote, "configured-remote", false),
            ] {
                let page = store
                    .call(&json!({"op":"threads","projectId":project}))
                    .unwrap();
                assert_eq!(
                    page["items"].as_array().unwrap().len(),
                    1,
                    "{provider}: {project}"
                );
                assert_eq!(page["items"][0]["id"], result["threadId"]);
                let detail = store
                    .call(&json!({"op":"thread","id":result["threadId"]}))
                    .unwrap();
                assert_eq!(detail["project"]["id"], project);
                assert_eq!(detail["project"]["localFilesAvailable"], local);
                assert_eq!(detail["project"]["iconSource"]["icon"], "brand.svg");
                let execution = store.call(&json!({"op":"bindExecution","threadId":result["threadId"],"session":format!("resume-{project}")})).unwrap();
                assert_eq!(
                    execution["execution"]["host"],
                    if local { "local" } else { "remote-owner" }
                );
                assert_eq!(execution["execution"]["launch"]["resume"]["id"], "same");
                assert_eq!(execution["execution"]["launch"]["cwd"], "/work/native");
            }
            assert_eq!(store.call(&json!({"op":"stats"})).unwrap()["projects"], 2);
        }
    }
    #[test]
    fn local_import_requires_exact_verified_owner_cwd_and_local_files() {
        for (owner, target_node, cwd, local, matched) in [
            (None, "owner", "/work/native", true, false),
            (Some(""), "owner", "/work/native", true, false),
            (Some("other"), "owner", "/work/native", true, false),
            (Some("owner"), "owner", "/work/other", true, false),
            (Some("owner"), "owner", "/work/native", false, false),
            (Some("owner"), "owner", "/work/native", true, true),
        ] {
            let f = Fixture::new();
            let mut store = Store::open(&f.path("index.db")).unwrap();
            store.call(&json!({"op":"executionTargets","items":[{"id":"configured","host":"local","node_id":target_node,"cwd":cwd,"title":"Configured","local":local}]})).unwrap();
            f.record("session.jsonl", header("saved"));
            let mut request =
                json!({"op":"import","provider":"codex","path":f.path("session.jsonl")});
            if let Some(owner) = owner {
                request["ownerNodeId"] = json!(owner);
            }
            let result = store.call(&request).unwrap();
            let detail = store
                .call(&json!({"op":"thread","id":result["threadId"]}))
                .unwrap();
            assert_eq!(
                detail["project"]["id"],
                if matched {
                    "configured"
                } else {
                    "local:/work/native"
                },
                "{owner:?}/{target_node}/{cwd}/{local}"
            );
            assert_eq!(detail["project"]["localFilesAvailable"], true);
        }
    }
    #[test]
    fn late_local_inventory_preserves_saved_project_draft_and_binding() {
        let f = Fixture::new();
        let mut store = Store::open(&f.path("index.db")).unwrap();
        f.record("old.jsonl", header("old"));
        f.record("old.jsonl", message("user", "Old saved history"));
        let request = json!({"op":"import","provider":"codex","path":f.path("old.jsonl"),"ownerNodeId":"owner"});
        let old = store.call(&request).unwrap()["threadId"].clone();
        store
            .call(&json!({"op":"write","drafts":[{"threadId":old,"text":"Unsent reply"}]}))
            .unwrap();
        store.call(&json!({"op":"executionTargets","items":[{"id":"configured","host":"local","node_id":"owner","cwd":"/work/native","title":"Configured","local":true}]})).unwrap();
        f.record("old.jsonl", message("assistant", "Later history"));
        assert_eq!(store.call(&request).unwrap()["threadId"], old);
        assert_eq!(
            store.call(&json!({"op":"thread","id":old})).unwrap()["project"]["id"],
            "configured"
        );
        assert_eq!(
            store.call(&json!({"op":"draft","threadId":old})).unwrap()["text"],
            "Unsent reply"
        );
        let bound = store
            .call(&json!({"op":"bindExecution","threadId":old,"session":"saved-binding"}))
            .unwrap();
        assert_eq!(store.call(&request).unwrap()["stopped"], true);
        assert_eq!(
            store
                .call(&json!({"op":"threadExecution","threadId":old}))
                .unwrap()["execution"],
            bound["execution"]
        );
        f.record("new.jsonl", header("new"));
        let new = store.call(&json!({"op":"import","provider":"codex","path":f.path("new.jsonl"),"ownerNodeId":"owner"})).unwrap();
        assert_eq!(
            store
                .call(&json!({"op":"thread","id":new["threadId"]}))
                .unwrap()["project"]["id"],
            "configured"
        );
    }
    #[test]
    fn local_reconciliation_checks_unchanged_and_bound_sources_without_replaying() {
        for provider in ["codex", "claude"] {
            for is_bound in [false, true] {
                let f = Fixture::new();
                let mut s = Store::open(&f.path("index.db")).unwrap();
                let record = if provider == "codex" {
                    header("old")
                } else {
                    json!({"type":"user","sessionId":"old","cwd":"/work/native","message":{"content":"Original"}})
                };
                f.record("old.jsonl", record);
                let request = json!({"op":"import","provider":provider,"path":f.path("old.jsonl"),"ownerNodeId":"owner"});
                let id = s.call(&request).unwrap()["threadId"].clone();
                s.call(&json!({"op":"write","drafts":[{"threadId":id,"text":"Keep draft"}]}))
                    .unwrap();
                let binding = if is_bound {
                    Some(
                        s.call(&json!({"op":"bindExecution","threadId":id,"session":"bound"}))
                            .unwrap()["execution"]
                            .clone(),
                    )
                } else {
                    None
                };
                let source = s.call(&json!({"op":"importSource","threadId":id})).unwrap();
                let messages = s.call(&json!({"op":"messages","threadId":id})).unwrap();
                let reference: String =
                    s.db.query_row(
                        "SELECT reference FROM imported_sessions WHERE thread_id=?1",
                        [id.as_str().unwrap()],
                        |r| r.get(0),
                    )
                    .unwrap();
                s.call(&json!({"op":"executionTargets","items":[{"id":"configured","host":"local","node_id":"owner","cwd":"/work/native","local":true}]})).unwrap();
                let changed = s.call(&request).unwrap();
                assert_eq!(changed["changed"], true);
                assert_eq!(changed["records"], 0);
                assert_eq!(
                    s.call(&json!({"op":"thread","id":id})).unwrap()["project"]["id"],
                    "configured"
                );
                assert_eq!(
                    s.call(&json!({"op":"importSource","threadId":id})).unwrap(),
                    source
                );
                assert_eq!(
                    s.call(&json!({"op":"messages","threadId":id})).unwrap(),
                    messages
                );
                assert_eq!(
                    s.call(&json!({"op":"draft","threadId":id})).unwrap()["text"],
                    "Keep draft"
                );
                assert_eq!(
                    s.db.query_row(
                        "SELECT reference FROM imported_sessions WHERE thread_id=?1",
                        [id.as_str().unwrap()],
                        |r| r.get::<_, String>(0)
                    )
                    .unwrap(),
                    reference
                );
                if let Some(binding) = binding {
                    assert_eq!(changed["stopped"], true);
                    assert_eq!(
                        s.call(&json!({"op":"threadExecution","threadId":id}))
                            .unwrap()["execution"],
                        binding
                    );
                }
                let unchanged = s.call(&request).unwrap();
                assert_eq!(unchanged["changed"], false);
                assert_eq!(unchanged["bytesRead"], 0);
                s.call(&json!({"op":"executionTargets","items":[],"currentIds":[]}))
                    .unwrap();
                s.call(&json!({"op":"executionTargets","items":[{"id":"other","host":"local","node_id":"owner","cwd":"/work/native","local":true}]})).unwrap();
                assert_eq!(
                    s.call(&request).unwrap()["changed"],
                    false,
                    "A configured project is never reassigned"
                );
            }
        }
    }
    #[test]
    fn local_reconciliation_rejects_changed_identity_cwd_anchor_and_reference_atomically() {
        for change in [
            "identity",
            "cwd",
            "anchor",
            "reference",
            "inode",
            "truncate",
        ] {
            let f = Fixture::new();
            let mut s = Store::open(&f.path("index.db")).unwrap();
            let original = jsonl(&[
                header("old"),
                message("assistant", &"long body ".repeat(100)),
            ]);
            std::fs::write(f.path("old.jsonl"), &original).unwrap();
            let request = json!({"op":"import","provider":"codex","path":f.path("old.jsonl"),"ownerNodeId":"owner"});
            let id = s.call(&request).unwrap()["threadId"].clone();
            s.call(&json!({"op":"bindExecution","threadId":id,"session":"bound"}))
                .unwrap();
            let source = s.call(&json!({"op":"importSource","threadId":id})).unwrap();
            s.call(&json!({"op":"executionTargets","items":[{"id":"configured","host":"local","node_id":"owner","cwd":"/work/native","local":true}]})).unwrap();
            match change {
                "reference" => {
                    s.db.execute(
                        "UPDATE imported_sessions SET reference=json_set(reference,'$.id','wrong')",
                        [],
                    )
                    .unwrap();
                }
                "inode" => {
                    std::fs::rename(f.path("old.jsonl"), f.path("saved.jsonl")).unwrap();
                    std::fs::write(f.path("old.jsonl"), &original).unwrap();
                }
                "truncate" => std::fs::write(f.path("old.jsonl"), b"{}\n").unwrap(),
                _ => {
                    let text = String::from_utf8(original.clone()).unwrap();
                    let changed = match change {
                        "identity" => text.replacen("old", "new", 1),
                        "cwd" => text.replacen("/work/native", "/work/otherx", 1),
                        _ => text.replace("long body", "changedxx"),
                    };
                    std::fs::write(f.path("old.jsonl"), changed).unwrap();
                }
            }
            assert!(s.call(&request).is_err(), "{change}");
            assert_eq!(
                s.call(&json!({"op":"thread","id":id})).unwrap()["project"]["id"],
                "local:/work/native",
                "{change}"
            );
            assert_eq!(
                s.call(&json!({"op":"importSource","threadId":id})).unwrap(),
                source
            );
            assert_eq!(
                s.db.query_row(
                    "SELECT origin_project_id FROM threads WHERE id=?1",
                    [id.as_str().unwrap()],
                    |r| r.get::<_, Option<String>>(0)
                )
                .unwrap(),
                None
            );
        }
    }
    #[test]
    fn local_reconciliation_accepts_a_large_first_claude_identity_record() {
        let f = Fixture::new();
        let mut s = Store::open(&f.path("index.db")).unwrap();
        f.record("large.jsonl",json!({"type":"metadata","sessionId":"large","cwd":"/work/native","padding":"x".repeat(BATCH_BYTES as usize+1)}));
        let request = json!({"op":"import","provider":"claude","path":f.path("large.jsonl"),"ownerNodeId":"owner"});
        s.call(&request).unwrap();
        s.call(&json!({"op":"executionTargets","items":[{"id":"target","host":"local","node_id":"owner","cwd":"/work/native","local":true}]})).unwrap();
        let started = std::time::Instant::now();
        let changed = s.call(&request).unwrap();
        eprintln!(
            "Large Claude identity reconciliation: {:?}, {} bytes read",
            started.elapsed(),
            changed["bytesRead"]
        );
        assert_eq!(changed["changed"], true);
        assert_eq!(changed["messages"], 0);
        assert!(changed["bytesRead"].as_u64().unwrap() <= MAX_RECORD + 128);
        assert_eq!(s.call(&request).unwrap()["bytesRead"], 0);
    }
    #[test]
    fn local_reconciliation_requires_exact_owner_and_each_childs_source() {
        let f = Fixture::new();
        let mut s = Store::open(&f.path("index.db")).unwrap();
        f.record("parent.jsonl", header("parent"));
        let mut child = header("child");
        child["payload"]["source"] =
            json!({"subagent":{"thread_spawn":{"parent_thread_id":"parent"}}});
        f.record("child.jsonl", child);
        let request = |name: &str| json!({"op":"import","provider":"codex","path":f.path(name),"ownerNodeId":"owner"});
        s.call(&request("parent.jsonl")).unwrap();
        s.call(&request("child.jsonl")).unwrap();
        for (node, local, cwd) in [
            ("other", true, "/work/native"),
            ("owner", false, "/work/native"),
            ("owner", true, "/other"),
        ] {
            s.call(&json!({"op":"executionTargets","items":[{"id":"configured","host":"local","node_id":node,"cwd":cwd,"local":local}]})).unwrap();
            assert_eq!(s.call(&request("parent.jsonl")).unwrap()["changed"], false);
        }
        s.call(&json!({"op":"executionTargets","items":[{"id":"configured","host":"local","node_id":"owner","cwd":"/work/native","local":true,"available":false}]})).unwrap();
        assert_eq!(
            s.call(&request("parent.jsonl")).unwrap()["changed"],
            true,
            "Offline targets still own their saved history"
        );
        assert_eq!(
            s.call(&json!({"op":"thread","id":"codex:child"})).unwrap()["project"]["id"],
            "local:/work/native"
        );
        assert_eq!(s.call(&request("child.jsonl")).unwrap()["changed"], true);
        assert_eq!(
            s.call(&json!({"op":"thread","id":"codex:child"})).unwrap()["thread"]["parentId"],
            "codex:parent"
        );
    }
    #[test]
    fn remote_reconciliation_preserves_bound_and_unbound_cursors_then_imports_appends() {
        for provider in ["codex", "claude"] {
            for is_bound in [false, true] {
                let f = Fixture::new();
                let mut s = Store::open(&f.path("index.db")).unwrap();
                let record = if provider == "codex" {
                    header("old")
                } else {
                    json!({"type":"user","sessionId":"old","cwd":"/work/native","message":{"content":"Original"}})
                };
                let data = jsonl(&[record]);
                let source = remote("owner", provider, "/log.jsonl", data.len());
                let cursor = prepare(&mut s, &source);
                let id =
                    apply(&mut s, &source, &cursor, &data, data.len()).unwrap()["threadId"].clone();
                let binding = if is_bound {
                    Some(
                        s.call(&json!({"op":"bindExecution","threadId":id,"session":"bound"}))
                            .unwrap()["execution"]
                            .clone(),
                    )
                } else {
                    None
                };
                let saved = s.call(&json!({"op":"importSource","threadId":id})).unwrap();
                s.call(&json!({"op":"executionTargets","items":[{"id":"configured","host":"owner","node_id":"owner","cwd":"/work/native"}]})).unwrap();
                let prepared = prepare(&mut s, &source);
                assert_eq!(prepared["reconcile"], true);
                assert_eq!(prepared["unchanged"], true);
                assert_eq!(prepared["stopped"], is_bound);
                let extra = jsonl(&[if provider == "codex" {
                    message("assistant", "Appended")
                } else {
                    json!({"type":"assistant","sessionId":"old","cwd":"/work/native","uuid":"extra","message":{"content":"Appended"}})
                }]);
                let mut grown = source.clone();
                grown["length"] = json!(data.len() + extra.len());
                let mut stale = prepared.clone();
                stale["anchor"] = json!(STANDARD.encode(b"wrong"));
                assert!(apply(&mut s, &grown, &stale, &[], data.len() + extra.len()).is_err());
                assert_eq!(prepare(&mut s, &source)["reconcile"], true);
                let changed =
                    apply(&mut s, &grown, &prepared, &[], data.len() + extra.len()).unwrap();
                assert_eq!(changed["changed"], true);
                assert_eq!(changed["stopped"], is_bound);
                assert_eq!(changed["hasMore"], !is_bound);
                assert_eq!(
                    s.call(&json!({"op":"importSource","threadId":id})).unwrap(),
                    saved
                );
                assert_eq!(
                    s.call(&json!({"op":"thread","id":id})).unwrap()["project"]["id"],
                    "configured"
                );
                if let Some(binding) = binding {
                    assert_eq!(
                        s.call(&json!({"op":"threadExecution","threadId":id}))
                            .unwrap()["execution"],
                        binding
                    );
                } else {
                    let cursor = prepare(&mut s, &grown);
                    assert_eq!(cursor["unchanged"], false);
                    assert_eq!(cursor["reconcile"], false);
                    assert_eq!(
                        apply(&mut s, &grown, &cursor, &extra, data.len() + extra.len()).unwrap()["messages"],
                        1
                    );
                }
            }
        }
    }
    #[test]
    fn reconciliation_rolls_back_on_bad_append_and_keeps_partial_remote_readiness() {
        let f = Fixture::new();
        let mut s = Store::open(&f.path("index.db")).unwrap();
        f.record("local.jsonl", header("local"));
        let request = json!({"op":"import","provider":"codex","path":f.path("local.jsonl"),"ownerNodeId":"owner"});
        s.call(&request).unwrap();
        let saved = s
            .call(&json!({"op":"importSource","threadId":"codex:local"}))
            .unwrap();
        s.call(&json!({"op":"executionTargets","items":[{"id":"local-target","host":"local","node_id":"owner","cwd":"/work/native","local":true}]})).unwrap();
        f.append("local.jsonl", "not json\n");
        assert!(s.call(&request).is_err());
        assert_eq!(
            s.call(&json!({"op":"thread","id":"codex:local"})).unwrap()["project"]["id"],
            "local:/work/native"
        );
        assert_eq!(
            s.call(&json!({"op":"importSource","threadId":"codex:local"}))
                .unwrap(),
            saved
        );
        let head = jsonl(&[header("partial")]);
        let tail = jsonl(&[message("assistant", "Unread reply")]);
        let source = remote("server", "codex", "/partial.jsonl", head.len() + tail.len());
        let prepared = prepare(&mut s, &source);
        let id = apply(&mut s, &source, &prepared, &head, head.len()).unwrap()["threadId"].clone();
        s.call(&json!({"op":"executionTargets","items":[{"id":"remote-target","host":"server","node_id":"server","cwd":"/work/native"}]})).unwrap();
        let prepared = prepare(&mut s, &source);
        assert_eq!(prepared["reconcile"], true);
        let mut replaced = source.clone();
        replaced["inode"] = json!(999);
        assert!(apply(&mut s, &replaced, &prepared, &[], head.len() + tail.len()).is_err());
        let moved = apply(&mut s, &source, &prepared, &[], head.len() + tail.len()).unwrap();
        assert_eq!(moved["changed"], true);
        assert_eq!(moved["hasMore"], true);
        assert!(
            s.call(&json!({"op":"bindExecution","threadId":id,"session":"too-early"}))
                .is_err()
        );
        let prepared = prepare(&mut s, &source);
        assert_eq!(
            apply(&mut s, &source, &prepared, &tail, head.len() + tail.len()).unwrap()["messages"],
            1
        );
        assert!(
            s.call(&json!({"op":"bindExecution","threadId":id,"session":"ready"}))
                .is_ok()
        );
    }
    #[test]
    fn remote_reconciliation_children_need_their_own_owner_and_cursor_proof() {
        let f = Fixture::new();
        let mut s = Store::open(&f.path("index.db")).unwrap();
        let parent = jsonl(&[
            json!({"type":"user","sessionId":"parent","cwd":"/work/native","message":{"content":"Root"}}),
        ]);
        let child = jsonl(&[
            json!({"type":"assistant","sessionId":"parent","agentId":"child","cwd":"/work/native","message":{"content":"Child"}}),
        ]);
        let root_source = remote("owner", "claude", "/root.jsonl", parent.len());
        let child_source = remote(
            "owner",
            "claude",
            "/subagents/agent-child.jsonl",
            child.len(),
        );
        let prepared = prepare(&mut s, &root_source);
        let root_id =
            apply(&mut s, &root_source, &prepared, &parent, parent.len()).unwrap()["threadId"]
                .clone();
        let prepared = prepare(&mut s, &child_source);
        let child_id =
            apply(&mut s, &child_source, &prepared, &child, child.len()).unwrap()["threadId"]
                .clone();
        s.call(&json!({"op":"executionTargets","items":[{"id":"target","host":"other","node_id":"other","cwd":"/work/native"}]})).unwrap();
        assert_eq!(prepare(&mut s, &root_source)["reconcile"], false);
        s.call(&json!({"op":"executionTargets","items":[{"id":"target","host":"owner","node_id":"owner","cwd":"/work/native"}]})).unwrap();
        let prepared = prepare(&mut s, &root_source);
        assert_eq!(
            apply(&mut s, &root_source, &prepared, &[], parent.len()).unwrap()["changed"],
            true
        );
        assert_ne!(
            s.call(&json!({"op":"thread","id":child_id})).unwrap()["project"]["id"],
            "target"
        );
        let prepared = prepare(&mut s, &child_source);
        assert_eq!(
            apply(&mut s, &child_source, &prepared, &[], child.len()).unwrap()["changed"],
            true
        );
        let detail = s.call(&json!({"op":"thread","id":child_id})).unwrap();
        assert_eq!(detail["project"]["id"], "target");
        assert_eq!(detail["thread"]["parentId"], root_id);
        assert_eq!(detail["thread"]["canExecute"], false);
    }
    #[test]
    fn remote_reconciliation_race_never_acknowledges_unread_appended_records() {
        for concurrent_move in [false, true] {
            let f = Fixture::new();
            let path = f.path("index.db");
            let mut s = Store::open(&path).unwrap();
            let head = jsonl(&[header("raced")]);
            let tail = jsonl(&[message("assistant", "Still unread")]);
            let source = remote("owner", "codex", "/raced.jsonl", head.len());
            let cursor = prepare(&mut s, &source);
            let id =
                apply(&mut s, &source, &cursor, &head, head.len()).unwrap()["threadId"].clone();
            s.call(&json!({"op":"executionTargets","items":[{"id":"configured","host":"owner","node_id":"owner","cwd":"/work/native"}]})).unwrap();
            let saved = s.call(&json!({"op":"importSource","threadId":id})).unwrap();
            let mut grown = source.clone();
            grown["length"] = json!(head.len() + tail.len());
            let prepared = prepare(&mut s, &grown);
            assert_eq!(prepared["reconcile"], true);
            let mut reconciliation = grown.clone();
            reconciliation["reconcile"] = json!(true);
            let mut concurrent = Store::open(&path).unwrap();
            if concurrent_move {
                assert_eq!(
                    apply(
                        &mut concurrent,
                        &reconciliation,
                        &prepared,
                        &[],
                        head.len() + tail.len()
                    )
                    .unwrap()["changed"],
                    true
                );
            } else {
                concurrent.call(&json!({"op":"executionTargets","items":[{"id":"configured","host":"other","node_id":"other","cwd":"/work/native"}]})).unwrap();
            }
            let result = apply(
                &mut s,
                &reconciliation,
                &prepared,
                &[],
                head.len() + tail.len(),
            )
            .unwrap();
            assert_eq!(result["changed"], false);
            assert_eq!(result["hasMore"], true);
            assert_eq!(
                s.call(&json!({"op":"importSource","threadId":id})).unwrap(),
                saved
            );
            assert!(
                apply(
                    &mut s,
                    &reconciliation,
                    &prepared,
                    &tail,
                    head.len() + tail.len()
                )
                .is_err()
            );
            let cursor = prepare(&mut s, &grown);
            assert_eq!(cursor["unchanged"], false);
            assert_eq!(
                apply(&mut s, &grown, &cursor, &tail, head.len() + tail.len()).unwrap()["messages"],
                1
            );
        }
    }
    #[test]
    fn native_first_history_reuses_exact_owner_reference_without_reimporting_messages() {
        for provider in ["codex", "claude"] {
            for local in [false, true] {
                let f = Fixture::new();
                let mut store = Store::open(&f.path("index.db")).unwrap();
                native(&mut store, "owner", provider, "native", "raw");
                let records = if provider == "codex" {
                    vec![header("raw"), message("assistant", "Native reply")]
                } else {
                    vec![
                        json!({"type":"assistant","sessionId":"raw","cwd":"/work/native","message":{"content":[{"type":"text","text":"Native reply"}]}}),
                    ]
                };
                let result = if local {
                    for record in records {
                        f.record("session.jsonl", record);
                    }
                    store.call(&json!({"op":"import","provider":provider,"path":f.path("session.jsonl"),"ownerNodeId":"owner"})).unwrap()
                } else {
                    let data = jsonl(&records);
                    let source = remote("owner", provider, "/logs/session.jsonl", data.len());
                    let cursor = prepare(&mut store, &source);
                    apply(&mut store, &source, &cursor, &data, data.len()).unwrap()
                };
                assert_eq!(result["threadId"], "native");
                assert_eq!(result["stopped"], true);
                assert_eq!(result["messages"], 0);
                assert_eq!(count(&mut store), 1);
                assert_eq!(
                    store
                        .db
                        .query_row("SELECT count(*) FROM threads", [], |r| r.get::<_, i64>(0))
                        .unwrap(),
                    1
                );
                assert_eq!(
                    store
                        .db
                        .query_row("SELECT title FROM threads WHERE id='native'", [], |r| {
                            r.get::<_, String>(0)
                        })
                        .unwrap(),
                    "Native title"
                );
            }
        }
    }

    #[test]
    fn native_first_children_keep_their_native_identity_and_full_history() {
        for provider in ["codex", "claude"] {
            for local in [false, true] {
                let f = Fixture::new();
                let mut store = Store::open(&f.path("index.db")).unwrap();
                native(&mut store, "owner", provider, "native", "parent");
                // A child emitted before inventory reconciliation inherits its
                // parent's fallback project but already has a native identity.
                let fallback = if local {
                    "local:/work/native".to_owned()
                } else {
                    format!("remote:project:{}", json!(["owner", "/work/native"]))
                };
                store.call(&json!({"op":"write","projects":[{"id":fallback,"title":"History","path":"/work/native"}]})).unwrap();
                store
                    .db
                    .execute(
                        "UPDATE threads SET project_id=?1 WHERE id='native'",
                        [&fallback],
                    )
                    .unwrap();
                store
                    .db
                    .execute(
                        "UPDATE execution_targets SET local_files=?1 WHERE project_id='native'",
                        [local],
                    )
                    .unwrap();
                store.call(&json!({"op":"applyExecutionEvents","threadId":"native","response":{"session":"native","cursor":2,"events":[{"sequence":2,"event":{"Subagent":{"id":"child","parent_id":"parent","title":"Research","status":"running"}}}]}})).unwrap();
                let child = store
                    .call(&json!({"op":"subagents","parentId":"native"}))
                    .unwrap()["items"][0]["id"]
                    .clone();
                let records = if provider == "codex" {
                    vec![
                        json!({"type":"session_meta","payload":{"id":"child","cwd":"/work/native","source":{"subagent":{"thread_spawn":{"parent_thread_id":"parent"}}}}}),
                        message("assistant", "Full child history"),
                    ]
                } else {
                    vec![
                        json!({"type":"assistant","uuid":"reply","sessionId":"parent","cwd":"/work/native","agentId":"child","message":{"content":[{"type":"text","text":"Full child history"}]}}),
                    ]
                };
                let result = if local {
                    for record in records {
                        f.record("subagents/agent-child.jsonl", record);
                    }
                    store.call(&json!({"op":"import","provider":provider,"path":f.path("subagents/agent-child.jsonl"),"ownerNodeId":"owner"})).unwrap()
                } else {
                    let data = jsonl(&records);
                    let source = remote(
                        "owner",
                        provider,
                        "/logs/subagents/agent-child.jsonl",
                        data.len(),
                    );
                    let cursor = prepare(&mut store, &source);
                    apply(&mut store, &source, &cursor, &data, data.len()).unwrap()
                };
                assert_eq!(result["threadId"], child);
                assert_eq!(result["messages"], 1);
                assert_eq!(
                    store
                        .db
                        .query_row("SELECT count(*) FROM threads", [], |r| r.get::<_, i64>(0))
                        .unwrap(),
                    2
                );
                let children = store
                    .call(&json!({"op":"subagents","parentId":"native"}))
                    .unwrap();
                assert_eq!(children["items"].as_array().unwrap().len(), 1);
                assert_eq!(children["items"][0]["title"], "Research");
                let saved = store
                    .call(&json!({"op":"importSource","threadId":child}))
                    .unwrap();
                let changed = if local {
                    store.call(&json!({"op":"import","provider":provider,"path":f.path("subagents/agent-child.jsonl"),"ownerNodeId":"owner"})).unwrap()
                } else {
                    let source = &saved["source"];
                    let cursor = prepare(&mut store, source);
                    assert_eq!(cursor["reconcile"], true);
                    apply(
                        &mut store,
                        source,
                        &cursor,
                        &[],
                        source["length"].as_u64().unwrap() as usize,
                    )
                    .unwrap()
                };
                assert_eq!(changed["changed"], true);
                assert_eq!(changed["threadId"], child);
                assert_eq!(changed["messages"], 0);
                assert_eq!(
                    store.call(&json!({"op":"thread","id":child})).unwrap()["project"]["id"],
                    "native"
                );
                assert_eq!(
                    store.call(&json!({"op":"thread","id":"native"})).unwrap()["project"]["id"],
                    fallback,
                    "A child's proof does not move its parent"
                );
                assert_eq!(
                    store
                        .call(&json!({"op":"importSource","threadId":child}))
                        .unwrap(),
                    saved
                );
                if provider == "claude" {
                    assert!(store.call(&json!({"op":"bindExecution","threadId":child,"session":"unsafe-parent-resume"})).is_err());
                }
            }
        }
    }

    #[test]
    fn native_history_matching_never_guesses_a_local_owner_or_merges_another_node() {
        let f = Fixture::new();
        let mut store = Store::open(&f.path("index.db")).unwrap();
        native(&mut store, "owner-a", "codex", "native", "same");
        f.record("local.jsonl", header("same"));
        assert_ne!(
            f.import(&mut store, "codex", "local.jsonl").unwrap()["threadId"],
            "native"
        );
        let data = jsonl(&[header("same")]);
        let source = remote("owner-b", "codex", "/logs/session.jsonl", data.len());
        let cursor = prepare(&mut store, &source);
        assert_ne!(
            apply(&mut store, &source, &cursor, &data, data.len()).unwrap()["threadId"],
            "native"
        );
        assert_eq!(
            store
                .db
                .query_row("SELECT count(*) FROM threads", [], |r| r.get::<_, i64>(0))
                .unwrap(),
            3
        );
    }

    #[test]
    fn native_history_identity_lookups_use_provider_reference_indexes() {
        let f = Fixture::new();
        let store = Store::open(&f.path("index.db")).unwrap();
        let plan:String=store.db.query_row("EXPLAIN QUERY PLAN SELECT thread_id FROM executions WHERE node_id=?1 AND coalesce(json_extract(state,'$.session.provider'),json_extract(launch,'$.resume.provider'))=?2 AND coalesce(json_extract(state,'$.session.id'),json_extract(launch,'$.resume.id'))=?3 LIMIT 2",params!["owner","codex","raw"],|r|r.get(3)).unwrap();
        assert!(plan.contains("execution_provider_reference"), "{plan}");
        let plans=store.db.prepare("EXPLAIN QUERY PLAN SELECT s.child_id FROM execution_subagents s JOIN executions e ON e.thread_id=s.thread_id JOIN threads t ON t.id=e.thread_id WHERE s.provider_id=?3 AND e.node_id=?1 AND t.provider=?2 AND (?4 IS NULL OR CASE WHEN ?2='claude' THEN coalesce(json_extract(e.state,'$.session.id'),json_extract(e.launch,'$.resume.id')) ELSE s.parent_provider_id END=?4) LIMIT 2").unwrap().query_map(params!["owner","claude","child","parent"],|r|r.get::<_,String>(3)).unwrap().collect::<rusqlite::Result<Vec<_>>>().unwrap();
        assert!(
            plans
                .iter()
                .any(|p| p.contains("execution_subagent_provider")),
            "{plans:?}"
        );
    }

    #[test]
    fn late_native_confirmation_preserves_an_existing_import_and_its_draft() {
        let f = Fixture::new();
        let mut store = Store::open(&f.path("index.db")).unwrap();
        f.record("session.jsonl", json!({"type":"user","uuid":"first","sessionId":"same","cwd":"/work/native","message":{"content":"Saved history"}}));
        let request = json!({"op":"import","provider":"claude","path":f.path("session.jsonl"),"ownerNodeId":"owner"});
        let id = store.call(&request).unwrap()["threadId"].clone();
        store
            .call(&json!({"op":"write","drafts":[{"threadId":id,"text":"Keep my draft"}]}))
            .unwrap();
        native(&mut store, "owner", "claude", "native", "same");
        f.record("session.jsonl", json!({"type":"assistant","uuid":"later","sessionId":"same","cwd":"/work/native","message":{"content":[{"type":"text","text":"Later history"}]}}));
        assert_eq!(store.call(&request).unwrap()["threadId"], id);
        assert_eq!(
            store.call(&json!({"op":"draft","threadId":id})).unwrap()["text"],
            "Keep my draft"
        );
        assert_eq!(
            store
                .db
                .query_row(
                    "SELECT count(*) FROM messages WHERE thread_id=?1",
                    [id.as_str().unwrap()],
                    |r| r.get::<_, i64>(0)
                )
                .unwrap(),
            2
        );
        assert_eq!(
            store
                .db
                .query_row("SELECT count(*) FROM threads", [], |r| r.get::<_, i64>(0))
                .unwrap(),
            2
        );
    }

    #[test]
    fn remote_import_namespaces_owners_reuses_targets_and_resumes_exact_identity() {
        let f = Fixture::new();
        let mut s = Store::open(&f.path("index.db")).unwrap();
        let raw = "opaque:raw/session";
        f.record("local.jsonl", header(raw));
        f.import(&mut s, "codex", "local.jsonl").unwrap();
        s.call(&json!({"op":"executionTargets","items":[{"id":"configured","host":"owner-alias","node_id":"owner-a","cwd":"/work/native","repository":"git/repo","title":"Configured"}]})).unwrap();
        let data = jsonl(&[header(raw), message("user", "Saved remote history")]);
        let mut ids = Vec::new();
        for node in ["owner-a", "owner-b"] {
            let source = remote(node, "codex", "/owner/log.jsonl", data.len());
            let cursor = prepare(&mut s, &source);
            let result = apply(&mut s, &source, &cursor, &data, data.len()).unwrap();
            let id = result["threadId"].as_str().unwrap().to_owned();
            let detail = s.call(&json!({"op":"thread","id":id})).unwrap();
            assert_eq!(detail["thread"]["canExecute"], true);
            assert_eq!(detail["project"]["localFilesAvailable"], false);
            assert_eq!(detail["project"]["path"], "/work/native");
            if node == "owner-a" {
                assert_eq!(detail["project"]["id"], "configured");
            }
            let lookup = s.call(&json!({"op":"importSource","threadId":id})).unwrap();
            assert_eq!(lookup["source"]["nodeId"], node);
            assert_eq!(lookup["source"]["path"], "/owner/log.jsonl");
            assert_eq!(lookup["source"]["offset"], data.len());
            let execution = s
                .call(&json!({"op":"bindExecution","threadId":id,"session":"new-native-owner"}))
                .unwrap()["execution"]
                .clone();
            assert_eq!(execution["nodeId"], node);
            assert_eq!(execution["host"], node);
            assert_eq!(execution["launch"]["cwd"], "/work/native");
            assert_eq!(
                execution["launch"]["resume"],
                json!({"provider":"codex","id":raw,"path":null})
            );
            let stopped = prepare(&mut s, &source);
            assert_eq!(stopped["stopped"], true);
            let extra = jsonl(&[message("assistant", "Native already projects this reply")]);
            let mut grown = source.clone();
            grown["length"] = json!(data.len() + extra.len());
            assert_eq!(
                apply(&mut s, &grown, &stopped, &extra, data.len() + extra.len()).unwrap()["stopped"],
                true
            );
            ids.push(id);
        }
        assert_ne!(ids[0], ids[1]);
        assert!(ids.iter().all(|id| id != &format!("codex:{raw}")));
        assert_eq!(count(&mut s), 2);
    }

    #[test]
    fn remote_cursor_is_atomic_stale_checked_and_partial_or_backfilled_sessions_cannot_bind() {
        let f = Fixture::new();
        let path = f.path("index.db");
        let mut s = Store::open(&path).unwrap();
        let head = jsonl(&[header("bounded")]);
        let body = jsonl(&[message("assistant", "Complete reply")]);
        let total = head.len() + body.len();
        let source = remote("owner", "codex", "/log.jsonl", total);
        let cursor = prepare(&mut s, &source);
        let mut concurrent = Store::open(&path).unwrap();
        let other = prepare(&mut concurrent, &source);
        let first = apply(&mut s, &source, &cursor, &head, head.len()).unwrap();
        let id = first["threadId"].clone();
        assert_eq!(first["hasMore"], true);
        let mut shrunk = source.clone();
        shrunk["length"] = json!(head.len() + 1);
        shrunk["op"] = json!("prepareImport");
        assert!(
            concurrent
                .call(&shrunk)
                .unwrap_err()
                .to_string()
                .contains("replaced or truncated"),
            "Reject truncation beyond the committed cursor after opening another store"
        );
        assert_eq!(prepare(&mut s, &source)["minimumLength"], total);
        assert!(
            apply(&mut concurrent, &source, &other, &head, head.len())
                .unwrap_err()
                .to_string()
                .contains("cursor changed")
        );
        assert_eq!(
            s.call(&json!({"op":"thread","id":id})).unwrap()["thread"]["canExecute"],
            false
        );
        assert!(
            s.call(&json!({"op":"bindExecution","threadId":id,"session":"too-early"}))
                .is_err()
        );
        let cursor = prepare(&mut s, &source);
        let mut invalid = body.clone();
        invalid.extend_from_slice(b"not json\n");
        let mut larger = source.clone();
        larger["length"] = json!(head.len() + invalid.len());
        assert!(
            apply(
                &mut s,
                &larger,
                &cursor,
                &invalid,
                head.len() + invalid.len()
            )
            .is_err()
        );
        assert_eq!(count(&mut s), 0);
        assert_eq!(prepare(&mut s, &source)["offset"], head.len());
        let mut wrong = cursor.clone();
        wrong["anchor"] = json!(STANDARD.encode(b"wrong anchor"));
        assert!(apply(&mut s, &source, &wrong, &body, total).is_err());
        apply(&mut s, &source, &cursor, &body, total).unwrap();
        assert_eq!(prepare(&mut s, &source)["unchanged"], true);
        assert_eq!(
            s.call(&json!({"op":"thread","id":id})).unwrap()["thread"]["canExecute"],
            true
        );
        let mut partial = source.clone();
        partial["length"] = json!(total + 10);
        partial["modified"] = json!(124);
        let cursor = prepare(&mut s, &partial);
        apply(&mut s, &partial, &cursor, &[], total + 10).unwrap();
        assert_eq!(prepare(&mut s, &partial)["unchanged"], true);
        assert_eq!(
            s.call(&json!({"op":"thread","id":id})).unwrap()["thread"]["canExecute"],
            false,
            "A previously complete source must become unready during later backfill"
        );
        assert!(
            s.call(&json!({"op":"bindExecution","threadId":id,"session":"partial-tail"}))
                .is_err()
        );
        for (field, value) in [
            ("inode", json!(99)),
            ("device", json!(99)),
            ("length", json!(total - 1)),
        ] {
            let mut changed = partial.clone();
            changed[field] = value;
            changed["op"] = json!("prepareImport");
            assert!(
                s.call(&changed)
                    .unwrap_err()
                    .to_string()
                    .contains("replaced or truncated")
            );
        }
        drop(s);
        let mut s = Store::open(&path).unwrap();
        assert_eq!(prepare(&mut s, &partial)["offset"], total);
        assert_eq!(count(&mut s), 1);
    }

    #[test]
    fn remote_children_keep_owner_ancestry_and_claude_parent_resume_is_read_only() {
        let mut s = Store::open(Path::new(":memory:")).unwrap();
        for provider in ["codex", "claude"] {
            for node in ["a", "b"] {
                let root = if provider == "codex" {
                    header("parent")
                } else {
                    json!({"sessionId":"parent","cwd":"/work/native","type":"user","message":{"content":"Parent"}})
                };
                let data = jsonl(&[root]);
                let source = remote(node, provider, "/logs/parent.jsonl", data.len());
                let cursor = prepare(&mut s, &source);
                let parent =
                    apply(&mut s, &source, &cursor, &data, data.len()).unwrap()["threadId"].clone();
                let child = if provider == "codex" {
                    json!({"type":"session_meta","payload":{"id":"child","cwd":"/work/native","source":{"subagent":{"thread_spawn":{"parent_thread_id":"parent"}}}}})
                } else {
                    json!({"sessionId":"parent","cwd":"/work/native","type":"assistant","message":{"content":[{"type":"text","text":"Child result"}]}})
                };
                let data = jsonl(&[child]);
                let source = remote(
                    node,
                    provider,
                    "/logs/subagents/agent-child.jsonl",
                    data.len(),
                );
                let cursor = prepare(&mut s, &source);
                let child =
                    apply(&mut s, &source, &cursor, &data, data.len()).unwrap()["threadId"].clone();
                let detail = s.call(&json!({"op":"thread","id":child})).unwrap();
                assert_eq!(detail["thread"]["parentId"], parent);
                assert_eq!(detail["thread"]["canExecute"], provider == "codex");
                let binding = s.call(
                    &json!({"op":"bindExecution","threadId":child,"session":"child-execution"}),
                );
                if provider == "claude" {
                    assert!(binding.is_err());
                } else {
                    let execution = &binding.unwrap()["execution"];
                    assert_eq!(execution["nodeId"], node);
                    assert_eq!(execution["launch"]["resume"]["id"], "child");
                }
            }
        }
        assert_eq!(s.call(&json!({"op":"stats"})).unwrap()["threads"], 8);
    }

    #[test]
    fn remote_archive_rename_keeps_cursor_and_updates_exact_source_path() {
        let f = Fixture::new();
        let db = f.path("index.db");
        let mut s = Store::open(&db).unwrap();
        let data = jsonl(&[
            header("archived"),
            message("assistant", "Keep this message once"),
        ]);
        let source = remote("owner", "codex", "/sessions/chat.jsonl", data.len());
        let cursor = prepare(&mut s, &source);
        let id = apply(&mut s, &source, &cursor, &data, data.len()).unwrap()["threadId"].clone();
        let mut moved = source.clone();
        moved["path"] = json!("/archived_sessions/chat.jsonl");
        let cursor = prepare(&mut s, &moved);
        assert_eq!(cursor["offset"], data.len());
        assert_eq!(cursor["threadId"], id);
        assert_eq!(cursor["unchanged"], false);
        let mut wrong = cursor.clone();
        wrong["anchor"] = json!(STANDARD.encode(b"bad anchor"));
        assert!(apply(&mut s, &moved, &wrong, &[], data.len()).is_err());
        assert_eq!(
            s.call(&json!({"op":"importSource","threadId":id})).unwrap()["source"]["path"],
            source["path"]
        );
        assert_eq!(
            apply(&mut s, &moved, &cursor, &[], data.len()).unwrap()["messages"],
            0
        );
        assert_eq!(count(&mut s), 1);
        assert_eq!(
            s.db.query_row("SELECT count(*) FROM imports", [], |r| r.get::<_, i64>(0))
                .unwrap(),
            1
        );
        assert_eq!(
            s.call(&json!({"op":"importSource","threadId":id})).unwrap()["source"]["path"],
            moved["path"]
        );
        drop(s);
        let mut s = Store::open(&db).unwrap();
        assert_eq!(prepare(&mut s, &moved)["unchanged"], true);
        let mut other = moved.clone();
        other["nodeId"] = json!("other-owner");
        assert_eq!(prepare(&mut s, &other)["offset"], 0);
        let mut copy = moved.clone();
        copy["path"] = json!("/another-copy.jsonl");
        copy["inode"] = json!(99);
        let cursor = prepare(&mut s, &copy);
        assert!(
            apply(&mut s, &copy, &cursor, &data, data.len())
                .unwrap_err()
                .to_string()
                .contains("different history file")
        );
        assert_eq!(count(&mut s), 1);
    }

    #[test]
    fn local_archive_rename_verifies_anchor_and_keeps_one_cursor() {
        let f = Fixture::new();
        let mut s = Store::open(&f.path("index.db")).unwrap();
        f.record("sessions/chat.jsonl", header("archived-local"));
        f.record("sessions/chat.jsonl", message("assistant", "Keep once"));
        let first = f.import(&mut s, "codex", "sessions/chat.jsonl").unwrap();
        let original_path = std::fs::canonicalize(f.path("sessions/chat.jsonl")).unwrap();
        let original = std::fs::read(f.path("sessions/chat.jsonl")).unwrap();
        std::fs::create_dir(f.path("archived_sessions")).unwrap();
        std::fs::rename(
            f.path("sessions/chat.jsonl"),
            f.path("archived_sessions/chat.jsonl"),
        )
        .unwrap();
        let mut corrupt = original.clone();
        let last = corrupt.len() - 3;
        corrupt[last] = b'x';
        std::fs::write(f.path("archived_sessions/chat.jsonl"), corrupt).unwrap();
        assert!(
            f.import(&mut s, "codex", "archived_sessions/chat.jsonl")
                .unwrap_err()
                .to_string()
                .contains("changed before its saved cursor")
        );
        assert_eq!(
            s.call(&json!({"op":"importSource","threadId":first["threadId"]}))
                .unwrap()["source"]["path"],
            original_path.to_str().unwrap()
        );
        std::fs::write(f.path("archived_sessions/chat.jsonl"), &original).unwrap();
        let moved = f
            .import(&mut s, "codex", "archived_sessions/chat.jsonl")
            .unwrap();
        assert_eq!(moved["threadId"], first["threadId"]);
        assert_eq!(moved["records"], 0);
        assert_eq!(moved["offset"], original.len());
        assert_eq!(
            s.call(&json!({"op":"importSource","threadId":first["threadId"]}))
                .unwrap()["source"]["path"],
            std::fs::canonicalize(f.path("archived_sessions/chat.jsonl"))
                .unwrap()
                .to_str()
                .unwrap()
        );
        assert_eq!(
            s.db.query_row("SELECT count(*) FROM imports", [], |r| r.get::<_, i64>(0))
                .unwrap(),
            1
        );
        assert_eq!(count(&mut s), 1);
        f.record("archived_sessions/chat.jsonl", message("user", "Continue"));
        assert_eq!(
            f.import(&mut s, "codex", "archived_sessions/chat.jsonl")
                .unwrap()["messages"],
            1
        );
        assert_eq!(
            f.import(&mut s, "codex", "archived_sessions/chat.jsonl")
                .unwrap()["bytesRead"],
            0
        );
    }

    #[test]
    fn large_complete_remote_record_crosses_ffi_without_relaxing_batch_bound() {
        let mut s = Store::open(Path::new(":memory:")).unwrap();
        let data = jsonl(&[header("large")]);
        let source = remote("owner", "codex", "/large.jsonl", data.len());
        let cursor = prepare(&mut s, &source);
        apply(&mut s, &source, &cursor, &data, data.len()).unwrap();
        let record = jsonl(&[message("assistant", &"x".repeat(12 * 1024 * 1024))]);
        let mut grown = source.clone();
        grown["length"] = json!(data.len() + record.len());
        let cursor = prepare(&mut s, &grown);
        let mut request = grown.clone();
        request["op"] = json!("applyImport");
        request["offset"] = cursor["offset"].clone();
        request["anchor"] = cursor["anchor"].clone();
        request["data"] = json!(STANDARD.encode(&record));
        request["observedLength"] = grown["length"].clone();
        let request = CString::new(request.to_string()).unwrap();
        assert!(request.as_bytes().len() > 16 * 1024 * 1024);
        let raw = unsafe { hc_call(&mut s, request.as_ptr()) };
        assert!(!raw.is_null());
        let result: Value =
            serde_json::from_slice(unsafe { CStr::from_ptr(raw) }.to_bytes()).unwrap();
        unsafe { hc_free(raw) };
        assert!(result.get("error").is_none(), "{result}");
        assert_eq!(count(&mut s), 1);
        let mut oversized = record;
        oversized.resize(MAX_RECORD as usize + 1, b' ');
        oversized.push(b'\n');
        assert!(
            apply(
                &mut s,
                &grown,
                &cursor,
                &oversized,
                oversized.len() + data.len()
            )
            .is_err()
        );
    }

    #[test]
    fn bound_local_import_stops_and_old_session_schema_migrates() {
        let f = Fixture::new();
        let path = f.path("index.db");
        let db = Connection::open(&path).unwrap();
        db.execute_batch("CREATE TABLE imported_sessions(thread_id TEXT PRIMARY KEY,cwd TEXT NOT NULL,reference TEXT)").unwrap();
        drop(db);
        let mut s = Store::open(&path).unwrap();
        f.record("local.jsonl", header("local"));
        f.import(&mut s, "codex", "local.jsonl").unwrap();
        let lookup = s
            .call(&json!({"op":"importSource","threadId":"codex:local"}))
            .unwrap();
        assert_eq!(lookup["source"]["nodeId"], "");
        assert_eq!(
            lookup["source"]["path"],
            std::fs::canonicalize(f.path("local.jsonl"))
                .unwrap()
                .to_str()
                .unwrap()
        );
        s.call(&json!({"op":"bindExecution","threadId":"codex:local","session":"bound"}))
            .unwrap();
        f.record(
            "local.jsonl",
            message("assistant", "Already streamed natively"),
        );
        assert_eq!(
            f.import(&mut s, "codex", "local.jsonl").unwrap()["stopped"],
            true
        );
        assert_eq!(count(&mut s), 0);
    }

    #[test]
    fn imported_execution_uses_raw_identity_and_backfills_existing_unchanged_logs() {
        let f = Fixture::new();
        f.record("session.jsonl", header("raw:opaque/session"));
        f.record("session.jsonl", message("user", "Saved chat"));
        let mut s = Store::open(&f.path("index.db")).unwrap();
        f.import(&mut s, "codex", "session.jsonl").unwrap();
        // Simulate a catalog produced before execution bindings existed.
        s.db.execute("DELETE FROM imported_sessions", []).unwrap();
        s.db.execute("DELETE FROM execution_targets", []).unwrap();
        let backfill = f.import(&mut s, "codex", "session.jsonl").unwrap();
        assert!(backfill["bytesRead"].as_u64().unwrap() > 0);
        assert_eq!(backfill["messages"], 0);
        assert_eq!(
            f.import(&mut s, "codex", "session.jsonl").unwrap()["bytesRead"],
            0
        );
        let execution=s.call(&json!({"op":"bindExecution","threadId":"codex:raw:opaque/session","session":"native-owner"})).unwrap()["execution"].clone();
        assert_eq!(execution["host"], "local");
        assert_eq!(
            execution["launch"]["resume"],
            json!({"provider":"codex","id":"raw:opaque/session","path":null})
        );
        s.call(&json!({"op":"write","threads":[{"id":"fresh","projectId":"local:/work/native","provider":"claude","title":"New local chat"}]})).unwrap();
        let fresh = s
            .call(&json!({"op":"bindExecution","threadId":"fresh","session":"fresh-owner"}))
            .unwrap()["execution"]
            .clone();
        assert_eq!(fresh["host"], "local");
        assert_eq!(fresh["launch"]["cwd"], "/work/native");
        assert!(fresh["launch"]["resume"].is_null());
        assert_eq!(
            s.call(&json!({"op":"project","id":"local:/work/native"}))
                .unwrap()["project"]["localFilesAvailable"],
            true
        );
    }
    #[test]
    fn imported_claude_child_cannot_resume_shared_parent_identity() {
        let f = Fixture::new();
        f.record("subagents/agent-child.jsonl",json!({"sessionId":"parent","cwd":"/work/native","type":"assistant","message":{"content":[{"type":"text","text":"Child reply"}]}}));
        let mut s = Store::open(&f.path("index.db")).unwrap();
        let child = f
            .import(&mut s, "claude", "subagents/agent-child.jsonl")
            .unwrap()["threadId"]
            .clone();
        assert!(
            s.call(&json!({"op":"bindExecution","threadId":child,"session":"do-not-resume"}))
                .is_err()
        );
        assert!(
            s.call(&json!({"op":"threadExecution","threadId":child}))
                .unwrap()["execution"]
                .is_null()
        );
    }

    #[test]
    fn imported_models_pin_resume_references_for_both_providers_and_owner_routes() {
        for provider in ["codex", "claude"] {
            for node in ["", "owner-node"] {
                let f = Fixture::new();
                let mut store = Store::open(&f.path("index.db")).unwrap();
                let records = if provider == "codex" {
                    vec![
                        header("saved-model"),
                        json!({"type":"turn_context","payload":{"model":"previous","effort":"high"}}),
                        json!({"type":"turn_context","payload":{"model":"saved-model","effort":"medium"}}),
                    ]
                } else {
                    vec![
                        json!({"type":"assistant","uuid":"a","sessionId":"saved-model","cwd":"/work/native","message":{"model":"previous","content":[{"type":"text","text":"Earlier reply"}]}}),
                        json!({"type":"assistant","uuid":"b","sessionId":"saved-model","cwd":"/work/native","message":{"model":"saved-model","content":[{"type":"text","text":"Latest reply"}]}}),
                    ]
                };
                let data = jsonl(&records);
                let source = remote(node, provider, "/logs/session.jsonl", data.len());
                let result = if node.is_empty() {
                    for record in records {
                        f.record("session.jsonl", record);
                    }
                    f.import(&mut store, provider, "session.jsonl").unwrap()
                } else {
                    let cursor = prepare(&mut store, &source);
                    apply(&mut store, &source, &cursor, &data, data.len()).unwrap()
                };
                let id = result["threadId"].as_str().unwrap();
                let reference: String = store
                    .db
                    .query_row(
                        "SELECT reference FROM imported_sessions WHERE thread_id=?1",
                        [id],
                        |r| r.get(0),
                    )
                    .unwrap();
                assert_eq!(
                    serde_json::from_str::<Value>(&reference).unwrap()["model"],
                    json!({"id":"saved-model"})
                );

                // Upgrade an unchanged catalog without rereading its transcript.
                store.db.execute("UPDATE imported_sessions SET reference=json_remove(reference,'$.model') WHERE thread_id=?1",[id]).unwrap();
                if node.is_empty() {
                    assert_eq!(
                        f.import(&mut store, provider, "session.jsonl").unwrap()["bytesRead"],
                        0
                    );
                } else {
                    assert_eq!(prepare(&mut store, &source)["unchanged"], true);
                }
                let launch = store
                    .call(&json!({"op":"bindExecution","threadId":id,"session":"native-owner"}))
                    .unwrap()["execution"]["launch"]
                    .clone();
                assert_eq!(launch["model"], json!({"id":"saved-model"}));
                // The runtime requires an explicit selection to match the exact
                // saved pin before starting either provider.
                assert_eq!(launch["resume"]["model"], launch["model"]);
                assert_eq!(launch["resume"]["provider"], provider);
                assert_eq!(launch["resume"]["id"], "saved-model");
            }
        }
    }

    #[test]
    fn imported_resume_pin_never_uses_a_user_model_override() {
        let f = Fixture::new();
        f.record("session.jsonl", header("saved-model"));
        f.record(
            "session.jsonl",
            json!({"type":"turn_context","payload":{"model":"observed"}}),
        );
        let mut store = Store::open(&f.path("index.db")).unwrap();
        f.import(&mut store, "codex", "session.jsonl").unwrap();
        store.call(&json!({"op":"write","threads":[{"id":"codex:saved-model","projectId":"local:/work/native","title":"Model override","provider":"codex","model":"user-choice"}]})).unwrap();
        f.record(
            "session.jsonl",
            json!({"type":"turn_context","payload":{"model":"latest-observed"}}),
        );
        f.import(&mut store, "codex", "session.jsonl").unwrap();
        let reference: String = store
            .db
            .query_row(
                "SELECT reference FROM imported_sessions WHERE thread_id='codex:saved-model'",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(
            serde_json::from_str::<Value>(&reference).unwrap()["model"]["id"],
            "latest-observed"
        );
        // A legacy pin cannot be recovered from a deliberate user override.
        store
            .db
            .execute(
                "UPDATE imported_sessions SET reference=json_remove(reference,'$.model')",
                [],
            )
            .unwrap();
        assert_eq!(
            f.import(&mut store, "codex", "session.jsonl").unwrap()["bytesRead"],
            0
        );
        let launch=store.call(&json!({"op":"bindExecution","threadId":"codex:saved-model","session":"native-owner"})).unwrap()["execution"]["launch"].clone();
        assert_eq!(launch["model"]["id"], "user-choice");
        assert!(launch["resume"]["model"].is_null());
    }

    #[test]
    fn imported_models_follow_records_without_overwriting_host_settings() {
        let f = Fixture::new();
        f.record("models.jsonl", header("models"));
        f.record(
            "models.jsonl",
            json!({"type":"turn_context","payload":{"model":"first","effort":"high"}}),
        );
        let mut store = Store::open(&f.path("index.db")).unwrap();
        f.import(&mut store, "codex", "models.jsonl").unwrap();
        let t = store
            .call(&json!({"op":"thread","id":"codex:models"}))
            .unwrap();
        assert_eq!(t["thread"]["model"], "first");
        assert_eq!(t["thread"]["effort"], "high");
        f.record(
            "models.jsonl",
            json!({"type":"turn_context","payload":{"model":"second"}}),
        );
        f.import(&mut store, "codex", "models.jsonl").unwrap();
        let t = store
            .call(&json!({"op":"thread","id":"codex:models"}))
            .unwrap();
        assert_eq!(t["thread"]["model"], "second");
        assert!(t["thread"]["effort"].is_null());
        store.call(&json!({"op":"write","threads":[{"id":"codex:models","projectId":"local:/work/native","title":"Host choice","provider":"codex","model":"host-model","effort":"medium"}]})).unwrap();
        f.record(
            "models.jsonl",
            json!({"type":"turn_context","payload":{"model":"older-log-model","effort":"low"}}),
        );
        f.import(&mut store, "codex", "models.jsonl").unwrap();
        let t = store
            .call(&json!({"op":"thread","id":"codex:models"}))
            .unwrap();
        assert_eq!(t["thread"]["model"], "host-model");
        assert_eq!(t["thread"]["effort"], "medium");
        f.record("claude-models.jsonl", json!({"type":"assistant","uuid":"a","sessionId":"models","cwd":"/work/native","effort":"high","message":{"model":"claude-model","content":[{"type":"text","text":"Saved reply"}]}}));
        f.record("claude-models.jsonl", json!({"type":"assistant","uuid":"b","parent_tool_use_id":"worker","message":{"model":"child-model","content":[]}}));
        f.record(
            "claude-models.jsonl",
            json!({"type":"assistant","uuid":"c","message":{"model":"<synthetic>","content":[]}}),
        );
        f.import(&mut store, "claude", "claude-models.jsonl")
            .unwrap();
        let t = store
            .call(&json!({"op":"thread","id":"claude:models"}))
            .unwrap();
        assert_eq!(t["thread"]["model"], "claude-model");
        assert_eq!(t["thread"]["effort"], "high");
        assert_eq!(
            f.import(&mut store, "claude", "claude-models.jsonl")
                .unwrap()["bytesRead"],
            0
        );
    }

    #[test]
    fn cursor_survives_reopen_and_partial_lines_without_rereading_history() {
        let f = Fixture::new();
        f.record("codex.jsonl", header("saved"));
        f.record("codex.jsonl", message("user", "Build native components"));
        let pending = message("assistant", "Ready").to_string();
        f.append("codex.jsonl", &pending[..30]);
        let mut store = Store::open(&f.path("index.db")).unwrap();
        let first = f.import(&mut store, "codex", "codex.jsonl").unwrap();
        assert_eq!(first["records"], 2);
        assert_eq!(first["hasMore"], false);
        assert_eq!(count(&mut store), 1);
        drop(store);
        let mut store = Store::open(&f.path("index.db")).unwrap();
        assert_eq!(
            f.import(&mut store, "codex", "codex.jsonl").unwrap()["bytesRead"],
            0
        );
        f.append("codex.jsonl", &format!("{}\n", &pending[30..]));
        let next = f.import(&mut store, "codex", "codex.jsonl").unwrap();
        assert_eq!(next["records"], 1);
        assert_eq!(count(&mut store), 2);
        assert!(next["bytesRead"].as_u64().unwrap() <= pending.len() as u64 + 129);
        assert_eq!(
            f.import(&mut store, "codex", "codex.jsonl").unwrap()["bytesRead"],
            0
        );
        let detail = store
            .call(&json!({"op":"thread","id":"codex:saved"}))
            .unwrap();
        assert_eq!(detail["thread"]["title"], "Build native components");
        assert_eq!(detail["thread"]["status"], "idle");
    }

    #[test]
    fn long_imports_yield_bounded_batches_and_skip_duplicate_event_envelopes() {
        let f = Fixture::new();
        f.record("long.jsonl", header("long"));
        for i in 0..2000 {
            f.record("long.jsonl", message("assistant", &format!("Row {i}")));
        }
        f.record(
            "long.jsonl",
            json!({"type":"event_msg","payload":{"type":"agent_message","message":"Row 1999"}}),
        );
        let mut store = Store::open(&f.path("index.db")).unwrap();
        let mut batches = 0;
        loop {
            let batch = f.import(&mut store, "codex", "long.jsonl").unwrap();
            batches += 1;
            assert!(batch["records"].as_u64().unwrap() <= 128);
            if batch["hasMore"] != true {
                break;
            }
        }
        assert!(batches > 10);
        assert_eq!(count(&mut store), 2000);
        let page = store
            .call(&json!({"op":"messages","threadId":"codex:long"}))
            .unwrap();
        assert_eq!(page["items"].as_array().unwrap().len(), 80);
        assert_eq!(page["items"][79]["text"], "Row 1999");
        assert_eq!(
            f.import(&mut store, "codex", "long.jsonl").unwrap()["bytesRead"],
            0
        );
    }

    #[test]
    fn malformed_records_roll_back_messages_and_cursor() {
        let f = Fixture::new();
        f.record("log.jsonl", header("invalid"));
        let mut store = Store::open(&f.path("index.db")).unwrap();
        f.import(&mut store, "codex", "log.jsonl").unwrap();
        f.record(
            "log.jsonl",
            message("assistant", "Do not commit this batch"),
        );
        f.append("log.jsonl", "invalid\n");
        assert!(
            f.import(&mut store, "codex", "log.jsonl")
                .unwrap_err()
                .to_string()
                .contains("Invalid JSON")
        );
        assert_eq!(count(&mut store), 0);
        assert!(f.import(&mut store, "codex", "log.jsonl").is_err());
        assert_eq!(count(&mut store), 0);
    }

    #[test]
    fn replacements_and_truncation_preserve_existing_history() {
        let f = Fixture::new();
        f.record("log.jsonl", header("original"));
        f.record("log.jsonl", message("assistant", "Keep me"));
        let mut store = Store::open(&f.path("index.db")).unwrap();
        f.import(&mut store, "codex", "log.jsonl").unwrap();
        std::fs::rename(f.path("log.jsonl"), f.path("original.jsonl")).unwrap();
        f.record("log.jsonl", header("replacement"));
        assert!(
            f.import(&mut store, "codex", "log.jsonl")
                .unwrap_err()
                .to_string()
                .contains("replaced or truncated")
        );
        assert_eq!(count(&mut store), 1);
        std::fs::remove_file(f.path("log.jsonl")).unwrap();
        std::fs::rename(f.path("original.jsonl"), f.path("log.jsonl")).unwrap();
        std::fs::OpenOptions::new()
            .write(true)
            .open(f.path("log.jsonl"))
            .unwrap()
            .set_len(1)
            .unwrap();
        assert!(f.import(&mut store, "codex", "log.jsonl").is_err());
        assert_eq!(count(&mut store), 1);
    }

    #[test]
    fn claude_preserves_tools_reasoning_native_ids_and_subagent_boundaries() {
        let f = Fixture::new();
        f.record("parent.jsonl",json!({"type":"user","sessionId":"parent","cwd":"/work/native","uuid":"u","message":{"content":"Parent request"}}));
        f.record("parent.jsonl",json!({"type":"assistant","sessionId":"parent","cwd":"/work/native","uuid":"a","message":{"content":[{"type":"text","text":"Partial"},{"type":"tool_use","name":"Read","input":{"file":"Cargo.toml"}}]}}));
        f.record("parent.jsonl",json!({"type":"assistant","uuid":"a","message":{"content":[{"type":"text","text":"Final"},{"type":"tool_use","name":"Read","input":{"file":"Cargo.toml"}}]}}));
        f.record("parent.jsonl",json!({"type":"user","message":{"content":[{"type":"tool_result","content":[{"type":"text","text":"File contents"}]}]}}));
        f.record("parent.jsonl",json!({"type":"assistant","parent_tool_use_id":"child","message":{"content":"Forwarded child text"}}));
        f.record("parent/subagents/agent-worker.jsonl",json!({"type":"assistant","sessionId":"parent","cwd":"/work/native","isSidechain":true,"message":{"content":[{"type":"thinking","thinking":"Check paging"},{"type":"text","text":"Child result"}]}}));
        let mut store = Store::open(&f.path("index.db")).unwrap();
        f.import(&mut store, "claude", "parent/subagents/agent-worker.jsonl")
            .unwrap();
        f.import(&mut store, "claude", "parent.jsonl").unwrap();
        let page = store
            .call(&json!({"op":"messages","threadId":"claude:parent"}))
            .unwrap();
        assert_eq!(page["items"].as_array().unwrap().len(), 4);
        assert_eq!(page["items"][1]["text"], "Final");
        assert_eq!(page["items"][3]["kind"], "tool");
        let detail = store
            .call(&json!({"op":"thread","id":"claude:parent"}))
            .unwrap();
        assert_eq!(detail["subagents"][0]["id"], "claude:parent:agent:worker");
        let list = store
            .call(&json!({"op":"threads","projectId":"local:/work/native"}))
            .unwrap();
        assert_eq!(list["items"].as_array().unwrap().len(), 1);
        let child = store
            .call(&json!({"op":"messages","threadId":"claude:parent:agent:worker"}))
            .unwrap();
        assert_eq!(child["items"][0]["kind"], "reasoning");
        assert_eq!(child["items"][1]["text"], "Child result");
        let known: serde_json::Map<String, Value> = page["items"]
            .as_array()
            .unwrap()
            .iter()
            .map(|item| (item["sequence"].to_string(), item["revision"].clone()))
            .collect();
        f.record("parent.jsonl",json!({"type":"assistant","uuid":"a","message":{"content":[{"type":"text","text":"Revised"},{"type":"tool_use","name":"Read","input":{"file":"Cargo.toml"}}]}}));
        f.import(&mut store, "claude", "parent.jsonl").unwrap();
        let delta = store
            .call(&json!({"op":"messages","threadId":"claude:parent","known":known}))
            .unwrap();
        assert_eq!(delta["order"], page["order"]);
        assert_eq!(delta["items"].as_array().unwrap().len(), 2);
        assert_eq!(delta["items"][0]["text"], "Revised");
        assert_eq!(delta["items"][0]["revision"], 2);
    }

    #[test]
    fn concurrent_importers_share_a_monotonic_cursor() {
        let f = Fixture::new();
        f.record("shared.jsonl", header("shared"));
        for i in 0..500 {
            f.record("shared.jsonl", message("assistant", &format!("Row {i}")));
        }
        let mut store = Store::open(&f.path("index.db")).unwrap();
        let barrier = std::sync::Arc::new(std::sync::Barrier::new(2));
        let workers: Vec<_> = (0..2)
            .map(|_| {
                let database = f.path("index.db");
                let source = f.path("shared.jsonl");
                let barrier = barrier.clone();
                std::thread::spawn(move || {
                    let mut store = Store::open(&database).unwrap();
                    barrier.wait();
                    loop {
                        if store
                            .call(&json!({"op":"import","provider":"codex","path":source}))
                            .unwrap()["hasMore"]
                            != true
                        {
                            break;
                        }
                    }
                })
            })
            .collect();
        for worker in workers {
            worker.join().unwrap();
        }
        assert_eq!(count(&mut store), 500);
        let last = f.import(&mut store, "codex", "shared.jsonl").unwrap();
        assert_eq!(last["bytesRead"], 0);
        assert_eq!(
            last["offset"],
            std::fs::metadata(f.path("shared.jsonl")).unwrap().len()
        );
    }

    #[test]
    fn oversized_records_and_mixed_sessions_fail_without_partial_writes() {
        let f = Fixture::new();
        f.record("huge.jsonl", header("huge"));
        f.append("huge.jsonl", &"x".repeat(MAX_RECORD as usize + 1));
        let mut store = Store::open(&f.path("index.db")).unwrap();
        assert!(
            f.import(&mut store, "codex", "huge.jsonl")
                .unwrap_err()
                .to_string()
                .contains("exceeds 16 MiB")
        );
        assert_eq!(store.call(&json!({"op":"stats"})).unwrap()["threads"], 0);
        f.record("mixed.jsonl", header("one"));
        f.record("mixed.jsonl", message("user", "hello"));
        f.record("mixed.jsonl", header("two"));
        assert!(
            f.import(&mut store, "codex", "mixed.jsonl")
                .unwrap_err()
                .to_string()
                .contains("identity changed")
        );
        assert_eq!(count(&mut store), 0);
    }
}
