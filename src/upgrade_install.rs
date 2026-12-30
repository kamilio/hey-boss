//! Publish a validated build with rollback, while the caller owns upgrade.lock.
use super::*;
use std::os::unix::fs::DirBuilderExt;
#[path = "fleet/native/user_bus.rs"]
mod user_bus;

fn conversation_lock(folder: &Path, binary: &Path) -> io::Result<InstallLock> {
    let file = fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open(folder.join("upgrade.lock"))?;
    if unsafe { libc::flock(file.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) } == 0 {
        return Ok(InstallLock(file));
    }
    let blocked = io::Error::last_os_error();
    if blocked.kind() != io::ErrorKind::WouldBlock {
        return Err(blocked);
    }
    // Read the daemon directly: invoking the CLI here would re-enter installation setup.
    let sessions = (|| -> io::Result<serde_json::Value> {
        use std::{net::Shutdown, os::unix::net::UnixStream, time::Duration};
        let state = fs::read_to_string(binary.with_file_name("hey-boss.state"))?;
        let mut socket = UnixStream::connect(Path::new(state.trim_end()).join("daemon.sock"))?;
        socket.set_read_timeout(Some(Duration::from_secs(2)))?;
        socket.set_write_timeout(Some(Duration::from_secs(2)))?;
        serde_json::to_writer(
            &mut socket,
            &serde_json::json!({"command":"chat_sessions","sync":false}),
        )?;
        socket.shutdown(Shutdown::Write)?;
        Ok(serde_json::from_reader(socket)?)
    })();
    if let Some(sessions) = sessions
        .as_ref()
        .ok()
        .and_then(|s| s["sessions"].as_array())
        .filter(|s| !s.is_empty())
    {
        eprintln!(
            "Waiting for {} active conversation session(s):",
            sessions.len()
        );
        for session in sessions {
            eprintln!(
                "  {} · {} · {}",
                session["id"].as_str().unwrap_or(""),
                session["source"].as_str().unwrap_or(""),
                session["message"].as_str().unwrap_or("")
            );
        }
        eprintln!(
            "Inspect with `hey-boss chat sessions`; end only the intended session with `hey-boss chat stop ID`."
        );
    } else {
        eprintln!(
            "Waiting for a process to release the conversation storage lock; no active sessions could be confirmed."
        );
    }
    if unsafe { libc::flock(file.as_raw_fd(), libc::LOCK_EX) } != 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(InstallLock(file))
}

fn desktop_app() -> io::Result<Option<PathBuf>> {
    hey_boss::desktop_identity::desktop_app(&home()?)
}

fn desktop_is_current(snapshot: &Path, app: &Path) -> io::Result<bool> {
    let check = Command::new("/usr/bin/swift")
        .arg(snapshot.join("package_hey_boss.swift"))
        .arg("--check-desktop")
        .arg(app)
        .output()?;
    match check.status.code() {
        Some(0) => Ok(true),
        Some(3) => Ok(false),
        _ => Err(error(format!(
            "Could not check desktop build: {}",
            String::from_utf8_lossy(&check.stderr)
        ))),
    }
}

fn build_desktop(source: &Path, executable: &Path) -> io::Result<()> {
    use std::hash::{DefaultHasher, Hash, Hasher};
    let sdk = output(Command::new("/usr/bin/xcrun").arg("--show-sdk-path"))?;
    let sdk = std::str::from_utf8(&sdk).map_err(io::Error::other)?.trim();
    let sources = [
        "hey_boss_daemon.swift",
        "packages/hey-talk/Sources/TalkCore/Core.swift",
        "packages/hey-talk/Sources/TalkCore/Transport.swift",
        "packages/hey-talk/Sources/TalkCore/Transcription.swift",
    ];
    let mut compiler = Command::new("/usr/bin/xcrun");
    compiler
        .args([
            "swiftc",
            "-O",
            "-whole-module-optimization",
            "-parse-as-library",
            "-target",
        ])
        .arg(if cfg!(target_arch = "aarch64") {
            "arm64-apple-macos15.0"
        } else {
            "x86_64-apple-macos15.0"
        })
        .args(["-sdk", sdk])
        .args(sources.iter().map(|path| source.join(path)))
        .arg("-o")
        .arg(executable);
    let mut key = DefaultHasher::new();
    fingerprint(source, &sources)?.hash(&mut key);
    for arg in compiler.get_args() {
        arg.hash(&mut key);
    }
    output(Command::new("/usr/bin/xcrun").args(["swiftc", "--version"]))?.hash(&mut key);
    output(Command::new("/usr/bin/xcrun").arg("--show-sdk-build-version"))?.hash(&mut key);
    let key = format!("{:016x}", key.finish());
    let stamp = executable.with_extension("inputs");
    if executable.is_file() && fs::read_to_string(&stamp).ok().as_deref() == Some(key.as_str()) {
        return Ok(());
    }
    // A failed or interrupted compiler must never leave a valid cache stamp.
    match fs::remove_file(&stamp) {
        Ok(()) => {}
        Err(e) if e.kind() == io::ErrorKind::NotFound => {}
        Err(e) => return Err(e),
    }
    output(&mut compiler)?;
    atomic_write(&stamp, key.as_bytes(), 0o600)
}

fn restart_companion_processes() {
    let _ = Command::new("/usr/bin/pkill")
        .args([
            "-TERM",
            "-f",
            "/Contents/Helpers/(Chats|Markdown Editor).app/Contents/MacOS/",
        ])
        .status();
    let _ = Command::new("/usr/bin/pkill")
        .args(["-TERM", "-f", "hey-boss fleet companion"])
        .status();
    let _ = Command::new("/usr/bin/pkill")
        .args(["-TERM", "-f", "hey-boss issue web"])
        .status();
}

fn refresh_shared_api(binary: &Path, companion: bool, home: &Path) -> io::Result<()> {
    let api = binary.with_file_name("hey-gh");
    output(Command::new(&api).arg("install"))?;
    // Companions need a machine owner. The supervisor's PR monitor starts this
    // same service when needed; reload it when already registered.
    let registration = if cfg!(target_os = "macos") {
        home.join("Library/LaunchAgents/local.hey-gh.plist")
    } else {
        std::env::var_os("XDG_CONFIG_HOME")
            .map(PathBuf::from)
            .unwrap_or_else(|| home.join(".config"))
            .join("systemd/user/hey-gh.service")
    };
    if companion || registration.try_exists()? {
        output(user_bus::command(&api).args(["service", "restart"]))?;
    }
    Ok(())
}
fn refresh_proxy(launchctl: &Path, systemctl: &Path, home: &Path) -> io::Result<()> {
    if cfg!(target_os = "macos") {
        // The always-on installation uses a system daemon running as this user.
        // Signal its process so launchd can replace it after live requests drain.
        let system_pid = || -> io::Result<Option<i32>> {
            let state = Command::new(launchctl)
                .args(["print", "system/local.hey-proxy"])
                .output()?;
            let text = String::from_utf8_lossy(&state.stdout);
            let binary = home.join(".cargo/bin/hey-proxy");
            if !state.status.success()
                || !text
                    .lines()
                    .any(|line| line.trim() == binary.to_string_lossy())
            {
                return Ok(None);
            }
            Ok(text.lines().find_map(|line| {
                line.trim()
                    .strip_prefix("pid = ")?
                    .parse()
                    .ok()
                    .filter(|pid| *pid > 1)
            }))
        };
        if let Some(pid) = system_pid()? {
            if unsafe { libc::kill(pid, libc::SIGTERM) } != 0 {
                return Err(io::Error::last_os_error());
            }
            for _ in 0..60 {
                if system_pid()?.is_some_and(|next| next != pid) {
                    return Ok(());
                }
                std::thread::sleep(std::time::Duration::from_secs(1));
            }
            return Err(error(
                "Proxy system daemon did not restart after draining requests",
            ));
        }
        let registration = home.join("Library/LaunchAgents/com.hey-proxy.plist");
        // Match systemd: preserve a stopped or disabled proxy service.
        if registration.try_exists()?
            && Command::new(launchctl)
                .args([
                    "print",
                    &format!("gui/{}/com.hey-proxy", unsafe { libc::getuid() }),
                ])
                .output()?
                .status
                .success()
        {
            reload_registration(launchctl, &registration, "com.hey-proxy")?;
        }
    } else if user_bus::command(systemctl)
        .args(["--user", "is-active", "--quiet", "hey-proxy.service"])
        .status()
        .is_ok_and(|status| status.success())
    {
        output(user_bus::command(systemctl).args(["--user", "restart", "hey-proxy.service"]))?;
        output(user_bus::command(systemctl).args([
            "--user",
            "is-active",
            "--quiet",
            "hey-proxy.service",
        ]))?;
    }
    Ok(())
}
fn refresh_fleet_controller(binary: &Path, registration: &Path) -> io::Result<()> {
    if registration.try_exists()? {
        output(Command::new(binary).args(["fleet", "setup"]))?;
    }
    Ok(())
}
fn restart_desktop(binary: &Path) -> io::Result<()> {
    hey_boss::desktop_identity::refresh(&home()?)?;
    restart_companion_processes();
    refresh_fleet_controller(
        binary,
        &home()?.join("Library/LaunchAgents/local.hey-boss-fleet-controller.plist"),
    )?;
    restart_registered(
        Path::new("/bin/launchctl"),
        &home()?.join("Library/LaunchAgents/local.hey-boss.plist"),
        "local.hey-boss",
    )?;
    let web = home()?.join("Library/LaunchAgents/local.hey-boss.conversation-web.plist");
    if web.try_exists()? {
        // Preserve pairing/certificates while migrating the installed service command.
        output(
            Command::new("/usr/bin/plutil")
                .args(["-replace", "ProgramArguments", "-json"])
                .arg(serde_json::to_string(&serde_json::json!([
                    binary, "chat", "web"
                ]))?)
                .arg(&web),
        )?;
        restart_registered(
            Path::new("/bin/launchctl"),
            &web,
            "local.hey-boss.conversation-web",
        )?;
    }
    let connector = home()?.join("Library/LaunchAgents/local.hey-boss-companion.plist");
    if connector.try_exists()? {
        restart_registered(
            Path::new("/bin/launchctl"),
            &connector,
            "local.hey-boss-companion",
        )?;
    }
    Ok(())
}
fn restart_registered(launchctl: &Path, registration: &Path, label: &str) -> io::Result<()> {
    // Desktop/CLI packages now retain their pinned signing identity. Reuse the
    // registration so ordinary upgrades don't announce a new background item.
    let service = format!("gui/{}/{label}", unsafe { libc::getuid() });
    if Command::new(launchctl)
        .args(["kickstart", "-k", &service])
        .output()?
        .status
        .success()
    {
        return Ok(());
    }
    reload_registration(launchctl, registration, label)
}
fn reload_registration(launchctl: &Path, registration: &Path, label: &str) -> io::Result<()> {
    let domain = format!("gui/{}", unsafe { libc::getuid() });
    // Reload changed app attribution and launch constraints after an atomic update.
    // The job may already be unloaded after a failed upgrade; still bootstrap it.
    let _ = Command::new(launchctl)
        .args(["bootout", &format!("{domain}/{label}")])
        .output();
    let mut last = None;
    for delay in [0, 100, 200, 400, 800, 1000, 2000, 2000, 2000] {
        if delay > 0 {
            std::thread::sleep(std::time::Duration::from_millis(delay));
        }
        let result = Command::new(launchctl)
            .args(["bootstrap", &domain])
            .arg(registration)
            .output()?;
        if result.status.success() {
            return Ok(());
        }
        let retry = result.status.code() == Some(5);
        last = Some(result);
        if !retry {
            break;
        }
    }
    let failure = last.unwrap();
    Err(error(format!(
        "Service registration reload failed ({}): {}",
        failure.status,
        String::from_utf8_lossy(&failure.stderr)
    )))
}
fn restart_companion() -> io::Result<()> {
    restart_companion_processes();
    if cfg!(target_os = "macos") {
        hey_boss::desktop_identity::refresh(&home()?)?;
        reload_registration(
            Path::new("/bin/launchctl"),
            &home()?.join("Library/LaunchAgents/local.hey-boss-broker.plist"),
            "local.hey-boss-broker",
        )?;
    } else if user_bus::command("systemctl")
        .args([
            "--user",
            "is-active",
            "--quiet",
            "hey-boss-companion.service",
        ])
        .status()
        .is_ok_and(|s| s.success())
    {
        output(user_bus::command("systemctl").args([
            "--user",
            "restart",
            "hey-boss-companion.service",
        ]))?;
        output(user_bus::command("systemctl").args([
            "--user",
            "is-active",
            "--quiet",
            "hey-boss-companion.service",
        ]))?;
    }
    Ok(())
}
fn shortcut(binary: &Path) -> io::Result<()> {
    match symlink(
        binary
            .file_name()
            .ok_or_else(|| error("Invalid binary path"))?,
        binary.with_file_name("hb"),
    ) {
        Ok(()) => Ok(()),
        Err(e) if e.kind() == io::ErrorKind::AlreadyExists => Ok(()),
        Err(e) => Err(e),
    }
}

fn companion_bins(binary: &Path, home: &Path) -> Vec<PathBuf> {
    let mut paths = Vec::new();
    for name in ["hey-gh", "hey-proxy", "hey-airplay", "browser-lab"] {
        paths.push(binary.with_file_name(name));
        for directory in [".cargo/bin", ".local/bin"] {
            let existing = home.join(directory).join(name);
            if existing.exists() && !paths.contains(&existing) {
                paths.push(existing);
            }
        }
    }
    if shelf_enabled(home) {
        paths.push(home.join(".local/bin/g"));
    }
    paths
}

fn proxy_changed(staged: &Path, destinations: &[PathBuf]) -> bool {
    let staged_id = installed_id(staged);
    destinations
        .iter()
        .filter(|path| path.file_name() == staged.file_name())
        .any(|path| staged_id.is_none() || installed_id(path) != staged_id)
}

pub(super) fn publish(
    request: &Path,
    snapshot: &Path,
    binary: &Path,
    built: &Path,
    state: &Path,
    receipt: &Receipt,
) -> io::Result<()> {
    let companion = binary.with_file_name("hey-boss.companion").exists();
    let app = if companion { None } else { desktop_app()? };
    let skills = [".codex", ".agents", ".claude"]
        .into_iter()
        .map(|root| Ok(home()?.join(root).join("skills/hey-boss")))
        .collect::<io::Result<Vec<_>>>()?;
    publish_to(
        request,
        snapshot,
        binary,
        built,
        state,
        receipt,
        &Services {
            app,
            companion,
            skills,
            companion_bins: companion_bins(binary, &home()?),
            harvester: None,
            proxy_home: Some(home()?),
        },
        |_| Ok(()),
    )
}

struct Services {
    app: Option<PathBuf>,
    companion: bool,
    skills: Vec<PathBuf>,
    companion_bins: Vec<PathBuf>,
    harvester: Option<PathBuf>,
    proxy_home: Option<PathBuf>,
}

fn publish_to(
    request: &Path,
    snapshot: &Path,
    binary: &Path,
    built: &Path,
    state: &Path,
    receipt: &Receipt,
    services: &Services,
    mut refresh_harvester: impl FnMut(&Path) -> io::Result<()>,
) -> io::Result<()> {
    let Services {
        app,
        companion,
        skills,
        companion_bins,
        harvester,
        proxy_home,
    } = services;
    let companion = *companion;
    let has_desktop = app.is_some();
    // Most upgrades only change the CLI. Preserve the signed app and its UUID
    // unless desktop inputs changed or signature verification fails.
    let update_app = match app {
        Some(app) if !desktop_is_current(snapshot, app)? => Some(app.clone()),
        _ => None,
    };
    let app = &update_app;
    let temp = Temp::new()?;
    let staged_app = temp.0.join("Hey Boss.app");
    if app.is_some() {
        let daemon = built.with_file_name("hey-boss-daemon");
        build_desktop(snapshot, &daemon)?;
        // Packaging reads the locked sources without changing them. Keep helper
        // paths and mtimes stable so a desktop-only edit can reuse their binaries.
        output(
            Command::new("/usr/bin/swift")
                .arg(snapshot.join("package_hey_boss.swift"))
                .arg(daemon)
                .arg(&staged_app),
        )?;
        output(
            Command::new("/usr/bin/codesign")
                .args(["--verify", "--strict"])
                .arg(&staged_app),
        )?;
    }
    // A chat holds a shared lock for the entire voice session or typed reply.
    // Wait before changing live services, then exclude new sessions through rollback.
    let _conversation = if has_desktop {
        let folder = home()?.join("Library/Application Support/Hey Boss/Conversation");
        std::fs::DirBuilder::new()
            .recursive(true)
            .mode(0o700)
            .create(&folder)?;
        loop {
            queue::current(request)?;
            output(Command::new("/usr/bin/swift").arg(snapshot.join("assets/rollout-idle.swift")))?;
            let lock = conversation_lock(&folder, binary)?;
            queue::current(request)?;
            let ready = Command::new("/usr/bin/swift")
                .arg(snapshot.join("assets/rollout-idle.swift"))
                .arg("--check")
                .status()?;
            if ready.success() {
                break Some(lock);
            }
            drop(lock);
        }
    } else {
        None
    };
    queue::current(request)?;
    // Schema changes precede any service restart or binary replacement.
    output(
        Command::new(built)
            .args(["issue", "migrate", "--installation"])
            .arg(binary),
    )?;
    let backup = state.join("upgrade-backups");
    fs::create_dir_all(&backup)?;
    fs::set_permissions(&backup, fs::Permissions::from_mode(0o700))?;
    let previous = backup.join("hey-boss.previous");
    fs::copy(binary, &previous)?;
    // Destination filesystem staging makes the app swap atomic too.
    let adjacent = app.as_ref().map(|a| {
        a.with_file_name(format!(
            "{}.upgrade-new",
            a.file_name().unwrap().to_string_lossy()
        ))
    });
    let app_backup = app.as_ref().map(|a| {
        a.with_file_name(format!(
            "{}.upgrade-previous",
            a.file_name().unwrap().to_string_lossy()
        ))
    });
    if adjacent.as_ref().is_some_and(|p| p.exists())
        || app_backup.as_ref().is_some_and(|p| p.exists())
    {
        return Err(error(
            "Desktop staging or rollback already exists; inspect it before retrying",
        ));
    }
    if let Some(adjacent) = &adjacent {
        copy_tree(&staged_app, adjacent)?;
    }
    let mut companion_backups = Vec::new();
    for (index, destination) in companion_bins.iter().enumerate() {
        let saved = if destination.exists() {
            let saved = backup.join(format!("companion.{index}.previous"));
            fs::copy(destination, &saved)?;
            Some(saved)
        } else {
            None
        };
        companion_backups.push((destination, saved));
    }
    let restart_proxy =
        proxy_home.is_some() && proxy_changed(&built.with_file_name("hey-proxy"), companion_bins);
    let mut proxy_refresh_attempted = false;
    let mut replaced_app = false;
    let mut replaced_binary = false;
    let result = (|| -> io::Result<()> {
        atomic_copy(built, binary, 0o755)?;
        replaced_binary = true;
        for destination in companion_bins {
            atomic_copy(
                &built.with_file_name(
                    destination
                        .file_name()
                        .ok_or_else(|| error("Invalid companion binary path"))?,
                ),
                destination,
                0o755,
            )?;
        }
        if let (Some(app), Some(adjacent), Some(app_backup)) = (&app, &adjacent, &app_backup) {
            fs::rename(app, app_backup)?;
            if let Err(e) = fs::rename(adjacent, app) {
                fs::rename(app_backup, app)?;
                return Err(e);
            }
            replaced_app = true;
        }
        if has_desktop {
            restart_desktop(binary)?;
            let mut healthy = false;
            for _ in 0..10 {
                if output(Command::new(binary).args(["overview", "--json"])).is_ok() {
                    healthy = true;
                    break;
                }
                std::thread::sleep(std::time::Duration::from_secs(1));
            }
            if !healthy {
                return Err(error("Desktop failed health verification"));
            }
        } else if companion {
            restart_companion()?;
        }
        if installed_id(binary).as_deref() != Some(&receipt.source.build) {
            return Err(error("Installed CLI failed build verification"));
        }
        for shelf in companion_bins
            .iter()
            .filter(|p| p.file_name().is_some_and(|n| n == "g"))
        {
            if receipt.source.shelf.is_none() || installed_id(shelf) != receipt.source.shelf {
                return Err(error("Installed shelf failed build verification"));
            }
        }
        shortcut(binary)?;
        output(Command::new(binary).args(["secrets", "install"]))?;
        let browser = binary.with_file_name("browser-lab");
        if companion_bins.contains(&browser) {
            output(Command::new(&browser).arg("install-skill"))?;
            output(Command::new(&browser).arg("refresh"))?;
        }
        // The running updater can be older than the staged skill bundle.
        let skill_source = snapshot.join("skills/hey-boss");
        let mut skill_files = Vec::new();
        if !skills.is_empty() {
            collect(&skill_source, &skill_source, &mut skill_files)?;
            skill_files.sort_by_key(|path| path == Path::new("SKILL.md"));
        }
        for skill in skills {
            for relative in &skill_files {
                atomic_copy(&skill_source.join(relative), &skill.join(relative), 0o644)?;
            }
        }
        if let Some(harvester) = harvester {
            refresh_harvester(harvester)?;
        }
        // CLI-only supervisors also replace hey-gh. Its registered owner must
        // reload before this installation can be reported as successful.
        if companion_bins.contains(&binary.with_file_name("hey-gh")) {
            refresh_shared_api(binary, companion, &home()?)?;
        }
        if let Some(proxy_home) = proxy_home
            && restart_proxy
        {
            proxy_refresh_attempted = true;
            refresh_proxy(
                Path::new("/bin/launchctl"),
                Path::new("systemctl"),
                proxy_home,
            )?;
        }
        // The durable receipt is the last publication step. Failed installations
        // leave the previous generation authoritative.
        write_json(&state.join("upgrade-receipt.json"), receipt)
    })();
    if let Err(e) = result {
        for (destination, saved) in companion_backups {
            if let Some(saved) = saved {
                atomic_copy(&saved, destination, 0o755)?;
            } else if destination.exists() {
                fs::remove_file(destination)?;
            }
        }
        if replaced_binary {
            atomic_copy(&previous, binary, 0o755)?;
        }
        if replaced_app {
            let app = app.as_ref().unwrap();
            fs::remove_dir_all(app)?;
            fs::rename(app_backup.as_ref().unwrap(), app)?;
            let _ = restart_desktop(binary);
        } else if has_desktop && replaced_binary {
            let _ = restart_desktop(binary);
        } else if companion && replaced_binary {
            let _ = restart_companion();
        }
        if let Some(adjacent) = adjacent
            && adjacent.exists()
        {
            let _ = fs::remove_dir_all(adjacent);
        }
        if proxy_refresh_attempted && let Some(proxy_home) = proxy_home {
            let _ = refresh_proxy(
                Path::new("/bin/launchctl"),
                Path::new("systemctl"),
                proxy_home,
            );
        }
        if replaced_binary
            && let Some(harvester) = harvester
            && let Err(rollback) = refresh_harvester(harvester)
        {
            return Err(error(format!(
                "{e}; binaries restored but harvester schedule recovery failed: {rollback}"
            )));
        }
        return Err(e);
    }
    if let Some(app_backup) = app_backup {
        fs::remove_dir_all(app_backup)?;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn superseded_queue_request_cannot_publish_from_the_shared_build_tree() {
        let temp = Temp::new().unwrap();
        let request = temp.0.join("old");
        fs::write(request.with_extension("request.json"), "{}").unwrap();
        fs::write(temp.0.join("latest"), "new").unwrap();
        let result = publish_to(
            &request,
            &temp.0.join("source"),
            &temp.0.join("bin"),
            &temp.0.join("built"),
            &temp.0,
            &receipt(),
            &Services {
                app: None,
                companion: false,
                skills: vec![],
                companion_bins: vec![],
                harvester: None,
                proxy_home: None,
            },
            |_| unreachable!(),
        );
        assert!(result.unwrap_err().to_string().contains("superseded"));
    }

    #[test]
    fn conversation_upgrade_waits_for_every_session() {
        use std::{os::unix::net::UnixListener, sync::mpsc, thread, time::Duration};
        let temp = Temp::new().unwrap();
        let binary = temp.0.join("hey-boss");
        fs::write(
            binary.with_file_name("hey-boss.state"),
            temp.0.to_str().unwrap(),
        )
        .unwrap();
        let listener = UnixListener::bind(temp.0.join("daemon.sock")).unwrap();
        let shared = || {
            let file = fs::OpenOptions::new()
                .create(true)
                .append(true)
                .open(temp.0.join("upgrade.lock"))
                .unwrap();
            assert_eq!(unsafe { libc::flock(file.as_raw_fd(), libc::LOCK_SH) }, 0);
            file
        };
        let first = shared();
        let second = shared();
        let (done, completed) = mpsc::channel();
        let folder = temp.0.clone();
        let waiting = thread::spawn(move || {
            let _lock = conversation_lock(&folder, &binary).unwrap();
            done.send(()).unwrap();
        });
        let (mut socket, _) = listener.accept().unwrap();
        let request: serde_json::Value = serde_json::from_reader(&socket).unwrap();
        assert_eq!(request["command"], "chat_sessions");
        serde_json::to_writer(
            &mut socket,
            &serde_json::json!({"status":"ok", "sessions":[
                {"id":"first", "source":"phone", "message":"Listening paused"},
                {"id":"second", "source":"desktop", "message":"Thinking…"}
            ]}),
        )
        .unwrap();
        drop(socket);
        assert!(completed.recv_timeout(Duration::from_millis(30)).is_err());
        drop(first);
        assert!(completed.recv_timeout(Duration::from_millis(30)).is_err());
        drop(second);
        completed.recv_timeout(Duration::from_secs(2)).unwrap();
        waiting.join().unwrap();
        // An old lock file with no holders must never be mistaken for a session.
        drop(conversation_lock(&temp.0, &temp.0.join("missing-cli")).unwrap());
    }
    #[cfg(target_os = "macos")]
    #[test]
    fn desktop_compiler_cache_tracks_sources_and_recovers_after_failure() {
        let temp = Temp::new().unwrap();
        let shared = temp.0.join("packages/hey-talk/Sources/TalkCore");
        fs::create_dir_all(&shared).unwrap();
        for name in ["Core.swift", "Transport.swift", "Transcription.swift"] {
            fs::write(shared.join(name), "// Shared source\n").unwrap();
        }
        let source = temp.0.join("hey_boss_daemon.swift");
        let executable = temp.0.join("daemon");
        let first = "@main struct App { static func main() { print(\"first\") } }";
        fs::write(&source, first).unwrap();
        build_desktop(&temp.0, &executable).unwrap();
        let modified = fs::metadata(&executable).unwrap().modified().unwrap();
        fs::write(temp.0.join("conversation.md"), "changed prompt").unwrap();
        build_desktop(&temp.0, &executable).unwrap();
        assert_eq!(
            fs::metadata(&executable).unwrap().modified().unwrap(),
            modified
        );
        fs::write(
            shared.join("Transcription.swift"),
            "func sharedRevision() -> Int { 2 }\n",
        )
        .unwrap();
        build_desktop(&temp.0, &executable).unwrap();
        assert_ne!(
            fs::metadata(&executable).unwrap().modified().unwrap(),
            modified
        );
        fs::write(&source, first.replace("first", "other")).unwrap();
        fs::File::open(&source)
            .unwrap()
            .set_modified(SystemTime::UNIX_EPOCH)
            .unwrap();
        build_desktop(&temp.0, &executable).unwrap();
        assert_eq!(output(&mut Command::new(&executable)).unwrap(), b"other\n");
        fs::write(&source, "invalid Swift").unwrap();
        assert!(build_desktop(&temp.0, &executable).is_err());
        assert!(!executable.with_extension("inputs").exists());
        fs::write(&source, first).unwrap();
        build_desktop(&temp.0, &executable).unwrap();
        assert_eq!(output(&mut Command::new(&executable)).unwrap(), b"first\n");
    }
    #[cfg(target_os = "macos")]
    #[test]
    fn desktop_check_errors_do_not_authorize_app_replacement() {
        let temp = Temp::new().unwrap();
        for code in [0, 3, 1] {
            fs::write(
                temp.0.join("package_hey_boss.swift"),
                format!("import Foundation\nexit({code})\n"),
            )
            .unwrap();
            let result = desktop_is_current(&temp.0, Path::new("unused.app"));
            match code {
                0 => assert!(result.unwrap()),
                3 => assert!(!result.unwrap()),
                _ => assert!(
                    result
                        .unwrap_err()
                        .to_string()
                        .contains("Could not check desktop build")
                ),
            }
        }
    }
    #[test]
    fn proxy_refresh_depends_on_proxy_build_in_every_install_location() {
        let temp = Temp::new().unwrap();
        let built = temp.0.join("staged/hey-proxy");
        let paths = vec![
            temp.0.join("bin/hey-gh"),
            temp.0.join("cargo/hey-proxy"),
            temp.0.join("local/hey-proxy"),
        ];
        script(&built, "echo 'hey-proxy (build 0123456789abcdef)'");
        for path in &paths[1..] {
            // Different bundle bytes, identical service code.
            script(
                path,
                "echo 'hey-proxy (build 0123456789abcdef)' # previous bundle",
            );
        }
        assert!(!proxy_changed(&built, &paths));
        for version in ["(build 1123456789abcdef)", "0.1.0"] {
            script(&paths[2], &format!("echo 'hey-proxy {version}'"));
            assert!(proxy_changed(&built, &paths));
        }
        fs::remove_file(&paths[2]).unwrap();
        assert!(proxy_changed(&built, &paths));
    }
    #[test]
    fn proxy_upgrade_only_restarts_managed_service() {
        let temp = Temp::new().unwrap();
        let launchctl = temp.0.join("launchctl");
        let systemctl = temp.0.join("systemctl");
        let calls = temp.0.join("calls");
        script(
            &launchctl,
            &format!(
                "echo \"launchctl $*\" >> '{}'; if [ \"$2\" = system/local.hey-proxy ]; then exit 113; fi; if [ \"$1\" = print ] && [ ! -f '{}/active' ]; then exit 113; fi",
                calls.display(),
                temp.0.display()
            ),
        );
        script(
            &systemctl,
            &format!(
                "if [ \"$2\" = is-active ] && [ ! -f '{}/active' ]; then exit 3; fi; echo \"systemctl $*\" >> '{}'",
                temp.0.display(),
                calls.display()
            ),
        );
        refresh_proxy(&launchctl, &systemctl, &temp.0).unwrap();
        assert!(
            !fs::read_to_string(&calls)
                .unwrap_or_default()
                .contains("restart")
        );
        #[cfg(target_os = "macos")]
        {
            let registration = temp.0.join("Library/LaunchAgents/com.hey-proxy.plist");
            fs::create_dir_all(registration.parent().unwrap()).unwrap();
            fs::write(&registration, "managed proxy").unwrap();
            refresh_proxy(&launchctl, &systemctl, &temp.0).unwrap();
            let logged = fs::read_to_string(&calls).unwrap_or_default();
            assert!(
                !logged.contains("bootout") && !logged.contains("bootstrap"),
                "{logged}"
            );
            fs::write(temp.0.join("active"), "").unwrap();
            refresh_proxy(&launchctl, &systemctl, &temp.0).unwrap();
            let logged = fs::read_to_string(&calls).unwrap();
            assert!(logged.contains("bootout") && logged.contains("bootstrap"));
        }
    }
    #[test]
    #[cfg(target_os = "macos")]
    fn proxy_upgrade_restarts_user_owned_system_daemon() {
        let temp = Temp::new().unwrap();
        let launchctl = temp.0.join("launchctl");
        let mut daemon = Command::new("sleep")
            .arg("60")
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
            .unwrap();
        script(
            &launchctl,
            &format!(
                "test \"$*\" = 'print system/local.hey-proxy' || exit 12\necho '{}/.cargo/bin/hey-proxy'\nif kill -0 {} 2>/dev/null; then echo 'pid = {}'; else echo \"pid = $$\"; fi",
                temp.0.display(),
                daemon.id(),
                daemon.id()
            ),
        );
        // Reap the old process so the fake service manager observes its exit.
        let reaper = std::thread::spawn(move || daemon.wait().unwrap());
        let result = refresh_proxy(&launchctl, Path::new("unused-systemctl"), &temp.0);
        assert!(!reaper.join().unwrap().success());
        result.unwrap();
    }
    #[test]
    fn shared_api_upgrade_only_restarts_managed_owners() {
        let temp = Temp::new().unwrap();
        let binary = temp.0.join("hey-boss");
        let calls = temp.0.join("calls");
        script(
            &binary.with_file_name("hey-gh"),
            &format!("echo \"$*\" >> '{}'", calls.display()),
        );
        refresh_shared_api(&binary, false, &temp.0).unwrap();
        assert_eq!(fs::read_to_string(&calls).unwrap(), "install\n");
        fs::write(&calls, "").unwrap();
        refresh_shared_api(&binary, true, &temp.0).unwrap();
        assert_eq!(
            fs::read_to_string(&calls).unwrap(),
            "install\nservice restart\n"
        );
        #[cfg(target_os = "macos")]
        {
            let registration = temp.0.join("Library/LaunchAgents/local.hey-gh.plist");
            fs::create_dir_all(registration.parent().unwrap()).unwrap();
            fs::write(&registration, "managed supervisor").unwrap();
            fs::write(&calls, "").unwrap();
            refresh_shared_api(&binary, false, &temp.0).unwrap();
            assert_eq!(
                fs::read_to_string(&calls).unwrap(),
                "install\nservice restart\n"
            );
        }
    }

    #[test]
    fn cli_supervisor_refreshes_shared_api_before_publishing_receipt() {
        for fail_install in [false, true] {
            let temp = Temp::new().unwrap();
            let bin = temp.0.join("installed/hey-boss");
            let built = temp.0.join("built/hey-boss");
            let api = bin.with_file_name("hey-gh");
            let state = temp.0.join("state");
            let receipt_path = state.join("upgrade-receipt.json");
            let calls = temp.0.join("api-calls");
            fs::create_dir_all(&state).unwrap();
            fs::write(&receipt_path, "old-receipt").unwrap();
            script(&bin, "echo previous");
            script(&api, "echo previous-api");
            script(
                &built,
                "if [ \"$1\" = --version ]; then echo 'hey-boss (build 1234567890abcdef)'; fi",
            );
            script(
                &built.with_file_name("hey-gh"),
                &format!(
                    "test \"$(cat '{}')\" = old-receipt || exit 19\necho \"$*\" >> '{}'\nif test '{}' = true; then echo api-install-failed >&2; exit 61; fi",
                    receipt_path.display(),
                    calls.display(),
                    fail_install
                ),
            );
            let result = publish_to(
                &temp.0,
                &temp.0,
                &bin,
                &built,
                &state,
                &receipt(),
                &Services {
                    app: None,
                    companion: false,
                    companion_bins: vec![api.clone()],
                    skills: Vec::new(),
                    harvester: None,
                    proxy_home: None,
                },
                |_| panic!("No harvester schedule in this fixture"),
            );
            let calls = fs::read_to_string(&calls).unwrap_or_default();
            assert!(
                calls.starts_with("install\n"),
                "CLI supervisor skipped API refresh"
            );
            if fail_install {
                assert!(
                    result
                        .unwrap_err()
                        .to_string()
                        .contains("api-install-failed")
                );
                assert_eq!(fs::read_to_string(&receipt_path).unwrap(), "old-receipt");
                assert_eq!(
                    fs::read_to_string(&bin).unwrap(),
                    "#!/bin/sh\necho previous\n"
                );
                assert_eq!(
                    fs::read_to_string(&api).unwrap(),
                    "#!/bin/sh\necho previous-api\n"
                );
            } else {
                result.unwrap();
                assert_eq!(json::<Receipt>(&receipt_path).unwrap(), receipt());
            }
        }
    }
    #[test]
    fn macos_binary_replacement_reloads_registration_and_propagates_bootstrap_errors() {
        for label in ["local.hey-boss", "local.hey-boss-broker"] {
            for failure in ["none", "temporary", "permanent"] {
                let temp = Temp::new().unwrap();
                let launchctl = temp.0.join("launchctl test");
                let registration = launchctl.with_extension("plist");
                fs::write(&registration, "existing registration").unwrap();
                let domain = format!("gui/{}", unsafe { libc::getuid() });
                script(
                    &launchctl,
                    &format!(
                        r#"
case "$1" in
  bootout)
    test "$#" = 2 && test "$2" = '{domain}/{label}' || exit 19
    echo bootout >> "$0.calls"
    exit 113;;
  bootstrap)
    test "$#" = 3 && test "$2" = '{domain}' && test "$3" = "$0.plist" || exit 19
    test -f "$0.calls" || exit 20
    echo bootstrap >> "$0.calls"
    if test '{failure}' = permanent; then echo denied >&2; exit 77; fi
    if test '{failure}' = temporary && ! test -f "$0.retried"; then touch "$0.retried"; exit 5; fi;;
  *) echo obsolete-kickstart >&2; exit 21;;
esac
"#
                    ),
                );
                let result = reload_registration(&launchctl, &registration, label);
                if failure == "permanent" {
                    assert!(result.unwrap_err().to_string().contains("denied"));
                } else {
                    result.unwrap();
                }
                let calls = fs::read_to_string(launchctl.with_extension("calls")).unwrap();
                assert_eq!(
                    calls,
                    if failure == "temporary" {
                        "bootout\nbootstrap\nbootstrap\n"
                    } else {
                        "bootout\nbootstrap\n"
                    }
                );
                assert_eq!(
                    fs::read_to_string(&registration).unwrap(),
                    "existing registration"
                );
            }
        }
    }

    #[test]
    fn ordinary_desktop_restart_keeps_the_background_registration() {
        let temp = Temp::new().unwrap();
        let launchctl = temp.0.join("launchctl");
        script(
            &launchctl,
            "test \"$1\" = kickstart && test \"$2\" = -k || exit 19\necho restart >> \"$0.calls\"",
        );
        restart_registered(&launchctl, &temp.0.join("service.plist"), "local.hey-boss").unwrap();
        assert_eq!(
            fs::read_to_string(launchctl.with_extension("calls")).unwrap(),
            "restart\n"
        );
    }

    #[test]
    fn existing_standalone_companions_follow_package_upgrades_without_duplicates() {
        let temp = Temp::new().unwrap();
        let home = temp.0.join("home");
        let standalone = home.join(".local/bin/hey-proxy");
        script(&standalone, "echo standalone");
        let homebrew = temp.0.join("homebrew/bin/hey-boss");
        let destinations = companion_bins(&homebrew, &home);
        assert!(!destinations.contains(&homebrew.with_file_name("hey-harvester")));
        assert!(!destinations.contains(&home.join(".local/bin/hey-harvester")));
        assert!(destinations.contains(&homebrew.with_file_name("hey-proxy")));
        assert!(
            destinations.contains(&standalone),
            "existing public companion must be upgraded"
        );
        assert!(
            !destinations.contains(&home.join(".local/bin/hey-gh")),
            "do not create previously absent alternate installations"
        );
        let shelf = home.join(".local/bin/g");
        assert!(!destinations.contains(&shelf));
        let marker = home.join(".config/hey-boss/git-shelf");
        fs::create_dir_all(marker.parent().unwrap()).unwrap();
        fs::write(marker, "").unwrap();
        assert!(companion_bins(&homebrew, &home).contains(&shelf));
        let local_installation = companion_bins(&home.join(".local/bin/hey-boss"), &home);
        assert_eq!(
            local_installation
                .iter()
                .filter(|p| *p == &standalone)
                .count(),
            1
        );
    }

    fn script(path: &Path, body: &str) {
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        fs::write(path, format!("#!/bin/sh\n{body}\n")).unwrap();
        fs::set_permissions(path, fs::Permissions::from_mode(0o755)).unwrap();
    }
    #[test]
    fn controller_refresh_requires_an_existing_registration_and_propagates_failure() {
        let temp = Temp::new().unwrap();
        let binary = temp.0.join("installed/hey-boss");
        let registration = temp.0.join("controller.plist");
        // A desktop installation without fleet setup must not start a controller.
        refresh_fleet_controller(&binary, &registration).unwrap();
        fs::write(&registration, "existing managed registration").unwrap();
        script(&binary, "echo controller-reload-failed >&2; exit 17");
        assert!(
            refresh_fleet_controller(&binary, &registration)
                .unwrap_err()
                .to_string()
                .contains("controller-reload-failed")
        );
        // Use the newly installed CLI's setup path so launchd reads its current
        // definition; kickstart alone keeps launchd's old cached ProcessType.
        script(
            &binary,
            "test \"$#\" = 2 && test \"$1\" = fleet && test \"$2\" = setup",
        );
        refresh_fleet_controller(&binary, &registration).unwrap();
    }
    fn receipt() -> Receipt {
        Receipt {
            generation: 2,
            source: Source {
                shelf: None,
                kind: "main".into(),
                repository: Some("repo".into()),
                commit: Some("commit".into()),
                ancestors: Vec::new(),
                build: "1234567890abcdef".into(),
            },
            installed_at: 1,
        }
    }
    #[test]
    fn migration_failure_preserves_binary_and_receipt() {
        let temp = Temp::new().unwrap();
        let bin = temp.0.join("installed/hey-boss");
        let built = temp.0.join("built");
        script(&bin, "echo previous");
        script(&built, "echo migration-failed >&2; exit 1");
        script(&built.with_file_name("hey-gh"), "echo new-hey-gh");
        script(
            &built.with_file_name("hey-harvester"),
            "echo new-hey-harvester",
        );
        script(&bin.with_file_name("hey-gh"), "echo old-hey-gh");
        script(
            &bin.with_file_name("hey-harvester"),
            "echo old-hey-harvester",
        );
        let original = fs::read(&bin).unwrap();
        let state = temp.0.join("state");
        fs::create_dir(&state).unwrap();
        fs::write(state.join("upgrade-receipt.json"), "old-receipt").unwrap();
        let result = publish_to(
            &temp.0,
            &temp.0,
            &bin,
            &built,
            &state,
            &receipt(),
            &Services {
                app: None,
                companion: false,
                companion_bins: vec![],
                harvester: None,
                proxy_home: None,
                skills: Vec::new(),
            },
            |_| panic!("No harvester schedule in this fixture"),
        );
        assert!(result.unwrap_err().to_string().contains("migration-failed"));
        assert_eq!(fs::read(&bin).unwrap(), original);
        assert_eq!(
            fs::read_to_string(bin.with_file_name("hey-harvester")).unwrap(),
            "#!/bin/sh\necho old-hey-harvester\n"
        );
        assert_eq!(
            fs::read_to_string(bin.with_file_name("hey-gh")).unwrap(),
            "#!/bin/sh\necho old-hey-gh\n"
        );
        assert_eq!(
            fs::read_to_string(state.join("upgrade-receipt.json")).unwrap(),
            "old-receipt"
        );
    }
    #[test]
    fn post_install_failure_rolls_back_binary_without_publishing_new_generation() {
        let temp = Temp::new().unwrap();
        let bin = temp.0.join("installed/hey-boss");
        let built = temp.0.join("built");
        script(&bin, "echo previous");
        script(
            &built,
            "if [ \"$1\" = --version ]; then echo 'hey-boss (build 0000000000000000)'; fi; exit 0",
        );
        script(&built.with_file_name("hey-gh"), "echo new-hey-gh");
        script(
            &built.with_file_name("hey-harvester"),
            "echo new-hey-harvester",
        );
        script(&bin.with_file_name("hey-gh"), "echo old-hey-gh");
        script(
            &bin.with_file_name("hey-harvester"),
            "echo old-hey-harvester",
        );
        script(&built.with_file_name("g"), "echo staged-shelf");
        script(&bin.with_file_name("g"), "echo old-shelf");
        let original_shelf = fs::read(bin.with_file_name("g")).unwrap();
        let original = fs::read(&bin).unwrap();
        let state = temp.0.join("state");
        fs::create_dir(&state).unwrap();
        fs::write(state.join("upgrade-receipt.json"), "old-receipt").unwrap();
        let result = publish_to(
            &temp.0,
            &temp.0,
            &bin,
            &built,
            &state,
            &receipt(),
            &Services {
                app: None,
                companion: false,
                companion_bins: vec![
                    bin.with_file_name("g"),
                    bin.with_file_name("hey-gh"),
                    bin.with_file_name("hey-harvester"),
                ],
                skills: Vec::new(),
                harvester: None,
                proxy_home: None,
            },
            |_| panic!("No harvester schedule in this fixture"),
        );
        assert!(
            result
                .unwrap_err()
                .to_string()
                .contains("build verification")
        );
        assert_eq!(
            fs::read_to_string(bin.with_file_name("hey-harvester")).unwrap(),
            "#!/bin/sh\necho old-hey-harvester\n"
        );
        assert_eq!(fs::read(&bin).unwrap(), original);
        assert_eq!(fs::read(bin.with_file_name("g")).unwrap(), original_shelf);
        assert_eq!(
            fs::read_to_string(bin.with_file_name("hey-gh")).unwrap(),
            "#!/bin/sh\necho old-hey-gh\n"
        );
        assert_eq!(
            fs::read_to_string(state.join("upgrade-receipt.json")).unwrap(),
            "old-receipt"
        );
    }
    #[test]
    fn harvester_schedule_refresh_precedes_receipt_and_failure_rolls_back() {
        for failure in ["none", "refresh", "receipt", "recovery"] {
            let temp = Temp::new().unwrap();
            let bin = temp.0.join("installed/hey-boss");
            let built = temp.0.join("built/hey-boss");
            let harvester = bin.with_file_name("hey-harvester");
            script(&bin, "echo previous");
            script(&harvester, "echo previous-harvester");
            script(
                &built,
                "if [ \"$1\" = --version ]; then echo 'hey-boss (build 1234567890abcdef)'; fi",
            );
            script(&built.with_file_name("hey-harvester"), "echo new-harvester");
            let state = temp.0.join("state");
            fs::create_dir_all(&state).unwrap();
            fs::write(state.join("upgrade-receipt.json"), "old-receipt").unwrap();
            let mut registrations = Vec::new();
            let result = publish_to(
                &temp.0,
                &temp.0,
                &bin,
                &built,
                &state,
                &receipt(),
                &Services {
                    app: None,
                    companion: false,
                    companion_bins: vec![harvester.clone()],
                    skills: Vec::new(),
                    harvester: Some(harvester.clone()),
                    proxy_home: None,
                },
                |path| {
                    assert_eq!(path, harvester);
                    registrations.push(fs::read_to_string(path).unwrap());
                    if registrations.len() == 1 {
                        assert_eq!(
                            fs::read_to_string(state.join("upgrade-receipt.json")).unwrap(),
                            "old-receipt"
                        );
                        if failure == "receipt" {
                            fs::remove_file(state.join("upgrade-receipt.json")).unwrap();
                            fs::create_dir(state.join("upgrade-receipt.json")).unwrap();
                        }
                        if matches!(failure, "refresh" | "recovery") {
                            return Err(error("registration failed"));
                        }
                    } else if failure == "recovery" {
                        return Err(error("recovery failed"));
                    }
                    Ok(())
                },
            );
            assert_eq!(
                registrations.first().map(String::as_str),
                Some("#!/bin/sh\necho new-harvester\n"),
                "The new binary must be registered before publication"
            );
            if failure != "none" {
                let error = result.unwrap_err().to_string();
                if failure == "recovery" {
                    assert!(error.contains("registration failed"));
                    assert!(error.contains("schedule recovery failed: recovery failed"));
                }
                if failure != "receipt" {
                    assert_eq!(
                        fs::read_to_string(state.join("upgrade-receipt.json")).unwrap(),
                        "old-receipt"
                    );
                }
                assert_eq!(registrations.len(), 2);
                assert_eq!(registrations[1], "#!/bin/sh\necho previous-harvester\n");
                assert_eq!(
                    fs::read_to_string(&harvester).unwrap(),
                    "#!/bin/sh\necho previous-harvester\n"
                );
                assert_eq!(
                    fs::read_to_string(&bin).unwrap(),
                    "#!/bin/sh\necho previous\n"
                );
            } else {
                result.unwrap();
                assert_eq!(registrations.len(), 1);
                assert_eq!(
                    json::<Receipt>(&state.join("upgrade-receipt.json")).unwrap(),
                    receipt()
                );
            }
        }
    }

    #[test]
    fn successful_install_publishes_verified_receipt_shortcut_and_skill() {
        let temp = Temp::new().unwrap();
        let bin = temp.0.join("installed/hey-boss");
        let built = temp.0.join("built");
        script(&bin, "echo previous");
        script(
            &built,
            "if [ \"$1\" = --version ]; then echo 'hey-boss (build 1234567890abcdef)'; fi; exit 0",
        );
        script(&built.with_file_name("hey-gh"), "echo new-hey-gh");
        script(
            &built.with_file_name("hey-harvester"),
            "echo new-hey-harvester",
        );
        for (relative, _) in hey_boss::skill::FILES {
            let source = temp.0.join("skills/hey-boss").join(relative);
            fs::create_dir_all(source.parent().unwrap()).unwrap();
            fs::write(source, format!("staged {relative}")).unwrap();
        }
        fs::write(
            temp.0.join("skills/hey-boss/references/new-workflow.md"),
            "New in this release",
        )
        .unwrap();
        let skill = temp.0.join("deployed");
        let state = temp.0.join("state");
        publish_to(
            &temp.0,
            &temp.0,
            &bin,
            &built,
            &state,
            &receipt(),
            &Services {
                app: None,
                companion: false,
                companion_bins: vec![
                    bin.with_file_name("hey-gh"),
                    bin.with_file_name("hey-harvester"),
                ],
                skills: vec![skill.clone()],
                harvester: None,
                proxy_home: None,
            },
            |_| panic!("No harvester schedule in this fixture"),
        )
        .unwrap();
        assert_eq!(
            json::<Receipt>(&state.join("upgrade-receipt.json")).unwrap(),
            receipt()
        );
        assert_eq!(installed_id(&bin).as_deref(), Some("1234567890abcdef"));
        assert_eq!(
            fs::read_link(bin.with_file_name("hb")).unwrap(),
            PathBuf::from("hey-boss")
        );
        for (relative, _) in hey_boss::skill::FILES {
            assert_eq!(
                fs::read_to_string(skill.join(relative)).unwrap(),
                format!("staged {relative}")
            );
        }
        assert_eq!(
            fs::read_to_string(skill.join("references/new-workflow.md")).unwrap(),
            "New in this release"
        );
        assert_eq!(
            fs::read_to_string(bin.with_file_name("hey-harvester")).unwrap(),
            "#!/bin/sh\necho new-hey-harvester\n"
        );
        assert_eq!(
            fs::read_to_string(bin.with_file_name("hey-gh")).unwrap(),
            "#!/bin/sh\necho new-hey-gh\n"
        );
    }
}
