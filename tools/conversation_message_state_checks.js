// Real assets with held API responses expose composer and response-state races.
async (page,fixture={})=>{
  const origin=new URL(page.url()).origin;
  const context=await page.context().browser().newContext({serviceWorkers:'block',ignoreHTTPSErrors:true,viewport:{width:390,height:844}});
  page=await context.newPage();
  const errors=[],requests=[],chat='10000000-0000-4000-8000-000000000000';
  const messages=[{speaker:'Hey Boss',text:'What would you like to explore?'}];
  const suggestion={id:'suggestion-1',text:'Show me how messages are saved.'};
  let revision=1,active=false,offered=null,approval=null,queue=[],offline=false;
  let holdState,holdSend,holdApproval;
  page.on('pageerror',error=>errors.push(error.message));
  await context.route(origin+'/api',async route=>{
    const p=route.request().postDataJSON();
    if(offline)return route.abort('internetdisconnected');
    if(p.action==='watch')return route.fulfill({status:204});
    const json={status:'ok',chat};
    if(p.action==='list')json.chats=[{id:chat,title:'Message state checks'}];
    if(p.action==='state'){
      if(holdState)await holdState.promise;
      Object.assign(json,{revision,queuedSend:true,serverQueue:true,canSend:true,canCancel:active,turn:'active-turn',
        start:0,end:messages.length,messages,tools:[],visuals:[],queue,queuePaused:false,suggestion:offered,approval,
        voice:{phase:active?'thinking':'idle',message:active?'Thinking':'Ready',detail:'Voice off',approval:!!approval}});
    }
    if(['send','queue','cancel','allow','decline'].includes(p.action))requests.push(p);
    if(p.action==='send' || p.action==='queue'){
      if(holdSend)await holdSend.promise;
      if(p.action==='queue')queue.push({id:p.message,text:p.text});
      else messages.push({speaker:'You',text:p.text});
      revision++;json.accepted=p.message;
    }
    if(p.action==='cancel'){active=false;revision++;}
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
    await draft.fill('');
    await check(()=>$('draft').placeholder===snapshot.suggestion.text,'Clearing the raw draft must restore its suggestion');

    // Save locally before any preflight state or send acknowledgement can return.
    holdState=Promise.withResolvers();holdSend=Promise.withResolvers();
    const preflight=page.waitForRequest(request=>request.url()===origin+'/api' && request.postDataJSON().action==='state' && request.postDataJSON().controlsOnly);
    await send.click();await preflight;
    await check(()=>$('responseStatus').checkVisibility() && $('responseStatus').textContent.trim()==='Sending' && queued().length===1 && $('draft').value==='','Durably saved message must immediately show Sending while state is held');
    await screenshot('sending');
    const submitted=page.waitForRequest(request=>request.url()===origin+'/api' && request.postDataJSON().action==='send');
    holdState.resolve();holdState=null;await submitted;
    await check(()=>$('responseStatus').textContent.trim()==='Sending' && queued().length===1,'Sending must remain visible while acknowledgement is held');
    if(requests.length!==1 || requests[0].action!=='send' || requests[0].text!==suggestion.text || requests[0].chat!==chat)
      throw Error('Idle suggestion must use one send request with its exact text and chat');
    holdState=Promise.withResolvers();
    const confirmation=page.waitForRequest(request=>request.url()===origin+'/api' && request.postDataJSON().action==='state');
    holdSend.resolve();holdSend=null;await confirmation;
    await page.waitForFunction(()=>queued().length===0);
    await check(()=>$('responseStatus').checkVisibility() && $('responseStatus').textContent.trim()==='Sending','Acknowledgement must not erase Sending before refreshed state arrives');
    active=true;holdState.resolve();holdState=null;
    await page.waitForFunction(()=>$('responseStatus').textContent.trim()==='Thinking');
    await check(()=>$('send').ariaLabel==='Stop reply' && !$('send').disabled && !$('draft').placeholder,'Confirmed active response with empty draft must show Stop and consume the suggestion');
    await screenshot('thinking');

    await draft.press('Enter');await update();
    if(requests.length!==1)throw Error('Empty Enter stopped the active response or repeated its suggestion');
    await draft.fill('   ');await draft.press('Enter');await update();
    if(requests.length!==1)throw Error('Whitespace Enter stopped the active response');
    await draft.fill('Run this after the reply');
    await check(()=>$('send').ariaLabel==='Queue message after this reply' && !$('send').disabled && $('responseStatus').textContent.trim()==='Thinking','Typed draft during a response must show Queue while retaining Thinking');
    await screenshot('queue');
    await draft.evaluate(element=>{
      for(const options of [{isComposing:true},{keyCode:229},{repeat:true},{shiftKey:true}])
        element.dispatchEvent(new KeyboardEvent('keydown',{key:'Enter',bubbles:true,cancelable:true,...options}));
    });
    await update();
    if(requests.length!==1 || await draft.inputValue()!=='Run this after the reply')throw Error('Guarded Enter queued or cleared the active draft');
    await draft.press('Enter');
    await page.waitForFunction(()=>snapshot.queue?.length===1 && queued().length===0);
    if(requests.length!==2 || requests[1].action!=='queue' || requests[1].text!=='Run this after the reply' || requests[1].chat!==chat || !requests[1].message)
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
    const idleSend=page.waitForRequest(request=>request.url()===origin+'/api' && request.postDataJSON().action==='send');
    await draft.press('Enter');
    const idleRequest=(await idleSend).postDataJSON();
    await page.waitForFunction(()=>queued().length===0 && snapshot.messages?.at(-1)?.text==='Start another response');
    if(idleRequest.text!=='Start another response' || idleRequest.chat!==chat)throw Error('Idle Enter must send the exact typed message in its chat');
    offline=true;
    await page.evaluate(()=>dispatchEvent(new Event('offline')));
    await draft.fill('Keep this message while offline');await send.click();
    await check(()=>$('responseStatus').checkVisibility() && $('responseStatus').textContent.trim()==='Saved offline' && queued().length===1 && queued()[0].text==='Keep this message while offline' && queued()[0].chat===chat,'Offline submission must show Saved offline and retain the exact message for its chat');
    await page.reload();
    await page.waitForFunction(()=>$('responseStatus').textContent.trim()==='Saved offline');
    await check(()=>queued().length===1 && queued()[0].text==='Keep this message while offline','Reload lost the saved offline message');
    if(requests.filter(p=>p.action==='send' || p.action==='queue').length!==3)throw Error('Offline submission unexpectedly reached the API');
    if(errors.length)throw Error(errors.join('\n'));
    return 'Message state: raw-empty suggestions, durable Sending and acknowledgement gap, Thinking, Queue/Stop, guarded Enter, delayed approval and Saved offline passed';
  } finally {
    holdState?.resolve();holdSend?.resolve();holdApproval?.resolve();await context.close();
  }
}
