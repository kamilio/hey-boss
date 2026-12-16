use super::*;
use hey_boss::agent_runtime::{AgentSession, Event, Launch, Provider, TurnStatus};
use hey_boss::jobs::watch::{PROMPT, Session};
use notify::{RecursiveMode, Watcher};
use std::{
    io::{self, BufRead, IsTerminal, Write},
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
        mpsc,
    },
    time::{Duration, Instant},
};

pub(super) fn debounce(value: &str) -> std::result::Result<Duration, String> {
    let (number, multiplier) = if let Some(n) = value.strip_suffix('s') {
        (n, 1)
    } else if let Some(n) = value.strip_suffix('m') {
        (n, 60)
    } else if let Some(n) = value.strip_suffix('h') {
        (n, 3600)
    } else {
        return Err("Use a positive duration such as 30s, 5m, or 1h".into());
    };
    number
        .parse::<u64>()
        .ok()
        .and_then(|n| n.checked_mul(multiplier))
        .filter(|n| *n > 0)
        .map(Duration::from_secs)
        .ok_or_else(|| "Use a positive duration such as 30s, 5m, or 1h".into())
}

fn read_prompt(mut input: impl BufRead, mut output: impl Write) -> Result<String> {
    writeln!(output, "Default prompt: {}", PROMPT.trim_end())?;
    write!(output, "Prompt (Enter to use default): ")?;
    output.flush()?;
    let mut text = String::new();
    if input.read_line(&mut text)? == 0 {
        return Err(Error::invalid("Cancelled; job was not created"));
    }
    Ok(if text.trim().is_empty() {
        PROMPT.into()
    } else {
        text.trim().into()
    })
}

fn resolve_rebase(root: &Path, stop: &AtomicBool) -> Result<()> {
    if stop.load(Ordering::Relaxed) {
        return Err(Error::conflict("Stopped before rebase recovery"));
    }
    let mut agent = AgentSession::launch(Launch {
        codex_execution: Default::default(),
        provider: Provider::Codex,
        model: None,
        binary: None,
        cwd: root.into(),
        resume: None,
        env: [("GIT_EDITOR".into(), "true".into())].into(),
        output_schema: None,
    })?;
    let result = (|| {
        agent.prompt(include_str!("jobs/watch_rebase.md"), None)?;
        loop {
            if stop.load(Ordering::Relaxed) {
                return Err(Error::conflict("Stopped rebase recovery"));
            }
            match agent.receive(Duration::from_millis(250))? {
                Some(Event::Session(session)) => eprintln!("Rebase agent · {}", session.id),
                Some(Event::Message { role, text }) if role == "assistant" => eprintln!("{text}"),
                Some(Event::TurnCompleted { status, output, .. }) => {
                    return if status == TurnStatus::Completed {
                        Ok(())
                    } else {
                        Err(Error::conflict(format!("Rebase agent stopped: {output}")))
                    };
                }
                Some(Event::Approval { .. } | Event::Input { .. }) => {
                    return Err(Error::conflict(
                        "Rebase agent needs input; inspect its session",
                    ));
                }
                _ => {}
            }
        }
    })();
    agent.stop()?;
    result
}

fn interrupted(run: &Value) -> bool {
    run["state"] == "failed"
        && run["reason"].as_str().is_some_and(|reason| {
            reason == "Watch agent interrupted by service shutdown"
                || reason.starts_with("Execution service restarted;")
                || reason.contains("Database service transport failed")
        })
}

pub(super) fn run(
    options: &Options,
    name: &str,
    quiet_override: Option<Duration>,
    auto_pull_override: bool,
    branch_override: Option<&str>,
    instructions: Option<&Path>,
) -> Result<()> {
    if options.request_id.is_some() {
        return Err(Error::invalid("Watch manages its own batch retry keys"));
    }
    let cwd = std::env::current_dir()?.canonicalize()?;
    let machine = issues::identity::machine()?;
    let actor = match issues::identity::resolve(options.agent.as_deref(), &machine, &cwd) {
        Err(e) if e.code == "identity_unavailable" && io::stdin().is_terminal() => {
            let user = std::env::var("USER").map_err(|_| e)?;
            issues::identity::resolve(Some(&format!("human:{user}")), &machine, &cwd)?
        }
        result => result?,
    };
    let stop = Arc::new(AtomicBool::new(false));
    let stopped = stop.clone();
    ctrlc::set_handler(move || stopped.store(true, Ordering::Relaxed))
        .map_err(|e| Error::invalid(e.to_string()))?;
    let call = |operation: Operation, key: Option<&str>| -> Result<Value> {
        operation.validate()?;
        let request = issues::Request {
            version: 1,
            project: issues::identity::project(&cwd, &machine)?,
            project_override: options
                .project
                .clone()
                .or_else(|| std::env::var("HEY_BOSS_ISSUE_PROJECT").ok()),
            actor: operation.writes().then(|| actor.clone()),
            request_id: key.map(str::to_owned),
            operation: issues::Operation::Job { operation },
        };
        loop {
            match crate::cli_request::execute(&request, None, false) {
                Err(e)
                    if (e.code == "fleet_unavailable"
                        || e.message.contains("Database service transport failed"))
                        && !stop.load(Ordering::Relaxed) =>
                {
                    eprintln!("Job service unavailable, retrying in five seconds: {e}");
                    std::thread::sleep(Duration::from_secs(5));
                }
                result => return result,
            }
        }
    };
    let mut session = Session::open(&cwd)?;
    if session
        .pending
        .as_ref()
        .is_some_and(|p| p.job != name || p.batch.scope != session.scope)
    {
        return Err(Error::conflict(
            "This checkout has an unfinished batch; resume its original named job and directory first",
        ));
    }
    let definition = match call(Operation::View { id: name.into() }, None) {
        Ok(v) => {
            if instructions.is_some() {
                return Err(Error::invalid(
                    "This job already exists; change its prompt with job edit or the Jobs editor",
                ));
            }
            v
        }
        Err(e) if e.code == "not_found" => {
            let markdown = if let Some(path) = instructions {
                markdown(path)?
            } else {
                if !io::stdin().is_terminal() {
                    return Err(Error::invalid(
                        "A new job needs a prompt: run interactively or pass --instructions FILE.md",
                    ));
                }
                read_prompt(io::stdin().lock(), io::stderr().lock())?
            };
            let definition: Definition = serde_json::from_value(json!({
                "on_demand":true,"name":name,"timezone":"UTC","harness":"codex"
            }))?;
            call(
                Operation::Create {
                    id: name.into(),
                    definition,
                    markdown,
                    enabled: true,
                },
                Some(&format!("watch-create-{name}")),
            )?
        }
        Err(e) => return Err(e),
    };
    if definition["job"]["snapshot"]["definition"]["on_demand"] != true
        || !definition["job"]["deleted_at"].is_null()
    {
        return Err(Error::invalid(
            "Use a saved on-demand job, or choose a new job name",
        ));
    }
    if definition["job"]["enabled"] != true {
        return Err(Error::invalid(
            "This job is paused; resume it before watching",
        ));
    }
    let mut quiet = quiet_override.unwrap_or_else(|| {
        Duration::from_secs(
            definition["job"]["snapshot"]["definition"]["debounce_seconds"]
                .as_u64()
                .unwrap_or(300),
        )
    });
    let mut auto_pull =
        auto_pull_override || definition["job"]["snapshot"]["definition"]["auto_pull"] == true;
    if let Some(pending) = session.pending.clone() {
        if let Some(run) = &pending.run {
            let v = call(
                Operation::Run {
                    id: name.into(),
                    run_id: run.clone(),
                },
                None,
            )?;
            if interrupted(&v["run"])
                || v["run"]["state"] == "cancelled"
                    && v["run"]["reason"] == "Owned job execution stopped"
            {
                session.begin(name, session.capture(&machine)?)?;
                eprintln!("Resuming interrupted work with an agent on the current branch.");
            } else if matches!(v["run"]["state"].as_str(), Some("failed" | "cancelled")) {
                session.complete()?;
                eprintln!("Previous attempt stopped; watching the current edits.");
            }
        }
    }
    let branch = branch_override
        .or_else(|| definition["job"]["snapshot"]["definition"]["branch"].as_str())
        .unwrap_or("main");
    session.sync_branch(branch, auto_pull, |root| resolve_rebase(root, &stop))?;
    let (tx, rx) = mpsc::sync_channel(256);
    let overflow = Arc::new(AtomicBool::new(false));
    let lost = overflow.clone();
    let mut watcher = notify::recommended_watcher(move |event: notify::Result<notify::Event>| {
        if event.as_ref().is_ok_and(|e| e.kind.is_access()) {
            return;
        }
        if tx.try_send(event).is_err() {
            lost.store(true, Ordering::Relaxed);
        }
    })
    .map_err(|e| Error::invalid(e.to_string()))?;
    watcher
        .watch(&cwd, RecursiveMode::Recursive)
        .map_err(|e| Error::invalid(e.to_string()))?;
    eprintln!(
        "Watching {name} in {} · runs after {} quiet seconds · one batch at a time · Ctrl-C stops watching",
        cwd.display(),
        quiet.as_secs()
    );
    let requested = Arc::new(AtomicBool::new(false));
    if io::stdin().is_terminal() {
        eprintln!("Press Enter to run the current changes now.");
        let requested = requested.clone();
        std::thread::spawn(move || {
            for line in io::stdin().lock().lines() {
                let Ok(line) = line else { break };
                if line.trim().is_empty() {
                    requested.store(true, Ordering::Relaxed);
                }
            }
        });
    }
    let mut run_now = false;
    let mut quiet_since = Instant::now();
    let mut check = Instant::now() - Duration::from_secs(60);
    let mut observed = session.capture(&machine)?.tree;
    let mut status = String::new();
    let mut events_since_scan = false;
    let mut last_pull = Instant::now();
    if auto_pull {
        eprintln!(
            "Auto-pull enabled: rebase {branch} every five minutes between batches, preserving local edits."
        );
    }
    while !stop.load(Ordering::Relaxed) {
        let mut changed = overflow.swap(false, Ordering::Relaxed);
        match rx.recv_timeout(Duration::from_secs(1)) {
            Ok(Ok(event)) => changed |= event.paths.is_empty() || session.relevant(&event.paths),
            Ok(Err(e)) => return Err(Error::invalid(format!("File watcher failed: {e}"))),
            Err(mpsc::RecvTimeoutError::Disconnected) => {
                return Err(Error::invalid("File watcher disconnected"));
            }
            Err(mpsc::RecvTimeoutError::Timeout) => {}
        }
        for event in rx.try_iter() {
            let event = event.map_err(|e| Error::invalid(e.to_string()))?;
            changed |= event.paths.is_empty() || session.relevant(&event.paths);
        }
        if changed {
            quiet_since = Instant::now();
            events_since_scan = true;
        }
        if requested.swap(false, Ordering::Relaxed) {
            run_now = true;
            if session.pending.is_some() {
                eprintln!("An agent is already running; remaining changes will run next.");
            }
        }
        if let Some(mut pending) = session.pending.clone() {
            if pending.run.is_none() {
                let v = call(
                    Operation::WatchRun {
                        id: name.into(),
                        batch: pending.batch.clone(),
                    },
                    Some(&pending.key),
                )?;
                pending.run = Some(
                    v["run"]["id"]
                        .as_str()
                        .ok_or_else(|| Error::invalid("Missing watch run"))?
                        .into(),
                );
                session.save(pending.clone())?;
                check = Instant::now() - Duration::from_secs(60);
            }
            if check.elapsed() >= Duration::from_secs(5) {
                check = Instant::now();
                let v = call(
                    Operation::Run {
                        id: name.into(),
                        run_id: pending.run.clone().unwrap(),
                    },
                    None,
                )?;
                let state = v["run"]["state"].as_str().unwrap_or("unknown");
                let message = format!(
                    "{} · {}",
                    state,
                    v["run"]["reason"]
                        .as_str()
                        .unwrap_or(pending.run.as_deref().unwrap())
                );
                if message != status {
                    eprintln!("{message}");
                    status = message;
                }
                match state {
                    "succeeded" => {
                        session.complete()?;
                        observed = session.capture(&machine)?.tree;
                        quiet_since = Instant::now();
                        eprintln!("Finished. Watching for the next batch.");
                    }
                    "pending" | "running" => {}
                    _ if interrupted(&v["run"]) => {
                        eprintln!(
                            "Agent interrupted. Retrying on the current branch in 30 seconds."
                        );
                        for _ in 0..30 {
                            if stop.load(Ordering::Relaxed) {
                                return Ok(());
                            }
                            std::thread::sleep(Duration::from_secs(1));
                        }
                        session.begin(name, session.capture(&machine)?)?;
                    }
                    _ => {
                        return Err(Error::conflict(format!(
                            "Batch {} is {state}. Inspect job history and its session before retrying; captured changes and source files are retained.",
                            pending.run.unwrap()
                        )));
                    }
                }
            }
            continue;
        }
        if run_now
            || check.elapsed() >= Duration::from_secs(60)
            || quiet_since.elapsed() >= quiet
            || (auto_pull && last_pull.elapsed() >= Duration::from_secs(300))
        {
            check = Instant::now();
            let saved = call(Operation::View { id: name.into() }, None)?;
            if saved["job"]["enabled"] != true || !saved["job"]["deleted_at"].is_null() {
                return Err(Error::conflict(
                    "Job was paused or deleted; watching stopped",
                ));
            }
            quiet = quiet_override.unwrap_or_else(|| {
                Duration::from_secs(
                    saved["job"]["snapshot"]["definition"]["debounce_seconds"]
                        .as_u64()
                        .unwrap_or(300),
                )
            });
            auto_pull =
                auto_pull_override || saved["job"]["snapshot"]["definition"]["auto_pull"] == true;
            let branch = branch_override
                .or_else(|| saved["job"]["snapshot"]["definition"]["branch"].as_str())
                .unwrap_or("main");
            // A five-minute pull must not restart a five-minute debounce indefinitely.
            let pull = auto_pull
                && (hey_boss::jobs::watch::git(
                    &session.root,
                    &["symbolic-ref", "--short", "HEAD"],
                )? != branch
                    || (last_pull.elapsed() >= Duration::from_secs(300)
                        && !((run_now || quiet_since.elapsed() >= quiet)
                            && session.dirty(&session.capture(&machine)?)?)));
            if pull {
                last_pull = Instant::now();
            }
            if session.sync_branch(branch, pull, |root| resolve_rebase(root, &stop))? {
                observed = session.capture(&machine)?.tree;
                quiet_since = Instant::now();
            }
            let batch = session.capture(&machine)?;
            if batch.tree != observed {
                observed = batch.tree.clone();
                // Rescans recover missed events without running immediately.
                if !events_since_scan {
                    quiet_since = Instant::now();
                }
            }
            events_since_scan = false;
            if (run_now || quiet_since.elapsed() >= quiet) && session.dirty(&batch)? {
                let verify = session.capture(&machine)?;
                if verify != batch {
                    quiet_since = Instant::now();
                    continue;
                }
                session.begin(name, batch)?;
                run_now = false;
            } else if run_now || quiet_since.elapsed() >= quiet {
                if run_now {
                    eprintln!("No changes to run. Still watching.");
                }
                run_now = false;
                quiet_since = Instant::now();
            }
        }
    }
    eprintln!("Stopped watching. Any submitted batch can finish; job history retains its status.");
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_retry_confirmed_service_interruptions() {
        for reason in [
            "Watch agent interrupted by service shutdown",
            "Execution service restarted; interrupted attempt was stopped and will not be replayed",
            "Database service transport failed: Database service disconnected",
        ] {
            assert!(interrupted(
                &serde_json::json!({"state":"failed","reason":reason})
            ));
            assert!(!interrupted(
                &serde_json::json!({"state":"cancelled","reason":reason})
            ));
        }
        assert!(!interrupted(
            &serde_json::json!({"state":"failed","reason":"permission denied"})
        ));
    }

    #[test]
    fn debounce_accepts_units_and_rejects_zero_or_overflow() {
        for (text, seconds) in [("30s", 30), ("5m", 300), ("1h", 3600)] {
            assert_eq!(debounce(text).unwrap(), Duration::from_secs(seconds));
        }
        for text in ["0m", "-1s", "5", "1.5m", "18446744073709551615h"] {
            assert!(debounce(text).is_err(), "{text}");
        }
    }

    #[test]
    fn new_job_prompt_accepts_default_custom_text_and_cancellation() {
        let mut output = Vec::new();
        assert_eq!(read_prompt(&b"\n"[..], &mut output).unwrap(), PROMPT);
        assert!(
            String::from_utf8(output)
                .unwrap()
                .contains(PROMPT.trim_end())
        );
        let custom = include_str!("jobs/fixtures/revised.md")
            .lines()
            .next()
            .unwrap();
        assert_eq!(
            read_prompt(format!("{custom}\n").as_bytes(), Vec::new()).unwrap(),
            custom
        );
        assert!(read_prompt(&b""[..], Vec::new()).is_err());
    }
}
