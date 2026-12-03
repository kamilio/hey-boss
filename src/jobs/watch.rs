//! Immutable Git batches and clean, idle rebased pulls under one checkout lock.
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
    /// Session owns the checkout lock. A submitted batch keeps this disabled
    /// until the agent and publication have finished and the source is reconciled.
    pub fn auto_pull(&self) -> Result<bool> {
        if self.pending.is_some() {
            return Ok(false);
        }
        self.check_git_operation()?;
        if !git(
            &self.root,
            &["status", "--porcelain", "--untracked-files=normal"],
        )?
        .is_empty()
        {
            return Ok(false);
        }
        let before = git(&self.root, &["rev-parse", "HEAD"])?;
        let out = Command::new("git")
            .current_dir(&self.root)
            .args(["pull", "--rebase", "--no-autostash"])
            .env("GIT_TERMINAL_PROMPT", "0")
            .stdin(std::process::Stdio::null())
            .output()?;
        if !out.status.success() {
            // Transport failures leave the checkout intact. Keep watching and let
            // the caller's normal one-minute interval retry the pull.
            if self.check_git_operation().is_ok()
                && git(&self.root, &["rev-parse", "HEAD"])? == before
                && git(
                    &self.root,
                    &["status", "--porcelain", "--untracked-files=normal"],
                )?
                .is_empty()
            {
                eprintln!(
                    "Auto-pull failed; still watching, retrying in one minute: {}",
                    String::from_utf8_lossy(&out.stderr).trim()
                );
                return Ok(false);
            }
            return Err(Error::conflict(format!(
                "Auto-pull stopped: {}",
                String::from_utf8_lossy(&out.stderr).trim()
            )));
        }
        Ok(git(&self.root, &["rev-parse", "HEAD"])? != before)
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
        assert!(session.auto_pull().unwrap());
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
        assert!(!session.auto_pull().unwrap());
    }
    #[test]
    fn auto_pull_waits_for_all_edits_and_persisted_publishing_batches() {
        let (upstream, checkout) = pull_pair();
        fs::write(upstream.path().join("docs/a.md"), "upstream update\n").unwrap();
        git(upstream.path(), &["commit", "-am", "Upstream update"]).unwrap();
        let head = git(checkout.path(), &["rev-parse", "HEAD"]).unwrap();
        let mut session = Session::open(&checkout.path().join("docs")).unwrap();
        git(checkout.path(), &["config", "rebase.autoStash", "true"]).unwrap();
        fs::write(checkout.path().join("other"), "outside watched scope\n").unwrap();
        assert!(!session.auto_pull().unwrap());
        git(checkout.path(), &["add", "other"]).unwrap();
        assert!(!session.auto_pull().unwrap());
        git(
            checkout.path(),
            &["restore", "--staged", "--worktree", "other"],
        )
        .unwrap();
        fs::write(checkout.path().join("new-file"), "untracked\n").unwrap();
        assert!(!session.auto_pull().unwrap());
        fs::remove_file(checkout.path().join("new-file")).unwrap();
        session
            .begin("docs", session.capture("machine").unwrap())
            .unwrap();
        assert!(!session.auto_pull().unwrap());
        drop(session);
        let session = Session::open(&checkout.path().join("docs")).unwrap();
        assert!(!session.auto_pull().unwrap());
        assert_eq!(git(checkout.path(), &["rev-parse", "HEAD"]).unwrap(), head);
        assert!(git(checkout.path(), &["stash", "list"]).unwrap().is_empty());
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
        assert!(!session.auto_pull().unwrap());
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
        assert!(session.auto_pull().unwrap());
        assert_eq!(
            git(checkout.path(), &["rev-parse", "HEAD"]).unwrap(),
            git(upstream.path(), &["rev-parse", "HEAD"]).unwrap()
        );
        assert!(!session.dirty(&session.capture("machine").unwrap()).unwrap());
    }
    #[test]
    fn auto_pull_reports_conflicts_without_discarding_the_rebase() {
        let (upstream, checkout) = pull_pair();
        fs::write(upstream.path().join("docs/a.md"), "upstream version\n").unwrap();
        git(upstream.path(), &["commit", "-am", "Upstream update"]).unwrap();
        fs::write(checkout.path().join("docs/a.md"), "local version\n").unwrap();
        git(checkout.path(), &["commit", "-am", "Local update"]).unwrap();
        let head = git(checkout.path(), &["rev-parse", "HEAD"]).unwrap();
        let session = Session::open(checkout.path()).unwrap();
        assert!(
            session
                .auto_pull()
                .unwrap_err()
                .message
                .contains("Auto-pull stopped")
        );
        assert!(
            !git(checkout.path(), &["ls-files", "--unmerged"])
                .unwrap()
                .is_empty()
        );
        assert!(session.auto_pull().is_err());
        assert_eq!(
            git(checkout.path(), &["rev-parse", "ORIG_HEAD"]).unwrap(),
            head
        );
        assert!(
            Path::new(
                &git(
                    checkout.path(),
                    &[
                        "rev-parse",
                        "--path-format=absolute",
                        "--git-path",
                        "rebase-merge"
                    ]
                )
                .unwrap()
            )
            .exists()
        );
    }
}
