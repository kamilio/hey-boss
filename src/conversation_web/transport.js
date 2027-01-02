// Load private connection settings from this origin before touching the network.
// A failed POST is never replayed here; the app owns its durable, idempotent outbox.
export const tunnelOnly=document.querySelector('meta[name="conversation-tunnel"]')?.content==='only';
let database, loaded, profile, opening, openingController, tunnel, probing, local, enrolling, enrolled=false, enrollmentChecked=false, lastRoute, networkRevision=0;
const pending=new Map();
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
// URL normalizes numeric hosts, including shortened and hexadecimal IPv4.
function checkBridge(value) {
  const url=new URL(value.bridge_url), host=url.hostname;
  if(url.protocol!=='wss:' ||
    (/^[0-9.]+$/.test(host) && !/^(127\.|10\.|192\.168\.|172\.(1[6-9]|2\d|3[01])\.)/.test(host)) ||
    (host.startsWith('[') && host!=='[::1]' && !/^\[f[cd][a-f0-9]{2}:/.test(host)))
    throw Error('This connection is retired. Connect through your Mac or its relay.');
}
async function settings() {
  loaded ??= saved().then(async value=>{
    if(value)checkBridge(value);
    if(tunnelOnly && value)await validateProfile(value);
    profile=value;status('');
  }).catch(()=>{status(tunnelOnly?'Connect this browser using a profile from your Mac.':'Remote setup cannot be saved in this browser. Wi-Fi access is still available.');});
  await loaded;return profile;
}
export async function pairingCommand() {
  const {public_key}=await (await import('/tunnel/identity.js')).getIdentity();
  return 'hey-boss chat web --pair-browser '+public_key;
}
async function validateProfile(value) {
  if(!value || typeof value!=='object' || Array.isArray(value) || 'private_key' in value ||
    ['public_key','token','bridge_url','router_public_key','tunnel_address','backend_url'].some(key=>typeof value[key]!=='string' || !value[key]) || /[\r\n]/.test(value.token))
    throw Error('Paste the complete connection profile copied by your Mac.');
  let bridge, backend;
  checkBridge(value);
  try {bridge=new URL(value.bridge_url);backend=new URL(value.backend_url);} catch {throw Error('The connection profile has an invalid address.');}
  if(location.protocol!=='https:' || bridge.protocol!=='wss:' || bridge.origin!==location.origin.replace(/^https:/,'wss:') || bridge.username || bridge.password || bridge.hash)
    throw Error('This connection profile belongs to a different website. Open the website configured on your Mac.');
  if(backend.protocol!=='https:' || backend.username || backend.password || backend.hash || backend.search || backend.pathname!=='/')
    throw Error('The Mac connection must use an HTTPS address without credentials.');
  if(value.local_url!==undefined) {
    const expected=new URL(location.origin);expected.port='8443';
    if(typeof value.local_url!=='string' || ![expected.origin,expected.origin+'/'].includes(value.local_url) ||
      expected.origin===location.origin || expected.hostname.replace(/\.$/,'').endsWith('.local'))
      throw Error('The Wi-Fi connection must use this website’s HTTPS hostname on port 8443.');
  }
  const address=value=>typeof value==='string' && /^\d+\.\d+\.\d+\.\d+$/.test(value) && value.split('.').every(part=>String(Number(part))===part && Number(part)<=255);
  if(!address(value.tunnel_address) || (value.backend_address!==undefined && !address(value.backend_address)) ||
    (value.dns_server!==undefined && !address(value.dns_server)) || (value.ca_certificate!==undefined && typeof value.ca_certificate!=='string'))
    throw Error('The connection profile has invalid tunnel settings.');
  try {
    const key=atob(value.router_public_key);
    if(key.length!==32 || btoa(key)!==value.router_public_key || ![...key].some(char=>char.charCodeAt(0)!==0))throw Error();
  } catch {throw Error('The connection profile has an invalid router key.');}
  const {public_key}=await (await import('/tunnel/identity.js')).getIdentity();
  if(value.public_key!==public_key)throw Error('This profile belongs to a different browser. Copy this browser’s command and run it on your Mac.');
}
export async function pairProfile(text) {
  if(!tunnelOnly)throw Error('Use the pairing code shown by your Mac.');
  let next;
  try {next=JSON.parse(text);} catch {throw Error('Paste the connection profile copied by your Mac.');}
  await validateProfile(next);
  return navigator.locks.request('conversation-pair',async()=>{
    const previous=await saved();
    if(previous && (previous.backend_url!==next.backend_url || previous.router_public_key!==next.router_public_key))
      throw Error('This browser is paired with another Mac. Use a different browser profile for that Mac.');
    if(!previous && Object.keys(localStorage).some(key=>key.startsWith('conversation-send:') && JSON.parse(localStorage.getItem(key))?.chat!==null))
      throw Error('Cancel the messages saved for the previous connection before pairing this browser again.');
    openingController?.abort();
    if(opening)await opening.catch(()=>{});
    if(tunnel){const old=tunnel;tunnel=null;await old.close();}
    let candidate;
    try {
      const module=await import('/tunnel/tunnel.js'), signal=AbortSignal.timeout(25000);
      candidate=await module.connect(next,undefined,signal);
      const response=await candidate.request('/api',{method:'POST',headers:{'Content-Type':'application/json',Authorization:'Bearer '+next.token},body:JSON.stringify({action:'state'}),signal});
      if(!response.ok)throw Error();
      const state=JSON.parse(new TextDecoder().decode(await response.arrayBuffer()));
      if(state.status!=='ok' || typeof state.chat!=='string' || !state.chat)throw Error();
      await saved(next);
      profile=next;loaded=Promise.resolve();tunnel=candidate;local=undefined;route('Private tunnel');status('');
    } catch {
      await candidate?.close();
      throw Error('Could not verify the connection. Keep your Mac online and paste a fresh profile copied by it.');
    }
  });
}
function status(message) { dispatchEvent(new CustomEvent('phone-connection',{detail:message})); }
function route(value) {
  if(lastRoute===value)return;
  lastRoute=value;dispatchEvent(new CustomEvent('phone-route',{detail:value}));
}
async function reachable() {
  if(local!==undefined)return local;
  const revision=networkRevision;
  probing ??= fetch(tunnelOnly?new URL('/health',profile.local_url):'/health',{
    cache:'no-store',...(tunnelOnly?{credentials:'omit',redirect:'error'}:{}),signal:AbortSignal.timeout(1200)})
    .then(async response=>{
      const next=response.ok && (await response.json()).local===true;
      if(revision===networkRevision){
        local=next;
        // A healthy LAN can take over even while the remote stream is idle.
        if(local && tunnel)dispatchEvent(new Event('phone-lan-ready'));
        if(local && !tunnel)openingController?.abort();
      }
      return local;
    })
    .catch(()=>{if(revision===networkRevision)local=false;return local;})
    .finally(()=>{if(revision===networkRevision)probing=null;});
  // Once away from the LAN, probing must never stall voice or agent traffic.
  return tunnel || opening ? false : probing;
}
function headers(options) {
  const headers=new Headers(options.headers);
  if(profile?.token)headers.set('Authorization','Bearer '+profile.token);
  return headers;
}
async function enroll() {
  if(enrolling || enrolled || enrollmentChecked)return;
  enrollmentChecked=true;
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
    checkBridge(next);
    await saved(next);
    const changed=profile && JSON.stringify(profile)!==JSON.stringify(next);
    profile=next;
    if(changed && tunnel){const previous=tunnel;tunnel=null;await previous.close();}
    enrolled=true;status('');
  })().catch(error=>status(error.message)).finally(()=>{enrolling=null;});
  return enrolling;
}
async function connection(signal) {
  signal?.throwIfAborted();
  if(tunnel?.closed)tunnel=null;
  if(tunnel)return tunnel;
  if(!opening){
    const controller=openingController=new AbortController();
    opening=(async()=>{
      const module=await import('/tunnel/tunnel.js');
      try {
        const active=await module.connect(profile,undefined,controller.signal);
        if(controller.signal.aborted){await active.close();return null;}
        return tunnel=active;
      } catch(error) {if(controller.signal.aborted)return null;throw error;}
    })().finally(()=>{opening=null;if(openingController===controller)openingController=null;});
  }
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
  if(tunnelOnly && (!profile || path!=='/api'))return new Response(null,{status:403});
  const nearby=tunnelOnly ? profile.local_url && reachable() : !profile || reachable();
  // Discover the LAN and establish the tunnel together; only the chosen route sends.
  const connecting=profile && local!==true ? connection(options.signal) : null;
  const useLocal=connecting ? await Promise.race([
    Promise.resolve(nearby).then(available=>available || connecting.then(()=>false)),
    connecting.then(()=>local===true,async error=>{
      options.signal?.throwIfAborted();
      if(await nearby)return true;
      throw error;
    }),
  ]) : await nearby;
  options.signal?.throwIfAborted();
  // Without a saved profile, ordinary local login remains available.
  if(useLocal) {
    try {
      const response=await fetch(tunnelOnly?new URL('/api',profile.local_url):path,{...options,headers:headers(options),
        ...(tunnelOnly?{credentials:'omit',redirect:'error',cache:'no-store'}:{})});
      if(response.ok) {
        local=true;route('Wi-Fi');openingController?.abort();
        if(tunnel){
          const previous=tunnel;tunnel=null;
          const requests=pending.get(previous);
          if(requests)requests.timer=setTimeout(()=>{void previous.close();},30000);
          else void previous.close();
        }
        if(!tunnelOnly)void enroll();
      }
      if(tunnelOnly && !response.ok){local=false;}
      return response;
    } catch(error) {
      if(!options.signal?.aborted || options.signal.reason?.name==='TimeoutError'){local=false;}
      throw error;
    }
  }
  const active=await (connecting || connection(options.signal));
  options.signal?.throwIfAborted();
  // A canceled connection has not sent this request; use the recovered LAN.
  if(!active || ((!tunnelOnly || profile.local_url) && local===true && active!==tunnel))return request(path,options);
  let requests=pending.get(active);
  if(!requests){requests={count:0,timer:null};pending.set(active,requests);}
  requests.count++;
  try {
    const response=await active.request(path,{...options,headers:headers(options)});
    if(response.ok && active===tunnel)route('Private tunnel');
    if(response.headers.get('Content-Type')?.includes('application/x-ndjson'))return response;
    const bytes=await response.arrayBuffer();
    return new Response(bytes,{status:response.status,headers:response.headers});
  } catch(error) {
    if(active.closed && tunnel===active)tunnel=null;
    throw error;
  } finally {
    if(!--requests.count){
      pending.delete(active);clearTimeout(requests.timer);
      if(active!==tunnel)await active.close();
    }
  }
}
export function leave(body) {
  if(!tunnelOnly && local===true)navigator.sendBeacon('/api',body);
}
export function networkChanged() {
  networkRevision++;probing=null;enrollmentChecked=false;
  if(!profile || (tunnelOnly && !profile.local_url))return;
  local=undefined;
  if(tunnel || opening)void reachable();
}
addEventListener('online',networkChanged);
addEventListener('pageshow',event=>{if(event.persisted)networkChanged();});
document.addEventListener('visibilitychange',()=>{if(!document.hidden)networkChanged();});
navigator.connection?.addEventListener('change',networkChanged);
