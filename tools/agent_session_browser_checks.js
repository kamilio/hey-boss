// PLAYWRIGHT_CORE=/path/to/playwright-core node tools/agent_session_browser_checks.js
const {chromium, webkit} = require(process.env.PLAYWRIGHT_CORE || 'playwright-core');
const fs = require('node:fs');
const assert = require('node:assert/strict');
const path = require('node:path');
const assets = path.resolve(__dirname, '../src/issues/web');
const project = {id:'github.com/example/repo',name:'Example'};
const run = {id:'saved-run',project_id:project.id,project_name:project.name,number:7,title:'Restore saved conversations',actor_id:'codex:saved',session_id:'saved',state:'completed',started_at:1000,finished_at:60000};
const machine = {host:'devbox',hostname:'devbox',node:'node-1',state:'connected',heartbeat:Date.now()/1000,workers:[]};
const message = (id,role,text,label=role) => ({id,role,text,label,at:new Date(Number(id)*1000).toISOString(),...(role==='assistant'?{html:`<p>${text}</p>`}:{})});
(async () => {
  for (const engine of [chromium,webkit]) {
    const browser = await engine.launch({headless:true,...(engine === chromium ? {channel:"chrome"} : {})});
    try {
      const page = await browser.newPage();
      const errors = [], requests = [];
      let fail = false;
      page.on('pageerror', error => { errors.push(error.message); console.error(error.message); });
      await page.route('http://session.test/**', async route => {
        const url = new URL(route.request().url()); requests.push(url);
        if(url.pathname === '/api/bootstrap') return route.fulfill({json:{ok:true,csrf:'fixture',projects:[project],project,actor:{id:'human:boss'},boss:{name:'Boss'}}});
        if(url.pathname === '/api/fleet/assignment') return route.fulfill({json:{ok:true,machine,run,online:true}});
        if(url.pathname === '/api/fleet/status') return route.fulfill({json:{ok:true,machines:[machine]}});
        if(url.pathname === '/api/fleet/events') return route.fulfill({contentType:'text/event-stream',body:': connected\n\n'});
        if(url.pathname === '/api/fleet/conversation') {
          if(fail) return route.fulfill({status:503,json:{ok:false,error:{message:'Device disconnected. Reconnect to load its conversation.'}}});
          const earlier=url.searchParams.has('before');
          const messages=earlier?[message('1','user','Earlier question'),message('2','assistant','Earlier answer')]:url.searchParams.get('cursor')==='10'?[]:[message('3','user','Please restore the saved conversation.'),message('4','assistant','I will inspect the history.'),message('5','tool','{"cmd":"check history"}','exec_command'),message('6','tool','History found.','Result'),message('7','assistant','The saved conversation is restored.')];
          return route.fulfill({json:{ok:true,run,messages,cursor:10,older_cursor:earlier?0:3,has_earlier:!earlier,has_more:false,availability:'available'}});
        }
        if(url.pathname.startsWith('/api/')) return route.fulfill({json:{ok:true}});
        let file=url.pathname==='/agents/session'?'fleet.html':url.pathname.slice(1);
        if(!/^[\w.-]+$/.test(file) || !fs.existsSync(path.join(assets,file))) return route.fulfill({status:404,body:''});
        let body=fs.readFileSync(path.join(assets,file));
        if(file==='routes.js') body=body.toString().replace('/* ROUTE_DEFINITIONS */ []',fs.readFileSync(path.join(assets,'routes.json'),'utf8'));
        if(file==='fleet.html') body=body.toString().replace('<!--app-shell-->',fs.readFileSync(path.join(assets,'app-shell.html'),'utf8').replace(/<!--[^>]+-->/g,''));
        return route.fulfill({contentType:file.endsWith('.js')?'text/javascript':file.endsWith('.css')?'text/css':file.endsWith('.png')?'image/png':'text/html',body});
      });
      const url='http://session.test/agents/session#project='+encodeURIComponent(project.id)+'&host=devbox&run=saved-run';
      await page.goto('http://session.test/agents/session#project='+encodeURIComponent(project.id)+'&issue=7');
      await page.getByText('The saved conversation is restored.',{exact:true}).waitFor();
      assert.equal(await page.locator('.conversation-work:not([open])').count(),1);
      assert.equal(await page.getByText('I will inspect the history.',{exact:true}).isVisible(),false);
      await page.locator('.conversation-work>summary').click();
      assert.equal(await page.getByText('I will inspect the history.',{exact:true}).isVisible(),true);
      await page.locator('[data-message="5"]>summary').click();
      await page.getByText('{"cmd":"check history"}',{exact:true}).waitFor();
      await page.getByRole('button',{name:'Load earlier messages'}).click();
      await page.getByText('Earlier question',{exact:true}).waitFor();
      assert.equal(await page.locator('[data-message]').count(),7);
      assert.equal(await page.locator('[data-work="4"]').getAttribute('open'),'');
      assert.equal(await page.locator('[data-message="5"]').getAttribute('open'),'');
      assert.equal(await page.getByRole('button',{name:'Load earlier messages'}).isVisible(),false);
      for(const colorScheme of ['light','dark']) for(const width of [1440,768,390,320]) {
        await page.emulateMedia({colorScheme}); await page.setViewportSize({width,height:900});
        assert(await page.evaluate(()=>document.documentElement.scrollWidth<=innerWidth),`${engine.name()} ${colorScheme}/${width}: overflow ${await page.evaluate(()=>[...document.querySelectorAll("body *")].filter(el=>el.getBoundingClientRect().right>innerWidth+1).map(el=>el.id||el.className).slice(0,12))}`);
        assert.equal(await page.locator('.chat-message.user').first().evaluate(el=>getComputedStyle(el).borderRadius),'16px');
      }
      await page.goto(url+'&at=5');
      await page.locator('[data-message="5"].is-origin').waitFor();
      assert(await page.locator('[data-message="5"] pre').isVisible());
      assert(await page.locator('[data-work="4"]').evaluate(el=>el.open));
      run.finished_at=null; run.state='running'; await page.goto(url);
      await page.getByText('I will inspect the history.',{exact:true}).waitFor();
      run.finished_at=60000; run.state='completed';
      await page.getByRole('button',{name:'Refresh',exact:true}).click();
      await page.locator('.conversation-work>summary').filter({hasText:'Worked for'}).waitFor();
      assert.equal(await page.getByText('I will inspect the history.',{exact:true}).isVisible(),false);
      fail=true; await page.reload();
      await page.locator('#conversation-empty').filter({hasText:'Device disconnected'}).waitFor();
      fail=false; await page.getByRole('button',{name:'Refresh',exact:true}).click();
      await page.getByText('The saved conversation is restored.',{exact:true}).waitFor();
      assert.equal(await page.locator('#error').isVisible(),false);
      assert(requests.some(url=>url.searchParams.get('before')==='3'));
      assert.equal(errors.length,0,errors.join('\n'));
      console.log(`${engine.name()}: saved run outside recent activity, work disclosure, paging, invocation focus, recovery and responsive themes passed`);
    } finally { await browser.close(); }
  }
})().catch(error=>{console.error(error);process.exitCode=1;});
