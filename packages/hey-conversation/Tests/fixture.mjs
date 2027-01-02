import https from 'node:https';
import http from 'node:http';
import net from 'node:net';
import dgram from 'node:dgram';
import {readFileSync} from 'node:fs';
import {spawn, execFileSync} from 'node:child_process';
import {createInterface} from 'node:readline';
import {resolve} from 'node:path';
import {mediaControl,mediaReply} from './media-fixture.mjs';

const root=resolve(import.meta.dirname,'..'), build=resolve(root,'.build/fixture');
const replays=process.env.CONVERSATION_REPLAY?JSON.parse(readFileSync(process.env.CONVERSATION_REPLAY,'utf8')):[];
const origin='https://127.0.0.1:4788';
let offline=false, remote=false, lost=false, delayedMute=false, revision=1, selected='11111111-1111-4111-8111-111111111111', session=null, muted=false, paused=false, played=0;
let localDown=false, localHang=false, healthHang=false, leaveAfterSend=false, sendAttempts=0, bridgeOpens=0;
let bridgeDown=false;
let upgradeVPN=false;
let vpnDown=false, vpnClient;
const vpnProxy=dgram.createSocket('udp4');
vpnProxy.on('message',(packet,address)=>{
  if(vpnDown || !peerConfig)return;
  const [host,port]=peerConfig.router_endpoint.split(':');
  if(address.port===Number(port)) { if(vpnClient)vpnProxy.send(packet,vpnClient.port,vpnClient.address); }
  else { vpnClient=address;vpnProxy.send(packet,Number(port),host); }
});
vpnProxy.bind(0,'127.0.0.1');
const localSockets=new Set(), bridgeSockets=new Set();
const chats=new Map([[selected,{id:selected,title:'Plan for today',messages:[]}]]), receipts=new Map();
let inputSequence=0,inputAccepted=0,inputOffset=0,inputBytes=0,inputRetries=0,inputMismatches=0;
let lostInput=false,leaveAfterInput=false,partialInput=false,noInputAcknowledgements=false,noDuplex=false,slowInput=false,blockedInput=false;
let holdRemoteInput=false, pendingStart=false, lostStart=false;
const startRequests=[];
const startOptions=[];
let keepRecording=false, maxInputBytes=131072, omitInputBytes=false, maxInputPacket=0;
const remoteInputReplies=[];
const inputPackets=new Map();
let outputSent=0, maxPlaybackLead=0, exchangeRequests=0, playbackOnly=false, speechReady=false;
const spokenSends=[];
const playbackRequests=[];
let missingQueuedSend=false, mismatchedChat=false, holdQueue=false, queuePaused=false, lostQueued=false, delayedSend=false;
const delivered=new Set(), cancelRequests=[], resumeRequests=[];
let holdReply=false, malformedAck=false, rejectedChat=null, staleCancel=false;
let cancelFailures=0, loseCancelReply=false;
const sendRequests=[];
let deferIdleState=false, verifyDelay=false;
const verifyingReplies=[];
let deferActions=false, deferLifecycle=false, holdSend=false;
let replyControls=false, decoding=false, silentPlayback=false, rejectMute=false, legacyMuteAck=false;
let recordingWhileThinking=false, finishes=0;
let approval=null;
const approvalDecisions=[];
const attachmentData=readFileSync(resolve(root,'Tests/attachment.md'));
const attachmentFile={id:'77777777-7777-4777-8777-777777777777',name:'Conversation notes.txt',type:'text/plain',size:attachmentData.length};
let attachmentWrongMetadata=false, attachmentWrongByteCount=false;
const attachmentRequests=[];
const uploads=new Map(), uploadRequests=[];
let loseUploadReply=false;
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
  if(bridgeDown){client.destroy();return;}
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
function deliver(chat,text,id,files){
  delivered.add(id);
  chat.turn=id;
  if(holdReply){chat.activeTurn=id;chat.messages.push({speaker:'You',text,phoneID:id,files});revision++;return;}
  chat.messages.push({speaker:'You',text,phoneID:id,files},{speaker:'Hey Boss',text:'Start with the proposal while you have a clear hour.\n\n- Finish the proposal\n- Review the conversation flow\n- Leave the evening open'});revision++;
}
async function handler(req,res) {
  if(localDown&&req.socket.localPort===8443){req.socket.destroy();return;}
  if(localHang&&req.socket.localPort===8443)return;
  let bytes='';
  try { for await(const part of req)bytes+=part; }
  catch(error) { if(req.aborted)return; throw error; }
  const json=(value,status=200)=>{res.writeHead(status,{'Content-Type':'application/json'});res.end(JSON.stringify(value));};
  if(req.url==='/replays' && req.socket.localPort===4787)return json(replays.map(({title,messages,visuals})=>({title,messages:messages.length,visuals})));
  if(req.url==='/control') {
    const input=bytes?JSON.parse(bytes):{};
    if(input.reset)healthHang=false;
    if('healthHang'in input)healthHang=input.healthHang;
    if(input.reset){holdReply=false;malformedAck=false;rejectedChat=null;staleCancel=false;sendRequests.length=0;}
    if('holdReply'in input)holdReply=input.holdReply;
    if('malformedAck'in input)malformedAck=input.malformedAck;
    if('rejectedChat'in input)rejectedChat=input.rejectedChat;
    if('staleCancel'in input)staleCancel=input.staleCancel;
    if(input.reset){cancelFailures=0;loseCancelReply=false;}
    if('cancelFailures'in input)cancelFailures=input.cancelFailures;
    if('loseCancelReply'in input)loseCancelReply=input.loseCancelReply;
    if(input.reset)vpnDown=false;
    if('vpnDown'in input)vpnDown=input.vpnDown;
    if(input.reset)upgradeVPN=false;
    if('upgradeVPN'in input)upgradeVPN=input.upgradeVPN;
    if(input.reset)bridgeDown=false;
    if('bridgeDown'in input){bridgeDown=input.bridgeDown;if(bridgeDown)for(const socket of bridgeSockets)socket.destroy();}
    if(input.reset||input.releaseIdleState){deferIdleState=false;for(const reply of idleResponses.splice(0))reply();}
    if(input.reset||input.releaseRemoteInput){holdRemoteInput=false;for(const reply of remoteInputReplies.splice(0))reply();}
    if('holdRemoteInput'in input)holdRemoteInput=input.holdRemoteInput;
    if(input.reset||input.releaseActions){deferActions=false;deferLifecycle=false;holdSend=false;for(const pending of pendingActions.splice(0))pending.complete(!!input.failAction);}
    if(input.releaseAction)pendingActions.shift()?.complete(!!input.failAction);
    if('deferActions'in input)deferActions=input.deferActions;
    if('deferLifecycle'in input)deferLifecycle=input.deferLifecycle;
    if('holdSend'in input)holdSend=input.holdSend;
    if(input.reset){replyControls=false;decoding=false;silentPlayback=false;pendingStart=false;lostStart=false;startRequests.length=0;startOptions.length=0;keepRecording=false;maxInputBytes=131072;omitInputBytes=false;maxInputPacket=0;}
    if('maxInputBytes'in input)maxInputBytes=input.maxInputBytes;
    if('omitInputBytes'in input)omitInputBytes=input.omitInputBytes;
    if(session&&input.heartbeatAge>=120&&!keepRecording){session=null;revision++;}
    if('decoding'in input){decoding=input.decoding;revision++;}
    if(input.reset){recordingWhileThinking=false;finishes=0;}
    if('recordingWhileThinking'in input){recordingWhileThinking=input.recordingWhileThinking;revision++;}
    if('silentPlayback'in input){silentPlayback=input.silentPlayback;played=0;outputSent=0;}
    if(input.reset){rejectMute=false;legacyMuteAck=false;}
    if('rejectMute'in input)rejectMute=input.rejectMute;
    if('legacyMuteAck'in input)legacyMuteAck=input.legacyMuteAck;
    if('pendingStart'in input)pendingStart=input.pendingStart;
    if('lostStart'in input)lostStart=input.lostStart;
    if(input.endVoice)session=null;
    if(input.reset){approval=null;approvalDecisions.length=0;}
    if(input.reset){attachmentWrongMetadata=false;attachmentWrongByteCount=false;attachmentRequests.length=0;}
    if(input.reset){uploads.clear();uploadRequests.length=0;loseUploadReply=false;}
    if('loseUploadReply'in input)loseUploadReply=input.loseUploadReply;
    if('attachmentWrongMetadata'in input)attachmentWrongMetadata=input.attachmentWrongMetadata;
    if('attachmentWrongByteCount'in input)attachmentWrongByteCount=input.attachmentWrongByteCount;
    if('longApproval'in input){approval=input.longApproval?{id:crypto.randomUUID(),text:readFileSync(resolve(root,'Tests/approval.md'),'utf8')}:null;revision++;}
    if('replyControls'in input){replyControls=input.replyControls;revision++;}
    if(input.reset)actionRequests.length=0;
    // Each reset starts an independent test scenario, including rate-limit state.
    if(input.reset)await resetBridge();
    if(input.reset){offline=false;remote=false;lost=false;delayedMute=false;localDown=false;localHang=false;leaveAfterSend=false;sendAttempts=0;bridgeOpens=0;session=null;muted=false;paused=false;receipts.clear();selected='11111111-1111-4111-8111-111111111111';chats.clear();chats.set(selected,{id:selected,title:'Plan for today',messages:[],queue:[]});revision++;}
    if(input.reset){playbackOnly=false;speechReady=false;spokenSends.length=0;outputSent=0;maxPlaybackLead=0;exchangeRequests=0;playbackRequests.length=0;}
    if(input.reset){inputSequence=0;inputAccepted=0;inputOffset=0;inputBytes=0;inputRetries=0;inputMismatches=0;lostInput=false;leaveAfterInput=false;partialInput=false;noInputAcknowledgements=false;noDuplex=false;slowInput=false;blockedInput=false;inputPackets.clear();}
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
    if('partialInput'in input)partialInput=input.partialInput;if('noInputAcknowledgements'in input)noInputAcknowledgements=input.noInputAcknowledgements;if('noDuplex'in input)noDuplex=input.noDuplex;
    if('slowInput'in input)slowInput=input.slowInput;
    if('blockedInput'in input)blockedInput=input.blockedInput;
    if('deferIdleState'in input)deferIdleState=input.deferIdleState;
    if(mediaControl(input,chats.get(selected)))revision++;
    if(Number.isInteger(input.replayChat)){
      const replay=replays[input.replayChat],chat=chats.get(selected),end=input.replayEnd??replay.messages.length;
      chat.messages=replay.messages.slice(0,end);chat.visuals=replay.visuals.filter(v=>v.at<=end);chat.tools=replay.tools.filter(t=>t.at<=end);chat.media=replay.media;revision++;
    }
    if('suggestion'in input){chats.get(selected).suggestion=input.suggestion?{id:'suggested-turn',text:input.suggestion}:null;revision++;}
    if(input.externalStop){const chat=chats.get(selected);chat.activeTurn=null;chat.turn=null;revision++;}
    if(input.streamReply){chats.get(selected).messages.push({speaker:'Hey Boss',text:'I am checking the connection now.'});revision++;}
    if(input.finishReply){
      const chat=chats.get(selected);chat.activeTurn=null;approval=null;holdReply=false;
      if(!queuePaused){const queued=chat.queue||[];chat.queue=[];for(const item of queued)deliver(chat,item.text,item.id,item.files);}
      revision++;
    }
    if(input.manyChats){
      for(const title of ['Morning Routine','Dog Observation','Cloudflare Removal','Conversation Management','FileSystem and Redis','AWS Memcached Comparison','Morning Check-In','Feedback on T3','Aurora vs. Postgres','Agent Architecture Proposal','Proposal Gaps Discussion','PDF Bag Issue','Morning Routine Update','Database Changes for the Conversation Service','Email Draft for the Team','Cloudflare Tunnel and Local App Delivery']){
        const id=crypto.randomUUID();chats.set(id,{id,title,messages:[],queue:[]});
      }
    }
    if(input.longHistory){chats.get(selected).messages=Array.from({length:80},(_,index)=>({speaker:index%2?'Hey Boss':'You',text:`History message ${index+1}.`}));revision++;}
    if('toolActivity'in input){
      chats.get(selected).tools=input.toolActivity?[
        {at:0,label:'Read settings',state:'Completed',detail:'Voice enabled'},
        {at:0,label:'Check connection',state:'Completed',detail:'Connected'},
        {at:0,label:'Run checks',state:'Running',detail:'cargo test\nChecking voice playback…'},
        {at:0,label:'Read missing file',state:'Failed',detail:'File not found'}
      ]:[];revision++;
    }
    if(input.completeTools){for(const tool of chats.get(selected).tools||[])if(tool.state==='Running'){tool.state='Completed';tool.detail='All checks passed';}revision++;}
    if(input.toolReply){chats.get(selected).messages.push({speaker:'Hey Boss',text:'The checks are complete.'});revision++;}
    if(input.pagedTools){chats.get(selected).tools=[{at:50,label:'Page boundary',state:'Completed',detail:'First visible step'},{at:80,label:'Latest step',state:'Running',detail:'Still working'}];revision++;}
    if(input.richHistory){
      const content=readFileSync(resolve(root,'Tests/rich-content.md'),'utf8');
      chats.get(selected).messages=Array.from({length:80},(_,index)=>({speaker:'Hey Boss',text:`${content}\n\nRich history message ${index+1} complete.`}));revision++;
    }
    if(input.tableContent){chats.get(selected).messages=[{speaker:'Hey Boss',text:readFileSync(resolve(root,'Tests/table.md'),'utf8')}];revision++;}
    if(input.richContent){chats.get(selected).messages=[{speaker:'Hey Boss',text:readFileSync(resolve(root,'Tests/rich-content.md'),'utf8')}];revision++;}
    if(input.listContent){chats.get(selected).messages=[{speaker:'Hey Boss',text:readFileSync(resolve(root,'Tests/lists.md'),'utf8')}];revision++;}
    if(input.streamingSelection){chats.get(selected).messages=[{speaker:'Hey Boss',text:readFileSync(resolve(root,'Tests/streaming-selection.md'),'utf8').split('\n\n')[0]}];revision++;}
    if(input.appendStreamingSelection){chats.get(selected).messages[0].text=readFileSync(resolve(root,'Tests/streaming-selection.md'),'utf8');revision++;}
    if(input.streamingTableSelection){chats.get(selected).messages=[{speaker:'Hey Boss',text:readFileSync(resolve(root,'Tests/streaming-table-selection.md'),'utf8').split('| --- | --- |')[0]}];revision++;}
    if(input.appendStreamingTableSelection){chats.get(selected).messages[0].text=readFileSync(resolve(root,'Tests/streaming-table-selection.md'),'utf8');revision++;}
    if(input.attachmentContent){chats.get(selected).messages=[{speaker:'You',text:'',files:[attachmentFile]}];revision++;}
    if(input.queuedAttachment){chats.get(selected).messages=[];chats.get(selected).queue=[{id:'88888888-8888-4888-8888-888888888888',text:'',files:[attachmentFile]}];revision++;}
    return json({sendRequests,activeTurn:chats.get(selected).activeTurn,playbackOnly,spokenSends,finishes,firstInput:inputPackets.values().next().value?.toString('base64'),startRequests,startOptions,maxInputPacket,offline,remote,localDown,receipts:receipts.size,receiptChats:Object.fromEntries(receipts),sendAttempts,session,played,outputSent,tunnels:bridgeSockets.size,bridgeOpens,inputAccepted,inputBytes,inputRetries,inputMismatches,pendingRemoteInput:remoteInputReplies.length,maxPlaybackLead,playbackRequests,pendingIdleStates:idleResponses.length,verifyingStates:verifyingReplies.length,pendingActions:pendingActions.map(({action,session})=>({action,session})),actionRequests,cancelRequests,resumeRequests,approval,approvalDecisions,attachmentRequests,uploadRequests,delivered:delivered.size,queued:[...chats.values()].flatMap(chat=>chat.queue||[])});
  }
  if(req.url==='/health'){if(healthHang)return;return json({local:!remote,enrollment:true},offline?503:200);}
  if((req.url==='/test-profile' && req.socket.localPort===4787) || req.url==='/enroll') {
    if(req.url==='/enroll' && (!upgradeVPN || req.headers.origin!==origin || req.headers.authorization!=='Bearer fixture-token'))return json({},403);
    try {
      if(!peerConfig)return json({},503);
      const input=JSON.parse(bytes);
      // Read the simulator's copied public command without a second app's paste prompt.
      const public_key=input.copiedCommand
        ? execFileSync('xcrun',['simctl','pbpaste',process.env.CONVERSATION_SIMULATOR||'booted'],{encoding:'utf8'}).trim().match(/^hey-boss chat web --pair-browser ([A-Za-z0-9+/]{43}=)$/)?.[1]
        : input.public_key;
      const key=Buffer.from(public_key||'','base64');
      if(key.length!==32 || key.toString('base64')!==public_key)return json({},400);
      const enrolled=await fetch(peerConfig.control_url,{method:'POST',body:JSON.stringify({public_key,address:'10.254.254.2'})});
      if(!enrolled.ok)return json({},503);
      const profile={public_key,bridge_url:'wss://127.0.0.1:4788/tunnel',router_public_key:peerConfig.router_public_key,tunnel_address:'10.254.254.2',backend_url:'https://backend.internal:8443/',backend_address:'10.254.254.1',ca_certificate:peerConfig.ca_certificate,token:'fixture-token',local_url:'https://127.0.0.1:8443'};
      if(input.udp || req.url==='/enroll')profile.vpn={endpoint:'udp://127.0.0.1:'+vpnProxy.address().port,router_public_key:peerConfig.router_public_key,tunnel_address:'10.254.254.2'};
      if(input.copyToSimulator)execFileSync('xcrun',['simctl','pbcopy',process.env.CONVERSATION_SIMULATOR||'booted'],{input:JSON.stringify(profile)});
      return json(profile);
    } catch(error) {
      console.error('Fixture pairing failed:',error.message);
      return json({error:'Fixture pairing failed.'},503);
    }
  }
  if(req.headers.origin!==origin || req.headers.authorization!=='Bearer fixture-token')return json({},403);
  if(req.url!=='/api')return json({},404);
  if(offline)return json({},503);
  const p=JSON.parse(bytes), chat=chats.get(p.chat)||chats.get(selected);
  if(p.action==='exchange'&&Buffer.byteLength(bytes)>256*1024)return json({},413);
  const action=['mute','pause','cancel','model','cancel_queued','resume_queue','allow','decline'].includes(p.action);
  const lifecycle=['list','open','new','stop','attachment'].includes(p.action);
  const deferred=action||lifecycle;
  if(deferred)actionRequests.push({action:p.action,session:p.session,chat:p.chat,message:p.message});
  const reply=value=>{
    const complete=fail=>json(fail?{status:'error',error:'Delayed action failed.'}:{status:'ok',...value});
    if((deferActions&&action)||(deferLifecycle&&lifecycle)||(holdSend&&['send','queue'].includes(p.action)))pendingActions.push({action:p.action,session:p.session,complete});
    else complete(false);
  };
  switch(p.action) {
    case 'slide':
      if(chat.slideState?.id!==p.media || !Number.isInteger(p.slide) || p.slide<1 || p.slide>2)return reply({status:'error',error:'Invalid slide.'});
      chat.slideState={id:p.media,index:p.slide,serial:chat.slideState.serial+1};return reply({});
    case 'image':return reply(chat.media?.[p.media]??mediaReply(chat,p.media));
    case 'allow':case 'decline':
      if(!approval||p.text!==approval.id)return json({status:'error',error:'This approval has ended.'});
      approvalDecisions.push({action:p.action,text:p.text});approval=null;revision++;return reply({});
    case 'list':return reply({chats:[...chats.values()].reverse().map(({id,title})=>({id,title})),next:null});
    case 'state': {
      if(verifyDelay&&req.socket.localPort===4787)await new Promise(resolve=>verifyingReplies.push(resolve));
      const end=Math.min(chat.messages.length,Math.max(0,p.before??chat.messages.length)),start=Math.max(0,end-30);
      const messages=chat.messages.slice(start,end).map(message=>{
        const row={...message};
        if(row.speaker!=='You'&&p.format!=='markdown'){
          row.html='<p>'+String(row.text??'').replace(/[&<>"']/g,char=>({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[char]))+'</p>';
          delete row.text;
        }
        return row;
      });
      const state={supportsSpokenReplies:true,playbackOnly,chat:mismatchedChat?"22222222-2222-4222-8222-222222222222":chat.id,revision,probe:p.probe,mine:session===p.session,voice:{phase:session?'listening':'idle',message:session?'Listening':'Voice off'},...(p.revision===revision?{}:{messages,heading:chat.title,hint:'Start voice or type a message.',placeholder:'Message Hey Boss…'}),muted,paused,canPause:!!session,canSend:true,...(missingQueuedSend?{}:{queuedSend:true}),serverQueue:!missingQueuedSend,queuePaused,canSelectModel:!session,model:'default',models:[{id:'default',name:'Hey Boss'}],start,end,queue:chat.queue||[]};
      state.approval=approval;
      state.turn=chat.activeTurn||chat.turn;
      state.canCancel=!!chat.activeTurn;
      state.suggestion=chat.activeTurn?null:chat.suggestion;
      if(chat.activeTurn)state.voice={phase:'thinking',message:'Thinking'};
      state.slideState=chat.slideState;
      if(p.revision!==revision)state.visuals=(chat.visuals||[]).filter(visual=>visual.at>=start&&visual.at<=end);
      if(p.revision!==revision)state.tools=(chat.tools||[]).filter(tool=>tool.at>=start&&tool.at<=end);
      if(replyControls&&session)Object.assign(state,{voice:{phase:'speaking',message:'Speaking',interrupt:true},canCancel:true,turn:'fixture-turn',interruptLabel:'Speak now'});
      if(decoding==='accepted'&&session)Object.assign(state,{voice:{phase:'thinking',message:'Thinking'},turn:'accepted-turn',messages:[...messages,{speaker:'You',text:'Hello',phoneID:'accepted-turn'}]});
      else if(decoding&&session)state.voice={phase:'decoding',message:'Transcribing'};
      if(recordingWhileThinking&&session)state.voice={phase:'recording',message:'Recording',processing:true};
      if(deferIdleState&&!session){idleResponses.push(()=>reply(state));return;}
      return reply(state);
    }
    case 'upload': {
      if(Buffer.byteLength(bytes)>8*1024*1024-1024)return json({},413);
      const file=p.file, data=Buffer.from(p.data||'', 'base64'), key=p.chat+'/'+file?.id;
      uploadRequests.push({chat:p.chat,id:file?.id});
      if(!file||!file.size||file.size>5*1024*1024||file.size!==data.length)return json({status:'error',error:'Invalid attachment.'});
      const previous=uploads.get(key);
      if(previous&&(['id','name','type','size'].some(key=>previous.file[key]!==file[key])||!previous.data.equals(data)))return json({status:'error',error:'Attachment ID reused with different contents.'});
      uploads.set(key,{file,data});
      if(loseUploadReply){loseUploadReply=false;offline=true;res.destroy();return;}
      return reply({file});
    }
    case 'attachment': {
      attachmentRequests.push({chat:p.chat,media:p.media});
      const file=chat.messages.flatMap(message=>message.files||[]).find(file=>file.id===p.media);
      if(p.chat!==chat.id||!file)return json({status:'error',error:'Attachment not found.'});
      const data=uploads.get(p.chat+'/'+file.id)?.data||attachmentData;
      return reply({file:attachmentWrongMetadata?{...file,name:'Different notes.txt'}:file,
        data:(attachmentWrongByteCount?data.subarray(1):data).toString('base64')});
    }
    case 'send':case 'queue':
      sendRequests.push({action:p.action,chat:p.chat,message:p.message});
      if(rejectedChat===p.chat)return json({status:'error',error:'This chat needs repair. Open it on your Mac.'});
      if(!receipts.has(p.message)){spokenSends.push({message:p.message,speakReply:p.speakReply===true,session:p.session});if(playbackOnly&&p.speakReply===true&&p.session===session)speechReady=true;}

      sendAttempts++;
      if((p.files||[]).some(id=>!uploads.has(p.chat+'/'+id)))return json({status:'error',error:'Attachment not found.'});
      if(!receipts.has(p.message)){
        receipts.set(p.message,p.chat);
        const files=(p.files||[]).map(id=>uploads.get(p.chat+'/'+id).file);
        if(holdQueue||chat.activeTurn||approval||queuePaused){chat.queue??=[];chat.queue.push({id:p.message,text:p.text,files});revision++;}
        else deliver(chat,p.text,p.message,files);
      }
      if(lostQueued){lostQueued=false;offline=true;res.destroy();return;}
      if(delayedSend)await new Promise(resolve=>setTimeout(resolve,300));
      if(lost){lost=false;res.destroy();return;}
      if(leaveAfterSend&&req.socket.localPort===8443){leaveAfterSend=false;localDown=true;for(const socket of localSockets)socket.destroy();return;}
      if(malformedAck){malformedAck=false;return reply({accepted:'wrong-message'});}
      return reply({accepted:p.message});
    case 'cancel_queued':
      cancelRequests.push({chat:p.chat,message:p.message});
      chat.queue=(chat.queue||[]).filter(item=>item.id.toLowerCase()!==p.message.toLowerCase());revision++;
      return reply({chat:chat.id,cancelled:!delivered.has(p.message)});
    case 'resume_queue':
      resumeRequests.push({chat:p.chat});queuePaused=false;holdQueue=false;
      for(const item of chat.queue||[])deliver(chat,item.text,item.id,item.files);chat.queue=[];revision++;
      return reply({chat:chat.id});
    case 'new':
      selected=p.message||crypto.randomUUID();
      if(!chats.has(selected)){chats.set(selected,{id:selected,title:'New conversation',messages:[]});revision++;}
      return reply({chat:selected});
    case 'open':selected=p.chat;revision++;return reply({chat:selected});
    case 'start':
      startRequests.push(p.session);startOptions.push({session:p.session,keepRecording:p.keepRecording===true});
      if(pendingStart)return reply({pending:true});
      if(session===p.session)return reply({chat:chat.id,playbackOnly,duplex:p.duplex===true&&!noDuplex,inputAcknowledged:!noInputAcknowledgements,inputBytes:omitInputBytes?undefined:maxInputBytes});
      playbackOnly=p.playbackOnly===true;speechReady=false;session=p.session;keepRecording=p.keepRecording===true;muted=false;paused=false;played=0;outputSent=0;maxPlaybackLead=0;playbackRequests.length=0;inputSequence=0;inputAccepted=0;inputOffset=0;inputBytes=0;inputRetries=0;inputMismatches=0;maxInputPacket=0;inputPackets.clear();if(lostStart){lostStart=false;res.destroy();return;}return reply({chat:chat.id,playbackOnly,duplex:p.duplex===true&&!noDuplex,inputAcknowledged:!noInputAcknowledgements,inputBytes:omitInputBytes?undefined:maxInputBytes});
    case 'stop':
      if(session===p.session)session=null;return reply({});
    case 'mute':
      if(!rejectMute)muted=!legacyMuteAck&&typeof p.muted==='boolean'?p.muted:!muted;
      if(delayedMute)await new Promise(resolve=>setTimeout(resolve,600));
      return reply(legacyMuteAck?{}:{muted});
    case 'pause':paused=!paused;return reply({});
    case 'cancel':
      if(cancelFailures>0){cancelFailures--;return json({},503);}
      if(staleCancel)return reply({chat:chat.id,stale:true});
      if(chat.activeTurn===p.message){chat.activeTurn=null;chat.turn=null;approval=null;queuePaused=true;revision++;if(loseCancelReply){loseCancelReply=false;res.destroy();return;}return reply({chat:chat.id});}
      if(!replyControls||p.message!=='fixture-turn')return reply({chat:chat.id,stale:true});
      replyControls=false;paused=false;queuePaused=true;revision++;return reply({chat:chat.id});
    case 'finish':
      if(session!==p.session)return reply({stale:true});
      finishes++;recordingWhileThinking=false;revision++;return reply({chat:chat.id});
    case 'exchange':
      if(session!==p.session)return reply({ended:true});
      if(playbackOnly&&p.pcm)return json({status:'error',error:'Playback-only session cannot capture.'});
      if(playbackOnly&&!speechReady)return reply({generation:1,paused:false,input:0});
      playbackRequests.push({request:++exchangeRequests,input:p.input||0,generation:p.generation,played:p.played,received:p.received,window:p.playbackMilliseconds??500});
      if(playbackRequests.length>32)playbackRequests.shift();
      if(p.pcm){
        if(slowInput)await new Promise(resolve=>setTimeout(resolve,350));
        const pcm=Buffer.from(p.pcm,'base64');
        maxInputPacket=Math.max(maxInputPacket,pcm.length);
        if(pcm.length>(omitInputBytes?16384:maxInputBytes))return json({status:'error',error:'Microphone packet exceeds negotiated limit.'});
        if(!Number.isSafeInteger(p.input)||p.input<1)return json({status:'error',error:'Invalid microphone sequence.'});
        const previous=inputPackets.get(p.input);
        if(previous){inputRetries++;if(!previous.equals(pcm)){inputMismatches++;return json({status:'error',error:'Microphone retry changed bytes.'});}}
        else inputPackets.set(p.input,pcm);
        if(p.input>inputSequence){inputSequence=p.input;inputOffset=0;}
        if(p.input===inputSequence&&inputAccepted<inputSequence){
          if(muted){inputAccepted=inputSequence;}
          else{
            const count=blockedInput?0:partialInput&&inputOffset===0?Math.min(64,pcm.length):pcm.length-inputOffset;
            inputBytes+=count;inputOffset+=count;
            if(inputOffset===pcm.length)inputAccepted=inputSequence;
          }
        }
        if(lostInput&&inputAccepted===p.input){lostInput=false;res.destroy();return;}
        if(leaveAfterInput&&inputAccepted===p.input&&req.socket.localPort===8443){leaveAfterInput=false;localDown=true;for(const socket of localSockets)socket.destroy();return;}
      }
      if(silentPlayback)return reply({generation:2,paused:false,volume:1,input:inputAccepted});
      if(p.generation===1)played=Math.max(played,Math.min(outputSent,p.played??0));
      if(paused)return reply({generation:1,paused,volume:0.1,input:inputAccepted});
      // Match phoneOutput: legacy starts at 500 ms; reserves above 1500 ms start at 1500 ms.
      const window=Math.min(3000,Math.max(500,p.playbackMilliseconds??500));
      const offset=p.generation===1?Math.min(outputSent,Math.max(played,p.received??0)):0;
      const packet=offset===0?(window>1500?1500:500):window;
      const count=Math.max(0,Math.min(24*packet,played+24*window-offset)), pcm=Buffer.alloc(count*2);
      outputSent=Math.max(outputSent,offset+count);maxPlaybackLead=Math.max(maxPlaybackLead,offset+count-played);
      for(let i=0;i<count;i++)pcm.writeInt16LE(Math.round(Math.sin((offset+i)*2*Math.PI*220/24000)*100),i*2);
      const value={generation:1,paused,volume:0.1,offset,rate:24000,pcm:pcm.toString('base64'),input:inputAccepted};
      if(holdRemoteInput&&req.socket.localPort===4787&&p.pcm&&p.input===inputAccepted){
        holdRemoteInput=false;remoteInputReplies.push(()=>{if(!res.destroyed)reply(value);});return;
      }
      return reply(value);
    default:return reply({});
  }
}
const servers=[https.createServer({key:readFileSync(resolve(build,'server.key')),cert:readFileSync(resolve(build,'server.pem'))},handler).listen(8443,'127.0.0.1'),http.createServer(handler).listen(4787,'127.0.0.1')];
servers[0].on('connection',socket=>{localSockets.add(socket);socket.on('close',()=>localSockets.delete(socket));});
process.on('SIGTERM',()=>{peer.kill();bridge?.kill();for(const socket of bridgeSockets)socket.destroy();bridgeProxy.close();servers.forEach(server=>server.close());process.exit(0);});
