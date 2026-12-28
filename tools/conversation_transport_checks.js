async (page,fixture)=>{
  const chat='10000000-0000-4000-8000-000000000000';
  Object.assign(fixture,{chat,revision:1,attempts:0,accepted:new Map(),messages:new Map([[chat,[]]])});
  await page.evaluate(chat=>localStorage.setItem('conversation-chat',chat),chat);
  fixture.failAsset='/transport.js';
  await page.reload();
  await page.waitForFunction(()=>connected===false);
  await page.getByRole('textbox',{name:'Message'}).fill('Hi');
  await page.getByRole('button',{name:'Send message'}).click();
  await page.reload();
  await page.waitForFunction(()=>connected===false);
  if(await page.locator('#outbox article').count()!==1)throw Error('Transport failure lost the queued message on reload');
  await page.locator('#connectionStatus').waitFor();
  if(!await page.locator('#connection').getByText('Offline',{exact:false}).isVisible())throw Error('Unavailable connection has no visible status');
  await page.getByRole('button',{name:'Retry connection',exact:true}).click();
  await page.waitForFunction(()=>!document.querySelector('#retryConnection').disabled);
  if(fixture.attempts || await page.locator('#outbox article').count()!==1)throw Error('Failed retry duplicated or dropped the queued message');
  fixture.failAsset=null;
  await page.getByRole('button',{name:'Retry connection',exact:true}).click();
  await page.waitForFunction(()=>connected && !document.querySelector('#outbox').children.length,{},{timeout:10000});
  if(fixture.attempts!==1 || fixture.messages.get(chat).length!==1 || fixture.messages.get(chat)[0].text!=='Hi')
    throw Error('Transport recovery did not deliver the saved message exactly once');
  if(await page.locator('#connectionStatus').isVisible() || await page.locator('#remoteNotice').isVisible())throw Error('Recovery left connection signposting visible');
  return 'Transport recovery checks passed: failed module load, offline queue, reload, visible offline status, safe retry and quiet recovery';
}
