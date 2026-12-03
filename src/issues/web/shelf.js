"use strict";
(async () => {
  const $ = selector => document.querySelector(selector);
  const esc = value => String(value ?? '').replace(/[&<>"']/g, c => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
  const mobile = document.documentElement.dataset.issueMobile === 'true';
  let boot, context, rows = [], next = null, generation = 0, busy = false, timer;
  const picker = new HeyBossUI.ProjectPicker({onSelect:project => {
    location.hash = new URLSearchParams({project,...(context.host ? {host:context.host} : {})});
  }});
  const error = message => { $('#shelf-error').textContent = message; $('#shelf-error').hidden = !message; };
  const relative = new Intl.RelativeTimeFormat(undefined,{numeric:'always'});
  function savedTime(at) {
    const minutes = Math.max(0,Math.floor((Date.now() - at) / 60000));
    if (minutes < 1) return 'just now';
    if (minutes < 60) return relative.format(-minutes,'minute');
    if (minutes < 1440) return relative.format(-Math.floor(minutes / 60),'hour');
    return relative.format(-Math.floor(minutes / 1440),'day');
  }
  function render() {
    const groups = new Map();
    for (const entry of rows) {
      const day = new Date(entry.saved_at).toDateString();
      if (!groups.has(day)) groups.set(day,[]);
      groups.get(day).push(entry);
    }
    $('#shelf-list').innerHTML = [...groups.values()].map(entries => {
      const day = new Date(entries[0].saved_at);
      return `<section class="shelf-group"><h2><time datetime="${day.toISOString()}">${esc(day.toLocaleDateString(undefined,{month:'short',day:'numeric',...(day.getFullYear() !== new Date().getFullYear() ? {year:'numeric'} : {})}))}</time></h2>${entries.map(entry => {
        const task = entry.task > 0 ? `<a href="/#${esc(new URLSearchParams({project:context.project,issue:entry.task,...(context.host ? {host:context.host} : {})}))}">#${entry.task}</a>` : '';
        const patch = `/commit-review?${new URLSearchParams({project:context.project,commit:entry.sha,shelf:1,...(context.host ? {host:context.host} : {})})}`;
        const date = new Date(entry.saved_at);
        return `<article class="shelf-row"><div class="shelf-info"><h3 class="shelf-title"><a href="${esc(patch)}">${esc(entry.title || 'Untitled commit')}</a></h3><div class="shelf-meta"><a href="${esc(patch)}" title="${esc(entry.sha)}" aria-label="Open patch ${esc(entry.sha.slice(0,8))}"><code>${esc(entry.sha.slice(0,8))}</code></a>${task}<time datetime="${date.toISOString()}" title="${esc(date.toLocaleString())}">${esc(savedTime(entry.saved_at))}</time></div></div><div class="shelf-actions"><button class="shelf-copy" type="button" data-sha="${esc(entry.sha)}" title="${esc('g pop ' + entry.sha)}" aria-label="${esc('Copy restore command for ' + (entry.title || entry.sha))}"><span data-icon="copy"></span></button><button class="shelf-delete" type="button" data-sha="${esc(entry.sha)}" title="Remove from shelf" aria-label="${esc('Remove from shelf: ' + (entry.title || entry.sha))}"><span data-icon="trash"></span></button></div></article>`;
      }).join('')}</section>`;
    }).join('');
    HeyBossUI.icons($('#shelf-list'));
    $('#shelf-empty').hidden = rows.length !== 0;
    $('#shelf-status').textContent = rows.length ? `${rows.length}${next !== null ? '+' : ''}` : '';
    $('#shelf-status').setAttribute('aria-label',`${rows.length}${next !== null ? '+' : ''} saved commits`);
    $('#shelf-more').hidden = next === null;
  }
  function schedule() {
    clearTimeout(timer);
    if (!document.hidden && (!boot?.ok || context?.project)) timer = setTimeout(() => boot?.ok ? load(true) : bootstrap(),30000);
  }
  async function load(reset = false) {
    if (busy) return;
    clearTimeout(timer);
    const seq = ++generation, current = {...context};
    const pages = reset ? Math.max(1,Math.ceil(rows.length / 100)) : 1;
    busy = true; error('');
    $('#shelf-more').disabled = true;
    if (!rows.length) $('#shelf-status').textContent = '…';
    try {
      let offset = reset ? 0 : next, collected = [], value;
      for (let page = 0; page < pages; page++) {
        value = await HeyBossUI.post('/api/action',{
          project:current.project,...(current.host ? {host:current.host} : {}),
          operation:{action:'shelf',operation:{command:'list',offset}},
        },boot,{mobile,fallback:'Could not load the Git shelf'});
        if (seq !== generation) return;
        collected.push(...value.entries); offset = value.next_offset ?? null;
        if (offset === null) break;
      }
      rows = [...new Map([...(reset ? [] : rows),...collected].map(row => [row.sha,row])).values()];
      next = offset;
      const project = {...boot.projects.find(p => p.id === current.project),...value.project,has_shelf:value.has_shelf ?? rows.length > 0};
      picker.update(boot.projects,project);
      render();
    } catch (e) {
      if (seq === generation) { error(e.message); if (!rows.length) $('#shelf-status').textContent = ''; }
    } finally {
      if (seq === generation) { busy = false; $('#shelf-more').disabled = false; schedule(); }
    }
  }
  async function navigate() {
    clearTimeout(timer); generation++; busy = false;
    const params = new URLSearchParams(location.hash.slice(1));
    const project = HeyBossUI.projectId(boot.project?.id || boot.projects[0]?.id);
    context = {project,host:mobile ? null : params.get('host') || boot.backend_host || null};
    const selected = boot.projects.find(p => p.id === project) || {id:project,name:project};
    picker.update(boot.projects,selected);
    $('#nav-shelf').setAttribute('aria-current','page');
    rows = []; next = null; $('#shelf-list').innerHTML = ''; $('#shelf-empty').hidden = true;
    $('#shelf-more').hidden = true; $('#shelf-copy-status').textContent = ''; error('');
    if (!project) { $('#shelf-status').textContent = 'Choose a project to see saved commits.'; return; }
    await load(true);
  }
  async function bootstrap() {
    try {
      const response = await fetch('/api/bootstrap',{signal:AbortSignal.timeout(30000)}); boot = await response.json();
      if (!response.ok || !boot.ok) throw Error(boot.error?.message || 'Could not connect to Hey Boss');
      await navigate();
    } catch (e) { error(e.message); $('#shelf-status').textContent = ''; schedule(); }
  }
  async function copyCommand(button, command) {
    const seq = generation;
    try {
      if (navigator.clipboard?.writeText) await navigator.clipboard.writeText(command);
      else {
        const field = document.createElement('textarea'), focus = document.activeElement;
        field.value = command; field.style.cssText = 'position:fixed;opacity:0;pointer-events:none'; document.body.append(field);
        try { field.focus({preventScroll:true}); field.select(); if (!document.execCommand('copy')) throw Error('Copy unavailable'); }
        finally { field.remove(); focus?.focus({preventScroll:true}); }
      }
      if (seq !== generation) return;
      button.classList.add('copied');
      $('#shelf-copy-status').textContent = 'Command copied';
      setTimeout(() => { button.classList.remove('copied'); if (seq === generation) $('#shelf-copy-status').textContent = ''; },2000);
    } catch {
      if (seq === generation) $('#shelf-copy-status').textContent = `Could not access the clipboard. Copy this command: ${command}`;
    }
  }
  $('#shelf-copy-list').onclick = event => copyCommand(event.currentTarget,'g list');
  $('#shelf-list').onclick = async event => {
    const button = event.target.closest('button[data-sha]');
    if (!button) return;
    if (button.classList.contains('shelf-copy')) return copyCommand(button,`g pop ${button.dataset.sha}`);
    const entry = rows.find(row => row.sha === button.dataset.sha);
    if (!entry || !confirm(`Remove “${entry.title || entry.sha}” from the shelf?`)) return;
    const seq = ++generation;
    busy = true; clearTimeout(timer); button.disabled = true; error('');
    try {
      await HeyBossUI.post('/api/action',{
        project:context.project,...(context.host ? {host:context.host} : {}),request_id:HeyBossUI.requestId(),
        operation:{action:'shelf',operation:{command:'drop',sha:entry.sha}},
      },boot,{mobile,fallback:'Could not remove the shelf item'});
      if (seq !== generation) return;
      rows = rows.filter(row => row.sha !== entry.sha); render();
      busy = false;
      await load(true);
    } catch (e) { if (seq === generation) error(e.message); }
    finally { button.disabled = false; if (seq === generation) { busy = false; schedule(); } }
  };
  $('#shelf-more').onclick = () => load();
  window.addEventListener('hashchange',() => { if (boot?.ok) navigate(); });
  document.addEventListener('visibilitychange',() => { clearTimeout(timer); if (!document.hidden && !busy) { if (!boot?.ok) bootstrap(); else if (context?.project) load(true); } });
  HeyBossUI.icons();
  await bootstrap();
})();
