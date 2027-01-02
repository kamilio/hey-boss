async (page,fixture)=>{
  const origin=new URL(page.url()).origin, chat='10000000-0000-4000-8000-000000000000';
  Object.assign(fixture,{chat,revision:1,messages:new Map([[chat,[]]])});
  await page.reload();await page.waitForFunction(()=>connected && !!navigator.serviceWorker.controller);
  await page.evaluate(async()=>{
    const cache=await caches.open((await workerRequest(navigator.serviceWorker.controller,'release-status')).cacheName);
    await cache.delete('/app.css');
  });
  await page.reload();
  await page.waitForFunction(()=>getComputedStyle(document.body).display==='flex');
  await page.waitForFunction(()=>releaseChecked && !releaseCheck && !document.querySelector('#retryOffline').disabled);
  if(!await page.evaluate(async()=>!!await caches.match('/app.css')))throw Error('Missing cache entry did not repair online');
  await page.evaluate(async()=>{
    const cache=await caches.open((await workerRequest(navigator.serviceWorker.controller,'release-status')).cacheName);
    await cache.delete('/mic.js');
    window.beforeRetry=true;
  });
  fixture.offline=true;await page.evaluate(()=>enableOffline());
  if(await page.locator('#offlineNotice').isHidden())throw Error('Missing unused resource claimed offline readiness');
  fixture.offline=false;
  await page.evaluate(()=>checkRelease(true));
  if(!await page.evaluate(()=>window.beforeRetry && !sessionStorage.getItem('conversation-repaired-release')))throw Error('Missing asset triggered a full page repair');
  await page.evaluate(async()=>{
    const status=await workerRequest(navigator.serviceWorker.controller,'release-status');
    if(!status.complete || !document.querySelector('#offlineNotice').hidden)throw Error('Background repair left offline mode unavailable');
    await (await caches.open(status.cacheName)).delete('/mic.js');
  });
  fixture.offline=true;await page.evaluate(()=>enableOffline());
  fixture.offline=false;await page.locator('#retryOffline').click();
  await page.waitForFunction(()=>document.querySelector('#offlineNotice').hidden);
  if(!await page.evaluate(async()=>window.beforeRetry && (await workerRequest(navigator.serviceWorker.controller,'release-status')).complete))throw Error('Retry did not repair an unused cached resource');
  fixture.offline=true;
  await page.goto(origin+'/?from=home',{waitUntil:'domcontentloaded'});
  if(!await page.locator('#draft').isVisible())throw Error('Home Screen navigation did not load offline');
  await page.evaluate(()=>enableOffline());
  if(!await page.locator('#offlineNotice').isHidden())throw Error('Complete cached app lost readiness without LAN');
  fixture.offline=false;fixture.failAsset='/tunnel/pkg/hey_tunnel_bg.wasm';
  const fresh=await page.context().browser().newContext({viewport:{width:390,height:844},serviceWorkers:'allow'});
  try {
    const first=await fresh.newPage();await first.goto(origin);
    await first.waitForFunction(()=>connected && !document.querySelector('#offlineNotice').hidden);
    if(await first.evaluate(()=>!!navigator.serviceWorker.controller))throw Error('Incomplete WASM cache claimed offline readiness');
    fixture.failAsset=null;await first.locator('#retryOffline').click();
    await first.waitForFunction(()=>document.querySelector('#offlineNotice').hidden && !!navigator.serviceWorker.controller);
    const paths=await first.evaluate(async()=>{
      const cache=await caches.open((await workerRequest(navigator.serviceWorker.controller,'release-status')).cacheName);
      return (await cache.keys()).map(request=>new URL(request.url).pathname);
    });
    if(!paths.includes('/tunnel/pkg/hey_tunnel_bg.wasm') || paths.includes('/api') || paths.includes('/pair'))throw Error('Offline cache omitted WASM or included private requests');
    await first.getByRole('textbox',{name:'Message'}).fill('Keep this draft during repair.');
    await first.evaluate(async()=>{
      const status=await workerRequest(navigator.serviceWorker.controller,'release-status');
      const cache=await caches.open(status.cacheName);
      await cache.put('/app.css',new Response('body{display:block}',{headers:{'Content-Type':'text/css'}}));
    });
    await first.reload();await first.waitForFunction(()=>connected);
    if(await first.evaluate(()=>getComputedStyle(document.body).display)!=='block')throw Error('Fixture did not load the corrupted cached stylesheet');
    await first.evaluate(()=>{window.beforeRepair=true;});fixture.blockState=true;
    await first.waitForFunction(()=>!window.beforeRepair && sessionStorage.getItem('conversation-repaired-release')==='fixture',null,{timeout:45000});
    if(await first.evaluate(()=>getComputedStyle(document.body).display)!=='flex' || await first.getByRole('textbox',{name:'Message'}).inputValue()!=='Keep this draft during repair.')
      throw Error('Persistent API failures did not repair the cached release and preserve its draft');
    await first.evaluate(()=>{window.afterRepair=true;});
    await first.waitForFunction(()=>failedRequests>=4);
    await first.evaluate(()=>checkRelease(true));
    if(!await first.evaluate(()=>window.afterRepair))throw Error('Persistent API failure caused a reload loop');
    fixture.blockState=false;await first.waitForFunction(()=>connected);
  } finally {fixture.failAsset=null;fixture.blockState=false;await fresh.close();}
  return 'Offline cache checks passed: repair, missing unused resource, cached readiness without LAN, Home Screen query, partial installation failure, retry, WASM dependencies and bounded recovery from persistent API failures';
}
