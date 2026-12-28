// Navigation-to-painted-content timing, with the real complete offline shell.
async (page,fixture)=>{
  const origin=new URL(page.url()).origin,chat='10000000-0000-4000-8000-000000000000';
  const messages=Array.from({length:50},(_,i)=>i%2 ? {speaker:'Hey Boss',html:'<h3>Result '+i+'</h3><p>A complete response with <strong>useful detail</strong>, a link and several lines to read.</p><pre><code>const result = await conversation.refresh();</code></pre>'} : {speaker:'You',text:'Explain the next step for conversation '+i+'.'});
  Object.assign(fixture,{chat,revision:1,messages:new Map([[chat,messages]]),chats:Array.from({length:30},(_,i)=>({id:i?String(i):chat,title:'Conversation '+i}))});
  // The first API call always needs transport. Discover it before app.js can execute.
  const transport=page.waitForRequest('**/transport.js',{timeout:5000});
  await page.route('**/app.js',async route=>{
    try { await transport; } finally { await route.continue(); }
  },{times:1});
  await Promise.all([page.reload(),transport]);
  const results={};
  for(const [layout,viewport] of [['phone',{width:390,height:844}],['desktop',{width:1440,height:900}]]) {
    const cold=[],cached=[];
    for(let run=0;run<20;run++) {
      const context=await page.context().browser().newContext({serviceWorkers:'allow',viewport});
      try {
        await context.addInitScript(()=>{
          const rendered=new MutationObserver(()=>{
            if(document.querySelectorAll('#messages article').length!==50 || (innerWidth>=800 && document.querySelector('#list')?.children.length!==30))return;
            rendered.disconnect();
            requestAnimationFrame(()=>requestAnimationFrame(()=>window.meaningfulRender=performance.now()));
          });
          rendered.observe(document,{childList:true,subtree:true});
        });
        const tab=await context.newPage();await tab.goto(origin);
        await tab.waitForFunction(()=>window.meaningfulRender!==undefined);
        cold.push(await tab.evaluate(()=>window.meaningfulRender));
        await tab.waitForFunction(()=>!!navigator.serviceWorker.controller && document.querySelector('#offlineNotice').hidden);
        await tab.reload();await tab.waitForFunction(()=>window.meaningfulRender!==undefined);
        cached.push(await tab.evaluate(()=>window.meaningfulRender));
      } finally {await context.close();}
    }
    for(const [cache,times] of [['cold',cold],['cached',cached]]) {
      times.sort((a,b)=>a-b);
      results[layout+' '+cache]={median:Math.round(times[10]),p95:Math.round(times[18]),max:Math.round(times[19])};
    }
  }
  console.log(fixture.browser+' meaningful render ms: '+JSON.stringify(results));
  if(Object.values(results).some(result=>result.p95>=100))throw Error('Meaningful page render exceeded 100ms p95: '+JSON.stringify(results));
  return 'Cold and cached page render below 100ms p95 (20 navigations each, phone and desktop)';
}
