// Shared by the browser conversation and the native iPhone media surface.
window.HeyBossMedia = {
  mount(root, {retry, hide} = {}) {
    root.classList.add('conversation-media');
    root.innerHTML = `<div class="bar"><div><span id="presentationKind"></span><h2 id="presentationTitle"></h2></div><button class="button" id="presentationFit">Fit</button><button class="icon-button" id="hidePresentationMedia" aria-label="Hide media" title="Hide media">×</button></div>
      <div id="presentationStage" tabindex="0" aria-label="Diagram"><div id="presentationPaper"><img id="presentationImage" alt=""><span id="presentationLoading" role="status">Loading media…</span><button class="button" id="presentationRetry" hidden>Media unavailable · retry</button></div></div>`;
    const get=id=>root.querySelector('#'+id), image=get('presentationImage'), stage=get('presentationStage');
    let visual, fit=true, circuit, active=true, source;
    function layout() {
      if(!image.naturalWidth || image.hidden || !stage.clientHeight)return;
      const size=visual?.kind==='Mermaid'?1.4:1, width=image.naturalWidth*size, height=image.naturalHeight*size;
      const scale=Math.max(0,Math.min(1,(stage.clientWidth-32)/width,(stage.clientHeight-32)/height));
      get('presentationFit').hidden=scale>=.9;
      image.style.width=width*(fit || scale>=.9?scale:1)+'px';
      image.style.height=height*(fit || scale>=.9?scale:1)+'px';
    }
    function failed() { get('presentationLoading').hidden=true;get('presentationRetry').hidden=false; }
    image.onload=()=>{get('presentationLoading').hidden=true;layout();};
    image.onerror=failed;
    get('presentationFit').onclick=()=>{
      fit=!fit;get('presentationFit').textContent=fit?'Actual Size':'Fit';layout();stage.scrollTop=stage.scrollLeft=0;
    };
    get('presentationRetry').onclick=()=>{get('presentationRetry').hidden=true;get('presentationLoading').hidden=false;retry?.();};
    get('hidePresentationMedia').hidden=!hide;
    get('hidePresentationMedia').onclick=()=>hide?.();
    const observer=new ResizeObserver(layout);observer.observe(stage);
    function clear() {
      circuit?.dispose();circuit=null;source=null;get('presentationCircuit')?.remove();
      image.removeAttribute('src');image.hidden=false;image.style.width=image.style.height='';
      get('presentationPaper').hidden=false;
      get('presentationLoading').hidden=true;get('presentationRetry').hidden=true;get('presentationFit').hidden=true;
    }
    return {
      show(next, data) {
        if(visual?.id!==next.id) {
          clear();visual=next;fit=!next.kind || next.kind==='Image' || next.kind==='Mermaid';
          get('presentationFit').textContent=fit?'Actual Size':'Fit';stage.scrollTop=stage.scrollLeft=0;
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
          if(image.getAttribute('src')!==url){get('presentationLoading').hidden=false;image.src=url;}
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
