//! Native fleet implementation. Protocol-v1 and durable filenames stay stable.
mod agent_targets;
mod browser;
mod archive;
mod authority;
mod companion;
mod configuration;
mod context;
mod control;
mod conversation;
mod directory_jobs;
mod distributed;
mod workers;
pub(crate) use distributed::restore_history_row;
mod github_reads;
mod github_relay;
mod global_utilities;
mod handshake;
mod jobs;
pub(crate) use jobs::WorkerJobs;
mod model_recovery;
mod peer_sync;
mod pr_monitor;
mod project_icons;
mod projects;
mod pull;
mod replica;
mod service;
mod supervisor;
mod takeover;
mod watch_delta;
#[cfg(test)]
mod watcher_tests;
mod worker_history;
mod worker_rollout;

pub(super) fn rollout_workers(build: &str, apply: bool) -> std::io::Result<Value> {
    worker_rollout::run(build, apply).map_err(std::io::Error::other)
}

type Result<T> = std::result::Result<T, Box<dyn std::error::Error + Send + Sync>>;
pub(super) use authority::call as authority_call;
pub(super) use authority::metadata;
pub(super) use authority::numbers;
pub(super) use authority::resource;
use context::Context;
pub(super) use context::read_control_body;
pub(super) fn record_local_worker(
    id: &str,
    config: Option<&crate::issues::worker::Settings>,
    intent: &str,
) -> std::io::Result<bool> {
    configuration::record_local(id, config, intent).map_err(std::io::Error::other)
}
pub(super) fn request(value: Value) -> crate::issues::Result<Value> {
    let ctx = Context::new()
        .map_err(|e| crate::issues::Error::new("fleet_unavailable", e.to_string()))?;
    local_request(&ctx, value).map_err(|e| {
        e.downcast_ref::<crate::issues::Error>()
            .cloned()
            .unwrap_or_else(|| crate::issues::Error::new("fleet_unavailable", e.to_string()))
    })
}
pub(super) fn signal_request(mut value: Value) -> crate::issues::Result<Value> {
    use super::signal::not_sent;
    let ctx = Context::new().map_err(not_sent)?;
    let db = ctx.db().map_err(not_sent)?;
    if db
        .query_row("SELECT role='peer' FROM fleet_meta WHERE id=1", [], |r| {
            r.get::<_, bool>(0)
        })
        .map_err(not_sent)?
        && ctx.service_role().map_err(not_sent)? == "agent"
    {
        return distributed::local_request(&ctx, &value)
            .map_err(|e| crate::issues::Error::new("fleet_error", e.to_string()));
    }
    let companion: bool = db
        .query_row("SELECT role='agent' FROM fleet_meta WHERE id=1", [], |r| {
            r.get(0)
        })
        .map_err(not_sent)?;
    if companion {
        value["kind"] = json!("worker_signal");
        authority::call(&ctx.state, &ctx.path, value).map_err(|error| {
            if error
                .details
                .as_ref()
                .is_some_and(|details| details["sent"] == false)
            {
                not_sent(error)
            } else if error.code == "fleet_unavailable" {
                super::signal::unknown(error)
            } else {
                error
            }
        })
    } else {
        let stream = UnixStream::connect(ctx.state.join("fleet.sock")).map_err(not_sent)?;
        super::signal::exchange(stream, &value)
    }
}
pub(super) fn saved_workers(config_only: bool) -> std::io::Result<Value> {
    self::workers::snapshot(config_only).map_err(std::io::Error::other)
}
pub(super) fn add_worker(
    settings: &crate::issues::worker::Settings,
    id: Option<&str>,
) -> std::io::Result<Value> {
    self::workers::add(settings, id).map_err(std::io::Error::other)
}
pub(super) fn set_worker_intent(id: &str, intent: &str) -> std::io::Result<Value> {
    self::workers::set_intent(id, intent).map_err(std::io::Error::other)
}
use serde_json::{Value, json};
use std::{io::Write, os::unix::net::UnixStream, time::Duration};

pub(super) fn run(action: &super::Action) -> std::io::Result<()> {
    run_inner(action).map_err(std::io::Error::other)
}
fn save_upgrade_source(ctx: &Context, source: &std::path::Path) -> Result<()> {
    let source = source.canonicalize()?;
    if !source.join("Cargo.toml").is_file() {
        return Err(replica::invalid("Source must be a hey-boss checkout"));
    }
    let path = ctx.state.join("upgrade-source");
    ctx.protect_file(&path)?;
    std::fs::write(path, format!("{}\n", source.display()))?;
    Ok(())
}
fn run_inner(action: &super::Action) -> Result<()> {
    if let super::Action::Signal {
        host,
        worker,
        signal,
        request_id,
    } = action
    {
        println!(
            "{}",
            super::queue_signal(host, worker, signal, request_id.as_deref())?
        );
        return Ok(());
    }
    let startup = matches!(
        action,
        super::Action::Companion { stdio: true, .. }
            | super::Action::Companion { install: true, .. }
    )
    .then(|| {
        handshake::Progress::start(std::sync::Arc::new(
            std::sync::Mutex::new(std::io::stdout()),
        ))
    });
    let _database_owner = if matches!(
        action,
        super::Action::Supervisor
            | super::Action::Companion {
                stdio: false,
                install: false
            }
    ) {
        Some(crate::database::Owner::host(
            &crate::issues::database_path()?,
        )?)
    } else {
        None
    };
    let ctx = Context::new()?;
    if matches!(
        action,
        super::Action::Supervisor | super::Action::Companion { install: false, .. }
    ) {
        let stop = ctx.stop.clone();
        ctrlc::set_handler(move || stop.store(true, std::sync::atomic::Ordering::Release))?;
    }
    match action {
        super::Action::Sync {
            controller,
            continuous,
        } => distributed::serve(ctx, controller, *continuous),
        super::Action::SyncStatus => {
            println!(
                "{}",
                serde_json::to_string_pretty(&distributed::status(&ctx)?)?
            );
            Ok(())
        }
        super::Action::SyncEnroll { node, slot } => distributed::enroll(&ctx, node, *slot),
        super::Action::SyncActivate => distributed::activate(&ctx),
        super::Action::SyncReconcile { apply } => {
            println!("{}", distributed::reconcile::run(&ctx, *apply)?);
            Ok(())
        }
        super::Action::Setup { source } => {
            if let Some(source) = source {
                save_upgrade_source(&ctx, source)?;
            }
            service::install(&ctx, "controller")?;
            println!(
                "Automatic fleet supervisor started. Workers view: http://hey-boss.test/workers"
            );
            Ok(())
        }
        super::Action::Supervisor => supervisor::run(ctx),
        super::Action::Companion { stdio, install } => {
            if *install {
                startup.as_ref().unwrap().phase("service");
                service::ensure_companion(&ctx)
            } else if *stdio {
                companion::stdio(ctx, startup.unwrap())
            } else {
                companion::daemon(ctx)
            }
        }
        super::Action::Status {
            json,
            records,
            limit,
            offset,
        } => {
            let view = records.as_deref().unwrap_or("summary");
            let result = local_request(
                &ctx,
                json!({"kind":"status","view":view,"limit":limit,"offset":offset}),
            )?;
            if result["view"] != view {
                return Err(replica::invalid(
                    "Supervisor does not support bounded fleet status. Run hey-boss upgrade on the supervisor.",
                ));
            }
            if *json || records.is_some() {
                println!("{}", serde_json::to_string_pretty(&result)?);
            } else {
                print!("{}", super::status_text(&result));
            }
            Ok(())
        }
        super::Action::Capabilities => {
            println!(
                "{}",
                serde_json::to_string_pretty(&local_request(
                    &ctx,
                    json!({"kind":"capabilities"})
                )?)?
            );
            Ok(())
        }
        #[allow(unreachable_patterns)]
        _ => unreachable!("Internal fleet command is handled before native dispatch"),
    }
}

fn local_request(ctx: &Context, mut value: Value) -> Result<Value> {
    if value["kind"] == "browser" { return browser::local(ctx, &value); }
    if value["kind"] == "agent_session" && value["action"] == "targets" {
        return agent_targets::offline(ctx);
    }
    if value["kind"] == "agent_session" {
        return distributed::local_request(ctx, &value);
    }
    if ctx
        .db()?
        .query_row("SELECT role='peer' FROM fleet_meta WHERE id=1", [], |r| {
            r.get::<_, bool>(0)
        })?
        && ctx.service_role()? == "agent"
    {
        return distributed::local_request(ctx, &value);
    }
    let companion: bool =
        ctx.db()?
            .query_row("SELECT role='agent' FROM fleet_meta WHERE id=1", [], |r| {
                r.get(0)
            })?;
    if companion {
        if value["kind"] == "signal" {
            value["kind"] = json!("worker_signal");
        }
        return Ok(authority::call(&ctx.state, &ctx.path, value)?);
    }
    if value["kind"] == "capabilities" {
        return Ok(authority::capability_report(
            "local",
            authority::capabilities(),
            json!(Context::running_build()),
        ));
    }
    let mut connection = UnixStream::connect(ctx.state.join("fleet.sock")).map_err(|e| {
        crate::issues::Error::new(
            "fleet_unavailable",
            format!(
                "Fleet supervisor is unavailable: {e}. Run hey-boss fleet setup on this supervisor."
            ),
        )
    })?;
    connection.set_read_timeout(Some(Duration::from_secs(15)))?;
    connection.set_write_timeout(Some(Duration::from_secs(15)))?;
    connection.write_all(value.to_string().as_bytes())?;
    connection.write_all(b"\n")?;
    connection.shutdown(std::net::Shutdown::Write)?;
    let bytes = read_control_body(&mut connection)?
        .ok_or_else(|| replica::invalid("Supervisor response exceeds limit"))?;
    let result: Value = serde_json::from_slice(&bytes)?;
    if result["ok"] == false {
        return Err(crate::issues::Error::new(
            "fleet_error",
            result["error"].as_str().unwrap_or("Fleet request failed"),
        )
        .into());
    }
    if result["ok"] != true {
        return Err(crate::issues::Error::new(
            "fleet_unavailable",
            "Fleet supervisor returned an incomplete response",
        )
        .into());
    }
    Ok(result)
}

// The owner-private database transport also supports replica operations. This
// lets rolling-upgrade regression fixtures exercise the native implementation.
pub(super) fn replica_request(db: &crate::database::Connection, request: &Value) -> Result<Value> {
    let node = request["node"].as_str().unwrap_or("");
    match request["replica"].as_str() {
        Some("capture") => {
            replica::install_capture(
                db,
                request["role"]
                    .as_str()
                    .ok_or_else(|| replica::invalid("Missing fleet role"))?,
                node,
            )?;
            Ok(Value::Null)
        }
        Some("snapshot") => replica::snapshot(db, node),
        Some("incremental") => replica::incremental(
            db,
            node,
            request["cursor"]
                .as_i64()
                .ok_or_else(|| replica::invalid("Invalid replica cursor"))?,
        ),
        Some("allocate") => {
            replica::allocate(
                db,
                node,
                request["workers"]
                    .as_array()
                    .ok_or_else(|| replica::invalid("Missing workers"))?,
            )?;
            Ok(Value::Null)
        }
        Some("accept") => Ok(json!(replica::accept_changes(
            db,
            node,
            request["changes"]
                .as_array()
                .ok_or_else(|| replica::invalid("Missing replica changes"))?
        )?)),
        Some("pull") => {
            replica::apply_pull(
                db,
                node,
                &request["payload"],
                request["receipts"]
                    .as_array()
                    .ok_or_else(|| replica::invalid("Missing receipts"))?,
            )?;
            Ok(Value::Null)
        }
        _ => Err(replica::invalid("Unknown replica operation")),
    }
}

#[cfg(test)]
mod tests {
    use super::context::tests::{assert_sqlite_locked, test_context};
    use super::*;
    use std::fs;

    #[test]
    fn setup_source_marker_aliases_cannot_truncate_sqlite_files() {
        let (root, ctx, store) = test_context();
        let source = root.join("source 🌍");
        fs::create_dir(&source).unwrap();
        fs::write(source.join("Cargo.toml"), "[package]\nname='test'\n").unwrap();
        let marker = ctx.state.join("upgrade-source");
        for suffix in ["", "-wal", "-shm"] {
            for symbolic in [false, true] {
                let target = root.join(format!("issues.db{suffix}"));
                if symbolic {
                    std::os::unix::fs::symlink(&target, &marker).unwrap();
                } else {
                    fs::hard_link(&target, &marker).unwrap();
                }
                let before = fs::metadata(&target).unwrap().len();
                let result = save_upgrade_source(&ctx, &source);
                assert_eq!(
                    fs::metadata(&target).unwrap().len(),
                    before,
                    "Source marker truncated SQLite file {suffix}"
                );
                assert!(result.unwrap_err().to_string().contains("must not alias"));
                assert_sqlite_locked(&ctx.path);
                fs::remove_file(&marker).unwrap();
            }
        }
        save_upgrade_source(&ctx, &source).unwrap();
        assert_eq!(
            fs::read_to_string(marker).unwrap(),
            format!("{}\n", source.canonicalize().unwrap().display())
        );
        assert_sqlite_locked(&ctx.path);
        drop(store);
        fs::remove_dir_all(root).unwrap();
    }
}
