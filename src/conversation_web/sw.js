'use strict';
const revision = '__REVISION__';
const cacheName = 'conversations-shell-'+revision;
const assets = __ASSETS__;
let current, repairing, activating;
const pointer = '/__conversation_shell__';
async function shell() {
  return current ??= caches.open(cacheName).then(async cache=>{
    const saved=await cache.match(pointer);
    return saved?caches.open(await saved.text()):cache;
  }).catch(error=>{current=null;throw error;});
}
async function release() {
  const response=await fetch('/release.json',{cache:'no-store',signal:AbortSignal.timeout(4000)});
  if(!response.ok)throw Error('Release check unavailable');
  const value=await response.json();
  if(value.revision!==revision || JSON.stringify(value.assets)!==JSON.stringify(assets))throw Error('Release changed during download');
}
async function fill(cache) {
  await release();
  await cache.addAll(assets.map(url=>new Request(url,{cache:'reload',signal:AbortSignal.timeout(20000)})));
  const app=await cache.match('/app.js'), header=app.headers.get('X-Conversations-Revision');
  if(header ? header!==revision : !(await app.text()).trimEnd().endsWith('/* Conversations-Revision: '+revision+' */'))throw Error('App release does not match');
  await release();
}
self.addEventListener('install', event => {
  event.waitUntil(caches.open(cacheName).then(fill).catch(async error=>{await caches.delete(cacheName);throw error;}));
});
self.addEventListener('activate', event => {
  event.waitUntil(caches.keys().then(names=>Promise.all(names.filter(name=>name.startsWith('conversations-shell-') && name!==cacheName && !name.startsWith(cacheName+'-repair-')).map(name=>caches.delete(name)))).then(()=>self.clients.claim()));
});
async function repair() {
  return repairing ??= (async()=>{
    const name=cacheName+'-repair-'+crypto.randomUUID(), cache=await caches.open(name);
    try {
      await fill(cache);
      const base=await caches.open(cacheName), old=await base.match(pointer);
      // Publish only a complete, verified shell; a failed download leaves the old one intact.
      await base.put(pointer,new Response(name));current=Promise.resolve(cache);
      if(old)await caches.delete(await old.text()).catch(()=>{});
      return cache;
    } catch(error) {await caches.delete(name);throw error;}
  })().finally(()=>{repairing=null;});
}
async function complete(cache) {
  return (await Promise.all(assets.map(asset=>cache.match(asset)))).every(Boolean);
}
self.addEventListener('fetch', event => {
  const url = new URL(event.request.url);
  if(event.request.method!=='GET' || url.origin!==location.origin)return;
  const asset=event.request.mode==='navigate' && url.pathname==='/'?'/':url.pathname;
  if(!assets.includes(asset) || (url.search && event.request.mode!=='navigate'))return;
  event.respondWith(shell().then(async cache=>{
    const saved=await cache.match(asset);
    if(saved)return saved;
    return (await repair()).match(asset);
  }));
});
function prepare(client) {
  return new Promise(resolve=>{
    const channel=new MessageChannel();
    const timer=setTimeout(()=>{channel.port1.close();resolve(false);},2000);
    channel.port1.onmessage=event=>{clearTimeout(timer);channel.port1.close();resolve(event.data===true);};
    client.postMessage({type:'prepare-release',revision},[channel.port2]);
  });
}
async function activate() {
  return activating ??= (async()=>{
    const clients=await self.clients.matchAll({type:'window',includeUncontrolled:true});
    const ready=await Promise.all(clients.filter(client=>new URL(client.url).pathname==='/').map(prepare));
    if(ready.every(Boolean)){await self.skipWaiting();return true;}
    for(const client of clients)client.postMessage({type:'release-deferred',revision});
    return false;
  })().finally(()=>{activating=null;});
}
self.addEventListener('message', event => {
  event.waitUntil((async()=>{
    const type=event.data?.type || event.data;
    if(type==='check-offline') {
      if(!await complete(await shell()))await repair();
      return true;
    }
    if(type==='release-status') {
      const saved=await (await caches.open(cacheName)).match(pointer);
      return {revision,cacheName:saved?await saved.text():cacheName,complete:await complete(await shell())};
    }
    if(type==='repair-release'){await repair();return {revision};}
    if(type==='activate-release')return activate();
  })().then(value=>event.ports[0]?.postMessage(value)).catch(error=>event.ports[0]?.postMessage(event.data==='check-offline'?false:{error:error.message})));
});
