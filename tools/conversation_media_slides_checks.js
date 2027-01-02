// Shared renderer checks: local fixture, real WebKit/Chromium, no conversation server.
const assert=require('node:assert/strict'),fs=require('node:fs'),http=require('node:http'),path=require('node:path');
const {webkit,chromium}=require(process.env.PLAYWRIGHT_CORE || 'playwright-core');
const root=path.resolve(__dirname,'..');
const svg='<svg xmlns="http://www.w3.org/2000/svg" width="800" height="220" viewBox="0 0 800 220"><rect width="800" height="220" rx="18" fill="#f0f2f7"/><path d="M220 110H580" stroke="#4655b5" stroke-width="5"/><g font-family="sans-serif" font-size="28" text-anchor="middle"><rect x="40" y="65" width="220" height="90" rx="14" fill="#dfe4fa"/><rect x="540" y="65" width="220" height="90" rx="14" fill="#dfe4fa"/><text x="150" y="120">Message</text><text x="650" y="120">Reply</text></g></svg>';
const payload={markdown:fs.readFileSync(path.join(root,'tests/fixtures/conversation-slides.md'),'utf8'),assets:{'diagram.svg':'data:image/svg+xml;base64,'+Buffer.from(svg).toString('base64')}};
const encode=data=>Buffer.from(JSON.stringify(data)).toString('base64');
const checkBox=async(page,selector,box)=>{
  await page.waitForFunction(({selector,box})=>{
    const image=document.querySelector(selector),overlay=document.querySelector('.media-highlight');
    if(!image?.naturalWidth || !overlay || overlay.hidden)return false;
    const bounds=image.getBoundingClientRect(),mark=overlay.getBoundingClientRect();
    let width=bounds.width,height=bounds.height,left=bounds.left,top=bounds.top;
    if(getComputedStyle(image).objectFit==='contain') {
      const scale=Math.min(width/image.naturalWidth,height/image.naturalHeight);
      left+=(width-image.naturalWidth*scale)/2;top+=(height-image.naturalHeight*scale)/2;
      width=image.naturalWidth*scale;height=image.naturalHeight*scale;
    }
    return Math.abs(mark.left-left-width*box.x)<1 && Math.abs(mark.top-top-height*box.y)<1 && Math.abs(mark.width-width*box.w)<1 && Math.abs(mark.height-height*box.h)<1;
  },{selector,box});
};
const checkCueVisible=async(page,name)=>page.waitForFunction(name=>{
  const cue=document.querySelector('.media-'+name),stage=document.querySelector('#presentationStage');
  if(!cue || cue.hidden)return false;
  const mark=cue.getBoundingClientRect(),viewport=stage.getBoundingClientRect();
  return mark.left>=viewport.left && mark.right<=viewport.left+stage.clientWidth && mark.top>=viewport.top && mark.bottom<=viewport.top+stage.clientHeight;
},name);
const html='<!doctype html><meta name="viewport" content="width=device-width,initial-scale=1"><link rel="stylesheet" href="/components.css"><link rel="stylesheet" href="/media.css"><style>body{margin:0;padding:12px;height:100dvh;box-sizing:border-box;display:flex}#media{flex:1}</style><section id="media"></section><script src="/media.js"></script><script>window.media=HeyBossMedia.mount(document.getElementById("media"));window.changes=[];window.addEventListener("slidechange",e=>changes.push(e.detail.index));</script>';
const server=http.createServer((req,res)=>{
  if(req.url==='/'){res.setHeader('Content-Type','text/html');return res.end(html);}
  const file={'/phone':'src/conversation_web/index.html','/app.js':'src/conversation_web/app.js','/app.css':'src/conversation_web/app.css','/transport.js':'src/conversation_web/transport.js','/media.js':'src/conversation_web/media.js','/media.css':'src/conversation_web/media.css','/components.css':'src/issues/web/components.css','/circuits.js':'assets/circuit-preview/circuits.js'}[req.url];
  if(!file){res.writeHead(404);return res.end();}
  res.setHeader('Content-Type',file.endsWith('.css')?'text/css':file.endsWith('.html')?'text/html':'text/javascript');res.end(fs.readFileSync(path.join(root,file)));
});
(async()=>{
  await new Promise(resolve=>server.listen(0,'127.0.0.1',resolve));
  const origin='http://127.0.0.1:'+server.address().port;
  try {
    for(const [name,type] of [['webkit',webkit],['chromium',chromium]]) {
      const browser=await type.launch(name==='chromium'?{channel:'chrome'}:{});
      try {
        const page=await browser.newPage({viewport:{width:1200,height:800}}),errors=[],remote=[];
        page.on('pageerror',error=>errors.push(error.message));
        await page.route('**/*',route=>{if(!route.request().url().startsWith(origin)){remote.push(route.request().url());return route.abort();}return route.continue();});
        await page.goto(origin);
        // A rejected font must neither remove a newer image nor poison subsequent decks.
        const handwritten=encode({markdown:'# Pending',drawingStyle:{fontFamily:'Gallery Ink, cursive'}});
        await page.evaluate(async({slides,src})=>{
          const load=FontFace.prototype.load;
          let fail;
          const requested=new Promise(resolve=>{
            FontFace.prototype.load=()=>new Promise((_,reject)=>{fail=reject;resolve();});
          });
          const old=media.show({kind:'Slides',id:'old'},{slides}).catch(e=>e.message);
          await requested;
          FontFace.prototype.load=load;
          await media.show({kind:'Image',id:'new'},{src});
          await document.querySelector('#presentationImage').decode();
          fail(Error('Delayed font failure'));
          if((await old)!=='Delayed font failure')throw Error('Expected rejected font');
        },{slides:handwritten,src:payload.assets['diagram.svg']});
        assert.equal(await page.locator('#presentationImage').evaluate(img=>img.naturalWidth),800);
        await page.evaluate(slides=>media.show({kind:'Slides',id:'reopen'},{slides}),handwritten);
        await page.reload();
        let attempts=0;
        await page.route('**/retry.svg',route=>route.fulfill({status:++attempts===1?503:200,contentType:'image/svg+xml',body:attempts===1?'':svg}));
        await page.evaluate(()=>media.show({kind:'Image',id:'retry'},{src:'/retry.svg'}));
        await page.locator('#presentationRetry').waitFor({state:'visible'});
        await page.evaluate(()=>media.show({kind:'Image',id:'retry'},{src:'/retry.svg'}));
        await page.waitForFunction(()=>document.querySelector('#presentationImage').naturalWidth===800);
        assert.equal(attempts,2);
        const drawingStyle={fontFamily:'Georgia, serif',ink:'#203c58',fill:'#edf5ff',paper:'#fff9e8',strokeWidth:4,roughness:1.5,seed:42};
        await page.setViewportSize({width:350,height:780});
        const dense={drawingStyle:{paper:'#171b25',ink:'#edf2ff',fill:'#303e54'},assets:payload.assets,
          markdown:'# Incident\n\nStop writes\n\n> Rollback threshold\n\nKey | Value\n--- | ---\nShard | '+ 'a1b2c3d4'.repeat(12)+'\nStatus | Ready\n\n---\n\n![Chart](diagram.svg)\n\n---\n\n'+['UTC 24','---','1024'].map(value=>Array(24).fill(value).join('|')).join('\n')};
        await page.evaluate(slides=>media.show({kind:'Slides',id:'dense'},{slides}),encode(dense));
        for(const [ref,surface] of [['s1-e2','rgba(0, 0, 0, 0)'],['s1-e3','rgb(48, 62, 84)']]){
          await page.evaluate(highlight=>media.cue({highlight}),ref);
          assert.equal(await page.locator('.slide-highlight').evaluate(el=>getComputedStyle(el).backgroundColor),surface);
        }
        assert.ok(await page.locator('tr > :first-child:visible').evaluateAll(cells=>cells.length===3 && cells.every(cell=>{const range=document.createRange();range.selectNodeContents(cell);return range.getClientRects().length===1;})));
        const read=page.locator('#presentationFit'),view=page.locator('.slide-viewport');
        await page.evaluate(()=>media.cue({index:2}));
        await page.locator('.slide-page:visible img').evaluate(img=>img.decode());
        const fitted=await page.locator('.slide-page:visible img').boundingBox();
        await read.click();
        assert.ok((await page.locator('.slide-page:visible img').boundingBox()).width>=800);
        const edge={ref:'s2-e1',x:.91,y:.4,w:.05,h:.1};
        await page.evaluate(box=>media.cue({highlightBox:box}),edge);
        await checkBox(page,'.slide-page:not([hidden]) img',edge);
        await checkCueVisible(page,'highlight');
        assert.equal((await page.locator('.slide-page:visible img').boundingBox()).width,800);
        assert.ok(await view.evaluate(el=>el.scrollLeft>300));
        await page.evaluate(box=>media.cue({highlightBox:{...box,x:.01}}),edge);
        await checkCueVisible(page,'highlight');
        assert.ok(await view.evaluate(el=>el.scrollLeft<50));
        await read.click();
        assert.ok(Math.abs((await page.locator('.slide-page:visible img').boundingBox()).width-fitted.width)<1);
        await page.evaluate(()=>media.cue({index:3}));
        await read.click();
        assert.ok(await view.evaluate(el=>{el.scrollLeft=el.scrollWidth;return el.scrollLeft>1000 && el.querySelector('section:not([hidden]) td:last-child').getBoundingClientRect().right<=el.getBoundingClientRect().right+1;}));
        await page.evaluate(()=>media.cue({index:1}));
        assert.equal(await read.textContent(),'Read');
        await read.click();
        assert.ok(await view.evaluate(el=>{el.scrollTop=el.scrollHeight;return el.scrollTop>0;}));
        await read.click();
        await page.setViewportSize({width:1200,height:800});
        const styled={markdown:'# Styled slide\n\n> A quotation\n\n`Code`\n\n![Original](diagram.svg)',assets:payload.assets};
        const slideAppearance=()=>page.evaluate(()=>{
          const style=selector=>getComputedStyle(document.querySelector(selector));
          return {font:style('.slide-page').fontFamily,ink:style('#presentationSlides').color,paper:style('.slide-canvas').backgroundColor,
            fill:style('.slide-content code').backgroundColor,quote:style('blockquote').color,border:style('blockquote').borderLeftWidth,
            accent:getComputedStyle(document.querySelector('.slide-content h1'),'::before').backgroundColor,
            image:document.querySelector('.slide-content img').getAttribute('src')};
        });
        await page.evaluate(slides=>media.show({kind:'Slides',id:'classic-style'},{slides}),encode(styled));
        const classic=await slideAppearance();
        const headingTypography=()=>page.locator('.slide-content h1').evaluate(element=>{const style=getComputedStyle(element);return {lineHeight:style.lineHeight,spacing:style.letterSpacing};});
        const classicHeading=await headingTypography();
        assert.equal(classic.ink,'rgb(23, 34, 57)');assert.equal(classic.paper,'rgb(255, 255, 255)');
        assert.equal(classic.fill,'rgb(238, 237, 243)');assert.equal(classic.quote,'rgb(78, 88, 112)');
        assert.equal(classic.border,'3px');assert.equal(classic.accent,'rgb(79, 70, 206)');
        await page.evaluate(slides=>media.show({kind:'Slides',id:'custom-style'},{slides}),encode({...styled,drawingStyle}));
        assert.deepEqual(await slideAppearance(),{font:'Georgia, serif',ink:'rgb(32, 60, 88)',paper:'rgb(255, 249, 232)',fill:'rgb(237, 245, 255)',quote:'rgb(32, 60, 88)',border:'4px',accent:'rgb(32, 60, 88)',image:payload.assets['diagram.svg']});
        assert.deepEqual(await headingTypography(),{lineHeight:'55px',spacing:'normal'});
        await page.evaluate(slides=>media.show({kind:'Slides',id:'partial-style'},{slides}),encode({...styled,drawingStyle:{paper:'#ffffff'}}));
        assert.deepEqual(await headingTypography(),classicHeading,'Color-only styles retain classic typography');
        assert.deepEqual(await slideAppearance(),{...classic,paper:'rgb(255, 255, 255)'},'Unspecified style fields retain classic values');
        for(const invalid of [null,'bad',{fontFamily:'serif; color:red',ink:'url(https://remote.invalid/ink)',paper:'var(--bad)',fill:'red',strokeWidth:-1},{fontFamily:'"Georgia"',ink:'#123',fill:[],paper:{},strokeWidth:'4'}]) {
          await page.evaluate(slides=>media.show({kind:'Slides',id:'invalid-style'},{slides}),encode({...styled,drawingStyle:invalid}));
          assert.deepEqual(await slideAppearance(),classic,'Invalid style must retain classic appearance');
        }
        await page.evaluate(slides=>media.show({kind:'Slides',id:'reset-style'},{slides}),encode(styled));
        assert.deepEqual(await slideAppearance(),classic,'Style must not leak to the next deck');
        assert.deepEqual(await headingTypography(),classicHeading,'Custom typography must not leak to the next deck');
        assert.equal(await page.evaluate(()=>[...document.fonts].some(font=>/^"?Gallery Ink"?$/.test(font.family))),false,'Classic and custom decks must not load Gallery Ink');
        const sketchStyle={...drawingStyle,fontFamily:'Gallery Ink, Chalkboard SE, Bradley Hand, Segoe Print, Comic Sans MS, cursive'};
        const gallery={markdown:'# A little ink, a clear idea\n\nHandwritten slides should feel warm and stay easy to read.\n\n- Think in pictures\n- Keep the details that matter\n- Leave room for the next idea\n\n> **0.5%** Café, naïve, résumé — 0123456789',drawingStyle:sketchStyle};
        await page.evaluate(slides=>{
          const load=FontFace.prototype.load;
          window.galleryFontRequested=0;window.galleryReadyResolved=false;
          window.restoreGalleryInk=()=>{FontFace.prototype.load=load;};
          FontFace.prototype.load=function(){
            if(!/^"?Gallery Ink"?$/.test(this.family))return load.call(this);
            if(++galleryFontRequested>1)return load.call(this);
            return new Promise(resolve=>{window.releaseGalleryInk=()=>resolve(load.call(this));});
          };
          window.galleryReady=media.show({kind:'Slides',id:'gallery'},{slides}).then(snapshot=>{galleryReadyResolved=true;return snapshot;});
        },encode(gallery));
        await page.waitForFunction(()=>galleryFontRequested===1);
        assert.equal(await page.evaluate(()=>galleryReadyResolved),false,'Slide readiness must wait for Gallery Ink');
        assert.equal(await page.evaluate(async()=>{
          releaseGalleryInk();await galleryReady;
          const canvas=document.querySelector('.slide-canvas').getBoundingClientRect(),content=document.querySelector('.slide-content').getBoundingClientRect();
          return content.top>=canvas.top && content.bottom<=canvas.bottom && content.left>=canvas.left && content.right<=canvas.right;
        }),true,'Slide content must fit as soon as the delayed font is ready');
        assert.deepEqual(await page.evaluate(()=>[...document.fonts].filter(font=>/^"?Gallery Ink"?$/.test(font.family)).map(font=>font.status)),['loaded']);
        assert.match(await page.locator('.slide-page').evaluate(element=>getComputedStyle(element).fontFamily),/^"?Gallery Ink"?,/);
        assert.equal(await page.evaluate(()=>{
          const context=document.createElement('canvas').getContext('2d');
          context.font='40px "Gallery Ink", monospace';const ink=context.measureText('Handwritten gallery').width;
          context.font='40px monospace';return ink!==context.measureText('Handwritten gallery').width;
        }),true,'Gallery Ink must provide the rendered glyphs');
        assert.equal(await page.evaluate(()=>{
          const context=document.createElement('canvas').getContext('2d');
          context.font='100px "Gallery Ink", monospace';
          return [['Ř','R'],['R\u030c','R'],['ế','e'],['Ů','U'],['Ş','S']].every(([accent,base])=>
            Math.abs(context.measureText(accent).width-context.measureText(base).width)<0.1);
        }),true,'Accented letters must keep the handwritten base advances');
        assert.ok(await page.locator('blockquote strong').evaluate(el=>parseFloat(getComputedStyle(el).webkitTextStrokeWidth)>0));
        if(process.env.SLIDES_SCREENSHOT) {
          await page.screenshot({path:process.env.SLIDES_SCREENSHOT+'-'+name+'-gallery.png'});
          await page.setViewportSize({width:390,height:844});await page.evaluate(()=>media.setActive(true));
          await page.screenshot({path:process.env.SLIDES_SCREENSHOT+'-'+name+'-gallery-phone.png'});
        }
        // Classic, custom and loaded sketch fonts must fit wide tables after phone reflow.
        const columns=Array.from({length:24},(_,i)=>'Column '+i);
        const typography={markdown:'# Café 世界 👩🏽‍💻 — typography\n\n'+[columns,columns.map(()=> '---'),columns.map(()=> 'Wrapped bounds')].map(row=>'| '+row.join(' | ')+' |').join('\n')};
        for(const style of [undefined,drawingStyle,sketchStyle]) for(const [width,height] of [[1200,800],[390,844],[844,390]]) {
          await page.setViewportSize({width,height});
          await page.evaluate(slides=>media.show({kind:'Slides',id:'font-bounds'},{slides}),encode({...typography,drawingStyle:style}));
          await page.evaluate(()=>media.setActive(true));
          assert.equal(await page.evaluate(()=>{
            const canvas=document.querySelector('.slide-canvas').getBoundingClientRect();
            return [...document.querySelectorAll('.slide-content h1,.slide-content td,.slide-content th')].every(element=>{
              const bounds=element.getBoundingClientRect();
              return bounds.left>=canvas.left-1 && bounds.right<=canvas.right+1 && bounds.top>=canvas.top-1 && bounds.bottom<=canvas.bottom+1;
            });
          }),true,`${name} ${style===sketchStyle?'sketch':style?'custom':'classic'} ${width}×${height}: text and table bounds must remain inside the slide`);
        }
        assert.equal(await page.evaluate(()=>{restoreGalleryInk();return galleryFontRequested;}),1,'Repeated sketch decks reuse the loaded font');
        await page.setViewportSize({width:1200,height:800});
        // An offscreen WKWebView must resolve without animation frames or image loads.
        const snapshot=await page.evaluate(async slides=>{
          const requestAnimationFrame=window.requestAnimationFrame;
          window.requestAnimationFrame=()=>0;document.querySelector('#media').hidden=true;
          const result=await media.show({kind:'Slides',id:'deck',title:'Shared slides'},{slides});
          window.requestAnimationFrame=requestAnimationFrame;
          document.querySelector('#media').hidden=false;media.setActive(true);return result;
        },encode(payload));
        assert.match(snapshot,/Slide 1 of 3\n\[s1-e1\] Shared slides 🌍/);
        assert.match(snapshot,/\[s1-e4\] Stable references for narration/);
        assert.match(snapshot,/Notes: Read café and 🌍/);
        assert.match(snapshot,/\[s2-e2\] Message flows to reply/);
        assert.match(snapshot,/\[s3-e2\] --- Notes: this is code, not speaker notes/);
        assert.equal(await page.evaluate(()=>media.slideCount),3);
        const cue=await page.evaluate(()=>{
          media.cue({index:2,clear:true,highlight:'s2-e3',point:'s2-e2'});
          return {highlight:document.querySelector('.slide-highlight').dataset.slideRef,point:document.querySelector('.slide-point').dataset.slideRef,changes,hidden:document.querySelector('[data-slide-ref="s2-e3"]').closest('section').hidden};
        });
        assert.deepEqual(cue,{highlight:'s2-e3',point:'s2-e2',changes:[],hidden:false});
        await page.getByRole('button',{name:'Next slide',exact:true}).click();
        assert.equal(await page.evaluate(()=>changes.at(-1)),3);
        assert.equal(await page.locator('.slide-highlight,.slide-point').count(),0);
        await page.locator('#presentationStage').focus();await page.keyboard.press('Home');
        assert.equal(await page.evaluate(()=>changes.at(-1)),1);
        await page.evaluate(()=>media.cue({point:'s2-e2'}));
        assert.deepEqual(await page.evaluate(()=>changes),[3,1]);
        assert.equal(await page.evaluate(async slides=>{await media.show({kind:'Slides',id:'deck',title:'Shared slides'},{slides});return document.querySelector('.slide-navigation [role=status]').textContent;},encode(payload)),'2 / 3');
        assert.equal(await page.evaluate(()=>{
          media.cue({highlight:'s2-e1'});
          const heading=document.querySelector('.slide-highlight');
          const observer=new MutationObserver(()=>{});
          observer.observe(heading,{attributes:true,attributeFilter:['class']});
          media.cue({point:'s2-e1'});media.cue({point:'s2-e2'});
          const changes=observer.takeRecords().length;observer.disconnect();
          return changes;
        }),2,'Only the moving point should change classes on the heading');
        const region={ref:'s2-e2',x:.1,y:.2,w:.3,h:.4};
        await page.evaluate(box=>media.cue({clear:true,highlight:'node-a',point:'node-b',highlightBox:box,pointBox:{...box,x:.6}}),region);
        assert.equal(await page.locator('.slide-highlight,.slide-point').count(),0,'Image regions must replace block cues');
        for(const [width,height] of [[1200,800],[390,844],[844,390],[320,568]]) {
          await page.setViewportSize({width,height});
          await page.evaluate(()=>media.setActive(true));
          assert.equal(await page.evaluate(()=>{
            const stage=document.querySelector('#presentationStage').getBoundingClientRect(),canvas=document.querySelector('.slide-canvas').getBoundingClientRect(),nav=document.querySelector('.slide-navigation').getBoundingClientRect();
            return canvas.width>0 && canvas.left>=stage.left-1 && canvas.right<=stage.right+1 && canvas.top>=stage.top-1 && canvas.bottom<=nav.top+1 && nav.bottom<=innerHeight;
          }),true,`${name} ${width}×${height}: slide overflow`);
          await checkBox(page,'[data-slide-ref="s2-e2"] img',region);
          assert.equal(await page.locator('.media-point').evaluate(element=>getComputedStyle(element).pointerEvents),'none');
        }
        if(process.env.SLIDES_SCREENSHOT) {
          await page.setViewportSize({width:1200,height:800});await page.evaluate(()=>media.setActive(true));
          await page.screenshot({path:process.env.SLIDES_SCREENSHOT+'-'+name+'.png'});
          await page.setViewportSize({width:390,height:844});await page.evaluate(()=>media.setActive(true));
          await page.screenshot({path:process.env.SLIDES_SCREENSHOT+'-'+name+'-phone.png'});
        }
        await page.evaluate(slides=>media.show({kind:'Slides',id:'dense'},{slides}),encode({markdown:'# Everything fits\n\n'+Array.from({length:24},(_,i)=>'- Item '+i+' has enough text to check the complete content.').join('\n')}));
        assert.equal(await page.evaluate(()=>{
          const canvas=document.querySelector('.slide-canvas').getBoundingClientRect(),content=document.querySelector('.slide-content').getBoundingClientRect();
          return content.top>=canvas.top && content.bottom<=canvas.bottom && content.left>=canvas.left && content.right<=canvas.right;
        }),true,name+': dense content clipped');
        await page.setViewportSize({width:1200,height:800});
        const tall='<svg xmlns="http://www.w3.org/2000/svg" width="320" height="600"><rect width="320" height="600" fill="#4f46ce"/></svg>';
        await page.evaluate(slides=>media.show({kind:'Slides',id:'tall'},{slides}),encode({markdown:'![Tall diagram](tall.svg)',assets:{'tall.svg':'data:image/svg+xml;base64,'+Buffer.from(tall).toString('base64')}}));
        await page.waitForFunction(()=>{
          const canvas=document.querySelector('.slide-canvas').getBoundingClientRect(),image=document.querySelector('.slide-page img').getBoundingClientRect();
          return canvas.height>canvas.width && image.height>canvas.height*.75 && image.bottom<=canvas.bottom;
        });
        await page.evaluate(()=>media.cue({highlight:'node',highlightBox:{ref:'s1-e1',x:.1,y:.2,w:.3,h:.4}}));
        await checkBox(page,'.slide-page img',{x:.1,y:.2,w:.3,h:.4});
        await page.setViewportSize({width:390,height:844});
        await page.locator('#presentationFit').click();
        await page.evaluate(()=>media.cue({highlightBox:{ref:'s1-e1',x:.7,y:.85,w:.1,h:.05}}));
        await checkCueVisible(page,'highlight');
        await page.setViewportSize({width:844,height:390});
        await page.waitForFunction(()=>document.querySelector('.slide-page img').clientWidth>600);
        await checkCueVisible(page,'highlight');
        await page.setViewportSize({width:1200,height:800});
        await page.evaluate(async slides=>{
          await media.show({kind:'Slides',id:'late-image'},{slides});
          const [upper,target]=document.querySelectorAll('.slide-page img');
          await target.decode();
          document.querySelector('#presentationFit').click();
          upper.removeAttribute('src');
          upper.src='data:image/svg+xml;base64,'+btoa('<svg xmlns="http://www.w3.org/2000/svg" width="600" height="1800"/>');
          media.cue({highlightBox:{ref:'s1-e2',x:.4,y:.8,w:.1,h:.05}});
          await upper.decode();
        },encode({markdown:'![Upper](tall)\n\n![Target](tall)',assets:{tall:'data:image/svg+xml;base64,'+Buffer.from(tall).toString('base64')}}));
        await checkCueVisible(page,'highlight');
        await page.evaluate(slides=>media.show({kind:'Slides',id:'deferred-images'},{slides}),encode({
          markdown:'# Intro\n\n---\n\n![Tall](tall)',assets:{tall:'data:image/svg+xml;base64,'+Buffer.from(tall).toString('base64')}
        }));
        assert.equal(await page.locator('.slide-page img').getAttribute('src'),null,'Unvisited pages defer image loading');
        await page.evaluate(()=>media.cue({index:2,highlightBox:{ref:'s2-e1',x:.2,y:.1,w:.3,h:.2}}));
        await checkBox(page,'.slide-page img',{x:.2,y:.1,w:.3,h:.2});
        // Cues received before the deck data must retain their target slide and region.
        await page.evaluate(async slides=>{
          await media.show({kind:'Slides',id:'pending'});
          media.cue({index:2,highlight:'node',highlightBox:{ref:'s2-e2',x:.1,y:.2,w:.3,h:.4}});
          await media.show({kind:'Slides',id:'pending'},{slides});
        },encode(payload));
        assert.equal(await page.locator('.slide-navigation [role=status]').textContent(),'2 / 3');
        await checkBox(page,'[data-slide-ref="s2-e2"] img',region);
        const nested=encode({markdown:'> Nested\n>\n> - ![Map](diagram.svg)',assets:payload.assets});
        await page.evaluate(slides=>media.show({kind:'Slides',id:'pending'},{slides}),nested);
        assert.equal(await page.locator('.slide-navigation [role=status]').textContent(),'1 / 1');
        await page.locator('.slide-page img').evaluate(img=>img.decode());
        await page.locator('#presentationFit').click();
        assert.ok(await page.locator('.slide-page img').evaluate(img=>img.clientWidth>=img.naturalWidth));
        // Author HTML, Markdown links and asset URLs cannot execute or request anything.
        const evilSvg='<svg xmlns="http://www.w3.org/2000/svg"><script>parent.pwned=1</script><image href="https://remote.invalid/svg"/><style>@import url(https://remote.invalid/css);</style></svg>';
        const evil={markdown:'# Safe\n\n<img src="https://remote.invalid/html" onerror="window.pwned=1">\n\n![remote](https://remote.invalid/image)\n\n[script](javascript:window.pwned=1)\n\n![SVG](svg)\n\n![mapped](bad)\n\n<iframe src="https://remote.invalid/frame"></iframe>',assets:{svg:'data:image/svg+xml;base64,'+Buffer.from(evilSvg).toString('base64'),bad:'https://remote.invalid/mapped'}};
        await page.evaluate(slides=>media.show({kind:'Slides',id:'untrusted'},{slides}),encode(evil));
        await page.waitForTimeout(100);
        assert.deepEqual(remote,[]);assert.equal(await page.evaluate(()=>window.pwned),undefined);
        assert.equal(await page.locator('#presentationSlides script,#presentationSlides iframe,#presentationSlides a').count(),0);
        const circuit='$ 1 0.000005 10 50 5 50\nv 64 160 64 64 0 1 40 5 0\nr 64 64 224 64 0 1000\nc 224 64 224 160 0 0.000001 0\nw 224 160 64 160 0\ng 64 160 64 192 0';
        await page.route('**/circuits.js',route=>route.abort(),{times:1});
        assert.equal(await page.evaluate(falstad=>media.show({kind:'Falstad',id:'retry-rc'},{falstad}).catch(e=>e.message),circuit),'Circuit renderer unavailable');
        await page.evaluate(falstad=>media.show({kind:'Falstad',id:'retry-rc'},{falstad}),circuit);
        await page.locator('#presentationCircuit svg').first().waitFor();
        await page.reload();
        let releaseCircuit;
        const circuitGate=new Promise(resolve=>releaseCircuit=resolve);
        await page.route('**/circuits.js',async route=>{await circuitGate;await route.continue();});
        await page.evaluate(slides=>{
          window.pendingCircuit=media.show({kind:'Slides',id:'circuit'},{slides});
          media.cue({highlight:'resistor',highlightBox:{ref:'s1-e2',component:1}});
          media.cue({point:'capacitor',pointBox:{ref:'s1-e2',component:2}});
        },encode({markdown:'# Circuit\n\n![RC circuit](rc.txt)',assets:{'rc.txt':'data:application/x-falstad;base64,'+Buffer.from(circuit).toString('base64')}}));
        releaseCircuit();await page.evaluate(()=>pendingCircuit);
        await page.evaluate(()=>{
          window.circuitStyles=[];const mount=HeyBossCircuits.mount;
          HeyBossCircuits.mount=(root,source,style)=>{circuitStyles.push(style);return mount(root,source,style);};
        });
        await page.locator('.slide-circuit svg').waitFor();
        assert.equal(await page.locator('.slide-highlight,.slide-point,.media-cue').count(),0,'Component cues must use circuit marks');
        assert.equal(await page.locator('[data-element="1"] > [data-circuit-mark="highlight"]').count(),1);
        assert.equal(await page.locator('[data-element="2"] > [data-circuit-mark="point"]').count(),1);
        assert.equal(await page.evaluate(()=>media.slideCount),1);
        await page.evaluate(()=>media.cue({clear:true}));
        assert.equal(await page.locator('[data-circuit-mark]').count(),0);
        await page.evaluate(async falstad=>{
          await media.show({kind:'Falstad',id:'standalone-circuit'});
          media.cue({highlight:'source',point:'resistor',highlightBox:{ref:'s1-e1',component:0},pointBox:{ref:'s1-e1',component:1}});
          await media.show({kind:'Falstad',id:'standalone-circuit'},{falstad});
        },circuit);
        assert.equal(await page.locator('#presentationCircuit [data-element="0"] > [data-circuit-mark="highlight"]').count(),1);
        assert.equal(await page.locator('#presentationCircuit [data-element="1"] > [data-circuit-mark="point"]').count(),1);
        await page.locator('#presentationCircuit').getByRole('button',{name:'Pause',exact:true}).click();
        await page.locator('#presentationCircuit').getByRole('button',{name:'Play',exact:true}).waitFor();
        await page.evaluate(({falstad,drawingStyle})=>media.show({kind:'Falstad',id:'styled-circuit',drawingStyle},{falstad}),{falstad:circuit,drawingStyle});
        assert.deepEqual(await page.evaluate(()=>circuitStyles.at(-1)),drawingStyle,'Standalone circuit style');
        await page.evaluate(slides=>media.show({kind:'Slides',id:'styled-embedded-circuit'},{slides}),encode({markdown:'![Circuit](rc)',drawingStyle,assets:{rc:'data:application/x-falstad;base64,'+Buffer.from(circuit).toString('base64')}}));
        assert.deepEqual(await page.evaluate(()=>circuitStyles.at(-1)),drawingStyle,'Embedded circuit style');
        await page.evaluate(()=>media.clear());assert.equal(await page.evaluate(()=>media.slideCount),0);
        assert.equal(await page.locator('#presentationSlides').count(),0);
        await page.evaluate(async()=>{try{await media.show({kind:'Slides',id:'bad'},{slides:'invalid'});}catch{}});
        assert.equal(await page.locator('#presentationRetry').isVisible(),true);
        await page.evaluate(async src=>{
          await media.show({kind:'Image',id:'image'});
          media.cue({index:1,highlight:'node',highlightBox:{ref:'s1-e1',x:.1,y:.2,w:.3,h:.4},point:'s1-e1'});
          await media.show({kind:'Image',id:'image'},{src});
        },payload.assets['diagram.svg']);
        await page.waitForFunction(()=>document.querySelector('#presentationImage').naturalWidth>0);
        assert.equal(await page.locator('#presentationImage').isVisible(),true);
        await checkBox(page,'#presentationImage',{x:.1,y:.2,w:.3,h:.4});
        await page.locator('#presentationStage').dblclick({position:{x:30,y:30}});
        await page.evaluate(()=>{document.querySelector('#presentationStage').scrollLeft=80;});
        await checkBox(page,'#presentationImage',{x:.1,y:.2,w:.3,h:.4});
        await page.getByRole('button',{name:'Read diagram',exact:true}).click();
        await checkBox(page,'#presentationImage',{x:.1,y:.2,w:.3,h:.4});
        await page.evaluate(()=>media.cue({highlight:'s1-e1',point:null}));
        await checkBox(page,'#presentationImage',{x:0,y:0,w:1,h:1});
        assert.equal(await page.locator('.media-point').count(),0);
        await page.evaluate(()=>media.cue({clear:true}));
        assert.equal(await page.locator('.media-cue').count(),0);
        await page.setViewportSize({width:390,height:844});
        await page.evaluate(slides=>media.show({kind:'Slides',id:'lazy-circuits'},{slides}),encode({
          markdown:'![A](rc)\n\n---\n\n![B](rc)',assets:{rc:'data:application/x-falstad;base64,'+Buffer.from(circuit).toString('base64')}
        }));
        assert.equal(await page.locator('.slide-circuit svg[role=img]').count(),1,'Hidden circuits wait for first visit');
        const firstCircuit=page.locator('.slide-circuit').first();
        await firstCircuit.getByRole('button',{name:'Pause',exact:true}).click();
        await page.evaluate(()=>media.cue({index:2,pointBox:{ref:'s2-e1',component:1}}));
        assert.equal(await page.locator('.slide-circuit svg[role=img]').count(),2);
        assert.equal(await page.locator('[data-circuit-mark=point]').count(),1);
        await page.evaluate(()=>media.cue({index:1}));
        await firstCircuit.getByRole('button',{name:'Play',exact:true}).waitFor();
        assert.equal(await page.locator('[data-circuit-mark]').count(),0);
        await page.evaluate(slides=>media.show({kind:'Slides',id:'two-circuits'},{slides}),encode({
          markdown:'# Two live circuits\n\n![A](rc)\n\n![B](rc)',assets:{rc:'data:application/x-falstad;base64,'+Buffer.from(circuit).toString('base64')}
        }));
        const embed=page.locator('.slide-circuit').first();
        const drawingWidth=()=>embed.locator('svg[role=img]').evaluate(svg=>svg.getBoundingClientRect().width);
        const initialWidth=await drawingWidth();
        await embed.getByRole('button',{name:'Zoom in',exact:true}).click();
        assert.ok(await drawingWidth()>initialWidth,'Zoom in must enlarge a fitted embed');
        // Standalone Read mode must follow narration on both axes without changing zoom
        // or scrolling the conversation around the viewer.
        const wide=Buffer.from('<svg xmlns="http://www.w3.org/2000/svg" width="1600" height="1000"><rect width="1600" height="1000" fill="#dfe4fa"/></svg>').toString('base64');
        const near={ref:'s1-e1',x:.1,y:.1,w:.05,h:.05},far={...near,x:.85,y:.85};
        await page.evaluate(async({svg,box})=>{
          document.body.style.height='1800px';
          document.querySelector('#media').style.cssText='height:800px;align-self:start';
          await media.show({kind:'Mermaid',id:'pan'});
          media.cue({clear:true,highlight:'far',highlightBox:box});
          await media.show({kind:'Mermaid',id:'pan'},{svg});
          window.scrollTo(0,40);
        },{svg:wide,box:far});
        await checkCueVisible(page,'highlight');
        const outerScroll=await page.evaluate(()=>({x:scrollX,y:scrollY}));
        assert.ok(outerScroll.y>0,'Fixture must allow outer-page scrolling');
        assert.equal(await page.locator('#presentationImage').evaluate(image=>image.width),1600,'Early cue must retain Read scale');
        assert.equal(await page.locator('#presentationStage').evaluate(stage=>stage.scrollLeft>0 && stage.scrollTop>0),true,'Early cue must pan both axes');
        await page.locator('#presentationStage').dblclick({position:{x:160,y:200}});
        const zoomed=await page.locator('#presentationImage').evaluate(image=>({width:image.width,height:image.height}));
        assert.equal(zoomed.width,3200);
        await page.evaluate(box=>media.cue({point:'far',pointBox:box}),far);
        await checkCueVisible(page,'point');
        await page.evaluate(({near,far})=>media.cue({clear:true,highlight:'near',highlightBox:near,point:'far',pointBox:far}),{near,far});
        await checkCueVisible(page,'highlight');
        await page.evaluate(({near,far})=>{
          media.cue({clear:true});
          media.cue({highlightBox:near,pointBox:far});
        },{near,far});
        await checkCueVisible(page,'point');
        await page.evaluate(({near,far})=>media.cue({clear:true,highlight:'near',highlightBox:near,point:'far',pointBox:far}),{near,far});
        const pointOverlay=await page.locator('.media-point').elementHandle();
        const manuallyPanned=await page.locator('#presentationStage').evaluate(stage=>{
          stage.scrollLeft=100;stage.scrollTop=180;return {x:stage.scrollLeft,y:stage.scrollTop};
        });
        // Full state replays include clear:true and fresh box objects, sometimes reordered.
        await page.evaluate(({near,far})=>{
          media.cue({clear:true,highlight:'near',highlightBox:{h:near.h,w:near.w,y:near.y,x:near.x,ref:near.ref},point:'far',pointBox:far});
          media.setActive(true);
        },{near,far});
        await page.setViewportSize({width:400,height:850});
        await page.evaluate(()=>new Promise(resolve=>requestAnimationFrame(()=>requestAnimationFrame(resolve))));
        assert.deepEqual(await page.locator('#presentationStage').evaluate(stage=>({x:stage.scrollLeft,y:stage.scrollTop})),manuallyPanned,'Repeated cues and resize must retain manual pan');
        const nextPoint={...far,x:.72,y:.72};
        await page.evaluate(box=>media.cue({point:'next',pointBox:box}),nextPoint);
        await checkCueVisible(page,'point');
        assert(await pointOverlay.evaluate(el=>el===document.querySelector('.media-point')),'Moving a point reuses the overlay');
        assert.deepEqual(await page.locator('#presentationImage').evaluate(image=>({width:image.width,height:image.height})),zoomed,'New cues must retain current zoom');
        await page.evaluate(box=>media.cue({clear:true,highlight:'back',highlightBox:box}),near);
        await checkCueVisible(page,'highlight');
        assert.deepEqual(await page.evaluate(()=>({x:scrollX,y:scrollY})),outerScroll,'Cue panning must not scroll the outer page');
        await page.evaluate(async({svg,far})=>{
          await media.show({kind:'Image',id:'follow'},{svg});
          await document.querySelector('#presentationImage').decode();
          media.cue({highlightBox:far});
        },{svg:wide,far});
        await page.locator('#presentationFit').click();
        await checkCueVisible(page,'highlight');
        await page.locator('#presentationStage').dblclick({position:{x:140,y:180}});
        await checkCueVisible(page,'highlight');
        // Loading in a hidden surface defers panning until ResizeObserver sees its viewport.
        await page.evaluate(async({svg,box})=>{
          document.querySelector('#media').hidden=true;
          await media.show({kind:'Mermaid',id:'hidden-pan'},{svg});
          media.cue({highlight:'far',highlightBox:box});
        },{svg:wide,box:far});
        await page.waitForFunction(()=>document.querySelector('#presentationImage').complete && document.querySelector('#presentationImage').naturalWidth===1600);
        await page.setViewportSize({width:390,height:844});
        await page.evaluate(()=>{document.querySelector('#media').hidden=false;});
        await checkCueVisible(page,'highlight');
        await page.evaluate(box=>{media.setActive(false);media.cue({highlight:'near',highlightBox:box});},near);
        await page.evaluate(()=>media.setActive(true));
        await checkCueVisible(page,'highlight');
        await page.evaluate(()=>{
          document.body.style.height='';document.querySelector('#media').style.cssText='';window.scrollTo(0,0);
        });
        await page.evaluate(svg=>media.show({kind:'Mermaid',id:'portrait'},{svg}),Buffer.from(tall).toString('base64'));
        await page.getByRole('button',{name:'Show whole diagram',exact:true}).click();
        await page.waitForFunction(()=>{
          const image=document.querySelector('#presentationImage').getBoundingClientRect(),stage=document.querySelector('#presentationStage').getBoundingClientRect();
          return Math.abs(image.top-stage.top-12)<1 && Math.abs(image.width/image.height-320/600)<.001 && image.bottom<=stage.bottom;
        });
        assert.deepEqual(errors,[]);
        const phone=await browser.newPage({viewport:{width:390,height:844},serviceWorkers:'block'});
        await phone.route('**/api',async route=>{
          const request=route.request().postDataJSON(),chat='10000000-0000-4000-8000-000000000000',result={status:'ok'};
          if(request.action==='list')result.chats=[{id:chat,title:'Styled circuit'}];
          if(request.action==='state')Object.assign(result,{chat,revision:1,start:0,end:1,canSend:true,voice:{phase:'idle',message:'Ready'},messages:[{speaker:'Hey Boss',text:'Circuit'}],tools:[],visuals:[{id:'phone-circuit',kind:'Falstad',at:0,title:'Circuit',drawingStyle}],slideState:{id:'phone-circuit',index:1,serial:1}});
          if(request.action==='image')result.falstad=circuit;
          await route.fulfill({json:result});
        });
        await phone.route('**/circuits.js',route=>route.fulfill({contentType:'text/javascript',body:'window.circuitStyles=[];window.HeyBossCircuits={mount(root,source,style){circuitStyles.push(style);return {setActive(){},mark(){},dispose(){}}},mountMarkdown(){}};'}));
        await phone.goto(origin+'/phone');
        await phone.waitForFunction(()=>window.circuitStyles?.length===1);
        await phone.evaluate(()=>maximizeConversation());
        await phone.waitForFunction(()=>window.circuitStyles?.length===2);
        assert.deepEqual(await phone.evaluate(()=>circuitStyles),[drawingStyle,drawingStyle],'Phone inline and presentation circuits receive visual metadata');
        await phone.close();
        console.log(name+': snapshots, references, early cues, image regions, zoom, cue auto-pan, manual pan, hidden/resize, navigation, 4 layouts, SVG security, safe styles, classic reset, phone/embedded circuits and cleanup passed');
      } finally {await browser.close();}
    }
  } finally {server.close();}
})().catch(error=>{console.error(error);process.exitCode=1;});
