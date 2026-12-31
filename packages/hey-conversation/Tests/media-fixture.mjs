import {readFileSync} from 'node:fs';
const svg=Buffer.from('<svg xmlns="http://www.w3.org/2000/svg" width="960" height="540"><rect width="960" height="540" fill="white"/><path d="M220 270H740" stroke="#4655b5" stroke-width="6"/><g fill="#4655b5"><rect x="80" y="200" width="260" height="140" rx="18"/><rect x="620" y="200" width="260" height="140" rx="18"/></g><g fill="white" font-family="system-ui" font-size="32" text-anchor="middle"><text x="210" y="280">Voice</text><text x="750" y="280">Diagram</text></g></svg>').toString('base64');
const data={
  Mermaid:{svg}, Graphviz:{svg}, SVG:{svg},
  Image:{png:readFileSync(new URL('../../../src/conversation_web/icon.png',import.meta.url)).toString('base64')},
  Falstad:{falstad:readFileSync(new URL('../../../tests/fixtures/rc.falstad',import.meta.url),'utf8')},
  Slides:{slides:Buffer.from(JSON.stringify({markdown:'# First slide\n\n- One step\n- Another step\n\n---\n\n# Second slide\n\nThe next idea.',assets:{}})).toString('base64')}
};
let fail=false;
export function mediaControl(input,chat) {
  if(input.reset)fail=false;
  if('failMedia' in input)fail=input.failMedia;
  if('slideCue' in input) { chat.slideState=input.slideCue;return true; }
  if('slidesContent' in input) {
    chat.visuals=input.slidesContent?[{id:'slides',kind:'Slides',title:'Slides example',at:0}]:[];
    chat.slideState=input.slidesContent?{id:'slides',index:1,serial:1}:undefined;
    return true;
  }
  if('mediaContent' in input) {
    chat.visuals=input.mediaContent?Object.keys(data).filter(kind=>kind!=='Slides').map((kind,index)=>({id:`media-${index}`,kind,title:kind+' example',at:0})):[];
    delete chat.slideState;
    return true;
  }
  return false;
}
export function mediaReply(chat,id) {
  const visual=chat.visuals?.find(visual=>visual.id===id);
  return visual&&!fail?data[visual.kind]:{status:'error',error:'Media unavailable.'};
}
