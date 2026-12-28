import https from 'node:https';
import http from 'node:http';
import net from 'node:net';
import {readFileSync} from 'node:fs';
import {spawn, execFileSync} from 'node:child_process';
import {createInterface} from 'node:readline';
import {resolve} from 'node:path';

const root=resolve(import.meta.dirname,'..'), build=resolve(root,'.build/fixture');
const origin='https://localhost:4788';
let offline=false, remote=false, lost=false, delayedMute=false, revision=1, selected='11111111-1111-4111-8111-111111111111', session=null, muted=false, paused=false, played=0;
let localDown=false, localHang=false, leaveAfterSend=false, sendAttempts=0, bridgeOpens=0;
const localSockets=new Set(), bridgeSockets=new Set();
const chats=new Map([[selected,{id:selected,title:'Plan for today',messages:[]}]]), receipts=new Map();
let inputSequence=0,inputAccepted=0,inputOffset=0,inputBytes=0,inputRetries=0,inputMismatches=0;
let lostInput=false,leaveAfterInput=false,partialInput=false,noInputAcknowledgements=false,slowInput=false;
const inputPackets=new Map();
let outputSent=0, maxPlaybackLead=0;
const playbackRequests=[];
let missingQueuedSend=false, mismatchedChat=false, holdQueue=false, queuePaused=false, lostQueued=false, delayedSend=false;
const delivered=new Set(), cancelRequests=[], resumeRequests=[];
let deferIdleState=false, verifyDelay=false;
const verifyingReplies=[];
let deferActions=false, deferLifecycle=false;
const pendingActions=[], actionRequests=[];
const idleResponses=[];
let peerConfig, bridge;
async function startBridge() {
  bridge=spawn(resolve(root,'../hey-tunnel/target/release/hey-tunnel'),['--listen','127.0.0.1:4789','--router-endpoint',peerConfig.router_endpoint,'--origin',origin,'--tls-cert',resolve(build,'server.pem'),'--tls-key',resolve(build,'server.key')],{stdio:['ignore','ignore','pipe']});
  const child=bridge;
  await new Promise((ready,reject)=>{
    child.once('error',reject);child.once('exit',code=>reject(Error(`Bridge exited before ready: ${code}`)));
    createInterface({input:child.stderr}).on('line',line=>{process.stderr.write(line+'\n');if(line.startsWith('WireGuard bridge listening'))ready();});
  });
}
async function resetBridge() {
  for(const socket of bridgeSockets)socket.destroy();
  if(bridge&&bridge.exitCode===null&&bridge.signalCode===null)await new Promise(done=>{bridge.once('exit',done);bridge.kill();});
  await startBridge();
}
// Count actual tunnel TCP lifetimes without terminating TLS or WebSocket frames.
const bridgeProxy=net.createServer(client=>{
  client.setNoDelay(true);
  bridgeSockets.add(client);bridgeOpens++;
  const backend=net.connect(4789,'127.0.0.1');
  backend.setNoDelay(true);
  client.pipe(backend).pipe(client);
  client.on('error',()=>backend.destroy());backend.on('error',()=>client.destroy());
  client.on('close',()=>{bridgeSockets.delete(client);backend.destroy();});
  backend.on('close',()=>client.destroy());
}).listen(4788,'127.0.0.1');
const peer=spawn(resolve(build,'peer'),['--control','--agent-backend','http://127.0.0.1:4787'],{stdio:['ignore','pipe','inherit']});
createInterface({input:peer.stdout}).once('line',async line=>{
  peerConfig=JSON.parse(line);
  await startBridge();
  console.log('Fixture ready: native HTTPS + real WireGuard over WSS.');
});
function deliver(chat,text,id){
  delivered.add(id);
  chat.messages.push({speaker:'You',text},{speaker:'Hey Boss',text:'Start with the proposal while you have a clear hour.\n\n- Finish the proposal\n- Review the conversation flow\n- Leave the evening open'});revision++;
}
async function handler(req,res) {
  if(localDown&&req.socket.localPort===8443){req.socket.destroy();return;}
  if(localHang&&req.socket.localPort===8443)return;
  let bytes=''; for await(const part of req)bytes+=part;
  const json=(value,status=200)=>{res.writeHead(status,{'Content-Type':'application/json'});res.end(JSON.stringify(value));};
  if(req.url==='/control') {
    const input=bytes?JSON.parse(bytes):{};
    if(input.reset||input.releaseIdleState){deferIdleState=false;for(const reply of idleResponses.splice(0))reply();}
    if(input.reset||input.releaseActions){deferActions=false;deferLifecycle=false;for(const pending of pendingActions.splice(0))pending.complete(!!input.failAction);}
    if(input.releaseAction)pendingActions.shift()?.complete(!!input.failAction);
    if('deferActions'in input)deferActions=input.deferActions;
    if('deferLifecycle'in input)deferLifecycle=input.deferLifecycle;
    if(input.reset)actionRequests.length=0;
    // Each reset starts an independent test scenario, including rate-limit state.
    if(input.reset)await resetBridge();
    if(input.reset){offline=false;remote=false;lost=false;delayedMute=false;localDown=false;localHang=false;leaveAfterSend=false;sendAttempts=0;bridgeOpens=0;session=null;muted=false;paused=false;receipts.clear();for(const chat of chats.values()){chat.messages=[];chat.queue=[];}revision++;}
    if(input.reset){outputSent=0;maxPlaybackLead=0;playbackRequests.length=0;}
    if(input.reset){inputSequence=0;inputAccepted=0;inputOffset=0;inputBytes=0;inputRetries=0;inputMismatches=0;lostInput=false;leaveAfterInput=false;partialInput=false;noInputAcknowledgements=false;slowInput=false;inputPackets.clear();}
    if(input.reset||input.releaseVerifyingStates){verifyDelay=false;for(const release of verifyingReplies.splice(0))release();}
    if('verifyDelay'in input)verifyDelay=input.verifyDelay;
    if(input.reset){missingQueuedSend=false;mismatchedChat=false;holdQueue=false;queuePaused=false;lostQueued=false;delayedSend=false;delivered.clear();cancelRequests.length=0;resumeRequests.length=0;}
    if('missingQueuedSend'in input)missingQueuedSend=input.missingQueuedSend;
    if('mismatchedChat'in input)mismatchedChat=input.mismatchedChat;
    if('holdQueue'in input)holdQueue=input.holdQueue;if('queuePaused'in input)queuePaused=input.queuePaused;
    if('lostQueued'in input)lostQueued=input.lostQueued;if('delayedSend'in input)delayedSend=input.delayedSend;
    if('offline'in input)offline=input.offline;if('remote'in input)remote=input.remote;if('lost'in input)lost=input.lost;
    if('delayedMute'in input)delayedMute=input.delayedMute;
    if('leaveAfterSend'in input)leaveAfterSend=input.leaveAfterSend;
    if('localDown'in input){localDown=input.localDown;if(localDown)for(const socket of localSockets)socket.destroy();}
    if('localHang'in input)localHang=input.localHang;
    if('lostInput'in input)lostInput=input.lostInput;if('leaveAfterInput'in input)leaveAfterInput=input.leaveAfterInput;
    if('partialInput'in input)partialInput=input.partialInput;if('noInputAcknowledgements'in input)noInputAcknowledgements=input.noInputAcknowledgements;
    if('slowInput'in input)slowInput=input.slowInput;
    if('deferIdleState'in input)deferIdleState=input.deferIdleState;
    if(input.longHistory){chats.get(selected).messages=Array.from({length:80},(_,index)=>({speaker:index%2?'Hey Boss':'You',text:`History message ${index+1}.`}));revision++;}
    return json({offline,remote,localDown,receipts:receipts.size,sendAttempts,session,played,tunnels:bridgeSockets.size,bridgeOpens,inputAccepted,inputBytes,inputRetries,inputMismatches,maxPlaybackLead,playbackRequests,pendingIdleStates:idleResponses.length,verifyingStates:verifyingReplies.length,pendingActions:pendingActions.map(({action,session})=>({action,session})),actionRequests,cancelRequests,resumeRequests,delivered:delivered.size,queued:[...chats.values()].flatMap(chat=>chat.queue||[])});
  }
  if(req.url==='/health')return json({local:!remote,enrollment:true},offline?503:200);
  if(req.url==='/test-profile' && req.socket.localPort===4787) {
    if(!peerConfig)return json({},503);
    const input=JSON.parse(bytes);
    // Read the simulator's copied public command without a second app's paste prompt.
    const public_key=input.copiedCommand
      ? execFileSync('xcrun',['simctl','pbpaste','booted'],{encoding:'utf8'}).trim().match(/^hey-boss chat web --pair-browser ([A-Za-z0-9+/]{43}=)$/)?.[1]
      : input.public_key;
    const key=Buffer.from(public_key||'','base64');
    if(key.length!==32 || key.toString('base64')!==public_key)return json({},400);
    const enrolled=await fetch(peerConfig.control_url,{method:'POST',body:JSON.stringify({public_key,address:'10.254.254.2'})});
    if(!enrolled.ok)return json({},503);
    return json({public_key,bridge_url:'wss://localhost:4788/tunnel',router_public_key:peerConfig.router_public_key,tunnel_address:'10.254.254.2',backend_url:'https://backend.internal:8443/',backend_address:'10.254.254.1',ca_certificate:peerConfig.ca_certificate,token:'fixture-token',local_url:'https://localhost:8443'});
  }
  if(req.headers.origin!==origin || req.headers.authorization!=='Bearer fixture-token')return json({},403);
  if(req.url!=='/api')return json({},404);
  if(offline)return json({},503);
  const p=JSON.parse(bytes), chat=chats.get(p.chat)||chats.get(selected);
  const action=['mute','pause','model','cancel_queued','resume_queue'].includes(p.action);
  const lifecycle=['list','open','new','stop'].includes(p.action);
  const deferred=action||lifecycle;
  if(deferred)actionRequests.push({action:p.action,session:p.session});
  const reply=value=>{
    const complete=fail=>json(fail?{status:'error',error:'Delayed action failed.'}:{status:'ok',...value});
    if((deferActions&&action)||(deferLifecycle&&lifecycle))pendingActions.push({action:p.action,session:p.session,complete});
    else complete(false);
  };
  switch(p.action) {
    case 'list':return reply({chats:[...chats.values()].map(({id,title})=>({id,title})),next:null});
    case 'state': {
      if(verifyDelay&&req.socket.localPort===4787)await new Promise(resolve=>verifyingReplies.push(resolve));
      const end=Math.min(chat.messages.length,Math.max(0,p.before??chat.messages.length)),start=Math.max(0,end-30);
      const state={chat:mismatchedChat?"22222222-2222-4222-8222-222222222222":chat.id,revision,probe:p.probe,mine:session===p.session,voice:{phase:session?'listening':'idle',message:session?'Listening':'Voice off'},...(p.revision===revision?{}:{messages:chat.messages.slice(start,end),heading:chat.title,hint:'Start voice or type a message.',placeholder:'Message Hey Boss…'}),muted,paused,canPause:!!session,canSend:true,...(missingQueuedSend?{}:{queuedSend:true}),serverQueue:!missingQueuedSend,queuePaused,canSelectModel:!session,model:'default',models:[{id:'default',name:'Hey Boss'}],start,end,queue:chat.queue||[]};
      if(deferIdleState&&!session){idleResponses.push(()=>reply(state));return;}
      return reply(state);
    }
    case 'send':
      sendAttempts++;
      if(!receipts.has(p.message)){
        receipts.set(p.message,p.chat);
        if(holdQueue){chat.queue??=[];chat.queue.push({id:p.message,text:p.text});revision++;}
        else deliver(chat,p.text,p.message);
      }
      if(lostQueued){lostQueued=false;offline=true;res.destroy();return;}
      if(delayedSend)await new Promise(resolve=>setTimeout(resolve,300));
      if(lost){lost=false;res.destroy();return;}
      if(leaveAfterSend&&req.socket.localPort===8443){leaveAfterSend=false;localDown=true;for(const socket of localSockets)socket.destroy();return;}
      return reply({accepted:p.message});
    case 'cancel_queued':
      cancelRequests.push({chat:p.chat,message:p.message});
      chat.queue=(chat.queue||[]).filter(item=>item.id.toLowerCase()!==p.message.toLowerCase());revision++;
      return reply({chat:chat.id,cancelled:!delivered.has(p.message)});
    case 'resume_queue':
      resumeRequests.push({chat:p.chat});queuePaused=false;holdQueue=false;
      for(const item of chat.queue||[])deliver(chat,item.text,item.id);chat.queue=[];revision++;
      return reply({chat:chat.id});
    case 'new': selected=crypto.randomUUID();chats.set(selected,{id:selected,title:'New conversation',messages:[]});revision++;return reply({chat:selected});
    case 'open':selected=p.chat;revision++;return reply({chat:selected});
    case 'start':session=p.session;muted=false;paused=false;played=0;outputSent=0;maxPlaybackLead=0;playbackRequests.length=0;inputSequence=0;inputAccepted=0;inputOffset=0;inputBytes=0;inputRetries=0;inputMismatches=0;inputPackets.clear();return reply({chat:chat.id,duplex:false,inputAcknowledged:!noInputAcknowledgements,inputBytes:32768});
    case 'stop':
      if(session!==p.session)return json({status:'error',error:'Voice session ended.'});
      session=null;return reply({});
    case 'mute':muted=!muted;if(delayedMute)await new Promise(resolve=>setTimeout(resolve,600));return reply({});
    case 'pause':paused=!paused;return reply({});
    case 'exchange':
      if(session!==p.session)return json({status:'error',error:'Voice session ended.'});
      playbackRequests.push({input:p.input||0,generation:p.generation,played:p.played,received:p.received,window:p.playbackMilliseconds??500});
      if(playbackRequests.length>32)playbackRequests.shift();
      if(p.pcm){
        if(slowInput)await new Promise(resolve=>setTimeout(resolve,350));
        const pcm=Buffer.from(p.pcm,'base64');
        if(!Number.isSafeInteger(p.input)||p.input<1)return json({status:'error',error:'Invalid microphone sequence.'});
        const previous=inputPackets.get(p.input);
        if(previous){inputRetries++;if(!previous.equals(pcm)){inputMismatches++;return json({status:'error',error:'Microphone retry changed bytes.'});}}
        else inputPackets.set(p.input,pcm);
        if(p.input>inputSequence){inputSequence=p.input;inputOffset=0;}
        if(p.input===inputSequence&&inputAccepted<inputSequence){
          if(muted){inputAccepted=inputSequence;}
          else{
            const count=partialInput&&inputOffset===0?Math.min(64,pcm.length):pcm.length-inputOffset;
            inputBytes+=count;inputOffset+=count;
            if(inputOffset===pcm.length)inputAccepted=inputSequence;
          }
        }
        if(lostInput&&inputAccepted===p.input){lostInput=false;res.destroy();return;}
        if(leaveAfterInput&&inputAccepted===p.input&&req.socket.localPort===8443){leaveAfterInput=false;localDown=true;for(const socket of localSockets)socket.destroy();return;}
      }
      if(p.generation===1)played=Math.max(played,Math.min(outputSent,p.played??0));
      if(paused)return reply({generation:1,paused,volume:0.1,input:inputAccepted});
      // Match the audited daemon contract: first500ms, later750ms, total500–1500ms.
      const window=Math.min(1500,Math.max(500,p.playbackMilliseconds??500));
      const offset=p.generation===1?Math.min(outputSent,Math.max(played,p.received??0)):0;
      const count=Math.max(0,Math.min(offset===0?12000:18000,played+24*window-offset)), pcm=Buffer.alloc(count*2);
      outputSent=Math.max(outputSent,offset+count);maxPlaybackLead=Math.max(maxPlaybackLead,offset+count-played);
      for(let i=0;i<count;i++)pcm.writeInt16LE(Math.round(Math.sin((offset+i)*2*Math.PI*220/24000)*100),i*2);
      return reply({generation:1,paused,volume:0.1,offset,rate:24000,pcm:pcm.toString('base64'),input:inputAccepted});
    default:return reply({});
  }
}
const servers=[https.createServer({key:readFileSync(resolve(build,'server.key')),cert:readFileSync(resolve(build,'server.pem'))},handler).listen(8443,'127.0.0.1'),http.createServer(handler).listen(4787,'127.0.0.1')];
servers[0].on('connection',socket=>{localSockets.add(socket);socket.on('close',()=>localSockets.delete(socket));});
process.on('SIGTERM',()=>{peer.kill();bridge?.kill();for(const socket of bridgeSockets)socket.destroy();bridgeProxy.close();servers.forEach(server=>server.close());process.exit(0);});
