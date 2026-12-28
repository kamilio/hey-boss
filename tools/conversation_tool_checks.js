// Exercise real tool disclosures with deliberately delayed local responses.
async page=>{
  const origin=new URL(page.url()).origin;
  const context=await page.context().browser().newContext({serviceWorkers:'block',ignoreHTTPSErrors:true,viewport:{width:390,height:844}});
  page=await context.newPage();
  const first='10000000-0000-4000-8000-000000000000',second='20000000-0000-4000-8000-000000000000';
  let state='Running',revision=1,attempts=0,release,invalid=false;
  const requests=[];
  const running=Promise.withResolvers(),failed=Promise.withResolvers();
  await page.route(origin+'/api',async route=>{
    const p=route.request().postDataJSON();
    if(p.action==='watch')return route.fulfill({status:204});
    const chat=p.chat||first;
    const json={status:'ok',chat};
    if(p.action==='state'){
      if(!p.compactTools)invalid=true;
      Object.assign(json,{voice:{phase:'idle'},start:0,end:1,revision,messages:[{speaker:'You',text:'Inspect'}],visuals:[],tools:[
        {at:1,id:'one',label:'Check the build',state},
        {at:1,id:'two',label:'Read diagnostics',state:'Completed'},
        {at:1,id:'legacy',label:'Old server',state:'Completed',detail:'Already received'}
      ]});
    }
    if(p.action==='tool_detail'){
      requests.push([p.chat,p.toolID]);
      if(p.toolID==='two' && ++attempts===1) return route.fulfill({json:{status:'error',error:'Unavailable'}});
      if(p.toolID==='two' && attempts===2)return route.fulfill({json:{...json,chat:second,toolID:p.toolID,detail:'Wrong chat'}});
      const held=p.toolID==='one' && (state==='Running' || state==='Failed');
      if(held)await new Promise(resolve=>{release=resolve;(state==='Running'?running:failed).resolve();});
      Object.assign(json,{toolID:p.toolID,detail:held?'Stale result':chat===second?'Other chat':'<script>Private result</script>'});
    }
    await route.fulfill({json});
  });
  const update=async()=>{revision++;await page.evaluate(()=>refresh());};
  try {
    await page.goto(origin);
    const rows=page.locator('.tool'),active=rows.nth(0),retry=rows.nth(1);
    await active.locator('summary').waitFor();
    await update();
    await rows.nth(2).locator('summary').click();
    await page.getByText('Already received').waitFor();
    if(invalid || requests.length)throw Error('Collapsed tools or legacy output triggered extra work');
    await active.locator('summary').click();
    await active.getByText('Loading details…').waitFor();
    await running.promise;
    await update();
    if(requests.length!==1)throw Error('Duplicate request while loading');
    state='Completed';await update();
    await active.getByText('<script>Private result</script>').waitFor();
    release();release=null;
    await active.locator('summary').click();await active.locator('summary').click();
    await update();
    if(requests.length!==2 || await active.locator('script').count() || !await active.getByText('<script>Private result</script>').isVisible())
      throw Error('Disclosure lost its result or rendered command output as HTML');
    await retry.locator('summary').click();
    const again=retry.getByRole('button',{name:'Retry'});
    await again.click();await again.waitFor();
    if(await retry.getByText('Wrong chat').count())throw Error('Wrong chat detail was rendered');
    await again.click();await retry.getByText('<script>Private result</script>').waitFor();
    if(await page.evaluate(()=>JSON.stringify([...chatCache,localStorage,sessionStorage]).includes('Private result')))
      throw Error('Tool detail leaked to cached state or persistent storage');
    state='Failed';await update();
    await failed.promise;
    await page.evaluate(chat=>switchConversation('open',{chat}),second);
    release();release=null;
    state='Completed';await update();
    await active.locator('summary').click();await active.getByText('Other chat').waitFor();
    if(await page.locator('#messages').getByText('Stale result').count() || requests.at(-1)[0]!==second || invalid)
      throw Error('Late result leaked across chats');
    return 'Tool disclosures: compact state, lazy fetch, legacy fallback, terminal refresh, safe output, cache, retry and chat isolation';
  } finally {release?.();await context.close();}
}
