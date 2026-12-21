use super::{
    Result, authority,
    context::{Context, now, read_frame, send},
    control, conversation, pull,
    replica::{self, invalid},
    takeover,
};
use serde_json::{Value, json};
use std::{
    io::{BufReader, Read, Write},
    os::fd::{AsRawFd, FromRawFd},
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, Ordering},
        mpsc,
    },
    time::{Duration, Instant},
};
// A receipt is published only after installation succeeds. Check the actual
// binary too, so an incomplete swap or rollback never forces a reconnect.
fn completed_upgrade(ctx: &Context) -> bool {
    let Ok(receipt) = ctx.read_json(&ctx.state.join("upgrade-receipt.json"), Value::Null) else {
        return false;
    };
    let Some(build) = receipt["source"]["build"].as_str() else {
        return false;
    };
    if build.is_empty() || build == env!("HEY_BOSS_BUILD_ID") {
        return false;
    }
    ctx.build()
        .is_ok_and(|installed| installed.ends_with(&format!("(build {build})")))
}

fn local_config(ctx: &Context) -> Result<Vec<Value>> {
    Ok(
        ctx.read_json(&ctx.state.join("fleet-agent.json"), json!({}))?["workers"]
            .as_array()
            .into_iter()
            .flatten()
            .filter(|w| w.get("local_revision").is_some())
            .cloned()
            .collect(),
    )
}
fn reply(output: &Arc<Mutex<std::io::Stdout>>, value: Value) -> Result<()> {
    send(&mut *output.lock().unwrap(), value)
}

// Transport observation must not wait for database or worker collection. Keep
// last_sync separate: receiving a ping is not evidence that a pull was applied.
struct ConnectionStatus {
    ctx: Context,
    value: Value,
    written: Option<Instant>,
}
impl ConnectionStatus {
    fn new(ctx: Context, last_sync: Value) -> Self {
        Self {
            ctx,
            value: json!({"connected_at":0,"last_sync":last_sync}),
            written: None,
        }
    }
    fn observe(&mut self, connected: bool) -> Result<()> {
        self.value["connected_at"] = json!(if connected { now() } else { 0.0 });
        if !connected
            || self
                .written
                .is_none_or(|time| time.elapsed() >= Duration::from_secs(1))
        {
            self.write()?;
        }
        Ok(())
    }
    fn synced(&mut self) -> Result<()> {
        self.value["last_sync"] = json!(now());
        self.write()
    }
    fn write(&mut self) -> Result<()> {
        self.ctx
            .atomic_json(&self.ctx.state.join("fleet-agent-status.json"), &self.value)?;
        self.written = Some(Instant::now());
        Ok(())
    }
}

// Database work can outlast a heartbeat interval. Report transport liveness
// independently; revision/cursor acknowledgments still follow application.
struct OperationProgress {
    done: Option<mpsc::Sender<()>>,
    thread: Option<std::thread::JoinHandle<()>>,
}
impl OperationProgress {
    fn start<W: Write + Send + 'static>(output: Arc<Mutex<W>>, operation: &'static str) -> Self {
        let (done, wait) = mpsc::channel::<()>();
        let thread = std::thread::spawn(move || {
            while matches!(
                wait.recv_timeout(Duration::from_secs(5)),
                Err(mpsc::RecvTimeoutError::Timeout)
            ) {
                if send(
                    &mut *output.lock().unwrap(),
                    json!({"kind":"ack","progress":operation}),
                )
                .is_err()
                {
                    break;
                }
            }
        });
        Self {
            done: Some(done),
            thread: Some(thread),
        }
    }
}
impl Drop for OperationProgress {
    fn drop(&mut self) {
        drop(self.done.take());
        let _ = self.thread.take().unwrap().join();
    }
}

#[derive(Default)]
struct Contention(std::collections::HashSet<&'static str>);
impl Contention {
    fn finish(
        &mut self,
        operation: Option<&'static str>,
        result: Result<()>,
    ) -> Result<Option<Value>> {
        let Some(operation @ ("configure" | "pull" | "heartbeat")) = operation else {
            return result.map(|()| None);
        };
        match result {
            Ok(()) if self.0.remove(operation) => Ok(Some(json!({
                "kind":"ack","database_operation":operation,"database_error":null
            }))),
            Ok(()) => Ok(None),
            Err(error) if database_busy(error.as_ref()) => {
                // Do not replay a partially completed operation here. The next
                // configuration/pull/ping uses durable revisions and cursors.
                // No snapshot or application acknowledgment accompanies failure.
                self.0.insert(operation);
                Ok(Some(json!({"kind":"ack","database_operation":operation,
                    "database_error":error.to_string()})))
            }
            Err(error) => Err(error),
        }
    }
}

pub(super) fn database_busy(mut error: &(dyn std::error::Error + 'static)) -> bool {
    loop {
        if error
            .downcast_ref::<crate::issues::Error>()
            .is_some_and(|e| e.code == "database_busy")
            || matches!(error.downcast_ref::<rusqlite::Error>(),
                Some(rusqlite::Error::SqliteFailure(code, _)) if matches!(code.code,
                    rusqlite::ErrorCode::DatabaseBusy | rusqlite::ErrorCode::DatabaseLocked))
        {
            return true;
        }
        let Some(source) = error.source() else {
            return false;
        };
        error = source;
    }
}

// Receive replies independently of database work. Four wire-bounded frames
// retain backpressure for bulk transfers; repeated pings occupy only one slot
// until their heartbeat has finished. A slow pull must not hide an RPC reply.
struct Incoming {
    messages: Option<mpsc::Receiver<Result<Option<Value>>>>,
    ping: Arc<AtomicBool>,
    handling_ping: bool,
    cancel: Arc<AtomicBool>,
    thread: Option<std::thread::JoinHandle<()>>,
}
const SUPERVISOR_IDLE_TIMEOUT: Duration = Duration::from_secs(60);

struct Interruptible<R> {
    input: R,
    deadline: Instant,
    cancel: Arc<AtomicBool>,
    stop: Arc<AtomicBool>,
}
impl<R: Read + AsRawFd> Read for Interruptible<R> {
    fn read(&mut self, bytes: &mut [u8]) -> std::io::Result<usize> {
        while !self.cancel.load(Ordering::Acquire) && !self.stop.load(Ordering::Acquire) {
            let mut fd = libc::pollfd {
                fd: self.input.as_raw_fd(),
                events: libc::POLLIN,
                revents: 0,
            };
            let ready = unsafe { libc::poll(&mut fd, 1, 100) };
            if ready > 0 {
                let length = self.input.read(bytes)?;
                if length > 0 {
                    self.deadline = Instant::now() + SUPERVISOR_IDLE_TIMEOUT;
                }
                return Ok(length);
            }
            if ready == 0 && Instant::now() >= self.deadline {
                return Err(std::io::Error::new(
                    std::io::ErrorKind::TimedOut,
                    "Supervisor sent no data for 60 seconds; reconnecting",
                ));
            }
            if ready < 0 {
                let error = std::io::Error::last_os_error();
                if error.kind() != std::io::ErrorKind::Interrupted {
                    return Err(error);
                }
            }
        }
        Ok(0)
    }
}
impl Incoming {
    #[cfg(test)]
    fn start<R: Read + AsRawFd + Send + 'static>(
        input: R,
        replies: mpsc::SyncSender<Value>,
        github: Option<super::github_relay::Replies>,
        stop: Arc<AtomicBool>,
        observe: impl FnMut(bool) -> Result<()> + Send + 'static,
    ) -> Self {
        Self::with_output(
            input,
            replies,
            github,
            None,
            stop,
            observe,
            Arc::new(Mutex::new(std::io::sink())),
        )
    }
    fn with_output<R: Read + AsRawFd + Send + 'static, W: Write + Send + 'static>(
        input: R,
        replies: mpsc::SyncSender<Value>,
        github: Option<super::github_relay::Replies>,
        sessions: Option<Context>,
        stop: Arc<AtomicBool>,
        mut observe: impl FnMut(bool) -> Result<()> + Send + 'static,
        output: Arc<Mutex<W>>,
    ) -> Self {
        // Session controls must not wait for filesystem discovery or replica
        // writes. Both queues remain bounded independently of bulk transfers.
        let browsers = sessions.as_ref().map(|ctx| super::browser::queue(ctx.clone(),output.clone()));
        let sessions = sessions.map(|ctx| {
            let queue = || {
                let (commands, incoming) = mpsc::sync_channel::<Value>(2);
                let ctx = ctx.clone();
                let output = output.clone();
                std::thread::spawn(move || {
                    while let Ok(message) = incoming.recv() {
                        let result = (if message["node_id"] != ctx.node {
                            Err(std::io::Error::other("Chat owning machine identity does not match this connection; nothing was executed."))
                        } else if message["action"] == "title" {
                            crate::agent_titles::cached_request(&ctx.state, &ctx.node, &message, ctx.stop.clone())
                        } else if message["action"] == "models" {
                            crate::agent_models::cached_request(&ctx.node, &message, ctx.stop.clone())
                        } else if matches!(message["action"].as_str(),Some("history_list"|"history_read")) {
                            crate::agent_history::request(&ctx.home,&ctx.state,&ctx.node,&message)
                        } else if message["action"] == "icon" {
                            super::project_icons::request(&ctx, &message).map_err(std::io::Error::other)
                        } else {
                            crate::agent_sessions::request(&ctx.state, &ctx.binary, &message)
                        })
                            .unwrap_or_else(|error| json!({"ok":false,"error":error.to_string()}));
                        if send(
                            &mut *output.lock().unwrap(),
                            json!({"kind":"agent_session","id":message["id"],"result":result}),
                        )
                        .is_err()
                        {
                            break;
                        }
                    }
                });
                commands
            };
            (queue(), queue())
        });
        let (messages, received) = mpsc::sync_channel(4);
        let ping = Arc::new(AtomicBool::new(false));
        let pending_ping = ping.clone();
        let cancel = Arc::new(AtomicBool::new(false));
        let reader_cancel = cancel.clone();
        let thread = std::thread::spawn(move || {
            let mut input = BufReader::new(Interruptible {
                input,
                deadline: Instant::now() + SUPERVISOR_IDLE_TIMEOUT,
                cancel: reader_cancel,
                stop,
            });
            loop {
                let frame = read_frame(&mut input).and_then(|message| {
                    if message.as_ref().is_some_and(|m| m["version"] != 1) {
                        Err(invalid("Unsupported fleet protocol version"))
                    } else {
                        if message.is_some() {
                            observe(true)?;
                        }
                        Ok(message)
                    }
                });
                if let Ok(Some(message)) = &frame {
                    if message["kind"] == "browser" {
                        if !browsers.as_ref().is_some_and(|queue| queue.try_send(message.clone()).is_ok()) {
                            let _ = send(&mut *output.lock().unwrap(), json!({"kind":"browser","id":message["id"],"result":{"ok":false,"error":"Browser Lab request queue is busy"}}));
                        }
                        continue;
                    }
                    if message["kind"] == "agent_session" {
                        let queued = sessions.as_ref().is_some_and(|(controls, discovery)| {
                            let commands = if matches!(
                                message["action"].as_str(),
                                Some("models" | "title" | "history_list" | "history_read" | "icon")
                            ) {
                                discovery
                            } else {
                                controls
                            };
                            commands.try_send(message.clone()).is_ok()
                        });
                        if !queued {
                            let _ = send(
                                &mut *output.lock().unwrap(),
                                json!({
                                    "kind":"agent_session","id":message["id"],
                                    "result":{"ok":false,"error":"Chat control queue is unavailable. Retry with the same request_id."}
                                }),
                            );
                        }
                        continue;
                    }
                    if message["kind"] == "utility" {
                        let output = output.clone();
                        let message = frame.unwrap().unwrap();
                        std::thread::spawn(move || {
                            let result = crate::utilities::execute(&message);
                            let _ = send(
                                &mut *output.lock().unwrap(),
                                json!({"kind":"utility","id":message["id"],"result":result}),
                            );
                        });
                        continue;
                    }
                    if let Some(github) = &github {
                        if message["kind"] == "configure" {
                            github.configure(message);
                        }
                        if message["kind"] == "github_reply" {
                            if let Err(error) = github.receive(message) {
                                github.close();
                                let _ = messages.send(Err(error));
                                break;
                            }
                            continue;
                        }
                    }
                    if message["kind"] == "authority_reply" {
                        let _ = replies.try_send(frame.unwrap().unwrap());
                        continue;
                    }
                    if message["kind"] == "ping" && pending_ping.swap(true, Ordering::AcqRel) {
                        continue;
                    }
                }
                let done = !matches!(frame, Ok(Some(_)));
                if done && let Some(github) = &github {
                    github.close();
                }
                if messages.send(frame).is_err() || done {
                    break;
                }
            }
            if let Some(github) = &github {
                github.close();
            }
            let _ = observe(false);
        });
        Self {
            messages: Some(received),
            ping,
            handling_ping: false,
            cancel,
            thread: Some(thread),
        }
    }
    fn next(&mut self) -> Result<Option<Value>> {
        self.finish_ping();
        let message = self
            .messages
            .as_ref()
            .unwrap()
            .recv()
            .map_err(|_| invalid("Fleet input reader exited"))??;
        self.handling_ping = message.as_ref().is_some_and(|m| m["kind"] == "ping");
        Ok(message)
    }
    fn finish_ping(&mut self) {
        if self.handling_ping {
            self.ping.store(false, Ordering::Release);
            self.handling_ping = false;
        }
    }
}
impl Drop for Incoming {
    fn drop(&mut self) {
        self.cancel.store(true, Ordering::Release);
        // Wake both a blocked sender and a reader waiting for a partial frame.
        drop(self.messages.take());
        let _ = self.thread.take().unwrap().join();
    }
}
pub(super) fn stdio(ctx: Context, startup: super::handshake::Progress) -> Result<()> {
    let _titles = crate::agent_titles::Shutdown(ctx.stop.clone());
    let _models = crate::agent_models::Shutdown(ctx.stop.clone());
    // Register fleet identity before journaling and exporting the first hello.
    startup.phase("identity");
    ctx.rpc(json!({"action":"whoami"}))?;
    startup.phase("capture");
    let db = ctx.db()?;
    let role: String = db.query_row("SELECT role FROM fleet_meta WHERE id=1", [], |r| r.get(0))?;
    if role == "standalone" {
        startup.phase("bootstrap");
        // The initial contribution is a logical journal. A standalone archive
        // has no remote source yet, so materialize its history before joining.
        for row in replica::rows(
            &db,
            "SELECT project_id,number FROM issues WHERE archive_key IS NOT NULL",
            &[],
        )? {
            crate::issues::archive::restore_issue(
                &db,
                row["project_id"].as_str().unwrap(),
                row["number"].as_i64().unwrap(),
                crate::issues::worker::now(),
            )?;
        }
        crate::issues::archive::backup_store(
            &db,
            &ctx.state
                .join(format!("fleet-bootstrap-{}.db", now() as i64)),
        )?;
        replica::install_capture(&db, "agent", &ctx.node)?;
        let tx = db.unchecked_transaction()?;
        for table in [
            "agents",
            "issues",
            "issue_status_updates",
            "issue_subtasks",
            "comments",
            "events",
            "issue_pull_requests",
        ] {
            for row in replica::rows(&db, &format!("SELECT * FROM {table}"), &[])? {
                replica::execute(
                    &db,
                    "INSERT INTO fleet_outbox(table_name,after_json,created_at) VALUES(?,?,?)",
                    &[
                        json!(table),
                        json!(row.to_string()),
                        json!(crate::issues::worker::now()),
                    ],
                )?;
            }
        }
        let max: i64 = db.query_row("SELECT coalesce(max(seq),0) FROM fleet_outbox", [], |r| {
            r.get(0)
        })?;
        replica::state_set(&db, "bootstrap_last_seq", &json!(max))?;
        tx.commit()?;
    }
    startup.phase("capture");
    replica::install_capture(&db, "agent", &ctx.node)?;
    let output = Arc::new(Mutex::new(std::io::stdout()));
    startup.phase("relay");
    let relay = authority::Relay::start(&ctx, output.clone())?;
    let github = match super::github_relay::Relay::start(output.clone()) {
        Ok(relay) => Some(relay),
        Err(error) => {
            eprintln!("GitHub read relay unavailable; local reads remain available: {error}");
            None
        }
    };
    startup.phase("workers");
    crate::issues::worker_history::install(&db)?;
    let mut history_versions = std::collections::HashMap::new();
    let workers = ctx.workers_incremental(&mut history_versions)?;
    let mut history = super::worker_history::History::new(&workers);
    let mut incremental_history = false;
    startup.phase("snapshot");
    let chief_ownership = crate::chief_ownership::read(&db)?;
    let hello = json!({"kind":"hello","secrets_identity":crate::secrets::open_at(&ctx.path).and_then(|s| s.enrollment()).ok(),"capabilities":{"browser_v1":true,"agent_sessions_v1":true,"peer_sync_v1":true,"distributed_v1":true,"utils_v1":true,"worker_history_v1":true,"job_execution":true,"pull_gzip_chunks":true,"issue_archives":true,"github_reads_v1":github.is_some()},"node":ctx.node,"hostname":crate::issues::identity::host(),"build":Context::running_build(),"projects":replica::rows(&db,"SELECT * FROM projects",&[])?,"local_config":local_config(&ctx)?,"chief_ownership":chief_ownership,"project_checkouts":super::projects::resolved(&ctx)?,"workers":workers,"cursor":replica::state_get(&db,"cursor",Value::Null)?,"revision":replica::state_get(&db,"revision",Value::Null)?,"pending":count(&db,"fleet_outbox")?});
    let status = Arc::new(Mutex::new(ConnectionStatus::new(
        ctx.clone(),
        replica::state_get(&db, "last_sync", Value::Null)?,
    )));
    // Join the reporter before hello so startup frames cannot leak into the session.
    drop(startup);
    reply(&output, hello)?;
    let (tx, rx) = mpsc::sync_channel::<Value>(100);
    let signals = ctx.clone();
    let signal_output = output.clone();
    std::thread::spawn(move || {
        while let Ok(message) = rx.recv() {
            let result = control::apply_signal(&signals, &message).unwrap_or_else(
                |e| json!({"id":message["id"],"state":"pending","error":e.to_string()}),
            );
            if reply(&signal_output, json!({"kind":"ack","signal":result})).is_err() {
                break;
            }
        }
    });
    let fd = unsafe { libc::fcntl(libc::STDIN_FILENO, libc::F_DUPFD_CLOEXEC, 0) };
    if fd < 0 {
        return Err(std::io::Error::last_os_error().into());
    }
    let input = unsafe { std::fs::File::from_raw_fd(fd) };
    let observed = status.clone();
    let mut input = Incoming::with_output(
        input,
        relay.replies(),
        github.as_ref().map(|relay| relay.replies()),
        Some(ctx.clone()),
        ctx.stop.clone(),
        move |connected| observed.lock().unwrap().observe(connected),
        output.clone(),
    );
    let mut pulls = pull::PullReader::default();
    let mut contention = Contention::default();
    while !ctx.stopped() {
        let Some(message) = input.next()? else {
            break;
        };
        // End at a message boundary, before starting another database task.
        // The supervisor reconnects; detached workers keep their execution.
        if message["kind"] == "ping" && completed_upgrade(&ctx) {
            break;
        }
        let operation = match message["kind"].as_str() {
            Some("pull" | "pull_end") => Some("pull"),
            Some("configure") => Some("configure"),
            Some("sync_config") => Some("sync_config"),
            Some("ping") => Some("heartbeat"),
            Some("conversation" | "takeover" | "broadcast_delivery") => Some("request"),
            _ => None,
        };
        let _progress =
            operation.map(|operation| OperationProgress::start(output.clone(), operation));
        let Some(message) = pulls.receive(message)? else {
            continue;
        };
        let mut completed = true;
        let result = (|| -> Result<()> {
            match message["kind"].as_str() {
                Some("sync_config") => {
                    let result = match super::peer_sync::apply(&ctx, &message["settings"]) {
                        Ok(result) => json!({"kind":"sync_config_ack","result":result}),
                        Err(error) => json!({"kind":"sync_config_ack","error":error.to_string()}),
                    };
                    reply(&output, result)?;
                }
                Some("configure") => {
                    crate::browser_lab::configure(&ctx.home,&ctx.state,&ctx.binary,message["browser"] == true)?;
                    incremental_history = message["worker_history_v1"] == true;
                    relay.configure(&message);
                    let ack = control::configure_companion(&ctx, &message)?;
                    completed = ack.get("revision").is_some();
                    reply(&output, ack)?;
                }
                Some("pull") => {
                    if db.query_row("SELECT role='peer' FROM fleet_meta WHERE id=1", [], |r| {
                        r.get::<_, bool>(0)
                    })? {
                        return Err(invalid(
                            "Legacy replication is fenced after distributed cutover; upgrade the relay",
                        ));
                    }
                    let deadline = Instant::now() + Duration::from_secs(5);
                    loop {
                        let payload = super::archive::prepare_pull(
                            &db,
                            &message["payload"],
                            |key, project, number, cursor| {
                                authority::call_cancellable(
                                    &ctx.state,
                                    &ctx.path,
                                    json!({"kind":"issue_archive","key":key,"project":project,"number":number,"cursor":cursor}),
                                    &|| ctx.stopped(),
                                )
                            },
                        )?;
                        match replica::apply_pull(
                            &db,
                            &ctx.node,
                            &payload,
                            message["receipts"]
                                .as_array()
                                .map(Vec::as_slice)
                                .unwrap_or(&[]),
                        ) {
                            Ok(()) => break,
                            Err(error)
                                if error
                                    .downcast_ref::<crate::issues::Error>()
                                    .is_some_and(|e| e.code == "archive_retry")
                                    && Instant::now() < deadline =>
                            {
                                continue;
                            }
                            Err(error) => {
                                if error
                                    .downcast_ref::<crate::issues::Error>()
                                    .is_some_and(|e| e.code == "watch_delta_base")
                                {
                                    // Retry this unacknowledged cursor with full watch
                                    // rows once. Keep the cursor and other tables intact.
                                    replica::state_set(&db, "watch_delta_repair", &json!(true))?;
                                }
                                return Err(error);
                            }
                        }
                    }
                    crate::chief_ownership::stop_unassigned(&db)?;
                    status.lock().unwrap().synced()?;
                    control::reconcile(
                        &ctx,
                        &ctx.read_json(&ctx.state.join("fleet-agent.json"), json!({}))?,
                    )?;
                    reply(
                        &output,
                        json!({"kind":"ack","cursor":replica::state_get(&db,"cursor",Value::Null)?,"pending":count(&db,"fleet_outbox")?}),
                    )?;
                }
                Some("signal") => {
                    if tx.try_send(message.clone()).is_err() {
                        reply(
                            &output,
                            json!({"kind":"ack","signal":{"id":message["id"],"state":"pending","error":"Worker control queue is busy"}}),
                        )?;
                    }
                }
                Some("conversation" | "takeover" | "broadcast_delivery") => {
                    let cursor = message.get("cursor").cloned().unwrap_or(json!(0));
                    let result = if message["kind"] == "broadcast_delivery" {
                        takeover::broadcast_delivery(&ctx, &message)
                    } else if message["kind"] == "takeover" {
                        takeover::apply(&ctx, message["run"].as_str().unwrap_or(""))
                    } else {
                        conversation::page(&ctx, message["run"].as_str().unwrap_or(""), &cursor)
                    }
                    .unwrap_or_else(|e| json!({"ok":false,"error":e.to_string()}));
                    reply(
                        &output,
                        json!({"kind":message["kind"],"id":message["id"],"result":result}),
                    )?;
                }
                Some("job_dispatch") => {
                    let dispatch = serde_json::from_value(message["dispatch"].clone())?;
                    let markdown = message["markdown"]
                        .as_str()
                        .ok_or_else(|| invalid("Missing job instructions"))?;
                    super::jobs::receive(&ctx, &dispatch, markdown)?;
                }
                Some("job_ack") => {
                    super::jobs::acknowledge(
                        &ctx,
                        &serde_json::from_value(message["report"].clone())?,
                    )?;
                }
                Some("ping") => {
                    let secrets_error = message.get("secrets_machines").and_then(|cards| {
                        serde_json::from_value::<Vec<hey_boss_secrets::Enrollment>>(cards.clone())
                            .map_err(|_| hey_boss_secrets::Error::InvalidRecord)
                            .and_then(|cards| crate::secrets::sync_machines(&ctx.path, &cards))
                            .err()
                            .map(|e| e.to_string())
                    });
                    let utility_error = message
                        .get("global_utilities")
                        .map(|names| super::global_utilities::apply(&ctx, names))
                        .unwrap_or(Value::Null);
                    let mut next_versions = history_versions.clone();
                    let workers = if incremental_history {
                        ctx.workers_incremental(&mut next_versions)?
                    } else {
                        ctx.workers()?
                    };
                    // Acknowledgment precedes observation of the stopped Chief.
                    let chief_ownership = crate::chief_ownership::read(&db)?;
                    let distributed_active =
                        db.query_row("SELECT role='peer' FROM fleet_meta WHERE id=1", [], |r| {
                            r.get::<_, bool>(0)
                        })?;
                    let changes = if distributed_active {
                        vec![]
                    } else {
                        replica::journal(&db, 0)?
                    };
                    let heartbeat = json!({"kind":"heartbeat","jobs":super::jobs::capability(&ctx)?,"job_reports":super::jobs::reports(&db, "supervisor")?,"watch_deltas":replica::state_get(&db,"watch_delta_repair",json!(false))? != true,"at":now(),"chief_ownership":chief_ownership,"worker_history_v1":incremental_history,"workers":workers,"changes":changes,"cursor":replica::state_get(&db,"cursor",Value::Null)?,"local_config":local_config(&ctx)?,"pending":count(&db,"fleet_outbox")?,"conflicts":replica::rows(&db,"SELECT count(*) count FROM fleet_conflicts WHERE resolved=0",&[])?[0]["count"],"revision":replica::state_get(&db,"revision",Value::Null)?});
                    let mut heartbeat = heartbeat;
                    heartbeat["pressure"] = crate::health::pressure::sample();
                    heartbeat["distributed_active"] = json!(distributed_active);
                    heartbeat["sync"] = super::distributed::health::cached(&ctx)?;
                    heartbeat["peer_sync"] = super::peer_sync::status(&ctx)?;
                    heartbeat["utility_error"] = utility_error;
                    heartbeat["secrets_error"] = json!(secrets_error);
                    // Only a fully collected heartbeat advances the delta baseline.
                    // A failed observation must not lose runs on the next ping.
                    if incremental_history {
                        history.encode(heartbeat["workers"].as_array_mut().unwrap());
                        history_versions = next_versions;
                    }
                    // The peer can send its next ping as soon as it receives this reply.
                    input.finish_ping();
                    reply(&output, heartbeat)?;
                }
                _ => return Err(invalid("Unknown fleet message kind")),
            }
            Ok(())
        })();
        if result.is_ok() && !completed {
            continue;
        }
        if let Some(ack) = contention.finish(operation, result)? {
            input.finish_ping();
            reply(&output, ack)?;
        }
    }
    // Closing the transport leaves detached workers and active agents alive.
    Ok(())
}
fn count(db: &crate::database::Connection, table: &str) -> Result<i64> {
    Ok(db.query_row(&format!("SELECT count(*) FROM {table}"), [], |r| r.get(0))?)
}
pub(super) fn daemon(ctx: Context) -> Result<()> {
    let Some(_lock) = ctx.lock("fleet-agent.lock", false)? else {
        return Err("Fleet companion is already running".into());
    };
    super::model_recovery::start(ctx.clone());
    super::distributed::start(ctx.clone(), false);
    let jobs = ctx.clone();
    std::thread::spawn(move || {
        while !jobs.stopped() {
            if let Ok(db) = jobs.db()
                && db
                    .query_row("SELECT role='peer' FROM fleet_meta WHERE id=1", [], |r| {
                        r.get::<_, bool>(0)
                    })
                    .unwrap_or(false)
            {
                let result = (|| -> Result<()> {
                    let capability = super::jobs::capability(&jobs)?;
                    super::jobs::schedule(
                        &jobs,
                        &[
                            json!({"node":jobs.node,"state":"connected","heartbeat":now(),"jobs":capability}),
                        ],
                    )
                })();
                if let Err(error) = result {
                    eprintln!("Local schedule: {error}");
                }
            }
            if let Err(error) = super::jobs::reconcile(&jobs) {
                let _ = jobs.atomic_json(
                    &jobs.state.join("jobs-error.json"),
                    &json!({"error":error.to_string(),"at":now()}),
                );
            }
            jobs.wait(Duration::from_secs(1));
        }
    });

    while !ctx.stopped() {
        let interrupted = {
            let _lock = ctx.lock("fleet-worker-control.lock", false)?;
            if _lock.is_some() {
                replica::rows(
                    &ctx.db()?,
                    "SELECT * FROM fleet_signals WHERE host='local' AND state IN ('stopping','starting') ORDER BY created_at",
                    &[],
                )?
            } else {
                vec![]
            }
        };
        for pending in interrupted {
            if let Err(e) = control::apply_signal(&ctx, &pending) {
                ctx.atomic_json(
                    &ctx.state.join("fleet-agent-error.json"),
                    &json!({"worker":pending["worker"],"error":e.to_string(),"at":now()}),
                )?;
            }
        }
        let config = ctx.read_json(&ctx.state.join("fleet-agent.json"), json!({}))?;
        if config.as_object().is_some_and(|m| !m.is_empty())
            && let Err(e) = control::reconcile(&ctx, &config)
        {
            ctx.atomic_json(
                &ctx.state.join("fleet-agent-error.json"),
                &json!({"error":e.to_string(),"at":now()}),
            )?;
        }
        ctx.wait(Duration::from_secs(5));
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn contention_reports_only_typed_busy_errors_and_clears_each_operation_after_success() {
        let mut contention = Contention::default();
        for operation in ["configure", "pull", "heartbeat"] {
            for code in [
                rusqlite::ffi::SQLITE_BUSY,
                rusqlite::ffi::SQLITE_LOCKED,
                rusqlite::ffi::SQLITE_BUSY_SNAPSHOT,
            ] {
                let error = rusqlite::Error::SqliteFailure(
                    rusqlite::ffi::Error::new(code),
                    Some("fixture contention".into()),
                );
                let ack = contention
                    .finish(Some(operation), Err(error.into()))
                    .unwrap()
                    .unwrap();
                assert_eq!(ack["database_operation"], operation);
                assert!(ack["database_error"].is_string());
                for field in ["revision", "cursor", "workers", "last_sync"] {
                    assert!(ack.get(field).is_none(), "Failure acknowledged {field}");
                }
            }
        }
        assert_eq!(contention.0.len(), 3);
        for operation in ["configure", "pull", "heartbeat"] {
            let ack = contention.finish(Some(operation), Ok(())).unwrap().unwrap();
            assert_eq!(ack["database_error"], Value::Null);
            assert!(
                contention
                    .finish(Some(operation), Ok(()))
                    .unwrap()
                    .is_none()
            );
        }
        for error in [
            invalid("database is locked; this text is not a typed SQLite error"),
            std::io::Error::new(std::io::ErrorKind::BrokenPipe, "unknown write outcome").into(),
            rusqlite::Error::SqliteFailure(
                rusqlite::ffi::Error::new(rusqlite::ffi::SQLITE_FULL),
                None,
            )
            .into(),
        ] {
            assert!(contention.finish(Some("pull"), Err(error)).is_err());
        }
        let busy = || {
            Box::new(crate::issues::Error::new("database_busy", "fixture"))
                as Box<dyn std::error::Error + Send + Sync>
        };
        assert!(contention.finish(Some("request"), Err(busy())).is_err());
        assert!(
            contention
                .finish(Some("heartbeat"), Err(busy()))
                .unwrap()
                .is_some()
        );
    }

    #[test]
    fn agent_sessions_reply_while_replication_is_blocked() {
        let root = tempfile::Builder::new()
            .prefix(".hb-chat-transport-")
            .tempdir_in(std::env::current_dir().unwrap())
            .unwrap();
        let ctx = Context {
            home: root.path().to_owned(),
            state: root.path().to_owned(),
            desired: root.path().join("fleet.json"),
            binary: std::env::current_exe().unwrap(),
            path: root.path().join("issues.db"),
            node: "peer".into(),
            stop: Arc::new(AtomicBool::new(false)),
        };
        let request = json!({"kind":"agent_session","host":"peer-alias","node_id":"peer","session":"absent","action":"inspect","id":"transport-id","request_id":"stable-id"});
        let expected = crate::agent_sessions::request(&ctx.state, &ctx.binary, &request)
            .unwrap_or_else(|error| json!({"ok":false,"error":error.to_string()}));
        let (reader, mut writer) = std::os::unix::net::UnixStream::pair().unwrap();
        let (replies, _) = mpsc::sync_channel(2);
        let (frames, received) = mpsc::channel();
        let mut input = Incoming::with_output(
            reader,
            replies,
            None,
            Some(ctx),
            Arc::new(AtomicBool::new(false)),
            |_| Ok(()),
            Arc::new(Mutex::new(Recording {
                bytes: vec![],
                frames,
            })),
        );
        send(&mut writer, json!({"kind":"pull"})).unwrap();
        send(&mut writer, request.clone()).unwrap();
        let result = received.recv_timeout(Duration::from_secs(2)).unwrap();
        assert_eq!(result["kind"], "agent_session");
        assert_eq!(result["id"], "transport-id");
        assert_eq!(result["result"], expected);
        let mut wrong_owner = request;
        wrong_owner["node_id"] = json!("another-node");
        send(&mut writer, wrong_owner).unwrap();
        let refused = received.recv_timeout(Duration::from_secs(2)).unwrap();
        assert!(
            refused["result"]["error"]
                .as_str()
                .unwrap()
                .contains("nothing was executed")
        );
        drop(writer);
        assert_eq!(input.next().unwrap().unwrap()["kind"], "pull");
        drop(input);
    }

    #[test]
    fn agent_sessions_reply_while_history_discovery_is_blocked() {
        history_contention(0);
    }

    #[test]
    fn agent_sessions_reply_when_history_discovery_queue_is_full() {
        history_contention(6);
    }

    fn history_contention(extra_reads: usize) {
        let root = tempfile::Builder::new()
            .prefix(".hb-chat-history-contention-")
            .tempdir_in(std::env::current_dir().unwrap())
            .unwrap();
        let ctx = Context {
            home: root.path().to_owned(),
            state: root.path().to_owned(),
            desired: root.path().join("fleet.json"),
            binary: std::env::current_exe().unwrap(),
            path: root.path().join("issues.db"),
            node: "peer".into(),
            stop: Arc::new(AtomicBool::new(false)),
        };
        drop(crate::issues::Store::open(&ctx.path).unwrap());
        let request = json!({"kind":"agent_session","host":"peer-alias","node_id":"peer","session":"saved","action":"inspect","id":"control"});
        // Create only a stored idle snapshot. No provider, process, or worker starts.
        assert!(crate::agent_sessions::request(&ctx.state, &ctx.binary, &request).is_err());
        let sessions =
            rusqlite::Connection::open(ctx.state.join("agent-sessions/sessions.db")).unwrap();
        sessions
            .execute(
                "INSERT INTO sessions(id,launch,state,phase) VALUES('saved','{}','{}','idle')",
                [],
            )
            .unwrap();
        let expected = crate::agent_sessions::request(&ctx.state, &ctx.binary, &request).unwrap();
        std::fs::create_dir(ctx.state.join("agent-history")).unwrap();
        let discovery =
            rusqlite::Connection::open(ctx.state.join("agent-history/discovery.db")).unwrap();
        discovery
            .execute_batch(
                "PRAGMA journal_mode=WAL; CREATE TABLE held(id INTEGER); BEGIN IMMEDIATE;",
            )
            .unwrap();
        let (reader, mut writer) = std::os::unix::net::UnixStream::pair().unwrap();
        let (replies, _) = mpsc::sync_channel(2);
        let (frames, received) = mpsc::channel();
        let input = Incoming::with_output(
            reader,
            replies,
            None,
            Some(ctx.clone()),
            Arc::new(AtomicBool::new(false)),
            |_| Ok(()),
            Arc::new(Mutex::new(Recording {
                bytes: vec![],
                frames,
            })),
        );
        // A stale fixture cursor reaches the writer lock but never enumerates
        // environment-configured provider roots when the lock is released.
        send(&mut writer, json!({"kind":"agent_session","host":"peer-alias","node_id":"peer","action":"history_list","provider":"claude","cursor":{"scan":"fixture","after":0},"id":"history"})).unwrap();
        for index in 0..extra_reads {
            send(&mut writer,json!({"kind":"agent_session","host":"peer-alias","node_id":"peer","action":"history_list","provider":"claude","cursor":{"scan":"fixture","after":0},"id":format!("history-{index}")})).unwrap();
        }
        let remote_started = Instant::now();
        send(&mut writer, request.clone()).unwrap();
        let local_started = Instant::now();
        assert_eq!(
            crate::agent_sessions::request(&ctx.state, &ctx.binary, &request).unwrap(),
            expected
        );
        let local_elapsed = local_started.elapsed();
        let deadline = remote_started + Duration::from_secs(1);
        let mut responses = vec![];
        let while_locked = loop {
            match received.recv_timeout(deadline.saturating_duration_since(Instant::now())) {
                Ok(response) if response["id"] == "control" => break Ok(response),
                Ok(response) => responses.push(response),
                Err(error) => break Err(error),
            }
        };
        eprintln!(
            "Held history writer ({extra_reads} queued reads): local inspect {:?}; remote reply before release: {} after {:?}",
            local_elapsed,
            while_locked.is_ok(),
            remote_started.elapsed()
        );
        discovery.execute_batch("ROLLBACK").unwrap();
        // Always release contention and drain the isolated transport before asserting.
        responses.extend(while_locked.as_ref().ok().cloned().into_iter());
        while responses.len() < 2 + extra_reads {
            responses.push(received.recv_timeout(Duration::from_secs(5)).unwrap());
        }
        drop(writer);
        drop(input);
        assert_eq!(
            ctx.db()
                .unwrap()
                .query_row("SELECT count(*) FROM issue_workers", [], |r| r
                    .get::<_, i64>(0))
                .unwrap(),
            0
        );
        assert!(
            responses
                .iter()
                .any(|response| response["id"] == "control" && response["result"] == expected)
        );
        if extra_reads > 0 {
            assert!(
                responses.iter().any(|response| response["id"]
                    .as_str()
                    .is_some_and(|id| id.starts_with("history-"))
                    && response["result"]["error"]
                        .as_str()
                        .is_some_and(|error| error.contains("queue is unavailable"))),
                "Discovery pressure must remain bounded without occupying the control queue"
            );
        }
        let response = while_locked.expect("Remote session control waited behind unrelated history discovery; local control bypassed the same lock");
        assert_eq!(response["id"], "control");
        assert_eq!(response["result"], expected);
    }

    #[test]
    fn utilities_execute_while_replication_is_blocked() {
        let (reader, mut writer) = std::os::unix::net::UnixStream::pair().unwrap();
        let (replies, _) = mpsc::sync_channel(2);
        let (frames, received) = mpsc::channel();
        let mut input = Incoming::with_output(
            reader,
            replies,
            None,
            None,
            Arc::new(AtomicBool::new(false)),
            |_| Ok(()),
            Arc::new(Mutex::new(Recording {
                bytes: vec![],
                frames,
            })),
        );
        // Leave the replication consumer idle, with work and coalesced pings pending.
        send(&mut writer, json!({"kind":"pull"})).unwrap();
        for _ in 0..100 {
            send(&mut writer, json!({"kind":"ping"})).unwrap();
        }
        send(&mut writer, json!({"kind":"utility","id":"fast","utility":{"command":"printf responsive"},"args":[],"stdin":""})).unwrap();
        let result = received.recv_timeout(Duration::from_secs(2));
        drop(writer);
        assert_eq!(input.next().unwrap().unwrap()["kind"], "pull");
        drop(input);
        let reply = result.expect("Utility waited for the blocked replication consumer");
        assert_eq!(reply["id"], "fast");
        assert_eq!(reply["result"]["code"], 0);
        assert_eq!(
            crate::utilities::decode(&reply["result"]["stdout"]).unwrap(),
            b"responsive"
        );
    }

    #[test]
    fn silent_transport_expires_and_releases_its_relay_without_peer_eof() {
        let (root, mut ctx, store) = super::super::context::tests::test_context();
        // macOS temporary directories can exceed the Unix socket path limit.
        let relay_state = std::path::PathBuf::from("/tmp")
            .join(format!("hb-idle-{}", super::super::context::id().unwrap()));
        std::fs::create_dir(&relay_state).unwrap();
        ctx.state = relay_state.clone();
        let output = Arc::new(Mutex::new(Vec::<u8>::new()));
        let relay = authority::Relay::start(&ctx, output.clone()).unwrap();
        let (reader, _peer) = std::os::unix::net::UnixStream::pair().unwrap();
        let cancel = Arc::new(AtomicBool::new(false));
        let cancelled = cancel.clone();
        let (sent, received) = mpsc::channel();
        let thread = std::thread::spawn(move || {
            let mut input = Interruptible {
                input: reader,
                deadline: Instant::now(),
                cancel: cancelled,
                stop: Arc::new(AtomicBool::new(false)),
            };
            let result = input.read(&mut [0_u8; 1]);
            drop(relay);
            let _ = sent.send(result);
        });
        let result = received.recv_timeout(Duration::from_secs(1));
        cancel.store(true, Ordering::Release);
        thread.join().unwrap();
        let replacement = authority::Relay::start(&ctx, output);
        let rebound = replacement.is_ok();
        drop(replacement);
        drop(store);
        std::fs::remove_dir_all(relay_state).unwrap();
        std::fs::remove_dir_all(root).unwrap();
        assert_eq!(
            result.unwrap().unwrap_err().kind(),
            std::io::ErrorKind::TimedOut
        );
        assert!(rebound, "Expired transport kept the relay lock");
    }

    #[test]
    fn incoming_bytes_renew_the_silent_transport_deadline() {
        let (reader, mut writer) = std::os::unix::net::UnixStream::pair().unwrap();
        let old = Instant::now() + Duration::from_secs(1);
        let mut input = Interruptible {
            input: reader,
            deadline: old,
            cancel: Arc::new(AtomicBool::new(false)),
            stop: Arc::new(AtomicBool::new(false)),
        };
        writer.write_all(b"ping").unwrap();
        assert_eq!(input.read(&mut [0_u8; 4]).unwrap(), 4);
        assert!(input.deadline > old + Duration::from_secs(50));
        input.cancel.store(true, Ordering::Release);
        assert_eq!(input.read(&mut [0_u8; 1]).unwrap(), 0);
    }

    #[test]
    fn received_pings_refresh_status_while_work_is_blocked_without_advancing_sync() {
        let (_root, ctx, _store) = super::super::context::tests::test_context();
        let status = Arc::new(Mutex::new(ConnectionStatus::new(ctx.clone(), json!(123))));
        let writer_db = ctx.db().unwrap();
        writer_db.execute_batch("BEGIN IMMEDIATE").unwrap();
        let (reader, mut writer) = std::os::unix::net::UnixStream::pair().unwrap();
        let (replies, _) = mpsc::sync_channel(2);
        let (observations, received) = mpsc::channel();
        let observed = status.clone();
        let input = Incoming::start(reader, replies, None, ctx.stop.clone(), move |connected| {
            observed.lock().unwrap().observe(connected)?;
            let _ = observations.send(connected);
            Ok(())
        });
        // The main consumer is deliberately idle, as during a slow pull.
        send(&mut writer, json!({"kind":"ping"})).unwrap();
        assert!(received.recv_timeout(Duration::from_secs(2)).unwrap());
        let saved = ctx
            .read_json(&ctx.state.join("fleet-agent-status.json"), Value::Null)
            .unwrap();
        assert!(now() - saved["connected_at"].as_f64().unwrap() < 2.0);
        assert_eq!(saved["last_sync"], 123);
        // Even coalesced pings remain observations of the live supervisor.
        send(&mut writer, json!({"kind":"ping"})).unwrap();
        assert!(received.recv_timeout(Duration::from_secs(2)).unwrap());
        drop(writer);
        assert!(!received.recv_timeout(Duration::from_secs(2)).unwrap());
        drop(input);
        let saved = ctx
            .read_json(&ctx.state.join("fleet-agent-status.json"), Value::Null)
            .unwrap();
        assert_eq!(saved["connected_at"], 0.0);
        assert_eq!(saved["last_sync"], 123);
        writer_db.execute_batch("ROLLBACK").unwrap();
    }

    #[test]
    fn input_delivers_authority_replies_ahead_of_work_and_coalesces_pings() {
        let (reader, mut writer) = std::os::unix::net::UnixStream::pair().unwrap();
        let (replies, received) = mpsc::sync_channel(2);
        let mut input = Incoming::start(
            reader,
            replies,
            None,
            Arc::new(AtomicBool::new(false)),
            |_| Ok(()),
        );
        send(&mut writer, json!({"kind":"pull"})).unwrap();
        for _ in 0..100 {
            send(&mut writer, json!({"kind":"ping"})).unwrap();
        }
        send(
            &mut writer,
            json!({"kind":"authority_reply","id":"waiting"}),
        )
        .unwrap();
        assert_eq!(
            received.recv_timeout(Duration::from_secs(2)).unwrap()["id"],
            "waiting"
        );
        assert_eq!(input.next().unwrap().unwrap()["kind"], "pull");
        assert_eq!(input.next().unwrap().unwrap()["kind"], "ping");
        drop(writer);
        assert!(input.next().unwrap().is_none());
    }

    #[test]
    fn heartbeat_completion_accepts_next_ping_before_consumer_resumes() {
        let (reader, mut writer) = std::os::unix::net::UnixStream::pair().unwrap();
        let (replies, received) = mpsc::sync_channel(2);
        let mut input = Incoming::start(
            reader,
            replies,
            None,
            Arc::new(AtomicBool::new(false)),
            |_| Ok(()),
        );
        send(&mut writer, json!({"kind":"ping"})).unwrap();
        assert_eq!(input.next().unwrap().unwrap()["kind"], "ping");
        input.finish_ping();
        // The main consumer has sent its heartbeat but has not called next yet.
        // An authority reply proves the reader handled the follow-up ping first.
        send(&mut writer, json!({"kind":"ping"})).unwrap();
        send(
            &mut writer,
            json!({"kind":"authority_reply","id":"barrier"}),
        )
        .unwrap();
        assert_eq!(
            received.recv_timeout(Duration::from_secs(2)).unwrap()["id"],
            "barrier"
        );
        drop(writer);
        assert_eq!(input.next().unwrap().unwrap()["kind"], "ping");
        assert!(input.next().unwrap().is_none());
    }

    #[test]
    fn input_shutdown_interrupts_partial_frames_and_full_queues() {
        for bytes in [
            b"{\"kind\":".to_vec(),
            b"{\"version\":1,\"kind\":\"configure\"}\n".repeat(8),
        ] {
            let (reader, mut writer) = std::os::unix::net::UnixStream::pair().unwrap();
            let (replies, _) = mpsc::sync_channel(2);
            let input = Incoming::start(
                reader,
                replies,
                None,
                Arc::new(AtomicBool::new(false)),
                |_| Ok(()),
            );
            writer.write_all(&bytes).unwrap();
            let started = std::time::Instant::now();
            drop(input);
            assert!(started.elapsed() < Duration::from_secs(1));
        }
    }

    #[test]
    fn input_rejects_incompatible_replies_before_routing_them() {
        let (reader, mut writer) = std::os::unix::net::UnixStream::pair().unwrap();
        let (replies, received) = mpsc::sync_channel(2);
        let mut input = Incoming::start(
            reader,
            replies,
            None,
            Arc::new(AtomicBool::new(false)),
            |_| Ok(()),
        );
        writeln!(
            writer,
            "{}",
            json!({"version":2,"kind":"authority_reply","id":"invalid"})
        )
        .unwrap();
        assert!(
            input
                .next()
                .unwrap_err()
                .to_string()
                .contains("protocol version")
        );
        assert!(received.try_recv().is_err());
    }

    #[test]
    fn github_replies_arrive_while_the_main_consumer_is_blocked_on_a_pull() {
        use hey_gh::shared_read::{MAX_REQUEST_BYTES, MAX_RESPONSE_BYTES, Response, wire};
        let root =
            std::path::PathBuf::from(format!("/tmp/hgr-input-{}-{}", std::process::id(), now()));
        let (frames, received) = mpsc::channel();
        let relay = super::super::github_relay::Relay::start_at(
            root.join("socket"),
            Arc::new(Mutex::new(Recording {
                bytes: vec![],
                frames,
            })),
        )
        .unwrap();
        let github = relay.replies();
        github.configure(&json!({"capabilities":{"github_reads_v1":true}}));
        let (reader, mut writer) = std::os::unix::net::UnixStream::pair().unwrap();
        let (replies, _) = mpsc::sync_channel(2);
        let mut input = Incoming::start(
            reader,
            replies,
            Some(github),
            Arc::new(AtomicBool::new(false)),
            |_| Ok(()),
        );
        send(&mut writer, json!({"kind":"pull"})).unwrap();
        let runtime = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap();
        let mut socket=runtime.block_on(async {
            let mut socket=tokio::net::UnixStream::connect(root.join("socket")).await.unwrap();
            wire::write(&mut socket,&json!({"kind":"probe","identity":{"hostname":"github.com","user_id":42,"instance":"a".repeat(32)}}),MAX_REQUEST_BYTES).await.unwrap();
            socket
        });
        let sent = received.recv_timeout(Duration::from_secs(3)).unwrap();
        send(
            &mut writer,
            json!({"kind":"github_reply","id":sent["id"],"response":{"kind":"unavailable"}}),
        )
        .unwrap();
        let result = runtime.block_on(async {
            tokio::time::timeout(
                Duration::from_secs(1),
                wire::read::<Response>(&mut socket, MAX_RESPONSE_BYTES),
            )
            .await
        });
        assert!(
            matches!(result, Ok(Ok(Response::Unavailable))),
            "GitHub reply waited for a database handler: {result:?}"
        );
        assert_eq!(input.next().unwrap().unwrap()["kind"], "pull");
        drop(writer);
        drop(input);
        drop(relay);
        std::fs::remove_dir_all(root).unwrap();
    }

    struct Recording {
        bytes: Vec<u8>,
        frames: mpsc::Sender<Value>,
    }
    impl Write for Recording {
        fn write(&mut self, bytes: &[u8]) -> std::io::Result<usize> {
            self.bytes.extend_from_slice(bytes);
            Ok(bytes.len())
        }
        fn flush(&mut self) -> std::io::Result<()> {
            let frame = serde_json::from_slice(&self.bytes).unwrap();
            self.bytes.clear();
            self.frames.send(frame).unwrap();
            Ok(())
        }
    }

    #[test]
    fn slow_pull_reports_liveness_without_acknowledging_a_cursor_and_stops_on_drop() {
        let (frames, received) = mpsc::channel();
        let output = Arc::new(Mutex::new(Recording {
            bytes: Vec::new(),
            frames,
        }));
        let progress = OperationProgress::start(output.clone(), "pull");
        let frame = received.recv_timeout(Duration::from_secs(10)).unwrap();
        assert_eq!(frame, json!({"version":1,"kind":"ack","progress":"pull"}));
        assert!(frame.get("cursor").is_none());
        let stopped = std::time::Instant::now();
        drop(progress);
        assert!(stopped.elapsed() < Duration::from_secs(1));
        drop(output);
        assert!(matches!(
            received.try_recv(),
            Err(mpsc::TryRecvError::Disconnected)
        ));
    }
}
