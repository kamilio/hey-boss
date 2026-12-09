# Scheduled jobs

**Scheduled jobs** lists recurring definitions, including paused schedules. **Runs** lists individual executions, newest first: one-off commands, scheduled occurrences, and manual **Run now** attempts. A schedule keeps its own run history. Old one-off job links open the corresponding run.

`hey-boss job --help` manages schedules and run history. The fleet supervisor dispatches due jobs to a running worker for the project. Jobs use no task slots, so a full worker can still run them. Agent jobs wait for a running worker. Script jobs can also run directly in a configured machine checkout. The Scheduled jobs navigation shows a warning for enabled schedules that fail or fall behind by more than five minutes.

Placement is automatic by default. In the editor, choose **Specific machines** and add machines in priority order; move a fallback up to change the order. The CLI accepts repeated `--machine NODE_ID` on create/edit, and the definition API accepts `"machines":["primary-node-id","fallback-node-id"]`. IDs are the stable fleet node IDs, not hostnames. The first connected, fresh machine with an eligible project worker and harness wins. If none qualify, the run waits; unlisted machines are never used. One entry pins a job to one machine. Omit the list (or use an empty list) to restore automatic placement. Edits replace the list along with the other definition fields. Each run keeps its revision’s list; changing it affects future runs. Fallback applies before assignment; a disconnected owner retains custody until the existing fenced handoff protocol permits release.

Create requires a stable ID, project, name, and a trigger: a cron expression with its IANA timezone, or a directory on the main Mac. Agent jobs also take a harness, model selection and user-written `.md` instructions. Edit replaces definition fields with an `--if-revision` guard; omitted instructions retain the prior file. Pause, resume and delete also require that guard. Delete retains revisions and history, and does not stop active work.

For fleet maintenance, choose **All machines · One execution each**, use `--all-machines` on create/edit, or set `"all_machines":true` in the definition. This is mutually exclusive with an ordered machine list. Each occurrence freezes the known fleet node IDs when first dispatched, creates one execution per machine, and retains separate status/session history. Offline machines and machines without an eligible project worker/harness wait for readiness; their executions never move to another machine. New machines join subsequent occurrences. The occurrence stays active until every machine finishes, preventing overlapping maintenance. Stop on the occurrence cancels every remaining execution. An individual machine execution can also be stopped by its run ID. A failure on one machine does not stop the others; the overall outcome reports failure if any machine failed.

## Schedule contract

Jobs open in a centered dialog with persistent save actions. The editor keeps the saved cron expression visible and editable. Repeat controls cover minute steps, an hourly minute, every few hours at a chosen minute, daily or weekday times, selected weekdays, and monthly dates. Hour steps start at midnight in the selected timezone and restart each day: every 3 hours at :25 means 00:25, 03:25, 06:25, and so on. Custom expressions stay intact. The field guide, examples, and next three occurrences use the selected timezone; changing a schedule does not run it. Cron is also shown and searchable in the Jobs list.

- Five fields: minute, hour, day of month, month, day of week. Numeric lists, ascending ranges and steps are supported; month/day names are case-insensitive. Sunday is 0 or 7. Seconds, years, macros, `?`, `L`, `W`, `#` and descending ranges are rejected.
- Day fields follow Vixie cron: if either starts with `*`, both must match; otherwise either may match. Thus `0 8 1 * MON` matches every first day and every Monday. A step applies within its field, not elapsed time.
- Missing local times are skipped. Repeated local times use the earlier UTC instant exactly once, including non-hour DST changes.
- Save/edit/resume schedules strictly after the change time. Pause suppresses future occurrences. Downtime coalesces to the latest missed occurrence. If that job is pending/running, the occurrence is recorded as skipped with reason `overlap`; other jobs proceed independently.
- Preview and next use `(after, through]`, UTC milliseconds in JSON and RFC3339 at the CLI. They return at most 1,000 occurrences within nine years. The calendar search is bounded; the nine-year horizon includes the eight-year leap-day gap across a non-leap century. Future entries are projections, never tasks.

## Persistence and routing

The existing resource API accepts `{"action":"job","operation":...}`; `hey-boss job rpc` accepts the inner operation. Commands are `create`, `edit`, `set_enabled`, `delete`, `view`, `list`, `preview`, `next`, `history`, `revision`, `run`, `run_now`, and `stop`. See `src/jobs/mod.rs` for the typed wire contract. All reads/mutations on companions use the authenticated supervisor tunnel and require its `scheduled_jobs` capability. There is no replica-write fallback. Mutations require a request ID and retain durable, content-bound receipts; the CLI derives one unless supplied; Run Now creates a fresh key for each invocation and prints its retry key on uncertain failure.

Markdown bytes are never normalized or stored as database prompt text. References point to SHA-256-named `.md` files beside the database in its `.jobs` directory. Files are published and fsynced before references commit. Revisions are immutable and retained after edits/deletion. A revision/run read transfers and verifies its exact bytes, then fsyncs the companion copy before acknowledging. The runner must fetch a run on its destination before launch; cached instructions can subsequently be loaded offline. Failed/crashed saves can leave unreferenced content-addressed files, which must not be removed while an in-flight save could reference them.

## Create a job: When → Do

From the project checkout (or pass `--project NAME`), choose one trigger and one action:

```sh
hey-boss job create --id process-pdfs --name 'Process incoming PDFs' \
  --directory /Users/me/Inbox --match '*.pdf' \
  --executable ./scripts/process-pdf
```

For a schedule, replace the directory and matches with `--cron '0 9 * * *' --timezone UTC`. For an agent, replace the executable with `--harness codex --instructions ./prompts/review-pdf.md`. To use the Hey Boss agent, pass `--harness hey-boss --instructions ./prompts/review-pdf.md`. It runs GPT-6.1 Sol through the worker’s local Hey Proxy with the project checkout and shell, batch and delegation tools. It does not read the active window, paste into it, or display media. A project worker needs the current Hey Boss desktop installation; other workers skip this harness. `--thread-mode resume` continues the job’s own notebook on that machine. Read the final reply with `hey-boss job logs ID RUN_ID` or **View log**.

Omit machine flags to use any eligible machine. `job view ID` shows the saved trigger, action and revision.

| If create or edit reports… | Recovery |
| --- | --- |
| Both triggers, or neither | Keep either `--directory /absolute/folder` or `--cron '…' --timezone ZONE`. To run on both events, create two jobs with different IDs. |
| Missing, malformed or impossible schedule | Quote all five cron fields as one argument: minute, hour, day, month, weekday. Use a real date, ascending ranges and positive steps. Supply an IANA timezone such as `America/Chicago` or `UTC`. |
| Relative directory or bad pattern | Give the absolute folder **on the main Mac**. Use up to 32 quoted filename globs (1–256 bytes each, no slash), one per `--match`. Omit the flag for all files. Remove it for cron. |
| Missing action or mixed script and agent flags | Pick `--executable PROGRAM` alone or `--harness` with `codex`, `claude`, `pi`, or `hey-boss` with agent settings. Put arguments in the script. `--condition PROGRAM` can guard either action but cannot replace it. |
| Missing model or instructions | Claude and Pi need an explicit supported `--model`; Codex can inherit it. Pass a readable, nonblank UTF-8 `.md` file, at most 1 MiB. Agent edits can keep prior instructions; switching from a script requires a file. |
| Machine flags conflict | For ordered fallbacks, repeat `--machine NODE_ID` using unique fleet IDs without spaces. Schedules may instead use `--all-machines`, or `--each-machine` with a list. File jobs run once per file: remove both fanout flags. |
| Missing or invalid identity | Supply a nonblank `--name` (≤256 bytes) and an `--id` of 1–128 ASCII letters, digits, hyphens or underscores. Run from a registered project checkout or pass its existing name or ID with `--project`. |
| Existing ID, changed revision or uncertain save | Use a new ID for a different job. To edit, read `job view ID`, review the current definition, then pass its revision to `job edit ID --if-revision N` with the full replacement fields. After a lost response, retry the identical request with the original request ID; use a fresh request ID for changed content. |

**If a saved job stays idle:** Check that it is enabled and the watched folder exists and is readable on the main Mac. Once watching, add a new matching regular file directly inside the folder. An existing file, subfolder or symlink won’t trigger a run. If a run is queued, check worker eligibility and machine restrictions; if it failed, check `job history ID` and, for scripts, `job logs ID RUN_ID`. The executable must exist and be executable in the chosen machine’s environment.

## Script jobs

For an arrival trigger, select **File created** under **When**, enter an absolute directory on the main Mac, and optionally enter filename globs (one per line, any match). The CLI equivalent is `--directory /path/to/inbox --match '*.pdf' --match '*.csv'` instead of cron and timezone. The same directory and patterns appear in the project's Jobs YAML.

The main Mac observes direct regular files, including files renamed into place. Existing files, edits to an already processed file, subdirectories and symlinks are ignored. For a slow producer, finish the file outside the inbox and rename it into place: a quiet interval cannot prove a writer has closed the file. Leave arrivals in place until queued. On restart the watcher checks the remaining files against its last inventory. Pausing or changing the definition starts a new observation period.

Each match queues a separate run, including during a burst. Runs for a directory job execute one at a time on an eligible machine using its normal project checkout. Scripts, condition scripts and agents can read the original filename and bytes at the path in `HEY_BOSS_JOB_FILE` during the run. Instructions remain exactly as written. The Runs view shows the incoming filename. If the producer already knows when the file is ready, it can still [submit a one-shot command](workers.md#run-a-job-when-a-file-arrives-on-the-main-mac) directly.

Select **Script** in the editor, or pass `--executable` instead of agent settings and instructions:

```sh
hey-boss job create --id refresh-index --name "Refresh index" --cron "0 9 * * *" --timezone America/Chicago --executable refresh-index
```

A machine with a configured project checkout runs the script there even when task workers are paused or absent. Machines without a configured checkout can still use a running worker’s checkout. A bare name uses the worker’s PATH; absolute paths and paths like `./scripts/refresh-index` also work. Install the executable on each intended machine. The field names one program; put arguments or shell commands inside the script. All placement modes, Run Now, overlap protection, and Stop work as for agent jobs. No agent runtime or worktree is needed.

After execution, open **View log** in run history or use `hey-boss job logs JOB_ID RUN_ID`. Standard output and errors are saved together and transferred in pages. Transfer resumes on reconnect. A nonzero exit or missing executable marks only that execution failed; no failure notification is sent.

## Execution

Every agent run starts a **New thread** by default, including existing jobs. Choose **Resume previous thread** in the editor or pass `--thread-mode resume` to create/edit to continue the most recent thread for this job on the assigned machine. The definition API uses `"thread_mode":"resume"`; omitted or `"new"` starts fresh. Changing this setting affects future runs only and does not change the instructions.

Resume starts fresh when that machine has no saved thread for the job or its latest thread used a different harness. Saved references survive worker restarts and include Pi’s exact session file. Threads are never transferred between machines or resumed while their previous execution is active. A missing or rejected saved thread fails visibly rather than silently creating a replacement. Worktree creation still follows the assigned worker’s policy; resuming a thread does not restore a deleted worktree. The `job resume` command separately re-enables a paused schedule.

To check a build every five minutes, use `*/5 * * * *` and set **Condition script** (CLI: `--condition ./scripts/build-is-broken`). The assigned worker runs the executable in its project checkout before each scheduled or manual run. Exit successfully and print only JSON `true` to start the job or `false` to skip it. Empty output, numbers, nonzero exits, or a check taking over 60 seconds fail the run without starting the job. Leave the field empty for an unconditional job.

Run Now can execute a paused schedule without enabling it. Use the same request ID to retry an uncertain request; overlapping scheduled/manual occurrences are recorded as skipped. Stop takes an exact run ID and cancels only its owned process group. Pause/delete affect future scheduling and retain current executions and history.

Each occurrence creates only a Jobs history entry. It does not create an issue, allocate an issue number, or reserve a task slot. The entry records its worker, machine, session and outcome. Existing task links from older versions remain available.

Jobs use the assigned worker’s project checkout and worktree setting, subject to the project’s worktree permission. Dedicated job worktrees start from that checkout’s current HEAD. Paused or stopped workers receive no new jobs; pausing pickup lets running jobs finish. Pi selections use the configured `route/model-id`; other harnesses use an exact model ID. Instructions load from the immutable Markdown revision with no added agent prompt.

Owners are generation-fenced. A disconnect never releases ownership. A revoked, unsubmitted owner must acknowledge that it stopped before handoff; submitted work is never replayed. Process identity is committed before a launch gate opens, and submission intent is committed before sending instructions. Fleet-service restarts leave worker-owned job sessions running. Worker upgrades wait for their job sessions to finish. After a worker crash, surviving processes must be conclusively stopped before the attempt can finish. Unknown custody remains visible and blocks overlap.

## Calendar

The Jobs calendar has month, week and compact agenda views. Its display timezone is independent of each job's schedule timezone. Filters never change schedules. Upcoming entries open the editor; executions open their immutable revision, scheduled/actual times, recorded reason and session links (plus historical task links where present). Deleted jobs retain their history.

`calendar` reads 1–42 civil days in an explicit IANA timezone, returning counts and three sample entries per day. `calendar_entries` reads one day in pages of 100, with an exclusive `(at, key)` cursor. Both use the authoritative project and optional `job_id`; projections use the same Rust evaluator as preview, strictly after now and the definition's schedule boundary. History uses indexed half-open UTC ranges. Projects with more than 100 active schedules must select a job, keeping worst-case recurrence work bounded. Neither read creates tasks or fetches Markdown instructions.

To run on a subset independently, choose **Selected machines · One execution each** and check the machines. CLI: combine `--each-machine` with repeated `--machine NODE_ID`; API: `"each_machine":true,"machines":["node-a","node-b"]`. At least one unique node is required. Only these machines get executions, including saved offline nodes. The same per-machine waiting, history, overlap, and Stop behavior applies. Without `each_machine`, the list remains ordered fallback.

## Temporary watch jobs

Run `hey-boss job watch publish-docs` in the directory you want to publish. On first use, it shows “Commit the changes, create a PR, and get it auto-merged.” Press Enter to accept or type your own prompt. The named job saves that prompt and its agent settings; later invocations reuse them without asking. Use `--instructions prompt.md` on first use for your own prompt, or create it beforehand with `job create --id publish-docs --name 'Publish documents' --on-demand --harness codex --instructions prompt.md`. Edit its instructions and model through Jobs or `job edit` with `--on-demand`.

The command switches the checkout to `main` and announces the switch, then watches that directory recursively until Ctrl-C. Set **Branch** in the job editor or `job create/edit --branch release/docs` to save another branch; `job watch NAME --branch release/docs` overrides it for one session. Local commits on the previous branch stay there. Set **Debounce** on the job page; it is saved with the job and defaults to five minutes. A running watcher picks up changes for the next batch. Optionally override it for one run with `--debounce 30s`, `--debounce 10m`, or `--debounce 1h`; the override does not change the saved setting. `job create/edit --on-demand --debounce 10m` sets the saved value from the CLI. After five quiet minutes by default it captures additions, edits, deletions and renames, respecting Git ignores. Existing uncommitted changes count toward the first batch. Changes outside the selected directory are excluded. It runs locally without a task worker, keeps ordinary Jobs history and logs, and never resumes watching automatically after a restart. A submitted batch continues after Ctrl-C; `job stop NAME RUN_ID` stops its execution.

Enable **Auto-pull while idle** on the job page to run `git pull --rebase` against the selected branch on its configured remote (or `origin`), once at startup and then every five minutes. It defaults to off; `job watch NAME --auto-pull` enables it for that session, while `job create/edit --auto-pull` saves it. Updates share the checkout lock with publishing and wait for pending batches. They fetch first, then automatically save and restore staged, unstaged and untracked changes while switching or rebasing. Network failures leave edits in place and retry every five minutes. Failed rebases are aborted and edits restored. Restore conflicts stop watching with the Git stash backup and recovery record retained; restarting never reapplies a partially restored backup. Ignored files are not saved, and an update that would overwrite one is refused. Pulled changes do not launch a publishing agent.

Publishing targets the selected watch branch and verifies that the batch starts at its current remote commit. Each batch runs in a separate worktree. The default prompt asks the agent to commit, create a PR, and get it auto-merged. GitHub CLI authentication and the selected agent harness must be available on the initiating machine. The job verifies publication and waits for merge without keeping the agent running. Failed checks or disabled auto-merge report a blocker. Only one batch per checkout runs at a time. Edits during a run wait until that agent and its publication finish, even when the debounce interval has already elapsed.

You can continue editing during publication. On success, the watcher advances the original branch and updates staging for the watched directory, leaving file contents and staging outside that directory alone. It refuses reconciliation if HEAD or staging changed, or the merged tree contains additional upstream changes. Source files and the captured batch are retained. Restart the same named watcher in the same directory to finish an interrupted acknowledgement or retry a failed batch using its existing publishing branch. Resolve reported Git conflicts before retrying. Temporary batch state lives inside the checkout's Git directory; job definitions and Markdown remain in Jobs.
