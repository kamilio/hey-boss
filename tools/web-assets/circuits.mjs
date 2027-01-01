import {galleryInkWoff2} from 'gallery-ink';
import {mountCircuit} from 'circuit-runtime';
import {createDrawingStyle,defaultStyle} from "diagram-style";

const style=new CSSStyleSheet();
style.replaceSync(`
    :host{display:block;min-width:0;color-scheme:light dark}
    *{box-sizing:border-box}section{font:13px system-ui,sans-serif;color:#263449;background:#f6f8fc;border:1px solid #d8e0ec;border-radius:12px;overflow:hidden}
    header{display:flex;align-items:center;gap:8px;padding:10px 12px;border-bottom:1px solid #d8e0ec}strong{margin-right:auto;font-size:12px;letter-spacing:.03em}
    button,summary{font:inherit;color:inherit;cursor:pointer}button{border:1px solid #c4cede;border-radius:7px;background:transparent;padding:5px 10px}button:focus-visible,summary:focus-visible{outline:2px solid #438cf5;outline-offset:2px}
    .stage{height:min(400px,65vh);min-height:180px;overflow:auto;padding:12px}.stage svg[role=img]{display:block;width:100%;height:auto;max-height:100%}section.expanded [data-circuit-preview]{justify-content:flex-start!important;align-items:flex-start!important;width:max-content!important;min-width:100%;height:auto!important;overflow:visible!important}section.expanded .stage svg[role=img]{width:auto;max-width:none!important;max-height:none!important}
    [data-circuit-mark]{pointer-events:none;vector-effect:non-scaling-stroke}[data-circuit-mark=highlight]{stroke:#9b94eb;stroke-width:2;fill:#9b94eb;fill-opacity:.1}[data-circuit-mark=point]{fill:#4f46ce;stroke:#4f46ce1a;stroke-width:10;paint-order:stroke fill}
    p{margin:0;padding:12px;color:#b13f53}p:empty{display:none}details{border-top:1px solid #d8e0ec;padding:8px 12px}summary{width:fit-content;color:#62718a}pre{overflow:auto;max-height:220px;white-space:pre;font:12px ui-monospace,monospace}
    @media(prefers-color-scheme:dark){section{color:#e1e9f5;background:#101827;border-color:#303e53}header,details{border-color:#303e53}button{border-color:#465770}summary{color:#9daec5}p{color:#ffa6b3}}
`);

const previews=new Map(), dark=matchMedia('(prefers-color-scheme: dark)');
const observer=new IntersectionObserver(entries=>{
  for(const entry of entries){const preview=previews.get(entry.target);if(preview){preview.visible=entry.isIntersecting;preview.update();}}
});
new MutationObserver(()=>{
  for(const [root,preview] of previews)if(!root.isConnected)preview.dispose();
}).observe(document.documentElement,{childList:true,subtree:true});
document.addEventListener('visibilitychange',()=>{for(const preview of previews.values())preview.update();});
dark.addEventListener('change',()=>{for(const preview of previews.values())preview.render();});

function mount(root,source,options){
  const drawing=options ? createDrawingStyle(options) : defaultStyle;
  const gallery=drawing.fontFamily?.split(',').some(name=>name.trim().toLowerCase()==='gallery ink');
  if(gallery && ![...document.fonts].some(face=>face.family==='Gallery Ink')){
    const face=new FontFace('Gallery Ink',Uint8Array.from(atob(galleryInkWoff2),c=>c.charCodeAt(0)));
    document.fonts.add(face);
    face.load().catch(()=>document.fonts.delete(face));
  }
  // Live frames share the document font rather than copying it into every SVG.
  const drawingStyle=gallery ? {styleSvg:svg=>drawing.styleSvg(svg,{embedFont:false})} : drawing;
  previews.get(root)?.dispose();
  const shadow=root.shadowRoot || root.attachShadow({mode:'open'});
  shadow.adoptedStyleSheets=[style];
  shadow.innerHTML=`<section aria-label="Circuit preview"><header><strong>LIVE CIRCUIT</strong><button type="button" data-play>Pause</button><button type="button" data-size>Actual size</button></header><div class="stage"></div><p role="alert"></p><details><summary>Falstad source</summary><pre></pre></details></section>`;
  shadow.querySelector('pre').textContent=source;
  const stage=shadow.querySelector('.stage'), play=shadow.querySelector('[data-play]');
  let circuit,paused=false,active=true,disposed=false;
  let highlight=null,point=null;
  function drawMarks(){
    marks.disconnect();
    stage.querySelectorAll('[data-circuit-mark]').forEach(mark=>mark.remove());
    const boxes=new Map();
    for(const [kind,component] of [['highlight',highlight],['point',point]]){
      if(!Number.isInteger(component))continue;
      const target=stage.querySelector(`[data-element="${component}"]`);
      if(!target)continue;
      if(!boxes.has(target))boxes.set(target,target.getBBox());
      const {x,y,width,height}=boxes.get(target),matrix=target.getScreenCTM(),scale=Math.hypot(matrix.a,matrix.b) || 1;
      const mark=document.createElementNS('http://www.w3.org/2000/svg',kind==='highlight'?'rect':'circle');
      mark.setAttribute('data-circuit-mark',kind);mark.setAttribute('aria-hidden','true');
      if(kind==='highlight'){
        for(const [name,value] of Object.entries({x:x-3/scale,y:y-3/scale,width:width+6/scale,height:height+6/scale,rx:6/scale}))mark.setAttribute(name,value);
      }else{
        for(const [name,value] of Object.entries({cx:x-8/scale,cy:y+height/2,r:6/scale}))mark.setAttribute(name,value);
      }
      target.append(mark);
    }
    if(!disposed&&(Number.isInteger(highlight)||Number.isInteger(point)))marks.observe(stage,{childList:true,subtree:true});
  }
  const marks=new MutationObserver(()=>{if(highlight!==null||point!==null)drawMarks();});
  const size=new ResizeObserver(()=>{if(highlight!==null||point!==null)drawMarks();});size.observe(stage);
  const preview={
    visible:false,
    update(){if(!circuit)return;if(paused||!active||!preview.visible||document.hidden)circuit.pause();else circuit.play();},
    render(){
      circuit?.dispose();circuit=null;stage.replaceChildren();
      try{
        if(new TextEncoder().encode(source).length>1024*1024)throw Error('Circuit exceeds the size limit.');
        circuit=mountCircuit(stage,source,{theme:dark.matches?'dark':'light',paused:true,drawingStyle});
        shadow.querySelector('[role=alert]').textContent='';play.disabled=false;preview.update();drawMarks();
      }catch(error){
        stage.replaceChildren();shadow.querySelector('[role=alert]').textContent=error.message;
        shadow.querySelector('details').open=true;play.disabled=true;
      }
    },
    mark(value){
      const changed=Number.isInteger(value.point)&&value.point!==point?'point':Number.isInteger(value.highlight)&&value.highlight!==highlight?'highlight':null;
      highlight=value.highlight;point=value.point;
      if(disposed)return;
      drawMarks();
      if(!changed||!shadow.querySelector('section').classList.contains('expanded'))return;
      const mark=stage.querySelector('[data-circuit-mark="'+changed+'"]');
      if(!mark)return;
      const box=mark.getBoundingClientRect(),view=stage.getBoundingClientRect();
      if(box.left<view.left||box.right>view.left+stage.clientWidth)stage.scrollLeft+=(box.left+box.right)/2-view.left-stage.clientWidth/2;
      if(box.top<view.top||box.bottom>view.top+stage.clientHeight)stage.scrollTop+=(box.top+box.bottom)/2-view.top-stage.clientHeight/2;
    },
    targets(){return Array.from(stage.querySelectorAll('[data-element]'),element=>({
      component:Number(element.dataset.element),
      label:[element.querySelector('title')?.textContent.split(':')[0] || element.dataset.kind,...Array.from(element.querySelectorAll('text'),text=>text.textContent)].filter(Boolean).join(' · '),
    }));},
    setActive(value){active=value;preview.update();},
    dispose(){if(disposed)return;disposed=true;marks.disconnect();size.disconnect();observer.unobserve(root);circuit?.dispose();previews.delete(root);},
  };
  play.onclick=()=>{paused=!paused;play.textContent=paused?'Play':'Pause';preview.update();};
  shadow.querySelector('[data-size]').onclick=event=>{
    const expanded=shadow.querySelector('section').classList.toggle('expanded');
    event.target.textContent=expanded?'Fit':'Actual size';
    drawMarks();
  };
  previews.set(root,preview);observer.observe(root);preview.render();
  return preview;
}
function mountMarkdown(root){
  for(const code of root.querySelectorAll('pre > code.language-falstad, pre > code.language-circuit')){
    if(code.closest('.circuit-preview'))continue;
    const host=document.createElement('div');host.className='circuit-preview';
    const pre=code.parentElement;pre.replaceWith(host);host.append(pre);mount(host,code.textContent);
  }
}
window.HeyBossCircuits={mount,mountMarkdown};
if(window.circuitSource){
  const source=new TextDecoder('utf-8',{fatal:true}).decode(Uint8Array.from(atob(window.circuitSource),c=>c.charCodeAt(0)));
  window.circuitPreview=mount(document.getElementById('circuit'),source,window.circuitDrawingStyle);
}
