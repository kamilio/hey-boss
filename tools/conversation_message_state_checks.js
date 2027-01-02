// Real assets with held API responses expose composer and response-state races.
async (page,fixture={})=>{
  const origin=new URL(page.url()).origin;
  const context=await page.context().browser().newContext({serviceWorkers:'block',ignoreHTTPSErrors:true,viewport:{width:390,height:844}});
  page=await context.newPage();
  const errors=[],requests=[],chat='10000000-0000-4000-8000-000000000000';
  const messages=[{speaker:'Hey Boss',text:'What would you like to explore?'}];
  const suggestion={id:'suggestion-1',text:'Show me how messages are saved.'};
  let revision=1,active=false,paused=false,compact=false,offered=null,approval=null,queue=[],offline=false,badAcknowledgement=null;
  let holdState,holdSend,holdApproval,holdCancel;
  page.on('pageerror',error=>errors.push(error.message));
  await context.route(origin+'/api',async route=>{
    const p=route.request().postDataJSON();
    if(offline)return route.abort('internetdisconnected');
    if(p.action==='watch')return route.fulfill({status:204});
    const json={status:'ok',chat};
    if(p.action==='list')json.chats=[{id:chat,title:'Message state checks'}];
    if(p.action==='state'){
      if(holdState)await holdState.promise;
      Object.assign(json,{revision,queuedSend:true,serverQueue:true,canSend:!paused,canCancel:active,turn:active?'active-turn':'',paused,
        start:0,end:messages.length,messages,tools:[],visuals:[],queue,queuePaused:false,suggestion:offered,approval,
        voice:{phase:paused?'paused':active?'thinking':'idle',message:paused?'Paused':active?'Thinking':'Ready',detail:'Voice off',approval:!!approval}});
      if(compact && p.revision===revision)for(const key of ['messages','tools','visuals'])delete json[key];
    }
    if(['send','queue','cancel','allow','decline'].includes(p.action))requests.push(p);
    if(p.action==='send' || p.action==='queue'){
      if(holdSend)await holdSend.promise;
      if(badAcknowledgement)return route.fulfill({json:{...json,...(badAcknowledgement==='wrong'?{accepted:'20000000-0000-4000-8000-000000000000'}:{})}});
      if(!messages.some(message=>message.phoneID?.toLowerCase()===p.message) && !queue.some(message=>message.id.toLowerCase()===p.message)) {
        if(p.action==='queue' && active)queue.push({id:p.message,text:p.text});
        else messages.push({speaker:'You',text:p.text,phoneID:p.message});
      }
      revision++;json.accepted=p.message;
    }
    if(p.action==='cancel'){if(holdCancel)await holdCancel.promise;active=false;revision++;}
    if(p.action==='allow' || p.action==='decline'){
      if(holdApproval)await holdApproval.promise;
      approval=null;revision++;
    }
    await route.fulfill({json});
  });
  const check=async(condition,message)=>{if(!await page.evaluate(condition))throw Error(message);};
  const update=async()=>{revision++;await page.evaluate(()=>refresh());};
  const screenshot=async name=>{
    if(fixture.screenshots)await page.screenshot({path:fixture.screenshots+'/'+(fixture.browser || 'browser')+'-message-state-'+name+'.png'});
  };
  try {
    await page.goto(origin);
    await page.waitForFunction(()=>snapshot?.chat && connected);
    const draft=page.locator('#draft'),send=page.locator('#send');
    await check(()=>$('send').disabled && $('send').ariaLabel==='Send message','Idle empty composer must show disabled Send');
    await check(()=>!$('responseStatus').checkVisibility() || !$('responseStatus').textContent.trim(),'Idle conversation must not show a response in progress');
    await check(()=>!document.querySelector('#cancel')?.checkVisibility(),'Stop must share the primary button rather than appear as another composer control');
    offered=suggestion;await update();
    await check(()=>$('draft').value==='' && $('draft').placeholder===snapshot.suggestion.text && !$('send').disabled,'Suggestion must remain a placeholder in an empty draft');
    await screenshot('idle');
    await draft.fill(' ');
    await check(()=>$('draft').placeholder==='' && $('send').disabled,'Whitespace draft must hide the suggestion without making a payload');
    await draft.press('Enter');await update();
    if(requests.length)throw Error('Whitespace Enter submitted the hidden suggestion');
    await draft.fill('My own question');
    await check(()=>$('draft').placeholder==='' && $('send').ariaLabel==='Send message' && !$('send').disabled,'Typed text must replace the suggestion with ordinary Send');
    // Composition, Safari's keyCode 229, held Enter, and Shift+Enter must not submit.
    await draft.evaluate(element=>{
      for(const options of [{isComposing:true},{keyCode:229},{repeat:true},{shiftKey:true}])
        element.dispatchEvent(new KeyboardEvent('keydown',{key:'Enter',bubbles:true,cancelable:true,...options}));
    });
    await check(()=>$('draft').value==='My own question' && queued().length===0,'IME, repeated Enter or Shift+Enter submitted a draft');
    await update();
    if(requests.length)throw Error('Guarded Enter reached the API');
    await page.evaluate(()=>{
      const setItem=Storage.prototype.setItem;
      Storage.prototype.setItem=function(key,value){
        if(key.startsWith('conversation-send:'))throw new DOMException('Storage full','QuotaExceededError');
        return setItem.call(this,key,value);
      };
      try {$('composer').requestSubmit();}finally{Storage.prototype.setItem=setItem;}
    });
    await check(()=>$('draft').value==='My own question' && queued().length===0 && $('responseStatus').textContent.trim()!=='Sending','Failed durable save must retain the draft and never claim Sending');
    await draft.fill('');
    await check(()=>$('draft').placeholder===snapshot.suggestion.text,'Clearing the raw draft must restore its suggestion');

    // Save locally before any preflight state or send acknowledgement can return.
    holdState=Promise.withResolvers();holdSend=Promise.withResolvers();
    const preflight=page.waitForRequest(request=>request.url()===origin+'/api' && request.postDataJSON().action==='state' && request.postDataJSON().controlsOnly);
    await send.click();await preflight;
    await check(()=>$('responseStatus').checkVisibility() && $('responseStatus').textContent.trim()==='Sending' && queued().length===1 && $('draft').value==='' && $('send').disabled,'Durably saved message must immediately show Sending and disable the empty primary while state is held');
    await check(()=>$('responseStatus').getBoundingClientRect().top>=$('outbox').getBoundingClientRect().bottom,'Sending must appear below its pending user row');
    await screenshot('sending');
    const submitted=page.waitForRequest(request=>request.url()===origin+'/api' && ['send','queue'].includes(request.postDataJSON().action));
    holdState.resolve();holdState=null;await submitted;
    await check(()=>$('responseStatus').textContent.trim()==='Sending' && queued().length===1,'Sending must remain visible while acknowledgement is held');
    await draft.fill('A draft for the next response');
    await check(()=>!$('send').disabled && $('responseStatus').textContent.trim()==='Sending','Waiting for acknowledgement must allow another payload without losing Sending');
    await draft.fill('');
    await check(()=>$('send').disabled,'Clearing the next draft must disable the primary until an active turn is confirmed');
    if(requests.length!==1 || requests[0].action!=='queue' || requests[0].text!==suggestion.text || requests[0].chat!==chat)
      throw Error('Idle suggestion must use one queue request with its exact text and chat');
    holdState=Promise.withResolvers();
    const confirmation=page.waitForRequest(request=>request.url()===origin+'/api' && request.postDataJSON().action==='state');
    holdSend.resolve();holdSend=null;await confirmation;
    await page.waitForFunction(()=>queued().length===0);
    await check(()=>$('responseStatus').checkVisibility() && $('responseStatus').textContent.trim()==='Sending','Acknowledgement must not erase Sending before refreshed state arrives');
    active=true;holdState.resolve();holdState=null;
    await page.waitForFunction(()=>$('responseStatus').textContent.trim()==='Thinking');
    await check(()=>$('send').ariaLabel==='Stop reply' && !$('send').disabled && !$('draft').placeholder,'Confirmed active response with empty draft must show Stop and consume the suggestion');
    if(await page.getByRole('button',{name:'Stop reply',exact:true}).count()!==1 || await page.locator('#responseStop').isVisible())throw Error('Empty active composer must expose only the primary Stop');
    await screenshot('thinking');

    await draft.press('Enter');await update();
    if(requests.length!==1)throw Error('Empty Enter stopped the active response or repeated its suggestion');
    await draft.fill('   ');await draft.press('Enter');await update();
    if(requests.length!==1)throw Error('Whitespace Enter stopped the active response');
    await draft.fill('Run this after the reply');
    await check(()=>$('send').ariaLabel==='Queue message after this reply' && !$('send').disabled && $('responseStatus').textContent.trim()==='Thinking','Typed draft during a response must show Queue while retaining Thinking');
    if(await page.getByRole('button',{name:'Stop reply',exact:true}).count()!==1 || !await page.locator('#responseStop').isVisible())throw Error('Active draft must expose one Stop inside the response status while primary stays Queue');
    await screenshot('queue');
    await draft.evaluate(element=>{
      for(const options of [{isComposing:true},{keyCode:229},{repeat:true},{shiftKey:true}])
        element.dispatchEvent(new KeyboardEvent('keydown',{key:'Enter',bubbles:true,cancelable:true,...options}));
    });
    await update();
    if(requests.length!==1 || await draft.inputValue()!=='Run this after the reply')throw Error('Guarded Enter queued or cleared the active draft');
    await draft.press('Enter');
    await page.waitForFunction(()=>snapshot.queue?.length===1 && queued().length===0);
    if(requests.length!==2 || requests[1].action!=='queue' || requests[1].text!=='Run this after the reply' || requests[1].chat!==chat || !requests[1].message || requests[1].message===requests[0].message)
      throw Error('Active draft must use exactly one queue action with its own message ID and chat');
    await check(()=>$('send').ariaLabel==='Stop reply' && $('draft').value==='','Queueing must restore Stop for the active response');
    await send.click();
    await page.waitForFunction(()=>snapshot.canCancel===false);
    if(requests.length!==3 || requests[2].action!=='cancel' || requests[2].message!=='active-turn')throw Error('Explicit Stop must cancel the confirmed turn exactly once');

    queue=[];offered=null;active=true;approval={id:'approval-1',text:'Allow reading the local project?'};await update();
    await page.locator('#approval').waitFor({state:'visible'});
    holdApproval=Promise.withResolvers();
    const allowed=page.waitForRequest(request=>request.url()===origin+'/api' && request.postDataJSON().action==='allow');
    await page.locator('#allow').click();await allowed;
    await check(()=>$('allow').disabled && $('decline').disabled,'Both approval controls must disable during a delayed Allow');
    await update();
    await check(()=>$('allow').disabled && $('decline').disabled,'Polling must not re-enable pending approval controls');
    await screenshot('approval');
    await page.evaluate(()=>{$('allow').click();$('decline').click();});
    if(requests.filter(p=>p.action==='allow' || p.action==='decline').length!==1)throw Error('Pending approval sent a duplicate or contradictory decision');
    if(requests.at(-1).text!=='approval-1')throw Error('Allow targeted the wrong approval');
    holdApproval.resolve();holdApproval=null;
    await page.locator('#approval').waitFor({state:'hidden'});
    approval={id:'approval-2',text:'Allow another local read?'};await update();
    await check(()=>!$('allow').disabled && !$('decline').disabled,'A later approval must restore both controls');

    approval=null;active=false;await update();
    await draft.fill('Start another response');
    await check(()=>$('send').ariaLabel==='Send message' && !$('send').disabled,'Idle typed payload must restore Send');
    const idleSend=page.waitForRequest(request=>request.url()===origin+'/api' && ['send','queue'].includes(request.postDataJSON().action));
    await draft.press('Enter');
    const idleRequest=(await idleSend).postDataJSON();
    await page.waitForFunction(()=>queued().length===0 && snapshot.messages?.at(-1)?.text==='Start another response');
    if(idleRequest.action!=='queue' || idleRequest.text!=='Start another response' || idleRequest.chat!==chat)throw Error('Idle Enter must use queue with the exact typed message in its chat');

    // A completed turn can be observed before its submission acknowledgement.
    holdSend=Promise.withResolvers();
    await draft.fill('Completed before acknowledgement');
    const earlyMessage=page.waitForRequest(request=>request.url()===origin+'/api' && request.postDataJSON().action==='queue');
    await send.click();const completed=(await earlyMessage).postDataJSON();
    messages.push({speaker:'You',text:completed.text,phoneID:completed.message.toUpperCase()});await update();
    if(await page.locator('#messages article.user, #outbox article.user').filter({hasText:completed.text}).count()!==1)throw Error('Observed phoneID duplicated the pending user row before acknowledgement');
    if(!await page.evaluate(id=>queued().some(item=>item.id===id),completed.message))throw Error('Observed phoneID removed the durable retry record before acknowledgement');
    await check(()=>!$('responseStatus').checkVisibility() && !snapshot.canCancel && !snapshot.turn,'A matching completed empty turn must clear progress even while acknowledgement is held');
    compact=true;await page.evaluate(()=>refresh());
    await check(()=>!snapshot.messages && !$('responseStatus').checkVisibility(),'Unchanged controls-only state revived progress after a completed turn');
    if(await page.locator('#messages article.user, #outbox article.user').filter({hasText:completed.text}).count()!==1 || !await page.evaluate(id=>queued().some(item=>item.id===id),completed.message))
      throw Error('Controls-only state must use cached phoneIDs without reviving a local bubble or discarding its retry record');
    holdSend.resolve();holdSend=null;await page.waitForFunction(()=>queued().length===0);
    if(await page.locator('#messages article.user, #outbox article.user').filter({hasText:completed.text}).count()!==1)throw Error('Acknowledgement duplicated the previously observed completed message');

    active=true;await update();holdSend=Promise.withResolvers();
    await draft.fill('Observed queue before acknowledgement');
    const earlyQueue=page.waitForRequest(request=>request.url()===origin+'/api' && request.postDataJSON().action==='queue');
    await send.click();const queuedRequest=(await earlyQueue).postDataJSON();
    queue.push({id:queuedRequest.message.toUpperCase(),text:queuedRequest.text});await update();
    if(await page.locator('#messages article.user, #outbox article.user').filter({hasText:queuedRequest.text}).count()!==1 || !await page.evaluate(id=>queued().some(item=>item.id===id),queuedRequest.message))
      throw Error('Observed remote queue ID must share one user row while retaining its durable retry record');
    await page.evaluate(()=>refresh());
    if(await page.locator('#messages article.user, #outbox article.user').filter({hasText:queuedRequest.text}).count()!==1)throw Error('Controls-only state duplicated the observed remote queue row');
    holdSend.resolve();holdSend=null;await page.waitForFunction(()=>queued().length===0);

    await draft.fill('Keep this draft when stopping');
    await check(()=>$('send').ariaLabel==='Queue message after this reply' && $('responseStop').checkVisibility(),'Active typed draft must retain Queue and expose its response Stop');
    if(await page.getByRole('button',{name:'Stop reply',exact:true}).count()!==1)throw Error('Typed draft exposed more than one Stop');
    const responseStop=await page.locator('#responseStop').elementHandle();
    await page.getByRole('button',{name:'Maximize conversation',exact:true}).click();
    await check(()=>!$('presentation').hidden && $('responseStop').parentElement===$('presentationStatus') && $('responseStop').checkVisibility() && $('send').ariaLabel==='Queue message after this reply','Maximized active draft must move its Stop into presentation status and retain Queue');
    if(!await responseStop.evaluate(element=>element===document.getElementById('responseStop')) || await page.getByRole('button',{name:'Stop reply',exact:true}).count()!==1)throw Error('Maximizing must move the same Stop button without duplicating it');
    await draft.evaluate(element=>{
      for(const options of [{isComposing:true},{keyCode:229}])
        element.dispatchEvent(new KeyboardEvent('keydown',{key:'Escape',bubbles:true,cancelable:true,...options}));
    });
    await check(()=>!$('presentation').hidden && $('draft').value==='Keep this draft when stopping','IME Escape must retain the maximized view and draft');
    await screenshot('maximized');
    await draft.press('Escape');
    await page.waitForFunction(()=>$('presentation').hidden && !document.fullscreenElement);
    await check(()=>$('responseStop').parentElement===$('responseStatus') && $('draft').value==='Keep this draft when stopping','Normal Escape must restore timeline Stop without changing the draft');
    await page.getByRole('button',{name:'Maximize conversation',exact:true}).click();
    holdCancel=Promise.withResolvers();
    const stopped=page.waitForRequest(request=>request.url()===origin+'/api' && request.postDataJSON().action==='cancel');
    await page.locator('#responseStop').click();const stopRequest=(await stopped).postDataJSON();
    await check(()=>$('responseStop').disabled && $('draft').value==='Keep this draft when stopping','Pending response Stop must disable itself and preserve the draft');
    await draft.fill('');
    await check(()=>$('send').ariaLabel==='Stop reply' && $('send').disabled && !$('responseStop').checkVisibility(),'Clearing a draft during Stop must leave one disabled primary Stop');
    await draft.fill('Keep this draft when stopping');
    holdCancel.resolve();holdCancel=null;await page.waitForFunction(()=>!snapshot.canCancel);
    if(stopRequest.chat!==chat || stopRequest.message!=='active-turn' || await draft.inputValue()!=='Keep this draft when stopping')throw Error('Response Stop must target its confirmed chat/turn and preserve the draft');
    await check(()=>!$('presentation').hidden && !$('responseStop').checkVisibility(),'Completing Stop must preserve maximized view and remove its inactive Stop');
    await draft.press('Escape');await responseStop.dispose();
    await draft.fill('');queue=[];paused=true;await update();
    await check(()=>snapshot.canCancel===false && snapshot.canSend===false && $('send').disabled && $('send').ariaLabel!=='Stop reply' && !$('responseStop').checkVisibility(),'Paused locked state must never expose an enabled Stop');
    const beforeLocked=requests.length;
    await page.evaluate(()=>{$('send').click();$('responseStop').click();});await draft.press('Enter');await update();
    if(requests.length!==beforeLocked)throw Error('Paused locked state issued a stop or empty submission');
    paused=false;await update();

    for(const acknowledgement of ['missing','wrong']) {
      badAcknowledgement=acknowledgement;
      const text='Retry the '+acknowledgement+' acknowledgement',beforeRetry=requests.length;
      await draft.fill(text);await send.click();
      const row=page.locator('#outbox article').filter({hasText:text});
      await row.getByRole('button',{name:'Retry',exact:true}).waitFor();
      const attempt=requests.at(-1);
      if(requests.length!==beforeRetry+1 || attempt.action!=='queue' || attempt.text!==text)throw Error(acknowledgement+' acknowledgement did not make exactly one submission');
      if(!await page.evaluate(({id,text})=>{
        const item=queued().find(item=>item.id===id);
        return item?.text===text && item.chat===chat && item.error==='Delivery was not confirmed. Retry this saved message.' && $('responseStatus').textContent.trim()==='Message not sent';
      },{id:attempt.message,text}))throw Error(acknowledgement+' acknowledgement lost its payload, message ID or saved delivery error');
      await update();
      if(requests.length!==beforeRetry+1 || !await row.getByRole('button',{name:'Retry',exact:true}).isVisible())throw Error(acknowledgement+' acknowledgement retried without an explicit Retry');
      badAcknowledgement=null;
      await row.getByRole('button',{name:'Retry',exact:true}).click();
      await page.waitForFunction(text=>queued().length===0 && snapshot.messages?.at(-1)?.text===text,text);
      const retry=requests.at(-1);
      if(requests.length!==beforeRetry+2 || retry.message!==attempt.message || retry.chat!==attempt.chat || retry.text!==attempt.text || JSON.stringify(retry.files)!==JSON.stringify(attempt.files))
        throw Error(acknowledgement+' acknowledgement Retry must resend the same message ID, chat and payload exactly once');
    }
    offline=true;
    await page.evaluate(()=>dispatchEvent(new Event('offline')));
    await draft.fill('Keep this message while offline');await send.click();
    await check(()=>$('responseStatus').checkVisibility() && $('responseStatus').textContent.trim()==='Saved offline' && queued().length===1 && queued()[0].text==='Keep this message while offline' && queued()[0].chat===chat,'Offline submission must show Saved offline and retain the exact message for its chat');
    await page.reload();
    await page.waitForFunction(()=>$('responseStatus').textContent.trim()==='Saved offline');
    await check(()=>queued().length===1 && queued()[0].text==='Keep this message while offline','Reload lost the saved offline message');
    if(requests.filter(p=>p.action==='send' || p.action==='queue').length!==9)throw Error('Offline submission unexpectedly reached the API');
    if(errors.length)throw Error(errors.join('\n'));
    return 'Message state: raw-empty suggestions, durable Sending, state-before-ack deduplication, cached controls, completed empty turn, maximized Stop with preserved draft, guarded Enter/Escape, malformed acknowledgement Retry, locked pause, delayed approval and Saved offline passed';
  } finally {
    holdState?.resolve();holdSend?.resolve();holdApproval?.resolve();holdCancel?.resolve();await context.close();
  }
}
