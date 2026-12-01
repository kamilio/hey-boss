//! Visible search previews. FTS positions travel with search results; hydration never runs MATCH.
use crate::{Result, string};
use rusqlite::{Connection, OptionalExtension, ffi::*, params};
use serde_json::{Value, json};
use std::{
    cell::Cell,
    collections::{HashMap, HashSet},
    ffi::{c_char, c_void},
    path::{Path, PathBuf},
    ptr,
    sync::{
        Arc, Condvar, Mutex,
        atomic::{AtomicBool, AtomicU64, Ordering},
    },
    time::{Duration, Instant},
};

const BLOCK: usize = 8192;
const SETTLE: Duration = Duration::from_millis(250);

pub(crate) fn schema(db: &Connection) -> Result<()> {
    db.execute_batch("CREATE TABLE IF NOT EXISTS message_snippets(seq INTEGER PRIMARY KEY,generation INTEGER NOT NULL DEFAULT 0,complete_generation INTEGER DEFAULT -1,bytes INTEGER NOT NULL DEFAULT 0,cleanup INTEGER NOT NULL DEFAULT 0,build_id INTEGER);
        CREATE INDEX IF NOT EXISTS snippet_cleanup ON message_snippets(seq) WHERE cleanup=1;
        CREATE TABLE IF NOT EXISTS snippet_chunks(seq INTEGER NOT NULL,generation INTEGER NOT NULL,part INTEGER NOT NULL,codec INTEGER NOT NULL,body BLOB NOT NULL,PRIMARY KEY(seq,generation,part));
        CREATE TABLE IF NOT EXISTS snippet_checkpoints(seq INTEGER NOT NULL,generation INTEGER NOT NULL,token INTEGER NOT NULL,byte INTEGER NOT NULL,PRIMARY KEY(seq,generation,token)) WITHOUT ROWID;
        CREATE TRIGGER IF NOT EXISTS snippet_text_update AFTER UPDATE OF text ON messages WHEN old.text IS NOT new.text BEGIN
            INSERT INTO message_snippets(seq,generation,complete_generation) VALUES(new.seq,1,-1)
            ON CONFLICT(seq) DO UPDATE SET generation=generation+1,complete_generation=NULL,cleanup=1,build_id=NULL;
        END;
        CREATE TRIGGER IF NOT EXISTS snippet_delete AFTER DELETE ON messages BEGIN
            UPDATE message_snippets SET generation=generation+1,complete_generation=NULL,cleanup=1,build_id=NULL WHERE seq=old.seq;
        END;")?;
    Ok(())
}

unsafe extern "C" fn first_hit(
    api: *const Fts5ExtensionApi,
    fts: *mut Fts5Context,
    result: *mut sqlite3_context,
    _: i32,
    _: *mut *mut sqlite3_value,
) {
    unsafe {
        let api = &*api;
        let mut first = i32::MAX;
        for phrase in 0..api.xPhraseCount.unwrap()(fts) {
            let mut iter: Fts5PhraseIter = std::mem::zeroed();
            let (mut col, mut offset) = (-1, 0);
            let rc = api.xPhraseFirst.unwrap()(fts, phrase, &mut iter, &mut col, &mut offset);
            if rc != SQLITE_OK {
                sqlite3_result_error_code(result, rc);
                return;
            }
            if col == 0 {
                first = first.min(offset);
            }
        }
        sqlite3_result_int(result, if first == i32::MAX { -1 } else { first });
    }
}

fn fts_api(db: &Connection) -> Result<*mut fts5_api> {
    unsafe {
        let mut api: *mut fts5_api = ptr::null_mut();
        let mut stmt = ptr::null_mut();
        let rc = sqlite3_prepare_v2(
            db.handle(),
            c"SELECT fts5(?1)".as_ptr(),
            -1,
            &mut stmt,
            ptr::null_mut(),
        );
        if rc != SQLITE_OK {
            return Err("Could not access FTS tokenizer".into());
        }
        let bind = sqlite3_bind_pointer(
            stmt,
            1,
            (&mut api as *mut *mut fts5_api).cast(),
            c"fts5_api_ptr".as_ptr(),
            None,
        );
        let step = if bind == SQLITE_OK {
            sqlite3_step(stmt)
        } else {
            bind
        };
        sqlite3_finalize(stmt);
        if step != SQLITE_ROW || api.is_null() {
            return Err("FTS tokenizer is unavailable".into());
        }
        Ok(api)
    }
}
pub(crate) fn register(db: &Connection) -> Result<()> {
    let api = fts_api(db)?;
    let rc = unsafe {
        (*api).xCreateFunction.unwrap()(
            api,
            c"hc_first_hit".as_ptr(),
            ptr::null_mut(),
            Some(first_hit),
            None,
        )
    };
    if rc != SQLITE_OK {
        return Err("Could not register search positions".into());
    }
    Ok(())
}

struct Tokens<'a> {
    count: i64,
    points: Vec<(i64, usize)>,
    target: Option<i64>,
    found: Option<usize>,
    cancelled: &'a dyn Fn() -> bool,
}
unsafe extern "C" fn on_token(
    context: *mut c_void,
    _: i32,
    _: *const c_char,
    _: i32,
    start: i32,
    _: i32,
) -> i32 {
    let state = unsafe { &mut *context.cast::<Tokens<'_>>() };
    if state.count % 256 == 0 && (state.cancelled)() {
        return SQLITE_INTERRUPT;
    }
    if state.target == Some(state.count) {
        state.found = Some(start as usize);
        return SQLITE_DONE;
    }
    if state.target.is_none()
        && state
            .points
            .last()
            .is_none_or(|&(_, byte)| start as usize - byte >= 2048)
    {
        state.points.push((state.count, start as usize));
    }
    state.count += 1;
    SQLITE_OK
}
fn tokenize<'a>(
    db: &Connection,
    text: &str,
    target: Option<i64>,
    cancelled: &'a dyn Fn() -> bool,
) -> Result<Tokens<'a>> {
    let api = fts_api(db)?;
    let mut state = Tokens {
        count: 0,
        points: Vec::new(),
        target,
        found: None,
        cancelled,
    };
    unsafe {
        let mut tokenizer: fts5_tokenizer = std::mem::zeroed();
        let mut user = ptr::null_mut();
        let rc =
            (*api).xFindTokenizer.unwrap()(api, c"unicode61".as_ptr(), &mut user, &mut tokenizer);
        if rc != SQLITE_OK {
            return Err("Could not find Unicode tokenizer".into());
        }
        let mut instance = ptr::null_mut();
        let rc = tokenizer.xCreate.unwrap()(user, ptr::null_mut(), 0, &mut instance);
        if rc != SQLITE_OK {
            return Err("Could not create Unicode tokenizer".into());
        }
        let rc = tokenizer.xTokenize.unwrap()(
            instance,
            (&mut state as *mut Tokens<'_>).cast(),
            4,
            text.as_ptr().cast(),
            i32::try_from(text.len())?,
            Some(on_token),
        );
        tokenizer.xDelete.unwrap()(instance);
        if rc != SQLITE_OK && rc != SQLITE_DONE {
            return Err("Snippet tokenization interrupted".into());
        }
    }
    if cancelled() {
        return Err("Snippet tokenization interrupted".into());
    }
    Ok(state)
}

#[derive(Clone, Debug, Eq, PartialEq, Hash)]
struct Item {
    thread: String,
    seq: i64,
    token: i64,
    generation: i64,
}
impl Item {
    fn parse(v: &Value) -> Result<Self> {
        let positive = |key: &str, min| {
            v[key]
                .as_i64()
                .filter(|n| *n >= min)
                .ok_or_else(|| format!("Invalid snippet {key}"))
        };
        Ok(Self {
            thread: string(v, "threadId")?.to_owned(),
            seq: positive("seq", 1)?,
            token: positive("token", 0)?,
            generation: positive("generation", 0)?,
        })
    }
    fn answer(&self, status: &str) -> Value {
        json!({"threadId":self.thread,"seq":self.seq,"token":self.token,"generation":self.generation,"status":status})
    }
}
struct Message {
    kind: String,
    status: String,
    chars: i64,
    generation: i64,
    complete: Option<i64>,
    bytes: usize,
}
fn message(db: &Connection, item: &Item) -> Result<Option<Message>> {
    Ok(db.query_row("SELECT m.kind,m.status,m.text_chars,coalesce(s.generation,0),s.complete_generation,coalesce(s.bytes,0)
        FROM messages m INDEXED BY message_excerpt_page LEFT JOIN message_snippets s ON s.seq=m.seq
        WHERE m.thread_id=?1 AND m.seq=?2", params![item.thread,item.seq], |r| Ok(Message { kind:r.get(0)?,status:r.get(1)?,chars:r.get(2)?,generation:r.get(3)?,complete:r.get(4)?,bytes:r.get::<_,i64>(5)? as usize })).optional()?)
}
fn still_current(db: &Connection, item: &Item) -> Result<bool> {
    Ok(db.query_row("SELECT coalesce(s.generation,0)=?3 FROM messages m INDEXED BY message_thread_lookup LEFT JOIN message_snippets s ON s.seq=m.seq WHERE m.seq=?1 AND m.thread_id=?2", params![item.seq,item.thread,item.generation], |r| r.get(0)).optional()?.unwrap_or(false))
}

#[derive(Default)]
struct State {
    owners: HashMap<String, Vec<Item>>,
    answers: HashMap<Item, Value>,
    failure: Option<String>,
}
struct Shared {
    state: Mutex<State>,
    wake: Condvar,
    epoch: AtomicU64,
    stop: AtomicBool,
    interrupt: Mutex<Option<rusqlite::InterruptHandle>>,
}
struct Worker {
    shared: Arc<Shared>,
}
impl Worker {
    fn start(path: PathBuf) -> Result<Self> {
        let shared = Arc::new(Shared {
            state: Mutex::new(State::default()),
            wake: Condvar::new(),
            epoch: AtomicU64::new(0),
            stop: AtomicBool::new(false),
            interrupt: Mutex::new(None),
        });
        let running = shared.clone();
        std::thread::Builder::new()
            .name("hey-code-snippets".into())
            .spawn(move || run_worker(&path, running))?;
        Ok(Self { shared })
    }
    fn request(&self, owner: &str, items: &[Item]) -> HashMap<Item, Value> {
        let mut state = self.shared.state.lock().unwrap();
        let changed = state.owners.get(owner).map(Vec::as_slice).unwrap_or(&[]) != items;
        if changed {
            if items.is_empty() {
                state.owners.remove(owner);
            } else {
                state.owners.insert(owner.to_owned(), items.to_vec());
            }
            let retained: HashSet<Item> = state.owners.values().flatten().cloned().collect();
            state.answers.retain(|item, _| retained.contains(item));
            self.shared.epoch.fetch_add(1, Ordering::Relaxed);
            self.shared.wake.notify_one();
        }
        if let Some(error) = &state.failure {
            return items
                .iter()
                .map(|item| {
                    let mut answer = item.answer("failed");
                    answer["error"] = json!(error);
                    (item.clone(), answer)
                })
                .collect();
        }
        items
            .iter()
            .filter_map(|item| {
                state
                    .answers
                    .get(item)
                    .map(|answer| (item.clone(), answer.clone()))
            })
            .collect()
    }
}
impl Drop for Worker {
    fn drop(&mut self) {
        let _state = self.shared.state.lock().unwrap();
        self.shared.stop.store(true, Ordering::Relaxed);
        if let Some(interrupt) = self.shared.interrupt.lock().unwrap().as_ref() {
            interrupt.interrupt();
        }
        self.shared.wake.notify_one();
    }
}
pub(crate) struct Snippets {
    path: Option<PathBuf>,
    worker: Option<Worker>,
}
impl Snippets {
    pub(crate) fn new(path: &Path) -> Self {
        Self {
            path: (path != Path::new(":memory:")).then(|| path.to_owned()),
            worker: None,
        }
    }
    pub(crate) fn call(&mut self, db: &mut Connection, v: &Value) -> Result<Value> {
        let owner = string(v, "owner")?;
        let raw = v["items"]
            .as_array()
            .ok_or("Snippet items must be an array")?;
        if raw.len() > 32 {
            return Err("At most 32 visible snippets can be requested".into());
        }
        let items = raw.iter().map(Item::parse).collect::<Result<Vec<_>>>()?;
        let answers = if let Some(path) = &self.path {
            if self.worker.is_none() && !items.is_empty() {
                self.worker = Some(Worker::start(path.clone())?);
            }
            self.worker
                .as_ref()
                .map(|worker| worker.request(owner, &items))
                .unwrap_or_default()
        } else {
            let mut answers = HashMap::new();
            for item in &items {
                let answer = resolve(db, item, &|| false).unwrap_or_else(|error| {
                    let mut answer = item.answer("failed");
                    answer["error"] = json!(error.to_string());
                    answer
                });
                answers.insert(item.clone(), answer);
            }
            cleanup(db)?;
            answers
        };
        let mut results = Vec::with_capacity(items.len());
        for item in items {
            let mut answer = answers
                .get(&item)
                .cloned()
                .unwrap_or_else(|| item.answer("pending"));
            match message(db, &item)? {
                None => answer = item.answer("missing"),
                Some(current) => {
                    if current.generation != item.generation && answer["status"] != "stale" {
                        answer = item.answer("pending");
                    }
                    if current.status == "streaming" {
                        answer = item.answer("pending");
                    }
                    answer["kind"] = json!(current.kind);
                }
            }
            results.push(answer);
        }
        Ok(json!({"items":results}))
    }
}

fn run_worker(path: &Path, shared: Arc<Shared>) {
    let mut db =
        match Connection::open_with_flags(path, rusqlite::OpenFlags::SQLITE_OPEN_READ_WRITE) {
            Ok(db) => db,
            Err(error) => {
                let mut state = shared.state.lock().unwrap();
                state.failure = Some(error.to_string());
                return;
            }
        };
    if let Err(error) = db.busy_timeout(Duration::ZERO) {
        shared.state.lock().unwrap().failure = Some(error.to_string());
        return;
    }
    *shared.interrupt.lock().unwrap() = Some(db.get_interrupt_handle());
    let mut observed: HashMap<i64, (i64, String, Instant)> = HashMap::new();
    while !shared.stop.load(Ordering::Relaxed) {
        let (epoch, items) = {
            let state = shared.state.lock().unwrap();
            (
                shared.epoch.load(Ordering::Relaxed),
                state
                    .owners
                    .values()
                    .flatten()
                    .cloned()
                    .collect::<HashSet<_>>(),
            )
        };
        observed.retain(|seq, _| items.iter().any(|item| item.seq == *seq));
        for item in &items {
            let seen = Cell::new(epoch);
            let retained = Cell::new(true);
            let cancelled = || {
                if shared.stop.load(Ordering::Relaxed) {
                    return true;
                }
                let current = shared.epoch.load(Ordering::Relaxed);
                if current != seen.get() {
                    retained.set(
                        shared
                            .state
                            .lock()
                            .unwrap()
                            .owners
                            .values()
                            .any(|items| items.contains(item)),
                    );
                    seen.set(current);
                }
                !retained.get()
            };
            if cancelled() {
                continue;
            }
            let result = (|| -> Result<Value> {
                let Some(current) = message(&db, item)? else {
                    return Ok(item.answer("missing"));
                };
                let previous = observed.entry(item.seq).or_insert_with(|| {
                    let since = if current.generation == 0 && current.status != "streaming" {
                        Instant::now() - SETTLE
                    } else {
                        Instant::now()
                    };
                    (current.generation, current.status.clone(), since)
                });
                if previous.0 != current.generation || previous.1 != current.status {
                    *previous = (current.generation, current.status.clone(), Instant::now());
                }
                if current.status == "streaming" {
                    return Ok(item.answer("pending"));
                }
                if current.generation == item.generation {
                    if let Some(answer) = shared
                        .state
                        .lock()
                        .unwrap()
                        .answers
                        .get(item)
                        .filter(|answer| answer["status"] == "ready")
                    {
                        return Ok(answer.clone());
                    }
                }
                if previous.2.elapsed() < SETTLE {
                    return Ok(item.answer("pending"));
                }
                resolve(&mut db, item, &cancelled)
            })();
            if cancelled() {
                continue;
            }
            let answer = match result {
                Ok(answer) => answer,
                Err(error) => {
                    if error
                        .downcast_ref::<rusqlite::Error>()
                        .is_some_and(|error| {
                            matches!(
                                error.sqlite_error_code(),
                                Some(
                                    rusqlite::ErrorCode::DatabaseBusy
                                        | rusqlite::ErrorCode::DatabaseLocked
                                )
                            )
                        })
                    {
                        item.answer("pending")
                    } else {
                        let mut answer = item.answer("failed");
                        answer["error"] = json!(error.to_string());
                        answer
                    }
                }
            };
            let mut state = shared.state.lock().unwrap();
            if state.owners.values().any(|items| items.contains(item)) {
                state.answers.insert(item.clone(), answer);
            }
        }
        if !shared.stop.load(Ordering::Relaxed) {
            let _ = cleanup(&mut db);
        }
        let state = shared.state.lock().unwrap();
        if !shared.stop.load(Ordering::Relaxed) && shared.epoch.load(Ordering::Relaxed) == epoch {
            let _ = shared
                .wake
                .wait_timeout(
                    state,
                    if items.is_empty() {
                        Duration::from_secs(1)
                    } else {
                        SETTLE
                    },
                )
                .unwrap();
        }
    }
    *shared.interrupt.lock().unwrap() = None;
}

fn resolve(db: &mut Connection, item: &Item, cancelled: &dyn Fn() -> bool) -> Result<Value> {
    let Some(current) = message(db, item)? else {
        return Ok(item.answer("missing"));
    };
    if current.status == "streaming" {
        return Ok(item.answer("pending"));
    }
    if current.generation != item.generation {
        return Ok(item.answer("stale"));
    }
    let preview = if current.chars <= 8192 {
        let text:String=db.query_row("SELECT substr(text,1,8192) FROM messages INDEXED BY message_excerpt_page WHERE thread_id=?1 AND seq=?2",params![item.thread,item.seq],|r|r.get(0))?;
        let offset = tokenize(db, &text, Some(item.token), cancelled)?
            .found
            .ok_or("Search token is outside the message")?;
        preview(&text, offset, false, false)
    } else {
        if current.complete != Some(item.generation) {
            build(db, item, cancelled)?;
        }
        if cancelled() || !still_current(db, item)? {
            return Ok(item.answer("pending"));
        }
        cached_preview(db, item, cancelled)?
    };
    if cancelled() || !still_current(db, item)? {
        return Ok(item.answer("pending"));
    }
    let mut answer = item.answer("ready");
    answer["text"] = json!(preview);
    answer["kind"] = json!(current.kind);
    Ok(answer)
}

struct Blob(*mut sqlite3_blob);
impl Drop for Blob {
    fn drop(&mut self) {
        unsafe {
            sqlite3_blob_close(self.0);
        }
    }
}
fn read_body(db: &mut Connection, item: &Item, cancelled: &dyn Fn() -> bool) -> Result<Vec<u8>> {
    let tx = db.transaction()?;
    if !still_current(&tx, item)? {
        return Err("Message changed while indexing".into());
    }
    let mut raw = ptr::null_mut();
    let rc = unsafe {
        sqlite3_blob_open(
            tx.handle(),
            c"main".as_ptr(),
            c"messages".as_ptr(),
            c"text".as_ptr(),
            item.seq,
            0,
            &mut raw,
        )
    };
    if rc != SQLITE_OK {
        return Err("Could not read message for indexing".into());
    }
    let blob = Blob(raw);
    let count = unsafe { sqlite3_blob_bytes(blob.0) } as usize;
    let mut bytes = Vec::new();
    bytes.try_reserve_exact(count)?;
    bytes.resize(count, 0);
    for offset in (0..count).step_by(32768) {
        if cancelled() {
            return Err("Snippet indexing cancelled".into());
        }
        let length = (count - offset).min(32768);
        if unsafe {
            sqlite3_blob_read(
                blob.0,
                bytes[offset..].as_mut_ptr().cast(),
                length as i32,
                offset as i32,
            )
        } != SQLITE_OK
        {
            return Err("Could not read message bytes".into());
        }
    }
    drop(blob);
    tx.commit()?;
    Ok(bytes)
}
fn build(db: &mut Connection, item: &Item, cancelled: &dyn Fn() -> bool) -> Result<()> {
    // Check writer availability before reading/tokenizing a potentially huge old body.
    let claim = {
        let tx = db.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        if cancelled() || !still_current(&tx, item)? {
            return Err("Message changed while indexing".into());
        }
        let claim:i64=tx.query_row("INSERT INTO message_snippets(seq,generation,complete_generation,cleanup,build_id) VALUES(?1,?2,NULL,1,random()) ON CONFLICT(seq) DO UPDATE SET complete_generation=NULL,cleanup=1,build_id=random() RETURNING build_id",params![item.seq,item.generation],|r|r.get(0))?;
        tx.commit()?;
        claim
    };
    let outcome = (|| -> Result<()> {
        let current = |db: &Connection| -> Result<bool> {
            Ok(still_current(db, item)?
            && db
                .query_row(
                    "SELECT build_id IS ?3 FROM message_snippets WHERE seq=?1 AND generation=?2",
                    params![item.seq, item.generation, claim],
                    |r| r.get::<_, bool>(0),
                )
                .optional()?
                .unwrap_or(false))
        };
        let bytes = read_body(db, item, cancelled)?;
        let points = tokenize(db, std::str::from_utf8(&bytes)?, None, cancelled)?.points;
        for (batch, raw) in bytes.chunks(BLOCK * 16).enumerate() {
            if cancelled() {
                return Err("Snippet indexing cancelled".into());
            }
            let mut encoded = Vec::new();
            for chunk in raw.chunks(BLOCK) {
                if cancelled() {
                    return Err("Snippet indexing cancelled".into());
                }
                let zipped = miniz_oxide::deflate::compress_to_vec(chunk, 1);
                encoded.push(if zipped.len() < chunk.len() {
                    (1, zipped)
                } else {
                    (0, chunk.to_vec())
                });
            }
            let tx = db.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
            if cancelled() || !current(&tx)? {
                return Err("Message changed while indexing".into());
            }
            {
                let mut put=tx.prepare_cached("INSERT INTO snippet_chunks VALUES(?1,?2,?3,?4,?5) ON CONFLICT(seq,generation,part) DO UPDATE SET codec=excluded.codec,body=excluded.body")?;
                for (part, (codec, body)) in encoded.iter().enumerate() {
                    put.execute(params![
                        item.seq,
                        item.generation,
                        (batch * 16 + part) as i64,
                        codec,
                        body
                    ])?;
                }
            }
            tx.commit()?;
        }
        for batch in points.chunks(128) {
            let tx = db.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
            if cancelled() || !current(&tx)? {
                return Err("Message changed while indexing".into());
            }
            {
                let mut put=tx.prepare_cached("INSERT INTO snippet_checkpoints VALUES(?1,?2,?3,?4) ON CONFLICT(seq,generation,token) DO UPDATE SET byte=excluded.byte")?;
                for &(token, byte) in batch {
                    put.execute(params![item.seq, item.generation, token, byte as i64])?;
                }
            }
            tx.commit()?;
        }
        let tx = db.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        if cancelled() || !current(&tx)? {
            return Err("Message changed while indexing".into());
        }
        tx.execute("UPDATE message_snippets SET complete_generation=generation,bytes=?3,build_id=NULL WHERE seq=?1 AND generation=?2",params![item.seq,item.generation,bytes.len() as i64])?;
        tx.commit()?;
        Ok(())
    })();
    if outcome.is_err() {
        // Only this claimant may abandon its staging; another Store's live build is untouched.
        let _=db.execute("UPDATE message_snippets SET build_id=NULL,complete_generation=-2,cleanup=1 WHERE seq=?1 AND generation=?2 AND build_id=?3",params![item.seq,item.generation,claim]);
    }
    outcome
}
fn cached_preview(db: &Connection, item: &Item, cancelled: &dyn Fn() -> bool) -> Result<String> {
    let current = message(db, item)?.ok_or("Message was removed")?;
    if current.complete != Some(item.generation) {
        return Err("Snippet cache is incomplete".into());
    }
    let (token,byte):(i64,usize)=db.query_row("SELECT token,byte FROM snippet_checkpoints WHERE seq=?1 AND generation=?2 AND token<=?3 ORDER BY token DESC LIMIT 1",params![item.seq,item.generation,item.token],|r|Ok((r.get(0)?,r.get::<_,i64>(1)? as usize)))?;
    let from = byte.saturating_sub(96);
    let end = (byte + 4096).min(current.bytes);
    let mut stmt=db.prepare_cached("SELECT codec,body FROM snippet_chunks WHERE seq=?1 AND generation=?2 AND part BETWEEN ?3 AND ?4 ORDER BY part")?;
    let chunks = stmt.query_map(
        params![
            item.seq,
            item.generation,
            (from / BLOCK) as i64,
            ((end.saturating_sub(1)) / BLOCK) as i64
        ],
        |r| Ok((r.get::<_, i64>(0)?, r.get::<_, Vec<u8>>(1)?)),
    )?;
    let mut bytes = Vec::with_capacity(BLOCK * 2);
    for chunk in chunks {
        let (codec, body) = chunk?;
        if codec == 0 {
            if body.len() > BLOCK {
                return Err("Invalid snippet block".into());
            }
            bytes.extend(body);
        } else if codec == 1 {
            bytes.extend(
                miniz_oxide::inflate::decompress_to_vec_with_limit(&body, BLOCK)
                    .map_err(|_| "Invalid compressed snippet block")?,
            );
        } else {
            return Err("Unknown snippet block encoding".into());
        }
    }
    let base = from / BLOCK * BLOCK;
    let mut start = from - base;
    let mut stop = (end - base).min(bytes.len());
    if start >= stop || byte < base || byte - base >= stop {
        return Err("Snippet blocks are incomplete".into());
    }
    while start < stop && bytes[start] & 0xc0 == 0x80 {
        start += 1;
    }
    while stop > start && std::str::from_utf8(&bytes[start..stop]).is_err() {
        if end - base - stop >= 3 {
            return Err("Invalid snippet UTF-8".into());
        }
        stop -= 1;
    }
    let text = std::str::from_utf8(&bytes[start..stop])?;
    let checkpoint = byte - base - start;
    let offset = tokenize(db, &text[checkpoint..], Some(item.token - token), cancelled)?
        .found
        .ok_or("Search token is outside its checkpoint")?
        + checkpoint;
    Ok(preview(
        text,
        offset,
        base + start > 0,
        base + stop < current.bytes,
    ))
}

fn preview(text: &str, hit: usize, before: bool, after: bool) -> String {
    let mut units = 0;
    let mut start = hit;
    for (byte, c) in text[..hit].char_indices().rev() {
        if units + c.len_utf16() > 24 {
            break;
        }
        units += c.len_utf16();
        start = byte;
    }
    if (before || start > 0)
        && let Some((byte, c)) = text[start..hit]
            .char_indices()
            .find(|(_, c)| c.is_whitespace())
    {
        start += byte + c.len_utf8();
    }
    let mut inspected = 0;
    let mut end = start;
    for (byte, c) in text[start..].char_indices() {
        if inspected + c.len_utf16() > 480 {
            break;
        }
        inspected += c.len_utf16();
        end = start + byte + c.len_utf8();
    }
    let cleaned = text[start..end].replace("**", "").replace('`', "");
    let collapsed = cleaned.split_whitespace().collect::<Vec<_>>().join(" ");
    let leading = before || start > 0;
    let mut trailing = after || end < text.len();
    let budget = 238;
    trailing |= collapsed.encode_utf16().count() > budget;
    let mut output = String::new();
    if leading {
        output.push('…');
    }
    let mut used = 0;
    for c in collapsed.chars() {
        if used + c.len_utf16() > budget {
            break;
        }
        used += c.len_utf16();
        output.push(c);
    }
    if trailing {
        output.push('…');
    }
    output
}
fn cleanup(db: &mut Connection) -> Result<()> {
    let entries=db.prepare_cached("SELECT seq,generation FROM message_snippets INDEXED BY snippet_cleanup WHERE cleanup=1 LIMIT 4")?.query_map([],|r|Ok((r.get::<_,i64>(0)?,r.get::<_,i64>(1)?)))?.collect::<rusqlite::Result<Vec<_>>>()?;
    for (seq, generation) in entries {
        let tx = db.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let exists: bool = tx.query_row(
            "SELECT EXISTS(SELECT 1 FROM messages INDEXED BY message_thread_lookup WHERE seq=?1)",
            [seq],
            |r| r.get(0),
        )?;
        let complete: Option<i64> = tx
            .query_row(
                "SELECT complete_generation FROM message_snippets WHERE seq=?1 AND generation=?2",
                params![seq, generation],
                |r| r.get(0),
            )
            .optional()?
            .flatten();
        // Generic cleanup never touches another connection's active current-generation build.
        let ceiling = if !exists || complete == Some(-2) {
            generation.saturating_add(1)
        } else {
            generation
        };
        let chunks=tx.execute("DELETE FROM snippet_chunks WHERE rowid IN(SELECT rowid FROM snippet_chunks WHERE seq=?1 AND generation<?2 LIMIT 16)",params![seq,ceiling])?;
        let points=tx.execute("DELETE FROM snippet_checkpoints WHERE (seq,generation,token) IN(SELECT seq,generation,token FROM snippet_checkpoints WHERE seq=?1 AND generation<?2 LIMIT 128)",params![seq,ceiling])?;
        if chunks < 16 && points < 128 {
            if exists {
                tx.execute("UPDATE message_snippets SET cleanup=0,complete_generation=CASE WHEN complete_generation=-2 THEN -1 ELSE complete_generation END WHERE seq=?1 AND generation=?2",params![seq,generation])?;
            } else {
                tx.execute(
                    "DELETE FROM message_snippets WHERE seq=?1 AND generation=?2",
                    params![seq, generation],
                )?;
            }
        }
        tx.commit()?;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::Store;
    pub(super) struct Fixture(pub(super) PathBuf);
    impl Fixture {
        pub(super) fn new() -> Self {
            static NEXT: AtomicU64 = AtomicU64::new(0);
            let path = Path::new(env!("CARGO_MANIFEST_DIR")).join(format!(
                "../.build/snippet-tests/{}-{}",
                std::process::id(),
                NEXT.fetch_add(1, Ordering::Relaxed)
            ));
            std::fs::create_dir_all(&path).unwrap();
            Self(path)
        }
    }
    impl Drop for Fixture {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }
    pub(super) fn setup(path: &Path) -> Store {
        let mut store = Store::open(path).unwrap();
        store.call(&json!({"op":"write","projects":[{"id":"p","title":"Workspace"}],"threads":[{"id":"t","projectId":"p","title":"Saved chat","provider":"codex","updatedAt":2}]})).unwrap();
        store
    }
    pub(super) fn put(store: &mut Store, id: &str, text: &str, status: &str) {
        store.call(&json!({"op":"write","messages":[{"threadId":"t","id":id,"kind":"tool","text":text,"status":status}]})).unwrap();
    }
    fn item(store: &mut Store, query: &str) -> Value {
        let search = store
            .call(&json!({"op":"searchThreads","query":query}))
            .unwrap();
        let result = &search["items"][0];
        let mut item = result["bodyMatch"].clone();
        item["threadId"] = result["id"].clone();
        item
    }
    fn request(store: &mut Store, item: &Value) -> Value {
        store
            .call(&json!({"op":"searchSnippets","owner":"palette","items":[item]}))
            .unwrap()["items"][0]
            .clone()
    }
    fn wait_status(store: &mut Store, item: &Value, status: &str) -> Value {
        let deadline = Instant::now() + Duration::from_secs(15);
        loop {
            let answer = request(store, item);
            if answer["status"] == status {
                return answer;
            }
            assert!(Instant::now() < deadline, "Expected {status}, got {answer}");
            assert_ne!(answer["status"], "failed", "{answer}");
            std::thread::sleep(Duration::from_millis(10));
        }
    }
    #[test]
    fn positions_are_paired_with_the_selected_message_and_only_body_results() {
        let mut s = setup(Path::new(":memory:"));
        put(&mut s, "first", "before before **needle** after", "");
        put(&mut s, "second", "needle other", "");
        let hit = item(&mut s, "needle");
        assert_eq!(hit["token"], 2);
        assert_eq!(hit["generation"], 0);
        let answer = request(&mut s, &hit);
        assert_eq!(answer["status"], "ready");
        assert_eq!(answer["kind"], "tool");
        assert_eq!(answer["text"], "before before needle after");
        for query in ["", "Saved", "Workspace"] {
            let page = s
                .call(&json!({"op":"searchThreads","query":query}))
                .unwrap();
            assert!(page["items"][0].get("bodyMatch").is_none());
        }
        let scoped = s
            .call(&json!({"op":"searchThreads","query":"needle","projectIds":["p"]}))
            .unwrap();
        assert_eq!(scoped["items"][0]["bodyMatch"]["seq"], hit["seq"]);
    }
    #[test]
    fn generation_closes_first_hydration_race_and_ignores_status_and_origin() {
        let mut s = setup(Path::new(":memory:"));
        put(&mut s, "first", "first needle", "");
        let old = item(&mut s, "needle");
        assert_eq!(
            s.db.query_row("SELECT count(*) FROM message_snippets", [], |r| r
                .get::<_, i64>(0))
                .unwrap(),
            0
        );
        put(&mut s, "first", "new words move the needle", "");
        assert_eq!(request(&mut s, &old)["status"], "stale");
        let current = item(&mut s, "needle");
        assert_eq!(current["generation"], 1);
        assert_eq!(current["token"], 4);
        s.db.execute(
            "UPDATE messages SET status='done',revision=revision+1 WHERE item_id='first'",
            [],
        )
        .unwrap();
        assert_eq!(item(&mut s, "needle"), current);
        assert_eq!(request(&mut s, &current)["status"], "ready");
        s.call(&json!({"op":"write","projects":[{"id":"configured","title":"Configured"}]}))
            .unwrap();
        let tx = s.db.transaction().unwrap();
        crate::execution::reconcile_import_project(&tx, "t", "configured").unwrap();
        tx.commit().unwrap();
        assert_eq!(item(&mut s, "needle"), current);
        assert_eq!(request(&mut s, &current)["status"], "ready");
        let scoped = s
            .call(&json!({"op":"searchThreads","query":"needle","projectIds":["configured"]}))
            .unwrap();
        assert_eq!(scoped["items"][0]["bodyMatch"]["generation"], 1);
    }
    #[test]
    fn arbitrary_unicode_tails_giant_tokens_and_utf16_formatting() {
        let cases = [
            (
                "tail",
                format!(
                    "{} **needle** `日本語` e\u{301} 🦀 τέλος",
                    "café 日本語 alpha βeta ".repeat(160_000)
                ),
                "needle",
                "needle",
            ),
            (
                "giant",
                format!("pre gigantic{} tail", "z".repeat(1024 * 1024)),
                "gigantic",
                "gigantic",
            ),
            (
                "aftergiant",
                format!("pre {} needle end", "z".repeat(1024 * 1024)),
                "needle",
                "needle",
            ),
            (
                "gap",
                format!("pre {}needle end", "-".repeat(1024 * 1024)),
                "needle",
                "needle",
            ),
            (
                "split",
                format!("{} 日本語 e\u{301} needle τέλος", "a ".repeat(8190)),
                "日本語",
                "日本語",
            ),
        ];
        for (name, text, query, expected) in cases {
            let mut s = setup(Path::new(":memory:"));
            put(&mut s, name, &text, "");
            let hit = item(&mut s, query);
            let answer = request(&mut s, &hit);
            assert_eq!(answer["status"], "ready", "{name}: {answer}");
            let preview = answer["text"].as_str().unwrap();
            assert!(preview.contains(expected), "{name}: {preview}");
            assert!(preview.encode_utf16().count() <= 240);
            assert!(!preview.contains("**"));
            assert!(!preview.contains('`'));
            assert!(
                s.db.query_row("SELECT count(*) FROM snippet_chunks", [], |r| r
                    .get::<_, i64>(0))
                    .unwrap()
                    > 0
            );
        }
        let text = format!("{} **needle** {}", "🦀".repeat(20), "é🦀 ".repeat(500));
        let hit = text.find("needle").unwrap();
        let result = preview(&text, hit, false, false);
        assert!(result.contains("needle"));
        assert!(result.starts_with('…'));
        assert!(result.ends_with('…'));
        assert!(result.encode_utf16().count() <= 240);
        let text = format!("{} near needle", "x".repeat(100));
        assert_eq!(
            preview(&text, text.find("needle").unwrap(), false, false),
            "…near needle"
        );
        let text = format!("needle{}", "z".repeat(300));
        assert_eq!(preview(&text, 0, false, false).encode_utf16().count(), 239);
    }
    #[test]
    fn shrink_delete_and_cancellation_never_publish_old_chunks() {
        let mut s = setup(Path::new(":memory:"));
        put(
            &mut s,
            "m",
            &format!("{} needle", "filler ".repeat(180_000)),
            "",
        );
        let hit = item(&mut s, "needle");
        assert_eq!(request(&mut s, &hit)["status"], "ready");
        put(&mut s, "m", "short needle", "");
        assert_eq!(request(&mut s, &hit)["status"], "stale");
        let next = item(&mut s, "needle");
        assert_eq!(request(&mut s, &next)["text"], "short needle");
        for _ in 0..100 {
            cleanup(&mut s.db).unwrap();
        }
        assert_eq!(
            s.db.query_row("SELECT count(*) FROM snippet_chunks", [], |r| r
                .get::<_, i64>(0))
                .unwrap(),
            0
        );
        put(
            &mut s,
            "m",
            &format!("{} needle", "new ".repeat(300_000)),
            "",
        );
        let latest = item(&mut s, "needle");
        let parsed = Item::parse(&latest).unwrap();
        assert!(build(&mut s.db, &parsed, &|| true).is_err());
        assert_ne!(
            message(&s.db, &parsed).unwrap().unwrap().complete,
            Some(parsed.generation)
        );
        s.db.execute("DELETE FROM messages WHERE item_id='m'", [])
            .unwrap();
        assert_eq!(request(&mut s, &latest)["status"], "missing");
        cleanup(&mut s.db).unwrap();
        assert_eq!(
            s.db.query_row("SELECT count(*) FROM message_snippets", [], |r| r
                .get::<_, i64>(0))
                .unwrap(),
            0
        );
    }
    #[test]
    fn import_replacement_advances_body_generation() {
        let fixture = Fixture::new();
        let path = fixture.0.join("session.jsonl");
        let mut s = Store::open(Path::new(":memory:")).unwrap();
        let record = |text: &str| {
            format!(
                "{}\n",
                json!({"type":"assistant","uuid":"same","sessionId":"saved","cwd":"/work/native","message":{"content":[{"type":"text","text":text}]}})
            )
        };
        std::fs::write(&path, record("before needle")).unwrap();
        s.call(&json!({"op":"import","provider":"claude","path":path}))
            .unwrap();
        s.call(&json!({"op":"openThread","id":"claude:saved"}))
            .unwrap();
        let first = item(&mut s, "needle");
        std::fs::write(
            &path,
            format!(
                "{}{}",
                record("before needle"),
                record("changed several words needle")
            ),
        )
        .unwrap();
        s.call(&json!({"op":"import","provider":"claude","path":path}))
            .unwrap();
        let second = item(&mut s, "needle");
        assert_eq!(first["seq"], second["seq"]);
        assert!(second["generation"].as_i64().unwrap() > first["generation"].as_i64().unwrap());
        assert_eq!(request(&mut s, &first)["status"], "stale");
        assert_eq!(request(&mut s, &second)["status"], "ready");
    }
    #[test]
    fn disk_worker_yields_to_store_handles_streaming_and_cancels() {
        let fixture = Fixture::new();
        let path = fixture.0.join("history.db");
        let mut s = setup(&path);
        let text = format!("{} needle τέλος", "alpha café 日本語 ".repeat(400_000));
        put(&mut s, "large", &text, "");
        let hit = item(&mut s, "needle");
        let lock = Connection::open(&path).unwrap();
        lock.execute_batch("BEGIN IMMEDIATE").unwrap();
        assert_eq!(request(&mut s, &hit)["status"], "pending");
        std::thread::sleep(Duration::from_millis(350));
        let start = Instant::now();
        assert_eq!(s.call(&json!({"op":"stats"})).unwrap()["messages"], 1);
        println!(
            "SNIPPET_FOREGROUND_WITH_WRITER_LOCK_US {}",
            start.elapsed().as_micros()
        );
        assert_eq!(request(&mut s, &hit)["status"], "pending");
        s.call(&json!({"op":"searchSnippets","owner":"palette","items":[]}))
            .unwrap();
        lock.execute_batch("ROLLBACK").unwrap();
        assert!(
            s.snippets
                .worker
                .as_ref()
                .unwrap()
                .shared
                .state
                .lock()
                .unwrap()
                .owners
                .is_empty()
        );
        // Another viewport changes continuously; the retained giant row must still finish.
        let deadline = Instant::now() + Duration::from_secs(5);
        let mut turn = 0;
        let ready = loop {
            turn += 1;
            let mut other = hit.clone();
            other["seq"] = json!(1_000_000 + turn);
            s.call(&json!({"op":"searchSnippets","owner":"other-view","items":[other]}))
                .unwrap();
            let answer = request(&mut s, &hit);
            if answer["status"] == "ready" {
                break answer;
            }
            assert!(
                Instant::now() < deadline,
                "Retained build starved: {answer}"
            );
            assert_ne!(answer["status"], "failed", "{answer}");
            std::thread::sleep(Duration::from_millis(5));
        };
        s.call(&json!({"op":"searchSnippets","owner":"other-view","items":[]}))
            .unwrap();
        assert!(ready["text"].as_str().unwrap().contains("needle"));
        s.db.execute("UPDATE messages SET status='streaming',text=text||' next',revision=revision+1,text_chars=text_chars+5",[]).unwrap();
        assert_eq!(request(&mut s, &hit)["status"], "pending");
        std::thread::sleep(Duration::from_millis(350));
        assert_eq!(request(&mut s, &hit)["status"], "pending");
        s.db.execute("UPDATE messages SET status=''", []).unwrap();
        wait_status(&mut s, &hit, "stale");
        let updated = item(&mut s, "needle");
        let result = wait_status(&mut s, &updated, "ready");
        assert!(result["text"].as_str().unwrap().contains("next"));
        s.db.execute("DELETE FROM messages", []).unwrap();
        assert_eq!(request(&mut s, &updated)["status"], "missing");
        let shared = s.snippets.worker.as_ref().unwrap().shared.clone();
        let start = Instant::now();
        drop(s);
        println!("SNIPPET_STORE_DROP_US {}", start.elapsed().as_micros());
        let deadline = Instant::now() + Duration::from_secs(5);
        while shared.interrupt.lock().unwrap().is_some() {
            assert!(Instant::now() < deadline);
            std::thread::sleep(Duration::from_millis(10));
        }
    }
    #[test]
    fn many_hits_in_one_thread_and_unrelated_hits_do_not_enter_hydration() {
        let mut s = setup(Path::new(":memory:"));
        s.call(&json!({"op":"write","threads":[{"id":"other","projectId":"p","title":"Other chat","provider":"codex","updatedAt":1}]})).unwrap();
        let tx = s.db.transaction().unwrap();
        {
            let mut put=tx.prepare("INSERT INTO messages(thread_id,item_id,kind,text,text_chars) VALUES(?1,?2,'tool','before common needle',20)").unwrap();
            for n in 0..120_000 {
                put.execute(params![
                    if n < 100_000 { "t" } else { "other" },
                    n.to_string()
                ])
                .unwrap();
            }
        }
        tx.commit().unwrap();
        let start = Instant::now();
        let hit = item(&mut s, "common");
        let elapsed = start.elapsed();
        assert_eq!(hit["seq"], 1);
        assert_eq!(hit["token"], 1);
        fn match_steps(db: &Connection) -> i64 {
            unsafe {
                let mut statement = sqlite3_next_stmt(db.handle(), ptr::null_mut());
                let mut steps = 0;
                while !statement.is_null() {
                    let sql = sqlite3_sql(statement);
                    if !sql.is_null()
                        && std::ffi::CStr::from_ptr(sql)
                            .to_string_lossy()
                            .contains("message_search MATCH")
                    {
                        steps +=
                            sqlite3_stmt_status(statement, SQLITE_STMTSTATUS_VM_STEP, 0) as i64;
                    }
                    statement = sqlite3_next_stmt(db.handle(), statement);
                }
                steps
            }
        }
        let before = match_steps(&s.db);
        let start = Instant::now();
        assert_eq!(request(&mut s, &hit)["status"], "ready");
        let hydration = start.elapsed();
        assert_eq!(match_steps(&s.db), before);
        println!(
            "SNIPPET_COMMON_100K_OTHER_20K search_us={} search_vm_steps={before} hydration_us={}",
            elapsed.as_micros(),
            hydration.as_micros()
        );
        assert!(
            before < 12_000_000,
            "Unexpected repeated search scans: {before}"
        );
    }
}

#[cfg(test)]
mod lifecycle_tests {
    use super::*;
    use crate::Store;
    fn fixture() -> (Store, Item) {
        let mut s = Store::open(Path::new(":memory:")).unwrap();
        s.call(&json!({"op":"write","projects":[{"id":"p","title":"P"}],"threads":[{"id":"t","title":"Chat","projectId":"p","provider":"codex"}],"messages":[{"threadId":"t","id":"m","kind":"tool","text":format!("{} needle","context ".repeat(30000))}]})).unwrap();
        let page = s
            .call(&json!({"op":"searchThreads","query":"needle"}))
            .unwrap();
        let mut hit = page["items"][0]["bodyMatch"].clone();
        hit["threadId"] = json!("t");
        (s, Item::parse(&hit).unwrap())
    }
    #[test]
    fn successful_rebuilds_and_cancelled_staging_are_reclaimed_in_batches() {
        let (mut s, mut hit) = fixture();
        for round in 0..3 {
            build(&mut s.db, &hit, &|| false).unwrap();
            assert_eq!(
                message(&s.db, &hit).unwrap().unwrap().complete,
                Some(hit.generation)
            );
            for _ in 0..100 {
                cleanup(&mut s.db).unwrap();
            }
            let old: i64 =
                s.db.query_row(
                    "SELECT count(*) FROM snippet_chunks WHERE generation!=?1",
                    [hit.generation],
                    |r| r.get(0),
                )
                .unwrap();
            assert_eq!(old, 0);
            assert_eq!(
                s.db.query_row(
                    "SELECT cleanup FROM message_snippets WHERE seq=?1",
                    [hit.seq],
                    |r| r.get::<_, i64>(0)
                )
                .unwrap(),
                0
            );
            if round < 2 {
                s.db.execute(
                    "UPDATE messages SET text=text||' append',text_chars=text_chars+7",
                    [],
                )
                .unwrap();
                hit.generation += 1;
            }
        }
        s.db.execute(
            "UPDATE messages SET text=text||' more',text_chars=text_chars+5",
            [],
        )
        .unwrap();
        hit.generation += 1;
        // The claim changes one row; cancel once a chunk batch has also been staged.
        let handle = unsafe { s.db.handle() };
        let changes = unsafe { sqlite3_total_changes64(handle) };
        let cancelled = || unsafe { sqlite3_total_changes64(handle) } > changes + 1;
        assert!(build(&mut s.db, &hit, &cancelled).is_err());
        assert!(
            s.db.query_row(
                "SELECT count(*) FROM snippet_chunks WHERE generation=?1",
                [hit.generation],
                |r| r.get::<_, i64>(0)
            )
            .unwrap()
                > 0
        );
        for _ in 0..100 {
            cleanup(&mut s.db).unwrap();
        }
        assert_eq!(
            s.db.query_row("SELECT count(*) FROM snippet_chunks", [], |r| r
                .get::<_, i64>(0))
                .unwrap(),
            0
        );
        assert_eq!(
            s.db.query_row("SELECT count(*) FROM snippet_checkpoints", [], |r| r
                .get::<_, i64>(0))
                .unwrap(),
            0
        );
    }
    #[test]
    fn giant_unicode61_spans_observe_cancel_after_native_scan() {
        let s = Store::open(Path::new(":memory:")).unwrap();
        for character in ['z', '-'] {
            let text = character.to_string().repeat(32 * 1024 * 1024);
            let stop = Arc::new(AtomicBool::new(false));
            let signal = stop.clone();
            let thread = std::thread::spawn(move || {
                std::thread::sleep(Duration::from_millis(2));
                signal.store(true, Ordering::Relaxed);
            });
            let start = Instant::now();
            assert!(tokenize(&s.db, &text, None, &|| stop.load(Ordering::Relaxed)).is_err());
            thread.join().unwrap();
            println!(
                "SNIPPET_GIANT_SPAN_CANCEL character={character} bytes={} elapsed_us={}",
                text.len(),
                start.elapsed().as_micros()
            );
        }
    }
}

#[cfg(test)]
mod cross_store_tests {
    use super::*;
    use crate::Store;
    #[test]
    fn idle_cleanup_preserves_another_stores_active_claim() {
        let fixture = super::tests::Fixture::new();
        let path = fixture.0.join("shared.db");
        let mut first = super::tests::setup(&path);
        super::tests::put(
            &mut first,
            "m",
            &format!("{} needle", "context ".repeat(30000)),
            "",
        );
        let page = first
            .call(&json!({"op":"searchThreads","query":"needle"}))
            .unwrap();
        let mut request = page["items"][0]["bodyMatch"].clone();
        request["threadId"] = json!("t");
        let item = Item::parse(&request).unwrap();
        let second = std::cell::RefCell::new(Store::open(&path).unwrap());
        let handle = unsafe { first.db.handle() };
        let initial = unsafe { sqlite3_total_changes64(handle) };
        let cleaned = Cell::new(false);
        let callback = || {
            if !cleaned.get() && unsafe { sqlite3_total_changes64(handle) } > initial {
                cleaned.set(true);
                cleanup(&mut second.borrow_mut().db).unwrap();
            }
            false
        };
        build(&mut first.db, &item, &callback).unwrap();
        assert!(cleaned.get());
        assert_eq!(
            message(&first.db, &item).unwrap().unwrap().complete,
            Some(item.generation)
        );
        assert!(
            cached_preview(&first.db, &item, &|| false)
                .unwrap()
                .contains("needle")
        );
    }
}
