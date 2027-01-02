'use strict';
const $ = id => document.getElementById(id);
const tunnelOnly=document.querySelector('meta[name="conversation-tunnel"]')?.content==='only';
let network, networkLoading, networkAttempt=0;
async function transport() {
  // Browsers cache failed module loads; a fragment retries the same cached asset.
  return network ??= await (networkLoading ??= import('/transport.js'+(networkAttempt?'#'+networkAttempt:'')).catch(error=>{
    networkLoading=null;networkAttempt++;throw error;
  }));
}
let chat, voice, starting, snapshot, after, refreshCount = 0, rendered, before;
let connected = null, sending = false, sendAgain=false;
let stopping = null;
let cancelling, deciding;
const pendingReplies=new Map();
let listing = false;
let choosingModel = false;
const chatCache=new Map();
let chatSelection=0,pendingSelection=0,cachedView=false,openingChat=Promise.resolve();
let failedRequests=0, releaseCheck, releaseChecked=0, pendingRelease, waitingRelease=false, releasePreparing=false, releasePreparationTimer, route=tunnelOnly?'Private tunnel':'Wi-Fi';
function modelSettings() {
  const models = snapshot?.models || [], picker = $('model');
  if(picker.dataset.models !== JSON.stringify(models)) {
    picker.replaceChildren(...models.map(model=>new Option(model.name,model.id)));
    picker.dataset.models=JSON.stringify(models);
  }
  if(!choosingModel)picker.value=snapshot?.model || '';
  picker.disabled=!connected || choosingModel || !models.length || !snapshot?.canSelectModel;
  $('settings').disabled=!snapshot;
  text($('modelHint'),!models.length ? 'Folder conversations use your configured Codex model.' : !snapshot.canSelectModel ? 'Finish the current turn to change models.' : 'Saved for this conversation.');
}
const wide = matchMedia('(min-width: 800px) and (min-height: 500px)');
function phoneOrientation() {
  if(screen.orientation?.type)return screen.orientation.type.split('-')[0];
  if(typeof window.orientation==='number')return Math.abs(window.orientation)===90 ? 'landscape' : 'portrait';
  return innerWidth>innerHeight ? 'landscape' : 'portrait';
}
let lastOrientation=phoneOrientation();
function orientationChanged() {
  const orientation=phoneOrientation();
  if(orientation===lastOrientation)return;
  lastOrientation=orientation;
  if(connected)void api('state',{controlsOnly:true}).catch(e=>notice(e,true));
}
screen.orientation?.addEventListener('change',orientationChanged);
addEventListener('orientationchange',orientationChanged);
addEventListener('resize',orientationChanged);
const draftKey = id => 'conversation-draft:' + (id || 'new');
const queuePrefix = 'conversation-send:';
const filesKey = id => 'conversation-files:' + id;
const draftFiles = id => JSON.parse(localStorage.getItem(filesKey(id)) || '[]');
let filesDatabase, addingFiles=false;
async function fileStore(method, ...args) {
  filesDatabase ??= new Promise((resolve,reject)=>{
    const request=indexedDB.open('conversation-files',1);
    request.onupgradeneeded=()=>request.result.createObjectStore('files',{keyPath:'id'});
    request.onsuccess=()=>resolve(request.result); request.onerror=()=>reject(request.error);
  }).catch(e=>{filesDatabase=null;throw e;});
  const db=await filesDatabase;
  return new Promise((resolve,reject)=>{
    const transaction=db.transaction('files',method==='get'?'readonly':'readwrite');
    const request=transaction.objectStore('files')[method](...args);
    transaction.oncomplete=()=>resolve(request.result);
    transaction.onabort=transaction.onerror=()=>reject(transaction.error || request.error);
  });
}
function fileURL(bytes, type) {
  return new Promise((resolve,reject)=>{const reader=new FileReader();reader.onload=()=>resolve(reader.result);reader.onerror=()=>reject(reader.error);reader.readAsDataURL(new Blob([bytes],{type}));});
}
async function showFile(file, source) {
  if(/\.(falstad|circuit)$/i.test(file.name)) {
    if(!window.HeyBossCircuits)await import('/circuits.js');
    const text=new TextDecoder('utf-8',{fatal:true}).decode(Uint8Array.from(atob(source.split(',')[1]),c=>c.charCodeAt(0)));
    const dialog=document.createElement('dialog'),close=document.createElement('button'),host=document.createElement('div');
    dialog.style.width='min(900px, 92vw)';dialog.setAttribute('aria-label',file.name);
    close.className='button';close.textContent='Close circuit';close.onclick=()=>dialog.close();
    dialog.append(close,host);document.body.append(dialog);dialog.showModal();
    dialog.onclose=()=>dialog.remove();window.HeyBossCircuits.mount(host,text);
  } else if(file.type.startsWith('image/')) {
    const img=new Image();img.alt=file.name;img.src=source;await img.decode();openVisual(img);
  } else {
    const link=document.createElement('a');link.href=source;link.download=file.name;document.body.append(link);link.click();link.remove();
  }
}
function renderAttachments() {
  const list=$('attachments'), target=chat, files=draftFiles(target);
  list.replaceChildren();list.hidden=!files.length;
  for(const file of files) {
    const chip=document.createElement('div'), open=document.createElement('button'), label=document.createElement('span'), remove=document.createElement('button');
    chip.className='file-chip';open.className='file-open';open.type=remove.type='button';label.textContent=file.name;
    open.ariaLabel='Open attachment: '+file.name;open.append(label);
    remove.className='icon-button';remove.ariaLabel='Remove '+file.name;remove.innerHTML='<svg><use href="#i-close"/></svg>';
    remove.onclick=async()=>{try{
      localStorage.setItem(filesKey(target),JSON.stringify(draftFiles(target).filter(f=>f.id!==file.id)));
      if(chat===target)renderAttachments();await fileStore('delete',file.id);
    }catch(e){notice(e);}};
    open.onclick=async()=>{try{const stored=await fileStore('get',file.id);if(!stored)throw Error('This file is unavailable. Attach it again.');await showFile(file,await fileURL(stored.data,file.type));}catch(e){notice(e);}};
    chip.append(open,remove);list.append(chip);
    if(file.type.startsWith('image/'))void fileStore('get',file.id).then(async stored=>{
      if(!stored || !chip.isConnected)return;
      const img=new Image();img.alt='';img.src=await fileURL(stored.data,file.type);if(chip.isConnected)open.prepend(img);
    }).catch(notice);
  }
}
async function addFiles(files) {
  if(addingFiles){notice(Error('Wait for attachments to finish importing, then try again.'));return;}
  if(!chat)return;
  const target=chat;addingFiles=true;connection();
  try {
    await navigator.locks.request('conversation-files:'+target,async()=>{
    if(draftFiles(target).length+files.length>5)throw Error('Attach up to five files per message.');
    for(const data of files) {
      if(!data.size || data.size>5*1024*1024)throw Error(data.name+' must be between 1 byte and 5 MB.');
      const file={id:crypto.randomUUID(),name:data.name,type:data.type || 'application/octet-stream',size:data.size};
      await fileStore('put',{...file,chat:target,data:await data.arrayBuffer()});
      try {
        const saved=draftFiles(target);
        if(saved.length>=5)throw Error('Attach up to five files per message.');
        localStorage.setItem(filesKey(target),JSON.stringify([...saved,file]));
      }
      catch(e){await fileStore('delete',file.id);throw e;}
    }
    });
  }catch(e){notice(e);}finally{addingFiles=false;resumeRelease();if(chat===target)renderAttachments();connection();}
}
function queuedItem(id) {
  const item=JSON.parse(localStorage.getItem(queuePrefix+id)), cancel=JSON.parse(localStorage.getItem(queuePrefix+id+':cancel'));
  if(cancel){cancel.chat ||= item?.chat;cancel.attempted ||= item?.attempted || !item;}
  return cancel || item;
}
function queued() {
  const ids=Object.keys(localStorage).filter(key=>key.startsWith(queuePrefix)).map(key=>key.slice(queuePrefix.length).split(':')[0]);
  return [...new Set(ids)].map(queuedItem).filter(Boolean).sort((a,b)=>a.created-b.created || a.id.localeCompare(b.id));
}
function audioHealth(v) {
  $('audioHealth').hidden=false;
  text($('audioSession'),v.closed?'Last voice session':'Voice connection');
  text($('audioLatency'),`Round trip · ${v.rtt ?? '—'} ms · peak ${v.peak ?? '—'} ms`);
  text($('audioCapture'),`Microphone stalls · ${v.stalls}`);
  text($('audioPlayback'),`Playback gaps · ${v.gaps}`+(v.gaps?' · longest '+v.longestGap+' ms':''));
}
let consumedSuggestion=null;
function suggestedMessage() {
  const offered=snapshot?.suggestion;
  return connected && !starting && !voice && snapshot?.chat===chat && snapshot.canSend && !snapshot.approval &&
    snapshot.voice.phase==='idle' && !snapshot.paused && !snapshot.voice.processing &&
    !$('draft').value && !draftFiles(chat).length && !addingFiles && !pendingSelection && !cachedView && !snapshot.canCancel && !pendingReplies.has(chat) && !queued().some(item=>item.chat===chat) &&
    !snapshot.queue?.length && offered?.text && offered.id!==consumedSuggestion ? offered : null;
}
function responseStatus() {
  const current=snapshot?.chat===chat && !pendingSelection && !cachedView;
  const messages=current ? snapshot.messages || chatCache.get(chat)?.state.messages || [] : [];
  const local=queued().filter(item=>item.chat===(chat || null) && !item.cancelled && !messages.some(message=>message.phoneID?.toLowerCase()===item.id) && !(current && snapshot.queue?.some(message=>message.id.toLowerCase()===item.id)));
  const pending=pendingReplies.get(chat);
  let label='';
  if(!connected)label=local.length || pending ? 'Saved offline' : current && snapshot.canCancel ? 'Reconnecting' : '';
  else if(!current)label=chat ? 'Refreshing conversation' : '';
  else if(cancelling?.chat===chat && cancelling.turn===snapshot.turn)label='Stopping';
  else if(snapshot.approval)label=deciding?.chat===chat ? 'Submitting decision' : 'Approval needed';
  else if(snapshot.paused)label='Paused';
  else if(snapshot.voice.phase==='decoding')label='Transcribing';
  else if(snapshot.voice.phase==='speaking')label='Speaking';
  else if(snapshot.canCancel)label=snapshot.tools?.some(tool=>tool.state==='Running') ? 'Working' : ['Hey Boss','Codex'].includes($('messages').querySelector('article:last-of-type')?.speaker) ? 'Responding' : 'Thinking';
  else if(snapshot.queue?.length)label='Queued';
  else if(local[0]?.error)label='Message not sent';
  else if(pending || local.some(item=>!item.error))label=pending?.uploading ? 'Uploading' : 'Sending';
  text($('responseStatus').firstElementChild,label);$('responseStatus').hidden=!label;
  const outbox=$('outbox'), next=local.length && !snapshot?.canCancel ? outbox.nextSibling : outbox;
  if(next!==$('responseStatus') && $('responseStatus').nextSibling!==next)outbox.parentNode.insertBefore($('responseStatus'),next);
  $('responseStatus').toggleAttribute('data-busy',['Sending','Uploading','Thinking','Working','Stopping','Submitting decision'].includes(label));
  if(label)$('empty').hidden=true;
  const presentation=$('presentationStatus');
  text(presentation.firstElementChild,label || (!$('liveReply').textContent && snapshot?.voice.phase==='idle' ? 'Start a conversation' : ''));
  presentation.hidden=!presentation.firstElementChild.textContent;
  const host=$('presentation').hidden ? $('responseStatus') : presentation;
  if($('responseStop').parentNode!==host)host.append($('responseStop'));
}
function connection() {
  modelSettings();
  text($('connectionRoute'),connected ? route : 'Reconnecting');
  const buffered=voice && (voice.blocks.length || voice.input.length>12);
  if(voice && !voice.playbackOnly) {
    const stalled=!voice.muted && !voice.full && !voice.switching && performance.now()-voice.lastCapture>2000;
    if(stalled && !voice.stalled)voice.stalls++;
    voice.stalled=stalled;
    if($('settingsSheet').open)audioHealth(voice);
  }
  const capture=voice?.playbackOnly ? 'Spoken replies paused' : voice?.full ? 'Storage full · recording paused' : voice?.interrupted || voice?.track?.getAudioTracks()[0]?.muted || (voice && performance.now()-voice.lastCapture>2000) ? 'Audio paused' :
    voice?.muted ? 'Muted' : 'Recording';
  $('connectionStatus').hidden=connected!==false && !voice?.disconnected && !voice?.full;
  text($('connection'), voice?.full ? capture : voice?.disconnected ? capture+' · reconnecting…' : connected===false ? 'Offline · messages saved on this device' : '');
  if(voice?.disconnected) {
    text($('status'),voice.interrupted ? 'Paused' : 'Disconnected'); text($('voice-label'),voice.interrupted?'Resume':capture);
    $('talk').ariaLabel=voice.interrupted ? 'Resume voice' : 'Reconnecting'; $('talk').dataset.phase='disconnected';
    $('end').hidden=false;
  }
  for(const id of ['mute','pause','interrupt']) $(id).disabled=!!voice?.disconnected;
  $('mute').disabled ||= !!voice?.pendingMute;
  $('talk').disabled = releasePreparing || !!starting || (voice ? !voice.interrupted && (voice.disconnected || snapshot?.voice.phase!=='recording') : !connected || (!!snapshot && snapshot.voice.phase!=='idle'));
  updateSpeakReplies();
  if(voice?.playbackOnly)$('talk').disabled=!!starting || !connected || snapshot?.voice.phase!=='idle';
  if(starting) { $('talk').dataset.phase='starting'; $('talk').ariaLabel=starting.playbackOnly?'Starting spoken replies':'Starting voice'; }
  if(!connected && !voice) text($('status'),connected===null ? 'Connecting…' : 'Offline');
  $('fresh').disabled = !connected; $('history').disabled = !connected && !chatCache.size;
  $('newChat').disabled = !connected;
  for(const row of $('list').children) row.disabled=!connected && (!chatCache.has(row.dataset.chat) || !!voice || !!starting);
  const offered=suggestedMessage();
  $('draft').placeholder=offered?.text || '';
  const current=snapshot?.chat===chat && !pendingSelection && !cachedView;
  const payload=!!$('draft').value.trim() || !!draftFiles(chat).length || !!offered;
  const active=current && !!snapshot.canCancel;
  const stopReply=active && !payload && !addingFiles;
  $('responseStop').hidden=!active || (!payload && !addingFiles);
  $('responseStop').disabled=!connected || !!cancelling || !current;
  $('send').disabled=addingFiles || !!pendingSelection || !!(snapshot && snapshot.chat!==chat) || (stopReply ? !connected || cancelling?.chat===chat : !payload);
  $('send').dataset.action=stopReply?'stop':'send';
  const sendLabel=stopReply ? 'Stop reply' : active && (payload || addingFiles) ? 'Queue message after this reply' : offered ? 'Send suggested message' : 'Send message';
  $('send').ariaLabel=sendLabel;$('send').title=sendLabel;
  $('send').setAttribute('aria-description',!connected && payload ? 'Save message for reconnection' : sendLabel);
  $('send').querySelector('use').setAttribute('href',stopReply?'#i-stop':'#i-send');
  $('attach').disabled=!chat || addingFiles;
  for(const id of ['allow','decline'])$(id).disabled=!connected || !current || !!deciding;
  $('resumeQueue').disabled=!connected || !current;
  for(const id of ['mute','pause','interrupt'])$(id).disabled ||= !current;
  if(!current){$('talk').disabled=true;$('speakReplies').disabled=true;$('model').disabled=true;}
  responseStatus();
  const phase=$('talk').dataset.phase || 'idle', v=snapshot?.voice;
  const streaming=phase==='thinking' && snapshot?.canCancel && ['Hey Boss','Codex'].includes($('messages').querySelector('article:last-of-type')?.speaker);
  const muted=!!v?.listeningPaused || $('talk').hasAttribute('data-muted');
  const paused=!!v?.playbackPaused || $('talk').hasAttribute('data-paused');
  const duet=!!voice && !voice.playbackOnly;
  const capturing=duet && !voice.muted && !voice.interrupted && !voice.full && voice.ctx.state==='running' && voice.track.getAudioTracks().some(track=>track.readyState==='live' && !track.muted);
  const processing=!!starting || connected && !voice?.disconnected && !v?.approval && !paused && (v?.processing ?? ['starting','decoding','thinking'].includes(phase));
  const icon=v?.approval ? 'approval' : muted ? 'muted' : paused ? 'pause' :
    ['Listening paused','Microphone muted'].includes(v?.message) || phase==='idle' ? 'muted' :
    v?.message==='Paused' ? 'pause' : phase==='speaking' ? 'speaker' : ['listening','recording'].includes(phase) ? 'mic' : 'thinking';
  $('voiceState').querySelector('use').setAttribute('href','#i-'+(duet ? capturing ? 'mic' : 'muted' : icon));
  $('replyState').querySelector('use').setAttribute('href','#i-'+(v?.approval ? 'approval' : paused ? 'pause' : phase==='speaking' ? 'speaker' : 'thinking'));
  $('talk').dataset.icon=icon;
  $('talk').toggleAttribute('data-duet',duet);
  $('talk').toggleAttribute('data-capturing',capturing);
  $('talk').toggleAttribute('data-reply',!!processing || !!v?.approval || paused || phase==='speaking');
  $('talk').toggleAttribute('data-busy',!!processing);
  if(connected && !voice?.disconnected && !snapshot?.voice.approval) {
    const label=$('talk').hasAttribute('data-paused') ? 'Paused' : $('talk').hasAttribute('data-muted') ? 'Muted' : streaming ? 'Streaming reply' :
      starting ? 'Starting voice' : phase==='idle' ? snapshot.voice.detail || 'Ready' : snapshot?.voice.message || ({starting:'Starting voice',listening:'Listening',recording:'Recording',decoding:'Transcribing',thinking:'Thinking',speaking:'Speaking',paused:'Paused'})[phase];
    if(label)text($('status'),label);
    if(duet && (processing || phase==='speaking')) {
      const replyLabel=paused ? 'Paused' : phase==='speaking' ? 'Speaking' : phase==='decoding' ? 'Transcribing' : starting ? 'Starting voice' : streaming ? 'Streaming reply' : 'Thinking';
      text($('status'),(capturing ? phase==='recording' ? 'Recording' : 'Listening' : 'Microphone inactive')+' · '+replyLabel);
    }
  }
  const symbol=voice?.disconnected || connected===false ? 'offline' : 'thinking';
  $('statusBadge').querySelector('use').setAttribute('href','#i-'+symbol);
  $('statusBadge').toggleAttribute('data-alert',connected===false || !!voice?.disconnected);
  $('statusBadge').toggleAttribute('data-idle',!!connected);
  $('statusBadge').title=$('status').textContent; $('talk').title=$('status').textContent+' · '+$('talk').ariaLabel;
  text($('pocketStatus'),voice?.disconnected ? $('connection').textContent : voice && !voice.wake ? 'Screen wake lock unavailable · check Low Power Mode' : snapshot?.voice.message || 'Voice stays on');
  if(voice && !voice.disconnected && buffered && !voice.muted)text($('voice-label'),voice.full ? 'Paused' : 'Catching up…');
}
function outbox() {
  const list=$('outbox'), old=new Map(Array.from(list.children,el=>[el.key,el]));
  const local=queued(), remote=(snapshot?.chat===chat ? snapshot.queue || [] : []).map(item=>({...item,id:item.id.toLowerCase(),chat:snapshot.chat,remote:true}));
  const messages=snapshot?.messages || chatCache.get(snapshot?.chat)?.state.messages || [];
  const items=[...remote.map(item=>({...item,...local.find(saved=>saved.id===item.id)})),...local.filter(item=>!remote.some(saved=>saved.id===item.id) && (item.cancelled || item.chat!==snapshot?.chat || !messages.some(message=>message.phoneID?.toLowerCase()===item.id)))];
  for(const [index,item] of items.entries()) {
    let row=old.get(item.id); old.delete(item.id);
    if(!row) {
      row=document.createElement('article'); row.key=item.id; row.className='user queued';
      row.append(document.createElement('div'),document.createElement('small'),document.createElement('button'),document.createElement('button'));
      row.children[2].className='button';
      row.lastChild.className='button'; list.append(row);
    }
    if(list.children[index]!==row)list.insertBefore(row,list.children[index] || null);
    text(row.firstChild,[item.text,...(item.files || []).map(f=>f.name)].filter(Boolean).join('\n'));
    text(row.children[1],item.error || (item.cancelled ? (connected ? 'Cancelling' : 'Cancellation saved · waiting for connection') : !item.chat ? (connected && chat ? 'Queued · choose Send here to send in this chat' : 'Queued · waiting for connection') : item.remote ? (snapshot.queuePaused ? 'Queued · paused' : 'Queued · waiting for this turn to finish') : (item.chat!==chat ? 'Queued in another chat' : connected ? (snapshot?.canSend ? 'Queued · ready to send' : 'Queued · waiting for this turn to finish') : 'Queued · waiting for connection')));
    const action=row.children[2];
    action.hidden=(item.cancelled && !item.chat) || (item.remote && !item.error) || (!item.error && !!item.chat && item.chat===chat);
    action.disabled=!item.chat && (!connected || !chat);
    text(action,!item.chat ? 'Send here' : item.chat!==chat ? 'Open chat' : 'Retry');
    action.onclick=async()=>{try{
      if(!item.chat) {
        if(!connected || !chat)return;
        const target=chat;
        await navigator.locks.request('conversation-send',()=>{
          const saved=JSON.parse(localStorage.getItem(queuePrefix+item.id));
          if(!saved || saved.chat)return;
          saved.chat=target;
          try {localStorage.setItem(queuePrefix+item.id,JSON.stringify(saved));}
          catch {throw Error('Could not save on this device. Your queued message has not been sent.');}
        });
        outbox(); await flushQueue();
      }
      else if(item.chat!==chat) { await switchConversation('open',{chat:item.chat}); }
      else { text($('notice'),''); delete item.error; localStorage.setItem(queuePrefix+item.id+(item.cancelled?':cancel':''),JSON.stringify(item)); outbox(); await flushQueue(); }
    }catch(e){notice(e);}};
    const cancel=row.lastChild; text(cancel,'Cancel'); cancel.disabled=!!item.cancelled;
    cancel.setAttribute('aria-label','Cancel queued message');
    cancel.onclick=async()=>{cancel.disabled=true;try{
      const saved=queuedItem(item.id) || {...item,attempted:!!item.chat};
      saved.cancelled=true;delete saved.error;
      // A sender in another tab must not overwrite cancellation with its receipt state.
      localStorage.setItem(queuePrefix+item.id+':cancel',JSON.stringify(saved));
      if(pendingReplies.get(item.chat)?.id===item.id)pendingReplies.delete(item.chat);
      outbox();connection();
      await navigator.locks.request('conversation-send',async()=>{
        const current=queuedItem(item.id);
        if(current)await cancelQueued(current);
      });
      outbox();connection();if(connected)await refresh();
    }catch(e){notice(e);}finally{void flushQueue();}};
  }
  for(const row of old.values())row.remove();
}
async function cancelQueued(item) {
  if(item.attempted || item.remote) {
    if(!item.chat)throw Error('Cannot confirm cancellation without the original chat.');
    if(!connected)return;
    const result=await api('cancel_queued',{chat:item.chat,message:item.id});
    if(result.stale || result.chat!==item.chat || typeof result.cancelled!=='boolean')throw Error('Cancellation was not confirmed. Retry this saved cancellation.');
    if(result.cancelled===false)notice(Error('This message already started. Open its chat and stop the reply.'));
  }
  localStorage.removeItem(queuePrefix+item.id);
  localStorage.removeItem(queuePrefix+item.id+':cancel');
  if(pendingReplies.get(item.chat)?.id===item.id)pendingReplies.delete(item.chat);
  for(const file of item.files || [])await fileStore('delete',file.id).catch(notice);
}
async function flushQueue() {
  if(!connected || !snapshot?.queuedSend || $('pair').open || !queued().length)return;
  if(sending){sendAgain=true;return;}
  sending=true;
  try {
    await navigator.locks.request('conversation-send',async()=>{
      const waiting=new Set();
      let sent=false;
      for(const saved of queued()) {
      const item=queuedItem(saved.id);
      if(!item)continue;
      if(item.cancelled){
        if(item.error){waiting.add(item.chat);continue;}
        try {await cancelQueued(item);}
        catch(e){
          const current=queuedItem(item.id);
          if(connected && current){current.error=e.message;localStorage.setItem(queuePrefix+item.id+':cancel',JSON.stringify(current));}
          waiting.add(item.chat);notice(e,!connected);
        }
        outbox();connection();if(!connected)break;continue;
      }
      if(!item.chat)continue;
      if(waiting.has(item.chat))continue;
      waiting.add(item.chat);
      if(item.error) continue;
      try {
        if(item.chat===chat && !pendingReplies.has(chat))pendingReplies.set(chat,{id:item.id});
        const state=await api('state',{chat:item.chat,controlsOnly:true});
        if(state.chat!==item.chat || !state.canSend || !state.queuedSend) continue;
        if(queuedItem(item.id)?.cancelled){await cancelQueued(queuedItem(item.id));waiting.delete(item.chat);continue;}
        for(const file of item.files || []) {
          if(pendingReplies.get(item.chat)?.id===item.id){pendingReplies.get(item.chat).uploading=true;connection();}
          const stored=await fileStore('get',file.id);
          if(!stored)throw Error('Attachment unavailable: '+file.name+'. Cancel this message and attach the file again.');
          const data=await fileURL(stored.data,file.type);
          await api('upload',{chat:item.chat,file,data:data.slice(data.indexOf(',')+1)});
        }
        const current=queuedItem(item.id);
        if(!current)continue;
        if(current.cancelled){await cancelQueued(current);waiting.delete(item.chat);continue;}
        item.attempted=true;localStorage.setItem(queuePrefix+item.id,JSON.stringify(item));
        if(pendingReplies.get(item.chat)?.id===item.id){pendingReplies.get(item.chat).uploading=false;connection();}
        const result=await api('queue',{chat:item.chat,text:item.text,message:item.id,files:(item.files || []).map(f=>f.id),speakReply:voice?.playbackOnly && item.speechSession===voice.id});
        if(typeof result.accepted!=='string' || result.accepted.toLowerCase()!==item.id)throw Error('Delivery was not confirmed. Retry this saved message.');
        sent=true;waiting.delete(item.chat);
        const latest=queuedItem(item.id);
        if(latest?.cancelled)await cancelQueued(latest);
        else {
          if(pendingReplies.get(item.chat)?.id===item.id)pendingReplies.get(item.chat).afterRefresh=refreshCount+1;
          localStorage.removeItem(queuePrefix+item.id);
          for(const file of item.files || [])await fileStore('delete',file.id).catch(notice);
        }
      } catch(e) {
        const current=queuedItem(item.id);
        if(connected && !$('pair').open && current) { current.error=e.message; localStorage.setItem(queuePrefix+item.id+(current.cancelled?':cancel':''),JSON.stringify(current));if(pendingReplies.get(item.chat)?.id===item.id)pendingReplies.delete(item.chat); }
        notice(e,!connected);
      }
      outbox();
      connection();
      if(!connected)break;
      }
      if(connected && sent)await refresh().catch(e=>notice(e,true));
    });
  } catch(e) { notice(e); }
  finally { sending=false;if(sendAgain){sendAgain=false;void flushQueue();} resumeRelease(); }
}
function text(el, value) { if (el.textContent !== value) el.textContent = value; }
// Keep already rendered paragraphs, selections and code scroll positions intact.
function updateReply(row, html, streaming) {
  const next=document.createElement('template');
  next.innerHTML=html;
  let tail, offset;
  function patch(parent, incoming) {
    let i=0;
    for (const node of Array.from(incoming.childNodes)) {
      const old=parent.childNodes[i++];
      if (!old) {
        parent.append(node);
        if (node.nodeName==='P' && node.lastChild?.nodeType===Node.TEXT_NODE) {
          tail=node.lastChild; offset=0;
        }
      } else if (!old.isEqualNode(node)) {
        if (node.nodeType===Node.TEXT_NODE && old.nodeType===Node.TEXT_NODE && node.data.startsWith(old.data)) {
          tail=old; offset=old.length;
          old.appendData(node.data.slice(offset));
        } else if (node.nodeType===Node.ELEMENT_NODE && old.nodeName===node.nodeName &&
            old.attributes.length===node.attributes.length && Array.from(node.attributes).every(a=>old.getAttribute(a.name)===a.value)) {
          patch(old,node);
        } else old.replaceWith(node);
      }
    }
    while (parent.childNodes.length>i) parent.lastChild.remove();
  }
  patch(row,next.content);
  // The complete reply is immediately available for copying and screen readers.
  CSS.highlights?.delete('reply-tail');
  if (!streaming || !tail || tail.parentElement.closest('code,pre') || !CSS.highlights ||
      matchMedia('(prefers-reduced-motion: reduce)').matches || tail.length-offset>512) return;
  const words=Array.from(tail.data.slice(offset).matchAll(/\S+/gu),m=>offset+m.index);
  if (!words.length) return;
  const range=new Range();
  range.setStart(tail,words[0]); range.setEnd(tail,tail.length);
  const highlight=new Highlight(range), start=performance.now();
  CSS.highlights.set('reply-tail',highlight);
  requestAnimationFrame(function reveal(now) {
    if (CSS.highlights.get('reply-tail')!==highlight) return;
    const i=Math.floor(Math.max(0,now-start)*words.length/120);
    if (i>=words.length || !tail.isConnected || words[i]>=tail.length) { CSS.highlights.delete('reply-tail'); return; }
    range.setStart(tail,words[i]);
    requestAnimationFrame(reveal);
  });
}
function notice(e, background = false) {
  if(e.retryable)return;
  text($('notice'), background && !connected ? '' : e.message || String(e));
  $('notice').toggleAttribute('data-connection', background);
}
function requirePair() {
  rendered=null;
  $("messages").replaceChildren();
  unwatch();
  chatCache.clear();
  connected=false; connection();
  $('chats').close();
  $('settingsSheet').close();
  if (!$('pair').open) $('pair').show();
  if(tunnelOnly)void prepareBrowserPair();
}
async function api(action, fields = {}) {
  const target=chat, session=voice?.id;
  if(action==='state')fields={...fields,compactTools:true};
  const unavailable = message => {
    disconnected();
    failedRequests++;
    connected=false;
    connection();
    if(failedRequests>=3){$('connectionHelp').hidden=tunnelOnly;void checkRelease(failedRequests===3);}
    return Object.assign(Error(message),{retryable:true});
  };
  let res;
  try { res = await (await transport()).request('/api', {method:'POST', headers:{'Content-Type':'application/json'},
    body:JSON.stringify({action, chat:target, session, ...fields, orientation:phoneOrientation()}), signal:AbortSignal.timeout(action==='upload'?30000:6500)}); }
  catch { throw unavailable('The Mac is unavailable. Check the connection and try again.'); }
  if (res.status === 403) {
    requirePair();
    throw Error('Pair this device to continue.');
  }
  if(res.status===413)throw Error('This attachment is too large. Choose a file up to 5 MB.');
  if (!res.ok) throw unavailable('The Mac is unavailable. Check the connection and try again.');
  let data;
  try { data=await res.json(); } catch { throw unavailable('The Mac’s reply was interrupted. Reconnecting…'); }
  if (data.status !== 'ok') throw Error(data.error || 'The Mac could not complete this action.');
  return data;
}
function toolDetails(row,tool,target) {
  const body=row.lastChild, empty=tool.state==='Running'?'No output yet':'No output';
  row.ontoggle=null;
  if(typeof tool.detail==='string' || typeof tool.id!=='string') {
    text(body,tool.detail || empty);
    return;
  }
  body.replaceChildren();
  let loading=false;
  const current=()=>row.isConnected && chat===target && row.ontoggle===load;
  async function load() {
    if(!current() || !row.open || loading)return;
    loading=true;
    text(body,'Loading details…');
    try {
      const result=await api('tool_detail',{chat:target,toolID:tool.id});
      if(!current())return;
      if(result.chat!==target || result.toolID!==tool.id || typeof result.detail!=='string')
        throw Error('Invalid tool response');
      row.ontoggle=null;
      text(body,result.detail || empty);
    } catch {
      if(!current())return;
      const retry=document.createElement('button');
      retry.className='button';retry.textContent='Retry';retry.onclick=load;
      body.replaceChildren('Details unavailable. ',retry);
    } finally { loading=false; }
  }
  row.ontoggle=load;
  if(row.open)void load();
}
function button(id, available, label, symbol) {
  const el = $(id); el.hidden = !available;
  if (label) {
    if(el.classList.contains('icon-button')) { el.ariaLabel=label; el.title=label; }
    else text(el,label);
  }
  if(symbol)el.querySelector('use').setAttribute('href','#i-'+symbol);
}
const visibleImages=new IntersectionObserver(entries=>{
  for(const {target,isIntersecting} of entries) {
    if(!isIntersecting || !target.isConnected || !target.loadImage)continue;
    visibleImages.unobserve(target);
    void target.loadImage();
  }
});
async function refresh() {
  if(pendingSelection)return;
  const sequence = ++refreshCount;
  const prior=chatCache.get(chat);
  const known=rendered!=null && prior?.before===before && prior?.state.revision===rendered ? prior.state : null;
  let s;
  try { s = await api('state',{chat,revision:rendered,before,history:known?.history,stableEnd:known?.stableEnd}); }
  catch(e) {
    if(sequence!==refreshCount || pendingSelection)return;
    if(!chat || e.message!=='Chat not found.')throw e;
    // Empty or deleted chats can disappear while the phone is away.
    // Keep their drafts and queued messages tied to their original chat.
    chatCache.delete(chat);
    s = await api('state',{chat:null,revision:null,before:null});
  }
  if (sequence !== refreshCount || pendingSelection) return;
  if(s.messageStart!=null) {
    const from=s.messageStart;
    if(!known)throw Error('Unexpected partial conversation.');
    if(s.chat!==known.chat || s.history!==known.history || from!==known.stableEnd ||
       s.start<known.start || from<s.start || from>known.end || from+s.messages.length!==s.end) {
      rendered=null;
      return refresh();
    }
    s.messages=known.messages.slice(s.start-known.start,from-known.start).concat(s.messages);
    delete s.messageStart;
  } else if(cachedView && !s.messages && known && known.chat===s.chat && known.revision===s.revision) {
    // Restore the confirmed tool labels without reviving cached approvals or controls.
    const {messages,tools,visuals,heading,hint,placeholder,history,stableEnd}=known;
    Object.assign(s,{messages,tools,visuals,heading,hint,placeholder,history,stableEnd});
  }
  const pending=pendingReplies.get(s.chat);
  if(pending && (pending.afterRefresh<=sequence || s.messages?.some(message=>message.phoneID?.toLowerCase()===pending.id) || s.queue?.some(message=>message.id.toLowerCase()===pending.id)))pendingReplies.delete(s.chat);
  return renderState(s);
}
function renderVoice(s,previous) {
  const v = s.voice, mine = !!voice && s.mine, listening = mine && !voice.playbackOnly;
  $('empty').hidden = v.phase!=='idle' || s.end>0;
  text($('status'), v.approval ? (mine ? 'Approval needed' : 'Approve on your Mac') : v.phase === 'idle' ? (v.detail || 'Ready') : v.message);
  const recording = mine && v.phase === 'recording';
  $('talk').ariaLabel = recording ? 'Send voice message' : listening ? v.message || 'Voice active' : 'Start voice';
  $('talk').dataset.phase = v.phase;
  const paused = v.phase==='paused' || !!s.paused && !['listening','recording'].includes(v.phase);
  const muted = !!(mine && voice.pendingMute || s.muted);
  text($('voice-label'), !listening ? '' : muted ? 'Muted' : paused ? 'Paused' : recording ? 'Recording · Send' :
    ({listening:'Listening',decoding:'Transcribing',thinking:'Thinking',speaking:'Speaking'})[v.phase] || '');
  $('talk').toggleAttribute('data-paused',paused);
  $('talk').toggleAttribute('data-muted',muted);
  $('talk').disabled = !!starting || (!mine && v.phase !== 'idle');
  if (mine) voice.setMuted(s.muted);
  button('mute', listening && v.phase !== 'starting', v.listeningPaused != null
    ? (mine && voice.pendingMute || v.listeningPaused ? 'Resume listening' : 'Pause listening') : (muted ? 'Unmute microphone' : 'Mute microphone'),
    muted ? 'muted' : 'mic');
  $('mute').toggleAttribute('data-active',muted);
  button('pause', mine && (s.canPause ?? v.phase === 'speaking'), s.paused ? 'Resume reply' : 'Pause reply',s.paused ? 'play' : 'pause');
  button('interrupt', listening && v.interrupt, 'Speak now','mic');
  button('end', (!!voice && !voice.playbackOnly) || (!!starting && !starting.playbackOnly), starting ? 'Cancel voice start' : 'End voice');
  button('resumeQueue', !!s.queuePaused && !!s.queue?.length);
  if (previous?.passage !== s.passage || previous?.spoken !== s.spoken) {
    $('caption').replaceChildren();
    if (s.passage) {
      const heard = document.createElement('b'); heard.textContent = s.passage.slice(0,s.spoken);
      $('caption').append(heard,s.passage.slice(s.spoken));
    }
  }
}
function reconcileRows(container,nodes) {
  let next=container.firstElementChild;
  for(const node of nodes){
    if(node===next)next=next.nextElementSibling;
    else container.insertBefore(node,next);
  }
  while(next){
    const old=next;
    next=old.nextElementSibling;
    old.remove();
  }
}
function renderState(s,cached=false) {
  cachedView=cached;
  if(cached)s={...s,queuedSend:false,canSend:false,canCancel:false,canPause:false,canSelectModel:false,queuePaused:false,approval:null,paused:false,muted:false,tools:s.tools.map(tool=>tool.state==='Running'?{...tool,state:'Last seen running'}:tool),voice:{phase:'thinking',message:'Refreshing conversation…'}};
  if ($('notice').hasAttribute('data-connection')) {
    $('notice').removeAttribute('data-connection'); text($('notice'), '');
  }
  if (chat && chat !== s.chat) {
    if (starting) cleanup(starting);
    if (voice) resetVoiceChat(voice);
    try { saveDraft(); $('draft').value=localStorage.getItem(draftKey(s.chat)) || ''; }
    catch { notice(Error('Could not save the draft on this device.')); }
    if (before!=null && !cached) { before=null; rendered=null; chat=s.chat; return refresh(); }
  }
  const wasConnected = connected;
  if(!cached){failedRequests=0;$('connectionHelp').hidden=true;connected=true;}
  const previous = snapshot;
  if(!chat) {
    try {
      $('draft').value=$('draft').value || localStorage.getItem(draftKey(s.chat)) || '';
      if($('draft').value) localStorage.setItem(draftKey(s.chat),$('draft').value);
      localStorage.removeItem(draftKey(null));
    }
    catch { notice(Error('Could not read the saved draft on this device.')); }
  }
  if(s.mine && voice?.delta?.chat===s.chat && voice.delta.voiceStamp>s.voiceStamp)s={...s,...voice.delta};
  chat = s.chat; snapshot = s;
  if(previous?.chat!==chat) {
    renderAttachments();
    try { sessionStorage.setItem('conversation-chat',chat); localStorage.setItem('conversation-chat',chat); } catch { notice(Error('Could not save on this device.')); }
  }
  const v = s.voice;
  renderVoice(s,previous);
  $('approval').hidden = !s.approval;
  if (s.approval) text($('approval').querySelector('pre'),s.approval.text);
  if (s.messages) {
    visibleImages.disconnect();
    text($('empty').querySelector('h1'),s.heading || 'Start a conversation');
    text($('empty').querySelector('p'),s.hint || '');
    button('earlier', s.start>0); button('latest', before!=null);
    const entering = rendered==null || previous?.chat!==s.chat;
    const timeline = $('timeline'), follow = entering || timeline.scrollHeight-timeline.scrollTop-timeline.clientHeight < 70;
    const list = $('messages'), nodes = [];
    const old = new Map(previous?.chat===s.chat ? Array.from(list.children,el=>[el.key,el]) : []);
    const rowFor = (key,tag) => {
      const el=old.get(key) || document.createElement(tag); el.key=key; nodes.push(el); return el;
    };
    function byPosition(items) {
      const positions=new Map();
      for(const item of items){
        if(!positions.has(item.at))positions.set(item.at,[]);
        positions.get(item.at).push(item);
      }
      return positions;
    }
    const tools=byPosition(s.tools),visuals=byPosition(s.visuals);
    const inserts = at => {
      for (const [i,tool] of tools.get(at)?.entries() || []) {
        const row=rowFor('tool:'+(tool.id || at+':'+i),'details');
        if(row.className!=='tool')row.className='tool';
        if (!row.firstChild) row.append(document.createElement('summary'),document.createElement('pre'));
        text(row.firstChild,tool.label+' · '+tool.state);
        if(row.dataset.state!==tool.state || tool.detail!==undefined)toolDetails(row,tool,chat);
        if(row.dataset.state!==tool.state)row.dataset.state=tool.state;
      }
      for (const visual of visuals.get(at) || []) {
        const card=rowFor('image:'+visual.id,'figure');
        card.visual=visual;
        if(card.firstChild){if(card.loadImage)visibleImages.observe(card);continue;}
        card.className='visual-card';
        const b=document.createElement('button'), caption=document.createElement('figcaption');
        caption.textContent=visual.title || 'Diagram'; text(b,'Loading image…'); card.append(b,caption);
        const target=chat;
        const load=async()=>{if(card.loading)return;card.loading=true;b.disabled=true;try{
          const r=await api('image',{chat:target,media:visual.id,preferSVG:true});
          if(!card.isConnected)return;
          if(r.slides!=null){
            card.slidesSource=r.slides;text(b,'Open slides');b.ariaLabel='Open slides: '+caption.textContent;
            b.onclick=()=>{maximizeConversation();if(presentationMedia!==card)selectPresentationMedia(card);};b.disabled=false;
            delete card.loadImage;
            if(presentationMedia===card)void displayPresentationSlides(card);return;
          }
          if(r.falstad!=null){
            if(!window.HeyBossCircuits)await import('/circuits.js');
            if(!card.isConnected)return;
            const host=document.createElement('div');b.replaceWith(host);
            window.HeyBossCircuits.mount(host,r.falstad,card.visual.drawingStyle);card.circuitSource=r.falstad;delete card.loadImage;
            if(presentationMedia===card)displayPresentationCircuit(card);return;
          }
          const img=document.createElement('img'); img.alt=caption.textContent;
          img.src='data:image/'+(r.svg ? 'svg+xml' : 'png')+';base64,'+(r.svg || r.png);
          await img.decode();if(!card.isConnected)return;
          const followImage=before==null && timeline.scrollHeight-timeline.clientHeight-timeline.scrollTop<80;
          b.replaceChildren(img); b.ariaLabel='Open image: '+caption.textContent; b.title='Expand image';
          b.onclick=()=>{maximizeConversation();if(presentationMedia!==card)selectPresentationMedia(card);}; b.disabled=false;
          delete card.loadImage;
          if(presentationMedia===card)displayPresentationImage(img);
          if(followImage)timeline.scrollTop=timeline.scrollHeight;
        }catch(e){text(b,'Image unavailable · retry');b.disabled=false;b.onclick=load;if(presentationMedia===card)presentationView.failed();}
        finally{card.loading=false;}};
        // Avoid decoding earlier diagrams on the Mac while opening the latest messages.
        card.loadImage=load;
        visibleImages.observe(card);
      }
    };
    if(tools.size || visuals.size)inserts(s.start);
    for (const [i,msg] of s.messages.entries()) {
      const row = rowFor(s.start+i,'article');
      const fileKey=msg.files?.length?JSON.stringify(msg.files):'[]';
      if (row.speaker!==msg.speaker || row.content!==(msg.html ?? msg.text) || row.fileKey!==fileKey) {
        row.fileKey=fileKey;
        row.speaker=msg.speaker; row.content=msg.html ?? msg.text;
        row.className = msg.speaker === 'You' ? 'user' : 'markdown';
        row.setAttribute('aria-label', msg.speaker);
        if(msg.html!=null) {
          if (!entering && before==null && i===s.messages.length-1 && !msg.files?.length)
            updateReply(row,msg.html,!s.paused && ['thinking','speaking'].includes(v.phase));
          else row.innerHTML=msg.html;
        } else row.textContent=msg.text;
        if(msg.files?.length) {
          const files=document.createElement('div');files.className='message-files';
          const target=chat;
          for(const file of msg.files) {
            const button=document.createElement('button');button.className='button';button.textContent=file.name;button.ariaLabel='Open attachment: '+file.name;
            button.onclick=async()=>{button.disabled=true;try{
              const result=await api('attachment',{chat:target,media:file.id});
              await showFile(result.file,'data:'+result.file.type+';base64,'+result.data);
            }catch(e){notice(e);}finally{button.disabled=false;}};
            files.append(button);
          }
          row.append(files);
        }
      }
      if(tools.size || visuals.size)inserts(s.start+i+1);
    }
    if(previous?.chat!==s.chat)list.replaceChildren(...nodes);
    else reconcileRows(list,nodes);
    if(list.querySelector('code.language-falstad, code.language-circuit')){
      if(window.HeyBossCircuits)window.HeyBossCircuits.mountMarkdown(list);
      else void import('/circuits.js').then(()=>window.HeyBossCircuits.mountMarkdown(list)).catch(notice);
    }
    rendered = s.revision;
    if(cached)timeline.scrollTop=chatCache.get(chat).scroll;
    else if (before!=null) { if (entering) timeline.scrollTop=0; }
    else if (follow) timeline.scrollTop = timeline.scrollHeight;
  }
  updatePresentation(s);
  connection();
  if(wide.matches && !$('pair').open && !$('chats').open) {
    const focused=document.activeElement; $('chats').show(); focused?.focus({preventScroll:true});
  }
  let selectedRow=false;
  for(const row of $('list').children) { const selected=row.dataset.chat===chat; if(selected)row.setAttribute('aria-current','true');else row.removeAttribute('aria-current'); selectedRow ||= selected; }
  const refreshChats=previous ? (previous.chat!==chat && !selectedRow) || !wasConnected || (previous.chat===chat && !after && $('list').children.length<=30 && (previous.end!==s.end || (previous.voice.phase!=='idle' && v.phase==='idle'))) : !$('list').children.length;
  if(!cached && $('chats').open && refreshChats)void list(true);
  if(!cached) {
    const previous=chatCache.get(chat);
    if(s.messages || previous) {
      chatCache.delete(chat);
      chatCache.set(chat,{state:s.messages?s:{...previous.state,...s},before,scroll:$('timeline').scrollTop});
      if(chatCache.size>8)chatCache.delete(chatCache.keys().next().value);
    }
  }
  if(!cached)ensureWatch();
  try { outbox(); if(!cached)void flushQueue(); } catch { notice(Error('Could not read queued messages on this device.')); }
}
function cleanup(v) {
  if (!v || v.closed) return;
  v.closed = true; clearTimeout(v.timer); clearTimeout(v.stall);
  if(voice===v)audioHealth(v);
  clearCapture(v);
  if(navigator.audioSession)navigator.audioSession.type='auto';
  v.track?.getTracks().forEach(t => { t.onended=null; t.stop(); });
  for (const node of v.nodes) { try { node.stop(); } catch {} }
  v.nodes.clear();
  v.output?.disconnect();
  v.wake?.release().catch(()=>{});
  let closing;
  const closeAudio = () => {
    clearTimeout(closing);
    v.source?.disconnect(); v.mic?.disconnect();
    // Close both the processor and its port: Chrome and Safari retain different edges.
    if (v.mic) { v.mic.port.onmessage = null; v.mic.port.close(); }
    const close = () => v.ctx.close().catch(()=>{});
    // Safari can deliver a pending unlock after close() has finished.
    v.ctx.onstatechange = () => { if (v.ctx.state === 'running') close(); };
    if (v.ctx.state !== 'closed') close();
  };
  if (v.mic && v.ctx.state === 'running') {
    v.mic.port.onmessage = ({data}) => {
      if (data !== null) return;
      clearTimeout(closing); v.source?.disconnect(); v.mic.disconnect();
      // Let Chrome render the disconnected graph before closing its context.
      closing = setTimeout(closeAudio,50);
    };
    v.mic.port.postMessage(null);
    closing = setTimeout(closeAudio,250); // A suspended or failed worklet cannot acknowledge.
  } else closeAudio();
  if (voice === v) voice = null;
  if (starting === v) starting = null;
  updateSpeakReplies();
  document.body.classList.remove('voice-active');
  button('pocket',false);$('pocketLock').close();
  $('talk').disabled = false; $('talk').ariaLabel = 'Start voice'; $('talk').dataset.phase = 'idle';
  text($('voice-label'), 'Start voice'); button('end', false);
  $('talk').removeAttribute('data-busy'); $('talk').dataset.icon='muted';
  $('voiceState').querySelector('use').setAttribute('href','#i-muted');
}
async function stop(v, tell = true) {
  if (!v || v.closed) return;
  cleanup(v);
  if (tell) { stopping=v.id; await finishStop(); }
  else sessionStorage.removeItem('conversation-voice');
  resumeRelease();
}
async function finishStop() {
  const id=stopping; if(!id)return;
  try { await api('stop',{session:id}); }
  catch(e) { if(e.retryable || $('pair').open)throw e; }
  if(stopping===id) { stopping=null; sessionStorage.removeItem('conversation-voice'); }
}
function position(v) {
  for (const s of v.segments) {
    const elapsed = Math.floor((v.ctx.currentTime-s.at)*s.rate);
    if (elapsed < 0) break;
    v.played = Math.max(v.played,s.offset+Math.min(elapsed,s.length));
  }
  v.segments = v.segments.filter(s => s.offset+s.length > v.played);
}
function clearCapture(v) {
  text($('transcript'),'');
  v.input.length=0; v.packet=null; v.full=false;
  if(v.blocks.length) {
    const through=v.blockNumber;
    void Promise.all(v.blocks.map(block=>block.saved)).then(()=>
      fileStore('delete',IDBKeyRange.bound([v.id,0],[v.id,through]))).catch(()=>{});
  }
  v.blocks.length=0;
}
// Keep short stalls in RAM. Spill older audio in ordered 9.6 s blocks.
// A block stays on disk until its last packet is acknowledged by this session.
function captureFrame(v,frame) {
  v.input.push(frame);
  if(v.input.length<150)return;
  const block={id:[v.id,++v.blockNumber],frames:v.input.splice(0,120)};
  v.blocks.push(block);
  block.saved=fileStore('put',{id:block.id,frames:block.frames}).then(()=>{
    block.frames=null;
  },()=>{
    if(!v.blocks.includes(block))return;
    // Retain the failed write in memory. Resume as soon as it drains.
    block.failed=true;v.full=true;v.mic.port.postMessage(true);connection();
  });
}
function resetVoiceChat(v) {
  v.epoch++; clearCapture(v); v.mic?.port.postMessage(true);
  for(const node of v.nodes) { try { node.stop(); } catch {} }
  v.nodes.clear(); v.segments=[]; v.gen=-1; v.played=v.received=0; v.end=v.ctx.currentTime;
  v.muted=true;
}
async function switchConversation(action, fields={}) {
  const v=voice;
  if(v && (v.disconnected || v.blocks.length))throw Error('Wait for recorded audio to send before changing chats.');
  const cached=action==='open' && !v && !starting ? chatCache.get(fields.chat) : null;
  if(action==='open' && !connected && !cached)throw Error('Reconnect to open a conversation that is not cached.');
  const offline=cached && !connected;
  const selection=++chatSelection;
  pendingSelection=selection;refreshCount++;
  connection();
  const previous=chatCache.get(chat);
  if(previous)previous.scroll=$('timeline').scrollTop;
  if(v) {
    position(v);v.switching=true;v.epoch++;v.setMuted(true);
    for(const node of v.nodes) { try { node.stop(); } catch {} }
    v.nodes.clear();v.segments=[];v.received=v.played;v.end=v.ctx.currentTime;
  }
  try {
    saveDraft();
    if(cached){before=cached.before;rendered=null;renderState(cached.state,true);}
    if(offline)return;
    // Keep Mac selections in click order; superseded queued selections need no request.
    const request=openingChat=openingChat.catch(()=>{}).then(async()=>{
      while(selection===chatSelection) {
        const result=await api(action,fields);
        if(!result.pending)return result;
        await new Promise(resolve=>setTimeout(resolve,500));
      }
      return null;
    });
    const result=await request;
    if(selection!==chatSelection)return;
    if(result.chat && result.chat!==chat) {
      chat=result.chat; $('draft').value=localStorage.getItem(draftKey(chat)) || '';
      renderAttachments();outbox();connection();
      if(v)resetVoiceChat(v);
    }
    if(!cached){before=null;rendered=null;}
  }
  finally {
    if(selection===chatSelection) {
      pendingSelection=0;
      if(v){v.switching=false;wakeVoice();}
      await refresh();
    }
  }
}
function disconnect(v) {
  if(!v || v.closed)return;
  position(v);
  v.disconnected=true; v.epoch++;
  text($('transcript'),'');
  // Let already received audio bridge brief network gaps. Suspended audio must
  // still resume from its last heard sample, after checking the Mac's state.
  if(v.ctx.state!=='running') {
    for(const n of v.nodes) { try { n.stop(); } catch {} }
    v.nodes.clear(); v.segments=[]; v.received=v.played; v.end=v.ctx.currentTime;
  }
  connection();
}
function play(v, r) {
  position(v);
  const now = v.ctx.currentTime;
  // Learn from actual exchanges, including capture before the first reply.
  // Budget half a round trip plus its variation. Raise the reserve immediately
  // on a spike and let it decay as deliveries stabilize.
  if (Number.isFinite(v.rtt)) {
    const jitter = Math.abs(v.rtt-(v.previousRtt ?? v.rtt));
    v.previousRtt = v.rtt;
    v.reserveMs = Math.min(200,Math.max(40,v.rtt/2+jitter,(v.reserveMs || 0)*.9));
  }
  v.output.gain.setTargetAtTime(r.volume ?? 1, now, 0.025);
  if (v.gen !== r.generation || r.paused) {
    v.expectMore=false;
    for (const n of v.nodes) { try { n.stop(); } catch {} }
    v.nodes.clear();
    v.received = v.gen === r.generation ? v.played : 0;
    v.played = v.received; v.segments = []; v.end = now; v.gen = r.generation;
  }
  if (!r.pcm || r.paused) return;
  if (r.offset !== v.received) throw Error('Playback lost its place. Start voice again.');
  // Only count underflows inside one contiguous response, never starts or pauses.
  if(v.expectMore && now>v.end) {
    v.gaps++;
    const gap=Math.round((now-v.end)*1000);
    v.longestGap=Math.max(v.longestGap,gap);
    v.reserveMs=Math.min(200,(v.reserveMs ?? 200)+gap);
  }
  v.expectMore=true;
  const raw = Uint8Array.from(atob(r.pcm),c=>c.charCodeAt(0)), pcm = new Int16Array(raw.buffer);
  const buffer = v.ctx.createBuffer(1,pcm.length,r.rate), out = buffer.getChannelData(0);
  for (let i=0;i<pcm.length;i++) out[i] = pcm[i]/32768;
  const n = v.ctx.createBufferSource(); n.buffer = buffer; n.connect(v.output);
  // Adjacent packets share an exact sample boundary. Only a fresh start or a
  // drained buffer needs a short margin for the next response's network jitter.
  const at = v.end>v.ctx.currentTime ? v.end : v.ctx.currentTime+(v.reserveMs ?? 200)/1000;
  v.segments.push({at,offset:r.offset,length:pcm.length,rate:r.rate});
  v.end = at+buffer.duration; v.received += pcm.length;
  const through=v.received;
  v.nodes.add(n);
  n.onended = () => {
    if(!v.nodes.delete(n) || v.closed)return;
    v.played=Math.max(v.played,through);
    position(v);
    if(v.muted || v.full || !v.nodes.size)wakeVoice();
  };
  n.start(at);
}
function wakeVoice() {
  const v=voice;
  if(!v || v.closed || v.switching)return;
  v.pendingAudio=true;
  if(!v.timer)void pump(v);
}
function captureActive(v) {
  if(v.playbackOnly)return;
  v.lastCapture=performance.now();
  clearTimeout(v.stall);
  v.stall=setTimeout(()=>{
    if(v.closed || v.muted || v.full || v.ctx.state!=='running')return;
    connection();
    v.stall=setTimeout(function check(){
      if(v.closed || v.muted || v.full || v.ctx.state!=='running' || voice!==v)return;
      if(v.disconnected || v.blocks.length || v.input.length || v.packet){v.stall=setTimeout(check,2100);return;}
      void stop(v).catch(()=>{});
      notice(Error('No microphone audio. Tap Start voice to reconnect.'));
    },6000);
  },2100);
}
async function pump(v) {
  if (v.closed || v.pumping || v.switching || v.ctx.state!=='running') return;
  clearTimeout(v.timer); v.timer = null; v.pumping=true; v.pendingAudio=false;
  let delay;
  try {
    position(v);
    // Retain each numbered packet until acknowledged, including lost replies.
    const block=v.blocks[0];
    if(!v.packet && (block || v.input.length)) {
      if(block) {
        await block.saved;
        if(v.closed || v.blocks[0]!==block)return;
        if(!block.frames) {
          const stored=await fileStore('get',block.id).catch(()=>null);
          if(v.closed || v.blocks[0]!==block)return;
          if(!stored){delay=1000;notice(Error('Cannot read buffered speech. Retrying…'));return;}
          block.frames=stored.frames;
        }
      }
      const chunks=(block?.frames || v.input).splice(0,v.batch), bytes=new Uint8Array(chunks.length*5120);
      chunks.forEach((c,i)=>bytes.set(new Uint8Array(c),i*5120));
      let binary="";
      for(let i=0;i<bytes.length;i+=4096)binary+=String.fromCharCode(...bytes.subarray(i,i+4096));
      v.packet={input:++v.inputSequence,pcm:btoa(binary),chat};
    }
    const packet=v.packet;
    const epoch=v.epoch;
    const sentAt=performance.now();
    const r = await api('exchange',{session:v.id,generation:v.gen,played:v.played,received:v.received,playbackMilliseconds:1500,voiceStamp:snapshot?.voiceStamp ?? -1,
      ...packet});
    if(r.ended) { await stop(v); await refresh(); return; }
    v.rtt=Math.round(performance.now()-sentAt);
    v.peak=Math.max(v.peak || 0,v.rtt);
    if(packet && r.input===packet.input && v.packet===packet) {
      v.packet=null;
      if(block && block===v.blocks[0] && block.frames?.length===0) {
        v.blocks.shift();
        if(!block.failed)void fileStore('delete',block.id).catch(()=>{});
        if(v.full && !v.blocks.some(b=>b.failed)) {
          v.full=false;captureActive(v);v.mic.port.postMessage(v.muted);
        }
      }
    }
    if (!v.closed && epoch===v.epoch) {
      const recovered=!connected || v.disconnected || v.interrupted;
      v.disconnected=false; v.interrupted=false; v.setMuted(!!snapshot?.muted); connected=true;
      play(v,r);
      const delta=r.voiceState;
      const buffered=!!(v.blocks.length || v.input.length>12);
      const changed=delta && snapshot?.mine && delta.chat===chat && !v.pendingMute && delta.voiceStamp>(snapshot.voiceStamp ?? -1);
      if(changed) {
        const previous=snapshot;
        v.delta=delta;
        snapshot={...snapshot,...delta};
        renderVoice(snapshot,previous);updatePresentation(snapshot);
      } else if((recovered || v.buffered && !buffered) && snapshot?.mine)renderVoice(snapshot,snapshot);
      if(changed || recovered || buffered!==v.buffered || v.stalled)connection();
      else if($('settingsSheet').open)audioHealth(v);
      v.buffered=buffered;
      const preview = v.muted ? '' : r.transcript || '', line = $('transcript');
      if (line.textContent !== preview) {
        line.textContent = preview;
        if (preview) line.scrollTop = line.scrollHeight;
      }
      if(v.packet)delay=65;
      if(r.moreAudio)v.pendingAudio=true;
    }
  } catch(e) {
    if (!v.closed) {
      if(e.retryable || $('pair').open) { disconnect(v); delay=v.end>v.ctx.currentTime ? 120 : 1000; }
      else { stop(v).catch(()=>{}); notice(e); }
    }
  } finally {
    v.pumping=false;
    if(!v.closed && !v.switching) {
      if(delay)v.timer=setTimeout(()=>{v.timer=null;void pump(v);},delay);
      else if(v.pendingAudio || v.packet || v.blocks.length || v.input.length)void pump(v);
    }
  }
}
async function start(playbackOnly=false) {
  if(releasePreparing)return;
  if (starting || voice || !chat) return;
  if(playbackOnly && !snapshot?.supportsSpokenReplies)throw Error('Update Hey Boss on your Mac to speak typed replies.');
  const selected = chat;
  $('notice').textContent = '';
  if (!playbackOnly && !navigator.mediaDevices?.getUserMedia) throw Error('Open the trusted HTTPS address in Safari to use the microphone.');
  if(navigator.audioSession)navigator.audioSession.type=playbackOnly?'playback':'play-and-record';
  const ctx = new AudioContext(), v = {ctx,playbackOnly,setMuted:()=>{},id:crypto.randomUUID(),nodes:new Set(),segments:[],input:[],blocks:[],blockNumber:0,inputSequence:0,packet:null,gen:-1,played:0,received:0,end:0,epoch:0};
  starting = v; updateSpeakReplies(); $('talk').disabled = true; button('end',!playbackOnly,'Cancel voice start');
  $('talk').dataset.phase='starting'; $('talk').ariaLabel=playbackOnly?'Starting spoken replies':'Starting voice';
  v.gaps=v.longestGap=v.stalls=0;
  connection();
  try {
    // Unlock output inside the tap, before waiting for microphone permission.
    if(playbackOnly) {
      await ctx.resume();
      v.output=ctx.createGain();v.output.connect(ctx.destination);
    } else {
    await Promise.all([ctx.resume(),
      // Safari's voice processing ducks playback when the microphone hears noise.
      // Send the actual playback reference to the Mac's echo canceller instead.
      navigator.mediaDevices.getUserMedia({audio:{channelCount:1,echoCancellation:false,noiseSuppression:false,autoGainControl:false}}).then(track=>{
        if (v.closed) track.getTracks().forEach(t=>t.stop()); else v.track=track;
      }),ctx.audioWorklet.addModule('/mic.js')]);
    if (v.closed) return;
    const source = ctx.createMediaStreamSource(v.track), mic = new AudioWorkletNode(ctx,'conversation-mic',{numberOfInputs:2,processorOptions:{duplex:true}});
    source.connect(mic); mic.connect(ctx.destination); v.mic = mic; v.source = source;
    v.output = ctx.createGain(); v.output.connect(ctx.destination); v.output.connect(mic,0,1);
    const heights = Array(11).fill(4);
    const drawMeter = () => heights.forEach((height,i)=>{
      const bar=$('levels').children[i];bar.style.height=height+'px';bar.style.y=(12-height/2)+'px';
    });
    drawMeter();
    const track = v.track.getAudioTracks()[0];
    v.setMuted = muted => {
      muted ||= v.switching || v.pendingMute;
      if (v.muted === !!muted) return;
      v.muted = !!muted; mic.port.postMessage(v.muted);
      if (muted) { clearTimeout(v.stall); clearCapture(v); heights.fill(4); drawMeter(); }
      else captureActive(v);
    };
    mic.port.onmessage = e => {
      // Capture stays muted while the Mac prepares the voice session.
      if ((voice !== v && starting !== v) || v.muted || v.closed) return;
      if(e.data.byteLength!==5120) {void stop(v).catch(()=>{});notice(Error('Voice updated. Reload this page and start voice again.'));return;}
      captureActive(v);
      captureFrame(v,e.data);
      if(voice===v && !v.timer)void pump(v);
      if (document.hidden || !['starting','listening','recording'].includes($('talk').dataset.phase)) return;
      const pcm = new Int16Array(e.data);
      let sum = 0;
      for (let i=0;i<pcm.length;i+=2) sum += pcm[i]*pcm[i];
      const rms=Math.sqrt(sum/(pcm.length/2))/32768;
      // TalkCore.Waveform maps −60…−18 dBFS to 4…22 points.
      heights.shift(); heights.push(rms>0 ? 4+18*Math.min(1,Math.max(0,(20*Math.log10(rms)+60)/42)) : 4);
      drawMeter();
    };
    track.onmute=track.onunmute=()=>{if(!v.closed)connection();};
    track.onended = () => { if (!v.closed) void stop(v).catch(()=>{}); };
    }
    await finishStop();
    if(v.closed)return;
    sessionStorage.setItem('conversation-voice',v.id);
    let ready;
    v.setMuted(true);
    while(!v.closed) {
      try { ready=await api('start',{session:v.id,chat:selected,duplex:!playbackOnly,keepRecording:!playbackOnly,playbackOnly}); }
      catch(e) { if(!e.retryable)throw e; ready={pending:true}; }
      if(!ready.pending)break;
      await new Promise(resolve=>setTimeout(resolve,500));
    }
    if (v.closed) { stopping=v.id; await finishStop(); return; }
    if(playbackOnly ? !ready.playbackOnly : !ready.duplex || !ready.inputAcknowledged)throw Error('Update Hey Boss on your Mac to use this version of voice.');
    v.setMuted(false);
    v.batch=ready.inputBytes>=30720 ? 6 : 3;
    voice = v; starting = null; if(!playbackOnly)captureActive(v); pump(v);
    button('end',!playbackOnly,'End voice');updateSpeakReplies();
    $('empty').hidden=true;$('talk').disabled=true;$('talk').ariaLabel=playbackOnly?'Start voice':'Listening';$('talk').dataset.phase=playbackOnly?'idle':'listening';
    ctx.onstatechange=()=>{
      if(v.closed)return;
      if(ctx.state!=='running') {v.interrupted=true;disconnect(v);connection();}
      else {if(!v.playbackOnly)captureActive(v);pump(v);}
    };
    ctx.onstatechange();
    document.body.classList.add('voice-active');button('pocket',true);holdScreen(v);
    await refresh().catch(e=>notice(e,true));
  } catch(e) {
    const closed=v.closed;
    cleanup(v);
    if(sessionStorage.getItem('conversation-voice')===v.id) { stopping=v.id; void finishStop().catch(()=>{}); }
    if(!closed)throw e;
  }
}
const act = (id, fn) => { const el=$(id); el.onclick=async()=>{
  el.disabled=true; $('notice').textContent='';
  try { await fn(); } catch(e) { notice(e); } finally { el.disabled=false;connection(); }
}; };
async function holdScreen(v) {
  if(v.closed || document.hidden || v.waking || (v.wake && !v.wake.released))return;
  v.waking=true;
  try {
    const lock=await navigator.wakeLock?.request('screen');
    if(!lock)return;
    if(v.closed) {await lock.release();return;}
    v.wake=lock;lock.onrelease=()=>{v.wake=null;};
  }catch {} finally {v.waking=false;}
}
$('pocket').onclick=async()=>{
  if(!voice)return;
  await holdScreen(voice);$('unlockVoice').value=0;$('pocketLock').showModal();
  if(!voice.wake)text($('pocketStatus'),'Screen wake lock unavailable · check Low Power Mode');
};
let unlockStart;
$('unlockVoice').onpointerdown=e=>{
  const slider=$('unlockVoice');
  unlockStart=null;
  if(e.clientX-slider.getBoundingClientRect().left>44){e.preventDefault();return;}
  unlockStart=e.clientX;
};
$('unlockVoice').onpointerup=e=>{
  const slider=$('unlockVoice');
  if(unlockStart!=null && e.clientX-unlockStart>slider.clientWidth*.65 && Number(slider.value)>=95)$('pocketLock').close();
  unlockStart=null;slider.value=0;
};
$('unlockVoice').onpointercancel=()=>{unlockStart=null;$('unlockVoice').value=0;};
$('unlockVoice').onkeyup=()=>{if(Number($('unlockVoice').value)>=95)$('pocketLock').close();};
$('pocketLock').oncancel=e=>e.preventDefault();
let presentationChat, presentationMedia, presentationLatest, presentationWord={};
let presentationSlideState, presentationSlideSerial;
let presentationMediaVersion=0;
const presentationView=window.HeyBossMedia.mount($('presentationMedia'), {
  retry:()=>{
    if(presentationMedia?.loadImage)void presentationMedia.loadImage();
    else if(presentationMedia)selectPresentationMedia(presentationMedia);
  },
  hide:()=>{selectPresentationMedia(null);$('maximize').focus({preventScroll:true});}
});
addEventListener('slidechange',event=>{
  if(presentationMedia?.visual.kind!=='Slides' || !Number.isInteger(event.detail?.index))return;
  void api('slide',{chat:presentationChat,media:presentationMedia.visual.id,slide:event.detail.index}).then(()=>refresh()).catch(notice);
});
let presentationFullscreen=false, timelinePosition=0;
function maximizeConversation() {
  if(!$('presentation').hidden)return;
  timelinePosition=$('timeline').scrollTop;
  $('presentation').hidden=false;document.body.classList.add('maximized');
  $('maximize').ariaExpanded='true';$('maximize').ariaLabel=$('maximize').title='Minimize conversation';
  $('maximize').querySelector('use').setAttribute('href','#i-collapse');
  // iPhone Safari uses the same viewport-filling layout without the Fullscreen API.
  if(document.fullscreenEnabled && !document.fullscreenElement) {
    document.documentElement.requestFullscreen().then(()=>{
      if($('presentation').hidden)void document.exitFullscreen().catch(()=>{});else presentationFullscreen=true;
    }).catch(()=>{});
  }
  if(before!=null){before=null;rendered=null;void refresh().catch(notice);}
  updatePresentation(snapshot);
  responseStatus();
  presentationView.setActive(true);
}
function minimizeConversation() {
  presentationView.setActive(false);
  $('presentation').hidden=true;document.body.classList.remove('maximized');
  $('maximize').ariaExpanded='false';$('maximize').ariaLabel=$('maximize').title='Maximize conversation';
  $('maximize').querySelector('use').setAttribute('href','#i-expand');
  $('timeline').scrollTop=timelinePosition;
  if(presentationFullscreen && document.fullscreenElement)void document.exitFullscreen().catch(()=>{});
  presentationFullscreen=false;$('maximize').focus({preventScroll:true});
  responseStatus();
}
$('maximize').onclick=()=>{$('presentation').hidden?maximizeConversation():minimizeConversation();};
document.addEventListener('fullscreenchange',()=>{if(presentationFullscreen && !document.fullscreenElement)minimizeConversation();});
addEventListener('keydown',e=>{
  if(e.key==='Escape' && !e.isComposing && e.keyCode!==229 && !$('presentation').hidden && !document.querySelector('dialog:modal')){e.preventDefault();minimizeConversation();}
});
function displayPresentationImage(source) {
  presentationView.show(presentationMedia.visual,{src:source.src});
}
function displayPresentationCircuit(card) {
  presentationView.show(card.visual,{falstad:card.circuitSource}).catch(notice);
}
async function displayPresentationSlides(card) {
  const version=presentationMediaVersion;
  try {
    await presentationView.show(card.visual,{slides:card.slidesSource});
    if(presentationMedia===card && version===presentationMediaVersion)cuePresentationSlides(snapshot?.slideState);
  } catch {
    if(presentationMedia===card && version===presentationMediaVersion)presentationView.failed();
  }
}
function cuePresentationSlides(state) {
  if(!state || state.id!==presentationMedia?.visual.id || presentationSlideSerial===state.serial)return;
  presentationView.cue({index:state.index,clear:true,highlight:state.highlight,point:state.point,highlightBox:state.highlightBox,pointBox:state.pointBox});
  presentationSlideSerial=state.serial;
}
function selectPresentationMedia(card) {
  presentationView.clear();presentationMedia=card;$('presentationMedia').hidden=!card;
  presentationSlideSerial=undefined;presentationMediaVersion++;
  if(!card)return;
  presentationView.show(card.visual);
  if(card.slidesSource!=null){void displayPresentationSlides(card);return;}
  if(card.circuitSource!=null){displayPresentationCircuit(card);return;}
  const image=card.querySelector('img');
  if(image)displayPresentationImage(image);else void card.loadImage?.();
}
function layoutSpokenCaption() {
  if($('presentation').hidden)return;
  const mark=$('spokenText').querySelector('mark');
  if(!mark)return;
  const line=$('spokenLine');
  const delta=mark.getBoundingClientRect().top-line.getBoundingClientRect().top;
  if(delta)line.scrollTop+=delta;
}
new ResizeObserver(()=>{layoutSpokenCaption();}).observe($('presentationContent'));
function updatePresentation(s) {
  if(!s)return;
  if(presentationChat!==s.chat) {
    presentationChat=s.chat;presentationLatest=null;presentationSlideState=undefined;presentationWord={};selectPresentationMedia(null);
    $('liveReply').replaceChildren();delete $('liveReply').content;
  }
  if($('presentation').hidden)return;
  const latest=$('messages').querySelector('.visual-card:last-of-type');
  if(latest?.key!==presentationLatest) {
    presentationLatest=latest?.key;selectPresentationMedia((s.mediaHidden || latest?.visual.kind==='Slides') && !s.slideState?null:latest);
  }
  if(s.slideState?.id!==presentationSlideState?.id || s.slideState?.serial!==presentationSlideState?.serial) {
    if(s.slideState) {
      const card=[...$('messages').querySelectorAll('.visual-card')].find(card=>card.visual.id===s.slideState.id);
      if(card && presentationMedia!==card)selectPresentationMedia(card);
    } else if(presentationMedia?.visual.id===presentationSlideState?.id)selectPresentationMedia(null);
    presentationSlideState=s.slideState;
  }
  cuePresentationSlides(s.slideState);
  const reply=$('liveReply'), pane=$('presentationReply');
  let source=$('messages').querySelector('article:last-of-type');
  if(source?.speaker==='You')source=null;
  while(source && source.speaker!=='Hey Boss' && source.speaker!=='Codex')source=source.previousElementSibling;
  const content=source?.content || '';
  if(reply.content!==content) {
    const follow=pane.scrollHeight-pane.scrollTop-pane.clientHeight<70;
    reply.content=content;reply.replaceChildren(...(source?[...source.cloneNode(true).childNodes]:[]));
    reply.querySelector('.message-files')?.remove();
    reply.toggleAttribute('data-html',!!source?.querySelector('p, h1, h2, h3, pre, ul, ol, table'));
    presentationWord={};if(follow)pane.scrollTop=pane.scrollHeight;
  }
  text($('presentationStatus').firstElementChild,!content && s.voice.phase==='idle'?'Start a conversation':'');
  const passage=s.passage || '', end=Math.min(passage.length,s.spoken || 0);
  // Older Macs provide only the end of the current word.
  let start=s.word?.location ?? end;
  if(!s.word){
    let i=end;
    while(i>0 && /\s/u.test(passage[i-1]))i--;
    if(i>0){
      while(i>0 && !/\s/u.test(passage[i-1]))i--;
      start=i;
    }
  }
  const stop=s.word?start+s.word.length:end;
  $('spokenCaption').toggleAttribute('data-reading',!!passage && stop>start && !s.paused && s.voice.phase==='speaking');
  if(presentationWord.passage===passage && presentationWord.start===start && presentationWord.stop===stop)return;
  const offset=passage===presentationWord.passage?presentationWord.offset:passage?reply.textContent.indexOf(passage):-1;
  presentationWord={passage,start,stop,offset};
  const line=$('spokenText');line.replaceChildren();
  if(passage && start>=0 && stop>start && stop<=passage.length) {
    const mark=document.createElement('mark');mark.textContent=passage.slice(start,stop);
    line.append(passage.slice(0,start),mark,passage.slice(stop));layoutSpokenCaption();
  }
  for(const mark of reply.querySelectorAll('mark[data-spoken]')){
    const parent=mark.parentNode;
    mark.replaceWith(document.createTextNode(mark.textContent));
    parent.normalize();
  }
  if(offset<0 || stop<=start)return;
  const walker=document.createTreeWalker(reply,NodeFilter.SHOW_TEXT), nodes=[];
  let at=0;
  while(at<offset+stop && walker.nextNode()) {
    const node=walker.currentNode;
    if(at+node.length>offset+start)nodes.push({node,at});
    at+=node.length;
  }
  for(const {node,at} of nodes) {
    const from=Math.max(0,offset+start-at),to=Math.min(node.length,offset+stop-at);
    if(to<=from)continue;
    const range=document.createRange();range.setStart(node,from);range.setEnd(node,to);
    const mark=document.createElement('mark');mark.dataset.spoken='';range.surroundContents(mark);
  }
}
let zoom=1, fittedWidth=0;
const touches=new Map();
function zoomVisual(next,x,y) {
  const stage=$('visualStage'), image=$('visualImage'), old=zoom;
  const margin=Math.max(0,(stage.clientWidth-fittedWidth*old)/2);
  zoom=Math.max(1,Math.min(8,next));
  x ??=stage.clientWidth/2;y ??=stage.clientHeight/2;
  image.style.width=fittedWidth*zoom+'px';
  stage.scrollLeft=(stage.scrollLeft+x-margin)*zoom/old+Math.max(0,(stage.clientWidth-fittedWidth*zoom)/2)-x;
  stage.scrollTop=(stage.scrollTop+y)*zoom/old-y;
  $('zoomOut').disabled=zoom===1;$('zoomIn').disabled=zoom===8;
}
function fitVisual() {
  const img=$('visualImage'),stage=$('visualStage');
  fittedWidth=Math.min(img.naturalWidth || stage.clientWidth,stage.clientWidth,(img.naturalWidth/img.naturalHeight || 1)*stage.clientHeight);
  zoom=1;zoomVisual(1);stage.scrollLeft=stage.scrollTop=0;
}
function openVisual(source) {
  const img=$('visualImage');text($('visualTitle'),source.alt);img.alt=source.alt;img.onload=fitVisual;
  img.src=source.src;$('visualViewer').showModal();if(img.complete)fitVisual();
}
$('closeVisual').onclick=()=>$('visualViewer').close();
$('settings').onclick=()=>{text($('modelError'),'');modelSettings();if(voice)audioHealth(voice);$('settingsSheet').showModal();};
$('closeSettings').onclick=()=>$('settingsSheet').close();
$('model').onchange=async()=>{
  const target=chat, model=$('model').value;
  choosingModel=true;modelSettings();text($('modelError'),'');
  try {await api('model',{chat:target,text:model});await refresh();}
  catch(e){text($('modelError'),e.message);}
  finally{choosingModel=false;modelSettings();resumeRelease();}
};
$('visualViewer').onclose=()=>{touches.clear();$('visualImage').removeAttribute('src');};
$('zoomIn').onclick=()=>zoomVisual(zoom*1.5);$('zoomOut').onclick=()=>zoomVisual(zoom/1.5);$('fitVisual').onclick=fitVisual;
$('visualStage').onpointerdown=e=>{e.preventDefault();touches.set(e.pointerId,{x:e.clientX,y:e.clientY});$('visualStage').setPointerCapture(e.pointerId);};
$('visualStage').onpointermove=e=>{
  const old=touches.get(e.pointerId);if(!old)return;
  const other=[...touches].find(([id])=>id!==e.pointerId)?.[1], stage=$('visualStage');
  if(other){
    const before=Math.hypot(old.x-other.x,old.y-other.y), after=Math.hypot(e.clientX-other.x,e.clientY-other.y), rect=stage.getBoundingClientRect();
    if(before>0)zoomVisual(zoom*after/before,(e.clientX+other.x)/2-rect.left,(e.clientY+other.y)/2-rect.top);
  }else{stage.scrollLeft-=e.clientX-old.x;stage.scrollTop-=e.clientY-old.y;}
  touches.set(e.pointerId,{x:e.clientX,y:e.clientY});
};
for(const event of ['pointerup','pointercancel'])$('visualStage').addEventListener(event,e=>touches.delete(e.pointerId));
// Start the AudioContext synchronously in the Safari user gesture.
$('speakReplies').onclick = () => {
  const output=voice || starting;
  if(output?.playbackOnly)return stop(output).then(refresh).catch(notice);
  if(!output)return start(true).catch(notice);
};
function updateSpeakReplies() {
  const output=voice || starting, enabled=!!output?.playbackOnly;
  const button=$('speakReplies');
  button.setAttribute('aria-pressed',String(enabled));
  button.title='Speak replies · '+(enabled?'On':'Off');
  button.querySelector('use').setAttribute('href',enabled?'#i-speaker':'#i-speaker-off');
  button.disabled=!enabled && (!connected || !!output || !snapshot?.supportsSpokenReplies);
}
$('talk').onclick = () => {
  if(voice?.playbackOnly)return stop(voice).then(()=>start()).catch(notice);
  if (!voice) return start().catch(notice);
  if(voice.interrupted)return voice.ctx.resume().catch(notice);
  const action = !voice.disconnected && snapshot.voice.phase==='recording' ? api('finish') : stop(voice);
  action.then(refresh).catch(notice);
};
$('send').onclick=$('responseStop').onclick=async e=>{
  if(e.currentTarget===$('send') && $('send').dataset.action!=='stop')return;
  e.preventDefault();
  const state=snapshot;
  if(!connected || pendingSelection || cachedView || state?.chat!==chat || !state.canCancel || cancelling)return;
  const request=cancelling={chat:state.chat,turn:state.turn,selection:chatSelection};connection();
  try {
    const result=await api('cancel',{chat:request.chat,message:request.turn});
    if(chat!==request.chat || chatSelection!==request.selection || snapshot?.turn!==request.turn)return;
    if(result.stale)throw Error('This reply has changed. Check its current state before stopping it.');
    await refresh();
  }catch(e){if(chat===request.chat && chatSelection===request.selection && snapshot?.turn===request.turn)notice(e);}finally{if(cancelling===request)cancelling=null;connection();}
};
act('resumeQueue',async()=>{
  if(pendingSelection || cachedView || snapshot?.chat!==chat)return;
  const result=await api('resume_queue',{chat:snapshot.chat});
  if(result.stale)throw Error('The queue changed. Refresh this chat and try again.');
  await refresh();
});
act('end',async()=>{if (voice || starting) await stop(voice || starting); await refresh();});
act('mute',async()=>{
  const v=voice, selected=chat;
  if(!v || v.pendingMute || v.disconnected || v.switching)return;
  const muted=!snapshot.muted;
  v.pendingMute=true; v.setMuted(true); connection();
  $('mute').setAttribute('data-active',''); $('talk').setAttribute('data-muted','');
  button('mute',true,snapshot.voice.listeningPaused!=null ? 'Resume listening' : 'Unmute microphone','muted');
  try {
    await api('mute',{session:v.id,chat:selected});
    if(v.closed)return;
    const state=await api('state',{session:v.id,chat:selected,revision:rendered,before});
    if(v.closed)return;
    if(chat!==selected || state.chat!==selected || !state.mine || state.muted!==muted)
      throw Error('Microphone state could not be confirmed. Start voice again.');
    // Ignore reads started before confirmation, including ones still in flight.
    refreshCount++; snapshot.muted=muted; snapshot.voiceStamp=state.voiceStamp;
    v.pendingMute=false; v.setMuted(muted); connection();
  } catch(e) {
    if(!v.closed)await stop(v).catch(()=>{});
    throw e;
  }
  await refresh();
});
for (const id of ['pause','interrupt']) act(id,async()=>{if(pendingSelection || cachedView || snapshot?.chat!==chat)return;await api(id,{chat:snapshot.chat}); await refresh();});
act('earlier',async()=>{before=snapshot.start;rendered=null;await refresh();});
act('latest',async()=>{before=null;rendered=null;await refresh();});
for (const action of ['allow','decline']) $(action).onclick=async()=>{
  if(deciding || !connected || pendingSelection || cachedView || snapshot?.chat!==chat || !snapshot.approval)return;
  const request=deciding={chat:snapshot.chat,id:snapshot.approval.id,selection:chatSelection};connection();
  try {
    const result=await api(action,{chat:request.chat,text:request.id});
    if(chat!==request.chat || chatSelection!==request.selection || snapshot?.approval?.id!==request.id)return;
    if(result.stale)throw Error('This approval has changed. Review the current request.');
    await refresh();
  }catch(e){if(chat===request.chat && chatSelection===request.selection && snapshot?.approval?.id===request.id)notice(e);}finally{if(deciding===request)deciding=null;connection();}
};
for(const id of ['fresh','newChat']) act(id,async()=>{ await switchConversation('new'); if(!wide.matches)$('chats').close(); });
$('draft').onkeydown = e => {
  if (e.key==='Enter' && !e.shiftKey && !e.isComposing && e.keyCode!==229) {
    e.preventDefault(); if (!e.repeat) $('composer').requestSubmit();
  }
};
function saveDraft() {
  if($('draft').value) localStorage.setItem(draftKey(chat),$('draft').value);
  else localStorage.removeItem(draftKey(chat));
}
$('attach').onclick=()=>{$('filePicker').value='';$('filePicker').click();};
$('filePicker').onchange=()=>void addFiles([...$('filePicker').files]);
$('composer').onpaste=e=>{const files=[...(e.clipboardData?.files || [])];if(files.length){e.preventDefault();void addFiles(files);}};
$('composer').ondragover=e=>{if(e.dataTransfer.types.includes('Files'))e.preventDefault();};
$('composer').ondrop=e=>{if(e.dataTransfer.files.length){e.preventDefault();void addFiles([...e.dataTransfer.files]);}};
$('draft').oninput=()=>{connection();try{saveDraft();}catch{notice(Error('Could not save on this device. Keep this page open or copy your message.'));}};
$('composer').onsubmit = async e => {
  e.preventDefault(); const offered=suggestedMessage(), text=$('draft').value.trim() || offered?.text || ''; if(addingFiles || pendingSelection || (snapshot && snapshot.chat!==chat)) return;
  try {
    const files=draftFiles(chat);if(!text && !files.length)return;
    const item={id:crypto.randomUUID(),chat:chat || null,text,files,speechSession:voice?.playbackOnly?voice.id:undefined,created:Math.max(Date.now(),...queued().map(item=>item.created+1))};
    localStorage.setItem(queuePrefix+item.id,JSON.stringify(item));
    pendingReplies.set(chat,{id:item.id});
    if(snapshot?.chat===chat)consumedSuggestion=snapshot.suggestion?.id || null;
    localStorage.removeItem(filesKey(chat));renderAttachments();
    $('draft').value=''; saveDraft(); $('notice').textContent=''; outbox();connection();
    $('timeline').scrollTop=$('timeline').scrollHeight;
    await flushQueue();
  } catch { notice(Error('Could not save on this device. Keep this page open or copy your message.')); }
};
async function list(reset=false) {
  if(listing) return;
  listing=true; $('more').disabled=true; $('retryChats').hidden=true;
  if(!$('list').children.length)text($('chatStatus'),'Loading chats…');
  try {
  const data=await api('list',{after:reset ? null : after});
  after=data.next;
  const container=$('list'), position=container.children.length?container.scrollTop:0;
  const existing=new Map(Array.from(container.children,el=>[el.dataset.chat,el]));
  const nodes=reset ? [] : Array.from(container.children),seen=new Set(nodes);
  for (const c of data.chats) {
    const b=existing.get(c.id) || document.createElement('button'); text(b,c.title); if(b.dataset.chat!==c.id)b.dataset.chat=c.id;
    const active=!!c.phase && c.phase!=='idle';
    b.toggleAttribute('data-active',active);
    const title=active?c.title+' · '+c.phase:c.title;
    if(b.title!==title)b.title=title;
    if(c.id===chat)b.setAttribute('aria-current','true');else b.removeAttribute('aria-current');
    b.onclick=async()=>{
      if(!wide.matches) $('chats').close();
      if (c.id===chat) return;
      try{await switchConversation('open',{chat:c.id});}catch(e){notice(e);}
    };
    if(!seen.has(b)){seen.add(b);nodes.push(b);}
  }
  reconcileRows(container,nodes);
  if(position)container.scrollTop=position;
  text($('chatStatus'),$('list').children.length ? '' : 'No saved chats yet.');
  $('more').hidden=!after;
  } catch(e) {
    text($('chatStatus'),'Couldn’t load chats. Check your Mac’s connection and retry.'); $('retryChats').hidden=false;
  } finally { listing=false; $('more').disabled=false; }
}
act('history',async()=>{if(!$('pair').open && !$('chats').open)$('chats').showModal();$('history').ariaExpanded=String($('chats').open);await list(true);});
act('more',()=>list()); act('retryChats',()=>list(true));
$('close').onclick=e=>{if(e.detail<2)$('chats').close();};
$('chats').addEventListener('close',()=>{$('history').ariaExpanded=String($('chats').open);});
$('chats').onclick=e=>{if(wide.matches || e.target!==$('chats'))return;const r=$('chats').getBoundingClientRect();if(e.clientX<r.left || e.clientX>r.right || e.clientY<r.top || e.clientY>r.bottom)$('chats').close();};
wide.addEventListener('change',()=>{$('chats').close();if(wide.matches && !$('pair').open){$('chats').show();if(connected)void list(true);}});
async function pair(code) {try{
  $('pairForm').querySelector('button').disabled=true; $('pairError').textContent='';
  if(tunnelOnly) {
    $('code').value='';
    await (await transport()).pairProfile(code);
  }
  else {
    const r=await (await transport()).request('/pair',{method:'POST',body:code,signal:AbortSignal.timeout(20000)});
    if(!r.ok)throw Error(r.status===403 ? 'That code didn’t match. Copy the pairing code from your Mac and try again.' : 'Your Mac could not connect. Try again.');
  }
  $('code').value=''; $('pair').close(); $('notice').textContent=''; await refresh().catch(e=>notice(e,true));
}catch(e){$('pairError').textContent=e instanceof TypeError || e.name==='TimeoutError' ? (tunnelOnly?'Couldn’t reach your Mac. Check its connection and try again.':'Couldn’t reach your Mac. Check that it’s awake and on the same Wi-Fi, then try again.') : e.message;}
finally{$('pairForm').querySelector('button').disabled=false;}}
async function prepareBrowserPair() {
  try {
    text($('browserPairCommand'),await (await transport()).pairingCommand());
    $('copyBrowserPair').disabled=false;
  } catch {$('pairError').textContent='Could not prepare this browser’s secure connection. Allow website storage and try again.';}
}
if(tunnelOnly) {
  $('browserPair').hidden=false;$('localPairHelp').hidden=true;
  text($('pairHint'),'Run this command in Terminal on your Mac.');
  text($('pairForm').querySelector('label'),'Connection profile');
  $('copyBrowserPair').onclick=async()=>{
    try {await navigator.clipboard.writeText($('browserPairCommand').textContent);text($('copyBrowserPair'),'Copied');}
    catch {$('pairError').textContent='Select the command above and copy it to your Mac.';}
  };
}
$('pairForm').onsubmit=e=>{e.preventDefault();void pair($('code').value.trim());};
function leave() {
  away=true;unwatch();
  const v=voice || starting; if(!v)return;
  stopping=v.id; cleanup(v); network?.leave(JSON.stringify({action:'stop',chat,session:v.id}));
}
addEventListener('pagehide',leave);
addEventListener('offline',()=>{unwatch();connected=false;disconnect(voice);connection();outbox();});
addEventListener('online',async()=>{
  if($('retryConnection').disabled)return;
  unwatch();
  $('retryConnection').disabled=true;
  try {
    if(voice){if(voice.interrupted)await voice.ctx.resume();void pump(voice);}
    await finishStop();await refresh();
  } catch(e){notice(e,true);}
  finally {$('retryConnection').disabled=false;}
  void checkRelease(true);
});
$('retryConnection').onclick=()=>dispatchEvent(new Event('online'));
addEventListener('storage',e=>{
  if(e.key===filesKey(chat))renderAttachments();
  if(e.key?.startsWith(queuePrefix) && !e.newValue && e.oldValue){
    const item=JSON.parse(e.oldValue);
    if(item.cancelled && pendingReplies.get(item.chat)?.id===item.id)pendingReplies.delete(item.chat);
  }
  outbox();connection();void flushQueue();
});
try {
  stopping=sessionStorage.getItem('conversation-voice');
  chat=sessionStorage.getItem('conversation-chat') || localStorage.getItem('conversation-chat');
  $('draft').value=localStorage.getItem(draftKey(chat)) || '';
  renderAttachments();connection(); outbox();
} catch { notice(Error('Could not read saved messages on this device.')); }
function workerRequest(worker,type,timeout=35000) {
  return new Promise((resolve,reject)=>{
    const channel=new MessageChannel();
    const timer=setTimeout(()=>{channel.port1.close();reject(Error('App refresh timed out'));},timeout);
    channel.port1.onmessage=event=>{
      clearTimeout(timer);channel.port1.close();
      event.data?.error?reject(Error(event.data.error)):resolve(event.data);
    };
    worker.postMessage({type},[channel.port2]);
  });
}
function resumeRelease() {
  if(pendingRelease)reloadRelease(pendingRelease);
  else if(waitingRelease && releaseSafe())void checkRelease(true);
}
function releaseSafe() {return !voice && !starting && !stopping && !sending && !addingFiles && !choosingModel && !$('pair').open;}
function reloadRelease(revision) {
  pendingRelease=revision;
  if(!releaseSafe())return;
  try {
    if(sessionStorage.getItem('conversation-reloaded-release')===revision){pendingRelease=null;releasePreparing=false;connection();return;}
    saveDraft();
    sessionStorage.setItem('conversation-reloaded-release',revision);
    location.reload();
  } catch {releasePreparing=false;connection();}
}
async function checkRelease(force=false) {
  if(releaseCheck || (!force && Date.now()-releaseChecked<30000))return releaseCheck;
  releaseChecked=Date.now();
  return releaseCheck=(async()=>{
    const response=await fetch('/release.json',{cache:'no-store',signal:AbortSignal.timeout(4000)});
    if(!response.ok)return;
    const latest=await response.json();
    if(typeof latest.revision!=='string' || !Array.isArray(latest.assets))return;
    if(!('serviceWorker' in navigator))return;
    const registration=await navigator.serviceWorker.getRegistration();
    if(!registration?.active)return;
    const installed=await workerRequest(registration.active,'release-status',3000).catch(()=>({}));
    waitingRelease=installed.revision!==latest.revision || !!registration.waiting;
    if(installed.revision!==latest.revision) {
      let timeout;
      try {
        await Promise.race([registration.update(),new Promise((_,reject)=>{timeout=setTimeout(()=>reject(Error('App update timed out')),25000);})]);
      } finally {clearTimeout(timeout);}
      if(registration.installing)await new Promise((resolve,reject)=>{
        const worker=registration.installing;
        const timer=setTimeout(()=>finish(Error('App download timed out')),25000);
        const finish=error=>{clearTimeout(timer);worker.removeEventListener('statechange',changed);error?reject(error):resolve();};
        const changed=()=>{if(worker.state==='installed')finish();else if(worker.state==='redundant')finish(Error('App download incomplete'));};
        worker.addEventListener('statechange',changed);changed();
      });
    } else if(failedRequests>=3 && releaseSafe() && sessionStorage.getItem('conversation-repaired-release')!==latest.revision) {
      await workerRequest(registration.active,'repair-release');
      sessionStorage.setItem('conversation-repaired-release',latest.revision);
      reloadRelease(latest.revision);
      return;
    } else if(installed.complete===false)await enableOffline();
    if(registration.waiting)await workerRequest(registration.waiting,'activate-release',5000);
  })().catch(()=>{}).finally(()=>{releaseCheck=null;});
}
if('serviceWorker' in navigator) {
  let controlled=!!navigator.serviceWorker.controller;
  navigator.serviceWorker.addEventListener('message',event=>{
    if(event.data?.type==='prepare-release') {
      const ready=releaseSafe();
      if(ready){
        releasePreparing=true;connection();clearTimeout(releasePreparationTimer);
        releasePreparationTimer=setTimeout(()=>{releasePreparing=false;connection();},6000);
      }
      event.ports[0]?.postMessage(ready);
    } else if(event.data?.type==='release-deferred') {clearTimeout(releasePreparationTimer);releasePreparing=false;connection();}
  });
  navigator.serviceWorker.addEventListener('controllerchange',async()=>{
    const wasControlled=controlled;controlled=!!navigator.serviceWorker.controller;
    if(!wasControlled || !controlled)return;
    try {reloadRelease((await workerRequest(navigator.serviceWorker.controller,'release-status',3000)).revision);} catch {releasePreparing=false;connection();}
  });
}
async function enableOffline() {
  if(!('serviceWorker' in navigator)) return;
  $('retryOffline').disabled=true;
  try {
    let registration=await navigator.serviceWorker.getRegistration();
    if(!registration?.active)registration=await navigator.serviceWorker.register('/sw.js',{updateViaCache:'none'});
    if(!registration.active)await new Promise((resolve,reject)=>{
      const worker=registration.installing || registration.waiting;
      const timer=setTimeout(()=>finish(Error('Offline installation timed out')),20000);
      const finish=error=>{clearTimeout(timer);worker?.removeEventListener('statechange',changed);error?reject(error):resolve();};
      const changed=()=>{if(worker.state==='activated')finish();else if(worker.state==='redundant')finish(Error('Offline installation failed'));};
      if(!worker){navigator.serviceWorker.ready.then(value=>{registration=value;finish();},finish);return;}
      worker.addEventListener('statechange',changed);changed();
    });
    await new Promise((resolve,reject)=>{
      const channel=new MessageChannel();
      const timer=setTimeout(()=>{channel.port1.close();reject(Error('Offline cache check timed out'));},20000);
      channel.port1.onmessage=event=>{clearTimeout(timer);channel.port1.close();event.data?resolve():reject(Error('Offline cache is incomplete'));};
      registration.active.postMessage('check-offline',[channel.port2]);
    });
    void navigator.storage?.persist?.().catch(()=>{});
    $('offlineNotice').hidden=true;
  }
  catch(e) {
    console.warn('Offline setup failed:',e);
    $('offlineNotice').hidden=false;
    text($('offlineNotice').querySelector('span'),!tunnelOnly && e.name==='SecurityError'
      ? 'Trust your Mac’s certificate to enable offline opening, then retry.'
      : 'Offline opening is unavailable. You can still use Conversations while connected.');
  } finally { $('retryOffline').disabled=false; }
}
addEventListener('phone-connection',event=>{
  $('remoteNotice').textContent=event.detail;
  $('remoteNotice').hidden=!event.detail;
});
addEventListener('phone-route',event=>{route=event.detail;text($('connectionRoute'),connected ? route : 'Reconnecting');});
$('retryOffline').onclick=()=>{void enableOffline().then(()=>checkRelease(true));};
// Give the first chat and sidebar priority over downloading the offline shell.
requestAnimationFrame(()=>requestAnimationFrame(()=>{void enableOffline().then(()=>checkRelease());}));
addEventListener('pageshow',()=>{if(away){away=false;void reconnect();void checkRelease(true);}});
document.addEventListener('visibilitychange',()=>{
  if(!document.hidden && voice) {holdScreen(voice);voice.ctx.resume().catch(()=>{});pump(voice);}
  if(!document.hidden && !away){void checkRelease(true);if(!watch)void reconnect();}
});
// A single subscription follows the selected chat and microphone session.
// Only retry a broken connection. Healthy idle streams send no requests.
let watch, retryTimer, retryDelay=500, away=false;
function unwatch() {
  clearTimeout(retryTimer);retryTimer=null;
  if(!watch)return;
  clearTimeout(watch.timeout);
  watch.controller.abort();
  watch=null;
}
function disconnected() {
  if(retryTimer || away || $('pair').open)return;
  unwatch();
  connected=false;connection();
  if(!navigator.onLine)return;
  retryTimer=setTimeout(reconnect,retryDelay);
  retryDelay=Math.min(15000,retryDelay*2);
}
async function reconnect() {
  unwatch();
  if(away || $('pair').open)return;
  try {await finishStop();await refresh();}
  catch(e){notice(e,true);}
}
function ensureWatch() {
  if(away || !connected || !chat || $('pair').open)return;
  if(watch?.chat===chat && watch.session===voice?.id)return;
  unwatch();
  watch={chat,session:voice?.id,controller:new AbortController()};
  void subscribe(watch);
}
async function changed(stream) {
  if(stream.updating)return;
  stream.updating=true;
  try {
    while(watch===stream && (stream.state || stream.list)) {
      const {state,list:library}=stream;
      if(library && !state)void flushQueue();
      stream.state=stream.list=false;
      await Promise.all([state && refresh(),library && $('chats').open && $('list').children.length<=30 && list(true)]);
    }
  } catch(e){notice(e,true);}
  finally {stream.updating=false;}
}
async function subscribe(stream) {
  const deadline=ms=>{
    clearTimeout(stream.timeout);
    stream.timeout=setTimeout(()=>stream.controller.abort(),ms);
  };
  try {
    deadline(15000);
    const response=await (await transport()).request('/api',{method:'POST',
      headers:{'Content-Type':'application/json',Accept:'application/x-ndjson'},
      body:JSON.stringify({action:'watch',chat:stream.chat,session:stream.session,revision:rendered,orientation:phoneOrientation()}),
      signal:stream.controller.signal});
    if(watch!==stream)return;
    if(response.status===403){requirePair();return;}
    if(!response.ok)throw Error();
    if(response.status===204 || !response.headers.get('Content-Type')?.includes('application/x-ndjson'))return;
    const reader=response.body.getReader(),decoder=new TextDecoder();
    let pending='';
    while(watch===stream) {
      const {done,value}=await reader.read();
      if(watch!==stream)return;
      if(done)throw Error();
      pending+=decoder.decode(value,{stream:true});
      const lines=pending.split('\n');
      pending=lines.pop();
      if(pending.length>8192)throw Error();
      for(const line of lines) {
        if(!line)continue;
        const event=JSON.parse(line);
        deadline(45000);
        if(event.ready) {
          if(retryDelay>500)void checkRelease(true);
          retryDelay=500;
        }
        if(voice && (event.ready || event.audio))wakeVoice();
        stream.state ||= event.state;
        stream.list ||= event.list;
      }
      if(stream.state || stream.list)void changed(stream);
    }
  } catch {
    if(watch!==stream)return;
    network?.networkChanged?.();
    disconnected();
  } finally {clearTimeout(stream.timeout);}
}
addEventListener('phone-lan-ready',()=>{if(watch){unwatch();ensureWatch();}});
async function pairFromLink() {
  if(tunnelOnly){if(location.hash)history.replaceState(null,'',location.pathname+location.search);return;}
  const code=new URLSearchParams(location.hash.slice(1)).get('pair');
  if(code===null)return;
  history.replaceState(null,'',location.pathname+location.search);
  $('chats').close(); $('pair').show();
  await pair(code);
}
addEventListener('hashchange',pairFromLink);
void pairFromLink().then(()=>{
  if(wide.matches && !$('pair').open && !$('list').children.length)void list(true);
  void reconnect();
});
