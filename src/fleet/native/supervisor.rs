use super::{
    Result, authority, configuration,
    context::{Context, encode_frame, id, now, read_frame, send},
    control, conversation, pull,
    replica::{self, invalid},
    takeover,
};
use serde_json::{Value, json};
use std::os::fd::AsRawFd;
mod status;
mod utilities;
use std::{
    collections::{BTreeMap, BTreeSet, VecDeque},
    io::{BufRead, BufReader, Read, Write},
    os::unix::{
        fs::PermissionsExt,
        net::{UnixListener, UnixStream},
    },
    process::{Child, Command, Stdio},
    sync::{
        Arc, Mutex,
        mpsc::{self, SyncSender},
    },
    time::{Duration, Instant},
};

struct State {
    machines: BTreeMap<String, Value>,
    local: Vec<Value>,
    local_updated: f64,
    pressure: Value,
    chief_ownership: Vec<crate::chief_ownership::Assignment>,
    events: VecDeque<Value>,
    sequence: u64,
    epoch: String,
    build: String,
    desired_build: Value,
    connections: BTreeMap<String, (u32, SyncSender<Value>)>,
    waiters: BTreeMap<String, (String, SyncSender<Value>)>,
    deploying: bool,
    machines_dirty: bool,
}
pub(super) struct Supervisor {
    pub ctx: Context,
    utilities: Arc<Mutex<BTreeMap<String, utilities::Run>>>,
    state: Mutex<State>,
    // Serialize disk snapshots without serializing in-memory peer progress.
    persistence: Mutex<()>,
    // Configuration and signal ordering must not hold the liveness mutex.
    configuration: Mutex<()>,
}
impl Supervisor {
    pub fn new(ctx: Context) -> Result<Arc<Self>> {
        ctx.rpc(json!({"action":"whoami"}))?;
        let db = ctx.db()?;
        replica::install_capture(&db, "controller", &ctx.node)?;
        let saved = replica::state_get(&db, "machines", json!({}))?;
        let mut machines: BTreeMap<String, Value> = serde_json::from_value(saved)?;
        for m in machines.values_mut() {
            m["state"] = json!("disconnected");
            if m["deployment"] == "updating" {
                m["deployment"] = json!("outdated");
            }
        }
        let chief_ownership = crate::chief_ownership::read(&db)?;
        let local = ctx.workers()?;
        if !ctx.state.join("fleet-main.json").exists() && !configuration::is_yaml(&ctx.desired) {
            ctx.atomic_json(
                &ctx.state.join("fleet-main.json"),
                &json!({"role":"controller","workers":[]}),
            )?;
        }
        let build = Context::running_build().to_owned();
        Ok(Arc::new(Self {
            ctx,
            utilities: Arc::new(Mutex::new(BTreeMap::new())),
            persistence: Mutex::new(()),
            configuration: Mutex::new(()),
            state: Mutex::new(State {
                machines,
                local,
                local_updated: now(),
                pressure: Value::Null,
                chief_ownership,
                events: VecDeque::new(),
                sequence: 0,
                epoch: id()?,
                build,
                desired_build: Value::Null,
                connections: BTreeMap::new(),
                waiters: BTreeMap::new(),
                deploying: false,
                machines_dirty: false,
            }),
        }))
    }
    fn event(&self, host: &str, kind: &str, detail: &str) {
        let mut state = self.state.lock().unwrap();
        state.sequence += 1;
        let event = json!({"id":state.sequence,"epoch":state.epoch,"at":now(),"host":host,"kind":kind,"detail":detail});
        state.events.push_back(event);
        while state.events.len() > 200 {
            state.events.pop_front();
        }
    }
    fn database_observation(&self, host: &str, message: &Value) -> Result<()> {
        let Some(operation) = message["database_operation"].as_str() else {
            return Ok(());
        };
        if !matches!(operation, "configure" | "pull" | "heartbeat")
            || !(message["database_error"].is_string()
                || message.get("database_error") == Some(&Value::Null))
        {
            return Err(invalid("Invalid database observation"));
        }
        let mut errors = self.machine(host)["database_errors"]
            .as_object()
            .cloned()
            .unwrap_or_default();
        if let Some(error) = message["database_error"].as_str() {
            errors.insert(operation.into(), json!(error));
            self.event(host, "database", &format!("{operation}: {error}"));
        } else {
            errors.remove(operation);
            self.event(host, "database", &format!("{operation}: recovered"));
        }
        self.update(host, json!({"database_errors":errors}))
    }
    fn update(&self, host: &str, fields: Value) -> Result<()> {
        let fields = fields
            .as_object()
            .ok_or_else(|| invalid("Invalid fleet state update"))?;
        {
            let mut state = self.state.lock().unwrap();
            let m = state
                .machines
                .entry(host.into())
                .or_insert_with(|| json!({"host":host}));
            let changed = fields.iter().any(|(key, value)| {
                !matches!(key.as_str(), "heartbeat" | "last_sync" | "pressure")
                    && m.get(key) != Some(value)
            });
            m.as_object_mut().unwrap().extend(fields.clone());
            state.machines_dirty |= changed;
            // Liveness and sync progress are current in memory. Substantive
            // changes save both latest timestamps with the durable snapshot.
        }
        // Pure liveness never waits for SQLite, including after a failed save.
        if fields
            .keys()
            .any(|key| !matches!(key.as_str(), "heartbeat" | "last_sync" | "pressure"))
        {
            self.save_machines()?;
        }
        Ok(())
    }
    fn save_machines(&self) -> Result<()> {
        let Ok(_saving) = self.persistence.try_lock() else {
            return Ok(());
        };
        let machines = {
            let mut state = self.state.lock().unwrap();
            if !state.machines_dirty {
                return Ok(());
            }
            // New substantive updates during this write remain dirty. Only the
            // serialized writer can clear the dirty bit before taking a snapshot.
            state.machines_dirty = false;
            json!(state.machines)
        };
        let result = (|| replica::state_set(&self.ctx.db()?, "machines", &machines))();
        if result.is_err() {
            self.state.lock().unwrap().machines_dirty = true;
        }
        result
    }
    fn machine(&self, host: &str) -> Value {
        self.state
            .lock()
            .unwrap()
            .machines
            .get(host)
            .cloned()
            .unwrap_or(json!({}))
    }
    pub fn status(&self) -> Result<Value> {
        self.snapshot(None)
    }
    pub fn overview(&self) -> Result<Value> {
        let visible = replica::rows(
            &self.ctx.db()?,
            "SELECT id FROM projects WHERE hidden_at IS NULL",
            &[],
        )?
        .iter()
        .filter_map(|r| r["id"].as_str().map(str::to_owned))
        .collect::<BTreeSet<_>>();
        self.snapshot(Some(&visible))
    }
    // A visible-project scope selects the compact projection. Project before
    // cloning: discarded event arrays must never enter the response allocation.
    fn snapshot(&self, visible: Option<&BTreeSet<String>>) -> Result<Value> {
        let config = if configuration::is_yaml(&self.ctx.desired) {
            Some(configuration::load(&self.ctx).unwrap_or_else(|e| json!({"error":e.to_string()})))
        } else {
            None
        };
        let db = self.ctx.db()?;
        let signals = replica::rows(
            &db,
            "SELECT * FROM fleet_signals ORDER BY created_at DESC LIMIT 100",
            &[],
        )?;
        let conflicts = replica::rows(
            &db,
            if visible.is_some() {
                "SELECT id,node,seq,table_name,reason,created_at FROM fleet_conflicts WHERE resolved=0 ORDER BY created_at DESC LIMIT 100"
            } else {
                "SELECT id,node,seq,table_name,reason,created_at,substr(data,1,8192) AS saved_change FROM fleet_conflicts WHERE resolved=0 ORDER BY created_at DESC LIMIT 100"
            },
            &[],
        )?;
        let local_sync = super::distributed::health::cached(&self.ctx)?;
        let state = self.state.lock().unwrap();
        let mut local = json!({"host":"local","hostname":crate::issues::identity::host(),"node":self.ctx.node,"role":"supervisor","state":"connected","heartbeat":state.local_updated,"pending":0,"build":state.build});
        local["sync"] = local_sync;
        local["pressure"] = state.pressure.clone();
        local["last_sync"] = local["sync"]["last_exchange"].clone();
        local["jobs"] = state
            .machines
            .get("local")
            .map(|m| m["jobs"].clone())
            .unwrap_or(Value::Null);
        local["workers"] = Value::Array(match visible {
            Some(projects) => state
                .local
                .iter()
                .map(|w| overview_worker(w, projects))
                .collect(),
            None => state.local.clone(),
        });
        let mut machines = vec![local];
        for (host, machine) in &state.machines {
            if host == "local" {
                continue;
            }
            let mut machine = match visible {
                Some(projects) => {
                    let mut projected = Value::Object(
                        machine
                            .as_object()
                            .into_iter()
                            .flatten()
                            .filter(|(key, _)| key.as_str() != "workers")
                            .map(|(key, value)| (key.clone(), value.clone()))
                            .collect(),
                    );
                    if let Some(workers) = machine["workers"].as_array() {
                        projected["workers"] = Value::Array(
                            workers
                                .iter()
                                .map(|w| overview_worker(w, projects))
                                .collect(),
                        );
                    } else if let Some(workers) = machine.get("workers") {
                        projected["workers"] = workers.clone();
                    }
                    projected
                }
                None => machine.clone(),
            };
            if machine["role"] == "agent" {
                machine["role"] = json!("companion");
            }
            machine["sync"] = super::distributed::health::observed(&machine, now());
            machines.push(machine);
        }
        let mut result = json!({"ok":true,"supervisor":self.ctx.node,"controller":self.ctx.node,"epoch":state.epoch,"sequence":state.sequence,"desired_build":state.desired_build});
        result["machines"] = Value::Array(machines);
        result["capabilities"] = authority::capabilities();
        result["events"] = Value::Array(if visible.is_some() {
            vec![]
        } else {
            state.events.iter().cloned().collect()
        });
        result["signals"] = Value::Array(signals);
        result["conflicts"] = Value::Array(conflicts);
        drop(state);
        if let Some(config) = config {
            result["configuration"] = json!({"source":self.ctx.desired,"revision":config["revision"],"error":config["error"]});
            let applied = self
                .ctx
                .read_json(&self.ctx.state.join("fleet-main.json"), json!({}))?;
            let machines = result["machines"].as_array_mut().unwrap();
            for machine in &mut *machines {
                for worker in machine["workers"].as_array_mut().into_iter().flatten() {
                    worker["managed"] = json!(false);
                }
            }
            for (host, desired) in config["runtime"]["machines"]
                .as_object()
                .into_iter()
                .flatten()
            {
                if !machines.iter().any(|m| m["host"] == *host) {
                    machines.push(json!({"host":host,"state":"disconnected","workers":[]}));
                }
                let machine = machines.iter_mut().find(|m| m["host"] == *host).unwrap();
                machine["desired_workers"] = desired["workers"].clone();
                machine["desired_revision"] = json!(super::projects::revision(
                    &self.ctx.node,
                    &desired["workers"],
                    &desired["projects"]
                ));
                let checkouts = if host == "local" {
                    super::projects::resolved(&self.ctx)?
                } else {
                    self.machine(host)["project_checkouts"].clone()
                };
                machine["projects"] = super::projects::project_status(
                    &desired.get("projects").cloned().unwrap_or(json!({})),
                    &checkouts,
                );
                machine["workspace"] = desired
                    .get("workspace")
                    .cloned()
                    .unwrap_or(json!("~/Workspace"));
                if host == "local" {
                    machine["project_retries"] = self.machine("local")["project_retries"].clone();
                    machine["applied_revision"] = applied["revision"].clone();
                    machine["configuration_error"] = applied["error"].clone();
                }
                if !machine["workers"].is_array() {
                    machine["workers"] = json!([]);
                }
                for definition in desired["workers"].as_array().into_iter().flatten() {
                    let workers = machine["workers"].as_array_mut().unwrap();
                    if let Some(worker) = workers.iter_mut().find(|w| w["id"] == definition["id"]) {
                        worker["managed"] = json!(true);
                        worker["intent"] = definition["intent"].clone();
                    } else {
                        workers.push(json!({"id":definition["id"],"intent":definition["intent"],"config":definition["config"],"managed":true,"pid":null,"runs":[],"chiefs":[]}));
                    }
                    if let Some(worker) = workers.iter_mut().find(|w| w["id"] == definition["id"]) {
                        worker["desired_concurrency"] = definition["config"]["concurrency"].clone();
                        worker["retiring"] = json!(
                            definition["retiring"] == true
                                || !config["document"]["machines"][host]["workers"]
                                    .as_array()
                                    .into_iter()
                                    .flatten()
                                    .any(|w| w["id"] == definition["id"])
                        );
                    }
                }
            }
        }
        Ok(result)
    }
    fn browser_request(&self, request: &Value) -> Result<Value> {
        if request["action"] == "list" {
            let config = configuration::load(&self.ctx)?;
            let hosts: Vec<_> = config["runtime"]["machines"].as_object().into_iter().flatten()
                .filter(|(_,machine)| machine["browser"] == true).map(|(host,_)|host.clone()).collect();
            let machines = std::thread::scope(|scope| {
                let work: Vec<_> = hosts.iter().map(|host|scope.spawn(move || {
                    let result = self.browser_request(&json!({"kind":"browser","host":host,"path":"/sessions"}));
                    match result {
                        Ok(result) if result["status"] == 200 => json!({"host":host,"available":true,"sessions":result["body"]["sessions"],"engines":result["body"]["engines"]}),
                        Ok(result) => json!({"host":host,"available":false,"error":result["body"]["error"]}),
                        Err(error) => json!({"host":host,"available":false,"error":error.to_string()}),
                    }
                })).collect();
                work.into_iter().map(|thread|thread.join().unwrap()).collect::<Vec<_>>()
            });
            return Ok(json!({"ok":true,"machines":machines}));
        }
        let host = request["host"].as_str().ok_or_else(||invalid("Missing Browser Lab host"))?;
        if !super::browser::enabled(&self.ctx,host)? { return Err(invalid("Browser Lab is not enabled on this machine")); }
        if host == "local" { return Ok(crate::browser_lab::request(&self.ctx.state,request)?); }
        let machine = self.machine(host);
        if machine["state"] != "connected" || machine["browser_v1"] != true {
            return Err(invalid("Browser Lab machine is disconnected or needs an upgrade"));
        }
        let mut message = request.clone();
        message["node_id"] = machine["node"].clone();
        self.remote_request(host,message)
    }
    fn remote_request(&self, host: &str, mut message: Value) -> Result<Value> {
        let timeout = if message["kind"] == "browser" {40} else {10};
        let identifier = id()?;
        let (tx, rx) = mpsc::sync_channel(1);
        {
            let mut state = self.state.lock().unwrap();
            if message["kind"] == "browser" && state.machines.get(host).is_none_or(|machine|machine["node"] != message["node_id"] || machine["state"] != "connected" || machine["browser_v1"] != true) {
                return Err(invalid("Browser Lab machine changed before dispatch; nothing was sent"));
            }
            if message["kind"] == "agent_session"
                && (message["node_id"].as_str().is_none()
                    || state.machines.get(host).is_none_or(|machine| {
                        machine["node"] != message["node_id"]
                            || machine["state"] != "connected"
                            || machine["agent_sessions_v1"] != true
                    }))
            {
                return Err(invalid(
                    "Chat owning machine changed or disconnected before dispatch. Nothing was sent; refresh the target inventory.",
                ));
            }
            if state.waiters.len() >= 32 {
                return Err(invalid("Conversations are busy. Try again in a moment."));
            }
            let (_, outgoing) = state.connections.get(host).ok_or_else(|| {
                invalid("This device is disconnected. Reconnect to load its conversation.")
            })?;
            message["id"] = json!(identifier);
            outgoing
                .try_send(message)
                .map_err(|_| invalid("This device is busy. Try again in a moment."))?;
            state
                .waiters
                .insert(identifier.clone(), (host.to_owned(), tx));
        }
        let result = rx
            .recv_timeout(Duration::from_secs(timeout))
            .map_err(|_| invalid("This device did not respond. Try again when it reconnects."));
        self.state.lock().unwrap().waiters.remove(&identifier);
        result
    }
    fn agent_session(&self, request: &Value) -> Result<Value> {
        if request["action"] == "targets" {
            let machines = self.state.lock().unwrap().machines.iter().map(|(host,machine)| {
                (host.clone(),json!({"node":machine["node"],"state":machine["state"],"agent_sessions_v1":machine["agent_sessions_v1"],"configuration_error":machine["configuration_error"],"project_checkouts":machine["project_checkouts"]}))
            }).collect::<serde_json::Map<_,_>>();
            return super::agent_targets::snapshot(&self.ctx, &Value::Object(machines));
        }
        let host = request
            .get("node_id")
            .unwrap_or(&request["host"])
            .as_str()
            .filter(|host| !host.is_empty())
            .ok_or_else(|| invalid("Missing chat owning machine"))?;
        let local = if request["node_id"].is_string() {
            host == self.ctx.node
        } else {
            ["local", &self.ctx.node, &crate::issues::identity::host()].contains(&host)
        };
        if local {
            if request["action"] == "title" {
                return Ok(crate::agent_titles::cached_request(
                    &self.ctx.state,
                    &self.ctx.node,
                    request,
                    self.ctx.stop.clone(),
                )?);
            }
            if request["action"] == "models" {
                return Ok(crate::agent_models::cached_request(
                    &self.ctx.node,
                    request,
                    self.ctx.stop.clone(),
                )?);
            }
            if matches!(
                request["action"].as_str(),
                Some("history_list" | "history_read")
            ) {
                return Ok(crate::agent_history::request(
                    &self.ctx.home,
                    &self.ctx.state,
                    &self.ctx.node,
                    request,
                )?);
            }
            if request["action"] == "icon" {
                return super::project_icons::request(&self.ctx, request);
            }
            return Ok(crate::agent_sessions::request(
                &self.ctx.state,
                &self.ctx.binary,
                request,
            )?);
        }
        let (target, node) = {
            let state = self.state.lock().unwrap();
            // Node identity survives a changed SSH alias. Never derive the
            // owning machine from a worker or an issue reservation.
            let (target, machine) = state.machines.iter().find(|(_, machine)| machine["node"] == host).or_else(|| {
                if request["node_id"].is_string() { None } else { state.machines.get_key_value(host) }
            }).ok_or_else(|| invalid("Chat owning machine is unavailable. Reconnect it to the fleet; no local fallback was used."))?;
            if machine["state"] != "connected" || !state.connections.contains_key(target) {
                return Err(invalid(
                    "Chat owning machine is disconnected. Reconnect it to the fleet; no local fallback was used.",
                ));
            }
            if machine["agent_sessions_v1"] != true {
                let mut error = crate::issues::Error::new(
                    "fleet_capability_unsupported",
                    "Chat owning machine has not advertised agent_sessions_v1. Run hey-boss upgrade on the supervisor to update the fleet, then reconnect. Nothing was sent; no local fallback was used.",
                );
                error.details = Some(
                    json!({"host":target,"required_capability":"agent_sessions_v1","build":machine["build"],"sent":false}),
                );
                return Err(error.into());
            }
            let node = machine["node"]
                .as_str()
                .ok_or_else(|| invalid("Chat owning machine has not reported its node identity"))?;
            (target.clone(), node.to_owned())
        };
        let mut forwarded = request.clone();
        forwarded["node_id"] = json!(node);
        let result = self.remote_request(&target, forwarded)?;
        if result["ok"] == false {
            return Err(invalid(
                result["error"]
                    .as_str()
                    .unwrap_or("Chat session request failed on its owning machine"),
            ));
        }
        Ok(result)
    }
    fn remote_reply(&self, host: &str, message: &Value) {
        if let Some((owner, waiter)) = self
            .state
            .lock()
            .unwrap()
            .waiters
            .get(message["id"].as_str().unwrap_or(""))
            && owner == host
        {
            let _ = waiter.try_send(message["result"].clone());
        }
    }
    fn broadcast(&self, request: &Value) -> Result<Value> {
        let text = request["text"]
            .as_str()
            .filter(|s| !s.trim().is_empty() && s.len() <= 32_000)
            .ok_or_else(|| invalid("Enter a message of up to 32000 bytes"))?;
        let mut pending = Vec::new();
        let mut total = 0;
        let mut offline = 0;
        let status = self.overview()?;
        let submission = id()?;
        for machine in status["machines"].as_array().into_iter().flatten() {
            if machine["state"] != "connected" {
                offline += 1;
                continue;
            }
            let runs: Vec<_> = machine["workers"]
                .as_array()
                .into_iter()
                .flatten()
                .filter(|w| w["pid"].as_i64().unwrap_or(0) > 0)
                .flat_map(|w| w["runs"].as_array().into_iter().flatten())
                .filter(|r| {
                    r["finished_at"].is_null()
                        && r["stop_requested"] != true
                        && r["kind"] != "chief"
                        && r["standalone"] != true
                })
                .filter_map(|r| r["id"].as_str())
                .collect();
            if runs.is_empty() {
                continue;
            }
            total += runs.len();
            pending.push((machine["host"].as_str().unwrap(),json!({"kind":"broadcast_delivery","request_id":submission,"text":text,"runs":runs})));
        }
        let queued: u64 = std::thread::scope(|scope| {
            let handles: Vec<_> = pending
                .into_iter()
                .map(|(host, message)| {
                    scope.spawn(move || {
                        let reply = if host == "local" {
                            takeover::broadcast_delivery(&self.ctx, &message)
                        } else {
                            self.remote_request(host, message)
                        };
                        reply.ok().and_then(|r| r["queued"].as_u64()).unwrap_or(0)
                    })
                })
                .collect();
            handles.into_iter().map(|h| h.join().unwrap_or(0)).sum()
        });
        Ok(json!({"ok":true,"total":total,"queued":queued,"offline":offline}))
    }
    fn conversation(&self, request: &Value) -> Result<Value> {
        let taking_over = request["kind"] == "takeover";
        let mutation = taking_over;
        let host = request["host"]
            .as_str()
            .ok_or_else(|| invalid("Missing device"))?;
        let run_id = request["run"]
            .as_str()
            .ok_or_else(|| invalid("Missing agent"))?;
        let window: crate::agent_conversations::Window = serde_json::from_value(request.clone())?;
        let cursor = serde_json::to_value(&window)?;
        let status = self.status()?;
        let machine = status["machines"]
            .as_array()
            .unwrap()
            .iter()
            .find(|m| {
                m["host"] == host
                    || (!mutation
                        && (m["hostname"] == host
                            || (run_id.starts_with("job:") && m["node"] == host)))
            })
            .ok_or_else(|| invalid("This device is no longer available"))?;
        let run = machine["workers"]
            .as_array()
            .into_iter()
            .flatten()
            .flat_map(|w| {
                ["runs", "chiefs"]
                    .into_iter()
                    .flat_map(move |key| w[key].as_array().into_iter().flatten())
            })
            .find(|r| r["id"] == run_id)
            .cloned();
        let run = if let Some(run) = run {
            run
        } else if !mutation {
            crate::agent_conversations::historical_run(&self.ctx.db()?, machine, run_id)?
                .ok_or_else(|| invalid("This agent is no longer available"))?
        } else {
            return Err(invalid("This agent is no longer available"));
        };
        if mutation && run["kind"] == "chief" {
            return Err(invalid("Chief conversations are read-only"));
        }
        let host = machine["host"]
            .as_str()
            .ok_or_else(|| invalid("Missing device"))?;
        let project = replica::rows(
            &self.ctx.db()?,
            "SELECT hidden_at FROM projects WHERE id=?",
            &[run["project_id"].clone()],
        )?;
        if !project.first().is_some_and(|p| p["hidden_at"].is_null()) {
            return Err(invalid("This project is hidden or no longer available"));
        }
        if host == "local" {
            if taking_over {
                return takeover::apply(&self.ctx, run_id);
            }
            let mut result = conversation::page(&self.ctx, run_id, &cursor)?;
            crate::issues::provenance::enrich_conversation(&self.ctx.db()?, run_id, &mut result)?;
            return Ok(result);
        }
        let mut result = self.remote_request(
            host,
            json!({"kind":request["kind"],"run":run_id,"cursor":cursor}),
        )?;
        if !mutation && result["ok"] == true {
            if result["run"]["title"].is_null() && result["run"].is_object() {
                result["run"]["title"] = run["title"].clone();
            }
            crate::issues::provenance::enrich_conversation(&self.ctx.db()?, run_id, &mut result)?;
        }
        if taking_over && result["ok"] != false && result["stopped"] == true {
            result["resume_command"] = takeover::saved_command(host, &result)
                .map(|c| json!(c))
                .unwrap_or(Value::Null);
        }
        Ok(result)
    }
    fn chief_run(&self, _request: &Value) -> Result<Value> {
        Err(invalid("Chief has been retired; use Jobs"))
    }

    fn signal(&self, request: &Value) -> Result<Value> {
        let host = request["host"]
            .as_str()
            .ok_or_else(|| invalid("Missing machine"))?;
        let worker = request["worker"]
            .as_str()
            .ok_or_else(|| invalid("Missing worker"))?;
        let action = request["signal"]
            .as_str()
            .ok_or_else(|| invalid("Missing signal"))?;
        if host != "local" && !self.ctx.inventory()?.iter().any(|h| h["host"] == host) {
            return Err(invalid("Machine is not in the configured inventory"));
        }
        if !matches!(action, "pause" | "resume" | "stop" | "restart") {
            return Err(invalid("Unknown signal"));
        }
        // Keep controls ordered with config-file changes, independently of liveness.
        let _configuration = self.configuration.lock().unwrap();
        let identifier = request["id"].as_str().map(str::to_owned).unwrap_or(id()?);
        let db = self.ctx.db()?;
        let old = replica::rows(
            &db,
            "SELECT * FROM fleet_signals WHERE id=?",
            &[json!(identifier)],
        )?;
        if let Some(old) = old.first() {
            if old["host"] != host || old["worker"] != worker || old["signal"] != action {
                return Err(invalid("Signal ID already has a different payload"));
            }
            return Ok(json!({"ok":true,"id":identifier,"state":old["state"]}));
        }
        if configuration::is_yaml(&self.ctx.desired) {
            configuration::edit(&self.ctx, |doc| {
                let definition = doc["machines"][host]["workers"]
                    .as_array_mut()
                    .into_iter()
                    .flatten()
                    .find(|w| w["id"] == worker)
                    .ok_or_else(|| invalid("Worker is not declared in the fleet configuration"))?;
                definition["intent"] = json!(if matches!(action, "resume" | "restart") {
                    "running"
                } else {
                    action
                });
                Ok(())
            })?;
        } else {
            let mut saved = self.ctx.read_json(&self.ctx.desired, json!({}))?;
            if !saved["machines"][host]["workers"].is_array() {
                saved["machines"][host]["workers"] = if host == "local" {
                    configuration::legacy_local_workers(&self.ctx, &saved)?
                } else {
                    self.configured(host, &json!([]))?
                };
            }
            for w in saved["machines"][host]["workers"]
                .as_array_mut()
                .into_iter()
                .flatten()
            {
                if w["id"] == worker {
                    w["intent"] = json!(if matches!(action, "resume" | "restart") {
                        "running"
                    } else {
                        action
                    });
                }
            }
            self.ctx.atomic_json(&self.ctx.desired, &saved)?;
        }
        // The configuration mutex orders signals. File locking and durable
        // writes must finish before borrowing the database's shared writer.
        let tx = db.unchecked_transaction()?;
        replica::execute(
            &db,
            "INSERT INTO fleet_signals VALUES(?,?,?,?,'pending',NULL,?)",
            &[
                json!(identifier),
                json!(host),
                json!(worker),
                json!(action),
                json!(now()),
            ],
        )?;
        tx.commit()?;
        self.event(host, "signal", &format!("{action} queued for {worker}"));
        Ok(json!({"ok":true,"id":identifier,"state":"pending"}))
    }
    fn local_config(&self, host: &str, changes: &[Value], workers: &Value) -> Result<Value> {
        if changes.is_empty() {
            return Ok(workers.clone());
        }
        let _configuration = self.configuration.lock().unwrap();
        if configuration::is_yaml(&self.ctx.desired) {
            return self.local_yaml_config(host, changes, workers);
        }
        let previous = self.machine(host);
        let current = control::revision(&self.ctx.node, workers);
        let mut updated = workers.clone();
        let db = self.ctx.db()?;
        let tx = db.unchecked_transaction()?;
        for change in changes {
            let key = format!("config:{host}:{}", change["id"].as_str().unwrap_or(""));
            if replica::state_get(&db, &key, json!(0))?
                .as_i64()
                .unwrap_or(0)
                >= change["local_revision"].as_i64().unwrap_or(0)
            {
                continue;
            }
            if !configuration_base_matches(&change["base_revision"], &current, &previous, workers)
                || (change["local_add"] != true
                    && !updated
                        .as_array()
                        .into_iter()
                        .flatten()
                        .any(|w| w["id"] == change["id"]))
            {
                let identifier = format!("{key}:{}", change["local_revision"]);
                replica::execute(
                    &db,
                    "INSERT OR IGNORE INTO fleet_conflicts(id,node,seq,table_name,data,reason,created_at) VALUES(?,?,?,'worker_configuration',?,?,?)",
                    &[
                        json!(identifier),
                        json!(host),
                        change["local_revision"].clone(),
                        json!(change.to_string()),
                        json!("Supervisor configuration changed while local settings were edited"),
                        json!(crate::issues::worker::now()),
                    ],
                )?;
            } else {
                let definition =
                    json!({"id":change["id"],"config":change["config"],"intent":change["intent"]});
                let list = updated
                    .as_array_mut()
                    .ok_or_else(|| invalid("Invalid worker definitions"))?;
                if let Some(old) = list.iter_mut().find(|w| w["id"] == change["id"]) {
                    *old = definition;
                } else {
                    list.push(definition);
                }
            }
            replica::state_set(&db, &key, &change["local_revision"])?;
        }
        tx.commit()?;
        let mut saved = self.ctx.read_json(&self.ctx.desired, json!({}))?;
        saved["machines"][host]["workers"] = updated.clone();
        self.ctx.atomic_json(&self.ctx.desired, &saved)?;
        self.event(host, "configuration", "Local worker settings synchronized");
        Ok(updated)
    }
    fn local_yaml_config(&self, host: &str, changes: &[Value], workers: &Value) -> Result<Value> {
        let db = self.ctx.db()?;
        let mut revisions = BTreeMap::new();
        let mut receipts = Vec::new();
        configuration::edit(&self.ctx, |doc| {
            let effective = configuration::retain_removals(
                &json!({"machines":{host:{"workers":workers}}}),
                doc,
            );
            let current = super::projects::revision(
                &self.ctx.node,
                &effective["machines"][host]["workers"],
                &effective["machines"][host]["projects"],
            );
            for change in changes {
                let key = format!("config:{host}:{}", change["id"].as_str().unwrap_or(""));
                let revision = match revisions.entry(key.clone()) {
                    std::collections::btree_map::Entry::Occupied(entry) => entry.into_mut(),
                    std::collections::btree_map::Entry::Vacant(entry) => {
                        entry.insert(replica::state_get(&db, &key, json!(0))?)
                    }
                };
                if revision.as_i64().unwrap_or(0) >= change["local_revision"].as_i64().unwrap_or(0)
                {
                    continue;
                }
                let definition = doc["machines"][host]["workers"]
                    .as_array()
                    .into_iter()
                    .flatten()
                    .find(|w| w["id"] == change["id"]);
                let conflict = change["base_revision"] != current
                    || match definition {
                        Some(w) => w["retiring"] == true,
                        None => {
                            change["local_add"] != true
                                || workers
                                    .as_array()
                                    .into_iter()
                                    .flatten()
                                    .any(|w| w["id"] == change["id"])
                        }
                    };
                if !conflict {
                    if !doc["machines"][host]["workers"].is_array() {
                        doc["machines"][host]["workers"] = json!([]);
                    }
                    let list = doc["machines"][host]["workers"].as_array_mut().unwrap();
                    let definition = json!({"id":change["id"],"config":change["config"],"intent":change["intent"]});
                    if let Some(old) = list.iter_mut().find(|w| w["id"] == change["id"]) {
                        *old = definition;
                    } else {
                        list.push(definition);
                    }
                }
                *revision = change["local_revision"].clone();
                receipts.push((key, change, conflict));
            }
            Ok(())
        })?;
        // A failed file save records nothing. Retain ordered revisions and
        // conflict receipts, but do not hold the writer during configuration I/O.
        if !receipts.is_empty() {
            let tx = db.unchecked_transaction()?;
            for (key, change, conflict) in receipts {
                if conflict {
                    replica::execute(
                        &db,
                        "INSERT OR IGNORE INTO fleet_conflicts(id,node,seq,table_name,data,reason,created_at) VALUES(?,?,?,'worker_configuration',?,?,?)",
                        &[
                            json!(format!("{key}:{}", change["local_revision"])),
                            json!(host),
                            change["local_revision"].clone(),
                            json!(change.to_string()),
                            json!(
                                "The YAML configuration changed; the offline edit was not applied"
                            ),
                            json!(crate::issues::worker::now()),
                        ],
                    )?;
                }
                replica::state_set(&db, &key, &change["local_revision"])?;
            }
            tx.commit()?;
        }
        self.configured(host, workers)
    }
    fn configured(&self, host: &str, fallback: &Value) -> Result<Value> {
        Ok(self
            .ctx
            .inventory()?
            .iter()
            .find(|h| h["host"] == host)
            .and_then(|h| h.get("workers"))
            .cloned()
            .unwrap_or_else(|| fallback.clone()))
    }
    fn connection(self: Arc<Self>, host: String) {
        let mut failures = 0u32;
        while !self.ctx.stopped()
            && self
                .ctx
                .inventory()
                .unwrap_or_default()
                .iter()
                .any(|h| h["host"] == host)
        {
            let result = self.channel(&host);
            if let Err(e) = result {
                failures += 1;
                let _=self.update(&host,json!({"state":"disconnected","error":e.to_string(),"retry_at":now()+2u64.pow(failures.min(6)).min(60) as f64}));
                self.event(&host, "disconnected", &e.to_string());
            } else {
                failures = 0;
            }
            self.state.lock().unwrap().connections.remove(&host);
            self.ctx
                .wait(Duration::from_secs(2u64.pow(failures.min(6)).min(60)));
        }
    }
    fn channel(self: &Arc<Self>, host: &str) -> Result<()> {
        self.update(host, json!({"state":"connecting"}))?;
        let script = "export PATH=\"$HOME/.local/bin:$HOME/.cargo/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:$PATH\"; command -v hey-boss >/dev/null 2>&1 || { echo 'Companion binary is missing: hey-boss not found on PATH' >&2; exit 127; }; hey-boss fleet agent --install && exec hey-boss fleet agent --stdio";
        let mut command = Command::new("ssh");
        crate::ssh::reuse_connection(&mut command, &self.ctx.state, host);
        let mut child = command
            .args([
                "-T",
                "-o",
                "BatchMode=yes",
                "-o",
                "ConnectTimeout=8",
                "-o",
                "StrictHostKeyChecking=yes",
                "-o",
                "ServerAliveInterval=5",
                "-o",
                "ServerAliveCountMax=2",
                host,
                script,
            ])
            .env("SFT_NO_BROWSER", "1")
            .env("SSH_ASKPASS_REQUIRE", "never")
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()?;
        let result = self.channel_inner(host, &mut child);
        // Only this SSH transport is owned by the supervisor. Never signal its
        // independently detached remote workers or their Codex processes.
        let _ = child.kill();
        let _ = child.wait();
        result
    }
    fn allocate_work(
        &self,
        db: &crate::database::Connection,
        node: &str,
        configured: &[Value],
        observed: &[Value],
    ) -> Result<()> {
        replica::allocate(db, node, &Self::allocation_workers(configured, observed))
    }
    fn allocation_workers(configured: &[Value], observed: &[Value]) -> Vec<Value> {
        let managed: BTreeSet<_> = configured.iter().filter_map(|w| w["id"].as_str()).collect();
        let mut workers = configured.to_vec();
        // Only live independent workers supply extra capacity. Managed intent
        // remains authoritative even if a stale heartbeat still reports running.
        workers.extend(
            observed
                .iter()
                .filter(|w| {
                    w["id"].as_str().is_some_and(|id| !managed.contains(id))
                        && w["kind"] == "cli"
                        && w["pid"].as_u64().is_some_and(|pid| pid > 0)
                        && w["config"]["enabled"] == true
                })
                .cloned(),
        );
        workers
    }
    fn heartbeat_pull(
        &self,
        db: &crate::database::Connection,
        host: &str,
        node: &str,
        workers: &Value,
        message: &Value,
    ) -> Result<(Value, Vec<Value>, Vec<Value>)> {
        if message["distributed_active"] == true
            || db.query_row("SELECT role='peer' FROM fleet_meta WHERE id=1", [], |r| {
                r.get::<_, bool>(0)
            })?
        {
            let signals = replica::rows(
                db,
                "SELECT * FROM fleet_signals WHERE host=? AND state='pending' ORDER BY created_at",
                &[json!(host)],
            )?;
            return Ok((Value::Null, Vec::new(), signals));
        }
        let changes = message["changes"]
            .as_array()
            .ok_or_else(|| invalid("Missing companion journal"))?;
        let observed = message["workers"]
            .as_array()
            .map(Vec::as_slice)
            .unwrap_or(&[]);
        let configured = workers.as_array().unwrap();
        let pending = !changes.is_empty() || {
            let snapshot = db.read_transaction()?;
            let pending = replica::allocation_deadlines_changed(&snapshot, node, observed)?
                || replica::allocation_pending(
                    &snapshot,
                    node,
                    &Self::allocation_workers(configured, observed),
                )?;
            snapshot.commit()?;
            pending
        };
        let receipts = if pending {
            let deadline = Instant::now() + Duration::from_secs(5);
            loop {
                super::archive::prepare_changes(db, node, changes)?;
                let write = crate::database::Transaction::new_unchecked(
                    db,
                    rusqlite::TransactionBehavior::Immediate,
                )?;
                let receipts = match replica::accept_changes(&write, node, changes) {
                    Ok(receipts) => receipts,
                    Err(error)
                        if error
                            .downcast_ref::<crate::issues::Error>()
                            .is_some_and(|e| e.code == "archive_retry")
                            && Instant::now() < deadline =>
                    {
                        drop(write);
                        continue;
                    }
                    Err(error) => return Err(error),
                };
                replica::refresh_allocation_deadlines(&write, node, observed)?;
                self.allocate_work(&write, node, configured, observed)?;
                write.commit()?;
                break receipts;
            }
        } else {
            Vec::new()
        };
        // A separate read transaction uses the owner reader connection. Combining
        // COMMIT and BEGIN in one Batch retains the writer lease during the pull.
        let read = db.read_transaction()?;
        let mut payload = match message["cursor"].as_i64() {
            Some(cursor) => replica::incremental(&read, node, cursor)?,
            None => replica::snapshot(&read, node)?,
        };
        if message["watch_deltas"] != true {
            replica::legacy_watch_rows(&read, node, &mut payload)?;
        }
        let mut repairs = Vec::new();
        for (change, receipt) in message["changes"].as_array().unwrap().iter().zip(&receipts) {
            if receipt["state"] == "conflict"
                && !matches!(change["table_name"].as_str(), Some("comments" | "events"))
            {
                let table = change["table_name"].as_str().unwrap();
                let row: Value = serde_json::from_str(
                    change["after_json"]
                        .as_str()
                        .or(change["before_json"].as_str())
                        .ok_or_else(|| invalid("Missing conflict row"))?,
                )?;
                let canonical = replica::current_row(&read, table, &row)?;
                if !canonical.is_null() {
                    repairs.push((table.to_owned(), canonical));
                }
            }
        }
        replica::repair_rows(&read, &mut payload, repairs)?;
        let signals = replica::rows(
            &read,
            "SELECT * FROM fleet_signals WHERE host=? AND state='pending' ORDER BY created_at",
            &[json!(host)],
        )?;
        read.commit()?;
        Ok((payload, receipts, signals))
    }
    fn channel_inner(self: &Arc<Self>, host: &str, child: &mut Child) -> Result<()> {
        let input = Arc::new(Mutex::new(child.stdin.take().unwrap()));
        let output = child.stdout.take().unwrap();
        let errors = child.stderr.take().unwrap();
        let tail = Arc::new(Mutex::new(VecDeque::<String>::new()));
        let error_tail = tail.clone();
        let (errors_finished, errors_done) = mpsc::sync_channel(1);
        std::thread::spawn(move || {
            for line in BufReader::new(errors)
                .lines()
                .map_while(std::result::Result::ok)
            {
                let mut tail = error_tail.lock().unwrap();
                tail.push_back(line.chars().take(2000).collect());
                while tail.len() > 10 {
                    tail.pop_front();
                }
            }
            let _ = errors_finished.send(());
        });
        let (incoming, rx) = mpsc::sync_channel(32);
        let reader_wake = std::thread::current();
        let authority_wake = reader_wake.clone();
        let peer = Arc::new(std::sync::OnceLock::<String>::new());
        let authenticated_peer = peer.clone();
        let last_received = Arc::new(Mutex::new(Instant::now()));
        let received_at = last_received.clone();
        let control_replies = self.clone();
        let reply_host = host.to_owned();
        let app = self.clone();
        let replies = input.clone();
        let (authority_requests, authority_work) = mpsc::sync_channel::<(String, Value)>(1);
        let authority_errors = incoming.clone();
        let forward_errors = incoming.clone();
        std::thread::spawn(move || {
            while let Ok((node, message)) = authority_work.recv() {
                let result = app
                    .authority_request(&node, &message)
                    .and_then(|response| send(&mut *replies.lock().unwrap(), response));
                if let Err(error) = result {
                    let _ = authority_errors.send(Err(error));
                    authority_wake.unpark();
                    break;
                }
            }
        });
        std::thread::spawn(move || {
            let mut reader = BufReader::new(output);
            loop {
                let mut handled = false;
                let result = read_frame(&mut reader).and_then(|frame| {
                    if let Some(message) = &frame
                        && message["version"] == 1
                    {
                        *received_at.lock().unwrap() = Instant::now();
                        if authenticated_peer.get().is_some() {
                            control_replies.update(&reply_host, json!({"heartbeat":now()}))?;
                            if message["kind"] == "utility" {
                                control_replies.utility_reply(&reply_host, message);
                                handled = true;
                                return Ok(None);
                            }
                            if matches!(message["kind"].as_str(),Some("agent_session" | "browser")) {
                                control_replies.remote_reply(&reply_host, message);
                                handled = true;
                                return Ok(None);
                            }
                            // Progress is liveness, not a committed sync cursor.
                            if message["kind"] == "ack"
                                && message["progress"].is_string()
                                && message.as_object().unwrap().keys().all(|key| {
                                    matches!(key.as_str(), "version" | "kind" | "progress")
                                })
                            {
                                handled = true;
                                return Ok(None);
                            }
                        }
                    }
                    // Neither database waits nor writing a large pull may
                    // stop draining the peer's pipe. One bounded authority
                    // worker serves requests independently of replication;
                    // complete replies and pulls share the output lock.
                    if let Some(message) = &frame
                        && message["version"] == 1
                        && message["kind"] == "authority_request"
                        && let Some(node) = authenticated_peer.get()
                    {
                        authority_requests
                            .try_send((node.clone(), message.clone()))
                            .map_err(|_| invalid("Companion authority queue is unavailable"))?;
                        handled = true;
                        return Ok(None);
                    }
                    Ok(frame)
                });
                if handled {
                    continue;
                }
                let done = !matches!(result, Ok(Some(_)));
                let sent = incoming.send(result).is_ok();
                reader_wake.unpark();
                if !sent || done {
                    break;
                }
            }
        });
        let (outgoing, requests) = mpsc::sync_channel(32);
        utilities::forward_controls(
            input.clone(),
            requests,
            forward_errors,
            std::thread::current(),
        );
        self.state
            .lock()
            .unwrap()
            .connections
            .insert(host.into(), (child.id(), outgoing));
        let hello = match super::handshake::receive(
            &rx,
            || self.ctx.stopped(),
            |frame| {
                self.event(
                    host,
                    "starting",
                    &format!(
                        "Companion startup: {} ({} ms)",
                        frame["phase"].as_str().unwrap_or("unknown"),
                        frame["elapsed_ms"].as_u64().unwrap_or(0)
                    ),
                );
            },
        ) {
            Ok(hello) => hello,
            Err(error) => {
                // stdout and stderr are read independently. Allow stderr to
                // catch up after EOF, without waiting for a descendant that
                // might retain the pipe after the SSH process exits.
                let _ = errors_done.recv_timeout(Duration::from_millis(100));
                let detail = tail
                    .lock()
                    .unwrap()
                    .iter()
                    .cloned()
                    .collect::<Vec<_>>()
                    .join("\n");
                let reason = error.to_string();
                return Err(invalid(&if detail.is_empty() {
                    reason
                } else {
                    format!("{reason}: {detail}")
                }));
            }
        };
        if hello["kind"] != "hello" || hello["version"] != 1 {
            return Err(invalid("Companion has an incompatible fleet protocol"));
        }
        if let Some(card) = hello.get("secrets_identity").filter(|card| !card.is_null()) {
            let card: hey_boss_secrets::Enrollment = serde_json::from_value(card.clone())?;
            crate::secrets::open_at(&self.ctx.path)?.trust(&card)?;
        }
        let node = hello["node"]
            .as_str()
            .ok_or_else(|| invalid("Companion has no machine identity"))?;
        if hello["capabilities"]["distributed_v1"] != true
            && self.ctx.db()?.query_row(
                "SELECT role='peer' FROM fleet_meta WHERE id=1",
                [],
                |r| r.get::<_, bool>(0),
            )?
        {
            return Err(invalid(
                "This peer must be upgraded before joining distributed synchronization",
            ));
        }
        {
            let db = self.ctx.db()?;
            let tx = db.unchecked_transaction()?;
            // Import compatibility rows so offline history keeps its foreign
            // keys. The name registry still exposes one destination per name.
            for project in hello["projects"].as_array().into_iter().flatten() {
                if replica::current_row(&db, "projects", project)?.is_null() {
                    let legacy: bool = db.query_row(
                        "SELECT EXISTS(SELECT 1 FROM project_name_keys WHERE name=?1)",
                        [project["name"].as_str().unwrap_or("")],
                        |r| r.get(0),
                    )?;
                    if legacy {
                        db.execute("UPDATE fleet_meta SET syncing=1 WHERE id=1", [])?;
                    }
                    replica::put_row(&db, "projects", project)?;
                    if legacy {
                        db.execute("UPDATE fleet_meta SET syncing=0 WHERE id=1", [])?;
                        // Preserve propagation after bypassing the name guard
                        // for an imported compatibility row.
                        db.execute("INSERT INTO fleet_outbox(table_name,after_json,created_at) VALUES('projects',?1,?2)", rusqlite::params![replica::current_row(&db, "projects", project)?.to_string(),crate::issues::worker::now()])?;
                    }
                }
            }
            tx.commit()?;
        }
        let incremental_history = hello["capabilities"]["worker_history_v1"] == true;
        let mut history = super::worker_history::History::new(
            hello["workers"]
                .as_array()
                .ok_or_else(|| invalid("Missing companion workers"))?,
        );
        let mut workers = self.local_config(
            host,
            hello["local_config"]
                .as_array()
                .map(Vec::as_slice)
                .unwrap_or(&[]),
            &self.configured(host, &json!([]))?,
        )?;
        let mut projects = super::projects::desired(&self.ctx, host)?;
        let mut browser = super::browser::enabled(&self.ctx, host)?;
        let mut revision = super::projects::revision(&self.ctx.node, &workers, &projects);
        // Publishing connected permits utility requests immediately. Their
        // replies must already bypass a blocked synchronization handler.
        peer.set(node.to_owned()).unwrap();
        self.update(host,json!({"browser_v1":hello["capabilities"]["browser_v1"],"agent_sessions_v1":hello["capabilities"]["agent_sessions_v1"],"utils_v1":hello["capabilities"]["utils_v1"],"node":node,"hostname":hello["hostname"],"state":"connected","role":"agent","heartbeat":now(),"build":hello["build"],"installed_build":null,"project_checkouts":hello["project_checkouts"],"workers":hello["workers"],"chief_ownership":hello["chief_ownership"],"desired_workers":workers,"desired_revision":revision,"applied_revision":hello["revision"],"pending":hello.get("pending").unwrap_or(&json!(0)),"database_errors":{},"error":null}))?;
        self.event(host, "connected", "Companion connected");
        let github = if hello["capabilities"]["github_reads_v1"] == true {
            Some(super::github_reads::Backend::new(hey_gh::ApiClient::new(
                "http://127.0.0.1:8787/".parse().unwrap(),
            )?)?)
        } else {
            None
        };
        send(
            &mut *input.lock().unwrap(),
            json!({"kind":"configure","browser":browser,"worker_history_v1":incremental_history,"project_retries":self.machine(host)["project_retries"],"declarative":configuration::is_yaml(&self.ctx.desired),"capabilities":authority::capabilities(),"build":Context::running_build(),"controller":self.ctx.node,"revision":revision,"workers":workers,"projects":projects,"configuration_receipts":control::configuration_receipts(&hello["local_config"])}),
        )?;
        let mut peer_sync_revision = Value::Null;
        let mut last_ping = Instant::now() - Duration::from_secs(5);
        let mut sent_jobs = std::collections::BTreeSet::new();
        while !self.ctx.stopped() {
            if last_ping.elapsed() >= Duration::from_secs(5) {
                if hello["capabilities"]["peer_sync_v1"] == true {
                    let observed = self
                        .state
                        .lock()
                        .unwrap()
                        .machines
                        .iter()
                        .filter_map(|(host, machine)| {
                            machine.get("peer_sync_identity").map(|identity| {
                                (host.clone(), json!({"peer_sync_identity":identity}))
                            })
                        })
                        .collect();
                    let settings = super::peer_sync::desired(&self.ctx, host, &observed)?;
                    if peer_sync_revision != json!(super::context::hash(&settings)) {
                        send(
                            &mut *input.lock().unwrap(),
                            json!({"kind":"sync_config","settings":settings}),
                        )?;
                    }
                }
                if hello["capabilities"]["job_execution"] == true {
                    let store = crate::issues::Store::open(&self.ctx.path)?;
                    let mut active_jobs = std::collections::BTreeSet::new();
                    for dispatch in store.job_dispatches(node)? {
                        let key = format!(
                            "{}:{}:{}",
                            dispatch.run.id, dispatch.generation, dispatch.revoke
                        );
                        active_jobs.insert(key.clone());
                        if sent_jobs.contains(&key) {
                            continue;
                        }
                        let markdown = store.job_instructions(&dispatch.run.snapshot)?;
                        send(
                            &mut *input.lock().unwrap(),
                            json!({"kind":"job_dispatch","dispatch":dispatch,"markdown":markdown}),
                        )?;
                        sent_jobs.insert(key);
                    }
                    sent_jobs.retain(|key| active_jobs.contains(key));
                }
                send(
                    &mut *input.lock().unwrap(),
                    json!({"kind":"ping","secrets_machines":crate::secrets::open_at(&self.ctx.path)?.machines()?,"global_utilities":super::global_utilities::desired(&self.ctx, host)?}),
                )?;
                last_ping = Instant::now();
            }
            if let Some(github) = &github {
                for done in github.drain() {
                    send(
                        &mut *input.lock().unwrap(),
                        super::github_reads::frame(&done.id, &done.response)?,
                    )?;
                }
            }
            if last_received.lock().unwrap().elapsed() > Duration::from_secs(15) {
                return Err("Companion heartbeat timed out".into());
            }
            let mut message = match rx.try_recv() {
                Ok(result) => result?.ok_or_else(|| {
                    invalid(&format!(
                        "Companion connection closed: {}",
                        tail.lock()
                            .unwrap()
                            .iter()
                            .cloned()
                            .collect::<Vec<_>>()
                            .join("\n")
                    ))
                })?,
                Err(mpsc::TryRecvError::Empty) => {
                    // Peer frames and completed GitHub reads unpark this
                    // thread. Keep the idle control cadence without delaying
                    // ready replies until a receive timeout; unpark tokens
                    // prevent a wake from being lost between try_recv/park.
                    std::thread::park_timeout(Duration::from_millis(250));
                    continue;
                }
                Err(_) => return Err("Companion reader exited".into()),
            };
            if message["version"] != 1 {
                return Err(invalid("Protocol version mismatch"));
            }
            match message["kind"].as_str() {
                Some("sync_config_ack") => {
                    if let Some(error) = message.get("error") {
                        self.update(host, json!({"peer_sync_error":error}))?;
                    } else {
                        let result = &message["result"];
                        if !result["identity"].is_null() {
                            super::peer_sync::accept_identity(&result["identity"], node)?;
                            self.update(host, json!({"peer_sync_identity":result["identity"]}))?;
                        }
                        peer_sync_revision = result["revision"].clone();
                        self.update(host, json!({"peer_sync_error":null}))?;
                    }
                }
                Some("github_read" | "github_cancel") => {
                    let github = github
                        .as_ref()
                        .ok_or_else(|| invalid("GitHub relay capability was not negotiated"))?;
                    if let Some(reply) = github.receive(&message)? {
                        send(&mut *input.lock().unwrap(), reply)?;
                    }
                }
                Some("authority_request") => {
                    send(
                        &mut *input.lock().unwrap(),
                        self.authority_request(node, &message)?,
                    )?;
                }
                Some("heartbeat") => {
                    let mut pressure = message["pressure"].clone();
                    if pressure.is_object() {
                        pressure["observed_at"] = json!(now());
                    }
                    self.update(host, json!({"pressure":pressure}))?;
                    self.update(host, json!({"utility_error":message["utility_error"],"secrets_error":message["secrets_error"]}))?;
                    history.receive(&mut message, incremental_history)?;
                    if hello["capabilities"]["job_execution"] == true {
                        self.update(host, json!({"jobs":message["jobs"]}))?;
                        let store = crate::issues::Store::open(&self.ctx.path)?;
                        for value in message["job_reports"].as_array().into_iter().flatten() {
                            let report: crate::jobs::execution::Report =
                                serde_json::from_value(value.clone())?;
                            if store.accept_job_report(node, &report)? {
                                send(
                                    &mut *input.lock().unwrap(),
                                    json!({"kind":"job_ack","report":report}),
                                )?;
                            }
                        }
                    }
                    workers = self.local_config(
                        host,
                        message["local_config"]
                            .as_array()
                            .map(Vec::as_slice)
                            .unwrap_or(&[]),
                        &self.configured(host, &workers)?,
                    )?;
                    let (payload, receipts, signals) =
                        self.heartbeat_pull(&self.ctx.db()?, host, node, &workers, &message)?;
                    if super::archive::requires_support(&payload)?
                        && hello["capabilities"]["issue_archives"] != true
                    {
                        return Err(invalid(
                            "Companion needs upgrading to receive archived issues; no archive manifest was sent",
                        ));
                    }
                    if !payload.is_null() {
                        pull::send_pull(
                            &mut *input.lock().unwrap(),
                            payload,
                            receipts,
                            hello["capabilities"]["pull_gzip_chunks"] == true,
                        )?;
                    }
                    self.update(host,json!({"workers":message["workers"],"chief_ownership":message["chief_ownership"],"pending":message["pending"],"conflicts":message["conflicts"],"applied_revision":message["revision"],"last_sync":message["sync"]["last_exchange"],"sync":message["sync"],"sync_observed_at":now(),"peer_sync":message["peer_sync"]}))?;
                    self.reconcile_chief_ownership()?;
                    let active = message["workers"]
                        .as_array()
                        .into_iter()
                        .flatten()
                        .filter_map(|w| w["active"].as_u64())
                        .sum::<u64>();
                    self.event(
                        host,
                        "heartbeat",
                        &format!(
                            "{active} active sessions; {} outgoing changes",
                            message["pending"]
                        ),
                    );
                    for pending in signals {
                        send(
                            &mut *input.lock().unwrap(),
                            json!({"kind":"signal","id":pending["id"],"worker":pending["worker"],"signal":pending["signal"],"created_at":pending["created_at"]}),
                        )?;
                    }
                    let current = self.configured(host, &workers)?;
                    let current_projects = super::projects::desired(&self.ctx, host)?;
                    let updated =
                        super::projects::revision(&self.ctx.node, &current, &current_projects);
                    let current_browser = super::browser::enabled(&self.ctx, host)?;
                    if current_browser != browser || updated != revision
                        || self.machine(host)["project_retries"]
                            .as_object()
                            .is_some_and(|r| !r.is_empty())
                        || !self.machine(host)["configuration_error"].is_null()
                        || self.machine(host)["database_errors"]["configure"].is_string()
                        || message["local_config"]
                            .as_array()
                            .is_some_and(|changes| !changes.is_empty())
                    {
                        browser = current_browser;
                        workers = current;
                        projects = current_projects;
                        revision = updated;
                        send(
                            &mut *input.lock().unwrap(),
                            json!({"kind":"configure","browser":browser,"worker_history_v1":incremental_history,"project_retries":self.machine(host)["project_retries"],"declarative":configuration::is_yaml(&self.ctx.desired),"capabilities":authority::capabilities(),"build":Context::running_build(),"controller":self.ctx.node,"revision":revision,"workers":workers,"projects":projects,"configuration_receipts":control::configuration_receipts(&message["local_config"])}),
                        )?;
                        self.update(
                            host,
                            json!({"desired_workers":workers,"desired_revision":revision}),
                        )?;
                    }
                }
                Some("utility") => self.utility_reply(host, &message),
                Some("conversation" | "takeover" | "broadcast_delivery" | "agent_session") => {
                    self.remote_reply(host, &message)
                }
                Some("ack") => {
                    self.database_observation(host, &message)?;
                    if let Some(checkouts) = message.get("project_checkouts") {
                        self.update(host, json!({"project_checkouts":checkouts}))?;
                    }
                    if let Some(ack) = message.get("signal") {
                        replica::execute(
                            &self.ctx.db()?,
                            "UPDATE fleet_signals SET state=?,result=? WHERE id=?",
                            &[
                                ack["state"].clone(),
                                json!(ack.to_string()),
                                ack["id"].clone(),
                            ],
                        )?;
                        self.event(host, "signal", &ack.to_string());
                    }
                    if let Some(revision) = message.get("revision") {
                        self.update(
                            host,
                            json!({"applied_revision":revision,"configuration_error":null}),
                        )?;
                    }
                    self.ack_project_retries(host, &message["project_retries"])?;
                    if let Some(error) = message.get("configuration_error") {
                        self.update(host, json!({"configuration_error":error}))?;
                        self.event(
                            host,
                            "configuration",
                            error.as_str().unwrap_or("Configuration error"),
                        );
                    }
                }
                _ => return Err(invalid("Unknown companion message")),
            }
        }
        Ok(())
    }
    fn schedule_deploy(self: &Arc<Self>, host: &str) {
        {
            let mut state = self.state.lock().unwrap();
            if state.deploying {
                return;
            }
            state.deploying = true;
        }
        let app = self.clone();
        let host = host.to_owned();
        std::thread::spawn(move || {
            let result = app.deploy(&host);
            if let Err(e) = result {
                let _=app.update(&host,json!({"deployment":"failed","deployment_error":e.to_string(),"retry_deploy_at":now()+60.0}));
                app.event(&host, "deployment", &e.to_string());
            }
            app.state.lock().unwrap().deploying = false;
        });
    }
    fn deploy(&self, host: &str) -> Result<()> {
        let desired = self.state.lock().unwrap().desired_build.clone();
        let desired = desired
            .as_str()
            .filter(|build| !build.is_empty())
            .ok_or_else(|| invalid("No desired published build for deployment"))?;
        // A remembered hello belongs to the previous transport during reconnect.
        // Retire only the confirmed obsolete connection present at admission.
        let obsolete_transport = {
            let state = self.state.lock().unwrap();
            let machine = state.machines.get(host);
            machine
                .filter(|m| m["state"] == "connected")
                .and_then(|m| m["build"].as_str())
                .filter(|build| !build.contains(&format!("build {desired})")))
                .and_then(|_| state.connections.get(host).map(|(pid, _)| *pid))
        };
        self.update(host, json!({"deployment":"updating"}))?;
        self.event(host, "deployment", "Installing desired software");
        let mut command = Command::new(&self.ctx.binary);
        command.args(["upgrade", "--json", "--wait"]);
        if host == "local" {
            command.arg("--local-only");
        } else {
            command.args(["--host", host]);
        }
        // Remembered checkouts are locations, never implicit development opt-ins.
        let output = output_timeout(command, Duration::from_secs(1200))?;
        let report: Value = serde_json::from_slice(&output.stdout).unwrap_or(json!({}));
        let target = report["machines"]
            .as_array()
            .into_iter()
            .flatten()
            .find(|m| m["host"] == host);
        if !target.is_some_and(|m| matches!(m["status"].as_str(), Some("current" | "updated"))) {
            return Err(target
                .and_then(|m| m["error"].as_str())
                .unwrap_or("Software deployment failed")
                .to_owned()
                .into());
        }
        let target = target.unwrap();
        let source = &report["source"];
        let verified = &target["verified"];
        let final_installation = &target["final_installation"];
        let receipt_source = &verified["receipt"]["source"];
        // A successful installer report may describe a different fetched release,
        // or one superseded by a concurrent rollout. Neither is convergence.
        if report["build"] != desired
            || source["build"] != desired
            || source["kind"] != "main"
            || source["commit"]
                .as_str()
                .is_none_or(|commit| commit.is_empty())
            || target["build"] != desired
            || verified["build"] != desired
            || verified != final_installation
            || ["kind", "repository", "commit", "build"]
                .iter()
                .any(|key| source[*key] != receipt_source[*key])
            || !target["error"].is_null()
        {
            return Err(invalid(&format!(
                "Software deployment did not verify desired published build {desired}; reported {}",
                report["build"]
            )));
        }
        self.update(
            host,
            json!({"deployment":"current","installed_build":desired,"deployment_error":null,"retry_deploy_at":null}),
        )?;
        self.event(host, "deployment", "Software deployment complete");
        let state = self.state.lock().unwrap();
        let matching_transport = state
            .machines
            .get(host)
            .and_then(|machine| machine["build"].as_str())
            .is_some_and(|build| build.contains(&format!("build {desired})")));
        if !matching_transport
            && let Some((pid, _)) = state.connections.get(host)
            && Some(*pid) == obsolete_transport
        {
            unsafe { libc::kill(*pid as i32, libc::SIGTERM) };
        }
        Ok(())
    }
    fn tick(self: &Arc<Self>) -> Result<()> {
        // A newer installer can migrate the store while this process still has
        // the old schema code loaded. Check before any reconciliation so that
        // incompatible database work cannot prevent the service manager reload.
        if std::env::var("HEY_BOSS_FLEET_SUPERVISED").as_deref() == Ok("1")
            && self.ctx.build()? != self.state.lock().unwrap().build
        {
            self.event(
                "local",
                "deployment",
                "Supervisor reloading updated software",
            );
            self.ctx
                .stop
                .store(true, std::sync::atomic::Ordering::Release);
            return Ok(());
        }
        // Configuration failures are recoverable; an incompatible store is not.
        drop(crate::issues::Store::open(&self.ctx.path)?);
        let hosts = self.ctx.inventory()?;
        let browser_error = crate::browser_lab::configure(&self.ctx.home,&self.ctx.state,&self.ctx.binary,super::browser::enabled(&self.ctx,"local")?).err().map(|e|e.to_string());
        self.update("local",json!({"browser_error":browser_error}))?;
        let secrets_error = crate::secrets::sync_machines(&self.ctx.path, &[])
            .err()
            .map(|e| e.to_string());
        self.update("local", json!({"secrets_error":secrets_error}))?;
        let utility_error = super::global_utilities::desired(&self.ctx, "local")
            .map(|names| super::global_utilities::apply(&self.ctx, &names))
            .unwrap_or_else(|error| json!(error.to_string()));
        self.update("local", json!({"utility_error":utility_error}))?;
        let Some(worker_configuration) = self.ctx.lock("fleet-worker-control.lock", false)? else {
            return Ok(());
        };
        let desired = if configuration::is_yaml(&self.ctx.desired) {
            configuration::load(&self.ctx)?["runtime"]["machines"]["local"]
                .get("workers")
                .cloned()
                .unwrap_or(json!([]))
        } else {
            let _configuration = self.configuration.lock().unwrap();
            let mut saved = self.ctx.read_json(&self.ctx.desired, json!({}))?;
            let desired = configuration::legacy_local_workers(&self.ctx, &saved)?;
            if saved["machines"]["local"]["workers"] != desired {
                saved["machines"]["local"]["workers"] = desired.clone();
                self.ctx.atomic_json(&self.ctx.desired, &saved)?;
            }
            desired
        };
        let projects = super::projects::desired(&self.ctx, "local")?;
        let revision = super::projects::revision(&self.ctx.node, &desired, &projects);
        let retiring: Vec<_> = desired
            .as_array()
            .unwrap()
            .iter()
            .filter(|w| matches!(w["intent"].as_str(), Some("drain" | "stop")))
            .cloned()
            .collect();
        let retries = self.machine("local")["project_retries"].clone();
        super::projects::retry(&self.ctx, &retries)?;
        let prepared = super::projects::prepare(&self.ctx, &projects, &desired);
        self.ack_project_retries("local", &retries)?;
        let (desired, failures) = match prepared {
            Ok(workers) => {
                let failures = control::configure_workers(&self.ctx, workers.as_array().unwrap())?;
                (workers, failures)
            }
            Err(error) => {
                let mut failures = control::apply_workers_locked(&self.ctx, &retiring)?;
                failures.push(error.to_string());
                (desired, failures)
            }
        };
        let mut main = json!({"role":"controller","workers":desired,"projects":projects,"declarative":configuration::is_yaml(&self.ctx.desired),"revision":revision});
        if !failures.is_empty() {
            self.event("local", "configuration", &failures.join("; "));
            main["revision"] = Value::Null;
            main["error"] = json!(failures.join("; "));
        }
        self.ctx
            .atomic_json(&self.ctx.state.join("fleet-main.json"), &main)?;
        drop(worker_configuration);
        if failures.is_empty() {
            control::reconcile(&self.ctx, &main)?;
        }
        replica::prune_journal(&self.ctx.db()?)?;
        for pending in replica::rows(
            &self.ctx.db()?,
            "SELECT * FROM fleet_signals WHERE host='local' AND state IN ('pending','stopping','starting') ORDER BY created_at",
            &[],
        )? {
            match control::apply_signal(&self.ctx, &pending) {
                Ok(receipt) => self.event("local", "signal", &receipt.to_string()),
                Err(e) => self.event("local", "signal", &format!("{}: {e}", pending["id"])),
            }
        }
        let source_path = self.ctx.state.join("upgrade-source");
        self.ctx.protect_file(&source_path)?;
        self.ctx
            .protect_file(&self.ctx.state.join("upgrade-receipt.json"))?;
        if let Ok(source) = std::fs::read_to_string(source_path)
            && !super::context::development_install_active(
                &self.ctx.state,
                std::path::Path::new(source.trim()),
                &self.ctx.build()?,
            )?
        {
            {
                let fingerprint =
                    super::context::published_source_build(std::path::Path::new(source.trim()))?;
                let build = &json!(fingerprint);
                self.state.lock().unwrap().desired_build = build.clone();
                let db = self.ctx.db()?;
                let previous = replica::state_get(&db, "desired_build", Value::Null)?;
                replica::state_set(&db, "desired_build", build)?;
                if !previous.is_null() && previous != *build {
                    self.event(
                        "local",
                        "deployment",
                        "Published main changed; automatic deployment scheduled",
                    );
                }
                let needle = format!(
                    "build {})",
                    build
                        .as_str()
                        .ok_or_else(|| invalid("Invalid desired build"))?
                );
                let startup = self.state.lock().unwrap().build.clone();
                if !startup.contains(&needle)
                    && self.machine("local")["retry_deploy_at"]
                        .as_f64()
                        .unwrap_or(0.0)
                        <= now()
                {
                    self.schedule_deploy("local");
                }
                for entry in &hosts {
                    let host = entry["host"].as_str().unwrap();
                    let m = self.machine(host);
                    if let Some(installed) = m["build"].as_str() {
                        if installed.contains(&needle)
                            || (m["state"] != "connected" && m["installed_build"] == *build)
                        {
                            if m["deployment"] != "current" || !m["deployment_error"].is_null() {
                                self.update(
                                    host,
                                    json!({"deployment":"current","deployment_error":null}),
                                )?;
                            }
                        } else if m["deployment"] != "updating"
                            && m["retry_deploy_at"].as_f64().unwrap_or(0.0) <= now()
                        {
                            self.update(host, json!({"deployment":"outdated"}))?;
                        }
                    }
                }
            }
            for entry in &hosts {
                let host = entry["host"].as_str().unwrap();
                if self.machine(host)["deployment"] == "outdated" {
                    self.schedule_deploy(host);
                }
            }
        }
        Ok(())
    }
    fn scheduler(self: Arc<Self>) {
        let mut threads = BTreeMap::new();
        while !self.ctx.stopped() {
            match self.ctx.inventory() {
                Ok(hosts) => self.start_connections(&hosts, &mut threads),
                Err(e) => self.event("local", "error", &e.to_string()),
            }
            self.ctx.wait(Duration::from_secs(5));
        }
    }
    fn start_connections(
        self: &Arc<Self>,
        hosts: &[Value],
        threads: &mut BTreeMap<String, std::thread::JoinHandle<()>>,
    ) {
        for entry in hosts {
            let host = entry["host"].as_str().unwrap();
            if threads.get(host).is_none_or(|t| t.is_finished()) {
                let app = self.clone();
                let host = host.to_owned();
                threads.insert(
                    host.clone(),
                    std::thread::spawn(move || app.connection(host)),
                );
            }
        }
    }
    fn observe_local(&self) -> Result<()> {
        // Sampling is independent of worker/database health and never writes SQLite.
        let pressure = crate::health::pressure::sample();
        self.state.lock().unwrap().pressure = pressure;
        // Read acknowledgment before worker state: a revoked worker cannot
        // start between the status observation and this acknowledgment.
        let chief_ownership = crate::chief_ownership::read(&self.ctx.db()?)?;
        let observed = self.ctx.workers()?;
        {
            let mut state = self.state.lock().unwrap();
            state.local = observed;
            state.chief_ownership = chief_ownership;
            // Advance only after a successful fresh collection, never for a
            // timer tick or a failed observation.
            state.local_updated = now();
        }
        self.reconcile_chief_ownership()?;
        self.event("local", "heartbeat", "Worker state refreshed");
        Ok(())
    }
    fn reconcile_chief_ownership(&self) -> Result<()> {
        let db = self.ctx.db()?;
        crate::chief_ownership::reconcile(&db)?;
        crate::chief_ownership::stop_unassigned(&db)?;
        Ok(())
    }
    fn observer(self: Arc<Self>) {
        while !self.ctx.stopped() {
            if let Err(e) = self.observe_local() {
                self.event("local", "error", &e.to_string());
            }
            self.ctx.wait(Duration::from_secs(5));
        }
    }
    fn jobs(self: Arc<Self>) {
        while !self.ctx.stopped() {
            let result = (|| -> Result<()> {
                let capability = super::jobs::capability(&self.ctx)?;
                self.update("local", json!({"jobs":capability}))?;
                let mut machines = self
                    .state
                    .lock()
                    .unwrap()
                    .machines
                    .values()
                    .filter(|m| m["host"] != "local")
                    .cloned()
                    .collect::<Vec<_>>();
                machines.insert(0,json!({"node":self.ctx.node,"state":"connected","heartbeat":now(),"jobs":capability}));
                super::jobs::schedule(&self.ctx, &machines)?;
                super::jobs::reconcile(&self.ctx)
            })();
            if let Err(error) = result {
                self.event("local", "jobs", &error.to_string());
            }
            self.ctx.wait(Duration::from_secs(1));
        }
    }
    fn maintenance(self: Arc<Self>) {
        while !self.ctx.stopped() {
            if let Err(e) = self.tick() {
                self.event("local", "error", &e.to_string());
            }
            if self.ctx.stopped() {
                break;
            }
            if let Err(e) = self.save_machines() {
                self.event("local", "error", &e.to_string());
            }
            self.ctx.wait(Duration::from_secs(5));
        }
    }
    fn issue_numbers(&self, node: &str, value: &Value) -> crate::issues::Result<Value> {
        let project: crate::issues::Project = serde_json::from_value(value["project"].clone())?;
        let next = value["next"]
            .as_i64()
            .filter(|n| *n > 0)
            .ok_or_else(|| crate::issues::Error::invalid("Invalid next issue number"))?;
        let project =
            crate::issues::Store::open(&self.ctx.path)?.notification_project(&project, None)?;
        let result = (|| -> Result<Value> {
            let mut db = self.ctx.db()?;
            let range = replica::reserve_numbers(&mut db, node, &project.id, next)?;
            Ok(json!({"ok":true,"project":project,"range":range}))
        })();
        result.map_err(|e| crate::issues::Error::new("fleet_error", e.to_string()))
    }

    fn authority_request(&self, node: &str, message: &Value) -> Result<Value> {
        let result = (if message["request"]["kind"] == "issue_numbers" {
            self.issue_numbers(node, &message["request"])
        } else {
            self.authoritative(&message["request"])
        })
        .unwrap_or_else(authority::failure);
        authority::response(&message["id"], result)
    }

    fn authoritative(&self, value: &Value) -> crate::issues::Result<Value> {
        match value["kind"].as_str() {
            Some("browser") => self.browser_request(value).map_err(|e|crate::issues::Error::new("browser_unavailable",e.to_string())),
            Some("agent_session") => self.agent_session(value).map_err(|e| {
                e.downcast_ref::<crate::issues::Error>()
                    .cloned()
                    .unwrap_or_else(|| crate::issues::Error::new("fleet_error", e.to_string()))
            }),
            Some("utils_resolve" | "utils_start" | "utils_poll") => self
                .utility_request(value)
                .map_err(|e| crate::issues::Error::new("fleet_error", e.to_string())),
            Some("issue_archive") => {
                let key = value["key"]
                    .as_str()
                    .ok_or_else(|| crate::issues::Error::invalid("Missing archive key"))?;
                let project = value["project"]
                    .as_str()
                    .ok_or_else(|| crate::issues::Error::invalid("Missing archive project"))?;
                let number = value["number"]
                    .as_i64()
                    .ok_or_else(|| crate::issues::Error::invalid("Missing archive issue number"))?;
                let db = self
                    .ctx
                    .db()
                    .map_err(|e| crate::issues::Error::new("fleet_error", e.to_string()))?;
                crate::issues::archive::transfer::export_page(
                    &db,
                    key,
                    project,
                    number,
                    &value["cursor"],
                )
            }
            Some("issue_metadata") => {
                let request: crate::issues::Request =
                    serde_json::from_value(value["request"].clone())?;
                crate::issues::Store::open(&self.ctx.path)?.execute_supervisor(&request)
            }
            Some("resource") => {
                let request: crate::issues::Request =
                    serde_json::from_value(value["request"].clone())?;
                if !matches!(
                    request.operation,
                    crate::issues::Operation::Job { .. }
                        | crate::issues::Operation::Artifact { .. }
                        | crate::issues::Operation::Attachment { .. }
                        | crate::issues::Operation::AddCommit { .. }
                        | crate::issues::Operation::RemoveCommit { .. }
                        | crate::issues::Operation::Shelf { .. }
                        | crate::issues::Operation::CodeReview { .. }
                        | crate::issues::Operation::CommitReview { .. }
                ) && !matches!(&request.operation, crate::issues::Operation::Create { attachments, .. } if !attachments.is_empty())
                {
                    return Err(crate::issues::Error::invalid(
                        "Only jobs, artifacts, attachments and commit reviews use the authority relay",
                    ));
                }
                crate::issues::Store::open(&self.ctx.path)?.execute(&request)
            }
            Some("status") => self
                .status_request(value)
                .map_err(|e| crate::issues::Error::new("fleet_error", e.to_string())),
            Some("overview") => self
                .overview()
                .map_err(|e| crate::issues::Error::new("fleet_error", e.to_string())),
            Some("broadcast") => self
                .broadcast(value)
                .map_err(|e| crate::issues::Error::new("fleet_error", e.to_string())),
            Some("configuration") => self
                .configuration_request(value)
                .map_err(|e| crate::issues::Error::new("fleet_error", e.to_string())),
            Some("chief_run") => self
                .chief_run(value)
                .map_err(|e| crate::issues::Error::new("fleet_error", e.to_string())),
            Some("worker_signal") => self
                .signal(value)
                .map_err(|e| crate::issues::Error::new("fleet_error", e.to_string())),
            _ => Err(crate::issues::Error::invalid(
                "Unsupported authority request",
            )),
        }
    }

    fn handle(&self, mut stream: UnixStream) -> Result<()> {
        // macOS accepted sockets inherit the listener's nonblocking mode.
        // Blocking writes with the existing timeout must send the whole frame.
        stream.set_nonblocking(false)?;
        stream.set_read_timeout(Some(Duration::from_secs(15)))?;
        stream.set_write_timeout(Some(Duration::from_secs(15)))?;
        let request = read_frame(&mut BufReader::new(stream.try_clone()?))?
            .ok_or_else(|| invalid("Missing supervisor request"))?;
        if request["kind"] == "subscribe" {
            let mut cursor = request["after"].as_u64().unwrap_or(0);
            stream.write_all(b"retry: 2000\nevent: connected\ndata: {}\n\n")?;
            stream.flush()?;
            while !self.ctx.stopped() {
                let events = self
                    .state
                    .lock()
                    .unwrap()
                    .events
                    .iter()
                    .filter(|e| e["id"].as_u64().unwrap() > cursor)
                    .cloned()
                    .collect::<Vec<_>>();
                if events.is_empty() {
                    stream.write_all(b": heartbeat\n\n")?;
                }
                for event in events {
                    writeln!(stream, "id: {}\ndata: {}\n", event["id"], event)?;
                    cursor = event["id"].as_u64().unwrap();
                }
                stream.flush()?;
                self.ctx.wait(Duration::from_secs(1));
            }
            return Ok(());
        }
        let result = match request["kind"].as_str() {
            Some("utils_resolve" | "utils_start" | "utils_poll") => self.utility_request(&request),
            Some("status") => self.status_request(&request),
            Some("overview") => self.overview(),
            Some("conversation" | "takeover") => self.conversation(&request),
            Some("browser") => self.browser_request(&request),
            Some("agent_session") => self.agent_session(&request),
            Some("broadcast") => self.broadcast(&request),
            Some("signal") => self.signal(&request),
            Some("chief_run") => self.chief_run(&request),
            Some("configuration") => self.configuration_request(&request),
            _ => Err(invalid("Unknown supervisor request")),
        };
        let result = result.unwrap_or_else(|e| json!({"ok":false,"error":e.to_string()}));
        let bytes = match encode_frame(&result, crate::issues::WIRE_LIMIT)? {
            Some(bytes) => bytes,
            None => serde_json::to_vec(
                &json!({"ok":false,"error":"Supervisor response exceeds 16 MiB"}),
            )?,
        };
        stream.write_all(&bytes)?;
        Ok(())
    }
    fn ack_project_retries(&self, host: &str, completed: &Value) -> Result<()> {
        if completed.as_object().is_none_or(|r| r.is_empty()) {
            return Ok(());
        }
        let _configuration = self.configuration.lock().unwrap();
        let mut pending = self.machine(host)["project_retries"].clone();
        if let Some(pending) = pending.as_object_mut() {
            for (project, token) in completed.as_object().into_iter().flatten() {
                if pending.get(project) == Some(token) {
                    pending.remove(project);
                }
            }
        }
        self.update(host, json!({"project_retries":pending}))
    }
    fn configuration_request(&self, request: &Value) -> Result<Value> {
        let _configuration = self.configuration.lock().unwrap();
        if let Some(host) = request["machine_update"]["host"].as_str()
            && host != "local"
            && !self.ctx.inventory()?.iter().any(|m| m["host"] == host)
        {
            return Err(invalid("Machine is not in the configured inventory"));
        }
        if let Some(retry) = request.get("retry_project") {
            if ["text", "worker_update", "machine_update"]
                .iter()
                .any(|key| request.get(key).is_some())
            {
                return Err(invalid("Choose a retry or configuration edit"));
            }
            let host = retry["host"]
                .as_str()
                .ok_or_else(|| invalid("Choose a machine"))?;
            let project = retry["project"]
                .as_str()
                .ok_or_else(|| invalid("Choose a project"))?;
            let saved = configuration::load(&self.ctx)?;
            if saved["document"]["machines"][host]["projects"]
                .get(project)
                .is_none()
            {
                return Err(invalid("Project is no longer configured on this machine"));
            }
            let mut pending = self.machine(host)["project_retries"].clone();
            if !pending.is_object() {
                pending = json!({});
            }
            pending[project] = json!(id()?);
            self.update(host, json!({"project_retries":pending}))?;
            return Ok(json!({"ok":true}));
        }
        configuration::request(&self.ctx, request)
    }
}
fn overview_worker(worker: &Value, visible: &BTreeSet<String>) -> Value {
    let mut result = Value::Object(
        worker
            .as_object()
            .into_iter()
            .flatten()
            .filter(|(key, _)| !matches!(key.as_str(), "runs" | "chiefs"))
            .map(|(key, value)| (key.clone(), value.clone()))
            .collect(),
    );
    result["runs"] = Value::Array(
        worker["runs"]
            .as_array()
            .into_iter()
            .flatten()
            .filter(|r| visible.contains(r["project_id"].as_str().unwrap_or("")))
            .map(crate::agent_conversations::compact_run)
            .collect(),
    );
    result["chiefs"] = Value::Array(
        worker["chiefs"]
            .as_array()
            .into_iter()
            .flatten()
            .filter(|r| visible.contains(r["project_id"].as_str().unwrap_or("")))
            .map(|r| {
                let mut value = r.clone();
                for key in ["summary", "last_event"] {
                    value[key] = json!(
                        r[key]
                            .as_str()
                            .unwrap_or("")
                            .chars()
                            .take(1000)
                            .collect::<String>()
                    );
                }
                value
            })
            .collect(),
    );
    result
}
fn wait_for_request(listener: &UnixListener) -> std::io::Result<()> {
    let mut descriptor = libc::pollfd {
        fd: listener.as_raw_fd(),
        events: libc::POLLIN,
        revents: 0,
    };
    // Wake immediately for a connection while retaining the stop check's
    // 100 ms bound. Sleeping here delays requests that arrive while idle.
    if unsafe { libc::poll(&mut descriptor, 1, 100) } < 0 {
        let error = std::io::Error::last_os_error();
        if error.kind() != std::io::ErrorKind::Interrupted {
            return Err(error);
        }
    }
    Ok(())
}
pub(super) fn run(ctx: Context) -> Result<()> {
    let _titles = crate::agent_titles::Shutdown(ctx.stop.clone());
    let _models = crate::agent_models::Shutdown(ctx.stop.clone());
    let Some(_lock) = ctx.lock("fleet-controller.lock", false)? else {
        return Err("Fleet supervisor is already running".into());
    };
    let app = Supervisor::new(ctx.clone())?;
    super::distributed::start(ctx.clone(), true);
    super::model_recovery::start(ctx.clone());
    let socket = ctx.state.join("fleet.sock");
    if socket.exists() {
        std::fs::remove_file(&socket)?;
    }
    let listener = UnixListener::bind(&socket)?;
    std::fs::set_permissions(&socket, std::fs::Permissions::from_mode(0o600))?;
    listener.set_nonblocking(true)?;
    let scheduler = app.clone();
    std::thread::spawn(move || scheduler.scheduler());
    let observer = app.clone();
    std::thread::spawn(move || observer.observer());
    let jobs = app.clone();
    std::thread::spawn(move || jobs.jobs());
    let maintenance = app.clone();
    std::thread::spawn(move || maintenance.maintenance());
    let watcher = ctx.clone();
    std::thread::spawn(move || super::directory_jobs::run(watcher));
    let monitor = ctx.clone();
    std::thread::spawn(move || super::pr_monitor::run(monitor));
    while !ctx.stopped() {
        match listener.accept() {
            Ok((stream, _)) => {
                let app = app.clone();
                std::thread::spawn(move || {
                    let _ = app.handle(stream);
                });
            }
            Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => {
                wait_for_request(&listener)?;
            }
            Err(e) => return Err(e.into()),
        }
    }
    std::fs::remove_file(socket)?;
    Ok(())
}
pub(super) fn output_timeout(
    mut command: Command,
    timeout: Duration,
) -> Result<std::process::Output> {
    let mut child = command
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()?;
    let stdout = child.stdout.take().unwrap();
    let stderr = child.stderr.take().unwrap();
    let out = std::thread::spawn(move || {
        let mut bytes = vec![];
        stdout
            .take(crate::issues::WIRE_LIMIT as u64 + 1)
            .read_to_end(&mut bytes)
            .map(|_| bytes)
    });
    let err = std::thread::spawn(move || {
        let mut bytes = vec![];
        stderr
            .take(crate::issues::WIRE_LIMIT as u64 + 1)
            .read_to_end(&mut bytes)
            .map(|_| bytes)
    });
    let deadline = Instant::now() + timeout;
    let status = loop {
        if let Some(status) = child.try_wait()? {
            break status;
        }
        if Instant::now() >= deadline {
            let _ = child.kill();
            let _ = child.wait();
            return Err("Fleet subprocess timed out".into());
        }
        std::thread::sleep(Duration::from_millis(100));
    };
    let stdout = out
        .join()
        .map_err(|_| invalid("Subprocess output reader failed"))??;
    let stderr = err
        .join()
        .map_err(|_| invalid("Subprocess error reader failed"))??;
    if stdout.len() > crate::issues::WIRE_LIMIT || stderr.len() > crate::issues::WIRE_LIMIT {
        return Err(invalid("Fleet subprocess output exceeds limit"));
    }
    Ok(std::process::Output {
        status,
        stdout,
        stderr,
    })
}

fn configuration_base_matches(
    base: &Value,
    current: &str,
    previous: &Value,
    workers: &Value,
) -> bool {
    base.as_str() == Some(current)
        || (base.is_string()
            && previous["desired_workers"] == *workers
            && previous["desired_revision"] == *base)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn browser_routes_to_owning_peer_and_reports_unavailable_servers() {
        let (_directory,mut app)=test_supervisor();
        app.ctx.desired=app.ctx.state.join("fleet.yaml");
        std::fs::write(&app.ctx.desired,"machines: {local: {}, dev: {browser: true}, offline: {browser: true}}\n").unwrap();
        let (outgoing,incoming)=mpsc::sync_channel(4);
        {
            let mut state=app.state.lock().unwrap();
            state.machines.insert("dev".into(),json!({"node":"dev-node","state":"connected","browser_v1":true}));
            state.connections.insert("dev".into(),(1,outgoing));
        }
        let app=Arc::new(app);
        assert!(app.browser_request(&json!({"kind":"browser","host":"local","path":"/sessions"})).is_err());
        let client=app.clone();
        let request=std::thread::spawn(move||client.browser_request(&json!({"kind":"browser","host":"dev","path":"/sessions","method":"POST","body":{"engine":"webkit"}})));
        let message=incoming.recv_timeout(Duration::from_secs(2)).unwrap();
        assert_eq!(message["node_id"],"dev-node");
        assert_eq!(message["body"]["engine"],"webkit");
        app.remote_reply("offline",&json!({"id":message["id"],"result":{"ok":true}}));
        assert!(!request.is_finished());
        app.remote_reply("dev",&json!({"id":message["id"],"result":{"ok":true,"status":201,"body":{"id":"browser-on-dev"}}}));
        assert_eq!(request.join().unwrap().unwrap()["body"]["id"],"browser-on-dev");
        let client=app.clone();
        let list=std::thread::spawn(move||client.browser_request(&json!({"kind":"browser","action":"list"})));
        let message=incoming.recv_timeout(Duration::from_secs(2)).unwrap();
        app.remote_reply("dev",&json!({"id":message["id"],"result":{"ok":true,"status":200,"body":{"sessions":[{"id":"browser-on-dev"}],"engines":["webkit"]}}}));
        let list=list.join().unwrap().unwrap();
        assert_eq!(list["machines"].as_array().unwrap().len(),2);
        assert_eq!(list["machines"][0]["host"],"dev");
        assert_eq!(list["machines"][0]["sessions"][0]["id"],"browser-on-dev");
        assert_eq!(list["machines"][1]["available"],false);
    }

    #[test]
    fn agent_sessions_route_by_machine_without_worker_capacity() {
        let (_directory, app) = test_supervisor();
        let app = Arc::new(app);
        let (outgoing, incoming) = mpsc::sync_channel(2);
        {
            let mut state = app.state.lock().unwrap();
            state.machines.insert(
                "peer-alias".into(),
                json!({
                    "node":"peer-node","state":"connected","agent_sessions_v1":true,"workers":[]
                }),
            );
            state.connections.insert("peer-alias".into(), (1, outgoing));
            // A configured alias must never shadow another machine's node ID.
            state.machines.insert(
                "peer-node".into(),
                json!({"node":"wrong-node","state":"connected","agent_sessions_v1":true}),
            );
        }
        let db = app.ctx.db().unwrap();
        let worker_counts = || {
            db.query_row(
                "SELECT (SELECT count(*) FROM issue_workers), (SELECT count(*) FROM worker_runs)",
                [],
                |row| Ok((row.get::<_, i64>(0)?, row.get::<_, i64>(1)?)),
            )
            .unwrap()
        };
        let before = worker_counts();
        for (host, action) in ["peer-alias", "peer-node"]
            .into_iter()
            .flat_map(|host| ["prompt", "models", "title"].map(move |action| (host, action)))
        {
            let request = if action == "title" {
                json!({"kind":"agent_session","host":host,"action":"title","threadId":"chat","text":"First message","projectTitle":"Project"})
            } else if action == "models" {
                json!({"kind":"agent_session","host":host,"action":"models","provider":"codex","cwd":"/srv/repo","configured":[{"id":"private-model"}]})
            } else {
                json!({"kind":"agent_session","host":host,"session":"stable-session", "action":"prompt","request_id":"stable-command","text":"hello"})
            };
            let sent = request.clone();
            let client_app = app.clone();
            let client = std::thread::spawn(move || client_app.authoritative(&sent));
            let mut forwarded = incoming.recv_timeout(Duration::from_secs(2)).unwrap();
            let correlation = forwarded.as_object_mut().unwrap().remove("id").unwrap();
            assert_eq!(
                forwarded
                    .as_object_mut()
                    .unwrap()
                    .remove("node_id")
                    .unwrap(),
                "peer-node"
            );
            assert_eq!(forwarded, request);
            let result = if action == "title" {
                json!({"ok":true,"node_id":"peer-node","pending":true})
            } else if action == "models" {
                json!({"ok":true,"node_id":"peer-node","provider":"codex","cwd":"/srv/repo","pending":true,"catalog":null})
            } else {
                json!({"ok":true,"session":"stable-session","receipt":{"request_id":"stable-command","status":"queued"}})
            };
            app.remote_reply(
                "another-peer",
                &json!({"id":correlation,"result":{"ok":false}}),
            );
            assert!(!client.is_finished());
            app.remote_reply("peer-alias", &json!({"id":correlation,"result":result}));
            assert_eq!(client.join().unwrap().unwrap(), result);
            assert_eq!(worker_counts(), before);
            assert!(app.state.lock().unwrap().local.is_empty());
        }
    }

    #[test]
    fn agent_sessions_refuse_disconnected_and_legacy_hosts_without_fallback() {
        let (_directory, app) = test_supervisor();
        let request = json!({"kind":"agent_session","host":"peer","session":"never-local","action":"inspect"});
        assert!(
            app.agent_session(&request)
                .unwrap_err()
                .to_string()
                .contains("no local fallback")
        );
        let (outgoing, incoming) = mpsc::sync_channel(1);
        {
            let mut state = app.state.lock().unwrap();
            state.machines.insert(
                "peer".into(),
                json!({"node":"peer-node","state":"connected","workers":[]}),
            );
            state.connections.insert("peer".into(), (1, outgoing));
        }
        let error = app.authoritative(&request).unwrap_err();
        assert_eq!(error.code, "fleet_capability_unsupported");
        assert!(error.message.contains("agent_sessions_v1"));
        assert!(incoming.try_recv().is_err());
        app.state.lock().unwrap().connections.remove("peer");
        assert!(
            app.agent_session(&request)
                .unwrap_err()
                .to_string()
                .contains("disconnected")
        );
    }

    #[test]
    fn agent_sessions_recheck_owner_identity_when_dispatching() {
        let (_directory, app) = test_supervisor();
        let (outgoing, incoming) = mpsc::sync_channel(1);
        {
            let mut state = app.state.lock().unwrap();
            state.machines.insert(
                "alias".into(),
                json!({"node":"replacement-node","state":"connected","agent_sessions_v1":true}),
            );
            state.connections.insert("alias".into(), (1, outgoing));
        }
        let error = app.remote_request("alias",json!({"kind":"agent_session","node_id":"original-node","session":"chat","action":"prompt","request_id":"once","text":"hello"})).unwrap_err();
        assert!(error.to_string().contains("Nothing was sent"));
        assert!(incoming.try_recv().is_err());
        assert!(app.state.lock().unwrap().waiters.is_empty());
    }

    #[test]
    fn database_waits_preserve_workers_and_sync_evidence_until_each_operation_recovers() {
        let (_directory, app) = test_supervisor();
        let worker = json!({"id":"productive","pid":123,"active":1,"runs":[{"id":"run"}]});
        app.update(
            "peer",
            json!({"state":"connected","workers":[worker],"last_sync":42,"applied_revision":"old"}),
        )
        .unwrap();
        for operation in ["configure", "pull", "heartbeat"] {
            app.database_observation(
                "peer",
                &json!({"database_operation":operation,"database_error":"writer queue timed out"}),
            )
            .unwrap();
        }
        app.database_observation(
            "peer",
            &json!({"database_operation":"heartbeat","database_error":null}),
        )
        .unwrap();
        let machine = app.machine("peer");
        assert_eq!(machine["state"], "connected");
        assert_eq!(machine["workers"], json!([worker]));
        assert_eq!(machine["last_sync"], 42);
        assert_eq!(machine["applied_revision"], "old");
        assert_eq!(machine["database_errors"].as_object().unwrap().len(), 2);
        let status = app.status_request(&json!({"view":"summary"})).unwrap();
        let compact = status["machines"]
            .as_array()
            .unwrap()
            .iter()
            .find(|m| m["host"] == "peer")
            .unwrap();
        assert_eq!(compact["database_errors"], machine["database_errors"]);
        for operation in ["configure", "pull"] {
            app.database_observation(
                "peer",
                &json!({"database_operation":operation,"database_error":null}),
            )
            .unwrap();
        }
        assert!(
            app.machine("peer")["database_errors"]
                .as_object()
                .unwrap()
                .is_empty()
        );
    }

    #[test]
    fn distributed_cutover_rejects_old_peers_before_importing_their_rows() {
        let (_directory, app) = test_supervisor();
        let app = Arc::new(app);
        app.ctx
            .db()
            .unwrap()
            .execute("UPDATE fleet_meta SET role='peer'", [])
            .unwrap();
        let hello = json!({"version":1,"kind":"hello","node":"old-peer","projects":[{"id":"unexpected","name":"Unexpected"}]});
        let script = format!("printf '%s\\n' '{hello}'; cat >/dev/null");
        let mut child = TestTransport(
            Command::new("sh")
                .args(["-c", &script])
                .stdin(Stdio::piped())
                .stdout(Stdio::piped())
                .stderr(Stdio::piped())
                .spawn()
                .unwrap(),
        );
        let error = app
            .channel_inner("old-peer", &mut child.0)
            .unwrap_err()
            .to_string();
        assert!(error.contains("must be upgraded"), "{error}");
        assert_eq!(
            app.ctx
                .db()
                .unwrap()
                .query_row(
                    "SELECT count(*) FROM projects WHERE id='unexpected'",
                    [],
                    |r| r.get::<_, i64>(0)
                )
                .unwrap(),
            0
        );
    }

    #[test]
    fn distributed_cutover_fences_legacy_mutations_in_both_transition_orders() {
        let (_directory, app) = test_supervisor();
        let db = app.ctx.db().unwrap();
        for (role, remote_active) in [("controller", true), ("peer", false)] {
            db.execute("UPDATE fleet_meta SET role=?1", [role]).unwrap();
            // A malformed legacy mutation would fail if it reached the importer.
            let (pull, receipts, _) = app.heartbeat_pull(&db, "peer", "peer", &json!([]),
                &json!({"distributed_active":remote_active,"changes":[{"invalid":"stale legacy mutation"}]})).unwrap();
            assert!(pull.is_null());
            assert!(receipts.is_empty());
        }
    }

    #[test]
    fn utility_and_agent_sessions_roundtrips_survive_a_blocked_sync_handler() {
        let (_directory, mut app) = test_supervisor();
        app.ctx.desired = app.ctx.state.join("fleet.yaml");
        std::fs::write(&app.ctx.desired, "machines: {peer: {workers: []}}\nutils: {fast: {command: 'printf fast', destination: peer}}\n").unwrap();
        let app = Arc::new(app);
        let hello = json!({"version":1,"kind":"hello","node":"peer","hostname":"peer","build":"test","projects":[],"workers":[],"local_config":[],"capabilities":{"utils_v1":true,"agent_sessions_v1":true}});
        let heartbeat = json!({"version":1,"kind":"heartbeat","workers":[],"changes":[],"local_config":[{"local_revision":0}],"pending":0,"conflicts":0});
        let script = format!(
            r#"printf '%s\n' '{hello}'
while IFS= read -r line; do
    case "$line" in
        *'"kind":"utility"'*)
            printf '%s\n' '{heartbeat}'
            run_id=$(printf '%s\n' "$line" | sed -n 's/.*"id":"\([^"]*\)".*/\1/p')
            printf '{{"version":1,"kind":"utility","id":"%s","result":{{"ok":true,"done":true,"code":0,"stdout":"ZmFzdA==","stderr":""}}}}\n' "$run_id"
            ;;
        *'"kind":"agent_session"'*)
            correlation=$(printf '%s\n' "$line" | sed -n 's/.*"id":"\([^"]*\)".*/\1/p')
            printf '{{"version":1,"kind":"agent_session","id":"%s","result":{{"ok":true,"session":"chat","events":[],"cursor":0}}}}\n' "$correlation"
            ;;
        *'"kind":"ping"'*) printf '%s\n' '{{"version":1,"kind":"ack","progress":"pull"}}' ;;
    esac
done"#
        );
        let mut child = TestTransport(
            Command::new("sh")
                .args(["-c", &script])
                .stdin(Stdio::piped())
                .stdout(Stdio::piped())
                .stderr(Stdio::piped())
                .spawn()
                .unwrap(),
        );
        let running = app.clone();
        let channel = std::thread::spawn(move || {
            running
                .channel_inner("peer", &mut child.0)
                .map_err(|error| error.to_string())
        });
        let deadline = Instant::now() + Duration::from_secs(5);
        while app.machine("peer")["state"] != "connected" && Instant::now() < deadline {
            std::thread::sleep(Duration::from_millis(10));
        }
        let gate = app.configuration.lock().unwrap();
        let roundtrip = || -> std::result::Result<(), String> {
            let started = app
                .utility_request(&json!({"kind":"utils_start","name":"fast","args":[],"stdin":""}))
                .map_err(|e| e.to_string())?;
            let deadline = Instant::now() + Duration::from_secs(2);
            while Instant::now() < deadline {
                let result = app
                    .utility_request(&json!({"kind":"utils_poll","id":started["id"]}))
                    .map_err(|e| e.to_string())?;
                if result["done"] == true {
                    assert_eq!(
                        crate::utilities::decode(&result["stdout"]).unwrap(),
                        b"fast"
                    );
                    return Ok(());
                }
                std::thread::sleep(Duration::from_millis(10));
            }
            Err("Utility waited for synchronization".into())
        };
        let first = roundtrip();
        let second = roundtrip();
        let chat = app.agent_session(&json!({"kind":"agent_session","host":"peer","session":"chat","action":"events","after":0,"limit":100}));
        // Exceed the normal peer timeout with a real handler held at its mutex.
        std::thread::sleep(Duration::from_secs(16));
        drop(gate);
        std::thread::sleep(Duration::from_millis(200));
        let after_sync = roundtrip();
        app.ctx
            .stop
            .store(true, std::sync::atomic::Ordering::Release);
        let completed = channel.join().unwrap();
        app.state.lock().unwrap().connections.remove("peer");
        assert!(first.is_ok(), "{first:?}");
        assert!(second.is_ok(), "{second:?}");
        assert_eq!(chat.unwrap()["session"], "chat");
        assert!(after_sync.is_ok(), "{after_sync:?}");
        assert!(completed.is_ok(), "{completed:?}");
    }

    #[test]
    fn conflict_repairs_include_dependencies_beyond_the_incremental_batch() {
        let (_directory, app) = test_supervisor();
        let db = app.ctx.db().unwrap();
        db.execute_batch("INSERT INTO projects(id,name,next_number) VALUES('project','Project',2);
            INSERT INTO agents VALUES('human:old','{}',1);
            INSERT INTO issues(project_id,number,title,body,state,created_by,created_at,updated_at,version,labels)
            VALUES('project',1,'Original','','open','human:old',1,1,1,'[]');").unwrap();
        replica::install_capture(&db, "controller", &app.ctx.node).unwrap();
        let peer_path = app.ctx.state.join("peer.db");
        drop(crate::issues::Store::open(&peer_path).unwrap());
        let peer = crate::issues::Store::open_connection(&peer_path).unwrap();
        replica::install_capture(&peer, "agent", "peer").unwrap();
        let initial = replica::snapshot(&db, "peer").unwrap();
        replica::apply_pull(&peer, "peer", &initial, &[]).unwrap();
        let before = replica::rows(&peer, "SELECT * FROM issues", &[])
            .unwrap()
            .remove(0);
        let mut after = before.clone();
        after["title"] = json!("Offline edit");
        for n in 0..310 {
            db.execute(
                "UPDATE agents SET last_seen=? WHERE id='human:old'",
                [n + 2],
            )
            .unwrap();
        }
        db.execute_batch("INSERT INTO agents VALUES('human:new','{}',1);
            UPDATE issues SET assignee='human:new',version=2 WHERE project_id='project' AND number=1;").unwrap();
        let (payload, receipts, _) = app.heartbeat_pull(&db, "peer", "peer", &json!([]),
            &json!({"cursor":initial["cursor"],"watch_deltas":true,"changes":[{"seq":1,"table_name":"issues","before_json":before.to_string(),"after_json":after.to_string()}]})).unwrap();
        assert_eq!(receipts[0]["state"], "conflict");
        assert!(
            payload["cursor"].as_i64().unwrap()
                < replica::snapshot(&db, "peer").unwrap()["cursor"]
                    .as_i64()
                    .unwrap()
        );
        replica::apply_pull(&peer, "peer", &payload, &receipts).unwrap();
        assert_eq!(
            replica::rows(&peer, "SELECT assignee FROM issues", &[]).unwrap()[0]["assignee"],
            "human:new"
        );
        assert!(
            replica::rows(&peer, "PRAGMA foreign_key_check", &[])
                .unwrap()
                .is_empty()
        );
    }

    #[test]
    fn utilities_route_by_config_and_poll_without_blocking_sync() {
        use base64::{Engine, engine::general_purpose::STANDARD};
        let (_directory, mut app) = test_supervisor();
        app.ctx.desired = app.ctx.state.join("fleet.yaml");
        std::fs::write(&app.ctx.desired, "machines: {local: {}, peer: {}}\nutils:\n  echo: {command: cat, destination: local, global: true, global_except: [local]}\n  remote: {command: cat, destination: peer, global: true}\n").unwrap();
        assert_eq!(
            super::super::global_utilities::desired(&app.ctx, "local").unwrap(),
            json!(["remote"])
        );
        assert_eq!(
            super::super::global_utilities::desired(&app.ctx, "peer").unwrap(),
            json!(["echo", "remote"])
        );
        let request = json!({"kind":"utils_start","name":"echo","args":[],"stdin":STANDARD.encode(b"binary\0\xff")});
        let resolved = app
            .authoritative(&json!({"kind":"utils_resolve","name":"echo"}))
            .unwrap();
        assert_eq!(resolved["utility"]["command"], "cat");
        assert!(resolved["utility"].get("global").is_none());
        assert!(resolved["utility"].get("global_except").is_none());
        let started = app.authoritative(&request).unwrap();
        let poll = json!({"kind":"utils_poll","id":started["id"]});
        let deadline = Instant::now() + Duration::from_secs(5);
        loop {
            let result = app.authoritative(&poll).unwrap();
            if result["done"] == true {
                assert_eq!(
                    crate::utilities::decode(&result["stdout"]).unwrap(),
                    b"binary\0\xff"
                );
                break;
            }
            assert!(Instant::now() < deadline);
            std::thread::sleep(Duration::from_millis(10));
        }
        assert!(app.authoritative(&poll).is_err());
        let mut remote = request.clone();
        remote["name"] = json!("remote");
        app.state
            .lock()
            .unwrap()
            .machines
            .insert("peer".into(), json!({"error":"Synchronization failed"}));
        let error = app.authoritative(&remote).unwrap_err().to_string();
        for detail in [
            "remote",
            "peer",
            "disconnected",
            "Synchronization failed",
            "hey-boss fleet setup",
            "safe to retry",
        ] {
            assert!(error.contains(detail), "{error}");
        }
        let mut waiting = remote.clone();
        waiting["wait_for_connection"] = json!(true);
        let response = app.authoritative(&waiting).unwrap();
        assert_eq!(response["waiting"], true);
        assert!(app.utilities.lock().unwrap().is_empty());
        let (tx, rx) = mpsc::sync_channel(2);
        app.state
            .lock()
            .unwrap()
            .connections
            .insert("peer".into(), (1, tx));
        assert!(
            app.authoritative(&remote)
                .unwrap_err()
                .to_string()
                .contains("Upgrade")
        );
        app.state
            .lock()
            .unwrap()
            .machines
            .insert("peer".into(), json!({"utils_v1":true}));
        let started = app.authoritative(&remote).unwrap();
        let message = rx.recv_timeout(Duration::from_secs(1)).unwrap();
        assert_eq!(message["utility"]["command"], "cat");
        assert!(message["utility"].get("global").is_none());
        let response = json!({"id":started["id"],"result":{"ok":true,"done":true,"code":0,"stdout":"","stderr":""}});
        let poll = json!({"kind":"utils_poll","id":started["id"]});
        app.utility_reply("wrong-host", &response);
        assert_eq!(app.authoritative(&poll).unwrap()["done"], false);
        app.utility_reply("peer", &response);
        assert_eq!(app.authoritative(&poll).unwrap()["done"], true);
        let failed = app.authoritative(&remote).unwrap();
        app.utility_reply("peer", &json!({"id":failed["id"],"result":{"ok":false,"error":"Utility output exceeds 1 MiB"}}));
        let error = app
            .authoritative(&json!({"kind":"utils_poll","id":failed["id"]}))
            .unwrap_err();
        assert!(error.message.contains("Utility output exceeds 1 MiB"));
        remote["name"] = json!("missing");
        assert!(app.authoritative(&remote).is_err());
    }

    #[test]
    fn utilities_never_replay_a_run_after_transport_loss() {
        let (_directory, mut app) = test_supervisor();
        app.ctx.desired = app.ctx.state.join("fleet.yaml");
        std::fs::write(
            &app.ctx.desired,
            "machines: {peer: {}}\nutils: {remote: {command: cat, destination: peer}}\n",
        )
        .unwrap();
        let (tx, rx) = mpsc::sync_channel(2);
        app.state
            .lock()
            .unwrap()
            .connections
            .insert("peer".into(), (1, tx));
        app.state
            .lock()
            .unwrap()
            .machines
            .insert("peer".into(), json!({"utils_v1":true}));
        let request = json!({"kind":"utils_start","name":"remote","args":[],"stdin":"","wait_for_connection":true});
        let started = app.authoritative(&request).unwrap();
        rx.recv().unwrap();
        app.state.lock().unwrap().connections.remove("peer");
        let error = app
            .authoritative(&json!({"kind":"utils_poll","id":started["id"]}))
            .unwrap_err();
        assert!(error.message.contains("outcome is unknown"), "{error}");
        assert!(error.message.contains("before rerunning"), "{error}");
        assert!(rx.try_recv().is_err());
        let (closed, receiver) = mpsc::sync_channel(1);
        drop(receiver);
        app.state
            .lock()
            .unwrap()
            .connections
            .insert("peer".into(), (2, closed));
        assert_eq!(app.authoritative(&request).unwrap()["waiting"], true);
    }

    #[test]
    fn idle_listener_wakes_when_a_request_arrives() {
        let directory = TestDirectory(
            std::path::Path::new("/tmp").join(format!("hb-listener-{}", id().unwrap())),
        );
        std::fs::create_dir_all(&directory.0).unwrap();
        let socket = directory.0.join("fleet.sock");
        let listener = UnixListener::bind(&socket).unwrap();
        listener.set_nonblocking(true).unwrap();
        let mut waits = Vec::new();
        for attempt in 0..5 {
            assert_eq!(
                listener.accept().unwrap_err().kind(),
                std::io::ErrorKind::WouldBlock
            );
            std::thread::scope(|scope| {
                let (started, waiting) = mpsc::channel();
                let (sent, received) = mpsc::channel();
                let listener = &listener;
                scope.spawn(move || {
                    started.send(()).unwrap();
                    let deadline = Instant::now() + Duration::from_secs(2);
                    loop {
                        assert!(
                            Instant::now() < deadline,
                            "Listener did not accept the client"
                        );
                        wait_for_request(listener).unwrap();
                        match listener.accept() {
                            Ok((stream, _)) => {
                                sent.send(Instant::now()).unwrap();
                                drop(stream);
                                break;
                            }
                            Err(error) if error.kind() == std::io::ErrorKind::WouldBlock => {}
                            Err(error) => panic!("Listener failed: {error}"),
                        }
                    }
                });
                waiting.recv().unwrap();
                // The client may be scheduled after an idle timeout. Exercise
                // that path explicitly instead of assuming one wait suffices.
                std::thread::sleep(Duration::from_millis(if attempt == 0 { 150 } else { 20 }));
                let start = Instant::now();
                let _client = UnixStream::connect(&socket).unwrap();
                let accepted = received.recv_timeout(Duration::from_secs(2)).unwrap();
                waits.push(accepted.duration_since(start));
            });
        }
        waits.sort();
        eprintln!("Idle listener connection delays: {waits:?}");
        assert!(
            waits[2] < Duration::from_millis(50),
            "Connections waited for the idle polling interval: {waits:?}"
        );
    }

    #[test]
    fn idle_listener_wait_returns_without_a_connection() {
        let directory = TestDirectory(
            std::path::Path::new("/tmp").join(format!("hb-listener-{}", id().unwrap())),
        );
        std::fs::create_dir_all(&directory.0).unwrap();
        let listener = UnixListener::bind(directory.0.join("fleet.sock")).unwrap();
        listener.set_nonblocking(true).unwrap();
        std::thread::scope(|scope| {
            let (sent, received) = mpsc::channel();
            scope.spawn(move || {
                let start = Instant::now();
                wait_for_request(&listener).unwrap();
                sent.send(start.elapsed()).unwrap();
            });
            let elapsed = received.recv_timeout(Duration::from_secs(2)).unwrap();
            assert!(elapsed >= Duration::from_millis(50), "Idle listener spun");
        });
    }

    #[test]
    fn remote_edits_cannot_create_workers_without_an_explicit_add() {
        let (_directory, mut app) = test_supervisor();
        app.ctx.desired = app.ctx.state.join("fleet.yaml");
        std::fs::write(&app.ctx.desired, "machines: {peer: {workers: []}}\n").unwrap();
        let workers = json!([]);
        let mut change = json!({"id":"one","config":{},"intent":"pause","local_revision":1,"base_revision":control::revision(&app.ctx.node, &workers)});
        assert_eq!(
            app.local_config("peer", &[change.clone()], &workers)
                .unwrap(),
            workers
        );
        change["local_add"] = json!(true);
        change["local_revision"] = json!(2);
        let added = app.local_config("peer", &[change], &workers).unwrap();
        assert_eq!(added.as_array().unwrap().len(), 1);
        assert_eq!(added[0]["id"], "one");
    }

    #[test]
    fn standalone_companion_gets_allocations_without_becoming_a_saved_worker() {
        let (_directory, mut app) = test_supervisor();
        app.ctx.desired = app.ctx.state.join("fleet.yaml");
        let yaml = "machines: {peer: {workers: []}}\n";
        std::fs::write(&app.ctx.desired, yaml).unwrap();
        let db = app.ctx.db().unwrap();
        db.execute_batch("INSERT INTO projects(id,name,next_number) VALUES('project','Project',5);
            INSERT INTO agents(id,metadata,last_seen) VALUES('test:creator','{}',0);
            INSERT INTO issues(project_id,number,title,body,state,labels,version,created_by,created_at,updated_at,sort_order)
            VALUES('project',1,'Ready','','open','[]',1,'test:creator',0,0,1),
                  ('project',2,'Ready two','','open','[]',1,'test:creator',0,0,2),
                  ('project',3,'Ready three','','open','[]',1,'test:creator',0,0,3);").unwrap();
        let configured = app.configured("peer", &json!([])).unwrap();
        let observed = vec![
            json!({"id":"standalone","kind":"cli","pid":123,"config":{"enabled":true,"projects":["project"],"concurrency":1}}),
        ];
        app.allocate_work(&db, "peer", configured.as_array().unwrap(), &observed)
            .unwrap();
        let allocations = replica::rows(&db, "SELECT * FROM fleet_allocations", &[]).unwrap();
        assert_eq!(allocations.len(), 2);
        assert!(allocations.iter().all(|a| a["node"] == "peer"));
        assert_eq!(app.configured("peer", &json!([])).unwrap(), json!([]));
        assert_eq!(std::fs::read_to_string(&app.ctx.desired).unwrap(), yaml);

        // Stale observations must not override an explicit pause/drain, and
        // stopped standalone processes must not reserve more work.
        db.execute("DELETE FROM fleet_allocations", []).unwrap();
        let paused = vec![
            json!({"id":"standalone","intent":"drain","config":{"enabled":false,"projects":["project"]}}),
        ];
        app.allocate_work(&db, "peer", &paused, &observed).unwrap();
        let mut stopped = observed;
        stopped[0]["pid"] = Value::Null;
        app.allocate_work(&db, "peer", &[], &stopped).unwrap();
        assert!(
            replica::rows(&db, "SELECT * FROM fleet_allocations", &[])
                .unwrap()
                .is_empty()
        );
    }

    #[test]
    fn bounded_status_counts_all_conflicts_without_loading_history_or_mutating() {
        let (_directory, app) = test_supervisor();
        let db = app.ctx.db().unwrap();
        for n in 0..125 {
            replica::execute(&db, "INSERT INTO fleet_conflicts(id,node,seq,table_name,data,reason,created_at) VALUES(?1,'peer',?2,'issues',?3,'Conflict',1)", &[json!(format!("c{n:03}")), json!(n), json!("history".repeat(2000))]).unwrap();
        }
        db.execute_batch(
            "INSERT INTO fleet_signals VALUES('s','peer','w','pause','pending',NULL,1)",
        )
        .unwrap();
        {
            let mut state = app.state.lock().unwrap();
            state.machines.insert("peer".into(), json!({"host":"peer","state":"disconnected","pending":7,"configuration_error":"failed","workers":null}));
            state.local = vec![
                json!({"id":"w","active":1,"runs":[{"events":["history".repeat(100000)]}]});
                30
            ];
            state
                .events
                .push_back(json!({"id":1,"detail":"last event"}));
        }
        let before = replica::rows(&db, "SELECT * FROM fleet_signals", &[]).unwrap();
        let result = app.status_request(&json!({"view":"summary"})).unwrap();
        assert_eq!(result["counts"]["unresolved_conflicts"], 125);
        assert_eq!(result["counts"]["pending_signals"], 1);
        assert_eq!(result["counts"]["retained_events"], 1);
        assert_eq!(result["machines"][0]["worker_count"], 30);
        assert_eq!(
            result["machines"][0]["workers"].as_array().unwrap().len(),
            20
        );
        assert_eq!(result["machines"][1]["worker_count"], Value::Null);
        assert_eq!(result["machines"][1]["pending"], 7);
        assert_eq!(result["counts"]["reported_pending_changes"]["known"], 7);
        assert_eq!(
            result["counts"]["reported_companion_conflicts"]["unknown_machines"],
            1
        );
        assert_eq!(result["machines"][1]["configuration_error"], "failed");
        assert!(serde_json::to_vec(&result).unwrap().len() < 30000);
        assert!(!result.to_string().contains("historyhistory"));
        let page = app
            .status_request(&json!({"view":"conflicts","limit":1,"offset":124}))
            .unwrap();
        assert_eq!(page["records"][0]["id"], "c000");
        assert_eq!(
            page["records"][0]["saved_change"].as_str().unwrap().len(),
            14000
        );
        assert_eq!(page["page"]["total"], 125);
        assert_eq!(page["page"]["next_offset"], Value::Null);
        assert_eq!(
            replica::rows(&db, "SELECT * FROM fleet_signals", &[]).unwrap(),
            before
        );
        assert_eq!(app.machine("peer")["state"], "disconnected");
        for request in [
            json!({"view":"unknown"}),
            json!({"view":"summary","limit":101}),
            json!({"view":"signals","offset":-1}),
        ] {
            assert!(app.status_request(&request).is_err());
        }
    }

    #[test]
    fn bounded_status_includes_omitted_machine_conflicts_and_pages_deterministically() {
        let (_directory, app) = test_supervisor();
        {
            let mut state = app.state.lock().unwrap();
            for n in 0..150 {
                let host = format!("peer{n:03}");
                state.machines.insert(host.clone(), json!({"host":host,"pending":3,"conflicts":2,"error":"💥".repeat(1000),"workers":null}));
            }
        }
        let summary = app.status_request(&json!({"view":"summary"})).unwrap();
        assert_eq!(summary["counts"]["reported_pending_changes"]["known"], 450);
        assert_eq!(
            summary["counts"]["reported_companion_conflicts"]["known"],
            300
        );
        assert_eq!(summary["page"]["total"], 151);
        assert_eq!(summary["page"]["next_offset"], 20);
        assert_eq!(
            summary["machines"][1]["error"]
                .as_str()
                .unwrap()
                .chars()
                .count(),
            240
        );
        assert!(summary.to_string().len() < 40000);
        let last = app
            .status_request(&json!({"view":"summary","offset":150}))
            .unwrap();
        assert_eq!(last["machines"][0]["host"], "peer149");
        assert_eq!(last["page"]["returned"], 1);
        assert_eq!(last["page"]["next_offset"], Value::Null);
        let empty = app
            .status_request(&json!({"view":"events","offset":100}))
            .unwrap();
        assert_eq!(empty["page"]["returned"], 0);
        assert_eq!(empty["page"]["next_offset"], Value::Null);
    }

    struct TestDirectory(std::path::PathBuf);
    impl Drop for TestDirectory {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }

    fn test_supervisor() -> (TestDirectory, Supervisor) {
        let directory = TestDirectory(
            std::env::current_dir()
                .unwrap()
                .join(format!(".hb-supervisor-{}", id().unwrap())),
        );
        std::fs::create_dir(&directory.0).unwrap();
        let ctx = Context {
            home: directory.0.clone(),
            state: directory.0.clone(),
            desired: directory.0.join("fleet.json"),
            binary: std::env::current_exe().unwrap(),
            path: directory.0.join("issues.db"),
            node: "test-supervisor".into(),
            stop: Arc::new(std::sync::atomic::AtomicBool::new(false)),
        };
        drop(crate::issues::Store::open(&ctx.path).unwrap());
        replica::ensure_metadata(&ctx.db().unwrap()).unwrap();
        let app = Supervisor {
            utilities: Arc::new(Mutex::new(BTreeMap::new())),
            ctx,
            persistence: Mutex::new(()),
            configuration: Mutex::new(()),
            state: Mutex::new(State {
                machines: BTreeMap::new(),
                local: vec![],
                local_updated: 0.0,
                pressure: Value::Null,
                chief_ownership: vec![],
                events: VecDeque::new(),
                sequence: 0,
                epoch: "test".into(),
                build: "test".into(),
                desired_build: Value::Null,
                connections: BTreeMap::new(),
                waiters: BTreeMap::new(),
                deploying: false,
                machines_dirty: false,
            }),
        };
        (directory, app)
    }

    #[test]
    fn checkout_retries_queue_without_editing_configuration_and_ack_only_matching_requests() {
        let (_directory, mut app) = test_supervisor();
        app.ctx.desired = app.ctx.state.join("fleet.yaml");
        std::fs::write(&app.ctx.desired, "machines: {peer: {workers: [], projects: {github.com/acme/atlas: {git: 'git@github.com:acme/atlas.git', path: '~/projects/atlas'}}}}\n").unwrap();
        let original = std::fs::read(&app.ctx.desired).unwrap();
        let request = json!({"retry_project":{"host":"peer","project":"github.com/acme/atlas"}});
        app.configuration_request(&request).unwrap();
        let first = app.machine("peer")["project_retries"].clone();
        assert!(first["github.com/acme/atlas"].is_string());
        app.configuration_request(&request).unwrap();
        app.ack_project_retries("peer", &first).unwrap();
        let second = app.machine("peer")["project_retries"].clone();
        assert_ne!(first, second);
        app.ack_project_retries("peer", &second).unwrap();
        assert_eq!(app.machine("peer")["project_retries"], json!({}));
        assert_eq!(std::fs::read(&app.ctx.desired).unwrap(), original);
        assert!(
            app.configuration_request(
                &json!({"retry_project":{"host":"peer","project":"missing"}})
            )
            .is_err()
        );
    }

    #[test]
    fn idle_heartbeat_with_a_full_pool_does_not_wait_for_another_writer() {
        let (_directory, app) = test_supervisor();
        let db = app.ctx.db().unwrap();
        db.execute_batch("INSERT INTO projects(id,name,next_number) VALUES('project','Project',4);
            INSERT INTO agents(id,metadata,last_seen) VALUES('creator','{}',0);
            INSERT INTO issues(project_id,number,title,body,state,labels,version,created_by,created_at,updated_at,sort_order)
            VALUES('project',1,'First','','open','[]',1,'creator',0,0,1),
                  ('project',2,'Second','','open','[]',1,'creator',0,0,2),
                  ('project',3,'Third','','open','[]',1,'creator',0,0,3);").unwrap();
        replica::install_capture(&db, "controller", &app.ctx.node).unwrap();
        let workers = json!([{"id":"worker","config":{"projects":["project"],"concurrency":1,"enabled":true}}]);
        app.allocate_work(&db, "peer", workers.as_array().unwrap(), &[])
            .unwrap();
        let before = replica::rows(
            &db,
            "SELECT * FROM fleet_allocations ORDER BY issue_number",
            &[],
        )
        .unwrap();
        assert_eq!(before.len(), 2);
        drop(db);
        let mut owner = crate::database::Owner::start(&app.ctx.path)
            .unwrap()
            .unwrap();
        let writer = crate::database::Connection::connect(&app.ctx.path).unwrap();
        writer.execute_batch("BEGIN IMMEDIATE").unwrap();
        let reader = crate::database::Connection::connect(&app.ctx.path).unwrap();
        let (send, receive) = mpsc::channel();
        let heartbeat = std::thread::spawn(move || {
            let result = app
                .heartbeat_pull(
                    &reader,
                    "peer",
                    "peer",
                    &workers,
                    &json!({"changes":[],"workers":[]}),
                )
                .map_err(|error| error.to_string());
            send.send(result).unwrap();
        });
        let progress = receive.recv_timeout(Duration::from_secs(1));
        writer.execute_batch("ROLLBACK").unwrap();
        heartbeat.join().unwrap();
        assert_eq!(
            replica::rows(
                &writer,
                "SELECT * FROM fleet_allocations ORDER BY issue_number",
                &[]
            )
            .unwrap(),
            before
        );
        drop(writer);
        owner.stop();
        let (payload, receipts, signals) = progress
            .expect("Idle heartbeat queued behind the writer")
            .unwrap();
        assert_eq!(payload["tables"]["issues"].as_array().unwrap().len(), 3);
        assert!(receipts.is_empty());
        assert!(signals.is_empty());
    }

    #[test]
    fn heartbeat_pull_snapshot_releases_writer_and_keeps_a_coherent_read() {
        let (_directory, app) = test_supervisor();
        let db = app.ctx.db().unwrap();
        db.execute_batch("INSERT INTO projects(id,name,next_number) VALUES('project','Before',1)")
            .unwrap();
        replica::install_capture(&db, "controller", &app.ctx.node).unwrap();
        drop(db);
        let mut owner = crate::database::Owner::start(&app.ctx.path)
            .unwrap()
            .unwrap();
        let path = app.ctx.path.clone();
        let (entered, reading) = mpsc::channel();
        let (release, resume) = mpsc::channel();
        let (db, transport) = crate::database::tests::pause_before_query(
            &path,
            "SELECT * FROM fleet_allocations",
            entered,
            resume,
        );
        let pull = std::thread::spawn(move || {
            let workers =
                json!([{"config":{"projects":["project"],"concurrency":1,"enabled":true}}]);
            app.heartbeat_pull(
                &db,
                "peer",
                "peer-node",
                &workers,
                &json!({"changes":[],"workers":[]}),
            )
            .map_err(|error| error.to_string())
        });
        reading
            .recv_timeout(Duration::from_secs(3))
            .expect("Pull did not reach its snapshot");
        let (committed, progress) = mpsc::channel();
        let writer_path = path.clone();
        let writer = std::thread::spawn(move || {
            let db = crate::database::Connection::connect(&writer_path).unwrap();
            let result = db
                .execute("UPDATE projects SET next_number=102 WHERE id='project'", [])
                .map_err(|error| error.to_string());
            committed.send(result.clone()).unwrap();
            result
        });
        let wrote_during_snapshot = progress.recv_timeout(Duration::from_secs(1));
        // Always release the gate before assertions so a regression cannot hang.
        release.send(()).unwrap();
        let (payload, receipts, signals) = pull.join().unwrap().unwrap();
        let write_result = writer.join().unwrap();
        transport.join().unwrap();
        assert_eq!(write_result.unwrap(), 1);
        let db = crate::database::Connection::connect(&path).unwrap();
        assert_eq!(
            db.query_row(
                "SELECT next_number FROM projects WHERE id='project'",
                [],
                |r| r.get::<_, i64>(0)
            )
            .unwrap(),
            102
        );
        drop(db);
        owner.stop();
        assert_eq!(payload["tables"]["projects"][0]["next_number"], 101);
        assert!(receipts.is_empty());
        assert!(signals.is_empty());
        wrote_during_snapshot
            .expect("Outbound snapshot retained the shared writer")
            .unwrap();
    }

    #[test]
    fn authority_relay_cannot_execute_arbitrary_issue_or_worker_operations() {
        let (_directory, app) = test_supervisor();
        for request in [
            json!({"kind":"signal","worker":"other","signal":"stop"}),
            json!({"kind":"resource","request":{"version":1,"project":{"id":"named:Test","name":"Test"},"operation":{"action":"list","state":"all"}}}),
        ] {
            assert_eq!(
                app.authoritative(&request).unwrap_err().code,
                "invalid_input"
            );
        }
        assert_eq!(
            app.authoritative(&json!({"kind":"status"})).unwrap()["ok"],
            true
        );
    }

    #[test]
    fn retiring_workers_reject_offline_resurrection_and_allow_explicit_stop() {
        let (_directory, mut app) = test_supervisor();
        app.ctx.desired = app.ctx.state.join("fleet.yaml");
        std::fs::write(&app.ctx.desired, "machines: {local: {workers: [{id: removed, intent: drain, retiring: true, config: {}}]}}\n").unwrap();
        let old = configuration::load(&app.ctx).unwrap()["runtime"]["machines"]["local"]["workers"]
            .clone();
        let mut change = old[0].clone();
        change["intent"] = json!("running");
        change["local_revision"] = json!(1);
        change["base_revision"] = json!(control::revision(&app.ctx.node, &old));
        app.local_yaml_config("local", &[change], &old).unwrap();
        assert_eq!(
            configuration::load(&app.ctx).unwrap()["document"]["machines"]["local"]["workers"][0]["intent"],
            "drain"
        );
        app.signal(
            &json!({"host":"local","worker":"removed","signal":"stop","id":"kill-retiring"}),
        )
        .unwrap();
        let saved = configuration::load(&app.ctx).unwrap();
        assert_eq!(
            saved["document"]["machines"]["local"]["workers"][0]["intent"],
            "stop"
        );
        assert_eq!(
            saved["document"]["machines"]["local"]["workers"][0]["retiring"],
            true
        );
        assert!(
            app.signal(
                &json!({"host":"local","worker":"removed","signal":"resume","id":"invalid-resume"})
            )
            .is_err()
        );
    }

    #[test]
    fn yaml_offline_edits_cannot_resurrect_removed_workers() {
        let (_directory, mut app) = test_supervisor();
        app.ctx.desired = app.ctx.state.join("fleet.yaml");
        std::fs::write(
            &app.ctx.desired,
            "machines: {peer: {workers: [{id: remote, intent: running, config: {}}]}}\n",
        )
        .unwrap();
        let old = app.configured("peer", &json!([])).unwrap();
        let mut change = old[0].clone();
        change["local_revision"] = json!(1);
        change["base_revision"] = json!(control::revision(&app.ctx.node, &old));
        let removed = "# Removed on the supervisor\nmachines: {peer: {workers: []}}\n";
        std::fs::write(&app.ctx.desired, removed).unwrap();
        let current = app.configured("peer", &old).unwrap();
        let updated = app
            .local_config("peer", &[change.clone()], &current)
            .unwrap();
        assert_eq!(updated[0]["intent"], "drain");
        assert_eq!(std::fs::read_to_string(&app.ctx.desired).unwrap(), removed);
        change["base_revision"] = json!(control::revision(&app.ctx.node, &current));
        change["local_revision"] = json!(2);
        assert_eq!(
            app.local_config("peer", &[change], &current).unwrap()[0]["intent"],
            "drain"
        );
        let count: i64 = app
            .ctx
            .db()
            .unwrap()
            .query_row(
                "SELECT count(*) FROM fleet_conflicts WHERE table_name='worker_configuration'",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(count, 2);
    }

    #[test]
    fn configuration_file_waits_do_not_hold_the_database_writer() {
        for offline in [false, true] {
            let (_directory, mut app) = test_supervisor();
            app.ctx.desired = app.ctx.state.join("fleet.yaml");
            std::fs::write(
                &app.ctx.desired,
                "machines: {local: {workers: [{id: one, intent: pause, config: {}}]}}\n",
            )
            .unwrap();
            let workers =
                configuration::load(&app.ctx).unwrap()["runtime"]["machines"]["local"]["workers"]
                    .clone();
            let mut change = workers[0].clone();
            change["intent"] = json!("running");
            change["local_revision"] = json!(1);
            change["base_revision"] = json!(control::revision(&app.ctx.node, &workers));
            let file_lock = app.ctx.lock("fleet-config-file.lock", true).unwrap();
            let writer = app.ctx.db().unwrap();
            writer.busy_timeout(Duration::from_millis(100)).unwrap();
            let (waiting, blocked) = mpsc::channel();
            let operation = std::thread::spawn(move || {
                super::super::context::LOCK_WAITING
                    .with(|observer| *observer.borrow_mut() = Some(waiting));
                if offline {
                    app.local_config("local", &[change], &workers)
                } else {
                    app.signal(
                        &json!({"id":"resume-one","host":"local","worker":"one","signal":"resume"}),
                    )
                }
            });
            let lock = blocked.recv_timeout(Duration::from_secs(5));
            let acquired = writer.execute_batch("BEGIN IMMEDIATE; ROLLBACK");
            drop(file_lock);
            let result = operation.join().unwrap();
            assert_eq!(lock.unwrap(), "fleet-config-file.lock");
            result.unwrap();
            assert!(
                acquired.is_ok(),
                "offline={offline}: file lock blocked database writes: {acquired:?}"
            );
            if offline {
                assert_eq!(
                    replica::state_get(&writer, "config:local:one", json!(0)).unwrap(),
                    1
                );
            } else {
                assert_eq!(writer.query_row("SELECT count(*) FROM fleet_signals WHERE id='resume-one' AND state='pending'", [], |row| row.get::<_, i64>(0)).unwrap(), 1);
            }
        }
    }

    #[test]
    fn yaml_receipts_keep_ordered_revisions_and_wait_for_a_successful_file_save() {
        let (_directory, mut app) = test_supervisor();
        app.ctx.desired = app.ctx.state.join("fleet.yaml");
        std::fs::write(
            &app.ctx.desired,
            "machines: {peer: {workers: [{id: one, intent: pause, config: {}}]}}\n",
        )
        .unwrap();
        let workers = app.configured("peer", &json!([])).unwrap();
        let mut change = workers[0].clone();
        change["intent"] = json!("running");
        change["local_revision"] = json!(2);
        change["base_revision"] = json!(control::revision(&app.ctx.node, &workers));
        let mut stale = change.clone();
        stale["local_revision"] = json!(1);
        stale["intent"] = json!("stop");
        let backup = app.ctx.desired.with_extension("yaml.previous");
        std::fs::create_dir(&backup).unwrap();
        assert!(
            app.local_config("peer", &[change.clone(), stale.clone()], &workers)
                .is_err()
        );
        let db = app.ctx.db().unwrap();
        assert_eq!(
            replica::state_get(&db, "config:peer:one", json!(0)).unwrap(),
            0
        );
        std::fs::remove_dir(&backup).unwrap();
        let result = app
            .local_config("peer", &[change.clone(), stale], &workers)
            .unwrap();
        assert_eq!(result[0]["intent"], "running");
        assert_eq!(
            replica::state_get(&db, "config:peer:one", json!(0)).unwrap(),
            2
        );
        let mut conflicting = change;
        conflicting["local_revision"] = json!(3);
        conflicting["base_revision"] = json!("stale");
        assert_eq!(
            app.local_config("peer", &[conflicting.clone(), conflicting], &result)
                .unwrap()[0]["intent"],
            "running"
        );
        assert_eq!(
            replica::state_get(&db, "config:peer:one", json!(0)).unwrap(),
            3
        );
        assert_eq!(
            db.query_row(
                "SELECT count(*) FROM fleet_conflicts WHERE table_name='worker_configuration'",
                [],
                |row| row.get::<_, i64>(0)
            )
            .unwrap(),
            1
        );
    }

    #[test]
    fn configuration_file_waits_leave_the_service_writer_available() {
        const PROBE: &str = "HEY_BOSS_CONFIG_WRITER_PROBE";
        let Ok(operation) = std::env::var(PROBE) else {
            let mut failures = Vec::new();
            for operation in ["signal", "yaml"] {
                let output = Command::new(std::env::current_exe().unwrap())
                    .args(["--exact", "fleet::native::supervisor::tests::configuration_file_waits_leave_the_service_writer_available", "--nocapture"])
                    .env(PROBE, operation)
                    .output().unwrap();
                if !output.status.success() {
                    failures.push(format!(
                        "{operation}: {}{}",
                        String::from_utf8_lossy(&output.stdout),
                        String::from_utf8_lossy(&output.stderr)
                    ));
                }
            }
            assert!(failures.is_empty(), "{}", failures.join("\n"));
            return;
        };
        let (_directory, mut fixture) = test_supervisor();
        fixture.ctx.desired = fixture.ctx.state.join("fleet.yaml");
        std::fs::write(
            &fixture.ctx.desired,
            "machines: {local: {workers: [{id: one, intent: pause, config: {}}]}}\n",
        )
        .unwrap();
        let workers =
            configuration::load(&fixture.ctx).unwrap()["runtime"]["machines"]["local"]["workers"]
                .clone();
        let change = json!({"id":"one","config":workers[0]["config"],"intent":"stop","local_revision":1,"base_revision":control::revision(&fixture.ctx.node, &workers)});
        let mut owner = crate::database::Owner::start(&fixture.ctx.path)
            .unwrap()
            .unwrap();
        crate::database::use_service();
        let app = Arc::new(fixture);
        let file_lock = app.ctx.lock("fleet-config-file.lock", true).unwrap();
        let slow = app.clone();
        let (waiting, blocked) = mpsc::channel();
        let (completed, completion) = mpsc::channel();
        let operation_thread = std::thread::spawn(move || {
            super::super::context::LOCK_WAITING
                .with(|observer| *observer.borrow_mut() = Some(waiting));
            let result = if operation == "signal" {
                slow.signal(
                    &json!({"id":"held-file","host":"local","worker":"one","signal":"stop"}),
                )
            } else {
                slow.local_config("local", &[change], &workers)
            };
            completed.send(result.map_err(|e| e.to_string())).unwrap();
        });
        let entered = blocked.recv_timeout(Duration::from_secs(5));
        // BEGIN reserves the service writer even without a SQLite write. Probe
        // the actual owner only after the operation reaches the held file lock.
        let path = app.ctx.path.clone();
        let (written, writes) = mpsc::channel();
        let writer = std::thread::spawn(move || {
            let db = crate::database::Connection::connect(&path).unwrap();
            replica::state_set(&db, "unrelated-progress", &json!(true)).unwrap();
            written.send(()).unwrap();
        });
        let progress = writes.recv_timeout(Duration::from_secs(3));
        let still_waiting = completion.try_recv().is_err();
        drop(file_lock);
        let result = completion.recv_timeout(Duration::from_secs(5));
        operation_thread.join().unwrap();
        writer.join().unwrap();
        owner.stop();
        assert_eq!(entered.unwrap(), "fleet-config-file.lock");
        assert!(
            still_waiting,
            "Operation did not wait for the held file lock"
        );
        result.unwrap().unwrap();
        progress.expect("Configuration file wait held the shared database writer");
    }

    #[test]
    fn signal_receipts_follow_file_saves_and_preserve_retries() {
        for yaml in [false, true] {
            let (_directory, mut app) = test_supervisor();
            let saved = json!({"machines":{"local":{"workers":[{"id":"one","intent":"pause","config":{}}]}}});
            if yaml {
                app.ctx.desired = app.ctx.state.join("fleet.yaml");
            }
            app.ctx.atomic_json(&app.ctx.desired, &saved).unwrap();
            let request = json!({"id":"retry","host":"local","worker":"one","signal":"resume"});
            let db = app.ctx.db().unwrap();
            if yaml {
                let backup = app.ctx.desired.with_extension("yaml.previous");
                std::fs::remove_file(&backup).unwrap();
                std::fs::create_dir(&backup).unwrap();
                assert!(app.signal(&request).is_err());
                assert!(
                    replica::rows(&db, "SELECT * FROM fleet_signals", &[])
                        .unwrap()
                        .is_empty()
                );
                std::fs::remove_dir(backup).unwrap();
            }
            let receipt = app.signal(&request).unwrap();
            assert_eq!(receipt["state"], "pending");
            db.execute(
                "UPDATE fleet_signals SET state='acknowledged' WHERE id='retry'",
                [],
            )
            .unwrap();
            let text = std::fs::read(&app.ctx.desired).unwrap();
            assert_eq!(app.signal(&request).unwrap()["state"], "acknowledged");
            let mut different = request;
            different["signal"] = json!("stop");
            assert!(
                app.signal(&different)
                    .unwrap_err()
                    .to_string()
                    .contains("different payload")
            );
            assert_eq!(std::fs::read(&app.ctx.desired).unwrap(), text);
            assert_eq!(
                replica::rows(&db, "SELECT * FROM fleet_signals", &[])
                    .unwrap()
                    .len(),
                1
            );
        }
    }

    #[test]
    fn yaml_signals_update_the_same_document_and_reject_unknown_workers() {
        let (_directory, mut app) = test_supervisor();
        app.ctx.desired = app.ctx.state.join("fleet.yaml");
        std::fs::write(&app.ctx.desired, "machines: {local: {workers: [{id: one, intent: pause, config: {}}]}, peer: {workers: []}}\n").unwrap();
        app.signal(&json!({"id":"resume-one","host":"local","worker":"one","signal":"resume"}))
            .unwrap();
        let saved = app.ctx.read_json(&app.ctx.desired, Value::Null).unwrap();
        assert_eq!(
            saved["machines"]["local"]["workers"][0]["intent"],
            "running"
        );
        assert_eq!(saved["machines"]["peer"]["workers"], json!([]));
        assert!(
            app.signal(
                &json!({"id":"unknown","host":"local","worker":"unknown","signal":"resume"})
            )
            .is_err()
        );
        let count: i64 = app
            .ctx
            .db()
            .unwrap()
            .query_row("SELECT count(*) FROM fleet_signals", [], |r| r.get(0))
            .unwrap();
        assert_eq!(count, 1);
    }

    #[test]
    fn authority_metadata_preserves_ownership_guards_and_receipts() {
        let (_directory, app) = test_supervisor();
        let actor = json!({"id":"codex:chief","kind":"codex","session_id":"chief","machine":"peer","host":"peer","pid":null,"process_start":null,"cwd":"/tmp","source":"test"});
        let request = |mut operation: Value, key: Option<&str>| -> crate::issues::Request {
            if operation["action"] == "edit" {
                let fields = operation.as_object_mut().unwrap();
                fields.entry("add_labels").or_insert_with(|| json!([]));
                fields.entry("remove_labels").or_insert_with(|| json!([]));
            }
            serde_json::from_value(json!({"version":1,"project":{"id":"named:Test","name":"Test"},"actor":actor,"operation":operation,"request_id":key})).unwrap()
        };
        let mut store = crate::issues::Store::open(&app.ctx.path).unwrap();
        crate::database::Connection::open(&app.ctx.path)
            .unwrap()
            .execute(
                "INSERT INTO projects(id,name,next_number) VALUES('named:Test','Test',1)",
                [],
            )
            .unwrap();
        for title in ["Closed cleanup", "Live assignment"] {
            store
                .execute(&request(
                    json!({"action":"create","title":title,"body":"","labels":["rework needed"]}),
                    None,
                ))
                .unwrap();
        }
        store
            .execute(&request(
                json!({"action":"close","number":1,"force":false}),
                None,
            ))
            .unwrap();
        let mut claim = request(json!({"action":"claim","number":2,"force":false}), None);
        claim.actor.as_mut().unwrap().id = "codex:worker".into();
        claim.actor.as_mut().unwrap().session_id = Some("worker".into());
        store.execute(&claim).unwrap();
        app.ctx
            .db()
            .unwrap()
            .execute_batch("INSERT INTO fleet_allocations VALUES('named:Test',2,'worker-machine');")
            .unwrap();
        let ownership = || {
            app.ctx
                .db()
                .unwrap()
                .prepare("SELECT number,state,assignee FROM issues ORDER BY number")
                .unwrap()
                .query_map([], |row| {
                    Ok((
                        row.get::<_, i64>(0)?,
                        row.get::<_, String>(1)?,
                        row.get::<_, Option<String>>(2)?,
                    ))
                })
                .unwrap()
                .collect::<std::result::Result<Vec<_>, _>>()
                .unwrap()
        };
        let before = ownership();
        let route = |operation: Value, key: Option<&str>| {
            app.authoritative(&json!({"kind":"issue_metadata","request":request(operation, key)}))
        };
        for number in [1, 2] {
            let edit = json!({"action":"edit","number":number,"if_version":2,"add_labels":["reviewed"],"remove_labels":["rework needed"]});
            let key = format!("edit-{number}");
            let saved = route(edit.clone(), Some(key.as_str())).unwrap();
            assert_eq!(saved["issue"]["labels"], json!(["reviewed"]));
            assert_eq!(route(edit.clone(), Some(key.as_str())).unwrap(), saved);
            assert_eq!(route(edit, Some("stale")).unwrap_err().code, "conflict");
        }
        assert_eq!(ownership(), before);
        assert_eq!(
            app.ctx
                .db()
                .unwrap()
                .query_row(
                    "SELECT node FROM fleet_allocations WHERE issue_number=2",
                    [],
                    |row| row.get::<_, String>(0)
                )
                .unwrap(),
            "worker-machine"
        );
        let batch = json!({"action":"batch","edits":[{"number":1,"if_version":3,"expected_assignee":null,"add_labels":["batch"]},{"number":2,"if_version":3,"expected_assignee":"wrong","add_labels":["batch"]}]});
        assert_eq!(
            route(batch, Some("batch-stale")).unwrap()["accepted"],
            false
        );
        for operation in [
            json!({"action":"claim","number":1,"force":true}),
            json!({"action":"reopen","number":1}),
            json!({"action":"edit","number":2,"draft":false,"if_version":3}),
            json!({"action":"edit","number":2,"add_labels":["unguarded"]}),
            json!({"action":"batch","edits":[{"number":2,"if_version":3,"expected_assignee":"codex:worker","assignment":"unassign"}]}),
        ] {
            assert_eq!(
                route(operation, Some("unsupported")).unwrap_err().code,
                "invalid_input"
            );
        }
        let edit = json!({"action":"edit","number":2,"if_version":3,"add_labels":["yolo"]});
        assert!(
            route(edit, Some("yolo")).unwrap()["issue"]["labels"]
                .as_array()
                .unwrap()
                .contains(&json!("yolo"))
        );
        let edit = json!({"action":"edit","number":2,"if_version":4,"body":"Correct guidance"});
        assert_eq!(route(edit.clone(), None).unwrap_err().code, "invalid_input");
        assert_eq!(
            route(edit, Some("body")).unwrap()["issue"]["body"],
            "Correct guidance"
        );
        assert_eq!(ownership(), before);
    }

    fn large_report_supervisor() -> (TestDirectory, Supervisor) {
        let (directory, app) = test_supervisor();
        app.ctx.db().unwrap().execute_batch(
            "INSERT INTO projects(id,name,next_number) VALUES('Atlas','Atlas',1),('Hidden','Hidden',1); UPDATE projects SET hidden_at=1 WHERE id='Hidden';"
        ).unwrap();
        let run = json!({
            "id":"run", "project_id":"Atlas", "project_name":"Atlas", "number":4,
            "actor_id":"worker:run", "session_id":"session", "kind":"issue",
            "next_at":12, "enabled":true, "state":"running",
            "summary":"é".repeat(1100), "last_event":"event".repeat(300),
            "events":vec![json!({"text":"x".repeat(4000)});12],
            "expanded_prompt":"private"
        });
        let mut runs = vec![run; 125];
        runs.push(json!({"id":"hidden","project_id":"Hidden"}));
        let workers = json!([{"id":"worker","pid":1,"config":{"concurrency":128},"runs":runs,"chiefs":[{"id":"chief","project_id":"Atlas","actor_id":"chief:Atlas","session_id":"chief-session"}]}]);
        for host in ["one", "two", "three"] {
            app.state.lock().unwrap().machines.insert(
                host.into(),
                json!({"host":host,"state":"connected","workers":workers}),
            );
        }
        (directory, app)
    }

    struct TestTransport(Child);
    impl Drop for TestTransport {
        fn drop(&mut self) {
            let _ = self.0.kill();
            let _ = self.0.wait();
        }
    }
    impl TestTransport {
        fn assert_alive(&mut self) {
            let deadline = Instant::now() + Duration::from_millis(100);
            while Instant::now() < deadline {
                assert!(
                    self.0.try_wait().unwrap().is_none(),
                    "Deployment killed the transport"
                );
                std::thread::sleep(Duration::from_millis(5));
            }
        }
    }

    fn deployment_fixture(status: &str) -> (TestDirectory, Supervisor, TestTransport, Value) {
        let (directory, mut app) = test_supervisor();
        app.ctx.binary = directory.0.join("upgrade-cli");
        // Keep the transport alive until the fixture closes it. A wall-clock
        // sleep can expire during slow Git/source checks and mimic a kill.
        let transport = TestTransport(
            Command::new("cat")
                .stdin(Stdio::piped())
                .stdout(Stdio::null())
                .spawn()
                .unwrap(),
        );
        let (tx, _rx) = mpsc::sync_channel(1);
        app.state
            .lock()
            .unwrap()
            .connections
            .insert("peer".into(), (transport.0.id(), tx));
        app.state.lock().unwrap().desired_build = json!("desired");
        app.update("peer", json!({"build":"hey-boss (build desired)","state":"connected","workers":[{"id":"worker","active":1}],"last_sync":123})).unwrap();
        let installation = json!({"build":"desired","receipt":{"source":{"kind":"main","repository":"github.com/kamilio/hey-boss","commit":"published","build":"desired"},"generation":2}});
        let report = json!({"build":"desired","source":installation["receipt"]["source"],"machines":[{"host":"peer","build":"desired","status":status,"error":null,"before":installation,"verified":installation,"final_installation":installation}]});
        (directory, app, transport, report)
    }

    fn write_deployment_report(app: &Supervisor, report: &Value) {
        // JSON is synthetic; single quotes cannot occur in these fixture values.
        std::fs::write(
            &app.ctx.binary,
            format!("#!/bin/sh\nif [ \"$1\" = --version ]; then\n  printf '%s\\n' 'hey-boss (build {})'\nelse\n  printf '%s\\n' '{}'\nfi\n", report["build"].as_str().unwrap(), report),
        )
        .unwrap();
        std::fs::set_permissions(&app.ctx.binary, std::fs::Permissions::from_mode(0o700)).unwrap();
    }

    #[test]
    fn deployment_refuses_an_older_published_report_without_cycling_transport() {
        let (_directory, app, mut transport, mut report) = deployment_fixture("current");
        report["build"] = json!("older-published");
        report["source"]["build"] = json!("older-published");
        let target = &mut report["machines"][0];
        target["build"] = json!("older-published");
        for key in ["before", "verified", "final_installation"] {
            target[key]["build"] = json!("older-published");
            target[key]["receipt"]["source"]["build"] = json!("older-published");
        }
        write_deployment_report(&app, &report);
        let error = app.deploy("peer").unwrap_err();
        assert!(error.to_string().contains("desired"), "{error}");
        assert_ne!(app.machine("peer")["deployment"], "current");
        transport.assert_alive();
        assert_eq!(app.machine("peer")["workers"][0]["active"], 1);
        assert_eq!(app.machine("peer")["last_sync"], 123);
    }

    #[test]
    fn deployment_current_report_keeps_the_matching_transport() {
        let (_directory, app, mut transport, report) = deployment_fixture("current");
        write_deployment_report(&app, &report);
        app.deploy("peer").unwrap();
        assert_eq!(app.machine("peer")["deployment"], "current");
        transport.assert_alive();
    }

    #[test]
    fn deployment_keeps_a_reconnect_with_a_stale_previous_build() {
        let (_directory, app, mut transport, report) = deployment_fixture("current");
        app.update(
            "peer",
            json!({"build":"hey-boss (build old)","state":"connecting"}),
        )
        .unwrap();
        write_deployment_report(&app, &report);
        app.deploy("peer").unwrap();
        transport.assert_alive();
        assert_eq!(app.machine("peer")["build"], "hey-boss (build old)");
        assert_eq!(app.machine("peer")["state"], "connecting");
    }

    #[test]
    fn deployment_does_not_retire_a_transport_replaced_during_installation() {
        let (directory, app, mut old, report) = deployment_fixture("updated");
        app.update("peer", json!({"build":"hey-boss (build old)"}))
            .unwrap();
        write_deployment_report(&app, &report);
        let gate = directory.0.join("install-gate");
        let started = directory.0.join("install-started");
        std::fs::write(&gate, "").unwrap();
        let script = std::fs::read_to_string(&app.ctx.binary).unwrap().replace(
            "else\n",
            &format!(
                "else\n: > '{}'\nwhile [ -f '{}' ]; do sleep 0.01; done\n",
                started.display(),
                gate.display()
            ),
        );
        std::fs::write(&app.ctx.binary, script).unwrap();
        let app = Arc::new(app);
        let installing = app.clone();
        let install =
            std::thread::spawn(move || installing.deploy("peer").map_err(|e| e.to_string()));
        let deadline = Instant::now() + Duration::from_secs(5);
        while !started.exists() {
            assert!(Instant::now() < deadline, "Installer did not start");
            std::thread::sleep(Duration::from_millis(5));
        }
        let mut replacement = TestTransport(
            Command::new("cat")
                .stdin(Stdio::piped())
                .stdout(Stdio::null())
                .spawn()
                .unwrap(),
        );
        let (tx, _rx) = mpsc::sync_channel(1);
        app.state
            .lock()
            .unwrap()
            .connections
            .insert("peer".into(), (replacement.0.id(), tx));
        app.update("peer", json!({"state":"connecting"})).unwrap();
        std::fs::remove_file(gate).unwrap();
        install.join().unwrap().unwrap();
        replacement.assert_alive();
        old.assert_alive();
    }

    #[test]
    fn deployment_refuses_inconsistent_final_build_or_source_receipt() {
        for field in ["build", "source", "receipt", "missing-final", "development"] {
            let (_directory, app, mut transport, mut report) = deployment_fixture("updated");
            let final_installation = &mut report["machines"][0]["final_installation"];
            match field {
                "build" => final_installation["build"] = json!("superseding"),
                "source" => {
                    final_installation["receipt"]["source"]["commit"] = json!("different-source")
                }
                "missing-final" => *final_installation = Value::Null,
                "receipt" => {
                    final_installation["receipt"]["source"]["commit"] = json!("different-source");
                    report["machines"][0]["verified"] =
                        report["machines"][0]["final_installation"].clone();
                }
                "development" => {
                    report["source"]["kind"] = json!("development");
                    for key in ["verified", "final_installation"] {
                        report["machines"][0][key]["receipt"]["source"]["kind"] =
                            json!("development");
                    }
                }
                _ => unreachable!(),
            }
            write_deployment_report(&app, &report);
            assert!(app.deploy("peer").is_err());
            transport.assert_alive();
        }
    }

    #[test]
    fn deployment_updated_report_reconnects_an_old_transport() {
        let (_directory, app, mut transport, report) = deployment_fixture("updated");
        app.update("peer", json!({"build":"hey-boss (build old)"}))
            .unwrap();
        write_deployment_report(&app, &report);
        app.deploy("peer").unwrap();
        assert_eq!(app.machine("peer")["deployment"], "current");
        assert!(!transport.0.wait().unwrap().success());
    }

    #[test]
    fn owning_supervisor_converges_on_published_source_while_local_main_is_unpushed() {
        let (directory, app, mut transport, report) = deployment_fixture("current");
        let source = directory.0.join("source");
        for name in [
            "Cargo.toml",
            "Cargo.lock",
            "build.rs",
            "src/file",
            "skills/hey-boss/file",
            "packages/hey-gh/file",
            "packages/hey-boss-http/file",
            "packages/hey-boss-sync/file",
            "packages/hey-boss-secrets/file",
            "packages/hey-proxy/file",
            "tools/upgrade_hey_boss.py",
            "tools/drain_github_issues.py",
            "hey_boss_daemon.swift",
            "packages/hey-talk/Sources/TalkCore/Core.swift",
            "package_hey_boss.swift",
            "setup_hey_boss.swift",
            "assets/file",
        ] {
            let file = source.join(name);
            std::fs::create_dir_all(file.parent().unwrap()).unwrap();
            std::fs::write(file, name).unwrap();
        }
        let git = |args: &[&str]| {
            let output = Command::new("git")
                .arg("-C")
                .arg(&source)
                .args(args)
                .output()
                .unwrap();
            assert!(
                output.status.success(),
                "{}",
                String::from_utf8_lossy(&output.stderr)
            );
        };
        git(&["init", "-b", "main"]);
        git(&["add", "."]);
        git(&[
            "-c",
            "user.name=Test",
            "-c",
            "user.email=test@example.invalid",
            "commit",
            "-m",
            "published",
        ]);
        git(&[
            "remote",
            "add",
            "origin",
            "https://example.invalid/hey-boss.git",
        ]);
        git(&["update-ref", "refs/remotes/origin/main", "HEAD"]);
        let published = super::super::context::published_source_build(&source).unwrap();
        std::fs::write(source.join("src/file"), "unpublished changes").unwrap();
        git(&["add", "."]);
        git(&[
            "-c",
            "user.name=Test",
            "-c",
            "user.email=test@example.invalid",
            "commit",
            "-m",
            "unpushed",
        ]);
        std::fs::write(
            app.ctx.state.join("upgrade-source"),
            source.to_str().unwrap(),
        )
        .unwrap();
        std::fs::write(app.ctx.state.join("companion-hosts"), "peer\n").unwrap();
        let report: Value = serde_json::from_str(
            &report
                .to_string()
                .replace("\"desired\"", &format!("\"{published}\"")),
        )
        .unwrap();
        write_deployment_report(&app, &report);
        let installed = format!("hey-boss (build {published})");
        {
            let mut state = app.state.lock().unwrap();
            state.build = installed.clone();
            // Do not spawn real installs if the regression requests an unpublished build.
            state.deploying = true;
        }
        app.update("peer", json!({"build":installed})).unwrap();
        let app = Arc::new(app);
        app.tick().unwrap();
        assert_eq!(app.state.lock().unwrap().desired_build, published);
        app.deploy("peer").unwrap();
        for _ in 0..3 {
            app.tick().unwrap();
            assert_eq!(app.machine("peer")["deployment"], "current");
        }
        transport.assert_alive();
        assert_eq!(app.machine("peer")["workers"][0]["active"], 1);
        assert_eq!(app.machine("peer")["last_sync"], 123);
        // The installation is verified even while the next hello is pending.
        // A stale runtime build must not schedule the same deployment each tick.
        app.update(
            "peer",
            json!({"build":"hey-boss (build old)","state":"disconnected"}),
        )
        .unwrap();
        for _ in 0..3 {
            app.tick().unwrap();
            assert_eq!(app.machine("peer")["deployment"], "current");
        }
        // A fresh hello supersedes the receipt, including an actual downgrade.
        app.update("peer", json!({"installed_build":null,"state":"connected"}))
            .unwrap();
        app.tick().unwrap();
        assert_eq!(app.machine("peer")["deployment"], "outdated");
        assert_eq!(
            replica::state_get(&app.ctx.db().unwrap(), "desired_build", Value::Null).unwrap(),
            published
        );
    }

    #[test]
    fn deployment_mismatch_uses_the_normal_retry_budget() {
        let (_directory, app, mut transport, mut report) = deployment_fixture("current");
        report["build"] = json!("older-published");
        write_deployment_report(&app, &report);
        let app = Arc::new(app);
        let started = now();
        app.schedule_deploy("peer");
        let deadline = Instant::now() + Duration::from_secs(3);
        while app.state.lock().unwrap().deploying {
            assert!(Instant::now() < deadline, "Deployment did not finish");
            std::thread::sleep(Duration::from_millis(5));
        }
        let machine = app.machine("peer");
        assert_eq!(machine["deployment"], "failed");
        assert!(
            machine["deployment_error"]
                .as_str()
                .unwrap()
                .contains("desired")
        );
        assert!(machine["retry_deploy_at"].as_f64().unwrap() >= started + 60.0);
        transport.assert_alive();
    }

    #[test]
    fn overview_preserves_local_and_remote_metadata_and_chief_fields() {
        let (_directory, app) = test_supervisor();
        app.ctx.db().unwrap().execute_batch(
            "INSERT INTO projects(id,name,next_number) VALUES('Atlas','Atlas',1);
             INSERT INTO fleet_conflicts(id,node,seq,table_name,data,reason,created_at) VALUES('conflict','peer',1,'issues','private body','Conflict',1);
             INSERT INTO fleet_signals VALUES('signal','peer','worker','pause','pending',NULL,1);"
        ).unwrap();
        let worker = json!({"id":"worker","kind":"service","pid":1,"build":"worker-build","config":{"concurrency":2},"active":1,"free":1,"eligible":3,"upgrading":false,"updated_at":2,"version":4,"future_metadata":{"keep":true},"runs":[{"id":"run","project_id":"Atlas","actor_id":"actor","session_id":"session","events":["private event"]}],"chiefs":[{"id":"chief","kind":"chief","project_id":"Atlas","worker_id":"worker","machine":"peer","enabled":true,"next_at":10,"session_id":"chief-session","summary":"Done","last_event":"Done","future_metadata":"keep"}]});
        {
            let mut state = app.state.lock().unwrap();
            state.local = vec![worker.clone()];
            state.machines.insert("peer".into(), json!({"host":"peer","role":"agent","state":"connected","heartbeat":1,"build":"companion-build","configuration_error":null,"desired_revision":"revision","desired_workers":[{"id":"worker","config":{"concurrency":2}}],"future_metadata":{"keep":true},"workers":[worker]}));
            state.machines.insert(
                "local".into(),
                json!({"host":"local","workers":[{"id":"stale-local"}]}),
            );
            state.events.push_back(json!({"id":1,"detail":"event"}));
        }
        let full = app.status().unwrap();
        let overview = app.overview().unwrap();
        assert_eq!(overview["machines"].as_array().unwrap().len(), 2);
        for (index, machine) in overview["machines"].as_array().unwrap().iter().enumerate() {
            for (key, value) in full["machines"][index].as_object().unwrap() {
                if key != "workers" {
                    assert_eq!(machine.get(key), Some(value), "{key}");
                }
            }
            let worker = &machine["workers"][0];
            for (key, value) in full["machines"][index]["workers"][0].as_object().unwrap() {
                if !matches!(key.as_str(), "runs" | "chiefs") {
                    assert_eq!(worker.get(key), Some(value), "{key}");
                }
            }
            assert_eq!(
                worker["chiefs"],
                full["machines"][index]["workers"][0]["chiefs"]
            );
            assert_eq!(worker["runs"][0]["actor_id"], "actor");
            assert_eq!(worker["runs"][0]["session_id"], "session");
            assert!(worker["runs"][0].get("events").is_none());
        }
        assert_eq!(overview["machines"][1]["role"], "companion");
        assert_eq!(overview["signals"], full["signals"]);
        assert_eq!(full["events"].as_array().unwrap().len(), 1);
        assert_eq!(overview["events"], json!([]));
        let mut conflict = full["conflicts"][0].clone();
        assert_eq!(
            conflict.as_object_mut().unwrap().remove("saved_change"),
            Some(json!("private body"))
        );
        assert_eq!(overview["conflicts"], json!([conflict]));
    }

    #[test]
    fn overview_does_not_allocate_copies_of_discarded_run_events() {
        let (_directory, app) = large_report_supervisor();
        let (overview, allocated) = crate::test_allocations::measure(|| app.overview().unwrap());
        let encoded = serde_json::to_vec(&overview).unwrap().len();
        eprintln!("overview: {allocated} requested Rust allocation bytes; {encoded} encoded bytes");
        assert!(allocated < 8 * 1024 * 1024, "{allocated} allocation bytes");
    }

    #[test]
    fn oversized_status_returns_a_bounded_error_over_the_control_socket() {
        let (_directory, app) = large_report_supervisor();
        let (mut client, server) = UnixStream::pair().unwrap();
        client.write_all(b"{\"kind\":\"status\"}\n").unwrap();
        client.shutdown(std::net::Shutdown::Write).unwrap();
        app.handle(server).unwrap();
        let mut bytes = vec![];
        client.read_to_end(&mut bytes).unwrap();
        assert!(bytes.len() < 1024, "{}", bytes.len());
        let error: Value = serde_json::from_slice(&bytes).unwrap();
        assert_eq!(error["ok"], false);
        assert!(error["error"].as_str().unwrap().contains("exceeds 16 MiB"));
    }

    #[test]
    fn overview_preserves_agent_identity_without_transporting_event_payloads() {
        let (_directory, app) = large_report_supervisor();
        let full = app.status().unwrap();
        let overview = app.overview().unwrap();
        let full_bytes = serde_json::to_vec(&full).unwrap().len();
        let overview_bytes = serde_json::to_vec(&overview).unwrap().len();
        for machine in full["machines"].as_array().unwrap() {
            assert!(serde_json::to_vec(machine).unwrap().len() < crate::issues::WIRE_LIMIT);
        }
        assert!(full_bytes > 16 * 1024 * 1024, "{full_bytes}");
        assert!(overview_bytes < 2 * 1024 * 1024, "{overview_bytes}");
        for machine in overview["machines"].as_array().unwrap().iter().skip(1) {
            let worker = &machine["workers"][0];
            assert_eq!(worker["config"]["concurrency"], 128);
            assert_eq!(worker["runs"].as_array().unwrap().len(), 125);
            let run = &worker["runs"][0];
            assert_eq!(run["actor_id"], "worker:run");
            assert_eq!(run["session_id"], "session");
            assert_eq!(run["kind"], "issue");
            assert_eq!(run["next_at"], 12);
            assert_eq!(run["enabled"], true);
            assert_eq!(run["summary"].as_str().unwrap().chars().count(), 1000);
            assert_eq!(run["last_event"].as_str().unwrap().chars().count(), 1000);
            assert!(run.get("events").is_none());
            assert!(run.get("expanded_prompt").is_none());
            assert_eq!(worker["chiefs"][0]["actor_id"], "chief:Atlas");
        }
        assert_eq!(
            full["machines"][1]["workers"][0]["runs"][0]["summary"]
                .as_str()
                .unwrap()
                .chars()
                .count(),
            1100
        );
    }

    #[test]
    fn installed_replacement_reload_precedes_incompatible_schema_work() {
        const PROBE: &str = "HEY_BOSS_SUPERVISOR_RELOAD_PROBE";
        if std::env::var_os(PROBE).is_none() {
            // Isolate the service environment from other tests without mutating
            // process-global environment variables in a multithreaded runner.
            for supervised in ["1", "0"] {
                let output = Command::new(std::env::current_exe().unwrap())
                    .args([
                        "--exact",
                        "fleet::native::supervisor::tests::installed_replacement_reload_precedes_incompatible_schema_work",
                        "--nocapture",
                    ])
                    .env(PROBE, "1")
                    .env("HEY_BOSS_FLEET_SUPERVISED", supervised)
                    .output()
                    .unwrap();
                assert!(
                    output.status.success(),
                    "supervised={supervised}: {}{}",
                    String::from_utf8_lossy(&output.stdout),
                    String::from_utf8_lossy(&output.stderr)
                );
            }
            return;
        }
        let supervised = std::env::var("HEY_BOSS_FLEET_SUPERVISED").unwrap() == "1";
        for installed in ["test", "replacement", "lookup-failure"] {
            let (_directory, mut fixture) = test_supervisor();
            fixture.ctx.binary = fixture.ctx.state.join("replacement-cli");
            let script = if installed == "lookup-failure" {
                "#!/bin/sh\nexit 1\n".to_owned()
            } else {
                format!("#!/bin/sh\nprintf '%s\\n' '{installed}'\n")
            };
            std::fs::write(&fixture.ctx.binary, script).unwrap();
            std::fs::set_permissions(&fixture.ctx.binary, std::fs::Permissions::from_mode(0o700))
                .unwrap();
            let mut worker = TestTransport(Command::new("sleep").arg("60").spawn().unwrap());
            let local = json!({"id":"worker","pid":worker.0.id(),"active":1,
                "config":{"enabled":true},"runs":[{"id":"run","session_id":"session","number":132}]});
            fixture.state.lock().unwrap().local = vec![local.clone()];
            // Simulate a newer installer migrating the store while this loaded
            // supervisor remains alive. Never change a production database.
            let db = fixture.ctx.db().unwrap();
            let schema: i64 = db
                .pragma_query_value(None, "user_version", |r| r.get(0))
                .unwrap();
            db.pragma_update(None, "user_version", schema + 1).unwrap();
            drop(db);
            assert!(
                fixture
                    .ctx
                    .workers()
                    .unwrap_err()
                    .to_string()
                    .contains("Incompatible issue database")
            );
            let app = Arc::new(fixture);
            let result = app.tick();
            let reload = supervised && installed == "replacement";
            if reload {
                result.unwrap();
            } else {
                let error = result.unwrap_err().to_string();
                assert!(
                    error.contains(if supervised && installed == "lookup-failure" {
                        "CLI build lookup failed"
                    } else {
                        "Incompatible issue database"
                    }),
                    "{error}"
                );
            }
            assert_eq!(app.ctx.stopped(), reload);
            let state = app.state.lock().unwrap();
            assert_eq!(state.local, vec![local]);
            assert_eq!(
                state.local_updated, 0.0,
                "Reload is not a fresh worker observation"
            );
            assert_eq!(
                state
                    .events
                    .iter()
                    .filter(|e| e["detail"] == "Supervisor reloading updated software")
                    .count(),
                usize::from(reload)
            );
            drop(state);
            worker.assert_alive();
            let db = app.ctx.db().unwrap();
            assert_eq!(
                db.pragma_query_value(None, "user_version", |r| r.get::<_, i64>(0))
                    .unwrap(),
                schema + 1
            );
            if reload {
                assert!(
                    !app.ctx.state.join("fleet-main.json").exists(),
                    "Old supervisor rewrote worker configuration before reload"
                );
            }
        }
    }

    #[test]
    fn supervisor_reports_its_loaded_build_after_the_installed_binary_changes() {
        let (_directory, mut fixture) = test_supervisor();
        fixture.ctx.binary = fixture.ctx.state.join("replacement-cli");
        std::fs::write(
            &fixture.ctx.binary,
            "#!/bin/sh\nprintf '%s\\n' 'hey-boss 0.1.0 (build replacement-on-disk)'\n",
        )
        .unwrap();
        std::fs::set_permissions(&fixture.ctx.binary, std::fs::Permissions::from_mode(0o700))
            .unwrap();
        assert!(fixture.ctx.build().unwrap().contains("replacement-on-disk"));
        let app = Supervisor::new(fixture.ctx.clone()).unwrap();
        let loaded = app.state.lock().unwrap().build.clone();
        assert!(loaded.contains(env!("HEY_BOSS_BUILD_ID")), "{loaded}");
        assert!(!loaded.contains("replacement-on-disk"));
    }

    #[test]
    fn resource_relay_creates_regular_tasks_with_images_atomically() {
        let (_directory, app) = test_supervisor();
        let db = app.ctx.db().unwrap();
        db.execute_batch("INSERT INTO projects(id,name,next_number) VALUES('named:Images','Images',1); INSERT INTO project_settings(project_id,prompt,version,drafts_enabled) VALUES('named:Images','',1,0)").unwrap();
        let request = json!({"kind":"resource","request":{"version":1,
            "project":{"id":"named:Images","name":"Images"},
            "actor":{"id":"human:boss","kind":"human","machine":"peer","host":"peer","cwd":"/tmp","source":"test"},
            "request_id":"image-task","operation":{"action":"create","title":"Screenshot","body":"","labels":[],
                "attachments":[{"name":"image.png","data":"eA=="}]}}});
        let created = app.authoritative(&request).unwrap();
        assert_eq!(created["issue"]["draft"], false);
        assert_eq!(app.authoritative(&request).unwrap(), created);
        assert_eq!(
            db.query_row("SELECT count(*) FROM issues", [], |row| row
                .get::<_, i64>(0))
                .unwrap(),
            1
        );
        assert_eq!(
            db.query_row(
                "SELECT count(*) FROM file_attachments WHERE kind='issue' AND target='1'",
                [],
                |row| row.get::<_, i64>(0)
            )
            .unwrap(),
            1
        );
    }

    #[test]
    fn startup_progress_is_not_mistaken_for_an_incompatible_hello() {
        let (_directory, app) = test_supervisor();
        let mut child = Command::new("sh")
            .args(["-c", "printf '%s\\n' '{\"version\":1,\"kind\":\"starting\",\"phase\":\"database\"}'; printf '%s\\n' 'database unavailable' >&2"])
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .unwrap();
        let error = Arc::new(app)
            .channel_inner("test-host", &mut child)
            .unwrap_err()
            .to_string();
        child.wait().unwrap();
        assert!(error.contains("Companion closed before hello"), "{error}");
        assert!(error.contains("database unavailable"), "{error}");
        assert!(error.contains("database"), "{error}");
    }

    #[test]
    fn startup_eof_reports_the_upstream_transport_error() {
        let (_directory, app) = test_supervisor();
        let mut child = Command::new("sh")
            .args([
                "-c",
                "printf '%s\\n' 'synthetic SSH route failure' >&2; exit 1",
            ])
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .unwrap();
        let error = Arc::new(app)
            .channel_inner("test-host", &mut child)
            .unwrap_err();
        child.wait().unwrap();
        assert!(error.to_string().contains("Companion closed before hello"));
        assert!(error.to_string().contains("synthetic SSH route failure"));
    }

    #[test]
    fn startup_eof_does_not_wait_indefinitely_for_open_stderr() {
        let (_directory, app) = test_supervisor();
        let mut child = Command::new("sh")
            .args(["-c", "exec 1>&-; exec sleep 10"])
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .unwrap();
        let started = Instant::now();
        let error = Arc::new(app)
            .channel_inner("test-host", &mut child)
            .unwrap_err();
        let elapsed = started.elapsed();
        child.kill().unwrap();
        child.wait().unwrap();
        assert!(error.to_string().contains("Companion closed before hello"));
        assert!(elapsed < Duration::from_secs(2), "waited {elapsed:?}");
    }

    #[test]
    fn queued_signal_contention_does_not_block_local_observation_or_peers() {
        let (_directory, fixture) = test_supervisor();
        let app = Arc::new(fixture);
        let writer = app.ctx.db().unwrap();
        writer.execute_batch("BEGIN IMMEDIATE").unwrap();
        let slow = app.clone();
        let signaling = std::thread::spawn(move || {
            slow.signal(
                &json!({"id":"test-signal","host":"local","worker":"test","signal":"pause"}),
            )
        });
        // Observe the actual SQLite wait rather than relying on a sleep.
        let deadline = Instant::now() + Duration::from_secs(2);
        while app.configuration.try_lock().is_ok() && Instant::now() < deadline {
            std::thread::yield_now();
        }
        assert!(
            app.configuration.try_lock().is_err(),
            "signal never reached its serialized write"
        );
        let healthy = app.clone();
        let (tx, rx) = mpsc::channel();
        let progressing = std::thread::spawn(move || {
            healthy.observe_local().unwrap();
            tx.send(healthy.update("healthy", json!({"heartbeat":2})))
                .unwrap();
        });
        let progress = rx.recv_timeout(Duration::from_secs(1));
        writer.execute_batch("ROLLBACK").unwrap();
        signaling.join().unwrap().unwrap();
        progressing.join().unwrap();
        progress
            .expect("signal writer stalled local observation and healthy peer")
            .unwrap();
        assert!(app.state.lock().unwrap().local_updated > 0.0);
        let db = app.ctx.db().unwrap();
        assert_eq!(
            replica::rows(
                &db,
                "SELECT state FROM fleet_signals WHERE id='test-signal'",
                &[]
            )
            .unwrap()[0]["state"],
            "pending"
        );
    }

    #[test]
    fn sqlite_snapshot_contention_does_not_block_other_machine_updates() {
        let (_directory, fixture) = test_supervisor();
        let app = Arc::new(fixture);
        app.update("healthy", json!({"state":"connected","heartbeat":1}))
            .unwrap();
        let writer = app.ctx.db().unwrap();
        writer.execute_batch("BEGIN IMMEDIATE").unwrap();
        let slow = app.clone();
        let saving = std::thread::spawn(move || slow.update("slow", json!({"state":"connected"})));
        // Do not probe persistence.try_lock(): save_machines uses try_lock too,
        // so the observer could steal its one chance to begin the write.
        let snapshot_started = || {
            let state = app.state.lock().unwrap();
            state.machines.contains_key("slow") && !state.machines_dirty
        };
        let deadline = Instant::now() + Duration::from_secs(2);
        while !snapshot_started() && Instant::now() < deadline {
            std::thread::yield_now();
        }
        assert!(
            snapshot_started(),
            "snapshot never reached its serialized write"
        );
        let healthy = app.clone();
        let (tx, rx) = mpsc::channel();
        let progressing = std::thread::spawn(move || {
            let result = healthy.update("healthy", json!({"heartbeat":2}));
            let startup = healthy.update("new-peer", json!({"state":"connecting"}));
            tx.send((result, startup)).unwrap();
        });
        let progress = rx.recv_timeout(Duration::from_secs(1));
        writer.execute_batch("ROLLBACK").unwrap();
        saving.join().unwrap().unwrap();
        progressing.join().unwrap();
        let (heartbeat, startup) =
            progress.expect("unrelated heartbeat and startup stalled behind snapshot write");
        heartbeat.unwrap();
        startup.unwrap();
        assert!(app.state.lock().unwrap().machines_dirty);
        // The maintenance retry must save updates that arrived during the
        // blocked write even without another substantive peer update.
        app.save_machines().unwrap();
        let saved = replica::state_get(&app.ctx.db().unwrap(), "machines", Value::Null).unwrap();
        assert_eq!(saved["healthy"]["heartbeat"], 2);
        assert_eq!(saved["new-peer"]["state"], "connecting");
    }

    #[test]
    fn connection_startup_does_not_wait_for_collection_or_maintenance_locks() {
        let (_directory, fixture) = test_supervisor();
        let app = Arc::new(fixture);
        // A stopped context prevents any real transport from being launched.
        app.ctx
            .stop
            .store(true, std::sync::atomic::Ordering::Release);
        let _state = app.state.lock().unwrap();
        let _configuration = app.configuration.lock().unwrap();
        let _persistence = app.persistence.lock().unwrap();
        let mut threads = BTreeMap::new();
        app.start_connections(&[json!({"host":"test-peer"})], &mut threads);
        assert_eq!(threads.len(), 1);
        threads.remove("test-peer").unwrap().join().unwrap();
    }

    #[test]
    fn failed_observation_does_not_advance_the_local_heartbeat() {
        let (_directory, app) = test_supervisor();
        app.ctx
            .db()
            .unwrap()
            .execute_batch("DROP TABLE issue_workers")
            .unwrap();
        assert!(app.observe_local().is_err());
        assert_eq!(app.state.lock().unwrap().local_updated, 0.0);
    }

    #[test]
    fn pressure_flows_through_status_without_persisting_every_sample() {
        let (_directory, app) = test_supervisor();
        app.update("peer", json!({"node":"peer", "state":"connected"}))
            .unwrap();
        let pressure = json!({"kinds":["cpu"],"since":100,"observed_at":115});
        app.update("peer", json!({"pressure":pressure})).unwrap();
        app.state.lock().unwrap().pressure = pressure.clone();
        let status = app.status_request(&json!({"view":"summary"})).unwrap();
        let machines = status["machines"].as_array().unwrap();
        assert_eq!(machines.len(), 2);
        assert!(machines.iter().all(|m| m["pressure"] == pressure));
        let saved = replica::state_get(&app.ctx.db().unwrap(), "machines", json!({})).unwrap();
        assert!(saved["peer"]["pressure"].is_null());
    }

    #[test]
    fn heartbeat_progress_does_not_rewrite_durable_machine_snapshots() {
        let (_directory, app) = test_supervisor();
        let workers = json!([{"id":"worker","runs":[{"summary":"x".repeat(800_000)}]}]);
        app.update(
            "remote",
            json!({"state":"connected","heartbeat":1,"last_sync":1,"workers":workers,"pending":0,"conflicts":0,"applied_revision":"revision"}),
        )
        .unwrap();
        let db = app.ctx.db().unwrap();
        let saved = replica::state_get(&db, "machines", Value::Null).unwrap();
        for heartbeat in 2..100 {
            app.update("remote", json!({"heartbeat":heartbeat}))
                .unwrap();
            // The real heartbeat path also reports a successful sync time.
            app.update("remote", json!({"workers":workers,"pending":0,"conflicts":0,"applied_revision":"revision","last_sync":heartbeat})).unwrap();
        }
        assert_eq!(app.machine("remote")["heartbeat"], 99);
        assert_eq!(app.machine("remote")["last_sync"], 99);
        assert!(saved == replica::state_get(&db, "machines", Value::Null).unwrap());
        app.update("remote", json!({"state":"disconnected","error":"offline"}))
            .unwrap();
        let saved = replica::state_get(&db, "machines", Value::Null).unwrap();
        assert_eq!(saved["remote"]["state"], "disconnected");
        assert_eq!(saved["remote"]["heartbeat"], 99);
        assert_eq!(saved["remote"]["last_sync"], 99);
        assert!(saved["remote"]["workers"] == workers);
    }

    #[test]
    fn a_failed_machine_save_is_retried_even_when_the_fields_are_identical() {
        let (_directory, app) = test_supervisor();
        let db = app.ctx.db().unwrap();
        db.execute_batch("CREATE TRIGGER reject_machine_save BEFORE INSERT ON fleet_state WHEN new.key='machines' BEGIN SELECT RAISE(ABORT,'synthetic persistence failure'); END;").unwrap();
        let fields = json!({"state":"connected","applied_revision":"revision"});
        assert!(app.update("remote", fields.clone()).is_err());
        db.execute_batch("DROP TRIGGER reject_machine_save")
            .unwrap();
        app.update("remote", fields).unwrap();
        let saved = replica::state_get(&db, "machines", Value::Null).unwrap();
        assert_eq!(saved["remote"]["applied_revision"], "revision");
    }

    #[test]
    fn identical_machine_updates_do_not_acquire_the_database_writer_lock() {
        let (_directory, app) = test_supervisor();
        let fields = json!({"state":"connected","applied_revision":"revision"});
        app.update("remote", fields.clone()).unwrap();
        let writer = app.ctx.db().unwrap();
        writer.execute_batch("BEGIN IMMEDIATE").unwrap();
        // A write here would wait for the ten-second SQLite timeout and fail.
        app.update("remote", fields).unwrap();
        app.update("remote", json!({"heartbeat":42})).unwrap();
        app.update("remote", json!({"last_sync":42})).unwrap();
        assert_eq!(app.machine("remote")["heartbeat"], 42);
        assert_eq!(app.machine("remote")["last_sync"], 42);
        writer.execute_batch("ROLLBACK").unwrap();
    }

    #[test]
    fn rolling_upgrade_accepts_saved_revision_only_for_identical_definitions() {
        let workers = json!([{"id":"worker","config":{"enabled":true},"intent":"running"}]);
        let previous =
            json!({"desired_workers":workers,"desired_revision":"python-order-dependent-hash"});
        assert!(configuration_base_matches(
            &json!("python-order-dependent-hash"),
            "native-hash",
            &previous,
            &workers
        ));
        assert!(!configuration_base_matches(
            &json!("python-order-dependent-hash"),
            "native-hash",
            &previous,
            &json!([])
        ));
        assert!(configuration_base_matches(
            &json!("native-hash"),
            "native-hash",
            &previous,
            &json!([])
        ));
        assert!(!configuration_base_matches(
            &Value::Null,
            "native-hash",
            &json!({}),
            &workers
        ));
    }
}
