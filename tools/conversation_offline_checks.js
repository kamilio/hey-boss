// Run through conversation_browser_checks.js with real assets and service workers.
// Every chat operation stays in this fixture; no provider or live chat is used.
async (page, fixture) => {
  const origin=new URL(page.url()).origin, context=page.context();
  const first='10000000-0000-4000-8000-000000000000', second='20000000-0000-4000-8000-000000000000';
  Object.assign(fixture,{blockState:true,chat:first,offline:false,busy:false,loseReply:false,revision:1,attempts:0,
    accepted:new Map(),messages:new Map([[first,[]],[second,[]]])});
  const {accepted,messages}=fixture;
  // WebKit simulates a lost Mac connection; Chrome also disables browser networking.
  const disconnect=async offline=>{fixture.offline=offline;if(fixture.browser==='chrome')await context.setOffline(offline);};
  const field=page.getByRole('textbox',{name:'Message'});
  const send=async text=>{await field.fill(text);await page.getByRole('button',{name:'Send message'}).click();};
  await page.evaluate(()=>{window.originalSet=Storage.prototype.setItem;Storage.prototype.setItem=function(k,v){if(k.startsWith('conversation-send:'))throw new DOMException('Full','QuotaExceededError');return window.originalSet.call(this,k,v);};});
  await send('First-use storage failure.');
  if(await field.inputValue()!=='First-use storage failure.' || !await page.locator('#notice').textContent() || accepted.size)
    throw Error('First-use storage failure silently lost the message');
  await page.evaluate(()=>Storage.prototype.setItem=window.originalSet);
  await send('Queued before knowing the chat.');
  await page.getByText('Queued · waiting for connection',{exact:true}).waitFor();
  if(!await page.getByRole('button',{name:'Send here',exact:true}).isDisabled())throw Error('Unassigned message can be sent without a connection');
  await field.fill('Draft before the first connection.');
  await page.waitForFunction(()=>!!navigator.serviceWorker.controller);
  await page.reload({waitUntil:'domcontentloaded'});
  if(await page.locator('#outbox article').count()!==1 || await page.evaluate(()=>queued()[0].chat!==null) || await field.inputValue()!=='Draft before the first connection.')
    throw Error('Reload before first state lost the unassigned message or draft');
  fixture.blockState=false;
  await page.waitForFunction(()=>!!snapshot?.queuedSend);
  await page.evaluate(()=>flushQueue());
  if(accepted.size || fixture.attempts || await page.locator('#outbox article').count()!==1)
    throw Error('First connection silently delivered an unassigned message');
  await page.getByRole('button',{name:'Send here',exact:true}).click();
  await page.waitForFunction(()=>!document.querySelector('#outbox').children.length);
  if(accepted.size!==1 || messages.get(first)[0]?.text!=='Queued before knowing the chat.' || messages.get(second).length)
    throw Error('Explicit Send here did not bind the unassigned message to the current chat');
  accepted.clear();messages.get(first).length=0;fixture.attempts=0;
  await page.waitForFunction(()=>!!navigator.serviceWorker.controller);
  await page.reload({waitUntil:'domcontentloaded'});
  if(await field.inputValue()!=='Draft before the first connection.') throw Error('First connection lost the draft on reload');
  await field.fill('Draft survives closing.');
  await disconnect(true);
  await page.reload({waitUntil:'domcontentloaded'});
  if(await field.inputValue()!=='Draft survives closing.') throw Error('Offline reload lost the draft');
  if(!await page.evaluate(()=>getComputedStyle(document.body).display==='flex' && [...document.styleSheets].filter(s=>s.href).every(s=>s.cssRules.length))) throw Error('Offline shell lost its styles');
  await send('First queued message.');
  await send('Second queued message.');
  await page.reload({waitUntil:'domcontentloaded'});
  if(await page.locator('#outbox article').count()!==2 || await field.inputValue()!=='') throw Error('Offline queue was not persisted before clearing the draft');
  await field.fill('An unsent draft.');
  fixture.busy=true;await disconnect(false);
  await page.waitForFunction(()=>connected);
  if(fixture.attempts!==0) throw Error('Busy Mac received a queued send');
  fixture.busy=false;
  await page.waitForFunction(()=>!document.querySelector('#outbox').children.length);
  if([...accepted.values()].join('|')!=='First queued message.|Second queued message.' || await field.inputValue()!=='An unsent draft.') throw Error('Reconnect reordered messages or erased the draft');
  // The Mac accepts the message, but its acknowledgement never reaches the browser.
  fixture.loseReply=true;await send('Lost acknowledgement.');
  await page.waitForFunction(()=>!connected);
  await disconnect(true);await page.reload({waitUntil:'domcontentloaded'});
  if(await page.locator('#outbox article').count()!==1) throw Error('Lost acknowledgement dropped the queued message');
  await disconnect(false);
  await page.waitForFunction(()=>!document.querySelector('#outbox').children.length);
  if(accepted.size!==3 || fixture.attempts!==4) throw Error('Acknowledgement retry duplicated a message');
  // Desktop selection changes cannot redirect this tab or its queued message.
  await disconnect(true);await send('Belongs to first chat.');
  fixture.chat=second;fixture.revision++;await disconnect(false);
  await page.waitForFunction(()=>!document.querySelector('#outbox').children.length);
  if(await page.evaluate(()=>snapshot.chat)!==first || messages.get(second).length || accepted.size!==4) throw Error('Desktop selection redirected the phone');
  if(messages.get(first).at(-1).text!=='Belongs to first chat.') throw Error('Original chat did not receive its queued message');
  // Two open tabs share the outbox and must not race its writes or sends.
  fixture.busy=true;await page.waitForFunction(()=>snapshot.canSend===false);
  await send('One shared outbox.');
  const other=await context.newPage();await other.goto(origin);
  await other.waitForFunction(()=>!!snapshot);
  if(await other.locator('#outbox article').count()!==1) throw Error('Second tab cannot see the queue');
  const before=fixture.attempts;fixture.busy=false;
  await page.waitForFunction(()=>!document.querySelector('#outbox').children.length);
  await other.waitForFunction(()=>!document.querySelector('#outbox').children.length);
  if(fixture.attempts-before!==1 || accepted.size!==5) throw Error('Two tabs submitted the same queue item');
  await other.close();
  // A full/unavailable browser store must keep the text visible instead of claiming success.
  await page.evaluate(()=>{window.originalSet=Storage.prototype.setItem;Storage.prototype.setItem=function(k,v){if(k.startsWith('conversation-send:'))throw new DOMException('Full','QuotaExceededError');return window.originalSet.call(this,k,v);};});
  await send('Keep on storage failure.');
  if(await field.inputValue()!=='Keep on storage failure.' || accepted.size!==5 || !await page.locator('#notice').textContent()) throw Error('Storage failure discarded or sent the draft without explanation');
  await page.evaluate(()=>Storage.prototype.setItem=window.originalSet);
  return 'Conversations offline checks passed: reload, ordered queue, busy Mac, lost acknowledgement, chat changes, two tabs, storage failure';
}
