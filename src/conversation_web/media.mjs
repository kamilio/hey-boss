import {Marked} from 'marked';

const escapeHTML=value=>String(value).replace(/[&<>"']/g,c=>({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
function decode(value) {
  const decoder=new TextDecoder('utf-8',{fatal:true});
  if(Uint8Array.fromBase64)return decoder.decode(Uint8Array.fromBase64(value));
  const data=atob(value),bytes=new Uint8Array(data.length);
  for(let i=0;i<data.length;i++)bytes[i]=data.charCodeAt(i);
  return decoder.decode(bytes);
}

// Reveal Markdown separators and notes, without a presentation runtime. Fenced examples
// retain their separators and Notes: lines as ordinary code.
function slideSources(markdown) {
  const slides=[];
  let body=[],notes=[],inNotes=false,fence;
  function finish() {
    const slide={body:body.join('\n'),notes:notes.join('\n')};
    if(slide.body.trim() || slide.notes.trim())slides.push(slide);
    body=[];notes=[];inNotes=false;
  }
  for(const line of markdown.split(/\r\n?|\n/)) {
    const marker=line.match(/^ {0,3}(`{3,}|~{3,})(.*)$/);
    if(marker) {
      if(!fence)fence=marker[1];
      else if(marker[1][0]===fence[0] && marker[1].length>=fence.length && !marker[2].trim())fence=null;
      (inNotes?notes:body).push(line);continue;
    }
    if(!fence && /^ {0,3}---?[ \t]*$/.test(line)){finish();continue;}
    const note=!fence && !inNotes && line.match(/^ {0,3}notes?:\s*(.*)$/i);
    if(note){inNotes=true;notes.push(note[1]);continue;}
    (inNotes?notes:body).push(line);
  }
  finish();
  return slides;
}

let galleryInkLoading;
function loadGalleryInk() {
  // Keep native WKWebView and browser slides offline; decode only for selected decks.
  return galleryInkLoading??=import('../../assets/fonts/GalleryInk-Regular.woff2').then(async({default:font})=>{
    const loaded=[...document.fonts].find(face=>(face.family==='Gallery Ink'||face.family==='"Gallery Ink"') && face.status!=='error');
    if(loaded)return loaded.loaded;
    const face=new FontFace('Gallery Ink',font.buffer);
    document.fonts.add(face);
    try {await face.load();} catch(error){document.fonts.delete(face);throw error;}
  }).catch(error=>{galleryInkLoading=null;throw error;});
}

let circuitsLoading;
function loadCircuits() {
  if(window.HeyBossCircuits)return Promise.resolve();
  return circuitsLoading??=new Promise((resolve,reject)=>{
    const script=document.createElement('script');script.src=new URL('circuits.js',document.baseURI).href;
    script.onload=resolve;script.onerror=()=>{script.remove();circuitsLoading=null;reject(Error('Circuit renderer unavailable'));};
    document.head.append(script);
  });
}

// Shared by browser conversations and native WKWebView media surfaces.
window.HeyBossMedia = {
  mount(root, {retry, hide} = {}) {
    root.classList.add('conversation-media');
    root.innerHTML = `<div class="bar"><div><span id="presentationKind"></span><h2 id="presentationTitle"></h2></div><button class="button" id="presentationFit">Fit</button><button class="icon-button" id="hidePresentationMedia" aria-label="Hide media" title="Hide media">×</button></div>
      <div id="presentationStage" tabindex="0" aria-label="Diagram"><div id="presentationPaper"><img id="presentationImage" alt=""><span id="presentationLoading" role="status" aria-label="Loading media"></span><button class="button" id="presentationRetry" hidden>Media unavailable · retry</button></div></div>`;
    const get=id=>root.querySelector('#'+id), image=get('presentationImage'), stage=get('presentationStage');
    let visual, fit=false, circuit, active=true, source, dimensions, zoom=1, deck;
    let cues={}, boxes=[], pendingPan=[];
    function layout() {
      if(deck) {
        const viewport=deck.viewport;
        const button=get('presentationFit');
        if(button.hidden)button.hidden=false;
        const label=fit?'Read':'Show all';
        if(button.textContent!==label)button.textContent=label;
        const action=fit?'Read slide':'Show whole slide';
        if(button.ariaLabel!==action)button.ariaLabel=action;
        viewport.classList.toggle('reading',!fit);
        const content=deck.pages[deck.index-1]?.firstElementChild;
        if(!fit && content) {
          deck.canvas.style.width=deck.canvas.style.height='auto';
          deck.canvas.style.transform=content.style.transform='none';
          layoutCues();return;
        }
        const w=viewport.clientWidth,h=viewport.clientHeight;
        if(!w || !h)return;
        // Reflow narrow slides before scaling so portrait screens retain readable text.
        const images=deck.images.length?content?.getElementsByTagName('img'):null;
        const portrait=images?.length===1 && images[0].naturalHeight>images[0].naturalWidth;
        const width=portrait?540:Math.round(Math.max(540,Math.min(960,540*w/h)));
        const height=portrait?960:Math.round(Math.max(540,Math.min(960,width*h/w)));
        if(deck.canvas.style.width!==width+'px')deck.canvas.style.width=width+'px';
        if(deck.canvas.style.height!==height+'px'){
          deck.canvas.style.height=height+'px';
          deck.canvas.style.setProperty('--slide-media-height',height-204+'px');
        }
        const scale=Math.min(w/width,h/height);
        deck.canvas.style.transform=`translate(-50%, -50%) scale(${Math.max(0,scale)})`;
        if(content) {
          // Measure wrapped content in both directions; wide tables can exceed the text column.
          const {scrollWidth,offsetWidth}=content;
          const overflow=Math.max(0,scrollWidth-offsetWidth);
          const fit=Math.min(1,(height-84)/(Math.max(content.offsetHeight,content.scrollHeight) || height),offsetWidth/(scrollWidth || 1));
          content.style.transform=`translateY(-50%) scale(${fit}) translateX(${-overflow/2}px)`;
        }
        layoutCues();return;
      }
      if(circuit){layoutCues();return;}
      if(!image.naturalWidth || image.hidden)return;
      const button=get('presentationFit'),label=fit?'Read':'Show all',action=fit?'Read diagram':'Show whole diagram';
      if(button.hidden)button.hidden=false;
      if(button.textContent!==label)button.textContent=label;
      if(button.ariaLabel!==action)button.ariaLabel=action;
      if(!stage.clientHeight)return;
      const size=visual?.kind==='Mermaid'?1.4:1, width=(dimensions?.width || image.naturalWidth)*size, height=(dimensions?.height || image.naturalHeight)*size;
      const scale=Math.max(0,Math.min(1,(stage.clientWidth-24)/width,(stage.clientHeight-24)/height));
      // A tall diagram opens at reading width instead of shrinking every label to fit its height.
      const reading=Math.min(1,Math.max(1/size,(stage.clientWidth-24)/width));
      const actual=(fit?scale:reading)*zoom;
      image.style.width=width*actual+'px';
      image.style.height=height*actual+'px';
      image.style.alignSelf=visual?.kind==='Mermaid' && height>width && stage.clientHeight>stage.clientWidth?'start':'';
      layoutCues();
    }
    function failed() { get('presentationLoading').hidden=true;get('presentationRetry').hidden=false; }
    function readingOrigin() {
      stage.scrollTop=stage.scrollLeft=0;
      if(fit)return;
      if(image.width>image.height)stage.scrollTop=(stage.scrollHeight-stage.clientHeight)/2;
      else stage.scrollLeft=(stage.scrollWidth-stage.clientWidth)/2;
    }
    image.onload=()=>{dimensions??={width:image.naturalWidth,height:image.naturalHeight};get('presentationLoading').hidden=true;layout();readingOrigin();panCues();};
    image.onerror=failed;
    get('presentationFit').onclick=()=>{
      fit=!fit;zoom=1;layout();
      if(deck) {
        deck.viewport.scrollTop=deck.viewport.scrollLeft=0;
      } else readingOrigin();
      followCues();
    };
    function magnify(factor, x, y) {
      const before=image.getBoundingClientRect();
      if(!before.width || image.hidden)return;
      const anchorX=(x-before.left)/before.width,anchorY=(y-before.top)/before.height;
      const minimum=Math.min(1,(stage.clientWidth-24)/before.width*zoom,(stage.clientHeight-24)/before.height*zoom);
      zoom=Math.min(6,Math.max(minimum,zoom*factor));layout();
      const after=image.getBoundingClientRect();
      stage.scrollLeft+=after.left+anchorX*after.width-x;
      stage.scrollTop+=after.top+anchorY*after.height-y;
      followCues();
    }
    stage.ondblclick=event=>{if(circuit || deck)return;event.preventDefault();magnify(zoom>1?1/zoom:2,event.clientX,event.clientY);};
    let pinch;
    stage.addEventListener('touchstart',event=>{
      if(circuit || deck || event.touches.length!==2)return;
      pinch=Math.hypot(event.touches[0].clientX-event.touches[1].clientX,event.touches[0].clientY-event.touches[1].clientY);
    },{passive:true});
    stage.addEventListener('touchmove',event=>{
      if(!pinch || event.touches.length!==2)return;
      event.preventDefault();
      const [a,b]=event.touches,distance=Math.hypot(a.clientX-b.clientX,a.clientY-b.clientY);
      magnify(distance/pinch,(a.clientX+b.clientX)/2,(a.clientY+b.clientY)/2);pinch=distance;
    },{passive:false});
    stage.addEventListener('touchend',()=>{pinch=null;},{passive:true});
    stage.addEventListener('touchcancel',()=>{pinch=null;},{passive:true});
    get('presentationRetry').onclick=()=>{get('presentationRetry').hidden=true;get('presentationLoading').hidden=false;retry?.();};
    get('hidePresentationMedia').hidden=!hide;
    get('hidePresentationMedia').onclick=()=>hide?.();
    function followCues() {
      pendingPan=['highlight','point'].filter(name=>cues[name] || cues[name+'Box']);
      panCues();
    }
    let landscape,layoutFrame;
    function reflow() {
      layout();
      const {clientWidth,clientHeight}=stage;
      if(!clientWidth || !clientHeight)return;
      const wide=clientWidth>clientHeight;
      if(landscape!==undefined && wide!==landscape)followCues();
      else panCues();
      landscape=wide;
    }
    const observer=new ResizeObserver(()=>{
      cancelAnimationFrame(layoutFrame);
      layoutFrame=requestAnimationFrame(reflow);
    });
    observer.observe(stage);
    function layoutCues() {
      // Read both targets before writing either overlay.
      for(const item of boxes) {
        const {element,target}=item;
        if(item!==boxes[0] && boxes[0].target===target && boxes[0].element.parentElement===element.parentElement){
          item.rect=boxes[0].rect;continue;
        }
        const bounds=target.getBoundingClientRect(),parent=element.parentElement,parentBounds=parent.getBoundingClientRect();
        if(!bounds.width || !bounds.height || (target.tagName==='IMG' && !target.naturalWidth)){item.rect=null;continue;}
        const scaleX=parentBounds.width/parent.offsetWidth,scaleY=parentBounds.height/parent.offsetHeight;
        let width=bounds.width/scaleX,height=bounds.height/scaleY;
        let left=(bounds.left-parentBounds.left)/scaleX-parent.clientLeft,top=(bounds.top-parentBounds.top)/scaleY-parent.clientTop;
        // A slide image can fill its block while object-fit letterboxes the drawing.
        if(target.tagName==='IMG' && getComputedStyle(target).objectFit==='contain') {
          const scale=Math.min(width/target.naturalWidth,height/target.naturalHeight);
          const drawnWidth=target.naturalWidth*scale,drawnHeight=target.naturalHeight*scale;
          left+=(width-drawnWidth)/2;top+=(height-drawnHeight)/2;width=drawnWidth;height=drawnHeight;
        }
        item.rect={left,top,width,height};
      }
      for(const {element,box,rect} of boxes){
        if(!rect){element.hidden=true;continue;}
        if(element.hidden)element.hidden=false;
        const {left,top,width,height}=rect;
        element.style.transform=`translate(${left+(box?.x || 0)*width}px,${top+(box?.y || 0)*height}px)`;
        element.style.width=(box?.w ?? 1)*width+'px';element.style.height=(box?.h ?? 1)*height+'px';
      }
    }
    function panCues() {
      // onload must establish the reading origin before a cue consumes its pending pan.
      const scroller=deck?.viewport || stage;
      if(!pendingPan.length || circuit || !active)return;
      if(deck?fit:!get('presentationLoading').hidden || !image.complete || !image.naturalWidth)return;
      const {clientWidth,clientHeight}=scroller;
      if(!clientWidth || !clientHeight)return;
      const targets=boxes.filter(({name,element})=>pendingPan.includes(name) && !element.hidden);
      if(deck)for(const name of pendingPan) {
        const element=deck.labels[name];
        if(element)targets.push({element,name});
      }
      if(!targets.length)return;
      const bounds=targets.map(({element})=>element.getBoundingClientRect());
      let left=Math.min(...bounds.map(box=>box.left)),right=Math.max(...bounds.map(box=>box.right));
      let top=Math.min(...bounds.map(box=>box.top)),bottom=Math.max(...bounds.map(box=>box.bottom));
      // Centering separated cues can leave both offscreen. Prefer the pointer on ties.
      if(targets.length>1 && (right-left>clientWidth || bottom-top>clientHeight)) {
        ({left,right,top,bottom}=bounds[targets.findIndex(target=>target.name==='point')]);
      }
      const viewport=scroller.getBoundingClientRect(),x=viewport.left+scroller.clientLeft,y=viewport.top+scroller.clientTop;
      // Only new targets move the viewport. Replayed state and later layouts retain manual pan.
      // An earlier image can still shift the target after the first pan.
      if(!deck || ![...deck.pages[deck.index-1].querySelectorAll('img')].some(img=>!img.complete))pendingPan=[];
      if(left<x+24 || right>x+clientWidth-24)scroller.scrollLeft+=(left+right)/2-x-clientWidth/2;
      if(top<y+24 || bottom>y+clientHeight-24)scroller.scrollTop+=(top+bottom)/2-y-clientHeight/2;
    }
    function renderCues() {
      const page=deck?.pages[deck.index-1];
      const previous=boxes;boxes=[];
      const marks=new Map();
      if(circuit)marks.set(circuit,{highlight:null,point:null});
      for(const preview of deck?.circuits.get(deck.index) || [])marks.set(preview.instance,{highlight:null,point:null});
      for(const name of ['highlight','point']) {
        const box=cues[name+'Box'],ref=box?.ref || cues[name];
        const block=deck?deck.refs.get(ref):ref==='s1-e1'?(circuit?get('presentationCircuit'):image):null;
        if(deck){
          const textTarget=!box && block && page?.contains(block)?block:null;
          if(deck.labels[name]!==textTarget){
            deck.labels[name]?.classList.remove('slide-'+name);
            textTarget?.classList.add('slide-'+name);
            deck.labels[name]=textTarget;
          }
          if(!box || !block || !page?.contains(block))continue;
        } else if(!block)continue;
        if(box && Number.isInteger(box.component)) {
          const instance=deck?deck.circuits.get(deck.index)?.find(preview=>block.contains(preview.element))?.instance:circuit;
          if(instance)marks.get(instance)[name]=box.component;
          continue;
        }
        const target=block.tagName==='IMG'?block:block.querySelector('img') || (!deck && circuit && !box?block:null);
        if(!target)continue;
        if(box && !['x','y','w','h'].every(key=>Number.isFinite(box[key])))continue;
        const existing=previous.find(item=>item.name===name && item.target===target);
        if(existing){existing.box=box;boxes.push(existing);continue;}
        const element=document.createElement('span');element.className='media-cue media-'+name;element.setAttribute('aria-hidden','true');
        element.style.left=element.style.top='0';
        (deck || circuit?block:get('presentationPaper')).append(element);boxes.push({name,element,target,box});
      }
      for(const item of previous)if(!boxes.includes(item))item.element.remove();
      for(const [instance,mark] of marks)instance.mark(mark);
      layoutCues();panCues();
    }
    function clearCues() {
      cues={};pendingPan=[];renderCues();
    }
    function navigate(index,manual=false) {
      if(!deck || !Number.isInteger(index) || index<1 || index>deck.pages.length || index===deck.index)return;
      clearCues();
      if(deck.index){
        for(const preview of deck.circuits.get(deck.index) || [])preview.instance.setActive(false);
        const previous=deck.pages[deck.index-1];
        observer.unobserve(previous.firstElementChild);previous.hidden=true;
      }
      if(deck.index && !fit)deck.viewport.scrollTop=deck.viewport.scrollLeft=0;
      deck.index=index;fit=true;
      const page=deck.pages[index-1];
      page.hidden=false;
      if(deck.images.length)for(const image of page.querySelectorAll('img[data-image]')){
        image.src=deck.images[image.dataset.image];
        delete image.dataset.image;
      }
      observer.observe(page.firstElementChild);
      deck.previous.disabled=index===1;deck.next.disabled=index===deck.pages.length;
      deck.position.textContent=`${index} / ${deck.pages.length}`;
      deck.activateCircuits?.();
      layout();
      if(manual)window.dispatchEvent(new CustomEvent('slidechange',{detail:{index}}));
    }
    function cue({index,highlight,point,highlightBox,pointBox,clear:reset}={}) {
      const ref=highlightBox?.ref || pointBox?.ref || highlight || point;
      const next=index??(ref?Number(ref.match(/^s(\d+)/)?.[1]):deck?.index);
      navigate(next);
      const previous={...cues};
      let changed=false;
      if(reset)cues={};
      cues.index=next;
      for(const [name,value,box] of [['highlight',highlight,highlightBox],['point',point,pointBox]]) {
        if(value!==undefined || box!==undefined){cues[name]=value;cues[name+'Box']=box;}
        const before=previous[name+'Box'],after=cues[name+'Box'];
        if(previous[name]!==cues[name] || (before!==after && ['ref','x','y','w','h','component'].some(key=>before?.[key]!==after?.[key]))) {
          changed=true;
          if(!pendingPan.includes(name))pendingPan.push(name);
        }
      }
      if(!changed){panCues();return;}
      pendingPan=pendingPan.filter(name=>cues[name] || cues[name+'Box']);
      renderCues();
    }
    stage.addEventListener('keydown',event=>{
      if(!deck || !active || event.altKey || event.ctrlKey || event.metaKey || event.target.closest('button,input,textarea,select,.slide-circuit'))return;
      const next={ArrowRight:deck.index+1,ArrowLeft:deck.index-1,ArrowDown:deck.index+1,ArrowUp:deck.index-1,' ':deck.index+(event.shiftKey?-1:1),PageDown:deck.index+1,PageUp:deck.index-1,Home:1,End:deck.pages.length}[event.key];
      if(next!==undefined){event.preventDefault();navigate(next,true);}
    });
    function showSlides(encoded) {
      if(deck && source===encoded)return deck.ready;
      clear(true);
      const payload=JSON.parse(decode(encoded));
      if(typeof payload.markdown!=='string')throw Error('Slides need Markdown');
      const sources=slideSources(payload.markdown);
      if(!sources.length)throw Error('Slide deck is empty');
      const assets=payload.assets || {}, embeds=[], images=[];
      const markdown=new Marked({renderer:{
        // Never put author HTML, URLs, CSS or event attributes into the live document.
        html(){return '';},
        link({tokens}){return this.parser.parseInline(tokens);},
        image({href,text}) {
          let path=href;try{path=decodeURIComponent(path);}catch{}
          const asset=Object.hasOwn(assets,path)?assets[path]:Object.hasOwn(assets,path.replace(/^\.\//,''))?assets[path.replace(/^\.\//,'')]:href;
          if(typeof asset==='string' && /^data:application\/x-falstad;base64,/i.test(asset)) {
            const index=embeds.push(decode(asset.slice(asset.indexOf(',')+1)))-1;
            return `<span class="slide-circuit" data-circuit="${index}" role="group" aria-label="${escapeHTML(text || 'Circuit')}"></span>`;
          }
          // SVG is loaded only in the browser's isolated image mode, where scripts and
          // external resources are disabled. It is never inserted as document markup.
          if(typeof asset==='string' && /^data:image\/(?:png|jpeg|jpg|gif|webp|avif|svg\+xml)(?:;charset=utf-8)?(?:;base64)?,/i.test(asset))return `<img data-image="${images.push(asset)-1}" alt="${escapeHTML(text)}">`;
          return `<span class="slide-missing">${escapeHTML(text || 'Image unavailable')}</span>`;
        },
      }});
      const host=document.createElement('div');host.id='presentationSlides';
      // Missing or invalid fields use the classic CSS defaults. Only presentation
      // chrome is styled here; authored images and host-rendered SVG stay intact.
      const drawingStyle=payload.drawingStyle;
      if(drawingStyle && typeof drawingStyle==='object' && !Array.isArray(drawingStyle)) {
        for(const key of ['ink','fill','paper'])if(typeof drawingStyle[key]==='string' && /^#[\da-f]{6}$/i.test(drawingStyle[key]))host.style.setProperty('--slide-'+key,drawingStyle[key]);
        const font=drawingStyle.fontFamily;
        if(typeof font==='string' && font.length<=256 && /^[a-z\d ,\-]+$/i.test(font) && CSS.supports('font-family',font)) {
          host.style.setProperty('--slide-font',font);host.classList.add('slide-custom-font');
        }
        if(Number.isFinite(drawingStyle.strokeWidth) && drawingStyle.strokeWidth>=0 && drawingStyle.strokeWidth<=100)host.style.setProperty('--slide-stroke',drawingStyle.strokeWidth+'px');
      }
      host.innerHTML='<div class="slide-viewport"><div class="slide-canvas"></div></div><nav class="slide-navigation" aria-label="Slide navigation"><button type="button" aria-label="Previous slide">‹</button><span role="status" aria-live="polite"></span><button type="button" aria-label="Next slide">›</button></nav>';
      const canvas=host.querySelector('.slide-canvas'),pages=[],refs=new Map(),snapshot=[];
      let notes;
      sources.forEach((slide,i)=>{
        const page=document.createElement('section');page.className='slide-page';page.hidden=true;
        page.setAttribute('aria-label',`Slide ${i+1} of ${sources.length}`);
        const imageStart=images.length,embedStart=embeds.length;
        const content=document.createElement('div');content.className='slide-content';content.innerHTML=markdown.parse(slide.body);page.append(content);
        // Cue overlays become siblings of the image after layout.
        const hasImages=images.length!==imageStart;
        if(hasImages)for(const img of content.querySelectorAll(":is(p,li,blockquote) > img:only-child"))img.classList.add("slide-image");
        snapshot.push(`Slide ${i+1} of ${sources.length}`);
        let count=0;
        function addBlock(element) {
          if(element.localName==='hr')return;
          const ref=`s${i+1}-e${++count}`;element.dataset.slideRef=ref;refs.set(ref,element);
          let copy=element;
          if(element.firstElementChild && (hasImages || embeds.length!==embedStart) && element.querySelector('img,.slide-circuit')){
            copy=element.cloneNode(true);
            for(const image of copy.querySelectorAll('img'))image.replaceWith(document.createTextNode(image.alt || 'Image'));
            for(const circuit of copy.querySelectorAll('.slide-circuit'))circuit.replaceWith(document.createTextNode(circuit.ariaLabel));
          }
          const text=copy.textContent.trim().replace(/\s{2,}|[^\S ]/g,' ');
          snapshot.push(`[${ref}] ${text}`);
        }
        for(let block=content.firstElementChild;block;block=block.nextElementSibling){
          if(block.localName==='ul' || block.localName==='ol'){
            for(let item=block.firstElementChild;item;item=item.nextElementSibling)addBlock(item);
          }else addBlock(block);
        }
        if(slide.notes.trim()) {
          notes??=document.createElement('template');notes.innerHTML=markdown.parse(slide.notes);
          for(const image of notes.content.querySelectorAll('img'))image.replaceWith(document.createTextNode(image.alt || 'Image'));
          for(const circuit of notes.content.querySelectorAll('.slide-circuit'))circuit.replaceWith(document.createTextNode(circuit.ariaLabel));
          snapshot.push('Notes: '+notes.content.textContent.trim());
        }
        snapshot.push('');canvas.append(page);pages.push(page);
      });
      sources.length=0;
      const current={host,viewport:host.querySelector(".slide-viewport"),canvas,pages,refs,images,labels:{},circuits:new Map(),index:0,previous:host.querySelector('button'),next:host.querySelector('button:last-child'),position:host.querySelector('[role=status]')};
      deck=current;source=encoded;image.hidden=true;get('presentationPaper').hidden=true;
      stage.classList.add('has-slides');stage.ariaLabel='Slides';stage.append(host);
      if(images.length)for(const image of host.querySelectorAll('img'))image.onload=image.onerror=()=>{
        if(deck===current && current.pages[current.index-1]?.contains(image)){layout();panCues();}
      };
      current.previous.onclick=()=>navigate(current.index-1,true);current.next.onclick=()=>navigate(current.index+1,true);
      const pending=cues;
      navigate(pending.index);
      if(!current.index)navigate(1);
      if(pending.index===current.index || pending.index==null)cues=pending;
      renderCues();
      const text=snapshot.join('\n').trim();
      current.ready=(async()=>{
        if(host.style.getPropertyValue('--slide-font').split(',').some(font=>font.trim().toLowerCase()==='gallery ink')) {
          host.classList.add("slide-gallery");
          await loadGalleryInk();
          if(deck!==current)return text;
          layout();
        }
        if(embeds.length && host.querySelector('.slide-circuit')) {
          await loadCircuits();
          if(deck!==current)return text;
          current.activateCircuits=()=>{
            const index=current.index;
            if(!current.circuits.has(index)){
              const previews=[];
              current.circuits.set(index,previews);
              for(const element of pages[index-1].querySelectorAll('.slide-circuit')){
                const instance=window.HeyBossCircuits.mount(element,embeds[Number(element.dataset.circuit)],drawingStyle);
                previews.push({instance,element});
              }
            }
            for(const preview of current.circuits.get(index))preview.instance.setActive(active);
          };
          current.activateCircuits();
          renderCues();layout();
        }
        current.settled=true;
        return text;
      })();
      return current.ready;
    }
    function clear(keepCues=false) {
      if(!keepCues){cues={};pendingPan=[];}
      for(const {element} of boxes)element.remove();boxes=[];
      if(deck)for(const previews of deck.circuits.values())for(const preview of previews)preview.instance.dispose();
      if(deck?.index)observer.unobserve(deck.pages[deck.index-1].firstElementChild);
      // A pending font or script load can outlive the deck.
      if(deck && !deck.settled){
        deck.canvas.replaceChildren();deck.pages.length=deck.images.length=0;deck.refs.clear();
      }
      deck?.host.remove();deck=null;stage.classList.remove('has-slides');stage.ariaLabel='Diagram';
      circuit?.dispose();circuit=null;source=null;dimensions=null;get('presentationCircuit')?.remove();
      image.removeAttribute('src');image.hidden=false;image.style.width=image.style.height='';
      get('presentationPaper').hidden=false;
      get('presentationLoading').hidden=true;get('presentationRetry').hidden=true;get('presentationFit').hidden=true;
    }
    return {
      async show(next, data) {
        if(visual?.id!==next.id || visual?.kind!==next.kind) {
          clear();visual=next;fit=next.kind==='Image';zoom=1;
          stage.scrollTop=stage.scrollLeft=0;
        }
        const title=get('presentationTitle'),kind=get('presentationKind');
        const label=next.title || (next.kind==='Slides'?'Slides':'Diagram');
        const type=next.kind==='Slides'?'SLIDES':next.kind==='Image'?'IMAGE':(next.kind || 'Media').toUpperCase()+' / DIAGRAM';
        if(title.title!==label)title.textContent=title.title=label;
        if(kind.textContent!==type)kind.textContent=type;
        if(image.alt!==(next.title || 'Diagram'))image.alt=next.title || 'Diagram';
        if(!data){get('presentationLoading').hidden=false;return;}
        get('presentationRetry').hidden=true;
        if(data.error){failed();return;}
        if(data.slides!=null) {
          let current;
          try {
            const ready=showSlides(data.slides);
            current=deck;
            return await ready;
          } catch(error) {
            if(!current || deck===current){clear();failed();}
            throw error;
          }
        } else if(data.falstad!=null) {
          if(source===data.falstad)return;
          clear(true);image.hidden=true;get('presentationPaper').hidden=true;
          const host=document.createElement('div');host.id='presentationCircuit';stage.append(host);
          source=data.falstad;
          try {
            await loadCircuits();
            if(get('presentationCircuit')!==host)return;
            circuit=window.HeyBossCircuits.mount(host,data.falstad,next.drawingStyle);
            circuit.setActive(active);renderCues();
          } catch(error) {
            if(get('presentationCircuit')===host){clear(true);failed();}
            throw error;
          }
        } else {
          const url=data.src || (data.svg?'data:image/svg+xml;base64,'+data.svg:data.png?'data:image/png;base64,'+data.png:null);
          if(!url){failed();return;}
          if(image.getAttribute('src')!==url || (image.complete && !image.naturalWidth)){
            dimensions=null;
            image.style.width=image.style.height='';
            const svg=data.svg || (url.startsWith('data:image/svg+xml;base64,')?url.slice(26):null);
            if(svg) {
              try {
                const bounds=new DOMParser().parseFromString(atob(svg),'image/svg+xml').documentElement.viewBox?.baseVal;
                if(bounds?.width>0 && bounds.height>0)dimensions={width:bounds.width,height:bounds.height};
              } catch { failed();return; }
            }
            if(image.getAttribute('src')===url)image.removeAttribute('src');
            get('presentationLoading').hidden=false;image.src=url;
          }
          else if(image.complete){get('presentationLoading').hidden=true;layout();}
        }
      },
      clear() {clear();visual=null;},
      cue,
      get slideCount() {return deck?.pages.length || 0;},
      failed,
      setActive(value) {active=value;circuit?.setActive(value);for(const preview of deck?.circuits.get(deck.index) || [])preview.instance.setActive(value);if(value){layout();panCues();}},
      dispose() {clear();observer.disconnect();cancelAnimationFrame(layoutFrame);}
    };
  }
};
