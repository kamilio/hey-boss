use super::*;
use std::{collections::BTreeMap, fs, thread};

#[path = "../../tests/support/worker_fixtures.rs"]
mod worker_fixtures;

fn setup(provider: Provider) -> (tempfile::TempDir, Key, Launch) {
    let root = tempfile::Builder::new()
        .prefix(".model-catalog-")
        .tempdir_in(env!("CARGO_MANIFEST_DIR"))
        .unwrap();
    let key = Key {
        node: "owner".into(),
        cwd: root.path().canonicalize().unwrap(),
        provider,
    };
    let launch = Launch {
        provider,
        cwd: key.cwd.clone(),
        binary: Some(worker_fixtures::binary("agent-runtime")),
        model: None,
        resume: None,
        codex_execution: Default::default(),
        output_schema: None,
        env: BTreeMap::from([("HEY_BOSS_FIXTURE_PROVIDER".into(), provider.name().into())]),
    };
    (root, key, launch)
}

fn finish(cache: &Arc<Mutex<Vec<Entry>>>, key: &Key) -> ModelCatalog {
    let deadline = Instant::now() + Duration::from_secs(10);
    loop {
        if let Some(catalog) = cache
            .lock()
            .unwrap()
            .iter()
            .find(|e| &e.key == key)
            .and_then(|e| e.catalog.clone())
        {
            return catalog;
        }
        assert!(Instant::now() < deadline, "Model fixture did not finish");
        thread::sleep(Duration::from_millis(10));
    }
}

#[test]
fn discovery_coalesces_without_blocking_control_or_starting_sessions() {
    let (root, key, mut launch) = setup(Provider::Codex);
    let audit = root.path().join("audit");
    let release = root.path().join("release");
    launch.env.insert(
        "HEY_BOSS_FIXTURE_MODEL_AUDIT".into(),
        audit.as_os_str().into(),
    );
    launch.env.insert(
        "HEY_BOSS_FIXTURE_MODEL_RELEASE".into(),
        release.as_os_str().into(),
    );
    let cache = Arc::new(Mutex::new(Vec::new()));
    let start = Instant::now();
    assert_eq!(
        cached(
            &cache,
            key.clone(),
            launch,
            &[],
            Arc::new(AtomicBool::new(false)),
            false
        )
        .unwrap()["pending"],
        true
    );
    assert!(start.elapsed() < Duration::from_secs(1));
    let deadline = Instant::now() + Duration::from_secs(5);
    while !fs::read_to_string(&audit)
        .unwrap_or_default()
        .contains("model/list")
    {
        assert!(Instant::now() < deadline);
        thread::sleep(Duration::from_millis(10));
    }
    for refresh in [false, true].into_iter().cycle().take(10) {
        let (_, mut unused, _) =
            parse("owner", &json!({"provider":"codex","cwd":root.path()})).unwrap();
        unused.binary = Some(root.path().join("must-not-spawn"));
        assert_eq!(
            cached(
                &cache,
                key.clone(),
                unused,
                &[],
                Arc::new(AtomicBool::new(false)),
                refresh
            )
            .unwrap()["pending"],
            true
        );
    }
    // An unrelated control read remains available while the harness is held.
    let control = Instant::now();
    let _ = crate::agent_sessions::request(
        root.path(),
        &std::env::current_exe().unwrap(),
        &json!({"action":"inspect","session":"absent"}),
    );
    assert!(control.elapsed() < Duration::from_secs(1));
    assert!(cache.lock().unwrap()[0].catalog.is_none());
    fs::write(release, b"ready").unwrap();
    let catalog = finish(&cache, &key);
    assert!(catalog.error.is_none(), "{:?}", catalog.error);
    assert_eq!(
        fs::read_to_string(audit)
            .unwrap()
            .lines()
            .collect::<Vec<_>>(),
        ["initialize", "initialized", "model/list"]
    );
    assert_eq!(cache.lock().unwrap().len(), 1);
}

#[test]
fn cached_and_direct_catalogs_match_for_each_native_provider() {
    for provider in [Provider::Codex, Provider::Claude] {
        let (root, key, mut launch) = setup(provider);
        let levels = if provider == Provider::Codex {
            json!([{"reasoningEffort":"low"},{"reasoningEffort":"high"}])
        } else {
            json!(["low", "high"])
        };
        launch.env.insert(
            "HEY_BOSS_FIXTURE_CATALOG_EFFORTS".into(),
            levels.to_string().into(),
        );
        let cache = Arc::new(Mutex::new(Vec::new()));
        cached(
            &cache,
            key.clone(),
            launch,
            &[],
            Arc::new(AtomicBool::new(false)),
            false,
        )
        .unwrap();
        let remote = finish(&cache, &key);
        let (_, mut local, _) =
            parse("owner", &json!({"provider":provider,"cwd":root.path()})).unwrap();
        local.binary = Some(worker_fixtures::binary("agent-runtime"));
        local
            .env
            .insert("HEY_BOSS_FIXTURE_PROVIDER".into(), provider.name().into());
        local.env.insert(
            "HEY_BOSS_FIXTURE_CATALOG_EFFORTS".into(),
            levels.to_string().into(),
        );
        let configured = vec![
            ModelSelection {
                id: "private-model".into(),
                route: None,
            },
            ModelSelection {
                id: "catalog-model".into(),
                route: None,
            },
        ];
        let remote = response(&key, Some(remote), &configured);
        assert_eq!(
            remote["catalog"]["models"][1]["efforts"],
            json!(["low", "high"])
        );
        assert!(remote["catalog"]["models"][0].get("efforts").is_none());
        assert_eq!(
            remote,
            response(
                &key,
                Some(AgentSession::discover_models(local, &[])),
                &configured
            )
        );
    }
}

#[test]
fn refresh_replaces_only_its_completed_success_or_failure() {
    let (root, key, _) = setup(Provider::Codex);
    let other = Key {
        node: "other-owner".into(),
        ..key.clone()
    };
    for error in [None, Some("old failure".to_owned())] {
        let catalog = ModelCatalog {
            provider: Provider::Codex,
            models: vec![],
            error,
        };
        let cache = Arc::new(Mutex::new(
            [key.clone(), other.clone()]
                .into_iter()
                .map(|key| Entry {
                    key,
                    catalog: Some(catalog.clone()),
                    touched: Instant::now(),
                    completed: Some(Instant::now()),
                    task: None,
                })
                .collect(),
        ));
        let launch = || {
            let (_, mut launch, _) =
                parse("owner", &json!({"provider":"codex","cwd":root.path()})).unwrap();
            launch.binary = Some(root.path().join("new-missing-harness"));
            launch
        };
        assert_eq!(
            cached(
                &cache,
                key.clone(),
                launch(),
                &[],
                Arc::new(AtomicBool::new(false)),
                false
            )
            .unwrap()["pending"],
            false
        );
        assert_eq!(
            cached(
                &cache,
                key.clone(),
                launch(),
                &[],
                Arc::new(AtomicBool::new(false)),
                true
            )
            .unwrap()["pending"],
            true
        );
        assert!(
            finish(&cache, &key)
                .error
                .unwrap()
                .contains("executable absolute")
        );
        let entries = cache.lock().unwrap();
        assert_eq!(entries.len(), 2);
        assert_eq!(
            entries
                .iter()
                .find(|e| e.key == other)
                .unwrap()
                .catalog
                .as_ref()
                .unwrap()
                .error,
            catalog.error
        );
    }
}

#[test]
fn identity_cwd_provider_and_configured_choices_are_isolated() {
    let (root, key, launch) = setup(Provider::Codex);
    let cache = Arc::new(Mutex::new(Vec::new()));
    cached(
        &cache,
        key.clone(),
        launch,
        &[],
        Arc::new(AtomicBool::new(false)),
        false,
    )
    .unwrap();
    finish(&cache, &key);
    for (node, provider, cwd) in [
        ("other", Provider::Codex, root.path().to_owned()),
        ("owner", Provider::Claude, root.path().to_owned()),
        ("owner", Provider::Codex, root.path().join("other")),
    ] {
        fs::create_dir_all(&cwd).unwrap();
        let (other, mut launch, _) = parse(node, &json!({"provider":provider,"cwd":cwd})).unwrap();
        launch.binary = Some(root.path().join("missing-harness"));
        assert_eq!(
            cached(
                &cache,
                other.clone(),
                launch,
                &[],
                Arc::new(AtomicBool::new(false)),
                false
            )
            .unwrap()["pending"],
            true
        );
        assert!(finish(&cache, &other).error.is_some());
    }
    assert_eq!(cache.lock().unwrap().len(), 4);
    let error = ModelCatalog {
        provider: Provider::Codex,
        models: vec![],
        error: Some("unavailable".into()),
    };
    let configured = vec![ModelSelection {
        id: "private-model".into(),
        route: None,
    }];
    let reply = response(&key, Some(error.clone()), &configured);
    assert_eq!(reply["ok"], true);
    assert_eq!(
        reply["catalog"]["models"][0]["selection"]["id"],
        "private-model"
    );
    assert_eq!(reply["catalog"]["error"], "unavailable");
    assert_eq!(
        response(&key, Some(error), &[])["catalog"]["models"],
        json!([])
    );
    assert!(
        parse(
            "owner",
            &json!({"node_id":"replaced","provider":"codex","cwd":root.path()})
        )
        .is_err()
    );
    assert!(parse("owner", &json!({"provider":"codex","cwd":"relative"})).is_err());
    assert!(
        parse(
            "owner",
            &json!({"provider":"codex","cwd":root.path(),"configured":[{"id":"bad id"}]})
        )
        .is_err()
    );
    assert!(parse("owner", &json!({"provider":"codex","cwd":root.path(),"configured":[{"id":"valid","route":"forbidden"}]})).is_err());
}

#[test]
fn pending_and_completed_cache_sizes_are_bounded() {
    let (root, key, mut launch) = setup(Provider::Codex);
    launch.binary = Some(root.path().join("missing-harness"));
    let cache = Arc::new(Mutex::new(
        (0..CONCURRENT)
            .map(|i| Entry {
                key: Key {
                    node: format!("pending-{i}"),
                    ..key.clone()
                },
                catalog: None,
                touched: Instant::now(),
                completed: None,
                task: None,
            })
            .collect(),
    ));
    assert!(
        cached(
            &cache,
            key.clone(),
            launch,
            &[],
            Arc::new(AtomicBool::new(false)),
            false
        )
        .unwrap_err()
        .to_string()
        .contains("busy")
    );
    assert_eq!(cache.lock().unwrap().len(), CONCURRENT);
    *cache.lock().unwrap() = (0..CAPACITY)
        .map(|i| Entry {
            key: Key {
                node: format!("ready-{i}"),
                ..key.clone()
            },
            catalog: Some(ModelCatalog {
                provider: Provider::Codex,
                models: vec![],
                error: None,
            }),
            touched: Instant::now(),
            completed: Some(Instant::now()),
            task: None,
        })
        .collect();
    let (_, mut launch, _) =
        parse("owner", &json!({"provider":"codex","cwd":root.path()})).unwrap();
    launch.binary = Some(root.path().join("missing-harness"));
    cached(
        &cache,
        key.clone(),
        launch,
        &[],
        Arc::new(AtomicBool::new(false)),
        false,
    )
    .unwrap();
    finish(&cache, &key);
    assert_eq!(cache.lock().unwrap().len(), CAPACITY);
    assert!(
        !cache
            .lock()
            .unwrap()
            .iter()
            .any(|e| e.key.node == "ready-0")
    );
}

#[test]
fn service_shutdown_cancels_and_joins_its_discovery_process() {
    let (root, key, mut launch) = setup(Provider::Codex);
    let pid_file = root.path().join("pid");
    launch.env.insert(
        "HEY_BOSS_FIXTURE_MODEL_PID".into(),
        pid_file.as_os_str().into(),
    );
    launch
        .env
        .insert("HEY_BOSS_FIXTURE_JOB_HOLD_INIT".into(), "1".into());
    let stop = Arc::new(AtomicBool::new(false));
    let shutdown = Shutdown(stop.clone());
    cached(&CACHE, key, launch, &[], stop.clone(), false).unwrap();
    let deadline = Instant::now() + Duration::from_secs(5);
    while !pid_file.is_file() {
        assert!(Instant::now() < deadline);
        thread::sleep(Duration::from_millis(5));
    }
    let start = Instant::now();
    drop(shutdown);
    assert!(start.elapsed() < Duration::from_secs(2));
    assert!(CACHE.lock().unwrap().is_empty());
    let pid: i32 = fs::read_to_string(pid_file).unwrap().parse().unwrap();
    assert_eq!(unsafe { libc::kill(pid, 0) }, -1);
    assert_eq!(io::Error::last_os_error().raw_os_error(), Some(libc::ESRCH));
    assert!(
        cached_request(
            "owner",
            &json!({"provider":"codex","cwd":root.path()}),
            stop
        )
        .unwrap_err()
        .to_string()
        .contains("shutting down")
    );
}
