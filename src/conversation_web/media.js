// Shared by the browser conversation and the native iPhone media surface.
window.HeyBossMedia = {
  mount(root, {retry, hide} = {}) {
    root.classList.add('conversation-media');
    root.innerHTML = `<div class="bar"><div><span id="presentationKind"></span><h2 id="presentationTitle"></h2></div><button class="button" id="presentationFit">Fit</button><button class="icon-button" id="hidePresentationMedia" aria-label="Hide media" title="Hide media">×</button></div>
      <div id="presentationStage" tabindex="0" aria-label="Diagram"><div id="presentationPaper"><img id="presentationImage" alt=""><span id="presentationLoading" role="status" aria-label="Loading media"></span><button class="button" id="presentationRetry" hidden>Media unavailable · retry</button></div></div>`;
    const get=id=>root.querySelector('#'+id), image=get('presentationImage'), stage=get('presentationStage');
    let visual, fit=false, circuit, active=true, source, dimensions, zoom=1;
    function layout() {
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
    stage.ondblclick=event=>{if(circuit)return;event.preventDefault();magnify(zoom>1?1/zoom:2,event.clientX,event.clientY);};
    let pinch;
    stage.addEventListener('touchstart',event=>{
      if(circuit || event.touches.length!==2)return;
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
    const observer=new ResizeObserver(()=>requestAnimationFrame(layout));observer.observe(stage);
    function clear() {
      circuit?.dispose();circuit=null;source=null;dimensions=null;get('presentationCircuit')?.remove();
      image.removeAttribute('src');image.hidden=false;image.style.width=image.style.height='';
      get('presentationPaper').hidden=false;
      get('presentationLoading').hidden=true;get('presentationRetry').hidden=true;get('presentationFit').hidden=true;
    }
    return {
      show(next, data) {
        if(visual?.id!==next.id) {
          clear();visual=next;fit=next.kind==='Image';zoom=1;
          stage.scrollTop=stage.scrollLeft=0;
        }
        get('presentationTitle').textContent=get('presentationTitle').title=next.title || 'Diagram';
        get('presentationKind').textContent=next.kind==='Image'?'IMAGE':(next.kind || 'Media').toUpperCase()+' / DIAGRAM';
        image.alt=next.title || 'Diagram';
        if(!data){get('presentationLoading').hidden=false;return;}
        get('presentationRetry').hidden=true;
        if(data.error){failed();return;}
        if(data.falstad!=null) {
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
      failed,
      setActive(value) {active=value;circuit?.setActive(value);if(value)layout();},
      dispose() {clear();observer.disconnect();}
    };
  }
};
