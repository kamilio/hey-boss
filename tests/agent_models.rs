#[path = "support/worker_fixtures.rs"]
mod worker_fixtures;
use hey_boss::agent_runtime::{
    AgentSession, Event, Launch, ModelSelection, Provider, SessionRef, TurnStatus,
};
use serde_json::{Value, json};
use std::{collections::BTreeMap, path::PathBuf, time::Duration};

#[test]
fn explicit_local_catalog_needs_no_supervisor_and_preserves_failure_choices() {
    let root = tempfile::Builder::new()
        .prefix(".model-cli-")
        .tempdir_in(env!("CARGO_MANIFEST_DIR"))
        .unwrap();
    for host in [
        "local".to_owned(),
        hey_boss::issues::identity::machine().unwrap(),
    ] {
        let output = std::process::Command::new(env!("CARGO_BIN_EXE_hey-boss"))
            .args([
                "agent",
                "models",
                "--host",
                &host,
                "--cwd",
                root.path().to_str().unwrap(),
                "--provider",
                "codex",
                "--configured-model",
                "private-model",
            ])
            .env("HEY_BOSS_CODEX", worker_fixtures::binary("agent-runtime"))
            .env("HEY_BOSS_FIXTURE_PROVIDER", "codex")
            .env("HEY_BOSS_FIXTURE_DISCOVERY_FAILURE", "1")
            .env("HEY_BOSS_FLEET_STATE", root.path())
            .output()
            .unwrap();
        assert!(
            output.status.success(),
            "{}",
            String::from_utf8_lossy(&output.stderr)
        );
        let result: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
        assert_eq!(result["ok"], true);
        assert_eq!(result["pending"], false);
        assert_eq!(
            result["catalog"]["models"][0]["selection"]["id"],
            "private-model"
        );
        assert!(
            result["catalog"]["error"]
                .as_str()
                .unwrap()
                .contains("unavailable")
        );
        assert_eq!(std::fs::read_dir(root.path()).unwrap().count(), 0);
    }
    let output = std::process::Command::new(env!("CARGO_BIN_EXE_hey-boss"))
        .args([
            "agent",
            "models",
            "--provider",
            "codex",
            "--configured-model",
            "private-model",
        ])
        .env("HEY_BOSS_CODEX", worker_fixtures::binary("agent-runtime"))
        .env("HEY_BOSS_FIXTURE_PROVIDER", "codex")
        .env("HEY_BOSS_FIXTURE_DISCOVERY_FAILURE", "1")
        .current_dir(root.path())
        .output()
        .unwrap();
    assert!(!output.status.success());
    let catalog: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert!(catalog.get("ok").is_none());
    assert_eq!(catalog["models"][0]["selection"]["id"], "private-model");
}

#[test]
fn terminating_local_model_cli_reaps_its_owned_harness() {
    let root = tempfile::Builder::new()
        .prefix(".model-cli-cancel-")
        .tempdir_in(env!("CARGO_MANIFEST_DIR"))
        .unwrap();
    for explicit in [false, true] {
        let pid_file = root.path().join(format!("pid-{explicit}"));
        let mut command = std::process::Command::new(env!("CARGO_BIN_EXE_hey-boss"));
        command.args(["agent", "models", "--provider", "codex"]);
        if explicit {
            command.args(["--host", "local", "--cwd", root.path().to_str().unwrap()]);
        }
        let mut cli = command
            .current_dir(root.path())
            .env("HEY_BOSS_CODEX", worker_fixtures::binary("agent-runtime"))
            .env("HEY_BOSS_FIXTURE_PROVIDER", "codex")
            .env("HEY_BOSS_FIXTURE_MODEL_PID", &pid_file)
            .env("HEY_BOSS_FIXTURE_JOB_HOLD_INIT", "1")
            .stdout(std::process::Stdio::piped())
            .stderr(std::process::Stdio::piped())
            .spawn()
            .unwrap();
        let deadline = std::time::Instant::now() + Duration::from_secs(5);
        while !pid_file.is_file() {
            assert!(std::time::Instant::now() < deadline);
            std::thread::sleep(Duration::from_millis(5));
        }
        let pid: i32 = std::fs::read_to_string(pid_file).unwrap().parse().unwrap();
        assert_eq!(unsafe { libc::kill(cli.id() as i32, libc::SIGTERM) }, 0);
        let deadline = std::time::Instant::now() + Duration::from_secs(2);
        while cli.try_wait().unwrap().is_none() {
            if std::time::Instant::now() >= deadline {
                let _ = cli.kill();
                let _ = cli.wait();
                unsafe {
                    libc::kill(-pid, libc::SIGKILL);
                }
                panic!("Model CLI did not cancel promptly");
            }
            std::thread::sleep(Duration::from_millis(5));
        }
        let output = cli.wait_with_output().unwrap();
        assert_eq!(output.status.success(), explicit);
        let result: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
        let catalog = if explicit {
            &result["catalog"]
        } else {
            assert!(result.get("ok").is_none());
            &result
        };
        assert!(catalog["error"].as_str().unwrap().contains("cancelled"));
        assert_eq!(unsafe { libc::kill(pid, 0) }, -1);
        assert_eq!(
            std::io::Error::last_os_error().raw_os_error(),
            Some(libc::ESRCH)
        );
    }
}

fn model(provider: Provider, id: &str) -> ModelSelection {
    ModelSelection {
        id: id.into(),
        route: (provider == Provider::Pi).then(|| "proxy".into()),
    }
}
fn launch(
    provider: Provider,
    selection: Option<ModelSelection>,
    resume: Option<SessionRef>,
) -> Launch {
    let root = PathBuf::from(env!("CARGO_MANIFEST_DIR"));
    Launch {
        codex_execution: Default::default(),
        provider,
        model: selection,
        binary: Some(worker_fixtures::binary("agent-runtime")),
        cwd: root,
        resume,
        env: BTreeMap::from([("HEY_BOSS_FIXTURE_PROVIDER".into(), provider.name().into())]),
        output_schema: None,
    }
}
fn completed(session: &mut AgentSession) {
    for _ in 0..100 {
        if let Some(Event::TurnCompleted { status, .. }) =
            session.receive(Duration::from_millis(50)).unwrap()
        {
            assert_eq!(status, TurnStatus::Completed);
            return;
        }
    }
    panic!("No completed turn");
}
#[test]
fn harness_defaults_are_reported_without_overriding_the_requested_model() {
    for provider in [Provider::Codex, Provider::Claude, Provider::Pi] {
        let mut session = AgentSession::launch(launch(provider, None, None)).unwrap();
        session.prompt("fixture completed", None).unwrap();
        completed(&mut session);
        let saved = session.state().session.unwrap();
        assert_eq!(
            saved.model.as_ref().map(|m| m.id.as_str()),
            Some("default-model")
        );
        session.prompt("fixture completed", None).unwrap();
        completed(&mut session);
        assert_eq!(session.state().session.as_ref(), Some(&saved));
        session.stop().unwrap();
        if let Some(path) = saved.path {
            std::fs::remove_dir_all(path.parent().unwrap()).unwrap();
        }
    }
}

#[test]
fn pinned_models_survive_turns_serialization_and_exact_resume() {
    for provider in [Provider::Codex, Provider::Claude, Provider::Pi] {
        let selected = model(provider, "custom-route");
        let mut config = launch(provider, Some(selected.clone()), None);
        config.env.insert(
            "HEY_BOSS_FIXTURE_EXPECT_MODEL".into(),
            "custom-route".into(),
        );
        let mut session = AgentSession::launch(config).unwrap();
        session.prompt("fixture completed", None).unwrap();
        completed(&mut session);
        session.prompt("fixture completed", None).unwrap();
        completed(&mut session);
        let saved = session.state().session.unwrap();
        assert_eq!(saved.model, Some(selected));
        let persisted: SessionRef =
            serde_json::from_str(&serde_json::to_string(&saved).unwrap()).unwrap();
        session.stop().unwrap();
        let mut config = launch(provider, None, Some(persisted));
        config.env.insert(
            "HEY_BOSS_FIXTURE_EXPECT_MODEL".into(),
            "custom-route".into(),
        );
        let mut session = AgentSession::launch(config).unwrap();
        session.prompt("fixture completed", None).unwrap();
        completed(&mut session);
        assert_eq!(session.state().session.as_ref(), Some(&saved));
        session.stop().unwrap();
        if let Some(path) = saved.path {
            std::fs::remove_dir_all(path.parent().unwrap()).unwrap();
        }
    }
}
#[test]
fn incompatible_resume_and_unsupported_route_fail_before_spawn() {
    for provider in [Provider::Codex, Provider::Claude, Provider::Pi] {
        let saved = SessionRef {
            provider,
            id: "saved-session".into(),
            path: None,
            model: Some(model(provider, "original")),
        };
        let error = AgentSession::launch(launch(
            provider,
            Some(model(provider, "different")),
            Some(saved),
        ))
        .err()
        .unwrap();
        assert!(error.to_string().contains("model"), "{error}");
    }
    let invalid = ModelSelection {
        id: "custom".into(),
        route: Some("proxy".into()),
    };
    let error = AgentSession::launch(launch(Provider::Codex, Some(invalid), None))
        .err()
        .unwrap();
    assert!(error.to_string().contains("route"));
    let error = AgentSession::launch(launch(
        Provider::Pi,
        Some(ModelSelection {
            id: "custom".into(),
            route: None,
        }),
        None,
    ))
    .err()
    .unwrap();
    assert!(error.to_string().contains("route"));
}
#[test]
fn refused_or_ignored_model_selection_never_runs_a_default() {
    for provider in [Provider::Codex, Provider::Claude, Provider::Pi] {
        for mode in ["reject", "ignore"] {
            let mut config = launch(provider, Some(model(provider, "unavailable")), None);
            config
                .env
                .insert("HEY_BOSS_FIXTURE_MODEL_FAILURE".into(), mode.into());
            match AgentSession::launch(config) {
                Err(error) => assert!(
                    error.to_string().to_lowercase().contains("model"),
                    "{error}"
                ),
                Ok(mut session) => {
                    assert_eq!(provider, Provider::Claude);
                    let result = session.prompt("fixture completed", None);
                    if result.is_ok() {
                        let mut failed = false;
                        for _ in 0..100 {
                            match session.receive(Duration::from_millis(50)) {
                                Err(error) => {
                                    assert!(error.to_string().contains("model"));
                                    failed = true;
                                    break;
                                }
                                Ok(Some(Event::TurnCompleted { status, .. })) => {
                                    assert_eq!(status, TurnStatus::Failed);
                                    failed = true;
                                    break;
                                }
                                _ => {}
                            }
                        }
                        assert!(failed);
                    }
                }
            }
        }
    }
}
#[test]
fn model_catalog_retains_custom_ids_and_reports_discovery_failures() {
    for provider in [Provider::Codex, Provider::Claude, Provider::Pi] {
        let custom = model(provider, "configured-custom");
        let catalog = AgentSession::discover_models(
            launch(provider, None, None),
            std::slice::from_ref(&custom),
        );
        assert!(catalog.error.is_none(), "{:?}", catalog.error);
        assert!(
            catalog
                .models
                .iter()
                .any(|m| m.selection == custom && m.configured && !m.advertised)
        );
        assert!(
            catalog
                .models
                .iter()
                .any(|m| m.selection.id == "catalog-model" && m.advertised)
        );
        let mut config = launch(provider, None, None);
        config
            .env
            .insert("HEY_BOSS_FIXTURE_DISCOVERY_FAILURE".into(), "1".into());
        let catalog = AgentSession::discover_models(config, std::slice::from_ref(&custom));
        assert!(catalog.error.is_some());
        assert_eq!(catalog.models.len(), 1);
        assert_eq!(catalog.models[0].selection, custom);
    }
}
#[test]
fn legacy_session_references_deserialize_without_a_model() {
    let saved: SessionRef =
        serde_json::from_str(r#"{"provider":"codex","id":"existing","path":null}"#).unwrap();
    assert_eq!(saved.model, None);
}

#[test]
fn model_efforts_are_advertised_launchable_ordered_and_preserved_for_configured_models() {
    for provider in [Provider::Codex, Provider::Claude] {
        let mut config = launch(provider, None, None);
        let levels = if provider == Provider::Codex {
            json!([{"reasoningEffort":"high"},{"reasoningEffort":"future"},{"reasoningEffort":"low"},{"reasoningEffort":"high"},{"reasoningEffort":4},{"reasoningEffort":"ultra"}])
        } else {
            json!(["high", "future", "low", "high", 4, "ultra"])
        };
        config.env.insert(
            "HEY_BOSS_FIXTURE_CATALOG_EFFORTS".into(),
            levels.to_string().into(),
        );
        let catalog = AgentSession::discover_models(
            config,
            &[
                model(provider, "catalog-model"),
                model(provider, "private-model"),
            ],
        );
        assert!(catalog.error.is_none(), "{:?}", catalog.error);
        let choice = &catalog.models[0];
        assert!(choice.configured && choice.advertised);
        assert_eq!(
            choice.efforts,
            if provider == Provider::Codex {
                vec!["high", "low", "ultra"]
            } else {
                vec!["high", "low"]
            }
        );
        assert!(
            catalog.models[1].efforts.is_empty(),
            "A configured name is not evidence of effort support"
        );
        let legacy = AgentSession::discover_models(launch(provider, None, None), &[]);
        assert!(
            legacy.models.iter().all(|m| m.efforts.is_empty()),
            "Missing metadata must not invent a model-family capability"
        );
        let encoded = serde_json::to_value(&legacy.models[0]).unwrap();
        assert!(encoded.get("efforts").is_none());
        let decoded: hey_boss::agent_runtime::ModelChoice =
            serde_json::from_value(encoded).unwrap();
        assert!(decoded.efforts.is_empty());
    }
    for levels in [json!(["low", "high"]), Value::Null] {
        let mut config = launch(Provider::Claude, None, None);
        config.env.insert(
            "HEY_BOSS_FIXTURE_CATALOG_EFFORTS".into(),
            levels.to_string().into(),
        );
        if !levels.is_null() {
            config
                .env
                .insert("HEY_BOSS_FIXTURE_EFFORT_UNSUPPORTED".into(), "1".into());
        }
        let catalog = AgentSession::discover_models(config, &[]);
        assert!(catalog.error.is_none());
        assert!(
            catalog.models[0].efforts.is_empty(),
            "Claude must advertise both support and concrete levels"
        );
    }
}

#[test]
fn claude_resolved_default_prefers_an_explicit_alias_label_without_reordering_or_changing_efforts()
{
    let default = json!({"value":"default","displayName":"Default (recommended)","resolvedModel":"claude-opus-exact","supportsEffort":true,"supportedEffortLevels":["high","low"]});
    let opus = json!({"value":"opus","displayName":"Opus","resolvedModel":"claude-opus-exact","supportsEffort":true,"supportedEffortLevels":["low"]});
    let sonnet =
        json!({"value":"sonnet","displayName":"Sonnet","resolvedModel":"claude-sonnet-exact"});
    let mut duplicate = opus.clone();
    duplicate["displayName"] = json!("Later label");
    for (models, efforts) in [
        (
            json!([default, sonnet, opus, duplicate]),
            vec!["high", "low"],
        ),
        (json!([opus, sonnet, default, duplicate]), vec!["low"]),
    ] {
        let mut config = launch(Provider::Claude, None, None);
        config.env.insert(
            "HEY_BOSS_FIXTURE_CATALOG_MODELS".into(),
            models.to_string().into(),
        );
        let catalog = AgentSession::discover_models(config, &[]);
        assert!(catalog.error.is_none(), "{:?}", catalog.error);
        assert_eq!(
            catalog
                .models
                .iter()
                .map(|m| m.selection.id.as_str())
                .collect::<Vec<_>>(),
            ["claude-opus-exact", "claude-sonnet-exact"]
        );
        assert_eq!(catalog.models[0].label, "Opus");
        assert_eq!(catalog.models[0].efforts, efforts);
    }
    let mut config = launch(Provider::Claude, None, None);
    config.env.insert(
        "HEY_BOSS_FIXTURE_CATALOG_MODELS".into(),
        json!([default]).to_string().into(),
    );
    let catalog = AgentSession::discover_models(config, &[]);
    assert!(catalog.error.is_none());
    assert_eq!(
        catalog.models[0].label, "claude-opus-exact",
        "A sole resolved default must show what selecting it pins"
    );
    assert_eq!(catalog.models[0].efforts, ["high", "low"]);

    let mut config = launch(Provider::Claude, None, None);
    config.env.insert(
        "HEY_BOSS_FIXTURE_CATALOG_MODELS".into(),
        json!([default, opus]).to_string().into(),
    );
    config
        .env
        .insert("HEY_BOSS_FIXTURE_CATALOG_OVERSIZED".into(), "bytes".into());
    let catalog = AgentSession::discover_models(config, &[]);
    assert!(
        catalog.error.unwrap().contains("10000 choices or 2 MiB"),
        "A duplicate label replacement must still count toward the catalog limit"
    );
}

#[test]
fn pi_resume_requires_the_exact_file_and_saved_model() {
    let root = std::env::temp_dir().join(format!("hey-boss-model-resume-{}", std::process::id()));
    std::fs::create_dir_all(&root).unwrap();
    let path = root.join("session.jsonl");
    let saved = SessionRef {
        provider: Provider::Pi,
        id: "saved-session".into(),
        path: Some(path.clone()),
        model: Some(model(Provider::Pi, "pinned")),
    };
    let error = AgentSession::launch(launch(Provider::Pi, None, Some(saved.clone())))
        .err()
        .unwrap();
    assert!(error.to_string().contains("exact saved session file"));
    std::fs::write(&path, "{\"type\":\"session\",\"id\":\"wrong-session\"}\n").unwrap();
    let error = AgentSession::launch(launch(Provider::Pi, None, Some(saved.clone())))
        .err()
        .unwrap();
    assert!(error.to_string().contains("saved session ID"));
    std::fs::write(&path, "{\"type\":\"session\",\"id\":\"saved-session\"}\n{\"type\":\"model_change\",\"provider\":\"proxy\",\"modelId\":\"changed\"}\n").unwrap();
    let error = AgentSession::launch(launch(Provider::Pi, None, Some(saved)))
        .err()
        .unwrap();
    assert!(error.to_string().contains("requested logical model"));
    std::fs::remove_dir_all(root).unwrap();
}

#[test]
fn invalid_model_ids_and_pinning_legacy_resumes_are_rejected() {
    for id in ["", " model", "a\nb", "--option"] {
        let error = AgentSession::launch(launch(
            Provider::Codex,
            Some(model(Provider::Codex, id)),
            None,
        ))
        .err()
        .unwrap();
        assert!(error.to_string().contains("identifiers"));
    }
    let saved = SessionRef {
        provider: Provider::Codex,
        id: "saved-session".into(),
        path: None,
        model: None,
    };
    let error = AgentSession::launch(launch(
        Provider::Codex,
        Some(model(Provider::Codex, "new-model")),
        Some(saved),
    ))
    .err()
    .unwrap();
    assert!(error.to_string().contains("legacy session"));
}

#[test]
fn codex_catalog_paginates_and_exposes_cursor_failures() {
    for mode in ["pages", "loop"] {
        let mut config = launch(Provider::Codex, None, None);
        config
            .env
            .insert("HEY_BOSS_FIXTURE_CATALOG_PAGES".into(), mode.into());
        let catalog = AgentSession::discover_models(config, &[]);
        if mode == "pages" {
            assert!(catalog.error.is_none());
            assert_eq!(catalog.models.len(), 2);
            assert_eq!(catalog.models[1].selection.id, "second-model");
        } else {
            assert!(catalog.error.unwrap().contains("repeated"));
        }
    }
}

#[test]
fn oversized_provider_catalog_retains_only_configured_fallbacks() {
    for size in ["count", "bytes"] {
        let mut config = launch(Provider::Codex, None, None);
        config
            .env
            .insert("HEY_BOSS_FIXTURE_CATALOG_OVERSIZED".into(), size.into());
        let catalog =
            AgentSession::discover_models(config, &[model(Provider::Codex, "private-model")]);
        assert!(catalog.error.unwrap().contains("10000 choices or 2 MiB"));
        assert_eq!(catalog.models.len(), 1);
        assert_eq!(catalog.models[0].selection.id, "private-model");
        assert!(catalog.models[0].configured);
        assert!(!catalog.models[0].advertised);
    }
}

#[test]
fn replaced_session_identity_is_never_accepted() {
    for provider in [Provider::Codex, Provider::Claude] {
        let saved = SessionRef {
            provider,
            id: "saved-session".into(),
            path: None,
            model: Some(model(provider, "custom-route")),
        };
        match AgentSession::launch(launch(provider, None, Some(saved))) {
            Err(error) => assert!(error.to_string().contains("saved session")),
            Ok(mut session) => {
                assert_eq!(provider, Provider::Claude);
                session.prompt("fixture completed", None).unwrap();
                let mut rejected = false;
                for _ in 0..100 {
                    match session.receive(Duration::from_millis(50)) {
                        Err(error) => {
                            assert!(error.to_string().contains("saved session"));
                            rejected = true;
                            break;
                        }
                        Ok(Some(Event::TurnCompleted { .. })) => {
                            panic!("Replacement session completed")
                        }
                        _ => {}
                    }
                }
                assert!(rejected);
            }
        }
    }
}

#[test]
fn claude_cannot_complete_without_acknowledging_its_model() {
    let mut config = launch(
        Provider::Claude,
        Some(model(Provider::Claude, "custom-route")),
        None,
    );
    config
        .env
        .insert("HEY_BOSS_FIXTURE_MODEL_FAILURE".into(), "missing".into());
    let mut session = AgentSession::launch(config).unwrap();
    session.prompt("fixture completed", None).unwrap();
    for _ in 0..100 {
        match session.receive(Duration::from_millis(50)) {
            Err(error) => {
                assert!(error.to_string().contains("selected model"));
                return;
            }
            Ok(Some(Event::TurnCompleted { .. })) => panic!("Unconfirmed model completed"),
            _ => {}
        }
    }
    panic!("No model confirmation failure");
}

#[test]
fn claude_alias_catalog_without_resolved_ids_is_an_explicit_capability_failure() {
    let mut config = launch(Provider::Claude, None, None);
    config
        .env
        .insert("HEY_BOSS_FIXTURE_LEGACY_MODELS".into(), "1".into());
    let custom = model(Provider::Claude, "configured-custom");
    let catalog = AgentSession::discover_models(config, std::slice::from_ref(&custom));
    assert!(
        catalog
            .error
            .as_deref()
            .is_some_and(|e| e.contains("resolved model IDs"))
    );
    assert_eq!(catalog.models.len(), 1);
    assert_eq!(catalog.models[0].selection, custom);
    assert!(!catalog.models[0].advertised);
}
