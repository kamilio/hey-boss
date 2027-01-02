// Real Web Audio output; no microphone permission or capture is allowed.
async (page) => {
  const origin=await page.evaluate(()=>location.origin);
  let chat='10000000-0000-4000-8000-000000000000',session=null,generation=0,frames=0,revision=0;
  const messages=[{speaker:'Hey Boss',text:'Old history must stay silent.'}],requests=[];
  let lost=false,loseSend=false;
  const accepted=new Set();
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
          push({status:'ok',ready:true});
        }, cancel:abort
      }),{headers:{'Content-Type':'application/x-ndjson'}});
    };
    window.microphoneRequests=0;
    navigator.mediaDevices.getUserMedia=async()=>{window.microphoneRequests++;throw Error('Unexpected microphone request');};
  });
  await page.route(origin+'/api',async route=>{
    const p=route.request().postDataJSON();requests.push(p);
    const r={status:'ok'};
    if(p.action==='list')r.chats=[{id:chat,title:'Spoken replies'}];
    if(p.action==='start') {
      if(!p.playbackOnly || p.duplex)throw Error('Expected output-only start');
      session=p.session;generation++;frames=0;r.playbackOnly=true;r.chat=chat;
    }
    if(p.action==='stop' && p.session===session){session=null;frames=0;}
    if(p.action==='send') {
      if(!accepted.has(p.message)) {
        accepted.add(p.message);messages.push({speaker:'You',text:p.text,phoneID:p.message},{speaker:'Hey Boss',text:'A new answer.'});revision++;
        if(p.speakReply && p.session===session){frames=24000;generation++;}
      }
      if(loseSend && !lost){lost=true;return route.abort();}
      r.accepted=p.message;
    }
    if(p.action==='state')Object.assign(r,{chat,mine:!!session && p.session===session,playbackOnly:!!session,supportsSpokenReplies:true,
      voice:{phase:frames?'speaking':'idle',message:frames?'Speaking':'Ready',microphone:false},
      canSend:true,queuedSend:true,canPause:!!frames,canCancel:!!frames,turn:chat,queue:[],
      start:0,end:messages.length,revision,messages,tools:[],visuals:[],passage:frames?'A new answer.':'',spoken:0});
    if(p.action==='exchange') {
      if(p.pcm || p.input)throw Error('Playback-only session sent microphone data');
      if(p.session!==session)return route.fulfill({json:{status:'error',error:'Voice session ended.'}});
      Object.assign(r,{generation,paused:false});
      if(frames) {
        const offset=p.generation===generation?p.received || 0:0;
        if(offset<frames)Object.assign(r,{rate:24000,offset,pcm:Buffer.alloc(Math.min(frames-offset,12000)*2).toString('base64')});
        if(p.generation===generation && p.played>=frames)frames=0;
      }
    }
    await route.fulfill({json:r});
    if(p.action==='send')await page.evaluate(()=>window.pushChange?.({state:true,audio:true}));
  });
  await page.reload();await page.waitForFunction(()=>connected===true);
  const toggle=page.getByRole('button',{name:'Speak replies',exact:true});
  if(await toggle.getAttribute('aria-pressed')!=='false')throw Error('Speech must default off');
  const submit=async text=>{await page.getByRole('textbox',{name:'Message',exact:true}).fill(text);await page.getByRole('button',{name:'Send message',exact:true}).click();};
  await submit('Silent typed send');await page.waitForFunction(()=>queued().length===0);
  if(requests.some(p=>p.action==='start') || requests.find(p=>p.action==='send').speakReply)throw Error('Default send started speech');
  await toggle.click();await page.waitForFunction(()=>voice?.playbackOnly===true);
  if(frames)throw Error('Enabling speech replayed history');
  if(await page.locator('#mute').isVisible() || await page.locator('#interrupt').isVisible() || await page.locator('#end').isVisible())throw Error('Playback-only exposes microphone controls');
  await submit('Spoken typed send');await page.waitForFunction(()=>queued().length===0);
  await page.waitForFunction(()=>voice.played>0);
  if(!requests.find(p=>p.action==='send' && p.text==='Spoken typed send').speakReply)throw Error('Typed send omitted speech opt-in');
  loseSend=true;
  await submit('Lost receipt');await page.waitForFunction(()=>queued().length===0,{},{timeout:20000});
  if(requests.filter(p=>p.action==='send' && p.text==='Lost receipt').length<2 || messages.filter(m=>m.text==='Lost receipt').length!==1)throw Error('Lost receipt did not retry exactly once logically');
  await toggle.click();await page.waitForFunction(()=>voice===null && starting===null);
  if(await toggle.getAttribute('aria-pressed')!=='false' || frames)throw Error('Disabling did not stop speech');
  await submit('Another silent send');await page.waitForFunction(()=>queued().length===0);
  if(requests.find(p=>p.action==='send' && p.text==='Another silent send').speakReply)throw Error('Disabled send spoke');
  await toggle.click();await page.waitForFunction(()=>voice?.playbackOnly);
  await page.reload();await page.waitForFunction(()=>connected===true && !stopping);
  if(await toggle.getAttribute('aria-pressed')!=='false' || await page.evaluate(()=>window.microphoneRequests)!==0)throw Error('Reload restored speech or opened microphone');
  if(requests.some(p=>p.pcm || p.input))throw Error('Unexpected captured input');
  await page.setViewportSize({width:390,height:844});
  if(await page.evaluate(()=>document.documentElement.scrollWidth>innerWidth))throw Error('Speaker control overflows phone width');
  return 'PASS spoken replies default off, new typed sends, output-only audio, retry, toggle off, reload, phone layout';
}
