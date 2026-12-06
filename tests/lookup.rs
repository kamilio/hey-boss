#[path = "support/projects.rs"]
mod projects;
use hey_boss::issues::{Request, Store};
use serde_json::{Value, json};
use std::process::{Command, Output};

struct Fixture {
    directory: std::path::PathBuf,
    db: std::path::PathBuf,
}

#[test]
fn web_url_preserves_the_service_and_target_without_reading_or_mutating() {
    for source in [
        "http://hey-boss.test/#project=named%3ADesign+%26+QA&issue=17&host=devbox",
        "https://mac.tailnet.ts.net:8443/artifacts#project=named%3ADesign&artifact=a-123",
        "http://127.0.0.1:4781/pages/report/charts/a%2Bb.html?theme=dark#section-2",
    ] {
        let output = Command::new(env!("CARGO_BIN_EXE_hey-boss"))
            .args(["web-url", source, "--json"])
            .output()
            .unwrap();
        assert!(
            output.status.success(),
            "{}",
            String::from_utf8_lossy(&output.stderr)
        );
        let value: Value = serde_json::from_slice(&output.stdout).unwrap();
        let url = reqwest::Url::parse(value["url"].as_str().unwrap()).unwrap();
        assert_eq!(url.origin(), reqwest::Url::parse(source).unwrap().origin());
        assert_eq!(url.path(), "/viewer");
        let params =
            reqwest::Url::parse(&format!("http://localhost/?{}", url.fragment().unwrap())).unwrap();
        assert_eq!(
            params
                .query_pairs()
                .find(|(key, _)| key == "url")
                .unwrap()
                .1,
            source
        );
    }
    let output = Command::new(env!("CARGO_BIN_EXE_hey-boss"))
        .args(["web-url", "http://hey-boss.test/pages/report/"])
        .output()
        .unwrap();
    assert!(output.status.success());
    assert!(
        String::from_utf8(output.stdout)
            .unwrap()
            .starts_with("http://hey-boss.test/viewer#url=")
    );
}

#[test]
fn web_url_rejects_unsupported_and_ambiguous_targets() {
    for source in [
        "file:///report.html",
        "https://user:password@localhost/pages/report/",
        "http://localhost/",
        "http://localhost/artifacts#project=named%3AA",
        "http://localhost/#issue=1",
        "http://localhost/#project=named%3AA&issue=0",
        "http://localhost/#project=named%3AA&issue=1&view=settings",
        "http://localhost/artifacts#project=named%3AA&artifact=a-1&new=1",
        "http://localhost/secrets",
        "http://localhost/jobs#job=1",
        "http://localhost/api/bootstrap",
        "http://localhost/pages",
        "http://localhost/pages/INVALID/",
        "http://localhost/pages/report/%2Fetc",
        "http://localhost/pages/report/%FF",
        "http://localhost/pages/report/.env",
        "http://localhost/pages/report/file%00.html",
    ] {
        let output = Command::new(env!("CARGO_BIN_EXE_hey-boss"))
            .args(["web-url", source, "--json"])
            .output()
            .unwrap();
        assert!(!output.status.success(), "{source}");
        let value: Value = serde_json::from_slice(&output.stdout).unwrap();
        assert_eq!(value["ok"], false, "{source}");
        assert_eq!(value["error"]["code"], "invalid_input");
    }
}
impl Fixture {
    fn new(name: &str) -> Self {
        let f = Self::empty(name);
        projects::seed(&f.db, &["github.com/poe-platform/poe-code"]);
        f
    }
    fn empty(name: &str) -> Self {
        let directory =
            std::env::temp_dir().join(format!("hey-boss-lookup-{}-{name}", std::process::id()));
        std::fs::create_dir_all(&directory).unwrap();
        Self {
            db: directory.join("issues.db"),
            directory,
        }
    }
    fn execute(&self, operation: Value) -> Value {
        let request: Request = serde_json::from_value(json!({"version":1,"project":{"id":"github.com/poe-platform/poe-code","name":"poe-code"},"actor":{"id":"human:boss","kind":"human","session_id":null,"machine":"test","host":"test","pid":null,"process_start":null,"cwd":"/tmp","source":"test"},"operation":operation})).unwrap();
        Store::open(&self.db).unwrap().execute(&request).unwrap()
    }
    fn lookup(&self, url: &str, json: bool) -> Output {
        let mut command = Command::new(env!("CARGO_BIN_EXE_hey-boss"));
        command
            .args(["lookup", url])
            .env("HEY_BOSS_ISSUE_DB", &self.db)
            .env("HEY_BOSS_ISSUE_PROJECT", "named:Wrong project")
            .env_remove("HEY_BOSS_ISSUE_HOST");
        if json {
            command.arg("--json");
        }
        command.output().unwrap()
    }
    fn value(&self, url: &str) -> Value {
        let output = self.lookup(url, true);
        assert!(
            output.status.success(),
            "{}",
            String::from_utf8_lossy(&output.stderr)
        );
        serde_json::from_slice(&output.stdout).unwrap()
    }
}
impl Drop for Fixture {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.directory);
    }
}

#[test]
fn lookup_resolves_issue_url_project_before_worker_default_without_mutating() {
    let f = Fixture::new("issue");
    f.execute(json!({"action":"create","title":"Lookup example","body":"# Details\nRead only","labels":[]}));
    let url = "http://127.0.0.1:4781/#project=github.com%2Fpoe-platform%2Fpoe-code&view=issues&inbox_state=unread&issue=1&state=closed&owner=all";
    let value = f.value(url);
    assert_eq!(value["route"]["entity"], "issue");
    assert_eq!(value["issue"]["title"], "Lookup example");
    assert_eq!(value["issue"]["body"], "# Details\nRead only");
    assert_eq!(value["issue"]["version"], 1);
    let phone = f.value(
        "http://192.168.1.10:4781/issues#project=github.com%2Fpoe-platform%2Fpoe-code&issue=1",
    );
    assert_eq!(phone["route"]["entity"], "issue");
    assert_eq!(phone["issue"]["title"], "Lookup example");
    let text = f.lookup(url, false);
    assert!(text.status.success());
    let text = String::from_utf8(text.stdout).unwrap();
    assert!(text.contains("poe-code#1"), "{text}");
    assert!(text.contains("Read only"));
    assert_eq!(
        f.execute(json!({"action":"view","number":1}))["issue"]["version"],
        1
    );
}

#[test]
fn lookup_reads_artifacts_from_desktop_and_mobile_links() {
    let f = Fixture::new("resources");
    let artifact = f.execute(json!({"action":"artifact","operation":{"command":"create","title":"Design","body":"Document contents"}}));
    let id = artifact["artifact"]["id"].as_str().unwrap();
    let doc = f.value(&format!("https://example.invalid/artifacts#project=github.com%2Fpoe-platform%2Fpoe-code&artifact={id}&issue=91"));
    assert_eq!(doc["route"]["entity"], "artifact");
    assert_eq!(doc["artifact"]["body"], "Document contents");
}

#[test]
fn lookup_rejects_invalid_and_missing_targets_instead_of_returning_unrelated_items() {
    let f = Fixture::new("errors");
    f.execute(json!({"action":"create","title":"Existing","body":"","labels":[]}));
    for url in [
        "http://localhost/mm#node=topic",
        "http://localhost/project-resource#node=topic",
        "ftp://localhost/#issue=1",
        "https://localhost/unknown#issue=1",
        "http://localhost/#issue=-1",
        "http://localhost/#issue=01",
        "http://localhost/#issue=9007199254740992",
        "http://localhost/agents/session#run=missing",
        "http://localhost/#project=%ZZ&issue=1",
        "http://localhost/#project=%FF&issue=1",
        "http://localhost/#project=github.com%2Fpoe-platform%2Fpoe-code&issue=99",
    ] {
        let output = f.lookup(url, true);
        assert!(!output.status.success(), "{url}");
        let value: Value = serde_json::from_slice(&output.stdout).unwrap();
        assert_eq!(value["ok"], false, "{url}: {value}");
        assert!(value["error"]["code"].is_string());
    }
}

#[test]
fn lookup_notice_uses_read_only_inbox_view_and_query_task_links() {
    use std::io::{Read, Write};
    use std::os::unix::net::UnixListener;
    let f = Fixture::new("notices");
    let socket = f.directory.join("inbox.sock");
    let listener = UnixListener::bind(&socket).unwrap();
    let thread = std::thread::spawn(move || {
        for _ in 0..2 {
            let (mut stream, _) = listener.accept().unwrap();
            let mut bytes = Vec::new();
            stream.read_to_end(&mut bytes).unwrap();
            let payload: Value = serde_json::from_slice(&bytes).unwrap();
            assert_eq!(payload["command"], "inbox_view");
            assert_eq!(payload["task_id"], "notice-1");
            let result = json!({"task":{"taskID":"notice-1","title":"Read me","kind":"alert","question":"Notice contents","status":"pending"}}).to_string();
            stream
                .write_all(
                    json!({"status":"ok","result":result})
                        .to_string()
                        .as_bytes(),
                )
                .unwrap();
        }
    });
    for url in [
        "http://localhost/#view=inbox&notice=notice-1&issue=5&host=devbox",
        "https://example.invalid/?task=notice-1",
    ] {
        let output = Command::new(env!("CARGO_BIN_EXE_hey-boss"))
            .args(["lookup", url, "--json"])
            .env("HEY_BOSS_INBOX_SOCKET", &socket)
            .env_remove("HEY_BOSS_ISSUE_HOST")
            .output()
            .unwrap();
        assert!(
            output.status.success(),
            "{}",
            String::from_utf8_lossy(&output.stderr)
        );
        let value: Value = serde_json::from_slice(&output.stdout).unwrap();
        assert_eq!(value["route"]["entity"], "notice");
        assert_eq!(value["task"]["status"], "pending");
    }
    thread.join().unwrap();
}

#[test]
fn rust_router_matches_shared_browser_route_contract() {
    let fixtures: Vec<Value> =
        serde_json::from_str(include_str!("fixtures/lookup-routes.json")).unwrap();
    for fixture in fixtures {
        let route = hey_boss::routes::resolve(fixture["url"].as_str().unwrap()).unwrap();
        let value = serde_json::to_value(route).unwrap();
        for key in ["entity", "id", "project", "host"] {
            assert_eq!(
                value[key].as_str().unwrap_or(""),
                fixture[key].as_str().unwrap(),
                "{fixture}: {key}"
            );
        }
    }
}

#[test]
fn lookup_short_hostname_preserves_ready_state() {
    let f = Fixture::new("ready-short-hostname");
    f.execute(json!({"action":"configure_project","prs_enabled":true}));
    f.execute(json!({"action":"create","title":"Ready PR","body":"","labels":[]}));
    f.execute(json!({"action":"create","title":"Still open","body":"","labels":[]}));
    f.execute(json!({"action":"add_pull_request","number":1,"url":"https://github.com/poe-platform/poe-code/pull/1"}));
    f.execute(json!({"action":"ready","number":1,"force":true}));
    let value = f.value("http://hey-boss.test/#project=github.com%2Fpoe-platform%2Fpoe-code&view=issues&inbox_state=unread&state=ready&owner=all");
    assert_eq!(value["route"]["entity"], "issues");
    assert_eq!(value["issues"].as_array().unwrap().len(), 1);
    assert_eq!(value["issues"][0]["number"], 1);
    assert_eq!(value["issues"][0]["state"], "ready");
}

#[test]
fn lookup_collections_keep_web_issue_filters() {
    let f = Fixture::new("collections");
    f.execute(json!({"action":"create","title":"Match","body":"","labels":["ready"]}));
    f.execute(json!({"action":"create","title":"Other","body":"","labels":[]}));
    let value = f.value("http://localhost/#project=github.com%2Fpoe-platform%2Fpoe-code&search=Match&label=ready&owner=unassigned");
    assert_eq!(value["route"]["entity"], "issues");
    assert_eq!(value["issues"].as_array().unwrap().len(), 1);
    assert_eq!(value["issues"][0]["title"], "Match");
    assert_eq!(
        f.value("http://localhost/#project=github.com%2Fpoe-platform%2Fpoe-code&owner=mine")["issues"],
        json!([])
    );
    assert_eq!(
        f.value("http://localhost/artifacts#project=github.com%2Fpoe-platform%2Fpoe-code")["artifacts"],
        json!([])
    );
}

#[test]
fn lookup_collections_preserve_blocked_and_all_state_filters() {
    let f = Fixture::new("blocked-collections");
    f.execute(json!({"action":"create","title":"Runnable","body":"","labels":[]}));
    f.execute(json!({"action":"create","title":"Blocked","body":"","labels":[]}));
    f.execute(json!({"action":"block","number":2,"comment":"Needs external access","force":false}));
    let blocked = f.value("http://127.0.0.1:4781/#project=github.com%2Fpoe-platform%2Fpoe-code&view=issues&inbox_state=unread&state=blocked&owner=all");
    assert_eq!(blocked["issues"].as_array().unwrap().len(), 1);
    assert_eq!(blocked["issues"][0]["number"], 2);
    assert_eq!(blocked["issues"][0]["state"], "blocked");
    assert_eq!(f.value("http://localhost/#project=github.com%2Fpoe-platform%2Fpoe-code&state=all")["issues"].as_array().unwrap().len(), 2);
}

#[test]
fn lookup_combines_launches_assignment_labels_search_and_blocked_reason() {
    let f = Fixture::new("filter-presets");
    for (title, labels) in [
        ("Needs review at four", vec!["review"]),
        ("Needs review at five", vec!["review"]),
        ("Needs review at eight", vec!["review"]),
        ("Other label at five", vec!["bug"]),
        ("Waiting at six", vec!["review"]),
        ("Mixed blockers at ten", vec!["review"]),
    ] {
        f.execute(json!({"action":"create","title":title,"body":"","labels":labels}));
    }
    let db = rusqlite::Connection::open(&f.db).unwrap();
    for (number, count) in [(1, 4), (2, 5), (3, 8), (4, 5), (5, 6), (6, 10)] {
        for launch in 0..count {
            db.execute("INSERT INTO issue_agent_launches VALUES(?1,'github.com/poe-platform/poe-code',?2,1)", rusqlite::params![format!("launch-{number}-{launch}"), number]).unwrap();
        }
    }
    f.execute(json!({"action":"assign","number":1,"target":"boss","if_version":1}));
    f.execute(json!({"action":"assign","number":2,"target":"boss","if_version":1}));
    f.execute(json!({"action":"assign","number":4,"target":"boss","if_version":1}));
    let base = "http://localhost/#project=github.com%2Fpoe-platform%2Fpoe-code";
    let numbers = |suffix: &str| {
        let value = f.value(&format!("{base}{suffix}"));
        let mut numbers: Vec<_> = value["issues"]
            .as_array()
            .unwrap()
            .iter()
            .map(|i| i["number"].as_i64().unwrap())
            .collect();
        assert_eq!(value["total"], numbers.len());
        numbers.sort();
        numbers
    };
    for owner in ["mine", "human%3Aboss"] {
        assert_eq!(
            numbers(&format!(
                "&min_launches=5&owner={owner}&label=review&search=Needs"
            )),
            vec![2]
        );
    }
    assert_eq!(
        numbers("&min_launches=5&owner=unassigned&label=review"),
        vec![3, 5, 6]
    );
    assert!(
        f.value(&format!("{base}&search=Needs"))["search"].is_object(),
        "Lookup uses the web search operation"
    );
    f.execute(json!({"action":"block","number":2,"comment":"Hold","force":false}));
    f.execute(json!({"action":"set_blockers","number":5,"blockers":[3],"force":false}));
    f.execute(json!({"action":"block","number":6,"comment":"Also on hold","force":false}));
    f.execute(json!({"action":"set_blockers","number":6,"blockers":[3],"force":false}));
    db.execute("UPDATE issues SET manual_blocked=1 WHERE number=6", [])
        .unwrap();
    assert_eq!(
        numbers("&state=blocked&blocked=hold&min_launches=5"),
        vec![2, 6]
    );
    assert_eq!(
        numbers("&state=blocked&blocked=dependencies&min_launches=5"),
        vec![5, 6]
    );
    assert_eq!(
        numbers("&state=blocked&blocked=hold&min_launches=10"),
        vec![6]
    );
    assert_eq!(numbers("&state=all&min_launches=5"), vec![2, 3, 4, 5, 6]);
    assert_eq!(
        numbers("&state=open&blocked=hold&min_launches=5"),
        vec![3, 4],
        "Inactive blocked reason does not hide open issues"
    );
    for invalid in ["-1", "5x", "05", "9007199254740992"] {
        assert_eq!(
            numbers(&format!("&state=all&min_launches={invalid}")),
            vec![1, 2, 3, 4, 5, 6]
        );
    }
    let text = f.lookup(
        &format!("{base}&state=blocked&blocked=hold&min_launches=10"),
        false,
    );
    assert!(text.status.success());
    assert!(
        String::from_utf8(text.stdout)
            .unwrap()
            .contains("Mixed blockers at ten")
    );
    db.execute("UPDATE issues SET state='ready' WHERE number=4", [])
        .unwrap();
    f.execute(json!({"action":"close","number":1,"force":false}));
    assert_eq!(
        numbers("&state=all&states=open,blocked,ready"),
        vec![2, 3, 4, 5, 6]
    );
    assert_eq!(
        numbers("&state=all&states=open,blocked,ready&label=review&min_launches=8"),
        vec![3, 6]
    );
    assert_eq!(numbers("&state=all&states=ready"), vec![4]);
    assert_eq!(numbers("&state=all&states=closed"), vec![1]);
    assert_eq!(
        numbers("&state=all&states=unknown,ready,ready,deleted"),
        vec![4]
    );
    assert_eq!(numbers("&state=all&states=unknown"), vec![1, 2, 3, 4, 5, 6]);
    assert_eq!(numbers("&state=open&states=closed"), vec![3]);
}

#[test]
fn lookup_agent_links_load_real_saved_conversation_and_filter_overview() {
    use std::io::{BufRead, BufReader, Write};
    use std::os::unix::net::UnixListener;
    for legacy in [false, true] {
        let f = Fixture::new(if legacy { "legacy-agents" } else { "agents" });
        f.execute(json!({"action":"create","title":"Agent task","body":"","labels":[]}));
        let session = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee";
        let db = rusqlite::Connection::open(&f.db).unwrap();
        db.execute("INSERT INTO worker_runs(id,project_id,issue_number,job,actor_id,session_id,state,owner_pid,owner_start,machine,started_at,updated_at) VALUES('run-1','github.com/poe-platform/poe-code',1,'issue','human:boss',?1,'completed',1,'test','test',1,1)", [session]).unwrap();
        let sessions = f.directory.join("sessions");
        std::fs::create_dir_all(&sessions).unwrap();
        std::fs::write(sessions.join(format!("rollout-{session}.jsonl")), json!({"type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"Saved reply"}]}}).to_string()+"\n").unwrap();
        let listener = UnixListener::bind(f.directory.join("fleet.sock")).unwrap();
        let thread = std::thread::spawn(move || {
            for attempt in 0..if legacy { 4 } else { 2 } {
                let (mut stream, _) = listener.accept().unwrap();
                let mut input = String::new();
                BufReader::new(stream.try_clone().unwrap())
                    .read_line(&mut input)
                    .unwrap();
                assert_eq!(
                    serde_json::from_str::<Value>(&input).unwrap()["kind"],
                    if legacy && attempt % 2 == 1 {
                        "status"
                    } else {
                        "overview"
                    }
                );
                let run = json!({"id":"run-1","kind":"issue","next_at":null,"enabled":null,"project_id":"github.com/poe-platform/poe-code","project_name":"poe-code","number":1,"title":"Agent task","session_id":session,"actor_id":"human:boss","model":null,"state":"completed","started_at":1,"finished_at":2,"summary":"Done","last_event":"Done"});
                let mut hidden = run.clone();
                hidden["id"] = json!("hidden");
                hidden["project_id"] = json!("named:Hidden");
                let mut runs = vec![run, hidden];
                if legacy && attempt % 2 == 0 {
                    for run in &mut runs {
                        run.as_object_mut().unwrap().remove("actor_id");
                        run.as_object_mut().unwrap().remove("session_id");
                    }
                }
                stream.write_all(json!({"ok":true,"machines":[{"host":"local","state":"connected","workers":[{"id":"worker-1","pid":1,"runs":runs}]}]}).to_string().as_bytes()).unwrap();
            }
        });
        for (url, entity) in [
            (
                "http://localhost/agents#project=github.com%2Fpoe-platform%2Fpoe-code",
                "agents",
            ),
            (
                "http://localhost/agents/session#host=local&run=run-1",
                "agent",
            ),
        ] {
            let output = Command::new(env!("CARGO_BIN_EXE_hey-boss"))
                .args(["lookup", url, "--json"])
                .env("HEY_BOSS_ISSUE_DB", &f.db)
                .env("HEY_BOSS_FLEET_STATE", &f.directory)
                .env("CODEX_HOME", &f.directory)
                .output()
                .unwrap();
            assert!(
                output.status.success(),
                "{} {}",
                String::from_utf8_lossy(&output.stdout),
                String::from_utf8_lossy(&output.stderr)
            );
            let value: Value = serde_json::from_slice(&output.stdout).unwrap();
            assert_eq!(value["route"]["entity"], entity);
            if entity == "agent" {
                assert_eq!(value["messages"][0]["text"], "Saved reply");
            } else {
                assert_eq!(
                    value["machines"][0]["workers"][0]["runs"]
                        .as_array()
                        .unwrap()
                        .len(),
                    1
                );
                assert_eq!(
                    value["machines"][0]["workers"][0]["runs"][0]["session_id"],
                    session
                );
                assert_eq!(
                    value["machines"][0]["workers"][0]["runs"][0]["actor_id"],
                    "human:boss"
                );
                assert_eq!(
                    value["machines"][0]["workers"][0]["runs"][0]["title"],
                    "Agent task"
                );
            }
        }
        thread.join().unwrap();
    }
}

#[test]
fn lookup_remote_host_uses_existing_rpc_and_never_falls_back() {
    use std::os::unix::fs::PermissionsExt;
    let f = Fixture::empty("remote");
    let bin = f.directory.join("bin");
    std::fs::create_dir_all(&bin).unwrap();
    let ssh = bin.join("ssh");
    std::fs::write(&ssh, "#!/bin/sh\ncat > \"$HEY_BOSS_TEST_REQUEST\"\nprintf '%s' '{\"ok\":true,\"project\":{\"name\":\"poe-code\"},\"issue\":{\"number\":114,\"title\":\"Remote item\"}}'\n").unwrap();
    std::fs::set_permissions(&ssh, std::fs::Permissions::from_mode(0o755)).unwrap();
    let captured = f.directory.join("request.json");
    let path = format!("{}:{}", bin.display(), std::env::var("PATH").unwrap());
    let url =
        "http://localhost/#project=github.com%2Fpoe-platform%2Fpoe-code&host=devbox&issue=114";
    let output = Command::new(env!("CARGO_BIN_EXE_hey-boss"))
        .args(["lookup", url, "--json"])
        .env("PATH", &path)
        .env("HEY_BOSS_TEST_REQUEST", &captured)
        .env("HEY_BOSS_ISSUE_DB", &f.db)
        .output()
        .unwrap();
    assert!(output.status.success());
    let request: Value = serde_json::from_slice(&std::fs::read(captured).unwrap()).unwrap();
    assert_eq!(
        request["project_override"],
        "github.com/poe-platform/poe-code"
    );
    assert_eq!(request["operation"]["number"], 114);
    assert!(request["actor"].is_null());
    assert!(!f.db.exists());
    std::fs::write(&ssh, "#!/bin/sh\nexit 1\n").unwrap();
    let output = Command::new(env!("CARGO_BIN_EXE_hey-boss"))
        .args(["lookup", url, "--json"])
        .env("PATH", path)
        .env("HEY_BOSS_ISSUE_DB", &f.db)
        .output()
        .unwrap();
    assert!(!output.status.success());
    assert_eq!(
        serde_json::from_slice::<Value>(&output.stdout).unwrap()["error"]["code"],
        "transport_error"
    );
    assert!(!f.db.exists());
}

#[test]
fn artifact_commands_emit_copyable_web_links() {
    let f = Fixture::new("artifact-cli-links");
    let run = |args: &[&str]| {
        let output = Command::new(env!("CARGO_BIN_EXE_hey-boss"))
            .arg("artifact")
            .args(args)
            .env("HEY_BOSS_ISSUE_DB", &f.db)
            .env("HEY_BOSS_ISSUE_PROJECT", "poe-code")
            .env_remove("HEY_BOSS_ISSUE_HOST")
            .args(["--agent", "human:fixture"])
            .output()
            .unwrap();
        assert!(
            output.status.success(),
            "{}",
            String::from_utf8_lossy(&output.stderr)
        );
        String::from_utf8(output.stdout).unwrap()
    };
    let create = [
        "create",
        "--title",
        "Design",
        "--body",
        "Document contents",
        "--request-id",
        "artifact-url",
        "--json",
    ];
    let created: Value = serde_json::from_str(&run(&create)).unwrap();
    let id = created["artifact"]["id"].as_str().unwrap();
    let fragment = format!("project=github.com%2Fpoe-platform%2Fpoe-code&artifact={id}");
    let local = format!("http://hey-boss.test/artifacts#{fragment}");
    assert_eq!(created["artifact"]["url"], local);
    assert!(
        run(&create[..create.len() - 1])
            .lines()
            .any(|line| line == local)
    );
    let custom = format!("https://mac.example.ts.net:8443/artifacts#{fragment}");
    let list: Value = serde_json::from_str(&run(&["list", "--json"])).unwrap();
    assert_eq!(list["artifacts"][0]["url"], local);
    assert!(run(&["list"]).lines().any(|line| line == local));
    let view: Value = serde_json::from_str(&run(&[
        "view",
        id,
        "--web-base",
        "https://mac.example.ts.net:8443/",
        "--json",
    ]))
    .unwrap();
    assert_eq!(view["artifact"]["url"], custom);
    assert!(run(&["view", id]).lines().any(|line| line == local));
    let edited: Value =
        serde_json::from_str(&run(&["edit", id, "--title", "Renamed", "--json"])).unwrap();
    assert_eq!(edited["artifact"]["url"], local);
    assert!(
        run(&["edit", id, "--title", "Renamed again"])
            .lines()
            .any(|line| line == local)
    );
    let edited: Value = serde_json::from_str(&run(&[
        "edit",
        id,
        "--title",
        "Custom origin",
        "--web-base",
        "https://mac.example.ts.net:8443",
        "--json",
    ]))
    .unwrap();
    assert_eq!(edited["artifact"]["url"], custom);
    assert_eq!(f.value(&custom)["artifact"]["id"], id);
    assert_eq!(run(&["export", id]), "Document contents");
}
