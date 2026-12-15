// Real browser/WASM → WireGuard → authenticated agent fixture. No live agent calls.
import assert from 'node:assert/strict';
import {createServer} from 'node:http';
import {spawn, execFileSync} from 'node:child_process';
import {readFile, mkdtemp, rm} from 'node:fs/promises';
import {createRequire} from 'node:module';
import {fileURLToPath} from 'node:url';
import path from 'node:path';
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
const chat='10000000-0000-4000-8000-000000000000';
try {
  for(const [name,engine] of [['webkit',webkit],['chrome',chromium]]) {
    let config={},publicOffline=false,backendOffline=false,loseReply=false,publicAPI=0,attempts=0,origin;
    const accepted=new Map(),messages=[];
    const backend=createServer(async(req,res)=>{
      if(backendOffline){req.socket.destroy();return;}
      let body='';for await(const bytes of req)body+=bytes;
      if(req.headers.origin!==origin){res.writeHead(403).end();return;}
      if(req.url==='/pair'){res.writeHead(body==='test-pairing-code'?200:403).end();return;}
      if(req.headers.authorization!=='Bearer test-pairing-code'){res.writeHead(403).end();return;}
      const p=JSON.parse(body),result={status:'ok'};
      if(p.action==='delayed')await new Promise(resolve=>setTimeout(resolve,500));
      if(p.action==='state')Object.assign(result,{chat,queuedSend:true,canSend:true,voice:{phase:'idle',detail:'Voice off'},start:0,end:messages.length,revision:accepted.size+1,messages,tools:[],visuals:[],heading:'Private agent'});
      if(p.action==='list')result.chats=[{id:chat,title:'Private agent'}];
      if(p.action==='send'){
        attempts++;
        if(!accepted.has(p.message)){accepted.set(p.message,p.text);messages.push({speaker:'You',text:p.text});}
        result.accepted=p.message;
        if(loseReply){loseReply=false;backendOffline=true;req.socket.destroy();return;}
      }
      res.setHeader('Content-Type','application/json');res.end(JSON.stringify(result));
    });
    await new Promise(resolve=>backend.listen(0,'127.0.0.1',resolve));
    const site=createServer(async(req,res)=>{
      if(publicOffline){req.socket.destroy();return;}
      if(req.url==='/api'||req.url==='/pair'){publicAPI++;res.writeHead(500).end('Agent API must use WireGuard');return;}
      if(req.url==='/identity'){res.end('<!doctype html><title>Identity setup</title>');return;}
      if(req.url==='/connection.json'){res.setHeader('Content-Type','application/json');res.end(JSON.stringify(config));return;}
      const file=files[req.url];if(!file){res.writeHead(404).end();return;}
      const type=req.url.endsWith('.wasm')?'application/wasm':req.url.endsWith('.js')?'text/javascript':req.url.endsWith('.css')?'text/css':req.url.endsWith('.png')?'image/png':req.url.endsWith('.webmanifest')?'application/manifest+json':'text/html';
      res.setHeader('Content-Type',type);res.setHeader('Cache-Control','no-store');
      let data=await readFile(path.join(root,file));
      if(req.url==='/sw.js')data=Buffer.from(data.toString().replace('__REVISION__','tunnel-test'));
      res.end(data);
    });
    await new Promise(resolve=>site.listen(0,'127.0.0.1',resolve));origin='http://127.0.0.1:'+site.address().port;
    const browser=await engine.launch(name==='chrome'?{channel:'chrome',headless:true,args:['--ignore-certificate-errors']}:{headless:true});
    try {
      const context=await browser.newContext({viewport:{width:390,height:844},ignoreHTTPSErrors:true});
      const page=await context.newPage();page.setDefaultTimeout(25000);
      page.on('pageerror',error=>console.error(name+':',error));
      await page.goto(origin+'/identity');
      const publicKey=await page.evaluate(async()=>(await (await import('/tunnel/identity.js')).getIdentity()).public_key);
      const peer=await start('./packages/hey-tunnel/target/interop-peer',['-client-key',publicKey,'-agent-backend','http://127.0.0.1:'+backend.address().port],/\{"backend_url"[^\n]+\}/);
      config=JSON.parse(peer.match[0]);config.backend_url='https://10.254.254.1:8443/';
      const bridgeArgs=['--listen','127.0.0.1:0','--router-endpoint',config.router_endpoint,'--origin',origin,'--tls-cert',cert,'--tls-key',key];
      let bridge=await start('./packages/hey-tunnel/target/release/hey-tunnel',bridgeArgs,/listening on (127\.0\.0\.1:\d+)/);
      bridgeArgs[1]=bridge.match[1];config.bridge_url='wss://'+bridge.match[1]+'/tunnel';
      await page.goto(origin);
      await page.waitForFunction(()=>document.querySelector('#pair').open && !!navigator.serviceWorker.controller);
      assert.equal(await page.locator('#publicKey').inputValue(),publicKey);
      await page.getByLabel('Pairing code',{exact:true}).fill('incorrect');
      await page.getByRole('button',{name:'Connect',exact:true}).click();
      await page.locator('#pairError').getByText('That code didn’t match.',{exact:false}).waitFor();
      await page.getByLabel('Pairing code',{exact:true}).fill('test-pairing-code');
      await page.getByRole('button',{name:'Connect',exact:true}).click();
      await page.waitForFunction(()=>connected && !!snapshot?.queuedSend);
      await page.evaluate(async()=>{
        const transport=await import('/transport.js');
        const options={method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify({action:'delayed'})};
        const kept=transport.request('/api',{...options,signal:AbortSignal.timeout(5000)});
        const canceled=transport.request('/api',{...options,signal:AbortSignal.timeout(25)}).then(()=>{throw Error('Canceled request succeeded');},error=>{if(error.name!=='TimeoutError')throw error;});
        await canceled;
        if(!(await kept).ok)throw Error('Cancellation interrupted a different request');
      });
      const send=async text=>{await page.getByRole('textbox',{name:'Message'}).fill(text);await page.getByRole('button',{name:'Send message',exact:true}).click();};
      await send('First private message');
      await page.waitForFunction(()=>!document.querySelector('#outbox').children.length);
      assert.equal(accepted.size,1);
      loseReply=true;await send('Accepted before lost reply');
      await page.waitForFunction(()=>connected===false);
      publicOffline=true;if(name==='chrome')await context.setOffline(true);
      await page.getByRole('textbox',{name:'Message'}).fill('Offline draft');
      await page.goto(origin+'/?from=home',{waitUntil:'domcontentloaded'});
      assert.equal(await page.getByRole('textbox',{name:'Message'}).inputValue(),'Offline draft');
      assert.equal(await page.locator('#outbox article').count(),1);
      const cached=await page.evaluate(async()=>{
        const cache=await caches.open((await caches.keys()).find(k=>k.startsWith('conversations-shell-')));
        const urls=(await cache.keys()).map(r=>new URL(r.url).pathname);
        const wasm=await cache.match('/tunnel/pkg/hey_tunnel_bg.wasm');
        return {urls,wasm:(await wasm.arrayBuffer()).byteLength,secrets:JSON.stringify(localStorage)};
      });
      assert.ok(cached.wasm>100000);assert.ok(!cached.urls.some(p=>p==='/api'||p==='/pair'));assert.ok(!cached.secrets.includes('test-pairing-code'));
      publicOffline=false;backendOffline=false;if(name==='chrome')await context.setOffline(false);
      await page.evaluate(()=>dispatchEvent(new Event('online')));
      await page.waitForFunction(()=>connected && !document.querySelector('#outbox').children.length);
      assert.equal(accepted.size,2);assert.equal(attempts,3);
      assert.equal(await page.getByRole('textbox',{name:'Message'}).inputValue(),'Offline draft');
      await stop(bridge.child);
      await send('After bridge restart');
      await page.waitForFunction(()=>connected===false);
      bridge=await start('./packages/hey-tunnel/target/release/hey-tunnel',bridgeArgs,/listening on (127\.0\.0\.1:\d+)/);
      await page.waitForFunction(()=>connected && !document.querySelector('#outbox').children.length);
      assert.equal(accepted.size,3);assert.equal(publicAPI,0);
      await page.reload();await page.waitForFunction(()=>connected && !document.querySelector('#pair').open);
      assert.equal(await page.locator('#publicKey').inputValue(),publicKey);
      await stop(bridge.child);await stop(peer.child);
      console.log(name+': real WireGuard HTTPS agent pairing, authenticated messages, offline WASM reload, durable outbox, lost-reply deduplication and bridge restart passed');
    } finally {
      await browser.close();site.closeAllConnections();backend.closeAllConnections();
      await Promise.all([new Promise(resolve=>site.close(resolve)),new Promise(resolve=>backend.close(resolve))]);
    }
  }
} finally {for(const child of children)child.kill();await rm(work,{recursive:true,force:true});}
