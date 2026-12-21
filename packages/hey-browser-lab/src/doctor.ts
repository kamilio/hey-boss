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
for(const [engine,type] of Object.entries({chromium,firefox,webkit})) {
  const session=await call("/sessions","POST",{engine});
  try {
    const info=await call(`/sessions/${session.id}/automation`);
    const client=await type.connect(info.wsEndpoint,{headers});
    try {
      const page=client.contexts()[0].pages()[0];
      await page.goto("https://example.com",{waitUntil:"domcontentloaded",timeout:20_000});
      await page.setContent("<h1>Browser Lab ready</h1>");
      if (await page.locator("h1").textContent()!=="Browser Lab ready") throw Error("Browser content mismatch");
      if (!(await page.screenshot()).length) throw Error("Browser rendering failed");
    } finally {await client.close();}
    const again=await type.connect(info.wsEndpoint,{headers});
    try {
      if (await again.contexts()[0].pages()[0].locator("h1").textContent()!=="Browser Lab ready") throw Error("Session did not survive disconnect");
    } finally {await again.close();}
    console.log(JSON.stringify({engine,version:info.version,playwright:info.playwrightVersion,https:true,ready:true}));
  } finally {await call(`/sessions/${session.id}`,"DELETE");}
}
