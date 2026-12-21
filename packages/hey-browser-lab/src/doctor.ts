import {readFile} from "node:fs/promises";
import {chromium,firefox,webkit} from "playwright-core";
const {url}=JSON.parse(await readFile("endpoint.json","utf8"));
const headers={Authorization:`Bearer ${(await readFile("token","utf8")).trim()}`};
async function call(path:string, method="GET",body?:unknown) {
  const response=await fetch(`${url}/browser/api${path}`,{method,headers:{...headers,"Content-Type":"application/json"},body:body===undefined?undefined:JSON.stringify(body)});
  const result=await response.json();
  if (!response.ok) throw Error(result.error);
  return result;
}
await call("/health");
for(const options of [{engine:"chromium"},{engine:"firefox"},{engine:"webkit"},{profile:"iphone"},{profile:"android"}]) {
  const session=await call("/sessions","POST",options);
  const engine=session.engine,type={chromium,firefox,webkit}[engine];
  try {
    const info=await call(`/sessions/${session.id}/automation`);
    const client=await type.connect(info.wsEndpoint,{headers});
    try {
      const page=client.contexts()[0].pages()[0];
      await page.goto("https://example.com",{waitUntil:"domcontentloaded",timeout:20_000});
      await page.setContent('<meta name="viewport" content="width=device-width,initial-scale=1"><h1>Browser Lab ready</h1>');
      if (options.profile && !await page.evaluate(()=>(navigator.maxTouchPoints>0 || "ontouchstart" in window) && /iPhone|Android/.test(navigator.userAgent))) throw Error("Mobile profile was not applied");
      if (await page.locator("h1").textContent()!=="Browser Lab ready") throw Error("Browser content mismatch");
      const frame=await call(`/sessions/${session.id}/commands`,"POST",{command:"screenshot"});
      if (!frame.data?.length) throw Error("Browser rendering failed");
    } finally {await client.close();}
    const again=await type.connect(info.wsEndpoint,{headers});
    try {
      if (await again.contexts()[0].pages()[0].locator("h1").textContent()!=="Browser Lab ready") throw Error("Session did not survive disconnect");
    } finally {await again.close();}
    console.log(JSON.stringify({engine,profile:session.profile,version:info.version,playwright:info.playwrightVersion,https:true,ready:true}));
  } finally {await call(`/sessions/${session.id}`,"DELETE");}
}
