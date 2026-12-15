// Only the app shell is public. Agent requests and pairing travel through
// WireGuard; an unavailable tunnel never falls back to a public API.
let settings, opening, tunnel, credentials, remote;
async function config() {
  settings ??= fetch('/connection.json', {cache:'no-cache'}).then(async response => {
    if(!response.ok)throw Error('Connection settings are unavailable. Reload when online.');
    const value=await response.json();remote=!!value.bridge_url;return value;
  }).catch(error=>{settings=null;throw error;});
  return settings;
}
async function token(value) {
  credentials ??= new Promise((resolve,reject)=>{
    const request=indexedDB.open('conversation-access',1);
    request.onupgradeneeded=()=>request.result.createObjectStore('keys');
    request.onsuccess=()=>resolve(request.result);request.onerror=()=>reject(request.error);
  }).catch(error=>{credentials=null;throw error;});
  const db=await credentials;
  const configKey=(await config()).router_public_key+' '+(await config()).backend_url;
  return new Promise((resolve,reject)=>{
    const transaction=db.transaction('keys',value===undefined?'readonly':'readwrite');
    const store=transaction.objectStore('keys');
    const request=value===undefined?store.get(configKey):store.put(value,configKey);
    transaction.oncomplete=()=>resolve(request.result);
    transaction.onabort=transaction.onerror=()=>reject(transaction.error || request.error);
  });
}
async function connection(signal) {
  signal?.throwIfAborted();
  if(tunnel)return tunnel;
  opening ??= (async()=>{
    const module=await import('/tunnel/tunnel.js');
    tunnel=await module.connect(await config());
    return tunnel;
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
export async function identity() {
  if(!(await config()).bridge_url)return null;
  return (await (await import('/tunnel/tunnel.js')).getIdentity()).public_key;
}
export async function request(path, options) {
  if(!(await config()).bridge_url)return fetch(path,options);
  const access=path==='/api'?await token():null;
  if(path==='/api' && !access)return new Response('',{status:403});
  options.signal?.throwIfAborted();
  const active=await connection(options.signal);
  options.signal?.throwIfAborted();
  try {
    const headers=new Headers(options.headers);
    if(access)headers.set('Authorization','Bearer '+access);
    const response=await active.request(path,{...options,headers});
    // Buffer the bounded JSON reply so interrupted bodies also discard the
    // connection. Only the application retries its idempotent operations.
    const bytes=await response.arrayBuffer();
    if(path==='/pair' && response.ok)await token(options.body);
    return new Response(bytes,{status:response.status,headers:response.headers});
  } catch(error) {
    if(options.signal?.aborted)throw error;
    if(tunnel===active)tunnel=null;
    await active.close();
    throw error;
  }
}
export function leave(body) {
  // A page cannot keep WASM alive after pagehide. The saved stop is retried on
  // resume; the Mac also expires a phone voice session without heartbeats.
  if(remote===false)navigator.sendBeacon('/api',body);
}
