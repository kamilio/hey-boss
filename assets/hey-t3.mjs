#!/usr/bin/env node
import { execFile, execFileSync, spawn } from 'node:child_process';
import { createHash, randomUUID } from 'node:crypto';
import { createReadStream, createWriteStream, existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, realpathSync, renameSync, rmSync } from 'node:fs';
import { pipeline } from 'node:stream/promises';
import { parseArgs, promisify } from 'node:util';
import { homedir } from 'node:os';
import { join } from 'node:path';
import { createInterface } from 'node:readline';
import { fileURLToPath } from 'node:url';

const uuid = /^[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}$/i;
const usage = `hey-t3 projects [--env ID]
hey-t3 project PROJECT [--env ID]
hey-t3 list [ENVIRONMENT_ID] [--all] [--project PROJECT]
hey-t3 search QUERY [--project PROJECT] [--env ID]
hey-t3 start PROJECT [MESSAGE] [--title TITLE] [--worktree BASE] [--branch NAME]
             [--model MODEL] [--provider INSTANCE] [--effort LEVEL] [--env ID]
hey-t3 schedule THREAD_LINK SCHEDULE_JSON MESSAGE
hey-t3 promote THREAD_LINK QUEUED_RUN_ID
hey-t3 stop THREAD_LINK
hey-t3 show|pull|catch-up|pin|unpin|settle THREAD_LINK
hey-t3 snooze THREAD_LINK                 # Snooze for one hour
hey-t3 rename THREAD_LINK TITLE
hey-t3 send|queue THREAD_LINK MESSAGE (use - to read stdin)
hey-t3 answer THREAD_LINK REQUEST_ID ANSWERS_JSON (use - to read stdin)

PROJECT is an ID, workspace root, or exact title. Omit MESSAGE to start idle.
Start uses the project or environment model, otherwise codex/gpt-6.1-sol;
reasoning defaults to medium when available. Use - for message stdin.
Schedule examples: {"type":"once","runAt":"2027-01-01T09:00:00Z"},
{"type":"interval","everyMs":3600000}, {"type":"fixed_time","timeOfDay":"09:30"}.
Reads and changes print JSON. Use the link field from hey-t3 list.
Projects, lists, and search include machines already connected in Hey Boss.
Project commands use the first match: this Mac, then connected machines.
Use a project ID or --env to choose a specific match.`;
const home = join(homedir(), '.t3');
const idFile = join(home, 'userdata/environment-id');
const localID = () => readFileSync(idFile, 'utf8').trim().toLowerCase();

export async function serverCLI(home, version) {
  if (!/^[0-9][a-zA-Z0-9.+-]*$/.test(version ?? '')) throw Error('Invalid T3 server version.');
  const cached = join(home, 'caches/hey-t3', version);
  for (const cli of [join(cached, 't3'), join(home, 'runtime/versions', version, 't3'), join(home, 'bin/t3')]) {
    if (!existsSync(cli)) continue;
    try {
      const { stdout } = await promisify(execFile)(cli, ['--version'], { encoding: 'utf8', timeout: 12000 });
      if (stdout.trim() === `t3 v${version}`) return cli;
    } catch { /* An updated desktop launcher may no longer match the live server. */ }
  }
  const name = `t3-${version}-${process.platform}-${process.arch}`;
  const release = `https://github.com/pingdotgg/t3code/releases/download/v${version}/`;
  const download = async (file) => {
    const response = await fetch(release + file, { signal: AbortSignal.timeout(60000) });
    if (!response.ok) throw Error(`Could not download T3 ${version}: HTTP ${response.status}.`);
    return response;
  };
  mkdirSync(join(home, 'caches/hey-t3'), { recursive: true });
  const stage = mkdtempSync(join(home, 'caches/hey-t3/.download-'));
  try {
    const sums = await (await download('SHA256SUMS')).text();
    const expected = sums.split('\n').find(line => line.trim().split(/\s+/)[1] === `${name}.tar.gz`)?.split(/\s+/)[0];
    if (!/^[a-f0-9]{64}$/.test(expected ?? '')) throw Error(`No official T3 CLI for ${process.platform}/${process.arch}.`);
    const archive = join(stage, 'runtime.tar.gz');
    await pipeline((await download(`${name}.tar.gz`)).body, createWriteStream(archive));
    const hash = createHash('sha256');
    for await (const chunk of createReadStream(archive)) hash.update(chunk);
    if (hash.digest('hex') !== expected) throw Error('T3 CLI download checksum mismatch.');
    await promisify(execFile)('tar', ['-xzf', archive, '-C', stage], { timeout: 30000 });
    // A concurrent invocation may have finished the same download first.
    try { renameSync(join(stage, name), cached); }
    catch (error) { if (!['EEXIST', 'ENOTEMPTY'].includes(error.code) || !existsSync(join(cached, 't3'))) throw error; }
    return join(cached, 't3');
  } finally {
    rmSync(stage, { recursive: true, force: true });
  }
}

export function target(link) {
  const parts = link.replace(/^t3code:\/\/(?:threads\/|app\/#\/)/, '').split('/');
  if (
    parts.length !== 2 ||
    parts.join('/') === link ||
    !uuid.test(parts[0]) ||
    !/^[A-Za-z0-9_:-]+$/.test(parts[1])
  )
    throw Error('Expected a T3 thread link with an environment ID and thread ID.');
  return { environment: parts[0].toLowerCase(), id: parts[1] };
}

export function recapPage(items, replies) {
  for (let i = items.length - 1; i >= 0; i--) {
    const item = items[i].item;
    if (item?.type === 'user_message' && (item.createdBy ?? 'user') === 'user') {
      return { lastMessage: item.text ?? '', replies: replies.reverse().join('\n\n') };
    }
    if (item?.type === 'assistant_message' && item.text?.trim()) replies.push(item.text);
  }
  return null;
}

// Only completed replies and pending questions can wake the voice companion.
export function voiceSnapshot(projection) {
  const run = projection.runs.findLast(r => r.status !== 'queued');
  const pending = projection.runtimeRequests.filter(r => r.status === 'pending');
  const items = projection.visibleTurnItems.map(row => row.item);
  const complete = run && ['completed', 'failed', 'cancelled', 'interrupted'].includes(run.status);
  return {
    title: projection.thread.title,
    status: run?.status ?? 'idle',
    recentReplies: items.filter(item => item.type === 'assistant_message' && !item.streaming).slice(-3).map(item => item.text).join('\n\n'),
    run: complete ? { id: run.id, status: run.status } : null,
    requests: pending.map(r => ({ id: r.id, kind: r.kind,
      item: items.find(item => item.requestId === r.id || (r.nodeId && item.nodeId === r.nodeId)) })),
    lastMessage: items.findLast(item => item.type === 'user_message' && (item.createdBy ?? 'user') === 'user')?.text ?? '',
    replies: complete ? items.filter(item => item.runId === run.id && item.type === 'assistant_message' && !item.streaming).map(item => item.text).join('\n\n') : '',
  };
}

export function answerCommand(projection, requestId, answers) {
  const request = projection.runtimeRequests.find(r => r.id === requestId && r.status === 'pending');
  if (request?.kind !== 'user_input') throw Error('This is not a pending user question. Approvals must be answered in T3.');
  const item = projection.visibleTurnItems.find(({item}) => item.type === 'user_input_request' && item.requestId === requestId)?.item;
  if (!item) throw Error('Read the current question before answering.');
  if (!answers || typeof answers !== 'object' || Array.isArray(answers) || !Object.keys(answers).length ||
      Object.entries(answers).some(([id, value]) => !item.questions.some(q => q.id === id) ||
        !(typeof value === 'string' || (Array.isArray(value) && value.every(v => typeof v === 'string')))))
    throw Error('Expected answers keyed by the current question IDs.');
  return {type:'runtime-request.respond',commandId:randomUUID(),threadId:projection.thread.id,requestId,answers};
}

async function voiceChange(base, headers, id, afterSequence) {
  const ws = new WebSocket(new URL('/ws?orchestrationProtocol=2', base), { headers });
  let sequence = afterSequence;
  let timer;
  try {
    return await new Promise((resolve, reject) => {
      timer = setTimeout(() => resolve({ sequence, changed: false }), 25000);
      ws.onerror = ws.onclose = () => reject(Error('T3 voice connection closed.'));
      ws.onopen = () => ws.send(JSON.stringify({ _tag: 'Request', id: 'voice', tag: 'orchestration.subscribeThread',
        payload: { threadId: id, afterSequence, acceptBoundedSnapshot: true, acceptDeferredWork: true }, headers: [] }));
      ws.onmessage = async ({ data }) => {
        try {
          const message = JSON.parse(typeof data === 'string' ? data : await data.text());
          if (message._tag === 'Ping') ws.send('{"_tag":"Pong"}');
          if (message.requestId !== 'voice') return;
          if (message._tag === 'Chunk') {
            for (const value of message.values) {
              sequence = value.sequence ?? value.snapshotSequence ?? sequence;
              const event = value.event;
              if (value.kind === 'snapshot' || event?.type === 'runtime-request.updated' ||
                  (event?.type === 'run.updated' && ['completed', 'failed', 'cancelled', 'interrupted'].includes(event.payload.status)) ||
                  (event?.type === 'turn-item.updated' && event.payload.type === 'assistant_message' && !event.payload.streaming)) {
                resolve({ sequence, changed: true }); return;
              }
            }
            ws.send(JSON.stringify({ _tag: 'Ack', requestId: 'voice' }));
          } else if (message.exit?._tag === 'Failure') reject(Error('T3 could not subscribe to this thread.'));
        } catch (e) { reject(e); }
      };
    });
  } finally { clearTimeout(timer); ws.onclose = null; ws.close(); }
}

export function desiredCommand(op, t, text) {
  const c = { commandId: randomUUID(), threadId: t.id };
  switch (op) {
    case 'send':
    case 'queue':
      return {
        ...c,
        type: 'message.dispatch',
        messageId: randomUUID(),
        text,
        attachments: [],
        createdBy: 'user',
        creationSource: 'web',
        ...(op === 'send' ? { deliveryIntent: 'steer' } : {}),
        dispatchMode: { type: op === 'send' ? 'start_immediately' : 'queue_after_active' },
      };
    case 'pin':
      return t.pinnedAt ? null : { ...c, type: 'thread.pin' };
    case 'unpin':
      return t.pinnedAt ? { ...c, type: 'thread.unpin' } : null;
    case 'settle':
      return !t.pinnedAt && t.settledOverride === 'settled' ? null : { ...c, type: 'thread.settle' };
    case 'snooze':
      return Date.parse(t.snoozedUntil) === Date.parse(text) ? null : { ...c, type: 'thread.snooze', snoozedUntil: text };
    case 'rename':
      return t.title === text ? null : { ...c, type: 'thread.metadata.update', title: text };
    default:
      throw Error('Invalid thread action.');
  }
}

export function selectModel({ providers, settings }, project, { model, provider, effort }) {
  const fallback = project.defaultModelSelection ??
    settings.defaultModelSelection ?? { instanceId: 'codex', model: 'gpt-6.1-sol' };
  const slug = model ?? fallback.model;
  const matches = providers.filter((p) => p.enabled && p.models.some((m) => m.slug === slug));
  const selected =
    matches.find((p) => p.instanceId === (provider ?? fallback.instanceId)) ??
    (!provider && model && matches.length === 1 ? matches[0] : null);
  if (!selected)
    throw Error(
      matches.length && !provider && model
        ? `Model ${slug} is ambiguous; use --provider with one of: ${matches.map((p) => p.instanceId).join(', ')}.`
        : `Model ${slug} is unavailable on the requested provider.`,
    );
  const options =
    selected.instanceId === fallback.instanceId && slug === fallback.model
      ? [...(fallback.options ?? [])]
      : [];
  const descriptor = selected.models
    .find((m) => m.slug === slug)
    .capabilities?.optionDescriptors?.find((o) => o.id === 'reasoningEffort');
  const existing = options.findIndex((o) => o.id === 'reasoningEffort');
  const value =
    effort ?? (existing < 0 && descriptor?.options?.some((o) => o.id === 'medium') ? 'medium' : null);
  if (value) {
    if (!descriptor?.options?.some((o) => o.id === value))
      throw Error(`Unsupported effort for ${slug}: ${value}.`);
    options.splice(existing < 0 ? options.length : existing, existing < 0 ? 0 : 1, {
      id: 'reasoningEffort',
      value,
    });
  }
  return { instanceId: selected.instanceId, model: slug, ...(options.length ? { options } : {}) };
}

export function delegateResult(projection, messageId) {
  const run = projection.runs.find(r => r.userMessageId === messageId);
  if (!run || (!run.completedAt && !['completed','failed','cancelled','interrupted','canceled'].includes(run.status))) return null;
  if (run.status !== 'completed') throw Error('T3 run ' + run.status + '.');
  const reply = projection.visibleTurnItems.findLast(({item}) =>
    item.runId === run.id && item.type === 'assistant_message' && !item.streaming && item.text?.trim());
  if (!reply) throw Error('T3 completed without a saved response.');
  return reply.item.text;
}

const sessions = new Map();
async function onHost({ op, environment, id, text, guarded, options = {}, arg }, lines) {
  const actual = localID();
  if (actual !== environment) throw Error('The connected machine no longer serves this T3 environment.');
  const { origin, serverVersion, startedAt } = JSON.parse(
    readFileSync(join(home, 'userdata/server-runtime.json'), 'utf8'),
  );
  const base = new URL(origin);
  if (base.protocol !== 'http:' || !['127.0.0.1', '[::1]', 'localhost'].includes(base.hostname))
    throw Error('Expected a local T3 server.');
  const get = async (path, headers = {}) => {
    const r = await fetch(new URL(path, base), {
      headers,
      redirect: 'error',
      signal: AbortSignal.timeout(30000),
    });
    if (!r.ok) {
      const detail = await r.json().catch(() => ({}));
      if (detail.reason === 'thread_transcript_too_large')
        throw Error('This transcript exceeds T3’s 50 MiB export limit. Use show for the conversation text.');
      throw Error(`T3 returned HTTP ${r.status}.`);
    }
    return r.json();
  };
  if ((await get('/.well-known/t3/environment')).environmentId !== environment)
    throw Error('The running T3 server does not match the thread link.');
  const write = [
    'pin',
    'unpin',
    'settle',
    'snooze',
    'rename',
    'send',
    'queue',
    'answer',
    'start',
    'schedule',
    'promote',
    'stop', 'delegate-stop',
  ].includes(op);
  const args = ['auth', 'session', 'issue', '--scope', 'orchestration:read'];
  if (write) args.push('--scope', 'orchestration:operate');
  const scope = environment + ':' + startedAt + ':' + write;
  let session = sessions.get(scope);
  if (!session || Date.now() >= session.renewAt) {
    const cli = await serverCLI(home, serverVersion);
    const token = execFileSync(cli, [...args, '--base-dir', home, '--ttl', '1m', '--label', 'hey-t3', '--token-only'], {
      encoding: 'utf8', timeout: 12000, stdio: ['ignore', 'pipe', 'ignore'],
    }).trim();
    sessions.set(scope, session = {token, renewAt: Date.now() + 45000});
  }
  const {token} = session;
  const headers = { authorization: 'Bearer ' + token, 'x-t3-orchestration-protocol': '2' };
  const rpc = async (tag, payload, guarded = false) => {
    const ws = new WebSocket(new URL('/ws?orchestrationProtocol=2', base), { headers });
    try {
      return await new Promise((resolve, reject) => {
        const fail = () => reject(Error('T3 did not confirm the command.'));
        ws.onerror = ws.onclose = fail;
        ws.onopen = async () => {
          try {
            if (guarded) {
              console.log('READY');
              if ((await lines.next()).value !== 'GO') throw Error('Thread action cancelled.');
            }
            ws.send(
              JSON.stringify({
                _tag: 'Request',
                id: '1',
                tag,
                payload,
                headers: [],
              }),
            );
          } catch (e) {
            reject(e);
          }
        };
        ws.onmessage = async ({ data }) => {
          try {
            const m = JSON.parse(typeof data === 'string' ? data : await data.text());
            if (m._tag === 'Ping') ws.send('{"_tag":"Pong"}');
            if (m.requestId === '1')
              m.exit?._tag === 'Success'
                ? resolve(m.exit.value)
                : reject(Error(m.exit?.cause?.[0]?.error?.message ?? `T3 rejected ${tag}.`));
          } catch (e) {
            reject(e);
          }
        };
        AbortSignal.timeout(10000).addEventListener('abort', fail, { once: true });
      });
    } finally {
      ws.close();
    }
  };
  const link = (id) => `t3code://threads/${environment}/${id}`;
  if (['list', 'project', 'projects', 'start', 'search'].includes(op)) {
    const shell = await get(
      '/api/orchestration/shell' +
        (options.all || op === 'search' ? '' : '?omitIdleSubagents=1&omitOlderSettled=1'),
      headers,
    );
    if (op === 'projects') return shell.projects;
    const key = ['start', 'project'].includes(op) ? arg : options.project;
    const projects = shell.projects.filter((p) => [p.id, p.title, p.workspaceRoot].includes(key));
    if (key !== undefined && !projects.length)
      throw Error('Project missing; use an ID from hey-t3 projects.');
    const project = projects[0];
    if (op === 'project') return project;
    const threads = [...shell.threads, ...(shell.archivedThreads ?? [])];
    if (op === 'list')
      return (options.all ? threads : shell.threads)
        .filter(
          (t) =>
            (options.all || t.lineage?.relationshipToParent !== 'subagent') &&
            (!project || t.projectId === project.id),
        )
        .map((t) => ({ ...t, link: link(t.id) }));
    if (op === 'search') {
      const result = await rpc('orchestration.searchThreads', {
        query: arg,
        ...(project ? { projectIds: [project.id] } : {}),
      });
      const query = arg.toLowerCase();
      const matches = new Map();
      for (const t of threads) {
        if (project && project.id !== t.projectId) continue;
        const fields = [
          t.title,
          t.branch,
          ...(t.pullRequests ?? []).flatMap((pr) => [pr.url, '#' + pr.number]),
        ];
        const snippet = fields.find((value) => value?.toLowerCase().includes(query));
        if (snippet) matches.set(t.id, { threadId: t.id, projectId: t.projectId, snippet, link: link(t.id) });
      }
      for (const m of result.matches) {
        if (!matches.has(m.threadId)) matches.set(m.threadId, { ...m, link: link(m.threadId) });
      }
      return [...matches.values()];
    }
    const config = await rpc('server.getConfig', {});
    const modelSelection = selectModel(config, project, options);
    const result = await rpc('orchestration.launchThread', {
      commandId: randomUUID(),
      threadId: randomUUID(),
      projectId: project.id,
      title: options.title ?? (text?.trim().split('\n')[0] || 'New thread'),
      modelSelection,
      runtimeMode: config.settings.defaultRuntimeMode,
      interactionMode: 'default',
      workspaceStrategy: options.worktree
        ? {
            type: 'worktree',
            baseRef: options.worktree,
            ...(options.branch ? { branch: options.branch } : {}),
          }
        : { type: 'root' },
      ...(text === undefined ? {} : { initialMessage: { text, attachments: [] } }),
    });
    return { link: link(result.threadId), modelSelection: result.projection.thread.modelSelection };
  }
  const path = '/api/orchestration/threads/' + id;
  const bounded = async (compact) => {
    const page = await get(path + '/bounded?deferWork=1' + (compact ? '&compactTurnItems=1' : ''), headers);
    if (page.projection?.thread?.id !== id) throw Error('T3 returned a different thread.');
    return page;
  };
  if (op === 'voice-next') {
    if (options.sequence !== undefined) {
      const change = await voiceChange(base, headers, id, options.sequence);
      if (!change.changed) return change;
    }
    const page = await bounded(false);
    return { sequence: page.snapshotSequence, snapshot: voiceSnapshot(page.projection) };
  }
  if (op === 'delegate-next' || op === 'delegate-result' || op === 'delegate-stop') {
    if (op === 'delegate-next' && options.sequence !== undefined) {
      const change = await voiceChange(base, headers, id, options.sequence);
      if (!change.changed) return change;
    }
    const page = await bounded(false), {projection} = page;
    const run = projection.runs.find(r => r.userMessageId === arg);
    if (op === 'delegate-stop') {
      if (projection.runs.length && projection.runs.at(-1)?.id !== run?.id) return;
      if (run && !['completed','failed','interrupted','cancelled'].includes(run.status))
        await rpc('orchestration.dispatchCommand', {type:'run.interrupt', commandId:randomUUID(), threadId:id, runId:run.id, holdQueue:true});
      const fresh = (await bounded(false)).projection;
      if (!fresh.runs.length || fresh.runs.at(-1)?.id === run?.id) {
        const command = desiredCommand('settle', fresh.thread);
        if (command) await rpc('orchestration.dispatchCommand', command);
      }
      return;
    }
    const result = (value) => op === 'delegate-next' ? {sequence:page.snapshotSequence,output:value} : value;
    if (run?.status !== 'completed') return result(delegateResult(projection, arg));
    // Only fetch the full conversation if the bounded page missed the final reply.
    if (projection.visibleTurnItems.some(({item}) => item.runId === run.id && item.type === 'assistant_message' && !item.streaming && item.text?.trim()))
      return result(delegateResult(projection, arg));
    return result(delegateResult((await get(path,headers)).projection, arg));
  }
  if (op === 'answer') {
    const {projection} = await bounded(false);
    await rpc('orchestration.dispatchCommand', answerCommand(projection, arg, JSON.parse(text)));
    return {requestId:arg, delivery:'answered'};
  }
  if (op === 'pull') {
    const transcript = await get(path + '/transcript', headers);
    if (transcript.threadId !== id) throw Error('T3 returned a different thread.');
    return transcript;
  }
  const page = op === 'show' ? await get(path, headers) : await bounded(write),
    thread = page.projection.thread;
  if (thread.id !== id) throw Error('T3 returned a different thread.');
  if (op === 'show')
    return {
      ...thread,
      requests: voiceSnapshot(page.projection).requests,
      messages: page.projection.visibleTurnItems
        .map((row) => row.item)
        .filter(
          (item) =>
            item?.type === 'assistant_message' ||
            (item?.type === 'user_message' && (item.createdBy ?? 'user') === 'user'),
        )
        .map((item) => ({ role: item.type === 'assistant_message' ? 'assistant' : 'user', text: item.text })),
    };
  if (op === 'catch-up') {
    const snapshot = voiceSnapshot(page.projection);
    const t3UpdateKey = JSON.stringify([snapshot.run, snapshot.requests, snapshot.replies]);
    let items = page.projection.visibleTurnItems,
      more = page.hasMoreHistory,
      cursor = page.historyCursor;
    const replies = [],
      seen = new Set();
    for (;;) {
      const recap = recapPage(items, replies);
      if (recap) return { ...recap, status: snapshot.status, t3UpdateKey };
      if (!more) throw Error('No message from you in this thread yet.');
      if (!cursor || seen.has(cursor)) throw Error('T3 could not read earlier messages.');
      seen.add(cursor);
      const prior = await get(
        path + '/history?' + new URLSearchParams({ cursor, view: 'conversation' }),
        headers,
      );
      items = prior.items;
      more = prior.hasMoreHistory;
      cursor = prior.nextCursor;
    }
  }
  if (op === 'schedule') {
    return rpc('scheduledTasks.upsert', {
      commandId: randomUUID(),
      projectId: thread.projectId,
      threadId: id,
      title: text.trim().split('\n')[0],
      prompt: text,
      schedule: JSON.parse(arg),
      enabled: true,
      modelSelection: thread.modelSelection,
      runtimeMode: thread.runtimeMode,
      interactionMode: thread.interactionMode,
      workspaceStrategy: thread.worktreePath
        ? { type: 'existing_worktree', worktreePath: thread.worktreePath }
        : { type: 'root' },
    });
  }
  if (op === 'promote' || op === 'stop') {
    const active = async () => {
      const shell = await get('/api/orchestration/shell', headers);
      const record = [...shell.threads, ...(shell.archivedThreads ?? [])].find((t) => t.id === id);
      if (!record) throw Error('Could not verify the active run.');
      return record.activeRunId;
    };
    const runId = await active();
    if (!runId) {
      if (op === 'stop') return { threadId: id, stopped: true };
      throw Error('No active run to steer.');
    }
    await rpc('orchestration.dispatchCommand', {
      commandId: randomUUID(),
      threadId: id,
      ...(op === 'stop'
        ? { type: 'run.interrupt', runId, holdQueue: true }
        : { type: 'queued-message.promote-to-steer', queuedRunId: arg, targetRunId: runId }),
    });
    if (op === 'promote')
      return { threadId: id, queuedRunId: arg, targetRunId: runId, delivery: 'promotion_requested' };
    const activeRunId = await active();
    return { threadId: id, runId, stopped: activeRunId !== runId, activeRunId, queueHeld: true };
  }
  const command = desiredCommand(op, thread, text);
  if (op === 'send' && options.messageId) command.messageId = options.messageId;
  if (!command) return thread;
  await rpc('orchestration.dispatchCommand', command, guarded);

  if (command.type === 'message.dispatch') {
    const receipt = { threadId: id, messageId: command.messageId };
    // Dispatch was acknowledged. A missing readback must not invite a duplicate send.
    const projection = await bounded(false)
      .then((page) => page.projection)
      .catch(() => null);
    if (!projection) return { ...receipt, delivery: 'accepted' };
    const item = projection.visibleTurnItems.find(({ item }) => item.messageId === command.messageId)?.item;
    const run = projection.runs.find((run) => run.userMessageId === command.messageId);
    const delivery =
      { turn_start: 'started', steer: 'steered', promoted_queued_to_steer: 'steered', queued_turn: 'queued' }[
        item?.inputIntent
      ] ?? (run?.status === 'queued' ? 'queued' : 'accepted');
    return { ...receipt, delivery, ...(delivery === 'queued' && run ? { queuedRunId: run.id } : {}) };
  }
  const after = (await bounded(true)).projection.thread;

  if (desiredCommand(op, after, text)) throw Error('T3 did not apply the requested change.');
  return after;
}

// OpenSSH normally falls back to a fresh login if a master disappears.
// Use only the existing Hey Boss socket, even if it closes after discovery.
function companionArgs(socket) {
  return [
    '-F',
    '/dev/null',
    '-T',
    '-S',
    socket,
    '-o',
    'BatchMode=yes',
    '-o',
    'ProxyCommand=/usr/bin/false',
    'localhost',
  ];
}

async function connections() {
  const dir = join(homedir(), '.local/share/hey-boss');
  const sockets = existsSync(dir)
    ? readdirSync(dir, { withFileTypes: true }).filter(
        (entry) => entry.isSocket() && /^ssh-[a-f0-9]{16}\.sock$/.test(entry.name),
      )
    : [];
  const hosts = existsSync(idFile) ? [{ environment: localID() }] : [];
  const remote = await Promise.allSettled(
    sockets.sort((a, b) => a.name.localeCompare(b.name)).map(async ({ name }) => {
      const path = join(dir, name);
      const { stdout } = await promisify(execFile)(
        '/usr/bin/ssh',
        [...companionArgs(path), 'cat "$HOME/.t3/userdata/environment-id"'],
        { encoding: 'utf8', timeout: 3000, maxBuffer: 8192 },
      );
      const environment = stdout.trim().split(/\r?\n/).at(-1)?.toLowerCase();
      if (!uuid.test(environment ?? '')) throw Error();
      return { environment, socket: path };
    }),
  );
  for (const result of remote) {
    if (result.status === 'fulfilled' && !hosts.some(host => host.environment === result.value.environment)) hosts.push(result.value);
  }
  return hosts;
}

export async function acrossHosts(input, hosts, request = onConnection) {
  const key = ['start', 'project'].includes(input.op) ? input.arg : input.options.project;
  const discovery = key === undefined ? input : { op: 'projects', options: {} };
  const results = await Promise.allSettled(hosts.map(host => request({ ...discovery, environment: host.environment }, host.socket)));
  const available = [];
  for (const [index, result] of results.entries()) {
    if (result.status === 'fulfilled') available.push({ host: hosts[index], rows: result.value });
    else console.error(`T3 ${hosts[index].environment}: ${result.reason.message}`);
  }
  if (!available.length) throw Error('No reachable T3 environments were found.');
  if (key === undefined) return available.flatMap(result => result.rows);
  for (const { host, rows } of available) {
    const project = rows.find(p => [p.id, p.title, p.workspaceRoot].includes(key));
    if (!project) continue;
    // Resolve before dispatching; a failed write must never try another host.
    return request({ ...input, environment: host.environment,
      arg: ['start', 'project'].includes(input.op) ? project.id : input.arg,
      options: { ...input.options, ...(input.options.project === undefined ? {} : { project: project.id }) },
    }, host.socket);
  }
  throw Error('Project not found on reachable machines; use an ID from hey-t3 projects.');
}

export async function runDelegation(call, turn, signal) {
  let sequence;
  let cancel;
  const cancelled = new Promise((_, reject) => {
    cancel = () => reject(Error('Delegation cancelled.'));
    if (signal.aborted) cancel(); else signal.addEventListener('abort', cancel, {once:true});
  });
  cancelled.catch(() => {});
  try {
    if (signal.aborted) throw Error('Delegation cancelled.');
    await call('send', {text:turn});
    if (signal.aborted) throw Error('Delegation cancelled.');
    for (;;) {
      const next = await Promise.race([call('delegate-next', {options:{sequence}}), cancelled]);
      sequence = next.sequence;
      if (next.output != null) return next.output;
    }
  } finally { signal.removeEventListener('abort', cancel); await call('delegate-stop'); }
}

// Desktop bridge: closing stdin releases only the run created by this call.
async function conversation() {
  const input = createInterface({input:process.stdin});
  let closed = false;
  input.on('close', () => {closed = true});
  process.stdout.on('error', error => { if (error.code === 'EPIPE') closed = true; else throw error; });
  const lines = input[Symbol.asyncIterator]();
  const {turn} = JSON.parse((await lines.next()).value);
  if (typeof turn !== 'string' || !turn.trim()) throw Error('Missing request.');
  const environment = localID(), messageId = randomUUID();
  const {link} = await onHost({op:'start', environment, arg:'root', options:{title:turn.trim().split('\n')[0].slice(0,100)}});
  const {id} = target(link);
  const call = (op, extra={}) => onHost({op, environment, id, arg:messageId, ...extra, options:{...extra.options,messageId}});
  console.log(JSON.stringify({Session:{link,messageId}}));
  const cancellation = new AbortController();
  if (closed) cancellation.abort();
  input.on('close', () => cancellation.abort());
  try {
    const output = await runDelegation(call, turn, cancellation.signal);
    if (!closed) console.log(JSON.stringify({TurnCompleted:{status:'Completed',output}}));
  } finally { input.close(); }

}

async function main(args) {
  if (args[0] === '--voice-watch') {
    const { environment, id } = target(args[1]);
    const host = (await connections()).find(host => host.environment === environment);
    if (!host) throw Error('This thread’s machine is not connected.');
    let sequence, previous, failed = false;
    process.stdout.on('error', () => process.exit(0));
    for (;;) {
      try {
        const result = await onConnection({ op: 'voice-next', environment, id, options: { sequence } }, host.socket);
        sequence = result.sequence;
        if (result.snapshot) {
          // A new user message or a running turn alone is not spoken news.
          const key = JSON.stringify([result.snapshot.run, result.snapshot.requests, result.snapshot.replies]);
          if (key !== previous) { console.log(JSON.stringify({ snapshot: result.snapshot, key })); previous = key; }
        }
        if (failed) { console.log(JSON.stringify({ connected: true })); failed = false; }
      } catch (e) {
        if (!failed) console.log(JSON.stringify({ error: e.message }));
        failed = true;
        await new Promise(resolve => setTimeout(resolve, 3000));
      }
    }
  }
  if (args[0] === '--conversation') {
    try { await conversation(); } catch (e) { console.log(JSON.stringify({error:e.message})); }
    return;
  }
  if (!args.length || args[0] === '--help') {
    console.log(usage);
    return;
  }
  const guarded = args[0] === '--check-focus';
  if (guarded) args.shift();
  const op = args.shift();
  const envOps = ['start', 'projects', 'project', 'search', 'list'];
  const flags =
    {
      start: ['env', 'title', 'worktree', 'branch', 'model', 'provider', 'effort'],
      list: ['env', 'project', 'all'],
      projects: ['env'],
      project: ['env'],
      search: ['env', 'project'],
    }[op] ?? [];
  // Existing thread commands accept literal message text, including leading dashes.
  const { values: options, positionals } = envOps.includes(op)
    ? parseArgs({
        args,
        allowPositionals: true,
        options: Object.fromEntries(flags.map((f) => [f, { type: f === 'all' ? 'boolean' : 'string' }])),
      })
    : { values: {}, positionals: args };
  const [arg, value, third] = positionals;
  const counts = {
    projects: [0],
    project: [1],
    start: [1, 2],
    search: [1],
    list: [0, 1],
    schedule: [3],
    promote: [2],
    stop: [1],
    show: [1],
    pull: [1],
    'catch-up': [1],
    pin: [1],
    unpin: [1],
    settle: [1],
    snooze: [1],
    rename: [2],
    send: [2],
    queue: [2],
    answer: [3],
  };
  if (
    !Object.hasOwn(counts, op) ||
    !counts[op].includes(positionals.length) ||
    (options.branch && !options.worktree) ||
    (op === 'list' && arg && options.env) ||
    (guarded && !['pin', 'unpin', 'settle', 'snooze', 'rename', 'send', 'queue'].includes(op))
  )
    throw Error(usage);
  const { environment, id } = envOps.includes(op)
    ? { environment: (options.env ?? (op === 'list' ? arg : undefined))?.toLowerCase() }
    : target(arg);
  if (environment !== undefined && !uuid.test(environment)) throw Error('Invalid environment ID.');
  let text =
    ['schedule', 'answer'].includes(op) ? third : ['start', 'send', 'queue', 'rename'].includes(op) ? value : undefined;
  if (op === 'snooze') text = new Date(Date.now() + 60 * 60 * 1000).toISOString();
  if (text === '-' && op !== 'rename') text = readFileSync(0, 'utf8');
  if (text !== undefined && !text.trim()) throw Error('Message or title cannot be empty.');
  const input = {
    op,
    environment,
    id,
    text,
    guarded,
    options,
    arg: ['schedule', 'promote', 'answer'].includes(op) ? value : arg,
  };

  if (environment === undefined) {
    console.log(JSON.stringify(await acrossHosts(input, await connections())));
    return;
  }
  const host = existsSync(idFile) && environment === localID()
    ? { environment } : (await connections()).find(host => host.environment === environment);
  if (!host) throw Error('This thread’s machine is not connected in Hey Boss, or T3 is unavailable on it.');
  const lines = guarded ? createInterface({ input: process.stdin })[Symbol.asyncIterator]() : null;
  console.log(JSON.stringify(await onConnection(input, host.socket, lines)));
}

async function onConnection(input, socket, lines) {
  if (!socket) return onHost(input, lines);
  const { guarded } = input;
  // Run the same source on the owning host. Only fixed program text enters
  // the remote shell; thread data and the focus acknowledgement travel on stdin.
  const source = readFileSync(fileURLToPath(import.meta.url), 'utf8').replaceAll("'", "'\\''");
  const entry = `PATH="$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:$PATH" exec node --input-type=module -e '${source}' -- --worker`;
  const child = spawn('/usr/bin/ssh', [...companionArgs(socket), entry], {
    stdio: ['pipe', 'pipe', 'pipe'],
    timeout: 180000,
  });
  const done = new Promise((resolve, reject) => {
    child.once('error', reject);
    child.once('close', resolve);
  });
  let diagnostic = '';
  child.stderr.setEncoding('utf8');
  child.stderr.on('data', chunk => { diagnostic += chunk; });
  child.stdin.on('error', () => {});
  child.stdin.write(JSON.stringify(input) + '\n');
  if (!guarded) child.stdin.end();
  let result;
  for await (const line of createInterface({ input: child.stdout })) {
    if (line === 'READY' && guarded) {
      console.log('READY');
      child.stdin.end((await lines.next()).value === 'GO' ? 'GO\n' : 'STOP\n');
    } else result = line;
  }
  const status = await done;
  if (status !== 0) {
    if (status === 255 || status === null)
      throw Error('The Hey Boss connection to this thread’s machine closed.');
    throw Error(diagnostic.trim() || 'T3 failed on the connected machine.');
  }
  return JSON.parse(result);
}

if (
  process.argv[1] === '--worker' ||
  (process.argv[1] && realpathSync(process.argv[1]) === fileURLToPath(import.meta.url))
) {
  try {
    if (process.argv[1] === '--worker') {
      const lines = createInterface({ input: process.stdin })[Symbol.asyncIterator]();
      console.log(JSON.stringify(await onHost(JSON.parse((await lines.next()).value), lines)));
    } else await main(process.argv.slice(2));
  } catch (e) {
    console.error(e.message);
    process.exitCode = 1;
  }
  process.stdin.unref?.();
}
