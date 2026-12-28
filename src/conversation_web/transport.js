// Load private connection settings from this origin before touching the network.
// A failed POST is never replayed here; the app owns its durable, idempotent outbox.
let database, loaded, profile, opening, tunnel, probing, local, checked=0, enrolling, enrolled=0, lastRoute;
async function saved(value) {
  database ??= new Promise((resolve,reject)=>{
    const request=indexedDB.open('conversation-access',1);
    request.onupgradeneeded=()=>request.result.createObjectStore('keys');
    request.onsuccess=()=>resolve(request.result);request.onerror=()=>reject(request.error);
  }).catch(error=>{database=null;throw error;});
  const db=await database;
  return new Promise((resolve,reject)=>{
    const transaction=db.transaction('keys',value===undefined?'readonly':'readwrite');
    const store=transaction.objectStore('keys');
    const request=value===undefined?store.get('phone'):store.put(value,'phone');
    transaction.oncomplete=()=>resolve(request.result);
    transaction.onabort=transaction.onerror=()=>reject(transaction.error || request.error);
  });
}
async function settings() {
  loaded ??= saved().then(value=>{profile=value;status(value?'Remote connection saved.':'');}).catch(()=>{status('Remote setup cannot be saved in this browser. Wi-Fi access is still available.');});
  await loaded;return profile;
}
function status(message) { dispatchEvent(new CustomEvent('phone-connection',{detail:message})); }
function route(value) {
  if(lastRoute===value)return;
  lastRoute=value;dispatchEvent(new CustomEvent('phone-route',{detail:value}));
}
async function reachable() {
  if(Date.now()-checked<5000)return local;
  probing ??= fetch('/health',{cache:'no-store',signal:AbortSignal.timeout(1200)})
    .then(async response=>local=response.ok && (await response.json()).local===true)
    .catch(()=>local=false).finally(()=>{checked=Date.now();probing=null;});
  // Once away from the LAN, probing must never stall voice or agent traffic.
  return local===false?false:probing;
}
function headers(options) {
  const headers=new Headers(options.headers);
  if(profile?.token)headers.set('Authorization','Bearer '+profile.token);
  return headers;
}
async function enroll() {
  if(enrolling || Date.now()-enrolled<60000)return;
  enrolling=(async()=>{
    const health=await fetch('/health',{cache:'no-store',signal:AbortSignal.timeout(1200)});
    if(health.status===404)return;
    if(!health.ok)throw Error('Could not check remote setup on your Mac.');
    if(!(await health.json()).enrollment){status('Wi-Fi only. Configure remote access on your Mac to connect away from home.');return;}
    const {public_key}=await (await import('/tunnel/identity.js')).getIdentity();
    const response=await fetch('/enroll',{method:'POST',headers:headers({headers:{'Content-Type':'application/json'}}),body:JSON.stringify({public_key}),signal:AbortSignal.timeout(20000)});
    // Older local servers still support conversations while they are upgraded.
    if(response.status===404)return;
    if(!response.ok)throw Error('Remote setup needs attention on your Mac. Retrying while connected.');
    const next=await response.json();
    if(next.configured===false){status('Wi-Fi only. Configure the WireGuard bridge on your Mac to connect away from home.');return;}
    if(!next.token || !next.bridge_url || !next.router_public_key || !next.tunnel_address || !next.backend_url)throw Error('Incomplete remote connection settings.');
    await saved(next);
    const changed=profile && JSON.stringify(profile)!==JSON.stringify(next);
    profile=next;
    if(changed && tunnel){const previous=tunnel;tunnel=null;await previous.close();}
    enrolled=Infinity;status('Remote connection saved.');
  })().catch(error=>status(error.message)).finally(()=>{if(enrolled!==Infinity)enrolled=Date.now();enrolling=null;});
  return enrolling;
}
async function connection(signal) {
  signal?.throwIfAborted();
  if(tunnel)return tunnel;
  opening ??= (async()=>{
    const module=await import('/tunnel/tunnel.js');
    tunnel=await module.connect(profile);return tunnel;
  })().finally(()=>{opening=null;});
  if(!signal)return opening;
  return new Promise((resolve,reject)=>{
    const finish=(error,value)=>{signal.removeEventListener('abort',abort);error?reject(error):resolve(value);};
    const abort=()=>finish(signal.reason);
    signal.addEventListener('abort',abort,{once:true});
    opening.then(value=>finish(null,value),error=>finish(error));
    if(signal.aborted)abort();
  });
}
export async function request(path, options) {
  await settings();
  options.signal?.throwIfAborted();
  // Without a saved profile, ordinary local login remains available.
  if(!profile || await reachable()) {
    try {
      const response=await fetch(path,{...options,headers:headers(options)});
      if(response.ok && tunnel){const previous=tunnel;tunnel=null;await previous.close();}
      if(response.ok) {local=true;checked=Date.now();route('Wi-Fi');void enroll();}
      return response;
    } catch(error) {
      if(!options.signal?.aborted || options.signal.reason?.name==='TimeoutError'){local=false;checked=Date.now();}
      throw error;
    }
  }
  const active=await connection(options.signal);
  options.signal?.throwIfAborted();
  try {
    const response=await active.request(path,{...options,headers:headers(options)});
    const bytes=await response.arrayBuffer();
    if(response.ok)route('Private tunnel');
    return new Response(bytes,{status:response.status,headers:response.headers});
  } catch(error) {
    if(options.signal?.aborted)throw error;
    if(tunnel===active)tunnel=null;
    await active.close();throw error;
  }
}
export function leave(body) {
  if(local===true)navigator.sendBeacon('/api',body);
}
addEventListener('online',()=>{checked=0;});
addEventListener('pageshow',()=>{checked=0;});
