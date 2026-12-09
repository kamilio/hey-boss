// PLAYWRIGHT_MODULE=/path/to/playwright/index.mjs node tools/shelf_browser_checks.mjs
import {createServer} from 'node:http';
import {readFileSync, mkdirSync} from 'node:fs';
import {resolve} from 'node:path';
import assert from 'node:assert/strict';
const {chromium, webkit} = await import(process.env.PLAYWRIGHT_MODULE || 'playwright');
const source = resolve('src/issues/web'), project = 'github.com/example/runtime';
const rows = Array.from({length:105},(_,i) => ({sha:i.toString(16).padStart(40,'0'),task:i===0?42:0,
  title:i===0?'Keep saved work available when a companion reconnects and a long project name crosses the phone screen':i===1?'<img src=x onerror=alert(1)> & "quoted"':'Improve the runtime '+i,saved_at:Date.now()-i*3600000}));
let failing = false, delayed = false, requests = 0, opened = 0, dropFail = false, removed = new Set();
let comments = [];
let reviewError = null;
const server = createServer(async (req,res) => {
  res.setHeader('Content-Type','application/json');
  if (req.url === '/') { res.setHeader('Content-Type','text/html'); return res.end('<h1>Review saved work</h1>'); }
  if (req.url === '/api/bootstrap') return res.end(JSON.stringify({ok:true,csrf:'fixture',actor:{id:'fixture'},project:{id:project,name:'Runtime'},projects:[{id:project,name:'Runtime',has_shelf:true},{id:'named:empty',name:'Empty project',has_shelf:false}]}));
  if (req.url === '/api/action') {
    let body = ''; for await (const part of req) body += part;
    const value = JSON.parse(body);
    if ((value.operation.action === 'shelf' && value.operation.operation.command === 'open') ||
        (value.operation.action === 'commit_review' && value.operation.operation.command === 'view')) {
      opened++;
      assert.equal(value.project,project); assert.equal(value.host,'connected-mac');
      assert.equal(value.request_id,undefined,'Loading and retrying a review never writes');
      if (reviewError) { res.statusCode = 503; return res.end(JSON.stringify({ok:false,error:reviewError})); }
      const row = rows.find(row => row.sha === (value.operation.commit || value.operation.operation.sha));
      return res.end(JSON.stringify({ok:true,number:row.task,review:{sha:row.sha,message:row.title,author:'Test',authored_at:new Date(row.saved_at).toISOString(),patch:'diff --git a/src/example.rs b/src/example.rs\n--- a/src/example.rs\n+++ b/src/example.rs\n@@ -1 +1 @@\n-old\n+new\n'},message_body_html:'',comments}));
    }
    if (value.operation.action === 'commit_review') {
      const operation = value.operation.operation;
      if (operation.command === 'comment') {
        const comment = {id:String(comments.length+1),location:operation.location ?? null,body:operation.body,author:'Test',createdAt:Date.now(),updatedAt:Date.now()};
        comments.push(comment); return res.end(JSON.stringify({ok:true,comment}));
      }
      if (operation.command === 'edit_comment') {
        const comment = comments.find(c => c.id === operation.id); comment.body=operation.body;
        return res.end(JSON.stringify({ok:true,comment}));
      }
      if (operation.command === 'delete_comment') comments = comments.filter(c => c.id !== operation.id);
      return res.end(JSON.stringify({ok:true,comments}));
    }
    if (value.operation.action === 'view') return res.end(JSON.stringify({ok:true,issue:{number:42,title:'Review saved work',state:'open',assignee:null},comments:[]}));
    if (value.operation.action !== 'shelf') return res.end(JSON.stringify({ok:true,jobs:[],next_cursor:null,issues:[]}));
    if (value.operation.operation.command === 'drop') {
      assert.equal(value.project,project); assert.equal(value.host,'connected-mac'); assert.ok(value.request_id);
      if (dropFail) { res.statusCode=503; return res.end(JSON.stringify({ok:false,error:{message:'Could not remove shelf item'}})); }
      removed.add(value.operation.operation.sha); return res.end(JSON.stringify({ok:true}));
    }
    assert.equal(value.operation.operation.command,'list','Overview never fetches patches'); requests++;
    if (failing) { res.statusCode = 503; return res.end(JSON.stringify({ok:false,error:{message:'Connection interrupted. Retry.'}})); }
    if (delayed) await new Promise(done => setTimeout(done,350));
    const data = value.project === project ? rows.filter(row => !removed.has(row.sha)) : [], offset = value.operation.operation.offset;
    assert.equal(typeof offset,'number','Website always requests bounded pages');
    return res.end(JSON.stringify({ok:true,project:{id:value.project,name:data.length?'Runtime':'Empty project'},has_shelf:data.length>0,entries:data.slice(offset,offset+100),next_offset:offset+100<data.length?offset+100:null}));
  }
  const name = req.url.split('?')[0].slice(1) || 'shelf';
  if (!/^(?:git-review\/)?[\w.-]+$/.test(name)) { res.statusCode = 404; return res.end(); }
  try {
    let bytes = readFileSync(resolve(source,['shelf','commit-review'].includes(name) ? name+'.html' : name));
    if (name === 'shelf') bytes = Buffer.from(bytes.toString().replace('<!--app-shell-->',readFileSync(resolve(source,'app-shell.html'),'utf8').replace(/<!--[^]*?-->/g,'')));
    res.setHeader('Content-Type',name.endsWith('.css')?'text/css':name.endsWith('.js')?'text/javascript':name.endsWith('.png')?'image/png':'text/html'); res.end(bytes);
  } catch { res.statusCode = 404; res.end(); }
});
await new Promise(done => server.listen(0,'127.0.0.1',done));
const origin = `http://127.0.0.1:${server.address().port}`;
try {
  for (const engine of [chromium,webkit]) {
    removed = new Set(); comments = [];
    const browser = await engine.launch(engine === chromium ? {channel:'chrome',headless:true} : {headless:true});
    try {
      const context = await browser.newContext(), page = await context.newPage(), errors = [];
      await page.clock.install();
      page.on('pageerror',e => errors.push(e.message));
      await page.addInitScript(() => {
        window.copied = [];
        Object.defineProperty(navigator,'clipboard',{configurable:true,value:{writeText:async text => { window.copied.push(text); }}});
      });
      await page.goto(`${origin}/shelf#${new URLSearchParams({project,host:'connected-mac'})}`);
      await page.waitForFunction(() => document.querySelectorAll('.shelf-row').length === 100);
      assert.equal(await page.locator('#nav-shelf').getAttribute('aria-current'),'page');
      assert.equal(await page.locator('#nav-shelf').getAttribute('hidden'),null);
      assert.match(await page.locator('.shelf-meta a[href^="/#"]').first().getAttribute('href'),/issue=42.*host=connected-mac/);
      assert.equal(await page.locator('.shelf-meta a[href^="/commit-review"]').first().getAttribute('href'),await page.locator('.shelf-title a').first().getAttribute('href'));
      assert.equal(await page.locator('.shelf-meta time').first().innerText(),'just now');
      assert.match(await page.locator('.shelf-meta time').nth(1).innerText(),/1 hour ago/);
      assert.ok(await page.locator('.shelf-meta time').first().getAttribute('title'));
      assert.match(await page.locator('#nav-issues').getAttribute('href'),/host=connected-mac/);
      assert.equal(await page.locator('.shelf-title img').count(),0,'Titles are escaped');
      const copy = page.locator('.shelf-row .shelf-copy').first();
      await copy.focus(); await page.keyboard.press('Enter');
      assert.deepEqual(await page.evaluate(() => window.copied),[`g pop ${rows[0].sha}`]);
      assert.equal(await copy.innerText(),'');
      assert.equal(await page.locator('#shelf-copy-status').innerText(),'Command copied');
      await page.locator('#shelf-copy-list').click();
      assert.equal(await page.evaluate(() => window.copied.at(-1)),'g list');
      await page.evaluate(() => {
        Object.defineProperty(navigator,'clipboard',{configurable:true,value:undefined});
        document.execCommand = command => { if (command === 'copy') window.copied.push(document.activeElement.value); return true; };
      });
      await copy.click();
      assert.equal(await page.evaluate(() => window.copied.at(-1)),`g pop ${rows[0].sha}`,'HTTP clipboard fallback copies the full SHA');
      assert.equal(await page.locator('textarea').count(),0,'Fallback field is cleaned up');
      await page.evaluate(() => { document.execCommand = () => false; });
      await copy.click();
      assert.match(await page.locator('#shelf-copy-status').innerText(),new RegExp(rows[0].sha),'Clipboard failure leaves a selectable command');
      assert.equal(await page.locator('textarea').count(),0);
      const output = process.env.SHELF_SCREENSHOTS;
      if (output) mkdirSync(output,{recursive:true});
      for (const [width,height] of [[1440,1000],[768,1000],[390,844],[320,760]]) for (const colorScheme of ['light','dark']) {
        await page.setViewportSize({width,height}); await page.emulateMedia({colorScheme});
        assert.ok(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth),`${engine.name()} ${width} ${colorScheme}: no horizontal overflow`);
        assert.ok(await copy.isVisible());
        if (output) await page.screenshot({path:resolve(output,`${engine.name()}-${width}-${colorScheme}.png`)});
      }
      await page.locator('#shelf-more').click();
      await page.waitForFunction(() => document.querySelectorAll('.shelf-row').length === 105);
      assert.equal(await page.locator('#shelf-more').isVisible(),false);
      assert.equal(await page.locator('#shelf-refresh, .shelf-hint').count(),0);
      assert.ok(await page.locator('.shelf-group').count() > 1,'Commits are grouped by date');
      assert.equal(await page.locator('#shelf-status').innerText(),'105');
      failing = true; await page.clock.fastForward(30000); await page.locator('#shelf-error').waitFor({state:'visible'});
      assert.equal(await page.locator('.shelf-row').count(),105,'Errors preserve loaded shelf');
      failing = false; await page.clock.fastForward(30000); await page.locator('#shelf-error').waitFor({state:'hidden'});
      await page.waitForFunction(() => !document.querySelector('#shelf-more').disabled);
      assert.equal(await page.locator('.shelf-row').count(),105,'Refresh preserves expanded pages');
      await page.locator('#project-trigger').click(); await page.locator('[data-project="named:empty"]').click();
      await page.locator('#shelf-empty').waitFor({state:'visible'});
      assert.equal(await page.locator('#nav-shelf').getAttribute('hidden'),'');
      assert.equal(await page.locator('.shelf-row').count(),0);
      delayed = true;
      await page.evaluate(project => { location.hash = new URLSearchParams({project}); },project);
      await page.waitForTimeout(75);
      await page.evaluate(() => { location.hash = 'project=named%3Aempty'; });
      await page.waitForTimeout(500);
      assert.equal(await page.locator('.shelf-row').count(),0,'Stale response cannot show another project’s shelf'); delayed = false;
      await page.evaluate(() => { window.fixtureHidden = true; Object.defineProperty(document,'hidden',{get:() => window.fixtureHidden}); document.dispatchEvent(new Event('visibilitychange')); });
      const before = requests; await page.clock.fastForward(90000);
      assert.equal(requests,before,'Hidden pages stop polling');
      await page.evaluate(() => { window.fixtureHidden = false; document.dispatchEvent(new Event('visibilitychange')); });
      await page.waitForFunction(() => !document.querySelector('#shelf-more').disabled);
      assert.ok(requests > before,'Returning refreshes synced data');
      await page.evaluate(() => { window.fixtureHidden = true; });
      const shelfUrl = `${origin}/shelf#${new URLSearchParams({project,host:'connected-mac'})}`;
      const beforeOpen = opened;
      await page.goto(shelfUrl); await page.locator('.shelf-title a').first().waitFor();
      assert.equal(opened,beforeOpen,'The list does not fetch patches');
      await page.locator('.shelf-meta a[href^="/commit-review"]').first().click();
      await page.locator('#review:not([hidden]) .file').waitFor();
      assert.equal(opened,beforeOpen+1);
      assert.equal(await page.locator('#total-additions').innerText(),'+1');
      assert.equal(await page.locator('#total-deletions').innerText(),'−1');
      assert.equal(await page.locator('#diff-stats').getAttribute('aria-label'),'1 additions, 1 deletions');
      assert.match(await page.locator('.unified-view .addition').innerText(),/new/);
      assert.match(await page.locator('#task-title').innerText(),/#42.*Review saved work/);
      assert.match(await page.locator('#task-title').getAttribute('href'),/issue=42.*host=connected-mac/);
      await page.locator('#task-title').click();
      await page.getByRole('heading',{name:'Review saved work',exact:true}).waitFor();
      assert.equal(new URL(page.url()).pathname,'/');
      assert.match(new URL(page.url()).hash,/issue=42/);
      await page.goto(shelfUrl); await page.locator('.shelf-title a').nth(1).click();
      await page.locator('#review:not([hidden]) .file').waitFor();
      assert.equal(await page.locator('#message-reader h1').innerText(),rows[1].title);
      assert.equal(await page.locator('#message-reader h1 img').count(),0);
      assert.equal(await page.locator('.task-strip').isVisible(),false,'Unlinked commits do not invent a task');
      assert.equal(await page.locator('#edit-message').isVisible(),true);
      assert.equal(await page.locator('.add-comment').first().isVisible(),true);
      await page.getByRole('button',{name:'Comment on commit',exact:true}).click();
      await page.locator('#global-comments textarea').fill('Global <script> note');
      await page.locator('#global-comments .submit-comment').click();
      await page.locator('#global-comments .comment-body').waitFor();
      assert.equal(comments[0].location,null);
      assert.equal(await page.locator('#global-comments script').count(),0);
      await page.locator('.unified-view .addition .add-comment').click();
      await page.locator('.file textarea').fill('Inline note');
      await page.locator('.file .submit-comment').click();
      await page.locator('.file .comment-body').first().waitFor();
      assert.equal(comments.length,2);
      await page.reload();
      await page.locator('#global-comments .comment-body').waitFor();
      assert.equal(await page.locator('#count').innerText(),'2 comments');
      await page.getByRole('button',{name:'Split',exact:true}).click();
      assert.equal(await page.locator('#global-comments .comment-body').innerText(),'Global <script> note');
      await page.locator('#global-comments .edit-comment').click();
      await page.locator('#global-comments textarea').fill('Edited global note');
      await page.getByRole('button',{name:'Unified',exact:true}).click();
      await page.locator('#global-comments .submit-comment').click();
      await page.waitForFunction(() => document.querySelector('#global-comments .comment-body')?.textContent === 'Edited global note');
      await page.locator('#global-comments .delete-comment').click();
      await page.locator('#global-comments .confirm-delete').click();
      await page.waitForFunction(() => !document.querySelector('#global-comments .comment-body'));
      assert.equal(comments.length,1);
      await page.locator('#task-title').click();
      await page.locator('.shelf-title a').first().waitFor();
      const remove = page.locator('.shelf-delete').first();
      page.once('dialog',dialog => dialog.dismiss()); await remove.click();
      assert.equal(removed.size,0,'Cancelling keeps the shelf item');
      dropFail = true;
      page.once('dialog',dialog => dialog.accept()); await remove.click();
      await page.locator('#shelf-error').waitFor({state:'visible'});
      assert.equal(removed.size,0,'Failed removal keeps the shelf item');
      dropFail = false;
      page.once('dialog',dialog => dialog.accept()); await remove.click();
      await page.waitForFunction(sha => !document.querySelector(`.shelf-delete[data-sha="${sha}"]`),rows[0].sha);
      assert.equal(removed.has(rows[0].sha),true);
      for (const scope of [{shelf:'1'}, {issue:'42'}]) {
        reviewError = {code:'review_not_available',message:'No saved review; open this commit from its Git checkout first'};
        const url = `${origin}/commit-review?${new URLSearchParams({project,host:'connected-mac',commit:rows[0].sha,...scope})}`;
        await page.goto(url);
        await page.waitForFunction(() => document.querySelector('#loading-title')?.textContent.includes('sync'));
        assert.ok(await page.locator('#loading .spinner').isVisible());
        assert.match(await page.locator('#loading-detail').innerText(),/open automatically/);
        if (output && scope.shelf) await page.screenshot({path:resolve(output,`${engine.name()}-review-sync.png`)});
        for (let i=0;i<4;i++) {
          const retry = page.waitForResponse(r => r.url().endsWith('/api/action'));
          await page.clock.fastForward(11000); await retry;
        }
        await page.waitForFunction(() => document.querySelector('#loading-detail')?.textContent.includes('keep checking'));
        const beforeHidden = opened;
        await page.evaluate(() => Object.defineProperty(document,'hidden',{configurable:true,value:true}));
        await page.clock.fastForward(30000);
        assert.equal(opened,beforeHidden,'Hidden reviews pause polling');
        await page.evaluate(() => delete document.hidden);
        reviewError = null;
        await page.clock.fastForward(11000);
        await page.locator('#review').waitFor({state:'visible'});
        assert.equal(await page.locator('#loading').count(),0);
        assert.equal(await page.locator('#commit-sha').innerText(),rows[0].sha.slice(0,7));
        const loaded = opened;
        await page.locator('#edit-message').click();
        await page.locator('#commit-message').fill('Keep my draft');
        await page.clock.fastForward(60000);
        assert.equal(opened,loaded,'Polling stops once the review arrives');
        assert.equal(await page.locator('#commit-message').inputValue(),'Keep my draft');
        reviewError = {code:'invalid_input',message:'Ambiguous review SHA; use more digits'};
        await page.goto(url);
        await page.getByRole('heading',{name:'Could not open this review'}).waitFor();
        assert.match(await page.locator('#review-main').innerText(),/Ambiguous review SHA/);
        const failed = opened;
        await page.clock.fastForward(60000);
        assert.equal(opened,failed,'Permanent errors are not retried');
        reviewError = null;
      }
      assert.deepEqual(errors,[]);
      console.log(`Passed ${engine.name()}: shelf navigation and editing, delayed review sync and automatic loading, long waits, hidden-tab suspension, permanent errors, draft preservation, phone/tablet/desktop light and dark layouts.`);
    } finally { await browser.close(); }
  }
} finally { await new Promise(done => server.close(done)); }
