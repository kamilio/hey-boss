"use strict";
const HeyBossHTML = (() => {
  const previews = new Set();
  const dark = matchMedia("(prefers-color-scheme: dark)");
  const channel = "hey-boss-html";
  const originals = new WeakMap();
  const sourceOf = node => (node.classList?.contains('circuit-preview') ? node.querySelector('pre')?.outerHTML : null) ?? node.outerHTML ?? node.textContent;
  let serial = 0;
  let lastScroll = -Infinity, reloadTimer;
  const scrolling = () => performance.now() - lastScroll < 200;
  addEventListener('scroll', () => { lastScroll = performance.now(); }, {passive:true,capture:true});
  let wheelMotion;
  let localEmbedVersion = 0;
  function localEmbedURL(source) {
    return new URL('/html-file?source=' + encodeURIComponent(source) + '&v=' + (++localEmbedVersion), document.baseURI).href;
  }
  function reloadLocalEmbeds(sources) {
    if (location.protocol !== 'hey-boss-preview:') return;
    const targets = new Set(sources);
    const run = () => {
      if (scrolling()) { setTimeout(run, 200); return; }
      for (const frame of document.querySelectorAll('.markdown iframe[data-local-html]')) {
        const source = frame.dataset.localHtml;
        if (source && targets.has(source)) frame.src = localEmbedURL(source);
      }
    };
    run();
  }
  function cancelWheel() {
    if (wheelMotion) cancelAnimationFrame(wheelMotion.frame);
    wheelMotion = null;
  }
  // Called only for coarse native wheel events; trackpad events stay in WebKit.
  function wheel(delta, x, y) {
    let target = document.elementFromPoint(x,y);
    while (target && target !== document.scrollingElement) {
      const style = getComputedStyle(target);
      const canMove = delta < 0 ? target.scrollTop > 0 : target.scrollTop + target.clientHeight < target.scrollHeight - 1;
      if (canMove && /^(auto|scroll)$/.test(style.overflowY)) break;
      target = target.parentElement;
    }
    target ??= document.scrollingElement;
    if (!target) return;
    if (wheelMotion?.target !== target) cancelWheel();
    if (!wheelMotion) wheelMotion = {target, destination:target.scrollTop, position:target.scrollTop, time:performance.now(), direction:Math.sign(delta), frame:0};
    const motion = wheelMotion;
    if (motion.direction !== Math.sign(delta)) motion.destination = motion.position = target.scrollTop;
    motion.direction = Math.sign(delta);
    motion.destination = Math.max(0,Math.min(target.scrollHeight-target.clientHeight,motion.destination+delta));
    if (motion.frame) return;
    function frame(now) {
      const remaining = motion.destination-motion.position;
      motion.position += Math.abs(remaining) < .25 ? remaining : remaining * (1-Math.exp(-(now-motion.time)/35));
      motion.time = now; lastScroll = now;
      target.scrollTop = motion.position;
      if (Math.abs(motion.destination-motion.position) < .25) { target.scrollTop = motion.destination; wheelMotion = null; }
      else motion.frame = requestAnimationFrame(frame);
    }
    motion.frame = requestAnimationFrame(frame);
  }
  function theme(root) {
    const css = getComputedStyle(root), global = getComputedStyle(document.documentElement);
    const color = (name, fallback) => global.getPropertyValue(name).trim() || fallback;
    return {dark: global.colorScheme === "dark" || (global.colorScheme.includes("dark") && dark.matches), variables:{
      "--background":color("--bg", "transparent"), "--foreground":css.color,
      "--muted":color("--hover", "#80808012"), "--muted-foreground":color("--muted", "#808080"),
      "--card":color("--solid", "#fff"), "--card-foreground":css.color,
      "--border":color("--line", "#80808030"), "--input":color("--input", "#80808012"),
      "--primary":color("--primary-bg", color("--accent", "#4655b5")), "--primary-foreground":color("--primary-text", "#fff"),
      "--accent":color("--accent", "#4655b5"), "--accent-foreground":css.color,
      "--accent-surface":color("--accent-soft", "#5367c313"), "--ring":color("--accent", "#4655b5"),
      "--destructive":color("--danger", "#b64559"), "--success":color("--green", "#20745d"), "--warning":color("--warning", "#af740e"),
      "--chart-1":color("--accent", "#4655b5"), "--chart-2":color("--green", "#20745d"), "--chart-3":color("--warning", "#af740e"), "--chart-4":color("--purple", "#8560b0"), "--chart-5":color("--danger", "#b64559"), "--chart-6":color("--active", "#168179"),
      "--radius":"10px", "--font-sans":css.fontFamily, "--font-mono":"ui-monospace, SFMono-Regular, Menlo, monospace"
    }};
  }
  function send(item, type, extra = {}) {
    item.frame?.contentWindow?.postMessage({channel,type,...extra}, "*");
  }
  function failed(item, message) {
    if (!item.figure.isConnected) return;
    item.status.textContent = message;
    item.status.hidden = false;
    item.figure.dataset.state = "error";
    item.source.open = true;
    clearTimeout(item.timer);
  }
  function load(item) {
    clearTimeout(item.loadTimer);
    if (!item.figure.isConnected) return;
    if (scrolling()) { item.loadTimer = setTimeout(() => load(item),200); return; }
    observer.unobserve(item.figure);
    if (!item.figure.isConnected || item.frame) return;
    const frame = document.createElement("iframe");
    item.frame = frame;
    frame.title = "Interactive HTML preview";
    frame.setAttribute("sandbox", "allow-scripts");
    frame.setAttribute("referrerpolicy", "no-referrer");
    frame.setAttribute("scrolling", "no");
    frame.setAttribute("allow", "camera 'none'; microphone 'none'; geolocation 'none'; clipboard-read 'none'; clipboard-write 'none'");
    frame.src = new URL("/html-preview", document.baseURI).href;
    let loads = 0;
    frame.addEventListener("load", () => {
      if (++loads === 1) {
        send(item,"init",{html:item.code.textContent,theme:theme(item.figure)});
      } else if (loads > 2) {
        // Navigation ends a preview's authority to send messages to the host.
        frame.remove(); item.frame = null;
        failed(item,"This preview left its document. The HTML source is shown below.");
      }
    });
    item.timer = setTimeout(() => failed(item,"The preview could not load. The HTML source is shown below."), 10000);
    item.stage.append(frame);
    item.figure.dataset.state = "loading";
    item.status.textContent = "Loading preview…";
  }
  const observer = new IntersectionObserver(entries => {
    for (const entry of entries) if (entry.isIntersecting) {
      const item = [...previews].find(item => item.figure === entry.target);
      if (item) load(item);
    }
  }, {rootMargin:"300px"});
  function mount(root) {
    const article = root.matches?.('article') ? root : root.querySelector('article');
    if (article) for (const node of article.childNodes) if (!originals.has(node)) originals.set(node,sourceOf(node));
    window.HeyBossCircuits?.mountMarkdown(root);
    if (location.protocol === "hey-boss-preview:") {
      for (const input of root.querySelectorAll('input[type="checkbox"][data-task-line]:not([data-native-task])')) {
        input.dataset.nativeTask = ''; input.disabled = false;
        input.addEventListener("change", () => window.webkit?.messageHandlers?.artifactTask?.postMessage({line:Number(input.dataset.taskLine),checked:input.checked}));
      }
      for (const image of root.querySelectorAll("article img[src]")) {
        const source = image.getAttribute("src");
        if (source && !/^(data:|hey-boss-preview:)/i.test(source)) image.src = new URL("/image?source=" + encodeURIComponent(source),document.baseURI).href;
      }
    }
    for (const frame of root.querySelectorAll('.markdown iframe:not([data-local-html])')) {
      if (frame.closest('.html-preview')) continue;
      const source = frame.getAttribute('src');
      if (/^https?:\/\//i.test(source || '')) continue;
      if (!source || !/^file:\/\//i.test(source)) { frame.remove(); continue; }
      if (location.protocol === 'hey-boss-preview:') {
        frame.dataset.localHtml = source;
        frame.title ||= 'Local HTML preview';
        frame.src = localEmbedURL(source);
      } else {
        const link = document.createElement('a');
        link.href = source; link.textContent = 'Open local HTML file';
        link.title = 'Local HTML embeds render in the native reader.';
        if (originals.has(frame)) originals.set(link,originals.get(frame));
        frame.replaceWith(link);
      }
    }
    for (const code of root.querySelectorAll(".markdown pre > code.language-html-render, pre > code.language-html-render")) {
      if (code.closest(".html-preview") || !code.closest(".markdown")) continue;
      const pre = code.parentElement, figure = document.createElement("figure");
      figure.className = "html-preview"; figure.dataset.state = "waiting";
      figure.innerHTML = '<figcaption><span>HTML preview</span><div><button type="button" data-expand disabled>Expand</button></div></figcaption><dialog open class="html-preview-stage" role="presentation"><div class="html-preview-fullscreen-bar"><strong>HTML preview</strong><button type="button" data-close aria-label="Close HTML preview">Close <kbd>Esc</kbd></button></div></dialog><p class="html-preview-status" role="status">Preview loads when visible.</p><details class="html-preview-source"><summary>HTML source</summary></details>';
      if (originals.has(pre)) originals.set(figure,originals.get(pre));
      pre.replaceWith(figure);
      const source = figure.querySelector("details"), stage = figure.querySelector("dialog"), expand = figure.querySelector("[data-expand]");
      source.append(pre);
      stage.id = "html-preview-" + (++serial); expand.setAttribute("aria-controls",stage.id);
      const item = {figure,code,source,stage,expand,status:figure.querySelector("[role=status]"),frame:null,ready:false};
      previews.add(item); observer.observe(figure);
      const close = () => { if (stage.matches(":modal")) stage.close(); };
      expand.addEventListener("click", () => {
        stage.close(); stage.setAttribute("role","dialog"); stage.setAttribute("aria-label","Expanded HTML preview"); stage.showModal();
      });
      stage.querySelector("[data-close]").addEventListener("click",close);
      stage.addEventListener("cancel", event => {event.preventDefault();close();});
      stage.addEventListener("close", () => {
        if (stage.matches(":modal")) return;
        stage.setAttribute("open",""); stage.setAttribute("role","presentation"); stage.removeAttribute("aria-label");
        if (figure.isConnected) expand.focus({preventScroll:true});
      });
    }
  }
  function resize(item, height) {
    clearTimeout(item.resizeTimer);
    if (!item.figure.isConnected) return;
    if (scrolling()) { item.resizeTimer = setTimeout(() => resize(item,height),200); return; }
    const value = Math.max(1,Math.ceil(height)) + "px";
    if (item.frame.style.height !== value) item.frame.style.height = value;
  }
  addEventListener("message", event => {
    const data = event.data;
    if (data?.channel !== channel) return;
    const item = [...previews].find(item => item.frame?.contentWindow === event.source);
    if (!item || !item.figure.isConnected) return;
    if (data.type === "ready") {
      item.ready = true; clearTimeout(item.timer); item.expand.disabled = false;
      if (item.figure.dataset.state !== "error") {item.figure.dataset.state="ready";item.status.hidden=true;}
    } else if (data.type === "size" && Number.isFinite(data.height) && data.height > 0) {
      resize(item,data.height);
    } else if (data.type === "error") {
      failed(item,typeof data.message === "string" ? data.message.slice(0,180) : "The preview could not run. Check its HTML source.");
    } else if (data.type === "escape") {
      if (item.stage.matches(":modal")) item.stage.close();
    } else if (data.type === "link" && document.activeElement === item.frame && navigator.userActivation?.isActive && typeof data.url === "string" && /^https?:\/\//i.test(data.url)) {
      window.open(data.url,"_blank","noopener,noreferrer");
    }
  });
  function refreshTheme() {for (const item of previews) send(item,"theme",{theme:theme(item.figure)});}
  // Reparenting even the same iframe reloads its browsing context. Replace only
  // the siblings around unchanged Markdown, keeping its entire ancestor path
  // connected when a comment or sidebar changes.
  function replaceContent(root, html, keep) {
    if (!keep || !root.contains(keep)) {root.innerHTML=html;return;}
    const template=document.createElement("template");template.innerHTML=html;
    let current=keep,next=template.content.querySelector("#"+CSS.escape(keep.id));
    if (!next) {root.innerHTML=html;return;}
    while (next) {
      const parent=current.parentNode,target=next.parentNode;
      const before=[],after=[];let passed=false;
      for (const node of target.childNodes) {
        if (node===next) {passed=true;continue;}
        (passed?after:before).push(node);
      }
      for (const node of [...parent.childNodes]) if(node!==current)node.remove();
      current.before(...before);current.after(...after);
      if (parent===root) return;
      for (const attribute of [...parent.attributes]) if(!target.hasAttribute(attribute.name))parent.removeAttribute(attribute.name);
      for (const attribute of target.attributes) parent.setAttribute(attribute.name,attribute.value);
      current=parent;next=target;
    }
  }
  dark.addEventListener("change",refreshTheme);
  new MutationObserver(refreshTheme).observe(document.documentElement,{attributes:true,attributeFilter:["class","style","data-theme"]});
  let queued = false;
  const mutations = new MutationObserver(records => {
    for (const item of previews) if (!item.figure.isConnected) {
      observer.unobserve(item.figure); clearTimeout(item.timer); clearTimeout(item.loadTimer); clearTimeout(item.resizeTimer); if (item.stage.matches(":modal")) item.stage.close(); previews.delete(item);
    }
    if (queued || !records.some(record => [...record.addedNodes].some(node => node.nodeType === 1 && (node.matches?.(".markdown,pre,code,iframe") || node.querySelector?.(".markdown,pre > code.language-html-render,iframe"))))) return;
    queued = true; requestAnimationFrame(() => {queued=false;mount(document);});
  });
  function start() {
    mount(document);mutations.observe(document.body,{childList:true,subtree:true});
  }
  function update(article, html) {
    const position = scrollY;
    const anchor = position > 0 ? [...article.children].find(node => node.getBoundingClientRect().bottom > 0) : null;
    const top = anchor?.getBoundingClientRect().top;
    const next = document.createElement('template'); next.innerHTML = html;
    const previous = new Map();
    for (const node of article.childNodes) {
      const key = originals.get(node) ?? sourceOf(node);
      if (!previous.has(key)) previous.set(key,[]);
      previous.get(key).push(node);
    }
    let cursor = article.firstChild;
    for (const node of [...next.content.childNodes]) {
      const keep = previous.get(sourceOf(node))?.shift();
      if (keep?.parentNode === article) {
        // Never detach retained frames: reparenting reloads their documents.
        while (cursor && cursor !== keep) { const old = cursor; cursor = cursor.nextSibling; old.remove(); }
        cursor = keep.nextSibling;
      } else { article.insertBefore(node,cursor); }
    }
    while (cursor) { const old = cursor; cursor = cursor.nextSibling; old.remove(); }
    mount(article);
    if (anchor?.isConnected) window.scrollBy(0,anchor.getBoundingClientRect().top-top);
    else window.scrollTo(0,position);
  }
  function reload(html) {
    clearTimeout(reloadTimer);
    // Let the compositor finish the gesture before replacing document content.
    if (scrolling()) { reloadTimer=setTimeout(()=>reload(html),200); return; }
    const next = new DOMParser().parseFromString(html, 'text/html').querySelector('article');
    const article = document.querySelector('article');
    if (!next || !article) throw new Error('Missing document');
    update(article,next.innerHTML);
  }
  if (document.readyState === "loading") document.addEventListener("DOMContentLoaded",start,{once:true}); else start();
  return {mount,replaceContent,update,reload,reloadLocalEmbeds,scrolling,wheel,cancelWheel};
})();
