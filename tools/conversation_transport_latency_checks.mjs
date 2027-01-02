// Real browser storage/HTTPS routing; a controlled tunnel isolates route-selection delays.
import assert from 'node:assert/strict';
import {createServer} from 'node:https';
import {execFileSync} from 'node:child_process';
import {readFile,mkdtemp,rm} from 'node:fs/promises';
import {createRequire} from 'node:module';
import {fileURLToPath} from 'node:url';
import path from 'node:path';
const require=createRequire(import.meta.url);
const {webkit,chromium}=require(process.env.PLAYWRIGHT_CORE || 'playwright-core');
const root=fileURLToPath(new URL('..',import.meta.url));
const work=await mkdtemp(path.join(root,'.conversation-transport-'));
process.env.TMPDIR=work;
const key=path.join(work,'key.pem'),cert=path.join(work,'cert.pem');
execFileSync('openssl',['req','-x509','-newkey','rsa:2048','-nodes','-keyout',key,'-out',cert,'-subj','/CN=localhost','-days','1'],{stdio:'ignore'});
const tls={key:await readFile(key),cert:await readFile(cert)};
const transport=await readFile(path.join(root,'src/conversation_web/transport.js'));
const publicKey=Buffer.alloc(32,1).toString('base64');
let fixture,origin;
const timers=new Set();
const delay=ms=>new Promise(resolve=>{const timer=setTimeout(()=>{timers.delete(timer);resolve();},ms);timers.add(timer);});
const handle=async(req,res)=>{
  res.setHeader('Access-Control-Allow-Origin',origin);
  res.setHeader('Access-Control-Allow-Headers','Authorization, Content-Type');
  res.setHeader('Access-Control-Allow-Methods','POST, GET, OPTIONS');
  if(req.method==='OPTIONS'){res.writeHead(204).end();return;}
  if(req.url==='/health'){
    fixture.health++;
    const local=fixture.local;
    await delay(fixture.healthDelay);
    res.setHeader('Content-Type','application/json');res.end(JSON.stringify({local}));return;
  }
  if(req.url==='/api'){
    fixture.posts++;
    assert.equal(req.headers.authorization,'Bearer fixture-token');
    if(fixture.loseReply){req.socket.destroy();return;}
    res.setHeader('Content-Type','application/json');res.end('{"route":"local"}');return;
  }
  if(req.url==='/transport.js'){res.setHeader('Content-Type','text/javascript');res.end(transport);return;}
  if(req.url==='/tunnel/identity.js'){
    res.setHeader('Content-Type','text/javascript');res.end('export async function getIdentity(){return '+JSON.stringify({public_key:publicKey})+';}');return;
  }
  if(req.url==='/tunnel/tunnel.js'){
    res.setHeader('Content-Type','text/javascript');res.end(`
      export async function connect(profile, key, signal) {
        const f=window.fixture;f.opens++;
        await new Promise((resolve,reject)=>{
          const abort=()=>{clearTimeout(timer);f.aborts++;reject(signal.reason);};
          const timer=setTimeout(()=>{signal.removeEventListener('abort',abort);f.fail?reject(Error('Unavailable tunnel')):resolve();},f.delay);
          signal.addEventListener('abort',abort,{once:true});if(signal.aborted)abort();
        });
        let closed=false;
        return {
          get closed(){return closed;},
          async close(){closed=true;f.closes++;},
          async request(path,options){
            f.posts++;
            if(f.hold)await new Promise(resolve=>{f.release=resolve;});
            if(closed)throw Error('Closed during request');
            if(f.loseReply)throw Error('Lost tunnel reply');
            return new Response(JSON.stringify({route:'tunnel'}));
          }
        };
      }
    `);return;
  }
  res.setHeader('Content-Type','text/html');
  res.end('<!doctype html><head>'+(req.url==='/hosted'?'<meta name="conversation-tunnel" content="only">':'')+'</head>');
};
const site=createServer(tls,handle),lan=createServer(tls,handle);
try {
  await new Promise((resolve,reject)=>{site.once('error',reject);site.listen(0,'127.0.0.1',resolve);});
  await new Promise((resolve,reject)=>{lan.once('error',reject);lan.listen(0,'127.0.0.1',resolve);});
  origin='https://127.0.0.1:'+site.address().port;
  for(const [name,engine] of [['webkit',webkit],['chrome',chromium]]) {
    const browser=await engine.launch(name==='chrome'?{channel:'chrome',headless:true,args:['--ignore-certificate-errors']}:{headless:true});
    const context=await browser.newContext({ignoreHTTPSErrors:true,serviceWorkers:'block'});
    try {
      const page=await context.newPage();
      const errors=[];page.on('pageerror',error=>errors.push(String(error)));
      const setup=async(hosted=true,options={})=>{
        fixture={local:true,health:0,healthDelay:0,posts:0,loseReply:false,...options};
        await page.goto(origin+(hosted?'/hosted':'/'));
        await page.evaluate(async({origin,publicKey,localPort})=>{
          window.fixture={opens:0,aborts:0,closes:0,posts:0,delay:200};
          // Keep the profile's fixed LAN port while testing beside a running local service.
          const fetch=window.fetch;
          window.fetch=(url,options)=>{
            const target=new URL(url,location.href);
            if(target.port==='8443'){
              if(options.credentials!=='omit' || options.redirect!=='error')throw Error('Unsafe LAN request');
              target.port=localPort;return fetch(target,options);
            }
            return fetch(url,options);
          };
          await new Promise((resolve,reject)=>{
            const request=indexedDB.open('conversation-access',1);
            request.onupgradeneeded=()=>request.result.createObjectStore('keys');
            request.onsuccess=()=>{
              const db=request.result,transaction=db.transaction('keys','readwrite');
              transaction.objectStore('keys').put({public_key:publicKey,router_public_key:publicKey,
                bridge_url:origin.replace('https:','wss:')+'/tunnel',backend_url:'https://backend.internal/',
                tunnel_address:'10.0.0.2',token:'fixture-token',local_url:'https://127.0.0.1:8443'},'phone');
              transaction.oncomplete=()=>{db.close();resolve();};transaction.onerror=()=>reject(transaction.error);
            };
          });
          window.transport=await import('/transport.js');
          window.send=async(signal=AbortSignal.timeout(3000))=>(await transport.request('/api',{
            method:'POST',headers:{'Content-Type':'application/json'},body:'{"action":"state"}',signal})).json();
        },{origin,publicKey,localPort:lan.address().port});
      };
      const measured=()=>page.evaluate(async()=>{const start=performance.now(),response=await send();return {ms:performance.now()-start,...response};});
      const latencies={};
      for(const hosted of [false,true]) {
        await setup(hosted);
        let result=await measured();
        assert.equal(result.route,'local');assert.ok(result.ms<100,`${name} local startup: ${result.ms}ms`);
        latencies[hosted?'hostedLocalStartup':'localStartup']=result.ms;
        assert.equal(fixture.posts,1);assert.equal(await page.evaluate(()=>fixture.posts),0);
        // Expire the former five-second health cache without slowing down the suite.
        await page.evaluate(()=>{const now=Date.now;Date.now=()=>now()+6000;});
        fixture.healthDelay=250;
        const health=fixture.health;
        result=await measured();
        assert.equal(result.route,'local');assert.ok(result.ms<100,`${name} warm local: ${result.ms}ms`);
        assert.equal(fixture.health,health,'Warm local request waited on another health probe');
        latencies[hosted?'hostedLocalWarm':'localWarm']=result.ms;
        // A network-change event invalidates the previously healthy LAN immediately.
        fixture.local=false;fixture.healthDelay=1800;fixture.loseReply=true;
        const posts=fixture.posts;
        await page.evaluate(()=>{fixture.delay=10;dispatchEvent(new Event('online'));});
        result=await measured();
        assert.equal(result.route,'tunnel');assert.ok(result.ms<100,`${name} changed network: ${result.ms}ms`);
        assert.equal(fixture.posts,posts,'Network change sent a POST to the old LAN');
        latencies[hosted?'hostedNetworkReturn':'networkReturn']=result.ms;
      }
      await setup(true,{healthDelay:1800});
      await page.evaluate(()=>{fixture.delay=10;});
      let result=await measured();
      assert.equal(result.route,'tunnel');assert.ok(result.ms<100,`${name} parallel tunnel: ${result.ms}ms`);
      latencies.parallelTunnel=result.ms;
      result=await measured();
      assert.equal(result.route,'tunnel');assert.ok(result.ms<100,`${name} warm tunnel: ${result.ms}ms`);
      latencies.tunnelWarm=result.ms;
      assert.equal(fixture.posts,0);assert.equal(await page.evaluate(()=>fixture.opens),1);

      // A failed tunnel must not discard a reachable LAN candidate.
      await setup(true,{healthDelay:30});
      await page.evaluate(()=>{fixture.delay=0;fixture.fail=true;});
      assert.equal((await measured()).route,'local');
      assert.equal(await page.evaluate(()=>fixture.opens),1);

      // One caller aborts without canceling another caller's shared handshake.
      await setup(true,{local:false,healthDelay:1800});
      await page.evaluate(async()=>{
        fixture.delay=40;
        const abort=new AbortController();
        const canceled=send(abort.signal).catch(error=>error.name);
        const kept=send();setTimeout(()=>abort.abort(),5);
        if(await canceled!=='AbortError' || (await kept).route!=='tunnel')throw Error('Shared handshake cancellation failed');
      });
      assert.equal(await page.evaluate(()=>fixture.opens),1);
      assert.equal(await page.evaluate(()=>fixture.posts),1);

      // Health from before a network change cannot overwrite the new route.
      await setup(true,{healthDelay:100});
      await page.evaluate(()=>{fixture.delay=0;});
      assert.equal((await measured()).route,'tunnel');
      fixture.local=false;fixture.healthDelay=0;
      await page.evaluate(()=>dispatchEvent(new Event('online')));
      assert.equal((await measured()).route,'tunnel');
      await page.waitForTimeout(150);
      assert.equal((await measured()).route,'tunnel');assert.equal(fixture.posts,0);

      // A local handoff drains an accepted tunnel POST before closing it.
      fixture.local=true;
      await page.evaluate(()=>{fixture.hold=true;window.draining=send();});
      await page.waitForFunction(()=>!!fixture.release);
      await page.evaluate(()=>{fixture.hold=false;dispatchEvent(new Event('online'));});
      await measured();
      await page.waitForTimeout(30);
      assert.equal((await measured()).route,'local');
      assert.equal(await page.evaluate(()=>fixture.closes),0);
      await page.evaluate(async()=>{fixture.release();if((await draining).route!=='tunnel')throw Error('Lost draining POST');});
      assert.equal(await page.evaluate(()=>fixture.closes),1);

      // An ambiguous failed POST is returned to the durable outbox, never replayed.
      fixture.loseReply=true;
      const before=await page.evaluate(()=>fixture.posts);
      await page.evaluate(async()=>{try{await send();throw Error('Unexpected success');}catch(error){if(error.message==='Unexpected success')throw error;}});
      assert.equal(await page.evaluate(()=>fixture.posts),before);
      fixture.local=false;fixture.loseReply=false;
      await page.evaluate(()=>{fixture.hold=false;fixture.delay=0;fixture.loseReply=true;});
      await page.evaluate(async()=>{try{await send();throw Error('Unexpected success');}catch(error){if(error.message==='Unexpected success')throw error;}});
      assert.equal(await page.evaluate(()=>fixture.posts),before+1);
      assert.deepEqual(errors,[]);
      console.log(name+': '+JSON.stringify(latencies));
    } finally {await context.close();await browser.close();}
  }
} finally {
  for(const timer of timers)clearTimeout(timer);
  site.closeAllConnections();lan.closeAllConnections();
  await Promise.all([new Promise(resolve=>site.close(resolve)),new Promise(resolve=>lan.close(resolve))]);
  await rm(work,{recursive:true,force:true});
}
