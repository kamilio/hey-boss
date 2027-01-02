// Real renderer in WebKit/Chrome, including the conversation transport and persisted-source contract.
const fs=require('node:fs'),http=require('node:http'),path=require('node:path'),assert=require('node:assert/strict');
const {webkit,chromium}=require(process.env.PLAYWRIGHT_CORE || 'playwright-core');
const root=path.resolve(__dirname,'..');
const source=fs.readFileSync(path.join(root,'tests/fixtures/rc.falstad'),'utf8');
const timer=fs.readFileSync(path.join(root,'tests/fixtures/555.falstad'),'utf8');
const chat='11111111-1111-4111-8111-111111111111',media='22222222-2222-4222-8222-222222222222';
const files={'/':'src/conversation_web/index.html','/components.css':'src/issues/web/components.css','/brand.png':'src/issues/web/icon.png','/circuits.js':'assets/circuit-preview/circuits.js',...Object.fromEntries(['components.js','attachments.js','artifacts.js','html-preview.js'].map(name=>['/'+name,'src/issues/web/'+name]))};
const server=http.createServer((req,res)=>{
  if(req.url==='/api/action'){
    let body='';req.on('data',chunk=>body+=chunk);req.on('end',()=>{
      const command=JSON.parse(body).operation.operation.command,file={id:'f-12345678901234567890123456789012',name:'filter.falstad',size:source.length};
      res.setHeader('Content-Type','application/json');res.end(JSON.stringify(command==='list'?{ok:true,attachments:[file]}:{ok:true,attachment:file,data:Buffer.from(source).toString('base64')}));
    });return;
  }
  if(req.url==='/connection.json'){res.setHeader('Content-Type','application/json');res.end('{}');return;}
  if(req.url==='/api'){
    let body='';req.on('data',chunk=>body+=chunk);req.on('end',()=>{
      const p=JSON.parse(body),result={status:'ok'};
      if(p.action==='state')Object.assign(result,{chat,start:0,end:1,revision:1,canSend:true,voice:{phase:'idle',detail:'Voice off'},messages:[{speaker:'You',text:'Show the RC filter'}],visuals:[{at:1,id:media,kind:'Falstad',title:'RC filter'}],tools:[],heading:'Circuit test'});
      if(p.action==='list')result.chats=[{id:chat,title:'Circuit test'}];
      if(p.action==='image')result.falstad=source;
      res.setHeader('Content-Type','application/json');res.end(JSON.stringify(result));
    });return;
  }
  const file=files[req.url] || (/^\/(app.js|media.js|media.css|transport.js|app.css|mic.js|icon.png|manifest.webmanifest)$/.test(req.url)?'src/conversation_web'+req.url:null)
    || (req.url.startsWith('/tunnel/')?'assets/conversation-tunnel/'+req.url.slice(8):null);
  if(!file||!fs.existsSync(path.join(root,file))){res.writeHead(404);res.end();return;}
  res.setHeader('Content-Type',req.url.endsWith('.js')?'text/javascript':req.url.endsWith('.css')?'text/css':req.url.endsWith('.png')?'image/png':'text/html');
  res.setHeader('Content-Security-Policy',"default-src 'self'; script-src 'self' 'wasm-unsafe-eval'; connect-src 'self' wss:; img-src 'self' data: https: http:; frame-src 'self' https: http:; frame-ancestors 'none'; base-uri 'none'; form-action 'self'");
  res.end(fs.readFileSync(path.join(root,file)));
});
(async()=>{
  await new Promise(resolve=>server.listen(0,'127.0.0.1',resolve));
  const origin='http://127.0.0.1:'+server.address().port;
  try{for(const [name,engine] of [['webkit',webkit],['chrome',chromium]]){
    const browser=await engine.launch({headless:true,...(name==='chrome'?{channel:'chrome'}:{})});
    try{
      const page=await browser.newPage({viewport:{width:390,height:844},serviceWorkers:'block'}),errors=[];
      page.on('pageerror',e=>errors.push(e.message));
      await page.addInitScript(()=>{window.violations=[];document.addEventListener('securitypolicyviolation',e=>window.violations.push({directive:e.violatedDirective,file:e.sourceFile,line:e.lineNumber,sample:e.sample}));});
      await page.goto(origin);
      const card=page.locator('.visual-card'),svg=card.locator('svg[role=img]');await svg.waitFor();
      assert.equal(await card.locator('pre').textContent(),source);
      const frame=()=>svg.evaluate(el=>el.outerHTML);
      const first=await frame();await page.waitForTimeout(180);assert.notEqual(await frame(),first,'Live circuit must advance');
      await card.getByRole('button',{name:'Pause',exact:true}).click();
      const paused=await frame();await page.waitForTimeout(180);assert.equal(await frame(),paused,'Pause stops animation');
      await card.getByRole('button',{name:'Play',exact:true}).click();
      await page.waitForTimeout(180);assert.notEqual(await frame(),paused,'Play resumes animation');
      for(const colorScheme of ['light','dark'])for(const width of [320,390,1440]){
        await page.emulateMedia({colorScheme});await page.setViewportSize({width,height:900});
        await page.waitForTimeout(50);
        assert(await page.evaluate(()=>document.documentElement.scrollWidth<=innerWidth),'Preview fits viewport');
        const box=await card.evaluate(el=>{const r=el.querySelector('div').shadowRoot.querySelector('svg').getBoundingClientRect();return {width:r.width,height:r.height};});
        assert(box.width>100,`Rendered circuit is visible: ${name}/${colorScheme}/${width}`);
      }
      await page.getByRole('button',{name:'Maximize conversation',exact:true}).click();
      await page.locator('#presentationCircuit').locator('svg[role=img]').waitFor();
      await page.evaluate(()=>new Promise(resolve=>requestAnimationFrame(()=>requestAnimationFrame(resolve))));
      const inline=await frame();await page.waitForTimeout(180);assert.equal(await frame(),inline,'Hidden transcript pauses');
      await page.getByRole('button',{name:'Minimize conversation',exact:true}).click();
      await page.reload();await card.locator('svg[role=img]').waitFor();
      assert.equal(await card.locator('pre').textContent(),source,'Reload restores circuit source');
      await page.evaluate(source=>showFile({name:'filter.circuit',type:'text/plain'},'data:text/plain;base64,'+btoa(source)),source);
      await page.getByRole('dialog',{name:'filter.circuit'}).locator('svg[role=img]').waitFor();
      await page.getByRole('button',{name:'Close circuit',exact:true}).click();
      await page.evaluate(source=>showFile({name:'555.falstad',type:'text/plain'},'data:text/plain;base64,'+btoa(source)),timer);
      const timerSVG=page.getByRole('dialog',{name:'555.falstad'}).locator('svg[role=img]');await timerSVG.waitFor();
      await page.getByRole('dialog',{name:'555.falstad'}).getByRole('button',{name:'Pause',exact:true}).click();
      assert(await timerSVG.locator('svg').count()>0,'The timer fixture includes scope plots');
      assert(await timerSVG.locator('svg').evaluateAll(plots=>plots.every(plot=>Math.abs(plot.getBoundingClientRect().width-Number(plot.getAttribute('width'))*plot.getScreenCTM().a)<1)),'Fitting the circuit must preserve embedded scope widths');
      await page.getByRole('dialog',{name:'555.falstad'}).getByRole('button',{name:'Play',exact:true}).click();
      const timerFrame=await timerSVG.evaluate(el=>el.outerHTML);
      await page.waitForTimeout(180);assert.notEqual(await timerSVG.evaluate(el=>el.outerHTML),timerFrame,'555 fixture animates');
      await page.getByRole('button',{name:'Close circuit',exact:true}).click();
      for(const name of ['components.js','html-preview.js','artifacts.js','attachments.js'])await page.addScriptTag({url:'/'+name});
      await page.evaluate(async source=>{
        const article=document.createElement('article');article.id='circuit-document';article.className='markdown';document.body.append(article);
        const code=document.createElement('code');code.className='language-falstad';code.textContent=source;
        const pre=document.createElement('pre');pre.append(code);
        await HeyBossArtifacts.renderMarkdown(article,pre.outerHTML);
      },source);
      const documentPreview=page.locator('#circuit-document .circuit-preview');await documentPreview.locator('svg[role=img]').waitFor({state:'attached'});
      await page.evaluate(()=>{
        const article=document.getElementById('circuit-document');window.originalCircuit=article.firstChild;
        HeyBossHTML.update(article,article.querySelector('pre').outerHTML+'<p>Updated text</p>');
      });
      assert(await page.evaluate(()=>document.querySelector('#circuit-document .circuit-preview')===window.originalCircuit),'Markdown updates retain the live circuit');
      await page.evaluate(()=>{const list=document.createElement('div');list.id='circuit-attachments';document.body.append(list);HeyBossAttachments.mount(list,{project:'fixture',target:{kind:'issue',id:'1'},readonly:true});});
      await page.getByRole('button',{name:'filter.falstad',exact:true}).click();
      await page.getByRole('dialog',{name:'filter.falstad'}).locator('svg[role=img]').waitFor();
      await page.getByRole('button',{name:'Close circuit',exact:true}).click();
      await page.evaluate(()=>{document.getElementById('circuit-attachments').remove();document.getElementById('circuit-document').remove();});
      await page.evaluate(source=>{
        const host=document.createElement('div');host.id='pan-circuit';host.style.width='300px';document.body.prepend(host);
        window.panPreview=HeyBossCircuits.mount(host,source+'\nr 1000 1000 1100 1000 0 1000');
      },source);
      await page.evaluate(source=>{
        const host=document.createElement('div');host.id='sketch-circuit';document.body.prepend(host);
        window.sketchPreview=HeyBossCircuits.mount(host,source,{fontFamily:'Georgia',ink:'#123456',paper:'#ffeedd',fill:'#abcdef',roughness:1.2,seed:7});
      },source);
      const sketch=page.locator('#sketch-circuit svg[role=img]').first();
      for(const colorScheme of ['light','dark']){
        await page.emulateMedia({colorScheme});
        await page.waitForTimeout(200);
        const svg=await sketch.evaluate(el=>el.outerHTML);
        for(const token of ['Georgia','#123456','#ffeedd','#abcdef',' Q ','data-element='])assert(svg.includes(token),colorScheme+' '+token);
      }
      await page.evaluate(source=>{
        const host=document.querySelector('#sketch-circuit');
        window.sketchPreview=HeyBossCircuits.mount(host,source,{fontFamily:'Gallery Ink, Chalkboard SE, cursive'});
      },source);
      await page.waitForFunction(()=>[...document.fonts].some(f=>f.family.includes('Gallery Ink')&&f.status==='loaded'),null,{timeout:5000});
      await page.evaluate(source=>{
        window.sketchPreview=HeyBossCircuits.mount(document.querySelector('#sketch-circuit'),source,{fontFamily:'Gallery Ink, cursive'});
      },source);
      assert.equal(await page.evaluate(()=>[...document.fonts].filter(f=>f.family.includes('Gallery Ink')).length),1,'Circuit remounts reuse Gallery Ink');
      assert.equal(await sketch.evaluate(el=>el.outerHTML.includes('data:font')),false,'No embedded font on live frames');
      assert.match(await page.evaluate(()=>getComputedStyle(document.querySelector('#sketch-circuit').shadowRoot.querySelector('svg[role=img] text')).fontFamily),/Gallery Ink/);
      await page.evaluate(()=>{sketchPreview.dispose();document.querySelector('#sketch-circuit').remove();});
      const pan=page.locator('#pan-circuit');
      const labelSize=()=>pan.evaluate(host=>Math.min(...Array.from(host.shadowRoot.querySelectorAll('svg[role=img] text'),label=>parseFloat(getComputedStyle(label).fontSize)*label.getScreenCTM().a)));
      const initial=await labelSize();
      assert(initial>=11.99,'Default labels remain readable at 300px, got '+initial);
      await pan.getByRole('button',{name:'Zoom in'}).click();
      assert(await labelSize()>initial,'Zoom enlarges labels');
      await pan.getByRole('button',{name:'Zoom out'}).click();
      assert(Math.abs(await labelSize()-initial)<.01,'Zoom restores original scale');
      await pan.getByRole('button',{name:'Actual size',exact:true}).click();
      assert(await pan.locator('svg[role=img]').evaluate(svg=>Math.abs(svg.getScreenCTM().a-1)<.001),'Actual size uses native units');
      const stageBox=await pan.locator('.stage').boundingBox();
      await page.mouse.move(stageBox.x+180,stageBox.y+180);
      await page.mouse.down();await page.mouse.move(stageBox.x+80,stageBox.y+80);await page.mouse.up();
      assert(await pan.locator('.stage').evaluate(stage=>stage.scrollLeft>=99&&stage.scrollTop>=99),'Mouse drag pans both axes');
      await pan.locator('.stage').evaluate(stage=>stage.scrollTo(0,0));
      await pan.evaluate(host=>host.style.transform='scale(.5)');
      const scaled=await pan.locator('.stage').boundingBox();
      await page.mouse.move(scaled.x+90,scaled.y+90);
      await page.mouse.down();await page.mouse.move(scaled.x+40,scaled.y+40);await page.mouse.up();
      assert(await pan.locator('.stage').evaluate(stage=>Math.abs(stage.scrollLeft-100)<2&&Math.abs(stage.scrollTop-100)<2),'Scaled slide drag tracks the pointer');
      await pan.evaluate(host=>host.style.transform='');
      await pan.locator('.stage').evaluate(stage=>stage.scrollTo(0,0));
      const panResult=await page.evaluate(()=>{
        const shadow=document.querySelector('#pan-circuit').shadowRoot,stage=shadow.querySelector('.stage');
        const component=panPreview.targets().at(-1).component;
        panPreview.mark({highlight:component,point:null});
        const moved=stage.scrollLeft>0&&stage.scrollTop>0;
        const mark=stage.querySelector('[data-circuit-mark]');
        stage.scrollLeft=0;stage.scrollTop=0;panPreview.mark({highlight:component,point:null});
        return {moved,reused:!!mark && mark===stage.querySelector('[data-circuit-mark]'),repeated:stage.scrollLeft===0&&stage.scrollTop===0};
      });
      assert(panResult.reused,'Replaying a component cue retains its marker');
      assert(panResult.moved,'Changed offscreen highlight pans both axes');assert(panResult.repeated,'Repeated mark preserves manual pan');
      await page.waitForTimeout(180);
      assert(await pan.locator('.stage').evaluate(stage=>stage.scrollLeft===0&&stage.scrollTop===0),'Animation preserves manual pan');
      assert(await page.evaluate(()=>{const stage=document.querySelector('#pan-circuit').shadowRoot.querySelector('.stage');panPreview.mark({highlight:panPreview.targets().at(-1).component,point:panPreview.targets().at(-1).component});return stage.scrollLeft>0&&stage.scrollTop>0;}),'Changed point pans with unchanged highlight');
      await pan.getByRole('button',{name:'Fit',exact:true}).click();
      assert(await pan.locator('.stage').evaluate(stage=>stage.scrollWidth===stage.clientWidth&&stage.scrollHeight===stage.clientHeight),'Fit shows the whole drawing');
      assert(await page.evaluate(()=>{const stage=document.querySelector('#pan-circuit').shadowRoot.querySelector('.stage');stage.scrollTop=0;panPreview.mark({highlight:0,point:null});return stage.scrollTop===0;}),'Fit mode does not pan');
      await page.evaluate(()=>document.querySelector('#pan-circuit').remove());
      await page.evaluate(()=>{const host=document.createElement('div');host.id='bad-circuit';document.body.append(host);HeyBossCircuits.mount(host,'unsupported 0 0 10 10 0');});
      assert.match(await page.locator('#bad-circuit').getByRole('alert').textContent(),/unsupported/i);
      await page.evaluate(source=>{
        const host=document.createElement('div');host.id='hostile-circuit';document.body.append(host);
        HeyBossCircuits.mount(host,source+'\nx 0 0 20 20 0 16 %3Cscript%3Ewindow.pwned%3Dtrue%3C%2Fscript%3E');
      },source);
      assert.equal(await page.evaluate(()=>!!window.pwned),false);
      await page.evaluate(()=>{document.querySelector('#hostile-circuit').remove();document.querySelector('#bad-circuit').remove();document.querySelector('.visual-card').remove();});
      await page.waitForTimeout(100);
      assert.deepEqual(errors,[]);assert.deepEqual(await page.evaluate(()=>window.violations),[]);
      console.log(name+': RC/555 animation, pause/resume, resize/theme, presentation, reload, attachments, Markdown retention, mark auto-pan/repeat/animation/fit, invalid/hostile input, CSP, disposal passed');
    }finally{await browser.close();}
  }}finally{server.close();}
})().catch(error=>{console.error(error);process.exitCode=1;server.close();});
