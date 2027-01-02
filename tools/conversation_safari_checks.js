// Run with Playwright WebKit on the Conversations page. All chat API calls
// below stay in the fixture; capture and playback use real Web Audio.
async (page,fixture={}) => {
  const origin = await page.evaluate(()=>location.origin);
  // These fixtures intercept app scripts/API calls; a live worker would bypass them.
  const context=await page.context().browser().newContext({serviceWorkers:'block',ignoreHTTPSErrors:true,viewport:page.viewportSize()});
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
  let chat = "10000000-0000-4000-8000-000000000000";
  const firstChat=chat, secondChat="30000000-0000-4000-8000-000000000000";
  let active = false, muted = false, recorded = false, heard = false, stall = false;
  let phase = 'listening', paused = false, approval = null, failStartState = true, interruptLabel = 'Interrupt reply', held = false;
  const frames = [];
  const requests = [];
  let releaseStart, pendingStart=false;
  const startSessions=[];
  let offline=false, continuous=false, loseReply=false, exchangesAfterLoss=[], inputAcknowledged=0;
  let transcript='', exchangeVoice;
  let holdMute=false, releaseMute, holdState=false, releaseState, loseMute=false, failMuteState=false;
  let backpressure=false;
  let jitter=false,jitterDrop=false,jitterCalls=0;
  const jitterWindows=[];
  let oldPlaybackWindow=false;
  const oldWindowRequests=[];
  const pressureAttempts=[];
  await page.route(origin + "/api", async route => {
    const p = route.request().postDataJSON();
    requests.push(p.action);
    if(offline)return route.fulfill({status:503,body:''});
    const r = {status:"ok"};
    if (p.action === "list") r.chats=[{id:firstChat,title:"Current chat"},{id:secondChat,title:"Second chat"}];
    if (p.action === 'open') {chat=p.chat;phase='listening';r.chat=chat;}
    if (p.action === "start") {
      if(!['portrait','landscape'].includes(p.orientation))throw Error('Voice start omitted the phone orientation');
      startSessions.push(p.session);
      if(pendingStart)return route.fulfill({json:{status:"ok",pending:true}});
      if(!p.keepRecording)throw Error('Voice did not request retention during outages');
      if (!releaseStart) await new Promise(resolve=>releaseStart=resolve);
      active = true; r.duplex=p.duplex; r.inputAcknowledged=true; inputAcknowledged=0;
    }
    if (active && p.action === "state" && failStartState) {
      failStartState = false;
      return route.fulfill({status:503,body:''});
    }
    if (p.action === "stop") active = false;
    if(p.action==='state' && active && failMuteState)return route.fulfill({status:503,body:''});
    if (p.action === "mute") {
      if(holdMute)await new Promise(resolve=>releaseMute=resolve);
      muted = !muted;
      if(loseMute) {loseMute=false;return route.abort();}
    }
    if (p.action === "pause") paused = !paused;
    if (p.action === "interrupt") phase = 'recording';
    if (p.action === "finish") phase = 'thinking';
    if (p.action === "allow" || p.action === "decline") {
      if(p.text!==approval?.id) throw Error("Decision applied to a stale approval");
      approval=null;
    }
    if (p.action === "state") Object.assign(r, {
      chat, mine:active, voice:{phase:active ? phase:"idle", message:phase, interrupt:phase==='speaking' && !approval, approval:!!approval,
        listeningPaused:active && ['listening','recording'].includes(phase) ? muted : undefined,
        processing:active && !paused && !approval && (['starting','decoding','thinking'].includes(phase) || held && phase==='recording')},
      heading:"Work with Codex", hint:"Folder conversation", placeholder:"Message Codex…",
      paused, muted, approval, interruptLabel, canPause:active && !approval && (held || ['thinking','speaking'].includes(phase)),
      canCancel:active && (held || ['thinking','speaking'].includes(phase)), passage:phase==='speaking'?'A spoken reply':'', spoken:2,
      start:0, end:0, revision:1, messages:[], tools:[], visuals:[]
    });
    if (p.action === "exchange") {
      if(exchangeVoice){r.voiceState=exchangeVoice;exchangeVoice=null;}
      if (transcript && p.chat === firstChat) r.transcript=transcript;
      if(oldPlaybackWindow)oldWindowRequests.push(Date.now());
      if(backpressure && p.pcm){pressureAttempts.push({at:Date.now(),input:p.input,pcm:p.pcm});return route.fulfill({json:{status:'ok',generation:continuous?2:1,paused,input:inputAcknowledged}});}
      if (p.pcm && p.input>inputAcknowledged) {
        const audio=await page.evaluate(encoded=>{
          const bytes=Uint8Array.from(atob(encoded),c=>c.charCodeAt(0));
          if(bytes.length>16384) throw Error("Microphone packet exceeds native limit");
          const pcm=new Int16Array(bytes.buffer), numbered=[];
          for(let i=0;i<pcm.length;i+=2560) if(pcm[i]===-31337) numbered.push(pcm[i+2]);
          return {numbered,nonzero:pcm.some(x=>x!==0)};
        },p.pcm);
        frames.push(...audio.numbered); recorded ||= audio.nonzero;
        inputAcknowledged=p.input;
      }
      if (stall) { stall=false; await page.waitForTimeout(1200); }
      if(jitter) {
        jitterWindows.push(p.playbackMilliseconds);
        await page.waitForTimeout([15,160,45,220,25][jitterCalls++%5]);
        if(jitterDrop){jitterDrop=false;return route.abort();}
      }
      heard ||= p.played === 1600;
      const generation=jitter?3:continuous?2:1;
      Object.assign(r,{generation,paused,input:inputAcknowledged});
      if (!paused && (continuous || !p.received)) {
        const offset=p.generation===generation?p.received:0,played=p.generation===generation?p.played:0;
        const samples=Math.min(jitter?4800:1600,Math.max(0,16*(oldPlaybackWindow?500:p.playbackMilliseconds || 500)-(offset-played)));
        if(samples)Object.assign(r,{rate:16000,offset,pcm:await page.evaluate(samples=>btoa('\0'.repeat(samples*2)),samples)});
      }
      if(loseReply) { loseReply=false; offline=true; return route.abort(); }
      if(continuous)exchangesAfterLoss.push(p);
    }
    if(p.action==='state' && holdState) {
      holdState=false;
      await new Promise(resolve=>releaseState=resolve);
    }
    await route.fulfill({json:r});
  });
  await page.route(origin+"/app.js", async route => {
    const response=await route.fetch();
    // Install the synthetic source in the same WebKit world as the app.
    const mock = () => Object.defineProperty(MediaDevices.prototype,"getUserMedia",{value:async constraints=>{
      if(constraints.audio.echoCancellation!==false || constraints.audio.noiseSuppression!==false || constraints.audio.autoGainControl!==false)
        throw Error('Browser voice processing must not duck playback');
      if (window.denyMic) { window.deniedContext=starting.ctx; throw new DOMException('Microphone permission denied','NotAllowedError'); }
      const context=starting.ctx, oscillator=context.createOscillator(), dest=context.createMediaStreamDestination();
      if (window.leaveDuringLoad) {
        const worklet=context.audioWorklet, load=worklet.addModule.bind(worklet);
        worklet.addModule=async url=>{await load(url); window.cancelledCall=starting; dispatchEvent(new PageTransitionEvent('pagehide'));};
      }
      oscillator.connect(dest); oscillator.start();
      const track=dest.stream.getAudioTracks()[0], stop=track.stop.bind(track);
      // The synthetic source must end with its track, as a real microphone does.
      track.stop=()=>{oscillator.stop();oscillator.disconnect();stop();};
      window.testMic=track;
      if(window.holdMic) await new Promise(resolve=>window.grantMic=resolve);
      return dest.stream;
    }});
    await route.fulfill({response,body:(await response.text())+"\n("+mock.toString()+")();"});
  });
  await page.setViewportSize({width:390,height:844});
  await page.clock.install();
  await page.goto(origin+'/');
  await page.waitForFunction(()=>document.querySelector('#status').textContent==='Ready' && navigator.mediaDevices.getUserMedia.toString().includes('createOscillator'));
  await page.getByRole("heading",{name:"Work with Codex"}).waitFor();
  await page.getByRole('textbox',{name:'Message',exact:true}).waitFor();
  for (const colorScheme of ["light", "dark"]) {
    await page.emulateMedia({colorScheme});
    for (const [width,height] of [[320,568],[390,844],[844,390],[768,1024],[1440,900]]) {
      await page.setViewportSize({width,height});
      const fits = await page.evaluate(() => {
        const root = document.documentElement, dock = document.querySelector("footer").getBoundingClientRect();
        const brand = document.querySelector(".brand span").getBoundingClientRect();
        return root.scrollWidth <= innerWidth && dock.bottom <= innerHeight && brand.width > 0
          && [...document.styleSheets].some(s=>s.href?.endsWith("/components.css") && s.cssRules.length);
      });
      if (!fits) throw Error("Missing Hey Boss theme or clipped controls at "+width+"px in "+colorScheme);
    }
  }
  await page.setViewportSize({width:320,height:568});
  await page.evaluate(()=>{
    document.querySelector('.conversation-bar .brand').style.fontSize='34px';
    document.querySelector('.conversation-bar strong').style.fontSize='26px';
  });
  if (!await page.evaluate(()=>document.documentElement.scrollWidth <= innerWidth &&
      [...document.querySelectorAll('header button')].filter(b=>b.getClientRects().length).every(b=>b.getBoundingClientRect().width >= 44))) throw Error('Header actions clipped with large text');
  await page.evaluate(()=>{
    for(const el of document.querySelectorAll('.conversation-bar .brand, .conversation-bar strong')) el.style.removeProperty('font-size');
  });
  await page.setViewportSize({width:390,height:844});
  await page.evaluate(()=>{
    window.denyMic=true; window.unhandledAudioErrors=[];
    addEventListener('unhandledrejection',e=>window.unhandledAudioErrors.push(String(e.reason)));
    // WebKit may finish unlocking playback after the permission sheet has closed.
    const resume=AudioContext.prototype.resume;
    AudioContext.prototype.resume=function(){AudioContext.prototype.resume=resume;
      return new Promise((_,reject)=>setTimeout(()=>reject(Error('Audio context closed while unlocking')),40));};
  });
  await page.getByRole('button',{name:'Start voice'}).click();
  await page.getByText('Microphone permission denied').waitFor();
  await page.waitForFunction(()=>window.deniedContext.state==='closed' && !starting && !voice);
  await page.waitForTimeout(100);
  if(await page.locator('#processing').isVisible())throw Error('Denied microphone left the processing indicator running');
  if (requests.includes('start') || await page.evaluate(()=>window.unhandledAudioErrors.length))
    throw Error('Denied microphone left a session or an unhandled audio error');
  // Also exercise the real unlock: Safari can report "running" after an initial close.
  await page.getByRole('button',{name:'Start voice'}).click();
  await page.waitForTimeout(200);
  if (await page.evaluate(()=>window.deniedContext.state!=='closed'))
    throw Error('Denied microphone left playback running');
  await page.evaluate(()=>window.denyMic=false);
  pendingStart=true;
  await page.getByRole("button",{name:"Start voice"}).click();
  while(startSessions.length<2)await page.waitForTimeout(50);
  if(new Set(startSessions).size!==1 || !await page.evaluate(()=>starting.muted && !starting.input.length && !$("notice").textContent))
    throw Error("A pending start must retry quietly without recording or changing sessions");
  await page.getByRole("button",{name:"Cancel voice start"}).click();
  const cancelledStarts=startSessions.length;
  pendingStart=false;
  await page.waitForTimeout(750);
  if(startSessions.length!==cancelledStarts || await page.evaluate(()=>!!voice || !!starting || !!$("notice").textContent))
    throw Error("Cancelling a pending start must remain stopped and quiet");
  requests.length=0;
  await page.evaluate(()=>{
    window.screenLocks=0;
    Object.defineProperty(navigator,'wakeLock',{value:{request:async type=>{
      if(type!=='screen') throw Error('Unexpected wake lock');
      window.screenLocks++;
      return {release:async()=>{window.screenLocks--;}};
    }}});
  });
  await page.getByRole("button",{name:"Start voice"}).click();
  await page.waitForFunction(()=>starting?.muted && starting.input.length===0);
  if(requests.includes('exchange') || !await page.locator('#processing').isVisible())
    throw Error('Waiting for voice must show progress without capturing audio');
  while(!releaseStart)await page.waitForTimeout(25);
  const suspendedStart=await page.evaluate(async()=>{
    window.startContext=starting.ctx;window.startMic=testMic;
    await starting.ctx.suspend();
    return starting.id;
  });
  // Let the suspension event finish before startup installs its state handler.
  await page.waitForTimeout(100);
  releaseStart();
  await page.getByRole("button",{name:"End voice"}).waitFor();
  await page.getByRole('button',{name:'Resume voice',exact:true}).waitFor();
  if(!await page.evaluate(id=>voice?.id===id && voice.ctx===startContext && testMic===startMic && voice.ctx.state==='suspended',suspendedStart))
    throw Error('Suspension during the held start lost its audio context or session');
  await page.getByRole('button',{name:'Resume voice',exact:true}).click();
  await page.waitForFunction(id=>voice?.id===id && voice.ctx===startContext && testMic===startMic && voice.ctx.state==='running' && !voice.interrupted && !voice.disconnected,suspendedStart);
  if(requests.filter(action=>action==='start').length!==1 || requests.includes('stop'))
    throw Error('Resuming a context suspended during startup restarted the voice session');
  await page.evaluate(()=>{delete window.startContext;delete window.startMic;});
  await page.waitForFunction(()=>voice && snapshot?.mine && !$('empty').checkVisibility());
  if(await page.getByRole("heading",{name:"Work with Codex"}).isVisible()) throw Error("An active conversation still offered to start one");
  if(await page.evaluate(()=>window.screenLocks)!==1) throw Error("Foreground voice did not request the screen");
  // Exercise the actual composer with the crowded voice states, not only the empty page.
  for(const colorScheme of ['light','dark']) {
    await page.emulateMedia({colorScheme});
    for(const [width,height] of [[320,568],[390,844],[844,390],[768,1024],[1024,768],[1440,900]]) {
      await page.setViewportSize({width,height});
      for(const maximized of [false,true]) {
        if(maximized)await page.getByRole('button',{name:'Maximize conversation',exact:true}).click();
        for(const state of ['starting','listening','recording','recording-thinking','decoding','thinking','speaking','paused','muted','held','approval','muted-recording','paused-muted','approval-muted']) {
          phase=['paused','muted','approval','paused-muted','approval-muted'].includes(state)?'speaking':state==='held'?'listening':['muted-recording','recording-thinking'].includes(state)?'recording':state;
          paused=['paused','held','paused-muted'].includes(state); muted=state.includes('muted'); held=['held','recording-thinking'].includes(state);
          approval=state.startsWith('approval')?{id:'layout',text:'Allow this action?'}:null;
          await page.evaluate(()=>refresh());
          await page.locator('#draft').fill(['recording','thinking'].includes(state)?'First line\nA longer follow-up question\nThird line':'');
          const problem=await page.evaluate(state=>{
            const dock=$('dock').getBoundingClientRect();
            const controls=[...$('composer').querySelectorAll('button')].filter(el=>el.getClientRects().length);
            const rects=controls.map(el=>el.getBoundingClientRect());
            if(document.documentElement.scrollWidth>innerWidth || dock.bottom>innerHeight+1)return 'overflow';
            for(let i=0;i<rects.length;i++) {
              const r=rects[i];
              if(r.left<dock.left || r.right>dock.right || r.height<44 || r.width<44)return 'clipped '+controls[i].id;
              if(rects.slice(i+1).some(b=>r.left<b.right && r.right>b.left && r.top<b.bottom && r.bottom>b.top))return 'overlap '+controls[i].id;
            }
            const payload=!!$('draft').value.trim(), stop=snapshot.canCancel && !payload;
            if($('cancel'))return 'separate stop control';
            if($('send').disabled!==(!payload && !stop))return 'incorrect primary action availability';
            if(stop && $('send').ariaLabel!=='Stop reply')return 'missing primary stop action';
            if(payload && $('send').ariaLabel!==(snapshot.canCancel?'Queue message after this reply':'Send message'))return 'incorrect primary send action';
            if(snapshot.paused && $('pause').ariaLabel!=='Resume reply')return 'missing resume';
            const expected={starting:'thinking',decoding:'thinking',thinking:'thinking',listening:'mic',recording:'mic','recording-thinking':'mic',held:'mic',speaking:'speaker',paused:'pause',muted:'muted',approval:'approval','muted-recording':'muted','paused-muted':'muted','approval-muted':'approval'}[state];
            const processing=['starting','decoding','thinking','recording-thinking'].includes(state);
            const visible=$('voiceState');
            const reply=state.startsWith('approval')?'approval':['paused','paused-muted'].includes(state)?'pause':['speaking','muted'].includes(state)?'speaker':'thinking';
            if($('replyState').querySelector('use').getAttribute('href')!=='#i-'+reply)return 'microphone state replaced the reply symbol';
            const symbol={thinking:'hourglass',mic:'mic.fill',speaker:'speaker.wave.2.fill',pause:'pause.fill',muted:'mic.slash',approval:'hand.raised.fill'}[expected];
            if($('i-'+expected).dataset.nativeSymbol!==symbol)return 'status does not use the dictation app’s AppKit artwork';
            if(!visible.checkVisibility() || visible.getBoundingClientRect().width<16)return 'missing status icon';
            if(!$('levels').checkVisibility())return 'microphone waveform disappeared during '+state;
            if($('processing').checkVisibility()!==processing)return 'thinking indicator lost its independent state';
            if(state==='recording-thinking' && !$('status').textContent.includes('Thinking'))return 'combined status inaccessible';
            if(state==='muted-recording' && getComputedStyle($('levels')).opacity!=='.35' && getComputedStyle($('levels')).opacity!=='0.35')return 'muted waveform must dim';
            if($('voice-label').getBoundingClientRect().width>1)return 'visible activity label';
            if(!$('status').textContent || !$('talk').title.includes($('status').textContent))return 'missing accessible status';
            if(snapshot.voice.approval && $('talk').dataset.icon!=='approval')return 'missing raised-hand approval';
          },state);
          if(problem)throw Error(`Notebook ${state}, ${width}×${height}, ${colorScheme}, maximized=${maximized}: ${problem}`);
          if(typeof process!=='undefined' && process.env.CONVERSATION_SCREENSHOTS && [390,844].includes(width))await page.screenshot({path:process.env.CONVERSATION_SCREENSHOTS+'/'+(fixture.browser || 'browser')+'-'+colorScheme+'-'+state+'-'+width+'-'+maximized+'.png'});
        }
        if(maximized)await page.getByRole('button',{name:'Minimize conversation',exact:true}).click();
      }
    }
  }
  phase='recording';paused=false;muted=false;held=false;approval=null;
  await page.evaluate(()=>refresh());
  await page.evaluate(()=>{
    const pcm=new Int16Array(2560);pcm.fill(328);voice.mic.port.onmessage({data:pcm.buffer});
    const height=parseFloat($('levels').lastElementChild.style.height);
    if(height<12.5 || height>12.7)throw Error('Quiet speech must use Hey Dictation’s logarithmic waveform sensitivity');
    const bar=$('levels').lastElementChild;bar.style.transition='none';
    if(Math.abs(bar.getBoundingClientRect().height-height)>.1)throw Error('The waveform must paint its measured microphone level');
    bar.style.removeProperty('transition');
  });
  phase='listening';
  await page.emulateMedia({colorScheme:'light'});await page.setViewportSize({width:390,height:844});
  await page.evaluate(()=>new Promise(resolve=>requestAnimationFrame(()=>requestAnimationFrame(resolve))));
  await page.evaluate(()=>refresh());
  await page.getByRole("button",{name:"Chats",exact:true}).click();
  await page.getByRole("button",{name:"Current chat"}).click();
  if (requests.includes("open") || requests.includes("stop")) throw Error("Selecting the current chat interrupted voice");
  const deadline=Date.now()+10000;
  while (!(recorded&&heard) && Date.now()<deadline) await page.waitForTimeout(50);
  if (!recorded || !heard) throw Error("Missing microphone frames or playback acknowledgment");
  await page.getByRole('button',{name:'Conversation settings',exact:true}).click();
  await page.locator('#audioLatency').filter({hasText:/Round trip · \d+ ms/}).waitFor();
  await page.evaluate(()=>{
    const saved=voice.lastCapture, count=voice.stalls;
    voice.lastCapture=performance.now()-2100;
    connection();connection();
    if(voice.stalls!==count+1)throw Error('A microphone stall must be counted exactly once');
    voice.lastCapture=saved;connection();
    const sample={ctx:voice.ctx,output:voice.ctx.createGain(),segments:[],nodes:new Set(),gaps:0,longestGap:0};
    const packet={generation:1,offset:0,rate:16000,pcm:btoa('\0'.repeat(320))};
    play(sample,packet);
    sample.end=voice.ctx.currentTime-.12;
    play(sample,{...packet,offset:160});
    play(sample,{...packet,generation:2});
    if(sample.gaps!==1 || sample.longestGap<120)throw Error('A new reply must not count as a playback gap');
    for(const node of sample.nodes)node.stop();
  });
  await page.locator('#closeSettings').click();
  await page.evaluate(()=>{window.sessionMic=testMic;window.sessionContext=voice.ctx;window.sessionID=voice.id;});
  await page.getByRole('button',{name:'Maximize conversation',exact:true}).click();
  await page.setViewportSize({width:844,height:390});
  await page.getByRole('button',{name:'Minimize conversation',exact:true}).click();
  await page.setViewportSize({width:390,height:844});
  if(requests.includes('stop') || !await page.evaluate(()=>voice.ctx===sessionContext && testMic===sessionMic && voice.id===sessionID && testMic.enabled))
    throw Error('Maximizing, rotating or minimizing restarted voice');
  phase='recording';
  exchangeVoice={chat,voiceStamp:1,mine:true,voice:{phase,message:phase},muted,paused,canPause:false,passage:'',spoken:0};
  const stateCount=requests.filter(a=>a==='state').length;
  await page.getByRole('button',{name:'Send voice message'}).waitFor();
  if(!await page.locator('#levels').isVisible() || await page.locator('#status').textContent()!=='recording')throw Error('Voice delta did not update the recording indicator');
  if(exchangeVoice || requests.filter(a=>a==='state').length!==stateCount)throw Error('Voice phase change required a separate state request');
  transcript='A word <b>in progress</b>';
  await page.getByText(transcript,{exact:true}).waitFor();
  transcript='Corrected words '.repeat(20);
  await page.waitForFunction(t=>$('transcript').textContent===t,transcript);
  if(!await page.evaluate(()=> $('transcript').scrollTop>0 && !$('draft').value &&
      !$('messages').textContent.includes('Corrected words') &&
      !JSON.stringify(localStorage).includes('Corrected words')))throw Error('Preview scrolled incorrectly or leaked into chat storage');
  await page.getByRole('button',{name:'Chats',exact:true}).click();
  await page.getByRole('button',{name:'Second chat',exact:true}).click();
  await page.waitForFunction(id=>chat===id && voice?.id===sessionID && !voice.muted,secondChat);
  if(await page.locator('#transcript').isVisible())throw Error('Live words leaked across chats');
  if(requests.includes('stop') || !await page.evaluate(()=>voice.ctx===sessionContext && testMic===sessionMic && testMic.enabled))
    throw Error('Switching chats restarted the microphone');
  await page.getByRole('button',{name:'Pocket mode',exact:true}).click();
  await page.getByRole('dialog',{name:'Pocket mode',exact:true}).waitFor();
  await page.keyboard.press('Escape');
  if(!await page.locator('#pocketLock').isVisible())throw Error('Pocket lock dismissed without unlocking');
  const slider=await page.locator('#unlockVoice').boundingBox();
  await page.mouse.move(slider.x+8,slider.y+slider.height/2);await page.mouse.down();
  await page.mouse.move(slider.x+slider.width-4,slider.y+slider.height/2,{steps:12});await page.mouse.up();
  await page.locator('#pocketLock').waitFor({state:'hidden'});
  if(!await page.evaluate(()=>$('timeline').parentElement===$('conversation') && $('dock').parentElement===$('conversation') &&
    $('timeline').getBoundingClientRect().top<100 && $('voiceState').checkVisibility() && $('voice-label').getBoundingClientRect().width===1))
    throw Error('Voice controls must stay in the full conversation with a visible recording icon');
  await page.evaluate(()=>voice.ctx.suspend());
  await page.getByRole('button',{name:'Resume voice',exact:true}).waitFor();
  await page.getByRole('button',{name:'Resume voice',exact:true}).click();
  await page.waitForFunction(()=>!voice.disconnected && voice.ctx===sessionContext && testMic===sessionMic);
  await page.evaluate(()=>{delete window.sessionMic;delete window.sessionContext;});
  await page.evaluate(()=>{
    window.finishedCall = new WeakRef(voice.ctx);
    const port=voice.mic.port, receive=port.onmessage;
    window.micPackets=0;
    port.onmessage=e=>{const pcm=new Int16Array(e.data);pcm[0]=-31337;pcm[2]=++window.micPackets;receive(e);};
  });
  stall=true;
  const resumeDeadline=Date.now()+7000;
  while(frames.length<22 && Date.now()<resumeDeadline) await page.waitForTimeout(50);
  if(frames.length<22 || frames.some((n,i)=>n!==i+1)) throw Error("A short connection stall interrupted or lost microphone audio");
  backpressure=true;
  await page.waitForFunction(()=>voice.input.length>=6);
  await page.waitForTimeout(400);
  backpressure=false;
  if(pressureAttempts.length<3 || pressureAttempts.some(p=>p.input!==pressureAttempts[0].input || p.pcm!==pressureAttempts[0].pcm))
    throw Error('Backpressure changed the pending microphone packet');
  if(pressureAttempts.at(-1).at-pressureAttempts[0].at<(pressureAttempts.length-1)*55)
    throw Error('Backpressure spun without waiting between retries');
  await page.waitForFunction(()=>!voice.packet && voice.input.length<3);
  continuous=true;
  await page.waitForFunction(()=>voice.gen===2 && voice.received>voice.played);
  await page.waitForFunction(()=>!voice.pumping && !voice.timer && !voice.packet && !voice.input.length && voice.segments.length);
  await page.evaluate(()=>{
    const port=voice.mic.port,receive=port.onmessage;
    port.onmessage=e=>{
      const ready=!voice.pumping && !voice.timer && !voice.packet && !voice.input.length && voice.segments.length;
      receive(e);
      if(ready){window.sentOnArrival=!!voice.pumping;port.onmessage=receive;}
    };
  });
  await page.waitForFunction(()=>window.sentOnArrival!==undefined);
  if (!await page.evaluate(()=>window.sentOnArrival)) throw Error('Microphone frame waited for a playback poll');
  oldPlaybackWindow=true;
  await page.waitForTimeout(1000);
  oldPlaybackWindow=false;
  if(oldWindowRequests.length>25)throw Error('Small packets from the old 500ms server caused a refill request storm: '+oldWindowRequests.length);
  await page.evaluate(()=>{
    window.jitterSchedule=[];window.jitterCuts=0;window.jitterLead=0;
    window.audioStart=AudioBufferSourceNode.prototype.start;window.audioStop=AudioBufferSourceNode.prototype.stop;
    AudioBufferSourceNode.prototype.start=function(at){
      if(voice.gen===3){jitterSchedule.push({at,now:voice.ctx.currentTime,duration:this.buffer.duration});jitterLead=Math.max(jitterLead,voice.end-voice.ctx.currentTime);}
      return audioStart.call(this,at);
    };
    AudioBufferSourceNode.prototype.stop=function(...args){if(voice?.gen===3)jitterCuts++;return audioStop.apply(this,args);};
  });
  jitter=true;
  await page.waitForFunction(()=>voice.gen===3 && voice.end-voice.ctx.currentTime>.8);
  jitterDrop=true;
  while(jitterDrop)await page.waitForTimeout(25);
  await page.waitForTimeout(2500);
  const playback=await page.evaluate(()=>{
    AudioBufferSourceNode.prototype.start=audioStart;AudioBufferSourceNode.prototype.stop=audioStop;
    delete window.audioStart;delete window.audioStop;
    return {schedule:jitterSchedule,cuts:jitterCuts,lead:jitterLead};
  });
  if(jitterWindows.length<8 || jitterWindows.some(window=>window!==1500))throw Error('Playback did not negotiate a larger bounded window');
  if(playback.cuts || playback.lead>1.71 || playback.schedule[0].at-playback.schedule[0].now<.03 || playback.schedule[0].at-playback.schedule[0].now>.21)
    throw Error('Playback cut on a transient failure or lost its bounded startup margin: '+JSON.stringify(playback));
  if(playback.schedule.some((item,index)=>index && Math.abs(item.at-(playback.schedule[index-1].at+playback.schedule[index-1].duration))>1/16000))
    throw Error('Jitter or retry inserted a gap between playback samples: '+JSON.stringify(playback.schedule));
  jitter=false;
  await page.waitForFunction(()=>voice.gen===2);
  stall=true;
  while(stall)await page.waitForTimeout(25);
  offline=true;
  const frozen=await page.evaluate(()=>{
    dispatchEvent(new Event('offline'));
    window.handoffContext=voice.ctx; window.handoffMic=testMic;
    return {id:voice.id,played:voice.played,received:voice.received};
  });
  await page.waitForFunction(()=>voice.disconnected);
  if(await page.locator('#connectionStatus').isVisible() || await page.locator('#statusBadge').isVisible())throw Error('Buffered voice outage added routine composer status');
  await page.waitForTimeout(7000);
  if(!await page.evaluate(saved=>voice?.id===saved.id && voice.played===saved.received && voice.received===saved.received && !voice.nodes.size && voice.input.length>60 && !voice.muted && testMic.enabled && voice.ctx===handoffContext && testMic===handoffMic,frozen) || requests.includes('stop'))
    throw Error('Wi-Fi loss cut buffered playback, discarded the session, or stopped buffering capture');
  exchangesAfterLoss=[]; offline=false;
  await page.evaluate(()=>dispatchEvent(new Event('online')));
  await page.waitForFunction(saved=>voice?.id===saved.id && !voice.disconnected && voice.played>saved.played && testMic.enabled,frozen);
  if(exchangesAfterLoss[0].received!==frozen.received || !exchangesAfterLoss[0].pcm)
    throw Error('Reconnect skipped unheard audio or discarded buffered microphone audio');
  loseReply=true;
  await page.waitForFunction(()=>voice.disconnected);
  const lost=await page.evaluate(()=>({id:voice.id,played:voice.played,received:voice.received}));
  exchangesAfterLoss=[]; offline=false;
  await page.waitForFunction(saved=>voice?.id===saved.id && !voice.disconnected && voice.played>saved.played,lost);
  if(exchangesAfterLoss[0].received!==lost.received || requests.includes('stop'))throw Error('Lost exchange reply skipped or replayed buffered audio');
  await page.waitForFunction(()=>voice.input.length<3);
  if(frames.some((n,i)=>n!==i+1))throw Error('Reconnect lost or duplicated microphone audio');
  // Inject more than two minutes of actual worklet-sized frames without
  // waiting in real time. Preserve the live microphone and exercise disk I/O.
  offline=true;
  await page.evaluate(()=>{
    dispatchEvent(new Event('offline'));
    for(let i=0;i<1560;i++)voice.mic.port.onmessage({data:new ArrayBuffer(5120)});
  });
  // A retry can already have reloaded the head block. Verify its disk copy below.
  await page.waitForFunction(()=>voice?.blocks.length>=12 && voice.blocks.slice(1).every(b=>!b.frames));
  const backlog=await page.evaluate(async()=>{
    if(voice.full || voice.input.length>=150 || !testMic.enabled || voice.ctx!==handoffContext ||
       !$('voice-label').textContent.includes('Recording'))throw Error('Long outage interrupted microphone capture');
    const id=voice.blocks[0].id;
    if((await fileStore('get',id)).frames.length!==120)throw Error('Missing buffered audio');
    return {id,count:micPackets};
  });
  offline=false;
  await page.evaluate(()=>dispatchEvent(new Event('online')));
  await page.waitForFunction(()=>voice && !voice.blocks.length && !voice.packet && !voice.input.length,null,{timeout:60000});
  if(frames.length<backlog.count || frames.some((n,i)=>n!==i+1) || requests.includes('stop') ||
     await page.evaluate(async id=>!!(await fileStore('get',id)),backlog.id))
    throw Error('Long outage lost, duplicated or retained delivered capture');
  offline=true;
  await page.evaluate(()=>{
    dispatchEvent(new Event('offline'));
    const put=IDBObjectStore.prototype.put;
    IDBObjectStore.prototype.put=function(...args){
      IDBObjectStore.prototype.put=put;
      throw new DOMException('No space','QuotaExceededError');
    };
    for(let i=0;i<160;i++)voice.mic.port.onmessage({data:new ArrayBuffer(5120)});
  });
  await page.waitForFunction(()=>voice?.full && $('connection').textContent.includes('Storage full'));
  if(!await page.locator('#connectionStatus').isVisible())throw Error('Recording storage failure is hidden');
  const retained=await page.evaluate(()=>micPackets);
  offline=false;await page.evaluate(()=>dispatchEvent(new Event('online')));
  await page.waitForFunction(count=>!voice.full && !voice.blocks.length && !voice.packet && !voice.input.length && micPackets>count,retained);
  if(frames.length<retained || frames.some((n,i)=>n!==i+1) || requests.includes('stop'))
    throw Error('Storage pressure lost buffered speech or restarted the session');
  await page.evaluate(()=>{delete window.handoffContext;delete window.handoffMic;});
  continuous=false;
  await page.waitForFunction(()=>voice.gen===1 && voice.played===1600);
  await page.locator("#voiceState:visible").waitFor();
  // Deliver an audio event while the mute request is delayed.
  holdMute=true;
  const muteRequests=requests.filter(action=>action==='mute').length;
  await page.evaluate(()=>{
    voice.input.push(new ArrayBuffer(5120));
    $('mute').click(); $('mute').click();
    if(!voice.muted || voice.input.length || !$('mute').disabled || !$('mute').hasAttribute('data-active') || !$('talk').hasAttribute('data-muted'))
      throw Error('Mute did not immediately gate capture and update controls');
  });
  while(!releaseMute)await page.waitForTimeout(25);
  await page.evaluate(()=>refresh());
  const pendingExchanges=requests.filter(action=>action==='exchange').length;
  await notify({audio:true});
  await page.waitForTimeout(600);
  if(!await page.evaluate(()=>voice.muted && !voice.input.length && $('mute').disabled && $('mute').hasAttribute('data-active') && $('talk').hasAttribute('data-muted'))
      || requests.filter(action=>action==='mute').length!==muteRequests+1
      || requests.filter(action=>action==='exchange').length<=pendingExchanges)
    throw Error('State or exchange reopened a pending mute');
  // A state response captured before confirmation must not reopen capture later.
  holdState=true;
  await page.evaluate(()=>{window.staleMuteState=refresh();});
  while(!releaseState)await page.waitForTimeout(25);
  holdMute=false;releaseMute();releaseMute=null;
  await page.waitForFunction(()=>voice.muted && !voice.pendingMute);
  releaseState();releaseState=null;
  await page.evaluate(()=>window.staleMuteState);
  if(!await page.evaluate(()=>voice.muted && snapshot.muted))throw Error('Stale state undid confirmed mute');
  holdMute=true;
  await page.getByRole('button',{name:'Resume listening'}).click();
  while(!releaseMute)await page.waitForTimeout(25);
  await page.evaluate(()=>refresh());
  await page.waitForTimeout(600);
  if(!await page.evaluate(()=>voice.muted && !voice.input.length))throw Error('Resume captured before confirmation');
  holdMute=false;releaseMute();releaseMute=null;
  await page.waitForFunction(()=>!voice.muted && !voice.pendingMute);
  await page.getByRole("button",{name:"Pause listening"}).click();
  await page.waitForFunction(()=>voice.muted && window.testMic.enabled);
  await page.waitForFunction(()=>!voice.pumping && !voice.packet && !voice.nodes.size && !voice.pendingMute);
  const exchanges=()=>requests.filter(action=>action==='exchange').length;
  await page.waitForTimeout(200);
  const beforePause=exchanges();
  const pausedPackets=await page.evaluate(()=>window.micPackets);
  await page.waitForTimeout(1300);
  const extra=await page.evaluate(()=>window.micPackets)-pausedPackets;
  if(extra) throw Error('Paused microphone still posted '+extra+' buffers in 1.3s');
  if(exchanges()!==beforePause)throw Error('Paused microphone polled for output');
  await notify({audio:true});
  await page.waitForTimeout(400);
  if(exchanges()!==beforePause+1)throw Error('Expected one exchange on audio availability');
  await page.getByRole("button",{name:"Resume listening"}).click();
  await page.waitForFunction(()=>!voice.muted && window.testMic.enabled);
  await page.waitForFunction(base=>window.micPackets>base, pausedPackets);
  phase='speaking';await notify();
  await page.getByRole("button",{name:"Mute microphone",exact:true}).waitFor();
  await page.getByRole("button",{name:"Pause reply"}).click();
  await page.waitForFunction(()=>!voice.nodes.size);
  offline=true; await page.evaluate(()=>dispatchEvent(new Event('offline')));
  await page.waitForTimeout(1100);
  offline=false; await page.evaluate(()=>dispatchEvent(new Event('online')));
  await page.waitForFunction(()=>!voice.disconnected);
  if(!paused || await page.evaluate(()=>voice.nodes.size))throw Error('Reconnect resumed a manually paused reply');
  await page.getByRole("button",{name:"Resume reply"}).click();
  await page.getByRole("button",{name:"Pause reply",exact:true}).waitFor();
  if (paused || await page.locator('#caption b').textContent()!=='A ') throw Error("Playback controls or spoken caption lost their place");
  await page.getByRole("button",{name:"Speak now",exact:true}).waitFor();
  interruptLabel='Skip reading';
  await page.getByRole("button",{name:"Speak now",exact:true}).click();
  await page.getByRole("button",{name:"End voice",exact:true}).waitFor();
  await page.getByRole("button",{name:"Pause listening"}).click();
  await page.getByRole("button",{name:"Resume listening"}).click();
  await page.getByRole("button",{name:"Send voice message"}).click();
  if (!requests.includes("finish") || requests.includes("stop")) throw Error("The recording bubble discarded the unfinished turn");
  for(const [id,label] of [['one','Decline'],['two','Allow once']]) {
    approval={id,text:'Fixture action '+id};await notify();
    await page.getByText(approval.text).waitFor();
    await page.getByRole("button",{name:label}).click();
    await page.locator('#approval').waitFor({state:'hidden'});
  }
  phase='recording'; await notify(); await page.getByRole('button',{name:'Send voice message'}).waitFor();
  offline=true; await page.evaluate(()=>dispatchEvent(new Event('offline')));
  await page.getByRole("button",{name:"End voice"}).click();
  await page.waitForFunction(()=>window.testMic.readyState==="ended");
  if(await page.evaluate(()=>window.screenLocks)!==0) throw Error("Ending voice kept the display awake");
  offline=false; await page.evaluate(()=>dispatchEvent(new Event('online')));
  await page.waitForFunction(()=>!stopping && !sessionStorage.getItem('conversation-voice'));
  await page.getByRole("button",{name:"Start voice"}).waitFor();
  await page.getByRole("heading",{name:"Work with Codex"}).waitFor();
  if (!requests.includes("stop")) throw Error("The Mac session was left running");
  if(!await page.evaluate(()=>$('audioSession').textContent==='Last voice session' && voice===null))
    throw Error('Voice diagnostics were lost after stop');
  // The Mac can switch chats while Safari's microphone permission sheet is open.
  const starts = requests.filter(a=>a==="start").length;
  await page.evaluate(()=>window.holdMic=true);
  await page.getByRole("button",{name:"Start voice"}).click();
  await page.waitForFunction(()=>typeof window.grantMic==='function');
  chat = "20000000-0000-4000-8000-000000000000";
  await notify();
  await page.waitForFunction(id=>snapshot?.chat===id,chat);
  await page.evaluate(()=>window.grantMic());
  await page.waitForFunction(()=>window.testMic.readyState==="ended",null,{timeout:4000});
  if(requests.filter(a=>a==="start").length!==starts) throw Error("Voice started in a different chat");
  await page.evaluate(()=>window.holdMic=false);
  phase='listening';
  for(const blocked of ['disconnected','buffered',null]) {
    await page.getByRole('button',{name:'Start voice',exact:true}).click();
    await page.waitForFunction(()=>voice && snapshot.mine && !voice.muted);
    if(blocked==='disconnected') {
      offline=true;
      await page.evaluate(()=>dispatchEvent(new Event('offline')));
      await page.waitForFunction(()=>voice.disconnected);
    }
    if(blocked==='buffered')backpressure=true;
    const stalledSession=await page.evaluate(buffered=>{
      if(buffered)for(let i=0;i<3;i++)voice.mic.port.onmessage({data:new ArrayBuffer(5120)});
      voice.mic.port.onmessage=null;
      captureActive(voice);
      return voice.id;
    },blocked==='buffered');
    if(blocked==='buffered')await page.waitForFunction(()=>voice.packet);
    await page.clock.runFor(8100);
    if(blocked) {
      if(!await page.evaluate(({id,blocked})=>voice?.id===id && testMic.readyState==='live' &&
          (blocked==='disconnected'?voice.disconnected:!!(voice.packet || voice.input.length || voice.blocks.length)),{id:stalledSession,blocked}))
        throw Error('The capture watchdog discarded '+blocked+' audio at its first deadline');
      offline=false;backpressure=false;
      await page.evaluate(()=>dispatchEvent(new Event('online')));
      await page.waitForFunction(()=>!voice || (!voice.disconnected && !voice.packet && !voice.input.length && !voice.blocks.length));
      await page.clock.runFor(8100);
    }
    await page.getByText('No microphone audio. Tap Start voice to reconnect.').waitFor({timeout:2000});
    if(await page.evaluate(()=>!!voice || testMic.readyState!=='ended'))
      throw Error('An unresponsive microphone left voice running after '+(blocked || 'connected')+' recovery');
    await page.waitForFunction(()=>!stopping);
    await page.evaluate(()=>refresh());
  }
  await page.requestGC();
  if (await page.evaluate(()=>!!window.finishedCall.deref())) throw Error("Safari retained a finished voice call");
  const beforeLoad=requests.filter(a=>a==='start').length;
  await page.evaluate(()=>window.leaveDuringLoad=true);
  await page.getByRole('button',{name:'Start voice'}).click();
  await page.waitForFunction(()=>window.cancelledCall?.ctx.state==='closed');
  if(requests.filter(a=>a==='start').length!==beforeLoad || await page.evaluate(()=>!!cancelledCall.mic || testMic.readyState!=='ended'))
    throw Error('Leaving while the worklet loaded created a microphone after hangup');
  await page.evaluate(()=>{window.leaveDuringLoad=false; delete window.cancelledCall;});
  for(const ending of ['failure','confirmation','switch','hangup']) {
    failMuteState=false;
    muted=false;
    await page.getByRole('button',{name:'Start voice'}).click();
    await page.waitForFunction(()=>voice && snapshot.mine && !voice.muted);
    holdMute=true;
    await page.locator('#mute').click();
    while(!releaseMute)await page.waitForTimeout(25);
    if(ending==='switch') {
      await page.evaluate(id=>switchConversation('open',{chat:id}),firstChat);
      if(!await page.evaluate(()=>voice.muted && !voice.input.length))throw Error('Switch reopened a pending mute');
    } else if(ending==='hangup') {
      await page.getByRole('button',{name:'End voice',exact:true}).click();
      muted=false;
      await page.getByRole('button',{name:'Start voice'}).click();
      await page.waitForFunction(()=>voice && !voice.muted);
    } else if(ending==='failure')loseMute=true;
    else failMuteState=true;
    holdMute=false;releaseMute();releaseMute=null;
    if(ending==='hangup') {
      await page.waitForTimeout(600);
      if(!await page.evaluate(()=>voice && !voice.closed))throw Error('Old mute completion ended a new session');
      await page.getByRole('button',{name:'End voice',exact:true}).click();
    } else {
      await page.waitForFunction(()=>!voice && testMic.readyState==='ended');
      await page.evaluate(()=>refresh());
    }
  }
  // Two seconds of input must reach the Mac at the same duration and pitch at 16 kHz.
  await page.evaluate(async()=>{
    for (const rate of [8000,11025,44100,48000]) for(const duplex of [false,true]) {
      // Leave one render quantum beyond the last 80 ms packet so it isn't on WebKit's shutdown boundary.
      const ctx=new OfflineAudioContext(1,rate*2+128,rate); await ctx.audioWorklet.addModule('/mic.js');
      const mic=new AudioWorkletNode(ctx,'conversation-mic',{numberOfInputs:2,processorOptions:{duplex}}), tone=ctx.createOscillator(), reference=ctx.createOscillator();
      let peak=0, samples=0, cycles=0, last=0, renderCycles=0, renderLast=0;
      const received=new Promise(resolve=>{mic.port.onmessage=({data})=>{
        const pcm=new Int16Array(data);
        for(let i=0;i<pcm.length;i+=duplex?2:1){const value=pcm[i];peak=Math.max(peak,Math.abs(value));if(last<=0 && value>0)cycles++;last=value;
          if(duplex){if(renderLast<=0 && pcm[i+1]>0)renderCycles++;renderLast=pcm[i+1];}}
        samples+=data.byteLength/(duplex?4:2);if(samples>=32000) resolve();
      };});
      const gain=ctx.createGain();gain.gain.value=duplex ? 0.01 : 1;
      tone.frequency.value=300; tone.connect(gain).connect(mic).connect(ctx.destination); tone.start();
      reference.frequency.value=500;reference.connect(mic,0,1);reference.start();
      await ctx.startRendering(); await Promise.race([received,new Promise(r=>setTimeout(r,1500))]);
      if(duplex ? peak<4800 || peak>5300 : peak<30000)throw Error('Unexpected microphone peak '+peak);
      if(samples!==32000 || Math.abs(cycles-600)>1) throw Error('Incorrect microphone conversion at '+rate+' Hz: '+samples+' samples, '+cycles+' cycles');
      if(duplex && Math.abs(renderCycles-1000)>1)throw Error('Playback reference lost alignment at '+rate+' Hz: '+renderCycles+' cycles');
    }
  });
  return 'Conversations Safari checks passed';
  } finally { await context.close(); }
}
