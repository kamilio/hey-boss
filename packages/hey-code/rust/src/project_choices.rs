use super::*;

pub(super) fn install(tx: &rusqlite::Transaction<'_>) -> Result<()> {
    tx.execute_batch("CREATE INDEX IF NOT EXISTS execution_target_repository ON execution_targets(repository,local_files DESC,project_id);
        CREATE TEMP VIEW project_choices AS SELECT p.* FROM projects p WHERE p.id=coalesce(
            (SELECT e.project_id FROM execution_targets e WHERE e.repository=(SELECT repository FROM execution_targets WHERE project_id=p.id AND repository!='') ORDER BY e.local_files DESC,e.project_id LIMIT 1),p.id);
        CREATE TRIGGER IF NOT EXISTS project_choice_target_insert AFTER INSERT ON execution_targets WHEN new.repository!='' BEGIN
            INSERT INTO project_revisions(id,revision) SELECT id,(SELECT max(revision) FROM project_revisions)+row_number() OVER (ORDER BY id) FROM project_revisions WHERE id IN (SELECT project_id FROM execution_targets WHERE repository=new.repository) ON CONFLICT(id) DO UPDATE SET revision=excluded.revision;
        END;
        CREATE TRIGGER IF NOT EXISTS project_choice_target_update AFTER UPDATE ON execution_targets
        WHEN old.repository IS NOT new.repository OR old.local_files IS NOT new.local_files OR old.icon IS NOT new.icon OR old.cwd IS NOT new.cwd OR old.host IS NOT new.host BEGIN
            INSERT INTO project_revisions(id,revision) SELECT id,(SELECT max(revision) FROM project_revisions)+row_number() OVER (ORDER BY id) FROM project_revisions WHERE id IN (SELECT project_id FROM execution_targets WHERE repository IN (old.repository,new.repository) AND repository!='') ON CONFLICT(id) DO UPDATE SET revision=excluded.revision;
        END;
        CREATE TRIGGER IF NOT EXISTS project_choice_metadata_update AFTER UPDATE OF title,path,environment,workspace ON projects
        WHEN old.title IS NOT new.title OR old.path IS NOT new.path OR old.environment IS NOT new.environment OR old.workspace IS NOT new.workspace BEGIN
            INSERT INTO project_revisions(id,revision) SELECT id,(SELECT max(revision) FROM project_revisions)+row_number() OVER (ORDER BY id) FROM project_revisions WHERE id IN (SELECT project_id FROM execution_targets WHERE repository=(SELECT repository FROM execution_targets WHERE project_id=new.id AND repository!='')) ON CONFLICT(id) DO UPDATE SET revision=excluded.revision;
        END;")?;
    Ok(())
}

impl Store {
    pub(super) fn choice_id(&self, id: &str) -> Result<String> {
        Ok(self.db.prepare_cached("SELECT project_id FROM execution_targets WHERE repository=(SELECT repository FROM execution_targets WHERE project_id=?1 AND repository!='') ORDER BY local_files DESC,project_id LIMIT 1")?
            .query_row([id], |r| r.get(0)).optional()?.unwrap_or_else(|| id.to_owned()))
    }

    pub(super) fn choice_members(&self, project: &mut Value) -> Result<()> {
        let ids = self.db.prepare_cached("SELECT project_id FROM execution_targets WHERE repository=(SELECT repository FROM execution_targets WHERE project_id=?1 AND repository!='') ORDER BY project_id")?
            .query_map([string(project,"id")?], |r| r.get::<_,String>(0))?.collect::<rusqlite::Result<Vec<_>>>()?;
        if ids.len() > 1 {
            project["projectIds"] = json!(ids);
        }
        Ok(())
    }

    pub(super) fn choice_matches(&self, id: &str, query: &mut ProjectQuery) -> Result<bool> {
        let mut stmt = self.db.prepare_cached("SELECT p.title,p.path,p.environment FROM execution_targets e JOIN projects p ON p.id=e.project_id WHERE e.repository=(SELECT repository FROM execution_targets WHERE project_id=?1 AND repository!='')")?;
        let mut rows = stmt.query([id])?;
        while let Some(row) = rows.next()? {
            if query.contains(row.get_ref(0)?.as_str()?)
                || query.contains(row.get_ref(1)?.as_str()?)
                || query.contains(row.get_ref(2)?.as_str()?)
            {
                return Ok(true);
            }
        }
        Ok(false)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn targets(s: &mut Store, items: Value) {
        s.call(&json!({"op":"executionTargets","items":items}))
            .unwrap();
    }

    #[test]
    fn repository_choices_page_search_and_restore_all_checkouts_without_moving_chats() {
        let mut s = Store::open(Path::new(":memory:")).unwrap();
        targets(
            &mut s,
            json!([
                {"id":"remote","title":"poe-code","host":"devbox","node_id":"remote","cwd":"/remote/code","repository":"github.com/poe-platform/poe-code"},
                {"id":"local","title":"poe-code","host":"local","node_id":"mac","cwd":"/local/code","repository":"github.com/poe-platform/poe-code","local":true},
                {"id":"other","title":"poe-code","host":"elsewhere","node_id":"other","cwd":"/other/code","repository":"github.com/someone-else/poe-code"},
                {"id":"boss","title":"hey-boss","host":"local","node_id":"mac","cwd":"/local/boss","repository":"github.com/kamilio/hey-boss","local":true}
            ]),
        );
        s.call(&json!({"op":"write","threads":[
            {"id":"remote-chat","projectId":"remote","title":"Remote chat","provider":"codex"},
            {"id":"local-chat","projectId":"local","title":"Local chat","provider":"codex"}
        ],"projectSelection":["remote","local"]}))
            .unwrap();
        let first = s
            .call(&json!({"op":"projectChoices","workspace":true,"limit":1}))
            .unwrap();
        assert_eq!(first["items"][0]["id"], "boss");
        assert_eq!(first["hasMore"], true);
        let second = s.call(&json!({"op":"projectChoices","workspace":true,"limit":1,"afterTitle":"hey-boss","afterId":"boss"})).unwrap();
        assert_eq!(second["items"][0]["id"], "local");
        assert_eq!(second["items"][0]["projectIds"], json!(["local", "remote"]));
        let third = s.call(&json!({"op":"projectChoices","workspace":true,"limit":1,"afterTitle":"poe-code","afterId":"local"})).unwrap();
        assert_eq!(third["items"][0]["id"], "other");
        assert_eq!(third["hasMore"], false);
        for query in ["devbox", "/remote/code"] {
            let page = s
                .call(&json!({"op":"projectChoices","workspace":true,"query":query}))
                .unwrap();
            assert_eq!(page["items"], second["items"]);
        }
        let selected = s.call(&json!({"op":"projectSelection"})).unwrap();
        assert_eq!(selected["items"], second["items"]);
        let chats = s.call(&json!({"op":"sidebarThreads","workspace":true,"projectIds":selected["items"][0]["projectIds"]})).unwrap();
        assert_eq!(chats["items"].as_array().unwrap().len(), 2);
        assert_eq!(
            s.call(&json!({"op":"thread","id":"remote-chat"})).unwrap()["thread"]["projectId"],
            "remote"
        );
        assert_eq!(
            s.call(&json!({"op":"projects"})).unwrap()["items"]
                .as_array()
                .unwrap()
                .len(),
            4
        );
    }

    #[test]
    fn repository_choice_changes_remove_duplicate_rows_and_refresh_member_search() {
        let mut s = Store::open(Path::new(":memory:")).unwrap();
        targets(
            &mut s,
            json!([
                {"id":"remote","title":"Repo","host":"devbox","node_id":"remote","cwd":"/remote/repo","repository":"github.com/acme/repo"}
            ]),
        );
        let before = s.call(&json!({"op":"projectChoices"})).unwrap()["revision"].clone();
        targets(
            &mut s,
            json!([
                {"id":"local","title":"Repo","host":"local","node_id":"mac","cwd":"/local/repo","repository":"github.com/acme/repo","local":true}
            ]),
        );
        let changes = s.call(&json!({"op":"projectChoiceChanges","afterRevision":before,"query":"devbox","limit":1})).unwrap();
        assert_eq!(changes["hasMore"], true);
        let next = s.call(&json!({"op":"projectChoiceChanges","afterRevision":changes["items"][0]["revision"],"query":"devbox"})).unwrap();
        let items = changes["items"]
            .as_array()
            .unwrap()
            .iter()
            .chain(next["items"].as_array().unwrap());
        let mut seen = HashSet::new();
        for item in items {
            let id = item["project"]["id"].as_str().unwrap();
            seen.insert(id);
            assert_eq!(item["matches"], id == "local");
        }
        assert_eq!(
            seen.len(),
            2,
            "Every changed row needs its own paging revision"
        );
        let before = next["revision"].clone();
        s.call(&json!({"op":"write","projects":[{"id":"remote","title":"Repo","path":"/moved/repo","environment":"renamed-host"}]})).unwrap();
        let changes = s
            .call(
                &json!({"op":"projectChoiceChanges","afterRevision":before,"query":"renamed-host"}),
            )
            .unwrap();
        assert!(
            changes["items"]
                .as_array()
                .unwrap()
                .iter()
                .any(|item| item["project"]["id"] == "local" && item["matches"] == true)
        );
        assert!(
            s.call(&json!({"op":"projectChoices","query":"devbox"}))
                .unwrap()["items"]
                .as_array()
                .unwrap()
                .is_empty()
        );
    }
}
