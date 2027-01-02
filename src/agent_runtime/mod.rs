//! Owned agent sessions, independent of issue pickup and task routing.
//! Codex uses app-server JSON-RPC, Claude uses the SDK control stream, and Pi
//! uses RPC mode. All controls apply only to the child started by this client.
mod models;
pub use models::{ModelCatalog, ModelChoice, ModelSelection};
mod protocol;
use crate::agent_process::Process;
pub(crate) use protocol::automatic_approval;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::{
    collections::{BTreeMap, BTreeSet, VecDeque},
    ffi::OsString,
    io,
    path::{Path, PathBuf},
    process::Command,
    time::{Duration, Instant},
};

#[derive(Debug, Default, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, clap::ValueEnum)]
#[serde(rename_all = "lowercase")]
pub enum Provider {
    #[default]
    Codex,
    Claude,
    Pi,
}
impl Provider {
    pub fn name(self) -> &'static str {
        match self {
            Self::Codex => "codex",
            Self::Claude => "claude",
            Self::Pi => "pi",
        }
    }
    pub fn capabilities(self) -> Capabilities {
        Capabilities {
            native_goal: self == Self::Codex,
            structured_output: self != Self::Pi,
            tool_approvals: false,
            steering: match self {
                Self::Codex => SteeringDelivery::Direct,
                Self::Claude => SteeringDelivery::NextTurn,
                Self::Pi => SteeringDelivery::BeforeNextModelCall,
            },
        }
    }
    pub fn binary(self) -> io::Result<PathBuf> {
        let key = format!("HEY_BOSS_{}", self.name().to_uppercase());
        if let Some(path) = std::env::var_os(&key) {
            let path = PathBuf::from(path);
            if !path.is_absolute() || !executable(&path) {
                return Err(io::Error::other(format!(
                    "{key} must point to an executable absolute {} path",
                    self.name()
                )));
            }
            return Ok(path);
        }
        if let Some(binary) = find_executable(
            std::env::split_paths(&std::env::var_os("PATH").unwrap_or_default())
                .map(|p| p.join(self.name())),
        )? {
            return Ok(binary);
        }
        let mut candidates = Vec::new();
        if let Some(home) = std::env::var_os("HOME") {
            let home = PathBuf::from(home);
            if let Some(binary) = find_executable([
                home.join(".local/bin").join(self.name()),
                home.join(".cargo/bin").join(self.name()),
            ])? {
                return Ok(binary);
            }
            if let Ok(versions) = std::fs::read_dir(home.join(".nvm/versions/node")) {
                let mut versions: Vec<_> = versions.flatten().map(|p| p.path()).collect();
                versions.sort_by_key(|p| std::fs::metadata(p).and_then(|m| m.modified()).ok());
                candidates.extend(
                    versions
                        .into_iter()
                        .rev()
                        .map(|p| p.join("bin").join(self.name())),
                );
            }
        }
        candidates.extend([
            PathBuf::from("/opt/homebrew/bin").join(self.name()),
            PathBuf::from("/usr/local/bin").join(self.name()),
        ]);
        if self == Self::Codex {
            candidates.push("/Applications/Codex.app/Contents/Resources/codex".into());
        }
        find_executable(candidates)?.ok_or_else(|| {
            io::Error::other(format!(
                "{} CLI was not found. Install it or set {key} to its absolute path.",
                self.name()
            ))
        })
    }
}
pub(crate) fn find_executable(
    paths: impl IntoIterator<Item = PathBuf>,
) -> io::Result<Option<PathBuf>> {
    paths
        .into_iter()
        .find(|path| executable(path))
        .map(std::path::absolute)
        .transpose()
}
fn executable(path: &Path) -> bool {
    use std::os::unix::fs::PermissionsExt;
    std::fs::metadata(path).is_ok_and(|m| m.is_file() && m.permissions().mode() & 0o111 != 0)
}
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum SteeringDelivery {
    Direct,
    BeforeNextModelCall,
    NextTurn,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Capabilities {
    pub native_goal: bool,
    pub structured_output: bool,
    pub tool_approvals: bool,
    pub steering: SteeringDelivery,
}
/// Persist the whole reference. Pi resumes an exact JSONL file, not the most
/// recent session; provider identity prevents accidental cross-agent resumes.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SessionRef {
    pub provider: Provider,
    pub id: String,
    pub path: Option<PathBuf>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model: Option<ModelSelection>,
}
pub struct Launch {
    /// Project Codex execution policy; other providers retain their own settings.
    pub codex_execution: crate::issues::worker::ExecutionSettings,
    /// Exact logical model; None preserves the saved pin or the harness default.
    pub model: Option<ModelSelection>,
    pub provider: Provider,
    pub binary: Option<PathBuf>,
    pub cwd: PathBuf,
    pub resume: Option<SessionRef>,
    pub env: BTreeMap<OsString, OsString>,
    /// Claude requires its schema before the process starts. Codex uses this
    /// as the default per-turn schema. Pi rejects a native output schema.
    pub output_schema: Option<Value>,
}
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub enum TurnStatus {
    Completed,
    Interrupted,
    Failed,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub enum Event {
    Session(SessionRef),
    TurnStarted {
        id: String,
    },
    TextDelta {
        text: String,
    },
    Message {
        role: String,
        text: String,
    },
    ToolStarted {
        id: String,
        name: String,
        input: Value,
    },
    ToolCompleted {
        id: String,
        output: Value,
        failed: bool,
    },
    /// Observed provider child identity, never an independently owned resume reference.
    Subagent {
        id: String,
        parent_id: Option<String>,
        title: Option<String>,
        status: Option<String>,
        output: Option<String>,
        run_id: Option<String>,
    },
    Approval {
        id: String,
        kind: String,
        payload: Value,
    },
    Input {
        id: String,
        payload: Value,
    },
    RequestCancelled {
        id: String,
    },
    TurnCompleted {
        id: String,
        /// Client-owned queued successor, independent of how far inspection
        /// has already advanced the live session before this event is consumed.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        next_turn: Option<String>,
        status: TurnStatus,
        output: String,
        structured_output: Option<Value>,
        usage: Value,
    },
    Goal(Value),
    Other(Value),
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct State {
    pub provider: Provider,
    pub session: Option<SessionRef>,
    pub turn: Option<String>,
    pub pending_requests: Vec<String>,
    pub capabilities: Capabilities,
    pub stopped: bool,
    pub outcome_uncertain: bool,
    /// Pi may request extension input before acknowledging prompt preflight.
    #[serde(default)]
    pub awaiting_prompt_ack: bool,
}

enum PiCommand {
    Idle,
    RunningAgent,
}

pub struct AgentSession {
    provider: Provider,
    codex_execution: crate::issues::worker::ExecutionSettings,
    model: Option<ModelSelection>,
    resolved_model: Option<ModelSelection>,
    model_catalog: Value,
    model_verified: bool,
    process: Process,
    session: Option<SessionRef>,
    expected_session: Option<SessionRef>,
    turn: Option<String>,
    sequence: u64,
    pending: VecDeque<Value>,
    events: VecDeque<Event>,
    requests: BTreeMap<String, Value>,
    output: String,
    status: TurnStatus,
    interrupted: bool,
    stopped: bool,
    uncertain: bool,
    output_schema: Option<Value>,
    queued_turns: VecDeque<(String, String)>,
    prompt_ack: Option<(String, Instant)>,
    tasks: BTreeMap<String, Option<String>>,
    refreshing_pi: bool,
    pi_streaming: bool,
    pi_command: Option<PiCommand>,
    discovery: Option<models::Discovery>,
}
impl AgentSession {
    pub fn launch(launch: Launch) -> io::Result<Self> {
        Self::launch_with_codex_config(launch, None)
    }
    pub fn launch_with_codex_config(launch: Launch, config: Option<Value>) -> io::Result<Self> {
        let mut client = Self::connect(launch)?;
        client.start_session(config)?;
        Ok(client)
    }
    /// Persist process custody before initialization or any user instructions.
    pub(crate) fn launch_recorded(
        launch: Launch,
        record: impl FnOnce(u32) -> io::Result<()>,
    ) -> io::Result<Self> {
        let mut client = Self::connect_recorded(launch, Some(Box::new(record)), None)?;
        client.start_session(None)?;
        Ok(client)
    }
    fn connect(launch: Launch) -> io::Result<Self> {
        Self::connect_recorded(launch, None, None)
    }
    fn connect_recorded(
        mut launch: Launch,
        record: Option<Box<dyn FnOnce(u32) -> io::Result<()> + '_>>,
        discovery: Option<models::Discovery>,
    ) -> io::Result<Self> {
        if let Some(discovery) = &discovery {
            discovery.check()?;
        }
        models::resolve(&mut launch)?;
        // Owned sessions always use the automatic reviewer, including resumed sessions.
        launch.codex_execution.permissions = "auto".into();
        if launch.provider == Provider::Codex {
            // The resolved selection includes explicit job overrides and resume pins.
            launch.codex_execution.model = launch
                .model
                .as_ref()
                .map(|m| m.id.clone())
                .unwrap_or_default();
            launch
                .codex_execution
                .validate()
                .map_err(io::Error::other)?;
        }
        if launch.output_schema.is_some() && !launch.provider.capabilities().structured_output {
            return Err(io::Error::other("Provider has no native output schema"));
        }
        if let Some(saved) = &launch.resume {
            if saved.provider != launch.provider || !valid_id(&saved.id) {
                return Err(io::Error::other(
                    "Invalid or cross-provider session reference",
                ));
            }
            if launch.provider == Provider::Pi {
                let file = saved
                    .path
                    .as_ref()
                    .filter(|p| p.is_absolute() && p.is_file())
                    .ok_or_else(|| {
                        io::Error::other("Pi resume requires the exact saved session file")
                    })?;
                let reader = std::io::BufReader::new(std::fs::File::open(file)?);
                use std::io::{BufRead, Read};
                let mut line = Vec::new();
                reader.take(65537).read_until(b'\n', &mut line)?;
                let header: Value = serde_json::from_slice(&line)?;
                if header["type"] != "session" || header["id"].as_str() != Some(&saved.id) {
                    return Err(io::Error::other(
                        "Pi session file does not match the saved session ID",
                    ));
                }
            }
        }
        let binary = match launch.binary {
            Some(path) if path.is_absolute() && executable(&path) => path,
            Some(_) => {
                return Err(io::Error::other(
                    "Agent binary must be an executable absolute path",
                ));
            }
            None => launch.provider.binary()?,
        };
        let mut command = protocol::command(
            launch.provider,
            &binary,
            launch.resume.as_ref(),
            &launch.codex_execution,
        );
        if launch.provider == Provider::Claude
            && let Some(model) = &launch.model
        {
            command.arg("--model").arg(&model.id);
        }
        if launch.provider == Provider::Claude
            && let Some(schema) = &launch.output_schema
        {
            command
                .arg("--json-schema")
                .arg(serde_json::to_string(schema)?);
        }
        let mut paths = vec![
            std::env::current_exe()?.parent().unwrap().to_owned(),
            binary.parent().unwrap().to_owned(),
        ];
        paths.extend(std::env::split_paths(
            &launch
                .env
                .get(std::ffi::OsStr::new("PATH"))
                .cloned()
                .or_else(|| std::env::var_os("PATH"))
                .unwrap_or_default(),
        ));
        for key in [
            "HEY_BOSS_AGENT_ID",
            "HEY_BOSS_TASK",
            "HEY_BOSS_WORKER_RUN",
            "HEY_BOSS_JOB_RUN",
            "CODEX_THREAD_ID",
            "CODEX_SESSION_ID",
            "CLAUDE_SESSION_ID",
            "PI_SESSION_ID",
            "PI_MODEL",
            "PI_PROVIDER",
            "PI_REASONING_LEVEL",
            "PI_SESSION_FILE",
            "PI_CODING_AGENT",
            "CLAUDECODE",
        ] {
            command.env_remove(key);
        }
        // Discard inherited caller identity, then honor explicit owned-session
        // context supplied by the embedding application.
        command.current_dir(launch.cwd).envs(launch.env).env(
            "PATH",
            std::env::join_paths(paths).map_err(io::Error::other)?,
        );
        let process = match record {
            Some(record) => Process::spawn_recorded(&mut command, record)?,
            None => Process::spawn(&mut command)?,
        };
        let mut client = Self {
            provider: launch.provider,
            codex_execution: launch.codex_execution,
            model: launch.model,
            resolved_model: None,
            model_catalog: Value::Null,
            model_verified: false,
            process,
            session: None,
            expected_session: launch.resume,
            turn: None,
            sequence: 0,
            pending: VecDeque::new(),
            events: VecDeque::new(),
            requests: BTreeMap::new(),
            output: String::new(),
            status: TurnStatus::Completed,
            interrupted: false,
            stopped: false,
            uncertain: false,
            output_schema: launch.output_schema,
            queued_turns: VecDeque::new(),
            prompt_ack: None,
            tasks: BTreeMap::new(),
            refreshing_pi: false,
            pi_streaming: false,
            pi_command: None,
            discovery,
        };
        match client.provider {
            Provider::Codex => {
                client.rpc("initialize", json!({"clientInfo":{"name":"hey_boss","version":env!("CARGO_PKG_VERSION")},"capabilities":{"experimentalApi":true}}))?;
                client.send(&json!({"method":"initialized","params":{}}))?;
            }
            Provider::Claude => {
                let result = client.rpc("initialize", json!({"hooks":null}))?;
                client.model_catalog = result["models"].clone();
            }
            Provider::Pi => {}
        }
        Ok(client)
    }
    pub fn pid(&self) -> u32 {
        self.process.pid()
    }
    pub fn capabilities(&self) -> Capabilities {
        self.provider.capabilities()
    }
    pub fn inspect(&mut self) -> io::Result<State> {
        // Consume already-arrived notifications before checking a turn guard.
        self.normalize_pending()?;
        while !self.stopped {
            match self.process.receive(Duration::ZERO) {
                Ok(Some(value)) => {
                    self.normalize(value)?;
                    // A normalizer may perform an RPC that buffers earlier
                    // notifications. Preserve their order before reading more.
                    self.normalize_pending()?;
                }
                Ok(None) => break,
                Err(error) => {
                    self.uncertain = true;
                    return Err(error);
                }
            }
        }
        self.normalize_pending()?;
        self.check_prompt_ack()?;
        if !self.stopped && self.provider == Provider::Pi {
            self.refresh_pi()?;
            self.normalize_pending()?;
        }
        Ok(self.state())
    }
    /// Last observed state, including a saved session after a disconnect.
    pub fn state(&self) -> State {
        State {
            provider: self.provider,
            session: self.session.clone(),
            turn: self.turn.clone(),
            pending_requests: self.requests.keys().cloned().collect(),
            capabilities: self.capabilities(),
            stopped: self.stopped,
            outcome_uncertain: self.uncertain,
            awaiting_prompt_ack: self.prompt_ack.is_some(),
        }
    }
    /// Return the owned turn guard. Pi can request preflight input before its
    /// acknowledgment: drain Input events while state.awaiting_prompt_ack is
    /// true. A late rejection completes the turn as Failed, never successful.
    pub fn prompt(&mut self, text: &str, schema: Option<&Value>) -> io::Result<String> {
        self.ready()?;
        validate_text(text)?;
        self.inspect()?;
        if self.turn.is_some() {
            return Err(io::Error::other(
                "Agent already has an active turn; use steer",
            ));
        }
        if schema.is_some() && !self.capabilities().structured_output {
            return Err(io::Error::other(
                "This provider has no native structured output; include the format in the prompt",
            ));
        }
        if schema.is_some()
            && self.provider == Provider::Claude
            && schema != self.output_schema.as_ref()
        {
            return Err(io::Error::other(
                "Claude output schema is set at launch, not per turn",
            ));
        }
        let schema = schema.cloned().or_else(|| self.output_schema.clone());
        self.output.clear();
        self.status = TurnStatus::Completed;
        self.interrupted = false;
        self.sequence += 1;
        let mut turn = format!("hey-boss-turn-{}", self.sequence);
        match self.provider {
            Provider::Codex => {
                let session = self.session.as_ref().unwrap();
                let mut params =
                    json!({"threadId":session.id,"input":[{"type":"text","text":text}]});
                if let Some(model) = &self.model {
                    params["model"] = json!(model.id);
                }
                if let Some(schema) = schema {
                    params["outputSchema"] = schema;
                }
                let result = self.rpc("turn/start", self.codex_execution.turn(params))?;
                turn = required(&result["turn"], "id").inspect_err(|_| self.uncertain = true)?;
            }
            Provider::Claude => {
                self.send(&json!({"type":"user","session_id":self.session.as_ref().map(|s|s.id.as_str()).unwrap_or(""),"message":{"role":"user","content":text},"parent_tool_use_id":null}))?;
            }
            Provider::Pi => {
                // A registered extension can handle a command without starting
                // the model. Templates and unknown slash names are ordinary prompts.
                let mut command = None;
                if let Some(slash) = text.strip_prefix('/') {
                    let name = slash.split(' ').next().unwrap_or_default();
                    let catalog = self.rpc("get_commands", json!({}))?;
                    if catalog["commands"].as_array().is_some_and(|commands| {
                        commands
                            .iter()
                            .any(|c| c["source"] == "extension" && c["name"] == name)
                    }) {
                        command = Some(PiCommand::Idle);
                    }
                }
                self.rpc("prompt", json!({"message":text}))?;
                self.pi_command = command;
            }
        }
        self.turn = Some(turn.clone());
        self.events
            .push_back(Event::TurnStarted { id: turn.clone() });
        if self.pi_command.is_some() && self.prompt_ack.is_none() {
            self.normalize_pending()?;
            self.pi_command_acknowledged()?;
        }
        Ok(turn)
    }
    fn pi_command_acknowledged(&mut self) -> io::Result<()> {
        if matches!(self.pi_command.take(), Some(PiCommand::Idle)) {
            self.finish(
                self.status.clone(),
                self.output.clone(),
                serde_json::from_str(&self.output).ok(),
                Value::Null,
            )?;
        }
        Ok(())
    }
    pub fn steer(&mut self, expected_turn: &str, text: &str) -> io::Result<SteeringDelivery> {
        self.ready()?;
        validate_text(text)?;
        self.inspect()?;
        if self.turn.as_deref() != Some(expected_turn) {
            return Err(io::Error::other(
                "Active turn changed; refresh controls before sending",
            ));
        }
        if self.prompt_ack.is_some() {
            return Err(io::Error::other(
                "Prompt is waiting for provider acknowledgment",
            ));
        }
        if self.provider == Provider::Pi && !self.pi_streaming {
            return Err(io::Error::other(
                "Pi is no longer executing this turn; wait for its terminal event",
            ));
        }
        match self.provider {
            Provider::Codex => {
                let result = self.rpc("turn/steer", json!({"threadId":self.session.as_ref().unwrap().id,"expectedTurnId":expected_turn,"input":[{"type":"text","text":text}]}))?;
                if result["turnId"].as_str() != Some(expected_turn) {
                    self.uncertain = true;
                    return Err(io::Error::other("Unexpected steering acknowledgement"));
                }
            }
            Provider::Claude => {
                if self.queued_turns.len() >= 64 {
                    return Err(io::Error::other("Agent steering queue exceeded limit"));
                }
                // SDK streaming input can be folded into the current tool loop
                // without a second result. Own the queue so NextTurn has a
                // deterministic guard and exactly one completion per prompt.
                self.sequence += 1;
                self.queued_turns
                    .push_back((format!("hey-boss-turn-{}", self.sequence), text.into()));
            }
            Provider::Pi => {
                self.rpc("steer", json!({"message":text}))?;
            }
        }
        Ok(self.capabilities().steering)
    }
    pub fn interrupt(&mut self) -> io::Result<()> {
        self.ready()?;
        self.inspect()?;
        if self.turn.is_none() {
            return Ok(());
        }
        if self.provider == Provider::Pi
            && !self.pi_streaming
            && self.prompt_ack.is_none()
            && self.requests.is_empty()
        {
            // The engine may become idle before its settled event is emitted.
            // Do not rewrite that completed turn as interrupted or queue work.
            return Ok(());
        }
        self.interrupted = true;
        let result = self.interrupt_active();
        if result.is_err() && !self.uncertain {
            // An explicit rejection did not interrupt the provider. Preserve
            // its eventual completion rather than rewriting it as canceled.
            self.interrupted = false;
        }
        result
    }
    fn interrupt_active(&mut self) -> io::Result<()> {
        match self.provider {
            Provider::Codex => {
                self.rpc(
                    "turn/interrupt",
                    json!({"threadId":self.session.as_ref().unwrap().id,"turnId":self.turn}),
                )?;
                self.terminate_codex_tools()
                    .inspect_err(|_| self.uncertain = true)?;
            }
            Provider::Claude => {
                if self.queued_turns.is_empty() {
                    self.rpc("interrupt", json!({}))?;
                } else {
                    // Claude has no clear_queue operation. Stop this owned
                    // process to guarantee queued turns cannot restart work.
                    self.stop()?;
                }
            }
            Provider::Pi => {
                if self.prompt_ack.is_some() || !self.requests.is_empty() {
                    // Extension dialogs without an abort signal can hold
                    // preflight/tool hooks indefinitely. Stop the owned group
                    // rather than answering input or claiming native abort.
                    return self.stop();
                }
                // Pi abort otherwise continues queued steering/follow-up prompts.
                self.rpc("clear_queue", json!({}))?;
                self.rpc("abort", json!({}))?;
            }
        }
        Ok(())
    }
    fn codex_terminals(&mut self) -> io::Result<BTreeSet<String>> {
        let mut processes = BTreeSet::new();
        let mut cursors = BTreeSet::new();
        let mut cursor = Value::Null;
        loop {
            let result = self.rpc(
                "thread/backgroundTerminals/list",
                json!({"threadId":self.session.as_ref().unwrap().id,"limit":100,"cursor":cursor}),
            )?;
            let terminals = result["data"]
                .as_array()
                .ok_or_else(|| io::Error::other("Codex omitted its native tool list"))?;
            for terminal in terminals {
                processes.insert(required(terminal, "processId")?);
            }
            if result["nextCursor"].is_null() {
                return Ok(processes);
            }
            let next = required(&result, "nextCursor")?;
            if cursors.len() >= 128 || !cursors.insert(next.clone()) {
                return Err(io::Error::other(
                    "Codex returned invalid native tool pagination",
                ));
            }
            cursor = json!(next);
        }
    }
    fn terminate_codex_tools(&mut self) -> io::Result<()> {
        // Turn interruption alone can leave unified-exec shells running. These
        // handles belong to our saved thread, not guessed operating-system PIDs.
        for process in self.codex_terminals()? {
            let result = self.rpc(
                "thread/backgroundTerminals/terminate",
                json!({"threadId":self.session.as_ref().unwrap().id,"processId":process}),
            )?;
            match result["terminated"].as_bool() {
                Some(true) => {}
                Some(false) if !self.codex_terminals()?.contains(&process) => {}
                _ => {
                    return Err(io::Error::other(
                        "Codex did not confirm native tool termination",
                    ));
                }
            }
        }
        Ok(())
    }
    pub fn respond_input(&mut self, id: &str, answer: Option<&str>) -> io::Result<()> {
        self.ready()?;
        self.inspect()?;
        let value = self
            .requests
            .get(id)
            .ok_or_else(|| io::Error::other("No owned pending input with that ID"))?;
        let reply = protocol::input_response(self.provider, value, answer)?;
        self.send(&reply)?;
        self.requests.remove(id);
        if let Some((_, deadline)) = &mut self.prompt_ack {
            *deadline = Instant::now() + Duration::from_secs(45);
        }
        Ok(())
    }
    pub fn goal(&mut self) -> io::Result<Value> {
        self.ready()?;
        self.native_goal()?;
        let result = self.rpc(
            "thread/goal/get",
            json!({"threadId":self.session.as_ref().unwrap().id}),
        )?;
        Ok(result["goal"].clone())
    }
    pub fn set_goal(&mut self, objective: Option<&str>, status: &str) -> io::Result<Value> {
        self.ready()?;
        self.native_goal()?;
        if !matches!(status, "active" | "paused" | "blocked" | "complete") {
            return Err(io::Error::other("Invalid goal status"));
        }
        if let Some(text) = objective {
            validate_text(text)?;
        }
        let mut params = json!({"threadId":self.session.as_ref().unwrap().id,"status":status});
        if let Some(text) = objective {
            params["objective"] = json!(text);
        }
        let result = self.rpc("thread/goal/set", params)?;
        if result["goal"]["status"] != status {
            self.uncertain = true;
            return Err(io::Error::other("Goal change was not acknowledged"));
        }
        Ok(result["goal"].clone())
    }
    fn native_goal(&self) -> io::Result<()> {
        if self.capabilities().native_goal {
            Ok(())
        } else {
            Err(io::Error::other("Provider does not have native goals"))
        }
    }
    /// The response arrives through Event::Other without blocking turn input.
    pub fn suggest_next_message(&mut self, expected_turn: &str, request_id: &str) -> io::Result<()> {
        self.ready()?;
        if self.provider != Provider::Codex || self.turn.is_some() {
            return Err(io::Error::other("Suggestions require an idle Codex thread"));
        }
        self.send(&json!({"jsonrpc":"2.0","id":request_id,"method":"thread/sample","params":{
            "threadId":self.session.as_ref().unwrap().id,"expectedTurnId":expected_turn,
            "prompt":include_str!("../../assets/conversation-suggestion.md"),"effort":"low","turnTrigger":"automation"
        }}))
    }
    pub fn cancel_suggestion(&mut self, request_id: &str) -> io::Result<()> {
        self.send(&json!({"jsonrpc":"2.0","id":format!("cancel-{request_id}"),"method":"thread/sample/cancel","params":{"requestId":request_id}}))
    }
    pub fn receive(&mut self, timeout: Duration) -> io::Result<Option<Event>> {
        self.normalize_pending()?;
        self.check_prompt_ack()?;
        if let Some(event) = self.events.pop_front() {
            return Ok(Some(event));
        }
        if self.stopped {
            return Ok(None);
        }
        match self.process.receive(timeout) {
            Ok(Some(value)) => self.normalize(value)?,
            Ok(None) => {}
            Err(error) => {
                self.uncertain = true;
                return Err(error);
            }
        }
        Ok(self.events.pop_front())
    }
    pub fn stop(&mut self) -> io::Result<()> {
        self.process.stop()?;
        self.stopped = true;
        self.pending.clear();
        self.queued_turns.clear();
        self.prompt_ack = None;
        self.tasks.clear();
        self.finish(
            TurnStatus::Interrupted,
            self.output.clone(),
            None,
            Value::Null,
        )?;
        self.requests.clear();
        Ok(())
    }
    pub(crate) fn preserve_until(&mut self, protected: impl FnMut() -> bool + Send + 'static) {
        self.process.preserve_until(protected);
    }
    fn ready(&self) -> io::Result<()> {
        if self.stopped || self.uncertain {
            Err(io::Error::other(
                "Agent stopped or action outcome uncertain; inspect state before retrying",
            ))
        } else {
            Ok(())
        }
    }
    fn attach(&mut self, id: String, path: Option<PathBuf>) -> io::Result<()> {
        if !valid_id(&id)
            || self
                .expected_session
                .as_ref()
                .is_some_and(|s| s.id != id || (self.provider == Provider::Pi && s.path != path))
            || self.session.as_ref().is_some_and(|s| s.id != id)
        {
            self.uncertain = true;
            return Err(io::Error::other(
                "Agent returned a different or invalid saved session",
            ));
        }
        let reference = SessionRef {
            provider: self.provider,
            model: self.resolved_model.clone().or_else(|| self.model.clone()),
            id,
            path,
        };
        if self.session.as_ref() != Some(&reference) {
            self.events.push_back(Event::Session(reference.clone()));
        }
        self.session = Some(reference);
        Ok(())
    }
    fn refresh_pi(&mut self) -> io::Result<()> {
        self.refreshing_pi = true;
        let result = self.rpc("get_state", json!({}));
        self.refreshing_pi = false;
        let state = result?;
        self.verify_model(&state["model"]["id"], &state["model"]["provider"])?;
        let id = required(&state, "sessionId").inspect_err(|_| self.uncertain = true)?;
        let streaming = state["isStreaming"]
            .as_bool()
            .ok_or_else(|| io::Error::other("Pi omitted its activity state"))
            .inspect_err(|_| self.uncertain = true)?;
        self.attach(id, state["sessionFile"].as_str().map(PathBuf::from))?;
        self.pi_streaming = streaming;
        Ok(())
    }
    fn send(&mut self, value: &Value) -> io::Result<()> {
        let result = if let Some(discovery) = &self.discovery {
            discovery.check()?;
            self.process
                .send_cancellable(value, discovery.deadline, &discovery.cancelled)
        } else {
            self.process.send(value)
        };
        result.inspect_err(|error| {
            if error.kind() != io::ErrorKind::InvalidInput {
                self.uncertain = true;
            }
        })
    }
    fn rpc(&mut self, method: &str, params: Value) -> io::Result<Value> {
        self.sequence += 1;
        let id = format!("hey-boss-{}", self.sequence);
        self.send(&protocol::request(self.provider, &id, method, params))?;
        let deadline = self
            .discovery
            .as_ref()
            .map(|d| d.deadline)
            .unwrap_or_else(|| Instant::now() + Duration::from_secs(45));
        loop {
            if let Some(discovery) = &self.discovery {
                discovery.check()?;
            }
            if Instant::now() >= deadline {
                self.uncertain = true;
                return Err(io::Error::other(format!(
                    "Agent timed out acknowledging {method}; inspect state before retrying"
                )));
            }
            let value = match self.process.receive(Duration::from_millis(100)) {
                Ok(Some(v)) => v,
                Ok(None) => continue,
                Err(error) => {
                    self.uncertain = true;
                    return Err(error);
                }
            };
            if let Some(result) = protocol::response(self.provider, &id, &value) {
                return match result {
                    protocol::Response::Accepted(result) => Ok(result),
                    protocol::Response::Rejected(error) => Err(error),
                    protocol::Response::Invalid(error) => {
                        self.uncertain = true;
                        Err(error)
                    }
                };
            }
            if self.refreshing_pi {
                // State reads can race large output bursts. Normalize in order
                // without buffering a second copy or recursively refreshing.
                self.normalize_pending()?;
                self.normalize(value)?;
                continue;
            }
            let preflight_input = self.provider == Provider::Pi
                && method == "prompt"
                && value["type"] == "extension_ui_request"
                && matches!(
                    value["method"].as_str(),
                    Some("select" | "confirm" | "input" | "editor")
                );
            self.queue(value)?;
            if preflight_input {
                self.prompt_ack = Some((id, Instant::now() + Duration::from_secs(45)));
                return Ok(Value::Null);
            }
        }
    }
    fn queue(&mut self, value: Value) -> io::Result<()> {
        if self.pending.len() >= 128 {
            self.uncertain = true;
            return Err(io::Error::other(
                "Too many agent events before acknowledgement",
            ));
        }
        self.pending.push_back(value);
        Ok(())
    }
    fn normalize_pending(&mut self) -> io::Result<()> {
        while let Some(value) = self.pending.pop_front() {
            self.normalize(value)?;
        }
        Ok(())
    }
    fn check_prompt_ack(&mut self) -> io::Result<()> {
        if self
            .prompt_ack
            .as_ref()
            .is_some_and(|(_, deadline)| Instant::now() >= *deadline)
            && self.requests.is_empty()
        {
            self.uncertain = true;
            return Err(io::Error::other(
                "Agent timed out acknowledging prompt after extension input; inspect state before retrying",
            ));
        }
        Ok(())
    }
}
fn valid_id(id: &str) -> bool {
    !id.is_empty()
        && id.len() <= 128
        && id
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
}
fn validate_text(text: &str) -> io::Result<()> {
    if text.trim().is_empty() || text.len() > 32000 {
        Err(io::Error::other("Instruction must contain 1–32000 bytes"))
    } else {
        Ok(())
    }
}
fn required(value: &Value, key: &str) -> io::Result<String> {
    value[key]
        .as_str()
        .filter(|s| !s.is_empty())
        .map(str::to_owned)
        .ok_or_else(|| io::Error::other(format!("Agent response missing {key}")))
}
