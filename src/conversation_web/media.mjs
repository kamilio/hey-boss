import {Marked} from 'marked';

const escapeHTML=value=>String(value).replace(/[&<>"']/g,c=>({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
const decode=value=>new TextDecoder('utf-8',{fatal:true}).decode(Uint8Array.from(atob(value),c=>c.charCodeAt(0)));

// Reveal Markdown separators and notes, without a presentation runtime. Fenced examples
// retain their separators and Notes: lines as ordinary code.
function slideSources(markdown) {
  const slides=[];
  let body=[],notes=[],inNotes=false,fence;
  function finish() {
    if(body.join('\n').trim() || notes.join('\n').trim())slides.push({body:body.join('\n'),notes:notes.join('\n')});
    body=[];notes=[];inNotes=false;
  }
  for(const line of markdown.replace(/\r\n?/g,'\n').split('\n')) {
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
    function layout() {
      if(deck) {
        const viewport=deck.host.querySelector('.slide-viewport');
        const w=viewport.clientWidth,h=viewport.clientHeight;
        if(!w || !h)return;
        // Reflow narrow slides before scaling so portrait screens retain readable text.
        const images=deck.pages[deck.index-1]?.querySelectorAll("img");
        const portrait=images?.length===1 && images[0].naturalHeight>images[0].naturalWidth;
        const width=portrait?540:Math.round(Math.max(540,Math.min(960,540*w/h)));
        const height=portrait?960:Math.round(Math.max(540,Math.min(960,width*h/w)));
        deck.canvas.style.width=width+'px';deck.canvas.style.height=height+'px';
        deck.canvas.style.setProperty('--slide-media-height',height-204+'px');
        const scale=Math.min(w/width,h/height);
        deck.canvas.style.transform=`translate(-50%, -50%) scale(${Math.max(0,scale)})`;
        const content=deck.pages[deck.index-1]?.firstElementChild;
        if(content)content.style.transform=`translateY(-50%) scale(${Math.min(1,(height-84)/(content.offsetHeight || height))})`;
        return;
      }
      if(!image.naturalWidth || image.hidden || !stage.clientHeight)return;
      const size=visual?.kind==='Mermaid'?1.4:1, width=(dimensions?.width || image.naturalWidth)*size, height=(dimensions?.height || image.naturalHeight)*size;
      const scale=Math.max(0,Math.min(1,(stage.clientWidth-24)/width,(stage.clientHeight-24)/height));
      // A tall diagram opens at reading width instead of shrinking every label to fit its height.
      const reading=Math.min(1,Math.max(1/size,(stage.clientWidth-24)/width));
      const actual=(fit?scale:reading)*zoom;
      get('presentationFit').hidden=false;
      get('presentationFit').textContent=fit?'Read':'Show all';
      get('presentationFit').ariaLabel=fit?'Read diagram':'Show whole diagram';
      image.style.width=width*actual+'px';
      image.style.height=height*actual+'px';
    }
    function failed() { get('presentationLoading').hidden=true;get('presentationRetry').hidden=false; }
    function readingOrigin() {
      stage.scrollTop=stage.scrollLeft=0;
      if(fit)return;
      if(image.width>image.height)stage.scrollTop=(stage.scrollHeight-stage.clientHeight)/2;
      else stage.scrollLeft=(stage.scrollWidth-stage.clientWidth)/2;
    }
    image.onload=()=>{dimensions??={width:image.naturalWidth,height:image.naturalHeight};get('presentationLoading').hidden=true;layout();readingOrigin();};
    image.onerror=failed;
    get('presentationFit').onclick=()=>{
      fit=!fit;zoom=1;layout();readingOrigin();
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
    const observer=new ResizeObserver(layout);observer.observe(stage);
    function clearCues() {
      for(const element of deck?.host.querySelectorAll('.slide-highlight,.slide-point') || [])element.classList.remove('slide-highlight','slide-point');
    }
    function navigate(index,manual=false) {
      if(!deck || !Number.isInteger(index) || index<1 || index>deck.pages.length || index===deck.index)return;
      clearCues();deck.index=index;
      deck.pages.forEach((page,i)=>page.hidden=i!==index-1);
      deck.previous.disabled=index===1;deck.next.disabled=index===deck.pages.length;
      deck.position.textContent=`${index} / ${deck.pages.length}`;
      for(const preview of deck.circuits)preview.instance.setActive(active && preview.index===index);
      layout();
      if(manual)window.dispatchEvent(new CustomEvent('slidechange',{detail:{index}}));
    }
    function cue({index,highlight,point,clear:reset}={}) {
      if(!deck)return;
      const target=deck.refs.get(highlight) || deck.refs.get(point);
      navigate(index??(target?Number(target.dataset.slideRef.match(/^s(\d+)/)[1]):deck.index));
      if(reset)clearCues();
      for(const [ref,className] of [[highlight,'slide-highlight'],[point,'slide-point']]) {
        if(ref===undefined)continue;
        for(const element of deck.host.querySelectorAll('.'+className))element.classList.remove(className);
        const element=deck.refs.get(ref);
        if(element && element.closest('.slide-page')===deck.pages[deck.index-1])element.classList.add(className);
      }
    }
    stage.addEventListener('keydown',event=>{
      if(!deck || !active || event.altKey || event.ctrlKey || event.metaKey || event.target.closest('button,input,textarea,select,.slide-circuit'))return;
      const next={ArrowRight:deck.index+1,ArrowLeft:deck.index-1,ArrowDown:deck.index+1,ArrowUp:deck.index-1,' ':deck.index+(event.shiftKey?-1:1),PageDown:deck.index+1,PageUp:deck.index-1,Home:1,End:deck.pages.length}[event.key];
      if(next!==undefined){event.preventDefault();navigate(next,true);}
    });
    async function showSlides(encoded) {
      if(deck && source===encoded)return deck.ready;
      clear();
      const payload=JSON.parse(decode(encoded));
      if(typeof payload.markdown!=='string')throw Error('Slides need Markdown');
      const sources=slideSources(payload.markdown);
      if(!sources.length)throw Error('Slide deck is empty');
      const assets=payload.assets || {}, embeds=[];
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
          if(typeof asset==='string' && /^data:image\/(?:png|jpeg|jpg|gif|webp|avif|svg\+xml)(?:;charset=utf-8)?(?:;base64)?,/i.test(asset))return `<img src="${escapeHTML(asset)}" alt="${escapeHTML(text)}">`;
          return `<span class="slide-missing">${escapeHTML(text || 'Image unavailable')}</span>`;
        },
      }});
      const host=document.createElement('div');host.id='presentationSlides';
      host.innerHTML='<div class="slide-viewport"><div class="slide-canvas"></div></div><nav class="slide-navigation" aria-label="Slide navigation"><button type="button" aria-label="Previous slide">‹</button><span role="status" aria-live="polite"></span><button type="button" aria-label="Next slide">›</button></nav>';
      const canvas=host.querySelector('.slide-canvas'),pages=[],refs=new Map(),snapshot=[];
      sources.forEach((slide,i)=>{
        const page=document.createElement('section');page.className='slide-page';page.hidden=true;
        page.setAttribute('aria-label',`Slide ${i+1} of ${sources.length}`);
        const content=document.createElement('div');content.className='slide-content';content.innerHTML=markdown.parse(slide.body);page.append(content);
        const blocks=[...content.children].flatMap(element=>element.matches('ul,ol')?[...element.children]:[element]);
        snapshot.push(`Slide ${i+1} of ${sources.length}`);
        let count=0;
        for(const element of blocks) {
          if(element.matches('hr'))continue;
          const ref=`s${i+1}-e${++count}`;element.dataset.slideRef=ref;refs.set(ref,element);
          const copy=element.cloneNode(true);
          for(const image of copy.querySelectorAll('img'))image.replaceWith(document.createTextNode(image.alt || 'Image'));
          for(const circuit of copy.querySelectorAll('.slide-circuit'))circuit.replaceWith(document.createTextNode(circuit.ariaLabel));
          const text=copy.textContent.trim().replace(/\s+/g,' ');
          snapshot.push(`[${ref}] ${text}`);
        }
        if(slide.notes.trim()) {
          const notes=document.createElement('template');notes.innerHTML=markdown.parse(slide.notes);
          for(const image of notes.content.querySelectorAll('img'))image.replaceWith(document.createTextNode(image.alt || 'Image'));
          for(const circuit of notes.content.querySelectorAll('.slide-circuit'))circuit.replaceWith(document.createTextNode(circuit.ariaLabel));
          snapshot.push('Notes: '+notes.content.textContent.trim());
        }
        snapshot.push('');canvas.append(page);pages.push(page);
      });
      const current={host,canvas,pages,refs,circuits:[],index:0,previous:host.querySelector('button'),next:host.querySelector('button:last-child'),position:host.querySelector('[role=status]')};
      deck=current;source=encoded;image.hidden=true;get('presentationPaper').hidden=true;
      stage.classList.add('has-slides');stage.ariaLabel='Slides';stage.append(host);
      for(const page of pages)observer.observe(page.firstElementChild);
      for(const image of host.querySelectorAll('img'))image.onload=layout;
      current.previous.onclick=()=>navigate(current.index-1,true);current.next.onclick=()=>navigate(current.index+1,true);
      navigate(1);layout();
      const text=snapshot.join('\n').trim();
      current.ready=(async()=>{
        if(host.querySelector('.slide-circuit')) {
          await loadCircuits();
          if(deck!==current)return text;
          pages.forEach((page,i)=>{
            for(const element of page.querySelectorAll('.slide-circuit')) {
              const instance=window.HeyBossCircuits.mount(element,embeds[Number(element.dataset.circuit)]);
              instance.setActive(active && current.index===i+1);current.circuits.push({instance,index:i+1});
            }
          });
          layout();
        }
        return text;
      })();
      return current.ready;
    }
    function clear() {
      for(const preview of deck?.circuits || [])preview.instance.dispose();
      for(const page of deck?.pages || [])observer.unobserve(page.firstElementChild);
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
        get('presentationTitle').textContent=get('presentationTitle').title=next.title || (next.kind==='Slides'?'Slides':'Diagram');
        get('presentationKind').textContent=next.kind==='Slides'?'SLIDES':next.kind==='Image'?'IMAGE':(next.kind || 'Media').toUpperCase()+' / DIAGRAM';
        image.alt=next.title || 'Diagram';
        if(!data){get('presentationLoading').hidden=false;return;}
        get('presentationRetry').hidden=true;
        if(data.error){failed();return;}
        if(data.slides!=null) {
          try{return await showSlides(data.slides);}catch(error){if(!deck || source===data.slides){clear();failed();}throw error;}
        } else if(data.falstad!=null) {
          if(source===data.falstad)return;
          clear();image.hidden=true;get('presentationPaper').hidden=true;
          const host=document.createElement('div');host.id='presentationCircuit';stage.append(host);
          circuit=window.HeyBossCircuits.mount(host,data.falstad);circuit.setActive(active);source=data.falstad;
        } else {
          const url=data.src || (data.svg?'data:image/svg+xml;base64,'+data.svg:data.png?'data:image/png;base64,'+data.png:null);
          if(!url){failed();return;}
          if(image.getAttribute('src')!==url){
            dimensions=null;
            image.style.width=image.style.height='';
            const svg=data.svg || (url.startsWith('data:image/svg+xml;base64,')?url.slice(26):null);
            if(svg) {
              try {
                const bounds=new DOMParser().parseFromString(atob(svg),'image/svg+xml').documentElement.viewBox?.baseVal;
                if(bounds?.width>0 && bounds.height>0)dimensions={width:bounds.width,height:bounds.height};
              } catch { failed();return; }
            }
            get('presentationLoading').hidden=false;image.src=url;
          }
          else if(image.complete){get('presentationLoading').hidden=true;layout();}
        }
      },
      clear() {clear();visual=null;},
      cue,
      get slideCount() {return deck?.pages.length || 0;},
      failed,
      setActive(value) {active=value;circuit?.setActive(value);for(const preview of deck?.circuits || [])preview.instance.setActive(value && preview.index===deck.index);if(value)layout();},
      dispose() {clear();observer.disconnect();}
    };
  }
};
