"use strict";
(() => {
  const $ = id => document.getElementById(id);
  let generation = 0;
  const node = (tag, text) => { const element = document.createElement(tag); element.textContent = text; return element; };
  async function read(url) {
    const response = await fetch(url, {cache:'no-store', signal:AbortSignal.timeout(20000)});
    const value = await response.json();
    if (!response.ok || !value.ok) throw Error(value.error?.message || 'Could not load this page.');
    return value;
  }
  async function load() {
    const ticket = ++generation;
    $('viewer-document').hidden = $('viewer-frame').hidden = $('viewer-error').hidden = true;
    $('viewer-frame').removeAttribute('src');
    document.body.classList.remove('has-page');
    $('viewer-status').hidden = false; $('viewer-status').textContent = 'Loading…';
    for (const id of ['viewer-comments', 'viewer-body', 'viewer-attachments']) {
      const previous = $(id); previous.replaceWith(previous.cloneNode(false));
    }
    try {
      const url = new URLSearchParams(location.hash.slice(1)).get('url');
      if (!url) throw Error('Use hey-boss web-url with an issue, document, or published page link.');
      const value = await read('/api/viewer?' + new URLSearchParams({url}));
      if (ticket !== generation) return;
      if (value.page) {
        document.title = value.page.name + ' · Hey Boss';
        document.body.classList.add('has-page');
        if (value.content_url) { $('viewer-frame').src = value.content_url; $('viewer-frame').title = value.page.name; $('viewer-frame').hidden = false; }
        $('viewer-status').textContent = value.page.syncing ? 'Files are syncing. Reload to check for the latest version.' : '';
        $('viewer-status').hidden = !value.page.syncing;
        return;
      }
      const route = value.route, resource = value[route.entity];
      const boot = await read('/api/bootstrap');
      if (ticket !== generation) return;
      const context = {project:route.project, host:route.host, csrf:boot.csrf, readonly:true, target:{kind:route.entity,id:route.id}};
      document.title = resource.title + ' · Hey Boss';
      $('viewer-title').textContent = resource.title;
      $('viewer-meta').textContent = route.entity === 'issue' ? `Issue #${route.id} · ${resource.state}` : 'Document';
      $('viewer-document').hidden = false;
      await HeyBossArtifacts.renderMarkdown($('viewer-body'), resource.body_html || '<p>This page is empty.</p>', context);
      if (ticket !== generation) return;
      HeyBossAttachments.mount($('viewer-attachments'), context);
      if (value.comments?.length) $('viewer-comments').append(node('h2', 'Comments'));
      for (const comment of value.comments || []) {
        const section = document.createElement('section'), body = document.createElement('div'); body.className = 'markdown';
        section.append(node('h3', HeyBossUI.actorLabel(comment.author || comment.actor)), body);
        $('viewer-comments').append(section);
        await HeyBossArtifacts.renderMarkdown(body, comment.body_html, context);
        if (ticket !== generation) return;
      }
      $('viewer-status').hidden = true;
    } catch (error) {
      if (ticket !== generation) return;
      $('viewer-status').hidden = true; $('viewer-error').textContent = error.message; $('viewer-error').hidden = false;
    }
  }
  $('viewer-copy').onclick = async () => {
    try { await navigator.clipboard.writeText(location.href); $('viewer-copy').textContent = 'Copied'; setTimeout(() => $('viewer-copy').textContent = 'Copy link', 1800); }
    catch { $('viewer-error').textContent = 'Copy the URL from your address bar.'; $('viewer-error').hidden = false; }
  };
  addEventListener('hashchange', load);
  load();
})();
