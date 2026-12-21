import {test,expect,spyOn} from "bun:test";
import {chromium} from "playwright-core";
import {startLab} from "./server.ts";

test("service owns sessions across client disconnects and fences manual input",async () => {
  const token="browser-lab-test-token", lab=startLab(token);
  const base=`${lab.server.url.origin}/browser/api`;
  const headers={Authorization:`Bearer ${token}`,"Content-Type":"application/json"};
  async function call(path:string,method="GET",body?:unknown,controller="viewer") {
    const response=await fetch(base+path,{method,headers:{...headers,"x-browser-controller":controller},body:body===undefined?undefined:JSON.stringify(body)});
    return {status:response.status,body:await response.json()};
  }
  try {
    expect((await fetch(base+"/sessions")).status).toBe(401);
    expect((await fetch(base+"/sessions",{headers:{...headers,Origin:"https://outside.test"}})).status).toBe(403);
    expect((await call("/sessions","POST",{engine:"private-engine"})).status).toBe(400);
    const opened=await call("/sessions","POST",{engine:"chromium"});
    expect(opened.status).toBe(201);
    const id=opened.body.id;
    const info=(await call(`/sessions/${id}/automation`)).body;
    let browser=await chromium.connect(info.wsEndpoint,{headers});
    let page=browser.contexts()[0].pages()[0];
    await page.setContent('<h1>Owned by server</h1><input aria-label="Name">');
    await browser.close();
    browser=await chromium.connect(info.wsEndpoint,{headers});
    page=browser.contexts()[0].pages()[0];
    expect(await page.locator("h1").textContent()).toBe("Owned by server");
    expect((await call(`/sessions/${id}/commands`,"POST",{command:"fill",selector:"input",text:"blocked"})).status).toBe(409);
    expect((await call(`/sessions/${id}/control`,"POST",{paused:true})).status).toBe(200);
    await new Promise(resolve=>setTimeout(resolve,50));
    expect(browser.isConnected()).toBe(false);
    expect((await call(`/sessions/${id}/automation`)).status).toBe(409);
    expect((await call(`/sessions/${id}/control`,"POST",{paused:true},"other-viewer")).status).toBe(409);
    expect((await call(`/sessions/${id}/commands`,"POST",{command:"fill",selector:"input",text:"manual"})).status).toBe(200);
    const frame=await call(`/sessions/${id}/commands`,"POST",{command:"screenshot"});
    expect(frame.status).toBe(200);
    expect(frame.body.data.length).toBeGreaterThan(100);
    await call(`/sessions/${id}/control`,"POST",{paused:false});
    browser=await chromium.connect(info.wsEndpoint,{headers});
    expect(await browser.contexts()[0].pages()[0].locator("input").inputValue()).toBe("manual");
    const second=await call("/sessions","POST",{engine:"chromium"});
    expect(second.body.id).not.toBe(id);
    await call(`/sessions/${id}`,"DELETE");
    expect((await call(`/sessions/${id}/automation`)).status).toBe(404);
    expect((await call("/sessions")).body.sessions).toHaveLength(1);
  } finally {await lab.close();}
},30_000);

test("long-running service gets a full idle period after disconnect",async () => {
  const token="browser-lab-idle-test-token",lab=startLab(token);
  const base=`${lab.server.url.origin}/browser/api`;
  const headers={Authorization:`Bearer ${token}`,"Content-Type":"application/json"};
  const now=Date.now;
  let elapsed=0;
  const clock=spyOn(Date,"now").mockImplementation(()=>now()+elapsed);
  let browser;
  try {
    const session=await fetch(base+"/sessions",{method:"POST",headers,body:JSON.stringify({engine:"chromium"})}).then(r=>r.json());
    const info=await fetch(`${base}/sessions/${session.id}/automation`,{headers}).then(r=>r.json());
    browser=await chromium.connect(info.wsEndpoint,{headers});
    await browser.contexts()[0].pages()[0].setContent("<h1>Long-running service</h1>");
    elapsed=31*60_000;
    await browser.close();
    await new Promise(resolve=>setTimeout(resolve,11_000));
    browser=await chromium.connect(info.wsEndpoint,{headers});
    expect(await browser.contexts()[0].pages()[0].locator("h1").textContent()).toBe("Long-running service");
  } finally {clock.mockRestore();await browser?.close();await lab.close();}
},30_000);
