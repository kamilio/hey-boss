async (page) => {
  const first='10000000-0000-4000-8000-000000000000', second='20000000-0000-4000-8000-000000000000';
  const models=[{id:'gpt-6.2-sol',name:'GPT-6.2 Sol'},{id:'poe/Gemini-4-Neon',name:'Gemini 4 Neon'}];
  const selected=new Map([[first,models[0].id],[second,models[0].id]]);
  let current=first,busy=false,fail=false;
  await page.route('**/api',async route=>{
    const p=route.request().postDataJSON(), chat=p.chat || current, r={status:'ok'};
    if(p.action==="watch")return route.fulfill({status:204});
    if(p.action==='list')r.chats=[{id:first,title:'First chat'},{id:second,title:'Second chat'}];
    if(p.action==='open'){current=p.chat;r.chat=current;}
    if(p.action==='model'){
      if(fail){r.status='error';r.error='Could not save model.';}else selected.set(chat,p.text);
    }
    if(p.action==='state')Object.assign(r,{chat,model:selected.get(chat),models,canSelectModel:!busy,voice:{phase:busy?'thinking':'idle'},start:0,end:0,revision:1,messages:[],tools:[],visuals:[]});
    await route.fulfill({json:r});
  });
  await page.reload();
  await page.waitForFunction(()=>snapshot?.models?.length===2);
  await page.getByRole('button',{name:'Conversation settings',exact:true}).click();
  await page.getByLabel('Model',{exact:true}).selectOption('poe/Gemini-4-Neon');
  await page.waitForFunction(()=>snapshot.model==='poe/Gemini-4-Neon');
  await page.reload();
  await page.waitForFunction(()=>snapshot?.model==='poe/Gemini-4-Neon');
  await page.getByRole('button',{name:'Conversation settings',exact:true}).click();
  if(await page.getByLabel('Model',{exact:true}).inputValue()!=='poe/Gemini-4-Neon')throw Error('Selection lost on reload');
  fail=true;
  await page.getByLabel('Model',{exact:true}).selectOption('gpt-6.2-sol');
  await page.getByText('Could not save model.',{exact:true}).waitFor();
  await page.waitForFunction(()=>document.querySelector('#model').value==='poe/Gemini-4-Neon');
  fail=false;busy=true;await page.evaluate(()=>refresh());
  if(!await page.getByLabel('Model',{exact:true}).isDisabled())throw Error('Busy model picker enabled');
  busy=false;await page.evaluate(()=>refresh());
  await page.locator('#closeSettings').click();
  await page.evaluate(id=>switchConversation('open',{chat:id}),second);
  await page.getByRole('button',{name:'Conversation settings',exact:true}).click();
  if(await page.getByLabel('Model',{exact:true}).inputValue()!=='gpt-6.2-sol')throw Error('Model leaked between chats');
  const bounds=await page.locator('#settingsSheet').boundingBox();
  if(bounds.x<0 || bounds.x+bounds.width>390)throw Error('Settings overflow phone viewport');
  await page.locator('#closeSettings').click();
  return 'Model settings: selection, reload, chat isolation, save failure, active turn and phone layout';
}
