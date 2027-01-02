// Hosted HTTPS uses WireGuard, with optional same-host HTTPS LAN handoff on port 8443.
import assert from 'node:assert/strict';
import {createServer} from 'node:http';
import {createServer as createHTTPS} from 'node:https';
import {connect} from 'node:net';
import {spawn,execFileSync} from 'node:child_process';
import {readFile,mkdtemp,rm} from 'node:fs/promises';
import {createRequire} from 'node:module';
import {fileURLToPath} from 'node:url';
import path from 'node:path';
import {watchFixture} from './conversation_watch_fixture.mjs';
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
    let origin,bridge,remoteAPI=0,localAPI=0,slowHealth=false,lanOffline=false,loseLocalReply=false,redirectHealth=false,failedStreams=0,ambiguousReplays=0;
    const lanRequests=[],delayed=[];
    const direct=[],websiteCredentials=[],upgrades=[],messages=[],accepted=new Map(),proxySockets=new Set();
    const watch=watchFixture();
    const agent=async(req,res,local=false)=>{
      let body='';for await(const bytes of req)body+=bytes;
      assert.equal(req.headers.origin,origin);local?localAPI++:remoteAPI++;
      if(req.headers.authorization!=='Bearer private-hosted-device-token'){res.writeHead(403).end();return;}
      assert.equal(req.url,'/api');
      const request=JSON.parse(body),result={status:'ok'};
      if(watch.handle(request.action,res,local))return;
      if(request.action==='ambiguous' && !local)ambiguousReplays++;
      if(request.action==='exchange')result.input=request.input;
      if(request.action==='delayed'){
        await new Promise(resolve=>delayed.push(resolve));
        result.accepted=request.message;
      }
      if(request.action==='fail-stream'){
        failedStreams++;
        res.writeHead(200,{'Content-Length':'100','Connection':'close'});
        res.end('{"status":');return;
      }
      if(request.action==='list')result.chats=[{id:chat,title:'Private hosted agent'}];
      if(request.action==='state')Object.assign(result,{chat,queuedSend:true,canSend:true,voice:{phase:'idle',detail:'Voice off'},start:0,end:messages.length,revision:messages.length+1,messages,tools:[],visuals:[],heading:'Private hosted agent'});
      if(request.action==='queue'){
        if(!accepted.has(request.message)){accepted.set(request.message,request.text);messages.push({speaker:'You',text:request.text});watch.notify({state:true});}
        result.accepted=request.message;
        if(local && loseLocalReply){loseLocalReply=false;lanOffline=true;watch.disconnect(true);req.socket.destroy();return;}
      }
      res.setHeader('Content-Type','application/json');res.end(JSON.stringify(result));
    };
    const backend=createServer((req,res)=>void agent(req,res));
    await new Promise(resolve=>backend.listen(0,'127.0.0.1',resolve));
    const lan=createHTTPS({cert:await readFile(cert),key:await readFile(key)},async(req,res)=>{
      lanRequests.push({path:req.url,method:req.method,authorization:req.headers.authorization,cookie:req.headers.cookie});
      assert.equal(req.headers.cookie,undefined);
      res.setHeader('Access-Control-Allow-Origin',origin);
      res.setHeader('Access-Control-Allow-Headers','Authorization, Content-Type');
      res.setHeader('Access-Control-Allow-Methods','POST, GET, OPTIONS');
      if(req.method==='OPTIONS'){res.writeHead(204).end();return;}
      if(lanOffline){req.socket.destroy();return;}
      if(req.url==='/health') {
        assert.equal(req.headers.authorization,undefined);
        if(slowHealth)await new Promise(resolve=>setTimeout(resolve,1800));
        if(redirectHealth){res.writeHead(302,{Location:origin+'/health'}).end();return;}
        res.setHeader('Content-Type','application/json');res.end('{"local":true}');return;
      }
      assert.equal(req.url,'/api');
      await agent(req,res,true);
    });
    await new Promise(resolve=>lan.listen(8443,'::1',resolve));
    const site=createHTTPS({cert:await readFile(cert),key:await readFile(key)},async(req,res)=>{
      if(req.headers.authorization || req.headers.cookie)websiteCredentials.push(req.url);
      if(['/api','/pair','/enroll','/health'].includes(req.url)){direct.push(req.url);res.writeHead(404).end();return;}
      if(req.url==='/connection.json'){res.setHeader('Content-Type','application/json');res.end('{}');return;}
      if(req.url==='/release.json'){res.setHeader('Content-Type','application/json');res.end(JSON.stringify({revision:'hosted-test',assets:shellAssets}));return;}
      const file=files[req.url];if(!file){res.writeHead(404).end();return;}
      res.setHeader('Content-Type',req.url.endsWith('.wasm')?'application/wasm':req.url.endsWith('.js')?'text/javascript':req.url.endsWith('.css')?'text/css':req.url.endsWith('.png')?'image/png':req.url.endsWith('.webmanifest')?'application/manifest+json':'text/html');
      res.setHeader('Cache-Control','no-store');
      let data=await readFile(path.join(root,file));
      if(req.url==='/')data=data.toString().replace('<head>','<head><meta name="conversation-tunnel" content="only">').replace("connect-src 'self' wss:","connect-src 'self' wss: https://*:8443");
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
    await new Promise(resolve=>site.listen(0,'::1',resolve));origin='https://[::1]:'+site.address().port;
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
      const invalidLocal=[null,42,'http://127.0.0.1:8443','https://elsewhere.example:8443','https://mac.local:8443','https://mac.local.:8443',origin,'https://[::1]:8444','https://user:password@127.0.0.1:8443','https://[::1]:8443/api','https://[::1]:8443/?x=1','https://[::1]:8443/#secret','https://[::1]:8443/?','https://[::1]:8443/#'];
      for(const invalid of [{...profile,public_key:Buffer.alloc(32,1).toString('base64')},{...profile,bridge_url:'wss://127.0.0.1:1/tunnel'},...invalidLocal.map(local_url=>({...profile,local_url}))]){
        await pair(invalid);await page.locator('#pairError').filter({hasText:/\S/}).waitFor();
        assert.equal(await saved(),null);assert.equal(upgrades.length,0);assert.equal(remoteAPI,0);
        assert.equal(lanRequests.length,0);
      }
      await pair({...profile,token:'rejected-device-token'});
      await page.locator('#pairError').filter({hasText:/\S/}).waitFor();
      assert.equal(await saved(),null);assert.ok(remoteAPI>0);assert.ok(upgrades.length>0);
      const sockets=await page.evaluate(async profile=>{
        const {Tunnel}=await import('/tunnel/pkg/hey_tunnel.js');
        const client=await (await import('/tunnel/tunnel.js')).connect(profile);
        if(client.closed)throw Error('New tunnel is already closed');
        const open=Tunnel.prototype.open;
        let opened=0;
        Tunnel.prototype.open=function(port){opened++;return open.call(this,port);};
        try {
          // Three 80 ms duplex frames encoded as base64 per voice exchange.
          for(let i=0;i<15;i++){
            const body=JSON.stringify({action:'exchange',input:i+1,pcm:'x'.repeat(20480)});
            const reply=await client.request('/api',{method:'POST',body,headers:{Authorization:'Bearer '+profile.token,'Content-Type':'application/json'}});
            if((await reply.json()).input!==i+1)throw Error('Mixed or incomplete TLS responses');
          }
          const sequential=opened;
          const abort=new AbortController();
          const pending=client.request('/slow',{signal:abort.signal}).then(()=>false,e=>e.name==='AbortError');
          const concurrent=await (await client.request('/hello')).text();
          abort.abort();
          if(!await pending || concurrent!=='hello through WireGuard')throw Error('Concurrent request isolation failed');
          const after=await (await client.request('/hello')).text();
          if(after!==concurrent)throw Error('Canceled response contaminated a later request');
          return {sequential,total:opened};
        } finally {Tunnel.prototype.open=open;await client.close();if(!client.closed)throw Error('Closed tunnel still reports open');}
      },profile);
      assert.deepEqual(sockets,{sequential:1,total:2});
      await pair(profile);await page.waitForFunction(()=>connected && !!snapshot?.queuedSend && !document.querySelector('#pair').open);
      assert.deepEqual(await saved(),profile);
      await watch.ready(false);
      const originalWatch=await page.evaluateHandle(()=>watch);
      const beforeStreamFailure=upgrades.length;
      await page.evaluate(async()=>{
        const transport=await import('/transport.js');
        window.keptPost=transport.request('/api',{method:'POST',headers:{'Content-Type':'application/json'},
          body:JSON.stringify({action:'delayed',message:'accepted-before-stream-failure'})})
          .then(response=>response.json()).catch(error=>({error:String(error)}));
      });
      for(let i=0;i<100 && !delayed.length;i++)await page.waitForTimeout(20);
      assert.equal(delayed.length,1,'Concurrent POST never reached the backend');
      assert.ok(await page.evaluate(async()=>{
        const transport=await import('/transport.js');
        try {
          await transport.request('/api',{method:'POST',headers:{'Content-Type':'application/json'},
            body:JSON.stringify({action:'fail-stream'}),signal:AbortSignal.timeout(5000)});
          return false;
        } catch(error){if(error.name==='TimeoutError')throw error;return true;}
      }),'Truncated response unexpectedly succeeded');
      assert.equal(failedStreams,1,'Failed POST was automatically replayed');
      await watch.checkPush(page,messages,false);
      assert.ok(await page.evaluate(previous=>previous===watch,originalWatch),'Isolated stream failure replaced the watch');
      await originalWatch.dispose();
      assert.equal(upgrades.length,beforeStreamFailure,'Isolated stream failure replaced the shared tunnel');
      delayed.shift()();
      assert.deepEqual(await page.evaluate(()=>keptPost),{status:'ok',accepted:'accepted-before-stream-failure'},'Isolated stream failure aborted a concurrent accepted POST');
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
      assert.equal(lanRequests.length,0,'Profiles without local_url must stay tunnel-only');
      const lanProfile={...profile,local_url:'https://[::1]:8443'};
      await page.evaluate(async profile=>{
        window.lanFetches=[];
        const original=window.fetch;
        window.fetch=(url,options)=>{
          if(new URL(url,location.href).port==='8443')lanFetches.push({path:new URL(url,location.href).pathname,credentials:options.credentials,redirect:options.redirect,cache:options.cache});
          return original(url,options);
        };
        await (await import('/transport.js')).pairProfile(JSON.stringify(profile));
      },lanProfile);
      slowHealth=true;
      const elapsed=await page.evaluate(async()=>{dispatchEvent(new Event('online'));const start=performance.now();await api('state');return performance.now()-start;});
      assert.ok(elapsed<1000,'LAN probe stalled active tunnel traffic');
      await page.waitForTimeout(1900);slowHealth=false;
      redirectHealth=true;
      await page.evaluate(()=>{dispatchEvent(new Event('online'));return api('state');});
      await page.waitForTimeout(200);
      assert.deepEqual(direct,[],'Health redirect reached the website');
      assert.equal(localAPI,0,'Failed health probe enabled LAN API');
      await page.evaluate(()=>{window.drainingRequest=api('delayed');});
      for(let i=0;i<100 && !delayed.length;i++)await page.waitForTimeout(20);
      assert.equal(delayed.length,1);
      redirectHealth=false;
      await page.evaluate(()=>{dispatchEvent(new Event('online'));return api('state');});
      await page.waitForFunction(()=>document.querySelector('#connectionRoute').textContent==='Wi-Fi');
      assert.ok(localAPI>0);
      delayed.shift()();await page.evaluate(()=>drainingRequest);
      assert.equal(await page.locator('#connectionRoute').textContent(),'Wi-Fi','Draining tunnel changed the active route');
      // The failed POST may have reached the Mac; only the durable outbox may retry it.
      lanOffline=true;
      const remoteBefore=remoteAPI;
      await page.evaluate(async()=>{
        const transport=await import('/transport.js');
        try {await transport.request('/api',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify({action:'ambiguous'}),signal:AbortSignal.timeout(3000)});throw Error('Offline LAN request succeeded');}
        catch(error){if(error.message==='Offline LAN request succeeded')throw error;}
      });
      await page.evaluate(()=>api('state'));
      assert.equal(ambiguousReplays,0,'Transport replayed a failed LAN POST through the tunnel');
      assert.ok(remoteAPI>remoteBefore);
      lanOffline=false;
      await page.evaluate(()=>{dispatchEvent(new Event('online'));return api('state');});
      await page.waitForFunction(()=>document.querySelector('#connectionRoute').textContent==='Wi-Fi');
      loseLocalReply=true;
      await page.getByRole('textbox',{name:'Message'}).fill('Queued across the LAN handoff.');
      await page.getByRole('button',{name:'Send message',exact:true}).click();
      await page.waitForFunction(()=>connected && !document.querySelector('#outbox').children.length);
      assert.equal(messages.filter(message=>message.text==='Queued across the LAN handoff.').length,1);
      await page.evaluate(async()=>{
        const transport=await import('/transport.js');transport.leave('{}');
        for(const path of ['/enroll','/pair','https://elsewhere.example/api'])
          if((await transport.request(path,{})).status!==403)throw Error('Hosted transport allowed a non-API request');
      });
      assert.ok(lanRequests.every(request=>request.path==='/health' || request.path==='/api'));
      assert.ok(lanRequests.filter(request=>request.path==='/api' && request.method==='POST').every(request=>request.authorization==='Bearer private-hosted-device-token'));
      assert.ok(await page.evaluate(()=>lanFetches.every(request=>request.credentials==='omit' && request.redirect==='error' && request.cache==='no-store')));
      assert.deepEqual(direct,[]);assert.deepEqual(websiteCredentials,[]);
      assert.equal(new URL(page.url()).origin,origin);
      lanOffline=false;
      const upgradesBefore=upgrades.length;
      await page.reload();await page.waitForFunction(()=>connected && document.querySelector('#connectionRoute').textContent==='Wi-Fi');
      assert.equal(upgrades.length,upgradesBefore,'Home reload opened a tunnel before probing the LAN');
      assert.deepEqual(await saved(),lanProfile);
      await watch.checkPush(page,messages,true);
      console.log(name+': hosted pairing, strict local profile, credentialless probes, tunnel-only default, LAN handoff/drain, nonblocking probe, no POST replay, queued lost-reply deduplication and direct home reload passed');
    }finally{
      await browser.close();for(const socket of proxySockets)socket.destroy();site.closeAllConnections();backend.closeAllConnections();lan.closeAllConnections();
      await Promise.all([new Promise(resolve=>site.close(resolve)),new Promise(resolve=>backend.close(resolve)),new Promise(resolve=>lan.close(resolve))]);
      await stop(bridge.child);await stop(peer.child);
    }
  }
}finally{for(const child of children)child.kill();await rm(work,{recursive:true,force:true});}
