//! Fleet-wide inventory and explicitly chosen skill versions. Network work never blocks page reads.
use super::{atomic_write, is_valid_skill_name};
mod directories;
mod native;
use crate::issues::{Error, Result};
use base64::{Engine, engine::general_purpose::STANDARD};
pub use native::save as save_native;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::os::unix::{fs::PermissionsExt, process::CommandExt};
use std::{
    collections::{BTreeMap, BTreeSet},
    fs,
    io::Read,
    path::{Path, PathBuf},
    process::Command,
    sync::{Mutex, OnceLock},
    time::{Duration, Instant},
};

const TRANSPORT: &str = include_str!("transport.py");
const DEFAULT_WORDS: usize = 400;

#[derive(Clone, Default, Serialize, Deserialize)]
struct State {
    revision: u64,
    #[serde(default)]
    machines: Vec<Value>,
    #[serde(default)]
    choices: BTreeMap<String, String>,
    #[serde(default = "default_words")]
    max_words: usize,
    #[serde(default)]
    pending_renames: BTreeMap<String, BTreeMap<String, Vec<String>>>,
    #[serde(default)]
    disabled: BTreeSet<String>,
    #[serde(default)]
    last_move_directory: String,
    #[serde(default)]
    last_import_directory: String,
    #[serde(skip)]
    busy: bool,
    #[serde(default)]
    message: String,
}
fn default_words() -> usize {
    DEFAULT_WORDS
}
static STATE: OnceLock<Mutex<State>> = OnceLock::new();
fn home() -> Result<PathBuf> {
    std::env::var_os("HOME")
        .map(PathBuf::from)
        .ok_or_else(|| Error::invalid("HOME is missing"))
}
fn state_path(home: &Path) -> PathBuf {
    home.join(".hey-boss/skill-manager.json")
}
fn state() -> &'static Mutex<State> {
    STATE.get_or_init(|| {
        Mutex::new(
            home()
                .ok()
                .and_then(|h| fs::read(state_path(&h)).ok())
                .and_then(|s| serde_json::from_slice(&s).ok())
                .unwrap_or_else(|| State {
                    max_words: DEFAULT_WORDS,
                    ..State::default()
                }),
        )
    })
}
fn persist(home: &Path, state: &State) -> Result<()> {
    atomic_write(&state_path(home), &serde_json::to_vec(state)?)?;
    fs::set_permissions(state_path(home), fs::Permissions::from_mode(0o600))?;
    Ok(())
}

/// Concrete portability findings, never a claim that arbitrary commands were tested.
pub fn lint(name: &str, text: &str, files: &[Value], max_words: usize) -> Vec<Value> {
    let mut out = Vec::new();
    let mut warn = |kind: &str, message: String, line: usize| {
        out.push(json!({"kind":kind,"message":message,"line":line}))
    };
    if name == "AGENTS.md" {
        if text.trim().is_empty() {
            warn(
                "metadata",
                "AGENTS.md is empty on this machine; pick the non-empty version to unify.".into(),
                1,
            );
        }
    } else {
        let body = text
            .strip_prefix("---\n")
            .and_then(|s| s.split_once("\n---"));
        let metadata = body.and_then(|(front, _)| serde_yaml_ng::from_str::<Value>(front).ok());
        match metadata {
            Some(ref meta) if meta.is_object() => {
                if meta["name"].as_str() != Some(name) {
                    warn(
                        "metadata",
                        format!("Set name to {name} so both agents identify the same skill."),
                        1,
                    );
                }
                if meta["description"]
                    .as_str()
                    .is_none_or(|s| s.trim().is_empty())
                {
                    warn(
                        "metadata",
                        "Add a description that says when to use this skill.".into(),
                        1,
                    );
                }
                for key in [
                    "allowed-tools",
                    "context",
                    "agent",
                    "disable-model-invocation",
                ] {
                    if meta.get(key).is_some() {
                        warn(
                            "agent_specific",
                            format!(
                                "{key} is agent-specific metadata; keep required behavior in the instructions too."
                            ),
                            1,
                        );
                    }
                }
            }
            _ => warn(
                "metadata",
                "Add valid YAML frontmatter with name and description for Codex and Claude.".into(),
                1,
            ),
        }
    }
    let words = text.split_whitespace().count();
    if words > max_words {
        warn(
            "too_long",
            format!(
                "{words} words exceeds your {max_words}-word budget. Move advanced details into references."
            ),
            1,
        );
    }
    for (index, line) in text.lines().enumerate() {
        if ["/Users/", "/home/", "C:\\Users\\"]
            .iter()
            .any(|s| line.contains(s))
        {
            warn(
                "machine_path",
                "Replace this machine-specific path with a relative path or a discovered location."
                    .into(),
                index + 1,
            );
        }
        if [
            "functions.exec",
            "functions.apply_patch",
            "multi_tool_use",
            "mcp__",
            "TodoWrite",
            "AskUserQuestion",
            "request_user_input",
            "spawn_agent",
        ]
        .iter()
        .any(|s| line.contains(s))
        {
            warn("agent_tool", "This names an agent-specific tool. Describe the capability and provide a CLI or other fallback.".into(), index + 1);
        }
        let mut rest = line;
        while let Some((_, after)) = rest.split_once("](") {
            let Some((raw_target, tail)) = after.split_once(')') else {
                break;
            };
            rest = tail;
            let target = raw_target
                .split(['#', '?'])
                .next()
                .unwrap_or("")
                .trim()
                .trim_start_matches("./");
            if target.is_empty()
                || target.contains("://")
                || target.starts_with(['/', '#'])
                || target.starts_with("mailto:")
            {
                continue;
            }
            if !files.iter().any(|f| f["path"].as_str() == Some(target)) {
                warn(
                    "broken_reference",
                    format!("Linked file {target} is not in this skill folder."),
                    index + 1,
                );
            }
        }
    }
    out
}

fn annotate(machine: &mut Value, max_words: usize) {
    for copy in machine["copies"].as_array_mut().into_iter().flatten() {
        let name = copy["name"].as_str().unwrap_or("").to_owned();
        let text = copy["text"].as_str().unwrap_or("").replace("\r\n", "\n");
        let files = copy["files"].as_array().cloned().unwrap_or_default();
        copy["warnings"] = json!(lint(&name, &text, &files, max_words));
        copy["word_count"] = json!(text.split_whitespace().count());
        let description = if name == "AGENTS.md" {
            let extracted = super::extract_description(&text);
            if extracted.is_empty() {
                "Main global Codex & agent instructions (.codex/AGENTS.md)".to_owned()
            } else {
                format!("Main Codex instructions · {extracted}")
            }
        } else {
            text.strip_prefix("---\n")
                .and_then(|s| s.split_once("\n---"))
                .and_then(|(front, _)| serde_yaml_ng::from_str::<Value>(front).ok())
                .and_then(|meta| meta["description"].as_str().map(str::to_owned))
                .unwrap_or_else(|| super::extract_description(&text))
        };
        copy["description"] = json!(description);
        let mut markdown_files = Vec::new();
        let mut ignored_files = Vec::new();
        for file in &files {
            let Some(path) = file["path"].as_str() else {
                continue;
            };
            let lower = path.to_ascii_lowercase();
            if lower.ends_with(".md") || lower.ends_with(".markdown") {
                let decoded = file["data"]
                    .as_str()
                    .and_then(|d| STANDARD.decode(d).ok())
                    .and_then(|b| String::from_utf8(b).ok())
                    .unwrap_or_default()
                    .replace("\r\n", "\n");
                let display_path = if name == "AGENTS.md" && path == "SKILL.md" {
                    "AGENTS.md"
                } else {
                    path
                };
                markdown_files.push(json!({"path": display_path, "text": decoded}));
            } else {
                ignored_files.push(Value::String(path.to_owned()));
            }
        }
        if markdown_files.is_empty() {
            let primary = if name == "AGENTS.md" {
                "AGENTS.md"
            } else {
                "SKILL.md"
            };
            markdown_files.push(json!({"path": primary, "text": text}));
        } else {
            markdown_files.sort_by_key(|f| {
                let p = f["path"].as_str().unwrap_or("");
                (!matches!(p, "SKILL.md" | "AGENTS.md"), p.to_owned())
            });
        }
        copy["markdown_files"] = Value::Array(markdown_files);
        copy["ignored_files"] = Value::Array(ignored_files);
    }
}

fn hosts(home: &Path) -> Result<Vec<String>> {
    let mut hosts = BTreeSet::new();
    let state_dir = std::env::var_os("HEY_BOSS_FLEET_STATE")
        .map(PathBuf::from)
        .unwrap_or_else(|| home.join(".local/share/hey-boss"));
    if let Ok(text) = fs::read_to_string(state_dir.join("companion-hosts")) {
        hosts.extend(text.lines().map(str::to_owned));
    }
    let config = std::env::var_os("HEY_BOSS_FLEET_CONFIG")
        .map(PathBuf::from)
        .map(Ok)
        .unwrap_or_else(|| {
            crate::machine_config::path(&crate::fleet::config_directory(home, &state_dir))
        })
        .map_err(|e| Error::invalid(e.to_string()))?;
    if config.exists() {
        let value =
            crate::machine_config::read(&config).map_err(|e| Error::invalid(e.to_string()))?;
        for entry in value["ssh_hosts"].as_array().into_iter().flatten() {
            if let Some(host) = entry.as_str().or_else(|| entry["host"].as_str()) {
                hosts.insert(host.to_owned());
            }
        }
    }
    let desired = std::env::var_os("HEY_BOSS_FLEET_DESIRED")
        .map(PathBuf::from)
        .unwrap_or_else(|| crate::fleet::config_directory(home, &state_dir).join("fleet.yaml"));
    if desired.exists() {
        let value: Value = serde_yaml_ng::from_slice(&fs::read(desired)?)
            .map_err(|e| Error::invalid(format!("Cannot read fleet machines: {e}")))?;
        hosts.extend(
            value["machines"]
                .as_object()
                .into_iter()
                .flatten()
                .map(|(h, _)| h.clone()),
        );
    }
    hosts.remove("local");
    if hosts.len() > 64 || hosts.iter().any(|h| !crate::health::remote::valid_host(h)) {
        return Err(Error::invalid("Invalid machine inventory"));
    }
    Ok(std::iter::once("local".into()).chain(hosts).collect())
}
fn quote(text: &str) -> String {
    format!("'{}'", text.replace('\'', "'\\''"))
}
fn control_socket(home: &Path, host: &str) -> PathBuf {
    use std::hash::{Hash, Hasher};
    let mut hash = std::collections::hash_map::DefaultHasher::new();
    host.hash(&mut hash);
    home.join(".local/share/hey-boss")
        .join(format!("ssh-{:016x}.sock", hash.finish()))
}
pub(super) fn transport(home: &Path, host: &str, input: &Value) -> Result<Value> {
    if host == "local" && input["action"] == "set_enabled" {
        return apply_enabled(home, input);
    }
    if host == "local"
        && matches!(
            input["action"].as_str(),
            Some("rename" | "apply_copy" | "apply_copies")
        )
    {
        return super::manager_rename::apply(home, input);
    }
    let temp = crate::admin::Temporary::new()?;
    fs::write(temp.0.join("input"), serde_json::to_vec(input)?)?;
    let mut command = if host == "local" {
        let mut c = Command::new("python3");
        c.args(["-c", TRANSPORT]).env("HOME", home);
        c
    } else {
        let mut c = Command::new("ssh");
        c.env("SFT_NO_BROWSER", "1")
            .env("SSH_ASKPASS_REQUIRE", "never");
        if std::env::var_os("HEY_BOSS_FLEET_STATE").is_none()
            && std::env::var_os("HEY_BOSS_FLEET_CONFIG").is_none()
            && let control = control_socket(home, host)
            && control.exists()
        {
            c.args(["-F", "/dev/null", "-o", "ControlMaster=no", "-o"])
                .arg(format!("ControlPath={}", control.display()));
        }
        c.args([
            "-o",
            "BatchMode=yes",
            "-o",
            "ConnectTimeout=6",
            "-o",
            "ServerAliveInterval=5",
            "-o",
            "ServerAliveCountMax=2",
            "--",
            host,
        ]);
        let action = match input["action"].as_str() {
            Some("apply_copy" | "apply_copies") => Some("apply-copy"),
            Some("set_enabled") => Some("apply-enabled"),
            Some("rename") => Some("apply-rename"),
            _ => None,
        };
        if let Some(action) = action {
            // Interactive startup hooks can prompt and consume the JSON on stdin.
            c.arg(format!(
                r#"export PATH="$HOME/.local/bin:$HOME/.cargo/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:$PATH"; exec hey-boss skill {action}"#
            ));
        } else {
            c.arg(format!("python3 -c {}", quote(TRANSPORT)));
        }
        c
    };
    let mut child = command
        .process_group(0)
        .stdin(fs::File::open(temp.0.join("input"))?)
        .stdout(fs::File::create(temp.0.join("output"))?)
        .stderr(fs::File::create(temp.0.join("error"))?)
        .spawn()?;
    let started = Instant::now();
    let status = loop {
        if let Some(status) = child.try_wait()? {
            break status;
        }
        if started.elapsed() > Duration::from_secs(35)
            || fs::metadata(temp.0.join("output"))?.len() > 96 * 1024 * 1024
        {
            unsafe {
                libc::kill(-(child.id() as i32), libc::SIGKILL);
            }
            let _ = child.wait();
            return Err(Error::invalid(
                "Machine timed out or inventory exceeded 96 MiB; scan again when available",
            ));
        }
        std::thread::sleep(Duration::from_millis(50));
    };
    if !status.success() {
        let mut message = String::new();
        fs::File::open(temp.0.join("error"))?
            .take(4000)
            .read_to_string(&mut message)?;
        return Err(Error::invalid(if message.trim().is_empty() {
            "Skill transfer failed"
        } else {
            message.trim()
        }));
    }
    let mut bytes = Vec::new();
    fs::File::open(temp.0.join("output"))?
        .take(96 * 1024 * 1024 + 1)
        .read_to_end(&mut bytes)?;
    if bytes.len() > 96 * 1024 * 1024 {
        return Err(Error::invalid("Inventory too large"));
    }
    Ok(serde_json::from_slice(&bytes)?)
}
fn public_report(state: &State, mut selected: BTreeSet<String>) -> Value {
    selected.retain(|name| !state.disabled.contains(name));
    let machines: Vec<Value> = state
        .machines
        .iter()
        .map(|machine| {
            let mut result: serde_json::Map<String, Value> = machine
                .as_object()
                .unwrap()
                .iter()
                .filter(|(key, _)| key.as_str() != "copies")
                .map(|(key, value)| (key.clone(), value.clone()))
                .collect();
            result.insert(
                "copies".into(),
                Value::Array(
                    machine["copies"]
                        .as_array()
                        .into_iter()
                        .flatten()
                        .map(|copy| {
                            Value::Object(
                                copy.as_object()
                                    .unwrap()
                                    .iter()
                                    .filter(|(key, _)| key.as_str() != "files")
                                    .map(|(key, value)| (key.clone(), value.clone()))
                                    .collect(),
                            )
                        })
                        .collect(),
                ),
            );
            Value::Object(result)
        })
        .collect();
    json!({"ok":true,"revision":state.revision,"busy":state.busy,"message":state.message,"machines":machines,"selected":selected,"choices":state.choices,"max_words":state.max_words,"disabled":state.disabled,"last_move_directory":state.last_move_directory,"last_import_directory":state.last_import_directory})
}
pub fn report() -> Result<Value> {
    let home = home()?;
    let mut current = state().lock().unwrap();
    if !current.busy
        && let Ok(bytes) = fs::read(state_path(&home))
    {
        let saved: State = serde_json::from_slice(&bytes)?;
        if saved.revision > current.revision {
            *current = saved;
        }
    }
    let max_words = current.max_words;
    for machine in &mut current.machines {
        annotate(machine, max_words);
    }
    Ok(public_report(&current, super::selected_skills(&home)))
}

fn wait_until_idle() -> Result<Value> {
    loop {
        let rep = report()?;
        if rep["busy"] != true {
            return Ok(rep);
        }
        std::thread::sleep(Duration::from_millis(100));
    }
}

pub fn scan_blocking() -> Result<Value> {
    let _ = act(Action {
        source: None,
        action: "scan".into(),
        revision: 0,
        selected: vec![],
        choices: BTreeMap::new(),
        max_words: DEFAULT_WORDS,
        skill: String::new(),
        file_path: String::new(),
        directory: String::new(),
        content: String::new(),
        base_digest: String::new(),
        distribute: false,
    })?;
    wait_until_idle()
}

pub fn delete_blocking(skill: &str) -> Result<Value> {
    let _ = act(Action {
        source: None,
        action: "delete".into(),
        revision: 0,
        selected: vec![],
        choices: BTreeMap::new(),
        max_words: DEFAULT_WORDS,
        skill: skill.to_owned(),
        file_path: String::new(),
        directory: String::new(),
        content: String::new(),
        base_digest: String::new(),
        distribute: false,
    })?;
    wait_until_idle()
}

pub fn distribute_blocking(skills: &[String], from: Option<&str>) -> Result<Value> {
    let mut rep = report()?;
    if rep["machines"].as_array().is_none_or(Vec::is_empty) {
        rep = scan_blocking()?;
    }
    let rev = rep["revision"].as_u64().unwrap_or(0);
    let mut selected_set: BTreeSet<String> = rep["selected"]
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(|v| v.as_str().map(str::to_owned))
        .collect();
    for s in skills {
        selected_set.insert(s.clone());
    }
    let target_skills: Vec<String> = if skills.is_empty() {
        selected_set.iter().cloned().collect()
    } else {
        skills.to_vec()
    };
    let mut choices: BTreeMap<String, String> = rep["choices"]
        .as_object()
        .into_iter()
        .flatten()
        .filter_map(|(k, v)| v.as_str().map(|s| (k.clone(), s.to_owned())))
        .collect();
    for name in &target_skills {
        let mut copies = Vec::new();
        for m in rep["machines"].as_array().into_iter().flatten() {
            let host = m["host"].as_str().unwrap_or("");
            let hostname = m["hostname"].as_str().unwrap_or(host);
            for c in m["copies"].as_array().into_iter().flatten() {
                if c["name"].as_str() == Some(name.as_str())
                    && c["scope"].as_str() == Some("global")
                {
                    copies.push((host.to_owned(), hostname.to_owned(), c.clone()));
                }
            }
        }
        if let Some(sel) = from {
            let sel_short = sel.trim_end_matches(".local");
            let matched = copies.iter().find(|(host, hostname, c)| {
                host == sel
                    || hostname == sel
                    || host.trim_end_matches(".local") == sel_short
                    || hostname.trim_end_matches(".local") == sel_short
                    || c["digest"].as_str().is_some_and(|d| d.starts_with(sel))
            });
            if let Some((_, _, c)) = matched
                && let Some(d) = c["digest"].as_str()
            {
                choices.insert(name.clone(), d.to_owned());
            } else {
                return Err(Error::invalid(format!(
                    "No copy of {name} found matching '{sel}'"
                )));
            }
        } else if !choices.contains_key(name)
            || !copies
                .iter()
                .any(|(_, _, c)| c["digest"].as_str() == choices.get(name).map(String::as_str))
        {
            let unique: BTreeSet<&str> = copies
                .iter()
                .filter_map(|(_, _, c)| c["digest"].as_str())
                .collect();
            if unique.len() == 1 {
                if let Some(d) = unique.into_iter().next() {
                    choices.insert(name.clone(), d.to_owned());
                }
            } else if let Some((_, _, local_copy)) = copies.iter().find(|(h, _, _)| h == "local")
                && let Some(d) = local_copy["digest"].as_str()
            {
                choices.insert(name.clone(), d.to_owned());
            }
        }
    }
    let single_skill = if skills.len() == 1 {
        skills[0].clone()
    } else {
        String::new()
    };
    let _ = act(Action {
        source: None,
        action: "distribute".into(),
        revision: rev,
        selected: selected_set.into_iter().collect(),
        choices,
        max_words: rep["max_words"].as_u64().unwrap_or(DEFAULT_WORDS as u64) as usize,
        skill: single_skill,
        file_path: String::new(),
        directory: String::new(),
        content: String::new(),
        base_digest: String::new(),
        distribute: true,
    })?;
    wait_until_idle()
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Action {
    #[serde(skip)]
    source: Option<Value>,
    action: String,
    #[serde(default)]
    revision: u64,
    #[serde(default)]
    selected: Vec<String>,
    #[serde(default)]
    choices: BTreeMap<String, String>,
    #[serde(default = "default_words")]
    max_words: usize,
    #[serde(default)]
    skill: String,
    #[serde(default)]
    file_path: String,
    #[serde(default)]
    directory: String,
    #[serde(default)]
    content: String,
    #[serde(default)]
    base_digest: String,
    #[serde(default)]
    distribute: bool,
}
fn chosen_sources(
    state: &State,
    selected: &[String],
    choices: &BTreeMap<String, String>,
) -> Result<Vec<Value>> {
    let mut sources = Vec::new();
    for name in selected {
        if !is_valid_skill_name(name) {
            return Err(Error::invalid("Invalid skill name"));
        }
        let candidates: Vec<&Value> = state
            .machines
            .iter()
            .flat_map(|m| m["copies"].as_array().into_iter().flatten())
            .filter(|c| c["name"] == *name && c["scope"] == "global")
            .collect();
        let unique: BTreeSet<&str> = candidates
            .iter()
            .filter_map(|c| c["digest"].as_str())
            .collect();
        let choice = choices.get(name).map(String::as_str).or_else(|| {
            if unique.len() == 1 {
                unique.first().copied()
            } else {
                None
            }
        });
        let source = candidates.iter().find(|c| c["digest"].as_str() == choice);
        match source {
            Some(source) => sources.push((*source).clone()),
            None if name == "hey-boss" && candidates.is_empty() => {}
            _ => {
                return Err(Error::conflict(format!(
                    "Choose a source version for {name} before distributing"
                )));
            }
        }
    }
    Ok(sources)
}
pub(super) struct LibraryStage(pub(super) PathBuf);
impl LibraryStage {
    pub(super) fn new(parent: &Path) -> Result<Self> {
        use std::os::unix::fs::DirBuilderExt;
        let path = parent.join(format!(
            ".pending-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap_or_default()
                .as_nanos()
        ));
        fs::DirBuilder::new().mode(0o700).create(&path)?;
        Ok(Self(path))
    }
}
impl Drop for LibraryStage {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}
fn save_library(home: &Path, sources: &[Value]) -> Result<()> {
    for source in sources {
        let parent = home.join(".hey-boss/skills");
        fs::create_dir_all(&parent)?;
        let target = parent.join(source["name"].as_str().unwrap());
        let stage = LibraryStage::new(&parent)?;
        let bundle = stage.0.join("bundle");
        fs::create_dir(&bundle)?;
        for file in source["files"].as_array().unwrap() {
            let relative = Path::new(file["path"].as_str().unwrap());
            if relative
                .components()
                .any(|c| !matches!(c, std::path::Component::Normal(_)))
            {
                return Err(Error::invalid("Invalid skill file path"));
            }
            let path = bundle.join(relative);
            let bytes = STANDARD
                .decode(file["data"].as_str().unwrap())
                .map_err(|_| Error::invalid("Invalid bundle"))?;
            atomic_write(&path, &bytes)?;
            fs::set_permissions(
                &path,
                fs::Permissions::from_mode(if file["executable"] == true {
                    0o755
                } else {
                    0o644
                }),
            )?;
        }
        // The library owns this directory. Agent copies are backed up by the installer.
        let previous = stage.0.join("previous");
        if target.exists() {
            fs::rename(&target, &previous)?;
        }
        if let Err(error) = fs::rename(bundle, &target) {
            if previous.exists() {
                let _ = fs::rename(previous, target);
            }
            return Err(error.into());
        }
    }
    Ok(())
}

fn find_source_copy(state: &State, skill: &str, preferred_digest: &str) -> Option<Value> {
    let candidates: Vec<&Value> = state
        .machines
        .iter()
        .flat_map(|m| m["copies"].as_array().into_iter().flatten())
        .filter(|c| c["name"] == skill && c["scope"] == "global")
        .collect();
    if !preferred_digest.is_empty()
        && let Some(c) = candidates
            .iter()
            .find(|c| c["digest"].as_str() == Some(preferred_digest))
    {
        return Some((*c).clone());
    }
    if let Some(choice) = state.choices.get(skill)
        && let Some(c) = candidates
            .iter()
            .find(|c| c["digest"].as_str() == Some(choice.as_str()))
    {
        return Some((*c).clone());
    }
    candidates.first().map(|c| (*c).clone())
}

fn materialize_local_skill(
    home: &Path,
    state: &State,
    skill: &str,
    preferred_digest: &str,
) -> Result<(PathBuf, PathBuf)> {
    if !is_valid_skill_name(skill) {
        return Err(Error::invalid("Invalid skill name"));
    }
    if let Some(source) = find_source_copy(state, skill, preferred_digest)
        && source["files"].is_array()
    {
        let _ = save_library(home, &[source]);
    }
    if skill == "AGENTS.md" {
        let codex_file = home.join(".codex/AGENTS.md");
        if !codex_file.exists() {
            let lib_file = home.join(".hey-boss/skills/AGENTS.md/SKILL.md");
            if lib_file.exists() {
                let _ = atomic_write(&codex_file, &fs::read(&lib_file)?);
            }
        }
        return Ok((home.join(".codex"), codex_file));
    }
    for root in [
        ".codex/skills",
        ".hey-boss/skills",
        ".claude/skills",
        ".agents/skills",
    ] {
        let dir = home.join(root).join(skill);
        if dir.is_dir() {
            return Ok((dir.clone(), dir.join("SKILL.md")));
        }
    }
    let fallback = home.join(".hey-boss/skills").join(skill);
    Ok((fallback.clone(), fallback.join("SKILL.md")))
}

fn update_local_machine(state: &mut State, mut scan_value: Value) {
    let previous = state.machines.iter().position(|m| m["host"] == "local");
    if let Some(index) = previous {
        let project_copies: Vec<Value> = state.machines[index]["copies"]
            .as_array()
            .into_iter()
            .flatten()
            .filter(|c| c["scope"] == "project")
            .cloned()
            .collect();
        if let Some(arr) = scan_value["copies"].as_array_mut() {
            arr.extend(project_copies);
        }
    }
    scan_value["host"] = json!("local");
    scan_value["state"] = json!("online");
    scan_value["scanned_at"] = json!(
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap_or_default()
            .as_secs()
    );
    scan_value["error"] = Value::Null;
    annotate(&mut scan_value, state.max_words);
    if let Some(index) = previous {
        state.machines[index] = scan_value;
    } else {
        state.machines.insert(0, scan_value);
    }
}

pub fn act(action: Action) -> Result<Value> {
    let home = home()?;
    fs::create_dir_all(home.join(".hey-boss"))?;
    let lock = fs::OpenOptions::new()
        .create(true)
        .truncate(false)
        .write(true)
        .open(home.join(".hey-boss/skill-manager.lock"))?;
    use std::os::fd::AsRawFd;
    if unsafe { libc::flock(lock.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) } != 0 {
        return Err(Error::conflict(
            "Another skill manager is scanning or distributing. Retry shortly.",
        ));
    }
    let mut state = state().lock().unwrap();
    if state.busy {
        return Err(Error::conflict(
            "A skill scan or distribution is already running",
        ));
    }
    if ![
        "scan",
        "distribute",
        "delete",
        "disable",
        "enable",
        "save_file",
        "open_dir",
        "open_editor",
        "move",
        "import",
    ]
    .contains(&action.action.as_str())
    {
        return Err(Error::invalid("Unknown skill action"));
    }
    if let Ok(bytes) = fs::read(state_path(&home)) {
        let saved: State = serde_json::from_slice(&bytes)?;
        if saved.revision > state.revision {
            *state = saved;
        }
    }

    if state.disabled.contains(&action.skill)
        && !matches!(action.action.as_str(), "enable" | "disable" | "scan")
    {
        return Err(Error::conflict("This skill is disabled. Enable it first."));
    }

    if matches!(action.action.as_str(), "move" | "import") {
        if action.revision != state.revision {
            return Err(Error::conflict(
                "Inventory changed. Refresh before moving or importing.",
            ));
        }
        let (name, target) = directories::apply(&home, &state, &action)?;
        if action.action == "move" {
            state.last_move_directory = action.directory.trim().into();
        } else {
            state.last_import_directory = action.directory.trim().into();
        }
        state.message = format!(
            "{} {name} to {}.",
            if action.action == "move" {
                "Moved"
            } else {
                "Imported"
            },
            target.display()
        );
        match transport(&home, "local", &json!({"action":"scan"})) {
            Ok(scan) => update_local_machine(&mut state, scan),
            Err(error) => state
                .message
                .push_str(&format!(" Refresh the inventory: {error}")),
        }
        // Project inventory is preserved by the global scan; remove a moved project copy explicitly.
        if action.action == "move" {
            for machine in state.machines.iter_mut().filter(|m| m["host"] == "local") {
                if let Some(copies) = machine["copies"].as_array_mut() {
                    copies.retain(|c| c["path"] != action.file_path);
                }
            }
        }
        state.revision += 1;
        persist(&home, &state)?;
        let mut report = public_report(&state, super::selected_skills(&home));
        report["imported_skill"] = if action.action == "import" {
            json!(name)
        } else {
            Value::Null
        };
        return Ok(report);
    }

    if matches!(action.action.as_str(), "disable" | "enable") {
        if !is_valid_skill_name(&action.skill)
            || matches!(action.skill.as_str(), "hey-boss" | "AGENTS.md")
            || action.skill.len() > 128
        {
            return Err(Error::invalid("Cannot disable this skill"));
        }
        let hosts = hosts(&home)?;
        let enabled = action.action == "enable";
        state.disabled.insert(action.skill.clone());
        state.choices.remove(&action.skill);
        state.revision += 1;
        state.busy = true;
        state.message = format!(
            "{} {} across your machines…",
            if enabled { "Enabling" } else { "Disabling" },
            action.skill
        );
        if let Err(error) = persist(&home, &state) {
            state.busy = false;
            return Err(error);
        }
        let initial = public_report(&state, super::selected_skills(&home));
        std::thread::spawn(move || {
            let _lock = lock;
            let outcome =
                std::panic::catch_unwind(|| run_enabled(&home, &hosts, &action.skill, enabled));
            let mut current = self::state().lock().unwrap();
            if matches!(outcome, Ok(true)) && enabled {
                current.disabled.remove(&action.skill);
            }
            current.busy = false;
            current.revision += 1;
            current.message = if matches!(outcome, Ok(true)) {
                format!(
                    "{} {} on all machines.",
                    if enabled { "Enabled" } else { "Disabled" },
                    action.skill
                )
            } else {
                format!(
                    "{} needs attention on some machines. Retry {} when they are available.",
                    action.skill,
                    if enabled { "Enable" } else { "Disable" }
                )
            };
            let _ = persist(&home, &current);
        });
        return Ok(initial);
    }

    if action.action == "open_dir" || action.action == "open_editor" {
        let native = if action.action == "open_editor" {
            Some(native::prepare(&home, &state, &action)?)
        } else {
            None
        };
        let (dir, default_file) = if let Some((_, file)) = &native {
            (file.parent().unwrap().to_path_buf(), file.clone())
        } else {
            materialize_local_skill(&home, &state, &action.skill, &action.base_digest)?
        };
        let target_file = if native.is_some()
            || action.file_path.is_empty()
            || (action.skill == "AGENTS.md" && action.file_path == "AGENTS.md")
        {
            default_file
        } else {
            let rel = Path::new(&action.file_path);
            if rel
                .components()
                .any(|c| !matches!(c, std::path::Component::Normal(_)))
            {
                return Err(Error::invalid("Invalid file path"));
            }
            dir.join(rel)
        };
        if action.action == "open_dir" {
            if cfg!(target_os = "macos") {
                if action.skill == "AGENTS.md" && target_file.exists() {
                    let _ = Command::new("open").arg("-R").arg(&target_file).spawn();
                } else {
                    let _ = Command::new("open").arg(&dir).spawn();
                }
            }
            state.message = format!("Opened {} in file manager.", dir.display());
        } else {
            crate::notices::execute(&crate::notices::Action::OpenArtifact {
                project: "global".into(),
                id: None,
                host: None,
                title: Some(format!(
                    "{} · {}",
                    action.skill,
                    target_file
                        .file_name()
                        .and_then(|n| n.to_str())
                        .unwrap_or("SKILL.md")
                )),
                body: None,
                issue: None,
                file: Some(target_file.to_string_lossy().into_owned()),
                skill_session: native.map(|(id, _)| id),
            })?;
            state.message = format!(
                "Opened {} in the native editor. Saves sync everywhere; previous versions are kept.",
                action.skill
            );
        }
        let mut report = public_report(&state, super::selected_skills(&home));
        report["opened_dir"] = json!(dir.to_string_lossy());
        report["opened_file"] = json!(target_file.to_string_lossy());
        return Ok(report);
    }

    if action.action == "save_file" {
        if !is_valid_skill_name(&action.skill) {
            return Err(Error::invalid("Invalid skill name"));
        }
        let name =
            super::manager_rename::edited_name(&action.skill, &action.file_path, &action.content)?;
        let base = action
            .source
            .clone()
            .or_else(|| find_source_copy(&state, &action.skill, &action.base_digest))
            .ok_or_else(|| {
                Error::conflict("Skill version is unavailable. Scan again before saving.")
            })?;
        if !action.base_digest.is_empty() && base["digest"] != action.base_digest {
            return Err(Error::conflict(
                "Skill version changed. Scan again before saving.",
            ));
        }
        let renaming = name != action.skill;
        let saved = if renaming {
            if state
                .machines
                .iter()
                .flat_map(|m| m["copies"].as_array().into_iter().flatten())
                .any(|c| c["scope"] == "global" && c["name"] == name)
            {
                return Err(Error::conflict(format!(
                    "Cannot rename to {name}: a skill with that name already exists. Choose another name."
                )));
            }
            let source = super::manager_rename::renamed_source(&base, &name, &action.content)?;
            let expected = state
                .machines
                .iter()
                .find(|m| m["host"] == "local")
                .map(|m| m["copies"].clone())
                .unwrap_or(json!([]));
            let rename_hosts = hosts(&home)?;
            let scan = transport(
                &home,
                "local",
                &json!({"action":"rename","source":source,"previous_names":[action.skill],"expected":expected,"overwrite":action.distribute}),
            )?;
            // Remember each remote's old name, including across local-only saves and restarts.
            for host in rename_hosts.into_iter().filter(|h| h != "local") {
                let pending = state.pending_renames.entry(host).or_default();
                let mut previous = pending.remove(&action.skill).unwrap_or_default();
                previous.push(action.skill.clone());
                pending.insert(name.clone(), previous);
            }
            state.choices.remove(&action.skill);
            json!({"scan":scan,"source":source})
        } else {
            let relative = if action.file_path.is_empty()
                || (action.skill == "AGENTS.md" && action.file_path == "AGENTS.md")
            {
                "SKILL.md"
            } else {
                &action.file_path
            };
            let path = Path::new(relative);
            if !matches!(
                path.extension().and_then(|p| p.to_str()),
                Some("md" | "markdown")
            ) {
                return Err(Error::invalid("Only Markdown files can be edited"));
            }
            let mut source = base.clone();
            let mut files = source["files"]
                .as_array()
                .cloned()
                .ok_or_else(|| Error::invalid("Missing skill files"))?;
            files.retain(|f| f["path"] != relative);
            files.push(
                json!({"path":relative,"data":STANDARD.encode(&action.content),"executable":false}),
            );
            files.sort_by(|a, b| a["path"].as_str().cmp(&b["path"].as_str()));
            source["files"] = json!(files);
            source["digest"] = json!(super::manager_rename::digest(&source["files"])?);
            if relative == "SKILL.md" {
                source["text"] = json!(action.content);
            }
            let expected = state
                .machines
                .iter()
                .find(|m| m["host"] == "local")
                .map(|m| m["copies"].clone())
                .unwrap_or(json!([]));
            let scan = transport(
                &home,
                "local",
                &json!({"action":"apply_copy","source":source,"expected":expected,"overwrite":action.distribute}),
            )?;
            json!({"scan":scan,"source":source})
        };
        let source = saved["source"].clone();
        let new_digest = source["digest"].as_str().unwrap_or("").to_owned();
        update_local_machine(&mut state, saved["scan"].clone());
        state.choices.insert(name.clone(), new_digest);
        let mut selected_set = super::selected_skills(&home);
        if renaming {
            selected_set.remove(&action.skill);
        }
        selected_set.insert(name.clone());
        let selected_vec: Vec<String> = selected_set.iter().cloned().collect();
        super::set_selected_skills(&home, &selected_vec)?;
        state.revision += 1;
        let display_file = if action.file_path.is_empty() {
            "SKILL.md"
        } else {
            &action.file_path
        };
        if !action.distribute {
            state.message = if renaming {
                format!(
                    "Renamed {} to {name} and saved {display_file}. Original copies are backed up.",
                    action.skill
                )
            } else {
                format!("Saved {display_file} in {name}.")
            };
            persist(&home, &state)?;
            let mut report = public_report(&state, selected_set);
            report["saved_skill"] = json!(name);
            return Ok(report);
        }
        let hosts = hosts(&home)?;
        state.busy = true;
        state.message = format!("Saved {display_file} and distributing {name}…");
        let snapshot = state.clone();
        persist(&home, &state)?;
        let mut initial = public_report(&state, selected_set);
        initial["saved_skill"] = json!(name);
        std::thread::spawn(move || {
            let _lock = lock;
            let outcome = std::panic::catch_unwind(|| {
                run(&home, &hosts, &snapshot, &[source], true, true);
            });
            let mut current = self::state().lock().unwrap();
            current.busy = false;
            current.revision += 1;
            if outcome.is_err() {
                current.message =
                    "Skill operation interrupted. Scan again to verify machine state.".into();
            }
            let _ = persist(&home, &current);
        });
        return Ok(initial);
    }

    if action.action == "delete" {
        if !is_valid_skill_name(&action.skill) || action.skill == "hey-boss" {
            return Err(Error::invalid("Cannot delete this core skill"));
        }
        let deleted_skill = action.skill.clone();
        let mut selected_set = super::selected_skills(&home);
        selected_set.remove(&deleted_skill);
        let selected_vec: Vec<String> = selected_set.iter().cloned().collect();
        super::set_selected_skills(&home, &selected_vec)?;
        state.choices.remove(&deleted_skill);
        let _ = fs::remove_dir_all(home.join(".hey-boss/skills").join(&deleted_skill));
        if let Ok(local_scan) = transport(
            &home,
            "local",
            &json!({"action": "delete", "skills": [&deleted_skill]}),
        ) {
            update_local_machine(&mut state, local_scan);
        }
        for machine in &mut state.machines {
            if let Some(copies) = machine["copies"].as_array_mut() {
                copies.retain(|c| c["name"].as_str() != Some(deleted_skill.as_str()));
            }
        }
        let remote_hosts: Vec<String> =
            hosts(&home)?.into_iter().filter(|h| h != "local").collect();
        state.revision += 1;
        if remote_hosts.is_empty() {
            state.message = format!("Deleted {deleted_skill} and backed up local copies.");
            persist(&home, &state)?;
            return Ok(public_report(&state, selected_set));
        }
        state.busy = true;
        state.message = format!("Deleting {deleted_skill} across your machines…");
        persist(&home, &state)?;
        let initial = public_report(&state, selected_set);
        std::thread::spawn(move || {
            let _lock = lock;
            let outcome = std::panic::catch_unwind(|| {
                run_delete(&home, &remote_hosts, &deleted_skill);
            });
            let mut current = self::state().lock().unwrap();
            current.busy = false;
            current.revision += 1;
            if outcome.is_err() {
                current.message =
                    "Skill deletion interrupted on some machines. Scan again to verify.".into();
            } else {
                current.message = format!("Deleted {deleted_skill} across all reachable machines.");
            }
            let _ = persist(&home, &current);
        });
        return Ok(initial);
    }

    let hosts = hosts(&home)?;
    let sources = if action.action == "distribute" {
        if action.revision != state.revision {
            return Err(Error::conflict(
                "Inventory changed. Refresh before distributing; your selection is preserved.",
            ));
        }
        if !(50..=2000).contains(&action.max_words) {
            return Err(Error::invalid("Word budget must be between 50 and 2000"));
        }
        let target_skills = if !action.skill.is_empty() {
            vec![action.skill.clone()]
        } else {
            action.selected.clone()
        };
        if target_skills
            .iter()
            .any(|name| state.disabled.contains(name))
        {
            return Err(Error::conflict(
                "Enable disabled skills before distributing them.",
            ));
        }
        let sources = chosen_sources(&state, &target_skills, &action.choices)?;
        if !action.skill.is_empty() {
            let mut merged = super::selected_skills(&home);
            merged.extend(action.selected.iter().cloned());
            merged.insert(action.skill.clone());
            let merged_vec: Vec<String> = merged.into_iter().collect();
            super::set_selected_skills(&home, &merged_vec)?;
            for s in &sources {
                state.choices.insert(
                    s["name"].as_str().unwrap().to_owned(),
                    s["digest"].as_str().unwrap().to_owned(),
                );
            }
        } else {
            super::set_selected_skills(&home, &action.selected)?;
            state.choices = sources
                .iter()
                .map(|s| {
                    (
                        s["name"].as_str().unwrap().to_owned(),
                        s["digest"].as_str().unwrap().to_owned(),
                    )
                })
                .collect();
        }
        state.max_words = action.max_words;
        sources
    } else {
        vec![]
    };
    state.revision += 1;
    state.busy = true;
    state.message = if action.action == "scan" {
        "Discovering skills across your machines…".into()
    } else if !action.skill.is_empty() {
        format!("Unifying {} across your machines…", action.skill)
    } else {
        "Distributing selected versions…".into()
    };
    let snapshot = state.clone();
    if let Err(error) = persist(&home, &state) {
        state.busy = false;
        return Err(error);
    }
    let initial = public_report(&state, super::selected_skills(&home));
    std::thread::spawn(move || {
        let _lock = lock;
        let outcome = std::panic::catch_unwind(|| {
            run(
                &home,
                &hosts,
                &snapshot,
                &sources,
                action.action == "distribute",
                false,
            )
        });
        let mut current = self::state().lock().unwrap();
        current.busy = false;
        current.revision += 1;
        if outcome.is_err() {
            current.message =
                "Skill operation interrupted. Scan again to verify machine state.".into();
        }
        if let Err(error) = persist(&home, &current) {
            current.message = format!("Could not save inventory: {error}");
        }
    });
    Ok(initial)
}

pub fn apply_enabled(home: &Path, input: &Value) -> Result<Value> {
    let name = input["skill"]
        .as_str()
        .ok_or_else(|| Error::invalid("Missing skill name"))?;
    let enabled = input["enabled"]
        .as_bool()
        .ok_or_else(|| Error::invalid("Missing enabled state"))?;
    super::disabled::apply(home, name, enabled)?;
    transport(home, "local", &json!({"action":"scan"}))
}

fn run_enabled(home: &Path, hosts: &[String], skill: &str, enabled: bool) -> bool {
    let mut success = true;
    for batch in hosts.chunks(4) {
        std::thread::scope(|scope| {
            let handles: Vec<_> = batch
                .iter()
                .map(|host| {
                    scope.spawn(move || {
                        (
                            host,
                            transport(
                                home,
                                host,
                                &json!({"action":"set_enabled","skill":skill,"enabled":enabled}),
                            ),
                        )
                    })
                })
                .collect();
            for handle in handles {
                let (host, result) = handle.join().unwrap();
                let mut current = state().lock().unwrap();
                let index = current.machines.iter().position(|m| m["host"] == *host);
                let mut machine = match result {
                    Ok(mut value) => {
                        if let Some(index) = index {
                            let projects: Vec<_> = current.machines[index]["copies"]
                                .as_array()
                                .into_iter()
                                .flatten()
                                .filter(|c| c["scope"] == "project")
                                .cloned()
                                .collect();
                            value["copies"].as_array_mut().unwrap().extend(projects);
                        }
                        value["state"] = json!("online");
                        value["error"] = Value::Null;
                        value["scanned_at"] = json!(
                            std::time::SystemTime::now()
                                .duration_since(std::time::UNIX_EPOCH)
                                .unwrap_or_default()
                                .as_secs()
                        );
                        value
                    }
                    Err(error) => {
                        success = false;
                        let mut value = index
                            .map(|i| current.machines[i].clone())
                            .unwrap_or(json!({"copies":[]}));
                        value["state"] = json!("attention");
                        value["error"] = json!(error.to_string());
                        value
                    }
                };
                machine["host"] = json!(host);
                annotate(&mut machine, current.max_words);
                if let Some(index) = index {
                    current.machines[index] = machine;
                } else {
                    current.machines.push(machine);
                }
                let _ = persist(home, &current);
            }
        });
    }
    success
}

fn run_delete(home: &Path, hosts: &[String], skill: &str) {
    for batch in hosts.chunks(4) {
        std::thread::scope(|scope| {
            let handles: Vec<_> = batch
                .iter()
                .map(|host| {
                    scope.spawn(move || {
                        let input = json!({"action": "delete", "skills": [skill]});
                        (host.clone(), transport(home, host, &input))
                    })
                })
                .collect();
            for handle in handles {
                let (host, result) = handle.join().unwrap();
                let mut current = state().lock().unwrap();
                let previous = current.machines.iter().position(|m| m["host"] == host);
                if let Ok(mut value) = result {
                    if let Some(index) = previous {
                        let project_copies: Vec<Value> = current.machines[index]["copies"]
                            .as_array()
                            .into_iter()
                            .flatten()
                            .filter(|c| c["scope"] == "project" && c["name"] != skill)
                            .cloned()
                            .collect();
                        value["copies"]
                            .as_array_mut()
                            .unwrap()
                            .extend(project_copies);
                    }
                    value["host"] = json!(host);
                    value["state"] = json!("online");
                    value["scanned_at"] = json!(
                        std::time::SystemTime::now()
                            .duration_since(std::time::UNIX_EPOCH)
                            .unwrap_or_default()
                            .as_secs()
                    );
                    value["error"] = Value::Null;
                    annotate(&mut value, current.max_words);
                    if let Some(i) = previous {
                        current.machines[i] = value;
                    } else {
                        current.machines.push(value);
                    }
                }
            }
        });
    }
}

fn install(home: &Path, host: &str, input: &Value) -> Result<Value> {
    let mut request = input.clone();
    request["action"] = json!("apply_copies");
    match transport(home, host, &request) {
        Err(error) if error.to_string().contains("changed since scanning") => {
            // Refresh the conflicting copies for review, but never retry a write
            // against content the user has not seen yet.
            let mut refreshed =
                transport(home, host, &json!({"action":"scan"})).map_err(|_| error)?;
            refreshed["error"] = json!(
                "Files changed since the last scan. Inventory refreshed. Review the versions below, then choose the version to keep again."
            );
            Ok(refreshed)
        }
        result => result,
    }
}

fn run(
    home: &Path,
    hosts: &[String],
    snapshot: &State,
    sources: &[Value],
    distribute: bool,
    overwrite: bool,
) {
    for batch in hosts.chunks(4) {
        std::thread::scope(|scope| {
            let handles: Vec<_> = batch.iter().map(|host| scope.spawn(move || {
                let previous = snapshot.machines.iter().find(|m| m["host"] == *host);
                let expected = previous.map(|m| m["copies"].clone()).unwrap_or(json!([]));
                // Never overwrite an unseen machine. First scan its copies for review.
                let input = if distribute {
                    if previous.is_none() && !overwrite { return (host.clone(), Err(Error::conflict("New machine: scan before distributing"))); }
                    let mut sources = sources.to_vec();
                    if let Some(pending) = snapshot.pending_renames.get(host) {
                        for source in &mut sources {
                            if let Some(previous) = source["name"].as_str().and_then(|name| pending.get(name)) {
                                source["previous_names"] = json!(previous);
                            }
                        }
                    }
                    json!({"action":"install","sources":sources,"expected":expected,"overwrite":overwrite})
                } else { json!({"action":"scan", "project": if host == "local" { std::env::current_dir().ok() } else { None }}) };
                (host.clone(), if distribute { install(home, host, &input) } else { transport(home, host, &input) })
            })).collect();
            for handle in handles {
                let (host, result) = handle.join().unwrap();
                let mut current = state().lock().unwrap();
                let previous = current.machines.iter().position(|m| m["host"] == host);
                let mut machine = match result {
                    Ok(mut value) => {
                        if distribute
                            && !value["error"].is_string()
                            && let Some(pending) = current.pending_renames.get_mut(&host)
                        {
                            for source in sources {
                                if let Some(name) = source["name"].as_str() {
                                    pending.remove(name);
                                }
                            }
                        }
                        if distribute && let Some(index) = previous {
                            let project_copies: Vec<Value> = current.machines[index]["copies"]
                                .as_array()
                                .into_iter()
                                .flatten()
                                .filter(|c| c["scope"] == "project")
                                .cloned()
                                .collect();
                            value["copies"]
                                .as_array_mut()
                                .unwrap()
                                .extend(project_copies);
                        }
                        value["state"] = json!(if value["error"].is_string() {
                            "conflict"
                        } else if distribute {
                            "synced"
                        } else {
                            "online"
                        });
                        value["scanned_at"] = json!(
                            std::time::SystemTime::now()
                                .duration_since(std::time::UNIX_EPOCH)
                                .unwrap_or_default()
                                .as_secs()
                        );
                        if !value["error"].is_string() {
                            value["error"] = Value::Null;
                        }
                        value
                    }
                    Err(error) => {
                        let mut value = previous
                            .map(|i| current.machines[i].clone())
                            .unwrap_or(json!({"copies":[],"errors":[]}));
                        value["state"] = json!("attention");
                        value["error"] = json!(error.to_string());
                        value
                    }
                };
                machine["host"] = json!(host);
                annotate(&mut machine, current.max_words);
                if let Some(i) = previous {
                    current.machines[i] = machine;
                } else {
                    current.machines.push(machine);
                }
            }
        });
    }
    let mut current = state().lock().unwrap();
    let failures = current
        .machines
        .iter()
        .filter(|m| {
            m["error"].is_string()
                || m["state"] == "attention"
                || m["errors"].as_array().is_some_and(|a| !a.is_empty())
        })
        .count();
    current.message = if failures > 0 {
        format!(
            "{} finished · {failures} machine(s) need attention. Review results and retry.",
            if distribute { "Distribution" } else { "Scan" }
        )
    } else if distribute {
        "Selected skills distributed. Codex and Claude may need a new session to reload them."
            .into()
    } else {
        "Inventory refreshed. Choose the skills and versions you want everywhere.".into()
    };
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn changed_destination_is_refreshed_for_review_and_can_be_retried() {
        let temp = crate::admin::Temporary::new().unwrap();
        let path = temp.0.join(".codex/AGENTS.md");
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        fs::write(&path, "# Original\n").unwrap();
        let before = transport(&temp.0, "local", &json!({"action":"scan"})).unwrap();
        let source = before["copies"]
            .as_array()
            .unwrap()
            .iter()
            .find(|copy| copy["name"] == "AGENTS.md" && copy["agent"] == "codex")
            .unwrap()
            .clone();
        fs::write(&path, "# Changed elsewhere\n").unwrap();
        let refreshed = install(
            &temp.0,
            "local",
            &json!({
                "action":"install", "sources":[source.clone()], "expected":before["copies"]
            }),
        )
        .unwrap();
        assert!(refreshed["error"].as_str().unwrap().contains("Review"));
        assert_eq!(fs::read_to_string(&path).unwrap(), "# Changed elsewhere\n");
        assert!(
            refreshed["copies"]
                .as_array()
                .unwrap()
                .iter()
                .any(|copy| copy["agent"] == "codex" && copy["digest"] != source["digest"])
        );
        let applied = install(
            &temp.0,
            "local",
            &json!({
                "action":"install", "sources":[source], "expected":refreshed["copies"]
            }),
        )
        .unwrap();
        assert!(applied["error"].is_null());
        assert_eq!(fs::read_to_string(&path).unwrap(), "# Original\n");
    }

    #[test]
    fn distribution_updates_saved_library_copies_too() {
        let temp = crate::admin::Temporary::new().unwrap();
        for root in [".codex", ".agents", ".claude", ".hey-boss"] {
            let path = temp.0.join(root).join("skills/example/SKILL.md");
            atomic_write(
                &path,
                b"---\nname: example\ndescription: Fixture\n---\nOld version\n",
            )
            .unwrap();
        }
        let before = transport(&temp.0, "local", &json!({"action":"scan"})).unwrap();
        let source = super::super::manager_rename::renamed_source(
            &before["copies"][0],
            "example",
            "---\nname: example\ndescription: Fixture\n---\nUpdated version\n",
        )
        .unwrap();
        let result = install(
            &temp.0,
            "local",
            &json!({"action":"install","sources":[source.clone()],"expected":before["copies"]}),
        )
        .unwrap();
        assert!(result["error"].is_null());
        let copies = result["copies"].as_array().unwrap();
        assert_eq!(copies.len(), 4);
        assert!(
            copies.iter().all(|c| c["digest"] == source["digest"]),
            "Saved library must match installed agent copies"
        );
        let backups = fs::read_dir(temp.0.join(".hey-boss/skill-backups")).unwrap();
        assert!(
            backups.filter_map(|e| e.ok()).any(|e| {
                fs::read_to_string(e.path().join(".hey-boss/skills/example/SKILL.md"))
                    .is_ok_and(|text| text.contains("Old version"))
            }),
            "Overwritten saved-library copies remain recoverable"
        );
        let library = temp.0.join(".hey-boss/skills/example/SKILL.md");
        fs::write(&library, "Edited elsewhere").unwrap();
        let conflict = install(
            &temp.0,
            "local",
            &json!({"action":"install","sources":[source],"expected":result["copies"]}),
        )
        .unwrap();
        assert!(conflict["error"].as_str().unwrap().contains("Review"));
        assert_eq!(fs::read_to_string(library).unwrap(), "Edited elsewhere");
    }

    #[test]
    fn lint_finds_portability_issues_and_broken_links() {
        let text = "---\nname: example\ndescription: Work\nallowed-tools: Bash\n---\nUse functions.exec in /Users/alex/repo. Read [guide](references/missing.md).";
        let warnings = lint("example", text, &[], 400);
        for kind in [
            "agent_specific",
            "agent_tool",
            "machine_path",
            "broken_reference",
        ] {
            assert!(warnings.iter().any(|w| w["kind"] == kind), "{kind}");
        }
        assert!(
            lint(
                "example",
                "---\nname: example\ndescription: Work\n---\nUse git status.",
                &[],
                400
            )
            .is_empty()
        );
        assert!(lint("AGENTS.md", "# Grand instructions\nAlways test.", &[], 400).is_empty());
    }
    #[test]
    fn lint_honors_word_budget_and_resolves_bundled_references() {
        let text = "---\nname: short\ndescription: A concise workflow\n---\nRead [details](references/nested/details.md#usage).";
        let files = vec![json!({"path":"references/nested/details.md"})];
        assert!(lint("short", text, &files, 400).is_empty());
        assert!(
            lint("short", text, &files, 5)
                .iter()
                .any(|w| w["kind"] == "too_long")
        );
        assert!(
            lint("short", "---\nname: [broken\n---\n", &[], 400)
                .iter()
                .any(|w| w["kind"] == "metadata")
        );
    }

    #[test]
    fn conflicting_versions_require_an_explicit_choice_including_remote_only_skills() {
        let state = State {
            machines: vec![
                json!({"host":"a","copies":[{"name":"stacked-prs","scope":"global","digest":"one"}]}),
                json!({"host":"b","copies":[{"name":"stacked-prs","scope":"global","digest":"two"},{"name":"remote-only","scope":"global","digest":"three"}]}),
            ],
            ..State::default()
        };
        assert!(chosen_sources(&state, &["stacked-prs".into()], &BTreeMap::new()).is_err());
        let chosen = chosen_sources(
            &state,
            &["stacked-prs".into(), "remote-only".into()],
            &BTreeMap::from([("stacked-prs".into(), "two".into())]),
        )
        .unwrap();
        assert_eq!(chosen[0]["digest"], "two");
        assert_eq!(chosen[1]["digest"], "three");
        assert!(
            chosen_sources(
                &state,
                &["stacked-prs".into()],
                &BTreeMap::from([("stacked-prs".into(), "stale".into())])
            )
            .is_err()
        );
    }
}
