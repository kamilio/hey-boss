// Real Playwright services behind the same HTTP contract as the fleet-backed UI.
import {readFile,mkdir} from "node:fs/promises";
import {resolve} from "node:path";
import {chromium} from "../packages/hey-browser-lab/node_modules/playwright-core/index.mjs";
import {startLab} from "../packages/hey-browser-lab/src/server.ts";

const root=resolve(import.meta.dir,".."), web=resolve(root,"src/issues/web"), token="browser-ui-fixture-token";
const labs={devbox:startLab(token),devboxkjopekpoe:startLab(token)};
async function request(host:string,path:string,method="GET",body?:unknown,controller="") {
  const response=await fetch(`${labs[host].server.url.origin}/browser/api${path}`,{method,headers:{Authorization:`Bearer ${token}`,"Content-Type":"application/json","x-browser-controller":controller},body:body===undefined?undefined:JSON.stringify(body)});
  return {ok:true,status:response.status,body:await response.json()};
}
const server=Bun.serve({hostname:"127.0.0.1",port:0,async fetch(req){
  const url=new URL(req.url);
  if(url.pathname==="/api/bootstrap")return Response.json({ok:true,csrf:"test",projects:[],project:{id:"named:Test",name:"Test"}});
  if(url.pathname==="/api/browser") {
    if(req.method==="GET")return Response.json({ok:true,machines:await Promise.all(Object.keys(labs).map(async host=>({host,available:true,...(await request(host,"/sessions")).body})))});
    const body=await req.json();return Response.json(await request(body.host,body.path,body.method,body.body,body.controller));
  }
  if(url.pathname==="/fixture")return new Response('<!doctype html><html><body style="font:20px system-ui;background:#f5f7fb;margin:80px"><h1>Browser Lab</h1><p>Shared by the service and viewer.</p><label>Name <input aria-label="Name"></label><button onclick="document.querySelector(\'h1\').textContent=\'Confirmed\'">Confirm</button></body></html>',{headers:{"Content-Type":"text/html"}});
  if(url.pathname==="/browser") {
    const shell=(await readFile(resolve(web,"app-shell.html"),"utf8")).replace(/<!--[\w-]+-->/g,"");
    return new Response((await readFile(resolve(web,"browser.html"),"utf8")).replace("<!--app-shell-->",shell),{headers:{"Content-Type":"text/html"}});
  }
  if(url.pathname==="/icon.png")return new Response(Bun.file(resolve(web,"icon.png")));
  if(/^\/[\w-]+\.(js|css)$/.test(url.pathname))return new Response(Bun.file(resolve(web,url.pathname.slice(1))));
  return new Response("Not found",{status:404});
}});
const browser=await chromium.launch({args:["--host-resolver-rules=MAP browser-lab.test 127.0.0.1"]});
const viewerOrigin=`http://browser-lab.test:${server.port}`;
let remote;
try {
  const empty=await browser.newPage({viewport:{width:1502,height:829}});
  await empty.route("**/api/browser",route=>route.fulfill({status:503,contentType:"application/json",body:JSON.stringify({error:"Server discovery unavailable"})}));
  await empty.goto(`${viewerOrigin}/browser`);
  await empty.getByRole("button",{name:"Retry",exact:true}).waitFor();
  if(await empty.locator("#navigate").isVisible() || await empty.locator("#session-actions").isVisible())throw Error("Viewer controls appear without a browser");
  await empty.unroute("**/api/browser");
  await empty.getByRole("button",{name:"Retry",exact:true}).click();
  await empty.waitForFunction(()=>document.querySelector("#lab-summary").textContent==="2 servers online");
  if(await empty.locator(".session-dashboard").isVisible())throw Error("Empty sessions row wastes space");
  await empty.locator("#launch-options summary").click();
  await empty.locator("#lab-host").selectOption("devbox");
  await empty.getByRole("button",{name:"Start browser",exact:true}).click();
  await empty.locator("#browser-screen:not([hidden])").waitFor();
  if(await empty.locator("#launch-options").getAttribute("open")!==null)throw Error("Creation controls stayed open after launch");
  await empty.locator("#close-session").click();
  await empty.getByRole("button",{name:"Keep running",exact:true}).click();
  if((await request("devbox","/sessions")).body.sessions.length!==1)throw Error("Canceling stop closed the browser");
  await empty.locator("#close-session").click();
  await empty.locator("#confirm-stop").click();
  await empty.waitForFunction(()=>document.querySelector("#session-count").textContent==="0 sessions");
  await empty.close();
  const created=(await request("devbox","/sessions","POST",{engine:"chromium"})).body;
  const other=(await request("devboxkjopekpoe","/sessions","POST",{engine:"chromium"})).body;
  const connection=(await request("devbox",`/sessions/${created.id}/automation`)).body;
  remote=await chromium.connect(connection.wsEndpoint,{headers:{Authorization:`Bearer ${token}`}});
  const shared=remote.contexts()[0].pages()[0];await shared.goto(`${server.url.origin}/fixture`);
  const confirmBox=await shared.getByRole("button",{name:"Confirm",exact:true}).boundingBox();
  const serviceViewport=shared.viewportSize();
  const page=await browser.newPage({viewport:{width:1502,height:829}}),errors:string[]=[];
  page.on("pageerror",error=>errors.push(error.message));
  await page.goto(`${viewerOrigin}/browser`);
  await page.waitForFunction(()=>document.querySelector("#lab-summary").textContent==="2 servers online");
  if(await page.evaluate(()=>isSecureContext || typeof crypto.randomUUID!=="undefined"))throw Error("Expected an insecure HTTP hostname");
  if(await page.locator("#browser-live").textContent()!=="No session selected")throw Error("Empty viewer incorrectly reports offline");
  await page.goto(`${viewerOrigin}/browser?host=devbox&session=${created.id}`);
  await page.locator(".browser-session").nth(1).waitFor();
  await page.locator("#browser-screen:not([hidden])").waitFor();
  if(await page.locator("#session-count").textContent()!=="2 sessions")throw Error("Sessions were not aggregated");
  if(!await page.locator("#session-list").textContent().then(text=>text.includes("devboxkjopekpoe")))throw Error("Missing server label");
  if(await page.locator(".browser-session").first().locator("strong").textContent()!=="127.0.0.1")throw Error("Missing title should use the site name");
  if(await page.locator("#browser-tabs").isVisible())throw Error("Single read-only tab wastes a row");
  if(await page.locator("#address").isDisabled() || !await page.locator("#address").evaluate(input=>input.readOnly))throw Error("Watching URL should be readable and selectable");
  const actualBox=await page.locator("#browser-screen").boundingBox();
  if(actualBox.width!==serviceViewport.width || actualBox.height!==serviceViewport.height)throw Error("Default view shrinks browser content");
  const viewportBox=await page.locator("#browser-viewport").boundingBox();
  if(viewportBox.y>270)throw Error("Browser toolbars consume too much screen height");
  await page.locator("#fullscreen").click();
  await page.waitForFunction(()=>Boolean(document.fullscreenElement));
  await page.locator("#fullscreen").click();
  await page.waitForFunction(()=>!document.fullscreenElement);
  await page.getByRole("button",{name:"Take control",exact:true}).click();
  await page.getByRole("button",{name:"Release control",exact:true}).waitFor();
  if(remote.isConnected())throw Error("Manual control did not disconnect the service client");
  for(const scale of ["actual","fit"]){
    await page.locator("#view-scale").selectOption(scale);
    await page.waitForFunction(()=>!document.querySelector<HTMLButtonElement>("#capture").disabled);
    const box=await page.locator("#browser-screen").boundingBox(),ratio=Math.min(box.width/serviceViewport.width,box.height/serviceViewport.height);
    const released=page.waitForResponse(response=>response.url().endsWith("/api/browser") && response.request().postDataJSON()?.body?.type==="mouseReleased");
    await page.mouse.click(box.x+(box.width-serviceViewport.width*ratio)/2+(confirmBox.x+confirmBox.width/2)*ratio,box.y+(box.height-serviceViewport.height*ratio)/2+(confirmBox.y+confirmBox.height/2)*ratio);
    await released;
    // Read through the service without taking another automation connection.
    const snapshot=(await request("devbox",`/sessions/${created.id}/commands`,"POST",{command:"snapshot"})).body;
    if(!JSON.stringify(snapshot).includes("Confirmed"))throw Error(`Pointer coordinates failed at ${scale} size`);
    await page.locator("#address").fill(`${server.url.origin}/fixture`);
    const navigated=page.waitForResponse(response=>response.url().endsWith("/api/browser") && response.request().postDataJSON()?.body?.command==="goto");
    await page.getByRole("button",{name:"Go",exact:true}).click();
    await navigated;
    await page.waitForFunction(()=>!document.querySelector<HTMLButtonElement>("#capture").disabled);
  }
  await page.locator("#view-scale").selectOption("actual");
  await page.locator("#address").fill(`${server.url.origin}/fixture?manual=1`);
  await page.getByRole("button",{name:"Go",exact:true}).click();
  await page.waitForFunction(()=>document.querySelector("#address").value.includes("manual=1"));
  await page.getByRole("button",{name:"Release control",exact:true}).click();
  await page.getByRole("button",{name:"Take control",exact:true}).waitFor();
  remote=await chromium.connect(connection.wsEndpoint,{headers:{Authorization:`Bearer ${token}`}});
  const viewport=remote.contexts()[0].pages()[0].viewportSize();
  await page.setViewportSize({width:390,height:844});
  await page.locator("#browser-screen:not([hidden])").waitFor();
  if(JSON.stringify(remote.contexts()[0].pages()[0].viewportSize())!==JSON.stringify(viewport))throw Error("Viewer resized the service viewport");
  if(await page.evaluate(()=>document.documentElement.scrollWidth>innerWidth))throw Error("Mobile layout overflows");
  await mkdir(resolve(root,".build"),{recursive:true});
  await page.screenshot({path:resolve(root,".build/browser-lab-mobile.png")});
  await page.setViewportSize({width:1502,height:829});
  await page.screenshot({path:resolve(root,".build/browser-lab-desktop.png")});
  await page.close();
  if((await request("devbox","/sessions")).body.sessions.length!==1)throw Error("Closing the viewer stopped the session");
  if(errors.length)throw Error(errors.join("\n"));
  console.log("PASS: HTTP startup/retry, empty state, creation/stop controls, compact layout, actual/Fit coordinates, fullscreen, stable viewport, viewer disconnect");
} finally {
  await remote?.close();await browser.close();server.stop(true);await Promise.all(Object.values(labs).map(lab=>lab.close()));
}
