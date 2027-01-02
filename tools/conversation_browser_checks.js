// Isolated local fixture: real assets and browser audio, synthetic chat API.
const fs=require('fs'),http=require('http'),path=require('path'),vm=require('vm');
const {webkit,chromium}=require(process.env.PLAYWRIGHT_CORE || 'playwright-core');
const root=path.resolve(__dirname,'..');
const assets={'/circuits.js':'assets/circuit-preview/circuits.js','/':'src/conversation_web/index.html','/components.css':'src/issues/web/components.css','/brand.png':'src/issues/web/icon.png'};
const shellAssets=['/','/media.js','/media.css','/circuits.js','/app.js','/transport.js','/connection.json','/app.css','/components.css','/brand.png','/icon.png','/manifest.webmanifest','/mic.js','/tunnel/tunnel.js','/tunnel/http.js','/tunnel/identity.js','/tunnel/pkg/hey_tunnel.js','/tunnel/pkg/hey_tunnel_bg.wasm'];
const watchers=new Set();
const fixture=new Proxy({},{
 set(target,key,value){
  target[key]=value;
  if(key==='offline' && value)for(const res of watchers)res.destroy();
  if(!target.manual && ['busy','revision','blockState'].includes(key))
   for(const res of watchers)res.write('{"state":true}\n');
  return true;
 }
});
const server=http.createServer((req,res)=>{
 if(fixture.offline){req.socket.destroy();return;}
 if(req.url==='/sw.js' && fixture.failWorker){res.writeHead(503);return res.end();}
 if(req.url===fixture.failAsset){res.writeHead(503);return res.end();}
 if(req.url==='/connection.json'){res.setHeader('Content-Type','application/json');return res.end('{}');}
 if(req.url==='/release.json'){
  res.setHeader('Content-Type','application/json');res.setHeader('Cache-Control','no-store');
  return res.end(JSON.stringify({revision:fixture.release || 'fixture',assets:shellAssets}));
 }
 if(req.url==='/pair' && fixture.pairing){
  let body='';req.on('data',b=>body+=b);req.on('end',()=>{
   fixture.paired=body==='test-pairing-code';res.writeHead(fixture.paired?200:403);res.end();
  });return;
 }
 if(req.url==='/api' && fixture.pairing && !fixture.paired){res.writeHead(403);return res.end();}
 if(req.url==='/api'){
  let body='';req.on('data',b=>body+=b);req.on('end',()=>{
   const p=JSON.parse(body),r={status:'ok'},chat=p.chat || fixture.chat;
   if(p.action==='watch'){
    if(!fixture.messages){res.writeHead(204);return res.end();}
    watchers.add(res);res.once('close',()=>watchers.delete(res));
    fixture.subscriptions=(fixture.subscriptions || 0)+1;fixture.stream=res;
    res.writeHead(200,{'Content-Type':'application/x-ndjson'});
    res.write('{"status":"ok","ready":true,"state":true,"list":true}\n');
    return;
   }
   if(!fixture.messages){res.writeHead(404);return res.end();}
   if(p.action==='state')fixture.reads=(fixture.reads || 0)+1;
   if(p.action==='list'){
    if(fixture.failList){res.writeHead(503);res.end();return;}
    const chats=fixture.chats || [...fixture.messages.keys()].map(id=>({id,title:'Saved conversation'}));
    const start=p.after ? chats.findIndex(c=>c.id===p.after)+1 : 0;
    r.chats=chats.slice(start,start+30);r.next=start+30<chats.length?r.chats.at(-1).id:null;
   }
   if(p.action==='state' && fixture.blockState){res.writeHead(503);res.end();return;}
   if(p.action==='state')Object.assign(r,{chat,queuedSend:true,serverQueue:!!fixture.serverQueue,queue:fixture.queue || [],queuePaused:!!fixture.queuePaused,canCancel:!!fixture.busy,turn:fixture.turn || chat,canSend:fixture.serverQueue || !fixture.busy,voice:{phase:fixture.busy?'thinking':'idle',detail:'Voice off'},start:0,end:fixture.messages.get(chat).length,revision:fixture.revision,messages:fixture.messages.get(chat),tools:[],visuals:[],heading:'Start a conversation'});
   if(p.action==='state')r.suggestion=fixture.suggestion || null;
   if(p.action==='cancel'){if(p.message!==(fixture.turn || chat))r.stale=true;else{fixture.busy=false;fixture.queuePaused=true;}}
   if(p.action==='cancel_queued'){fixture.queue=(fixture.queue || []).filter(item=>item.id!==p.message);r.chat=chat;r.cancelled=!fixture.messages.get(chat).some(message=>message.phoneID===p.message);}
   if(p.action==='resume_queue'){fixture.queuePaused=false;const next=fixture.queue.shift();if(next){fixture.messages.get(chat).push({speaker:'You',text:next.text});fixture.busy=true;fixture.turn=next.id;fixture.revision++;}}
   if(p.action==='upload') {
    fixture.files ??= new Map();
    const key=chat+':'+p.file.id, old=fixture.files.get(key);
    if(old && JSON.stringify(old)!==JSON.stringify({file:p.file,data:p.data}))throw Error('Conflicting upload retry');
    fixture.files.set(key,{file:p.file,data:p.data});
   }
   if(p.action==='attachment')Object.assign(r,fixture.files.get(chat+':'+p.media));
   if(p.action==='send'||p.action==='queue'){
    fixture.attempts++;
    if(!fixture.accepted.has(p.message)){
     if(p.chat!==chat||(!fixture.serverQueue&&fixture.busy)){res.end(JSON.stringify({status:'error',error:'Wrong chat or busy'}));return;}
     fixture.accepted.set(p.message,p.text);
     if(fixture.serverQueue&&(fixture.busy || fixture.queuePaused || fixture.queue?.length))(fixture.queue ??=[]).push({id:p.message,text:p.text});
     else fixture.messages.get(chat).push({speaker:'You',text:p.text,phoneID:p.message,files:(p.files || []).map(id=>fixture.files.get(chat+':'+id).file)});fixture.revision++;
    }
    r.accepted=p.message;
    if(fixture.loseReply){fixture.loseReply=false;fixture.offline=true;req.socket.destroy();return;}
   }
   if(p.action==='open'){r.chat=p.chat;fixture.revision++;}
   if(p.action==='new'){
    r.chat=require('node:crypto').randomUUID();fixture.messages.set(r.chat,[]);fixture.revision++;
    fixture.chats?.unshift({id:r.chat,title:'New chat'});
   }
   res.setHeader('Content-Type','application/json');res.end(JSON.stringify(r));
  });return;
 }
 const file=assets[req.url]||(req.url.match(/^\/(app.js|media.js|media.css|transport.js|app.css|mic.js|sw.js|icon.png|manifest.webmanifest)$/)?'src/conversation_web'+req.url:null)
   || (['/tunnel/tunnel.js','/tunnel/http.js','/tunnel/identity.js','/tunnel/pkg/hey_tunnel.js','/tunnel/pkg/hey_tunnel_bg.wasm'].includes(req.url)?'assets/conversation-tunnel'+req.url.slice('/tunnel'.length):null);
 if(!file){res.writeHead(404);return res.end();}
 res.setHeader('Content-Type',req.url.endsWith('.js')?'text/javascript':req.url.endsWith('.wasm')?'application/wasm':req.url.endsWith('.css')?'text/css':req.url.endsWith('.png')?'image/png':req.url.endsWith('.webmanifest')?'application/manifest+json':'text/html');
 res.setHeader('X-Conversations-Revision',fixture.release || 'fixture');
 res.setHeader('Cache-Control','no-store');res.setHeader('Content-Security-Policy',"default-src 'self'; img-src 'self' data:; frame-ancestors 'none'; base-uri 'none'; form-action 'self'");
 let bytes=fs.readFileSync(path.join(root,file));
 if(req.url==='/sw.js')bytes=bytes.toString().replaceAll('__REVISION__',fixture.release || 'fixture').replace('__ASSETS__',JSON.stringify(shellAssets));
 if(req.url==='/app.js')bytes+='\nwindow.fixtureRelease='+JSON.stringify(fixture.release || 'fixture')+';';
 if(req.url==='/app.css')bytes+='\nbody{--fixture-release:'+JSON.stringify(fixture.release || 'fixture')+'}';
 res.end(bytes);
});
(async()=>{
 await new Promise(r=>server.listen(0,'127.0.0.1',r));const origin='http://127.0.0.1:'+server.address().port;
 try {
  for(const [name,engine] of [['webkit',webkit],['chrome',chromium]]) {
   for(const file of ['conversation_message_state_checks.js','conversation_race_checks.js','conversation_spoken_reply_checks.js','conversation_suggestion_checks.js','conversation_render_checks.js','conversation_presentation_checks.js','conversation_slides_checks.js','conversation_stream_checks.js','conversation_push_checks.js','conversation_model_checks.js','conversation_safari_checks.js','conversation_orientation_checks.js','conversation_recovery_checks.js','conversation_tool_checks.js','conversation_navigation_checks.js','conversation_cached_chats_checks.js','conversation_transport_checks.js','conversation_offline_checks.js','conversation_pairing_checks.js','conversation_sidebar_checks.js','conversation_queue_checks.js','conversation_attachment_checks.js','conversation_cache_checks.js','conversation_cache_update_checks.js']) {
    const browser=await engine.launch(name==='chrome'?{channel:'chrome',headless:true}:{headless:true});
    try {
     for(const key of Object.keys(fixture))delete fixture[key];fixture.browser=name;
     if(file.includes('pairing')) Object.assign(fixture,{pairing:true,failWorker:true});
     const context=await browser.newContext({viewport:{width:390,height:844},serviceWorkers:/offline|pairing|queue|attachment|cache/.test(file)?'allow':'block'});
     const page=await context.newPage();await page.goto(origin);
     console.log(name+': '+await vm.runInThisContext(fs.readFileSync(path.join(root,'tools',file),'utf8'))(page,fixture));
    } finally {await browser.close();}
   }
  }
 } finally {server.close();}
})().catch(e=>{console.error(e);process.exitCode=1;server.close();});
