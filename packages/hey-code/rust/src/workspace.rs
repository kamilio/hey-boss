//! Only conversations deliberately used in Hey Code belong in its searchable workspace.
use crate::Result;
use rusqlite::Transaction;

pub(super) fn open(tx: &Transaction<'_>, id: &str) -> Result<()> {
    tx.execute(
        "WITH RECURSIVE family(id) AS (
        SELECT id FROM threads WHERE id=?1
        UNION SELECT t.id FROM threads t JOIN family f ON t.parent_id=f.id
    ) UPDATE threads SET workspace=1 WHERE workspace=0 AND id IN family",
        [id],
    )?;
    tx.execute("UPDATE projects SET workspace=1 WHERE workspace=0 AND id IN (SELECT project_id FROM threads WHERE workspace=1)", [])?;
    Ok(())
}

/// Discard the old eager-import cache once; never touch the provider's source files.
/// Explicit imports made after this migration remain intact while they are in progress.
pub(super) fn prune(tx: &Transaction<'_>) -> Result<bool> {
    tx.execute_batch("CREATE TEMP TABLE used_threads(id TEXT PRIMARY KEY);
        WITH RECURSIVE used(id) AS (
            SELECT id FROM threads WHERE workspace=1
            UNION SELECT thread_id FROM drafts WHERE text!=''
            UNION SELECT thread_id FROM executions
            UNION SELECT child_id FROM execution_subagents
            UNION SELECT t.id FROM threads t JOIN used u ON t.parent_id=u.id
        ) INSERT INTO used_threads SELECT id FROM used;
        UPDATE threads SET workspace=1 WHERE workspace=0 AND id IN used_threads;
        UPDATE projects SET workspace=1 WHERE workspace=0 AND id IN (SELECT project_id FROM threads WHERE workspace=1);")?;
    let unused: bool = tx.query_row(
        "SELECT EXISTS(SELECT 1 FROM threads WHERE id NOT IN used_threads)",
        [],
        |r| r.get(0),
    )?;
    if unused {
        // Rebuild FTS from retained messages instead of tokenizing every discarded body.
        tx.execute_batch("DROP TRIGGER message_search_delete;
            DELETE FROM messages WHERE thread_id NOT IN used_threads;
            INSERT INTO message_search(message_search) VALUES('rebuild');
            CREATE TRIGGER message_search_delete AFTER DELETE ON messages BEGIN
                INSERT INTO message_search(message_search,rowid,text,project_key)
                SELECT 'delete',old.seq,old.text,hex(COALESCE(origin_project_id,project_id)) FROM threads WHERE id=old.thread_id;
            END;
            DELETE FROM snippet_chunks WHERE seq NOT IN (SELECT seq FROM messages);
            DELETE FROM snippet_checkpoints WHERE seq NOT IN (SELECT seq FROM messages);
            DELETE FROM message_snippets WHERE seq NOT IN (SELECT seq FROM messages);
            DELETE FROM imports WHERE thread_id IS NULL OR thread_id NOT IN used_threads;
            DELETE FROM t3_imports WHERE thread_id NOT IN used_threads;
            DELETE FROM imported_sessions WHERE thread_id NOT IN used_threads;
            DELETE FROM work_turns WHERE thread_id NOT IN used_threads;
            DELETE FROM execution_titles WHERE thread_id NOT IN used_threads;
            DELETE FROM drafts WHERE thread_id NOT IN used_threads;
            DELETE FROM thread_search WHERE rowid IN (SELECT rowid FROM threads WHERE id NOT IN used_threads);
            DELETE FROM threads WHERE id NOT IN used_threads;
            CREATE TEMP TABLE unused_projects AS SELECT id FROM projects WHERE workspace=0
                AND id NOT IN (SELECT project_id FROM threads) AND id NOT IN (SELECT project_id FROM project_selection);
            DELETE FROM execution_targets WHERE project_id IN unused_projects;
            DELETE FROM project_search WHERE rowid IN (SELECT rowid FROM projects WHERE id IN unused_projects);
            DELETE FROM projects WHERE id IN unused_projects;
            DROP TABLE unused_projects;")?;
    }
    tx.execute_batch("DROP TABLE used_threads")?;
    Ok(unused)
}

#[cfg(test)]
mod tests {
    use crate::Store;
    use serde_json::{Value, json};
    use std::path::Path;

    #[test]
    fn search_only_returns_chosen_threads_before_paging_and_after_refresh() {
        let mut s = Store::open(Path::new(":memory:")).unwrap();
        s.call(&json!({"op":"write","projects":[{"id":"p","title":"Contextneedle"}],
            "threads":[{"id":"used","projectId":"p","title":"Titleneedle used","provider":"codex","updatedAt":1}],
            "messages":[{"threadId":"used","id":"m","kind":"assistant","text":"Bodyneedle"}]})).unwrap();
        s.call(&json!({"op":"write","threads":(0..100).map(|i|json!({"id":format!("hidden-{i}"),"projectId":"p","title":"Titleneedle hidden","provider":"claude","updatedAt":100+i})).collect::<Vec<_>>(),
            "messages":(0..100).map(|i|json!({"threadId":format!("hidden-{i}"),"id":"m","kind":"assistant","text":"Bodyneedle"})).collect::<Vec<_>>()})).unwrap();
        s.db.execute("UPDATE threads SET workspace=0 WHERE id!='used'", [])
            .unwrap();
        for query in ["", "Titleneedle", "Contextneedle", "Bodyneedle"] {
            for scope in [Value::Null, json!(["p"])] {
                let page = s
                    .call(&json!({"op":"searchThreads","query":query,"projectIds":scope,"limit":1}))
                    .unwrap();
                assert_eq!(page["items"][0]["id"], "used");
                assert_eq!(page["hasMore"], false);
            }
            let page = s
                .call(&json!({"op":"refreshSearchThreads","query":query,"retainedCount":80}))
                .unwrap();
            assert_eq!(page["items"].as_array().unwrap().len(), 1);
        }
        s.call(&json!({"op":"openThread","id":"hidden-0"})).unwrap();
        let page = s
            .call(&json!({"op":"searchThreads","query":"Bodyneedle"}))
            .unwrap();
        assert_eq!(page["items"].as_array().unwrap().len(), 2);
    }

    #[test]
    fn migration_keeps_used_chats_drafts_bindings_children_and_their_search_data() {
        let root = Path::new(env!("CARGO_MANIFEST_DIR"))
            .join(format!("../.build/used-history-{}", std::process::id()));
        std::fs::create_dir_all(&root).unwrap();
        let path = root.join("history.db");
        let source = root.join("original.jsonl");
        let original = b"Original provider log must remain untouched.\n";
        std::fs::write(&source, original).unwrap();
        let mut s = Store::open(&path).unwrap();
        s.call(&json!({"op":"write","projects":[{"id":"p","title":"Chosen"},{"id":"unused-project","title":"Unused context"}],
            "threads":[
                {"id":"chosen","projectId":"p","title":"Chosen","provider":"codex"},
                {"id":"child","projectId":"p","title":"Child","provider":"codex","parentId":"chosen"},
                {"id":"draft","projectId":"p","title":"Draft","provider":"claude"},
                {"id":"bound","projectId":"p","title":"Bound","provider":"codex"},
                {"id":"unused","projectId":"unused-project","title":"Discardneedle","provider":"claude"}],
            "messages":[
                {"threadId":"chosen","id":"m","kind":"assistant","text":"Keepneedle"},
                {"threadId":"child","id":"m","kind":"assistant","text":"Childneedle"},
                {"threadId":"unused","id":"m","kind":"tool","text":"Discardneedle ".repeat(50000)}],
            "drafts":[{"threadId":"draft","text":"Unsent draft"}]})).unwrap();
        s.db.execute_batch("UPDATE threads SET workspace=0 WHERE id!='chosen'; UPDATE projects SET workspace=0;
            INSERT INTO executions(thread_id,host,node_id,session,launch) VALUES('bound','local','node','bound-session','{}');
            INSERT INTO imported_sessions(thread_id,cwd) SELECT id,'/provider' FROM threads;
            INSERT INTO t3_imports(source_id,thread_id,through) VALUES('old-import','unused',0);
            INSERT INTO work_turns(thread_id,id) VALUES('unused','run');
            INSERT INTO message_snippets(seq) SELECT seq FROM messages WHERE thread_id='unused';
            INSERT INTO snippet_chunks(seq,generation,part,codec,body) SELECT seq,0,0,0,x'01' FROM messages WHERE thread_id='unused';
            PRAGMA user_version=0;").unwrap();
        let chosen_seq = s
            .call(&json!({"op":"messages","threadId":"chosen"}))
            .unwrap()["items"][0]["sequence"]
            .clone();
        drop(s);
        let before = std::fs::metadata(&path).unwrap().len();
        let mut s = Store::open(&path).unwrap();
        assert_eq!(s.call(&json!({"op":"stats"})).unwrap()["threads"], 4);
        assert_eq!(s.call(&json!({"op":"stats"})).unwrap()["messages"], 2);
        assert_eq!(
            s.call(&json!({"op":"draft","threadId":"draft"})).unwrap()["text"],
            "Unsent draft"
        );
        assert_eq!(
            s.call(&json!({"op":"messages","threadId":"chosen"}))
                .unwrap()["items"][0]["sequence"],
            chosen_seq
        );
        for query in ["Discardneedle", "Unused context"] {
            assert_eq!(
                s.call(&json!({"op":"searchThreads","query":query}))
                    .unwrap()["items"],
                json!([])
            );
        }
        assert_eq!(
            s.call(&json!({"op":"searchThreads","query":"Keepneedle"}))
                .unwrap()["items"][0]["id"],
            "chosen"
        );
        assert_eq!(
            s.call(&json!({"op":"searchThreads","query":"Childneedle"}))
                .unwrap()["items"][0]["id"],
            "child"
        );
        assert_eq!(
            s.db.query_row("SELECT count(*) FROM executions", [], |r| r
                .get::<_, i64>(0))
                .unwrap(),
            1
        );
        assert_eq!(
            s.db.query_row("SELECT count(*) FROM imported_sessions", [], |r| r
                .get::<_, i64>(0))
                .unwrap(),
            4
        );
        for table in [
            "t3_imports",
            "work_turns",
            "snippet_chunks",
            "message_snippets",
        ] {
            assert_eq!(
                s.db.query_row(&format!("SELECT count(*) FROM {table}"), [], |r| r
                    .get::<_, i64>(0))
                    .unwrap(),
                0
            );
        }
        drop(s);
        assert!(std::fs::metadata(&path).unwrap().len() < before);
        assert_eq!(std::fs::read(&source).unwrap(), original);
        let mut s = Store::open(&path).unwrap();
        assert_eq!(s.call(&json!({"op":"stats"})).unwrap()["threads"], 4);
        drop(s);
        std::fs::remove_dir_all(root).unwrap();
    }
}
