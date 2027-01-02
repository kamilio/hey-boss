// Real app, isolated storage and a routed Mac API with controlled race boundaries.
async (page, fixture) => {
  const origin=new URL(page.url()).origin;
  const context=await page.context().browser().newContext({serviceWorkers:'block',viewport:{width:390,height:844}});
  page=await context.newPage();
  const first='10000000-0000-4000-8000-000000000000',second='20000000-0000-4000-8000-000000000000';
  const deleted='90000000-0000-4000-8000-000000000000';
  const gate=()=>{let resolve;const promise=new Promise(done=>resolve=done);return {promise,resolve};};
  const requests=[],remote=new Map(),cancelReplies=new Map();
  let offline=false,offlineTab,loseReply=false,busy=true,oldControls=false,heldSend,heldOpen,heldState,heldAction,revision=1;
  await context.route(origin+'/api',async route=>{
    const p=route.request().postDataJSON(),result={status:'ok'},target=p.chat || first;
    requests.push(p);
    if(offline || route.request().frame().page()===offlineTab)return route.abort();
    if(p.action==='watch')return route.fulfill({status:204});
    if(p.action==='list')result.chats=[{id:first,title:'First chat'},{id:second,title:'Second chat'}];
    if(p.action==='open') {
      if(heldOpen){heldOpen.entered.resolve();await heldOpen.release.promise;}
      result.chat=target;
    }
    if(p.action==='state') {
      if(target===second && heldState){heldState.entered.resolve();await heldState.release.promise;}
      Object.assign(result,{chat:target,queuedSend:true,serverQueue:true,canSend:true,canCancel:busy,
        turn:target,queue:[...remote.values()].filter(item=>item.chat===target),queuePaused:oldControls,
        approval:oldControls?{id:'approval-a',text:'Approve the first chat action?'}:null,
        voice:{phase:busy?'thinking':'idle',detail:'Ready'},start:0,end:0,revision,
        messages:[],tools:[],visuals:[],heading:target===first?'First chat':'Second chat'});
    }
    if(p.action==='send' || p.action==='queue') {
      if(busy)remote.set(p.message,{id:p.message,chat:target,text:p.text});
      revision++;
      result.accepted=p.message;
      if(heldSend){heldSend.entered.resolve();await heldSend.release.promise;}
      if(loseReply){loseReply=false;offline=true;return route.abort();}
    }
    if(p.action==='cancel_queued') {
      if(target===deleted)return route.fulfill({json:{status:'error',error:'Chat not found.'}});
      if(cancelReplies.has(p.message))return route.fulfill({json:cancelReplies.get(p.message)});
      Object.assign(result,{chat:target,cancelled:true});
      remote.delete(p.message);revision++;
    }
    if(p.action===heldAction?.action) {
      const action=heldAction;action.entered.resolve();await action.release.promise;
      Object.assign(result,action.reply);
    }
    await route.fulfill({json:result});
  });
  const send=async text=>{await page.locator('#draft').fill(text);await page.locator('#send').click();};
  const cancel=text=>page.locator('#outbox article').filter({hasText:text}).getByRole('button',{name:'Cancel queued message'}).click();
  const sends=()=>requests.filter(p=>p.action==='send' || p.action==='queue');
  let other;
  try {
    await page.goto(origin);await page.waitForFunction(()=>connected && snapshot?.serverQueue);

    // Accepted remotely, acknowledgement lost, then cancelled while disconnected.
    loseReply=true;await send('Cancel the accepted message');
    await page.waitForFunction(()=>connected===false && !sending);
    const lost=sends().at(-1);
    if(!lost || !remote.has(lost.message))throw Error('Lost-ack fixture never accepted the message');
    await cancel('Cancel the accepted message');
    await page.waitForFunction(id=>{
      const saved=queuedItem(id);
      return saved?.cancelled===true && saved.attempted===true;
    },lost.message);
    await page.reload({waitUntil:'domcontentloaded'});
    if(!await page.evaluate(id=>{
      const saved=queuedItem(id);
      return saved?.cancelled===true && saved.attempted===true;
    },lost.message))throw Error('Reload lost durable cancellation after a lost acknowledgement');
    offline=false;await page.evaluate(()=>refresh());
    await page.waitForFunction(id=>!queuedItem(id) && !sending,lost.message);
    const cancellation=requests.filter(p=>p.action==='cancel_queued' && p.message===lost.message);
    if(remote.has(lost.message) || sends().filter(p=>p.message===lost.message).length!==1 || !cancellation.length || cancellation.some(p=>p.chat!==first))
      throw Error('Reconnect resent a cancelled message or failed to cancel it in its original chat');

    // A stale sender can mark its retained base record after another tab saves cancellation.
    offline=true;await page.evaluate(()=>refresh().catch(()=>{}));
    await send('Cancellation survives a stale sender write');
    const stale=await page.evaluate(()=>{
      const retained=queued()[0];
      localStorage.setItem(queuePrefix+retained.id+':cancel',JSON.stringify({...retained,cancelled:true}));
      localStorage.setItem(queuePrefix+retained.id,JSON.stringify({...retained,attempted:true}));
      return retained;
    });
    remote.set(stale.id,{id:stale.id,chat:stale.chat,text:stale.text});
    await page.reload({waitUntil:'domcontentloaded'});
    if(!await page.evaluate(id=>queuedItem(id)?.cancelled===true && queuedItem(id).attempted===true,stale.id))
      throw Error('Stale sender write erased cancellation or its attempted state after reload');
    offline=false;await page.evaluate(()=>refresh());
    await page.waitForFunction(id=>!queuedItem(id) && !sending,stale.id);
    if(remote.has(stale.id) || sends().some(p=>p.message===stale.id) || !requests.some(p=>p.action==='cancel_queued' && p.message===stale.id && p.chat===first))
      throw Error('Stale sender write prevented remote cancellation or resurrected its payload');

    // One deleted chat cannot block the outbox for healthy conversations.
    offline=true;await page.evaluate(()=>refresh().catch(()=>{}));
    const deletedMessage=await page.evaluate(deleted=>{
      const item={id:crypto.randomUUID(),chat:deleted,text:'Cancellation for a deleted chat',created:1,cancelled:true,attempted:true};
      localStorage.setItem(queuePrefix+item.id+':cancel',JSON.stringify(item));outbox();return item.id;
    },deleted);
    await send('Healthy chat still drains');
    offline=false;await page.evaluate(()=>refresh());
    await page.waitForFunction(id=>!sending && queued().length===1 && queued()[0].id===id && queued()[0].error==='Chat not found.',deletedMessage);
    await page.evaluate(()=>flushQueue());
    if(!await page.evaluate(id=>{
      const saved=queuedItem(id);
      return saved?.cancelled===true && saved.attempted===true && saved.error==='Chat not found.';
    },deletedMessage) || sends().filter(p=>p.text==='Healthy chat still drains' && p.chat===first).length!==1 ||
      requests.filter(p=>p.action==='cancel_queued' && p.message===deletedMessage).length!==1)
      throw Error('Deleted-chat cancellation lost its error/intent, retried continuously, or blocked a healthy chat');
    await page.evaluate(id=>{localStorage.removeItem(queuePrefix+id+':cancel');outbox();},deletedMessage);
    remote.clear();revision++;await page.evaluate(()=>refresh());

    // The second row is cancelled while the first request holds the drain lock.
    offline=true;await page.evaluate(()=>refresh().catch(()=>{}));
    await send('Held first message');await send('Never send the second message');
    heldSend={entered:gate(),release:gate()};offline=false;
    await page.evaluate(()=>refresh());await heldSend.entered.promise;
    await cancel('Never send the second message');
    await page.waitForFunction(()=>!queued().some(item=>item.text==='Never send the second message' && !item.cancelled));
    heldSend.release.resolve();heldSend=null;
    await page.waitForFunction(()=>!sending && queued().length===0);
    await page.evaluate(()=>flushQueue());
    if(sends().some(p=>p.text==='Never send the second message'))throw Error('Drain sent its stale copy of a cancelled second item');
    remote.clear();busy=false;revision++;await page.evaluate(()=>refresh());

    // Cleanup failure after an accepted attachment send cannot recreate the outbox item.
    await page.locator('#filePicker').setInputFiles({name:'accepted.txt',mimeType:'text/plain',buffer:Buffer.from('Already accepted')});
    await page.waitForFunction(()=>!addingFiles && draftFiles(chat).length===1);
    await page.evaluate(()=>{
      window.deleteAttempts=0;
      IDBObjectStore.prototype.delete=function(){window.deleteAttempts++;throw new DOMException('Injected delete failure','UnknownError');};
    });
    const beforeAck=sends().length;
    await send('Accepted despite cleanup failure');
    await page.waitForFunction(()=>!sending && window.deleteAttempts>0);
    if(await page.evaluate(()=>queued().length))throw Error('IndexedDB cleanup failure resurrected an acknowledged message');
    await page.reload();await page.waitForFunction(()=>connected && !sending);
    await page.evaluate(()=>flushQueue());
    if(sends().length!==beforeAck+1 || await page.evaluate(()=>queued().length))throw Error('Reload resent an acknowledged message after cleanup failed');

    // The originating tab must clear Sending when another tab cancels its held send.
    other=await context.newPage();await other.goto(origin);
    await other.waitForFunction(id=>connected && chat===id,first);
    heldSend={entered:gate(),release:gate()};
    await send('Cancel this from the other tab');await heldSend.entered.promise;
    const crossTab=sends().at(-1);
    if(!await page.evaluate(id=>pendingReplies.get(chat)?.id===id && $('responseStatus').textContent==='Sending',crossTab.message))
      throw Error('Cross-tab fixture did not hold the originating tab in Sending');
    await other.locator('#outbox article').filter({hasText:crossTab.text}).getByRole('button',{name:'Cancel queued message'}).click();
    await page.waitForFunction(id=>queuedItem(id)?.cancelled===true,crossTab.message);
    heldSend.release.resolve();heldSend=null;
    await page.waitForFunction(id=>!sending && !queuedItem(id),crossTab.message);
    await Promise.all([page.evaluate(()=>refresh()),other.evaluate(()=>refresh())]);
    if(!await page.evaluate(()=>!pendingReplies.has(chat) && $('responseStatus').hidden && snapshot.voice.phase==='idle') ||
      sends().filter(p=>p.message===crossTab.message).length!==1 ||
      !requests.some(p=>p.action==='cancel_queued' && p.message===crossTab.message && p.chat===first))
      throw Error('Cross-tab cancellation left the originating idle chat stuck in Sending');

    // When the other tab drains, its storage deletion must clear the origin's marker too.
    offlineTab=page;await page.evaluate(()=>refresh().catch(()=>{}));
    heldSend={entered:gate(),release:gate()};
    await send('The other tab drains and cancels');await heldSend.entered.promise;
    const otherDrain=sends().at(-1);
    if(!await other.evaluate(()=>sending) || !await page.evaluate(id=>pendingReplies.get(chat)?.id===id,otherDrain.message))
      throw Error('Shared-drain fixture did not preserve the offline origin marker');
    await other.locator('#outbox article').filter({hasText:otherDrain.text}).getByRole('button',{name:'Cancel queued message'}).click();
    await page.waitForFunction(id=>queuedItem(id)?.cancelled===true,otherDrain.message);
    heldSend.release.resolve();heldSend=null;
    await page.waitForFunction(id=>!queuedItem(id) && !pendingReplies.has(chat),otherDrain.message);
    await other.waitForFunction(()=>!sending);
    offlineTab=null;await page.evaluate(()=>refresh());
    if(!await page.evaluate(()=>$('responseStatus').hidden && snapshot.voice.phase==='idle') || sends().filter(p=>p.message===otherDrain.message).length!==1)
      throw Error('Cancellation confirmed in another tab left a stale Sending marker after reconnect');
    await other.close();other=null;

    // Opening uncached B leaves A's controls mounted while B's state is in flight.
    busy=true;oldControls=true;
    remote.set('30000000-0000-4000-8000-000000000000',{id:'30000000-0000-4000-8000-000000000000',chat:first,text:'First chat queued item'});
    revision++;await page.evaluate(()=>refresh());
    await page.evaluate(()=>{
      window.oldControls=['send','resumeQueue','allow','decline'].map(id=>$(id)).filter(el=>el.getClientRects().length && !el.disabled);
      if(!window.oldControls.length)throw Error('No old controls to exercise');
    });
    await page.locator('#draft').fill('Keep the first draft while opening');
    heldOpen={entered:gate(),release:gate()};heldState={entered:gate(),release:gate()};
    await page.evaluate(id=>{window.switchDone=switchConversation('open',{chat:id});},second);
    await heldOpen.entered.promise;
    if(!await page.evaluate(()=>pendingSelection && chat===snapshot.chat))throw Error('Open fixture did not hold a pending selection');
    await page.locator('#draft').press('Enter');
    if(!await page.evaluate(()=>$('draft').value==='Keep the first draft while opening' && !queued().length && localStorage.getItem(draftKey(chat))===$('draft').value))
      throw Error('Enter submitted or discarded the draft while chat selection was pending');
    heldOpen.release.resolve();heldOpen=null;
    await heldState.entered.promise;
    const beforeControls=requests.length;
    await page.evaluate(()=>{for(const control of window.oldControls)control.click();});
    await page.evaluate(()=>api('race_barrier'));
    const mutations=new Set(['cancel','cancel_queued','resume_queue','allow','decline','send','queue']);
    if(requests.slice(beforeControls).some(p=>mutations.has(p.action)))throw Error('Old conversation controls acted while the new chat state was pending');
    if(!await page.evaluate(()=>!pendingSelection && chat!==snapshot.chat))throw Error('State fixture did not hold mismatched chat controls');
    await page.locator('#draft').fill('Keep the second draft until state arrives');
    await page.locator('#draft').press('Enter');
    if(!await page.evaluate(()=>$('draft').value==='Keep the second draft until state arrives' && !queued().length && localStorage.getItem(draftKey(chat))===$('draft').value))
      throw Error('Enter submitted or discarded the draft while the chat snapshot was stale');
    await page.screenshot({path:process.cwd()+'/artifacts/message-state/'+fixture.browser+'-race-pending-chat.png'});
    heldState.release.resolve();heldState=null;
    await page.evaluate(()=>window.switchDone);
    await page.waitForFunction(id=>chat===id && snapshot?.chat===id,second);
    if(await page.locator('#draft').inputValue()!=='Keep the second draft until state arrives' || sends().some(p=>p.text.startsWith('Keep the ')))
      throw Error('Deferred chat state lost a retained draft or later submitted it');
    await page.locator('#draft').fill('');
    oldControls=false;busy=false;remote.clear();revision++;await page.evaluate(()=>refresh());

    // A stale unbound cancellation must inherit the chat chosen by actual Send here.
    const unbound=await page.evaluate(()=>{
      const item={id:crypto.randomUUID(),chat:null,text:'Bind here, then cancel the stale unbound copy',created:Date.now()};
      localStorage.setItem(queuePrefix+item.id,JSON.stringify(item));outbox();return item;
    });
    heldSend={entered:gate(),release:gate()};
    await page.getByRole('button',{name:'Send here',exact:true}).click();await heldSend.entered.promise;
    if(!await page.evaluate(({id,target})=>queuedItem(id)?.chat===target && pendingReplies.get(target)?.id===id,{id:unbound.id,target:second}))
      throw Error('Send here did not bind the unassigned item before its held acknowledgement');
    await page.evaluate(item=>{
      localStorage.setItem(queuePrefix+item.id+':cancel',JSON.stringify({...item,cancelled:true}));
    },unbound);
    heldSend.release.resolve();heldSend=null;
    await page.waitForFunction(id=>!queuedItem(id) && !sending,unbound.id);
    await page.evaluate(()=>refresh());
    const boundCancellation=requests.filter(p=>p.action==='cancel_queued' && p.message===unbound.id);
    if(!boundCancellation.length || boundCancellation.some(p=>p.chat!==second) ||
      sends().filter(p=>p.message===unbound.id && p.chat===second).length!==1 ||
      !await page.evaluate(()=>!pendingReplies.has(chat) && $('responseStatus').hidden))
      throw Error('Stale unbound cancellation used the default chat or left Send here pending');

    // An attempted item with no recoverable chat must retain its error, never cancel the default chat.
    const unknown=await page.evaluate(()=>{
      const item={id:crypto.randomUUID(),chat:null,text:'Unknown original chat',created:Date.now(),attempted:true,cancelled:true};
      localStorage.setItem(queuePrefix+item.id+':cancel',JSON.stringify(item));return item.id;
    });
    await page.evaluate(()=>flushQueue());
    await page.reload();await page.waitForFunction(()=>connected && !sending);
    if(!await page.evaluate(id=>{
      const item=queuedItem(id);
      return item?.cancelled===true && item.attempted===true && item.chat==null && /original chat/i.test(item.error);
    },unknown) || requests.some(p=>p.action==='cancel_queued' && p.message===unknown))
      throw Error('Unknown-chat cancellation lost its intent/error or issued a default-chat cancellation');
    await page.evaluate(id=>{localStorage.removeItem(queuePrefix+id+':cancel');outbox();connection();},unknown);

    // A cancellation needs a receipt for this chat; malformed receipts wait for explicit Retry.
    for(const reply of [{},{status:'ok'},{status:'ok',chat:first,cancelled:true}]) {
      const item=await page.evaluate(()=>{
        const item={id:crypto.randomUUID(),chat,text:'Retry unconfirmed cancellation',created:Date.now(),attempted:true,cancelled:true};
        localStorage.setItem(queuePrefix+item.id+':cancel',JSON.stringify(item));outbox();return item;
      });
      remote.set(item.id,item);cancelReplies.set(item.id,reply);
      await page.evaluate(()=>flushQueue());
      await page.evaluate(async()=>{await refresh();await flushQueue();});
      if(!await page.evaluate(id=>{
        const saved=queuedItem(id);
        return !!localStorage.getItem(queuePrefix+id+':cancel') && saved?.cancelled && saved.attempted && !!saved.error;
      },item.id) || requests.filter(p=>p.action==='cancel_queued' && p.message===item.id).length!==1)
        throw Error('Unconfirmed cancellation lost its intent/error or automatically retried');
      cancelReplies.delete(item.id);
      await page.locator('#outbox article').filter({hasText:item.text}).getByRole('button',{name:'Retry',exact:true}).click();
      await page.waitForFunction(id=>!queuedItem(id) && !sending,item.id);
      if(remote.has(item.id) || requests.filter(p=>p.action==='cancel_queued' && p.message===item.id && p.chat===second).length!==2)
        throw Error('Explicit Retry did not confirm and clear the saved cancellation');
    }
    const started=await page.evaluate(()=>{
      const item={id:crypto.randomUUID(),chat,text:'Already started elsewhere',created:Date.now(),attempted:true,cancelled:true};
      localStorage.setItem(queuePrefix+item.id+':cancel',JSON.stringify(item));return item.id;
    });
    cancelReplies.set(started,{status:'ok',chat:second,cancelled:false});
    await page.evaluate(()=>flushQueue());
    if(await page.evaluate(id=>!!queuedItem(id),started) || !/already started/i.test(await page.locator('#notice').textContent()))
      throw Error('A matching already-started receipt did not clear intent and explain the result');
    cancelReplies.delete(started);

    // Late Stop/Allow success-with-stale or error replies belong to the original selection.
    for(const action of ['cancel','allow'])for(const reply of [{stale:true},{status:'error',error:'The old action failed'}]) {
      busy=true;oldControls=action==='allow';revision++;
      await page.evaluate(id=>switchConversation('open',{chat:id}),first);
      await page.locator('#draft').fill('');
      heldAction={action,reply,entered:gate(),release:gate()};
      await page.locator(action==='cancel'?'#send':'#allow').click();await heldAction.entered.promise;
      const request=requests.filter(p=>p.action===action).at(-1);
      if(request.chat!==first || (action==='cancel'?request.message!==first:request.text!=='approval-a'))
        throw Error('Delayed action did not capture the first chat turn/approval');
      busy=false;oldControls=false;revision++;
      await page.evaluate(id=>switchConversation('open',{chat:id}),second);
      const current=await page.evaluate(()=>{
        notice(Error('Keep the second chat notice'));
        return {notice:$('notice').textContent,status:$('responseStatus').textContent,refresh:refreshCount};
      });
      const reads=requests.filter(p=>p.action==='state' && p.chat===second).length;
      heldAction.release.resolve();heldAction=null;
      await page.waitForFunction(()=>!cancelling && !deciding);
      if(!await page.evaluate(current=>$('notice').textContent===current.notice && $('responseStatus').textContent===current.status && refreshCount===current.refresh,current) ||
        requests.filter(p=>p.action==='state' && p.chat===second).length!==reads)
        throw Error('A delayed '+action+' reply changed or refreshed the newly selected chat');
    }
    await page.evaluate(()=>$('notice').textContent='');

    // A held read makes the 3+3 imports overlap across tabs sharing one draft.
    other=await context.newPage();await other.goto(origin);
    await other.waitForFunction(id=>connected && chat===id,second);
    await page.evaluate(()=>{
      const files=[1,2,3].map(i=>new File(['one'],'first-'+i+'.txt',{type:'text/plain'}));
      const read=files[0].arrayBuffer.bind(files[0]);
      files[0].arrayBuffer=async()=>{window.importWaiting=true;await new Promise(resolve=>window.releaseImport=resolve);return read();};
      window.importDone=addFiles(files);
    });
    await page.waitForFunction(()=>window.importWaiting);
    await other.evaluate(()=>{window.importDone=addFiles([1,2,3].map(i=>new File(['two'],'second-'+i+'.txt',{type:'text/plain'})));});
    await page.evaluate(()=>window.releaseImport());
    await Promise.all([page.evaluate(()=>window.importDone),other.evaluate(()=>window.importDone)]);
    const imported=await page.evaluate(()=>draftFiles(chat));
    const errors=await Promise.all([page.locator('#notice').textContent(),other.locator('#notice').textContent()]);
    if(imported.length<3 || imported.length>5 || new Set(imported.map(file=>file.id)).size!==imported.length || !errors.some(error=>/five|\b5\b/i.test(error)))
      throw Error('Concurrent imports exceeded five files or silently rejected files: '+JSON.stringify({count:imported.length,errors}));
    if(JSON.stringify(await other.evaluate(()=>draftFiles(chat)))!==JSON.stringify(imported))throw Error('Tabs disagree about their shared attachment draft');
    await other.close();other=null;
    await page.evaluate(async()=>{
      for(const file of draftFiles(chat))await fileStore('delete',file.id);
      localStorage.removeItem(filesKey(chat));renderAttachments();$('notice').textContent='';
    });

    // Metadata can become current only after an asynchronous file read, despite an earlier capacity check.
    await page.evaluate(()=>{
      const file=new File(['overflow'],'overflow.txt',{type:'text/plain'}),read=file.arrayBuffer.bind(file);
      window.importWaiting=false;
      file.arrayBuffer=async()=>{window.importWaiting=true;await new Promise(resolve=>window.releaseImport=resolve);return read();};
      window.importDone=addFiles([file]);
    });
    await page.waitForFunction(()=>window.importWaiting);
    await page.evaluate(()=>{
      const files=Array.from({length:5},(_,i)=>({id:crypto.randomUUID(),name:'existing-'+i+'.txt',type:'text/plain',size:1}));
      localStorage.setItem(filesKey(chat),JSON.stringify(files));
    });
    await page.evaluate(async()=>{window.releaseImport();await window.importDone;});
    if(!await page.evaluate(async()=>draftFiles(chat).length===5 && !draftFiles(chat).some(file=>file.name==='overflow.txt') &&
      !(await fileStore('getAll')).some(file=>file.name==='overflow.txt') && /five|\b5\b/i.test($('notice').textContent)))
      throw Error('Metadata updated during file read exceeded the cap or leaked the rejected file');
    await page.evaluate(()=>{localStorage.removeItem(filesKey(chat));renderAttachments();$('notice').textContent='';});

    // Paste and drop during a held import must explain that the files were rejected.
    await page.evaluate(()=>{
      const file=new File(['held'],'held.txt',{type:'text/plain'}),read=file.arrayBuffer.bind(file);
      window.importWaiting=false;
      file.arrayBuffer=async()=>{window.importWaiting=true;await new Promise(resolve=>window.releaseImport=resolve);return read();};
      window.importDone=addFiles([file]);
    });
    await page.waitForFunction(()=>window.importWaiting && addingFiles);
    for(const type of ['paste','drop']) {
      const prevented=await page.evaluate(type=>{
        $('notice').textContent='';
        const event=new Event(type,{bubbles:true,cancelable:true});
        Object.defineProperty(event,type==='paste'?'clipboardData':'dataTransfer',{value:{files:[new File(['busy'],type+'.txt',{type:'text/plain'})]}});
        $('composer').dispatchEvent(event);
        return event.defaultPrevented;
      },type);
      if(!prevented)throw Error('Busy '+type+' did not intercept the attachment event');
      await page.waitForFunction(()=>/wait|adding|finish|busy|progress|import/i.test($('notice').textContent));
    }
    await page.screenshot({path:process.cwd()+'/artifacts/message-state/'+fixture.browser+'-race-busy-import.png'});
    await page.evaluate(async()=>{window.releaseImport();await window.importDone;});
    if((await page.evaluate(()=>draftFiles(chat).map(file=>file.name))).join()!=='held.txt')throw Error('Busy paste/drop silently imported rejected files');
    return 'Race checks passed: durable cancellation and receipt validation, stale sender writes, deleted/unknown-chat isolation, Send here cancellation, cancellation during drain, cross-tab cancellation status, acknowledged cleanup failure, stale chat controls/Enter/action replies, shared import limit, changing import metadata and busy paste/drop feedback';
  } finally {
    heldSend?.release.resolve();heldOpen?.release.resolve();heldState?.release.resolve();heldAction?.release.resolve();
    await context.close();
  }
}
