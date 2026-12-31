async page=>{
  const origin=new URL(page.url()).origin;
  const context=await page.context().browser().newContext({serviceWorkers:'block',viewport:{width:390,height:844},isMobile:true,hasTouch:true});
  page=await context.newPage();
  const chat='10000000-0000-4000-8000-000000000000',requests=[];
  await page.route(origin+'/api',async route=>{
    const request=route.request().postDataJSON(),result={status:'ok'};
    requests.push(request);
    if(request.action==='watch')return route.fulfill({status:204});
    if(request.action==='list')result.chats=[];
    if(request.action==='state')Object.assign(result,{chat,canSend:true,voice:{phase:'idle',detail:'Ready'},start:0,end:0,revision:1,messages:[],tools:[],visuals:[]});
    await route.fulfill({json:result});
  });
  const rotation=async(orientation,change)=>{
    const response=page.waitForResponse(response=>{
      const request=response.request().postDataJSON();
      return request?.action==='state' && request.controlsOnly && request.orientation===orientation;
    });
    await change();await response;
  };
  try {
    const watching=page.waitForResponse(response=>response.request().postDataJSON()?.action==='watch');
    await page.goto(origin);
    await watching;
    if(!requests.some(p=>p.action==='state' && p.orientation==='portrait') ||
       !requests.some(p=>p.action==='watch' && p.orientation==='portrait'))throw Error('Initial requests omitted portrait orientation');
    await rotation('landscape',()=>page.setViewportSize({width:844,height:390}));
    await rotation('portrait',()=>page.setViewportSize({width:390,height:844}));
    // A keyboard changes the viewport, not the physical screen orientation.
    await page.evaluate(()=>Object.defineProperty(screen.orientation,'type',{configurable:true,value:'portrait-primary'}));
    const count=requests.length;
    await page.setViewportSize({width:390,height:300});
    await page.evaluate(()=>dispatchEvent(new Event('resize')));
    await page.waitForTimeout(100);
    if(requests.length!==count)throw Error('Keyboard resize sent an orientation change');
    await page.evaluate(()=>api('state'));
    if(requests.at(-1).orientation!=='portrait')throw Error('Keyboard resize reported landscape');
    await rotation('landscape',()=>page.evaluate(()=>{
      Object.defineProperty(screen.orientation,'type',{configurable:true,value:'landscape-primary'});
      screen.orientation.dispatchEvent(new Event('change'));
    }));
    // Older Safari exposes an angle instead of Screen Orientation.
    await rotation('portrait',()=>page.evaluate(()=>{
      Object.defineProperty(screen,'orientation',{configurable:true,value:undefined});
      Object.defineProperty(window,'orientation',{configurable:true,value:180});
      dispatchEvent(new Event('orientationchange'));
    }));
    await rotation('landscape',()=>page.evaluate(()=>{
      Object.defineProperty(window,'orientation',{configurable:true,value:-90});
      dispatchEvent(new Event('orientationchange'));
    }));
    await page.evaluate(()=>dispatchEvent(new Event('offline')));
    await page.waitForFunction(()=>!connected);
    await page.evaluate(()=>{
      Object.defineProperty(window,'orientation',{configurable:true,value:0});
      dispatchEvent(new Event('orientationchange'));
      dispatchEvent(new Event('online'));
    });
    await page.waitForFunction(()=>connected);
    if(requests.filter(p=>p.action==='state').at(-1).orientation!=='portrait')throw Error('Reconnect retained the old orientation');
    return 'Orientation: initial delivery, rotation, keyboard resize, legacy Safari and reconnect passed';
  } finally {await context.close();}
}
