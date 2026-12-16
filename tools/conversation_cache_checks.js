async (page,fixture)=>{
  const origin=new URL(page.url()).origin, chat='10000000-0000-4000-8000-000000000000';
  Object.assign(fixture,{chat,revision:1,messages:new Map([[chat,[]]])});
  await page.reload();await page.waitForFunction(()=>connected && !!navigator.serviceWorker.controller);
  await page.evaluate(async()=>{
    const cache=await caches.open((await caches.keys()).find(name=>name.startsWith('conversations-shell-')));
    await cache.delete('/app.css');
  });
  await page.reload();
  await page.waitForFunction(()=>getComputedStyle(document.body).display==='flex');
  if(!await page.evaluate(async()=>!!await caches.match('/app.css')))throw Error('Missing cache entry did not repair online');
  await page.evaluate(async()=>{
    const cache=await caches.open((await caches.keys()).find(name=>name.startsWith('conversations-shell-')));
    await cache.delete('/mic.js');
  });
  fixture.offline=true;await page.evaluate(()=>enableOffline());
  if(await page.locator('#offlineNotice').isHidden())throw Error('Missing unused resource claimed offline readiness');
  fixture.offline=false;await page.locator('#retryOffline').click();
  await page.waitForFunction(()=>document.querySelector('#offlineNotice').hidden);
  if(!await page.evaluate(async()=>!!await caches.match('/mic.js')))throw Error('Retry did not repair an unused cached resource');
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
      const cache=await caches.open((await caches.keys()).find(name=>name.startsWith('conversations-shell-')));
      return (await cache.keys()).map(request=>new URL(request.url).pathname);
    });
    if(!paths.includes('/tunnel/pkg/hey_tunnel_bg.wasm') || paths.includes('/api') || paths.includes('/pair'))throw Error('Offline cache omitted WASM or included private requests');
  } finally {fixture.failAsset=null;await fresh.close();}
  return 'Offline cache checks passed: repair, missing unused resource, cached readiness without LAN, Home Screen query, partial installation failure, retry and WASM dependencies';
}
