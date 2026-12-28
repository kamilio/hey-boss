import assert from 'node:assert/strict';
import {EventEmitter,once} from 'node:events';

// Keep real HTTP responses open through the WireGuard peer's reverse proxy.
export function watchFixture(){
  const streams=new Map(),events=new EventEmitter();
  let requests=0;
  function notify(change){
    for(const res of streams.keys())res.write(JSON.stringify(change)+'\n');
  }
  return {
    handle(action,res,local){
      if(action==='state' || action==='list' || action==='watch')requests++;
      if(action!=='watch')return false;
      streams.set(res,local);
      res.once('close',()=>streams.delete(res));
      res.writeHead(200,{'Content-Type':'application/x-ndjson'});
      res.write('{"status":"ok","ready":true,"state":true,"list":true}\n');
      events.emit(local?'local':'remote');
      return true;
    },
    async ready(local){
      if(![...streams.values()].includes(local))
        await once(events,local?'local':'remote',{signal:AbortSignal.timeout(30000)});
    },
    disconnect(local){
      for(const [res,isLocal] of streams)if(local===isLocal){streams.delete(res);res.destroy();}
    },
    notify,
    async checkPush(page,messages,local){
      await this.ready(local);
      const text=local?'Pushed over LAN':'Pushed through WireGuard';
      messages.push({speaker:'Assistant',text});
      notify({state:true});
      await page.getByText(text,{exact:true}).waitFor();
      const before=requests;
      notify({});
      await page.waitForTimeout(1800); // Longer than the former idle refresh interval.
      assert.equal(requests,before,'Idle watch or heartbeat triggered another request');
    },
  };
}
