//! Explicit, bounded snapshots of the local T3 conversation projection.
use super::*;
use rusqlite::OpenFlags;

fn source(v: &Value) -> Result<(Connection, String)> {
    let path = match v["path"].as_str() {
        Some(path) => std::path::PathBuf::from(path),
        None => {
            std::path::PathBuf::from(std::env::var("HOME")?).join(".t3/userdata/statev2.sqlite")
        }
    };
    let environment = std::fs::read_to_string(path.with_file_name("environment-id"))?;
    let environment = environment.trim().to_owned();
    if environment.is_empty() {
        return Err("T3 environment identity is missing".into());
    }
    let db = Connection::open_with_flags(path, OpenFlags::SQLITE_OPEN_READ_ONLY)?;
    db.busy_timeout(std::time::Duration::from_secs(2))?;
    Ok((db, environment))
}

fn query_id<'a>(query: &'a str, environment: &str) -> Result<&'a str> {
    let query = query.trim();
    for prefix in ["t3code://threads/", "t3code://app/#/", "t3-thread://v2/"] {
        if let Some(link) = query.strip_prefix(prefix) {
            let (owner, id) = link.split_once('/').ok_or("Invalid T3 thread link")?;
            if owner != environment {
                return Err("This importer reads T3 threads on this Mac. Open the importer on the thread’s owning machine.".into());
            }
            return Ok(id);
        }
    }
    Ok(query)
}

impl Store {
    pub(super) fn search_t3_threads(&self, v: &Value) -> Result<Value> {
        let (db, environment) = source(v)?;
        let query = query_id(v["query"].as_str().unwrap_or(""), &environment)?;
        let mut matcher = ProjectQuery::new(query)?;
        let max = limit(v);
        let mut statement = db.prepare("SELECT t.thread_id,t.title,t.default_provider,CAST(unixepoch(t.updated_at) AS INTEGER),p.project_id,p.title,COALESCE(json_extract(t.payload_json,'$.worktreePath'),p.workspace_root)
            FROM orchestration_v2_projection_threads t JOIN projection_projects p ON p.project_id=t.project_id
            WHERE t.deleted_at IS NULL AND (t.updated_at < COALESCE((SELECT updated_at FROM orchestration_v2_projection_threads WHERE thread_id=?1),'9999') OR (t.updated_at=(SELECT updated_at FROM orchestration_v2_projection_threads WHERE thread_id=?1) AND t.thread_id>?1))
            ORDER BY t.updated_at DESC,t.thread_id")?;
        let mut rows = statement.query([v["afterId"].as_str().unwrap_or("")])?;
        let mut items = Vec::new();
        while let Some(row) = rows.next()? {
            let id: String = row.get(0)?;
            let title: String = row.get(1)?;
            let project: String = row.get(5)?;
            if !query.is_empty()
                && !id.contains(query)
                && !matcher.contains(&title)
                && !matcher.contains(&project)
            {
                continue;
            }
            let Ok(provider) = provider(&row.get::<_, String>(2)?) else {
                continue;
            };
            items.push(json!({"id":id,"title":title,"provider":provider,"status":"idle","updatedAt":row.get::<_,i64>(3)?,"projectId":row.get::<_,String>(4)?,"projectTitle":project,"path":row.get::<_,String>(6)?,"environment":"T3 · This Mac","matchSource":"t3"}));
            if items.len() > max {
                break;
            }
        }
        Ok(
            json!({"hasMore":items.len()>max,"items":items.into_iter().take(max).collect::<Vec<_>>(),"revision":0}),
        )
    }

    pub(super) fn import_t3_thread(&mut self, v: &Value) -> Result<Value> {
        let (mut source, environment) = source(v)?;
        let source = source.transaction()?;
        let raw_id = query_id(string(v, "threadId")?, &environment)?;
        let source_id = json!([environment, raw_id]).to_string();
        let id = format!("t3:{source_id}");
        let tx = self.db.transaction()?;
        let saved: Option<(i64, i64)> = tx
            .query_row(
                "SELECT position,through FROM t3_imports WHERE source_id=?1",
                [&source_id],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .optional()?;
        let (mut position, through) = if let Some(saved) = saved {
            saved
        } else {
            let (thread, project_title, cwd, updated): (String, String, String, i64) = source.query_row("SELECT t.payload_json,p.title,COALESCE(json_extract(t.payload_json,'$.worktreePath'),p.workspace_root),CAST(unixepoch(t.updated_at) AS INTEGER) FROM orchestration_v2_projection_threads t JOIN projection_projects p ON p.project_id=t.project_id WHERE t.thread_id=?1 AND t.deleted_at IS NULL", [raw_id], |r| Ok((r.get(0)?,r.get(1)?,r.get(2)?,r.get(3)?)))?;
            let thread: Value = serde_json::from_str(&thread)?;
            if !Path::new(&cwd).is_absolute() {
                return Err("T3 thread has no absolute checkout directory".into());
            }
            let native: Option<String> = source.query_row("SELECT payload_json FROM orchestration_v2_projection_provider_threads WHERE provider_thread_id=?1 AND thread_id=?2", params![thread["activeProviderThreadId"].as_str(),raw_id], |r| r.get(0)).optional()?;
            let native: Value = native
                .map(|value| serde_json::from_str(&value))
                .transpose()?
                .unwrap_or(Value::Null);
            let driver = native["nativeThreadRef"]["driver"]
                .as_str()
                .or(native["driver"].as_str())
                .or(thread["providerInstanceId"].as_str())
                .unwrap_or("");
            let provider = provider(driver)?;
            let reference = if native["nativeThreadRef"]["strength"] == "strong" {
                native["nativeThreadRef"]["nativeId"].as_str().filter(|id| !id.is_empty()).map(|id| json!({"provider":provider,"id":id,"path":null,"model":{"id":thread["modelSelection"]["model"]}}))
            } else {
                None
            };
            let project: Option<String> = tx.query_row("SELECT project_id FROM execution_targets WHERE local_files=1 AND cwd=?1 ORDER BY available DESC,project_id LIMIT 1", [&cwd], |r|r.get(0)).optional()?;
            let project = project.unwrap_or_else(|| format!("local:{cwd}"));
            tx.execute("INSERT INTO projects(id,title,path,workspace) VALUES(?1,?2,?3,0) ON CONFLICT(id) DO NOTHING",params![project,project_title,cwd])?;
            let effort = thread["modelSelection"]["options"]
                .as_array()
                .into_iter()
                .flatten()
                .find(|option| option["id"] == "reasoningEffort")
                .and_then(|option| option["value"].as_str());
            tx.execute("INSERT INTO threads(id,project_id,title,provider,status,updated_at,model,effort,workspace) VALUES(?1,?2,?3,?4,'idle',?5,?6,?7,0)", params![id,project,string(&thread,"title")?,provider,updated,thread["modelSelection"]["model"].as_str(),effort])?;
            tx.execute("INSERT INTO imported_sessions(thread_id,cwd,reference,node_id,ready) VALUES(?1,?2,?3,'',0)", params![id,cwd,reference.map(|v|v.to_string())])?;
            tx.execute("INSERT INTO execution_targets(project_id,host,node_id,cwd,repository,local_files) VALUES(?1,'local','',?2,'',1) ON CONFLICT(project_id) DO NOTHING",params![project,cwd])?;
            tx.execute(
                "UPDATE threads SET sidebar_at=coalesce(unixepoch(?2),sidebar_at) WHERE id=?1",
                params![id, thread["createdAt"].as_str()],
            )?;
            let has_runs: bool = source.query_row("SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE name='orchestration_v2_projection_runs')", [], |r|r.get(0))?;
            if has_runs {
                let mut runs = source.prepare("SELECT run_id,payload_json FROM orchestration_v2_projection_runs WHERE thread_id=?1")?;
                for run in runs.query_map([raw_id], |r| {
                    Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?))
                })? {
                    let (run_id, payload) = run?;
                    let run: Value = serde_json::from_str(&payload)?;
                    tx.execute("INSERT INTO work_turns(thread_id,id,started_at,completed_at,status) VALUES(?1,?2,unixepoch(?3),unixepoch(?4),?5)",params![id,run_id,run["startedAt"].as_str().or(run["requestedAt"].as_str()),run["completedAt"].as_str(),run["status"].as_str().unwrap_or("completed")])?;
                }
            }
            let through: i64 = source.query_row("SELECT COALESCE(MAX(ordinal),-1) FROM orchestration_v2_turn_item_positions WHERE thread_id=?1", [raw_id], |r|r.get(0))?;
            tx.execute(
                "INSERT INTO t3_imports(source_id,thread_id,through) VALUES(?1,?2,?3)",
                params![source_id, id, through],
            )?;
            (-1, through)
        };
        let mut statement = source.prepare("SELECT p.ordinal,i.payload_json FROM orchestration_v2_turn_item_positions p JOIN orchestration_v2_projection_turn_items i ON i.turn_item_id=p.turn_item_id WHERE p.thread_id=?1 AND p.ordinal>?2 AND p.ordinal<=?3 ORDER BY p.ordinal LIMIT 128")?;
        let mut rows = statement.query(params![raw_id, position, through])?;
        let mut records = 0;
        let mut messages = 0;
        let mut bytes = 0;
        while let Some(row) = rows.next()? {
            let payload: String = row.get(1)?;
            if payload.len() > 16 * 1024 * 1024 {
                return Err(
                    "T3 item exceeds the 16 MiB import limit; indexed history was preserved".into(),
                );
            }
            bytes += payload.len();
            let item: Value = serde_json::from_str(&payload)?;
            if let Some((kind, text)) = item_text(&item) {
                tx.execute("INSERT INTO messages(thread_id,item_id,kind,text,text_chars,created_at,completed_at,turn_id,tool_name,tool_input,status) VALUES(?1,?2,?3,?4,?5,unixepoch(?6),unixepoch(?7),?8,?9,?10,?11) ON CONFLICT(thread_id,item_id) DO NOTHING",params![id,string(&item,"id")?,kind,text,text.chars().count() as i64,item["createdAt"].as_str(),item["completedAt"].as_str().or(item["updatedAt"].as_str()),item["runId"].as_str(),item["toolName"].as_str().or(item["title"].as_str()).or(item["type"].as_str()),item.get("input").map(|value| value.as_str().map(str::to_owned).unwrap_or_else(||value.to_string())),item["status"].as_str().unwrap_or("")])?;
                messages += 1;
            }
            position = row.get(0)?;
            records += 1;
            if bytes >= 8 * 1024 * 1024 {
                break;
            }
        }
        // Deletion during an interrupted import must not silently publish an incomplete chat.
        if records == 0 && position < through {
            return Err("T3 history changed during import; indexed history was preserved".into());
        }
        let more = position < through;
        tx.execute(
            "UPDATE t3_imports SET position=?2 WHERE source_id=?1",
            params![source_id, position],
        )?;
        if !more {
            tx.execute(
                "UPDATE imported_sessions SET ready=1 WHERE thread_id=?1",
                [&id],
            )?;
        }
        tx.commit()?;
        Ok(
            json!({"threadId":id,"records":records,"messages":messages,"bytesRead":bytes,"offset":position,"hasMore":more}),
        )
    }
}

fn provider(driver: &str) -> Result<&'static str> {
    match driver {
        "codex" => Ok("codex"),
        "claude" | "claudeAgent" => Ok("claude"),
        _ => Err("Only Codex and Claude T3 threads can be imported".into()),
    }
}

fn item_text(item: &Value) -> Option<(&'static str, String)> {
    let (kind, keys): (&str, &[&str]) = match item["type"].as_str()? {
        "user_message" => ("user", &["text"]),
        "assistant_message" | "plan" => ("assistant", &["text"]),
        "reasoning" => ("reasoning", &["text"]),
        "command_execution" | "dynamic_tool" | "file_search" | "web_search" => {
            ("tool", &["title", "toolName", "input", "output"])
        }
        "file_change" if item["diffStr"].is_string() => ("tool", &["fileName", "diffStr"]),
        "file_change" => ("tool", &["changes"]),
        "error" => ("assistant", &["failure"]),
        "system_notice" => ("assistant", &["message"]),
        "todo_list" => ("tool", &["steps"]),
        "user_input_request" => ("tool", &["questions", "questionAnswer"]),
        _ => return None,
    };
    if kind == "tool"
        && let Some(output) = item.get("output").filter(|v| !v.is_null())
    {
        return Some((
            kind,
            output
                .as_str()
                .map(str::to_owned)
                .unwrap_or_else(|| output.to_string()),
        ));
    }
    let mut parts = Vec::new();
    for key in keys {
        match &item[key] {
            Value::Null => {}
            Value::String(text) if text.is_empty() => {}
            Value::String(text) => parts.push(text.clone()),
            value => parts.push(value.to_string()),
        }
    }
    for attachment in item["attachments"].as_array().into_iter().flatten() {
        if let Some(name) = attachment["name"].as_str() {
            parts.push(format!("[Attachment: {name}]"));
        }
    }
    let text = parts.join("\n");
    (!text.is_empty()).then_some((kind, text))
}

#[cfg(test)]
mod tests {
    use super::*;
    struct Fixture(std::path::PathBuf);
    impl Fixture {
        fn new() -> Self {
            static NEXT: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
            let root = Path::new(env!("CARGO_MANIFEST_DIR"))
                .join("../.build")
                .join(format!(
                    "t3-import-{}-{}",
                    std::process::id(),
                    NEXT.fetch_add(1, std::sync::atomic::Ordering::Relaxed)
                ));
            std::fs::create_dir_all(&root).unwrap();
            std::fs::write(root.join("environment-id"), "test-environment").unwrap();
            let fixture = Self(root);
            let db = Connection::open(fixture.path()).unwrap();
            db.execute_batch("CREATE TABLE projection_projects(project_id TEXT PRIMARY KEY,title TEXT,workspace_root TEXT);
                CREATE TABLE orchestration_v2_projection_threads(thread_id TEXT PRIMARY KEY,title TEXT,project_id TEXT,default_provider TEXT,updated_at TEXT,deleted_at TEXT,payload_json TEXT);
                CREATE TABLE orchestration_v2_projection_provider_threads(provider_thread_id TEXT PRIMARY KEY,thread_id TEXT,payload_json TEXT);
                CREATE TABLE orchestration_v2_turn_item_positions(thread_id TEXT,turn_item_id TEXT,ordinal INTEGER,PRIMARY KEY(thread_id,ordinal));
                CREATE TABLE orchestration_v2_projection_turn_items(turn_item_id TEXT PRIMARY KEY,payload_json TEXT);
                INSERT INTO projection_projects VALUES('p','Repository','/work/repo');").unwrap();
            for (id, title) in [("a", "Disk space"), ("b", "Other task")] {
                let thread = json!({"id":id,"title":title,"providerInstanceId":"codex","activeProviderThreadId":id,"modelSelection":{"model":"test-model","options":[{"id":"reasoningEffort","value":"high"}]},"worktreePath":"/work/repo/branch"});
                db.execute("INSERT INTO orchestration_v2_projection_threads VALUES(?1,?2,'p','codex','2026-11-30T00:00:00.000Z',NULL,?3)",params![id,title,thread.to_string()]).unwrap();
                db.execute("INSERT INTO orchestration_v2_projection_provider_threads VALUES(?1,?1,?2)",params![id,json!({"nativeThreadRef":{"driver":"codex","nativeId":format!("native-{id}"),"strength":"strong"}}).to_string()]).unwrap();
            }
            for n in 0..260 {
                let item = json!({"id":format!("item-{n}"),"type":if n%2==0 {"user_message"} else {"assistant_message"},"text":format!("Message {n}")});
                db.execute(
                    "INSERT INTO orchestration_v2_projection_turn_items VALUES(?1,?2)",
                    params![format!("item-{n}"), item.to_string()],
                )
                .unwrap();
                db.execute(
                    "INSERT INTO orchestration_v2_turn_item_positions VALUES('a',?1,?2)",
                    params![format!("item-{n}"), n],
                )
                .unwrap();
            }
            // Inherited history is addressed by the displayed positions, not the item's source thread.
            db.execute(
                "INSERT INTO orchestration_v2_turn_item_positions VALUES('b','item-0',0)",
                [],
            )
            .unwrap();
            fixture
        }
        fn path(&self) -> std::path::PathBuf {
            self.0.join("statev2.sqlite")
        }
        fn request(&self, op: &str) -> Value {
            json!({"op":op,"path":self.path(),"threadId":"a"})
        }
    }
    impl Drop for Fixture {
        fn drop(&mut self) {
            std::fs::remove_dir_all(&self.0).unwrap();
        }
    }

    #[test]
    fn t3_search_pages_titles_ids_and_local_links() {
        let f = Fixture::new();
        let mut s = Store::open(Path::new(":memory:")).unwrap();
        let mut q = f.request("searchT3Threads");
        q["limit"] = json!(1);
        let first = s.call(&q).unwrap();
        assert_eq!(first["items"][0]["id"], "a");
        assert_eq!(first["hasMore"], true);
        q["afterId"] = json!("a");
        let second = s.call(&q).unwrap();
        assert_eq!(second["items"][0]["id"], "b");
        assert_eq!(second["hasMore"], false);
        q.as_object_mut().unwrap().remove("afterId");
        for query in [
            "Disk",
            "a",
            "t3-thread://v2/test-environment/a",
            "t3code://threads/test-environment/a",
        ] {
            q["query"] = json!(query);
            assert_eq!(s.call(&q).unwrap()["items"][0]["id"], "a");
        }
        q["query"] = json!("t3code://threads/another-machine/a");
        assert!(s.call(&q).is_err());
    }

    #[test]
    fn t3_import_resumes_batches_preserves_checkout_and_never_replays_completed_snapshot() {
        let f = Fixture::new();
        let original = std::fs::read(f.path()).unwrap();
        let mut s = Store::open(Path::new(":memory:")).unwrap();
        s.call(&json!({"op":"executionTargets","items":[{"id":"local","node_id":"this-mac","host":"local","local":true,"cwd":"/work/repo/branch","title":"Configured repo"},{"id":"remote","node_id":"other-machine","host":"remote","cwd":"/work/repo/branch","title":"Remote repo"}]})).unwrap();
        let request = f.request("importT3Thread");
        let first = s.call(&request).unwrap();
        let id = first["threadId"].as_str().unwrap();
        assert_eq!(first["records"], 128);
        assert_eq!(first["hasMore"], true);
        let detail = s.call(&json!({"op":"thread","id":id})).unwrap();
        assert_eq!(detail["thread"]["canExecute"], false);
        assert_eq!(detail["thread"]["projectId"], "local");
        assert!(
            s.call(&json!({"op":"bindExecution","threadId":id,"session":"session"}))
                .is_err()
        );
        assert_eq!(s.call(&request).unwrap()["records"], 128);
        let last = s.call(&request).unwrap();
        assert_eq!(last["records"], 4);
        assert_eq!(last["hasMore"], false);
        let binding = s
            .call(&json!({"op":"bindExecution","threadId":id,"session":"session"}))
            .unwrap();
        assert_eq!(binding["execution"]["launch"]["cwd"], "/work/repo/branch");
        let reference: String =
            s.db.query_row(
                "SELECT reference FROM imported_sessions WHERE thread_id=?1",
                [id],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(
            serde_json::from_str::<Value>(&reference).unwrap()["id"],
            "native-a"
        );
        s.call(&json!({"op":"write","drafts":[{"threadId":id,"text":"Keep this draft"}]}))
            .unwrap();
        assert_eq!(s.call(&request).unwrap()["records"], 0);
        assert_eq!(
            s.db.query_row(
                "SELECT count(*) FROM messages WHERE thread_id=?1",
                [id],
                |r| r.get::<_, i64>(0)
            )
            .unwrap(),
            260
        );
        assert_eq!(
            s.db.query_row("SELECT text FROM drafts WHERE thread_id=?1", [id], |r| {
                r.get::<_, String>(0)
            })
            .unwrap(),
            "Keep this draft"
        );
        let mut inherited = request;
        inherited["threadId"] = json!("b");
        assert_eq!(s.call(&inherited).unwrap()["messages"], 1);
        assert_eq!(std::fs::read(f.path()).unwrap(), original);
    }

    #[test]
    fn t3_keeps_tool_reasoning_and_attachment_labels_without_live_status() {
        assert_eq!(provider("claudeAgent").unwrap(), "claude");
        assert!(provider("unsupported").is_err());
        assert_eq!(
            item_text(&json!({"type":"file_change","fileName":"main.rs","diffStr":"+new code"})),
            Some(("tool", "main.rs\n+new code".into()))
        );
        assert_eq!(
            item_text(&json!({"type":"reasoning","text":"Reason"})),
            Some(("reasoning", "Reason".into()))
        );
        assert_eq!(
            item_text(
                &json!({"type":"command_execution","input":"pwd","output":"/work","status":"running"})
            ),
            Some(("tool", "/work".into()))
        );
        assert_eq!(
            item_text(
                &json!({"type":"user_message","text":"See this","attachments":[{"name":"example.png"}]})
            ),
            Some(("user", "See this\n[Attachment: example.png]".into()))
        );
    }

    #[test]
    fn t3_missing_resume_reference_stays_readable_but_cannot_execute() {
        let f = Fixture::new();
        let source = Connection::open(f.path()).unwrap();
        source
            .execute(
                "DELETE FROM orchestration_v2_projection_provider_threads",
                [],
            )
            .unwrap();
        let mut s = Store::open(Path::new(":memory:")).unwrap();
        let mut request = f.request("importT3Thread");
        request["threadId"] = json!("b");
        let result = s.call(&request).unwrap();
        let detail = s
            .call(&json!({"op":"thread","id":result["threadId"]}))
            .unwrap();
        assert_eq!(result["hasMore"], false);
        assert_eq!(detail["thread"]["canExecute"], false);
    }
}
