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
  function render() {
    $('#shelf-list').innerHTML = rows.map(entry => {
      const date = new Date(entry.saved_at);
      const task = entry.task > 0 ? `<a href="/#${esc(new URLSearchParams({project:context.project,issue:entry.task,...(context.host ? {host:context.host} : {})}))}">Task #${entry.task}</a>` : '<span>No linked task</span>';
      return `<article class="shelf-row"><div class="shelf-info"><h2 class="shelf-title">${esc(entry.title || 'Untitled commit')}</h2><div class="shelf-meta"><code title="${esc(entry.sha)}">${esc(entry.sha.slice(0,10))}</code>${task}<time datetime="${date.toISOString()}" title="${esc(date.toLocaleString())}">Saved ${esc(date.toLocaleDateString(undefined,{month:'short',day:'numeric',year:'numeric'}))}</time></div></div><button class="button shelf-copy" type="button" data-sha="${esc(entry.sha)}" title="${esc('g apply-commit ' + entry.sha)}" aria-label="${esc('Copy unshelve command for ' + (entry.title || entry.sha))}"><span data-icon="copy"></span><span>Copy unshelve command</span></button></article>`;
    }).join('');
    HeyBossUI.icons($('#shelf-list'));
    $('#shelf-empty').hidden = rows.length !== 0;
    $('#shelf-status').textContent = rows.length ? `${rows.length}${next !== null ? '+' : ''} saved ${rows.length === 1 ? 'commit' : 'commits'}` : '';
    $('#shelf-more').hidden = next === null;
  }
  function schedule() {
    clearTimeout(timer);
    if (!document.hidden && context?.project) timer = setTimeout(() => load(true),30000);
  }
  async function load(reset = false) {
    if (busy) return;
    clearTimeout(timer);
    const seq = ++generation, current = {...context};
    const pages = reset ? Math.max(1,Math.ceil(rows.length / 100)) : 1;
    busy = true; error('');
    $('#shelf-refresh').disabled = true; $('#shelf-more').disabled = true;
    if (!rows.length) $('#shelf-status').textContent = 'Loading saved commits…';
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
      picker.update(boot.projects,project); $('#shelf-project').textContent = project.name;
      render();
    } catch (e) {
      if (seq === generation) { error(e.message); if (!rows.length) $('#shelf-status').textContent = ''; }
    } finally {
      if (seq === generation) { busy = false; $('#shelf-refresh').disabled = false; $('#shelf-more').disabled = false; schedule(); }
    }
  }
  async function navigate() {
    clearTimeout(timer); generation++; busy = false;
    const params = new URLSearchParams(location.hash.slice(1));
    const project = HeyBossUI.projectId(boot.project?.id || boot.projects[0]?.id);
    context = {project,host:mobile ? null : params.get('host') || boot.backend_host || null};
    const selected = boot.projects.find(p => p.id === project) || {id:project,name:project};
    picker.update(boot.projects,selected); $('#shelf-project').textContent = selected.name;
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
    } catch (e) { error(e.message); $('#shelf-status').textContent = ''; }
  }
  $('#shelf-list').onclick = async event => {
    const button = event.target.closest('[data-sha]');
    if (!button) return;
    const command = `g apply-commit ${button.dataset.sha}`, seq = generation;
    try {
      if (navigator.clipboard?.writeText) await navigator.clipboard.writeText(command);
      else {
        const field = document.createElement('textarea'), focus = document.activeElement;
        field.value = command; field.style.cssText = 'position:fixed;opacity:0;pointer-events:none'; document.body.append(field);
        try { field.focus({preventScroll:true}); field.select(); if (!document.execCommand('copy')) throw Error('Copy unavailable'); }
        finally { field.remove(); focus?.focus({preventScroll:true}); }
      }
      if (seq !== generation) return;
      button.classList.add('copied'); button.lastElementChild.textContent = 'Copied';
      $('#shelf-copy-status').textContent = `Command copied. Paste it into your agent in a ${$('#shelf-project').textContent} checkout.`;
      setTimeout(() => { if (button.isConnected) { button.classList.remove('copied'); button.lastElementChild.textContent = 'Copy unshelve command'; } },2000);
    } catch {
      if (seq === generation) $('#shelf-copy-status').textContent = `Could not access the clipboard. Copy this command: ${command}`;
    }
  };
  $('#shelf-more').onclick = () => load();
  $('#shelf-refresh').onclick = () => boot?.ok ? load(true) : bootstrap();
  window.addEventListener('hashchange',() => { if (boot?.ok) navigate(); });
  document.addEventListener('visibilitychange',() => { clearTimeout(timer); if (!document.hidden && context?.project && !busy) load(true); });
  HeyBossUI.icons();
  await bootstrap();
})();
