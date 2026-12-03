"use strict";
const $ = (selector, root = document) => root.querySelector(selector);
const $$ = (selector, root = document) => [...root.querySelectorAll(selector)];
const issuePhoneLayout = matchMedia("(max-width: 640px)");
issuePhoneLayout.addEventListener("change", placeIssueWork);
const {icon, icons, relative, date} = HeyBossUI;
const esc = (value) =>
  String(value ?? "").replace(
    /[&<>"']/g,
    (c) =>
      ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" })[
        c
      ],
  );
// Private HTTPS mobile access keeps drafts and retry IDs in this page's memory.
// No issue content is persisted on the phone; desktop HTTP retains saved drafts.
const volatileStorage = new Map();
const persistDrafts = location.protocol === "http:";
const storage = {
  get(key) {
    if (!persistDrafts) return volatileStorage.get(key) ?? null;
    try {
      return JSON.parse(localStorage.getItem(key));
    } catch {
      return null;
    }
  },
  set(key, value) {
    if (!persistDrafts) {
      volatileStorage.set(key, structuredClone(value));
      return;
    }
    try {
      localStorage.setItem(key, JSON.stringify(value));
    } catch {}
  },
  remove(key) {
    if (!persistDrafts) {
      volatileStorage.delete(key);
      return;
    }
    try {
      localStorage.removeItem(key);
    } catch {}
  },
};
let model = {
  csrf: "",
  actor: null,
  boss: { id: "human:boss", name: "Boss" },
  assignees: [],
  creators: [],
  savedFilters: [],
  assignmentMachines: [],
  projects: [],
  labels: [],
  project: null,
  route: {},
  issues: [],
  deletedLabels: [],
  detail: null,
  editor: null,
  sequence: 0,
  polling: false,
  orderVersion: 0,
  orderDragging: false,
  orderSaving: false,
  signature: "",
  creation: null,
};
let pageRequests = new AbortController();
window.addEventListener("pagehide", () => pageRequests.abort());
window.addEventListener("pageshow", (event) => {
  if (!event.persisted) return;
  pageRequests = new AbortController();
  if (model.csrf && model.project) {
    refresh(false);
    refreshInboxBadge();
  }
});
const detailCache = new Map();
let toastTimer,
  searchTimer,
  previewSequence = 0,
  pendingMutation = new Map(
    Object.entries(storage.get("hey-boss-issues-pending") || {}),
  ),
  confirmResolve = null;
icons();
const own = (id) => id && id === model.actor?.id;
function actorName(id, actorModel) {
  if (!id) return "Unassigned";
  if (id === "human:boss") return model.boss.name;
  if (id === "watcher:github") return "GitHub PR watcher";
  if (id.startsWith("machine:")) return model.assignmentMachines.find(m => m.id === id.slice(8))?.name || id.slice(8);
  if (own(id) && id.startsWith("human:")) return "You";
  return HeyBossUI.actorLabel(id, actorModel, model.boss.name);
}
const nameSegmenter =
  typeof Intl.Segmenter === "function"
    ? new Intl.Segmenter(undefined, { granularity: "grapheme" })
    : null;
function initials(name) {
  const characters = nameSegmenter
    ? Array.from(nameSegmenter.segment(name), (part) => part.segment)
    : Array.from(name);
  return characters.slice(0, 2).join("").toUpperCase();
}
function avatar(id) {
  return `<span class="avatar" title="${esc(actorName(id))}" aria-label="${esc(actorName(id))}">${esc(id === "human:boss" ? initials(actorName(id)) : own(id) ? "Y" : id.startsWith("codex:") ? "CX" : id.startsWith("claude:") ? "CL" : initials(actorName(id)))}</span>`;
}
const specialIssueTags = new Map([
  ["yolo", {
    name: "YOLO", icon: "bolt", className: "yolo-badge",
    description: "No sandbox or approval prompts on the next agent attempt.",
    action: "set_yolo",
  }],
]);
function labelTone(name) {
  const known = {
    bug: 1,
    "push-blocked": 1,
    enhancement: 0,
    feature: 0,
    documentation: 5,
    docs: 5,
    "needs-review": 3,
    blocked: 4,
    performance: 2,
  };
  return (
    known[name.toLowerCase()] ??
    [...name].reduce((a, c) => a + c.charCodeAt(0), 0) % 6
  );
}
function label(name) {
  const special = specialIssueTags.get(name);
  if (special) return `<span class="label ${special.className}" title="${esc(special.description)}">${icon(special.icon)}${esc(special.name)}</span>`;
  if (["task:plan", "task:research"].includes(name)) return `<span class="label task-kind-badge" title="Produces linked artifacts">Plan</span>`;
  return `<span class="label tone-${labelTone(name)}" title="${esc(name)}">${esc(name)}</span>`;
}
function toast(message, error = false) {
  clearTimeout(toastTimer);
  const el = $("#toast");
  el.classList.toggle("error", error);
  el.innerHTML = `${icon(error ? "issue" : "check")}<span>${esc(message)}</span><button class="toast-close" aria-label="Dismiss notification">${icon("x")}</button>`;
  el.hidden = false;
  $(".toast-close", el).onclick = () => (el.hidden = true);
  toastTimer = setTimeout(() => (el.hidden = true), error ? 10000 : 4000);
}
function connection(ok) {
  $("#connection").classList.toggle("offline", !ok);
  $("#connection span").textContent = ok ? "Connected" : "Reconnecting";
}
async function post(path, data, reconnect = true) {
  const sentToken = model.csrf;
  let response;
  try {
    response = await fetch(path, {
      method: "POST",
      headers: {
        "Content-Type": "application/json",
        "X-Hey-Boss-CSRF": sentToken,
      },
      body: JSON.stringify(data),
      signal: AbortSignal.any([AbortSignal.timeout(35000), pageRequests.signal]),
    });
  } catch {
    connection(false);
    throw new Error(
      "Connection lost. Your draft is saved. Try again when the server is available.",
    );
  }
  let value;
  try {
    value = await response.json();
  } catch {
    throw new Error(
      "The server returned an unexpected response. Try refreshing.",
    );
  }
  if (response.status === 403 && reconnect) {
    try {
      const bootstrap = await fetch("/api/bootstrap", {
        signal: AbortSignal.any([AbortSignal.timeout(10000), pageRequests.signal]),
      });
      const fresh = await bootstrap.json();
      if (
        bootstrap.ok &&
        fresh.ok &&
        fresh.csrf !== sentToken &&
        fresh.actor.id === model.actor.id
      ) {
        model.csrf = fresh.csrf;
        return post(path, data, false);
      }
    } catch {
      /* Preserve the original, actionable error below. */
    }
  }
  if (!response.ok || !value.ok) {
    const error = new Error(value.error?.message || "The request failed.");
    error.code = value.error?.code;
    throw error;
  }
  if (
    value.boss &&
    (data.host || model.defaultHost || "") ===
      (model.route.host || model.defaultHost || "") &&
    (value.scope === "global" || value.project?.id === model.project?.id)
  ) {
    const host = data.host || model.defaultHost || "",
      version = value.boss.version ??
        (value.scope === "global" ? value.version : null);
    if (
      model.bossHost !== host ||
      model.boss.version == null ||
      (version != null && version >= model.boss.version)
    ) {
      if (model.boss.name !== value.boss.name) {
        detailCache.clear();
        model.signature = "";
      }
      model.boss = { ...value.boss, version };
      model.bossHost = host;
      updateProfile();
    }
  }
  if (HeyBossUI.rememberActors(value)) { detailCache.clear(); model.signature = ""; }
  connection(true);
  return value;
}
const api = (
  operation,
  project = model.project?.id,
  request_id = null,
  host = model.route.host || null,
) => post("/api/action", { project, operation, request_id, host: host || null });
async function mutationKey(project, operation, host) {
  const bytes = new TextEncoder().encode(
    JSON.stringify([model.actor.id, project, operation, ...(host && host !== model.defaultHost ? [host] : [])]),
  );
  return HeyBossUI.sha256(bytes);
}
function persistPending() {
  storage.set(
    "hey-boss-issues-pending",
    Object.fromEntries([...pendingMutation].slice(-100)),
  );
}
async function mutate(operation, project = model.project.id, host = model.route.host || null) {
  const key = await mutationKey(project, operation, host);
  let id = pendingMutation.get(key);
  if (!id) {
    id = HeyBossUI.requestId();
    pendingMutation.set(key, id);
    persistPending();
  }
  try {
    const result = await api(operation, project, id, host);
    pendingMutation.delete(key);
    persistPending();
    const cacheKey = detailKey(project,operation.number,host);
    const current = model.project?.id === project && model.route.issue === operation.number && (model.route.host || null) === (host || null);
    const previous = detailCache.get(cacheKey)?.value || (current ? model.detail : null);
    detailCache.delete(cacheKey);
    if (result.store?.host === "supervisor" && result.issue && previous) {
      // Keep the committed issue visible while this companion's replica catches up.
      // Mutation responses contain null placeholders for detail-only sections.
      detailCache.set(cacheKey, {value:{...previous, issue:{...previous.issue, ...result.issue}}, at:Date.now()});
    }
    return result;
  } catch (error) {
    if (["conflict", "subtask_claim_conflict", "invalid_input", "not_found",
      "fleet_reserved", "fleet_allocation_expired", "fleet_allocation_missing"].includes(error.code))
      pendingMutation.delete(key);
    persistPending();
    throw error;
  }
}
function routeHash(route) {
  route = { ...route };
  for (const [key, filters] of [["page", ["project", "host", "state", "states", "owner", "created_by", "label", "search", "blocked", "draft", "min_launches"]], ["inbox_page", ["inbox_state", "inbox_project", "inbox_search"]]]) {
    if (model.route && filters.some(filter => (route[filter] || "") !== (model.route[filter] || ""))) route[key] = 1;
    if (HeyBossPagination.number(route[key]) === 1) delete route[key];
  }
  const p = new URLSearchParams();
  for (const [key, value] of Object.entries(route)) {
    if (
      value !== null &&
      value !== undefined &&
      value !== "" &&
      value !== false &&
      key !== "offset"
    )
      p.set(key, String(value));
  }
  return "#" + p.toString();
}
function parseRoute() {
  const resource = HeyBossRoutes.resolve();
  const params = new URLSearchParams(location.hash.slice(1));
  const project = HeyBossUI.projectId(model.project.id);
  return {
    project,
    host: params.get("host") || model.defaultHost || "",
    view: ["notice", "inbox"].includes(resource?.entity) ? "inbox" : "issues",
    notice: resource?.entity === "notice" ? resource.id : "",
    inbox_state: params.get("inbox_state") === "archive" ? "archive" : "unread",
    inbox_project: params.get("inbox_project") || "",
    inbox_search: params.get("inbox_search") || "",
    inbox_page: HeyBossPagination.number(params.get("inbox_page")),
    page: HeyBossPagination.number(params.get("page")),
    issue: resource?.entity === "issue" ? Number(resource.id) : null,
    state: ["open", "blocked", "ready", "closed", "deleted", "all"].includes(params.get("state"))
      ? params.get("state")
      : "open",
    ...IssueFilters.read(params),
    search: params.get("search") || "",
    owner: params.get("owner") || "all",
    label: params.get("label") || "",
  };
}
function navigate(changes, replace = false) {
  const route = { ...model.route, ...changes };
  const hash = routeHash(route);
  saveComment();
  if (replace) {
    history.replaceState(null, "", hash);
  } else if (location.hash !== hash) {
    history.pushState(null, "", hash);
  }
  return renderRoute();
}
function currentProject() {
  return (
    model.projects.find((p) => p.id === model.route.project) || {
      id: model.route.project,
      name: model.route.project
        .split("/")
        .pop()
        .replace(/^named:/, ""),
      open: 0,
      blocked: 0,
      ready: 0,
      closed: 0,
      deleted: 0,
      unassigned: 0,
    }
  );
}
function updateHeader() {
  const p = model.project;
  projectPicker.update(model.projects, p);
  $("#hidden-project-banner").hidden = !p.hidden_at;
  $("#paused-project-banner").hidden = !p.paused || model.route.view === "inbox";
  $("#paused-project-reason").textContent = p.pause_reason || "";
  $("#project-caption").textContent =
    p.id.startsWith("local:") || p.id.startsWith("named:") ? p.name : p.id;
  $("#copy-create-command").disabled = false;
  $("#copy-list-command").disabled = false;
  $("#heading-count").textContent = p.open;
  $("#open-count").textContent = p.open;
  $("#all-count").textContent = (p.open || 0) + (p.blocked || 0) + (p.ready || 0) + (p.closed || 0);
  $("#blocked-count").textContent = p.blocked || 0;
  $("#ready-count").textContent = p.ready || 0;
  $('[role="tab"][data-state="ready"]').hidden = false;
  $("#closed-count").textContent = p.closed;
  $("#deleted-count").textContent = p.deleted;
  $(".page-description").textContent =
    `${p.unassigned} unassigned ${p.unassigned === 1 ? "issue" : "issues"}`;
  document.title =
    model.detail && model.route.issue
      ? `${model.detail.issue.title} · Hey Boss`
      : `${p.name} · Issues · Hey Boss`;
  $$('[role="tab"][data-state]').forEach((b) => {
    const selected = b.dataset.state === model.route.state;
    const filtered = model.route.state === "all" && (model.route.states || "").split(",").includes(b.dataset.state);
    b.classList.toggle("selected", filtered || (selected && !model.route.states));
    b.setAttribute("aria-description", filtered ? "Included in State filter" : "");
    b.setAttribute("aria-selected", selected);
    b.tabIndex = selected ? 0 : -1;
  });
  updateProfile();
  IssueFilters.render();
}
function listAuthor(issue) {
  const name = esc(HeyBossOrigin.creator(issue, actorName));
  if (!issue.created_by) return name;
  return `<a class="issue-author-link" href="${esc(routeHash({ ...model.route, issue: null, created_by: issue.created_by }))}" aria-label="Filter by issues created by ${name}">${name}</a>`;
}
function listLabel(name) {
  return `<a class="list-label-filter" href="${esc(routeHash({ ...model.route, issue: null, label: name }))}" aria-label="Filter by label ${esc(name)}">${label(name)}</a>`;
}
function traceLinkForOrigin(origin, number, fallbackActor) {
  const direct = HeyBossOrigin.conversation(origin, model.project.id);
  if (direct) return direct;
  const actor = origin?.actor_id || fallbackActor;
  if (actor && !actor.startsWith("human:") && !actor.startsWith("job:") && actor !== "watcher:github") {
    return "/agents/session#" + new URLSearchParams({ project: model.project.id, issue: number, agent: actor });
  }
  return null;
}
function listAssignment(issue, prefix = '') {
  let a = IssueAssignments.owner(issue);
  const remote = issue.state === 'open' && !issue.deleted_at && ['unassigned', 'machine'].includes(a.kind) ? issue.remote_attempts?.find(run => run.machine === a.machine) || issue.remote_attempts?.[0] : null;
  if (remote) a = {kind:'agent', actor:remote.actor, machine:remote.machine, machine_name:remote.host};
  const watching = IssueAssignments.current(issue).kind === 'github';
  if (a.kind === 'unassigned' && !watching) return '';
  const actor = a.actor || issue.assignee;
  const trace = actor && !actor.startsWith('human:') && !actor.startsWith('job:') && actor !== 'watcher:github'
      ? '/agents/session#' + new URLSearchParams({project:model.project.id, issue:issue.number, agent:actor}) : null;
  const description = remote ? {label:actorName(remote.actor), detail:(remote.host || remote.machine) + (issue.remote_attempts.length > 1 ? ` · ${issue.remote_attempts.length} agents working on this task` : '')}
    : IssueAssignments.describe(issue, {actorName, bossName:model.boss.name});
  const owner = a.kind === 'github' ? 'watcher:github' : a.kind === 'machine' ? 'machine:' + a.machine : a.kind === 'unassigned' ? 'unassigned' : actor || 'human:boss';
  const href = routeHash({...model.route, issue:null, owner});
  const symbol = a.kind === 'boss' ? 'hat' : a.kind === 'machine' ? 'monitor' : a.kind === 'github' ? 'pull-request' : a.kind === 'unassigned' ? 'user'
    : actor?.startsWith('claude:') ? 'spark' : actor?.startsWith('codex:') ? 'codex' : 'code';
  const id = prefix + 'assignment-card-' + issue.number;
  const attrs = 'class="assignment-badge" data-assignment-kind="' + esc(a.kind) + '" data-assignment-card="' + id + '" aria-controls="' + id + '" aria-expanded="false" aria-haspopup="dialog" aria-keyshortcuts="ArrowDown"';
  const badge = '<span class="assignment-avatar" data-assignment-icon="' + symbol + '">' + icon(symbol) + '</span>';
  const trigger = remote ? '<button type="button" ' + attrs + ' aria-label="' + esc(description.detail) + '">' + badge + '</button>'
    : '<a ' + attrs + ' href="' + esc(href) + '" aria-label="Filter by ' + esc(description.label) + '; show assignment details">' + badge + '</a>';
  const activity = trace ? '<span class="assignment-activity" data-assignment-agent="' + esc(actor) + '" data-assignment-issue="' + issue.number + '"><span class="assignment-activity-status">Loading activity…</span><span class="assignment-runtime-label">Elapsed time</span><span class="assignment-runtime">—</span><span class="assignment-started">Checking this attempt</span></span>' : '';
  return '<span class="list-assignee">' + trigger + '<span class="assignment-card" id="' + id + '" popover="manual" role="dialog" aria-label="' + esc(description.label) + '"><span class="assignment-card-heading"><span class="assignment-card-avatar">' + icon(symbol) + '</span><span><strong>' + esc(description.label) + '</strong><span class="assignment-card-detail">' + esc(activity && !remote ? a.machine_name || a.machine || 'Agent session' : description.detail) + '</span></span></span>' + activity
    + (trace ? '<a class="assignment-card-action assignment-card-primary" href="' + esc(trace) + '">' + icon('arrow-right') + '<span>Open agent conversation</span></a>' : '')
    + (remote ? '' : '<a class="assignment-card-action" href="' + esc(href) + '">' + icon('search') + '<span>Filter by ' + esc(description.label) + '</span></a>')
    + (watching ? '<button type="button" class="assignment-card-action" data-open-watcher="' + issue.number + '">' + icon('pull-request') + '<span>Open GitHub watcher</span></button>' : '')
    + '</span></span>';
}
let assignmentCardContext = null, assignmentCardTimer, assignmentPointerType = '', restoringAssignmentFocus = false;
let assignmentPointerDown = false;
function closeAssignmentCard(restoreFocus = false) {
  clearTimeout(assignmentCardTimer);
  if (!assignmentCardContext) return;
  const {trigger, card} = assignmentCardContext;
  clearInterval(assignmentCardContext.clock);
  clearTimeout(assignmentCardContext.refresh);
  assignmentCardContext.request?.abort();
  assignmentCardContext = null;
  card.hidePopover();
  trigger.setAttribute('aria-expanded', 'false');
  if (restoreFocus && trigger.isConnected) {
    restoringAssignmentFocus = true;
    trigger.focus({preventScroll:true});
    restoringAssignmentFocus = false;
  }
}
function openAssignmentCard(trigger) {
  clearTimeout(assignmentCardTimer);
  if (assignmentCardContext?.trigger === trigger) return;
  closeAssignmentCard();
  const card = document.getElementById(trigger.dataset.assignmentCard);
  assignmentCardContext = {trigger, card};
  trigger.setAttribute('aria-expanded', 'true');
  card.showPopover();
  positionAssignmentCard();
  if (card.querySelector('.assignment-activity')) {
    const context = assignmentCardContext;
    loadAssignmentActivity(context);
    context.clock = setInterval(() => { if (!document.hidden && context.entry) renderAssignmentActivity(context); }, 1000);
  }
}
function positionAssignmentCard() {
  const {trigger, card} = assignmentCardContext;
  const anchor = trigger.getBoundingClientRect(), bounds = card.getBoundingClientRect();
  const beside = anchor.left >= bounds.width + 16;
  card.style.left = Math.max(8, Math.min(beside ? anchor.left - bounds.width - 8 : anchor.right - bounds.width, innerWidth - bounds.width - 8)) + 'px';
  const top = beside ? anchor.top : anchor.bottom + bounds.height + 4 <= innerHeight - 8 ? anchor.bottom + 4 : anchor.top - bounds.height - 4;
  card.style.top = Math.max(8, Math.min(top, innerHeight - bounds.height - 8)) + 'px';
}
function renderAssignmentActivity(context) {
  if (assignmentCardContext !== context) return;
  const activity = $('.assignment-activity', context.card), runtime = IssueAssignments.runtime(context.entry);
  activity.dataset.live = runtime.live;
  $('.assignment-activity-status', activity).textContent = runtime.label;
  $('.assignment-runtime-label', activity).textContent = runtime.caption;
  $('.assignment-runtime', activity).textContent = runtime.duration;
  const started = context.entry.run.started_at;
  $('.assignment-started', activity).textContent = Number.isFinite(started) ? 'Started ' + new Date(started).toLocaleString(undefined, {month:'short',day:'numeric',hour:'numeric',minute:'2-digit'}) : 'Start time not recorded';
  positionAssignmentCard();
}
async function loadAssignmentActivity(context) {
  if (assignmentCardContext !== context) return;
  if (document.hidden) { context.refresh = setTimeout(() => loadAssignmentActivity(context), 5000); return; }
  const activity = $('.assignment-activity', context.card);
  context.request = new AbortController();
  const timeout = setTimeout(() => context.request.abort(), 10000);
  try {
    const query = new URLSearchParams({project:model.project.id,issue:activity.dataset.assignmentIssue,agent:activity.dataset.assignmentAgent});
    const response = await fetch('/api/fleet/assignment?' + query, {signal:context.request.signal});
    const entry = await response.json();
    if (!response.ok || !entry.run || entry.run.project_id !== model.project.id || entry.run.number !== Number(activity.dataset.assignmentIssue) || entry.run.actor_id !== activity.dataset.assignmentAgent) throw Error('Activity unavailable');
    if (assignmentCardContext !== context) return;
    context.entry = entry;
    renderAssignmentActivity(context);
  } catch {
    if (assignmentCardContext !== context) return;
    context.entry = null;
    activity.dataset.live = 'false';
    $('.assignment-activity-status', activity).textContent = 'Activity unavailable';
    $('.assignment-runtime', activity).textContent = '—';
    $('.assignment-started', activity).textContent = 'Retrying · Conversation is still available';
    positionAssignmentCard();
  } finally {
    clearTimeout(timeout);
    if (assignmentCardContext === context) context.refresh = setTimeout(() => loadAssignmentActivity(context), 5000);
  }
}
window.addEventListener('pagehide', () => closeAssignmentCard());
function assignmentContains(target) {
  return target instanceof Node && assignmentCardContext && (assignmentCardContext.trigger.contains(target) || assignmentCardContext.card.contains(target));
}
const assignmentViews = document.getElementById("main");
assignmentViews.addEventListener('pointerover', event => {
  if (event.pointerType !== 'mouse') return;
  const trigger = event.target.closest('[data-assignment-card]');
  if (trigger) openAssignmentCard(trigger);
  if (assignmentContains(event.target)) clearTimeout(assignmentCardTimer);
});
assignmentViews.addEventListener('pointerout', event => {
  if (event.pointerType === 'mouse' && assignmentContains(event.target) && !assignmentContains(event.relatedTarget)) {
    assignmentCardTimer = setTimeout(() => {
      if (!assignmentContains(document.activeElement)) closeAssignmentCard();
    }, 180);
  }
});
assignmentViews.addEventListener('focusin', event => {
  const trigger = event.target.closest('[data-assignment-card]');
  if (trigger && !restoringAssignmentFocus) openAssignmentCard(trigger);
});
assignmentViews.addEventListener('focusout', event => {
  if (!assignmentPointerDown && assignmentContains(event.target) && !assignmentContains(event.relatedTarget)) closeAssignmentCard();
});
assignmentViews.addEventListener('click', event => {
  const trigger = event.target.closest('[data-assignment-card]');
  if (trigger && (trigger.tagName === 'BUTTON' || event.detail > 0 && (assignmentPointerType === 'touch' || assignmentPointerType === 'pen' || matchMedia('(pointer: coarse)').matches))) {
    if (!event.metaKey && !event.ctrlKey && !event.shiftKey && !event.altKey) {
      event.preventDefault();
      openAssignmentCard(trigger);
    }
  }
  if (event.target.closest('.assignment-card-action')) closeAssignmentCard();
});
assignmentViews.addEventListener('keydown', event => {
  const trigger = event.target.closest('[data-assignment-card]');
  if (event.key === 'ArrowDown' && trigger) {
    event.preventDefault();
    openAssignmentCard(trigger);
    assignmentCardContext.card.querySelector('a, button')?.focus();
  }
});
document.addEventListener('keydown', event => {
  if (event.key === 'Escape' && assignmentCardContext) {
    event.preventDefault();
    closeAssignmentCard(true);
  }
});
document.addEventListener('pointerdown', event => {
  assignmentPointerType = event.pointerType;
  // Safari may focus the page when clicking a popover button. Keep the card
  // through pointerup so its action receives the click instead of the row below.
  assignmentPointerDown = !!assignmentContains(event.target);
  if (!assignmentContains(event.target)) closeAssignmentCard();
});
document.addEventListener('pointerup', () => { assignmentPointerDown = false; });
document.addEventListener('pointercancel', () => { assignmentPointerDown = false; });
function updateAssignmentCardPosition(event) {
  if (!assignmentCardContext || assignmentCardContext.card.contains(event.target instanceof Node ? event.target : null)) return;
  const {trigger, card} = assignmentCardContext;
  const anchor = trigger.getBoundingClientRect();
  if (card.contains(document.activeElement) && anchor.top < innerHeight && anchor.bottom > 0) {
    positionAssignmentCard();
  } else {
    closeAssignmentCard(true);
  }
}
window.addEventListener('resize', updateAssignmentCardPosition);
window.addEventListener('scroll', updateAssignmentCardPosition, true);

const projectPicker = new HeyBossUI.ProjectPicker({
  onSelect(project) { navigate({project, issue:null, ...IssueFilters.empty, state:"open"}); },
  onVisibility(project) { setProjectVisibility(project); },
});
function projectOptions() { projectPicker.update(model.projects, model.project); }
function closeProjectMenu() { return projectPicker.close(); }
async function setProjectVisibility(project) {
  const p = model.projects.find((p) => p.id === project);
  if (!p) return;
  const restoring = Boolean(p.hidden_at);
  const button = [...$$("[data-project-visibility]")].find(
    (b) => b.dataset.projectVisibility === project,
  );
  if (button) button.disabled = true;
  try {
    await mutate(
      { action: restoring ? "restore_project" : "hide_project" },
      project,
    );
    await refreshProjects();
    if (!restoring && model.project.id === project) {
      const next = model.projects.find((p) => !p.hidden_at);
      if (next)
        navigate({
          project: next.id,
          issue: null,
          ...IssueFilters.empty,
          state: "open",
        });
    }
    projectOptions();
    toast(
      restoring
        ? `${p.name} restored`
        : `${p.name} hidden. Restore it from Hidden projects.`,
    );
  } catch (error) {
    toast(error.message, true);
    if (button) button.disabled = false;
  }
}
$("#restore-current-project").onclick = () =>
  setProjectVisibility(model.project.id);
function listOperation(semantic = true) {
  return {
    action: model.route.search ? "search" : "list",
    state: model.route.state,
    mine: model.route.owner === "mine",
    unassigned: model.route.owner === "unassigned",
    assignee: ["all", "mine", "unassigned"].includes(model.route.owner)
      ? null
      : model.route.owner,
    labels: model.route.label ? [model.route.label] : [],
    ...(model.route.search ? {query: model.route.search, semantic} : {search: null}),
    limit: 50,
    offset: 0,
    all: true,
  };
}
function renderSearchStatus(search, refining = false) {
  const box = $("#issue-search-status");
  box.hidden = !model.route.search || !search;
  $(".list-sort").innerHTML = model.route.search ? (search?.enabled ? 'Best matches' : 'Matches') : 'Queue order' + icon("sort");
  $(".list-sort").title = model.route.search ? 'Titles matter most, then descriptions, then comments' : 'Drag issue handles to change pickup order';
  if (box.hidden) return;
  const enabled = search.enabled !== false;
  const message = !enabled ? 'Literal search · Smart search is off on this device.'
    : refining ? 'Finding related meaning…'
    : search.index === 'unavailable' ? 'Title matches · Search index temporarily unavailable.'
    : search.semantic === 'unavailable' ? 'Keyword matches · Related meaning is temporarily unavailable.'
    : search.indexing ? 'Best matches · Indexing in the background.'
    : search.mode === 'hybrid' ? 'Best matches · Words and related meaning.' : 'Best matches · Keywords.';
  const restoreFocus = box.contains(document.activeElement);
  box.innerHTML = '<span role="status">' + message + '</span><button class="search-setting" type="button" title="Smart search sends issue titles, descriptions and comments to OpenAI through hey-proxy. The index stays on this device.">' + (enabled ? 'Turn off' : 'Enable smart search') + '</button>';
  if (restoreFocus) $("button", box).focus({preventScroll:true});
  $("button", box).onclick = async (event) => {
    const button = event.currentTarget, sequence = model.sequence;
    button.disabled = true;
    try {
      await api({action:"search_index", enabled:!enabled});
      if (sequence === model.sequence) await renderRoute();
    } catch (error) { toast(error.message, true); button.disabled = false; }
  };
}
async function refineSearch(sequence, operation) {
  model.searchRefining = sequence;
  try {
    const result = await api({...operation, semantic:true});
    if (sequence !== model.sequence || $("#issue-search").value !== operation.query) return;
    // Menus remain under the pointer; the next normal refresh can apply the result.
    if (!assignmentCardContext && !listActionContext && !listActionBusy && !$("#editor-dialog").open) renderList(result);
    else renderSearchStatus(result.search);
  } catch (error) {
    if (sequence === model.sequence && error.name !== "AbortError") renderSearchStatus({enabled:true,semantic:"unavailable"});
  } finally {
    if (model.searchRefining === sequence) model.searchRefining = null;
  }
}
function emptyState() {
  const filtered =
    model.route.search || IssueFilters.active(model.route).length;
  const state = model.route.state;
  const title = filtered
    ? "No matching issues"
    : state === "ready" ? "No ready tasks" : state === "blocked" ? "No blocked issues" : state === "closed"
      ? "Nothing closed yet"
      : state === "deleted"
        ? "No deleted issues"
        : "A clear place to start";
  const description = filtered
    ? "Try another search or clear your filters."
    : state === "ready" ? "Ready tasks appear here. Unassign a task to let a worker pick it up." : state === "blocked" ? "Issues that need help to proceed will appear here. Reopen them when the blocker is resolved." : state === "closed"
      ? "Completed work will appear here."
      : state === "deleted"
        ? "Deleted issues can be restored from this view."
        : "Create an issue, add some context, and let the work begin.";
  return `<div class="empty-state"><div class="empty-icon">${icon(filtered ? "search" : state === "blocked" ? "blocked" : state === "closed" ? "closed" : state === "deleted" ? "trash" : "issue")}</div><h2>${title}</h2><p>${description}</p>${filtered ? '<button class="button" data-empty="clear">Clear filters</button>' : state === "open" ? `<button class="button primary" data-empty="create">${icon("plus")}Create your first issue</button>` : ""}</div>`;
}
function issueListActions(issue) {
  const actions = [
    {action:"view", label:"View issue", icon:"issue"},
    {action:"copy", label:"Copy issue link", icon:"copy"},
  ];
  if (issue.attempt_hold) return actions;
  if (issue.deleted_at) return [...actions, {action:"restore", label:"Restore issue", icon:"refresh"}];
  if (issue.state === "closed") return [...actions, {action:"reopen", label:"Reopen issue", icon:"issue"}];
  if (issue.state === "ready") actions.push({action:"reopen", label:"Reopen issue", icon:"issue"});
  if (issue.state === "blocked") actions.push(issue.manual_blocked
    ? {action:"clear_manual_hold", label:"Release hold", icon:"refresh", hint:issue.blocked_by?.length ? "Dependencies will still pause pickup" : ""}
    : {action:"reopen", label:"Unblock issue", icon:"issue", disabled:!!issue.blocked_by?.length, hint:issue.blocked_by?.length ? "Resolve or unlink blocking issues first" : ""});
  if (["open", "ready"].includes(issue.state) && !issue.draft) {
    if (!own(issue.assignee)) actions.push({action:"assign_boss", label:`Assign to ${model.boss.name}`, icon:"user"});
    if (issue.assignee) actions.push({action:"unassign", label:"Unassign", icon:"user"});
  }
  if (issue.draft && issue.state === "open") actions.push({action:"undraft", label:"Mark ready", icon:"check"});
  else if (["open", "blocked"].includes(issue.state) && !issue.draft && !issue.assignee && model.drafts_enabled !== false) actions.push({action:"draft", label:"Move to draft", icon:"edit"});
  actions.push({action:"close", label:"Close issue", icon:"closed"});
  if (issue.state === "open") actions.push({action:"block", label:"Block issue", icon:"blocked"});
  return actions;
}
function listActionTrigger(issue) {
  return `<button type="button" class="issue-list-actions" data-list-actions="${issue.number}" aria-label="Actions for issue #${issue.number}" aria-haspopup="menu" aria-expanded="false" aria-controls="issue-list-menu" aria-keyshortcuts="Shift+F10" title="Issue actions · Shift+F10"><span aria-hidden="true">···</span></button>`;
}
let listActionContext = null, listActionBusy = false;
const listActionMenu = document.createElement("div");
listActionMenu.id = "issue-list-menu";
listActionMenu.className = "issue-list-menu";
listActionMenu.setAttribute("role", "menu");
listActionMenu.setAttribute("popover", "manual");
document.body.append(listActionMenu);
function closeListActions(restoreFocus = false) {
  if (!listActionContext) return;
  const {trigger} = listActionContext;
  listActionContext = null;
  listActionMenu.hidePopover();
  trigger.setAttribute("aria-expanded", "false");
  if (restoreFocus && trigger.isConnected) trigger.focus({preventScroll:true});
}
function openListActions(trigger, point) {
  if (!model.signature || listActionBusy || model.orderDragging || model.orderSaving || $("dialog[open]")) return;
  const issue = model.issues.find(i => i.number === Number(trigger.dataset.listActions));
  if (!issue) return;
  closeListActions();
  listActionContext = {issue, trigger, project:model.project.id, host:model.route.host || null, sequence:model.sequence};
  trigger.setAttribute("aria-expanded", "true");
  listActionMenu.setAttribute("aria-label", `Actions for issue #${issue.number}`);
  listActionMenu.innerHTML = `<div class="issue-list-menu-heading" aria-hidden="true">Issue #${issue.number}</div>` + issueListActions(issue).map((item, index) => `${index === 2 ? '<div class="issue-list-menu-divider" role="separator"></div>' : ""}<button type="button" role="menuitem" tabindex="-1" data-list-action="${item.action}" ${item.disabled ? 'disabled' : ''}>${icon(item.icon)}<span>${esc(item.label)}${item.hint ? `<small>${esc(item.hint)}</small>` : ""}</span></button>`).join("");
  listActionMenu.showPopover();
  const bounds = trigger.getBoundingClientRect(), menu = listActionMenu.getBoundingClientRect();
  const left = point ? point.x : bounds.right - menu.width;
  const top = point ? point.y : bounds.bottom + 6;
  listActionMenu.style.left = `${Math.max(8, Math.min(left, innerWidth - menu.width - 8))}px`;
  listActionMenu.style.top = `${Math.max(8, Math.min(top, innerHeight - menu.height - 8))}px`;
  $("button:not(:disabled)", listActionMenu).focus({preventScroll:true});
}
function listActionIsCurrent({sequence, project, host}) {
  return model.sequence === sequence && model.project.id === project && (model.route.host || null) === host;
}
async function runListAction(action, context) {
  if (listActionBusy) return;
  listActionBusy = true;
  const {issue, project, host, trigger} = context;
  closeListActions(true);
  try {
    if (action === "view") { navigate({issue:issue.number}); return; }
    if (action === "copy") {
      await navigator.clipboard.writeText(new URL(routeHash({...model.route, issue:issue.number}), location.href).href);
      toast("Issue link copied");
      return;
    }
    if (["draft", "undraft"].includes(action)) {
      const result = await mutate(action === "undraft" ? {action, number:issue.number, if_version:issue.version} : {action:"edit", number:issue.number, draft:true, title:null, body:null, add_labels:[], remove_labels:[], if_version:issue.version}, project, host);
      if (listActionIsCurrent(context)) toast(action === "draft" ? "Issue moved to draft" : result.issue.state === "blocked" ? "Draft marked ready; unfinished blockers still pause pickup" : "Issue marked ready for agents");
    } else {
      // Share the detail view's ownership confirmations and protected mutations.
      await performAction(action, trigger, context);
    }
    if (listActionIsCurrent(context)) {
      const result = await api(listOperation(), project, null, host);
      if (listActionIsCurrent(context)) {
        const restoreFocus = document.activeElement === document.body || document.activeElement === trigger;
        trigger.disabled = false;
        if (restoreFocus && trigger.isConnected) trigger.focus({preventScroll:true});
        renderList(result);
      }
      await refreshProjects(project);
    }
  } catch (error) {
    if (listActionIsCurrent(context)) toast(error.message, true);
  } finally {
    listActionBusy = false;
    trigger.disabled = false;
  }
}
listActionMenu.addEventListener("click", event => {
  const button = event.target.closest("[data-list-action]");
  if (button && !button.disabled && listActionContext) runListAction(button.dataset.listAction, listActionContext);
});
listActionMenu.addEventListener("keydown", event => {
  const items = $$("button:not(:disabled)", listActionMenu);
  const index = items.indexOf(document.activeElement);
  if (event.key === "Escape" || event.key === "Tab") {
    if (event.key === "Escape") event.preventDefault();
    closeListActions(true);
  } else if (["ArrowDown", "ArrowUp", "Home", "End"].includes(event.key)) {
    event.preventDefault();
    items[event.key === "Home" ? 0 : event.key === "End" ? items.length - 1 : (index + (event.key === "ArrowDown" ? 1 : items.length - 1)) % items.length].focus({preventScroll:true});
  } else if (event.key.length === 1 && !event.metaKey && !event.ctrlKey && !event.altKey) {
    const next = [...items.slice(index + 1), ...items.slice(0, index + 1)].find(item => item.textContent.trim().toLowerCase().startsWith(event.key.toLowerCase()));
    if (next) { event.preventDefault(); next.focus({preventScroll:true}); }
  }
  event.stopPropagation();
});
$("#issue-list").addEventListener("contextmenu", event => {
  const row = event.target.closest(".issue-row");
  if (!row || event.shiftKey || event.target.closest("a:not(.issue-title)")) return;
  event.preventDefault();
  openListActions($("[data-list-actions]", row), {x:event.clientX, y:event.clientY});
});
$("#issue-list").addEventListener("keydown", event => {
  if (event.key !== "ContextMenu" && !(event.shiftKey && event.key === "F10")) return;
  const row = event.target.closest(".issue-row");
  if (!row) return;
  event.preventDefault();
  openListActions($("[data-list-actions]", row));
});
document.addEventListener("pointerdown", event => {
  if (!listActionMenu.contains(event.target) && !event.target.closest("[data-list-actions]")) closeListActions();
});
window.addEventListener("resize", () => closeListActions(true));
window.addEventListener("scroll", event => { if (!listActionMenu.contains(event.target)) closeListActions(true); }, true);
function prStatus(pr, label = false) {
  const status = ["open", "closed", "merged"].includes(pr.status) ? pr.status : "unknown";
  // Allow the normal refresh interval plus two minutes for the bounded queue.
  const staleAfter = (status === "closed" ? 32 : 7) * 60_000;
  const stale = status !== "merged" && (!!pr.error || (pr.checked_at && Date.now() - pr.checked_at > staleAfter));
  const name = {open:"Open",closed:"Closed without merge",merged:"Merged",unknown:"Status pending"}[status];
  const title = name + (stale ? " · Update delayed" : "") + (pr.checked_at ? " · Checked " + new Date(pr.checked_at).toLocaleString() : "");
  return `<span class="pr-status pr-status-${status}${stale ? " pr-status-stale" : ""}" role="img" aria-label="${esc(title)}" title="${esc(title)}">${icon(stale ? "clock" : {open:"pull-request",closed:"pr-closed",merged:"pr-merged",unknown:"clock"}[status])}${label ? `<span>${esc(name)}${stale ? " · Update delayed" : ""}</span>` : ""}</span>`;
}
function pendingReviewLinks(url, issue) {
  return HeyBossUI.pendingReviewLinks(url, model.project.id, model.route.host, model.pendingReviews, issue);
}
function listPullRequests(issue) {
  const links = (issue.pull_requests || []).filter(pr => !["prerequisite", "supporting-evidence"].includes(pr.purpose));
  const asana = links.filter(pr => /^https?:\/\/app\.asana\.com(?:[/:?#]|$)/i.test(pr.url));
  return links.map((pr) => {
      let title = pr.url;
      try {
        const url = new URL(pr.url),
          match = url.pathname.match(/^\/([^/]+)\/([^/]+)\/pull\/(\d+)\/?$/);
        if (url.hostname === "app.asana.com") {
          if (pr !== asana[0]) return "";
          const tasks = asana.map((task, index) => `<a href="${esc(task.url)}" target="_blank" rel="noopener noreferrer" title="${esc(task.url)}" aria-label="Open ${asana.length > 1 ? `task ${index + 1} in ` : "in "}Asana">${asana.length > 1 ? index + 1 : "Asana"}</a>`).join(" ");
          return `<span class="issue-pr-link">${asana.length > 1 ? "Asana " : ""}${tasks}</span>`;
        }
        title = match
          ? `#${match[3]}`
          : `${url.host}${url.pathname}${url.search}`;
      } catch {
        /* Keep old attached links readable if URL parsing fails. */
      }
      const purpose = prPurposeLabel(pr.purpose);
      const classified = purpose !== PR_PURPOSES.unspecified;
      const statusLabel = {open:"Open",closed:"Closed without merge",merged:"Merged"}[pr.status];
      const suffix = (classified ? ` · ${purpose}` : "") + (statusLabel ? ` · ${statusLabel}` : "");
      return `<a class="issue-pr-link" href="${esc(pr.url)}" target="_blank" rel="noopener noreferrer" title="${esc(pr.url)}${suffix}" aria-label="Open pull request ${esc(title)}${suffix}">${prStatus(pr)}<span class="pr-link-title">${esc(title)}</span>${classified ? `<span class="pr-purpose-label">${purpose}</span>` : ""}</a>${pendingReviewLinks(pr.url, issue.number)}`;
    })
    .join("");
}
function commitReviewUrl(c, issue) {
  return c.review_available ? `/commit-review?${new URLSearchParams({project:model.project.id,issue:issue.number,commit:c.sha,...(model.route.host?{host:model.route.host}:{})})}` : null;
}
function listCommits(issue) {
  const commits = issue.commits || [];
  if (!commits.length) return "";
  const c = commits[commits.length - 1];
  const short = c.short_sha || (c.sha || "").slice(0, 7);
  const label = c.title ? `${short} · ${c.title}` : short;
  const review = commitReviewUrl(c, issue);
  const more = commits.length > 1 ? `<a class="issue-pr-link issue-commits-more" data-issue="${issue.number}" href="${esc(routeHash({ ...model.route, issue: issue.number }))}" aria-label="View all ${commits.length} commits for issue #${issue.number}">+${commits.length - 1} more</a>` : "";
  return `<span class="issue-commits-summary"><span class="issue-commit-chip"><a class="issue-pr-link issue-commit-link" href="${esc(review || c.url)}" ${review ? 'data-review-preview aria-haspopup="dialog"' : 'target="_blank" rel="noopener noreferrer"'} title="${esc(label)}" aria-label="Open commit ${esc(label)}">${icon("code")}<span class="pr-link-title">${esc(short)}</span></a></span>${more}</span>`;
}
function renderList(result) {
  if (model.orderDragging) return;
  closeAssignmentCard();
  closeListActions();
  const creation = model.creation;
  const createdHere =
    creation &&
    creation.project === model.project.id &&
    creation.host === model.route.host;
  if (
    createdHere &&
    creation.reveal &&
    !creation.filtersChecked &&
    !result.issues.some((issue) => issue.number === creation.number && IssueFilters.matches(issue, model.route))
  ) {
    creation.filtersChecked = true;
    navigate({ state: "open", ...IssueFilters.empty }, true);
    return;
  }
  const listContext = JSON.stringify([model.project.id, model.route.host]);
  const focused = document.activeElement;
  const focusedPage = focused?.closest("#list-view .list-pagination") ? focused.getAttribute("aria-label") : null;
  const focusedRow = focused?.closest("#issue-list .issue-row");
  const savedFocus =
    focusedRow && model.listContext === listContext
      ? {
          number: focusedRow.dataset.issueNumber,
          tag: focused.tagName,
          href: focused.getAttribute("href"),
          move: focused.dataset.moveIssue,
          actions: focused.dataset.listActions,
          progress: focused.classList.contains("issue-progress"),
          top: focused.getBoundingClientRect().top,
        }
      : null;
  model.listContext = listContext;
  model.orderVersion = result.order_version;
  model.creators = [...new Map(result.issues.filter(i => i.created_by).map(i => [i.created_by, HeyBossOrigin.creator(i, actorName)]))]
    .sort((a,b) => a[1].localeCompare(b[1]) || a[0].localeCompare(b[0]));
  model.drafts_enabled = result.drafts_enabled;
  if (result.assignment_machines) model.assignmentMachines = result.assignment_machines;
  model.deletedLabels = model.route.state === "deleted" ? [...new Set(result.issues.flatMap(i => i.labels))] : [];
  model.savedFilters = result.saved_filters || [];
  IssueFilters.render();
  model.pendingReviews = result.pending_reviews;
  model.signature = JSON.stringify([result.issues, result.pending_reviews, result.saved_filters]);
  renderSearchStatus(result.search);
  // The list API returns the complete set (all:true); filter before rendering and counting.
  result = {...result, issues:result.issues.filter(issue => IssueFilters.matches(issue, model.route))};
  const createdIndex = createdHere && creation.reveal ? result.issues.findIndex(issue => issue.number === creation.number) : -1;
  const requestedPage = createdIndex < 0 ? model.route.page : Math.floor(createdIndex / HeyBossPagination.size) + 1;
  const page = HeyBossPagination.page(result.issues, requestedPage);
  $("#issue-filter-count").textContent = `${page.total.toLocaleString()} ${page.total === 1 ? "issue" : "issues"}`;
  if (model.route.page !== page.current) {
    model.route.page = page.current;
    history.replaceState(null, "", routeHash(model.route));
  }
  result.issues = page.items;
  model.issues = page.items;
  const pagination = HeyBossUI.pagination(page, "issues", target => routeHash({...model.route, page:target}));
  $("#issue-pagination-top").innerHTML = pagination;
  $("#issue-pagination-bottom").innerHTML = pagination;
  if (focusedPage) {
    const control = $$("#list-view .list-pagination a").find(link => link.getAttribute("aria-label") === focusedPage);
    (control || $("#issue-pagination-top .list-pagination") || $("#issue-search"))?.focus({preventScroll:true});
  }
  $("#issue-list").classList.toggle("large-list", result.issues.length > 300);
  $("#issue-list").classList.toggle("search-results", !!model.route.search);
  $("#issue-list").innerHTML = result.issues.length
    ? result.issues
        .map(
          (i) =>
            `<article class="issue-row" data-issue-number="${i.number}">${model.route.search ? "" : `<button type="button" class="issue-order-handle" aria-keyshortcuts="ArrowUp ArrowDown" data-move-issue="${i.number}" aria-label="Reorder issue #${i.number}: ${esc(i.title)}" title="Drag to reorder. Use ↑ or ↓ when focused.">${icon("grip")}</button>`}<span ${i.state === "blocked" && !i.deleted_at ? `role="img" aria-label="${IssueBlockers.description(i)}" title="${IssueBlockers.description(i)}"` : ""} class="issue-state ${IssueBlockers.kind(i) === "hold" ? "on-hold " : ""}${i.deleted_at ? "deleted" : i.state === "open" && i.draft ? "draft" : i.state}">${icon(i.deleted_at ? "trash" : i.state === "ready" ? "pull-request" : i.state === "blocked" ? "blocked" : i.state === "closed" ? "closed" : i.draft ? "edit" : "issue")}</span><div class="issue-row-main"><div class="issue-title-line"><a class="issue-title" data-issue="${i.number}" href="${esc(routeHash({ ...model.route, issue: i.number }))}">${esc(i.title)}</a>${i.draft ? `<a class="list-label-filter" href="${esc(routeHash({ ...model.route, issue: null, draft: "1" }))}" aria-label="Filter by draft issues" title="Agents skip drafts until they are marked ready"><span class="draft-badge">Draft</span></a>` : ""}${i.labels.map(listLabel).join("")}</div><div class="issue-meta"><span class="issue-number">#${i.number}</span>${HeyBossStatus.list(i)}<span class="issue-authorship">${i.state === "closed" ? `closed ${i.closed_at ? `<a class="issue-time-link" data-issue="${i.number}" href="${esc(routeHash({ ...model.route, issue: i.number }))}" aria-label="Open issue #${i.number}, closed ${esc(new Date(i.closed_at).toLocaleString())}">${date(i.closed_at)}</a>` : ""}${i.closed_by ? ` by ${esc(actorName(i.closed_by))}` : ""}` : `opened ${date(i.created_at)} by ${listAuthor(i)}`}</span>${agentLaunchCount(i)}${listPullRequests(i)}${listCommits(i)}${IssueSubtasks.list(i)}${IssueBlockers.list(i)}</div>${i.match ? `<p class="issue-match"><span>${esc(i.match.field)}${i.match.kind === "semantic" ? " · related meaning" : ""}</span> ${esc(i.match.excerpt)}</p>` : ""}</div><div class="issue-row-end">${listAssignment(i)}${i.comment_count ? `<span class="comment-count" title="${commentCount(i.comment_count)}">${icon("comment")}${i.comment_count}</span>` : ""}${listActionTrigger(i)}</div></article>`,
        )
        .join("")
    : emptyState();
  for (const row of $$("#issue-list > .issue-row")) {
    const meta = $(".issue-meta", row);
    const reviews = [...$$(".issue-commit-link[data-review-preview]", meta), ...$$(":scope > a[data-review-preview]", meta)];
    if (!reviews.length) continue;
    const actions = document.createElement("span");
    actions.className = "issue-review-actions";
    for (const link of reviews) {
      link.title ||= link.getAttribute("aria-label");
      if (!$("svg", link)) link.innerHTML = `${icon("review")}<span class="pr-link-title">${link.innerHTML}</span>`;
      actions.append(link);
    }
    $(".issue-row-end", row).prepend(actions);
    $$(".issue-commit-chip:empty", meta).forEach(chip => chip.remove());
    $$(".issue-commits-summary:empty", meta).forEach(summary => summary.remove());
  }
  $("#list-footer").hidden = !result.issues.length || page.pages > 1;
  $("#list-summary").textContent = result.issues.length
    ? `${result.issues.length} ${result.issues.length === 1 ? "issue" : "issues"}`
    : "No issues";
  $("#issue-list").removeAttribute("aria-busy");
  if (savedFocus && !$("#list-view").hidden) {
    const row = $(
      `[data-issue-number="${CSS.escape(savedFocus.number)}"]`,
      $("#issue-list"),
    );
    const control = row &&
      $$("a, button, .issue-progress", row).find((el) =>
        savedFocus.progress
          ? el.classList.contains("issue-progress")
          : savedFocus.actions
          ? el.dataset.listActions === savedFocus.actions
          : savedFocus.move
          ? el.dataset.moveIssue === savedFocus.move
          : el.tagName === savedFocus.tag &&
            el.getAttribute("href") === savedFocus.href,
      );
    const target = control || row?.querySelector(".issue-title");
    if (target) {
      target.focus({ preventScroll: true });
      window.scrollBy({
        top: target.getBoundingClientRect().top - savedFocus.top,
        behavior: "instant",
      });
    } else $("#issue-search").focus();
  }
  if (createdHere) {
    const row = $(`[data-issue-number="${creation.number}"]`, $("#issue-list"));
    if (row) {
      row.classList.add("issue-created");
      if (creation.reveal) {
        creation.reveal = false;
        row.querySelector(".issue-order-handle, .issue-title")?.focus({ preventScroll: true });
        row.scrollIntoView({ block: "nearest" });
      }
      if (!creation.timer)
        creation.timer = setTimeout(() => {
          if (model.creation !== creation) return;
          model.creation = null;
          $$(".issue-created").forEach((el) =>
            el.classList.remove("issue-created"),
          );
        }, 4000);
    }
  }
}
$("#issue-list").onclick = (e) => {
  const trigger = e.target.closest("[data-list-actions]");
  if (trigger) {
    if (listActionContext?.trigger === trigger) closeListActions(true);
    else openListActions(trigger);
    return;
  }
  const empty = e.target.closest("[data-empty]");
  if (empty?.dataset.empty === "create") openEditor();
  if (empty?.dataset.empty === "clear")
    navigate(IssueFilters.empty);
};
let prefetchTimer;
$("#issue-list").addEventListener("pointerover", (e) => {
  const link = e.target.closest("[data-issue]");
  if (!link) return;
  clearTimeout(prefetchTimer);
  const project = model.project.id,
    number = Number(link.dataset.issue),
    host = model.route.host,
    key = detailKey(project,number,host);
  if (detailCache.has(key)) return;
  prefetchTimer = setTimeout(
    () =>
      api({ action: "view", number }, project, null, host)
        .then((value) => {
          if (detailCache.size > 40) detailCache.clear();
          detailCache.set(key, { value, at: Date.now() });
        })
        .catch(() => {}),
    100,
  );
});
$("#issue-search").oninput = () => {
  clearTimeout(searchTimer);
  searchTimer = setTimeout(
    () => navigate({ search: $("#issue-search").value }, true),
    160,
  );
};
IssueFilters.init();
$$('[role="tab"][data-state]').forEach(
  (b) => (b.onclick = () => navigate({ state: b.dataset.state, states: "", blocked: "", search: $("#issue-search").value })),
);
$("#refresh").onclick = () => refresh(false);
async function refreshProjects(project = model.project.id) {
  const result = await api(
    { action: "projects", include_hidden: true },
    project,
  );
  model.projects = result.projects;
  if (model.project.id !== project) return;
  model.labels = result.labels;
  model.assignees = result.assignees || [];
  model.project = currentProject();
  updateHeader();
  if (!$("#project-menu").hidden) projectOptions();
}
async function renderRoute() {
  IssueFilters.close();
  closeAssignmentCard();
  closeListActions();
  closeIssueTagPicker();
  const sequence = ++model.sequence;
  model.deletedLabels = [];
  const previous = model.project?.id;
  model.route = parseRoute();
  if (previous !== model.route.project || model.activeHost !== model.route.host) {
    model.creators = [];
    model.savedFilters = [];
  }
  model.project = currentProject();
  if (model.project?.id) model.route.project = model.project.id;
  updateAppNavigation();
  projectOptions();
  $("#inbox-view").hidden = model.route.view !== "inbox";
  $(".project-control").hidden = false;
  if (model.route.view === "inbox") {
    closeProjectMenu();
    model.detail = null;
    $("#detail-view").replaceChildren();
    for (const selector of [
      "#list-view",
      "#detail-view",
      "#issue-heading",
      "#hidden-project-banner",
      "#paused-project-banner",
    ])
      $(selector).hidden = true;
    await renderInboxRoute(sequence);
    return;
  }
  if (model.activeHost !== model.route.host) {
    try {
      const projects = await api(
        { action: "projects", include_hidden: true },
        model.route.project,
        null,
        model.route.host || null,
      );
      if (sequence !== model.sequence) return;
      model.projects = projects.projects;
      model.activeHost = model.route.host;
      model.labels = projects.labels;
      model.assignees = projects.assignees || [];
      detailCache.clear();
    } catch (error) {
      toast(error.message, true);
      return;
    }
  }
  clearTimeout(searchTimer);
  $("#issue-search").value = model.route.search;
  model.project = currentProject();
  model.detail = null;
  model.signature = "";
  updateHeader();
  const detail = !!model.route.issue;
  $("#list-view").hidden = detail;
  $("#detail-view").hidden = !detail;
  if (!detail) $("#detail-view").replaceChildren();
  $("#issue-heading").hidden = detail;
  $("#issue-heading").classList.toggle("detail-page", detail);
  if (previous !== model.project.id) {
    model.labels = [];
    model.assignees = [];
    $("#issue-list").innerHTML =
      '<div class="loading-state"><span class="spinner"></span>Loading issues…</div>';
    refreshProjects(model.project.id).catch((e) => toast(e.message, true));
  }
  if (detail) {
    const key = detailKey(model.project.id,model.route.issue);
    const cached = detailCache.get(key);
    if (cached && Date.now() - cached.at < 30000) renderDetail(cached.value);
    else if ($("#detail-view").dataset.htmlIssueKey !== key || !$("#issue-description-body"))
      $("#detail-view").innerHTML =
        '<div class="loading-state"><span class="spinner"></span>Opening issue…</div>';
    try {
      const value = await api({ action: "view", number: model.route.issue });
      if (sequence !== model.sequence) return;
      // A just-saved tunnel response can be ahead of this companion's replica.
      if (cached && value.issue.version < cached.value.issue.version) return;
      detailCache.set(key, { value, at: Date.now() });
      if (!cached || Date.now() - cached.at >= 30000 || JSON.stringify(cached.value.issue) !== JSON.stringify(value.issue) || IssueSubtasks.signature(cached.value) !== IssueSubtasks.signature(value)) {
        refreshDetail(value);
      }
    } catch (e) {
      if (sequence !== model.sequence) return;
      $("#detail-view").innerHTML =
        `<button class="back-link" data-back>${icon("arrow-left")}All issues</button><div class="empty-state"><div class="empty-icon">${icon("issue")}</div><h2>Unable to open this issue</h2><p>${esc(e.message)}</p><button class="button" data-retry>Try again</button></div>`;
    }
  } else {
    $("#issue-pagination-top").replaceChildren();
    $("#issue-pagination-bottom").replaceChildren();
    $("#list-footer").hidden = true;
    try {
      const operation = listOperation(false);
      const result = await api(operation);
      if (sequence !== model.sequence) return;
      renderList(result);
      if (operation.action === "search" && result.search?.enabled) {
        renderSearchStatus(result.search, true);
        await refineSearch(sequence, operation);
      }
    } catch (e) {
      if (sequence !== model.sequence) return;
      $("#issue-list").innerHTML =
        `<div class="empty-state"><div class="empty-icon">${icon("issue")}</div><h2>Issues are unavailable</h2><p>${esc(e.message)}</p><button class="button" id="retry-list">Try again</button></div>`;
      $("#retry-list").onclick = () => refresh(false);
    }
  }
}
async function refresh(quiet = true) {
  if (model.route.view === "inbox") {
    await refreshInbox(quiet);
    return;
  }
  if (
    model.orderDragging ||
    model.orderSaving ||
    assignmentCardContext ||
    listActionContext ||
    listActionBusy ||
    model.polling ||
    model.searchRefining === model.sequence ||
    !model.csrf ||
    document.hidden ||
    $("#editor-dialog").open ||
    $("#confirm-dialog").open ||
    $("#transfer-dialog").open ||
    $("#review-preview").open ||
    !!$(".issue-overflow[open], [data-change-assignment][aria-expanded=true]")
  )
    return;
  model.polling = true;
  const sequence = model.sequence,
    project = model.project.id;
  $("#refresh").classList.add("busy");
  try {
    const [projects, result] = await Promise.all([
      api({ action: "projects", include_hidden: true }, project),
      api(
        model.route.issue
          ? { action: "view", number: model.route.issue }
          : listOperation(),
        project,
      ),
    ]);
    if (sequence !== model.sequence || model.orderDragging || model.orderSaving || assignmentCardContext || listActionContext || listActionBusy)
      return;
    $$("time[datetime]:not([data-absolute])").forEach((time) => {
      const text = relative(Date.parse(time.dateTime));
      if (time.textContent !== text) time.textContent = text;
    });
    model.projects = projects.projects;
    model.labels = projects.labels;
    model.assignees = projects.assignees || [];
    model.project = currentProject();
    updateHeader();
    if (!$("#project-menu").hidden) projectOptions();
    if (model.route.issue) {
      model.orderVersion = result.order_version ?? model.orderVersion;
      if (model.detail && result.issue.version < model.detail.issue.version) return;
      if (model.detail && result.issue.agent_launch_count !== model.detail.issue.agent_launch_count) {
        model.detail.issue.agent_launch_count = result.issue.agent_launch_count;
        detailCache.delete(detailKey(project, result.issue.number));
        const badge = $(".sidebar .agent-launch-count");
        if (badge) {
          const count = result.issue.agent_launch_count || 0;
          const label = `${count} agent ${count === 1 ? "launch" : "launches"}`;
          $("span", badge).textContent = label;
          badge.setAttribute("aria-label", `${label}. ${$(".agent-launch-help", badge).textContent}`);
        }
      }
      if (model.detail) {
        const changed = JSON.stringify(result.issue.status) !== JSON.stringify(model.detail.issue.status) || result.issue.assignee !== model.detail.issue.assignee;
        if (changed) {
          if (updateIssueProgress?.(result.issue) === "remount") mountIssueProgress(result.issue);
          model.detail.issue.status = result.issue.status;
          detailCache.delete(detailKey(project, result.issue.number));
        }
      }
      // Watcher telemetry changes independently of issue versions. Refresh only
      // its sidebar so background polls never replace a comment draft.
      if (model.detail && result.issue.version === model.detail.issue.version &&
          JSON.stringify(result.issue.assignment) === JSON.stringify(model.detail.issue.assignment)) {
        const overview = $(".github-fetch-overview");
        const html = IssueAssignments.fetchOverview(result.issue, pendingReviewLinks);
        if (overview && !overview.contains(document.activeElement)) {
          const template = document.createElement("template");
          template.innerHTML = html;
          if (!overview.isEqualNode(template.content.firstElementChild)) overview.replaceWith(template.content);
        }
        if (JSON.stringify(result.issue.github_status) !== JSON.stringify(model.detail.issue.github_status)) {
          const status = $(".github-watch-status");
          if (status) status.outerHTML = IssueAssignments.status(result.issue, {icon, pendingReviewLinks});
          model.detail.issue.github_status = result.issue.github_status;
          detailCache.delete(detailKey(project, result.issue.number));
        }
      }
      if (
        model.detail &&
        (result.boss?.name !== model.detail.boss?.name || result.prs_enabled !== model.detail.prs_enabled || JSON.stringify(result.actor_models) !== JSON.stringify(model.detail.actor_models) || JSON.stringify(result.issue.github_status) !== JSON.stringify(model.detail.issue.github_status) || JSON.stringify(result.issue.assignment) !== JSON.stringify(model.detail.issue.assignment) || JSON.stringify(result.issue.pull_requests) !== JSON.stringify(model.detail.issue.pull_requests) || JSON.stringify(result.issue.commits) !== JSON.stringify(model.detail.issue.commits) || result.issue.version !== model.detail.issue.version || result.comment_count !== model.detail.comment_count || allocationSignature(result) !== allocationSignature(model.detail) || JSON.stringify(result.pending_reviews) !== JSON.stringify(model.detail.pending_reviews) || JSON.stringify(result.code_reviews) !== JSON.stringify(model.detail.code_reviews) || JSON.stringify(result.artifacts) !== JSON.stringify(model.detail.artifacts) || IssueSubtasks.signature(result) !== IssueSubtasks.signature(model.detail))
      ) {
        // Let an open editor or pending submission finish before replacing its controls.
        if (quiet && $("dialog[open], .issue-overflow[open], .pr-add[open], #issue-tag-picker, .artifact-attachment-picker, #issue-attachments[data-busy=true], #comment-body[readonly]")) return;
        detailCache.set(detailKey(project, result.issue.number), {value:result, at:Date.now()});
        refreshDetail(result);
      }
    } else {
      model.orderVersion = result.order_version;
      model.drafts_enabled = result.drafts_enabled;
      if (JSON.stringify([result.issues, result.pending_reviews, result.saved_filters]) !== model.signature) renderList(result);
      else renderSearchStatus(result.search);
    }
    connection(true);
    if (!quiet) toast("Up to date");
  } catch (e) {
    connection(false);
    if (!quiet) toast(e.message, true);
  } finally {
    model.polling = false;
    $("#refresh").classList.remove("busy");
  }
}
function detailKey(project, number, host = model.route.host) {
  return JSON.stringify([host || model.defaultHost || "",project,number]);
}
function draftKey(kind, project, number = "new", host = model.route.host) {
  const scope = host && host !== model.defaultHost ? `:host:${encodeURIComponent(host)}` : "";
  return `hey-boss-issues:${kind}:${project}:${number}${scope}`;
}
function saveComment() {
  if (!model.detail) return;
  const input = $("#comment-body");
  if (input)
    storage.set(
      draftKey("comment", model.project.id, model.detail.issue.number, model.activeHost ?? model.route.host),
      input.value,
    );
}
function mountIssueReviews(value) {
  const root = $("#issue-reviews"), project = model.project.id, host = model.route.host;
  const issue = value.issue, linked = value.code_reviews || [];
  root.hidden = !value.code_reviews_enabled && !linked.length;
  if (root.hidden) return;
  const status = HeyBossUI.codeReviewStage;
  root.innerHTML = `<h2 class="side-heading">Code reviews</h2><ul class="artifact-attachment-list">${linked.map(r => {
    const query = new URLSearchParams({project,review:r.id,issue:issue.number,...(host ? {host} : {})});
    const receipt = r.stage === "published" && r.receipt.startsWith("https://" + project + "/pull/" + r.number + "#");
    return `<li><div><a data-review-preview aria-haspopup="dialog" href="/code-review#${esc(query.toString())}">${icon("pull-request")}<span>#${r.number} · ${esc(r.title)}</span></a><small>${receipt ? `<a href="${esc(r.receipt)}" target="_blank" rel="noopener noreferrer">Published on GitHub ↗</a>` : esc(status[r.stage] || r.stage)}</small></div>${issue.deleted_at ? "" : `<button data-unlink="${r.id}" aria-label="Unlink review for PR #${r.number}">${icon("x")}</button>`}</li>`;
  }).join("")}</ul>${value.code_reviews_enabled && !issue.deleted_at ? '<button class="artifact-text-button" data-attach>Attach review</button>' : ""}<div data-picker></div><p role="alert" hidden></p>`;
  const report = err => { const alert = root.querySelector("[role=alert]"); alert.hidden=false; alert.textContent=err.message; };
  async function change(command,id) {
    const result = await mutate({action:"code_review",operation:{command,id,issue:issue.number}}, project, host);
    if (!root.isConnected) return;
    value.code_reviews = result.code_reviews;
    mountIssueReviews(value);
  }
  for (const button of root.querySelectorAll("[data-unlink]"))
    button.onclick = () => change("unlink",Number(button.dataset.unlink)).catch(report);
  const attach = root.querySelector("[data-attach]");
  if (attach) attach.onclick = async () => {
    attach.disabled = true;
    try {
      const result = await api({action:"code_review",operation:{command:"list"}},project,null,host);
      if (!root.isConnected) return;
      const choices = result.reviews.filter(r => !linked.some(l => l.id === r.id));
      const box = root.querySelector("[data-picker]");
      if (!choices.length) { box.textContent = "No reviews available to attach."; return; }
      attach.hidden = true;
      box.innerHTML = '<form class="artifact-attachment-picker"><select aria-label="Review to attach"></select><div><button class="button" type="submit">Attach</button><button class="artifact-text-button" type="button">Cancel</button></div></form>';
      const select = box.querySelector("select");
      for (const r of choices) select.add(new Option(`#${r.number} · ${r.title} · ${r.head.slice(0,8)} · ${status[r.stage]}`,r.id));
      box.querySelector("[type=button]").onclick = () => { box.replaceChildren(); attach.hidden=false; attach.focus(); };
      box.querySelector("form").onsubmit = e => {e.preventDefault(); change("link",Number(select.value)).catch(report);};
      select.focus();
    } catch(err) { report(err); } finally { attach.disabled = false; }
  };
}

function refreshDetail(value) {
  const input = $("#comment-body");
  const focus = document.activeElement;
  const previewing = input?.hidden;
  const selection = input && [input, $("#comment-preview"), $("#comment-write")].includes(focus)
    ? {id:focus.id, start:input.selectionStart, end:input.selectionEnd, direction:input.selectionDirection, top:focus.getBoundingClientRect().top} : null;
  saveComment();
  renderDetail(value);
  const next = $("#comment-body");
  if (!next) return;
  if (previewing) preview("comment", true);
  if (selection) {
    const target = document.getElementById(selection.id);
    target.focus({preventScroll:true});
    next.setSelectionRange(selection.start, selection.end, selection.direction);
    window.scrollBy(0, target.getBoundingClientRect().top - selection.top);
  }
}
function agentLaunchCount(issue, showZero = false) {
  const count = issue.agent_launch_count || 0;
  if (!count && !showZero) return "";
  const label = `${count} agent ${count === 1 ? "launch" : "launches"}`;
  const help = "Worker runs that reached model activity, including retries and resumed sessions. Reservations and failed starts are excluded; failures after model activity still count. This is a count, not a limit.";
  return `<span class="agent-launch-count" tabindex="0" aria-label="${label}. ${help}">${icon("refresh")}<span>${label}</span><span class="agent-launch-help" aria-hidden="true">${help}</span></span>${count ? `<a class="list-agent-trace" href="/agents/session#${esc(new URLSearchParams({project:model.project.id,issue:issue.number}).toString())}" title="Open latest agent conversation" aria-label="Open latest agent conversation for issue #${issue.number}">${icon("comment")}</a>` : ""}`;
}

function positionLaunchHelp(badge) {
  const help = $(".agent-launch-help", badge);
  badge.classList.remove("launch-help-below");
  const bounds = badge.getBoundingClientRect();
  help.style.left = `${Math.max(16, Math.min(bounds.left, innerWidth - help.offsetWidth - 16)) - bounds.left}px`;
  const panel = badge.closest(".issue-panel");
  if (help.getBoundingClientRect().top < Math.max(16, panel?.getBoundingClientRect().top || 0)) badge.classList.add("launch-help-below");
}
for (const type of ["pointerover", "focusin"]) document.addEventListener(type, event => {
  const badge = event.target.closest(".agent-launch-count");
  if (badge && !badge.contains(event.relatedTarget)) {
    badge.classList.remove("launch-help-dismissed");
    positionLaunchHelp(badge);
  }
});
window.addEventListener("resize", () => $$(".agent-launch-count:hover, .agent-launch-count:focus").forEach(positionLaunchHelp));
document.addEventListener("keydown", event => {
  if (event.key !== "Escape") return;
  const badges = $$(".agent-launch-count:hover, .agent-launch-count:focus");
  if (!badges.length) return;
  badges.forEach(badge => badge.classList.add("launch-help-dismissed"));
  event.preventDefault();
  event.stopImmediatePropagation();
}, true);


function commentCount(count, more = false) {
  return `${count}${more ? "+" : ""} comment${count === 1 && !more ? "" : "s"}`;
}

function renderIssueComment(comment, deleted) {
  const header = `${avatar(comment.author)}<strong>${esc(actorName(comment.author, comment.actor_model))}</strong><span>commented ${date(comment.created_at)}</span>`;
  const action = deleted ? "" : `<button type="button" class="comment-resolve" data-resolve-comment="${comment.id}" data-resolved="${!comment.resolved}" aria-label="${comment.resolved ? "Unresolve" : "Resolve"} comment ${comment.id}">${comment.resolved ? "Unresolve" : "Resolve"}</button>`;
  const body = `<div class="comment-body markdown">${comment.body_html}</div>`;
  if (comment.resolved) {
    return `<article class="comment-card resolved-comment" data-comment-id="${comment.id}"><div class="resolved-comment-heading"><span>Resolved</span>${action}</div><details><summary class="comment-header">${header}<span class="resolved-comment-hint">Show comment</span></summary>${body}</details></article>`;
  }
  return `<article class="comment-card" data-comment-id="${comment.id}"><div class="comment-header">${header}${action}</div>${body}</article>`;
}
async function resolveComment(button) {
  const project = model.project.id, number = model.detail.issue.number, host = model.route.host;
  const commentId = Number(button.dataset.resolveComment), resolved = button.dataset.resolved === "true";
  button.disabled = true;
  saveComment();
  try {
    const result = await mutate({action: "resolve_comment", number, comment_id: commentId, resolved}, project, host);
    if (model.project.id !== project || model.route.issue !== number || model.route.host !== host) return;
    // Update just this card: preserve the draft, preview, activity and scroll.
    const comment = model.detail.comments.find((c) => c.id === commentId);
    comment.resolved = resolved;
    model.detail.issue = {...model.detail.issue, ...result.issue};
    const card = button.closest("[data-comment-id]");
    card.outerHTML = renderIssueComment(comment, false);
    const replacement = $(`[data-comment-id="${commentId}"]`);
    replacement.querySelector("[data-resolve-comment]").onclick = (event) => resolveComment(event.currentTarget);
    secureLinks();
    replacement.querySelector("summary, [data-resolve-comment]")?.focus({preventScroll: true});
    $("[data-issue-version]").textContent = `Revision ${result.issue.version}`;
  } catch (error) {
    toast(error.message, true);
    button.disabled = false;
  }
}
function draftUnavailable(issue, enabled) {
  if (["closed", "ready"].includes(issue?.state)) return "Reopen this issue before moving it to draft.";
  if (issue?.assignee) return "Unassign this issue before moving it to draft.";
  if (enabled === false) return "Drafts are disabled in project settings.";
  return "";
}
function renderReadiness(value) {
  const i = value.issue, a = value.allocation;
  if (i.deleted_at) return "";
  const state = i.state === "open" && i.draft ? "Draft" : ({open:"Open", ready:"Ready", blocked:"Blocked", closed:"Closed"}[i.state] + (i.draft ? " · Draft" : ""));
  const label = `<strong class="readiness-status">${esc(state)}</strong>`;
  if (i.job_run_id) {
    const result = /^Job (failed|cancelled|succeeded|running|pending)\b/.exec(i.status?.comment || "")?.[1];
    const status = result ? result[0].toUpperCase() + result.slice(1) : i.state === "closed" ? "Succeeded" : i.assignee && !i.assignee.startsWith("job:") ? "Running" : "Pending";
    return `<div class="side-section issue-readiness"><h2 class="side-heading">Issue state</h2>${label}<p>Scheduled job · ${esc(status)}</p><p>This execution runs independently of worker slots. Its result stays linked to the job’s history.</p>${readyAction(i)}</div>`;
  }
  if (i.attempt_hold) return `<div class="side-section issue-readiness"><h2 class="side-heading">Issue state</h2>${label}<p>Attempt protected · pickup paused. The original attempt must be reconciled on ${esc(i.attempt_hold.host)} before another agent can start.</p></div>`;

  const expired = a?.reason === "allocation_expired";
  const reserved = !!a?.reserved_machine && !expired && i.state !== "closed";
  const missing = a?.role === "agent" && !a.reserved_machine;
  const reason = draftUnavailable(i, value.drafts_enabled);
  const readyHelp = "Ready issues remain eligible for agent pickup when unassigned.";
  const note = i.state === "closed" ? "" : i.draft ? "Draft status pauses agent pickup, including after a Ready handoff." : i.state === "blocked" ? "Agent pickup is paused until the issue is unblocked." : readyHelp;
  const draftHelp = value.drafts_enabled !== false && !i.draft && ["open", "blocked"].includes(i.state) ? "Moving to draft pauses agent pickup." : "";
  const allocationHelp = expired ? "The worker reservation expired." : reserved ? "An unclaimed reservation expires after 15 minutes for startup, then at the worker’s claim deadline." : missing && !i.assignee && i.state === "open" ? "This replica has no allocation. Check the supervisor for a newer reservation." : "";
  const info = [draftHelp, note, allocationHelp].filter(Boolean).join(" ");
  const allocation = expired ? "Reservation expired" : reserved ? "Reserved" : missing && !i.assignee && i.state === "open" ? "Waiting for supervisor" : "";
  return `<div class="side-section issue-readiness"><h2 class="side-heading">Issue state${info ? HeyBossUI.infoTip("readiness-help", "About issue state", info) : ""}</h2>${label}${allocation ? `<p>${esc(allocation)}</p>` : ""}<div class="state-actions">${readyAction(i)}${value.drafts_enabled === false || (i.draft && i.state !== "blocked") || i.state === "closed" || i.assignee ? "" : `<button type="button" class="button" data-draft-action="draft" ${info ? 'aria-describedby="readiness-help"' : ""} ${reason ? "disabled" : ""}>${icon("edit")}Move to draft</button>`}</div></div>`;
}
function issueStateActions(issue) {
  if (issue.attempt_hold) return "";
  const reopen = issue.state !== "open";
  const clearHold = issue.state === "blocked" && issue.manual_blocked;
  let buttons = `<button type="button" class="button" data-action="${clearHold ? "clear_manual_hold" : reopen ? "reopen" : "close"}" ${reopen && issue.state !== "closed" && !clearHold && issue.blocked_by?.length ? 'disabled title="Resolve or unlink blocking issues first"' : ""}>${icon(reopen ? "issue" : "closed")}${clearHold ? "Release hold" : reopen ? "Reopen issue" : "Close issue"}</button>`;
  if (issue.state === "open") buttons += `<button type="button" class="button" data-action="block">${icon("blocked")}Block issue</button>`;
  if (issue.state === "blocked" || issue.state === "ready") buttons += `<button type="button" class="button" data-action="close">${icon("closed")}Close issue</button>`;
  return buttons;
}
function renderDraftNotice(issue) {
  if (issue.attempt_hold && !issue.deleted_at) {
    const h = issue.attempt_hold;
    return `<section class="blocked-notice on-hold attempt-notice" aria-label="Protected task attempt"><div>${icon("blocked")}</div><div><h2>Task attempt protected</h2><p>A reported process may still be running. Pickup stays paused until its terminal process, log and Git outcome are reconciled on ${esc(h.host)}.</p><details><summary>Retained attempt details</summary><dl>${[["Owner",h.owner],["Attempt",h.attempt_id],["Process",h.pid + " · " + h.process_start],["Source",h.worktree],["Branch",h.git_branch],["Log",h.log_path]].map(([label,value])=>`<div><dt>${esc(label)}</dt><dd><code>${esc(value)}</code></dd></div>`).join("")}</dl></details></div></section>`;
  }
  if (issue.draft && issue.state === "ready" && !issue.deleted_at) return `<section class="draft-notice" aria-label="Development handoff"><div class="draft-notice-icon">${icon("pull-request")}</div><div><h2>Development handoff recorded</h2><p>This source remains a draft. Workers won’t pick it up. Eligible dependents can use the attached PR; review and verification remain separate.</p></div></section>`;
  if (issue.state === "blocked" && !issue.deleted_at) return `<section class="blocked-notice ${issue.manual_blocked ? "on-hold" : ""}" aria-label="Blocked issue"><div>${icon("blocked")}</div><div><h2>${issue.manual_blocked ? "On hold" : "Waiting for dependencies"}</h2><p>${issue.manual_blocked ? "Release this hold when the blocker is resolved. Unfinished dependencies will still pause pickup." : "Workers won’t pick up this issue until its dependencies are resolved. It will resume automatically."}</p></div>${issue.manual_blocked ? `<button type="button" class="button" data-action="clear_manual_hold">${icon("refresh")}Release hold</button>` : ""}</section>`;
  if (!issue.draft || issue.deleted_at || issue.state !== "open") return "";
  return `<section class="draft-notice" aria-label="Draft readiness"><div class="draft-notice-icon">${icon("edit")}</div><div><h2>This issue is a draft</h2><p>Agents won’t pick up this issue until you mark it ready.</p>${model.detail?.prs_enabled ? "<p>A development handoff lets dependents use the attached PR while this source stays a draft.</p>" : ""}${issue.blocked_by?.length ? "<p>Unfinished blockers are kept. Marking ready will return this issue to Blocked until they’re resolved.</p>" : ""}<p id="draft-error" class="form-error" role="alert" hidden></p></div><button type="button" class="button primary" data-draft-action="ready">${icon("check")}Mark ready</button></section>`;
}
let updateIssueProgress;
function mountIssueProgress(issue) {
  const root = $(".issue-progress-card");
  const project = model.project.id, host = model.route.host;
  updateIssueProgress = root && HeyBossStatus.mount(root, issue, actorName, (offset, before) => api({action:"status_history", number:issue.number, limit:20, offset, before}, project, null, host));
}
function allocationSignature(value) {
  const a = value.allocation;
  return JSON.stringify(a && [a.role, a.reason, a.reserved_machine, a.reserved_host, a.reserved_ssh_host]);
}

function renderIssueWork(value) {
  const i = value.issue;
  const assignment=IssueAssignments.render(value,{actorName,bossName:model.boss.name,icon,pendingReviewLinks});
  return `<section class="issue-work" aria-label="Work"><h2 class="issue-section-heading">Work</h2>${assignment}${renderReadiness(value)}${IssueAssignments.status(i,{icon,pendingReviewLinks})}${renderTagSidebar(i)}${IssueBlockers.card(i)}</section>`;
}
function renderIssueContext(i) {
  const lastCommit = i.commits?.at(-1);
  const trace = traceLinkForOrigin(lastCommit?.origin, i.number, i.closed_by || lastCommit?.added_by);
  return `<details class="issue-context"><summary>Issue details</summary>${HeyBossOrigin.card(i.origin, model.project.id, actorName)}<div class="side-section"><h2 class="side-heading">Project</h2><div class="side-project">${icon("folder")}${esc(model.project.name)}</div><p>${esc(model.project.id.startsWith("local:") ? "Local directory" : model.project.id.replace(/^named:/, ""))}</p></div><div class="side-section"><h2 class="side-heading">History</h2><p>Updated ${date(i.updated_at)}</p>${i.closed_by ? `<p>Closed by ${esc(actorName(i.closed_by))}</p>` : ""}<p data-issue-version>Revision ${i.version}</p>${agentLaunchCount(i, true)}${trace ? `<p><a href="${esc(trace)}">Last agent conversation</a></p>` : ""}</div></details>`;
}
function placeIssueWork() {
  const work = $("#detail-view .issue-work"), main = $("#detail-view .detail-main"), sidebar = $("#detail-view .sidebar");
  if (!work || !main || !sidebar) return;
  const target = issuePhoneLayout.matches ? main : sidebar;
  if (work.parentElement === target) return;
  const focused = work.contains(document.activeElement) ? document.activeElement : null;
  target.insertBefore(work, issuePhoneLayout.matches ? $("#issue-attachments") : target.firstChild);
  focused?.focus({preventScroll: true});
}
function mountIssueSection(selector, name, mount) {
  try { mount(); }
  catch (error) {
    const root = $(selector);
    if (root) {
      root.hidden = false;
      root.innerHTML = `<p class="form-error" role="alert">${esc(name)} could not load. <button type="button" class="button" data-reload>Try again</button></p>`;
    }
    console.error(name + " could not load", error);
  }
}
function issueTools(issue) {
  const deleted = !!issue.deleted_at;
  return `<div class="issue-tools">${deleted ? "" : `<button type="button" class="issue-tool" aria-label="Add subtask" data-create-subtask aria-keyshortcuts="Shift+N" title="Add subtask (Shift+N)">${icon("plus")}<span>Add subtask</span></button><button class="issue-tool" data-edit aria-label="Edit" title="Edit issue">${icon("edit")}<span>Edit</span></button>`}<button class="icon-button" data-copy aria-label="Copy issue link" title="Copy issue link">${icon("link")}</button>${deleted || issue.attempt_hold ? "" : `<details class="issue-overflow"><summary class="icon-button" aria-label="More issue actions" title="More issue actions"><span aria-hidden="true">•••</span></summary><div class="issue-overflow-menu"><button type="button" data-transfer>${icon("folder")}Move to project…</button><button type="button" class="danger" data-action="delete">${icon("trash")}Delete issue</button></div></details>`}</div>`;
}
function readyAction(issue) {
  if (issue.deleted_at || issue.attempt_hold || !(issue.state === "open" || (issue.state === "blocked" && issue.manual_blocked))) return "";
  return `<button type="button" class="button" data-action="ready">${icon("check")}${issue.draft ? "Development handoff" : "Move to Ready"}</button>`;
}
function renderDistributedAttempts(issue) {
  const attempts = issue.attempts || [];
  if (!attempts.length && !issue.sync_conflicts?.length) return "";
  const active = attempts.filter(a => !a.finished_at).length;
  return `<section class="comment-card distributed-attempts" aria-labelledby="attempts-heading"><div class="comment-header"><h2 id="attempts-heading">Attempts</h2><span class="muted-text">${active ? active + " last reported active" : attempts.length + " recorded"}</span></div><p class="attempts-note">Machines can work independently. Activity reflects the last sync; every result is retained.${attempts[0]?.total > attempts.length ? ` Showing the latest ${attempts.length} of ${attempts[0].total} attempts.` : ""}</p>${(issue.sync_conflicts || []).map(reason => `<p class="attempts-note" role="status">${esc(reason)}</p>`).join("")}<ol>${attempts.map(a => `<li><div class="attempt-title"><strong>${esc(a.state.replaceAll("_", " "))}</strong><time>${date(a.finished_at || a.started_at)}</time></div><p class="muted-text">Machine <code title="${esc(a.machine)}">${esc(a.host || a.machine.slice(0, 12))}</code> · Attempt <code>${esc(a.id.slice(0, 12))}</code></p>${a.summary ? `<details><summary>Result</summary><p class="attempt-summary">${esc(a.summary)}</p></details>` : ""}</li>`).join("")}</ol></section>`;
}
function renderDetail(value) {
  if(value.assignment_machines) model.assignmentMachines=value.assignment_machines;
  if (value.moved_to) {
    saveComment();
    const destination = value.moved_to;
    const oldKey = draftKey("comment", model.project.id, value.issue.number);
    const draft = storage.get(oldKey);
    if (draft && !storage.get(draftKey("comment", destination.project.id, destination.number))) {
      storage.set(draftKey("comment", destination.project.id, destination.number), draft);
      storage.remove(oldKey);
    }
    navigate({project: destination.project.id, issue: destination.number, state: "open", ...IssueFilters.empty}, true);
    toast("This issue moved to " + destination.project.name);
    return;
  }
  model.pendingReviews = value.pending_reviews;
  model.detail = value;
  model.orderVersion = value.order_version ?? model.orderVersion;
  const i = value.issue;
  const deleted = !!i.deleted_at;
  const state = deleted ? "deleted" : i.attempt_hold ? "blocked" : i.state === "open" && i.draft ? "draft" : i.state;
  const authored = esc(HeyBossOrigin.creator(i, actorName));
  const description =
    i.body_html || '<p class="muted-text">No description provided.</p>';
  const root=$("#detail-view"),key=detailKey(model.project.id,i.number);
  const keep=root.dataset.htmlIssueKey===key && root.htmlDescription===description ? $("#issue-description-body") : null;
  const markup =
    `<div class="issue-topline"><div class="issue-path"><button class="back-link" data-back>${icon("arrow-left")}All issues</button><span aria-hidden="true">/</span><span class="detail-number">#${i.number}</span></div>${issueTools(i)}</div>${IssueSubtasks.parent(i)}<div class="detail-top"><h1 aria-label="${esc(i.title)} #${i.number}">${esc(i.title)}</h1></div><div class="detail-meta"><span class="state-pill ${state} ${IssueBlockers.kind(i) === "hold" ? "on-hold" : ""}">${icon(deleted ? "trash" : i.attempt_hold ? "blocked" : i.state === "ready" ? "pull-request" : i.state === "blocked" ? "blocked" : i.state === "closed" ? "closed" : i.draft ? "edit" : "issue")}${deleted ? "Deleted" : i.attempt_hold ? "Attempt protected" : i.state === "ready" ? i.draft ? "Development handoff" : "Ready" : i.state === "blocked" ? (i.manual_blocked ? "On hold" : "Waiting for dependencies") : i.state === "closed" ? "Closed" : i.draft ? "Draft" : "Open"}</span><span class="issue-authorship"><strong>${authored}</strong> opened this issue ${date(i.created_at)}</span><span>${commentCount(value.comments.length, value.more_comments)}</span></div>${renderDraftNotice(i)}<div class="detail-layout"><div class="detail-main"><article class="comment-card issue-description" aria-labelledby="issue-description-heading"><div class="comment-header"><h2 id="issue-description-heading">Description</h2></div><div id="issue-description-body" class="comment-body markdown">${description}</div></article>${HeyBossStatus.card(i, actorName)}<section class="linked-changes" aria-label="Linked changes"><h2 class="issue-section-heading">Linked changes</h2>${renderPullRequests(i, value.prs_enabled)}${renderCommits(i)}</section>${renderDistributedAttempts(i)}<section id="issue-attachments"></section>${IssueSubtasks.card(value)}<section class="issue-discussion" aria-labelledby="issue-discussion-heading"><div class="discussion-heading"><h2 id="issue-discussion-heading" class="issue-section-heading">Discussion</h2></div><div id="comments" class="issue-timeline">${value.comments.map((c) => renderIssueComment(c, deleted)).join("")}</div>${deleted ? `<div class="update-banner"><span>This issue is deleted. Its history is preserved.</span><button data-action="restore">Restore issue</button></div>` : `<form id="comment-form" class="comment-compose"><div class="compose-heading">${avatar(model.actor.id)}<label for="comment-body">Add a comment</label></div><div class="markdown-editor"><div class="editor-tabs" role="tablist" aria-label="Comment mode"><button type="button" id="comment-write" class="selected" role="tab" aria-selected="true">Write</button><button type="button" id="comment-preview" role="tab" aria-selected="false" tabindex="-1">Preview</button></div><textarea id="comment-body" aria-label="Your comment" rows="4" placeholder="Share a finding, decision, or question…"></textarea><div class="markdown preview-content" id="comment-rendered" hidden></div></div><p class="form-error" id="comment-error" role="alert" hidden></p><div class="compose-actions">${issueStateActions(i)}<button class="button primary" type="submit" id="comment-submit">Comment${icon("arrow-right")}</button></div></form>`}</section></div><section class="sidebar" aria-label="Issue properties">${renderIssueWork(value)}<section class="issue-resources" aria-label="Linked resources"><h2 class="issue-section-heading">Links</h2><div id="issue-reviews" class="side-section artifact-relationship"></div><div id="issue-artifacts" class="side-section"></div><div class="side-section" id="related-notices"><h2 class="side-heading">Related notices${icon("inbox")}</h2><p class="muted-text">Loading…</p></div></section>${renderIssueContext(i)}${deleted ? `<button class="button link-button" data-action="restore">${icon("refresh")}Restore issue</button>` : ""}</section></div>`;
  HeyBossHTML.replaceContent(root,markup,keep);
  root.dataset.htmlIssueKey=key;
  root.htmlDescription=description;
  mountIssueSection(".issue-progress-card", "Progress", () => mountIssueProgress(i));
  placeIssueWork();
  document.title = `${i.title} · Hey Boss`;
  $$('[data-resolve-comment]').forEach((button) => {
    button.onclick = (event) => resolveComment(event.currentTarget);
  });
  secureLinks();
  loadRelatedNotices(i.number, model.project.id, model.route.host);
  if (!deleted) {
    const input = $("#comment-body");
    if (!persistDrafts) {
      const note = document.createElement("p");
      note.className = "field-help";
      note.textContent = "Drafts stay in this tab. Save before reloading or closing it.";
      input.closest(".markdown-editor").after(note);
    }
    input.value =
      storage.get(draftKey("comment", model.project.id, i.number)) || "";
    input.oninput = () => {
      saveComment();
      $("#comment-submit").disabled = !input.value.trim();
    };
    $("#comment-submit").disabled = !input.value.trim();
    $("#comment-form").onsubmit = submitComment;
    $("#comment-write").onclick = () => preview("comment", false);
    $("#comment-preview").onclick = () => preview("comment", true);
  }
  mountIssueSection("#issue-attachments", "Attachments", () => HeyBossAttachments.mount(document.querySelector("#issue-attachments"), {project:model.project.id,target:{kind:"issue",id:String(i.number)},host:model.route.host,csrf:model.csrf,readonly:deleted}, document.querySelector("#comment-form .markdown-editor")));
  mountIssueSection("#issue-reviews", "Code reviews", () => mountIssueReviews(value));
  mountIssueSection("#issue-artifacts", "Linked documents", () => HeyBossArtifacts.mount(document.querySelector("#issue-artifacts"), {project:model.project.id,issue:i.number,host:model.route.host,csrf:model.csrf,artifacts:value.artifacts || [],artifacts_enabled:value.artifacts_enabled}));
  mountIssueSection(".subtasks-card", "Subtasks", () => IssueSubtasks.rendered());
  loadIssueTimeline($("#comments"), value);
  if ($("#pr-form"))
    $("#pr-form").onsubmit = (event) => {
      event.preventDefault();
      changePullRequest("add_pull_request", $("#pr-url").value, $("#pr-purpose").value);
    };
  if ($("#commit-form"))
    $("#commit-form").onsubmit = (event) => {
      event.preventDefault();
      changeCommit("add_commit", $("#commit-ref").value);
    };
  $$('[data-pr-purpose]').forEach((select) => {
    select.onchange = () => changePullRequest("classify_pull_request", select.dataset.prPurpose, select.value, select);
  });
}
let markdownSequence = 0;
function secureLinks() {
  // Code and tables scroll horizontally on narrow screens. Keyboard users need
  // a focus target to scroll them without moving the whole page.
  $$(".markdown pre, .markdown table").forEach((el) => {
    el.tabIndex = 0;
    el.onkeydown = (event) => {
      // WebKit doesn't consistently scroll focusable code blocks with arrows.
      if (
        event.target !== el ||
        event.altKey ||
        event.ctrlKey ||
        event.metaKey ||
        el.scrollWidth <= el.clientWidth ||
        !["ArrowLeft", "ArrowRight"].includes(event.key)
      )
        return;
      event.preventDefault();
      el.scrollLeft += event.key === "ArrowRight" ? 80 : -80;
    };
  });
  // Each body/comment/preview can define the same footnote. Keep their IDs
  // distinct, and keep anchor clicks inside the rendered Markdown's scope.
  $$(".markdown").forEach((root) => {
    const scope =
      (root.dataset.markdownScope ||= `markdown-${++markdownSequence}-`);
    root.querySelectorAll("[id]").forEach((el) => {
      if (!el.id.startsWith(scope)) el.id = scope + el.id;
    });
    root.querySelectorAll('a[href^="#"]').forEach((a) => {
      const id = a.getAttribute("href").slice(1);
      if (!id.startsWith(scope)) a.setAttribute("href", "#" + scope + id);
    });
  });
  $$('.markdown input[type="checkbox"]').forEach((input) =>
    input.setAttribute("aria-label", input.parentElement.textContent.trim()),
  );
  $$(".markdown a").forEach((a) => {
    if (a.getAttribute("href")?.startsWith("#"))
      a.onclick = (e) => {
        e.preventDefault();
        const el = document.getElementById(a.getAttribute("href").slice(1));
        el?.scrollIntoView();
      };
    else {
      a.target = "_blank";
      a.rel = "noopener noreferrer";
    }
  });
}
$("#detail-view").addEventListener("click", async (e) => {
  const button = e.target.closest("button");
  if (!button) return;
  if (button.hasAttribute("data-back")) navigate({ issue: null });
  if (button.hasAttribute("data-edit")) {
    // Safari does not focus buttons on pointer activation.
    button.focus({ preventScroll: true });
    openEditor(model.detail.issue);
  }
  if (button.hasAttribute("data-transfer")) openTransfer();
  if (button.hasAttribute("data-retry")) renderRoute();
  if (button.hasAttribute("data-reload")) {
    saveComment();
    await renderRoute();
  }
  if (button.hasAttribute("data-copy")) {
    try {
      await navigator.clipboard.writeText(location.href);
      toast("Issue link copied");
    } catch {
      toast("Copy the URL from your address bar.", true);
    }
  }
  if (button.hasAttribute("data-change-assignment")) {
    const select = $("#issue-assignment");
    select.hidden = !select.hidden;
    button.setAttribute("aria-expanded", String(!select.hidden));
    if (!select.hidden) select.focus();
  }
  if (button.dataset.assignmentTarget) changeAssignment(button, button.dataset.assignmentTarget);
  if (button.dataset.removePr)
    changePullRequest("remove_pull_request", button.dataset.removePr);
  if (button.dataset.removeCommit)
    changeCommit("remove_commit", button.dataset.removeCommit);
  if (button.dataset.action) performAction(button.dataset.action, button);
});
$("#detail-view").addEventListener("change", event => {
  if(event.target.matches('[data-assignment-select]')) changeAssignment(event.target);
});
async function changeAssignment(control, target = control.value) {
  const issue=model.detail.issue,project=model.project.id,host=model.route.host||null;
  const assignment=IssueAssignments.current(issue);
  if(target==='active') return;
  const hadFocus=control===document.activeElement;
  const restoreFocus=()=>{
    if(hadFocus && document.activeElement===document.body && model.project.id===project && model.route.issue===issue.number && (model.route.host||null)===host) $('[data-change-assignment]')?.focus({preventScroll:true});
  };
  if((target==='boss'||target==='unassigned') && assignment.actor && assignment.actor!=='human:boss') {
    await performAction(target==='boss'?'assign_boss':'unassign',control);
    if(control.isConnected) await renderRoute();
    restoreFocus();
    return;
  }
  saveComment();
  control.disabled=true;
  try {
    await mutate({action:'assign',number:issue.number,target,if_version:issue.version},project,host);
    toast(target==='github'?'Assigned to GitHub PR watcher':target==='unassigned'?'Assignment cleared':'Assignment updated');
    if(model.project.id===project && model.route.issue===issue.number && (model.route.host||null)===host) await renderRoute();
  } catch(error) {
    toast(error.message,true);
    if(control.isConnected) { control.disabled=false; if(control.matches("select")) control.value=IssueAssignments.selectedTarget(issue); }
  } finally {
    restoreFocus();
  }
}

async function performAction(action, button, context = null) {
  const i = context?.issue || model.detail.issue,
    project = context?.project || model.project.id;
  const allocation = context ? null : model.detail.allocation, host = context ? context.host : model.route.host || null;
  const readyGuard = action === "ready" ? model.detail?.ready_guard : null;
  let force = false;
  if (action === "block") {
    const yes = await confirmDialog("Block this issue?", "Blocking should be rare. Make every effort to resolve the issue first, raise questions and ask for help via hey-boss notif ask. Workers will pause pickup until you reopen it. Add a comment explaining the blocker.", "Block issue");
    if (!yes) return;
  }
  if (action === "delete") {
    const yes = await confirmDialog(
      "Delete this issue?",
      "The issue will move to Deleted. You can restore it later, including its comments and history.",
      "Delete issue",
    );
    if (!yes) return;
  }
  if (
    i.assignee &&
    i.assignee !== "watcher:github" &&
    !own(i.assignee) &&
    ["claim", "assign_boss", "ready", "unassign", "close", "block", "delete"].includes(action)
  ) {
    force = await confirmDialog(
      ["claim", "assign_boss"].includes(action)
        ? `Assign this issue to ${model.boss.name}?`
        : action === "unassign"
          ? "Unassign this issue?"
          : "Change another session’s issue?",
      `${actorName(i.assignee)} currently owns this issue. This change will clear their claim and be recorded in the activity.`,
      action === "unassign" ? "Unassign" : "Continue",
    );
    if (!force) return;
  }
  const operation = { action: action === "clear_manual_hold" ? "reopen" : action, number: i.number };
  if (action === "clear_manual_hold") { operation.clear_manual_hold = true; operation.if_version = i.version; }
  if (["claim", "assign_boss", "ready", "unassign", "close", "block", "delete"].includes(action))
    operation.force = force;
  if (action === "close") operation.comment = null;
  if (action === "block") operation.comment = context ? null : $("#comment-body")?.value.trim() || null;
  if (action === "reopen") operation.if_version = i.version;
  if (action === "ready") {
    const guard = readyGuard;
    if (!guard || guard.if_version !== i.version) { toast("Refresh this issue before marking its PR Ready", true); return; }
    operation.guard = guard;
    if (i.manual_blocked) operation.clear_manual_hold = true;
    if (i.draft) operation.keep_draft = true;
  }
  button.disabled = true;
  try {
    const result = await mutate(operation, project, host);
    if (context && !listActionIsCurrent(context)) return;
    if (action === "block" && operation.comment && model.project.id === project && model.detail?.issue.number === i.number) {
      $("#comment-body").value = "";
      storage.remove(draftKey("comment", project, i.number));
    }
    toast(
      {
        refresh_github: "GitHub fetch queued",
        claim: "Assigned to you",
        assign_boss: `Assigned to ${model.boss.name}`,
        unassign: "Claim released",
        ready: i.draft ? "Development handoff recorded; draft retained" : "Ready",
        block: "Issue blocked",
        close: "Issue closed",
        reopen: result?.issue?.state === "blocked" ? "Issue reopened; waiting for dependencies" : "Issue reopened",
        clear_manual_hold: result?.issue?.state === "blocked" ? "Hold released; waiting for dependencies" : "Hold released; issue reopened",
        delete: "Issue moved to Deleted",
        restore: "Issue restored",
      }[action],
    );
    if (!context) await Promise.all([renderRoute(), refreshProjects(project)]);
  } catch (e) {
    if (context) throw e;
    toast(e.message, true);
    button.disabled = false;
  }
}
async function submitComment(e) {
  e.preventDefault();
  const project = model.project.id,
    number = model.detail.issue.number,
    host = model.route.host,
    input = $("#comment-body"),
    body = input.value;
  if (!body.trim()) return;
  const button = $("#comment-submit");
  if (button.disabled) return;
  button.disabled = true;
  input.readOnly = true;
  $("#comment-error").hidden = true;
  try {
    await mutate({ action: "comment", number, body }, project,host);
    storage.remove(draftKey("comment", project, number,host));
    if (model.project.id !== project || model.route.issue !== number || model.route.host !== host) {
      toast("Comment added");
      return;
    }
    await renderRoute();
    toast("Comment added");
    $("#comment-body")?.focus();
  } catch (error) {
    input.readOnly = false;
    if (model.project.id !== project || model.route.issue !== number || model.route.host !== host) {
      toast(error.message, true);
      return;
    }
    $("#comment-error").textContent = error.message;
    $("#comment-error").hidden = false;
    button.disabled = false;
  }
}
function queueActivity(event) {
  const data = event.data || {};
  if (event.action === "created" && ["top", "bottom"].includes(data.placement)) {
    return `<p class="muted-text">Added to the ${data.placement} of the queue.</p>`;
  }
  if (event.action !== "worker_selected") return "";
  const tags = data.required_tags?.length ? data.required_tags.join(", ") : "None";
  return `<p>${esc(data.worker_name || "Worker")} reserved this issue as the first eligible task in queue order.</p><p class="muted-text">Required tags: ${esc(tags)}. Drafts, claims, reservations, dependencies and retry holds are excluded.</p><details><summary>Selection details</summary><pre>${esc(JSON.stringify(data, null, 2))}</pre></details>`;
}
function issueActivity(event) {
  const {headline, symbol} = issueActivitySummary(event);
  const extra = queueActivity(event) + (event.data?.sync_conflict ? `<p>${esc(event.data.sync_conflict)}</p>` : "");
  return `<details class="issue-activity" data-event-id="${event.id}"><summary class="activity-summary"><span class="activity-icon" aria-hidden="true">${icon(symbol)}</span><span class="activity-headline">${headline}</span><span class="activity-time">${date(event.created_at)}</span><span class="activity-chevron" aria-hidden="true">›</span></summary><div class="activity-content"><div>${headline}</div>${extra}</div></details>`;
}
function issueActivitySummary(event) {
  const data = event.data || {}, before = data.before || {}, after = data.after || {};
  const who = id => `<strong>${esc(actorName(id, id === event.actor ? data.actor_model : data.assignee_model))}</strong>`;
  const label = value => `<span class="activity-label">${esc(value)}</span>`;
  const assignment = (from, to) => to
    ? `assigned this issue to ${who(to)}${from && from !== to ? ` (previously ${who(from)})` : ""}`
    : `unassigned ${who(from)}`;
  let changes = [], symbol = "clock";
  if (["assigned", "claimed", "unassigned"].includes(event.action)) {
    symbol = "user";
    const target = data.target === "github" ? "watcher:github" : data.target === "boss" ? "human:boss" : data.target === "unassigned" ? null : data.target || data.assignee;
    changes.push(event.action === "claimed" && target === event.actor ? "claimed this issue" : event.action === "unassigned" && data.previous_assignee === event.actor ? "released their assignment" : assignment(data.previous_assignee, event.action === "unassigned" ? null : target));
    if (data.target === "github" && data.assignee && data.assignee !== "watcher:github") changes.push(`kept ${who(data.assignee)} working until handoff`);
  } else if (["edited", "triaged"].includes(event.action)) {
    symbol = "edit";
    if (Object.hasOwn(after, "assignee") && before.assignee !== after.assignee) changes.push(assignment(before.assignee, after.assignee));
    const added = (after.labels || []).filter(l => !(before.labels || []).includes(l));
    const removed = (before.labels || []).filter(l => !(after.labels || []).includes(l));
    if (added.length) changes.push(`added ${added.map(label).join(" ")}`);
    if (removed.length) changes.push(`removed ${removed.map(label).join(" ")}`);
    if (Object.hasOwn(after,"title") && before.title !== after.title) changes.push(`renamed <span class="activity-old">${esc(before.title)}</span> to <strong>${esc(after.title)}</strong>`);
    if (Object.hasOwn(after,"body") && before.body !== after.body) changes.push("edited the description");
    if (Object.hasOwn(after,"draft") && before.draft !== after.draft) changes.push(after.draft ? "moved this issue to draft" : "marked this issue ready for work");
    if (Object.hasOwn(after,"state") && before.state !== after.state) changes.push(`changed the state from ${esc(before.state)} to ${esc(after.state)}`);
  }
  const verbs = {
    created:"opened this issue", worker_selected:"selected this issue for a worker", allocation_released:"released the fleet reservation",
    comment_resolved:"resolved a comment", comment_unresolved:"reopened a comment", ready:"marked the Ready",
    requirements_preserved:"preserved the delivery handoff",
    blocked:"blocked this issue", blockers_changed:"changed the blocking issues", dependency_rework:"notified dependent work of upstream changes",
    closed:"closed this issue", reopened:"reopened this issue", manual_hold_cleared:"released the hold", deleted:"deleted this issue", restored:"restored this issue",
    reordered:"changed this issue’s queue order", transferred:"moved this issue from another project", subtask_added:"added a subtask", subtask_removed:"unlinked a subtask",
    parent_added:"added a parent issue", parent_removed:"unlinked the parent issue", subtask_change_conflict:"recorded a subtask conflict",
    undrafted:"marked this issue ready for work", plan_bound:"linked a plan", pr_attached:"attached a pull request", pr_removed:"removed a pull request",
    pr_classified:"changed a pull request’s purpose", commit_attached:"attached a commit", commit_removed:"removed a commit",
  };
  if (!changes.length) changes.push(verbs[event.action] || "updated this issue");
  if (event.action === "ready" && data.previous_assignee !== data.assignee) changes.push(assignment(data.previous_assignee, data.assignee));
  if (["pr_attached", "pr_removed", "pr_classified", "commit_attached", "commit_removed"].includes(event.action)) {
    if (/^https?:\/\//i.test(data.url || "")) changes.push(`<a href="${esc(data.url)}">${esc(data.url)}</a>`);
    if (data.purpose) changes.push(`purpose: ${esc(data.purpose)}`);
  }
  if (event.action === "closed") symbol = "closed";
  if (event.action === "reopened" || event.action === "created") symbol = "issue";
  const relation = data.parent && data.child ? ` <a data-issue="${esc(data.child)}" href="${esc(routeHash({...model.route,issue:data.child}))}">#${esc(data.parent)} → #${esc(data.child)}</a>` : "";
  const author = event.action === "worker_selected" ? `<strong>${esc(data.worker_name || "Worker")}</strong>` : who(event.actor);
  return {headline:`${author} ${changes.join("; ")}${relation}`, symbol};
}
function renderIssueTimeline(entries, comments, events, deleted) {
  const html = [], pending = [];
  const flush = () => {
    if (!pending.length) return;
    if (pending.length === 1) html.push(issueActivity(pending[0]));
    else {
      const latest = pending[pending.length - 1], {headline} = issueActivitySummary(latest);
      html.push(`<details class="activity-group" data-activity-group="${latest.id}"><summary class="activity-summary"><span class="activity-icon" aria-hidden="true">${icon("clock")}</span><span class="activity-headline">${headline}</span><span class="activity-count">${pending.length} updates</span><span class="activity-time">${date(latest.created_at)}</span><span class="activity-chevron" aria-hidden="true">›</span></summary><div class="activity-history">${pending.map(issueActivity).join("")}</div></details>`);
    }
    pending.length = 0;
  };
  for (const entry of entries) {
    if (entry.kind === "comment") {
      flush();
      html.push(renderIssueComment(comments.get(entry.id), deleted));
    } else pending.push(events.get(entry.id));
  }
  flush();
  return html.join("");
}
async function loadIssueTimeline(target, detail) {
  const project = model.project.id, number = detail.issue.number, host = model.route.host;
  let before = null, loading = false;
  let entries = [];
  const comments = new Map(), events = new Map();
  const current = () => target.isConnected && model.detail === detail && model.route.host === host;
  async function page(older = false) {
    if (loading) return;
    loading = true;
    const button = target.querySelector(".history-more");
    if (button) { button.disabled = true; button.textContent = "Loading…"; }
    try {
      const result = await api({action:"timeline",number,limit:30,before}, project, null, host);
      if (!current()) return;
      const anchor = older ? target.querySelector(":scope > [data-activity-group], :scope > [data-event-id], :scope > [data-comment-id]") : null;
      const top = anchor?.getBoundingClientRect().top;
      const anchorSelector = anchor && (anchor.hasAttribute("data-activity-group") ? `[data-activity-group="${anchor.dataset.activityGroup}"]` : anchor.hasAttribute("data-event-id") ? `[data-event-id="${anchor.dataset.eventId}"]` : `[data-comment-id="${anchor.dataset.commentId}"]`);
      const expanded = [...target.querySelectorAll("details[open]")].map(node => node.dataset.activityGroup ? `[data-activity-group="${node.dataset.activityGroup}"]` : node.dataset.eventId ? `[data-event-id="${node.dataset.eventId}"]` : node.closest("[data-comment-id]") ? `[data-comment-id="${node.closest("[data-comment-id]").dataset.commentId}"] details` : null).filter(Boolean);
      const selectionDetails = [...target.querySelectorAll("[data-event-id] details[open]")].map(node => node.closest("[data-event-id]").dataset.eventId);
      for (const comment of result.comments) comments.set(comment.id, comment);
      for (const event of result.events) events.set(event.id, event);
      entries = older ? [...result.entries, ...entries] : result.entries;
      for (const comment of result.comments) {
        const index = detail.comments.findIndex(c => c.id === comment.id);
        if (index < 0) detail.comments.push(comment); else detail.comments[index] = comment;
      }
      target.innerHTML = renderIssueTimeline(entries, comments, events, !!detail.issue.deleted_at) || '<p class="muted-text">No activity yet.</p>';
      for (const selector of expanded) {
        const node = target.querySelector(selector);
        if (node) { node.open = true; node.parentElement.closest(".activity-group")?.setAttribute("open", ""); }
      }
      for (const id of selectionDetails) target.querySelector(`[data-event-id="${id}"] details`)?.setAttribute("open", "");
      before = result.next_before;
      if (before) {
        target.insertAdjacentHTML("afterbegin", '<button type="button" class="button history-more">Load earlier activity</button>');
        target.querySelector(".history-more").onclick = () => page(true);
      }
      target.querySelectorAll("[data-resolve-comment]").forEach(b => { b.onclick = e => resolveComment(e.currentTarget); });
      secureLinks();
      if (anchorSelector) {
        const nextAnchor = target.querySelector(anchorSelector);
        const visibleAnchor = nextAnchor?.closest(".activity-group:not([open])") || nextAnchor;
        if (visibleAnchor) window.scrollBy(0, visibleAnchor.getBoundingClientRect().top - top);
        (target.querySelector(".history-more") || visibleAnchor?.querySelector("summary"))?.focus({preventScroll:true});
      }
    } catch (error) {
      if (!current()) return;
      target.querySelector(".timeline-error")?.remove();
      target.insertAdjacentHTML("afterbegin", '<p class="timeline-error form-error" role="alert">Activity could not be loaded. <button type="button" class="button small">Try again</button></p>');
      target.querySelector(".timeline-error button").onclick = () => page(older);
    } finally {
      loading = false;
      if (button?.isConnected) { button.disabled = false; button.textContent = "Load earlier activity"; }
    }
  }
  await page();
}
function editorValues() {
  return {
    title: $("#editor-subject").value,
    body: $("#editor-body").value,
    labels: HeyBossQuickIssue.taskLabels(editorTags.values(), $("#editor-kind").value).join(", "),
    draft: $("#editor-draft").checked,
    bottom: $("#editor-bottom").checked,
    version: model.editor?.version,
    parentVersion: model.editor?.parent?.version,
  };
}
function updateEditorReadiness() {
  const ctx = model.editor;
  if (!ctx) return;
  const input = $("#editor-draft"), checked = input.checked;
  const reason = ctx.original?.draft && ctx.original.state !== "blocked" ? "" : draftUnavailable(ctx.original, ctx.draftSettings?.drafts_enabled);
  input.disabled = ctx.busy || !!ctx.parent || !ctx.draftSettings || (!!reason && !checked);
  $("#editor-draft-control").hidden = ctx.draftSettings?.drafts_enabled === false && !checked;
  $("#editor-draft-control").classList.toggle("selected", checked);
  $("#editor-draft-control").classList.toggle("unavailable", input.disabled);
  $("#editor-draft-help").textContent = ctx.draftSettingsError
    ? "Could not check draft availability. Close and reopen this editor to retry."
    : !ctx.draftSettings ? "Checking draft availability…"
    : reason || (checked ? "Saved to the project. Agents skip it until you mark it ready." : ctx.original?.state === "blocked" ? "Leave unchecked to keep this issue blocked." : "Leave unchecked to make this issue ready for agents.");
  const text = ctx.number ? checked ? "Save draft" : ctx.original.draft ? "Save & mark ready" : "Save changes"
    : ctx.parent ? "Create subtask" : checked ? "Create draft" : "Create issue";
  $("#editor-submit").innerHTML = `${text}${icon("arrow-right")}`;
  $("#editor-submit").disabled = ctx.busy || (checked && (!ctx.draftSettings || !!reason));
}
function saveEditor() {
  const editor = model.editor;
  if (!editor) return;
  const values = editorValues();
  if (Object.keys(values).every(key => values[key] === editor.lastValues[key])) return;
  if (Object.keys(editor.initial).every(key => values[key] === editor.initial[key])) storage.remove(editor.key);
  else storage.set(editor.key, values);
  editor.lastValues = values;
}
function openEditor(issue = null, options = {}) {
  const project = model.project;
  const key = draftKey("editor", project.id, issue?.number || (options.parent ? `subtask-${options.parent.number}` : "new"));
  const draft = storage.get(key);
  const labels = (issue?.labels ?? []).filter(label => label !== "yolo");
  const initial = {
    title: issue?.title ?? "", body: issue?.body ?? "", draft: !!issue?.draft, bottom: false,
    labels: HeyBossQuickIssue.taskLabels(labels, HeyBossQuickIssue.taskKind(labels)).join(", "),
  };
  model.editor = {
    initial,
    project: project.id,
    number: issue?.number,
    parent: options.parent ? {...options.parent,version:draft?.parentVersion ?? options.parent.version} : null,
    host: model.route.host,
    version: draft?.version || issue?.version,
    key,
    original: issue,
    returnFocus: document.activeElement,
  };
  $("#editor-title").textContent = issue ? "Edit issue" : options.parent ? "New subtask" : "New issue";
  $("#editor-subtask-help").hidden = !options.parent;
  $("#editor-project").textContent = project.name;
  $("#editor-subject").value = draft?.title ?? initial.title;
  $("#editor-body").value = draft?.body ?? initial.body;
  const taskLabels = (draft?.labels ?? initial.labels).split(",").map(s => s.trim()).filter(Boolean);
  $("#editor-kind").value = HeyBossQuickIssue.taskKind(taskLabels);
  updateEditorTaskHelp();
  $("#editor-draft").checked = !options.parent && (draft?.draft ?? initial.draft);
  $("#editor-bottom").checked = draft?.bottom ?? initial.bottom;
  $("#editor-bottom-control").hidden = !!issue;
  $("#editor-draft-control").hidden = !!options.parent;
  $("#editor-draft").disabled = true;
  const editor = model.editor;
  api({action:"project_settings"}, project.id, null, editor.host).then(settings => {
    if (model.editor !== editor) return;
    editor.draftSettings = settings;
    updateEditorReadiness();
  }).catch(error => {
    if (model.editor !== editor) return;
    editor.draftSettingsError = true;
    updateEditorReadiness();
    toast(error.message, true);
  });
  editorTags.set(
    taskLabels.filter(label => !["task:plan", "task:research", "yolo"].includes(label)),
  );
  $("#editor-submit").innerHTML =
    `${issue ? "Save changes" : options.parent ? "Create subtask" : "Create issue"}${icon("arrow-right")}`;
  $("#editor-submit").disabled = false;
  $("#editor-error").hidden = true;
  $("#editor-conflict").hidden = true;
  $("#conflict-replace").textContent = options.parent ? "Create using the latest parent revision" : "Save my draft over this version";
  editor.lastValues = editorValues();
  editorBusy(false);
  preview("editor", false);
  $("#editor-dialog").showModal();
  $("#editor-subject").focus();
  if (draft) toast("Unsaved draft restored");
}
function closeEditor() {
  if (model.editor?.busy) return;
  saveEditor();
  const focus = model.editor?.returnFocus;
  $("#editor-dialog").close();
  model.editor = null;
  const target =
    focus && focus !== document.body && focus.checkVisibility()
      ? focus
      : $("#new-issue").checkVisibility()
        ? $("#new-issue")
        : $("#main");
  target.focus();
}
$("#new-issue").onclick = () => openEditor();
const shellQuote = (value) => "'" + value.replaceAll("'", "'\\''") + "'";
function issueCommandScope() {
  const host = model.route.host || model.defaultHost;
  // The CLI resolves names, but exact IDs take precedence over name matches.
  const {id, name} = model.project;
  const ambiguous = model.projects.some(p => p.id !== id && (p.name === name || p.id === name));
  const project = ambiguous ? id : name;
  return `--project ${shellQuote(project)}${host ? ` --host ${shellQuote(host)}` : ""}`;
}
async function copyIssueCommand(command, success) {
  try {
    if (navigator.clipboard?.writeText) {
      await navigator.clipboard.writeText(command);
    } else {
      // Clipboard API is unavailable on HTTP pages outside localhost.
      const field = document.createElement("textarea");
      const focus = document.activeElement;
      field.value = command;
      field.style.cssText = "position:fixed;opacity:0;pointer-events:none";
      document.body.append(field);
      try {
        field.focus({preventScroll: true});
        field.select();
        if (!document.execCommand("copy")) throw new Error("Copy failed");
      } finally {
        field.remove();
        focus?.focus({preventScroll: true});
      }
    }
    toast(success);
  } catch {
    toast("Could not copy the command. Allow clipboard access and try again.", true);
  }
}
$("#copy-create-command").onclick = () => copyIssueCommand(
  `hey-boss issue create ${issueCommandScope()} --title '<title>' --body '<markdown>'`,
  "Agent command copied. Replace the title and Markdown placeholders.",
);
$("#copy-list-command").onclick = () => {
  // Include search input even during its route-update debounce.
  const url = new URL(routeHash({...model.route, issue:null, host:model.route.host || model.defaultHost || "", search:$("#issue-search").value}), location.href).href;
  return copyIssueCommand(`hey-boss lookup ${shellQuote(url)}`, "Issue list command copied. Retrieves all matching issues.");
};
$("#editor-close").onclick = closeEditor;
$("#editor-cancel").onclick = closeEditor;
$("#editor-dialog").addEventListener("cancel", (e) => {
  if (model.editor?.busy) {
    e.preventDefault();
    return;
  }
  saveEditor();
  model.editor = null;
});
for (const id of ["editor-subject", "editor-body", "editor-labels"])
  $("#" + id).addEventListener("input", saveEditor);
const editorTags = new TagInput(
  $("#editor-tags"),
  $("#editor-labels"),
  () => model.labels.filter(label => !["task:plan", "task:research"].includes(label)),
  saveEditor,
);
$("#editor-write").onclick = () => preview("editor", false);
function updateEditorTaskHelp() {
  $("#editor-kind-help").textContent = $("#editor-kind").value === "plan" ? "A concrete plan, saved as a linked artifact." : "Make and ship changes.";
}
$("#editor-kind").onchange = () => { updateEditorTaskHelp(); saveEditor(); };
$("#editor-preview").onclick = () => preview("editor", true);
async function preview(prefix, show) {
  const input = $("#" + prefix + "-body"),
    rendered = $("#" + prefix + "-rendered");
  input.hidden = show;
  rendered.hidden = !show;
  for (const suffix of ["write", "preview"]) {
    const selected = (suffix === "preview") === show;
    const b = $("#" + prefix + "-" + suffix);
    b.classList.toggle("selected", selected);
    b.setAttribute("aria-selected", selected);
    b.tabIndex = selected ? 0 : -1;
  }
  if (!show) return;
  const seq = ++previewSequence;
  rendered.innerHTML = '<span class="spinner"></span>';
  try {
    const value = await post("/api/preview", { body: input.value });
    if (seq !== previewSequence) return;
    rendered.innerHTML =
      value.html || '<p class="muted-text">Nothing to preview yet.</p>';
    secureLinks();
  } catch (e) {
    rendered.textContent = e.message;
  }
}
$("#editor-form").onsubmit = async (e) => {
  e.preventDefault();
  const ctx = model.editor;
  if (!ctx || ctx.busy || $("#editor-submit").disabled) return;
  saveEditor();
  const values = editorValues(),
    labels = [
      ...new Set(
        values.labels
          .split(",")
          .map((s) => s.trim())
          .filter(Boolean),
      ),
    ];
  const operation = ctx.number
    ? {
        action: "edit",
        number: ctx.number,
        title: values.title,
        body: values.body,
        add_labels: labels.filter((l) => !ctx.original.labels.includes(l)),
        remove_labels: ctx.original.labels.filter((l) => l !== "yolo" && !labels.includes(l)),
        if_version: ctx.version,
        ...(values.draft !== ctx.original.draft || (values.draft && ctx.original.state === "blocked") ? {draft: values.draft} : {}),
      }
    : {
        action: ctx.parent ? "create_subtask" : "create",
        ...(ctx.parent ? { number: ctx.parent.number, if_version: ctx.parent.version } : {}),
        title: values.title,
        body: values.body,
        labels,
        at_top: !values.bottom,
        ...(!ctx.parent && values.draft ? {draft:true} : {}),
      };
  editorBusy(true);
  $("#editor-error").hidden = true;
  $("#editor-conflict").hidden = true;
  try {
    const value = await mutate(operation, ctx.project, ctx.host);
    storage.remove(ctx.key);
    $("#editor-dialog").close();
    model.editor = null;
    toast(ctx.number ? values.draft ? "Draft saved" : ctx.original.draft ? "Issue marked ready" : "Issue updated" : values.draft ? "Draft created" : "Issue created");
    refreshProjects(ctx.project).catch((error) => toast(error.message, true));
    if (ctx.parent) {
      IssueSubtasks.reveal(value.issue.number);
      navigate({project:ctx.project,host:ctx.host,issue:ctx.parent.number},true);
    } else if (ctx.number)
      navigate({ project: ctx.project, issue: value.issue.number });
    else revealCreatedIssue(value, ctx.host);
  } catch (error) {
    $("#editor-error").textContent =
      error.code === "conflict"
        ? `${error.message}. Your draft is preserved. Compare the latest version before replacing it.`
        : error.message;
    $("#editor-error").hidden = false;
    editorBusy(false);
    $("#editor-error").scrollIntoView({ block: "nearest" });
    if (error.code === "conflict" && (ctx.number || ctx.parent)) {
      try {
        const latest = await api(
          { action: "view", number: ctx.number || ctx.parent.number },
          ctx.project,
          null,
          ctx.host,
        );
        if (model.editor !== ctx) return;
        ctx.latest = latest.issue;
        $("#conflict-latest").textContent =
          latest.issue.title + "\n\n" + latest.issue.body;
        $("#editor-conflict").hidden = false;
      } catch (e) {
        toast(e.message, true);
      }
    }
  }
};
function editorBusy(busy) {
  if (model.editor) model.editor.busy = busy;
  $$("input,textarea,button,select", $("#editor-form")).forEach(
    (el) => (el.disabled = busy),
  );
  updateEditorReadiness();
}
$("#conflict-replace").onclick = () => {
  if (!model.editor?.latest) return;
  if (model.editor.parent) model.editor.parent = model.editor.latest;
  else {model.editor.version = model.editor.latest.version;model.editor.original = model.editor.latest;}
  saveEditor();
  $("#editor-form").requestSubmit();
};
let transferContext = null;
async function openTransfer() {
  const issue = model.detail.issue;
  const context = transferContext = {project: model.project.id, number: issue.number, version: issue.version, host: model.route.host};
  $(".issue-overflow").open = false;
  $("#transfer-source").textContent = `${model.project.name} · #${issue.number}`;
  $("#transfer-project").innerHTML = '<option value="">Loading projects…</option>';
  $("#transfer-project").disabled = true;
  $("#transfer-submit").disabled = true;
  $("#transfer-error").hidden = true;
  $("#transfer-dialog").showModal();
  try {
    const result = await api({action: "projects", include_hidden: false}, context.project, null, context.host);
    if (transferContext !== context || !$("#transfer-dialog").open) return;
    const projects = result.projects.filter(p => p.id !== context.project && !p.hidden_at);
    const names = new Map();
    projects.forEach(p => names.set(p.name, (names.get(p.name) || 0) + 1));
    $("#transfer-project").innerHTML = '<option value="">Choose a project…</option>' + projects.map(p => `<option value="${esc(p.id)}">${esc(p.name)}${names.get(p.name) > 1 ? ` — ${esc(p.id)}` : ""}</option>`).join("");
    $("#transfer-project").disabled = !projects.length;
    if (!projects.length) throw new Error("Create another project before moving this issue.");
    $("#transfer-project").focus();
  } catch (error) {
    if (transferContext !== context || !$("#transfer-dialog").open) return;
    $("#transfer-error").textContent = error.message;
    $("#transfer-error").hidden = false;
  }
}
$("#transfer-project").onchange = () => { $("#transfer-submit").disabled = !$("#transfer-project").value; };
$$('[data-transfer-cancel]').forEach(button => button.onclick = () => $("#transfer-dialog").close());
$("#transfer-dialog").addEventListener("close", event => {
  if (event.currentTarget.open) return;
  transferContext = null;
  $(".issue-overflow summary")?.focus();
});
$("#transfer-dialog").addEventListener("cancel", event => {
  if ($("#transfer-submit").dataset.saving) event.preventDefault();
});
$("#transfer-form").onsubmit = async event => {
  event.preventDefault();
  const context = transferContext, target = $("#transfer-project").value;
  if (!context || !target || $("#transfer-submit").dataset.saving) return;
  if (model.project.id !== context.project || model.route.issue !== context.number || model.route.host !== context.host) {
    $("#transfer-dialog").close(); return;
  }
  const submit = $("#transfer-submit");
  submit.dataset.saving = "true"; submit.disabled = true;
  submit.textContent = "Moving…";
  $("#transfer-project").disabled = true;
  $$('[data-transfer-cancel]').forEach(button => button.disabled = true);
  $("#transfer-error").hidden = true;
  saveComment();
  try {
    const result = await mutate({action: "transfer", number: context.number, destination: target, if_version: context.version}, context.project, context.host);
    const oldKey = draftKey("comment", context.project, context.number, context.host);
    const draft = storage.get(oldKey);
    if (draft) storage.set(draftKey("comment", result.project.id, result.issue.number, context.host), draft);
    storage.remove(oldKey);
    detailCache.clear(); model.signature = "";
    $("#transfer-dialog").close();
    if (model.project.id === context.project && model.route.issue === context.number && model.route.host === context.host) {
      model.detail = null;
      navigate({project: result.project.id, issue: result.issue.number, state: result.issue.state, ...IssueFilters.empty});
    }
    toast(`Moved to ${result.project.name} · #${result.issue.number}`);
  } catch (error) {
    $("#transfer-error").textContent = error.message;
    $("#transfer-error").hidden = false;
  } finally {
    delete submit.dataset.saving; submit.disabled = !$("#transfer-project").value;
    submit.innerHTML = `Move issue${icon("arrow-right")}`;
    $("#transfer-project").disabled = false;
    $$('[data-transfer-cancel]').forEach(button => button.disabled = false);
  }
};
document.addEventListener("click", event => {
  if (!event.target.closest(".issue-overflow")) $$(".issue-overflow[open]").forEach(menu => menu.open = false);
});
document.addEventListener("click", async event => {
  const link = event.target.closest("a[data-list-page]");
  if (!link || event.button !== 0 || event.metaKey || event.ctrlKey || event.shiftKey || event.altKey) return;
  event.preventDefault();
  const key = model.route.view === "inbox" ? "inbox_page" : "page";
  const target = new URLSearchParams(link.hash.slice(1)).get(key);
  await navigate({[key]: HeyBossPagination.number(target)});
  const nav = $(model.route.view === "inbox" ? "#inbox-view .list-pagination" : "#issue-pagination-top .list-pagination");
  nav?.focus({preventScroll:true});
  nav?.scrollIntoView({block:"start"});
});

document.addEventListener("keydown", event => {
  if (event.key === "Escape" && !$("dialog[open]")) $$(".issue-overflow[open]").forEach(menu => { menu.open = false; $("summary", menu).focus(); });
});
function confirmDialog(title, message, submit, input = false) {
  return new Promise((resolve) => {
    confirmResolve = resolve;
    $("#confirm-title").textContent = title;
    $("#confirm-message").textContent = message;
    $("#confirm-submit").textContent = submit;
    $("#confirm-input").hidden = !input;
    $("#confirm-input-label").hidden = !input;
    $("#confirm-input").value = "";
    $("#confirm-input").required = input;
    $("#confirm-error").hidden = true;
    $("#confirm-dialog").showModal();
    (input ? $("#confirm-input") : $("#confirm-cancel")).focus();
  });
}
$("#confirm-form").onsubmit = (e) => {
  e.preventDefault();
  const input = $("#confirm-input");
  if (!input.hidden && !input.value.trim()) return;
  $("#confirm-dialog").close();
  confirmResolve?.(input.hidden ? true : input.value.trim());
  confirmResolve = null;
};
$("#confirm-cancel").onclick = () => {
  $("#confirm-dialog").close();
  confirmResolve?.(false);
  confirmResolve = null;
};
$("#confirm-dialog").addEventListener("cancel", () => {
  confirmResolve?.(false);
  confirmResolve = null;
});
$("#add-project").onclick = async () => {
  closeProjectMenu();
  const name = await confirmDialog(
    "New project",
    "Choose a name for a custom project. Repositories used by agents appear automatically.",
    "Continue",
    true,
  );
  if (!name) return;
  if (name.length > 128 || /[\x00-\x1f\x7f]/.test(name)) {
    toast("Choose a project name of up to 128 characters.", true);
    return;
  }
  const id = `named:${name}`;
  if (!model.projects.some((p) => p.id === id))
    model.projects.unshift({
      id,
      name,
      open: 0,
      blocked: 0,
      ready: 0,
      closed: 0,
      deleted: 0,
      unassigned: 0,
    });
  model.route = {
    ...model.route,
    project: id,
    issue: null,
    state: "open",
    ...IssueFilters.empty,
  };
  model.project = currentProject();
  history.replaceState(null, "", routeHash(model.route));
  updateHeader();
  await renderRoute();
  openEditor();
};
document.addEventListener("keydown", (e) => {
  if ($("#review-preview").open) return;
  if ((e.metaKey || e.ctrlKey) && e.shiftKey && !e.altKey && e.key.toLowerCase() === "b" && $("#editor-dialog").open && !$("#confirm-dialog").open && !model.editor?.number) {
    e.preventDefault();
    if (!e.repeat && !e.isComposing && !model.editor?.busy) {
      $("#editor-bottom").checked = !$("#editor-bottom").checked;
      saveEditor();
    }
    return;
  }
  if (
    e.key === "Escape" &&
    $("#editor-dialog").open &&
    !$("#confirm-dialog").open
  ) {
    e.preventDefault();
    closeEditor();
    return;
  }
  const typing = e.composedPath().some(el => el instanceof Element && (el.matches("input,textarea,select") || el.isContentEditable));
  if ((e.metaKey || e.ctrlKey) && e.key === "Enter") {
    if (model.route.view === "inbox") {
      const form = e.target.closest("form");
      if (form) {
        e.preventDefault();
        form.requestSubmit();
      }
      return;
    }
    if ($("#editor-dialog").open) {
      e.preventDefault();
      $("#editor-form").requestSubmit();
    } else if ($("#comment-form") && $("#comment-body").value.trim()) {
      e.preventDefault();
      $("#comment-form").requestSubmit();
    }
    return;
  }
  if (e.key === "Escape" && closeProjectMenu()) {
    $("#project-trigger").focus();
    return;
  }
  if (
    e.target.matches("[role=tab]") &&
    ["ArrowLeft", "ArrowRight", "Home", "End"].includes(e.key)
  ) {
    e.preventDefault();
    const tabs = $$("[role=tab]", e.target.parentElement).filter(tab => !tab.hidden);
    let n = tabs.indexOf(e.target);
    n =
      e.key === "Home"
        ? 0
        : e.key === "End"
          ? tabs.length - 1
          : (n + (e.key === "ArrowRight" ? 1 : tabs.length - 1)) % tabs.length;
    tabs[n].focus();
    tabs[n].click();
    return;
  }
  if (typing || e.metaKey || e.ctrlKey || e.altKey || $("dialog[open]")) return;
  if (model.route.view === "inbox") {
    if (e.key === "/" && !model.route.notice) {
      e.preventDefault();
      $("#inbox-search")?.focus();
    }
    return;
  }
  if (e.shiftKey && e.key.toLowerCase() === "n" && model.route.view === "issues" && model.route.issue) {
    const add = $("[data-create-subtask]");
    if (add) {
      e.preventDefault();
      add.focus({preventScroll:true});
      add.click();
    }
    return;
  }
  if (e.key === "n" || e.key === "N") {
    e.preventDefault();
    openEditor();
  }
  if (e.key === "/" && !model.route.issue) {
    e.preventDefault();
    $("#issue-search").focus();
  }
});
// Flush draft buffers without asking the browser to block navigation.
window.addEventListener("pagehide", () => {
  saveEditor();
  saveComment();
});
window.addEventListener("hashchange", () => {
  saveComment();
  // Bootstrap renders the latest URL once the project is available.
  if (model.project) renderRoute();
});
$(".skip-link").onclick = (e) => {
  e.preventDefault();
  $("#main").focus();
};
document.addEventListener("visibilitychange", () => {
  if (!document.hidden) refresh();
});
$(".brand").onclick = (e) => {
  e.preventDefault();
  navigate({ view: "issues", issue: null, notice: "" });
};
async function boot() {
  $("#mobile-draft-help").hidden = persistDrafts;
  try {
    const response = await fetch("/api/bootstrap", {
      signal: AbortSignal.any([AbortSignal.timeout(10000), pageRequests.signal]),
    });
    const value = await response.json();
    if (!response.ok || !value.ok)
      throw new Error(value.error?.message || "Unable to connect.");
    model.defaultHost = value.backend_host || "";
    model.activeHost = model.defaultHost;
    model.csrf = value.csrf;
    model.actor = value.actor;
    HeyBossUI.rememberActors(value);
    model.boss = value.boss;
    model.bossHost = model.defaultHost;
    model.assignees = value.assignees || [];
    model.projects = value.projects;
    model.labels = value.labels;
    model.project = value.project;
    initGlobalSettings();
    $("#nav-global-settings").onclick = event => {
      if (event.metaKey || event.ctrlKey || event.shiftKey || event.altKey) return;
      event.preventDefault();
      $("#navigation-more-links").hidePopover();
      $("#global-settings-trigger").click();
    };
    IssueSubtasks.init();
    IssueBlockers.init();
    IssueAssignments.initWatcher({
      list:$("#issue-list"), actorName, bossName:() => model.boss.name, icon,
      context:number => ({project:model.project.id, host:model.route.host || null, issueUrl:routeHash({...model.route, issue:number})}),
      read:ctx => api({action:"view", number:ctx.number}, ctx.project, null, ctx.host),
      refresh:ctx => mutate({action:"refresh_github", number:ctx.number}, ctx.project, ctx.host),
    });
    updateProfile();
    initInbox();
    await renderRoute();
    const address = new URL(location.href);
    if (address.searchParams.get("settings") === "project") {
      address.searchParams.delete("settings");
      history.replaceState(null, "", address);
      $("#project-settings-trigger").click();
    }
    refreshInboxBadge();
    setInterval(() => {
      refresh();
      if (model.route.view !== "inbox") refreshInboxBadge();
    }, 5000);
  } catch (e) {
    connection(false);
    $("#issue-list").innerHTML =
      `<div class="empty-state"><div class="empty-icon">${icon("issue")}</div><h2>Let’s reconnect</h2><p>${esc(e.message)}</p><button class="button" id="reconnect">Try again</button></div>`;
    $("#reconnect").onclick = boot;
  }
}
boot();

const PR_PURPOSES = {
  unspecified: "Unspecified",
  fix: "Fix",
  prerequisite: "Prerequisite",
  "supporting-evidence": "Supporting evidence",
};
function prPurposeLabel(purpose) {
  return PR_PURPOSES[purpose] || PR_PURPOSES.unspecified;
}
function prPurposeOptions(purpose = "unspecified") {
  return Object.entries(PR_PURPOSES).map(([value, label]) => `<option value="${value}"${value === purpose ? " selected" : ""}>${label}</option>`).join("");
}
function renderCommits(issue) {
  const commits = issue.commits || [];
  return `<details class="side-section commit-section"${commits.length ? " open" : ""}><summary class="commit-summary">${icon("code")}<span>Commits</span><span class="commit-count">${commits.length}</span><span class="commit-chevron" aria-hidden="true">›</span></summary><div class="commit-links">${[...commits].reverse().map((c) => {
    const short = c.short_sha || (c.sha || "").slice(0, 7);
    const trace = traceLinkForOrigin(c.origin, issue.number, c.added_by);
    const label = [c.sha, c.title].filter(Boolean).join(" ");
    const review = commitReviewUrl(c, issue);
    return `<div class="commit-link"><a class="commit-target" href="${esc(review || c.url)}" ${review ? 'data-review-preview aria-haspopup="dialog"' : 'target="_blank" rel="noopener noreferrer"'} title="${esc(label)}"><code>${esc(short)}</code>${c.title ? `<span class="commit-title">${esc(c.title)}</span>` : ""}${c.comment_count ? `<span class="commit-count" title="Review comments">${c.comment_count}</span>` : ""}</a>${trace ? `<a class="icon-button commit-trace-link" href="${esc(trace)}" title="Open agent trace for commit ${esc(short)}" aria-label="Open agent trace for commit ${esc(short)}">${icon("arrow-right")}</a>` : ""}${issue.deleted_at ? "" : `<button type="button" class="icon-button" title="Remove commit ${esc(short)}" aria-label="Remove commit ${esc(short)}" data-remove-commit="${esc(c.sha)}">${icon("x")}</button>`}</div>`;
  }).join("") || "<p>No commits attached.</p>"}</div>${issue.deleted_at ? "" : `<details class="pr-add commit-add"><summary>${icon("plus")}Attach a commit</summary><form id="commit-form"><label class="field-label" for="commit-ref">Commit SHA, HEAD, or URL</label><input class="text-input" id="commit-ref" type="text" required placeholder="HEAD or https://github.com/…/commit/…"><button class="button small" type="submit">Attach commit</button></form></details><p id="commit-error" class="form-error" role="alert" hidden></p>`}</details>`;
}
async function changeCommit(action, commit) {
  const project = model.project.id,
    number = model.detail.issue.number,
    host = model.route.host;
  const current = () => model.project?.id === project && model.route.host === host && model.route.issue === number;
  const button = $("#commit-form button");
  if (button) button.disabled = true;
  const errorEl = $("#commit-error");
  if (errorEl) errorEl.hidden = true;
  try {
    await mutate({ action, number, commit }, project, host);
    if (!current()) return;
    await renderRoute();
    if (!current()) return;
    toast(action === "add_commit" ? "Commit attached" : "Commit removed");
  } catch (error) {
    if (!current()) return;
    const el = $("#commit-error");
    if (el) {
      el.textContent = error.message;
      el.hidden = false;
    } else toast(error.message, true);
  } finally {
    if (current()) {
      const btn = $("#commit-form button");
      if (btn) btn.disabled = false;
    }
  }
}
function renderPullRequests(issue, prsEnabled) {
  if (!prsEnabled) return "";
  return `<details class="side-section pr-section"${issue.pull_requests?.length ? " open" : ""}><summary class="commit-summary">${icon("pull-request")}Pull requests <span class="commit-count">${issue.pull_requests?.length || 0}</span><span class="commit-chevron" aria-hidden="true">›</span></summary><div class="pr-links">${(issue.pull_requests || []).map((pr) => {
    const trace = traceLinkForOrigin(pr.origin, issue.number, pr.added_by);
    return `<div class="pr-link"><div class="pr-link-heading"><a href="${esc(pr.url)}" target="_blank" rel="noopener noreferrer">${prStatus(pr, true)} ${esc(pr.url)}</a>${pendingReviewLinks(pr.url, issue.number)}${issue.deleted_at ? "" : `<button type="button" class="icon-button" aria-label="Remove PR ${esc(pr.url)}" data-remove-pr="${esc(pr.url)}">${icon("x")}</button>`}</div>${trace ? `<div class="commit-trace-row"><a class="origin-conversation commit-trace-link" href="${esc(trace)}">View agent trace<span aria-hidden="true">↗</span></a></div>` : ""}${issue.deleted_at ? `<span class="pr-purpose-label">${prPurposeLabel(pr.purpose)}</span>` : `<label class="pr-purpose-field"><span>Purpose</span><select class="text-input" aria-label="Purpose of PR ${esc(pr.url)}" data-pr-purpose="${esc(pr.url)}" data-saved-purpose="${esc(pr.purpose || 'unspecified')}">${prPurposeOptions(pr.purpose)}</select></label>`}</div>`;
  }).join("") || "<p>No pull requests attached.</p>"}</div>${issue.deleted_at ? "" : `<details class="pr-add"><summary>${icon("plus")}Attach a pull request</summary><form id="pr-form"><label class="field-label" for="pr-url">Attach a PR link</label><input class="text-input" id="pr-url" type="url" required placeholder="https://github.com/…/pull/123"><label class="pr-purpose-field" for="pr-purpose"><span>Purpose</span><select class="text-input" id="pr-purpose">${prPurposeOptions()}</select></label><button class="button small" type="submit">Attach PR</button></form></details><p id="pr-error" class="form-error" role="alert" hidden></p>`}</details>`;
}
async function changePullRequest(action, url, purpose, control) {
  const project = model.project.id,
    number = model.detail.issue.number,
    host = model.route.host;
  const current = () => model.project?.id === project && model.route.host === host && model.route.issue === number;
  const restoreFocus = control === document.activeElement;
  const button = $("#pr-form button");
  if (button) button.disabled = true;
  if (control) control.disabled = true;
  const errorEl = $("#pr-error");
  if (errorEl) errorEl.hidden = true;
  try {
    await mutate({ action, number, url, ...(purpose ? {purpose} : {}) }, project, host);
    if (!current()) return;
    await renderRoute();
    if (!current()) return;
    if (restoreFocus) $$('[data-pr-purpose]').find(select => select.dataset.prPurpose === url)?.focus({preventScroll:true});
    toast(action === "add_pull_request" ? "PR attached" : action === "classify_pull_request" ? "PR purpose updated" : "PR removed");
  } catch (error) {
    if (!current()) return;
    if (control) control.value = control.dataset.savedPurpose;
    const el = $("#pr-error");
    if (el) {
      el.textContent = error.message;
      el.hidden = false;
    } else toast(error.message, true);
  } finally {
    if (button) button.disabled = false;
    if (control) control.disabled = false;
  }
}

function revealCreatedIssue(value, host) {
  host = host || model.defaultHost || "";
  clearTimeout(model.creation?.timer);
  model.creation = {
    project: value.project.id,
    host,
    number: value.issue.number,
    reveal: true,
    timer: null,
  };
  navigate(
    { view: "issues", project: value.project.id, host, issue: null, notice: "" },
    true,
  );
}
window.addEventListener("hey-boss-issue-created", event => {
  if (model.route.view === "issues" && !$("dialog[open]")) revealCreatedIssue(event.detail, event.detail.host);
  else refresh(false);
});

$("#editor-draft").onchange = () => { updateEditorReadiness(); saveEditor(); };
$("#editor-bottom").onchange = saveEditor;
document.addEventListener("click", async event => {
  const button = event.target.closest("[data-draft-action]");
  if (!button || button.disabled) return;
  const issue = model.detail.issue, project = model.project.id, host = model.route.host;
  const ready = button.dataset.draftAction === "ready";
  const current = () => model.project?.id === project && model.route.host === host && model.route.issue === issue.number;
  saveComment();
  button.disabled = true;
  button.setAttribute("aria-busy", "true");
  const error = $("#draft-error");
  if (error) error.hidden = true;
  try {
    await mutate(ready ? {action:"undraft",number:issue.number,if_version:issue.version} : {
      action:"edit",number:issue.number,draft:true,title:null,body:null,add_labels:[],remove_labels:[],if_version:issue.version
    }, project, host);
    if (!current()) return;
    saveComment();
    await renderRoute();
    if (!current()) return;
    const next = $("[data-draft-action]");
    (next && !next.disabled ? next : $("[data-edit]") || $("#main")).focus({preventScroll:true});
    toast(ready ? model.detail.issue.state === "blocked" ? "Draft marked ready; unfinished blockers still pause pickup" : "Issue marked ready for agents" : "Issue moved to draft");
  } catch(error) {
    if (!current()) return;
    let message = $("#draft-error");
    if (!message) {
      message = document.createElement("p");
      message.id = "draft-error"; message.className = "form-error"; message.setAttribute("role", "alert");
      button.after(message);
    }
    message.textContent=error.message; message.hidden=false;
  } finally {button.disabled=false;button.removeAttribute("aria-busy");}
});
