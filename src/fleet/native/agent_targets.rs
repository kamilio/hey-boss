//! Configured chat destinations. Paths come from owning-machine checkout receipts.
use super::{Result, authority, configuration, context::Context, projects, replica};
use serde_json::{Value, json};
use std::path::Path;

pub(super) fn snapshot(ctx: &Context, machines: &Value) -> Result<Value> {
    let companion = ctx.service_role()? == "agent";
    let config = if companion || !ctx.desired.exists() {
        json!({"document":{}})
    } else if configuration::is_yaml(&ctx.desired) {
        configuration::load(ctx)?
    } else {
        json!({"document":ctx.read_json(&ctx.desired, json!({}))?})
    };
    let mut result = json!({"ok":true,"targets":[],"errors":[]});
    if let Some(error) = config["error"].as_str() {
        result["errors"]
            .as_array_mut()
            .unwrap()
            .push(json!({"host":"local","node_id":ctx.node,"error":error}));
    }
    let local = if companion {
        ctx.read_json(&ctx.state.join("fleet-agent.json"), json!({}))?["projects"].clone()
    } else {
        config["document"]["machines"]["local"]["projects"].clone()
    };
    append(
        &mut result,
        "local",
        &json!({"node":ctx.node,"state":"connected","agent_sessions_v1":true}),
        &local,
        &projects::resolved(ctx)?,
        true,
    );
    if !companion {
        for (host, definition) in config["document"]["machines"]
            .as_object()
            .into_iter()
            .flatten()
        {
            if host == "local" {
                continue;
            }
            append(
                &mut result,
                host,
                &machines[host],
                &definition["projects"],
                &machines[host]["project_checkouts"],
                false,
            );
        }
    }
    // Prefer a live alias when configuration names the same owning checkout twice.
    result["targets"]
        .as_array_mut()
        .unwrap()
        .sort_by(|a, b| b["available"].as_bool().cmp(&a["available"].as_bool()));
    let mut seen = std::collections::HashSet::new();
    result["targets"]
        .as_array_mut()
        .unwrap()
        .retain(|target| seen.insert(target["id"].as_str().unwrap().to_owned()));
    result["targets"].as_array_mut().unwrap().sort_by(|a, b| {
        (a["host"].as_str(), a["title"].as_str(), a["cwd"].as_str()).cmp(&(
            b["host"].as_str(),
            b["title"].as_str(),
            b["cwd"].as_str(),
        ))
    });
    Ok(result)
}

fn append(
    result: &mut Value,
    host: &str,
    machine: &Value,
    definitions: &Value,
    receipts: &Value,
    local: bool,
) {
    let resolved = projects::project_status(definitions, receipts);
    for (repository, spec) in resolved.as_object().into_iter().flatten() {
        let node = machine["node"].as_str().filter(|node| !node.is_empty());
        let cwd = spec["resolved_path"].as_str().filter(|path| {
            Path::new(path).is_absolute()
                && receipts[repository]["path"] == *path
                && receipts[repository]["error"].is_null()
        });
        let error = if machine["state"] != "connected" {
            Some("Owning machine is disconnected. Reconnect it to use this checkout.")
        } else if machine["agent_sessions_v1"] != true {
            Some("Owning machine needs agent_sessions_v1. Upgrade the fleet and reconnect.")
        } else if node.is_none() {
            Some("Owning machine has not reported its node identity.")
        } else if cwd.is_none() {
            Some(
                machine["configuration_error"]
                    .as_str()
                    .unwrap_or("Owning machine has not resolved this configured checkout."),
            )
        } else if local && !Path::new(cwd.unwrap()).is_dir() {
            Some("Configured checkout directory is no longer available on this machine.")
        } else {
            None
        };
        let (Some(node), Some(cwd)) = (node, cwd) else {
            result["errors"]
                .as_array_mut()
                .unwrap()
                .push(json!({"host":host,"node_id":node,"repository":repository,"error":error}));
            continue;
        };
        result["targets"].as_array_mut().unwrap().push(json!({
            "id":format!("checkout:{}",super::context::hash(&json!([node,cwd]))),
            "node_id":node,"host":host,"cwd":cwd,"repository":repository,
            "icon":spec["icon"],
            "title":repository.rsplit('/').next().unwrap_or(repository),
            "available":error.is_none(),"error":error
        }));
    }
}

pub(super) fn offline(ctx: &Context) -> Result<Value> {
    let mut machines = replica::state_get(&ctx.db()?, "machines", json!({}))?;
    for machine in machines
        .as_object_mut()
        .into_iter()
        .flatten()
        .map(|(_, v)| v)
    {
        machine["state"] = json!("disconnected");
    }
    let mut result = snapshot(ctx, &machines)?;
    if ctx.service_role()? == "agent" {
        // One bounded supervisor roundtrip, never one wait per destination.
        // Offline local checkouts remain usable without that roundtrip.
        let status = ctx.read_json(&ctx.state.join("fleet-agent-status.json"), json!({}))?;
        let fresh = status["connected_at"]
            .as_f64()
            .is_some_and(|at| (0.0..=15.0).contains(&(super::context::now() - at)));
        if fresh {
            match authority::call(
                &ctx.state,
                &ctx.path,
                json!({"kind":"agent_session","action":"targets"}),
            ) {
                Ok(remote) => return Ok(merge_local(remote, result, &ctx.node)),
                Err(error) => result["errors"]
                    .as_array_mut()
                    .unwrap()
                    .push(json!({"host":"supervisor","error":error.message})),
            }
        } else {
            result["errors"].as_array_mut().unwrap().push(json!({"host":"supervisor","error":"Fleet relay is disconnected; only this machine's configured checkouts are available."}));
        }
    }
    Ok(result)
}

fn merge_local(mut remote: Value, mut local: Value, node: &str) -> Value {
    let alias = remote["targets"]
        .as_array()
        .into_iter()
        .flatten()
        .chain(remote["errors"].as_array().into_iter().flatten())
        .find(|row| row["node_id"] == node)
        .and_then(|row| row["host"].as_str())
        .map(str::to_owned);
    for key in ["targets", "errors"] {
        if !remote[key].is_array() {
            remote[key] = json!([]);
        }
        let rows = remote[key].as_array_mut().unwrap();
        rows.retain(|row| row["node_id"] != node);
        for mut row in local[key].as_array_mut().unwrap().drain(..) {
            if let Some(alias) = &alias {
                row["host"] = json!(alias);
            }
            rows.push(row);
        }
    }
    remote
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn project_icons_target_metadata_keeps_remote_paths_and_receipts() {
        let (mut spec, receipt) = definitions("/remote/home/project");
        let machine = json!({"node":"remote-node","state":"connected","agent_sessions_v1":true});
        let mut result = json!({"targets":[],"errors":[]});
        append(&mut result, "remote", &machine, &spec, &receipt, false);
        let original = result["targets"][0].clone();
        assert!(original["icon"].is_null());
        spec["github.com/acme/project"]["icon"] = json!("~/PrivateIcons/brand.svg");
        append(&mut result, "remote", &machine, &spec, &receipt, false);
        assert_eq!(result["targets"][1]["id"], original["id"]);
        assert_eq!(result["targets"][1]["available"], true);
        assert_eq!(result["targets"][1]["icon"], "~/PrivateIcons/brand.svg");
        assert_eq!(result["targets"][1]["cwd"], "/remote/home/project");
        assert!(result["errors"].as_array().unwrap().is_empty());
    }

    #[test]
    fn agent_targets_inventory_is_local_and_cached_without_workers_or_new_config() {
        let root = tempfile::Builder::new()
            .prefix(".hb-targets-")
            .tempdir_in(std::env::current_dir().unwrap())
            .unwrap();
        let ctx = Context {
            home: root.path().to_owned(),
            state: root.path().to_owned(),
            desired: root.path().join("fleet.yaml"),
            binary: std::env::current_exe().unwrap(),
            path: root.path().join("issues.db"),
            node: "local-node".into(),
            stop: std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false)),
        };
        drop(crate::issues::Store::open(&ctx.path).unwrap());
        replica::ensure_metadata(&ctx.db().unwrap()).unwrap();
        assert!(
            snapshot(&ctx, &json!({})).unwrap()["targets"]
                .as_array()
                .unwrap()
                .is_empty()
        );
        assert!(!ctx.desired.exists());
        let (spec, local) = definitions(root.path().to_str().unwrap());
        let (_, remote) = definitions("/other-machine/project");
        std::fs::write(&ctx.desired,serde_yaml_ng::to_string(&json!({"machines":{"local":{"projects":spec},"remote":{"projects":spec},"unseen":{"projects":spec}}})).unwrap()).unwrap();
        ctx.atomic_json(&ctx.state.join("project-checkouts.json"), &local)
            .unwrap();
        let machines = json!({"remote":{"node":"remote-node","state":"connected","agent_sessions_v1":true,"project_checkouts":remote}});
        replica::state_set(&ctx.db().unwrap(), "machines", &machines).unwrap();
        let current = snapshot(&ctx, &machines).unwrap();
        assert_eq!(current["targets"].as_array().unwrap().len(), 2);
        assert_eq!(current["errors"].as_array().unwrap().len(), 1);
        assert!(
            current["targets"]
                .as_array()
                .unwrap()
                .iter()
                .all(|row| row["available"] == true)
        );
        let cached = offline(&ctx).unwrap();
        assert_eq!(cached["targets"][0]["available"], true);
        assert_eq!(cached["targets"][1]["available"], false);
        assert_eq!(cached["targets"][1]["cwd"], "/other-machine/project");
        assert_eq!(
            ctx.db()
                .unwrap()
                .query_row("SELECT count(*) FROM issue_workers", [], |row| row
                    .get::<_, i64>(0))
                .unwrap(),
            0
        );
    }

    fn definitions(path: &str) -> (Value, Value) {
        let spec = json!({"git":"git@github.com:acme/project.git","path":"~/Workspace/project"});
        let key =
            super::super::context::hash(&json!({"id":"github.com/acme/project","checkout":spec}));
        (
            json!({"github.com/acme/project":spec}),
            json!({"github.com/acme/project":{"key":key,"path":path}}),
        )
    }

    #[test]
    fn agent_targets_use_owner_paths_and_distinguish_machine_and_checkout() {
        let (spec, receipt) = definitions("/remote/home/project");
        let mut result = json!({"targets":[],"errors":[]});
        for (host, node) in [("first-alias", "node-a"), ("second-alias", "node-b")] {
            append(
                &mut result,
                host,
                &json!({"node":node,"state":"connected","agent_sessions_v1":true}),
                &spec,
                &receipt,
                false,
            );
        }
        assert_eq!(result["targets"].as_array().unwrap().len(), 2);
        assert_ne!(result["targets"][0]["id"], result["targets"][1]["id"]);
        assert_eq!(result["targets"][0]["cwd"], "/remote/home/project");
        let prior = result["targets"][0]["id"].clone();
        append(
            &mut result,
            "renamed-alias",
            &json!({"node":"node-a","state":"connected","agent_sessions_v1":true}),
            &spec,
            &receipt,
            false,
        );
        assert_eq!(result["targets"][2]["id"], prior);
        let (_, other) = definitions("/remote/other/project");
        append(
            &mut result,
            "first-alias",
            &json!({"node":"node-a","state":"connected","agent_sessions_v1":true}),
            &spec,
            &other,
            false,
        );
        assert_ne!(result["targets"][3]["id"], prior);
    }

    #[test]
    fn agent_targets_never_expand_remote_paths_or_hide_unavailability() {
        let (spec, receipt) = definitions("/remote/home/project");
        let mut result = json!({"targets":[],"errors":[]});
        append(
            &mut result,
            "offline",
            &json!({"node":"node-a","state":"disconnected","agent_sessions_v1":true}),
            &spec,
            &receipt,
            false,
        );
        append(
            &mut result,
            "old",
            &json!({"node":"node-b","state":"connected"}),
            &spec,
            &receipt,
            false,
        );
        assert_eq!(result["targets"][0]["available"], false);
        assert!(
            result["targets"][1]["error"]
                .as_str()
                .unwrap()
                .contains("agent_sessions_v1")
        );
        append(
            &mut result,
            "unresolved",
            &json!({"node":"node-c","state":"connected","agent_sessions_v1":true}),
            &spec,
            &json!({}),
            false,
        );
        let mut changed = spec.clone();
        changed["github.com/acme/project"]["path"] = json!("~/different");
        append(
            &mut result,
            "stale",
            &json!({"node":"node-d","state":"connected","agent_sessions_v1":true}),
            &changed,
            &receipt,
            false,
        );
        append(&mut result, "unknown", &json!({}), &spec, &receipt, false);
        assert_eq!(result["targets"].as_array().unwrap().len(), 2);
        assert_eq!(result["errors"].as_array().unwrap().len(), 3);
    }

    #[test]
    fn agent_targets_owner_local_evidence_wins_over_cached_supervisor_metadata() {
        let remote = json!({"ok":true,"targets":[{"id":"old","node_id":"me","host":"configured-alias","available":false},{"id":"other","node_id":"other-node","host":"other","available":true}],"errors":[{"node_id":"me","host":"configured-alias","error":"unresolved"},{"node_id":"other-node","error":"old binary"}]});
        let local = json!({"ok":true,"targets":[{"id":"current","node_id":"me","host":"local","available":true}],"errors":[]});
        let merged = merge_local(remote, local, "me");
        assert_eq!(merged["targets"].as_array().unwrap().len(), 2);
        assert_eq!(
            merged["targets"][1],
            json!({"id":"current","node_id":"me","host":"configured-alias","available":true})
        );
        assert_eq!(merged["errors"].as_array().unwrap().len(), 1);
        assert_eq!(merged["errors"][0]["node_id"], "other-node");
    }
}
