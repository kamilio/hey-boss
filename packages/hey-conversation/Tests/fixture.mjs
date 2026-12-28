import https from 'node:https';
import http from 'node:http';
import {readFileSync} from 'node:fs';
import {spawn} from 'node:child_process';
import {createInterface} from 'node:readline';
import {resolve} from 'node:path';

const root=resolve(import.meta.dirname,'..'), build=resolve(root,'.build/fixture');
const code='0123456789abcdef0123456789abcdef';
const origin='https://localhost:4786';
let offline=false, remote=false, lost=false, delayedMute=false, revision=1, selected='11111111-1111-4111-8111-111111111111', session=null, muted=false, paused=false, played=0;
const chats=new Map([[selected,{id:selected,title:'Plan for today',messages:[]}]]), receipts=new Map();
let peerConfig, bridge;
const peer=spawn(resolve(build,'peer'),['--control','--agent-backend','http://127.0.0.1:4787'],{stdio:['ignore','pipe','inherit']});
createInterface({input:peer.stdout}).once('line',line=>{
  peerConfig=JSON.parse(line);
  bridge=spawn(resolve(root,'../hey-tunnel/target/release/hey-tunnel'),['--listen','127.0.0.1:4788','--router-endpoint',peerConfig.router_endpoint,'--origin',origin,'--tls-cert',resolve(build,'server.pem'),'--tls-key',resolve(build,'server.key')],{stdio:['ignore','ignore','inherit']});
  console.log('Fixture ready: native HTTPS + real WireGuard over WSS.');
});
async function handler(req,res) {
  let bytes=''; for await(const part of req)bytes+=part;
  const json=(value,status=200)=>{res.writeHead(status,{'Content-Type':'application/json'});res.end(JSON.stringify(value));};
  if(req.url==='/control') {
    const input=bytes?JSON.parse(bytes):{};
    if(input.reset){offline=false;remote=false;lost=false;delayedMute=false;session=null;muted=false;paused=false;receipts.clear();for(const chat of chats.values())chat.messages=[];revision++;}
    if('offline'in input)offline=input.offline;if('remote'in input)remote=input.remote;if('lost'in input)lost=input.lost;
    if('delayedMute'in input)delayedMute=input.delayedMute;
    return json({offline,remote,receipts:receipts.size,session,played});
  }
  if(req.url==='/health')return json({local:!remote,enrollment:true},offline?503:200);
  if(req.url==='/pair')return json({},bytes===code?200:403);
  if(req.headers.origin!==origin || (!req.headers.cookie?.includes(code)&&req.headers.authorization!=='Bearer fixture-token'))return json({},403);
  if(req.url==='/enroll') {
    if(!peerConfig)return json({},503);
    const {public_key}=JSON.parse(bytes);
    const enrolled=await fetch(peerConfig.control_url,{method:'POST',body:JSON.stringify({public_key,address:'10.254.254.2'})});
    if(!enrolled.ok)return json({},503);
    return json({bridge_url:'wss://localhost:4788/tunnel',router_public_key:peerConfig.router_public_key,tunnel_address:'10.254.254.2',backend_url:'https://backend.internal:8443/',backend_address:'10.254.254.1',ca_certificate:peerConfig.ca_certificate,token:'fixture-token'});
  }
  if(req.url!=='/api')return json({},404);
  if(offline)return json({},503);
  const p=JSON.parse(bytes), chat=chats.get(p.chat)||chats.get(selected);
  const reply=value=>json({status:'ok',...value});
  switch(p.action) {
    case 'list':return reply({chats:[...chats.values()].map(({id,title})=>({id,title})),next:null});
    case 'state': return reply({chat:chat.id,revision,mine:session===p.session,voice:{phase:session?'listening':'idle',message:session?'Listening':'Voice off'},...(p.revision===revision?{}:{messages:chat.messages,heading:chat.title,hint:'Start voice or type a message.',placeholder:'Message Hey Boss…'}),muted,paused,canPause:!!session,canSend:true,canSelectModel:!session,model:'default',models:[{id:'default',name:'Hey Boss'}],start:0,queue:[]});
    case 'send':
      if(!receipts.has(p.message)){receipts.set(p.message,p.chat);chat.messages.push({speaker:'You',text:p.text},{speaker:'Hey Boss',text:'Start with the proposal while you have a clear hour.\n\n- Finish the proposal\n- Review the conversation flow\n- Leave the evening open'});revision++;}
      if(lost){lost=false;res.destroy();return;}
      return reply({accepted:p.message});
    case 'new': selected=crypto.randomUUID();chats.set(selected,{id:selected,title:'New conversation',messages:[]});revision++;return reply({chat:selected});
    case 'open':selected=p.chat;revision++;return reply({chat:selected});
    case 'start':session=p.session;played=0;return reply({chat:chat.id,duplex:false});
    case 'stop':
      if(session!==p.session)return json({status:'error',error:'Voice session ended.'});
      session=null;return reply({});
    case 'mute':if(delayedMute)await new Promise(resolve=>setTimeout(resolve,600));muted=!muted;return reply({});
    case 'pause':paused=!paused;return reply({});
    case 'exchange':
      if(session!==p.session)return json({status:'error',error:'Voice session ended.'});
      played=p.played;
      // A quiet deterministic tone exercises the actual native speaker path.
      const offset=p.generation===1?p.received:0, count=Math.max(0,Math.min(1560,played+12000-offset)), pcm=Buffer.alloc(count*2);
      for(let i=0;i<count;i++)pcm.writeInt16LE(Math.round(Math.sin((offset+i)*2*Math.PI*220/24000)*100),i*2);
      return reply({generation:1,paused,volume:0.1,offset,rate:24000,pcm:pcm.toString('base64')});
    default:return reply({});
  }
}
const servers=[https.createServer({key:readFileSync(resolve(build,'server.key')),cert:readFileSync(resolve(build,'server.pem'))},handler).listen(4786,'127.0.0.1'),http.createServer(handler).listen(4787,'127.0.0.1')];
process.on('SIGTERM',()=>{peer.kill();bridge?.kill();servers.forEach(server=>server.close());process.exit(0);});
