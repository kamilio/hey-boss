//! Durable macOS rollout requests. launchd survives the requesting terminal and reboots.
use super::*;

#[derive(Serialize, Deserialize)]
struct Request {
    options: Options,
    binary: PathBuf,
    source: Source,
    root: PathBuf,
}
fn directory() -> io::Result<PathBuf> {
    Ok(state()?.join("upgrade-queue"))
}

pub(super) fn enqueue(options: &Options, binary: &Path) -> io::Result<()> {
    let folder = directory()?;
    fs::create_dir_all(&folder)?;
    fs::set_permissions(&folder, fs::Permissions::from_mode(0o700))?;
    let staged = Temp::new_in(&folder)?;
    let (source, root) = snapshot(options, &staged.0)?;
    let mut queued = options.clone();
    queued.wait = true;
    queued.json = true;
    write_json(
        &staged.0.with_extension("request.json"),
        &Request {
            options: queued,
            binary: binary.to_owned(),
            source: source.clone(),
            root,
        },
    )?;
    let _lock = InstallLock::acquire(&folder)?;
    atomic_copy(&std::env::current_exe()?, &folder.join("runner"), 0o700)?;
    let job = staged.0.clone();
    let id = job.file_name().unwrap().to_string_lossy().into_owned();
    let previous = fs::read_to_string(folder.join("pending")).ok();
    // Publish a complete immutable snapshot before registering/waking the worker.
    atomic_write(&folder.join("latest"), id.as_bytes(), 0o600)?;
    atomic_write(&folder.join("pending"), id.as_bytes(), 0o600)?;
    std::mem::forget(staged);
    if let Some(previous) =
        previous.filter(|id| Some(id) != fs::read_to_string(folder.join("running")).ok().as_ref())
    {
        let previous = folder.join(previous);
        fs::remove_file(previous.with_extension("request.json"))?;
        fs::remove_dir_all(previous)?;
    }
    register(&folder)?;
    if options.json {
        println!(
            "{}",
            serde_json::json!({"status":"queued", "build":source.build, "queue":folder})
        );
    } else {
        println!(
            "Queued {}. Updates wait for desktop use and active conversations to finish.\nStatus: {}",
            source.build,
            folder.join("result.json").display()
        );
    }
    Ok(())
}

fn register(folder: &Path) -> io::Result<()> {
    let label = "local.hey-boss.rollout";
    let registration = home()?.join(format!("Library/LaunchAgents/{label}.plist"));
    let escape = |p: PathBuf| html_escape::encode_text(&p.to_string_lossy()).into_owned();
    let plist = format!(
        "<?xml version=\"1.0\"?><plist version=\"1.0\"><dict><key>Label</key><string>{label}</string><key>ProgramArguments</key><array><string>{}</string><string>upgrade</string><string>--drain-queue</string></array><key>RunAtLoad</key><true/><key>StartInterval</key><integer>30</integer><key>ProcessType</key><string>Background</string><key>EnvironmentVariables</key><dict><key>PATH</key><string>{}/.cargo/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin</string><key>TMPDIR</key><string>{}</string></dict><key>StandardOutPath</key><string>{}</string><key>StandardErrorPath</key><string>{}</string><key>AssociatedBundleIdentifiers</key><array><string>local.hey-boss.desktop</string></array></dict></plist>",
        escape(folder.join("runner")),
        escape(home()?),
        escape(folder.to_owned()),
        escape(folder.join("rollout.log")),
        escape(folder.join("rollout.log"))
    );
    if fs::read(&registration).ok().as_deref() != Some(plist.as_bytes()) {
        atomic_write(&registration, plist.as_bytes(), 0o600)?;
    }
    let domain = format!("gui/{}", unsafe { libc::getuid() });
    let loaded = Command::new("/bin/launchctl")
        .args(["print", &format!("{domain}/{label}")])
        .output()?
        .status
        .success();
    if !loaded {
        output(
            Command::new("/bin/launchctl")
                .args(["bootstrap", &domain])
                .arg(registration),
        )?;
    }
    Ok(())
}

pub(super) fn current(snapshot: &Path) -> io::Result<()> {
    // Queue metadata stays outside the source archive sent to SSH hosts.
    if !snapshot.with_extension("request.json").is_file() {
        return Ok(());
    }
    let folder = snapshot
        .parent()
        .ok_or_else(|| error("Missing queue directory"))?;
    if fs::read_to_string(folder.join("latest"))? != snapshot.file_name().unwrap().to_string_lossy()
    {
        return Err(error("Queued update superseded by a newer request"));
    }
    Ok(())
}

pub(super) fn drain() -> io::Result<()> {
    let folder = directory()?;
    let _worker = InstallLock::acquire(&folder.join("worker"))?;
    loop {
        let id = {
            let _lock = InstallLock::acquire(&folder)?;
            if let Ok(id) = fs::read_to_string(folder.join("running")) {
                id
            } else if let Ok(id) = fs::read_to_string(folder.join("pending")) {
                fs::rename(folder.join("pending"), folder.join("running"))?;
                id
            } else {
                return Ok(());
            }
        };
        let snapshot = folder.join(&id);
        let result = (|| -> io::Result<i32> {
            current(&snapshot)?;
            let request: Request = json(&snapshot.with_extension("request.json"))?;
            rollout_snapshot(
                &request.options,
                &request.binary,
                &snapshot,
                request.source,
                &request.root,
            )
        })();
        write_json(
            &folder.join("result.json"),
            &serde_json::json!({"request":id,"status":if matches!(result, Ok(0)) {"complete"} else {"failed"},"error":result.as_ref().err().map(ToString::to_string),"exitCode":result.as_ref().ok(),"finishedAt":now()}),
        )?;
        let _lock = InstallLock::acquire(&folder)?;
        fs::remove_file(folder.join("running"))?;
        fs::remove_file(snapshot.with_extension("request.json"))?;
        fs::remove_dir_all(snapshot)?;
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn newer_request_supersedes_waiting_snapshot_without_affecting_manual_updates() {
        let folder = Temp::new().unwrap();
        let old = folder.0.join("old");
        fs::create_dir(&old).unwrap();
        current(&old).unwrap();
        fs::write(old.with_extension("request.json"), "{}").unwrap();
        fs::write(folder.0.join("latest"), "old").unwrap();
        current(&old).unwrap();
        fs::write(folder.0.join("latest"), "new").unwrap();
        assert!(
            current(&old)
                .unwrap_err()
                .to_string()
                .contains("superseded")
        );
    }
}
