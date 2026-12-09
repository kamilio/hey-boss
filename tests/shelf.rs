#[path = "support/projects.rs"]
mod projects;
use hey_boss::issues::{Request, Store};
use serde_json::{Value, json};

struct Fixture {
    root: tempfile::TempDir,
    store: Store,
}
impl Fixture {
    fn new() -> Self {
        let root = tempfile::Builder::new()
            .prefix(".shelf-test-")
            .tempdir_in(std::env::current_dir().unwrap())
            .unwrap();
        let path = root.path().join("issues.db");
        let store = Store::open(&path).unwrap();
        projects::seed(
            &path,
            &["github.com/example/shelf", "github.com/example/empty"],
        );
        Self { root, store }
    }
    fn call(&mut self, project: &str, operation: Value) -> Value {
        let request: Request = serde_json::from_value(json!({"version":1,
            "project":{"id":project,"name":project.rsplit('/').next().unwrap()},
            "actor":{"id":"human:boss","kind":"human","machine":"test","host":"test","cwd":self.root.path(),"source":"test"},
            "operation":operation})).unwrap();
        self.store.execute(&request).unwrap()
    }
    fn shelf(&mut self, operation: Value) -> Value {
        self.call(
            "github.com/example/shelf",
            json!({"action":"shelf","operation":operation}),
        )
    }
}

#[test]
fn shelf_only_project_is_discoverable_without_loading_commit_contents() {
    let mut f = Fixture::new();
    let before = f.call(
        "github.com/example/shelf",
        json!({"action":"projects","include_hidden":false}),
    );
    assert!(before["projects"].as_array().unwrap().is_empty());
    let sha = "abcdef0123456789abcdef0123456789abcdef01";
    f.shelf(json!({"command":"save","sha":sha,"raw_commit":"raw commit payload","snapshot":{
        "repository":"github.com/example/shelf","parent":"1111111111111111111111111111111111111111",
        "message":"Saved without a task\n\nPrivate commit body", "author":"Test","email":"test@example.invalid",
        "authored_at":"2026-12-03T12:00:00Z","patch":""
    }}));
    let projects = f.call(
        "github.com/example/shelf",
        json!({"action":"projects","include_hidden":false}),
    );
    assert_eq!(projects["projects"].as_array().unwrap().len(), 1);
    assert_eq!(projects["projects"][0]["id"], "github.com/example/shelf");
    assert_eq!(projects["projects"][0]["has_shelf"], true);
    let listed = f.shelf(json!({"command":"list","offset":0}));
    let entry = &listed["entries"][0];
    assert_eq!(entry["sha"], sha);
    assert_eq!(entry["task"], 0);
    assert_eq!(entry["title"], "Saved without a task");
    assert!(entry["saved_at"].as_i64().unwrap() > 0);
    assert!(listed["next_offset"].is_null());
    assert!(!listed.to_string().contains("Private commit body"));
    assert!(!listed.to_string().contains("raw commit payload"));
    let open = f.shelf(json!({"command":"open","sha":sha}));
    assert_eq!(open["raw_commit"], "raw commit payload");
    let empty = f.call(
        "github.com/example/empty",
        json!({"action":"shelf","operation":{"command":"list","offset":0}}),
    );
    assert_eq!(empty["entries"], json!([]));
    assert_eq!(empty["has_shelf"], false);
}

#[test]
fn dropping_a_shelf_entry_preserves_its_review_and_allows_reshelving() {
    let mut f = Fixture::new();
    let sha = "abcdef0123456789abcdef0123456789abcdef01";
    let save = json!({"command":"save","sha":sha,"raw_commit":"raw commit payload","snapshot":{
        "repository":"github.com/example/shelf","parent":"1111111111111111111111111111111111111111",
        "message":"Saved commit", "author":"Test","email":"test@example.invalid",
        "authored_at":"2026-12-03T12:00:00Z","patch":""
    }});
    f.shelf(save.clone());
    f.call(
        "github.com/example/empty",
        json!({"action":"shelf","operation":{"command":"drop","sha":sha}}),
    );
    assert_eq!(
        f.shelf(json!({"command":"list"}))["entries"]
            .as_array()
            .unwrap()
            .len(),
        1
    );
    f.shelf(json!({"command":"drop","sha":sha}));
    assert_eq!(f.shelf(json!({"command":"list"}))["entries"], json!([]));
    // Retrying a removal after a lost acknowledgement is safe.
    f.shelf(json!({"command":"drop","sha":sha}));
    let db = rusqlite::Connection::open(f.root.path().join("issues.db")).unwrap();
    let count: i64 = db
        .query_row(
            "SELECT count(*) FROM commit_reviews WHERE sha=?1",
            [sha],
            |r| r.get(0),
        )
        .unwrap();
    assert_eq!(count, 1);
    f.shelf(save);
    assert_eq!(
        f.shelf(json!({"command":"open","sha":sha}))["review"]["message"],
        "Saved commit"
    );
}

#[test]
fn shelf_pages_use_stable_order_and_keep_legacy_clients_complete() {
    let mut f = Fixture::new();
    let path = f.root.path().join("issues.db");
    let mut db = rusqlite::Connection::open(&path).unwrap();
    let tx = db.transaction().unwrap();
    for n in 0..205 {
        let sha = format!("{n:040x}");
        tx.execute("INSERT INTO commit_shelf VALUES('github.com/example/shelf',?1,'private raw commit',0,100)", [&sha]).unwrap();
        tx.execute("INSERT INTO commit_reviews VALUES('github.com/example/shelf',0,?1,'{\"patch\":\"private patch\"}','Saved commit')", [&sha]).unwrap();
    }
    tx.commit().unwrap();
    // Existing installations get the ordering index too.
    db.execute_batch("DROP INDEX commit_shelf_saved").unwrap();
    f.store = Store::open(&path).unwrap();
    let plan: Vec<String> = db.prepare("EXPLAIN QUERY PLAN SELECT s.sha,s.issue_number,r.message,s.saved_at FROM commit_shelf s INDEXED BY commit_shelf_saved JOIN commit_reviews r USING(project_id,issue_number,sha) WHERE s.project_id=?1 ORDER BY s.saved_at DESC,s.sha LIMIT 101 OFFSET 0").unwrap()
        .query_map(["github.com/example/shelf"], |r| r.get(3)).unwrap().collect::<rusqlite::Result<_>>().unwrap();
    assert!(
        plan.iter().any(|s| s.contains("commit_shelf_saved")),
        "{plan:?}"
    );
    assert!(!plan.iter().any(|s| s.contains("TEMP B-TREE")), "{plan:?}");
    let mut shas = Vec::new();
    for (offset, size, next) in [
        (0, 100, json!(100)),
        (100, 100, json!(200)),
        (200, 5, Value::Null),
    ] {
        let page = f.shelf(json!({"command":"list","offset":offset}));
        assert_eq!(page["entries"].as_array().unwrap().len(), size);
        assert_eq!(page["next_offset"], next);
        assert!(!page.to_string().contains("private patch"));
        shas.extend(
            page["entries"]
                .as_array()
                .unwrap()
                .iter()
                .map(|e| e["sha"].as_str().unwrap().to_owned()),
        );
    }
    assert_eq!(
        shas,
        (0..205).map(|n| format!("{n:040x}")).collect::<Vec<_>>()
    );
    let legacy = f.shelf(json!({"command":"list"}));
    assert_eq!(legacy["entries"].as_array().unwrap().len(), 205);
    assert!(legacy["next_offset"].is_null());
}

#[test]
fn local_reviews_use_shared_urls_without_shelving_and_keep_all_comments() {
    let mut f = Fixture::new();
    let sha = "abcdef0123456789abcdef0123456789abcdef01";
    let request: Request = serde_json::from_value(json!({"version":1,
        "project":{"id":"github.com/example/shelf","name":"shelf"},
        "operation":{"action":"shelf","operation":{"command":"open","sha":sha}}}))
    .unwrap();
    assert_eq!(
        f.store.execute(&request).unwrap_err().code,
        "review_not_available"
    );
    let mut invalid = request.clone();
    invalid.operation = serde_json::from_value(
        json!({"action":"shelf","operation":{"command":"open","sha":"not-a-sha"}}),
    )
    .unwrap();
    assert_eq!(f.store.execute(&invalid).unwrap_err().code, "invalid_input");
    let snapshot = json!({"repository":"github.com/example/shelf","parent":"1111111111111111111111111111111111111111",
        "message":"Local commit", "author":"Test","email":"test@example.invalid",
        "authored_at":"2026-12-03T12:00:00Z","patch":""});
    let opened = f.shelf(json!({"command":"review","sha":sha,"snapshot":snapshot}));
    assert_eq!(
        f.store.execute(&request).unwrap()["review"]["message"],
        "Local commit"
    );
    let url = reqwest::Url::parse(opened["url"].as_str().unwrap()).unwrap();
    assert_eq!(url.host_str(), Some("hey-boss.test"));
    assert_eq!(url.path(), "/commit-review");
    assert!(
        url.query_pairs()
            .any(|(k, v)| k == "project" && v == "github.com/example/shelf")
    );
    assert_eq!(f.shelf(json!({"command":"list"}))["entries"], json!([]));
    assert!(opened["raw_commit"].is_null());
    f.shelf(json!({"command":"comment","sha":sha,"body":"Global note"}));
    let comments = f.call("github.com/example/shelf", json!({"action":"commit_review","number":0,"commit":sha,"operation":{"command":"comments"}}));
    assert_eq!(comments["comments"][0]["body"], "Global note");
    f.call("github.com/example/shelf", json!({"action":"commit_review","number":0,"commit":sha,"operation":{"command":"message","message":"Edited review","previous_message":"Local commit"}}));
    let reopened = f.shelf(json!({"command":"review","sha":sha,"snapshot":snapshot}));
    assert_eq!(reopened["review"]["message"], "Edited review");
    assert_eq!(reopened["comments"][0]["body"], "Global note");
    f.shelf(json!({"command":"save","sha":sha,"raw_commit":"raw","snapshot":snapshot}));
    f.call(
        "github.com/example/shelf",
        json!({"action":"create","title":"Review","body":"","labels":[]}),
    );
    f.shelf(json!({"command":"link","sha":sha,"task":1}));
    let linked = f.shelf(json!({"command":"review","sha":sha}));
    assert_eq!(linked["number"], 1);
    assert_eq!(linked["comments"][0]["body"], "Global note");
    let listed = f.call("github.com/example/shelf", json!({"action":"commit_review","number":1,"commit":sha,"operation":{"command":"comments"}}));
    assert_eq!(listed["comments"][0]["body"], "Global note");
    f.shelf(json!({"command":"drop","sha":sha}));
    let reopened = f.shelf(json!({"command":"review","sha":sha,"snapshot":snapshot}));
    assert_eq!(reopened["number"], 1);
    assert_eq!(reopened["comments"][0]["body"], "Global note");
}
