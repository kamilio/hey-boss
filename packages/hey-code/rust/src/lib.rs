//! Indexed, paged conversation storage. A handle belongs to one serial Swift actor.
use rusqlite::{Connection, OptionalExtension, params};
use serde_json::{Value, json};
use std::ffi::{CStr, CString, c_char};
use std::os::unix::fs::OpenOptionsExt;
use std::path::Path;
mod import;

pub struct Store {
    db: Connection,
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
        let db = Connection::open(path)?;
        db.busy_timeout(std::time::Duration::from_secs(2))?;
        db.execute_batch("PRAGMA journal_mode=WAL; PRAGMA foreign_keys=ON;
          CREATE TABLE IF NOT EXISTS imports(path TEXT PRIMARY KEY,provider TEXT NOT NULL,device INTEGER NOT NULL,inode INTEGER NOT NULL,offset INTEGER NOT NULL,length INTEGER NOT NULL,modified INTEGER NOT NULL,nanos INTEGER NOT NULL,anchor BLOB NOT NULL,thread_id TEXT UNIQUE,title_set INTEGER NOT NULL DEFAULT 0);
          CREATE TABLE IF NOT EXISTS projects(id TEXT PRIMARY KEY,title TEXT NOT NULL,path TEXT NOT NULL DEFAULT '',environment TEXT NOT NULL DEFAULT '');
          CREATE INDEX IF NOT EXISTS project_order ON projects(title COLLATE NOCASE,id);
          CREATE TABLE IF NOT EXISTS threads(id TEXT PRIMARY KEY,project_id TEXT NOT NULL REFERENCES projects(id),title TEXT NOT NULL,provider TEXT NOT NULL,status TEXT NOT NULL,updated_at INTEGER NOT NULL,goal TEXT,parent_id TEXT);
          CREATE INDEX IF NOT EXISTS thread_order ON threads(project_id,updated_at DESC,id);
          CREATE INDEX IF NOT EXISTS thread_parent ON threads(parent_id);
          CREATE TABLE IF NOT EXISTS messages(seq INTEGER PRIMARY KEY AUTOINCREMENT,thread_id TEXT NOT NULL REFERENCES threads(id),item_id TEXT NOT NULL,kind TEXT NOT NULL,text TEXT NOT NULL,text_chars INTEGER NOT NULL,status TEXT NOT NULL DEFAULT '',UNIQUE(thread_id,item_id));
          CREATE INDEX IF NOT EXISTS message_page ON messages(thread_id,seq);
          CREATE VIRTUAL TABLE IF NOT EXISTS project_search USING fts5(id UNINDEXED,title,path,environment);
          CREATE VIRTUAL TABLE IF NOT EXISTS thread_search USING fts5(id UNINDEXED,title);
          CREATE TRIGGER IF NOT EXISTS project_insert AFTER INSERT ON projects BEGIN INSERT INTO project_search(rowid,id,title,path,environment) VALUES(new.rowid,new.id,new.title,new.path,new.environment); END;
          CREATE TRIGGER IF NOT EXISTS project_update AFTER UPDATE ON projects BEGIN DELETE FROM project_search WHERE rowid=old.rowid; INSERT INTO project_search(rowid,id,title,path,environment) VALUES(new.rowid,new.id,new.title,new.path,new.environment); END;
          CREATE TRIGGER IF NOT EXISTS thread_insert AFTER INSERT ON threads BEGIN INSERT INTO thread_search(rowid,id,title) VALUES(new.rowid,new.id,new.title); END;
          CREATE TRIGGER IF NOT EXISTS thread_update AFTER UPDATE OF title ON threads WHEN old.title != new.title BEGIN DELETE FROM thread_search WHERE rowid=old.rowid; INSERT INTO thread_search(rowid,id,title) VALUES(new.rowid,new.id,new.title); END;")?;
        Ok(Self { db })
    }
    pub fn call(&mut self, request: &Value) -> Result<Value> {
        match string(request, "op")? {
            "write" => self.write(request),
            "import" => self.import(request),
            "projects" => self.projects(request),
            "threads" => self.threads(request),
            "subagents" => self.subagents(request),
            "messages" => self.messages(request),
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
        for p in v["projects"].as_array().into_iter().flatten() {
            tx.execute("INSERT INTO projects(id,title,path,environment) VALUES(?1,?2,?3,?4) ON CONFLICT(id) DO UPDATE SET title=excluded.title,path=excluded.path,environment=excluded.environment",params![string(p,"id")?,string(p,"title")?,p["path"].as_str().unwrap_or(""),p["environment"].as_str().unwrap_or("")])?;
        }
        for t in v["threads"].as_array().into_iter().flatten() {
            let provider = string(t, "provider")?;
            if !["codex", "claude"].contains(&provider) {
                return Err("Unknown provider".into());
            }
            tx.execute("INSERT INTO threads(id,project_id,title,provider,status,updated_at,goal,parent_id) VALUES(?1,?2,?3,?4,?5,?6,?7,?8) ON CONFLICT(id) DO UPDATE SET project_id=excluded.project_id,title=excluded.title,provider=excluded.provider,status=excluded.status,updated_at=excluded.updated_at,goal=CASE WHEN ?9 THEN excluded.goal ELSE threads.goal END,parent_id=CASE WHEN ?10 THEN excluded.parent_id ELSE threads.parent_id END",params![string(t,"id")?,string(t,"projectId")?,string(t,"title")?,provider,t["status"].as_str().unwrap_or("idle"),t["updatedAt"].as_i64().unwrap_or(0),t.get("goal").filter(|g|!g.is_null()).map(Value::to_string),t["parentId"].as_str(),t.get("goal").is_some(),t.get("parentId").is_some()])?;
        }
        let messages = v["messages"].as_array().map(Vec::as_slice).unwrap_or(&[]);
        if messages.len() > 1000 {
            return Err("Write at most 1000 messages per batch".into());
        }
        for m in messages {
            tx.execute("INSERT INTO messages(thread_id,item_id,kind,text,status,text_chars) VALUES(?1,?2,?3,?4,?5,?6) ON CONFLICT(thread_id,item_id) DO UPDATE SET kind=excluded.kind,text=excluded.text,status=excluded.status,text_chars=excluded.text_chars",params![string(m,"threadId")?,string(m,"id")?,string(m,"kind")?,m["text"].as_str().unwrap_or(""),m["status"].as_str().unwrap_or(""),m["text"].as_str().unwrap_or("").chars().count() as i64])?;
        }
        tx.commit()?;
        Ok(json!({"written":messages.len()}))
    }
    fn projects(&self, v: &Value) -> Result<Value> {
        let query = search(&v["query"]);
        let thread_query = search(&v["threadQuery"]);
        let max = limit(v);
        let mut stmt=self.db.prepare_cached("SELECT id,title,path,environment FROM projects WHERE (?1='' OR id IN(SELECT id FROM project_search WHERE project_search MATCH ?1)) AND (?5='' OR id IN(SELECT t.project_id FROM thread_search JOIN threads AS t ON t.rowid=thread_search.rowid WHERE thread_search MATCH ?5 AND t.parent_id IS NULL)) AND (title COLLATE NOCASE>?2 OR (title COLLATE NOCASE=?2 AND id>?3)) ORDER BY title COLLATE NOCASE,id LIMIT ?4")?;
        let items=stmt.query_map(params![query,v["afterTitle"].as_str().unwrap_or(""),v["afterId"].as_str().unwrap_or(""),(max+1) as i64,thread_query],|r|Ok(json!({"id":r.get::<_,String>(0)?,"title":r.get::<_,String>(1)?,"path":r.get::<_,String>(2)?,"environment":r.get::<_,String>(3)?})))?.collect::<std::result::Result<Vec<_>,_>>()?;
        let more = items.len() > max;
        Ok(json!({"items":items.into_iter().take(max).collect::<Vec<_>>(),"hasMore":more}))
    }
    fn threads(&self, v: &Value) -> Result<Value> {
        let query = search(&v["query"]);
        let max = limit(v);
        let mut stmt=self.db.prepare_cached("SELECT id,title,provider,status,updated_at,project_id FROM threads WHERE project_id=?1 AND parent_id IS NULL AND (?2='' OR id IN(SELECT id FROM thread_search WHERE thread_search MATCH ?2)) AND (updated_at<?3 OR (updated_at=?3 AND id>?4)) ORDER BY updated_at DESC,id LIMIT ?5")?;
        let items=stmt.query_map(params![string(v,"projectId")?,query,v["afterTime"].as_i64().unwrap_or(i64::MAX),v["afterId"].as_str().unwrap_or(""),(max+1) as i64],|r|Ok(json!({"id":r.get::<_,String>(0)?,"title":r.get::<_,String>(1)?,"provider":r.get::<_,String>(2)?,"status":r.get::<_,String>(3)?,"updatedAt":r.get::<_,i64>(4)?,"projectId":r.get::<_,String>(5)?})))?.collect::<std::result::Result<Vec<_>,_>>()?;
        let more = items.len() > max;
        Ok(json!({"items":items.into_iter().take(max).collect::<Vec<_>>(),"hasMore":more}))
    }
    fn thread(&self, id: &str) -> Result<Value> {
        let value=self.db.query_row("SELECT id,project_id,title,provider,status,updated_at,goal,parent_id FROM threads WHERE id=?1",[id],|r|{
            let goal:Option<String>=r.get(6)?;
            Ok(json!({"id":r.get::<_,String>(0)?,"projectId":r.get::<_,String>(1)?,"title":r.get::<_,String>(2)?,"provider":r.get::<_,String>(3)?,"status":r.get::<_,String>(4)?,"updatedAt":r.get::<_,i64>(5)?,"goal":goal.and_then(|g|serde_json::from_str::<Value>(&g).ok()),"parentId":r.get::<_,Option<String>>(7)?}))
        }).optional()?;
        let children = self.subagents(&json!({"parentId":id,"limit":2}))?;
        Ok(
            json!({"thread":value,"subagents":children["items"],"hasMoreSubagents":children["hasMore"]}),
        )
    }
    fn subagents(&self, v: &Value) -> Result<Value> {
        let max = limit(v);
        // The parent index includes rowid. Creation order stays stable during status updates.
        let mut stmt = self.db.prepare_cached("SELECT rowid,id,project_id,title,provider,status,updated_at FROM threads WHERE parent_id=?1 AND rowid<?2 AND (?3='' OR rowid IN(SELECT rowid FROM thread_search WHERE thread_search MATCH ?3)) ORDER BY rowid DESC LIMIT ?4")?;
        let items = stmt.query_map(params![string(v,"parentId")?,v["before"].as_i64().unwrap_or(i64::MAX),search(&v["query"]),(max+1) as i64], |r| Ok(json!({"sequence":r.get::<_,i64>(0)?,"id":r.get::<_,String>(1)?,"projectId":r.get::<_,String>(2)?,"title":r.get::<_,String>(3)?,"provider":r.get::<_,String>(4)?,"status":r.get::<_,String>(5)?,"updatedAt":r.get::<_,i64>(6)?})))?.collect::<std::result::Result<Vec<_>,_>>()?;
        let more = items.len() > max;
        Ok(json!({"items":items.into_iter().take(max).collect::<Vec<_>>(),"hasMore":more}))
    }
    fn messages(&self, v: &Value) -> Result<Value> {
        let id = string(v, "threadId")?;
        let max = limit(v);
        let after = v["after"].as_i64();
        let sql = if after.is_some() {
            "SELECT seq,item_id,kind,substr(text,1,8192),status,text_chars>8192 FROM messages WHERE thread_id=?1 AND seq>?2 ORDER BY seq LIMIT ?3"
        } else {
            "SELECT seq,item_id,kind,substr(text,1,8192),status,text_chars>8192 FROM messages WHERE thread_id=?1 AND seq<?2 ORDER BY seq DESC LIMIT ?3"
        };
        let mut stmt = self.db.prepare_cached(sql)?;
        let mut items=stmt.query_map(params![id,after.unwrap_or_else(||v["before"].as_i64().unwrap_or(i64::MAX)) ,max as i64],|r|Ok(json!({"sequence":r.get::<_,i64>(0)?,"id":r.get::<_,String>(1)?,"kind":r.get::<_,String>(2)?,"text":r.get::<_,String>(3)?,"status":r.get::<_,String>(4)?,"truncated":r.get::<_,bool>(5)?})))?.collect::<std::result::Result<Vec<_>,_>>()?;
        if after.is_none() {
            items.reverse();
        }
        let mut older = false;
        let mut newer = false;
        if let (Some(first), Some(last)) = (items.first(), items.last()) {
            older = self.db.query_row(
                "SELECT EXISTS(SELECT 1 FROM messages WHERE thread_id=?1 AND seq<?2)",
                params![id, first["sequence"].as_i64()],
                |r| r.get(0),
            )?;
            newer = self.db.query_row(
                "SELECT EXISTS(SELECT 1 FROM messages WHERE thread_id=?1 AND seq>?2)",
                params![id, last["sequence"].as_i64()],
                |r| r.get(0),
            )?;
        }
        Ok(json!({"items":items,"hasOlder":older,"hasNewer":newer}))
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
        if input.len() > 16 * 1024 * 1024 {
            return response(Err("Request exceeds 16 MiB".into()));
        }
        response(
            serde_json::from_slice(input)
                .map_err(Into::into)
                .and_then(|v| unsafe { &mut *store }.call(&v)),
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
/// Free exactly once, only responses from hc_call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn hc_free(value: *mut c_char) {
    if !value.is_null() {
        drop(unsafe { CString::from_raw(value) });
    }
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
    fn search_and_transaction_failure() {
        let mut s = store();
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
