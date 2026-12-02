//! Notice relationships and the local desktop Inbox bridge.
use crate::issues::{Error, Result};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::io::{Read, Write};
use std::net::Shutdown;
use std::path::PathBuf;
use std::time::Duration;

/// Capture on the sending machine, before any companion transport. Never guess
/// a session from the checkout's newest agent or the issue's current assignee.
pub(crate) fn capture_sender(cwd: &std::path::Path) -> Option<crate::issues::Actor> {
    let machine = crate::issues::identity::machine().ok()?;
    let mut actor = crate::issues::identity::resolve(None, &machine, cwd).ok()?;
    crate::issues::identity::creation_context(&mut actor);
    Some(actor)
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct IssueReference {
    pub project: String,
    pub number: i64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub host: Option<String>,
}
impl IssueReference {
    pub fn validate(&self) -> Result<()> {
        crate::issues::identifier(&self.project, "issue project", 8192)?;
        if self.number <= 0 {
            return Err(Error::invalid("Issue number must be positive"));
        }
        if let Some(host) = &self.host
            && !crate::health::remote::valid_host(host)
        {
            return Err(Error::invalid("Invalid issue SSH host"));
        }
        Ok(())
    }
}
#[derive(Debug, Deserialize)]
#[serde(tag = "action", rename_all = "snake_case", deny_unknown_fields)]
pub enum Action {
    List,
    Unread,
    Count,
    Related {
        issue: IssueReference,
    },
    Clear {
        task_ids: Vec<String>,
    },
    View {
        task_id: String,
    },
    MuteAgent {
        task_id: String,
        muted: bool,
    },
    Read {
        task_id: String,
    },
    Respond {
        task_id: String,
        answer: String,
    },
    Dismiss {
        task_id: String,
    },
    Comment {
        task_id: String,
        body: String,
        quote: Option<String>,
    },
    FinishReview {
        task_id: String,
    },
    Link {
        task_id: String,
        issue: Option<IssueReference>,
    },
    OpenLink {
        task_id: String,
    },
    PreviewFile {
        path: String,
    },
    OpenArtifact {
        project: String,
        #[serde(default)]
        id: Option<String>,
        #[serde(default)]
        host: Option<String>,
        #[serde(default)]
        title: Option<String>,
        #[serde(default)]
        body: Option<String>,
        #[serde(default)]
        issue: Option<i64>,
        #[serde(default)]
        file: Option<String>,
        #[serde(default)]
        skill_session: Option<String>,
    },
}
impl Action {
    pub fn payload(&self) -> Result<Value> {
        let (command, id) = match self {
            Self::Unread => ("inbox_unread", None),
            Self::List | Self::Count | Self::Related { .. } => ("inbox_list", None),
            Self::Clear { .. } => ("inbox_clear", None),
            Self::View { task_id } => ("inbox_view", Some(task_id)),
            Self::MuteAgent { task_id, .. } => ("inbox_mute_agent", Some(task_id)),
            Self::Read { task_id } => ("inbox_read", Some(task_id)),
            Self::Respond { task_id, .. } => ("inbox_respond", Some(task_id)),
            Self::Dismiss { task_id } => ("inbox_dismiss", Some(task_id)),
            Self::Comment { task_id, .. } => ("inbox_comment", Some(task_id)),
            Self::FinishReview { task_id } => ("inbox_finish_review", Some(task_id)),
            Self::Link { task_id, .. } => ("inbox_link", Some(task_id)),
            Self::OpenLink { task_id } => ("inbox_open_link", Some(task_id)),
            Self::OpenArtifact { .. } => ("artifact_editor", None),
            Self::PreviewFile { .. } => ("file_preview", None),
        };
        if let Some(id) = id {
            crate::issues::identifier(id, "task ID", 256)?;
        }
        let mut value = json!({"command":command,"sync":false,"task_id":id});
        match self {
            Self::PreviewFile { path } => {
                if !std::path::Path::new(path).is_absolute() || path.contains('\0') {
                    return Err(Error::invalid("Preview requires an absolute file path"));
                }
                value["question"] = json!(path);
            }
            Self::MuteAgent { muted, .. } => value["muted"] = json!(muted),
            Self::Count => value["count_only"] = json!(true),
            Self::Related { issue } => {
                issue.validate()?;
                value["issue"] = json!(issue);
            }
            Self::Clear { task_ids } => {
                if task_ids.is_empty() || task_ids.len() > 10000 {
                    return Err(Error::invalid("Select 1–10000 notices to clear"));
                }
                let mut seen = std::collections::HashSet::new();
                for id in task_ids {
                    crate::issues::identifier(id, "task ID", 256)?;
                    if !seen.insert(id) {
                        return Err(Error::invalid("Notice IDs must be unique"));
                    }
                }
                value["task_ids"] = json!(task_ids);
            }
            Self::Respond { answer, .. } => {
                if answer.trim().is_empty() || answer.len() > 65536 {
                    return Err(Error::invalid("Answer must contain 1–65536 bytes"));
                }
                value["question"] = json!(answer);
            }
            Self::Comment { body, quote, .. } => {
                if body.trim().is_empty() || body.len() > 16384 {
                    return Err(Error::invalid("Comment must contain 1–16384 bytes"));
                }
                value["question"] = json!(body);
                value["description"] = json!(quote);
            }
            Self::Link { issue, .. } => {
                if let Some(issue) = issue {
                    issue.validate()?;
                }
                value["issue"] = json!(issue);
            }
            Self::OpenArtifact {
                project,
                id,
                host,
                title,
                body,
                issue,
                file,
                skill_session,
            } => {
                crate::issues::identifier(project, "artifact project", 8192)?;
                if let Some(id) = id.as_deref().filter(|s| !s.is_empty()) {
                    crate::issues::identifier(id, "artifact ID", 128)?;
                }
                if let Some(host) = host.as_deref().filter(|s| !s.is_empty())
                    && !crate::health::remote::valid_host(host)
                {
                    return Err(Error::invalid("Invalid artifact SSH host"));
                }
                if let Some(title) = title.as_deref().filter(|s| !s.is_empty()) {
                    crate::issues::identifier(title, "title", 512)?;
                }
                if let Some(body) = body
                    && body.len() > crate::issues::BODY_LIMIT
                {
                    return Err(Error::invalid("Markdown must be at most 1 MiB"));
                }
                if issue.is_some_and(|n| n <= 0) {
                    return Err(Error::invalid("Issue number must be positive"));
                }
                if let Some(file) = file.as_deref().filter(|s| !s.is_empty())
                    && (file.len() > 4096 || file.contains('\0'))
                {
                    return Err(Error::invalid("Invalid Markdown file path"));
                }
                value["project"] = json!(project);
                value["title"] = json!(title);
                value["question"] = json!(serde_json::to_string(&json!({
                    "project": project,
                    "id": id.as_deref().filter(|s| !s.is_empty()),
                    "host": host.as_deref().filter(|s| !s.is_empty()),
                    "title": title,
                    "body": body,
                    "issue": issue,
                    "file": file.as_deref().filter(|s| !s.is_empty()),
                    "skillSession": skill_session,
                }))?);
            }
            _ => {}
        }
        Ok(value)
    }
}
pub(crate) fn socket_path() -> Result<PathBuf> {
    if let Some(path) = std::env::var_os("HEY_BOSS_INBOX_SOCKET") {
        return Ok(path.into());
    }
    if let Some(path) = std::env::var_os("HEY_BOSS_STATE_DIR") {
        return Ok(PathBuf::from(path).join("daemon.sock"));
    }
    if let Ok(executable) = std::env::current_exe().and_then(|p| p.canonicalize())
        && let Ok(state) = std::fs::read_to_string(executable.with_file_name("hey-boss.state"))
    {
        return Ok(PathBuf::from(state.trim()).join("daemon.sock"));
    }
    let home = std::env::var_os("HOME").ok_or_else(|| {
        Error::new(
            "inbox_unavailable",
            "Start the hey-boss desktop app to use Inbox",
        )
    })?;
    Ok(PathBuf::from(home).join("Library/Application Support/hey-boss/daemon.sock"))
}
static LIST_CACHE: std::sync::LazyLock<std::sync::Mutex<Option<(std::time::Instant, Value)>>> =
    std::sync::LazyLock::new(|| std::sync::Mutex::new(None));

pub fn execute(action: &Action) -> Result<Value> {
    execute_cancellable(action, || false)
}

/// Cancellation is checked before transmission; sent actions are never replayed.
pub fn execute_cancellable(action: &Action, cancelled: impl Fn() -> bool) -> Result<Value> {
    let is_list = matches!(action, Action::List);
    if is_list {
        if let Ok(guard) = LIST_CACHE.lock()
            && let Some((at, cached)) = &*guard
            && at.elapsed() < Duration::from_secs(2)
        {
            return Ok(cached.clone());
        }
    } else if let Ok(mut guard) = LIST_CACHE.lock() {
        *guard = None;
    }
    let payload = action.payload()?;
    let reply = exchange(&socket_path()?, &payload, &cancelled)?;
    if reply["status"] != "ok" {
        return Err(Error::new(
            "inbox_error",
            reply["error"].as_str().unwrap_or("Inbox action failed"),
        ));
    }
    let result: Value = serde_json::from_str(reply["result"].as_str().ok_or_else(|| {
        Error::new(
            "inbox_unavailable",
            "Update the desktop app to use web Inbox",
        )
    })?)?;
    project_response(action, result)
}

fn exchange(
    socket: &std::path::Path,
    payload: &Value,
    cancelled: &impl Fn() -> bool,
) -> Result<Value> {
    let mut stream = crate::readiness::connect(
        socket,
        std::time::Instant::now() + crate::readiness::RECOVERY_WAIT,
        cancelled,
    )?;
    stream.set_read_timeout(Some(crate::readiness::CONTROL_REPLY_WAIT))?;
    stream.set_write_timeout(Some(Duration::from_secs(5)))?;
    if cancelled() {
        return Err(Error::new(
            "cancelled",
            "Inbox action cancelled before sending",
        ));
    }
    stream.write_all(&serde_json::to_vec(&payload)?)?;
    stream.shutdown(Shutdown::Write)?;
    let mut bytes = Vec::new();
    stream.take(32 * 1024 * 1024 + 1).read_to_end(&mut bytes)?;
    if bytes.len() > 32 * 1024 * 1024 {
        return Err(Error::new(
            "inbox_unavailable",
            "Inbox response exceeds the supported size",
        ));
    }
    Ok(serde_json::from_slice(&bytes)?)
}

fn project_response(action: &Action, mut result: Value) -> Result<Value> {
    let is_list = matches!(action, Action::List);
    if let Action::Related { issue } = action {
        // Also bound responses from older daemons that ignore the relationship.
        let unread = result["unread"]
            .as_u64()
            .ok_or_else(|| Error::invalid("Invalid Inbox unread count"))?;
        let tasks = result["tasks"]
            .as_array()
            .ok_or_else(|| Error::invalid("Invalid Inbox notices"))?;
        let tasks: Vec<Value> = tasks
            .iter()
            .filter(|task| {
                task["issue"]["project"].as_str() == Some(issue.project.as_str())
                    && task["issue"]["number"].as_i64() == Some(issue.number)
                    && task["issue"]["host"].as_str().unwrap_or("")
                        == issue.host.as_deref().unwrap_or("")
            })
            .map(|task| {
                let mut row = serde_json::Map::new();
                for key in [
                    "taskID",
                    "title",
                    "kind",
                    "status",
                    "commentsEnabled",
                    "issue",
                ] {
                    if let Some(value) = task.get(key) {
                        row.insert(key.into(), value.clone());
                    }
                }
                Value::Object(row)
            })
            .collect();
        return Ok(json!({"ok":true,"unread":unread,"tasks":tasks}));
    }
    if matches!(action, Action::Count) {
        // Older desktop daemons ignore count_only and return their full list.
        // Keep the web response compact while desktop/CLI upgrades converge.
        let unread = result["unread"]
            .as_u64()
            .ok_or_else(|| Error::invalid("Invalid Inbox unread count"))?;
        return Ok(json!({"ok":true,"unread":unread}));
    }
    if let Some(task) = result.get_mut("task") {
        let body = if task["kind"] == "update" || task["kind"] == "alert" {
            task["question"].as_str()
        } else {
            task["description"]
                .as_str()
                .filter(|s| !s.is_empty())
                .or_else(|| task["question"].as_str())
        };
        task["body_html"] = json!(crate::markdown::render_fragment(body.unwrap_or("")));
        if let Some(comments) = task["comments"].as_array_mut() {
            for comment in comments {
                comment["body_html"] = json!(crate::markdown::render_fragment(
                    comment["text"].as_str().unwrap_or("")
                ));
            }
        }
    }
    if is_list {
        if let Some(archived) = result.get_mut("archived").and_then(Value::as_array_mut) {
            if archived.len() > 200 {
                archived.truncate(200);
            }
            for item in archived {
                if let Some(obj) = item.as_object_mut() {
                    obj.remove("iconData");
                }
            }
        }
    }
    result["ok"] = json!(true);
    if is_list && let Ok(mut guard) = LIST_CACHE.lock() {
        *guard = Some((std::time::Instant::now(), result.clone()));
    }
    Ok(result)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn file_preview_preserves_path_and_rejects_relative_or_nul_paths() {
        let path = "/Users/example/Design notes/chart.html";
        let payload = Action::PreviewFile { path: path.into() }.payload().unwrap();
        assert_eq!(payload["command"], "file_preview");
        assert_eq!(payload["question"], path);
        for path in ["notes.md", "/notes\0.md"] {
            assert!(Action::PreviewFile { path: path.into() }.payload().is_err());
        }
    }
    #[test]
    fn inbox_waits_before_transmission_and_never_replays_lost_reply() {
        let root = PathBuf::from("/tmp").join(format!("hb-inbox-recovery-{}", std::process::id()));
        std::fs::create_dir(&root).unwrap();
        let socket = root.join("daemon.sock");
        let target = socket.clone();
        let client = std::thread::spawn(move || {
            exchange(
                &target,
                &json!({"command":"inbox_dismiss","task_id":"synthetic","sync":false}),
                &|| false,
            )
        });
        std::thread::sleep(Duration::from_millis(150));
        assert!(!client.is_finished());
        let listener = std::os::unix::net::UnixListener::bind(&socket).unwrap();
        let (mut stream, _) = listener.accept().unwrap();
        let mut bytes = Vec::new();
        stream.read_to_end(&mut bytes).unwrap();
        assert_eq!(
            serde_json::from_slice::<Value>(&bytes).unwrap()["task_id"],
            "synthetic"
        );
        drop(stream);
        assert!(client.join().unwrap().is_err());
        listener.set_nonblocking(true).unwrap();
        assert!(listener.accept().is_err());
        assert!(exchange(&socket, &json!({}), &|| true).is_err());
        assert!(listener.accept().is_err());
        std::fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn related_notices_match_the_whole_reference_and_project_legacy_responses() {
        let action: Action = serde_json::from_value(
            json!({"action":"related","issue":{"project":"named:A","number":7}}),
        )
        .unwrap();
        assert_eq!(action.payload().unwrap()["command"], "inbox_list");
        assert_eq!(
            action.payload().unwrap()["issue"],
            json!({"project":"named:A","number":7})
        );
        let task = |project, number, host| json!({"taskID":"notice","title":"Title","kind":"update","status":"ok","commentsEnabled":true,"issue":{"project":project,"number":number,"host":host},"iconData":"x".repeat(200000)});
        let reply = project_response(&action, json!({"unread":12,"tasks":[task("named:A",7,None::<&str>),task("named:A",8,None),task("named:B",7,None),task("named:A",7,Some("remote"))]})).unwrap();
        assert_eq!(reply["unread"], 12);
        assert_eq!(reply["tasks"].as_array().unwrap().len(), 1);
        assert_eq!(reply["tasks"][0]["commentsEnabled"], true);
        assert!(reply["tasks"][0].get("iconData").is_none());
        assert!(reply.to_string().len() < 500);
        for reference in [
            json!({"project":"","number":7}),
            json!({"project":"named:A","number":0}),
            json!({"project":"named:A","number":7,"host":"-bad"}),
        ] {
            let invalid: Action =
                serde_json::from_value(json!({"action":"related","issue":reference})).unwrap();
            assert!(invalid.payload().is_err());
        }
    }

    #[test]
    fn unread_list_uses_the_indexed_native_projection() {
        let action: Action = serde_json::from_value(json!({"action":"unread"})).unwrap();
        assert_eq!(action.payload().unwrap()["command"], "inbox_unread");
        let reply = json!({"tasks":[],"unread":0,"archived":7000,"projects":["History"]});
        let projected = project_response(&action, reply.clone()).unwrap();
        assert_eq!(projected["tasks"], reply["tasks"]);
        assert_eq!(projected["archived"], 7000);
        assert_eq!(projected["projects"], reply["projects"]);
    }

    #[test]
    fn unread_count_uses_a_compact_backward_compatible_inbox_request() {
        let action: Action = serde_json::from_value(json!({"action":"count"})).unwrap();
        let payload = action.payload().unwrap();
        assert_eq!(payload["command"], "inbox_list");
        assert_eq!(payload["count_only"], true);
        for reply in [
            json!({"unread":4}),
            json!({"unread":4,"changed":false,"tasks":[{"title":"Legacy notice","iconData":"x".repeat(200000)}]}),
        ] {
            assert_eq!(
                project_response(&action, reply).unwrap(),
                json!({"ok":true,"unread":4})
            );
        }
        for reply in [json!({}), json!({"unread":-1}), json!({"unread":"4"})] {
            assert!(project_response(&action, reply).is_err());
        }
    }

    #[test]
    fn clear_accepts_only_a_bounded_explicit_snapshot() {
        let action: Action =
            serde_json::from_value(json!({"action":"clear","task_ids":["one","two"]})).unwrap();
        let payload = action.payload().unwrap();
        assert_eq!(payload["command"], "inbox_clear");
        assert_eq!(payload["task_ids"], json!(["one", "two"]));
        for ids in [
            json!([]),
            json!([""]),
            json!(["one", "one"]),
            json!(vec!["one"; 10001]),
        ] {
            assert!(
                serde_json::from_value::<Action>(json!({"action":"clear","task_ids":ids}))
                    .unwrap()
                    .payload()
                    .is_err()
            );
        }
        assert!(serde_json::from_value::<Action>(json!({"action":"clear"})).is_err());
    }
    #[test]
    fn references_and_payloads_reject_invalid_or_unrelated_capabilities() {
        let reference = IssueReference {
            project: "github.com/example/repo".into(),
            number: 1,
            host: Some("devbox".into()),
        };
        assert!(reference.validate().is_ok());
        for issue in [
            IssueReference {
                number: 0,
                ..reference.clone()
            },
            IssueReference {
                project: "   ".into(),
                ..reference.clone()
            },
            IssueReference {
                host: Some("-oProxyCommand=x".into()),
                ..reference.clone()
            },
        ] {
            assert!(issue.validate().is_err());
        }
        assert!(serde_json::from_value::<Action>(json!({"action":"secret"})).is_err());
        assert!(
            Action::Respond {
                task_id: "task".into(),
                answer: " ".into()
            }
            .payload()
            .is_err()
        );
        assert_eq!(
            Action::Link {
                task_id: "task".into(),
                issue: None
            }
            .payload()
            .unwrap()["issue"],
            Value::Null
        );
        assert_eq!(
            Action::Link {
                task_id: "task".into(),
                issue: Some(reference)
            }
            .payload()
            .unwrap()["command"],
            "inbox_link"
        );
        let open: Action = serde_json::from_value(json!({
            "action": "open_artifact",
            "project": "named:Atlas",
            "id": "a-1234",
            "host": "devbox",
            "title": "Design Doc",
            "body": "# Design",
            "issue": 12
        }))
        .unwrap();
        let payload = open.payload().unwrap();
        assert_eq!(payload["command"], "artifact_editor");
        assert_eq!(payload["project"], "named:Atlas");
        let parsed: Value = serde_json::from_str(payload["question"].as_str().unwrap()).unwrap();
        assert_eq!(parsed["id"], "a-1234");
        assert_eq!(parsed["host"], "devbox");
        assert_eq!(parsed["issue"], 12);
        assert!(
            serde_json::from_value::<Action>(json!({
                "action": "open_artifact",
                "project": "named:Atlas",
                "host": "-oProxyCommand=evil"
            }))
            .unwrap()
            .payload()
            .is_err()
        );
    }
}
