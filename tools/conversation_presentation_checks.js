// Real conversation assets, revision-only polling, and deterministic speech/diagram updates.
async (page,fixture={})=>{
  const origin=new URL(page.url()).origin, context=await page.context().browser().newContext({serviceWorkers:'block'});
  page=await context.newPage();
  const errors=[];page.on('pageerror',e=>errors.push(e.message));
  const first='10000000-0000-4000-8000-000000000000',second='20000000-0000-4000-8000-000000000000';
  let passage='The highlighted queue keeps each message in order. Playback follows the current word while the diagram stays in place.';
  let chat=first,revision=1,spoken=21,word={location:16,length:5},paused=false,failImage=false,phase='speaking';
  let messages=[{speaker:'You',text:'Explain how the conversation stays in sync.'},{speaker:'Hey Boss',html:'<h2>One conversation, on every screen</h2><p>'+passage+'</p><p>Messages stream into the reply as they arrive.</p>'}];
  let visuals=[{id:'diagram-1',at:1,title:'Conversation flow',kind:'Mermaid'}];
  const images=[];
  const svg='<svg xmlns="http://www.w3.org/2000/svg" width="100%" viewBox="0 0 960 540"><rect width="960" height="540" fill="white"/><g font-family="system-ui" text-anchor="middle"><text x="480" y="100" font-size="28" fill="#202938">Your conversation stays in sync</text><path d="M260 270H390M570 270H700" stroke="#67718a" stroke-width="3"/><path d="m380 264 10 6-10 6m310-12 10 6-10 6" fill="none" stroke="#67718a" stroke-width="3"/><rect x="80" y="220" width="180" height="100" rx="18" fill="#eef0f4"/><rect x="390" y="220" width="180" height="100" rx="18" fill="#e6dcff" stroke="#7456b2" stroke-width="3"/><rect x="700" y="220" width="180" height="100" rx="18" fill="#eef0f4"/><g font-size="23" fill="#202938"><text x="170" y="278">Message</text><text x="480" y="278">Queue</text><text x="790" y="278">Reply</text></g><text x="480" y="420" font-size="19" fill="#59677c">The highlighted step follows the explanation.</text></g></svg>';
  await context.route('**/api',async route=>{
    const p=route.request().postDataJSON(),r={status:'ok'};
    if(p.action==='list')r.chats=[{id:first,title:'Conversation flow'},{id:second,title:'Empty conversation'}];
    if(p.action==='open'){chat=p.chat;revision++;r.chat=chat;}
    if(p.action==='state'){
      Object.assign(r,{chat,revision,start:0,end:chat===first?messages.length:0,canSend:true,canCancel:['thinking','speaking'].includes(phase),passage:chat===first?passage:'',spoken,word,paused,voice:{phase:chat===first?phase:'idle',message:paused?'Paused':phase==='thinking'?'Thinking':'Speaking',detail:'Voice off'}});
      if(p.revision!==revision)Object.assign(r,{messages:chat===first?messages:[],visuals:chat===first?visuals:[],tools:[]});
    }
    if(p.action==='image'){
      images.push(p.media);
      if(failImage)return route.fulfill({status:503,body:'Unavailable'});
      if(p.media==='circuit')r.falstad='$ 1 0.000005 10 50 5 50\nv 64 160 64 64 0 1 40 5 0\nr 64 64 224 64 0 1000\nc 224 64 224 160 0 0.000001 0\nw 224 160 64 160 0\ng 64 160 64 192 0';
      else r.svg=Buffer.from(svg).toString('base64');
    }
    await route.fulfill({json:r});
  });
  const check=async(condition,message)=>{if(!await page.evaluate(condition))throw Error(message);};
  try {
    await page.goto(origin);await page.locator('#messages article').last().waitFor();
    await page.locator('.visual-card img').waitFor();
    // Unsupported and denied fullscreen must still provide the complete maximized view.
    await page.evaluate(()=>{window.nativeFullscreen=document.documentElement.requestFullscreen;document.documentElement.requestFullscreen=()=>Promise.reject(new Error('Fullscreen unavailable'));});
    const layouts=[['phone-portrait',390,844],['phone-landscape',844,390],['small-phone',320,568],['tablet-portrait',768,1024],['tablet-landscape',1024,768],['desktop-landscape',1440,900],['desktop-portrait',900,1200]];
    for(const scheme of ['light','dark'])for(const [name,width,height] of layouts) {
      await page.emulateMedia({colorScheme:scheme});await page.setViewportSize({width,height});
      await page.getByRole('button',{name:'Maximize conversation',exact:true}).click();
      await page.waitForFunction(()=>document.querySelector('#presentationImage').naturalWidth>0);
      await page.waitForTimeout(60);
      await check(()=>{
        const ids=['presentationMedia','presentationReply','spokenCaption','dock','maximize'];
        return ids.every(id=>{const r=document.getElementById(id).getBoundingClientRect();return r.width>0 && r.height>0 && r.left>=0 && r.right<=innerWidth+1 && r.top>=0 && r.bottom<=innerHeight+1;}) && document.body.scrollWidth<=innerWidth && document.body.scrollHeight<=innerHeight+1;
      },scheme+' '+name+': presentation clipped or overflowed');
      await check(()=>{
        const media=$('presentationMedia').getBoundingClientRect(),reply=$('presentationReply').getBoundingClientRect();
        return innerHeight>innerWidth || innerWidth<=600?reply.top>=media.bottom:reply.left>=media.right;
      },name+': wrong orientation layout');
      await check(()=>$('spokenText').querySelector('mark')?.textContent==='queue' && $('liveReply').querySelector('mark')?.textContent==='queue','Current word must match native UTF-16 range');
      await check(()=>$('voiceState').checkVisibility() && document.querySelector('#voiceState use')?.getAttribute('href')==='#i-speaker' && $('status').textContent==='Speaking' && $('presentationStatus').textContent==='Speaking','Speaking must show the native speaker icon and response status');
      if(width>=800 && height>=500)await page.locator('#chats').waitFor({state:'visible'});
      else {
        await page.getByRole('button',{name:'Chats',exact:true}).click();
        await page.getByRole('button',{name:'Done',exact:true}).click();
      }
      if(await page.getByRole('button',{name:'Read diagram',exact:true}).isVisible())await page.getByRole('button',{name:'Read diagram',exact:true}).click();
      await check(()=>$('presentationImage').width>=960,'Percentage-sized SVG labels must use the drawing dimensions');
      const image=await page.locator('#presentationImage').boundingBox();
      await page.locator('#presentationStage').dblclick({position:{x:30,y:30}});
      if((await page.locator('#presentationImage').boundingBox()).width<image.width*1.9)throw Error('Double tap must zoom the diagram for reading');
      await page.evaluate(()=>{
        const stage=$('presentationStage');
        for(const [type,distance] of [['touchstart',200],['touchmove',1]]) {
          const event=new Event(type,{bubbles:true,cancelable:true});
          Object.defineProperty(event,'touches',{value:[{clientX:30,clientY:30},{clientX:30+distance,clientY:30}]});
          stage.dispatchEvent(event);
        }
        stage.dispatchEvent(new Event('touchend'));
      });
      await check(()=>$('presentationImage').width<=$('presentationStage').clientWidth && $('presentationImage').height<=$('presentationStage').clientHeight,'Pinching must zoom out far enough to see the whole diagram');
      await page.evaluate(()=>{
        const stage=$('presentationStage'),bounds=stage.getBoundingClientRect(),x=bounds.left+bounds.width/2,y=bounds.top+bounds.height/2;
        for(const [type,distance] of [['touchstart',40],['touchmove',160]]) {
          const event=new Event(type,{bubbles:true,cancelable:true});
          Object.defineProperty(event,'touches',{value:[{clientX:x-distance/2,clientY:y},{clientX:x+distance/2,clientY:y}]});
          stage.dispatchEvent(event);
        }
        stage.dispatchEvent(new Event('touchend'));
      });
      await check(()=>{
        const image=$('presentationImage').getBoundingClientRect(),stage=$('presentationStage').getBoundingClientRect();
        return Math.abs(image.top+image.height/2-stage.top-stage.height/2)<3 && Math.abs(image.left+image.width/2-stage.left-stage.width/2)<3;
      },'Zooming a centered overview must keep its center in view');
      await page.getByRole('button',{name:'Show whole diagram',exact:true}).click();
      await check(()=>$('presentationStage').scrollWidth<=$('presentationStage').clientWidth+1 && $('presentationStage').scrollHeight<=$('presentationStage').clientHeight+1,'Fit must include the entire image');
      if(fixture.screenshots)await page.screenshot({path:fixture.screenshots+'/'+(fixture.browser || 'browser')+'-'+scheme+'-'+name+'-maximized.png'});
      await page.getByRole('button',{name:'Minimize conversation',exact:true}).click();
      await page.locator('#timeline').waitFor({state:'visible'});
      await check(()=>!$('presentation').checkVisibility() && $('maximize').ariaExpanded==='false' && !document.fullscreenElement,'Minimize must restore the timeline');
      await check(()=>$('voiceState').checkVisibility() && document.querySelector('#voiceState use')?.getAttribute('href')==='#i-speaker','Minimizing lost the current status icon');
      if(fixture.screenshots)await page.screenshot({path:fixture.screenshots+'/'+(fixture.browser || 'browser')+'-'+scheme+'-'+name+'-minimized.png'});
      if(!image.width)throw Error('Diagram did not render');
    }
    // Text-only streaming keeps Hey Dictation's processing indicator beside the controls,
    // including when a reply already fills the presentation.
    for(const [width,height] of [[390,844],[844,390]]) {
      await page.setViewportSize({width,height});
      for(const maximized of [false,true]) {
        if(maximized)await page.getByRole('button',{name:'Maximize conversation',exact:true}).click();
        phase='thinking';await page.evaluate(()=>refresh());
        await check(()=>$('processing').checkVisibility() && $('status').textContent==='Streaming reply' && $('talk').title.includes('Streaming reply'),'Streaming status missing with an existing reply');
        await page.emulateMedia({reducedMotion:'reduce'});
        await check(()=>!$('processing').checkVisibility() && $('voiceState').checkVisibility() && document.querySelector('#voiceState use').getAttribute('href')==='#i-thinking','Reduced motion must replace the spinner with Hey Dictation’s hourglass');
        await page.emulateMedia({reducedMotion:'no-preference'});
        await check(()=>getComputedStyle($('processing')).animationName==='dictation-spin','Streaming must show Hey Dictation’s spinner');
        paused=true;await page.evaluate(()=>refresh());
        await check(()=>$('voiceState').checkVisibility() && !$('processing').checkVisibility() && $('status').textContent==='Paused','Paused stream must show pause instead of waiting');
        paused=false;phase='speaking';await page.evaluate(()=>refresh());
        if(maximized)await page.getByRole('button',{name:'Minimize conversation',exact:true}).click();
      }
    }
    const replyMessages=messages;messages=[messages[0]];phase='thinking';revision++;
    await page.evaluate(()=>refresh());
    await check(()=>$('processing').checkVisibility() && getComputedStyle($('talk').firstElementChild,'::after').animationName==='dictation-breathe','Thinking before a reply must show the dictation spinner and halo');
    await page.emulateMedia({reducedMotion:'reduce'});
    await check(()=>getComputedStyle($('talk').firstElementChild,'::after').animationName==='none','Reduced motion must stop the processing rim');
    await page.emulateMedia({reducedMotion:'no-preference'});
    messages=replyMessages;phase='speaking';revision++;await page.evaluate(()=>refresh());
    await page.setViewportSize({width:390,height:844});
    await page.getByRole('button',{name:'Maximize conversation',exact:true}).click();
    const rect=await page.locator('#presentationMedia').boundingBox();
    word={location:passage.indexOf('diagram'),length:7};spoken=word.location+word.length;
    await page.evaluate(()=>refresh());
    await check(()=>{
      const mark=$('spokenText').querySelector('mark').getBoundingClientRect(),line=$('spokenLine').getBoundingClientRect();
      return $('spokenText').querySelector('mark').textContent==='diagram' && mark.top>=line.top-1 && mark.bottom<=line.bottom+1;
    },'Long speech must page to the current word even without a new revision');
    if(JSON.stringify(rect)!==JSON.stringify(await page.locator('#presentationMedia').boundingBox()))throw Error('Caption changes moved the diagram');
    paused=true;await page.evaluate(()=>refresh());
    await check(()=>!$('spokenCaption').hasAttribute('data-reading'),'Pause should hide the native caption');
    paused=false;word={location:16,length:5};spoken=21;await page.evaluate(()=>refresh());
    await check(()=>$('spokenText').querySelector('mark').textContent==='queue' && $('spokenCaption').hasAttribute('data-reading'),'Resumed or rewound speech lost its place');
    messages[1].html='<p>Inserted before speech.</p>'+messages[1].html.replace('queue','qu<em>eu</em>e');
    revision++;await page.evaluate(()=>refresh());
    await check(()=>[...$('liveReply').querySelectorAll('mark[data-spoken]')].map(mark=>mark.textContent).join('')==='queue','Changed reply must refresh the passage offset across inline markup');
    messages[1].html+='<p>New tokens keep streaming while the earlier sentence is read.</p>';revision++;
    await page.evaluate(()=>refresh());
    await page.locator('#liveReply').getByText('New tokens keep streaming while the earlier sentence is read.').waitFor();
    await check(()=>$('spokenText').querySelector('mark').textContent==='queue','Stream update changed the read position');
    if(images.length!==1)throw Error('Polling or maximizing re-fetched the existing diagram');
    failImage=true;visuals.push({id:'diagram-2',at:2,title:'Next highlighted step',kind:'Graphviz'});revision++;
    await page.evaluate(()=>refresh());await page.locator('#presentationRetry').waitFor({state:'visible'});
    failImage=false;await page.locator('#presentationRetry').click();
    await page.waitForFunction(()=>$('presentationImage').naturalWidth>0 && $('presentationTitle').textContent==='Next highlighted step');
    await check(()=>$('presentationFit').textContent==='Show all','Graphviz should start at reading width');
    await page.getByRole('button',{name:'Hide media',exact:true}).click();await page.evaluate(()=>refresh());
    await check(()=>$('presentationMedia').hidden,'Hidden media reappeared on polling');
    await page.getByRole('button',{name:'Minimize conversation',exact:true}).click();
    await page.getByRole('button',{name:'Open image: Conversation flow',exact:true}).click();
    await check(()=>$('presentationTitle').textContent==='Conversation flow','Selecting a historical diagram should present it');
    await page.evaluate(()=>refresh());
    await check(()=>$('presentationTitle').textContent==='Conversation flow','Polling replaced a deliberately selected diagram');
    visuals.push({id:'circuit',at:2,title:'Live RC circuit',kind:'Falstad'});revision++;
    await page.evaluate(()=>refresh());
    const circuit=page.locator('#presentationCircuit');
    await circuit.locator('[data-circuit-preview] svg').waitFor();
    await check(()=>{
      const stage=$('presentationStage').getBoundingClientRect(),host=$('presentationCircuit').getBoundingClientRect();
      return $('presentationPaper').hidden && host.top>=stage.top && host.top<stage.bottom;
    },'Circuit must occupy the visible stage instead of following an empty image placeholder');
    await circuit.getByRole('button',{name:'Pause',exact:true}).click();
    await circuit.getByRole('button',{name:'Play',exact:true}).waitFor();
    await page.getByRole('button',{name:'Chats',exact:true}).click();await page.getByRole('button',{name:'Empty conversation',exact:true}).click();
    await page.waitForFunction(id=>snapshot.chat===id,second);
    await check(()=>$('presentationMedia').hidden && !$('liveReply').textContent && !$('spokenCaption').hasAttribute('data-reading'),'Switching chats leaked the old diagram or words');
    await page.keyboard.press('Escape');await page.locator('#timeline').waitFor({state:'visible'});
    // UTF-16 ranges agree with NSString, including emoji before and inside a word.
    chat=first;passage='🔊 Read café and 🌍 together.';word={location:passage.indexOf('🌍'),length:2};spoken=word.location+word.length;
    messages=[{speaker:'Hey Boss',text:passage}];visuals=[];revision++;
    await page.evaluate(()=>refresh());await page.getByRole('button',{name:'Maximize conversation',exact:true}).click();
    await check(()=>$('spokenText').querySelector('mark')?.textContent==='🌍' && $('liveReply').querySelector('mark')?.textContent==='🌍','Native UTF-16 offsets split a non-BMP character');
    // Legacy servers still highlight their last spoken word.
    word=undefined;spoken=12;await page.evaluate(()=>refresh());
    await check(()=>$('spokenText').querySelector('mark')?.textContent==='café','Legacy speech progress lost its highlight');
    await page.getByRole('button',{name:'Minimize conversation',exact:true}).click();
    messages=Array.from({length:30},(_,i)=>({speaker:i%2?'Hey Boss':'You',text:'A long conversation, message '+i+'. '.repeat(20)}));revision++;
    await page.evaluate(()=>refresh());
    const scroll=await page.evaluate(()=>{$('timeline').scrollTop=180;return $('timeline').scrollTop;});
    await page.getByRole('button',{name:'Maximize conversation',exact:true}).click();
    await page.evaluate(()=>refresh());await page.getByRole('button',{name:'Minimize conversation',exact:true}).click();
    if(await page.locator('#timeline').evaluate(el=>el.scrollTop)!==scroll)throw Error('Minimizing lost the history reading position');
    // Exercise the browser's real fullscreen implementation, including browser-initiated exit.
    await page.evaluate(()=>document.documentElement.requestFullscreen=window.nativeFullscreen);
    await page.getByRole('button',{name:'Maximize conversation',exact:true}).click();
    await page.waitForTimeout(150);
    if(await page.evaluate(()=>document.fullscreenEnabled)) {
      await page.waitForFunction(()=>!!document.fullscreenElement);
      await page.evaluate(()=>document.exitFullscreen());
      await page.locator('#timeline').waitFor({state:'visible'});
    } else await page.keyboard.press('Escape');
    if(errors.length)throw Error(errors.join('\n'));
    return 'Presentation: 7 portrait/landscape layouts × light/dark × minimized/maximized; word paging, streaming, media selection/retry, chat isolation and fullscreen passed';
  } finally {await context.close();}
}
