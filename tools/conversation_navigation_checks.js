// Run with playwright-cli run-code --filename; all requests use this local fixture.
async page=>{
  const origin=new URL(page.url()).origin;
  const context=await page.context().browser().newContext({serviceWorkers:'block',ignoreHTTPSErrors:true,viewport:{width:390,height:844}});
  page=await context.newPage();
  const first='10000000-0000-4000-8000-000000000000',second='20000000-0000-4000-8000-000000000000';
  let chat=first,hold=false,release,revision=1,lists=0;
  const chats=Array.from({length:30},(_,i)=>({id:i===0?first:i===1?second:String(i),title:'Conversation '+i}));
  await page.route(origin+'/api',async route=>{
    const request=route.request().postDataJSON(),result={status:'ok'};
    if(request.action==="watch")return route.fulfill({status:204});
    if(request.action==='list'){
      lists++;
      if(hold)await new Promise(resolve=>release=resolve);
      result.chats=chats;
    } else if(request.action==='open'){chat=request.chat;revision++;result.chat=chat;}
    else if(request.action==='state')Object.assign(result,{chat,queuedSend:true,canSend:true,voice:{phase:'idle',detail:'Ready'},start:0,end:0,revision,messages:[],tools:[],visuals:[],heading:chat===first?'First conversation':'Second conversation'});
    await route.fulfill({json:result});
  });
  try {
    await page.goto(origin);await page.getByRole('heading',{name:'First conversation'}).waitFor();
    await page.getByRole('textbox',{name:'Message'}).fill('Keep the first draft.');
    const open=async()=>{
      hold=true;
      const shown=await page.evaluate(()=>{const start=performance.now();document.querySelector('#history').click();return {open:document.querySelector('#chats').open,elapsed:performance.now()-start};});
      if(!shown.open || shown.elapsed>=100)throw Error('Chats waited for the network before opening: '+JSON.stringify(shown));
      await page.waitForFunction(()=>listing);
      while(!release)await page.waitForTimeout(10);
    };
    const finish=async()=>{hold=false;release();release=null;await page.waitForFunction(()=>!listing);};
    await open();await page.getByText('Loading chats…',{exact:true}).waitFor();
    await page.getByRole('button',{name:'Done',exact:true}).click();await finish();
    if(await page.locator('#chats').evaluate(el=>el.open))throw Error('A late chat list reopened a dismissed drawer');
    await open();
    if(await page.locator('#list button').count()!==30)throw Error('Refreshing hid the cached chat list');
    const scroll=await page.locator('#list').evaluate(el=>{el.scrollTop=180;return el.scrollTop;});
    if(!scroll)throw Error('Chat list fixture did not scroll');
    await finish();
    if(await page.locator('#list').evaluate(el=>el.scrollTop)!==scroll || await page.getByRole('textbox',{name:'Message'}).inputValue()!=='Keep the first draft.')
      throw Error('Background list refresh moved the list or changed the draft');
    await page.getByRole('button',{name:'Done',exact:true}).click();
    await page.evaluate(id=>localStorage.setItem('conversation-draft:'+id,'Keep the second draft.'),second);
    await open();await page.getByRole('button',{name:'Conversation 1',exact:true}).click();
    await page.getByRole('heading',{name:'Second conversation'}).waitFor();
    await finish();
    if(!await page.evaluate(({first,second})=>!$('chats').open && chat===second && $('draft').value==='Keep the second draft.' && localStorage.getItem('conversation-draft:'+first)==='Keep the first draft.' && $('list').querySelector('[aria-current="true"]')?.dataset.chat===second,{first,second}) || lists!==3)
      throw Error('A cached selection or late refresh lost selection/drafts or duplicated the list request');
    return 'Chat navigation passed: immediate drawer, cached selection during refresh, scroll/drafts preserved, dismissal and late-response safety';
  } finally {release?.();await context.close();}
}
