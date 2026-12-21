"use strict";
const $ = id => document.getElementById(id);
const controller = HeyBossUI.requestId();
let csrf, machines = [], selected, controlled = false, frame, activeTab, siteDialog;
let generation = 0, actions = Promise.resolve(), polling = false, capturing = false, stopped = false;
const engineNames = {chromium:"Chromium",firefox:"Firefox",webkit:"WebKit",chrome:"Google Chrome"};
const key = item => `${item.host}/${item.id}`;
function status(text,error=false) { $("browser-status").textContent=text; $("browser-status").dataset.error=String(error); }
async function api(path, options={}) {
  const response=await fetch(path,{...options,signal:AbortSignal.timeout(45000),cache:"no-store"});
  const result=await response.json();
  if (!response.ok || result.ok===false) throw Error(result.error?.message || result.error || "Browser Lab is unavailable");
  return result;
}
async function request(target,path,method="GET",body) {
  const result=await api("/api/browser",{method:"POST",headers:{"Content-Type":"application/json","X-Hey-Boss-CSRF":csrf},body:JSON.stringify({host:target.host,path,method,body,controller})});
  if(result.status<200 || result.status>=300) throw Error(result.body?.error || "Browser request failed");
  return result.body;
}
function command(target,body) { return request(target,`/sessions/${target.id}/commands`,"POST",body); }
function action(work) {
  const epoch=generation;
  actions=actions.catch(()=>{}).then(async()=>{
    if (epoch!==generation || stopped) return;
    try { await work(); } catch(error) { generation++; frame=undefined; status(`${error.message}. Inspect the page before retrying.`,true); }
  });
  return actions;
}
function controls() {
  $("take-control").disabled=!selected || selected.unavailable;
  $("close-session").disabled=!selected;
  $("connect-test").disabled=!selected || controlled || selected.paused;
  $("take-control").textContent=controlled?"Release control":"Take control";
  $("control-status").textContent=!selected?"":controlled?"You have control":selected.paused?"Another viewer has control":"Watching live";
  $("browser-screen").dataset.control=String(controlled);
  for(const button of $("navigate").querySelectorAll("button")) button.disabled=!selected || (button.id!=="capture" && !controlled);
  $("address").disabled=!selected || !controlled;
}
function clearFrame() { frame=undefined; $("browser-screen").hidden=true; $("browser-screen").removeAttribute("src"); $("browser-welcome").hidden=false; $("browser-live").textContent=selected?"Connecting viewer…":"No session selected"; }
async function select(item) {
  const previous=selected, wasControlled=controlled;
  generation++; controlled=false; selected=item; activeTab=undefined; siteDialog=undefined;
  $("browser-dialog").close(); clearFrame(); controls(); renderSessions();
  $("browser-tabs").replaceChildren(); $("address").value="";
  const url=new URL(location.href);
  if(item){url.searchParams.set("host",item.host);url.searchParams.set("session",item.id);}else{url.searchParams.delete("host");url.searchParams.delete("session");}
  history.replaceState(null,"",url);
  if(previous && wasControlled) void request(previous,`/sessions/${previous.id}/control`,"POST",{paused:false}).catch(()=>{});
  if(item){status(`Watching ${engineNames[item.engine] || item.engine} on ${item.host}`);await refreshPage(item);}
}
function renderSessions() {
  const list=machines.flatMap(machine=>(machine.sessions||[]).map(item=>({...item,host:machine.host})));
  $("session-count").textContent=`${list.length} ${list.length===1?"session":"sessions"}`;
  $("session-list").replaceChildren(...list.map(item=>{
    const button=document.createElement("button");button.className="browser-session";button.type="button";
    button.setAttribute("aria-pressed",String(Boolean(selected && key(selected)===key(item))));
    const title=document.createElement("strong"),details=document.createElement("span"),url=document.createElement("span");
    title.textContent=item.title || "New browser"; details.textContent=`${engineNames[item.engine] || item.engine} · ${item.host}${item.paused?" · Manual control":""}`;
    url.textContent=item.unavailable?"Browser unavailable":item.url || "about:blank";
    button.append(title,details,url);button.onclick=()=>void action(()=>select(item));return button;
  }));
}
async function refresh() {
  const result=await api("/api/browser");machines=result.machines;
  const available=machines.filter(machine=>machine.available), current=$("lab-host").value;
  $("lab-host").replaceChildren(...available.map(machine=>{const option=document.createElement("option");option.value=machine.host;option.textContent=machine.host;return option;}));
  if(available.some(machine=>machine.host===current)) $("lab-host").value=current;
  $("lab-new").disabled=!available.length;
  $("lab-summary").textContent=`${available.length} ${available.length===1?"server":"servers"} online`;
  $("lab-machines").textContent=machines.filter(machine=>!machine.available).map(machine=>`${machine.host}: ${machine.error || "Unavailable"}`).join(" · ");
  if(!machines.length) $("lab-machines").textContent="No browser servers are enabled. Configure browser: true for a machine in fleet.yaml.";
  if(selected) {
    const machine=machines.find(machine=>machine.host===selected.host),item=machine?.sessions?.find(item=>item.id===selected.id);
    if(item){selected={...item,host:machine.host};if(!item.paused) controlled=false;}
    else if(machine?.available) await select(undefined);
    else {controlled=false;clearFrame();status(`${selected.host} is disconnected. Its browser sessions stay on that server.`,true);}
  } else {
    const url=new URL(location.href),host=url.searchParams.get("host"),id=url.searchParams.get("session");
    const machine=machines.find(machine=>machine.host===host),item=machine?.sessions?.find(item=>item.id===id);
    if(item) await select({...item,host});
  }
  renderSessions();controls();
}
function renderTabs(target,state) {
  if(!selected || key(selected)!==key(target)) return;
  activeTab=state.activeId;
  if(document.activeElement!==$("address")) $("address").value=state.url || "";
  const signature=JSON.stringify([state.tabs,state.activeId,controlled]);
  if($("browser-tabs").dataset.signature!==signature){
    $("browser-tabs").dataset.signature=signature;
    const tabs=(state.tabs||[]).map(tab=>{
      const wrapper=document.createElement("div");wrapper.className="browser-tab";wrapper.role="tab";wrapper.setAttribute("aria-selected",String(tab.id===state.activeId));
      const button=document.createElement("button");button.type="button";button.textContent=tab.title || tab.url || "New tab";button.title=button.textContent;
      button.disabled=!controlled;button.onclick=()=>input({command:"select-tab",tabId:tab.id});
      const close=document.createElement("button");close.type="button";close.textContent="×";close.setAttribute("aria-label",`Close ${button.textContent}`);close.disabled=!controlled;close.onclick=()=>input({command:"close-tab",tabId:tab.id});
      wrapper.append(button,close);return wrapper;
    });
    const add=document.createElement("button");add.id="new-browser-tab";add.textContent="＋";add.setAttribute("aria-label","New browser tab");add.disabled=!controlled;add.onclick=()=>input({command:"new-tab"});
    $("browser-tabs").replaceChildren(...tabs,add);
  }
  if(controlled && state.dialog){
    siteDialog=state.dialog;$("site-dialog-title").textContent=state.dialog.type;$("site-dialog-message").textContent=state.dialog.message;
    $("site-dialog-input").hidden=state.dialog.type!=="prompt";
    if(!$("browser-dialog").open){$("site-dialog-input").value=state.dialog.defaultValue || "";$("browser-dialog").showModal();}
  }else{siteDialog=undefined;$("browser-dialog").close();}
}
async function refreshPage(target) {
  if(!target || target.unavailable) return;
  renderTabs(target,await command(target,{command:"tabs"}));
}
async function capture() {
  if(capturing || !selected || selected.unavailable || document.hidden || stopped) return;
  const target=selected,epoch=generation;capturing=true;
  try {
    const result=await command(target,{command:"screenshot"});
    if(epoch!==generation || !selected || key(selected)!==key(target)) return;
    const image=new Image();image.src=`data:${result.mimeType};base64,${result.data}`;await image.decode();
    if(epoch!==generation) return;
    frame=result;$("browser-screen").src=image.src;$("browser-screen").hidden=false;$("browser-welcome").hidden=true;
    $("browser-live").textContent=`● Live · ${target.host}`;
  }catch(error){if(epoch===generation){frame=undefined;$("browser-live").textContent="Reconnecting…";status(error.message,true);}}
  finally{capturing=false;}
}
function input(body) {
  if(!selected || !controlled) {status("Take control to interact with this browser");return;}
  const target=selected,tab=activeTab;
  void action(async()=>{const state=await command(target,{...body,...(body.tabId?{}:{tabId:tab})});renderTabs(target,state);});
}
function point(event) {
  if(!frame || frame.tabId!==activeTab || !controlled) return;
  const box=$("browser-screen").getBoundingClientRect(),scale=Math.min(box.width/frame.width,box.height/frame.height);
  const x=(event.clientX-box.left-(box.width-frame.width*scale)/2)/scale,y=(event.clientY-box.top-(box.height-frame.height*scale)/2)/scale;
  if(x<0 || y<0 || x>=frame.width || y>=frame.height) return;
  return {x,y};
}
$("launch").onsubmit=event=>{event.preventDefault();void action(async()=>{
  const host=$("lab-host").value,engine=$("lab-engine").value;$("lab-new").disabled=true;status(`Starting ${engineNames[engine]} on ${host}…`);
  try{const created=await request({host},"/sessions","POST",{engine});await refresh();await select({...created,host});}finally{$("lab-new").disabled=false;}
});};
$("take-control").onclick=()=>void action(async()=>{
  const target=selected;if(!target)return;
  const result=await request(target,`/sessions/${target.id}/control`,"POST",{paused:!controlled});
  if(selected && key(selected)===key(target)){controlled=result.controlledByYou;selected={...selected,...result};frame=undefined;controls();await refreshPage(target);status(controlled?"You have control. Test clients are disconnected.":"Watching live. Services can reconnect.");}
});
$("close-session").onclick=()=>void action(async()=>{const target=selected;if(!target)return;await request(target,`/sessions/${target.id}`,"DELETE");await select(undefined);await refresh();status("Session closed");});
$("connect-test").onclick=()=>void action(async()=>{const target=selected;if(!target)return;const info=await request(target,`/sessions/${target.id}/automation`);$("test-host").textContent=`Run on ${target.host}:`;$("test-command").textContent=`hey-boss browser-lab connect ${target.id}`;$("test-version").textContent=`${engineNames[info.engine]} ${info.version} · Playwright ${info.playwrightVersion}`;$("test-connection").showModal();});
$("navigate").onsubmit=event=>{event.preventDefault();let url=$("address").value.trim();if(url && !/^[a-z][a-z\d+.-]*:/i.test(url))url="https://"+url;input({command:"goto",url});};
for(const button of document.querySelectorAll("[data-command]"))button.onclick=()=>input({command:button.dataset.command});
$("capture").onclick=()=>{if(!frame)return;const a=document.createElement("a");a.href=$("browser-screen").src;a.download=`browser-${selected.id}.jpg`;a.click();};
$("site-dialog-form").onsubmit=event=>{event.preventDefault();if(siteDialog)input({command:"dialog",accept:true,text:$("site-dialog-input").value,dialogId:siteDialog.id});};
$("site-dialog-cancel").onclick=()=>{if(siteDialog)input({command:"dialog",accept:false,text:"",dialogId:siteDialog.id});};
$("browser-dialog").addEventListener("cancel",event=>{event.preventDefault();$("site-dialog-cancel").click();});
const screen=$("browser-screen");
screen.oncontextmenu=event=>event.preventDefault();
screen.onpointerdown=event=>{const location=point(event);if(!location)return;event.preventDefault();screen.focus();screen.setPointerCapture(event.pointerId);input({command:"pointer",type:"mousePressed",...location,button:["left","middle","right"][event.button]||"left",buttons:event.buttons,clickCount:event.detail||1,modifiers:(event.altKey?1:0)|(event.ctrlKey?2:0)|(event.metaKey?4:0)|(event.shiftKey?8:0)});};
screen.onpointerup=event=>{const location=point(event);if(!location)return;event.preventDefault();input({command:"pointer",type:"mouseReleased",...location,button:["left","middle","right"][event.button]||"left",buttons:0,clickCount:event.detail||1});};
screen.onkeydown=event=>{
  if(!controlled)return;
  if((event.metaKey||event.ctrlKey)&&event.key.toLowerCase()==="v")return;
  event.preventDefault();
  if(event.key.length===1 && !event.ctrlKey && !event.metaKey && !event.altKey)input({command:"type",text:event.key});
  else if(!["Control","Shift","Alt","Meta"].includes(event.key))input({command:"press",key:[event.ctrlKey&&"Control",event.metaKey&&"Meta",event.altKey&&"Alt",event.shiftKey&&"Shift",event.key].filter(Boolean).join("+")});
};
screen.onpaste=event=>{event.preventDefault();input({command:"type",text:event.clipboardData.getData("text/plain")});};
let wheel;
screen.addEventListener("wheel",event=>{const location=point(event);if(!location)return;event.preventDefault();if(wheel)return;wheel=setTimeout(()=>{wheel=undefined;},40);input({command:"scroll",...location,deltaX:event.deltaX,deltaY:event.deltaY});},{passive:false});
setInterval(()=>{if(!document.hidden && !polling && csrf){polling=true;void refresh().then(()=>refreshPage(selected)).catch(error=>status(error.message,true)).finally(()=>{polling=false;});}},3000);
setInterval(()=>void capture(),500);
setInterval(()=>{if(controlled && selected && !document.hidden){const target=selected;void request(target,`/sessions/${target.id}/control`,"POST",{paused:true}).catch(error=>{if(selected && key(selected)===key(target)){controlled=false;controls();status(error.message,true);}});}},10000);
window.addEventListener("pagehide",()=>{stopped=true;generation++;});
window.addEventListener("pageshow",()=>{stopped=false;});
document.addEventListener("visibilitychange",()=>{if(!document.hidden)void refresh().catch(error=>status(error.message,true));});
async function start(){HeyBossUI.icons();controls();const boot=await api("/api/bootstrap");csrf=boot.csrf;await refresh();status("Choose a session or open a browser on a server");}
void start().catch(error=>status(error.message,true));
