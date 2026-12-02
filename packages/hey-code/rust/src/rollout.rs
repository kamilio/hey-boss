use super::*;

impl Store {
    pub(super) fn rollout_status(&self) -> Result<Value> {
        let busy: bool = self.db.query_row(
            "SELECT EXISTS(SELECT 1 FROM executions WHERE active=1)
                OR EXISTS(SELECT 1 FROM execution_commands WHERE status IN ('pending','queued','running','uncertain'))
                OR EXISTS(SELECT 1 FROM threads WHERE workspace=1 AND (status IN ('running','waiting') OR json_extract(goal,'$.status')='active'))",
            [], |row| row.get(0),
        )?;
        Ok(json!({"busy": busy}))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn idle_rollout_checks_all_threads_and_queued_commands() {
        let mut store = Store::open(Path::new(":memory:")).unwrap();
        assert_eq!(store.rollout_status().unwrap()["busy"], false);
        store.call(&json!({"op":"write","projects":[{"id":"p","title":"Project"}],"threads":[{"id":"a","projectId":"p","title":"Background chat","provider":"codex","status":"running"}]})).unwrap();
        assert_eq!(store.rollout_status().unwrap()["busy"], true);
        store
            .db
            .execute(
                "UPDATE threads SET status='completed',goal=?1",
                [r#"{"status":"active"}"#],
            )
            .unwrap();
        assert_eq!(store.rollout_status().unwrap()["busy"], true);
        store
            .db
            .execute("UPDATE threads SET goal=NULL", [])
            .unwrap();
        store.db.execute("INSERT INTO executions(thread_id,host,node_id,session,launch,active) VALUES('a','local','n','s','{}',1)", []).unwrap();
        assert_eq!(store.rollout_status().unwrap()["busy"], true);
        store
            .db
            .execute("UPDATE executions SET active=0", [])
            .unwrap();
        for status in ["pending", "queued", "running", "uncertain"] {
            store.db.execute("INSERT OR REPLACE INTO execution_commands(thread_id,request_id,action,payload,status) VALUES('a','r','send','{}',?1)", [status]).unwrap();
            assert_eq!(store.rollout_status().unwrap()["busy"], true);
        }
        store
            .db
            .execute("UPDATE execution_commands SET status='completed'", [])
            .unwrap();
        assert_eq!(store.rollout_status().unwrap()["busy"], false);
    }
}
