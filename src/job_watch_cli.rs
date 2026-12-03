use super::*;
use hey_boss::jobs::watch::{PROMPT, QUIET, Session};
use notify::{RecursiveMode, Watcher};
use std::{
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
        mpsc,
    },
    time::{Duration, Instant},
};

fn call(options: &Options, operation: Operation, key: Option<&str>) -> Result<Value> {
    operation.validate()?;
    let cwd = std::env::current_dir()?.canonicalize()?;
    let machine = issues::identity::machine()?;
    crate::cli_request::execute(
        &issues::Request {
            version: 1,
            project: issues::identity::project(&cwd, &machine)?,
            project_override: options
                .project
                .clone()
                .or_else(|| std::env::var("HEY_BOSS_ISSUE_PROJECT").ok()),
            actor: operation
                .writes()
                .then(|| issues::identity::resolve(options.agent.as_deref(), &machine, &cwd))
                .transpose()?,
            request_id: key.map(str::to_owned),
            operation: issues::Operation::Job { operation },
        },
        None,
        false,
    )
}

pub(super) fn run(options: &Options, name: &str, instructions: Option<&Path>) -> Result<()> {
    if options.request_id.is_some() {
        return Err(Error::invalid("Watch manages its own batch retry keys"));
    }
    let cwd = std::env::current_dir()?.canonicalize()?;
    let machine = issues::identity::machine()?;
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
    let definition = match call(options, Operation::View { id: name.into() }, None) {
        Ok(v) => {
            if instructions.is_some() {
                return Err(Error::invalid(
                    "This job already exists; change its prompt with job edit or the Jobs editor",
                ));
            }
            v
        }
        Err(e) if e.code == "not_found" => {
            let definition: Definition = serde_json::from_value(json!({
                "on_demand":true,"name":name,"timezone":"UTC","harness":"codex"
            }))?;
            call(
                options,
                Operation::Create {
                    id: name.into(),
                    definition,
                    markdown: instructions
                        .map(markdown)
                        .transpose()?
                        .unwrap_or_else(|| PROMPT.into()),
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
    if let Some(pending) = session.pending.clone() {
        if let Some(run) = &pending.run {
            let v = call(
                options,
                Operation::Run {
                    id: name.into(),
                    run_id: run.clone(),
                },
                None,
            )?;
            if matches!(v["run"]["state"].as_str(), Some("failed" | "cancelled")) {
                if hey_boss::jobs::watch::git(&session.root, &["rev-parse", "HEAD"])?
                    != pending.batch.head
                {
                    let branch = format!("refs/heads/{}", pending.batch.branch_name());
                    if hey_boss::jobs::watch::git(
                        &session.root,
                        &["rev-parse", "--verify", &branch],
                    )
                    .is_ok()
                    {
                        return Err(Error::conflict(
                            "Checkout HEAD changed since the failed batch. Finish or reconcile its publication before retrying.",
                        ));
                    }
                    let batch = session.capture(&machine)?;
                    if session.dirty(&batch)? {
                        session.begin(name, batch)?;
                    } else {
                        std::fs::remove_file(session.state.join("pending.json"))?;
                        session.pending = None;
                        hey_boss::jobs::watch::git(
                            &session.root,
                            &[
                                "update-ref",
                                "-d",
                                &format!("refs/hey-boss/watch/{}", pending.batch.tree),
                            ],
                        )?;
                    }
                    eprintln!(
                        "Capturing the current directory against its updated base; the previous attempt stopped before creating a publishing branch."
                    );
                } else {
                    session.begin(name, pending.batch)?;
                    eprintln!("Retrying the saved batch using its existing publishing branch.");
                }
            }
        }
    }
    let stop = Arc::new(AtomicBool::new(false));
    let stopped = stop.clone();
    ctrlc::set_handler(move || stopped.store(true, Ordering::Relaxed))
        .map_err(|e| Error::invalid(e.to_string()))?;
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
        "Watching {name} in {} · publishes after 3 quiet minutes · Ctrl-C stops watching",
        cwd.display()
    );
    let mut quiet_since = Instant::now();
    let mut check = Instant::now() - Duration::from_secs(60);
    let mut observed = session.capture(&machine)?.tree;
    let mut status = String::new();
    let mut events_since_scan = false;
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
        if let Some(mut pending) = session.pending.clone() {
            if pending.run.is_none() {
                let v = call(
                    options,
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
                    options,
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
                        let merged = v["result"]["commit"].as_str().ok_or_else(|| {
                            Error::invalid("Published run has no verified commit")
                        })?;
                        session.reconcile(merged)?;
                        observed = session.capture(&machine)?.tree;
                        quiet_since = Instant::now();
                        eprintln!("Published. Watching for the next batch.");
                    }
                    "pending" | "running" => {}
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
        if check.elapsed() >= Duration::from_secs(60) || quiet_since.elapsed() >= QUIET {
            check = Instant::now();
            let batch = session.capture(&machine)?;
            if batch.tree != observed {
                observed = batch.tree.clone();
                // Rescans recover missed events without publishing immediately.
                if !events_since_scan {
                    quiet_since = Instant::now();
                }
            }
            events_since_scan = false;
            if quiet_since.elapsed() >= QUIET && session.dirty(&batch)? {
                let verify = session.capture(&machine)?;
                if verify != batch {
                    quiet_since = Instant::now();
                    continue;
                }
                let saved = call(options, Operation::View { id: name.into() }, None)?;
                if saved["job"]["enabled"] != true || !saved["job"]["deleted_at"].is_null() {
                    return Err(Error::conflict(
                        "Job was paused or deleted; watching stopped",
                    ));
                }
                session.begin(name, batch)?;
            } else if quiet_since.elapsed() >= QUIET {
                quiet_since = Instant::now();
            }
        }
    }
    eprintln!("Stopped watching. Any submitted batch can finish; job history retains its status.");
    Ok(())
}
