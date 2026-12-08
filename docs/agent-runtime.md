# Owned agent runtime

`hey_boss::agent_runtime` is the provider-neutral control API. `AgentSession`
starts and owns one process group. `Provider::{Codex, Claude, Pi}` selects the
protocol, independently of issue queues, worker settings, task labels and fleet
routing. Issue workers select the provider in their saved settings, with Codex
as the backward-compatible default. Claude and Pi use this runtime for issue
claims, steering, goals, approvals/input, cancellation, and exact-session retry.

| Operation | Codex | Claude Code | Pi |
| --- | --- | --- | --- |
| Start/resume | app-server thread/start or thread/resume | stream-json with exact --resume ID | RPC with exact --session file |
| Activity | item events | SDK messages and partial stream events | message/tool RPC events |
| Completion | turn/completed | parent result, accounting for tracked delegated tasks | agent_settled for model runs; command acknowledgment for extension-only work |
| Steering | expected-turn direct input | queued next user turn | before next model call |
| Interrupt | turn/interrupt plus confirmed termination of thread shell sessions | SDK interrupt; stop when queued input exists | clear_queue then abort; stop for pending dialogs |
| Tool approvals | command/file/network and turn-scoped permissions | can_use_tool; original input, no permanent grant | no native permission broker |
| Human input | requests exposed as Input; worker Inbox handles supported choices | AskUserQuestion answers and cancellation | extension select/confirm/input/editor, including cancellation |
| Native goal | get/set saved native goal | none | none |
| Native output schema | per-turn or launch default | --json-schema at launch | none; use prompt format |

Capabilities describe actual provider behavior. Claude steering is buffered in
the owned client and sent only after the current result. Sending stdin messages
during a Claude tool loop can fold them into that loop without a second result;
the client queue guarantees the reported next-turn delivery and distinct local
turn guards. Pi internal tool-loop turns are not client turns. The caller receives
the delivery mode. Native goals are explicitly Codex-only; callers can implement
continuation independently of native provider support.

Claude completion events carry `next_turn` when a queued successor exists.
Consumers must use that event guard rather than current live state: inspection
may already have buffered several completions before the UI delivers them.
Consecutive queued text deltas merge into fragments up to 32 KiB, preserving
UTF-8 and tool/message boundaries. Do not assume one event per native packet.

Claude AskUserQuestion is an Input event, never a boolean tool approval.
`respond_input` accepts a JSON object mapping each exact question to its explicit
answer, or `None` to decline. Worker Inbox collects these answers; multi-select
questions retain their advertised choices in the description and accept a written
answer. Missing, extra, duplicate, secret, and repeated answers are rejected.

Worker history stores bounded public message/tool records beside the issue store
in `issues.db.agent-sessions/`; raw controls and private reasoning are excluded.
Conversation labels and takeover commands preserve the provider. Pi takeover
and retry use its exact saved JSONL path. Changing the worker provider starts a
new conversation for its next issue instead of resuming another provider's ID.
Goals use the existing saved continuation instructions with Claude/Pi; completion
still requires the worker's verified issue/PR delivery checks. Pi has no native
permission broker, and Claude steering is accepted for its next user turn.

Persist the entire `SessionRef`: provider, ID, and Pi's exact session file. Pi
resume verifies the file header and ID before spawning. All adapters reject a
provider mismatch or a server that resumes a different ID. None falls back to
the latest conversation or silently starts a fresh session. Claude's session
reference arrives in its first SDK session message. Pi's session file may not
exist until its first completed message; later Session events update the reference.

`inspect` drains observed events and refreshes Pi state. `state` returns the last
observation even after disconnect. Controls require the active turn guard;
Codex additionally enforces that guard at the server. This API only controls its
owned children, never arbitrary discovered terminal sessions. The existing
configured-socket Codex control API keeps its original ownership protections.
Pi's observed idle state rejects steering even when its settled event is delayed;
interrupting that already-idle turn does not relabel its normal completion.

Approvals and input requests remain pending until an explicit response. Boolean
approval accepts only supported request-scoped decisions, and Codex permissions
are limited to the current turn. Unknown requests, cancelled request IDs, invalid
extension choices and repeat responses cannot grant access. Raw provider events
remain available through `Other`; integrations must not interpret them as approval
or task completion. Child environments remove inherited agent/session identity.
No permission bypass flags are added.
Duplicate callback IDs, invalid Codex callback identities, and missing approval
ownership disable controls. Invalid caller choices and explicit RPC rejections
remain recoverable because they do not imply ambiguous delivery.

Pi extensions can request input during prompt preflight, before the prompt RPC
acknowledgment. `prompt` returns the owned guard in that case with
`State.awaiting_prompt_ack = true`; drain and explicitly answer/cancel the Input
events. This is pending preflight, not accepted model execution. The eventual
acknowledgment is still correlated and validated; rejection completes the turn
as Failed. Steering is rejected until acknowledgment arrives. Unanswered input
does not expire the acknowledgment wait; after an answer, the normal deadline
applies again. Interrupting a pending Pi dialog stops the owned process group,
because an extension dialog may have no abort signal. Resume the saved exact
session explicitly when its file exists.

Executable lookup preserves Codex's existing search paths and adds equivalent
Claude/Pi lookup. `HEY_BOSS_CODEX`, `HEY_BOSS_CLAUDE` and `HEY_BOSS_PI` require
absolute executable paths. Launch accepts an explicit binary and environment for
embedding and isolated tests. PATH lookup resolves relative entries before the
child changes directory, preserving executable symlinks and their bin-directory
context. Successful PATH lookup skips fallback directory scans.
Transport uses LF-delimited JSONL, bounded records
and queues, nonblocking writes with a deadline, and correlated acknowledgments.
Disconnect, malformed records and uncertain acknowledgments never imply success.
The 8 MiB record limit includes its newline in both directions. Oversized requests
rejected before any write can be corrected; failed writes disable replay. Buffered
confirmed completion remains observable on disconnect, while new controls fail.
After an uncertain action, review the last state and saved session before stopping
and resuming; do not automatically replay the action. Stop/drop terminate and reap
the owned process group, including tools surviving their parent. Stop releases
input/output pipes and backpressured readers even if the caller retains the object.

## Verification

All Hey Boss Codex launches use the hardcoded Auto permission policy in
`src/codex_permissions.rs`: `approval_policy = "on-request"`,
`approvals_reviewer = "auto_review"`, and `sandbox_mode = "workspace-write"`.
Workers and the shared runtime use process overrides;
new and resumed app-server threads also explicitly override their saved policy.
Takeover commands include `--approve-for-me`. This does not edit global Codex
configuration or add a project setting. Managed Codex restrictions still apply;
launch failures do not fall back to unrestricted permissions. Other providers and
the explicit Inbox handling of remaining approval/input requests are unchanged.

See the [official Auto-review documentation](https://learn.chatgpt.com/docs/sandboxing/auto-review).

`cargo test --locked --test agent_runtime --test issues_worker` checks the three
protocols, resume identity, guarded/queued steering, explicit approval decline,
Pi settled retries and extension cancellation, malformed streams, and existing
Codex worker lifecycle behavior. The fixture never calls a model.

`cargo test --test worker_providers` covers provider selection, claims, steering,
conversation history, stopping, and missing task reports.
Its opt-in `real_provider_workers_complete_their_claimed_issue` test runs Claude
and Pi against isolated Git checkouts and verifies their proof files, commits,
and issue closure. It passed with Claude 2.1.286 and Pi 0.87.1. The real resume
and live-control suites also passed again with those versions and Codex 0.159.3.

`tools/provider_workers_browser_checks.js` exercises saving/reopening provider
settings through the real configuration API, conversation labels, tool details,
and exact-run steering with synthetic conversations. Visual inspection covered
320, 390, 768 and 1440 pixel widths in light and dark themes.

The opt-in real CLI test makes two small text-only model requests per provider:

```sh
cargo test --locked --test agent_runtime real_agents_complete_and_resume_the_exact_conversation -- --ignored --nocapture
```

It verifies successful completion, exact session reuse and preserved conversation
content. It passed locally with Codex 0.155.1, Claude Code 2.1.278 and Pi 0.84.4;
use the installed CLI versions reported by the test environment when reproducing.

The opt-in live control suite uses the real authenticated Codex, Claude and Pi CLIs,
timed foreground shell tools and scratch-only files. The Pi dialog test runs
offline in a private home using the installed CLI’s own `rpc-demo` and
`timed-confirm` extensions. Each answer is checked against Pi’s notification.

```sh
cargo test --locked --test agent_live_controls -- --ignored --nocapture --test-threads=1
```

It passed with Codex 0.155.1, Claude Code 2.1.278 and Pi 0.84.4. All providers were checked for
steering, stale guards, active-tool interruption, recovery, lack of delayed tool
effects beyond the original tool deadline, and cancellation of queued steering.
Claude additionally passed explicit Write approval denial/allowance and rejection
of unknown/repeated decision IDs. Pi passed select/confirm/input/editor responses,
invalid and repeated input rejection, dialog cancellation, acknowledgment after
preflight input, and owned-process interruption of a pending dialog. Pi still has
no native tool permission broker.

Codex native turn interruption alone left a foreground unified-exec shell alive
in the live deadline check. The adapter now lists and terminates the owned
thread's terminal handles and requires confirmation before returning success.
It does not guess operating-system PIDs. Codex stop/drop have separate live checks.

Additional manual checks use sustained idle connections:

```sh
cargo test --locked --test agent_soak -- --ignored --nocapture
cargo test --locked --lib retained_stopped_sessions_keep_resource_usage_bounded -- --ignored --nocapture
```

The one-hour connection soak makes only six model requests and checks session identity,
idle activity, transport inspection, memory samples, and replies after the hour.
The 1,000-session transport soak retains stopped objects and checks reader cleanup
and descriptor counts; it passed locally with descriptors unchanged at four.

## Model selection

Explicit logical models use `Launch.model: Option<ModelSelection>`. Persist the
whole `SessionRef`, including its model. Omitting the launch model inherits a
saved pin; a different model, route or harness is refused. Legacy unpinned
references retain their behavior and cannot acquire a model pin during resume.
Codex sends the ID on thread start/resume and every turn; Claude uses `--model`
and checks its initialization event before accepting results; Pi uses exact
`set_model {provider, modelId}`, verifies its response and subsequent state, and
checks the saved file before resuming. Missing acknowledgments and substituted
models fail explicitly. Claude choices resolve moving aliases to concrete IDs. Older Claude catalogs
without resolved IDs report an explicit capability error and retain configured
custom IDs; they do not advertise moving aliases as pinnable models.

`AgentSession::discover_models` returns serializable choices for editors, merging
caller-configured custom IDs with the harness catalog. `configured` and
`advertised` are separate; catalog inclusion does not prove account entitlement.
Failures return an explicit `error` alongside retained configured choices.
Discovery starts no model turn and runs outside database transactions. The CLI
exposes the same contract with `hey-boss agent models --provider codex`; use
`--configured-model ID` to retain custom IDs, plus `--route NAME` for Pi.
Choices include `efforts` only when the harness advertises levels supported by
the runtime. Native sessions persist explicit Codex/Claude effort across resume;
Claude uses its native effort environment setting. Omitted effort inherits the
owning harness's default. Catalogs without this field remain valid.

A Pi route names its existing configured provider entry point, not an account or
proxy backend. Codex and Claude inherit their configured entry points and launch
environment. This API does not edit global profiles, credentials or model routes;
backend selection and fallback remain the proxy's responsibility. Unavailable
models fail through the harness protocol or failed turn, never a replacement
session. Callers must treat only completed turns as successful execution.

Protocol verification: [Codex app-server](https://learn.chatgpt.com/docs/app-server)
(`model/list`, thread and turn model overrides), Claude Code 2.1.294 (`--model`,
initialize `models[].resolvedModel`, system-init `model`), and Pi 0.87.1's bundled
RPC reference (`get_available_models`, `set_model`, `get_state`). Pi's RPC model
change persists in its transcript without changing global model defaults.

## Agent task API

`hey_boss::agent_tasks` and `hey-boss agent` expose one assignment per detached
session. No worker, issue, or desktop application is required. Commands return
JSON; `events --follow` returns one JSON page per line.

```sh
hey-boss agent start --request-id auth-review-1 --harness codex \
  --target local --cwd /absolute/checkout --task 'Review the authentication changes.'
hey-boss agent status NODE/task-HASH
hey-boss agent wait NODE/task-HASH --timeout 30
hey-boss agent events NODE/task-HASH --after 0 --follow
hey-boss agent cancel NODE/task-HASH
```

Use `--task -` to read the assignment from stdin. `target` is an existing fleet
host alias or node ID; it defaults to this machine. The working directory must
exist on that host. Keep the complete returned `task` string: it contains the
stable owning node ID and task ID, so changing a host alias cannot redirect it.
Both the calling CLI and the target must run a version supporting task actions.
Older targets reject the action without launching anything.

`request_id` is required and scoped to the target host. Repeat it with identical
input to recover a lost reply; different input is rejected. Start commits both
the launch and first prompt before returning. A receipt acknowledges acceptance,
not execution or success. Caller exit and wait timeout do not cancel the task.
An owner crash is `uncertain`, never automatic prompt replay. Explicit cancel
verifies termination of the recorded provider process group. Completed results
remain readable after their owner exits, and another assignment requires a new key.

Model precedence is explicit `--model`, the resolved model of a Hey Boss task
parent using the same harness, then the target harness's configured default.
Managed task processes receive `HEY_BOSS_TASK` for this inheritance; ordinary
sessions do not inherit that identity. External callers such as T3 do not supply
a known parent model automatically; pass `--model` to use theirs. Pi requires
`--route` with an explicit model. `requested_model` records the selection and
`model` reports the resolved selection once confirmed. Existing harness permission
policies apply, including Hey Boss's Codex Auto policy.

Status is `starting`, `running`, `waiting`, `cancelling`, `completed`, `failed`,
`cancelled`, or `uncertain`. `result` contains the native `TurnCompleted` payload,
including output and usage. Only `completed` means successful execution.
`pending_requests` contains the current input/approval events. `agent respond`
and `agent decide` use the existing request-scoped controls; see their help for
arguments. Responses preserve the harness's native answer format. Reads never
approve requests or acknowledge notifications.

Event pages contain `events`, `cursor`, `has_more`, and a task snapshot from the
same database transaction. Drain `has_more` before concluding a stream ended.
Resume with the last cursor to replay missed events without duplicate positions.
Each read is bounded to 200 events and approximately 1 MiB (one larger event can
occupy a page). `events --wait SECONDS` waits up to 30 seconds for changes.
`wait --timeout SECONDS` returns `wait_reason` of `settled`, `input_required`,
`uncertain`, or `timeout`. Network errors remain errors, not task outcomes.
Waits poll at most four times per second and leave the fleet control queue free
between reads. Individual transport calls retain their own deadlines.

Rust callers use `start(&Start)`, `get(task)`, `events(task, after, limit, wait)`,
`wait(task, timeout)`, `follow(task, after, callback)`, and `cancel(task)`.
`Start.model` is the existing `Option<ModelSelection>` (`id` and Pi's `route`).
Returning false from the follow callback unsubscribes without stopping execution.
The local CLI owns child processes; Rust embeddings need `hey-boss` on PATH.

This interface provides execution and observation. It does not register these
tasks as T3-native delegates, wake a finished T3 turn, copy parent history, or
manage a cross-host parent/child cancellation tree. Those require the parent
orchestrator's delivery integration; T3 agents can use the CLI's wait and event
commands now. Each returned task handle remains independently cancellable.

`cargo test --locked -p hey-boss --test agent_tasks --test agent_sessions` verifies
the task lifecycle and existing interactive sessions with synthetic harnesses.
`cargo test --locked -p hey-boss --test agent_sessions_fleet remote_tasks` covers
remote submission and owner-local recovery through the real fleet transport.
