async (page,fixture)=>{
  const chat='10000000-0000-4000-8000-000000000000';
  Object.assign(fixture,{manual:true,chat,revision:1,messages:new Map([[chat,[]]])});
  await page.reload();
  await page.waitForFunction(()=>connected && refreshCount>=2 && !watch.updating);
  const {subscriptions,reads,stream}=fixture;
  stream.write('{}\n');
  await page.waitForTimeout(1800);
  if(subscriptions!==fixture.subscriptions || reads!==fixture.reads)throw Error('Idle subscription issued requests');
  fixture.revision++;
  stream.write('{"sta');
  await page.waitForTimeout(100);
  stream.write('te":true}\n'+'{"state":true}\n'.repeat(100));
  await page.waitForFunction(()=>rendered===2);
  if(fixture.reads>reads+2)throw Error('Burst triggered redundant refreshes');
  fixture.revision++;
  stream.end();
  await page.waitForFunction(()=>connected && rendered===3);
  await page.waitForFunction(()=>refreshCount>=5 && !watch.updating);
  if(fixture.subscriptions!==subscriptions+1)throw Error('Dropped subscription did not recover once');
  fixture.pairing=true;
  fixture.stream.end();
  await page.waitForFunction(()=>document.querySelector('#pair').open);
  return 'Idle stream, fragmented updates, coalesced bursts, EOF recovery and revoked credentials';
}
