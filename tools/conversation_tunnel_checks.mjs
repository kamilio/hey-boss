// Real browser/WASM → WireGuard → private HTTPS fixture, with automatic onboarding.
import assert from 'node:assert/strict';
import {createServer} from 'node:http';
import {spawn, execFileSync} from 'node:child_process';
import {readFile, mkdtemp, rm} from 'node:fs/promises';
import {createRequire} from 'node:module';
import {fileURLToPath} from 'node:url';
import path from 'node:path';
import {watchFixture} from './conversation_watch_fixture.mjs';
const require=createRequire(import.meta.url);
const {webkit,chromium}=require(process.env.PLAYWRIGHT_CORE || 'playwright-core');
const root=fileURLToPath(new URL('..',import.meta.url));
const work=await mkdtemp(path.join(root,'.phone-tunnel-'));
process.env.TMPDIR=work;
const children=new Set();
function start(command,args,pattern) {
  return new Promise((resolve,reject)=>{
    const child=spawn(command,args,{cwd:root,stdio:['ignore','pipe','pipe']});children.add(child);
    let output='';const timer=setTimeout(()=>reject(Error('Startup timed out: '+output)),15000);
    const read=data=>{output+=data;const match=pattern.exec(output);if(match){clearTimeout(timer);resolve({child,match});}};
    child.stdout.on('data',read);child.stderr.on('data',read);
    child.on('error',error=>{clearTimeout(timer);reject(error);});
    child.on('exit',code=>{children.delete(child);clearTimeout(timer);reject(Error(`Process exited ${code}: ${output}`));});
  });
}
async function stop(child) { if(child.exitCode!==null)return;await new Promise(resolve=>{child.once('exit',resolve);child.kill();}); }
const cert=path.join(work,'cert.pem'),key=path.join(work,'key.pem');
execFileSync('openssl',['req','-x509','-newkey','rsa:2048','-nodes','-keyout',key,'-out',cert,'-subj','/CN=localhost','-days','1'],{stdio:'ignore'});
const files={'/':'src/conversation_web/index.html','/components.css':'src/issues/web/components.css','/brand.png':'src/issues/web/icon.png'};
for(const file of ['app.js','transport.js','app.css','mic.js','sw.js','icon.png','manifest.webmanifest'])files['/'+file]='src/conversation_web/'+file;
for(const file of ['tunnel.js','http.js','identity.js','pkg/hey_tunnel.js','pkg/hey_tunnel_bg.wasm'])files['/tunnel/'+file]='assets/conversation-tunnel/'+file;
const shellAssets=Object.keys(files).filter(url=>url!=='/sw.js').concat('/connection.json');
const chat='10000000-0000-4000-8000-000000000000';
try {
  for(const [name,engine] of [['webkit',webkit],['chrome',chromium]]) {
    let config={},lanOffline=false,backendOffline=false,loseReply=false,loseEnrollment=true,holdSend=false,healthy,attempts=0,origin,localAPI=0,remoteAPI=0,enrollments=0;
    const accepted=new Map(),messages=[],devices=new Map(),delayed=[];
    let voiceSession, voiceInput=0, loseVoiceReply=false, holdExchange=false;
    const capture=[];
    const watch=watchFixture();
    async function agent(req,res,remote) {
      if(backendOffline){req.socket.destroy();return;}
      let body='';
      try {for await(const bytes of req)body+=bytes;} catch(error) {if(error.code==='ECONNRESET')return;throw error;}
      if(req.headers.origin!==origin){res.writeHead(403).end();return;}
      if(req.url==='/pair'){
        const ok=body==='test-pairing-code';if(ok)res.setHeader('Set-Cookie','paired=yes; HttpOnly; SameSite=Strict; Path=/');
        res.writeHead(ok?200:403).end();return;
      }
      const authorized=(!remote && req.headers.cookie?.includes('paired=yes')) || [...devices.values()].some(device=>req.headers.authorization==='Bearer '+device.token);
      if(!authorized){res.writeHead(403).end();return;}
      if(req.url==='/enroll'){
        const {public_key}=JSON.parse(body);enrollments++;
        if(!devices.has(public_key))devices.set(public_key,{...config,tunnel_address:'10.254.254.'+(devices.size+2),token:'private-device-token-'+devices.size});
        const device=devices.get(public_key);
        const result=await fetch(config.control_url,{method:'POST',body:JSON.stringify({public_key,address:device.tunnel_address})});assert.ok(result.ok);
        if(loseEnrollment){loseEnrollment=false;req.socket.destroy();return;}
        res.setHeader('Content-Type','application/json');res.end(JSON.stringify(device));return;
      }
      remote?remoteAPI++:localAPI++;
      const p=JSON.parse(body),result={status:'ok'};
      if(watch.handle(p.action,res,!remote))return;
      if(p.action==='delayed')await new Promise(resolve=>delayed.push(resolve));
      if(p.action==='state')Object.assign(result,{chat,queuedSend:true,canSend:true,mine:voiceSession===p.session,muted:false,voice:{phase:voiceSession?'listening':'idle',detail:'Voice off'},start:0,end:messages.length,revision:messages.length+1,messages,tools:[],visuals:[],heading:'Private agent'});
      if(p.action==='start'){voiceSession=p.session;voiceInput=0;Object.assign(result,{duplex:true,inputAcknowledged:true,inputBytes:32768});}
      if(p.action==='stop')voiceSession=null;
      if(p.action==='exchange'){
        assert.equal(p.session,voiceSession);
        if(p.pcm && p.input>voiceInput){
          const bytes=Buffer.from(p.pcm,'base64');
          for(let offset=0;offset<bytes.length;offset+=5120)if(bytes.readInt16LE(offset)===-31337)capture.push(bytes.readInt16LE(offset+4));
          voiceInput=p.input;
        }
        Object.assign(result,{input:voiceInput,generation:1,paused:false,rate:16000,offset:p.generation===1?p.received:0,pcm:Buffer.alloc(3200).toString('base64')});
        if(holdExchange){holdExchange=false;await new Promise(resolve=>delayed.push(resolve));}
        if(loseVoiceReply){loseVoiceReply=false;req.socket.destroy();return;}
      }
      if(p.action==='list')result.chats=[{id:chat,title:'Private agent'}];
      if(p.action==='queue'){
        attempts++;
        if(!accepted.has(p.message)){accepted.set(p.message,p.text);messages.push({speaker:'You',text:p.text});watch.notify({state:true});}
        result.accepted=p.message;
        if(holdSend){holdSend=false;await new Promise(resolve=>delayed.push(resolve));}
        if(loseReply){loseReply=false;backendOffline=true;watch.disconnect(false);req.socket.destroy();return;}
      }
      res.setHeader('Content-Type','application/json');res.end(JSON.stringify(result));
    }
    const backend=createServer((req,res)=>void agent(req,res,true));
    await new Promise(resolve=>backend.listen(0,'127.0.0.1',resolve));
    const site=createServer(async(req,res)=>{
      if(lanOffline){if(req.url==='/health')await new Promise(resolve=>setTimeout(resolve,2000));req.socket.destroy();return;}
      if(['/api','/pair','/enroll'].includes(req.url)){await agent(req,res,false);return;}
      if(req.url==='/health'){healthy?.();healthy=null;res.setHeader('Content-Type','application/json');res.end('{"local":true,"enrollment":true}');return;}
      if(req.url==='/connection.json'){res.setHeader('Content-Type','application/json');res.end('{}');return;}
      if(req.url==='/release.json'){res.setHeader('Content-Type','application/json');res.setHeader('Cache-Control','no-store');res.end(JSON.stringify({revision:'onboarding-test',assets:shellAssets}));return;}
      const file=files[req.url];if(!file){res.writeHead(404).end();return;}
      const type=req.url.endsWith('.wasm')?'application/wasm':req.url.endsWith('.js')?'text/javascript':req.url.endsWith('.css')?'text/css':req.url.endsWith('.png')?'image/png':req.url.endsWith('.webmanifest')?'application/manifest+json':'text/html';
      res.setHeader('Content-Type',type);res.setHeader('Cache-Control','no-store');
      res.setHeader('X-Conversations-Revision','onboarding-test');
      let data=await readFile(path.join(root,file));
      if(req.url==='/sw.js')data=Buffer.from(data.toString().replaceAll('__REVISION__','onboarding-test').replace('__ASSETS__',JSON.stringify(shellAssets)));
      res.end(data);
    });
    await new Promise(resolve=>site.listen(0,'127.0.0.1',resolve));origin='http://127.0.0.1:'+site.address().port;
    const peer=await start('./packages/hey-tunnel/target/interop-peer',['-control','-agent-backend','http://127.0.0.1:'+backend.address().port],/\{"backend_url"[^\n]+\}/);
    config=JSON.parse(peer.match[0]);config.backend_url='https://backend.internal:8443/';config.backend_address='10.254.254.1';
    const bridgeArgs=['--listen','127.0.0.1:0','--router-endpoint',config.router_endpoint,'--origin',origin,'--tls-cert',cert,'--tls-key',key];
    let bridge=await start('./packages/hey-tunnel/target/release/hey-tunnel',bridgeArgs,/listening on (127\.0\.0\.1:\d+)/);
    bridgeArgs[1]=bridge.match[1];config.bridge_url='wss://'+bridge.match[1]+'/tunnel';
    const browser=await engine.launch(name==='chrome'?{channel:'chrome',headless:true,args:['--ignore-certificate-errors']}:{headless:true});
    try {
      const context=await browser.newContext({viewport:{width:390,height:844},ignoreHTTPSErrors:true});
      await context.addInitScript(()=>Object.defineProperty(MediaDevices.prototype,'getUserMedia',{value:async()=>{
        const oscillator=starting.ctx.createOscillator(), destination=starting.ctx.createMediaStreamDestination();
        oscillator.connect(destination);oscillator.start();
        const track=destination.stream.getAudioTracks()[0], stop=track.stop.bind(track);
        track.stop=()=>{oscillator.stop();oscillator.disconnect();stop();};
        return destination.stream;
      }}));
      const page=await context.newPage();page.setDefaultTimeout(30000);
      const sockets=[];page.on('websocket',socket=>{if(socket.url()===config.bridge_url)sockets.push(socket);});
      page.on('framenavigated',frame=>{if(frame===page.mainFrame())sockets.length=0;});
      page.on('pageerror',error=>console.error(name+':',error));
      await page.goto(origin);
      await page.waitForFunction(()=>document.querySelector('#pair').open && !!navigator.serviceWorker.controller);
      assert.equal(devices.size,0);
      // A retired IP profile must never start a socket, even from an offline shell.
      await page.evaluate(async()=>{
        await new Promise((resolve,reject)=>{
          const request=indexedDB.open('conversation-access',1);
          request.onsuccess=()=>{
            const db=request.result,tx=db.transaction('keys','readwrite');
            tx.objectStore('keys').put({bridge_url:'wss://203.0.113.9/tunnel'},'phone');
            tx.oncomplete=()=>{db.close();resolve();};tx.onabort=()=>reject(tx.error);
          };
        });
        const module=await import('/transport.js#retired');
        const original=window.WebSocket,fetch=window.fetch;
        let opened=false,probed=false;
        window.fetch=(url,options)=>{
          if(url==='/health'){probed=true;return Promise.reject(Error('Offline'));}
          return fetch(url,options);
        };
        window.WebSocket=class { constructor(){opened=true;throw Error('Retired endpoint');} };
        try {
          const response=await module.request('/api',{method:'POST',body:'{"action":"state"}'});
          if(response.status!==403 || opened || probed)throw Error('Retired IP profile bypassed local pairing');
        } finally {window.WebSocket=original;window.fetch=fetch;}
      });
      const pair=async(code)=>{await page.getByLabel('Pairing code',{exact:true}).fill(code);await page.getByRole('button',{name:'Connect',exact:true}).click();};
      const enrolled=async page=>{
        await page.waitForFunction(()=>connected && !!snapshot?.queuedSend);
        for(let i=0;i<100;i++){
          if(await page.evaluate(()=>new Promise((resolve,reject)=>{
              const request=indexedDB.open('conversation-access',1);
              request.onsuccess=()=>{
                const db=request.result,read=db.transaction('keys').objectStore('keys').get('phone');
                read.onsuccess=()=>{db.close();resolve(!!read.result?.token && !!read.result?.tunnel_address);};
                read.onerror=()=>{db.close();reject(read.error);};
              };
              request.onerror=()=>reject(request.error);
          })))return;
          await page.waitForTimeout(50);
        }
        throw Error('Enrollment profile was not saved');
      };
      await pair('incorrect');await page.locator('#pairError').getByText('That code didn’t match.',{exact:false}).waitFor();assert.equal(devices.size,0);
      await pair('test-pairing-code');await page.waitForFunction(()=>connected && !!snapshot?.queuedSend);
      for(let i=0;i<200 && loseEnrollment;i++)await page.waitForTimeout(50);
      assert.equal(loseEnrollment,false,"The first enrollment response was not dropped");
      assert.equal(devices.size,1);const [publicKey,device]=[...devices.entries()][0];
      // Lost enrollment reply: same key/address/token, no second peer, no code re-entry.
      await page.reload();await enrolled(page);
      assert.equal(devices.size,1);assert.ok(enrollments>=2);assert.ok(localAPI>0);assert.equal(remoteAPI,0);
      await page.waitForFunction(()=>navigator.serviceWorker.controller && document.querySelector('#offlineNotice').hidden);
      const second=await browser.newContext({ignoreHTTPSErrors:true});
      const phone=await second.newPage();await phone.goto(origin+'/#pair=test-pairing-code');
      await enrolled(phone);
      assert.equal(devices.size,2);assert.equal(new Set([...devices.values()].map(v=>v.tunnel_address)).size,2);await second.close();
      const blocked=await browser.newContext({ignoreHTTPSErrors:true});
      await blocked.addInitScript(()=>{indexedDB.open=()=>{throw new DOMException('Storage disabled','SecurityError');};});
      const localOnly=await blocked.newPage();await localOnly.goto(origin+'/#pair=test-pairing-code');
      await localOnly.waitForFunction(()=>connected && !!snapshot?.queuedSend);
      assert.equal(devices.size,2);await blocked.close();
      const send=async text=>{await page.getByRole('textbox',{name:'Message'}).fill(text);await page.getByRole('button',{name:'Send message',exact:true}).click();};
      await send('First local message');await page.waitForFunction(()=>!document.querySelector('#outbox').children.length);assert.equal(accepted.size,1);
      assert.equal(sockets.length,0,'Local access must not open a VPN connection');
      // Same URL with the whole LAN website unavailable. Only WSS remains reachable.
      await watch.checkPush(page,messages,true);
      lanOffline=true;watch.disconnect(true);
      await page.evaluate(()=>dispatchEvent(new Event('online')));
      await watch.ready(false);
      assert.ok(remoteAPI>0,'Leaving the LAN must connect automatically without reloading');
      await page.goto(origin+'/?from=home',{waitUntil:'domcontentloaded'});
      await page.waitForFunction(()=>connected && !!snapshot?.queuedSend);assert.ok(remoteAPI>0);
      await watch.checkPush(page,messages,false);
      const localBefore=localAPI;
      await page.evaluate(async()=>{
        const transport=await import('/transport.js');
        const options={method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify({action:'delayed'})};
        window.cancelRequest=new AbortController();
        window.keptRequest=transport.request('/api',options);
        window.canceledRequest=transport.request('/api',{...options,signal:cancelRequest.signal}).then(response=>{throw Error('Canceled request succeeded: HTTP '+response.status);},error=>{if(error.name!=='AbortError')throw error;});
      });
      for(let i=0;i<100 && delayed.length<2;i++)await new Promise(resolve=>setTimeout(resolve,20));
      assert.equal(delayed.length,2);
      await page.evaluate(async()=>{cancelRequest.abort();await canceledRequest;});
      for(const finish of delayed.splice(0))finish();
      await page.evaluate(async()=>{if(!(await keptRequest).ok)throw Error('Cancellation interrupted another request');});
      loseReply=true;await send('Accepted before lost reply');await page.waitForFunction(()=>connected===false);
      await page.getByRole('textbox',{name:'Message'}).fill('Offline draft');
      await page.goto(origin+'/?from=home',{waitUntil:'domcontentloaded'});
      assert.equal(await page.getByRole('textbox',{name:'Message'}).inputValue(),'Offline draft');assert.equal(await page.locator('#outbox article').count(),1);
      const cached=await page.evaluate(async()=>{
        const cache=await caches.open((await caches.keys()).find(k=>k.startsWith('conversations-shell-')));
        const urls=(await cache.keys()).map(r=>new URL(r.url).pathname);
        return {urls,wasm:(await (await cache.match('/tunnel/pkg/hey_tunnel_bg.wasm')).arrayBuffer()).byteLength,config:await (await cache.match('/connection.json')).text(),secrets:JSON.stringify(localStorage)};
      });
      assert.ok(cached.wasm>100000);assert.ok(!cached.urls.some(p=>['/api','/pair','/enroll'].includes(p)));assert.equal(cached.config,'{}');assert.ok(!cached.secrets.includes('private-device-token'));
      backendOffline=false;await page.evaluate(()=>dispatchEvent(new Event('online')));
      await page.waitForFunction(()=>connected && !document.querySelector('#outbox').children.length);
      assert.equal(accepted.size,2);assert.equal(attempts,3);assert.equal(localAPI,localBefore);
      assert.equal(await page.getByRole('textbox',{name:'Message'}).inputValue(),'Offline draft');
      await stop(bridge.child);await send('After bridge restart');await page.waitForFunction(()=>connected===false);
      bridge=await start('./packages/hey-tunnel/target/release/hey-tunnel',bridgeArgs,/listening on (127\.0\.0\.1:\d+)/);
      await page.waitForFunction(()=>connected && !document.querySelector('#outbox').children.length);assert.equal(accepted.size,3);
      // Router peer revocation breaks the real tunnel; restoring the same peer recovers it.
      const setPeer=remove=>fetch(config.control_url,{method:'POST',body:JSON.stringify({public_key:publicKey,address:device.tunnel_address,remove})});
      assert.ok((await setPeer(true)).ok);await page.reload();await page.waitForFunction(()=>connected===false);
      assert.ok((await setPeer(false)).ok);await page.waitForFunction(()=>connected===true,{},{timeout:45000});
      const beforeHandoff=attempts;holdSend=true;await send('Accepted during LAN return');
      for(let i=0;i<100 && delayed.length===0;i++)await new Promise(resolve=>setTimeout(resolve,20));
      assert.equal(delayed.length,1);
      const activeSockets=sockets.filter(socket=>!socket.isClosed());assert.ok(activeSockets.length>0);
      const closed=Promise.all(activeSockets.map(socket=>socket.waitForEvent('close')));
      lanOffline=false;await page.evaluate(()=>dispatchEvent(new Event('online')));
      await page.waitForFunction(()=>connected===true);await page.evaluate(()=>api('state'));
      for(let i=0;i<100 && localAPI===localBefore;i++)await new Promise(resolve=>setTimeout(resolve,100));
      assert.ok(localAPI>localBefore);
      assert.ok(activeSockets.some(socket=>!socket.isClosed()),'In-flight requests must drain before the old VPN closes');
      for(const finish of delayed.splice(0))finish();
      await page.waitForFunction(()=>!document.querySelector('#outbox').children.length);
      assert.equal(attempts,beforeHandoff+1,'LAN return must not interrupt or replay an accepted send');
      await closed;
      assert.ok(sockets.every(socket=>socket.isClosed()),'Returning to the LAN must close the VPN connection');
      // Wi-Fi can disappear without an online event, and return during a handshake.
      assert.ok((await setPeer(true)).ok);
      await watch.ready(true);
      const connectingSocket=page.waitForEvent('websocket');lanOffline=true;watch.disconnect(true);
      const connecting=await connectingSocket;
      const canceled=new Promise((resolve,reject)=>{
        const timer=setTimeout(()=>reject(Error('Opening VPN did not close')),30000);
        connecting.once('close',()=>{clearTimeout(timer);resolve();});
      });
      const localHealth=new Promise(resolve=>healthy=resolve);
      lanOffline=false;
      await page.evaluate(()=>{dispatchEvent(new Event('online'));window.returningRequest=api('state').then(()=>true,()=>false);});
      await localHealth;await page.evaluate(()=>api('state'));
      assert.equal(await page.evaluate(()=>returningRequest),true,'A canceled opening must use the recovered LAN');
      await canceled;
      assert.ok(sockets.every(socket=>socket.isClosed()),'An opening VPN must not survive LAN return');
      assert.ok((await setPeer(false)).ok);
      await page.reload();await page.waitForFunction(()=>connected && !document.querySelector('#pair').open);assert.equal(devices.size,2);
      // The same real audio capture must survive LAN → WSS/WireGuard → LAN.
      await page.getByRole('button',{name:'Start voice',exact:true}).click();
      await page.waitForFunction(()=>voice && !voice.muted);
      assert.equal(await page.evaluate(()=>voice.batch),6);
      await page.evaluate(()=>{
        window.handoffVoice=voice;window.captureNumber=0;
        const receive=voice.mic.port.onmessage;
        voice.mic.port.onmessage=event=>{const pcm=new Int16Array(event.data);pcm[0]=-31337;pcm[2]=++captureNumber;receive(event);};
      });
      await page.waitForFunction(()=>captureNumber>=20);
      assert.ok(sockets.every(socket=>socket.isClosed()),'Voice at home opened a VPN');
      const remoteBeforeVoice=remoteAPI;
      lanOffline=true;watch.disconnect(true); // iOS can switch routes without dispatching online.
      await page.waitForFunction(()=>route==='Private tunnel');
      assert.ok(remoteAPI>remoteBeforeVoice);
      loseVoiceReply=true;
      await page.waitForFunction(()=>voice.disconnected);
      await page.waitForFunction(()=>!voice.disconnected);
      backendOffline=true;watch.disconnect(false);
      await page.waitForFunction(()=>voice.disconnected && voice.blocks.length>0);
      assert.ok(await page.evaluate(async()=>{const block=voice.blocks[0];await block.saved;return !block.failed;}));
      backendOffline=false;
      await page.waitForFunction(()=>!voice.disconnected && !voice.blocks.length && voice.input.length<3);
      holdExchange=true;
      for(let i=0;i<100 && delayed.length===0;i++)await new Promise(resolve=>setTimeout(resolve,20));
      assert.equal(delayed.length,1);
      lanOffline=false;await page.evaluate(()=>dispatchEvent(new Event('online')));
      await page.waitForFunction(()=>route==='Wi-Fi');
      for(const finish of delayed.splice(0))finish();
      await page.waitForFunction(()=>voice===handoffVoice && !voice.disconnected && !voice.blocks.length && voice.input.length<3 && voice.track.getAudioTracks()[0].readyState==='live');
      await page.waitForTimeout(500);
      assert.ok(sockets.every(socket=>socket.isClosed()),'Voice LAN return left VPN open');
      assert.ok(capture.length>150);
      assert.ok(capture.every((number,index)=>number===index+1),'Network handoff lost or duplicated microphone samples');
      await page.getByRole('button',{name:'End voice',exact:true}).click();
      await page.waitForFunction(()=>!voice);
      console.log(name+': automatic enrollment, lost enrollment reply, two phones, cached local URL → real WireGuard HTTPS, private saved profile, cancellation, offline outbox, deduplication, bridge restart, peer revocation/recovery and LAN return passed');
    } finally {
      await browser.close();site.closeAllConnections();backend.closeAllConnections();
      await Promise.all([new Promise(resolve=>site.close(resolve)),new Promise(resolve=>backend.close(resolve))]);
      await stop(bridge.child);await stop(peer.child);
    }
  }
} finally {for(const child of children)child.kill();await rm(work,{recursive:true,force:true});}
