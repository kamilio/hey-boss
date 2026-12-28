// Run with WebKit. All state and mutations stay inside this fixture.
async page => {
  const origin = await page.evaluate(()=>location.origin);
  // These fixtures intercept app scripts/API calls; a live worker would bypass them.
  const context=await page.context().browser().newContext({serviceWorkers:'block',ignoreHTTPSErrors:true,viewport:{width:390,height:844}});
  page=await context.newPage();
  try {
  // Playwright's route.fulfill cannot stream a response body. Keep the watch
  // open in the page; ordinary API calls still use the network fixture.
  await page.addInitScript(()=>{
    const fetch=window.fetch;
    window.fetch=async (url,init)=>{
      if(url!=='/api' || !init?.body || JSON.parse(init.body).action!=='watch')return fetch(url,init);
      let push;
      const abort=()=>{if(window.pushChange===push)window.pushChange=null;};
      return new Response(new ReadableStream({
        start(controller){
          window.pushChange=push=event=>controller.enqueue(new TextEncoder().encode(JSON.stringify(event)+'\n'));
          init.signal?.addEventListener('abort',()=>{abort();controller.error(init.signal.reason);},{once:true});
          pushChange({status:'ok',ready:true});
        },
        cancel:abort
      }),{headers:{'Content-Type':'application/x-ndjson'}});
    };
  });
  const notify=async(event={state:true})=>{
    await page.waitForFunction(()=>typeof window.pushChange==='function');
    await page.evaluate(event=>pushChange(event),event);
  };
  const chatA = '10000000-0000-4000-8000-000000000000', chatB = '20000000-0000-4000-8000-000000000000';
  let chat = chatA, failed = false, denySend = true, sends = 0, revision = 1, states = 0, lists = 0;
  const messages = new Map([[chatA, []], [chatB, []]]);
  const tools=[], visuals=[];
  const requestedImages=[];
  let sendAccepted, delayedReply;
  await page.route(origin+'/api', async route => {
    const p = route.request().postDataJSON(), r = {status:'ok'};
    if (p.action === 'state') {
      states++;
      if (failed) return route.fulfill({status:503,body:''});
      if(p.chat && !messages.has(p.chat))return route.fulfill({json:{status:'error',error:'Chat not found.'}});
      const end=Math.min(p.before ?? Infinity,messages.get(chat).length), start=Math.max(0,end-50);
      Object.assign(r,{chat,queuedSend:true,canSend:true,voice:{phase:'idle',detail:'Voice off'},start,end,revision});
      if (p.revision!==revision || p.chat!==chat)
        Object.assign(r,{heading:'Start a conversation',messages:messages.get(chat).slice(start,end),tools,visuals});
    } else if (p.action === 'image') {
      requestedImages.push(p.media);
      if(!p.preferSVG)throw Error('Browser requested redundant diagram rasterization');
      const image=await page.request.get(origin+'/brand.png');
      r.png=(await image.body()).toString('base64');
      r.svg=await page.evaluate(svg=>btoa(svg),'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 800 600"><rect x="40" y="40" width="720" height="520" fill="#40b9aa"/><text x="80" y="300" font-size="48">Phone diagram</text></svg>');
    } else if (p.action === 'send') {
      if (denySend) return route.fulfill({json:{status:'error',error:'Wait for the current turn to finish.'}});
      messages.get(chat).push({speaker:'You',text:p.text}); revision++; sends++; r.accepted=p.message;
      if (delayedReply) { sendAccepted(); await delayedReply; }
    } else if (p.action === 'open') { chat=p.chat; revision++; }
    else if (p.action === 'list') {
      lists++;
      await page.waitForTimeout(250);
      Object.assign(r,{chats:[{id:chatA,title:'First chat'},{id:chatB,title:'Second chat'}]});
    }
    return route.fulfill({json:r});
  });
  await page.goto(origin);
  const field=page.getByRole('textbox',{name:'Message'}), notice=page.locator('#notice');
  await page.getByRole('heading',{name:'Start a conversation'}).waitFor();
  await page.getByRole('button',{name:'Chats',exact:true}).dblclick();
  await page.getByRole('dialog',{name:'Chats'}).waitFor();
  if(lists!==1) throw Error('Double-tapping Chats requested the same page twice');
  await page.getByRole('button',{name:'Done'}).click();
  await field.fill('Keep this draft.');
  const open = async title => {
    await page.getByRole('button',{name:'Chats',exact:true}).click();
    await page.getByRole('button',{name:title,exact:true}).click();
    await page.waitForFunction(()=>!document.querySelector('#chats').open);
  };
  await open('Second chat');
  await page.waitForFunction(()=>document.querySelector('#draft').value==='');
  await field.fill('Another draft.');
  await open('First chat');
  await page.waitForFunction(()=>document.querySelector('#draft').value==='Keep this draft.');
  await page.getByRole('button',{name:'Send message'}).click();
  await notice.getByText('Wait for the current turn to finish.').waitFor();
  if(await page.locator('#outbox').getByText('Keep this draft.',{exact:true}).count()!==1) throw Error('Rejected send discarded the queued message');
  denySend=false;
  await page.locator('#outbox').getByRole('button',{name:'Retry',exact:true}).click();
  await page.getByRole('article',{name:'You'}).getByText('Keep this draft.').waitFor();
  if(sends!==1 || await field.inputValue()!=='') throw Error('Retry did not send the draft exactly once');
  let release;
  delayedReply=new Promise(resolve=>release=resolve);
  const accepted=new Promise(resolve=>sendAccepted=resolve);
  await field.fill('Another draft.'); await page.getByRole('button',{name:'Send message'}).click(); await accepted;
  chat=chatB; revision++; await notify();
  await page.waitForFunction(id=>snapshot.chat===id,chatB);
  release(); await page.waitForFunction(()=>!document.querySelector('#send').disabled);
  if(await field.inputValue()!=='Another draft.') throw Error('Send acknowledgment erased the other chat’s draft');
  await open('First chat'); await page.waitForFunction(id=>snapshot.chat===id,chatA);
  if(await field.inputValue()!=='') throw Error('Returning to the original chat restored an already sent draft');
  await field.focus(); await page.keyboard.insertText('First line\nSecond line');
  await field.press('Shift+Enter'); await page.keyboard.insertText('Third line');
  const multiline='First line\nSecond line\nThird line';
  if(await field.inputValue()!==multiline) throw Error('Paste or Shift+Return lost a line break');
  await field.press('Enter'); await page.waitForFunction(()=>!document.querySelector('#draft').value && !document.querySelector('#outbox').children.length);
  if(messages.get(chat).at(-1).text!==multiline || sends!==3) throw Error('Return did not send the multiline message once: '+JSON.stringify({sends,last:messages.get(chat).at(-1),expected:multiline}));
  failed=true; await notify(); await page.locator('#connection').getByText('Offline',{exact:false}).waitFor();
  await field.fill('Offline draft.');
  failed=false; await page.evaluate(()=>dispatchEvent(new Event('online')));
  await page.locator('#connection').waitFor({state:'hidden',timeout:6000});
  if(await field.inputValue()!=='Offline draft.') throw Error('Reconnect discarded the draft');
  // A live region should announce a change, not every duplicate notification.
  await page.evaluate(()=>{
    window.statusWrites=0;
    new MutationObserver(()=>window.statusWrites++).observe(document.querySelector('#status'),{childList:true,characterData:true,subtree:true});
  });
  const baseline=states;
  await page.waitForTimeout(1800);
  if(states!==baseline)throw Error('Idle chat refreshed without a notification');
  for(let i=0;i<2;i++){
    const state=page.waitForResponse(r=>r.url()===origin+'/api' && r.request().postDataJSON().action==='state');
    await notify();await state;
  }
  await page.evaluate(()=>new Promise(requestAnimationFrame));
  if(await page.evaluate(()=>window.statusWrites)!==0) throw Error('Unchanged status was repeatedly announced');
  await page.setViewportSize({width:320,height:568});
  messages.get(chat).push({speaker:'Hey Boss',html:'<table><tr>'+'<th>Column</th>'.repeat(20)+'</tr></table>'});
  revision++; await notify();
  await page.getByRole('table').waitFor();
  const fits=await page.evaluate(()=>{
    const timeline=document.querySelector('#timeline'), table=timeline.querySelector('table');
    return timeline.scrollWidth===timeline.clientWidth && table.scrollWidth>table.clientWidth;
  });
  if(!fits) throw Error('Wide Markdown table scrolls the whole conversation sideways');
  const at=messages.get(chat).length;
  tools.push({at,label:'Tool output',state:'Running',detail:'Progress'});
  visuals.push({at,id:'preview',title:'Show preview'}); revision++; await notify();
  await page.getByText('Tool output · Running').click();
  await page.getByRole('img',{name:'Show preview'}).waitFor();
  await page.getByRole('button',{name:'Open image: Show preview'}).click();
  await page.getByRole('dialog',{name:'Show preview'}).waitFor();
  await page.waitForFunction(()=>document.querySelector('#visualImage').complete && document.querySelector('#visualImage').naturalWidth>0);
  await page.getByRole('button',{name:'Zoom in',exact:true}).click();
  await page.getByRole('button',{name:'Zoom in',exact:true}).click();
  if(!await page.evaluate(()=>zoom>1 && document.querySelector('#visualImage').src.startsWith('data:image/svg+xml')))
    throw Error('Diagram viewer did not zoom the original vector image');
  const stage=await page.locator('#visualStage').boundingBox();
  const beforePan=await page.locator('#visualStage').evaluate(el=>el.scrollLeft);
  await page.mouse.move(stage.x+stage.width*.7,stage.y+stage.height/2);await page.mouse.down();
  await page.mouse.move(stage.x+stage.width*.4,stage.y+stage.height/2,{steps:5});await page.mouse.up();
  if(await page.locator('#visualStage').evaluate(el=>el.scrollLeft)<=beforePan)throw Error('Zoomed diagram did not pan: '+JSON.stringify(await page.evaluate(beforePan=>({beforePan,zoom,left:$('visualStage').scrollLeft,width:$('visualStage').clientWidth,scrollWidth:$('visualStage').scrollWidth,image:$('visualImage').getBoundingClientRect().width,touches:touches.size}),beforePan)));
  await page.getByRole('button',{name:'Close image'}).click();
  await page.locator('#messages summary').focus();
  tools[0].state='Completed';
  tools.push({at,label:'Check the build',state:'Completed',detail:'OK'},{at,label:'Read logs',state:'Failed',detail:'Unavailable'}); messages.get(chat).push({speaker:'Hey Boss',html:'<p>Next paragraph</p>'}); revision++; await notify();
  await page.getByText('Next paragraph').waitFor();
  for(const title of ['Tool output · Completed','Check the build · Completed','Read logs · Failed'])
    await page.getByText(title,{exact:true}).waitFor();
  if(!await page.evaluate(()=>document.querySelector('#messages details').open && !!document.querySelector('#messages img') &&
      document.activeElement===document.querySelector('#messages summary'))) throw Error('Transcript updates closed open content or displaced keyboard focus');
  messages.get(chat).push(...Array.from({length:80},(_,i)=>({speaker:'You',text:'Message '+i}))); revision++;
  visuals.push({at:messages.get(chat).length-48,id:'older',title:'Older diagram'}); await notify();
  await page.waitForFunction(r=>rendered===r,revision);
  if(requestedImages.includes('older'))throw Error('Opening the latest messages loaded an offscreen diagram');
  await page.getByText('Older diagram',{exact:true}).scrollIntoViewIfNeeded();
  await page.getByRole('img',{name:'Older diagram'}).waitFor();
  await page.getByRole('button',{name:'Earlier messages'}).click();
  await page.getByRole('button',{name:'Back to latest'}).waitFor();
  const position=await page.locator('#timeline').evaluate(el=>{el.scrollTop=160;return el.scrollTop;});
  if(position===0) throw Error('History fixture did not scroll');
  messages.get(chat).push({speaker:'You',text:'New message while reading history'}); revision++; await notify();
  await page.waitForFunction(r=>rendered===r,revision);
  if(await page.locator('#timeline').evaluate(el=>el.scrollTop)!==position) throw Error('A new message moved the reader within earlier history');
  const missing='30000000-0000-4000-8000-000000000000', unsent='40000000-0000-4000-8000-000000000000', sent=sends;
  await page.evaluate(({missing,unsent})=>{
    sessionStorage.setItem('conversation-chat',missing);localStorage.setItem('conversation-chat',missing);
    localStorage.setItem('conversation-draft:'+missing,'Keep the missing chat draft.');
    localStorage.setItem('conversation-send:'+unsent,JSON.stringify({id:unsent,chat:missing,text:'Keep this queued in the missing chat.',created:1}));
  },{missing,unsent});
  await page.reload();
  await page.waitForFunction(id=>snapshot?.chat===id && connected,chat);
  if(!await page.evaluate(({missing,unsent})=>
    localStorage.getItem('conversation-draft:'+missing)==='Keep the missing chat draft.' &&
    JSON.parse(localStorage.getItem('conversation-send:'+unsent)).chat===missing &&
    $('draft').value!=='Keep the missing chat draft.' && !$('history').disabled && !$('talk').disabled,{missing,unsent}) || sends!==sent)
    throw Error('Missing chat recovery lost its draft, redirected queued text, or left navigation disconnected');
  return 'Conversations recovery checks passed';
  } finally { await context.close(); }
}
