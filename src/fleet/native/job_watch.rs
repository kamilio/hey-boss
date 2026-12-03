//! Verify the agent's publication, then wait without keeping an agent alive.
use super::*;
use crate::jobs::watch::git;
use std::{path::Path, process::Command, time::Instant};

pub(super) fn branch(d: &Dispatch) -> String {
    d.run.watch.as_ref().unwrap().branch_name()
}
pub(super) fn delivery(ctx: &Context, d: &Dispatch) -> Result<&'static str> {
    let prs: Option<bool> = ctx
        .db()?
        .query_row(
            "SELECT prs_enabled FROM project_settings WHERE project_id=?1",
            [&d.run.snapshot.project_id],
            |r| r.get(0),
        )
        .optional()?;
    Ok(if prs.unwrap_or(true) { "pr" } else { "main" })
}
fn gh(cwd: &Path, args: &[&str]) -> Result<Value> {
    let output = Command::new("gh").current_dir(cwd).args(args).output()?;
    if !output.status.success() {
        return Err(replica::invalid(&format!(
            "GitHub publication check: {}",
            String::from_utf8_lossy(&output.stderr).trim()
        )));
    }
    Ok(serde_json::from_slice(&output.stdout)?)
}
fn default_branch(cwd: &Path) -> Result<String> {
    let value = gh(cwd, &["repo", "view", "--json", "defaultBranchRef"])?;
    value["defaultBranchRef"]["name"]
        .as_str()
        .map(str::to_owned)
        .ok_or_else(|| replica::invalid("Repository has no default branch"))
}
fn fetched(cwd: &Path, reference: &str) -> Result<String> {
    git(cwd, &["fetch", "--no-tags", "origin", reference])?;
    Ok(git(cwd, &["rev-parse", "FETCH_HEAD"])?)
}
pub(super) fn check_base(batch: &crate::jobs::watch::Batch) -> Result<()> {
    let default = default_branch(&batch.checkout)?;
    let remote = fetched(&batch.checkout, &format!("refs/heads/{default}"))?;
    if remote != batch.head
        && git(
            &batch.checkout,
            &["rev-parse", &format!("{remote}^{{tree}}")],
        )? != batch.tree
    {
        return Err(replica::invalid(
            "Watch checkout must start at the current remote default branch. Integrate upstream changes before publishing; source files were preserved.",
        ));
    }
    Ok(())
}
pub(super) fn published(
    ctx: &Context,
    d: &Dispatch,
    report: &mut Report,
    cwd: &Path,
) -> Result<(String, Option<String>)> {
    let batch = d.run.watch.as_ref().unwrap();
    if !git(cwd, &["status", "--porcelain"])?.is_empty() {
        return Err(replica::invalid(
            "Agent left uncommitted changes; batch was not acknowledged",
        ));
    }
    let commit = git(cwd, &["rev-parse", "HEAD"])?;
    if commit == batch.head || git(cwd, &["rev-parse", "HEAD^{tree}"])? != batch.tree {
        return Err(replica::invalid(
            "Agent did not commit the exact captured batch",
        ));
    }
    git(cwd, &["merge-base", "--is-ancestor", &batch.head, &commit])?;
    let default = default_branch(cwd)?;
    let remote = fetched(cwd, &format!("refs/heads/{default}"))?;
    let prs = gh(
        cwd,
        &[
            "pr",
            "list",
            "--head",
            &branch(d),
            "--state",
            "all",
            "--json",
            "url,state,headRefOid,mergeCommit,autoMergeRequest,baseRefName",
        ],
    )?;
    let pr = prs.as_array().and_then(|p| p.first());
    let directly_pushed = git(cwd, &["merge-base", "--is-ancestor", &commit, &remote]).is_ok();
    if directly_pushed && pr.is_none() {
        report.result = Some(json!({"commit":commit}));
        // The source clone shares objects, including the verified publication commit.
        cleanup(batch, cwd)?;
        return Ok((
            "succeeded".into(),
            Some("Published to the default branch".into()),
        ));
    }
    let pr = pr.ok_or_else(|| {
        replica::invalid("No PR or default-branch publication found for this batch")
    })?;
    if pr["headRefOid"] != commit || pr["baseRefName"] != default {
        return Err(replica::invalid(
            "PR does not contain this batch on the default base",
        ));
    }
    let url = pr["url"]
        .as_str()
        .ok_or_else(|| replica::invalid("Missing PR URL"))?
        .to_owned();
    if pr["state"] != "MERGED" && pr["autoMergeRequest"].is_null() {
        return Err(replica::invalid(&format!(
            "Auto-merge is not enabled: {url}"
        )));
    }
    report.result = Some(json!({"head":commit,"pr":url}));
    report.reason = Some(format!("Waiting for merge · {url}"));
    save(ctx, report)?;
    cleanup(batch, cwd)?;
    let mut pr = pr.clone();
    loop {
        if revoked(ctx, d)? || ctx.stopped() {
            return Ok((
                "cancelled".into(),
                Some(format!("Stopped waiting; PR remains open: {url}")),
            ));
        }
        if pr["state"] == "MERGED" {
            let merged = pr["mergeCommit"]["oid"]
                .as_str()
                .ok_or_else(|| replica::invalid("Merged PR has no commit"))?;
            fetched(&batch.checkout, merged)?;
            report.result = Some(json!({"commit":merged,"pr":url}));
            return Ok(("succeeded".into(), Some(format!("Merged · {url}"))));
        }
        if pr["state"] == "CLOSED" {
            return Err(replica::invalid(&format!(
                "PR closed without merging: {url}"
            )));
        }
        if pr["headRefOid"] != commit {
            return Err(replica::invalid(&format!(
                "PR head changed outside this batch: {url}"
            )));
        }
        let deadline = Instant::now() + Duration::from_secs(30);
        while Instant::now() < deadline {
            if revoked(ctx, d)? || ctx.stopped() {
                break;
            }
            std::thread::sleep(Duration::from_millis(250));
        }
        pr = gh(
            &batch.checkout,
            &[
                "pr",
                "view",
                &url,
                "--json",
                "state,headRefOid,mergeCommit,autoMergeRequest,statusCheckRollup",
            ],
        )?;
        if pr["state"] != "MERGED"
            && (pr["autoMergeRequest"].is_null()
                || pr["statusCheckRollup"].as_array().is_some_and(|checks| {
                    checks.iter().any(|c| {
                        matches!(
                            c["conclusion"].as_str(),
                            Some("FAILURE" | "CANCELLED" | "TIMED_OUT" | "ACTION_REQUIRED")
                        ) || c["state"] == "FAILURE"
                    })
                }))
        {
            return Err(replica::invalid(&format!(
                "PR is blocked by failed checks or disabled auto-merge: {url}"
            )));
        }
    }
}
fn cleanup(batch: &crate::jobs::watch::Batch, cwd: &Path) -> Result<()> {
    git(
        &batch.checkout,
        &[
            "worktree",
            "remove",
            cwd.to_str()
                .ok_or_else(|| replica::invalid("Invalid worktree path"))?,
        ],
    )?;
    // Keep the tiny local ref until acknowledgement so a stopped watcher can
    // inspect/retry the same publication without creating another PR.
    Ok(())
}
