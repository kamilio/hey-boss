// Stream real state revisions through the local browser fixture.
async (page,fixture)=>{
  const chat='10000000-0000-4000-8000-000000000000';
  const prefix='<p>Keep <strong>this</strong> link <a href="/first">open</a>.</p>\n<pre><code>'+('example\n'.repeat(80))+'</code></pre>\n';
  const reply={speaker:'Hey Boss',html:prefix+'<p>A short</p>\n'};
  Object.assign(fixture,{manual:true,busy:true,chat,revision:1,messages:new Map([[chat,[reply]]])});
  await page.reload();
  await page.getByRole('article',{name:'Hey Boss'}).waitFor();
  await page.evaluate(()=>{
    const row=document.querySelector('#messages article');
    window.firstLink=row.querySelector('a');
    window.firstCode=row.querySelector('pre');
    firstCode.scrollTop=30;
    const t=row.querySelector('p:last-child').firstChild;
    getSelection().setBaseAndExtent(t,2,t,7);
  });
  reply.html=prefix+'<p>A short reply with more words. 👩‍💻</p>\n';
  fixture.revision++;
  await page.evaluate(async html=>{
    // Drive only the reveal callback deterministically, even on a throttled test tab.
    const raf=window.requestAnimationFrame;
    let frame, start;
    window.requestAnimationFrame=cb=>{if(cb.name==='reveal'){frame=cb; start ??= performance.now();}else return raf(cb);};
    await refresh();
    const row=document.querySelector('#messages article');
    if(row.innerHTML!==html || row.querySelector('a')!==firstLink || row.querySelector('pre')!==firstCode ||
       firstCode.scrollTop!==30 || getSelection().toString()!=='short')throw Error('Stream update replaced existing content or selection');
    const tail=()=>CSS.highlights.get('reply-tail')?.values().next().value.toString();
    const initial=tail();
    if(initial!=='reply with more words. 👩‍💻')throw Error('Incorrect tail: '+initial);
    frame(start+60);
    if(!tail() || tail().length>=initial.length)throw Error('New words did not progressively appear');
    frame(start+130);
    window.requestAnimationFrame=raf;
    if(tail())throw Error('Highlight did not clear');
  },reply.html);
  await page.emulateMedia({reducedMotion:'reduce'});
  reply.html=prefix+'<p>A short reply with more words. 👩‍💻 And a correction</p>\n';
  fixture.revision++;
  await page.evaluate(async()=>{await refresh();if(CSS.highlights.has('reply-tail'))throw Error('Reduced motion ignored');});
  reply.html=prefix.replace('/first','/final')+'<p>A <em>corrected</em> final reply.</p>\n';
  fixture.revision++;fixture.busy=false;
  await page.evaluate(async html=>{
    await refresh();
    if(document.querySelector('#messages article').innerHTML!==html)throw Error('Final Markdown did not reconcile');
  },reply.html);
  return 'Incremental reply highlight; preserved selection, link, code scroll, reduced motion and final Markdown';
}
