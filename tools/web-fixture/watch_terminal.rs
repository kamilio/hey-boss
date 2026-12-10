use super::*;
use std::{io::Write, os::fd::FromRawFd, time::Instant};

#[test]
#[ignore = "requires a built hey-boss CLI"]
fn enter_runs_changes_without_waiting_or_duplicating_pending_batches() {
    let binary = std::env::var_os("HEY_BOSS_TEST_BINARY")
        .map(PathBuf::from)
        .unwrap_or_else(|| {
            std::env::current_exe()
                .unwrap()
                .parent()
                .unwrap()
                .parent()
                .unwrap()
                .join("hey-boss")
        });
    let f = Fixture::new(&binary).unwrap();
    let project = "Watch terminal QA";
    f.init(project).unwrap();
    let root = f.root.path().join("checkout");
    fs::create_dir(&root).unwrap();
    let git = |args: &[&str]| hey_boss::jobs::watch::git(&root, args).unwrap();
    git(&["init", "-b", "main"]);
    for (key, value) in [
        ("user.name", "Fixture"),
        ("user.email", "fixture@example.com"),
        ("commit.gpgsign", "false"),
        ("core.hooksPath", "/dev/null"),
    ] {
        git(&["config", key, value]);
    }
    fs::write(root.join("file.md"), "original\n").unwrap();
    git(&["add", "file.md"]);
    git(&["commit", "-m", "Initial"]);
    let prompt = f.root.path().join("prompt.md");
    fs::write(&prompt, include_str!("../../src/jobs/watch.md")).unwrap();
    run(f.command(&[
        "job",
        "create",
        "--project",
        project,
        "--id",
        "docs",
        "--name",
        "Docs",
        "--on-demand",
        "--harness",
        "codex",
        "--instructions",
        prompt.to_str().unwrap(),
        "--json",
    ]))
    .unwrap();

    let (mut master, mut slave) = (-1, -1);
    assert_eq!(
        unsafe {
            libc::openpty(
                &mut master,
                &mut slave,
                std::ptr::null_mut(),
                std::ptr::null_mut(),
                std::ptr::null_mut(),
            )
        },
        0
    );
    let mut input = unsafe { fs::File::from_raw_fd(master) };
    let terminal = unsafe { fs::File::from_raw_fd(slave) };
    let log = f.root.path().join("watch.log");
    let mut watcher = Service(
        f.command(&[
            "job",
            "watch",
            "docs",
            "--project",
            project,
            "--debounce",
            "10m",
        ])
        .current_dir(&root)
        .stdin(terminal)
        .stdout(Stdio::null())
        .stderr(fs::File::create(&log).unwrap())
        .spawn()
        .unwrap(),
    );
    let wait = |watcher: &mut Service, message: &str| {
        let deadline = Instant::now() + Duration::from_secs(20);
        loop {
            let output = fs::read_to_string(&log).unwrap();
            if output.contains(message) {
                break;
            }
            assert!(watcher.0.try_wait().unwrap().is_none(), "{output}");
            assert!(Instant::now() < deadline, "Missing {message}: {output}");
            thread::sleep(Duration::from_millis(50));
        }
    };
    wait(&mut watcher, "Press Enter");
    input.write_all(b"\n").unwrap();
    wait(&mut watcher, "No changes to run");
    let pending = root.join(".git/hey-boss-watch/pending.json");
    assert!(!pending.exists());
    fs::write(root.join("file.md"), "changed\n").unwrap();
    input.write_all(b"\n").unwrap();
    wait(&mut watcher, "pending ·");
    let batch = fs::read(&pending).unwrap();
    input.write_all(b"\n\n").unwrap();
    wait(&mut watcher, "remaining changes will run next");
    assert_eq!(fs::read(&pending).unwrap(), batch);
    let history =
        run(f.command(&["job", "history", "docs", "--project", project, "--json"])).unwrap();
    assert_eq!(history["runs"].as_array().unwrap().len(), 1, "{history}");
    unsafe {
        libc::kill(watcher.0.id() as i32, libc::SIGINT);
    }
    assert!(watcher.0.wait().unwrap().success());
}
