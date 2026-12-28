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
  fixture.failAsset=null;
  await page.waitForFunction(()=>connected && !document.querySelector('#outbox').children.length,{},{timeout:10000});
  if(fixture.attempts!==1 || fixture.messages.get(chat).length!==1 || fixture.messages.get(chat)[0].text!=='Hi')
    throw Error('Transport recovery did not deliver the saved message exactly once');
  return 'Transport recovery checks passed: failed module load, offline queue, reload, automatic recovery and one delivery';
}
