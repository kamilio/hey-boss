// Real rendering with delayed local API replies; no provider or live chats.
async page=>{
  const origin=new URL(page.url()).origin,context=await page.context().browser().newContext({serviceWorkers:'block',ignoreHTTPSErrors:true,viewport:{width:1440,height:900}});
  page=await context.newPage();
  const first='10000000-0000-4000-8000-000000000000',second='20000000-0000-4000-8000-000000000000';
  const ids=[first,second,...Array.from({length:10},(_,i)=>'30000000-0000-4000-8000-'+String(i).padStart(12,'0'))];
  const messages=new Map(ids.map((id,index)=>[id,Array.from({length:30},(_,i)=>({speaker:i%2?'Hey Boss':'You',text:'Chat '+index+' message '+i+'\nDetails for this conversation.\nMore details to keep the timeline scrollable.'}))]));
  const requests=[],sends=[];let selected=first,offline=false,authorized=true,holdOpen,releaseOpen,holdState=false,releaseState;
  await page.route(origin+'/api',async route=>{
    const p=route.request().postDataJSON();requests.push(p);
    if(!authorized)return route.fulfill({status:403,body:''});
    if(offline)return route.fulfill({status:503,body:''});
    const result={status:'ok'},chat=p.chat || selected;
    if(p.action==='list')result.chats=ids.map((id,i)=>({id,title:'Chat '+i}));
    if(p.action==='open'){
      if(holdOpen===chat){holdOpen=null;await new Promise(resolve=>releaseOpen=resolve);}
      selected=chat;result.chat=chat;
    }
    if(p.action==='state'){
      Object.assign(result,{chat,queuedSend:true,canSend:true,voice:{phase:'idle',detail:'Ready'},start:0,end:messages.get(chat).length,revision:messages.get(chat).length});
      if(p.revision!==result.revision)Object.assign(result,{messages:messages.get(chat),tools:['Running','Failed','Interrupted'].map(state=>({at:0,label:'Saved task',state,detail:'Earlier activity'})),visuals:[]});
      if(holdState){holdState=false;await new Promise(resolve=>releaseState=resolve);}
    }
    if(p.action==='send'){sends.push(p);messages.get(chat).push({speaker:'You',text:p.text});result.accepted=p.message;}
    await route.fulfill({json:result});
  });
  const switchTo=id=>page.evaluate(id=>switchConversation('open',{chat:id}),id);
  const waitHeld=async type=>{
    for(let i=0;i<500 && !(type==='open'?releaseOpen:releaseState);i++)await page.waitForTimeout(10);
    if(!(type==='open'?releaseOpen:releaseState))throw Error('Expected delayed '+type+' request');
  };
  try {
    await page.goto(origin);await page.waitForFunction(()=>snapshot?.canSend && $('list').children.length===12);
    await page.getByRole('textbox',{name:'Message'}).fill('Draft A');
    const scroll=await page.locator('#timeline').evaluate(el=>{el.scrollTop=180;return el.scrollTop;});
    await switchTo(second);await page.getByRole('textbox',{name:'Message'}).fill('Draft B');
    holdOpen=first;
    const cached=await page.evaluate(id=>{
      $('draft').focus();const start=performance.now();void switchConversation('open',{chat:id}).catch(()=>{});
      return {elapsed:performance.now()-start,chat,snapshot:snapshot.chat,draft:$('draft').value,scroll:$('timeline').scrollTop,focused:document.activeElement===$('draft'),canSend:snapshot.canSend,queuedSend:snapshot.queuedSend,tools:$('messages').textContent};
    },first);
    if(cached.elapsed>=100 || cached.chat!==first || cached.snapshot!==first || cached.draft!=='Draft A' || cached.scroll!==scroll || !cached.focused || cached.canSend || cached.queuedSend || cached.tools.includes('Running') || !['Last seen running','Failed','Interrupted'].every(state=>cached.tools.includes(state)))
      throw Error('Cached selection was delayed, live, misidentified, or lost draft/focus/scroll: '+JSON.stringify(cached));
    await waitHeld('open');
    await page.evaluate(id=>{void switchConversation('open',{chat:id}).catch(()=>{});},second);
    await page.getByRole('textbox',{name:'Message'}).fill('Draft B while waiting');
    releaseOpen();releaseOpen=null;
    await page.waitForFunction(id=>!pendingSelection && snapshot.chat===id && snapshot.canSend,second);
    if(selected!==second || await page.getByRole('textbox',{name:'Message'}).inputValue()!=='Draft B while waiting')throw Error('A late open response replaced the newer selection or draft');
    if(!await page.evaluate(()=>$('messages').textContent.includes('Saved task · Running') && !$('messages').textContent.includes('Last seen running')))
      throw Error('Matching revision left a cached tool status in the live transcript');
    holdState=true;await page.evaluate(()=>{window.oldStateFinished=false;void refresh().catch(()=>{}).finally(()=>window.oldStateFinished=true);});await waitHeld('state');
    await switchTo(first);releaseState();releaseState=null;
    await page.waitForFunction(()=>window.oldStateFinished);
    if(await page.evaluate(()=>chat)!==first)throw Error('An old state response replaced the cached selection');
    offline=true;await page.evaluate(()=>dispatchEvent(new Event('offline')));
    const writes=requests.filter(p=>!['state','list'].includes(p.action)).length;
    await page.getByRole('button',{name:'Chat 1',exact:true}).click();
    await page.waitForFunction(id=>chat===id && !pendingSelection,second);
    await page.getByRole('textbox',{name:'Message'}).fill('Offline message for B');
    await page.getByRole('button',{name:'Send message'}).click();
    if(!await page.evaluate(id=>queued().length===1 && queued()[0].chat===id && $('messages').textContent.includes('Chat 1 message'),second) || requests.filter(p=>!['state','list'].includes(p.action)).length!==writes)
      throw Error('Offline cached navigation wrote to the network or misdirected its queued message');
    offline=false;await page.evaluate(()=>refresh());
    await page.waitForFunction(()=>!queued().length);
    if(sends.length!==1 || sends[0].chat!==second || sends[0].text!=='Offline message for B')throw Error('Reconnect duplicated or redirected the offline send');
    authorized=false;await page.evaluate(()=>refresh().catch(()=>{}));
    if(!await page.evaluate(()=>chatCache.size===0 && $('pair').open && $('history').disabled))throw Error('Revoked credentials retained a navigable chat cache');
    authorized=true;await page.evaluate(()=>{$('pair').close();});await page.evaluate(()=>refresh());
    for(const id of ids.slice(2))await switchTo(id);
    if(!await page.evaluate(first=>chatCache.size===8 && !chatCache.has(first) && localStorage.getItem('conversation-draft:'+first)==='Draft A',first))
      throw Error('Visited-chat cache grew without a bound or eviction removed a draft');
    return 'Cached chats passed: instant content, bounded visits, delayed open/state races, focus/scroll/drafts, offline no writes, exactly-once recovery and revoked credentials';
  } finally {releaseOpen?.();releaseState?.();await context.close();}
}
