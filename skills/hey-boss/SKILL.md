---
name: hey-boss
description: Configured utilities, project issues and documents, notifications, worker coordination, and private credentials.
---

# Hey Boss

Use `hey-boss COMMAND --help` for options. Commands default to readable text;
use `--json` when available for structured results. Issue commands default to the
current checkout's project; use `--project FULL_ID` to select another.

List configured utilities with `hey-boss utils list [PREFIX]`; run one with `hey-boss utils NAME [ARGS...]`.

Change prompts only when the user explicitly requests a prompt change; task or queue instructions do not authorize changing prompts.

## Notifications and questions

Use `--page` only when specifically requested by the user. Otherwise paging is off limits.

Use `hey-boss notif ask --sync` to wait, or `hey-boss notif ask --async` then `hey-boss notif wait TASK_ID`. Cancellation is never approval; do not automatically re-ask. Remote `pending` does not confirm delivery.

Add `--issue NUMBER` to link the current project's issue; use
`--issue-project FULL_ID --issue-host HOST` for an explicit remote issue.

## Secrets

Check available secrets with `hey-boss secrets list` (metadata only). Use `hey-boss notif secret` for missing production passwords, API tokens, and other credentials, never chat/ordinary prompts. Prefer child-process injection; stdout and stderr are suppressed. Never inspect/screenshot the credential window or read, print, diff, or index secret values. Use synthetic values for automated tests.

```sh
hey-boss notif secret --field API_KEY -- your-command
hey-boss notif secret --field API_KEY --env-file .env
```

## Issues

Connected companions already have an authenticated supervisor tunnel. Run
`hey-boss fleet capabilities` to inspect supported operations and upgrade guidance;
`hey-boss fleet status` shows connectivity. No new SSH hostname or worker is needed.
Use `issue edit NUMBER --draft` for an eligible unassigned,
unreserved issue; companions route it automatically and derive a stable retry ID.
Other metadata edits use `--supervisor`.
Never claim work merely to edit metadata. See [issue coordination](references/issues.md).

```sh
hey-boss issue list --unassigned --json
hey-boss issue create --title 'Fix reconnect' --body 'Describe the problem' --request-id reconnect-1
hey-boss issue claim 1
hey-boss issue comment 1 --body 'Sleep drops the connection before the retry timer starts.'
hey-boss issue close 1 --comment 'Fixed and verified'
```

## More workflows

Read only the reference needed for the task:

- [Issue coordination](references/issues.md): drafts, human handoffs, priority,
  blockers, subtasks, PR links, and guarded remote metadata edits.
- [Documents and attachments](references/documents.md): persistent Markdown
  artifacts, discussions, and file uploads.
- [Workers and agents](references/workers.md): saved workers, explicit start versus
  observation, fleet setup, and agent controls.

Use `hey-boss lookup 'URL'` to read a resource from a copied Hey Boss web link.
