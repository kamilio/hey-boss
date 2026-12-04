//! Immutable Git batches and recoverable branch updates under one checkout lock.
use crate::issues::{Error, Result};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::{
    fs,
    io::Write,
    os::fd::AsRawFd,
    path::{Path, PathBuf},
    process::Command,
};

pub fn validate_branch(branch: &str) -> Result<()> {
    if branch.starts_with('-') || branch == "HEAD" || branch.starts_with("refs/") {
        return Err(Error::invalid(
            "Use a branch name such as main or release/docs",
        ));
    }
    let out = Command::new("git")
        .args(["check-ref-format", &format!("refs/heads/{branch}")])
        .output()?;
    if !out.status.success() {
        return Err(Error::invalid(
            "Use a branch name such as main or release/docs",
        ));
    }
    Ok(())
}

pub const PROMPT: &str = include_str!("watch.md");

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct Batch {
    pub machine: String,
    pub checkout: PathBuf,
    pub scope: String,
    pub branch: String,
    pub head: String,
    pub tree: String,
    pub index: String,
}
impl Batch {
    pub fn branch_name(&self) -> String {
        format!("publish/{}-{}", &self.head[..12], &self.tree[..12])
    }
    pub fn validate(&self) -> Result<()> {
        for oid in [&self.head, &self.tree, &self.index] {
            if ![40, 64].contains(&oid.len()) || !oid.bytes().all(|b| b.is_ascii_hexdigit()) {
                return Err(Error::invalid("Invalid watch batch digest"));
            }
        }
        if !self.checkout.is_absolute()
            || self.machine.is_empty()
            || !self.branch.starts_with("refs/heads/")
            || Path::new(&self.scope).is_absolute()
            || Path::new(&self.scope)
                .components()
                .any(|c| matches!(c, std::path::Component::ParentDir))
        {
            return Err(Error::invalid("Invalid watch checkout, scope or branch"));
        }
        Ok(())
    }
    pub fn prepare(&self, path: &Path, branch: &str) -> Result<()> {
        self.validate()?;
        git(
            &self.checkout,
            &[
                "config",
                &format!("branch.{branch}.gh-merge-base"),
                self.branch
                    .strip_prefix("refs/heads/")
                    .ok_or_else(|| Error::invalid("Invalid watch branch"))?,
            ],
        )?;
        if path.exists() {
            if git(
                path,
                &["rev-parse", "--path-format=absolute", "--git-common-dir"],
            )? != git(
                &self.checkout,
                &["rev-parse", "--path-format=absolute", "--git-common-dir"],
            )? {
                return Err(Error::conflict(
                    "Publishing worktree belongs to another repository",
                ));
            }
            if git(path, &["symbolic-ref", "HEAD"])? != format!("refs/heads/{branch}") {
                return Err(Error::conflict(
                    "Publishing worktree changed branches; inspect it before retrying",
                ));
            }
            git(path, &["merge-base", "--is-ancestor", &self.head, "HEAD"])?;
            return Ok(());
        }
        git(
            &self.checkout,
            &["cat-file", "-e", &format!("{}^{{commit}}", self.head)],
        )?;
        if git(
            &self.checkout,
            &["rev-parse", "--verify", &format!("refs/heads/{branch}")],
        )
        .is_ok()
        {
            git(&self.checkout, &["worktree", "add", utf8(path)?, branch])?;
            return Ok(());
        }
        git(
            &self.checkout,
            &["worktree", "add", "-b", branch, utf8(path)?, &self.head],
        )?;
        git(path, &["read-tree", "--reset", "-u", &self.tree])?;
        Ok(())
    }
}

pub fn git(cwd: &Path, args: &[&str]) -> Result<String> {
    let out = Command::new("git").current_dir(cwd).args(args).output()?;
    if !out.status.success() {
        return Err(Error::invalid(format!(
            "git {}: {}",
            args.first().unwrap_or(&""),
            String::from_utf8_lossy(&out.stderr).trim()
        )));
    }
    Ok(String::from_utf8(out.stdout)
        .map_err(|_| Error::invalid("Git returned non-UTF-8 metadata"))?
        .trim()
        .into())
}
fn utf8(path: &Path) -> Result<&str> {
    path.to_str()
        .ok_or_else(|| Error::invalid("Watch paths must be UTF-8"))
}
fn digest(bytes: &[u8]) -> String {
    format!("{:x}", Sha256::digest(bytes))
}
fn staged_digest(root: &Path) -> Result<String> {
    let out = Command::new("git")
        .current_dir(root)
        .args(["ls-files", "--stage", "-z"])
        .output()?;
    if !out.status.success() {
        return Err(Error::invalid("Cannot read Git staging"));
    }
    Ok(digest(&out.stdout))
}
fn index_bytes(path: &Path) -> Result<Vec<u8>> {
    match fs::read(path) {
        Ok(bytes) => Ok(bytes),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(Vec::new()),
        Err(e) => Err(e.into()),
    }
}
fn index_git(root: &Path, index: &Path, args: &[&str]) -> Result<()> {
    let out = Command::new("git")
        .current_dir(root)
        .env("GIT_INDEX_FILE", index)
        .args(args)
        .output()?;
    if !out.status.success() {
        return Err(Error::invalid(String::from_utf8_lossy(&out.stderr).trim()));
    }
    Ok(())
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Pending {
    pub job: String,
    pub key: String,
    pub batch: Batch,
    pub run: Option<String>,
    // Journal the exact index before advancing HEAD, so interruption is recoverable.
    pub merged: Option<String>,
    pub next_index: Option<String>,
}
#[derive(Serialize, Deserialize)]
struct SavedEdits {
    message: String,
    oid: Option<String>,
    restoring: bool,
}

pub struct Session {
    pub root: PathBuf,
    pub scope: String,
    pub state: PathBuf,
    pub pending: Option<Pending>,
    index: PathBuf,
    _lock: fs::File,
}
impl Session {
    fn check_git_operation(&self) -> Result<()> {
        for operation in [
            "rebase-merge",
            "rebase-apply",
            "MERGE_HEAD",
            "CHERRY_PICK_HEAD",
            "REVERT_HEAD",
        ] {
            let path = git(
                &self.root,
                &[
                    "rev-parse",
                    "--path-format=absolute",
                    "--git-path",
                    operation,
                ],
            )?;
            if Path::new(&path).exists() {
                return Err(Error::conflict(
                    "Auto-pull stopped: finish the existing Git operation before restarting the watcher",
                ));
            }
        }
        Ok(())
    }
    fn write_saved_edits(&self, saved: &SavedEdits) -> Result<()> {
        let mut file = tempfile::NamedTempFile::new_in(&self.state)?;
        file.write_all(&serde_json::to_vec(saved)?)?;
        file.as_file().sync_all()?;
        file.persist(self.state.join("saved-edits.json"))
            .map_err(|e| e.error)?;
        fs::File::open(&self.state)?.sync_all()?;
        Ok(())
    }
    fn restore_edits(&self) -> Result<()> {
        let path = self.state.join("saved-edits.json");
        let mut saved: SavedEdits = match fs::read(&path) {
            Ok(bytes) => serde_json::from_slice(&bytes)?,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(()),
            Err(e) => return Err(e.into()),
        };
        // The message is journaled before stash push, so a crash between saving
        // the stash and recording its object ID still leaves a discoverable copy.
        if saved.oid.is_none() {
            saved.oid = git(&self.root, &["stash", "list", "--format=%H %gs"])?
                .lines()
                .find(|line| line.ends_with(&saved.message))
                .and_then(|line| line.split_once(' ').map(|(oid, _)| oid.to_owned()));
        }
        let Some(oid) = saved.oid.clone() else {
            fs::remove_file(path)?;
            return Ok(());
        };
        let recovery = || {
            Error::conflict(format!(
                "Local edits are preserved in Git stash {oid}. Inspect Git status and resolve the interrupted update or restore conflict before restarting. Recovery record: {}. Remove that record only after the edits are restored; the backup is retained.",
                path.display()
            ))
        };
        if saved.restoring
            || self.check_git_operation().is_err()
            || !git(
                &self.root,
                &["status", "--porcelain", "--untracked-files=normal"],
            )?
            .is_empty()
        {
            return Err(recovery());
        }
        saved.restoring = true;
        self.write_saved_edits(&saved)?;
        if let Err(error) = git(&self.root, &["stash", "apply", "--index", &oid]) {
            return Err(Error::conflict(format!(
                "{}\n{}",
                error.message,
                recovery().message
            )));
        }
        fs::remove_file(path)?;
        // Never pop someone else's stash, including one created during the update.
        let stashes = git(&self.root, &["stash", "list", "--format=%H %gd"])?;
        if let Some(reference) = stashes.lines().find_map(|line| {
            let (head, reference) = line.split_once(' ')?;
            (head == oid).then_some(reference)
        }) {
            git(&self.root, &["stash", "drop", reference])?;
        }
        eprintln!("Restored local edits, staging, and untracked files.");
        Ok(())
    }
    /// Fetch before moving files. Publishing owns this checkout until reconciliation.
    pub fn sync_branch(&self, branch: &str, pull: bool) -> Result<bool> {
        validate_branch(branch)?;
        if self.pending.is_some() {
            return Ok(false);
        }
        self.restore_edits()?;
        self.check_git_operation()?;
        let before = git(&self.root, &["rev-parse", "HEAD"])?;
        let previous = git(&self.root, &["symbolic-ref", "--short", "HEAD"])?;
        let target = if pull {
            let remote = git(
                &self.root,
                &["config", "--get", &format!("branch.{branch}.remote")],
            )
            .unwrap_or_else(|_| "origin".into());
            let out = Command::new("git")
                .current_dir(&self.root)
                .args([
                    "fetch",
                    "--no-tags",
                    "--",
                    &remote,
                    &format!("refs/heads/{branch}"),
                ])
                .env("GIT_TERMINAL_PROMPT", "0")
                .stdin(std::process::Stdio::null())
                .output()?;
            if !out.status.success() {
                // Do not publish a batch on the wrong branch after a failed fetch.
                if previous != branch {
                    return Err(Error::conflict(format!(
                        "Could not fetch {branch}; checkout remains on {previous}. Local edits are unchanged: {}",
                        String::from_utf8_lossy(&out.stderr).trim()
                    )));
                }
                eprintln!(
                    "Auto-pull failed; still watching, retrying in one minute: {}",
                    String::from_utf8_lossy(&out.stderr).trim()
                );
                return Ok(false);
            }
            Some(git(&self.root, &["rev-parse", "FETCH_HEAD"])?)
        } else {
            None
        };
        if previous == branch
            && target.as_ref().is_none_or(|head| {
                git(&self.root, &["merge-base", "--is-ancestor", head, "HEAD"]).is_ok()
            })
        {
            return Ok(false);
        }
        // Ignored files are intentionally outside the backup. Refuse an update
        // that would replace one (including a whole ignored directory).
        let destination = target.clone().unwrap_or_else(|| {
            let local = format!("refs/heads/{branch}");
            if git(&self.root, &["show-ref", "--verify", &local]).is_ok() {
                local
            } else {
                format!("refs/remotes/origin/{branch}")
            }
        });
        let ignored = git(
            &self.root,
            &[
                "ls-files",
                "--others",
                "--ignored",
                "--exclude-standard",
                "--directory",
                "-z",
            ],
        )?;
        let tracked = git(
            &self.root,
            &["ls-tree", "-r", "--name-only", "-z", &destination],
        )?;
        if let Some(path) = ignored.split('\0').filter(|p| !p.is_empty()).find(|path| {
            tracked.split('\0').any(|file| {
                file == *path
                    || (path.ends_with('/') && file.starts_with(path))
                    || path.starts_with(&format!("{file}/"))
            })
        }) {
            return Err(Error::conflict(format!(
                "Branch update would overwrite ignored path {path}; local files were left unchanged."
            )));
        }
        if !git(
            &self.root,
            &["status", "--porcelain", "--untracked-files=normal"],
        )?
        .is_empty()
        {
            let mut saved = SavedEdits {
                message: format!("hey-boss watch {}", crate::issues::worker::random_id()?),
                oid: None,
                restoring: false,
            };
            self.write_saved_edits(&saved)?;
            git(
                &self.root,
                &[
                    "stash",
                    "push",
                    "--include-untracked",
                    "--message",
                    &saved.message,
                ],
            )?;
            saved.oid = git(&self.root, &["stash", "list", "--format=%H %gs"])?
                .lines()
                .find(|line| line.ends_with(&saved.message))
                .and_then(|line| line.split_once(' ').map(|(oid, _)| oid.to_owned()));
            if saved.oid.is_none() {
                return Err(Error::conflict(
                    "Could not locate the saved local edits; branch update stopped",
                ));
            }
            self.write_saved_edits(&saved)?;
            eprintln!("Saved local edits temporarily while updating {branch}.");
        }
        let update = (|| -> Result<()> {
            if previous != branch {
                eprintln!("Switching from {previous} to {branch}.");
                if git(
                    &self.root,
                    &["show-ref", "--verify", &format!("refs/heads/{branch}")],
                )
                .is_err()
                    && let Some(head) = &target
                {
                    git(
                        &self.root,
                        &["switch", "--no-overwrite-ignore", "-c", branch, head],
                    )?;
                } else {
                    git(
                        &self.root,
                        &["switch", "--no-overwrite-ignore", "--", branch],
                    )?;
                }
                eprintln!("Switched from {previous} to {branch}.");
            }
            if let Some(head) = &target {
                git(
                    &self.root,
                    &[
                        "-c",
                        "rebase.updateRefs=false",
                        "rebase",
                        "--no-autostash",
                        head,
                    ],
                )?;
                eprintln!("Updated {branch} from upstream with rebase.");
            }
            Ok(())
        })();
        if let Err(error) = update {
            // A failed rebase must not strand the user's edits behind the backup.
            if self.check_git_operation().is_err() {
                git(&self.root, &["rebase", "--abort"])?;
            }
            if git(&self.root, &["symbolic-ref", "--short", "HEAD"])? != previous {
                git(
                    &self.root,
                    &["switch", "--no-overwrite-ignore", "--", &previous],
                )?;
                eprintln!("Returned to {previous} after the failed update.");
            }
            self.restore_edits()?;
            return Err(Error::conflict(format!(
                "Branch update stopped; local edits were preserved: {}",
                error.message
            )));
        }
        self.restore_edits()?;
        Ok(previous != branch || git(&self.root, &["rev-parse", "HEAD"])? != before)
    }
    pub fn open(cwd: &Path) -> Result<Self> {
        let root = PathBuf::from(git(cwd, &["rev-parse", "--show-toplevel"])?).canonicalize()?;
        let cwd = cwd.canonicalize()?;
        let scope = utf8(
            cwd.strip_prefix(&root)
                .map_err(|_| Error::invalid("Directory is outside its checkout"))?,
        )?
        .to_owned();
        let state =
            PathBuf::from(git(&root, &["rev-parse", "--absolute-git-dir"])?).join("hey-boss-watch");
        fs::create_dir_all(&state)?;
        let lock = fs::OpenOptions::new()
            .create(true)
            .truncate(false)
            .write(true)
            .open(state.join("lock"))?;
        if unsafe { libc::flock(lock.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) } != 0 {
            return Err(Error::conflict(
                "This checkout already has a running watch session",
            ));
        }
        let pending: Option<Pending> = match fs::read(state.join("pending.json")) {
            Ok(bytes) => Some(serde_json::from_slice(&bytes)?),
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => None,
            Err(e) => return Err(e.into()),
        };
        if let Some(p) = &pending {
            p.batch.validate()?;
            if p.batch.checkout != root {
                return Err(Error::conflict(
                    "Checkout moved since its pending batch; reconcile it at its original location",
                ));
            }
        }
        let index = PathBuf::from(git(
            &root,
            &["rev-parse", "--path-format=absolute", "--git-path", "index"],
        )?);
        Ok(Self {
            root,
            scope,
            state,
            pending,
            index,
            _lock: lock,
        })
    }
    fn pathspec(&self) -> String {
        if self.scope.is_empty() {
            ".".into()
        } else {
            format!(":(top,literal){}", self.scope)
        }
    }
    pub fn capture(&self, machine: &str) -> Result<Batch> {
        if !git(&self.root, &["ls-files", "--unmerged"])?.is_empty() {
            return Err(Error::conflict(
                "Resolve the checkout's merge conflicts before watching",
            ));
        }
        let head = git(&self.root, &["rev-parse", "HEAD"])?;
        let branch = git(&self.root, &["symbolic-ref", "HEAD"])?;
        let index = staged_digest(&self.root)?;
        if git(
            &self.root,
            &["status", "--porcelain", "--", &self.pathspec()],
        )?
        .is_empty()
        {
            let tree = git(&self.root, &["rev-parse", "HEAD^{tree}"])?;
            return Ok(Batch {
                machine: machine.into(),
                checkout: self.root.clone(),
                scope: self.scope.clone(),
                branch,
                head,
                tree,
                index,
            });
        }
        let dir = tempfile::tempdir_in(&self.state)?;
        let staged = dir.path().join("index");
        index_git(&self.root, &staged, &["read-tree", &head])?;
        index_git(&self.root, &staged, &["add", "-A", "--", &self.pathspec()])?;
        let out = Command::new("git")
            .current_dir(&self.root)
            .env("GIT_INDEX_FILE", &staged)
            .args(["write-tree"])
            .output()?;
        if !out.status.success() {
            return Err(Error::invalid(String::from_utf8_lossy(&out.stderr)));
        }
        let tree = String::from_utf8(out.stdout)
            .map_err(|_| Error::invalid("Invalid Git tree"))?
            .trim()
            .to_owned();
        if git(&self.root, &["rev-parse", "HEAD"])? != head || staged_digest(&self.root)? != index {
            return Err(Error::conflict(
                "Checkout changed while capturing the batch; retry after it settles",
            ));
        }
        Ok(Batch {
            machine: machine.into(),
            checkout: self.root.clone(),
            scope: self.scope.clone(),
            branch,
            head,
            tree,
            index,
        })
    }
    pub fn dirty(&self, batch: &Batch) -> Result<bool> {
        Ok(git(
            &self.root,
            &["rev-parse", &format!("{}^{{tree}}", batch.head)],
        )? != batch.tree)
    }
    pub fn save(&mut self, pending: Pending) -> Result<()> {
        let mut file = tempfile::NamedTempFile::new_in(&self.state)?;
        file.write_all(&serde_json::to_vec(&pending)?)?;
        file.as_file().sync_all()?;
        file.persist(self.state.join("pending.json"))
            .map_err(|e| e.error)?;
        fs::File::open(&self.state)?.sync_all()?;
        self.pending = Some(pending);
        Ok(())
    }
    pub fn begin(&mut self, job: &str, batch: Batch) -> Result<()> {
        let previous_tree = self
            .pending
            .as_ref()
            .map(|p| p.batch.tree.clone())
            .filter(|t| *t != batch.tree);
        let key = format!("watch-{}", crate::issues::worker::random_id()?);
        git(
            &self.root,
            &[
                "update-ref",
                &format!("refs/hey-boss/watch/{}", batch.tree),
                &batch.tree,
            ],
        )?;
        self.save(Pending {
            job: job.into(),
            key,
            batch,
            run: None,
            merged: None,
            next_index: None,
        })?;
        if let Some(tree) = previous_tree {
            git(
                &self.root,
                &["update-ref", "-d", &format!("refs/hey-boss/watch/{tree}")],
            )?;
        }
        Ok(())
    }
    pub fn reconcile(&mut self, merged: &str) -> Result<()> {
        let mut pending = self
            .pending
            .clone()
            .ok_or_else(|| Error::invalid("No pending batch"))?;
        let b = &pending.batch;
        if git(&self.root, &["rev-parse", &format!("{merged}^{{tree}}")])? != b.tree {
            return Err(Error::conflict(
                "Published changes include upstream edits; reconcile this checkout before starting another batch",
            ));
        }
        if git(&self.root, &["symbolic-ref", "HEAD"])? != b.branch {
            return Err(Error::conflict(
                "Checkout branch changed while publishing; source files were preserved",
            ));
        }
        let head = git(&self.root, &["rev-parse", "HEAD"])?;
        let current = index_bytes(&self.index)?;
        // If HEAD advanced but the process died before installing the index, finish its journal.
        if head == merged && pending.merged.as_deref() == Some(merged) {
            if staged_digest(&self.root)? == b.index {
                let next = fs::read(self.state.join("next-index"))?;
                if pending.next_index.as_deref() != Some(&digest(&next)) {
                    return Err(Error::conflict("Watch index journal changed"));
                }
                self.install_index(&current, &next, None)?;
            } else if pending.next_index.as_deref() != Some(&digest(&current)) {
                return Err(Error::conflict(
                    "Index changed during interrupted reconciliation; source files were preserved",
                ));
            }
        } else {
            if head != b.head || staged_digest(&self.root)? != b.index {
                return Err(Error::conflict(
                    "HEAD or staging changed while publishing; source files were preserved",
                ));
            }
            let next = self.state.join("next-index");
            if current.is_empty() {
                let _ = fs::remove_file(&next);
            } else {
                fs::write(&next, &current)?;
            }
            index_git(
                &self.root,
                &next,
                &["reset", merged, "--", &self.pathspec()],
            )?;
            let bytes = fs::read(&next)?;
            fs::File::open(&next)?.sync_all()?;
            pending.merged = Some(merged.into());
            pending.next_index = Some(digest(&bytes));
            self.save(pending.clone())?;
            self.install_index(
                &current,
                &bytes,
                Some((&pending.batch.branch, merged, &pending.batch.head)),
            )?;
        }
        fs::remove_file(self.state.join("pending.json"))?;
        self.pending = None;
        let _ = fs::remove_file(self.state.join("next-index"));
        git(
            &self.root,
            &[
                "update-ref",
                "-d",
                &format!("refs/hey-boss/watch/{}", pending.batch.tree),
            ],
        )?;
        let published = format!("refs/heads/{}", pending.batch.branch_name());
        if let Ok(commit) = git(&self.root, &["rev-parse", "--verify", &published]) {
            if git(&self.root, &["rev-parse", &format!("{commit}^{{tree}}")])? == pending.batch.tree
            {
                git(&self.root, &["update-ref", "-d", &published, &commit])?;
                let _ = git(
                    &self.root,
                    &[
                        "config",
                        "--remove-section",
                        &format!("branch.{}", pending.batch.branch_name()),
                    ],
                );
            }
        }
        Ok(())
    }
    fn install_index(
        &self,
        expected: &[u8],
        next: &[u8],
        advance: Option<(&str, &str, &str)>,
    ) -> Result<()> {
        let path = self.index.with_extension("lock");
        let mut lock = fs::OpenOptions::new()
            .create_new(true)
            .write(true)
            .open(&path)
            .map_err(|e| Error::conflict(format!("Cannot lock Git index: {e}")))?;
        let result = (|| -> Result<()> {
            if index_bytes(&self.index)? != expected {
                return Err(Error::conflict(
                    "Git index changed; source files were preserved",
                ));
            }
            lock.write_all(next)?;
            lock.sync_all()?;
            if let Some((branch, merged, old)) = advance {
                git(&self.root, &["update-ref", branch, merged, old])?;
            }
            fs::rename(&path, &self.index)?;
            fs::File::open(self.index.parent().unwrap())?.sync_all()?;
            Ok(())
        })();
        if result.is_err() {
            let _ = fs::remove_file(path);
        }
        result
    }
    pub fn relevant(&self, paths: &[PathBuf]) -> bool {
        paths.iter().any(|p| {
            p.starts_with(self.root.join(&self.scope))
                && !p.starts_with(self.root.join(".git"))
                && p.to_str().is_some_and(|s| {
                    Command::new("git")
                        .current_dir(&self.root)
                        .args(["check-ignore", "--quiet", "--", s])
                        .status()
                        .is_ok_and(|s| !s.success())
                })
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn repo() -> tempfile::TempDir {
        let root = tempfile::Builder::new()
            .prefix(".watch-test-")
            .tempdir_in(".")
            .unwrap();
        git(root.path(), &["init", "-b", "main"]).unwrap();
        for (k, v) in [
            ("user.email", "fixture@example.com"),
            ("user.name", "Fixture"),
            ("commit.gpgsign", "false"),
            ("core.hooksPath", "/dev/null"),
        ] {
            git(root.path(), &["config", k, v]).unwrap();
        }
        fs::create_dir(root.path().join("docs")).unwrap();
        fs::write(root.path().join("docs/a.md"), "original\n").unwrap();
        fs::write(root.path().join("other"), "outside\n").unwrap();
        fs::write(root.path().join(".gitignore"), "ignored/\n").unwrap();
        git(root.path(), &["add", "."]).unwrap();
        git(root.path(), &["commit", "-m", "Initial"]).unwrap();
        root
    }
    fn commit_tree(root: &Path, tree: &str, parent: &str) -> String {
        git(
            root,
            &["commit-tree", tree, "-p", parent, "-m", "Published"],
        )
        .unwrap()
    }
    #[test]
    fn scoped_batch_preserves_new_edits_and_outside_staging_after_squash_merge() {
        let root = repo();
        fs::write(root.path().join("other"), "staged outside\n").unwrap();
        git(root.path(), &["add", "other"]).unwrap();
        fs::write(root.path().join("docs/a.md"), "first batch\n").unwrap();
        fs::write(root.path().join("docs/new.md"), "new document\n").unwrap();
        let mut session = Session::open(&root.path().join("docs")).unwrap();
        let b = session.capture("machine").unwrap();
        assert!(session.dirty(&b).unwrap());
        assert_eq!(
            git(root.path(), &["show", &format!("{}:other", b.tree)]).unwrap(),
            "outside"
        );
        let merged = commit_tree(root.path(), &b.tree, &b.head);
        session.begin("docs", b.clone()).unwrap();
        fs::write(root.path().join("docs/a.md"), "newer edit\n").unwrap();
        session.reconcile(&merged).unwrap();
        assert_eq!(
            fs::read_to_string(root.path().join("docs/a.md")).unwrap(),
            "newer edit\n"
        );
        assert_eq!(
            git(root.path(), &["diff", "--cached", "--name-only"]).unwrap(),
            "other"
        );
        assert_eq!(
            git(root.path(), &["diff", "--name-only"]).unwrap(),
            "docs/a.md"
        );
        assert!(session.pending.is_none());
        assert_ne!(session.capture("machine").unwrap().tree, b.tree);
    }
    #[test]
    fn captures_deletions_renames_untracked_and_ignores_build_files() {
        let root = repo();
        fs::rename(root.path().join("docs/a.md"), root.path().join("docs/b.md")).unwrap();
        fs::create_dir(root.path().join("ignored")).unwrap();
        fs::write(root.path().join("ignored/build"), "ignored").unwrap();
        let session = Session::open(root.path()).unwrap();
        let b = session.capture("machine").unwrap();
        let files = git(root.path(), &["ls-tree", "-r", "--name-only", &b.tree]).unwrap();
        assert!(files.contains("docs/b.md"));
        assert!(!files.contains("docs/a.md"));
        assert!(!files.contains("ignored/build"));
        let work = root
            .path()
            .parent()
            .unwrap()
            .join(format!(".watch-tree-{}", &b.tree[..12]));
        b.prepare(&work, "publish-fixture").unwrap();
        assert!(work.join("docs/b.md").exists());
        assert!(!work.join("docs/a.md").exists());
        git(
            root.path(),
            &["worktree", "remove", "--force", utf8(&work).unwrap()],
        )
        .unwrap();
    }
    #[test]
    fn staging_changes_and_second_watchers_are_rejected_without_touching_files() {
        let root = repo();
        let mut session = Session::open(root.path()).unwrap();
        assert!(Session::open(&root.path().join("docs")).is_err());
        fs::write(root.path().join("docs/a.md"), "batch\n").unwrap();
        let b = session.capture("machine").unwrap();
        let merged = commit_tree(root.path(), &b.tree, &b.head);
        session.begin("docs", b.clone()).unwrap();
        git(root.path(), &["add", "docs/a.md"]).unwrap();
        let before = fs::read(&session.index).unwrap();
        assert!(session.reconcile(&merged).is_err());
        assert_eq!(git(root.path(), &["rev-parse", "HEAD"]).unwrap(), b.head);
        assert_eq!(before, fs::read(&session.index).unwrap());
    }
    #[test]
    fn pending_batch_survives_restart_and_reconciliation_is_recoverable() {
        let root = repo();
        fs::write(root.path().join("docs/a.md"), "batch\n").unwrap();
        let mut session = Session::open(root.path()).unwrap();
        let b = session.capture("machine").unwrap();
        session.begin("docs", b.clone()).unwrap();
        drop(session);
        let mut session = Session::open(root.path()).unwrap();
        let merged = commit_tree(root.path(), &b.tree, &b.head);
        let next = session.state.join("next-index");
        fs::copy(&session.index, &next).unwrap();
        index_git(
            &session.root,
            &next,
            &["reset", &merged, "--", &session.pathspec()],
        )
        .unwrap();
        let mut p = session.pending.clone().unwrap();
        p.merged = Some(merged.clone());
        p.next_index = Some(digest(&fs::read(next).unwrap()));
        session.save(p).unwrap();
        git(root.path(), &["update-ref", &b.branch, &merged, &b.head]).unwrap();
        session.reconcile(&merged).unwrap();
        assert!(
            git(root.path(), &["status", "--porcelain"])
                .unwrap()
                .is_empty()
        );
    }
    fn pull_pair() -> (tempfile::TempDir, tempfile::TempDir) {
        let upstream = repo();
        let checkout = tempfile::Builder::new()
            .prefix(".pull-test-")
            .tempdir_in(".")
            .unwrap();
        git(
            checkout.path(),
            &[
                "clone",
                "--origin",
                "elsewhere",
                utf8(&upstream.path().canonicalize().unwrap()).unwrap(),
                ".",
            ],
        )
        .unwrap();
        for (key, value) in [
            ("user.email", "fixture@example.com"),
            ("user.name", "Fixture"),
            ("commit.gpgsign", "false"),
            ("core.hooksPath", "/dev/null"),
        ] {
            git(checkout.path(), &["config", key, value]).unwrap();
        }
        (upstream, checkout)
    }
    #[test]
    fn auto_pull_rebases_local_commits_and_keeps_upstream_changes_out_of_batches() {
        let (upstream, checkout) = pull_pair();
        fs::write(upstream.path().join("docs/a.md"), "upstream update\n").unwrap();
        git(upstream.path(), &["commit", "-am", "Upstream update"]).unwrap();
        let upstream_head = git(upstream.path(), &["rev-parse", "HEAD"]).unwrap();
        fs::write(checkout.path().join("other"), "local commit\n").unwrap();
        git(checkout.path(), &["commit", "-am", "Local commit"]).unwrap();
        git(checkout.path(), &["config", "pull.ff", "only"]).unwrap();
        let session = Session::open(&checkout.path().join("docs")).unwrap();
        assert!(session.sync_branch("main", true).unwrap());
        assert_eq!(
            git(checkout.path(), &["rev-parse", "HEAD^"]).unwrap(),
            upstream_head
        );
        assert!(
            git(
                checkout.path(),
                &["rev-list", "--merges", &format!("{upstream_head}..HEAD")]
            )
            .unwrap()
            .is_empty()
        );
        assert_eq!(
            fs::read_to_string(checkout.path().join("other")).unwrap(),
            "local commit\n"
        );
        assert!(!session.dirty(&session.capture("machine").unwrap()).unwrap());
        assert!(!session.sync_branch("main", true).unwrap());
    }
    #[test]
    fn auto_pull_preserves_edits_and_waits_for_persisted_publishing_batches() {
        let (upstream, checkout) = pull_pair();
        fs::write(upstream.path().join("docs/a.md"), "upstream update\n").unwrap();
        git(upstream.path(), &["commit", "-am", "Upstream update"]).unwrap();
        let mut session = Session::open(&checkout.path().join("docs")).unwrap();
        fs::write(checkout.path().join("other"), "staged edit\n").unwrap();
        git(checkout.path(), &["add", "other"]).unwrap();
        fs::write(checkout.path().join("other"), "staged and unstaged edit\n").unwrap();
        fs::write(checkout.path().join("new-file"), "untracked\n").unwrap();
        let staged = git(checkout.path(), &["diff", "--cached"]).unwrap();
        let unstaged = git(checkout.path(), &["diff"]).unwrap();
        assert!(session.sync_branch("main", true).unwrap());
        assert_eq!(git(checkout.path(), &["diff", "--cached"]).unwrap(), staged);
        assert_eq!(git(checkout.path(), &["diff"]).unwrap(), unstaged);
        assert_eq!(
            fs::read_to_string(checkout.path().join("new-file")).unwrap(),
            "untracked\n"
        );
        assert_eq!(
            fs::read_to_string(checkout.path().join("docs/a.md")).unwrap(),
            "upstream update\n"
        );
        assert!(git(checkout.path(), &["stash", "list"]).unwrap().is_empty());
        session
            .begin("docs", session.capture("machine").unwrap())
            .unwrap();
        fs::write(upstream.path().join("docs/a.md"), "next update\n").unwrap();
        git(upstream.path(), &["commit", "-am", "Next update"]).unwrap();
        let head = git(checkout.path(), &["rev-parse", "HEAD"]).unwrap();
        assert!(!session.sync_branch("main", true).unwrap());
        drop(session);
        let session = Session::open(&checkout.path().join("docs")).unwrap();
        assert!(!session.sync_branch("main", true).unwrap());
        assert_eq!(git(checkout.path(), &["rev-parse", "HEAD"]).unwrap(), head);
    }
    #[test]
    fn auto_pull_survives_ssh_failure_and_retries_without_changing_the_checkout() {
        let (upstream, checkout) = pull_pair();
        fs::write(upstream.path().join("docs/a.md"), "upstream update\n").unwrap();
        git(upstream.path(), &["commit", "-am", "Upstream update"]).unwrap();
        let session = Session::open(checkout.path()).unwrap();
        let before = session.capture("machine").unwrap();
        git(
            checkout.path(),
            &[
                "remote",
                "set-url",
                "elsewhere",
                "ssh://git@unreachable/repo",
            ],
        )
        .unwrap();
        git(
            checkout.path(),
            &[
                "config",
                "core.sshCommand",
                "sh -c 'echo \"kex_exchange_identification: read: Connection reset by peer\" >&2; exit 255'",
            ],
        )
        .unwrap();
        assert!(!session.sync_branch("main", true).unwrap());
        assert_eq!(session.capture("machine").unwrap(), before);
        assert!(!session.dirty(&before).unwrap());
        assert!(session.pending.is_none());
        git(
            checkout.path(),
            &[
                "remote",
                "set-url",
                "elsewhere",
                utf8(&upstream.path().canonicalize().unwrap()).unwrap(),
            ],
        )
        .unwrap();
        assert!(session.sync_branch("main", true).unwrap());
        assert_eq!(
            git(checkout.path(), &["rev-parse", "HEAD"]).unwrap(),
            git(upstream.path(), &["rev-parse", "HEAD"]).unwrap()
        );
        assert!(!session.dirty(&session.capture("machine").unwrap()).unwrap());
    }
    #[test]
    fn failed_rebase_restores_local_edits_and_original_commit() {
        let (upstream, checkout) = pull_pair();
        fs::write(upstream.path().join("docs/a.md"), "upstream version\n").unwrap();
        git(upstream.path(), &["commit", "-am", "Upstream update"]).unwrap();
        fs::write(checkout.path().join("docs/a.md"), "local version\n").unwrap();
        git(checkout.path(), &["commit", "-am", "Local update"]).unwrap();
        fs::write(checkout.path().join("other"), "unsaved edit\n").unwrap();
        let session = Session::open(checkout.path()).unwrap();
        let before = session.capture("machine").unwrap();
        assert!(
            session
                .sync_branch("main", true)
                .unwrap_err()
                .message
                .contains("local edits were preserved")
        );
        assert_eq!(session.capture("machine").unwrap(), before);
        session.check_git_operation().unwrap();
        assert!(git(checkout.path(), &["stash", "list"]).unwrap().is_empty());
    }

    #[test]
    fn switching_branch_keeps_old_commits_and_restores_edits_on_updated_main() {
        let (upstream, checkout) = pull_pair();
        git(checkout.path(), &["switch", "-c", "old-topic"]).unwrap();
        fs::write(checkout.path().join("topic"), "old commit\n").unwrap();
        git(checkout.path(), &["add", "topic"]).unwrap();
        git(checkout.path(), &["commit", "-m", "Topic commit"]).unwrap();
        let topic = git(checkout.path(), &["rev-parse", "HEAD"]).unwrap();
        fs::write(checkout.path().join("other"), "local edit\n").unwrap();
        git(checkout.path(), &["add", "other"]).unwrap();
        fs::write(checkout.path().join("new-file"), "untracked\n").unwrap();
        fs::write(upstream.path().join("docs/a.md"), "new main\n").unwrap();
        git(upstream.path(), &["commit", "-am", "Main update"]).unwrap();
        let session = Session::open(checkout.path()).unwrap();
        assert!(session.sync_branch("main", true).unwrap());
        assert_eq!(
            git(checkout.path(), &["symbolic-ref", "--short", "HEAD"]).unwrap(),
            "main"
        );
        assert_eq!(
            git(checkout.path(), &["rev-parse", "old-topic"]).unwrap(),
            topic
        );
        assert!(!checkout.path().join("topic").exists());
        assert_eq!(
            git(checkout.path(), &["diff", "--cached", "--name-only"]).unwrap(),
            "other"
        );
        assert_eq!(
            fs::read_to_string(checkout.path().join("new-file")).unwrap(),
            "untracked\n"
        );
        assert_eq!(
            fs::read_to_string(checkout.path().join("docs/a.md")).unwrap(),
            "new main\n"
        );
    }

    #[test]
    fn restore_conflict_keeps_backup_and_prevents_a_second_application() {
        let (upstream, checkout) = pull_pair();
        fs::write(upstream.path().join("docs/a.md"), "upstream version\n").unwrap();
        git(upstream.path(), &["commit", "-am", "Upstream update"]).unwrap();
        fs::write(checkout.path().join("docs/a.md"), "uncommitted version\n").unwrap();
        fs::write(checkout.path().join("new-file"), "untracked\n").unwrap();
        let session = Session::open(checkout.path()).unwrap();
        assert!(
            session
                .sync_branch("main", true)
                .unwrap_err()
                .message
                .contains("preserved in Git stash")
        );
        let saved: SavedEdits =
            serde_json::from_slice(&fs::read(session.state.join("saved-edits.json")).unwrap())
                .unwrap();
        assert_eq!(
            git(
                checkout.path(),
                &["show", &format!("{}:docs/a.md", saved.oid.unwrap())]
            )
            .unwrap(),
            "uncommitted version"
        );
        let status = git(checkout.path(), &["status", "--porcelain"]).unwrap();
        drop(session);
        let session = Session::open(checkout.path()).unwrap();
        assert!(session.sync_branch("main", true).is_err());
        assert_eq!(
            git(checkout.path(), &["status", "--porcelain"]).unwrap(),
            status
        );
    }

    #[test]
    fn interrupted_stash_is_found_and_restored_without_touching_existing_stashes() {
        let (_upstream, checkout) = pull_pair();
        fs::write(checkout.path().join("other"), "older stash\n").unwrap();
        git(checkout.path(), &["stash", "push", "-m", "user stash"]).unwrap();
        let older = git(checkout.path(), &["rev-parse", "refs/stash"]).unwrap();
        fs::write(checkout.path().join("other"), "interrupted edit\n").unwrap();
        let session = Session::open(checkout.path()).unwrap();
        let saved = SavedEdits {
            message: "hey-boss test interruption".into(),
            oid: None,
            restoring: false,
        };
        session.write_saved_edits(&saved).unwrap();
        git(
            checkout.path(),
            &["stash", "push", "-u", "-m", &saved.message],
        )
        .unwrap();
        drop(session);
        let session = Session::open(checkout.path()).unwrap();
        assert!(!session.sync_branch("main", true).unwrap());
        assert_eq!(
            fs::read_to_string(checkout.path().join("other")).unwrap(),
            "interrupted edit\n"
        );
        assert_eq!(
            git(checkout.path(), &["rev-parse", "refs/stash"]).unwrap(),
            older
        );
        assert!(!session.state.join("saved-edits.json").exists());
    }

    #[test]
    fn branch_override_is_fetched_even_with_a_single_branch_clone() {
        let (upstream, checkout) = pull_pair();
        git(upstream.path(), &["switch", "-c", "release/docs"]).unwrap();
        fs::write(upstream.path().join("docs/a.md"), "release\n").unwrap();
        git(upstream.path(), &["commit", "-am", "Release"]).unwrap();
        git(
            checkout.path(),
            &["remote", "rename", "elsewhere", "origin"],
        )
        .unwrap();
        git(
            checkout.path(),
            &[
                "config",
                "remote.origin.fetch",
                "+refs/heads/main:refs/remotes/origin/main",
            ],
        )
        .unwrap();
        let session = Session::open(checkout.path()).unwrap();
        assert!(session.sync_branch("release/docs", true).unwrap());
        assert_eq!(
            git(checkout.path(), &["symbolic-ref", "--short", "HEAD"]).unwrap(),
            "release/docs"
        );
        assert_eq!(
            fs::read_to_string(checkout.path().join("docs/a.md")).unwrap(),
            "release\n"
        );
    }
    #[test]
    fn ignored_collision_stops_before_saving_or_overwriting_files() {
        let (upstream, checkout) = pull_pair();
        fs::write(checkout.path().join(".git/info/exclude"), "private\n").unwrap();
        fs::write(checkout.path().join("private"), "local ignored data\n").unwrap();
        fs::write(checkout.path().join("other"), "local edit\n").unwrap();
        fs::write(upstream.path().join("private"), "remote tracked file\n").unwrap();
        git(upstream.path(), &["add", "private"]).unwrap();
        git(upstream.path(), &["commit", "-m", "Track file"]).unwrap();
        let session = Session::open(checkout.path()).unwrap();
        let before = session.capture("machine").unwrap();
        assert!(
            session
                .sync_branch("main", true)
                .unwrap_err()
                .message
                .contains("ignored path")
        );
        assert_eq!(session.capture("machine").unwrap(), before);
        assert_eq!(
            fs::read_to_string(checkout.path().join("private")).unwrap(),
            "local ignored data\n"
        );
        assert!(git(checkout.path(), &["stash", "list"]).unwrap().is_empty());
    }

    #[test]
    fn failed_switch_restores_edits_and_missing_remote_branch_never_moves_them() {
        let (upstream, checkout) = pull_pair();
        git(checkout.path(), &["switch", "-c", "topic"]).unwrap();
        let linked = tempfile::Builder::new()
            .prefix(".watch-linked-")
            .tempdir_in(".")
            .unwrap();
        git(
            checkout.path(),
            &["worktree", "add", utf8(linked.path()).unwrap(), "main"],
        )
        .unwrap();
        fs::write(checkout.path().join("other"), "local edit\n").unwrap();
        let session = Session::open(checkout.path()).unwrap();
        let before = session.capture("machine").unwrap();
        assert!(session.sync_branch("main", true).is_err());
        assert_eq!(session.capture("machine").unwrap(), before);
        assert!(git(checkout.path(), &["stash", "list"]).unwrap().is_empty());
        assert!(session.sync_branch("missing", true).is_err());
        assert_eq!(session.capture("machine").unwrap(), before);
        drop(upstream);
    }
    #[test]
    fn untracked_collision_keeps_both_versions_instead_of_overwriting() {
        let (upstream, checkout) = pull_pair();
        fs::write(upstream.path().join("new-file"), "remote data\n").unwrap();
        git(upstream.path(), &["add", "new-file"]).unwrap();
        git(upstream.path(), &["commit", "-m", "New file"]).unwrap();
        fs::write(checkout.path().join("new-file"), "local data\n").unwrap();
        let session = Session::open(checkout.path()).unwrap();
        assert!(session.sync_branch("main", true).is_err());
        assert_eq!(
            fs::read_to_string(checkout.path().join("new-file")).unwrap(),
            "remote data\n"
        );
        assert_eq!(
            git(checkout.path(), &["show", "stash@{0}^3:new-file"]).unwrap(),
            "local data"
        );
        assert!(session.state.join("saved-edits.json").is_file());
    }
}
