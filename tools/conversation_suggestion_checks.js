// Same visible message is submitted once on an empty Send, including after a lost reply.
async (page, fixture) => {
  const chat='10000000-0000-4000-8000-000000000000';
  Object.assign(fixture,{chat,revision:1,attempts:0,accepted:new Map(),
    suggestion:{id:'suggestion-1',text:'Can I use regular yeast instead of a sourdough starter?'},
    messages:new Map([[chat,[{speaker:'Hey Boss',text:'Panettone uses an enriched dough and a sourdough starter.'}]]])});
  const draft=page.getByRole('textbox',{name:'Message'});
  await page.waitForFunction(()=>document.getElementById('draft').placeholder===snapshot?.suggestion?.text);
  if(await draft.inputValue()!=='')throw Error('Suggestion was inserted into the draft');
  await page.evaluate(()=>{
    const idle=snapshot;
    for(const blocked of [{voice:{...idle.voice,phase:'thinking'}},{voice:{...idle.voice,processing:true}},{paused:true}]) {
      snapshot={...idle,canCancel:false,...blocked};connection();
      if($('draft').placeholder || !$('send').disabled)throw Error('A locked or processing turn offered a stale suggestion');
    }
    snapshot=idle;connection();
  });
  await draft.fill('My own reply');
  await page.waitForFunction(()=>document.getElementById('draft').placeholder==='');
  await draft.fill('');
  await page.waitForFunction(()=>document.getElementById('draft').placeholder===snapshot?.suggestion?.text);
  await page.screenshot({path:process.cwd()+'/artifacts/conversation-suggestions/'+fixture.browser+'-phone.png'});
  await page.setViewportSize({width:1100,height:800});
  await page.screenshot({path:process.cwd()+'/artifacts/conversation-suggestions/'+fixture.browser+'-desktop.png'});
  fixture.loseReply=true;
  await page.getByRole('button',{name:'Send suggested message',exact:true}).click();
  await page.waitForFunction(()=>connected===false && queued().length===1);
  await page.locator('#composer').evaluate(form=>{form.requestSubmit();form.requestSubmit();});
  if(fixture.accepted.size!==1 || await page.evaluate(()=>queued().length)!==1)throw Error('Repeated empty Send duplicated the suggestion');
  fixture.offline=false;
  await page.waitForFunction(()=>connected===true && queued().length===0);
  await page.waitForFunction(()=>document.getElementById('draft').placeholder==='');
  if([...fixture.accepted.values()].join()!=='Can I use regular yeast instead of a sourdough starter?')throw Error('Wrong suggested text');
  // Even an unchanged, delayed server snapshot must not offer the consumed text again.
  await page.evaluate(()=>refresh());
  if(await draft.getAttribute('placeholder'))throw Error('Consumed suggestion returned');
  fixture.suggestion={id:'suggestion-2',text:'Show me the test.'};
  await page.evaluate(()=>refresh());
  await page.waitForFunction(()=>document.getElementById('draft').placeholder===snapshot?.suggestion?.text);
  fixture.suggestion=null;
  await page.evaluate(()=>refresh());
  await page.waitForFunction(()=>document.getElementById('draft').placeholder==='');
  await page.locator('#composer').evaluate(form=>form.requestSubmit());
  if(fixture.accepted.size!==1)throw Error('Empty composer without suggestion sent a message');
  return 'Suggestion checks passed: typed override, exact text, duplicate Send, lost acknowledgement, stale snapshot and cleared suggestion';
}
