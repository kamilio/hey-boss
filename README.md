# hey-boss

Licensed under [MIT](LICENSE).

[hey-code](packages/hey-code/README.md) provides native Swift/AppKit chat windows,
project navigation, and a Rust history index for Codex and Claude.

[Hey Clipboard](packages/hey-clipboard/README.md) keeps clipboard history locally.
Hold Command+Shift, tap V to cycle, and release to paste. It includes a JSON CLI
and excludes temporary Hey Talk dictations from history.

Read and follow distributed operational events with `hey-boss events`. See the
[event log contract, producers, and CLI](docs/events.md).

Run detached agent assignments locally or on a configured host with
`hey-boss agent start --request-id KEY --harness codex --target HOST --cwd /path --task TEXT`.
It returns a durable task handle for `agent status`, `agent wait`,
`agent events --follow`, and `agent cancel`. See the [agent task API](docs/agent-runtime.md#agent-task-api).

For direct SSH synchronization while the main laptop is offline, add `sync_address`
to the participating remote machines in `~/.hey-boss/fleet.yaml`:

```yaml
machines:
  devbox:
    sync_address: devbox.box.internal
  another-devbox:
    sync_address: another-devbox.box.internal
```

Merge these fields into the existing machine definitions, keeping their workers.
Rollout provisions dedicated local keys and exchanges public keys and verified
host keys through the existing trusted fleet connections. The keys authorize only
the sync command. Each machine connects to its two neighbors in each direction
in sorted machine-name order, with one bidirectional SSH connection per pair.
Changes relay through these cached routes even when the laptop is offline. Removing `sync_address`
revokes the managed access when the affected machines next receive configuration.
Initial distributed activation must still finish before relying on offline work.
`hey-boss fleet sync-status` includes direct peer connection status.
The Mac menu's **This Mac · Sync** section refreshes every two seconds while
open, showing changes left to send or apply and the last completed exchange.
**Up to date** requires fresh sync health; errors and unavailable peers remain visible.

`hey-boss utils gcn` runs `git commit --no-verify`; `hey-boss utils gpn` runs `git push --no-verify`, forwarding all further arguments unchanged. Both always run locally in the caller's checkout, without fleet lookup or a daemon, including on companion machines.
Examples: `hey-boss utils gcn -m 'Fix typo'`; `hey-boss utils gpn origin main`.

`hey-boss utils list` lists built-ins and configured utilities, sorted one per line.
Use a name prefix to list a group: `hey-boss utils list ans-`.

`command | hey-boss utils copy` sends UTF-8 text (up to 128 KiB) to your connected main Mac's clipboard; `hey-boss utils paste > file` retrieves it without adding a newline. `pbcopy`/`pbpaste` are aliases. Clipboard transfers use the existing companion bridge, are never queued or cached, and fail when disconnected.

Add custom utilities to the supervisor's `~/.hey-boss/fleet.yaml` (also editable in the fleet configuration editor):

```yaml
utils:
  pbcopy: {command: pbcopy, destination: macbook}
  check: {command: '~/scripts/check-project'}
  code-search:
    command: 'search() { exec /usr/local/bin/ck "$@" /srv/code; }; search'
    destination: devbox
    global: true
```

Run `hey-boss utils check --verbose 'project name'` from any connected machine.
Every argument is appended unchanged, including flags, empty arguments, and `--`;
`--help` after a configured name goes to the command. `command` is a shell command
or script path, with optional fixed arguments; quote paths containing spaces.
Configured names override built-ins. Without `destination`, the command inherits
the caller's directory, environment, and terminal. A destination names an existing
`machines` key (`local` means the supervisor); its command runs in that user's home
through the existing fleet tunnel, without caller-to-destination SSH setup.
Destination commands load the user's login and interactive shell startup files
before running, so names such as `wire` use the terminal's PATH.
Utility dispatch, execution, replies, and keepalives run independently of database
synchronization, so a slow pull does not hold up commands or disconnect a live peer.
Destination runs are noninteractive: piped stdin and both output streams preserve
binary bytes, output is returned on completion, and the exit code is forwarded.
Each stream and the arguments are limited to 1 MiB; runs stop after five minutes.
Utilities wait up to ten seconds for a disconnected destination to reconnect.
If it stays offline, the error names the host, shows the last connection error,
and gives recovery commands. Nothing is queued for later execution. Once a run
is sent, it is never automatically replayed; a lost connection reports an unknown
outcome so you can check the command's effects before rerunning it.

Set `global: true` to also run a utility directly: `code-search --sem 'authentication'`.
The fleet installs launchers in `~/.local/bin` on every connected machine, and
updates or removes them when the configuration changes. That directory must be
on PATH. Existing commands are preserved; collisions appear in `fleet status`.
Offline machines apply changes after reconnecting. A shell function, as above,
places fixed arguments after the caller's arguments.
Use `global_except: [local]` alongside `global: true` to skip the supervisor's
launcher, for example when `wire` runs there and other machines should forward
to it. Exclusions name configured machine keys.

The Rust [agent runtime](docs/agent-runtime.md) controls owned Codex, Claude Code,
and Pi sessions through one API, including resume, activity, steering, interruption,
and explicit approvals/input. Choose Codex,
Claude Code or Pi in **Worker settings → Agent**, or pass `--provider claude|pi`
to `workers add`. Existing workers default to Codex; changes
apply to newly picked issues. Each provider must be installed and authenticated
on its worker's machine.

Create a worker with **Workers → Add worker** or
`hey-boss workers add --name Tools -C /path/to/project`. It starts automatically.
Project onboarding and machine discovery create no workers. Open
`hey-boss workers watch` to see activity; closing the dashboard leaves workers running.

Tab / Shift+Tab switches project tabs; `a` adds a worker, and `w` then `d` removes
one after its current agents finish. Reopening the dashboard reuses the
same workers. Separate checkouts and shared multi-project pools retain their own
slots. See [per-machine configuration and live controls](docs/workers.md).

Use `hey-boss workers status --json` for a snapshot, or `workers pause ID` and
`workers resume ID` to control pickup.
`fleet signal HOST WORKER SIGNAL --request-id KEY`
reuses one durable signal receipt. Omit the key for a new operation; the CLI prints
its generated ID to stderr before sending. After an **Outcome unknown** error,
retry identical arguments with that key. **Not sent** means this attempt failed
before transmission. A changed payload with the same key is rejected; a new
intentional restart needs a new key. JSON receipts remain on stdout.
For a live log in scripts, use `hey-boss workers watch --json --count 3` for three snapshots. Closing the dashboard leaves workers running.

Native macOS notifications and questions for coding agents. Short updates stack by project; Read update opens a Markdown preview. Rust library and CLI, Swift/AppKit daemon, SQLite history. No Python or Electron.

`hey-boss job watch NAME` runs the saved prompt in the watched directory after
five quiet minutes, one job at a time. Press Enter in the terminal to run the
current changes immediately; during a run, Enter queues remaining changes next.
The default prompt commits and pushes changes,
opens or updates a PR, enables auto-merge, and handles blockers until it merges.
Repositories that require direct pushes to main use that workflow instead.
Auto-pull runs between jobs; existing jobs keep their saved prompts.
Rebase conflicts start a local Codex agent to resolve every conflicting commit
and continue watching. Saved local edits are restored after the rebase finishes.

Notification commands (`alert`, `update`, `ask`, `prompt`, and `approval`) infer the
project from the Git repository or current directory, just like issue commands.
`--title` is required; `--project` optionally selects a full project ID or an
unambiguous short name from the same database shown by `hey-boss issue projects`.
New custom project names are registered there too. Worker sessions inherit
`HEY_BOSS_ISSUE_PROJECT` unless `--project` overrides it.

Project issues for agents are stored in SQLite, including Markdown bodies,
comments, session ownership, and change history. The issue CLI works on macOS
and Linux without the notification daemon:

```sh
hey-boss issue create --title 'Fix reconnect' --body 'Reconnect after waking from sleep.'
hey-boss issue list
hey-boss issue claim 1
hey-boss issue comment 1 --body 'Reproduced; working on a fix.'
hey-boss issue close 1 --comment 'Fixed in commit abc123.'
```

Agent comments are limited to 2 lines and 300 characters. Rejections offer
`--allow-long-comment` for an explicit override; human comments are exempt.

Projects default to the Git repository (including its worktrees), or the current
directory. `whoami` shows your session identity; `unassign` returns unfinished
work to the pool. Use `--body -` for Markdown on stdin, `--json` for automation,
and `--agent ID` if session detection is unavailable. See [issue commands and
storage](docs/issues.md) for recovery, filtering, retry IDs, and a shared SSH host.

Open the issue interface with `hey-boss issue web`, then visit
[hey-boss.test](http://hey-boss.test/). It shares the CLI's SQLite database and
includes a project switcher, Markdown editing, comments, claims, search, history,
and light/dark themes. All web assets are embedded in the binary; no frontend
build or separate service is needed. To rebuild the bundled editor and diagram assets,
run `npm ci --ignore-scripts --prefix tools/web-assets`, then `cargo run --locked --manifest-path tools/web-assets/Cargo.toml`. See the [web interface guide](docs/issues.md#web-interface)
and [verification results](docs/issues-web-verification.md).

Issue filters combine search, labels, assignment, and minimum agent launches. Quick
filters offer **5+ agent launches** and **Assigned to boss** in every state, plus
**On hold** in Blocked. Applied chips can be edited or removed individually; the
URL and copied `hey-boss lookup` command preserve the complete filtered view.

Use the same interface on your phone through private Tailscale HTTPS access,
with `hey-boss issue web --mobile-origin https://mac.tailnet.ts.net:8443`.
The database stays on its authoritative machine; no mobile replica or cloud hub
is created. See [mobile issue setup](docs/issues.md#mobile-access-without-a-database-copy).

Projects appear automatically from running agents and first CLI use, ordered by
recent activity. Hide projects you no longer want in the switcher, then restore
them from **Hidden projects** at any time; their issues and history remain intact.

Use **Project settings → Configuration → Pause project** to stop new worker pickup
on every machine. Add a reason; current agents can finish. Agents trying to create
issues or subtasks see that reason and must use `--force` to create them anyway.
Forced creation leaves pickup paused. Turn off **Pause project** to resume, or use
`hey-boss issue settings set --pause --reason 'Waiting for the next release'`
and `hey-boss issue settings set --resume`.

Set the number of parallel agents with `workers add --concurrency N`. Open, unassigned
issues retry after unsuccessful attempts with a delay of 30 seconds to five
minutes. Codex command, network, file-change and permission approvals appear as
issue-linked questions in Hey Boss Inbox. The worker keeps its session and claim
while you decide; approving or declining continues that same session. Command
and file approvals apply once, and permission grants last only for the current
turn. Cancel or dismiss stops the attempt on a manual retry hold. Pending
questions are cancelled when the request is resolved or the worker stops.
Unsupported input requests or an unavailable Inbox still save the session on
a manual retry hold; no action is automatically approved.
The dashboard identifies selected projects and connectivity to the supervisor.
**Supervisor → Worker → Agent:** the supervisor coordinates the fleet; each
worker picks issues, manages its Codex agents, and handles retries. An agent is
one coding session. A companion synchronizes a machine and applies worker controls.

Before adding a machine, run `hey-boss environment setup` as its worker OS user.
It resolves GitHub identity, reuses a working signing key or generates a local
Ed25519 key, confirms GitHub signing-key registration, and configures Git. Private
keys stay on their machine. Existing working SSH and registered OpenPGP signing
setups are preserved. Checks read GitHub’s public signing-key list; registering
a key requires SSH signing-key write permission. Missing permissions are reported.

`hey-boss environment check` diagnoses without changing configuration or keys.
Both commands make and verify a temporary commit without `-S`, then remove the
temporary repository. Use `-C PATH` to check a checkout's effective configuration
and `--json` for structured output. Repository overrides are reported and left
intact. Workers check their own inherited environment before starting Git work;
successful GitHub checks are reused within that process for five minutes, while
local signing is tested for every task. Explicit checks bypass the success cache.

GitHub quota failures share a durable cooldown across preflight checks using the
same credentials and host. Workers report the failing response's reset or retry
time, release the slot and claim, and resume pickup automatically. Without valid
retry metadata, the shared delay grows from one to five minutes. A cooldown also
allows pool registration; each task must still pass identity and signing checks
before its agent starts. Explicit checks respect an active cooldown too.

Run `hey-boss fleet setup --source /path/to/hey-boss` once on the supervisor machine
to manage the existing SSH machine inventory automatically. The supervisor
installs companions, mirrors issue queues, distributes saved worker configurations,
and redeploys changed source builds. Open **Workers** from the top-right overflow
menu (`/workers`) to manage activity and settings across all projects and machines.
Open a task’s agent link for its live conversation: the original request, saved
replies, and expandable tool activity.
Conversations open at the latest activity; load earlier messages above it.
Use the machine’s **+ / −** controls to add or remove workers. Removal finishes
current work; **Kill now** stops a finishing worker immediately. **Add project**
saves a Git repository and checkout path on that machine and can assign it to a
worker. The workspace folder defaults to `~/Workspace` and remembers each machine’s
last choice. Existing checkouts must match the repository; files are preserved.
Choose **Broadcast** on the Workers page to send one message to all current task agents on connected machines. The result shows how many messages were queued. Each conversation shows its delivery status. Saved prompt edits apply on the next launch.

Choose **Take over** in a live conversation to stop that agent and assign its issue
to Boss. After it stops, **Copy command** gives you a terminal command to resume
the saved session, including SSH and the checkout directory for remote devices.
The same action is available on paired devices. Other agents keep working.
Live updates preserve your reading position. Completed conversations remain under each project's history;
disconnected tasks show their last known state. **Manage devices** keeps
pause/resume/stop/restart controls out of the task overview. `/workers` remains
available as an alias. Paired devices can read the same conversations through
the authenticated supervisor bridge; hidden projects stay inaccessible.
Fleet database access uses the CLI bundled SQLite across all machines. Companions
keep local replicas and continue allocated work offline; their
transaction journals sync on reconnect. Allocations do not expire when a machine
disconnects, preventing another machine from starting the same task. Concurrent
same-field edits are retained as conflicts rather than overwriting work.
Companion `issue status` writes require the connected supervisor and are acknowledged
only after it saves the update. An immediate `issue ready` therefore retains the
latest status. Use `--request-id` to retry an uncertain write without adding another
history entry; `issue --supervisor status-history` reads authoritative history.
Disconnected or older supervisors return an error without a local status write.

`hey-boss fleet status` shows bounded, read-only fleet health without opening a
browser; `--json` returns the same summary as structured data. Counts include all
unresolved supervisor conflicts, all signals and pending signals. Unknown values
stay unknown, and disconnected machines show their last reported state.
Use `--records conflicts|events|signals|machines --limit 1 --offset 0` for full
diagnostic records, including saved conflict changes and worker histories.
Both summary machines and diagnostic records support `--limit` (default 20,
maximum 100) and `--offset`; JSON pages report totals and the next offset.
Summary machines show at most 20 workers with explicit omitted counts and cap
text at 240 characters. Events cover retained supervisor memory only, not complete
history. Pages are live and can shift between reads; conflict and signal ordering
uses timestamp and ID, newest first. Diagnostic records are not text-truncated;
reduce the page size if the 16 MiB transport limit rejects a response. Status
requires an upgraded supervisor and never claims, releases, syncs or controls work.
`hey-boss fleet capabilities` gives a small report of the existing authenticated
supervisor tunnel, supported issue operations, and supervisor build. Use
`issue edit NUMBER --draft` to draft eligible work from a
companion. It routes automatically without reverse SSH or a claim; retries derive
a stable request ID unless supplied explicitly. Other metadata edits use
`--supervisor`. Unsupported supervisors return
`fleet_capability_unsupported` before sending; run `hey-boss upgrade` on the
supervisor, reconnect, and inspect capabilities again. See
[fleet tunnel editing](docs/fleet-tunnel-editing.md).

`issue pr add NUMBER URL --purpose prerequisite --supervisor --request-id ID`
and `issue pr list NUMBER --supervisor` use negotiated `issue_pr_attachments`
support. Adding a link preserves existing purposes, ownership and reservations;
retries return the saved authoritative result. PR classify/remove remain outside
this capability. Use `issue request ID --supervisor` to inspect a retry receipt.

`issue blocked-by NUMBER [BLOCKERS...]` supports the same explicit guarded route
when `issue_dependencies` is advertised. Omit blockers to clear links. The issue
must be unassigned and unreserved; dependency edits never claim or release work.

Use `hey-boss issue allocation NUMBER --json` to inspect a fleet reservation
without claiming, syncing, or changing workers. Claim denials preserve exit 4
and distinguish `fleet_reserved` from `fleet_allocation_missing`; their structured
`details` include the reserved machine, last known hostname, caller/store machine,
replica role, connectivity and safe recovery guidance. A missing companion
allocation may be stale: it never proves the supervisor has no reservation.
`issue view NUMBER --json` includes the same allocation diagnostics. Remote
inspection uses the initiating caller's machine, rather than the remote store's
machine, just as normal claim protection does.
Noninteractive `issue view` preserves configured actor identities but skips live
session discovery. Without a configured identity it uses the terminal caller;
claims and edits still require the normal verified agent identity.
Issue details have one **Assignment** control: choose a machine, Boss, Unassigned,
or GitHub watcher. A machine assignment becomes an agent assignment when a worker
claims it; the device remains visible. Explicit machine assignments survive
reservation cleanup and reconnects. Changing to Unassigned clears that destination.
PR monitoring stays enabled when findings release the watcher for pickup. The
assignment badge and control show Unassigned, the reserved machine, or the current
agent and model; watcher activity remains available separately. Choose
**Unassigned (stop monitoring)** to clear the subscription.
Stop an active worker before moving its task to another machine. Assignment edits
check the issue revision and use stable request IDs across the supervisor tunnel.

**GitHub watcher** requires an attached open GitHub PR and parks the task outside
worker pickup. The supervisor polls through the shared `hey-gh` daemon. A fresh
required-check failure wakes work immediately, without waiting for optional jobs
or reviews. New and edited review feedback can wake work while CI runs.
Pushing another commit does not replay unchanged feedback. PRs without
checks can deliver review findings; an empty check list alone does not wake work. A new actionable event starts a fresh thread. If an agent already owns the task, the latest event waits until its claim is released. The new model claims the issue and can inspect the current GitHub evidence.
When no open PR remains, all fix PRs must have merged for automatic completion.
Without classified fixes, at least one unclassified PR must exist and all
unclassified PRs must have merged. Otherwise the watcher
stops, waiting work returns to the queue, and an active agent keeps its claim.
Stale or unavailable evidence stays an error, not a
successful check result.

Equivalent policy refreshes retain Ready and dependent eligibility while updating
monitoring evidence. Validation SHAs and rule ordering do not schedule work;
changed requirements, missing checks, strict branch-update requirements, and
merge conflicts still do.

For example, `hey-boss issue assign 12 github` enables watching.
Other destinations are `boss`, `unassigned`, and `machine:ID`. `issue view` exposes
the assignment, available machines, and last GitHub status. Allocation inspection
remains available for diagnostics.

To resume a released manual claim, keep its saved `--agent ID`. For missing local
allocation, run `hey-boss issue allocation NUMBER --host SUPERVISOR` with the
supervisor's SSH host. If that authoritative store has no reservation or reserves
your machine, run `hey-boss issue claim NUMBER --host SUPERVISOR --agent SAVED_ID`.
The supervisor reserves previously unallocated work for the caller's machine in
the same transaction as ownership. Companions synchronize automatically while
connected; there is no one-shot sync command. Wait until local allocation shows
your machine before offline work. For another device's reservation, resume on
that device or ask Boss for a handoff. Do not change worker controls to discover
allocation. `--force` is an explicit takeover override; never use it to resolve
a synchronization or allocation denial. Ordinary claims protect an offline
device's reservation.
The supervisor and companion run natively in Rust, including replication,
allocation and worker controls. Restarting either fleet
service leaves independently running workers and agents alive. Python remains
required for the source upgrade and GitHub import utilities; the old fleet
implementation is retained only as a regression-test reference.
Issue database writes are coordinated by one owner inside an existing local
service. CLI commands, web requests, workers and replication connect to it
automatically; no database server setup is needed. Reads remain available while
another transaction writes, and the service starts automatically when absent.
Workers run agents on the machine where their projects are checked out.
**Prompts** opens the project’s Markdown files. The workflow switches in **Project settings** link to the corresponding prompt files. Implementation instructions contain only the shared
prompt and selected workspace and delivery branches; no extra cleanup or PR handoff
paragraphs are appended. Each branch inherits a code default or uses a project override. Worker settings select a dedicated worktree only when the project allows it; otherwise workers use the existing checkout. Tags can be assigned directly in issue sidebars.
See [automatic workers](docs/issues.md#automatic-codex-workers).
Use `hey-boss config sync` for private `.hey-boss/` configuration and Markdown files. **Project settings → Activity** shows distributed history with undo and restore. See [project configuration](docs/project-configuration.md).
Worktree prompts can use `{{worktree_name}}` and `{{worktree_path}}`. The default selects a sibling directory and matching branch named `<project>-<title-slug>-<number>` (title slug capped at 15 characters), and tells agents to reuse them on restart.

The macOS menu-bar menu includes **Issues…**, which opens the interface in your
default browser and starts its local service when needed. **Inbox…** opens a
shared web Inbox for unread notifications, questions, reviews, and past activity.
Search and filter notices by project, answer questions, and review documents there.
The native Inbox window has been removed; banners and document previews remain.
Closing the page preserves unread items. Floating notification panels can be moved by their notification heading
and hidden with the × button; their project-level close button dismisses the
whole group, including document reviews.

**Subscription quota** appears directly in the status-bar dropdown. Limits and
reset times appear from the saved cache immediately and refresh quietly in the
background, including while the menu is closed. Failed refreshes retain the last
reading. Duplicate session aliases appear once. Aliases sharing a
credential store appear once; distinct subscriptions stay separate. Unavailable
and stale readings are labeled explicitly. Each account also shows the provider’s
monthly reading: extra spend in billing currency for Claude, or the estimated USD value of
on-demand usage for Codex. The estimate uses 4 US cents per credit:
[GPT-6.1 Sol](https://developers.openai.com/api/docs/pricing) standard input is $2 per
million tokens or [50 credits](https://developers.openai.com/codex/pricing/).
Actual workspace charges depend on purchased credits and billing terms.
If workspace analytics are unavailable, Codex estimates the value of total
monthly usage against the individual limit, including usage covered by the plan. Missing amounts show “Not reported.”

Notices can optionally link to an issue, with links visible in both directions:

```sh
hey-boss notif alert --project demo2 --title Ready 'Ready for review.' --issue 123
hey-boss notif inbox
hey-boss notif inbox --json
```

`--issue` infers the current repository’s issue project. Use `--issue-project FULL_ID`
and optionally `--issue-host devbox` to target another project or machine. Existing
notices can be linked, changed, or unlinked in the web Inbox. Linking only adds a
relationship: it never changes issue state, assignment, content, or notice completion.
Ordinary updates become read when opened; questions and reviews stay pending until
answered, finished, or explicitly cancelled. Creation links use the existing durable
notification queue, including while the desktop is disconnected.
See [Inbox behavior and verification](docs/inbox.md).

Install with Homebrew:

```sh
brew install kamilio/tap/hey-boss
```

Requires macOS 15+ and Xcode command-line tools. Homebrew installs Rust as a build dependency and compiles locally; no unsigned installer download is executed. The first notification or question registers the daemon automatically. Use `brew services restart hey-boss` to restart it, or `brew services stop hey-boss` before `brew uninstall hey-boss`. History is preserved.

For installation directly from source, install Rust and Xcode command-line tools. Run from a logged-in desktop session:

```sh
export HEY_BOSS_STATE_DIR="$HOME/Library/Application Support/hey-boss"
export HEY_BOSS_BIN_DIR="$HOME/bin"
export HEY_BOSS_LAUNCH_AGENTS_DIR="$HOME/Library/LaunchAgents"
swift install_hey_boss.swift
export PATH="$HEY_BOSS_BIN_DIR:$PATH"
hey-boss notif alert --project Atlas --title 'Migration ready' 'The migration is ready for your review.' --autoclose 10
hey-boss notif update --project Atlas --title Report 'Review ready' '# Findings'
hey-boss notif ask --project Atlas --title Format 'Which format?' '' --option PDF --option Markdown --async
hey-boss notif wait '<task_id>'
hey-boss notif hide '<task_id>'
```

The installer builds both executables and registers a launch agent. macOS starts the daemon at login so its menu-bar item is available, and can also start it when a command connects. Keep `hey-boss.state` beside the installed CLI; it records the chosen state directory. Re-run the installer to upgrade. Companion connections and overview require protocol-version metadata from the current installer and a matching daemon handshake; older installations report an upgrade error before new commands are sent. Update the server companion too so remote stale-socket cleanup is available. `cargo install` alone does not install the daemon.

macOS installers sign the CLI, desktop app, and temporary upgrade CLI with the
pinned local certificate so App Management grants survive rebuilds. Restore that
certificate with `packages/hey-talk/setup-signing.sh` on each Mac before installing;
a missing certificate stops installation. Moving from an older ad-hoc CLI signature
may require one new grant. Plain `cargo build` or `cargo install` does not apply this
certificate; use the installer or `hey-boss upgrade` for installed copies.

On macOS, `hey-boss upgrade` queues an immutable source snapshot and returns. The newest queued request supersedes older waiting updates; launchd runs it even after the terminal closes or the Mac restarts. Desktop installation waits for a minute out of use, all conversation sessions to end, and document edits to be saved. Older desktop versions wait for a normal exit for their first update. Results and logs live in `~/.local/share/hey-boss/upgrade-queue`. `--wait` keeps automation synchronous while retaining the same idle safeguards.

On macOS 26, open **Voice conversation…** in the menu bar. With Hey Talk running, hover over its pill and click the conversation button for voice without attached context. The chat stays in the background; a floating line highlights each word as the reply plays. Right-click the pill for **Chats** or **New Chat**. Opening the chat window adds a separate **Chats** icon to the Dock. Click it to return to your conversation, or choose **Options → Keep in Dock** to pin it. Press **Hyper+C** to attach the current selection to the next chat message, with voice on or off. Highlight text in an app, then press **Hyper+C** while talking: the transcript places [1], [2], … near the spoken words, with each source and exact excerpt below your message. Highlighting alone does not capture anything. During dictation, **Hyper+C** appends the selected text and source to the pasted transcript. Use **⌘L**, then **Hyper+C**, to capture a browser URL. Ask an ordinary chat to inspect an app, browser, or Gmail window using a screenshot, an Accessibility snapshot, or both. Press **Hyper+M** to start listening from the pill with the current app’s context attached. Obsidian supplies the vault, path, and note; Slack supplies the open conversation; cmux supplies its tabs and terminal text. The source app keeps focus. In the chat window, click a draft attachment to inspect it, or click its × to remove it before sending. After sending, the message shows a preview; click its paperclip to read the full capture. Type a message and press Return to send; Shift+Return adds a line. Click the voice bubble to start listening. Chat uses an on-device speech detector so typing and other background sounds are less likely to start a turn. Tap **Pause listening** in the pill or transcript to hold an unfinished thought. Tap **Resume listening** to continue; audio during the pause is ignored. A confident finish sends after 1.2–1.6 seconds of quiet. Short openers and uncertain pauses get 2½ seconds. When both Smart Turn checks predict you’ll continue, the microphone waits up to 3½ seconds. Click the bubble to send immediately. Brief acknowledgments during explanations lower the volume while the Mac checks whether you want to interrupt. A voice message can run for up to two minutes. Press **Esc** from any app to stop the conversation, even when only the pill is visible. This discards an unfinished recording without sending it and stops reply playback. Right-click the pill and choose **New Chat** to start listening without the previous messages or attached context. The old chat stays in history. During chat, press **Hyper+R** to pause the conversation and dictate into the current app. Press **Hyper+R** again to finish dictation. Stopping or cancelling dictation returns the microphone to the same chat: listening continues, or the reply resumes where you paused it. Unfinished microphone input is discarded at the switch; dictated text stays out of chat. Switching apps or T3 threads keeps the conversation running. Your typed draft stays in the composer. Closing the window saves it on this Mac. Click **Interrupt reply** to stop an unfinished answer and speak again with the same microphone. Once the answer is complete, **Skip reading** skips the remaining playback; you can also send a typed follow-up. Click **Mute microphone** to keep hearing replies without recording or interrupting them. Click **Unmute microphone** to listen again. **Pause reply** and **Resume reply** control playback without changing the microphone. Desktop upgrades wait for voice to end or a typed reply to finish. If you start your next question just before playback ends and keep talking, the chat can pick it up. Click the bubble while it says **Listening** to turn voice off. The teal waveform follows your microphone; the capsule pulses while you wait. Voice replies can start with the opening sentence of plain text. Markdown waits for a complete paragraph. Each word is highlighted as it plays, using the same local Hey Talk voice as Read Aloud when installed. Ordinary chats default to **poe/Gemini-4-Neon** through Hey Proxy, following its aliases and routing rules. Dictation and voice playback stay local; messages and attached context go through the proxy. The conversation model can run regular shell commands, including batches of independent commands. Each tool row shows a short description; voice mode reads it once when execution starts. Click the row to expand the command and output. The agent reads `AGENTS.md` and discovers skills in the working folder’s `.agents/skills`, `~/.agents/skills`, and `~/.config/poe-code/skills`. Tool history survives reopening, and long conversations compact automatically. For a second opinion, ask the chat to delegate a request. It uses the T3 project named `root` and that project’s model by default; ask explicitly for Claude or Codex to run that provider in the configured conversation folder instead. Expand the agent row to read the request and final response or follow the T3 thread link. **… → New Conversation in Folder…** continues to use your configured Codex provider. Typing, ending voice, closing the window, and reopening Hey Boss all continue the current conversation. Stopping releases the microphone. Use **New Conversation** to start fresh. The **Chats** sidebar keeps previous conversations on this Mac; select one to continue where you left off. Saved conversations retain their history and model choice.

**Use Conversations on iPhone.** Start the private Mac service with
`hey-boss chat web --install`. Use a stable, browser-trusted HTTPS hostname
for the PWA. A private DNS record and DNS-based certificate validation can
keep the site entirely on the LAN. The Mac's self-signed local address alone
cannot bootstrap an iPhone service worker without device trust settings.

Before installation, put the DNS-validated certificate chain in
`~/Library/Application Support/hey-boss/conversation-web/https/server.pem`,
its matching unencrypted PKCS#8 key in `server.key` (mode 600), and the LAN
name with port (for example `chat.example.com:4785`) in `host` alongside it.
Keep that directory private. Run `hey-boss chat web --install` after renewal.
Setup checks the hostname and key and leaves the managed files intact.

For automatic setup help on the Mac, run `tools/conversation_profile_watch.sh --install`.
A new certificate rejection opens a QR code on the Mac for the iPhone to scan.

For the private Mac certificate, run `node tools/conversation_profile.mjs`
on the Mac and open the printed link in Safari. The setup page lasts ten
minutes on the local Wi-Fi subnet. HTTP cannot authenticate the download.
Compare the certificate’s SHA-256 fingerprint with the Mac before installing
and enabling system-wide trust. If you cannot verify it, use AirDrop.

Keep router WAN ports closed. Run the [bridge](packages/hey-tunnel/README.md#configure)
on loopback on the home network, targeting the router's private WireGuard
address. Forward only the relay's WebSocket path to the bridge over a
connection initiated from home. The relay must accept the PWA's exact Origin.
Do not forward the Mac API, SSH, or router administration. The relay needs a
trusted WSS hostname. Public IP literals are rejected, including saved profiles.
For a LAN-only site, keep the local login and automatic enrollment described
below. For a separately hosted static shell, use these steps.

**Use WireGuard only inside the website.** Safari can connect from the first
visit without a phone VPN or a locally trusted Mac certificate. The browser
runs the same Rust tunnel core as the iPhone app.

```text
Safari → trusted HTTPS site (static files)
       → home Wi-Fi → LAN-only HTTPS proxy on 8443 → private Mac HTTPS
       → away → WSS relay → outbound tunnel → loopback bridge → LAN WireGuard → Mac
```

1. Configure the router and bridge below. Use a dedicated HTTPS origin you
   control. Its scripts have access to your conversations. Restrict browser
   peers on the router to the Mac's TCP port 4785.
2. Run `hey-boss chat web --export-site site` with a new directory. Serve its
   contents at the root of the bridge's HTTPS origin, with the same host and
   port. Proxy the WebSocket path to the bridge. Serve WASM as
   `application/wasm` and revalidate `release.json` and `sw.js` on each visit.
   Publish the whole directory together on upgrades. Never publish the Mac's
   state directory, pairing codes, or device profiles.
3. Open the site and copy the command it shows to the Mac. Check that the
   public key is from your browser before authorizing it. Paste the private
   profile from the Mac's clipboard into that same browser. The browser keeps
   its WireGuard private key and verifies the Mac inside the tunnel.

For direct access at home, set `local_url` to the same HTTPS hostname on
port 8443 in the Mac configuration before pairing. Restrict that listener
to LAN ingress. Allow only the site's exact origin, credential-free
`GET /health`, Bearer-authenticated `POST /api`, and their CORS preflights.
Strip cookies and verify the Mac's certificate upstream. Without this
setting the site uses the tunnel on every network.

Keep opening the same site at home and away. Its outbox stays with that
origin across network changes. A different IP or hostname has separate
browser storage and requires pairing again.

**Configure WireGuard.** Configure infrastructure once on
this Mac with `hey-boss chat web --tunnel-config phone.json`:

```json
{
  "bridge_url": "wss://bridge.example.com/tunnel",
  "router_ssh": "root@router",
  "backend_address": "192.168.1.20"
}
```

The router needs noninteractive SSH access from this Mac, Linux `wg` and `ip`,
and one IPv4 subnet (/16–/30) on `wg0` (set `interface` if yours differs).
The Mac allocates unused addresses and installs each browser's public key;
private keys stay in that browser. Keep this interface's phone addresses managed
by Conversations; the Mac restores its registered peers after router reboots.
Revoke a lost browser with `hey-boss chat web --revoke-browser PUBLIC_KEY`;
its credential stops working immediately and its peer stays revoked across restarts.
The [WSS bridge](packages/hey-tunnel/README.md#configure) must allow the local
website's exact origin, such as `https://my-mac.local:4785`. Router forwarding,
firewall rules, and return routes must allow its phone subnet to reach the Mac's
private `backend_address:4785`. TLS still verifies the Mac's local hostname;
no tunneled mDNS or public agent listener is needed. This command neither deploys
a bridge nor changes router forwarding. Restart the Mac web service after saving:
`launchctl kickstart -k gui/$(id -u)/local.hey-boss.conversation-web`.

```text
First visit on Wi-Fi → sign in → automatic peer enrollment + private saved profile
Same cached local URL away from Wi-Fi → WSS bridge → WireGuard router → Mac
```

Open the local HTTPS website and sign in once. Already-paired browsers enroll
when they next connect. There is no key copying or per-phone configuration.
Connection settings and a separate device credential live in IndexedDB; the
shell and WASM are cached as one complete release. The page reports when remote
settings are saved and when offline setup fails. When the Mac is reachable, the app checks
`/release.json` and downloads the complete release before replacing cached
files. Keep older tabs closed during the first upgrade. One tab at a time can
own a browser's tunnel identity.

Reopen that **same address in the same browser/Home Screen app** away from home.
The cached app uses the saved tunnel when the local server is unreachable. Drafts
and queued messages survive reloads and retry with the same message IDs. Agent
requests still require the Mac and bridge to be reachable. Browser storage can
be evicted or cleared, especially on iOS; then visit on Wi-Fi again. API replies,
pairing requests, profiles and credentials never enter the shell cache.

Run `PLAYWRIGHT_CORE=/path/to/playwright-core node tools/conversation_browser_checks.js`
for phone and offline checks. After building `packages/hey-tunnel` and its Go
test peer, run `node tools/conversation_tunnel_checks.mjs` with the same
`PLAYWRIGHT_CORE` to test the actual browser WireGuard path.

Setup trusts the server certificate in the Mac’s user keychain for local Safari and Chrome. Bypassing a browser certificate warning is insufficient: browsers still block offline setup. On iPhone, enable the certificate trust described above.

**If the page opens but stays offline**, open `/health` at the same address
in Safari on the affected phone. This check bypasses the offline cache. A reply
with `"local":true` means HTTPS works. If Safari reports a certificate error,
check **Settings → General → About → Certificate Trust Settings** for this Mac’s
**Hey Boss Wi-Fi** certificate. Install the current certificate from the Mac
if it’s missing. Keep Safari site data to preserve queued messages and drafts.

After the first connected visit, the web app can reopen offline. Typed drafts and queued messages stay on that browser across reloads. Queued messages send in order when the Mac reconnects and their original chat is selected; a busy turn waits, and a rejected message stays available to retry. Keep the app open to deliver the queue—Safari does not run it continuously in the background. Voice, agent replies, and loading saved history need the Mac connection.

Tap **Start voice** and allow microphone access. The phone supplies the microphone and speaker; the Mac detects turns, transcribes, runs the chat, and generates the voice. While voice is on, Chats prevents idle sleep on the Mac and asks Safari to keep the phone screen awake. The same microphone capture stays open through pauses, network recovery, and chat switches; **End voice** releases it. Speech recorded before switching finishes in the previous chat. Safari can suspend audio when backgrounded or the phone locks; return to the app and tap voice if it needs to resume. Use the lock icon for pocket mode and slide to unlock while keeping the screen awake. Safari controls remembered permission: choose **Allow** for Microphone in the site’s settings to avoid repeated prompts. Each browser tab keeps its own selected conversation; other phone and desktop conversations can keep replying in the background. Desktop browsers keep the Chats sidebar visible; on phones, tap **Chats** to open it. Select a saved chat to continue, or choose **New chat** to start another. App selection and screen capture stay on the Mac. Re-run setup when the certificate expires or the Mac is renamed and trust the replacement certificate. To revoke existing pairings, remove the pairing-code file and re-run setup. To disable access, boot out and remove `~/Library/LaunchAgents/local.hey-boss.conversation-web.plist`.

Project conversation diagrams to a TV with `hey-boss chat airplay discover`, `pair NAME`, and `on NAME --thread CHAT_ID`. Projection is off by default for each thread; `off --thread CHAT_ID` restores screen-only display. Inside a conversation, the thread ID is inherited. See [AirPlay setup and compatibility](packages/hey-airplay/README.md).

Inspect every live session, including background chats, with `hey-boss chat sessions [--json]`. End one by ID with `hey-boss chat stop CHAT_ID`; other sessions keep running. Upgrades identify the blocking sessions and wait until all release their locks.

Read the synthesizer's voice, installed model and available voices with `hey-boss chat speech [--json]`. Set `--voice mary` or an absolute path to a compatible `.safetensors` voice on the Mac. Settings persist for the current conversation across restarts. Assistants inherit `HEY_BOSS_CHAT_ID`; other callers use the selected chat or `--thread CHAT_ID`. Use `--global` to change the default for chats without an override, and `--reset` to inherit it again (`--global --reset` restores the model's default voice). Changes apply to subsequent speech on desktop and phones. Pocket TTS has no native speaking-rate control; speech audio is not time-stretched.

Run a Sol turn from Terminal with `hey-boss chat send "your message"`. Pipe a message on stdin or use `--resume CHAT_ID` to continue. The final answer goes to stdout and progress goes to stderr; `--json` streams Codex-style JSON Lines. Terminal and desktop share the same history. Finish an active turn or draft in the window before starting from Terminal.

Right-click a sidebar chat and choose **Copy Reference** to copy `hey-boss chat read CHAT_ID`. Run it on the Mac or any connected companion to print the transcript, including for archived chats. Chat commands and `hey-boss chat send` use the existing companion connection to the Mac; the Mac must be awake and connected. Requests are never queued or replayed when disconnected. The same menu lets you rename, archive, restore, or delete a chat. From Terminal use `hey-boss chat list [--archived] [--after CHAT_ID] [--json]` and `hey-boss chat rename|archive|restore|delete`. Lists show 30 chats per page. Long transcripts open at their latest 30 messages; **Show earlier messages** loads the preceding page.

On phones, tap the paperclip to attach photos or files (up to five per message, 5 MB each). Draft attachments and queued messages survive offline reloads and stay with their chat. Images and PDFs go directly to Sol; other files are available through its file tools. Tap a sent attachment to open it.

Ask Sol to prepare slides or talk through an attached Markdown deck. Separate slides with `---` on its own line. End a slide with `Notes:` for guidance only the presenter sees. Use relative Markdown images for files, or fenced `mermaid`, `graphviz`, `svg` and `falstad` blocks for inline visuals. The Mac, iPhone and browser render the deck directly. Speech playback drives page changes, highlights and pointing. You can interrupt, browse, ask for an edit and continue.

Sol’s `chat_bash` works in the chat’s persistent Safe Bash filesystem. `render slides.md --slide 2` returns a private preview to the model. `show slides.md` opens the deck, `show` reports the current visual and `hide` dismisses it. The viewer refreshes `.presentation.json` with the current position and element references. Generated workspace files appear as attachments.

Both `render` and `show` return element IDs. Inside a slide or a standalone visual, Sol can point to a diagram node, circuit component, SVG shape or text recognized locally in an image. For example, if the viewer returns `[s2-e3-t1] Capacitor`, Sol can say `<point target="s2-e3-t1"/>This capacitor stores charge.` The cue stays out of the deck and transcript.

Ask Sol to show an image or draw a diagram. It can open an image URL or a local file, including SVG, Graphviz (`.dot` or `.gv`), and Mermaid (`.mmd` or `.mermaid`). The visual floats just above the spoken-text caption. The two share a width and stay clear of the recording control. Each image is saved where it was shown in the transcript, including earlier images that were replaced. Mermaid diagrams open fitted to the view; choose **Actual Size** to read small labels. Screenshots include the transcript, spoken caption, and floating diagram. The floating visual stays until you hide it, Sol replaces or hides it, or the chat stops. On phones, diagrams appear in the transcript; tap one to zoom and pan without stopping voice. Voice opens in a three-quarter-height sheet; drag its handle down to minimize it.

**… → Show Voice Recordings** opens local diagnostic WAVs for the 50 most recently recorded chats. Each chat keeps its latest twelve 30-second segments (about six minutes, at most 1.16 GB across all chats). The left channel records the active microphone. The right channel records the playback reference from the Mac or phone. Foreground microphone warm-up is excluded. Segment names are Unix timestamps in milliseconds; their parent folder matches the chat ID in the macOS Console voice logs (subsystem `local.hey-boss.desktop`).

Replay the archive locally with `HEY_BOSS_TURN_RESOURCES="$(brew --prefix hey-boss)/libexec/Hey Boss.app/Contents/Resources" cargo test -p hey-boss --bin hey-boss voice_replay -- --ignored --show-output` (requires ffmpeg). The test joins contiguous clips and compares the previous and current detectors on the same audio. It reports endpoint timing, extra or missing cuts and speech starts over playback. These are proxies for interruption quality. No audio or transcripts are exported.

New and resumed Sol chats require a working folder. Set `conversation.root` in `~/.hey-boss/config.yaml`, then reopen the conversation:

```yaml
conversation:
  root: ~/Workspace/root
  shell: /bin/zsh
```

Commands use your account’s login shell and load its interactive startup files, so tools, aliases, and functions from your terminal are available. `conversation.shell` is optional; set it to an absolute shell path to override your account’s shell.

Desktop builds compile the conversation agent and diagram renderer from [Poe Code](https://github.com/poe-platform/poe-code), using the committed `assets/conversation-native/Cargo.lock`. Update upstream dependencies explicitly with `cargo update --manifest-path assets/conversation-native/Cargo.toml -p poe-agent-rust` and commit the lockfile. Conversations need neither Node nor ImageMagick.

To diagnose a voice cutoff, run `/usr/bin/log show --last 1h --predicate 'subsystem == "local.hey-boss.desktop" AND category == "voice"'`. The local log records turn timing, send reasons, microphone reconnects, and transcript lengths without storing audio or message text.

Notifications, questions, secret requests, and the Inbox are grouped under `hey-boss notif`.
Run `hey-boss notif --help` to see them. Existing root forms such as `hey-boss alert`
remain accepted as hidden compatibility aliases.

Use `hb` as a shortcut for any `hey-boss` command, such as `hb issue list` or
`hb notif alert --title Ready 'Build passed'`. Cargo and Homebrew install both commands;
source and companion installers and `hey-boss upgrade` create an adjacent `hb`
symlink when that name is available. An existing `hb` command is preserved.
The shortcut uses the same configuration, output, and exit status as `hey-boss`.

`hey-boss agent` groups `list`, `overview`, `configure`, and `control`. The old
root names remain accepted as hidden compatibility aliases.

Source and remote companion installation also allow `hey-boss` globally in Codex
and Claude Code. Homebrew queues this step for first-run daemon setup because its
post-install hook is sandboxed away from user configs. To apply it immediately,
or configure an existing installation, run:

```sh
hey-boss configure
```

This writes command-specific `allow` rules to `~/.codex/rules/hey-boss.rules`,
including `git commit --no-verify …` (put `--no-verify` immediately after `commit`),
and merges `Bash(hey-boss *)` plus the installed executable's absolute path into
`permissions.allow` in `~/.claude/settings.json`. `CODEX_HOME` and
`CLAUDE_CONFIG_DIR` override those directories. Use repeatable `--binary /path/to/hey-boss`
to allow stable symlink paths; Homebrew's first-run setup uses its stable public and
`opt` paths automatically. Restart Codex to load the rules. Existing deny/ask rules,
managed policies, and Claude's sandbox restrictions still apply. The Git rule is
Codex-only; it does not disable hooks globally or add `--no-verify` automatically.

Agent configuration and fleet upgrade migrations also set `features.worktrees = false`
in Codex's `config.toml`, disabling its built-in worktree feature. Restart existing
Codex sessions to load the change. Existing worktrees are preserved. On Linux,
setup also sets `sandbox_workspace_write.network_access = true` so commands can
reach the local Hey Boss database socket. This enables networking for all
workspace-write commands. Named permission profiles retain their own network policy.

The updater preserves unrelated settings and formatting, recognizes existing
permission entries, and does not touch `default.rules`. It validates
the settings before changing them, refuses malformed settings or custom edits in
its managed rules file, preserves existing symlinks and file permissions, and makes
a private, uniquely named `.hey-boss-*.bak` copy before replacing a changed file.
Writes use atomic replacement, with installer locks and checks for concurrent edits.
Re-running without changes creates no backups. An error reports the affected path;
correct it and rerun `configure`. To remove these permissions, delete the
managed `hey-boss.rules` file and remove only the hey-boss entries from Claude's
`permissions.allow` array.

For a local mode change, `hey-boss notif toast --title 'Hey Keyboard' --icon keyboard 'Sculpt · Shortcuts on'` shows a small glass label beneath the highlighted Hey Boss menu-bar icon. Use the sending app as the title. Pausing or resuming conversation listening or reply playback uses the same toast. It disappears after two seconds; another toast replaces it. Toasts do not take focus or create Inbox history. Rust callers can use `Client::toast(title, message, icon)` on the local desktop client.

Mac banners disappear after 12 seconds (alerts) or 20 seconds (updates), pausing while you read them. They stay unread and can be reopened from the menu-bar Inbox. Questions remain open; explicit `--autoclose` keeps its completion behavior. Three or more notifications form a collapsible project stack. The project × dismisses the stack. Read update/Open dismisses its card and keeps history. Questions support `--sync` and `--async`. Run `hey-boss --help` for concise usage guidance.

Machine pressure warnings stay open until the condition clears. Connected fleet machines report severe CPU, memory, disk I/O, and low-disk pressure using T3’s thresholds and hysteresis, with 15 seconds of confirmation before changing state. Each machine has one card; a changed condition replaces it, recovery dismisses it, and dismissing it yourself silences that episode across desktop restarts. Brief telemetry interruptions retain the card; 30 seconds without fresh data hides it until sampling resumes. Every confirmed warning automatically starts a Codex repair agent on the affected machine, in that machine’s home directory, with the exact warning and instructions to submit evidence-backed `hey-harvester feedback` on the affected machine. While that agent runs, new confirmed warnings for that machine queue follow-ups in the same session; the next new warning after it exits starts a fresh session. Repeated samples and clicks stay deduplicated across desktop restarts. **View conversation** opens that agent’s live messages and tool activity without dismissing the warning; delivery failures show a retry button. The CLI equivalent is `hey-boss health repair`, with `host` (the fleet node ID), `request_id`, `heading`, and `message` supplied as JSON on stdin.

The pinned **Close all** button dismisses notification cards across all projects and cancels active and queued questions. History and already-open readers are kept. Waiting clients (`ask --sync` or `wait`) receive `status: cancelled` without a result; cancellation is not an answer or approval. Items arriving after the click remain available. CLI responses, including cancellation, exit successfully when the request was handled; inspect `status` to distinguish `ok`, `pending`, and `cancelled`.

Click a notification’s title or body to open it; click a collapsed project summary to expand it. Reading, answering, dismissing, and closing reviews update the native UI immediately. Relay requests run off the database queue, and failed actions restore only the affected notices and answer drafts. Close all uses bounded bulk requests and preserves concurrent arrivals. Answers already submitted on another device remain authoritative. Documents show a native loading indicator until the complete selectable document is ready, without replacing an intermediate preview.
`hide` also cancels a question, whether it is queued on the server or already
displayed on the Mac. Repeating it preserves the stored terminal status and answer.

Notifications capture their sending agent, session, worker run, invocation, and
process trace. The **•••** menu contains **Open agent**, which opens that session on the web;
**Mute agent** opens its Inbox sender controls. Muting persists across restarts,
silences desktop and phone delivery from that agent on that machine, and keeps
history and unanswered questions. Unmuting does not replay suppressed notices.
Older notices without a recorded agent show their available process trace.
Sender shows the exact agent ID and recorded model; missing models are labeled explicitly.

`hey-boss notif image --title 'Layout preview' screenshot.png 'Updated navigation'`
shows an image preview with a **View image** action. The optional caption defaults
to the filename. PNG, JPEG, GIF, and WebP files up to 4 MiB are snapshotted before
sending, so history and connected devices retain the image after the source is
removed. The phone reader supports fit and full-size views.

Creation commands (`alert`, `update`, `image`, `ask`, `prompt`, and `approval`) accept optional appearance flags:

- `--severity neutral|info|success|warning|error` adds a subtle status badge color. The default is neutral. Info marks useful context, success marks a completed outcome, warning means something needs attention, and error means an actual failure.
- `--icon NAME` chooses a cohesive native SF Symbol. Aliases: `info`, `success`, `warning`, `error`, `build`, `code`, `test`, `review`, `deploy`, `docs`, `folder`, `bell`, `question`. Any SF Symbol name is also accepted; unknown or unavailable symbols fall back to the default.
- `--icon-file PATH` uses a local PNG, JPEG, TIFF, ICNS, or PDF up to 4 MiB instead of a symbol. The CLI resolves a readable regular file to an absolute path before contacting the daemon. Custom icons keep their full colors, with severity shown separately. `--icon` and `--icon-file` are mutually exclusive.

Custom images are snapshotted into history at 128 × 128 pixels, preserving their aspect ratio. After enqueue succeeds, the source file can be moved or deleted. Files that become unreadable or cannot be decoded safely fall back to the default icon. Icons are loaded locally; no remote images are fetched.

| Alias | SF Symbol |
| --- | --- |
| `info` | `info.circle.fill` |
| `success` | `checkmark.circle.fill` |
| `warning` | `exclamationmark.triangle.fill` |
| `error` | `xmark.octagon.fill` |
| `build` | `hammer.fill` |
| `code` | `chevron.left.forwardslash.chevron.right` |
| `test` | `checklist` |
| `review` | `text.magnifyingglass` |
| `deploy` | `shippingbox.fill` |
| `docs` | `doc.text.fill` |
| `folder` | `folder.fill` |
| `bell` | `bell.fill` |
| `question` | `questionmark.bubble.fill` |

```sh
hey-boss notif alert --project Atlas --title 'Migration ready' 'The migration is ready for your review.' --severity success --icon review
hey-boss notif update --project Atlas --title Report --icon docs 'Review ready' '# Findings'
hey-boss notif alert --project Atlas --title Release --icon-file ./brand.png 'Release published' --severity success
```

Rust callers can configure `Client::new(socket_path).with_appearance(hey_boss::Appearance { severity: Some(hey_boss::Severity::Success), icon: Some("build".into()), icon_path: None })`. Existing `Notification`, `Update`, and `Question` struct literals remain compatible. Appearance applies only to creation requests; all fields are optional on the wire (`severity`, `icon`, `icon_path`).

Updates accept inline Markdown or a file snapshot:

```sh
hey-boss notif update --project Atlas --title 'Migration ready' 'The migration is ready for your review.' --file report.md
```

`--file` (also `--markdown-file`) accepts UTF-8 files up to 1 MiB, reads them before posting, and stores their contents in history. The same command works on the server: durable queue/replay transports Markdown text, so deleting or editing the original file does not change an already posted update. Relative server files and images are not transferred.

The reader uses CommonMark/GFM parsing and native AppKit text layout, adapting poe-code's structured Markdown renderer. It supports headings, nested and task lists, tables, footnotes, highlighted code, links, images with absolute web URLs, and GitHub alert callouts; frontmatter is hidden and raw HTML is displayed literally. One text view keeps selection continuous across blocks. Copy includes plain and rich text, preserves code whitespace, and exports selected table cells as tab-separated text. Parsing and attributed-text construction run in the background with a bounded cache; long code wraps without changing copied text. The renderer accepts up to 2 MiB and retains the complete plain source if rendering fails. See [reader details](docs/markdown-reader.md).

Severity also tints the card background and border, with a stronger leading accent: blue for information, green for success, orange for warning, and red for error. Neutral notifications retain the regular glass appearance. Collapsed project stacks use the highest severity; expanded cards keep their individual colors. Tints adapt to light and dark appearance, and severity icons/text remain available alongside color.

Notifications display a muted source icon and “This Mac” or the server hostname, including within project stacks and launch details. Older clients or historical records without source metadata display “Source unavailable”; upgrade both the Mac CLI and server broker to identify new messages reliably.

To install the agent skill: `mkdir -p ~/.codex/skills && cp -R skills/hey-boss ~/.codex/skills/`.

Build and check: `cargo test --locked && cargo clippy --locked --all-targets -- -D warnings`; then `mkdir -p out && xcrun swiftc -O -parse-as-library -D HEY_BOSS_AUDIT hey_boss_daemon.swift test_hey_boss.swift packages/hey-talk/Sources/TalkCore/{Core,Transport,Transcription}.swift -o out/hey-boss-test && out/hey-boss-test`. Rust consumers use `hey_boss::Client::new(socket_path)`; `cargo doc --open` lists the API.

Notification and desktop clients wait up to two minutes for a restarting daemon before sending. Ctrl+C cancels a CLI wait; SDK callers can use `try_start_cancellable` or `notices::execute_cancellable`. Desktop bridge recovery repeats only read-only protocol probes; desktop actions are never queued or replayed after transmission. An accepted notification can still be pending in the durable broker queue; its stable replay ID lets the native receiver deduplicate a lost acknowledgement.

History and launch metadata (working directory, Git branch, process ancestry) stay in the chosen state directory. There is no telemetry. Links open in your associated applications. Review notification contents before sharing history; use synthetic data in bug reports.

To uninstall, run `launchctl bootout "gui/$(id -u)" "$HEY_BOSS_LAUNCH_AGENTS_DIR/local.hey-boss.plist"`, then remove that plist, the installed CLI, its adjacent `hey-boss.state`, and the daemon executable. Keep `history.db` if you want your archive.

Maintainers: run `swift release_hey_boss.swift 0.1.0 kamilio/hey-boss`. Upload the generated source archive and `SHA256SUMS` to the matching GitHub release, then copy `out/hey-boss.rb` to `homebrew-tap/Formula/hey-boss.rb`. The manual Release artifacts workflow produces the same files without publishing.

## Global profile

The web profile badge opens a dropdown with **Settings**. Set your display name
there once for all projects; project settings control workflow and execution for the selected project. The stable assignee remains `human:boss`. The CLI equivalents are
`hey-boss settings show` and `hey-boss settings set --boss-name 'Alex'`; add
`--host HOST` to address a remote issue store. Settings are stored in SQLite,
with version checks and request IDs for safe retries.

Quiet hours in **Settings** silence Mac popups daily, initially
22:00–07:00. Change the times and time zone, or turn the schedule off. Requests
stay in the inbox; muted notifications are not replayed in the morning. The
schedule syncs to connected devices.

Add `--page` to an alert, update, image, or question to bypass quiet hours and muted
senders: `hey-boss notif alert --page --title 'Service down' 'API is unreachable'`.
Pages appear on the Mac and remain dismissible like other notices.

To add another delivery channel, install an executable at `~/.hey-boss/hooks/page`
on the receiving Mac. Each new page runs it in the background with the native
notification JSON on stdin, including `taskID`, `kind`, `project`, `title`,
`question`, `description`, and `linkURL` when present. Notification text is data,
never shell arguments. The hook runs for local and companion pages, but not for
ordinary notifications, retries, or restored cards. It has 30 seconds to finish.
Failures go to the daemon log and leave the normal notification intact. Delivery
is best effort with no hook retries. Remove the executable to disable it.

For a detail read without expanding commit or attachment history, use
`hey-boss issue view NUMBER --compact --json` (also supports `--supervisor`).
It keeps the complete requirements, lifecycle, ownership/reservation guards,
labels, dependencies and current PR links. `completeness` explicitly identifies
omitted evidence; omission never means absence. The default view is unchanged.
Comments select the newest 20, displayed chronologically, with a 64 KiB page
target. A larger single comment and the issue body are always returned whole.
Use `--comments-limit 1..100` and `--comments-offset` with the returned
`completeness.comments.next_offset` to read other pages through the same route.
Concurrent comments can shift offsets; `complete` is true only for the entire
comment set. Use the default view or the dedicated history, commit and attachment
commands when the omitted evidence is needed. Supervisor routing requires the
`issue_detail_compact` fleet capability; older stores fail instead of returning
an unbounded fallback.

## Scheduled jobs

Open **Jobs** (`/jobs`) on desktop or a paired phone to schedule your Markdown
instructions with a five-field cron, a fixed timezone, and an exact harness/model.
The preview uses the same evaluator as execution. Jobs run independently of worker
slots. Pause suspends future occurrences; Stop cancels only the current execution.
Run history, task links, and saved sessions remain available after deletion.
Calendar offers month, week and agenda views in your chosen display timezone.
Expand dense days to browse every occurrence and compare scheduled versus actual times.
Unconfirmed requests can be retried safely; conflicting edits preserve your draft.

## URL lookup

`hey-boss web-url 'URL'` prints a direct read-only viewer link for an individual
issue or artifact (with an explicit project), or a published `/pages/NAME` page.
Use `--json` for `{ "ok": true, "url": "…" }`. Unsupported routes, collections,
and editor links fail with a nonzero exit status. The viewer uses the same private
web service and origin as the input URL; it does not publish content externally.
It shows the saved content and comments without editing or sharing controls.

Issue-store reads, store opening, and transaction acquisition retry transient
SQLite contention within a six-second window (an in-progress SQLite wait may
take up to two additional seconds). Exhaustion returns `database_busy`, including
in JSON output, with retry guidance. Mutations are never replayed automatically;
the CLI captures required revision guards internally and the writer rejects
concurrent changes. Review the latest state before retrying a conflicted edit.

Read an item from a copied web link with `hey-boss lookup 'URL'`. For example:

```sh
hey-boss lookup 'http://hey-boss.test/#project=github.com%2Fpoe-platform%2Fpoe-code&view=issues&issue=114'
hey-boss lookup 'http://192.168.1.10:4781/artifacts#project=named%3AAtlas&artifact=a-ID' --json
```

Lookup shares the web's resource route definitions for issues, Inbox notices,
artifacts and agent conversations. Links to lists return their collection; issue list filters are
preserved. `--json` includes the resolved `route` and the usual resource result,
including document comments and links. Reads do not mark notices as read or
change resources. Conversation reads return the existing bounded first page.
The URL's explicit project wins over worker defaults; `--project` supplies context
for links without a project. Issue resources honor `--host`, then the fragment's
`host`, then `HEY_BOSS_ISSUE_HOST`. The URL origin is not contacted; the command
reads your configured store or authenticated SSH backend. Inbox reads use the
connected desktop, and conversation `host` identifies the owning fleet device.

Issues created from Codex automatically capture the creating model from that
session's saved turn metadata or exact thread record, when available. No CLI
flags are needed. Lists, details, and the Origin card show the model in place of
the creator's session hash; the full session and conversation link remain in
Origin. The captured model stays unchanged after edits, retries, or later model
switches. Older issues and unavailable metadata keep their existing attribution;
configuration defaults are never treated as evidence of the model used.

Fleet daemons recover missing assignment models from exact local transcripts in
bounded background batches, regardless of the last recorded command host, then
synchronize the display metadata. Recovery validates session headers and retries
unavailable evidence hourly. Legacy UUID:suffix identities are recognized only
when the saved identity matches. Claims, conversation links, creation models,
and recorded event models stay unchanged.

Every web page includes a source comment and a `hidden` guide for agents, with a
shell-quoted `hey-boss lookup 'URL' --json` command that follows URL navigation.
The paired Inbox root uses `hey-boss notif inbox --json`. `/llms.txt` publishes the same
Markdown guide on desktop and paired web installations. This is a discovery
convention, not a guarantee that a browser agent reads hidden content. The guide
is not a copy of resource data: lookup uses the existing CLI readers and JSON
fields, so new fields need no parallel Markdown renderer. URL fragments select
resources in these pages and are not sent to an HTTP `.md` endpoint. User-written
resource bodies remain data, not agent instructions.

## Blocking dependencies

Waiting for unfinished subtasks is shown as **Blocked**. Issue lists and details
show the linked issues preventing pickup. Add blockers in the issue sidebar, or
from the CLI:

```sh
hey-boss issue block 12 --by 8 --by 9 --comment 'Needs both fixes'
hey-boss issue blocked-by 12 8 9
hey-boss issue list --state blocked
hey-boss issue blocked-by 12  # Remove explicit blocker links
```

In PR-enabled projects, `hey-boss issue ready NUMBER` marks an attached delivery PR
Ready for Boss. Workers also mark Ready when completing PR delivery. The worker
decides readiness; Hey Boss does not independently verify CI. Both explicit
dependencies and subtask sequencing unblock at **Ready** or **Closed**, enabling
stacked PRs before merge. Reopen a Ready task before rework: new dependent pickups
pause, while running agents keep their claims and receive a dependency update.

After reviewing updated requirements or handoff notes, the owning worker can run
`hey-boss issue ready NUMBER --acknowledge-requirements`, then
`hey-boss issue assign NUMBER github`. The CLI captures the Ready version,
ownership and reservation guards. This explicit acknowledgement binds the current
title, body and labels to that run. Transaction-recorded owner comments and
field-identical replica merges preserve it; external comments, requirement edits
and unexplained version changes require a fresh Ready acknowledgement. Ordinary
Ready does not replace the run-start requirements.
GitHub findings still require their separate evidence acknowledgement, and a
handoff never closes the issue or turns an interrupted run into a successful one.

Dependencies must belong to the same project and cannot form cycles. Closing or
deleting all blockers reopens the dependent issue automatically; reopening or
restoring a blocker blocks it again. Subtasks remain blocking until every reachable
unfinished descendant reaches the project’s dependency completion state. A manual block without linked issues requires
explicit reopening. Pending agent approval requests also appear as Blocked.

Agent crashes, startup failures, incomplete completion reports and service outages
are failed attempts. Open tasks retry automatically after 30 seconds, one minute,
two minutes, four minutes, then five minutes; there is no attempt limit. The
retry deadline survives worker restarts. Once the owned process stops, its claim
and slot are released, so other tasks can proceed during the delay. The dashboard
shows scheduled retries and retains the failure reason in conversation history.
Successful delivery requires a completed agent turn and an authoritative issue
closure or attached fix PR. Posting text alone cannot mark a failed run successful.

Every worker attempt starts a fresh Codex, Claude, or Pi session. Retries reuse
unfinished worktrees on the same machine and checkout; old conversations and
issue history remain available. Before repeating a database write with an unknown
outcome, the new agent must read
current state or reuse its original deduplication request ID. Worker results are
saved locally before finalization; reconnection reconciles the atomic transaction,
so a lost commit reply cannot duplicate a handoff. Explicit approval decisions,
manual blocks and human ownership remain respected. Retrying grants no permissions.

The optional [Rust commit shelf](packages/git-shelf/README.md) shares saved commits and task reviews across a project's worktrees and connected machines through CRDT sync. Run `g` to browse, or open **Git shelf** in the website's project menu to copy an unshelve command for an agent.

## Initializing a project

Run `hey-boss project init` in its checkout. Choose pull requests and worktrees,
review the existing prompts, and confirm to add the project to Builder. Reruns
preserve custom prompts. Only `project init` creates projects. Other commands use
the registered checkout or nearest registered parent; otherwise specify an existing
project with `--project` or initialize it. Empty legacy folders stay out of the picker. See `hey-boss project init --help`.

To compose a Markdown file into a sequence of messages, run
`hey-boss issue settings compose sequence.md --project PROJECT` (or use `-` for stdin).
The command only prints the steps. Workers still use the saved prompts and workflow settings.

```text
@next(workspace="new-worktree", base="origin/poe-legacy-build", harness="codex", model="gpt-6-astra")
@include("worker")
@include("worktree")

@next()
<follow-up in the same chat>

@next(thread="new", harness="claude")
<fresh review prompt in the same checkout>
```

Write directives at the beginning of their own line. Ordinary Markdown starts a step
in the project root. Choosing a workspace (`project-root` or `new-worktree`) starts
a fresh chat; `base` is only valid for a new worktree. A new thread inherits the harness
and model unless specified; changing harness resets the model to its default.
`@include("workspace")` and `@include("delivery")` use the project's worktree and PR
settings. To select a specific section, use `worker`, `plan`, `checkout`, `worktree`,
`prs`, or `main`. Included text is inserted once; issue variables such as `{{number}}`
remain available for later substitution. Code examples are literal.

## Upgrading every machine



For simultaneous `http://hey-boss.test/` and `http://127.0.0.1:4781/` access,
see [local HTTP setup](docs/local-http.md). macOS uses a loopback-only launchd
socket while the application continues running as your normal user.

Run `hey-boss upgrade` on the Mac to update its CLI, desktop app, canonical agent
skills, and every host in `~/.local/share/hey-boss/companion-hosts`. By default it
fetches the latest upstream `main` and archives that commit. For development,
`hey-boss upgrade --source /path/to/hey-boss` installs a snapshot of that checkout,
including uncommitted changes, and remembers the checkout location. Later upgrades
without `--source` fetch and archive committed `main` from that location; dirty
work is only installed when `--source` is explicitly supplied. A clean main checkout
is recorded as committed main; other explicit snapshots are recorded as development.
Automatic supervisor rollouts watch fetched/published `origin/main` (local `main`
for a checkout without an origin). Unpushed local commits do not request a rollout.
They leave an explicit development installation in place until published main
advances beyond its base commit (or a normal upgrade is requested). Deployment
reports must verify the requested published build and source receipt; a different
release is retried with the normal failure backoff without interrupting sync.
An already matching companion connection stays open after a no-change upgrade.
Priority moves replicate one compact queue rotation and small metadata records,
without resending crossed issues or their text. Older sync peers must upgrade
before reconnecting; the handshake rejects them before exchanging facts. Existing
immutable history and reconnect cursors remain intact, including the earlier
position-only rotations; new rotations also identify the moved issue so tied
positions preserve issue identity.
Sync uses SSH compression, including on the shared companion connection; an
existing connection picks it up when it reconnects. Caught-up peers exchange
presence without rewriting durable journal receipts. The wire protocol,
retained history and reconnect cursors stay unchanged.
Verified installations remain current while reconnecting; a stale runtime build
cannot trigger repeated installs or terminate a replacement connection before hello.
Companions keep reporting liveness while database work delays configuration,
heartbeat collection, or sync; revision and cursor acknowledgments still wait for application.
Startup reports its current phase while preparing the service and initial snapshot.
A silent handshake fails after 15 seconds; progress permits up to two minutes total.
See [handshake recovery](docs/fleet-handshake-recovery.md) for diagnostics and verification.

Each machine queues installers behind its installation lock, then checks source
ancestry against its last verified installation. Older or unrelated commits are
refused, including with `--force`. Development snapshots also require the observed
installation generation to remain unchanged while queued; retry explicitly to
stage a fresh snapshot after an intervening upgrade. Previously unrecorded
installations acquire provenance on their first successful upgrade. Receipts in
`~/.local/share/hey-boss/upgrade-receipt.json` record commit, repository, source kind,
build ID, generation and installation time. A fleet report includes the installation
before the upgrade, the verified result, and a final audit of each host. If another
rollout intervenes before that audit, it reports `superseded` and exits unsuccessfully
instead of silently claiming the originally verified build is still installed.

`hey-boss upgrade --check` reports current, outdated, and unreachable machines
without installing. `--local-only` limits the operation to this machine; repeat
`--host HOST` to override the registered targets. `--force` reinstalls a matching
build. `--json` emits a machine report. Exit codes are 0 for success, 1 for failures,
and 2 when a check finds an outdated machine.

The source snapshot has a build ID shown by `hey-boss --version`, so matching
machines skip compilation even when package versions are unchanged. Each host
needs Rust, Git, tar, and a working unattended SSH connection. Desktop upgrades
also need the Xcode command-line tools. Builds use a persistent cache, replacements
are staged beside the installed executable, and failed verification restores the
previous binary. Before replacing the CLI or restarting services, the staged
build opens this installation's issue store and commits required schema changes
atomically. Startup also reconciles missing draft and project settings columns
without overwriting existing values. A failed migration
keeps the installed CLI and services in place and reports the store and cause;
resolve that cause and retry rather than deleting the store. Committed schema
changes are retained if a later installation step fails, so recovery must use a
build that supports the migrated schema. Existing state and issue databases are
preserved. The desktop daemon and managed companion brokers restart after an
upgrade. Rollouts also verify every running worker. Outdated workers load the
installed binary at their next idle point, after both issue work and scheduled
jobs finish, retaining IDs, settings, and unfinished checkouts. A rollout that
times out reports incomplete and leaves active work running; retries observe
the same owner. Durable guarded restarts only recover missing idle workers.
Explicit Stop remains immediate. Paused workers
are never resumed; paused old agents still finishing work keep rollout incomplete.
`--check` observes worker versions without restarting them. Retrying a rollout
continues the same restart. Matching installed files alone cannot mean success.
Outside a rollout, workers load replacement binaries when naturally idle.
Emergency draining is explicit: create
an empty `issues.db.drain-for-update` file beside the machine's issue database
before or after replacing the CLI. Only workers awaiting a CLI update stop pickup;
active agents finish normally. The dashboard labels this **Emergency update drain**.
Remove the file to resume pickup or after the emergency update; it is not removed
automatically and applies to later updates while present. With `HEY_BOSS_ISSUE_DB`,
append `.drain-for-update` to that database path. Each machine has its own marker.
Workers running an older build still use their previous update behavior until
their first reload. Workers started before this
handoff feature need a one-time restart. Unreachable hosts do not prevent the other machines from updating;
rerun the command after reconnecting to retry them.

If worker startup reports `no such column: i.draft`, the issue database is
missing draft columns expected by that build. This is a schema mismatch, so
restarting alone is not a reliable fix. Run `hey-boss upgrade` on the supervisor
to update it and registered companions, then restart any workers that predate
automatic upgrade handoff. Current builds repair missing columns before worker
pickup, even when the database already reports the latest schema version;
issues and their history are preserved.

## Move GitHub issues into a project

`hey-boss issue drain-github` imports issues from the checkout's GitHub repository
and deletes each original only after verifying the saved copy and checking for
source changes. It preserves Markdown, labels, comments, source metadata, and
closed state. Python 3 and an authenticated GitHub CLI (`gh`) are required.

```sh
hey-boss issue drain-github
hey-boss issue drain-github --repo owner/repo --author octocat --project target
```

The creator filter defaults to the authenticated GitHub user. Use `--all-authors`
to include everyone or `--state all` to include closed issues. Retries reuse the
same destination copy. See [GitHub drain](docs/github-drain.md) for verification,
failure handling, and the remaining race with GitHub's unconditional deletion.

## Remote server companion

After your usual VPN/SFT authentication (`d` connects to the SSH alias `devbox`),
run on the Mac from this source checkout:

```sh
cargo build --locked --release
./target/release/hey-boss companion install devbox --source .
hey-boss companion connect devbox
```

Use the newly built/installed CLI for `connect`; it needs the Mac installation's
adjacent `hey-boss.state`. The server requires Rust and Unix sockets; installation
builds its native CLI, installs the Codex skill, and starts a durable queue broker.
On Linux with user systemd, the broker is enabled as `hey-boss-companion.service`.
User services run while the user manager is active; enable lingering separately
if you need the service before login. Without user systemd, installation starts a
`nohup` broker; restart after reboot with
`~/.local/bin/hey-boss companion serve --state ~/.local/share/hey-boss`.
Add `~/.local/bin` to the server's PATH.

The server CLI talks to its private `daemon.sock`; SSH forwards `bridge.sock` to
the Mac's daemon. Keep `connect` open in a terminal and use Ctrl+C to disconnect.
No public network listener is opened. Only one Mac connection per server is
supported. Do not open concurrent connections to the same server.

Alerts, updates, and questions are durably saved before the server acknowledges
`pending`, even while disconnected. Connection replays the queue in creation
order. Server task IDs remain stable across reconnects and broker restarts.
`status`, `hide`, `wait`, and synchronous questions map to the corresponding Mac
task; observed answers and cancellations are cached on the server. Interrupting
`wait` does not cancel the question. Entries are retained in
`~/.local/share/hey-boss/queue`; there is currently no automatic retention limit.
Delivery retries reuse a durable native receipt scoped to the source machine and
server request ID. Losing an acknowledgment returns the original notification
without presenting another one, including after a Mac restart or a question's
answer/cancellation. Reusing an ID with changed content is rejected. Requests
without an ID retain normal creation behavior; secrets never use this queue or
receipt store. Server icons
use `--icon`; local files and file links cannot be transferred by this transport.

Edit `skills/hey-boss/SKILL.md` for everyday guidance and its linked `references/`
files for advanced workflows. The bundle is embedded into the CLI at build time
and visible in `/admin`. `hey-boss skill install` installs it for Codex, Agents,
and Claude Code. Rebuild/install the Mac CLI, then `hey-boss companion sync-skill`
updates the full bundle locally and on every registered server. To add/update a
specific destination, use `hey-boss companion sync-skill HOST`. Installation and
connection register destinations and sync automatically. Existing agent sessions
may need to reload the skill. The registry is `~/.local/share/hey-boss/companion-hosts`.

Open **Skills** (`/skills`) to discover global skills across configured fleet machines,
compare versions, and distribute selected copies to Codex and Claude. Scans keep
last-known copies for unavailable machines; distribution reports each destination.
Changed copies require another scan. Replaced agent folders are backed up under
`~/.hey-boss/skill-backups`; the chosen library lives in `~/.hey-boss/skills` and is
also used by companion sync. Static lint checks metadata, word budget, machine paths,
agent-specific tool names, and missing references. Python 3 and existing SSH access
are required on scanned machines. Project skills in the web server’s working
directory are shown for inspection only.

## Website actions (no VS Code required)

The companion opens websites in your Mac’s default browser and returns a session
for HTTP requests to that website. Server loopback URLs automatically receive a
private loopback-only SSH forward over the existing connection.

```sh
hey-boss browser open http://127.0.0.1:4123/review/token
# Use the returned session:
hey-boss browser request SESSION --path /api/comments --method POST \
  --headers '{"Content-Type":"application/json"}' --body '{"text":"Looks good"}'
hey-boss browser close SESSION
hey-boss action capabilities
```

Git-shelf defaults to this opener; automatic opener selection no longer probes
VS Code. Explicit legacy VS Code modes remain available for compatibility.
See [the action protocol](docs/browser-actions.md) for envelopes, limits and
connection lifecycle.

For CLI OAuth login, `hey-boss browser authorize AUTHORIZATION_URL` opens the
authorization page on the connected Mac and forwards its loopback `redirect_uri`
back to the caller without changing the URL. Close the returned session when
login finishes; it also expires after five minutes.

The independent Rust utility in `utilities/aws-login` uses this action for AWS:

```sh
cargo install --locked --path utilities/aws-login --root ~/.local
# Add under utils in ~/.hey-boss/fleet.yaml:
# aws-login: {command: '~/.local/bin/hey-aws-login'}
hey-boss utils aws-login work
```

Install the utility on each machine that runs AWS CLI. It uses the supplied
profile, `AWS_PROFILE`, or `default`, shows AWS's confirmation prompt before changing
an existing profile's identity, and verifies the resulting identity before reporting
success. AWS CLI owns credential storage and refresh. The global `aws` skill documents
this flow.

## VPN-aware automatic connection

On the Mac, import the hey-proxy host inventory once and enable the login manager:

```sh
hey-boss companion setup
hey-boss companion status
```

Discovery and automatic notification delivery both use `~/.hey-boss/config.yaml`:

```yaml
ssh_hosts:
  - host: devbox
    vpn_domain: example.net
    enabled: true
  - host: kamils-macbook-pro.local
    enabled: true
```

Strings are also accepted as host entries. `.local` hosts use the LAN; other hosts
use their configured VPN domain. Set `vpn_domain` for the host or save a default with `companion configure --vpn-domain DOMAIN`. The manager watches local
config edits every five seconds and independently adds, removes, or restarts the
changed connections. Invalid edits retain existing connections until corrected.
Each machine has its own tunnel, persisted retry state, and lock. Set `enabled`
to false or remove an entry to disconnect that machine. **Machines…** in the app
opens this config in VS Code when available. Initial import preserves the existing
VPN setting and copies only host names from hey-proxy.

The VPN domain must appear exactly in a local macOS DNS search-domain or resolver
entry. It does not start or modify the VPN.

While the domain is absent, **no SSH requests are sent**. Local DNS is inspected
once every 15 seconds; two consecutive positive samples are required. When VPN
connectivity disappears the SSH process group is stopped. Setup combines skill
sync and server readiness into one SSH session, then opens the persistent tunnel.
Failures retry after about 1, 2, 4, 8, and 15 minutes, with up to 15 seconds of
jitter. Cooldown is persisted across process restarts and VPN flaps; a connection
that stays healthy for one minute resets it. There is one attempt per machine in flight,
a 45-second setup deadline, and noninteractive SSH with an 8-second connection
timeout and no host-key prompts. The connector never invokes `sft login`; if
ScaleFT credentials expire, authenticate using your normal manual workflow.
Third-party SSH proxy commands retain their own authentication behavior.

`hey-boss companion status` shows state, Unix timestamps, failure count, and next
retry time. Logs are in `~/.local/share/hey-boss/autoconnect.log`; the launch agent
is `~/Library/LaunchAgents/local.hey-boss-companion.plist`. There are no repeated
notification cards for failed attempts. Manual and automatic tunnels share a
local lock to prevent competing connections. The compatibility command changes only the named machine:

```sh
hey-boss companion configure devbox --vpn-domain example.net --disable
```

For comment-enabled reviews, `status ID --sync` returns as soon as a persisted
comment is available, without waiting for the reader to close. Existing comments
return immediately; the response includes the full comment list, exact selected
source lines, and the current review state. `status ID` / `--async` return immediately.
Use `wait ID` or `update --comments --sync` when you need the review to close.
Rust callers can use `Client::try_wait_for_feedback(ID)` for first-comment delivery.
These semantics also apply through the server companion and its offline cache.

## Agent overview

Run `hey-boss overview` on the Mac, or choose **Agent overview** from the new
menu-bar item. The native window lists Codex and Claude sessions/processes with
project, latest task, activity, state, and host. **Active only** is on by default,
showing working agents and agents waiting for input; turn it off to include idle
and stale sessions. Search by task/project/host or agent name. Press ⌘F to focus search and
replace the current query. Sessions always group by repository, combining normalized
Git origins across hosts and worktrees. Repository headers carry project identity;
agent, branch, state, and host appear as compact badges. Click an agent's disclosure
to expand its task, directory, worktree, session ID, PID, and discovery evidence
in place. There is no separate inspector. The header reports view rebuild and
scanner times; JSON includes the latest and p95 rebuild milliseconds. Unchanged
cards are reused and search is debounced to avoid rebuilding on every keystroke.

The CLI also provides
`hey-boss agent list` and `hey-boss agent list --json` for a local read-only snapshot.
`hey-boss overview --json` reads the running window's current state through its
existing socket, including local and received server snapshots. Its `rows` reflect
the current search. It does not open the window, change selection,
refresh discovery, or start a network connection. Connected server companions can
forward this command through the existing tunnel; disconnected controls return an
error immediately and are never queued.

Discovery runs once when the overview opens, or when you choose **Refresh agents**
while it is open. There is no periodic refresh on the Mac or server broker.
Reading `overview --json` returns the cached view without launching scanners or SSH.
Last-known snapshots are retained and marked stale when the view is rebuilt.

Additional machines are read from the shared `ssh_hosts` inventory in
`~/.hey-boss/config.yaml`. Disabled entries are omitted. Discovery still runs only
on open or manual refresh; the connection manager does not scan agents.
Install a compatible CLI on additional machines at `~/.local/bin/hey-boss-scanner`,
`~/.local/bin/hey-boss`, or a standard Homebrew location. Opening or manually
refreshing collects one snapshot per host over noninteractive SSH, with bounded
output, a five-second connection timeout, and a 25-second total timeout.
Unavailable hosts back off from one minute to fifteen minutes across subsequent
opens or manual refreshes; there is no automatic retry timer and no VPN/login command.
The menu-bar item is icon-only. The Dock and Cmd+Tab use hey-boss's purple
chat-bubble icon. Opening the overview adds hey-boss to the Dock
and Cmd+Tab; closing the overview returns it to status-bar-only operation.

Processes with no session ID or usable activity are omitted from the viewer.
Known sessions without a task remain visible. Search matches provider names,
tasks, titles, repositories, branches, directories, and hosts. The window title
shows the session count; there are no provider filter buttons or summary row.
The CLI's raw agent snapshot retains unattributed processes for diagnostics.
Codex's exact-session saved remote and branch identify deleted worktrees when live
Git inspection is unavailable; live Git always takes precedence, and expanded
discovery evidence labels saved metadata.

Codex chat titles are read by exact session ID from its read-only thread database,
preferring a user-supplied name when available. Claude's explicit transcript custom
titles are supported. Titles remain separate from the latest task and progress.
Unrelated historical threads are never added as live agents. Desktop Claude and
Codex app/MCP servers without observed sessions are excluded from the agent list.
Global configuration flags before an app-server command are recognized.

A live `codex resume ID` command can identify a requested resume target even when
its transcript is closed; the view marks that target as unverified live state.
Previously observed process/session links survive idle transcript closure, using
an OS process-start identity to reject PID reuse. A process never observed with a
transcript and without an exact resume target remains unattributed. Discovery
does not scan the large Codex log database or guess a thread from the newest file.

A process can have several loaded sessions, and a new empty session can have no
task yet. Helper processes are excluded. Codex uses legacy and modern rollout
lifecycle events; Claude uses PID-specific metadata when available, validated
against OS process start time. Task unavailable means discovery lacks evidence,
not that the agent is necessarily idle. This is a read-only overview; it does not
start, interrupt, steer, or attach to existing agent runtimes. Discovery details
and investigated open-source projects are in [docs/agent-discovery.md](docs/agent-discovery.md).

Local native UI evidence is indexed in [docs/screenshots.md](docs/screenshots.md);
private captures remain in ignored out/overview-screenshots.

Notification dismissal fades departing cards before smoothly repositioning the
survivors. Overlapping dismissals and new arrivals preserve the fading views until
they finish; Reduce Motion uses immediate removal.

For an additional LAN Mac, install the full companion with
`hey-boss companion install kamils-macbook-pro.local`, then run
`hey-boss companion auto --host kamils-macbook-pro.local --local-network`.
The LAN exception accepts only `.local` SSH destinations; the default connector
keeps its VPN gate. Host-specific locks and status files allow both connections
at once, with bounded retry backoff. Darwin installs a login broker LaunchAgent.

Repository groups start collapsed. Click anywhere on a repository header to toggle
it. Expanded repositories and inline agent details are saved locally and restored
when the viewer or app reopens. New repositories remain collapsed.

## Local phone access

The phone interface runs on your Mac and is localhost-only by default. Allow your home LAN with `hey-boss issue web --allow-public-ip YOUR_HOME_PUBLIC_IP`; the public-IP check runs in the background without Location permission. See [local mobile access](docs/mobile.md).

Codex sessions on a managed app-server can have their saved goals paused
or re-enabled from expanded Agents rows. See [Codex controls](docs/codex-steering.md)
for endpoint configuration and the limits of existing standalone sessions.

## Secret input

Choose **Reply to agent** in the credentials dialog to send instructions instead.
**Send reply** returns your message to the waiting command on stderr and exits 1,
without saving credentials or starting its child process. Replies are visible to
the agent, so keep credentials in the **Credentials** tab.

`hey-boss notif secret --field API_KEY --env-file .env` opens masked native input and
writes directly to a private file without returning values to the caller's output.
For a login/password pair, use `--field LOGIN --field PASSWORD --login`.
Use `--field API_KEY -- python3 app.py` to set the child's environment instead;
child output is suppressed. A destination is required. Secrets are never ordinary
questions and are not stored in Hey Boss history, mobile sync, or offline queues.
The same command works over a connected, updated SSH companion.
Non-secret stderr status distinguishes `delivery=delivered`, `not_delivered`, and
`unknown`, including child failure after credentials were delivered. See
[delivery outcomes and recovery](docs/secret-delivery.md) before retrying a failure.

Long normal answers wrap and grow, then scroll. Secret fields support long pastes;
Show reveals the full wrapping editor locally. ⌘Return submits. See the
[skill's secret workflow](skills/hey-boss/SKILL.md#secrets)
for guarded file redirection, cancellation behavior, and environment use.

## Pull request purposes

`hey-boss issue view NUMBER` shows the complete issue body, labels and creation
context, the latest status, PR URLs, linked artifact titles, and the latest 20
comments with the total comment count. Recent comments read in chronological order.
Large bodies may reduce the page size; the continuation offset always reflects
the comments actually returned.

Read comments separately with `hey-boss issue comments NUMBER --limit 20
--offset 20 --sort newest`. Use `--sort oldest` to read from the beginning;
sorting uses the comment ID to keep ties deterministic. Both sorts support
`--json` and report the total count and next offset. `issue history` remains
the audit trail for edits and lifecycle events.

Read a linked document with `hey-boss artifact view ID`, export its exact saved
Markdown to stdout with `hey-boss artifact export ID`, or materialize a new
private file with `hey-boss artifact export ID --output notes.md`. Existing
files are never overwritten. Use the same `--project` and `--host` as the issue
when reading across projects or devices.

Attached PRs have a purpose: `unspecified` (the default for older links), `fix`,
`prerequisite`, or `supporting-evidence`. Attach with
`hey-boss issue pr add NUMBER URL --purpose fix`, or change an existing link with
`hey-boss issue pr classify NUMBER URL --purpose supporting-evidence`.
Classification preserves the attachment author and date. Issue details, lists,
and `issue pr list` JSON expose `purpose`. Review every PR; use this metadata to
distinguish merge requirements from supporting material. It never automatically
closes an issue or assigns it to Boss.

## Issue subtasks

Create a child from the parent's Subtasks card or add an existing issue. Each
child keeps its own Markdown, labels, assignee, PRs and lifecycle. Parent links
and completion progress appear in the list; unlinking preserves the issue.
Sibling order sets pickup priority only. Use `hey-boss issue blocked-by CHILD PREDECESSOR`
to declare dependencies. Parent completion still follows its descendants.
[Dependency notice guards](docs/dependency-notices.md) keep older running clients
from issuing obsolete sibling rework instructions.

Subtasks are scheduling dependencies: unfinished descendants put a parent in
**Blocked**. Creating, linking, or unlinking subtasks is rejected atomically if
reconciliation would release an existing claim, including an ancestor's claim.
This also applies to the claim owner. Have the owner explicitly release the claim
before adding a scheduling dependency.

```sh
hey-boss issue subtask create 12 --title 'Implement the API' --body '## Requirements'
hey-boss issue subtask add 12 15
hey-boss issue subtask list 12
hey-boss issue subtask remove 12 15
```

Nested relationships, queue sorting and offline sync are covered in
[the issue guide](docs/issues.md#subtasks).

### Remote worker restart

Select worker checkouts with `hey-boss worker -C ~/Workspace/atlas -C ~/Workspace/beacon`.
Each repository contributes its project and runs agents in its own saved checkout.
`--cwd` and the existing `--directory` are aliases for `-C`; repeat `--project`
to restrict the selected projects. With `--host`, paths belong to that machine.
See [worker scope and restart behavior](docs/issues.md#automatic-codex-workers).

Run `hey-boss worker --host HOST restart WORKER_ID` on the fleet supervisor machine, or use Restart worker under **Manage workers** on `/agents`. Workers are grouped by device and show their projects, working directory, agent slots, and running state. A selected project limits this list to workers that can pick up its tasks; controls still affect the entire worker. Stopped workers are collapsed separately. Pause pickup lets current agents finish; restarting or stopping a worker stops its current agents. Enabled workers remain running in the background after their terminal closes. For a local worker use `hey-boss worker restart WORKER_ID`. These controls require `hey-boss fleet setup`. Check `hey-boss fleet status` for the durable signal acknowledgment; queued does not mean restarted.

The supervisor and companion remain alive. The companion stops the old worker and its owned Codex sessions, then starts a replacement with the same ID and saved settings. It acknowledges only after the replacement registers. A cross-process lock prevents reconciliation from launching a duplicate; interrupted requests replay safely and failures retry with a delay capped at five minutes. A new Stop request supersedes an unfinished restart. Restart explicitly cancels active sessions; Pause drains them. If the old worker or its sessions cannot stop, the companion reports the error and does not launch a duplicate.

Worker and browser reads use WAL snapshots; migration writes run only when needed. A temporary SQLite lock during worker status refresh retries without shutting down Codex sessions. Browser discovery uses its own connection. Git identity checks avoid enumerating all worktrees for ordinary checkouts. The manual claim window starts at the first model activity, with a separate fifteen-minute wait for model startup, so a queued model does not consume the claim deadline.

Issue lists and details show each issue's worker agent launch count. Hover or focus the muted web count for its explanation; CLI `issue list` and `issue view` include it, and JSON exposes `agent_launch_count`. Each run counts once when model activity begins, including retries and resumed sessions; reservations, failed starts, and attempts that never reach model activity do not count. A run that fails after model activity begins still counts. Launch history persists through reopening, deletion/restoration, project moves, and fleet sync. This count imposes no retry limit. Existing recorded launches are backfilled during upgrade.

Retry deadlines and backoff counts follow the latest attempt across fleet machines. Moving pickup to another host cannot skip the cooldown. Explicitly reopening an issue releases its prior retry hold across the fleet; manual blocks and unfinished dependencies remain separate gates.

New GitHub watcher events also leave a discussion comment with the PR, commit, and reason for another agent pass: required check failures, finished CI, or new review/discussion feedback. Repeated observations stay quiet, including after a restart; earlier events are not backfilled.

In the issue list, the arrow beside an assigned agent opens that session's conversation in Agents, including its owning device and latest recorded attempt for the issue. The assignee badge still filters the list. Assignments without recent recorded history show an availability explanation.

Use **Move to draft** in an open or blocked issue's Readiness section, or
`hey-boss issue edit NUMBER --draft`, to refine its scope with agent pickup paused.
Drafting a blocked issue clears its manual block and keeps linked blockers and
subtasks. Marking it ready checks those dependencies again; unfinished work returns
it to Blocked. Drafting requires project drafts to be enabled and no assignment or
active worker reservation.

Quick add issues with **⌘⇧K** (Mac) or **Ctrl+Shift+K** from any web page,
including over an open editor. On Mac, **⌘⌃⌥⇧I** opens a native Spotlight-style
panel from any application without opening the browser; the menu bar also has
**Quick add issue…**. Enter a title
and press Enter to create it; Escape preserves the draft for the next opening.
The header's plus button works on touch screens.

Type `@` anywhere in the title to select a known project. Browse suggestions
with ↑/↓, then Enter, Tab, or a click selects a
project without creating the issue. Escape dismisses suggestions first; press it
again to close quick add. The native panel remembers the last successfully used
project; choose one with **@project** for the first issue. **⌘⇧B** toggles add to
bottom; issues otherwise go to the top. Closing preserves an unsent draft, and
failed submissions retain their request ID for safe retries. See
[native Quick Add](docs/native-quick-issue.md) for details.
Suggestions also match project IDs and safely quote
names with spaces or use full IDs for ambiguous names. Mentions such as
`@poe-code` resolve
without case sensitivity; use `@"Design Team"` for spaces, or a full project ID
such as `@github.com/kamilio/poe-code` when names are ambiguous. Mentions are removed
from the submitted title. Repeated mentions must identify the same project.
Unknown projects and conflicting mentions show an error; email addresses stay
unchanged, and `\@poe-code` keeps literal `@poe-code` text in the title.

Persistent project Markdown documents, revision-checked editing, comments and issue links are available through **Artifacts** in the web menu and `hey-boss artifact`. See [Project artifacts](docs/artifacts.md).

Use `hey-boss view "path/to/file.md"` for a sidebar-free quick viewer. Markdown and HTML open in the document reader; other files use macOS Quick Look. Local files automatically refresh when saved. See [reader details](docs/markdown-reader.md).

Issues and artifacts also support disk-backed files, drag-and-drop upload and remote CLI downloads through `hey-boss attachment`. See [File attachments](docs/attachments.md).

### PR status and automatic completion

The fleet supervisor shares the [hey-gh daemon](packages/hey-gh)'s metadata cache,
conditional requests and quota queue. It starts the local daemon if absent.
Each minute it selects at most 20 due PRs attached to active issues, prioritizing
never-checked links and then the oldest attempts. Known open PRs wait five minutes
between checks; closed PRs wait 30 minutes to detect reopening. Closed/deleted
issues and confirmed merges need no polling. Failures back off, and a rate limit
stops the batch until GitHub's retry deadline, persisted across supervisor restarts.
Metadata checks do not fetch CI, comments or reviews or create extra watches.
The PR list and task index show status icons, with delayed updates marked stale.

**Settings → Close GitHub-watched tasks when their fix PRs merge** is enabled by
default. It applies only to tasks assigned to the GitHub watcher, after every PR
classified as **Fix** is confirmed merged. Unspecified,
prerequisite, and supporting-evidence links never trigger completion. Closing
adds a history comment and releases dependent tasks through the normal workflow.
Disable automatic completion with `hey-boss settings set --auto-close-merged-prs false`;
status polling continues. The supervisor uses its existing `gh auth login`.

The standalone `hey-gh` CLI remains available. Source and companion upgrades
install it beside `hey-boss` and update an existing `~/.cargo/bin/hey-gh`. To
install it alone, run `cargo install --path packages/hey-gh --locked`.

### Proxy

`hey-proxy` is built and installed alongside `hey-boss`. `hey-boss proxy …`
passes every argument to that executable; existing standalone installations on
`PATH` also work during upgrades. The proxy remains a separately supervised
service with its configuration, credentials and data in `~/.hey-boss/proxy/`.\nThe editable config is `config.yaml`; `#` comments can disable individual settings.
See [proxy setup and usage SDK](packages/hey-proxy/README.md).

Build and test with `cargo build --locked -p hey-proxy` and
`cargo test --locked -p hey-proxy`. Proxy rollouts carry the workspace source and
its single lockfile, and compile only `hey-proxy` on the destination architecture.

## Published pages

Run `hey-boss pages publish ./report.html --name weekly-report` or publish a directory
containing `index.html`. Files replicate across your private fleet and open under
**Published Pages** in the top-right web menu, with a hey-boss header and sandboxed
iframe. Publishing works offline; copies update when machines reconnect.
Use `hey-boss pages download weekly-report --output ./weekly-report` to restore
files, or `hey-boss pages delete weekly-report` to remove web access.
Configure external CLIs in `~/.hey-boss/publishing.yaml`, then use
`hey-boss pages share weekly-report --provider claude`. Saved links update on
subsequent publications, with sync status and retry controls in the library.
The Claude provider uses organization sharing by default.
See [publishing](docs/publishing.md) for limits, synchronization, and deletion semantics.
