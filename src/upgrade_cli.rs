//! Fleet rollouts use immutable snapshots and enforce ordering at each destination.
use crate::upgrade_provenance::{Receipt, Source, authorize};
use clap::Args;
use serde::{Deserialize, Serialize};
use std::{
    fs,
    io::{self, Write},
    os::{
        fd::AsRawFd,
        unix::fs::{PermissionsExt, symlink},
    },
    path::{Path, PathBuf},
    process::{Command, Stdio},
    time::{SystemTime, UNIX_EPOCH},
};

const INPUTS: &[&str] = &[
    "Cargo.toml",
    "Cargo.lock",
    "build.rs",
    "src",
    "skills/hey-boss",
    "packages/hey-gh",
    "packages/hey-boss-http",
    "packages/hey-boss-sync",
    "packages/hey-boss-secrets",
    "packages/hey-proxy",
    "packages/hey-airplay",
    "packages/hey-code/rust",
    "packages/hey-model",
    "packages/hey-browser-lab/src",
    "packages/hey-browser-lab/rust",
    "packages/hey-browser-lab/skills",
    "packages/hey-browser-lab/Cargo.toml",
    "packages/hey-browser-lab/package.json",
    "packages/hey-browser-lab/bun.lock",
    "tools/upgrade_hey_boss.py",
    "tools/drain_github_issues.py",
    "hey_boss_daemon.swift",
    "packages/hey-talk/Sources/TalkCore",
    "package_hey_boss.swift",
    "setup_hey_boss.swift",
    "assets",
];
const PAYLOAD: &[&str] = &[
    "Cargo.toml",
    "Cargo.lock",
    "build.rs",
    "src",
    "skills/hey-boss",
    "packages/git-shelf/Cargo.toml",
    "packages/git-shelf/Cargo.lock",
    "packages/git-shelf/build.rs",
    "packages/git-shelf/src",
    "packages/hey-gh",
    "packages/hey-boss-http",
    "packages/hey-boss-sync",
    "packages/hey-boss-secrets",
    "packages/hey-proxy",
    "packages/hey-airplay",
    "packages/hey-code/rust",
    "packages/hey-model",
    "packages/hey-browser-lab/src",
    "packages/hey-browser-lab/rust",
    "packages/hey-browser-lab/skills",
    "packages/hey-browser-lab/Cargo.toml",
    "packages/hey-browser-lab/package.json",
    "packages/hey-browser-lab/bun.lock",
    "tools/upgrade_hey_boss.py",
    "tools/drain_github_issues.py",
    "hey_boss_daemon.swift",
    "packages/hey-talk/Sources/TalkCore",
    "package_hey_boss.swift",
    "setup_hey_boss.swift",
    "assets",
    "tests",
    "README.md",
    "LICENSE",
];
const UPSTREAM: &str = "https://github.com/kamilio/hey-boss.git";
const MANIFEST: &str = ".hey-boss-source.json";
// Archives can have older mtimes than artifacts from another snapshot in the
// shared Cargo target. Refresh every packaged source, including companion crates.
const REFRESH_BUILD_INPUTS: &str = "touch \"$upgrade_stage/build.rs\"; for source in src packages/hey-boss-sync packages/hey-boss-secrets packages/git-shelf/src packages/hey-gh/src packages/hey-boss-http/src packages/hey-proxy packages/hey-airplay packages/hey-code/rust packages/hey-model packages/hey-browser-lab; do if test -d \"$upgrade_stage/$source\"; then find \"$upgrade_stage/$source\" -type f -exec touch {} +; fi; done";

#[derive(Args, Clone, Serialize, Deserialize)]
pub struct Options {
    /// Wait for installation instead of queuing it on this Mac.
    #[arg(long)]
    wait: bool,
    #[arg(long, hide = true)]
    drain_queue: bool,
    /// Explicit development checkout; remember its location, not uncommitted changes.
    #[arg(long)]
    source: Option<PathBuf>,
    /// Report mismatches and installation provenance without installing.
    #[arg(long)]
    check: bool,
    /// Reinstall a matching build (never bypass source ordering).
    #[arg(long)]
    force: bool,
    #[arg(long, conflicts_with = "host")]
    local_only: bool,
    #[arg(long)]
    host: Vec<String>,
    #[arg(long)]
    json: bool,
    #[arg(long, hide = true)]
    inspect_installation: bool,
    #[arg(long, hide = true)]
    apply_snapshot: Option<PathBuf>,
    #[arg(long, hide = true)]
    binary: Option<PathBuf>,
    #[arg(long, hide = true)]
    observed_generation: Option<u64>,
    #[arg(long, hide = true)]
    reload_workers: Option<String>,
}

fn error(message: impl Into<String>) -> io::Error {
    io::Error::other(message.into())
}
fn now() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs()
}
fn home() -> io::Result<PathBuf> {
    std::env::var_os("HOME")
        .map(PathBuf::from)
        .ok_or_else(|| error("HOME is unset"))
}
fn state() -> io::Result<PathBuf> {
    Ok(home()?.join(".local/share/hey-boss"))
}
fn output(command: &mut Command) -> io::Result<Vec<u8>> {
    let result = hey_boss::ssh::capture::output(command)?;
    if !result.status.success() {
        return Err(error(format!(
            "Command {:?} failed: {}",
            command.get_program(),
            String::from_utf8_lossy(&result.stderr)
        )));
    }
    Ok(result.stdout)
}
fn git(root: &Path, args: &[&str]) -> io::Result<String> {
    Ok(
        String::from_utf8_lossy(&output(Command::new("git").arg("-C").arg(root).args(args))?)
            .trim()
            .into(),
    )
}
fn json<T: serde::de::DeserializeOwned>(path: &Path) -> io::Result<T> {
    serde_json::from_slice(&fs::read(path)?).map_err(io::Error::other)
}
fn write_json(path: &Path, value: &impl Serialize) -> io::Result<()> {
    let bytes = serde_json::to_vec_pretty(value).map_err(io::Error::other)?;
    atomic_write(path, &bytes, 0o600)
}
fn atomic_write(path: &Path, bytes: &[u8], mode: u32) -> io::Result<()> {
    let parent = path.parent().ok_or_else(|| error("Missing parent"))?;
    fs::create_dir_all(parent)?;
    let temp = Temp::new_in(parent)?;
    let file = temp.0.join("replacement");
    let mut handle = fs::File::create(&file)?;
    handle.set_permissions(fs::Permissions::from_mode(mode))?;
    handle.write_all(bytes)?;
    handle.sync_all()?;
    fs::rename(file, path)?;
    fs::File::open(parent)?.sync_all()
}
fn atomic_copy(source: &Path, target: &Path, mode: u32) -> io::Result<()> {
    atomic_write(target, &fs::read(source)?, mode)
}
struct Temp(PathBuf);
impl Temp {
    fn new() -> io::Result<Self> {
        Self::new_in(&std::env::temp_dir())
    }
    fn new_in(parent: &Path) -> io::Result<Self> {
        for n in 0..1000 {
            let path = parent.join(format!(
                "hey-boss-106-{}-{}-{n}",
                std::process::id(),
                SystemTime::now()
                    .duration_since(UNIX_EPOCH)
                    .unwrap_or_default()
                    .as_nanos()
            ));
            match fs::create_dir(&path) {
                Ok(()) => {
                    fs::set_permissions(&path, fs::Permissions::from_mode(0o700))?;
                    return Ok(Self(path));
                }
                Err(e) if e.kind() == io::ErrorKind::AlreadyExists => continue,
                Err(e) => return Err(e),
            }
        }
        Err(error("Cannot create staging directory"))
    }
}
impl Drop for Temp {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

pub(crate) struct InstallLock(fs::File);
impl InstallLock {
    pub(crate) fn acquire(state: &Path) -> io::Result<Self> {
        fs::create_dir_all(state)?;
        let file = fs::OpenOptions::new()
            .create(true)
            .append(true)
            .open(state.join("upgrade.lock"))?;
        // Queue rollouts; re-read provenance only after the preceding installer finishes.
        if unsafe { libc::flock(file.as_raw_fd(), libc::LOCK_EX) } != 0 {
            return Err(io::Error::last_os_error());
        }
        Ok(Self(file))
    }
}
impl Drop for InstallLock {
    fn drop(&mut self) {
        unsafe {
            libc::flock(self.0.as_raw_fd(), libc::LOCK_UN);
        }
    }
}

fn collect(root: &Path, path: &Path, files: &mut Vec<PathBuf>) -> io::Result<()> {
    let metadata = fs::symlink_metadata(path)?;
    if metadata.file_type().is_symlink() {
        return Err(error(format!(
            "Source symlink is unsupported: {}",
            path.display()
        )));
    }
    if metadata.is_dir() {
        for entry in fs::read_dir(path)? {
            collect(root, &entry?.path(), files)?;
        }
    } else if metadata.is_file() {
        files.push(
            path.strip_prefix(root)
                .map_err(io::Error::other)?
                .to_owned(),
        );
    } else {
        return Err(error("Unsupported source entry"));
    }
    Ok(())
}
fn build_id(root: &Path) -> io::Result<String> {
    fingerprint(root, INPUTS)
}
fn shelf_id(root: &Path) -> io::Result<String> {
    fingerprint(
        root,
        &[
            "packages/git-shelf/Cargo.toml",
            "packages/git-shelf/Cargo.lock",
            "packages/git-shelf/build.rs",
            "packages/git-shelf/src",
            "packages/hey-boss-http",
            "src/issues/web/components.css",
            "src/issues/web/commit-review.css",
            "src/issues/web/git-review",
        ],
    )
}
fn fingerprint(root: &Path, inputs: &[&str]) -> io::Result<String> {
    let mut files = Vec::new();
    for name in inputs {
        collect(root, &root.join(name), &mut files)?;
    }
    // build.rs sorts complete relative names, rather than Path components.
    files.sort_by(|a, b| a.to_string_lossy().cmp(&b.to_string_lossy()));
    let mut value = 0xcbf29ce484222325u64;
    for file in files {
        for byte in file
            .to_string_lossy()
            .bytes()
            .chain([0])
            .chain(fs::read(root.join(&file))?)
            .chain([0])
        {
            value = (value ^ u64::from(byte)).wrapping_mul(0x100000001b3);
        }
    }
    Ok(format!("{value:016x}"))
}
fn copy_tree(source: &Path, target: &Path) -> io::Result<()> {
    let metadata = fs::symlink_metadata(source)?;
    if metadata.is_dir() {
        fs::create_dir_all(target)?;
        for entry in fs::read_dir(source)? {
            let entry = entry?;
            copy_tree(&entry.path(), &target.join(entry.file_name()))?;
        }
    } else if metadata.is_file() {
        if let Some(parent) = target.parent() {
            fs::create_dir_all(parent)?;
        }
        fs::copy(source, target)?;
    } else {
        return Err(error("Unsupported source entry (including symlinks)"));
    }
    Ok(())
}
fn repository(root: &Path) -> Option<String> {
    git(root, &["remote", "get-url", "origin"]).ok().map(|url| {
        url.trim_end_matches(".git")
            .trim_start_matches("git@")
            .trim_start_matches("https://")
            .trim_start_matches("ssh://git@")
            .replacen("github.com:", "github.com/", 1)
    })
}
fn snapshot(options: &Options, destination: &Path) -> io::Result<(Source, PathBuf)> {
    let state = state()?;
    snapshot_at(options, destination, &state)
}

fn snapshot_at(
    options: &Options,
    destination: &Path,
    state: &Path,
) -> io::Result<(Source, PathBuf)> {
    fs::create_dir_all(state)?;
    let _source_lock = InstallLock::acquire(&state.join("source-cache"))?;
    let saved = fs::read_to_string(state.join("upgrade-source")).ok();
    let root = if let Some(source) = &options.source {
        source.canonicalize()?
    } else if let Some(saved) = saved {
        PathBuf::from(saved.trim()).canonicalize()?
    } else {
        let cache = state.join("upgrade-checkout");
        if !cache.exists() {
            output(Command::new("git").args(["clone", UPSTREAM]).arg(&cache))?;
        }
        cache
    };
    let explicit = options.source.is_some();
    let commit = if explicit {
        git(&root, &["rev-parse", "HEAD"]).ok()
    } else {
        // A remembered checkout is a location only. Never implicitly ship dirty work.
        if repository(&root).is_some() {
            if git(&root, &["rev-parse", "--is-shallow-repository"])? == "true" {
                git(&root, &["fetch", "--unshallow", "origin", "main"])?;
            } else {
                git(&root, &["fetch", "origin", "main"])?;
            }
            Some(git(&root, &["rev-parse", "refs/remotes/origin/main"])?)
        } else {
            Some(git(&root, &["rev-parse", "refs/heads/main"])?)
        }
    };
    let clean_main = explicit
        && commit.is_some()
        && git(&root, &["rev-parse", "refs/heads/main"]).ok() == commit
        && git(
            &root,
            &[
                "status",
                "--porcelain",
                "--untracked-files=all",
                "--",
                "Cargo.toml",
                "Cargo.lock",
                "build.rs",
                "src",
                "skills/hey-boss",
                "packages/git-shelf/Cargo.toml",
                "packages/git-shelf/Cargo.lock",
                "packages/git-shelf/build.rs",
                "packages/git-shelf/src",
                "packages/hey-gh",
                "packages/hey-boss-http",
                "packages/hey-boss-sync",
                "packages/hey-boss-secrets",
                "packages/hey-proxy",
                "packages/hey-airplay",
                "packages/hey-code/rust",
                "packages/hey-model",
                "packages/hey-browser-lab/src",
                "packages/hey-browser-lab/rust",
                "packages/hey-browser-lab/skills",
                "packages/hey-browser-lab/Cargo.toml",
                "packages/hey-browser-lab/package.json",
                "packages/hey-browser-lab/bun.lock",
                "tools/upgrade_hey_boss.py",
                "tools/drain_github_issues.py",
                "hey_boss_daemon.swift",
                "packages/hey-talk/Sources/TalkCore",
                "package_hey_boss.swift",
                "setup_hey_boss.swift",
                "assets",
            ],
        )
        .is_ok_and(|s| s.is_empty());
    let kind = if !explicit || clean_main {
        "main"
    } else {
        "development"
    };
    if kind == "main" {
        let archive = output(
            Command::new("git")
                .arg("-C")
                .arg(&root)
                .args(["archive", "--format=tar"])
                .arg(commit.as_ref().unwrap())
                .args(PAYLOAD),
        )?;
        let mut child = Command::new("tar")
            .args(["-xf", "-", "-C"])
            .arg(destination)
            .stdin(Stdio::piped())
            .spawn()?;
        child.stdin.take().unwrap().write_all(&archive)?;
        if !child.wait()?.success() {
            return Err(error("Cannot extract committed snapshot"));
        }
    } else {
        let before = build_id(&root)?;
        let shelf_before = shelf_id(&root)?;
        for name in PAYLOAD {
            copy_tree(&root.join(name), &destination.join(name))?;
        }
        if shelf_before != shelf_id(destination)?
            || shelf_before != shelf_id(&root)?
            || before != build_id(destination)?
            || before != build_id(&root)?
            || git(&root, &["rev-parse", "HEAD"]).ok() != commit
        {
            return Err(error(
                "Development source changed while staging; retry from a stable checkout",
            ));
        }
    }
    let ancestors = commit
        .as_ref()
        .map(|c| git(&root, &["rev-list", c]))
        .transpose()?
        .unwrap_or_default()
        .lines()
        .map(str::to_owned)
        .collect();
    let source = Source {
        shelf: Some(shelf_id(destination)?),
        kind: kind.into(),
        repository: repository(&root),
        commit,
        ancestors,
        build: build_id(destination)?,
    };
    write_json(&destination.join(MANIFEST), &source)?;
    Ok((source, root))
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq)]
struct Installation {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    shelf_build: Option<String>,
    build: Option<String>,
    receipt: Option<Receipt>,
}
impl Installation {
    fn matches_build(&self, source: &Source) -> bool {
        self.build.as_deref() == Some(&source.build)
            && self
                .shelf_build
                .as_ref()
                .is_none_or(|v| Some(v) == source.shelf.as_ref())
    }
}
fn shelf_enabled(home: &Path) -> bool {
    home.join(".config/hey-boss/git-shelf").is_file()
}
fn installed_id(binary: &Path) -> Option<String> {
    let bytes = output(Command::new(binary).arg("--version")).ok()?;
    let version = String::from_utf8_lossy(&bytes);
    let build = version.split("(build ").nth(1)?.split(')').next()?;
    (build.len() == 16 && build.bytes().all(|b| b.is_ascii_hexdigit())).then(|| build.into())
}
fn inspect(binary: &Path, state: &Path) -> io::Result<Installation> {
    let _lock = InstallLock::acquire(state)?;
    inspect_unlocked(binary, state)
}
fn inspect_unlocked(binary: &Path, state: &Path) -> io::Result<Installation> {
    let path = state.join("upgrade-receipt.json");
    let receipt = if path.exists() {
        Some(json(&path)?)
    } else {
        None
    };
    let home = home()?;
    Ok(Installation {
        shelf_build: shelf_enabled(&home)
            .then(|| installed_id(&home.join(".local/bin/g")).unwrap_or_else(|| "missing".into())),
        build: installed_id(binary),
        receipt,
    })
}
fn ssh(host: &str) -> io::Result<Command> {
    if host.is_empty()
        || host.starts_with('-')
        || !host
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"@._:[]-".contains(&b))
    {
        return Err(error("Invalid SSH host"));
    }
    let mut command = Command::new("ssh");
    hey_boss::ssh::reuse_connection(&mut command, &state()?, host);
    command
        .args([
            "-T",
            "-o",
            "BatchMode=yes",
            "-o",
            "ConnectTimeout=8",
            "-o",
            "ServerAliveInterval=15",
            "-o",
            "ServerAliveCountMax=3",
            host,
        ])
        .env("SFT_NO_BROWSER", "1");
    Ok(command)
}
fn target_inspect(host: &str, binary: &Path) -> io::Result<Installation> {
    if host == "local" {
        return inspect(binary, &state()?);
    }
    let mut command = ssh(host)?;
    command.arg("\"$HOME/.local/bin/hey-boss\" upgrade --inspect-installation --json");
    match output(&mut command)
        .and_then(|bytes| serde_json::from_slice(&bytes).map_err(io::Error::other))
    {
        Ok(installation) => Ok(installation),
        Err(_) => {
            // Bootstrap older CLIs, but do not hide SSH failure or a corrupt receipt.
            let bytes = output(ssh(host)?.arg("if test -f \"$HOME/.local/share/hey-boss/upgrade-receipt.json\"; then exit 1; fi; \"$HOME/.local/bin/hey-boss\" --version"))?;
            let version = String::from_utf8_lossy(&bytes);
            Ok(Installation {
                shelf_build: None,
                build: version
                    .split("(build ")
                    .nth(1)
                    .and_then(|s| s.split(')').next())
                    .map(str::to_owned),
                receipt: None,
            })
        }
    }
}
fn target_sync(host: &str, binary: &Path) -> io::Result<serde_json::Value> {
    let bytes = if host == "local" {
        output(Command::new(binary).args(["fleet", "sync-status"]))?
    } else {
        output(ssh(host)?.arg("\"$HOME/.local/bin/hey-boss\" fleet sync-status"))?
    };
    serde_json::from_slice(&bytes).map_err(io::Error::other)
}

fn target_workers(
    host: &str,
    binary: &Path,
    build: &str,
    check: bool,
) -> io::Result<serde_json::Value> {
    if build.len() != 16 || !build.bytes().all(|b| b.is_ascii_hexdigit()) {
        return Err(error("Invalid worker rollout build"));
    }
    let mut command = if host == "local" {
        let mut command = Command::new(binary);
        command.args(["upgrade", "--reload-workers", build, "--json"]);
        if check {
            command.arg("--check");
        }
        command
    } else {
        let mut command = ssh(host)?;
        command.arg(format!(
            "\"$HOME/.local/bin/hey-boss\" upgrade --reload-workers {build} --json{}",
            if check { " --check" } else { "" }
        ));
        command
    };
    // An incomplete handoff returns structured evidence with a failing exit code.
    let result = hey_boss::ssh::capture::output(&mut command)?;
    serde_json::from_slice(&result.stdout).map_err(|_| {
        error(format!(
            "Worker rollout failed: {}",
            String::from_utf8_lossy(&result.stderr)
        ))
    })
}

fn workers_error(value: &serde_json::Value, build: &str) -> Option<String> {
    if value["ok"] == true
        && value["build"] == build
        && value["complete"] == true
        && value["workers"].as_array().is_some_and(|workers| {
            workers
                .iter()
                .all(|w| matches!(w["state"].as_str(), Some("current" | "inactive")))
        })
    {
        return None;
    }
    let pending: Vec<_> = value["workers"]
        .as_array()
        .into_iter()
        .flatten()
        .filter(|w| !matches!(w["state"].as_str(), Some("current" | "inactive")))
        .map(|w| {
            format!(
                "{} ({})",
                w["id"].as_str().unwrap_or("unknown"),
                w["state"].as_str().unwrap_or("unknown")
            )
        })
        .collect();
    Some(format!(
        "Running worker build is not verified{}",
        if pending.is_empty() {
            String::new()
        } else {
            format!(": {}", pending.join(", "))
        }
    ))
}

fn sync_error(value: &serde_json::Value, distributed_required: bool) -> Option<String> {
    if !distributed_required && value["mode"] == "legacy" {
        return None;
    }
    if value["active"] != 1 || value["mode"] != "distributed" {
        return Some("Distributed sync migration is not active; installation alone is not a completed rollout".into());
    }
    if value["pending_projection"].as_u64() != Some(0)
        || value["conflicts"].as_u64() != Some(0)
        || value["pending_local"].as_u64() != Some(0)
        || value["health"]["state"] != "healthy"
    {
        return Some(format!(
            "Data sync is not verified: {}",
            value["health"]["message"]
                .as_str()
                .unwrap_or("missing health evidence, unapplied changes, or rejected changes")
        ));
    }
    None
}

fn bootstrap_script() -> String {
    // Only the staged guard runs here. The installer builds release artifacts
    // after taking its lock and validating provenance and generation ordering.
    format!(
        "{REFRESH_BUILD_INPUTS}; nice -n 10 cargo build --quiet --locked --profile dev --bin hey-boss --manifest-path \"$upgrade_stage/Cargo.toml\"; cp \"$CARGO_TARGET_DIR/debug/hey-boss\" \"$upgrade_stage/guard\""
    )
}

fn remote_install(
    source: &Source,
    current: Installation,
    observed: Option<u64>,
    force: bool,
    install: impl FnOnce() -> io::Result<Installation>,
) -> io::Result<Installation> {
    // Earlier hosts may have taken minutes to build. Recheck before sending an
    // archive or compiling a guard; the destination still checks under its lock.
    authorize(source, current.receipt.as_ref(), observed)?;
    if !force
        && current.matches_build(&source)
        && current
            .receipt
            .as_ref()
            .is_some_and(|r| r.source.same_release(source))
    {
        return Ok(current);
    }
    install()
}

fn remote_apply(
    snapshot: &Path,
    host: &str,
    observed: Option<u64>,
    force: bool,
) -> io::Result<Installation> {
    let archive = output(
        Command::new("tar")
            .env("COPYFILE_DISABLE", "1")
            .arg("--no-xattrs")
            .arg("-czf")
            .arg("-")
            .arg("-C")
            .arg(snapshot)
            .args(PAYLOAD)
            .arg(MANIFEST),
    )?;
    // Compile the staged implementation on the target, so old installed CLIs also
    // enter the new guard on their very first upgrade. No downloaded executable.
    let script = format!(
        "set -eu; export PATH=\"$HOME/.cargo/bin:/opt/homebrew/bin:$PATH\"; stage=$(mktemp -d \"$PWD/.hey-boss-upgrade.XXXXXX\"); trap 'rm -rf \"$stage\"' EXIT; tar -xzf - -C \"$stage\"; upgrade_stage=\"$stage\"; export TMPDIR=\"$stage\"; export CARGO_TARGET_DIR=\"$HOME/.cache/hey-boss/bootstrap\"; {}; if [ \"$(uname -s)\" = Darwin ]; then /usr/bin/swift \"$stage/package_hey_boss.swift\" --cli \"$stage/guard\"; fi; \"$stage/guard\" upgrade --apply-snapshot \"$stage\" --binary \"$HOME/.local/bin/hey-boss\" --json{}{}",
        bootstrap_script(),
        observed
            .map(|n| format!(" --observed-generation {n}"))
            .unwrap_or_default(),
        if force { " --force" } else { "" }
    );
    let captured = hey_boss::ssh::capture::exchange(
        ssh(host)?.arg(script),
        &archive,
        None,
        (usize::MAX, usize::MAX),
    )?;
    let result = captured.output;
    if !result.status.success() {
        return Err(error(String::from_utf8_lossy(&result.stderr).into_owned()));
    }
    captured.sent?;
    serde_json::from_slice(&result.stdout).map_err(io::Error::other)
}

fn build(snapshot: &Path, target: &Path) -> io::Result<PathBuf> {
    // The installation lock also protects this stable source tree. Compare bytes:
    // archive mtimes can go backwards, and fresh snapshot paths defeat Cargo's cache.
    let source = target.join("source");
    fs::create_dir_all(&source)?;
    for name in PAYLOAD {
        sync_build_tree(&snapshot.join(name), &source.join(name))?;
    }
    let path = format!(
        "{}:/opt/homebrew/bin:{}",
        home()?.join(".cargo/bin").display(),
        std::env::var("PATH").unwrap_or_default()
    );
    output(
        // Compilers share the host with interactive database/UI services.
        // Lower only this child tree's CPU priority, not installer/service work.
        Command::new("nice")
            .args(["-n", "10", "cargo"])
            .args([
                "build",
                "--quiet",
                "--locked",
                "--release",
                "--manifest-path",
            ])
            .arg(source.join("Cargo.toml"))
            .env("PATH", path)
            .env("CARGO_TARGET_DIR", target),
    )?;
    Ok(target.join("release/hey-boss"))
}

fn sync_build_tree(source: &Path, target: &Path) -> io::Result<()> {
    let source_meta = match fs::symlink_metadata(source) {
        Ok(meta) => Some(meta),
        Err(e) if e.kind() == io::ErrorKind::NotFound => None,
        Err(e) => return Err(e),
    };
    let target_meta = match fs::symlink_metadata(target) {
        Ok(meta) => Some(meta),
        Err(e) if e.kind() == io::ErrorKind::NotFound => None,
        Err(e) => return Err(e),
    };
    if let Some(meta) = &source_meta
        && !meta.is_dir()
        && !meta.is_file()
    {
        return Err(error("Unsupported build source entry (including symlinks)"));
    }
    if let Some(meta) = &target_meta
        && source_meta.as_ref().map(|s| s.file_type()) != Some(meta.file_type())
    {
        if meta.is_dir() {
            fs::remove_dir_all(target)?;
        } else {
            fs::remove_file(target)?;
        }
    }
    let Some(meta) = source_meta else {
        return Ok(());
    };
    if meta.is_dir() {
        fs::create_dir_all(target)?;
        for entry in fs::read_dir(target)? {
            let entry = entry?;
            if !source.join(entry.file_name()).try_exists()? {
                sync_build_tree(&source.join(entry.file_name()), &entry.path())?;
            }
        }
        for entry in fs::read_dir(source)? {
            let entry = entry?;
            sync_build_tree(&entry.path(), &target.join(entry.file_name()))?;
        }
    } else if !target.is_file() || fs::read(source)? != fs::read(target)? {
        if let Some(parent) = target.parent() {
            fs::create_dir_all(parent)?;
        }
        fs::copy(source, target)?;
        fs::File::open(target)?.set_modified(SystemTime::now())?;
    }
    Ok(())
}

// Installer implementation lives separately from snapshot and reporting policy.
#[path = "upgrade_install.rs"]
mod install;
#[path = "upgrade_queue.rs"]
mod queue;

fn ordered_install<T>(
    state: &Path,
    source: &Source,
    observed: Option<u64>,
    operation: impl FnOnce(Option<Receipt>) -> io::Result<T>,
) -> io::Result<T> {
    let _lock = InstallLock::acquire(state)?;
    let path = state.join("upgrade-receipt.json");
    let previous: Option<Receipt> = if path.exists() {
        Some(json(&path)?)
    } else {
        None
    };
    authorize(source, previous.as_ref(), observed)?;
    operation(previous)
}

fn apply(
    snapshot: &Path,
    binary: &Path,
    observed: Option<u64>,
    force: bool,
) -> io::Result<Installation> {
    let source: Source = json(&snapshot.join(MANIFEST))?;
    if build_id(snapshot)? != source.build
        || source
            .shelf
            .as_ref()
            .is_some_and(|id| shelf_id(snapshot).as_ref().ok() != Some(id))
    {
        return Err(error("Received source does not match its provenance"));
    }
    let state = state()?;
    let installed = ordered_install(&state, &source, observed, |previous_receipt| {
        queue::current(snapshot)?;
        let previous = inspect_unlocked(binary, &state)?;
        if previous.matches_build(&source)
            && !force
            && previous
                .receipt
                .as_ref()
                .is_some_and(|r| r.source.same_release(&source))
        {
            return Ok(previous);
        }
        let mut installed_source = source.clone();
        installed_source.ancestors.clear();
        let receipt = Receipt {
            generation: previous_receipt.as_ref().map_or(1, |r| r.generation + 1),
            source: installed_source,
            installed_at: now(),
        };
        if previous.matches_build(&source) && !force {
            // Identical inputs at a newer commit need only advance provenance,
            // without compiling Swift or restarting healthy services.
            write_json(&state.join("upgrade-receipt.json"), &receipt)?;
            return inspect_unlocked(binary, &state);
        }
        let target = home()?.join(".cache/hey-boss/build");
        let built = build(snapshot, &target)?;
        if shelf_enabled(&home()?) {
            let stamp=source.shelf.as_ref().ok_or_else(||error("This source archive lacks the optional shelf; stage it with an updated installer"))?;
            let manifest = target.join("source/packages/git-shelf/Cargo.toml");
            output(
                Command::new(home()?.join(".cargo/bin/cargo"))
                    .args([
                        "build",
                        "--quiet",
                        "--release",
                        "--locked",
                        "--manifest-path",
                    ])
                    .arg(manifest)
                    .env("CARGO_TARGET_DIR", &target)
                    .env("GIT_SHELF_BUILD_ID", stamp),
            )?;
            let staged = built.with_file_name("g");
            if installed_id(&staged).as_ref() != Some(stamp) {
                return Err(error("Staged shelf failed build verification"));
            }
            output(Command::new(staged).args(["stash-commit", "--help"]))?;
        }
        if cfg!(target_os = "macos") {
            // Sign before executing migration or publishing anything. Never
            // replace a working installation with an ad-hoc permission identity.
            output(
                Command::new("/usr/bin/swift")
                    .arg(snapshot.join("package_hey_boss.swift"))
                    .arg("--cli")
                    .arg(&built),
            )?;
        }
        if installed_id(&built).as_deref() != Some(&source.build) {
            return Err(error("Built CLI does not match source snapshot"));
        }
        install::publish(
            snapshot,
            &target.join("source"),
            binary,
            &built,
            &state,
            &receipt,
        )?;
        inspect_unlocked(binary, &state)
    })?;
    // Release the installation lock before invoking the installed binary. This
    // also covers remote snapshot guards and retries of an already installed build.
    let workers = target_workers("local", binary, &source.build, false)?;
    if let Some(problem) = workers_error(&workers, &source.build) {
        return Err(error(problem));
    }
    Ok(installed)
}

#[derive(Serialize)]
struct Report {
    host: String,
    build: String,
    installed_build: Option<String>,
    status: String,
    before: Option<Installation>,
    verified: Option<Installation>,
    final_installation: Option<Installation>,
    sync: Option<serde_json::Value>,
    workers: Option<serde_json::Value>,
    error: Option<String>,
}
fn rollout(options: &Options, binary: &Path) -> io::Result<i32> {
    let temp = Temp::new()?;
    let (source, root) = snapshot(options, &temp.0)?;
    rollout_snapshot(options, binary, &temp.0, source, &root)
}
fn rollout_snapshot(
    options: &Options,
    binary: &Path,
    snapshot: &Path,
    mut source: Source,
    root: &Path,
) -> io::Result<i32> {
    let mut hosts = vec!["local".to_owned()];
    if !options.local_only {
        let registered = fs::read_to_string(state()?.join("companion-hosts")).unwrap_or_default();
        let targets = if options.host.is_empty() {
            registered.lines().map(str::to_owned).collect()
        } else {
            options.host.clone()
        };
        for host in targets {
            if !host.is_empty() && !hosts.contains(&host) {
                hosts.push(host);
            }
        }
    }
    let distributed_required = target_sync("local", binary)?
        .get("active")
        .and_then(serde_json::Value::as_i64)
        == Some(1);
    // Observe all destinations before any builds: a queued dev snapshot must not
    // become authorized by observing an intervening install after a long compile.
    let observations: Vec<_> = hosts.iter().map(|h| target_inspect(h, binary)).collect();
    let mut reports = Vec::new();
    for (host, before) in hosts.into_iter().zip(observations) {
        let mut entry = Report {
            host: host.clone(),
            build: source.build.clone(),
            installed_build: None,
            status: "failed".into(),
            before: None,
            verified: None,
            final_installation: None,
            sync: None,
            workers: None,
            error: None,
        };
        let result = (|| -> io::Result<()> {
            queue::current(snapshot)?;
            let before = before?;
            let observed = before.receipt.as_ref().map(|r| r.generation);
            entry.installed_build = before.build.clone();
            entry.before = Some(before.clone());
            if options.check {
                entry.status = if before.matches_build(&source) {
                    "current"
                } else {
                    "outdated"
                }
                .into();
                entry.verified = Some(before);
            } else {
                if !options.json {
                    println!(
                        "{host}: checking and installing {} ({} {})",
                        source.build,
                        source.kind,
                        source.commit.as_deref().unwrap_or("unknown commit")
                    );
                }
                let installed = if !options.force
                    && before.matches_build(&source)
                    && before
                        .receipt
                        .as_ref()
                        .is_some_and(|r| r.source.same_release(&source))
                {
                    before.clone()
                } else if host == "local" {
                    apply(snapshot, binary, observed, options.force)?
                } else {
                    remote_install(
                        &source,
                        target_inspect(&host, binary)?,
                        observed,
                        options.force,
                        || remote_apply(snapshot, &host, observed, options.force),
                    )?
                };
                if !installed.matches_build(&source)
                    || !installed
                        .receipt
                        .as_ref()
                        .is_some_and(|r| r.source.same_release(&source))
                {
                    return Err(error("Installed source/build verification failed"));
                }
                entry.status = if installed == before {
                    "current"
                } else {
                    "updated"
                }
                .into();
                entry.verified = Some(installed);
                let workers = target_workers(&host, binary, &source.build, false)?;
                let problem = workers_error(&workers, &source.build);
                entry.workers = Some(workers);
                if let Some(problem) = problem {
                    return Err(error(problem));
                }
            }
            Ok(())
        })();
        if let Err(e) = result {
            if entry.verified.is_some() {
                entry.status = "unhealthy".into();
            }
            entry.error = Some(e.to_string());
        }
        if !options.json {
            println!(
                "{host}: {}{}",
                entry.status,
                entry
                    .error
                    .as_ref()
                    .map(|e| format!(" — {e}"))
                    .unwrap_or_default()
            );
        }
        reports.push(entry);
    }
    // A successful per-host install is historical evidence, not a promise that
    // another rollout did not run during the remaining fleet build.
    if !options.check {
        for entry in &mut reports {
            match target_inspect(&entry.host, binary) {
                Ok(final_installation) => {
                    if entry
                        .verified
                        .as_ref()
                        .is_some_and(|verified| verified != &final_installation)
                    {
                        entry.status = "superseded".into();
                        entry.error = Some(
                            "Another upgrade changed this installation after verification".into(),
                        );
                    }
                    entry.final_installation = Some(final_installation);
                }
                Err(e) => {
                    entry.status = "failed".into();
                    entry.error = Some(format!("Final verification: {e}"));
                }
            }
        }
    }
    // Build provenance cannot prove that received data is being applied. Verify
    // every destination after the fleet is installed, including unchanged builds.
    for entry in &mut reports {
        if entry.error.is_some() {
            continue;
        }
        let deadline = std::time::Instant::now()
            + std::time::Duration::from_secs(if options.check { 0 } else { 60 });
        loop {
            let failure = match target_sync(&entry.host, binary) {
                Ok(value) => {
                    let problem = sync_error(&value, distributed_required);
                    entry.sync = Some(value);
                    problem
                }
                Err(error) => Some(format!("Sync verification failed: {error}")),
            };
            if failure.is_none() {
                break;
            }
            if std::time::Instant::now() >= deadline {
                entry.status = "unhealthy".into();
                entry.error = failure;
                if !options.json {
                    println!("{}: {}", entry.host, entry.error.as_deref().unwrap());
                }
                break;
            }
            std::thread::sleep(std::time::Duration::from_secs(2));
        }
        if entry.error.is_none() {
            // A check observes the installed release, even when an update is available.
            let Some(build) = entry.verified.as_ref().and_then(|v| v.build.as_deref()) else {
                continue;
            };
            match target_workers(&entry.host, binary, build, true) {
                Ok(workers) => {
                    entry.error = workers_error(&workers, build);
                    entry.workers = Some(workers);
                }
                Err(error) => entry.error = Some(format!("Final worker verification: {error}")),
            }
            if let Some(problem) = &entry.error {
                entry.status = "unhealthy".into();
                if !options.json {
                    println!("{}: unhealthy — {problem}", entry.host);
                }
            }
        }
    }
    if options.source.is_some() && !options.check && reports[0].error.is_none() {
        atomic_write(
            &state()?.join("upgrade-source"),
            format!("{}\n", root.display()).as_bytes(),
            0o600,
        )?;
    }
    source.ancestors.clear();
    if options.json {
        println!(
            "{}",
            serde_json::to_string(
                &serde_json::json!({"build": source.build, "source": source, "machines": reports})
            )
            .map_err(io::Error::other)?
        );
    } else {
        for entry in &reports {
            if entry.status == "superseded" {
                println!(
                    "{}: superseded — {}",
                    entry.host,
                    entry.error.as_deref().unwrap_or_default()
                );
            }
        }
    }
    Ok(if reports.iter().any(|r| r.error.is_some()) {
        1
    } else if options.check && reports.iter().any(|r| r.status == "outdated") {
        2
    } else {
        0
    })
}

pub fn run(options: &Options) -> io::Result<()> {
    if options.drain_queue {
        return queue::drain();
    }
    if let Some(build) = &options.reload_workers {
        let report = hey_boss::fleet::rollout_workers(build, !options.check)?;
        println!("{report}");
        std::process::exit(if report["complete"] == true { 0 } else { 1 });
    }
    let binary = options
        .binary
        .clone()
        .unwrap_or(std::env::current_exe()?)
        .canonicalize()?;
    if options.inspect_installation {
        println!(
            "{}",
            serde_json::to_string(&inspect(&binary, &state()?)?).map_err(io::Error::other)?
        );
        return Ok(());
    }
    if let Some(snapshot) = &options.apply_snapshot {
        let installation = apply(
            snapshot,
            &binary,
            options.observed_generation,
            options.force,
        )?;
        println!(
            "{}",
            serde_json::to_string(&installation).map_err(io::Error::other)?
        );
        return Ok(());
    }
    if cfg!(target_os = "macos") && !options.check && !options.wait {
        return queue::enqueue(options, &binary);
    }
    std::process::exit(rollout(options, &binary)?);
}

#[cfg(test)]
mod tests {
    #[test]
    fn captured_upgrade_reaps_exited_child_with_inherited_stderr() {
        let start = std::time::Instant::now();
        let result = output(Command::new("sh").args([
            "-c",
            "sleep 2 >&2 & printf receipt; printf diagnostic >&2; exit 0",
        ]))
        .unwrap();
        assert_eq!(result, b"receipt");
        assert!(start.elapsed() < std::time::Duration::from_secs(1));
    }

    #[test]
    fn rollout_requires_complete_runtime_evidence_even_when_files_match() {
        use serde_json::json;
        let mut value = json!({"ok":true,"build":"new","complete":true,"workers":[{"id":"busy","state":"outdated"}]});
        assert!(workers_error(&value, "new").is_some());
        value["workers"][0]["state"] = json!("current");
        assert!(workers_error(&value, "new").is_none());
        assert!(workers_error(&value, "other").is_some());
        value["complete"] = json!(false);
        assert!(workers_error(&value, "new").is_some());
        assert!(workers_error(&json!({"ok":true,"build":"new","complete":true}), "new").is_some());
    }

    #[test]
    fn matching_build_cannot_pass_rollout_with_shadow_or_stale_data() {
        use serde_json::json;
        assert!(sync_error(&json!({"mode":"shadow","active":0}), true).is_some());
        assert!(sync_error(&json!({"mode":"legacy"}), true).is_some());
        assert!(sync_error(&json!({"mode":"legacy"}), false).is_none());
        let mut value = json!({"mode":"distributed","active":1,"pending_projection":0,"conflicts":0,"pending_local":0,"health":{"state":"healthy"}});
        assert!(sync_error(&value, true).is_none());
        value["health"]["state"] = json!("unknown");
        assert!(sync_error(&value, true).is_some());
        value["health"]["state"] = json!("healthy");
        value["pending_projection"] = json!(1);
        assert!(sync_error(&value, true).is_some());
    }

    use super::*;

    #[test]
    fn upgrade_payload_contains_a_complete_cargo_workspace() {
        let staged = Temp::new().unwrap();
        let root = Path::new(env!("CARGO_MANIFEST_DIR"));
        for name in PAYLOAD {
            copy_tree(&root.join(name), &staged.0.join(name)).unwrap();
        }
        output(Command::new("cargo").current_dir(&staged.0).args([
            "metadata",
            "--offline",
            "--locked",
            "--no-deps",
            "--format-version=1",
        ]))
        .unwrap();
    }

    fn installation(source: Source, generation: u64) -> Installation {
        Installation {
            shelf_build: None,
            build: Some(source.build.clone()),
            receipt: Some(Receipt {
                source,
                generation,
                installed_at: now(),
            }),
        }
    }

    #[test]
    fn enrolled_shelf_must_match_before_skipping_a_release() {
        let mut state = installation(source("current", &["current"], "main"), 1);
        let mut source = state.receipt.as_ref().unwrap().source.clone();
        source.shelf = Some("shelf-current".into());
        assert!(state.matches_build(&source));
        state.shelf_build = Some("missing".into());
        assert!(!state.matches_build(&source));
        state.shelf_build = Some("shelf-current".into());
        assert!(state.matches_build(&source));
    }

    #[test]
    fn remote_preflight_rejects_superseded_sources_without_bootstrapping() {
        let newer = installation(source("new", &["new", "old"], "main"), 2);
        for (requested, observed) in [
            (source("old", &["old"], "main"), Some(1)),
            (source("new", &["new", "old"], "development"), Some(1)),
        ] {
            for force in [false, true] {
                let built = std::cell::Cell::new(false);
                let result = remote_install(&requested, newer.clone(), observed, force, || {
                    built.set(true);
                    Ok(newer.clone())
                });
                assert!(result.is_err(), "Superseded source was admitted");
                assert!(!built.get(), "Superseded source compiled a remote guard");
            }
        }
    }

    #[test]
    fn remote_preflight_skips_verified_releases_but_preserves_force_and_bootstrap() {
        let requested = source("new", &["new", "old"], "main");
        let current = installation(requested.clone(), 2);
        for (existing, force, should_build) in [
            (current.clone(), false, false),
            (current.clone(), true, true),
            (
                installation(source("old", &["old"], "main"), 1),
                false,
                true,
            ),
            (
                Installation {
                    shelf_build: None,
                    build: current.build.clone(),
                    receipt: None,
                },
                false,
                true,
            ),
        ] {
            let built = std::cell::Cell::new(false);
            let installed = remote_install(&requested, existing, Some(1), force, || {
                built.set(true);
                Ok(current.clone())
            })
            .unwrap();
            assert_eq!(built.get(), should_build);
            assert_eq!(installed, current);
        }
    }

    #[test]
    fn remote_preflight_keeps_the_locked_destination_check() {
        let temp = Temp::new().unwrap();
        let old = installation(source("old", &["old"], "main"), 1);
        let requested = source("middle", &["middle", "old"], "main");
        let entered = std::cell::Cell::new(false);
        let result = remote_install(&requested, old, Some(1), false, || {
            entered.set(true);
            save(
                &temp.0,
                source("new", &["new", "middle", "old"], "main"),
                None,
            )?;
            ordered_install(&temp.0, &requested, Some(1), |_| {
                fs::write(temp.0.join("published"), "stale")?;
                Ok(installation(requested.clone(), 2))
            })
        });
        assert!(entered.get());
        assert!(result.unwrap_err().to_string().contains("stale"));
        assert!(!temp.0.join("published").exists());
    }

    #[test]
    fn archived_snapshots_rebuild_companion_libraries_and_executables() {
        let temp = Temp::new().unwrap();
        let target = temp.0.join("target");
        // nice applies an adjustment; CI can start above normal priority.
        let parent_priority = unsafe { libc::getpriority(libc::PRIO_PROCESS, 0) };
        let expected_priority = (parent_priority + 10).min(19);
        let old = SystemTime::now() - std::time::Duration::from_secs(3600);
        for (name, stamp) in [
            ("first", "1111111111111111"),
            ("second", "2222222222222222"),
            ("unchanged", "2222222222222222"),
            ("rollback", "1111111111111111"),
        ] {
            let root = temp.0.join(name);
            fs::create_dir_all(root.join("src")).unwrap();
            fs::write(
                root.join("Cargo.toml"),
                "[package]\nname='hey-boss'\nversion='0.1.0'\nedition='2024'\nbuild='build.rs'\n\
                 [workspace]\nmembers=['packages/hey-boss-http','packages/hey-gh','packages/hey-proxy']\n\
                 default-members=['.','packages/hey-boss-http','packages/hey-gh','packages/hey-proxy']\n\
                 [dependencies]\nhey-boss-http={path='packages/hey-boss-http'}\nhey-gh={path='packages/hey-gh'}\n",
            )
            .unwrap();
            fs::write(
                root.join("Cargo.lock"),
                "version = 4\n[[package]]\nname = 'hey-boss'\nversion = '0.1.0'\n\
                 dependencies=['hey-boss-http','hey-gh']\n\
                 [[package]]\nname='hey-boss-http'\nversion='0.1.0'\n\
                 [[package]]\nname='hey-gh'\nversion='0.1.0'\n\
                 [[package]]\nname='hey-proxy'\nversion='0.1.0'\n",
            )
            .unwrap();
            fs::write(root.join("build.rs"), "fn main(){println!(\"cargo:rerun-if-changed=src\");let stamp=std::fs::read_to_string(\"src/stamp\").unwrap();println!(\"cargo:rustc-env=STAMP={stamp}\");let priority=std::process::Command::new(\"ps\").args([\"-o\",\"ni=\",\"-p\",&std::process::id().to_string()]).output().unwrap();assert!(priority.status.success());std::fs::write(\"build-priority\",priority.stdout).unwrap();}").unwrap();
            fs::write(
                root.join("src/main.rs"),
                "fn main(){assert_eq!(hey_boss_http::stamp(),env!(\"STAMP\"));assert_eq!(hey_gh::stamp(),env!(\"STAMP\"));println!(\"hey-boss 0.1.0 (build {})\",env!(\"STAMP\"));}",
            )
            .unwrap();
            let build_priority = |source: &Path| {
                fs::read_to_string(source.join("build-priority"))
                    .unwrap()
                    .trim()
                    .parse::<i32>()
                    .unwrap()
            };
            fs::write(root.join("src/stamp"), stamp).unwrap();
            for package in ["hey-boss-http", "hey-gh", "hey-proxy"] {
                let dir = root.join("packages").join(package);
                fs::create_dir_all(dir.join("src")).unwrap();
                fs::write(
                    dir.join("Cargo.toml"),
                    format!("[package]\nname='{package}'\nversion='0.1.0'\nedition='2024'\n"),
                )
                .unwrap();
                fs::write(dir.join("src/lib.rs"), "mod stamp;pub use stamp::stamp;").unwrap();
                fs::write(
                    dir.join("src/stamp.rs"),
                    format!("pub fn stamp()-> &'static str {{\"{stamp}\"}}"),
                )
                .unwrap();
                fs::write(
                    dir.join("src/main.rs"),
                    format!(
                        "fn main(){{println!(\"{{}}\",{}::stamp());}}",
                        package.replace('-', "_")
                    ),
                )
                .unwrap();
            }
            let mut files = Vec::new();
            collect(&root, &root, &mut files).unwrap();
            for path in files {
                fs::File::open(root.join(path))
                    .unwrap()
                    .set_modified(old)
                    .unwrap();
            }
            let bootstrap = temp.0.join("bootstrap");
            output(
                Command::new("sh")
                    .args(["-ec", &bootstrap_script()])
                    .env("upgrade_stage", &root)
                    .env("CARGO_TARGET_DIR", &bootstrap),
            )
            .unwrap();
            assert!(
                build_priority(&root) >= expected_priority,
                "Bootstrap priority {} should be at least {expected_priority} (parent {parent_priority})",
                build_priority(&root)
            );
            assert_eq!(
                installed_id(&root.join("guard")).as_deref(),
                Some(stamp),
                "The guard and its libraries must come from the new archived snapshot"
            );
            assert!(
                !bootstrap.join("release").exists(),
                "Bootstrap must leave release compilation to the installer"
            );
            for package in ["hey-boss-http", "hey-gh", "hey-proxy"] {
                assert!(
                    !bootstrap.join("debug").join(package).exists(),
                    "Bootstrap must not build companion executables"
                );
            }
            let previous_binary = fs::metadata(target.join("release/hey-boss"))
                .and_then(|m| m.modified())
                .ok();
            let binary = build(&root, &target).unwrap();
            assert!(
                build_priority(&target.join("source")) >= expected_priority,
                "Release priority {} should be at least {expected_priority} (parent {parent_priority})",
                build_priority(&target.join("source"))
            );
            for package in ["hey-boss-http", "hey-gh", "hey-proxy"] {
                let bytes =
                    output(&mut Command::new(target.join("release").join(package))).unwrap();
                assert_eq!(
                    String::from_utf8(bytes).unwrap().trim(),
                    stamp,
                    "{package} must come from the new snapshot"
                );
            }
            assert_eq!(
                installed_id(&binary).as_deref(),
                Some(stamp),
                "The new archived snapshot must not reuse the earlier stamp"
            );
            let modified = fs::metadata(&binary).unwrap().modified().unwrap();
            if name == "unchanged" {
                assert_eq!(
                    Some(modified),
                    previous_binary,
                    "Identical archives at different paths must reuse the executable"
                );
            }
            build(&root, &target).unwrap();
            assert_eq!(
                fs::metadata(&binary).unwrap().modified().unwrap(),
                modified,
                "Repeated builds must reuse the executable"
            );
        }
        assert_eq!(
            unsafe { libc::getpriority(libc::PRIO_PROCESS, 0) },
            parent_priority
        );
    }

    #[test]
    fn build_sources_preserve_unchanged_files_and_remove_obsolete_entries() {
        let temp = Temp::new().unwrap();
        let source = temp.0.join("snapshot");
        let target = temp.0.join("source");
        fs::create_dir(&source).unwrap();
        fs::write(source.join("same.rs"), "same").unwrap();
        fs::write(source.join("changed.rs"), "old").unwrap();
        fs::write(source.join("deleted.rs"), "deleted").unwrap();
        fs::write(source.join("file_to_dir"), "file").unwrap();
        fs::create_dir(source.join("dir_to_file")).unwrap();
        fs::write(source.join("dir_to_file/nested"), "nested").unwrap();
        sync_build_tree(&source, &target).unwrap();
        let original = fs::metadata(target.join("same.rs"))
            .unwrap()
            .modified()
            .unwrap();
        fs::write(source.join("changed.rs"), "new").unwrap();
        fs::File::open(source.join("changed.rs"))
            .unwrap()
            .set_modified(SystemTime::UNIX_EPOCH)
            .unwrap();
        fs::remove_file(source.join("deleted.rs")).unwrap();
        fs::remove_file(source.join("file_to_dir")).unwrap();
        fs::create_dir(source.join("file_to_dir")).unwrap();
        fs::remove_dir_all(source.join("dir_to_file")).unwrap();
        fs::write(source.join("dir_to_file"), "file").unwrap();
        sync_build_tree(&source, &target).unwrap();
        assert_eq!(
            fs::metadata(target.join("same.rs"))
                .unwrap()
                .modified()
                .unwrap(),
            original
        );
        assert_eq!(fs::read(target.join("changed.rs")).unwrap(), b"new");
        assert!(
            fs::metadata(target.join("changed.rs"))
                .unwrap()
                .modified()
                .unwrap()
                >= original
        );
        assert!(!target.join("deleted.rs").exists());
        assert!(target.join("file_to_dir").is_dir());
        assert!(target.join("dir_to_file").is_file());
        fs::remove_dir_all(&source).unwrap();
        sync_build_tree(&source, &target).unwrap();
        assert!(!target.exists());
    }
    #[test]
    fn source_identity_matches_compiler_identity() {
        assert_eq!(
            build_id(Path::new(env!("CARGO_MANIFEST_DIR"))).unwrap(),
            env!("HEY_BOSS_BUILD_ID")
        );
    }
    use std::sync::mpsc;

    fn source(commit: &str, ancestors: &[&str], kind: &str) -> Source {
        Source {
            shelf: None,
            kind: kind.into(),
            repository: Some("repo".into()),
            commit: Some(commit.into()),
            ancestors: ancestors.iter().map(|s| (*s).into()).collect(),
            build: commit.into(),
        }
    }
    fn save(state: &Path, source: Source, previous: Option<Receipt>) -> io::Result<()> {
        write_json(
            &state.join("upgrade-receipt.json"),
            &Receipt {
                generation: previous.map_or(1, |r| r.generation + 1),
                source,
                installed_at: now(),
            },
        )
    }
    #[test]
    fn old_staged_rollout_queued_after_newer_install_never_publishes() {
        let temp = Temp::new().unwrap();
        let state = temp.0.clone();
        let (entered_tx, entered_rx) = mpsc::channel();
        let (release_tx, release_rx) = mpsc::channel();
        let newer_state = state.clone();
        let newer = std::thread::spawn(move || {
            let new = source("new", &["new", "old"], "main");
            ordered_install(&newer_state, &new, None, |previous| {
                entered_tx.send(()).unwrap();
                release_rx.recv().unwrap();
                save(&newer_state, new.clone(), previous)
            })
        });
        entered_rx.recv().unwrap();
        let older_state = state.clone();
        let (queued_tx, queued_rx) = mpsc::channel();
        let older = std::thread::spawn(move || {
            let old = source("old", &["old"], "main");
            queued_tx.send(()).unwrap();
            ordered_install(&older_state, &old, None, |_| {
                fs::write(older_state.join("stale-published"), "bad")
            })
        });
        queued_rx.recv().unwrap();
        release_tx.send(()).unwrap();
        newer.join().unwrap().unwrap();
        assert!(
            older
                .join()
                .unwrap()
                .unwrap_err()
                .to_string()
                .contains("stale")
        );
        assert!(!state.join("stale-published").exists());
        let installed: Receipt = json(&state.join("upgrade-receipt.json")).unwrap();
        assert_eq!(installed.source.commit.as_deref(), Some("new"));
    }
    #[test]
    fn queued_development_is_rejected_after_new_main_and_failed_install_preserves_receipt() {
        let temp = Temp::new().unwrap();
        let initial = source("old", &["old"], "main");
        save(&temp.0, initial, None).unwrap();
        let newer = source("new", &["new", "old"], "main");
        ordered_install(&temp.0, &newer, Some(1), |previous| {
            save(&temp.0, newer.clone(), previous)
        })
        .unwrap();
        let dev = source("new", &["new", "old"], "development");
        assert!(
            ordered_install(&temp.0, &dev, Some(1), |_| -> io::Result<()> {
                panic!("stale dev published")
            })
            .is_err()
        );
        let before = fs::read(temp.0.join("upgrade-receipt.json")).unwrap();
        assert!(
            ordered_install(&temp.0, &dev, Some(2), |_| Err::<(), _>(error(
                "migration failed"
            )))
            .is_err()
        );
        assert_eq!(
            before,
            fs::read(temp.0.join("upgrade-receipt.json")).unwrap()
        );
    }
    fn options(source: Option<PathBuf>) -> Options {
        Options {
            wait: false,
            drain_queue: false,
            source,
            check: true,
            force: false,
            local_only: true,
            host: Vec::new(),
            json: true,
            inspect_installation: false,
            apply_snapshot: None,
            binary: None,
            observed_generation: None,
            reload_workers: None,
        }
    }
    fn fixture(root: &Path) {
        for name in PAYLOAD {
            let path = root.join(name);
            if [
                "src",
                "skills/hey-boss",
                "packages/git-shelf/src",
                "packages/hey-gh",
                "packages/hey-boss-http",
                "packages/hey-boss-sync",
                "packages/hey-boss-secrets",
                "packages/hey-proxy",
                "packages/hey-airplay",
                "packages/hey-code/rust",
                "packages/hey-model",
                "packages/hey-browser-lab/src",
                "packages/hey-browser-lab/rust",
                "packages/hey-browser-lab/skills",
                "assets",
                "tests",
            ]
            .contains(name)
            {
                fs::create_dir_all(&path).unwrap();
                fs::write(path.join("fixture"), name).unwrap();
            } else {
                fs::create_dir_all(path.parent().unwrap()).unwrap();
                fs::write(path, name).unwrap();
            }
        }
        for name in [
            "src/issues/web/components.css",
            "src/issues/web/commit-review.css",
            "src/issues/web/git-review/fixture",
        ] {
            let path = root.join(name);
            fs::create_dir_all(path.parent().unwrap()).unwrap();
            fs::write(path, name).unwrap();
        }
        git(root, &["init", "-b", "main"]).unwrap();
        git(root, &["add", "."]).unwrap();
        git(
            root,
            &[
                "-c",
                "user.name=Test",
                "-c",
                "user.email=test@example.invalid",
                "commit",
                "-m",
                "fixture",
            ],
        )
        .unwrap();
    }
    #[test]
    fn remembered_dirty_checkout_ships_committed_main_only_and_explicit_source_records_development()
    {
        let repo = Temp::new().unwrap();
        fixture(&repo.0);
        let state = Temp::new().unwrap();
        fs::write(
            state.0.join("upgrade-source"),
            repo.0.to_string_lossy().as_bytes(),
        )
        .unwrap();
        let clean = Temp::new().unwrap();
        let (main, _) = snapshot_at(&options(None), &clean.0, &state.0).unwrap();
        fs::write(repo.0.join("src/fixture"), "uncommitted work").unwrap();
        let normal = Temp::new().unwrap();
        let (again, _) = snapshot_at(&options(None), &normal.0, &state.0).unwrap();
        assert_eq!(main, again);
        assert_eq!(fs::read(normal.0.join("src/fixture")).unwrap(), b"src");
        let explicit = Temp::new().unwrap();
        let (dev, _) = snapshot_at(&options(Some(repo.0.clone())), &explicit.0, &state.0).unwrap();
        assert_eq!(dev.kind, "development");
        assert_eq!(main.commit, dev.commit);
        assert_ne!(main.build, dev.build);
        assert_eq!(
            fs::read(explicit.0.join("src/fixture")).unwrap(),
            b"uncommitted work"
        );
    }
    #[test]
    fn clean_main_archive_identity_matches_checkout_and_detects_native_asset_changes() {
        let repo = Temp::new().unwrap();
        fixture(&repo.0);
        let state = Temp::new().unwrap();
        let archive = Temp::new().unwrap();
        let (source, _) =
            snapshot_at(&options(Some(repo.0.clone())), &archive.0, &state.0).unwrap();
        assert_eq!(source.kind, "main");
        assert_eq!(source.build, build_id(&repo.0).unwrap());
        fs::write(repo.0.join("assets/fixture"), "changed").unwrap();
        assert_ne!(source.build, build_id(&repo.0).unwrap());
    }

    #[test]
    fn snapshot_fingerprint_matches_real_build_script_with_shared_path_stems() {
        let repo = Temp::new().unwrap();
        fixture(&repo.0);
        fs::write(repo.0.join("src/component.rs"), "module").unwrap();
        fs::create_dir(repo.0.join("src/component")).unwrap();
        fs::write(repo.0.join("src/component/nested.rs"), "nested module").unwrap();
        let helper = Temp::new().unwrap();
        let script = helper.0.join("build-script.rs");
        let executable = helper.0.join("build-script");
        fs::write(&script, include_str!("../build.rs")).unwrap();
        output(
            Command::new("rustc")
                .arg(&script)
                .arg("-o")
                .arg(&executable),
        )
        .unwrap();
        let bytes = output(Command::new(&executable).env("CARGO_MANIFEST_DIR", &repo.0)).unwrap();
        let text = String::from_utf8(bytes).unwrap();
        let compiler_id = text
            .lines()
            .find_map(|line| line.strip_prefix("cargo:rustc-env=HEY_BOSS_BUILD_ID="))
            .unwrap();
        assert_eq!(build_id(&repo.0).unwrap(), compiler_id);
    }
    #[test]
    fn invalid_hosts_and_corrupt_receipts_fail_before_publication() {
        for host in ["", "-oProxyCommand=bad", "devbox;touch bad", "devbox bad"] {
            assert!(ssh(host).is_err());
        }
        assert!(ssh("user@devbox").is_ok());
        let state = Temp::new().unwrap();
        fs::write(state.0.join("upgrade-receipt.json"), "invalid").unwrap();
        assert!(
            ordered_install(
                &state.0,
                &source("main", &["main"], "main"),
                None,
                |_| -> io::Result<()> { panic!("published despite corrupt receipt") }
            )
            .is_err()
        );
    }
}
