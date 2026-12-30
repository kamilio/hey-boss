window.media = window.HeyBossMedia.mount(document.getElementById('presentationMedia'), {
  retry:()=>window.webkit.messageHandlers.media.postMessage('retry')
});
window.webkit.messageHandlers.media.postMessage('ready');
