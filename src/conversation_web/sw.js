'use strict';
const cacheName = 'conversations-shell-__REVISION__';
const assets = ['/', '/app.js', '/transport.js', '/connection.json', '/app.css', '/components.css', '/brand.png', '/icon.png', '/manifest.webmanifest', '/mic.js', '/tunnel/tunnel.js', '/tunnel/http.js', '/tunnel/identity.js', '/tunnel/pkg/hey_tunnel.js', '/tunnel/pkg/hey_tunnel_bg.wasm'];
self.addEventListener('install', event => {
  event.waitUntil(caches.open(cacheName).then(cache=>cache.addAll(assets.map(url=>new Request(url,{cache:'reload'})))));
});
self.addEventListener('activate', event => {
  event.waitUntil(caches.keys().then(names=>Promise.all(names.filter(name=>name.startsWith('conversations-shell-') && name!==cacheName).map(name=>caches.delete(name)))).then(()=>self.clients.claim()));
});
async function repair(cache) {
    const worker=await fetch('/sw.js',{cache:'no-store'});
    if(!worker.ok || !(await worker.text()).includes("'"+cacheName+"'")) {
      await self.registration.update();
      throw Error('App update ready. Close and reopen Conversations.');
    }
    await cache.addAll(assets.map(url=>new Request(url,{cache:'reload'})));
}
// Keep each release together. Updates activate after existing tabs close.
self.addEventListener('fetch', event => {
  const url = new URL(event.request.url);
  if(event.request.method!=='GET' || url.origin!==location.origin)return;
  const asset=event.request.mode==='navigate' && url.pathname==='/'?'/':url.pathname;
  if(!assets.includes(asset) || (url.search && event.request.mode!=='navigate'))return;
  event.respondWith(caches.open(cacheName).then(async cache=>{
    const saved=await cache.match(asset);
    if(saved)return saved;
    await repair(cache);
    return cache.match(asset);
  }));
});
// Confirm this worker's complete release, including WASM, before showing readiness.
self.addEventListener('message', event => {
  if(event.data!=='check-offline')return;
  event.waitUntil(caches.open(cacheName).then(async cache=>{
    const present=await Promise.all(assets.map(asset=>cache.match(asset)));
    if(!present.every(Boolean))await repair(cache);
    event.ports[0]?.postMessage(true);
  }).catch(()=>event.ports[0]?.postMessage(false)));
});
