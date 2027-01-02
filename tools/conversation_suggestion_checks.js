// Same visible message is submitted once on an empty Send, including after a lost reply.
async (page, fixture) => {
  const chat='10000000-0000-4000-8000-000000000000';
  Object.assign(fixture,{chat,revision:1,attempts:0,accepted:new Map(),
    suggestion:{id:'suggestion-1',text:'Fix it and test reconnecting.'},
    messages:new Map([[chat,[{speaker:'Hey Boss',text:'Retries allocate a new ID.'}]]])});
  const strip=page.locator('#suggestion'), draft=page.getByRole('textbox',{name:'Message'});
  await strip.waitFor({state:'visible'});
  if(await draft.inputValue()!=='')throw Error('Suggestion was inserted into the draft');
  await draft.fill('My own reply');
  await strip.waitFor({state:'hidden'});
  await draft.fill('');
  await strip.waitFor({state:'visible'});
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
  await strip.waitFor({state:'hidden'});
  if([...fixture.accepted.values()].join()!=='Fix it and test reconnecting.')throw Error('Wrong suggested text');
  // Even an unchanged, delayed server snapshot must not offer the consumed text again.
  await page.evaluate(()=>refresh());
  if(await strip.isVisible())throw Error('Consumed suggestion returned');
  fixture.suggestion={id:'suggestion-2',text:'Show me the test.'};
  await page.evaluate(()=>refresh());
  await strip.waitFor({state:'visible'});
  fixture.suggestion=null;
  await page.evaluate(()=>refresh());
  await strip.waitFor({state:'hidden'});
  await page.locator('#composer').evaluate(form=>form.requestSubmit());
  if(fixture.accepted.size!==1)throw Error('Empty composer without suggestion sent a message');
  return 'Suggestion checks passed: typed override, exact text, duplicate Send, lost acknowledgement, stale snapshot and cleared suggestion';
}
