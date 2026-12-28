// First visit to a public HTTPS website; only browser WireGuard reaches the private agent.
import assert from 'node:assert/strict';
import {createServer} from 'node:http';
import {createServer as createHTTPS} from 'node:https';
import {connect} from 'node:net';
import {spawn,execFileSync} from 'node:child_process';
import {readFile,mkdtemp,rm} from 'node:fs/promises';
import {createRequire} from 'node:module';
import {fileURLToPath} from 'node:url';
import path from 'node:path';
const require=createRequire(import.meta.url);
const {webkit,chromium}=require(process.env.PLAYWRIGHT_CORE || 'playwright-core');
const root=fileURLToPath(new URL('..',import.meta.url)),work=await mkdtemp(path.join(root,'.phone-hosted-'));
process.env.TMPDIR=work;
const children=new Set();
function start(command,args,pattern){
  return new Promise((resolve,reject)=>{
    const child=spawn(command,args,{cwd:root,stdio:['ignore','pipe','pipe']});children.add(child);
    let output='';const timer=setTimeout(()=>reject(Error('Startup timed out: '+output)),15000);
    const read=data=>{output+=data;const match=pattern.exec(output);if(match){clearTimeout(timer);resolve({child,match});}};
    child.stdout.on('data',read);child.stderr.on('data',read);
    child.on('error',error=>{clearTimeout(timer);reject(error);});
    child.on('exit',code=>{children.delete(child);clearTimeout(timer);reject(Error(`Process exited ${code}: ${output}`));});
  });
}
async function stop(child){if(child.exitCode!==null)return;await new Promise(resolve=>{child.once('exit',resolve);child.kill();});}
const cert=path.join(work,'cert.pem'),key=path.join(work,'key.pem');
execFileSync('openssl',['req','-x509','-newkey','rsa:2048','-nodes','-keyout',key,'-out',cert,'-subj','/CN=localhost','-days','1'],{stdio:'ignore'});
const files={'/':'src/conversation_web/index.html','/components.css':'src/issues/web/components.css','/brand.png':'src/issues/web/icon.png'};
for(const file of ['app.js','transport.js','app.css','mic.js','sw.js','icon.png','manifest.webmanifest'])files['/'+file]='src/conversation_web/'+file;
for(const file of ['tunnel.js','http.js','identity.js','pkg/hey_tunnel.js','pkg/hey_tunnel_bg.wasm'])files['/tunnel/'+file]='assets/conversation-tunnel/'+file;
const shellAssets=Object.keys(files).filter(url=>url!=='/sw.js').concat('/connection.json');
const chat='10000000-0000-4000-8000-000000000000';
try{
  for(const [name,engine] of [['webkit',webkit],['chrome',chromium]]){
    let origin,bridge,remoteAPI=0;
    const direct=[],websiteCredentials=[],upgrades=[],messages=[],accepted=new Map(),proxySockets=new Set();
    const backend=createServer(async(req,res)=>{
      let body='';for await(const bytes of req)body+=bytes;
      assert.equal(req.headers.origin,origin);remoteAPI++;
      if(req.headers.authorization!=='Bearer private-hosted-device-token'){res.writeHead(403).end();return;}
      assert.equal(req.url,'/api');
      const request=JSON.parse(body),result={status:'ok'};
      if(request.action==='list')result.chats=[{id:chat,title:'Private hosted agent'}];
      if(request.action==='state')Object.assign(result,{chat,queuedSend:true,canSend:true,voice:{phase:'idle',detail:'Voice off'},start:0,end:messages.length,revision:accepted.size+1,messages,tools:[],visuals:[],heading:'Private hosted agent'});
      if(request.action==='send'){
        if(!accepted.has(request.message)){accepted.set(request.message,request.text);messages.push({speaker:'You',text:request.text});}
        result.accepted=request.message;
      }
      res.setHeader('Content-Type','application/json');res.end(JSON.stringify(result));
    });
    await new Promise(resolve=>backend.listen(0,'127.0.0.1',resolve));
    const site=createHTTPS({cert:await readFile(cert),key:await readFile(key)},async(req,res)=>{
      if(req.headers.authorization || req.headers.cookie)websiteCredentials.push(req.url);
      if(['/api','/pair','/enroll','/health'].includes(req.url)){direct.push(req.url);res.writeHead(404).end();return;}
      if(req.url==='/connection.json'){res.setHeader('Content-Type','application/json');res.end('{}');return;}
      if(req.url==='/release.json'){res.setHeader('Content-Type','application/json');res.end(JSON.stringify({revision:'hosted-test',assets:shellAssets}));return;}
      const file=files[req.url];if(!file){res.writeHead(404).end();return;}
      res.setHeader('Content-Type',req.url.endsWith('.wasm')?'application/wasm':req.url.endsWith('.js')?'text/javascript':req.url.endsWith('.css')?'text/css':req.url.endsWith('.png')?'image/png':req.url.endsWith('.webmanifest')?'application/manifest+json':'text/html');
      res.setHeader('Cache-Control','no-store');
      let data=await readFile(path.join(root,file));
      if(req.url==='/')data=data.toString().replace('<head>','<head><meta name="conversation-tunnel" content="only">');
      if(req.url==='/app.js')data=data.toString()+'\n/* Conversations-Revision: hosted-test */';
      if(req.url==='/sw.js')data=data.toString().replaceAll('__REVISION__','hosted-test').replace('__ASSETS__',JSON.stringify(shellAssets));
      res.end(data);
    });
    site.on('upgrade',(req,socket,head)=>{
      upgrades.push(req.url);assert.equal(req.url,'/tunnel');assert.equal(req.headers.origin,origin);
      assert.equal(req.headers.authorization,undefined);assert.equal(req.headers.cookie,undefined);
      const upstream=connect(Number(bridge.match[1].split(':')[1]),'127.0.0.1');
      proxySockets.add(socket);proxySockets.add(upstream);
      socket.on('close',()=>{proxySockets.delete(socket);upstream.destroy();});
      upstream.on('close',()=>{proxySockets.delete(upstream);socket.destroy();});
      socket.on('error',()=>upstream.destroy());upstream.on('error',()=>socket.destroy());
      upstream.once('connect',()=>{
        upstream.write(req.method+' '+req.url+' HTTP/'+req.httpVersion+'\r\n'+req.rawHeaders.reduce((text,value,index)=>text+value+(index%2?'\r\n':': '),'')+'\r\n');
        if(head.length)upstream.write(head);socket.pipe(upstream).pipe(socket);
      });
    });
    await new Promise(resolve=>site.listen(0,'127.0.0.1',resolve));origin='https://127.0.0.1:'+site.address().port;
    const peer=await start('./packages/hey-tunnel/target/interop-peer',['-control','-agent-backend','http://127.0.0.1:'+backend.address().port],/\{"backend_url"[^\n]+\}/);
    const config=JSON.parse(peer.match[0]);
    bridge=await start('./packages/hey-tunnel/target/release/hey-tunnel',['--listen','127.0.0.1:0','--router-endpoint',config.router_endpoint,'--origin',origin],/listening on (127\.0\.0\.1:\d+)/);
    const browser=await engine.launch(name==='chrome'?{channel:'chrome',headless:true,args:['--ignore-certificate-errors']}:{headless:true});
    try{
      const context=await browser.newContext({viewport:{width:390,height:844},ignoreHTTPSErrors:true,serviceWorkers:'allow'});
      const page=await context.newPage();page.setDefaultTimeout(30000);
      page.on('pageerror',error=>console.error(name+':',error));
      await page.goto(origin);
      await page.locator('#browserPairCommand').filter({hasText:'hey-boss chat web --pair-browser '}).waitFor();
      const command=await page.locator('#browserPairCommand').textContent();
      assert.match(command,/^hey-boss chat web --pair-browser [A-Za-z0-9+/]{43}=$/);
      assert.ok(await page.locator('#copyBrowserPair').isVisible());
      await page.evaluate(()=>{navigator.clipboard.writeText=async text=>{window.copiedCommand=text;};});
      await page.locator('#copyBrowserPair').click();
      assert.equal(await page.evaluate(()=>window.copiedCommand),command);
      const identity=command.split(' ').at(-1);
      assert.equal(identity,await page.evaluate(async()=>(await (await import('/tunnel/identity.js')).getIdentity()).public_key));
      await page.reload();await page.locator('#browserPairCommand').filter({hasText:command}).waitFor();
      assert.deepEqual(direct,[]);assert.equal(remoteAPI,0);assert.equal(upgrades.length,0);
      const profile={public_key:identity,bridge_url:origin.replace('https:','wss:')+'/tunnel',router_public_key:config.router_public_key,tunnel_address:config.tunnel_address,backend_url:'https://backend.internal:8443/',backend_address:'10.254.254.1',ca_certificate:config.ca_certificate,token:'private-hosted-device-token'};
      assert.ok((await fetch(config.control_url,{method:'POST',body:JSON.stringify({public_key:identity,address:profile.tunnel_address})})).ok);
      const saved=()=>page.evaluate(()=>new Promise((resolve,reject)=>{
        const request=indexedDB.open('conversation-access',1);
        request.onsuccess=()=>{const db=request.result,read=db.transaction('keys').objectStore('keys').get('phone');read.onsuccess=()=>{db.close();resolve(read.result || null);};read.onerror=()=>reject(read.error);};
        request.onerror=()=>reject(request.error);
      }));
      const pair=async value=>{
        await page.getByLabel('Connection profile',{exact:true}).fill(JSON.stringify(value));
        await page.getByRole('button',{name:'Connect',exact:true}).click();
      };
      for(const invalid of [{...profile,public_key:Buffer.alloc(32,1).toString('base64')},{...profile,bridge_url:'wss://127.0.0.1:1/tunnel'}]){
        await pair(invalid);await page.locator('#pairError').filter({hasText:/\S/}).waitFor();
        assert.equal(await saved(),null);assert.equal(upgrades.length,0);assert.equal(remoteAPI,0);
      }
      await pair({...profile,token:'rejected-device-token'});
      await page.locator('#pairError').filter({hasText:/\S/}).waitFor();
      assert.equal(await saved(),null);assert.ok(remoteAPI>0);assert.ok(upgrades.length>0);
      await pair(profile);await page.waitForFunction(()=>connected && !!snapshot?.queuedSend && !document.querySelector('#pair').open);
      assert.deepEqual(await saved(),profile);
      await page.getByRole('textbox',{name:'Message'}).fill('First message from the hosted website.');
      await page.getByRole('button',{name:'Send message',exact:true}).click();
      await page.waitForFunction(()=>!document.querySelector('#outbox').children.length);
      assert.deepEqual([...accepted.values()],['First message from the hosted website.']);
      await page.getByRole('textbox',{name:'Message'}).fill('Keep my hosted draft.');
      await page.reload();await page.waitForFunction(()=>connected && !document.querySelector('#pair').open);
      if(name==='chrome')await page.waitForFunction(()=>navigator.serviceWorker.controller && document.querySelector('#offlineNotice').hidden);
      assert.equal(await page.getByRole('textbox',{name:'Message'}).inputValue(),'Keep my hosted draft.');
      assert.deepEqual(await saved(),profile);assert.equal(accepted.size,1);
      assert.deepEqual(direct,[]);assert.deepEqual(websiteCredentials,[]);
      assert.ok(!await page.evaluate(()=>JSON.stringify(localStorage).includes('private-hosted-device-token')));
      assert.ok((await context.cookies()).length===0);
      console.log(name+': hosted HTTPS first launch, durable public-key command, wrong key/bridge rejection, verify-before-save, private WireGuard delivery, no direct API/credentials, saved profile and draft after reload passed');
    }finally{
      await browser.close();for(const socket of proxySockets)socket.destroy();site.closeAllConnections();backend.closeAllConnections();
      await Promise.all([new Promise(resolve=>site.close(resolve)),new Promise(resolve=>backend.close(resolve))]);
      await stop(bridge.child);await stop(peer.child);
    }
  }
}finally{for(const child of children)child.kill();await rm(work,{recursive:true,force:true});}
