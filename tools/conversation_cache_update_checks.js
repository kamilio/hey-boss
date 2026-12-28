// Real service workers and release changes; chat and pairing stay in the local fixture.
async (page,fixture)=>{
  const chat='10000000-0000-4000-8000-000000000000';
  Object.assign(fixture,{chat,revision:1,release:'fixture',pairing:true,paired:false,busy:true,
    attempts:0,accepted:new Map(),messages:new Map([[chat,[]]])});
  await page.reload();
  await page.getByLabel('Pairing code',{exact:true}).fill('test-pairing-code');
  await page.getByRole('button',{name:'Connect',exact:true}).click();
  await page.waitForFunction(()=>connected && !!navigator.serviceWorker.controller && document.querySelector('#offlineNotice').hidden);
  const field=page.getByRole('textbox',{name:'Message'});
  for(const text of ['Queued before release.','Second queued message.']){
    await field.fill(text);await page.getByRole('button',{name:'Send message'}).click();
  }
  await field.fill('Draft survives a release.');
  const stored=await page.evaluate(()=>Object.fromEntries(Object.entries(localStorage).filter(([key])=>key.startsWith('conversation-send:'))));
  if(Object.keys(stored).length!==2)throw Error('Release fixture did not persist both queued messages');
  const other=await page.context().newPage();await other.goto(page.url());
  await other.waitForFunction(()=>connected);
  // A second tab starting voice must veto activation for every tab.
  await other.evaluate(()=>{starting={};});
  fixture.release='fixture-next';fixture.failAsset='/tunnel/pkg/hey_tunnel_bg.wasm';
  await page.evaluate(()=>checkRelease(true));
  if(await page.evaluate(()=>window.fixtureRelease)!=='fixture')throw Error('Incomplete update replaced the running app');
  fixture.offline=true;
  await page.reload({waitUntil:'domcontentloaded'});
  if(await page.evaluate(()=>window.fixtureRelease)!=='fixture' || !await page.evaluate(()=>getComputedStyle(document.body).getPropertyValue('--fixture-release').trim()==='"fixture"'))
    throw Error('Incomplete update destroyed the previous offline shell');
  if(await field.inputValue()!=='Draft survives a release.' || await page.locator('#outbox article').count()!==2)
    throw Error('Failed release lost draft or outbox');
  fixture.failAsset=null;fixture.offline=false;
  // Trigger the same check used when a Home Screen tab resumes, without closing it.
  await page.evaluate(()=>{void checkRelease(true);});
  await page.waitForFunction(async()=>!!(await navigator.serviceWorker.getRegistration()).waiting);
  await page.waitForFunction(()=>!releasePreparing);
  if(await page.evaluate(()=>window.fixtureRelease)!=='fixture' || await other.evaluate(()=>window.fixtureRelease)!=='fixture')
    throw Error('Release interrupted another tab starting voice');
  await other.evaluate(()=>{starting=null;void checkRelease(true);});
  await page.waitForFunction(()=>window.fixtureRelease==='fixture-next' && connected && !!navigator.serviceWorker.controller);
  await other.waitForFunction(()=>window.fixtureRelease==='fixture-next' && connected);
  await other.close();
  if(!await page.evaluate(()=>getComputedStyle(document.body).getPropertyValue('--fixture-release').trim()==='"fixture-next"'))
    throw Error('Release mixed new JavaScript with old CSS');
  if(await field.inputValue()!=='Draft survives a release.' || await page.locator('#outbox article').count()!==2 || await page.locator('#pair').evaluate(el=>el.open))
    throw Error('Successful release lost draft, outbox, or pairing');
  if(JSON.stringify(await page.evaluate(()=>Object.fromEntries(Object.entries(localStorage).filter(([key])=>key.startsWith('conversation-send:')))))!==JSON.stringify(stored))
    throw Error('Release rewrote queued message identifiers or content');
  fixture.busy=false;
  await page.waitForFunction(()=>!document.querySelector('#outbox').children.length);
  if(fixture.attempts!==2 || [...fixture.accepted.values()].join('|')!=='Queued before release.|Second queued message.' || fixture.messages.get(chat).length!==2)
    throw Error('Release recovery duplicated, reordered, or lost queued messages');
  if(await field.inputValue()!=='Draft survives a release.')throw Error('Recovered sends cleared the unsent draft');
  fixture.offline=true;await page.reload({waitUntil:'domcontentloaded'});
  if(await page.evaluate(()=>window.fixtureRelease)!=='fixture-next')throw Error('Updated release was not available offline');
  fixture.offline=false;
  return 'Release recovery checks passed: open-tab update, voice deferral across tabs, incomplete install rollback, offline shells, matching assets, pairing, draft, stable outbox IDs and exactly-once sends';
}
