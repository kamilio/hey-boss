async page=>{
  const origin=new URL(page.url()).origin,context=await page.context().browser().newContext({serviceWorkers:'block',viewport:{width:390,height:844}});
  page=await context.newPage();
  const chat='10000000-0000-4000-8000-000000000000',errors=[],moves=[];
  let state={id:'deck',index:1,serial:1},revision=1,images=0;
  let visuals=[{id:'deck',kind:'Slides',at:0,title:'Slides example'}];
  const slides=Buffer.from(JSON.stringify({markdown:'# First slide\n\n- First step\n- Second step\n\n---\n\n# Next slide\n\nAnother idea.',assets:{}})).toString('base64');
  page.on('pageerror',error=>errors.push(error.message));
  await context.route('**/api',async route=>{
    const request=route.request().postDataJSON(),result={status:'ok'};
    if(request.action==='list')result.chats=[{id:chat,title:'Slides'}];
    if(request.action==='state'){
      Object.assign(result,{chat,revision,start:0,end:1,canSend:true,voice:{phase:'idle',message:'Ready'},slideState:state});
      if(request.revision!==revision)Object.assign(result,{messages:[{speaker:'Hey Boss',text:'A short presentation.'}],tools:[],visuals});
    }
    if(request.action==='image'){
      images++;
      if(request.media==='diagram')result.svg=Buffer.from('<svg xmlns="http://www.w3.org/2000/svg" width="800" height="400"><rect width="800" height="400" fill="#eeecff"/></svg>').toString('base64');
      else result.slides=slides;
    }
    if(request.action==='slide')moves.push(request);
    await route.fulfill({json:result});
  });
  const position=()=>page.locator('#presentationSlides [role=status]');
  try {
    await page.goto(origin);
    await page.getByRole('button',{name:'Open slides: Slides example',exact:true}).click();
    await page.getByRole('button',{name:'Next slide',exact:true}).waitFor();
    await page.waitForFunction(()=>document.querySelector('#presentationSlides [role=status]')?.textContent==='1 / 2');
    await page.getByRole('button',{name:'Next slide',exact:true}).click();
    await page.waitForFunction(()=>document.querySelector('#presentationSlides [role=status]')?.textContent==='2 / 2');
    await page.evaluate(()=>refresh());
    if(await position().textContent()!=='2 / 2')throw Error('Unchanged polling reset manual slide navigation');
    if(moves.length!==1 || moves[0].chat!==chat || moves[0].media!=='deck' || moves[0].slide!==2)throw Error('Manual slide navigation was not sent to the conversation');
    state={id:'deck',index:1,highlight:'s1-e2',point:'s1-e3',serial:2};
    await page.evaluate(()=>refresh());
    await page.locator('#presentationSlides .slide-highlight').waitFor();
    if(await position().textContent()!=='1 / 2' || await page.locator('#presentationSlides .slide-point').count()!==1)throw Error('Cue did not update index and marks without a transcript revision');
    await page.getByRole('button',{name:'Next slide',exact:true}).click();
    await page.evaluate(()=>refresh());
    if(await position().textContent()!=='2 / 2')throw Error('Polling reapplied the previous cue');
    state={id:'deck',index:2,serial:3};await page.evaluate(()=>refresh());
    if(await page.locator('#presentationSlides .slide-highlight,#presentationSlides .slide-point').count())throw Error('Clear state retained cue marks');
    state=undefined;await page.evaluate(()=>refresh());
    if(!await page.locator('#presentationMedia').evaluate(element=>element.hidden))throw Error('Hidden slide state kept the deck visible');
    await page.evaluate(()=>refresh());
    if(!await page.locator('#presentationMedia').evaluate(element=>element.hidden))throw Error('Polling restored hidden slides');
    state={id:'deck',index:2,serial:4};await page.evaluate(()=>refresh());
    await page.waitForFunction(()=>document.querySelector('#presentationSlides [role=status]')?.textContent==='2 / 2');
    if(images!==1)throw Error('Slide cues refetched the deck');
    visuals=[...visuals,{id:'diagram',kind:'Mermaid',at:0,title:'Diagram example'}];revision++;
    state={id:'diagram',index:1,serial:5,highlight:'node-a',point:'node-b',highlightBox:{ref:'s1-e1',x:.1,y:.2,w:.3,h:.4},pointBox:{ref:'s1-e1',x:.6,y:.2,w:.3,h:.4}};
    await page.evaluate(()=>refresh());
    await page.locator('#presentationPaper .media-highlight').waitFor();
    await page.locator('#presentationPaper .media-point').waitFor();
    if(await page.locator('#presentationTitle').textContent()!=='Diagram example')throw Error('Standalone cue did not select its visual');
    state={id:'diagram',index:1,serial:6,highlight:'s1-e1'};await page.evaluate(()=>refresh());
    await page.waitForFunction(()=>{
      const image=document.querySelector('#presentationImage').getBoundingClientRect(),mark=document.querySelector('.media-highlight')?.getBoundingClientRect();
      return image.width>0 && Math.abs(image.width-mark?.width)<1 && !document.querySelector('.media-point');
    });
    state={id:'diagram',index:1,serial:7};await page.evaluate(()=>refresh());
    if(await page.locator('.media-cue').count())throw Error('Standalone clear retained cue marks');
    if(images!==2)throw Error('Standalone cues refetched the image');
    if(errors.length)throw Error(errors.join('\n'));
    return 'Slides and standalone media: cue boxes, cue serials, manual navigation, unchanged polling and hide/show passed';
  } finally {await context.close();}
}
