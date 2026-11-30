use super::*;
use std::{fs, thread};
#[path = "../../tests/support/worker_fixtures.rs"]
mod worker_fixtures;

fn launch(root: &Path) -> Launch {
    Launch {
        provider: Provider::Codex,
        cwd: root.into(),
        binary: Some(worker_fixtures::binary("agent-runtime")),
        model: None,
        resume: None,
        codex_execution: Default::default(),
        output_schema: None,
        env: BTreeMap::from([("HEY_BOSS_FIXTURE_PROVIDER".into(), "codex".into())]),
    }
}

#[test]
fn discovery_deadline_covers_initialization_and_catalog_and_reaps_only_its_process() {
    let root = tempfile::Builder::new()
        .prefix(".model-deadline-")
        .tempdir_in(env!("CARGO_MANIFEST_DIR"))
        .unwrap();
    let mut normal = AgentSession::launch(launch(root.path())).unwrap();
    for initialize in [true, false] {
        let mut launch = launch(root.path());
        let pid_file = root.path().join(format!("pid-{initialize}"));
        launch.env.insert(
            "HEY_BOSS_FIXTURE_MODEL_PID".into(),
            pid_file.as_os_str().into(),
        );
        if initialize {
            launch
                .env
                .insert("HEY_BOSS_FIXTURE_JOB_HOLD_INIT".into(), "1".into());
        } else {
            launch.env.insert(
                "HEY_BOSS_FIXTURE_MODEL_RELEASE".into(),
                root.path().join("held").into(),
            );
        }
        let start = Instant::now();
        let catalog = AgentSession::discover_models_until(
            launch,
            &[],
            Discovery {
                deadline: start + Duration::from_millis(300),
                cancelled: Arc::new(AtomicBool::new(false)),
            },
        );
        assert!(catalog.error.unwrap().contains("deadline"));
        assert!(start.elapsed() < Duration::from_secs(2));
        let pid: i32 = fs::read_to_string(pid_file).unwrap().parse().unwrap();
        assert_eq!(unsafe { libc::kill(pid, 0) }, -1);
        assert_eq!(io::Error::last_os_error().raw_os_error(), Some(libc::ESRCH));
        normal.inspect().unwrap();
    }
    normal.stop().unwrap();
}

#[test]
fn cancellation_reaps_discovery_during_initialization() {
    let root = tempfile::Builder::new()
        .prefix(".model-cancel-")
        .tempdir_in(env!("CARGO_MANIFEST_DIR"))
        .unwrap();
    let mut launch = launch(root.path());
    let pid_file = root.path().join("pid");
    launch.env.insert(
        "HEY_BOSS_FIXTURE_MODEL_PID".into(),
        pid_file.as_os_str().into(),
    );
    launch
        .env
        .insert("HEY_BOSS_FIXTURE_JOB_HOLD_INIT".into(), "1".into());
    let cancelled = Arc::new(AtomicBool::new(false));
    let signal = cancelled.clone();
    let pid_path = pid_file.clone();
    let canceller = thread::spawn(move || {
        let deadline = Instant::now() + Duration::from_secs(5);
        while !pid_path.is_file() {
            assert!(Instant::now() < deadline);
            thread::sleep(Duration::from_millis(5));
        }
        signal.store(true, Ordering::Release);
    });
    let start = Instant::now();
    let catalog = AgentSession::discover_models_cancellable(launch, &[], cancelled);
    canceller.join().unwrap();
    assert!(catalog.error.unwrap().contains("cancelled"));
    assert!(start.elapsed() < Duration::from_secs(2));
    let pid: i32 = fs::read_to_string(pid_file).unwrap().parse().unwrap();
    assert_eq!(unsafe { libc::kill(pid, 0) }, -1);
    assert_eq!(io::Error::last_os_error().raw_os_error(), Some(libc::ESRCH));
}
