"use strict";
const HeyBossJobs = (() => {
  const esc = value => String(value ?? '').replace(/[&<>"']/g,c=>({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
  function summary(cron) {
    const fields=scheduleFields(cron);
    if(fields.frequency==='minutes')return fields.interval===1?'Every minute':`Every ${fields.interval} minutes${60%fields.interval?', restarting each hour':''}`;
    if(fields.frequency==='hourly')return fields.minute===0?'Every hour':`Every hour at :${String(fields.minute).padStart(2,'0')}`;
    if(fields.frequency==='hours')return `Every ${fields.interval} hours at :${String(fields.minute).padStart(2,'0')}${24%fields.interval?', restarting each day':''}`;
    if(fields.frequency==='monthly')return `Day ${fields.day} of each month at ${fields.time}`;
    if(fields.frequency==='weekly')return `${fields.days.join(',')==='1'?'Mondays':fields.days.map(day=>['Sun','Mon','Tue','Wed','Thu','Fri','Sat'][day]).join(', ')} at ${fields.time}`;
    if(fields.frequency==='daily'||fields.frequency==='weekdays')return `${fields.frequency==='daily'?'Every day':'Weekdays'} at ${fields.time}`;
    const [m,h,d,month,w] = cron.trim().split(/\s+/);
    return `Minute ${m} · Hour ${h} · Day ${d} · Month ${month} · Weekday ${w}`;
  }
  function scheduleFields(cron) {
    const [minute,hour,day,month,week]=cron.trim().split(/\s+/);
    const custom={frequency:'custom',time:'09:00'};
    if(cron.trim().split(/\s+/).length!==5)return custom;
    const number=(value,min,max)=>/^\d+$/.test(value)&&Number(value)>=min&&Number(value)<=max;
    if(hour==='*'&&day==='*'&&month==='*'&&week==='*'){
      if(minute==='*'||(/^\*\/\d+$/.test(minute)&&number(minute.slice(2),1,59)))return {frequency:'minutes',time:'09:00',interval:minute==='*'?1:Number(minute.slice(2))};
      if(number(minute,0,59))return {frequency:'hourly',time:'09:00',minute:Number(minute)};
    }
    if(number(minute,0,59)&&/^\*\/\d+$/.test(hour)&&number(hour.slice(2),2,23)&&day==='*'&&month==='*'&&week==='*')return {frequency:'hours',time:'09:00',interval:Number(hour.slice(2)),minute:Number(minute)};
    if(!number(minute,0,59)||!number(hour,0,23)||month!=='*')return custom;
    const time=String(Number(hour)).padStart(2,'0')+':'+String(Number(minute)).padStart(2,'0');
    if(week==='*'&&number(day,1,31))return {frequency:'monthly',time,day:Number(day)};
    if(day!=='*')return custom;
    if(week==='*'||week==='1-5')return {frequency:week==='*'?'daily':'weekdays',time};
    if(/^[0-7](,[0-7])*$/.test(week))return {frequency:'weekly',time,days:[...new Set(week.split(',').map(v=>Number(v)%7))].sort((a,b)=>a-b)};
    return custom;
  }
  function scheduleCron(frequency,time,{interval=15,minute=0,days=[1],day=1}={}) {
    if(frequency==='minutes')return interval===1?'* * * * *':`*/${interval} * * * *`;
    if(frequency==='hours')return Number.isInteger(interval)&&interval>=2&&interval<=23&&Number.isInteger(minute)&&minute>=0&&minute<=59?`${minute} */${interval} * * *`:'';
    if(frequency==='hourly')return `${minute} * * * *`;
    if(!/^\d{2}:\d{2}$/.test(time)||frequency==='weekly'&&!days.length)return '';
    const [hour,atMinute]=time.split(':').map(Number);
    return `${atMinute} ${hour} ${frequency==='monthly'?day:'*'} * ${frequency==='weekly'?[...days].sort((a,b)=>a-b).join(','):frequency==='weekdays'?'1-5':'*'}`;
  }
  function scheduleState(job) {return job.deleted_at?'Deleted':job.enabled?'Enabled':'Disabled';}
  function debounceLabel(d) {const seconds=d.debounce_seconds??300;return seconds%60===0?`${seconds/60} quiet minute${seconds===60?'':'s'}`:`${seconds} quiet second${seconds===1?'':'s'}`;}
  function triggerLabel(d) {return d.on_demand?'On demand · '+debounceLabel(d):d.directory?'File created':summary(d.cron);}
  function watchStatus(job) {return job.observer?.error?'Folder unavailable: '+job.observer.error:job.observer?'Watching on main Mac':'Source: main Mac';}
  function filterJobs(jobs,filter,query) {
    const search=query.trim().toLowerCase();
    return jobs.filter(job=>(filter==='all'||scheduleState(job).toLowerCase()===filter)&&[job.snapshot.definition.name,job.snapshot.definition.executable||job.snapshot.definition.model||'',job.snapshot.definition.cron,triggerLabel(job.snapshot.definition),job.snapshot.definition.directory?.path||'',...(job.snapshot.definition.directory?.patterns||[])].some(value=>value.toLowerCase().includes(search)));
  }
  function modelChoices(catalog, saved) {
    const choices=(catalog?.models||[]).map(m=>({value:[m.selection.route,m.selection.id].filter(Boolean).join('/'),label:m.label+(m.advertised?'':' · Not advertised'),advertised:m.advertised}));
    if(saved&&!choices.some(m=>m.value===saved))choices.unshift({value:saved,label:saved+' · Not advertised',advertised:false});
    return choices;
  }
  function availability(machines, project, harness, now=Date.now()) {
    return machines.some(m=>m.state==='connected'&&now/1000-(m.heartbeat||0)<15&&m.jobs?.available&&m.jobs.workers?.some(w=>w.projects?.includes(project)&&(harness!=='hey-boss'||w.readiness?.hey_boss_job))&&(!harness||m.jobs.runtimes?.[harness]?.available));
  }
  class Mutation {
    constructor(post, persist) {this.post=post;this.persist=persist;this.pending=null;}
    async send(operation, project, host) {
      if(this.pending)throw Error('Retry the unconfirmed request before making another change.');
      this.pending={project,operation:{action:'job',operation},request_id:HeyBossUI.requestId(),...(host?{host}:{})};this.persist(this.pending);
      return this.retry();
    }
    async retry() {
      const body=this.pending;
      if(!body)throw Error('No request to retry.');
      try {const result=await this.post(body);this.pending=null;this.persist(null);return result;}
      catch(e){if(['conflict','invalid_input','not_found','forbidden'].includes(e.code)){this.pending=null;this.persist(null);}throw e;}
    }
  }
  async function start() {
    const $=s=>document.querySelector(s), mobile=document.documentElement.dataset.issueMobile==='true';
    let boot,context,rows=[],next=null,selected=null,editor=null,generation=0,detailGeneration=0,modelGeneration=0,previewGeneration=0,previewTimer,refreshTimer,history=[],historyNext=null,busy=false,dirty=false,machines=[],catalogResult=null,filter='all';
    const runsPage=location.pathname==='/runs';
    let selectedRun=null;
    const source=run=>run.watch?'Watch · '+(run.watch.scope||'.'):run.arrival?'File created · '+run.arrival.name:run.snapshot.definition.execution?'One-off command':run.trigger==='manual'?'Run now':'Scheduled';
    const runName=run=>{const d=run.snapshot.definition;return d.execution?[d.execution.program,...d.execution.args].map(s=>/^[\w./-]+$/.test(s)?s:JSON.stringify(s)).join(' '):d.name;};
    const runUrl=run=>{const params=hash(run.snapshot.job_id);params.set('run',run.id);return '/runs#'+params;};
    const date=(ms,zone,short=false)=>ms==null?'—':new Date(ms).toLocaleString(undefined,{timeZone:zone,month:'short',day:'numeric',...(short?{}:{year:'numeric'}),hour:'numeric',minute:'2-digit',timeZoneName:'short'});
    const message=text=>{$('#jobs-error').textContent=text||'';$('#jobs-error').hidden=!text;};
    const persist=value=>{try{value?sessionStorage.setItem('jobs-pending',JSON.stringify(value)):sessionStorage.removeItem('jobs-pending');}catch{}};
    async function post(body,path='/api/action',reconnect=true) {
      const response=await fetch(path,{method:'POST',headers:{'Content-Type':'application/json',...(!mobile?{'X-Hey-Boss-CSRF':boot.csrf}:{})},body:JSON.stringify(body),signal:AbortSignal.timeout(60000)});
      const value=await response.json();
      if(response.status===403&&!mobile&&reconnect){const fresh=await(await fetch('/api/bootstrap')).json();if(fresh.ok&&fresh.actor?.id===boot.actor?.id){boot.csrf=fresh.csrf;return post(body,path,false);}}
      if(!response.ok||value.ok===false){const e=Error(value.error?.message||value.error||'Could not complete the request');e.code=value.error?.code;throw e;}
      return value;
    }
    const mutation=new Mutation(post,persist);
    try{mutation.pending=JSON.parse(sessionStorage.getItem('jobs-pending')||'null');}catch{}
    const read=(operation,ctx=context)=>post({project:ctx.project,operation:{action:'job',operation},...(ctx.host?{host:ctx.host}:{})});
    const hash=id=>new URLSearchParams({project:context.project,...(context.host?{host:context.host}:{}),...(id?{job:id}:{})});
    let calendarProject=null;
    const calendar=HeyBossCalendar.mount({root:$('#jobs-calendar'),read,edit:id=>{if(leave())location.hash=hash(id);},links:run=>`${run.task_number?`<a href="/${mobile?'issues':''}#${esc(new URLSearchParams({project:run.snapshot.project_id,issue:run.task_number,...(context.host?{host:context.host}:{})}))}">Task #${run.task_number} ↗</a>`:''}${run.session_id&&run.snapshot.definition.harness!=='hey-boss'?`<a href="/agents/session#${esc(new URLSearchParams({project:run.snapshot.project_id,host:machines.find(m=>m.node===run.machine)?.host||run.machine||'local',run:'job:'+run.id}))}">Session ↗</a>`:''}`});
    const picker=new HeyBossUI.ProjectPicker({onSelect:project=>{if(leave())location.hash=new URLSearchParams({project,...(context.host?{host:context.host}:{}),...(!$('#jobs-calendar').hidden?{view:'calendar'}:{})});}});
    function leave(){return !dirty||confirm('Discard your unsaved job changes?');}
    function pendingUI(){
      $('#jobs-retry').hidden=!mutation.pending;
      for(const el of document.querySelectorAll('[data-mutation],#job-new,#job-empty-new'))el.disabled=busy||!!mutation.pending||!context?.project;
      $('#job-retry').disabled=busy;
    }
    function renderList(){
      if(runsPage){
        $('#jobs-count').textContent=rows.length?String(rows.length)+(next?' +':''):'';
        $('#runs-status').textContent=rows.length?'':'No runs yet for this project.';
        $('#runs-list').innerHTML=rows.map(run=>`<li><a class="runs-row" href="${esc(runUrl(run))}"><span><strong>${esc(runName(run))}</strong><small>${esc(source(run))}${run.target_machine?' · '+esc(run.target_machine):''}</small></span><time>${esc(date(run.scheduled_at,run.snapshot.definition.timezone,true))}</time><span class="job-outcome ${esc(run.state)}">${esc(run.state)}</span></a></li>`).join('');
        $('#runs-more').hidden=!next;return;
      }
      const focus=document.activeElement?.closest('[data-job-toggle]'),focusedId=focus?.dataset.jobToggle;
      $('#jobs-count').textContent=rows.length?String(rows.length)+(next?' +':''):'';
      for(const button of document.querySelectorAll('[data-filter]')){
        button.setAttribute('aria-pressed',String(button.dataset.filter===filter));
        button.querySelector('span').textContent=filterJobs(rows,button.dataset.filter,'').length+(next?' +':'');
      }
      const visible=filterJobs(rows,filter,$('#jobs-search').value);
      $('#jobs-status').textContent=visible.length?'':rows.length?(next?'No matches in loaded jobs. Show more jobs to keep searching.':'No jobs match this view.'):$('#jobs-deleted').checked?'No jobs in this project.':'No jobs yet. Create one to schedule recurring work.';
      $('#jobs-list').innerHTML=visible.map(job=>{
        const d=job.snapshot.definition,state=scheduleState(job),run=job.status||job.active_run||job.last_run,warning=HeyBossUI.jobWarning(job);
        const outcome=warning||(run?({succeeded:'Succeeded',failed:'Failed',pending:'Waiting',running:'Running',cancelled:'Stopped',skipped:'Skipped'}[run.state]||run.state):'Not run yet');
        return '<article class="job-row '+state.toLowerCase()+'"><a class="job-card" href="#'+esc(hash(job.id))+'" aria-current="'+(selected?.id===job.id)+'"><div class="job-identity"><span class="job-icon" data-icon="'+(d.directory?'folder':'clock')+'"></span><div><h2>'+esc(d.name)+'</h2><p>'+esc(d.executable?'Script · '+d.executable:d.harness+' · '+(d.model||(d.harness==='hey-boss'?'GPT-6.1 Sol':'Project model')))+'</p>'+(!d.executable?'<p>'+esc(d.thread_mode==='resume'?'Resume previous thread':'New thread every run')+'</p>':'')+'</div></div><div class="job-schedule">'+(d.on_demand?'<strong>On demand</strong><span>'+esc(debounceLabel(d))+'</span><code class="job-cron-caption">hey-boss job watch '+esc(job.id)+'</code>':d.directory?'<strong>File created</strong><span>'+esc(d.directory.path)+'</span><code class="job-cron-caption">'+esc(d.directory.patterns.join(' · ')||'All filenames')+'</code><small>'+esc(job.enabled?watchStatus(job):'Not watching')+'</small>':'<strong>'+esc(summary(d.cron))+'</strong><span>'+esc(d.timezone)+'</span><code class="job-cron-caption">'+esc(d.cron)+'</code><small>'+(job.enabled&&job.next_at?'Next '+esc(date(job.next_at,d.timezone,true)):job.deleted_at?'History retained':'No upcoming runs')+'</small>')+'</div><div class="job-last-run"><span class="job-outcome '+esc(warning==='Stalled'?'stalled':run?.state||'none')+'">'+esc(outcome)+'</span>'+(warning&&run?.reason?'<small>'+esc(run.reason)+'</small>':'')+'<small>'+(run?esc(date(run.at||run.started_at||run.scheduled_at,d.timezone,true)):'—')+'</small></div></a><div class="job-row-status">'+(job.deleted_at?'<span class="job-state deleted">Deleted</span>':'<button class="job-switch" type="button" role="switch" aria-checked="'+job.enabled+'" aria-label="'+esc((job.enabled?'Disable ':'Enable ')+d.name)+'" data-job-toggle="'+esc(job.id)+'" data-mutation><span class="job-switch-track" aria-hidden="true"></span><span>'+state+'</span></button>')+'</div></article>';
      }).join('');
      $('#jobs-more').hidden=!next;HeyBossUI.icons($('#jobs-list'));pendingUI();
      if(focusedId){const control=[...document.querySelectorAll('[data-job-toggle]')].find(el=>el.dataset.jobToggle===focusedId);control?.focus({preventScroll:true});}
    }
    async function load(reset=true){
      const seq=++generation,ctx={...context};
      try{const value=await read(runsPage?{command:'runs',before:reset?null:next,limit:50}:{command:'list',after:reset?null:next,limit:50,include_deleted:$('#jobs-deleted').checked},ctx);if(seq!==generation)return;
        const page=runsPage?value.runs:value.jobs;rows=reset?page:[...rows,...page];next=value.next_cursor;renderList();
      }catch(e){if(seq===generation)message(e.message);}
    }
    async function service(){
      try{const value=await post({},'/api/jobs/runtime');machines=value.machines||[];const available=availability(machines,context.project), scripts=machines.some(m=>m.state==='connected'&&Date.now()/1000-(m.heartbeat||0)<15&&m.jobs?.script_projects?.includes(context.project));
        $('#jobs-service').textContent=available?'Ready to run · Uses no task slots':scripts?'Scripts ready · No task worker needed':value.service_error||'No project checkout or running worker is available. Runs will wait.';$('#jobs-service').dataset.available=String(available||scripts);
      }catch(e){$('#jobs-service').textContent='Job service status unavailable · '+e.message;}
    }
    function field(id,label,value,extra=''){return `<label class="job-field ${extra.includes('wide')?'wide':''}" for="${id}">${label}<input id="${id}" value="${esc(value)}" ${extra.replace('wide','')}></label>`;}
    async function open(id){
      const seq=++detailGeneration;modelGeneration++;previewGeneration++;editor=null;dirty=false;message('');$('#job-dialog-actions').hidden=true;
      selected=null;selectedRun=null;
      if(runsPage){
        const runId=new URLSearchParams(location.hash.slice(1)).get('run');
        if(runId){await openRun(id,runId,seq);}
        return;
      }
      if(id==='new'){selected=null;renderEditor(null,'');renderList();return;}
      if(!id){selected=null;$('#job-panel').innerHTML='';renderList();return;}
      $('#job-panel').innerHTML='<p class="job-help" role="status">Loading job…</p>';
      try{const {job}=await read({command:'view',id});if(seq!==detailGeneration)return;
        if(job.snapshot.definition.execution){location.replace(job.last_run?runUrl(job.last_run):'/runs#'+hash());return;}
        const revision=await read({command:'revision',id,revision:job.snapshot.revision});if(seq!==detailGeneration)return;
        selected=job;renderEditor(job,revision.instructions?.markdown||'');renderList();await loadHistory();
      }catch(e){if(seq===detailGeneration){message(e.message);$('#job-panel').innerHTML='<p class="job-help">Could not load this job. Refresh to retry.</p>';}}
    }
    async function openRun(id,runId,seq){
      try{
        const {run}=await read({command:'run',id,run_id:runId});if(seq!==detailGeneration)return;
        if(run.session_id&&!machines.length){await service();if(seq!==detailGeneration)return;}
        const fresh=selectedRun?.id!==run.id;
        selectedRun=run;
        if(fresh){
          $('#job-dialog-actions').replaceChildren();
          $('#job-dialog-label').textContent='Run details';
          $('#job-panel').innerHTML=`<div class="job-panel-heading"><div><h2 id="job-panel-title">${esc(runName(run))}</h2><p class="job-panel-subtitle">${esc(source(run))}${run.snapshot.definition.execution?' · hey-boss exec':` · <a href="/jobs#${esc(hash(run.snapshot.job_id))}">View scheduled job</a>`}</p></div></div>${run.request_key&&run.snapshot.definition.execution?`<p class="job-help">Request: <code>${esc(run.request_key)}</code></p>`:''}<section class="job-section" id="job-history" aria-label="Execution"></section><button class="button danger" id="job-stop" type="button" data-mutation hidden>Stop current run</button>`;
        }
        $('#job-stop').hidden=!['pending','running'].includes(run.state);
        $('#job-stop').onclick=()=>act({command:'stop',id,run_id:runId});
        renderHistory([run],id);pendingUI();
      }catch(e){if(seq===detailGeneration){message(e.message);if(!selectedRun)$('#job-panel').innerHTML='<h2 id="job-panel-title">Run unavailable</h2>';}}
    }
    const historySection='<section class="job-section" aria-label="Run history"><div class="job-history-heading"><h3>Run history</h3><button class="icon-button" id="job-history-refresh" type="button" aria-label="Refresh run history"><span data-icon="refresh"></span></button></div><div id="job-history" aria-live="polite"></div><button class="button" id="job-history-more" type="button" hidden>Older runs</button></section>';
    function renderEditor(job,markdown){
      const deleted=!!job?.deleted_at,d=job?.snapshot.definition||{name:'',cron:'0 9 * * *',timezone:Intl.DateTimeFormat().resolvedOptions().timeZone||'UTC',harness:'codex',model:''};
      const debounce=d.debounce_seconds??300,debounceUnit=debounce%3600===0?3600:debounce%60===0?60:1;
      editor={job,markdown,targets:[...(d.machines||[])]};
      $('#job-panel').innerHTML=`<div class="job-panel-heading ${job?'':'sr-only'}"><div><h2 id="job-panel-title">${job?esc(d.name):'New job'}</h2><p class="job-panel-subtitle">${deleted?'Deleted · Instructions and history are preserved':job?'Revision '+job.revision+' · '+(job.enabled?(d.on_demand?'Start from the CLI':d.directory?esc(watchStatus(job)):'Runs '+esc(summary(d.cron).toLowerCase())):'No upcoming runs'):''}</p></div>${job?`<span class="job-badge ${deleted?'deleted':job.enabled?'enabled':'disabled'}">${deleted?'Deleted':job.enabled?'Enabled':'Disabled'}</span>`:''}</div>
       ${job?`<div class="job-section job-controls"><h3 class="job-section-title">RUN CONTROLS</h3><div class="job-actions">${!deleted?'<button class="job-switch" id="job-enabled-toggle" type="button" role="switch" aria-checked="'+job.enabled+'" aria-label="'+(job.enabled?'Disable job':'Enable job')+'" data-mutation><span class="job-switch-track" aria-hidden="true"></span>'+(job.enabled?'Enabled':'Disabled')+'</button><button class="button" id="job-run" type="button" data-mutation>Run now</button>':''}<button class="button danger" id="job-stop" type="button" data-mutation hidden>Stop current run</button></div><p class="job-help" id="job-run-status">Run now also works while the schedule is disabled.</p></div>`:''}
       <form id="job-form"><fieldset ${deleted?'disabled':''} style="border:0;padding:0;margin:0;min-width:0"><div class="job-fields">${field('job-name','Name',d.name,'required maxlength="256"')}<label class="job-field" for="job-project" ${job?'hidden':''}>Project<select id="job-project" ${job?'disabled':''}>${boot.projects.map(p=>`<option value="${esc(p.id)}" ${p.id===context.project?'selected':''}>${esc(p.name)}</option>`).join('')}</select>${job?'<small>A job stays with the project where it was created.</small>':''}</label></div>
       <section class="job-section"><div class="job-stage"><h3 id="job-trigger-title"><span>01</span> When</h3><div class="job-choices" id="job-trigger" role="radiogroup" aria-labelledby="job-trigger-title"><label><input type="radio" name="job-trigger" value="file" ${d.directory?'checked':''}><span>File created</span></label><label><input type="radio" name="job-trigger" value="schedule" ${!d.directory&&!d.on_demand?'checked':''}><span>Schedule</span></label>${d.on_demand?'<label><input type="radio" name="job-trigger" value="watch" checked><span>On demand</span></label>':''}</div></div>
       <fieldset id="job-watch-fields" class="job-fields job-trigger-fields" hidden disabled><legend class="sr-only">Watch settings</legend>${field('job-branch','Branch',d.branch??'main','wide required spellcheck="false"')}<label class="job-field" for="job-debounce">Debounce<input id="job-debounce" type="number" min="1" step="1" required value="${debounce/debounceUnit}"><small>Wait this long after the last edit before starting the next batch.</small></label><label class="job-field" for="job-debounce-unit">Unit<select id="job-debounce-unit">${[[1,'Seconds'],[60,'Minutes'],[3600,'Hours']].map(([value,label])=>`<option value="${value}" ${value===debounceUnit?'selected':''}>${label}</option>`).join('')}</select></label></fieldset>${d.on_demand?`<label class="job-toggle"><input id="job-auto-pull" type="checkbox" ${d.auto_pull?'checked':''}>Auto-pull while idle</label><p class="job-help">Switch to this branch automatically. Pull with rebase every minute between publishing batches, preserving local edits.</p>`:''}
       <fieldset id="job-folder-fields" class="job-fields job-trigger-fields" hidden disabled><legend class="sr-only">File arrival</legend><label class="job-field">Directory on the main Mac<input id="job-directory" required placeholder="/Users/me/Inbox" spellcheck="false" value="${esc(d.directory?.path)}"><small>Watches files directly inside this folder. Existing files and subfolders are skipped.</small></label><label class="job-field">Match filenames<textarea id="job-patterns" rows="2" placeholder="*.pdf&#10;invoice-*.csv" spellcheck="false">${esc((d.directory?.patterns||[]).join('\n'))}</textarea><small>One glob per line. Leave blank for all filenames.</small></label><p class="job-help wide">Each file queues one run. Scripts and agents receive the local file path in <code>HEY_BOSS_JOB_FILE</code>.</p></fieldset></section>
       <fieldset id="job-clock-fields" class="job-trigger-fields"><section class="job-section job-schedule-editor" aria-label="Schedule"><div class="job-schedule-heading"><h3 class="job-section-title">Schedule</h3><span class="job-schedule-label">5-field cron</span></div><div class="job-fields"><label class="job-field" for="job-frequency">Repeat<select id="job-frequency"><option value="minutes">Every few minutes</option><option value="hourly">Every hour</option><option value="hours">Every few hours</option><option value="daily">Every day</option><option value="weekdays">Weekdays</option><option value="weekly">Weekly</option><option value="monthly">Monthly</option><option value="custom">Custom cron</option></select></label>${field('job-timezone','Timezone',d.timezone,'required list="job-timezones"')}
        <label class="job-field" for="job-interval" id="job-interval-field">Every <span class="job-input-unit"><input id="job-interval" type="number" min="1" max="59" value="15" aria-describedby="job-interval-help"><span id="job-interval-unit">minutes</span></span></label>
        <label class="job-field" for="job-minute" id="job-minute-field">Minute past the hour<input id="job-minute" type="number" min="0" max="59" value="0"></label>
        <label class="job-field" for="job-time" id="job-time-field">At time<input id="job-time" type="time"></label>
        <label class="job-field" for="job-monthday" id="job-monthday-field">Day of the month<input id="job-monthday" type="number" min="1" max="31" value="1"><small id="job-monthday-help">Months without this date are skipped.</small></label>
        <fieldset class="job-weekdays wide" id="job-days-field"><legend>On these days</legend><div>${['Sunday','Monday','Tuesday','Wednesday','Thursday','Friday','Saturday'].map((day,i)=>`<button type="button" class="job-day" data-weekday="${i}" aria-label="${day}" aria-pressed="${i===1}">${day.slice(0,3)}</button>`).join('')}</div></fieldset>
        <p class="job-help wide" id="job-interval-help" hidden>Steps restart each hour. Use a divisor of 60 for evenly spaced runs.</p>
       </div><datalist id="job-timezones">${[...new Set(['UTC',...(Intl.supportedValuesOf?.('timeZone')||[])])].map(z=>`<option value="${esc(z)}"></option>`).join('')}</datalist>
       <div class="job-cron-box"><label class="job-field" for="job-cron" id="job-cron-field">Cron expression<input id="job-cron" value="${esc(d.cron)}" required maxlength="256" spellcheck="false" autocomplete="off" autocapitalize="off" aria-describedby="job-cron-help job-preview"></label><div class="job-cron-legend" id="job-cron-help">${['Minute','Hour','Day','Month','Weekday'].map((name,i)=>`<span><code data-cron-part="${i}"></code>${name}</span>`).join('')}</div>
        <details class="job-cron-reference"><summary>Syntax & examples</summary><p>Use <code>*</code> for any value, <code>,</code> for lists, <code>-</code> for ranges, and <code>/</code> for steps.</p><dl><dt>Minutes / hours</dt><dd>0–59 / 0–23</dd><dt>Days / months</dt><dd>1–31 / 1–12 or JAN–DEC</dd><dt>Weekdays</dt><dd>0–7 or SUN–SAT · Sunday is 0 or 7</dd></dl><div class="job-cron-examples"><button type="button" data-cron-example="*/15 * * * *"><code>*/15 * * * *</code>Every 15 minutes</button><button type="button" data-cron-example="0 9,17 * * MON-FRI"><code>0 9,17 * * MON-FRI</code>Weekdays at 09:00 & 17:00</button><button type="button" data-cron-example="0 9 1 JAN,APR,JUL,OCT *"><code>0 9 1 JAN,APR,JUL,OCT *</code>First day of each quarter</button></div><p>When both day fields are restricted, either may match. Missing daylight-saving times are skipped; repeated times run once.</p></details>
       </div><div id="job-preview" class="job-preview" aria-live="polite">Checking schedule…</div></section></fieldset>
       <section class="job-section"><div class="job-stage"><h3 id="job-kind-title"><span>02</span> Do</h3><div class="job-choices" id="job-kind" role="radiogroup" aria-labelledby="job-kind-title"><label><input type="radio" name="job-kind" value="script" ${d.executable?'checked':''}><span>Script</span></label><label><input type="radio" name="job-kind" value="agent" ${!d.executable?'checked':''}><span>Agent</span></label></div></div><div class="job-fields"><label class="job-field" for="job-executable">Executable<input id="job-executable" value="${esc(d.executable||'')}" placeholder="refresh-index" spellcheck="false" maxlength="4096"><small>Runs in the project checkout. Use a name on PATH, an absolute path, or ./script.</small></label><label class="job-field wide" for="job-markdown">Instructions <small>Used exactly as written</small><textarea id="job-markdown" required spellcheck="false" aria-label="Task instructions">${esc(markdown)}</textarea></label><label class="job-field wide" for="job-thread-mode">Conversation<select id="job-thread-mode" aria-describedby="job-thread-help"><option value="new" ${d.thread_mode!=='resume'?'selected':''}>New thread every run</option><option value="resume" ${d.thread_mode==='resume'?'selected':''}>Resume previous thread</option></select><small id="job-thread-help">New threads start with just these instructions. Resume continues this job’s previous thread on the same machine; the first run and model changes start fresh.</small></label><div class="job-placement-fields"><label class="job-field" for="job-placement">Run on<select id="job-placement"><option value="auto" ${!d.all_machines&&!d.each_machine&&!d.machines?.length?'selected':''}>Automatic · Any eligible machine</option><option value="specific" ${!d.each_machine&&d.machines?.length?'selected':''}>Fallback machines · In priority order</option><option value="selected" ${d.each_machine?'selected':''}>Selected machines · One execution each</option><option value="all" ${d.all_machines?'selected':''}>All machines · One execution each</option></select></label><p id="job-all-help" class="job-help" ${d.all_machines?'':'hidden'}>Run once on every known fleet machine. Each machine has its own run history. Unavailable machines wait until they can run the job; Stop cancels the whole occurrence.</p><div id="job-selected" ${d.each_machine?'':'hidden'}><p class="job-help">Run once on each selected machine. Each has its own run history. Unavailable machines wait; Stop cancels the whole occurrence.</p><div id="job-machine-choices" class="job-machine-choices" role="group" aria-label="Select machines"></div><p id="job-selected-count" class="job-help" role="status"></p></div><div id="job-targets" ${!d.each_machine&&d.machines?.length?'':'hidden'}><p class="job-help">Use the first machine ready to run this job. If none are ready, the run waits.</p><ol id="job-machine-list" class="job-machine-list"></ol><button class="button" id="job-machine-add" type="button">Add fallback machine</button><p class="job-help" id="job-machine-help" role="status"></p></div></div></div></section>
       <div class="job-section" id="job-agent"><h3 class="job-section-title">Agent</h3><div class="job-fields"><label class="job-field" for="job-harness">Harness<select id="job-harness">${['codex','claude','pi','hey-boss'].map(h=>`<option value="${h}" ${h===d.harness?'selected':''}>${h==='hey-boss'?'Hey Boss':h}</option>`).join('')}</select></label><div class="job-field"><div class="job-field-heading"><label for="job-model">Model</label><button id="job-model-inherit" class="job-inherit-model" type="button">Use project setting</button></div><input id="job-model" list="job-models" value="${esc(d.model)}" maxlength="256" autocomplete="off" aria-describedby="job-model-status"><datalist id="job-models"></datalist></div></div><div id="job-execution-settings" class="job-execution-settings" role="status"></div><p id="job-model-status" class="job-model-status" role="status">Discovering models…</p><button class="button" id="job-model-refresh" type="button">Refresh models</button></div><div class="job-section">${!job?'<label class="job-toggle"><input id="job-enabled" type="checkbox" checked> Enable this job</label>':''}<p id="job-overlap-help" class="job-help">Overlapping occurrences are skipped. Disabling a job leaves its current run alone.</p></div>
       <details class="job-condition" ${d.condition?'open':''}><summary>Condition script · optional</summary><label class="job-field" for="job-condition">Condition script <small>Optional</small><input id="job-condition" value="${esc(d.condition||'')}" placeholder="./scripts/build-is-broken" maxlength="4096" spellcheck="false" aria-describedby="job-condition-help"></label><p class="job-help" id="job-condition-help">Runs in the project checkout before the job. Print JSON <code>true</code> to continue or <code>false</code> to skip. A script error fails the check.</p></details>
       </fieldset></form>

       ${job?historySection:''}`;
      $('#job-dialog-actions').innerHTML=`${deleted?'':`<button class="button primary" id="job-save" type="submit" form="job-form" data-mutation>${job?'Save changes':'Create job'}</button>${job?'<button class="button" id="job-reload" type="button">Reload saved</button>':''}<span class="job-spacer"></span>${job?'<button class="button danger" id="job-delete" type="button" data-mutation>Delete job</button>':''}`}`;
      $('#job-dialog-actions').hidden=deleted;
      $('#job-dialog-label').textContent=job?'Job details':'New job';
      HeyBossUI.icons($('#job-panel'));pendingUI();
      $('#job-form').oninput=()=>{dirty=true;};
      $('#job-form').onsubmit=save;
      $('#job-placement').onchange=()=>{dirty=true;if($('#job-placement').value==='selected')editor.targets=editor.targets.filter(Boolean);$('#job-targets').hidden=$('#job-placement').value!=='specific';$('#job-all-help').hidden=$('#job-placement').value!=='all';$('#job-selected').hidden=$('#job-placement').value!=='selected';renderTargets();};
      $('#job-machine-add').onclick=()=>{dirty=true;editor.targets.push(machines.find(m=>!editor.targets.includes(m.node))?.node||'');renderTargets();};
      renderTargets();
      const frequency=$('#job-frequency'),time=$('#job-time'),cron=$('#job-cron');if(d.directory||d.on_demand)cron.value='0 9 * * *';
      const cronLegend=()=>{const parts=cron.value.trim().split(/\s+/);document.querySelectorAll('[data-cron-part]').forEach((el,i)=>{el.textContent=parts[i]||'—';});};
      const scheduleVisibility=()=>{
        for(const [id,modes] of Object.entries({'time':['daily','weekdays','weekly','monthly'],'interval':['minutes','hours'],'minute':['hourly','hours'],'monthday':['monthly'],'days':['weekly']})){
          const field=$('#job-'+id+'-field');field.hidden=!modes.includes(frequency.value);
          for(const input of field.querySelectorAll('input')){input.required=!field.hidden;input.disabled=field.hidden||deleted;}
        }
        const hours=frequency.value==='hours';
        $('#job-interval').min=hours?'2':'1';$('#job-interval').max=hours?'23':'59';
        $('#job-interval-unit').textContent=hours?'hours':'minutes';
        $('#job-interval-help').hidden=!['minutes','hours'].includes(frequency.value);
        $('#job-interval-help').textContent=hours?'Starts at 00:'+String($('#job-minute').value||0).padStart(2,'0')+' in this timezone, restarting each day. Use a divisor of 24 for evenly spaced runs.':'Steps restart each hour. Use a divisor of 60 for evenly spaced runs.';
      };
      const loadSchedule=()=>{const fields=scheduleFields(cron.value);frequency.value=fields.frequency;time.value=fields.time;$('#job-interval').value=fields.interval||15;$('#job-minute').value=fields.minute??0;$('#job-monthday').value=fields.day||1;
        document.querySelectorAll('[data-weekday]').forEach(button=>button.setAttribute('aria-pressed',String((fields.days||[1]).includes(Number(button.dataset.weekday)))));scheduleVisibility();cronLegend();};
      const queuePreview=()=>{dirty=true;previewGeneration++;clearTimeout(previewTimer);cron.removeAttribute('aria-invalid');$('#job-timezone').removeAttribute('aria-invalid');$('#job-preview').classList.remove('error');$('#job-preview').textContent='Checking schedule…';cronLegend();previewTimer=setTimeout(preview,300);};
      const updateSchedule=()=>{scheduleVisibility();if(frequency.value!=='custom')cron.value=[...document.querySelectorAll('.job-schedule-editor input:required:not(#job-cron):not(#job-timezone)')].some(input=>!input.validity.valid)?'':scheduleCron(frequency.value,time.value,{interval:Number($('#job-interval').value),minute:Number($('#job-minute').value),day:Number($('#job-monthday').value),days:[...document.querySelectorAll('[data-weekday][aria-pressed="true"]')].map(el=>Number(el.dataset.weekday))});queuePreview();};
      frequency.onchange=()=>{if(frequency.value==='hours')$('#job-interval').value=3;else if(frequency.value==='minutes')$('#job-interval').value=15;updateSchedule();};
      for(const id of ['job-time','job-interval','job-minute','job-monthday'])$('#'+id).oninput=updateSchedule;
      document.querySelectorAll('[data-weekday]').forEach(button=>button.onclick=()=>{button.setAttribute('aria-pressed',String(button.getAttribute('aria-pressed')!=='true'));updateSchedule();});
      cron.oninput=()=>{frequency.value='custom';scheduleVisibility();queuePreview();};
      cron.onchange=loadSchedule;
      $('#job-timezone').oninput=queuePreview;
      document.querySelectorAll('[data-cron-example]').forEach(button=>button.onclick=()=>{cron.value=button.dataset.cronExample;loadSchedule();queuePreview();});
      loadSchedule();
      $('#job-harness').onchange=()=>{dirty=true;renderExecution();discover();};
      $('#job-project').onchange=()=>{dirty=true;loadExecution();};
      $('#job-model-inherit').onclick=()=>{$('#job-model').value='';dirty=true;renderExecution();if(catalogResult)renderModels(catalogResult);$('#job-model').focus();};
      $('#job-model-refresh').onclick=discover;
      $('#job-model').oninput=()=>{dirty=true;renderExecution();if(catalogResult)renderModels(catalogResult);};
      if(job){$('#job-reload')?.addEventListener('click',()=>{if(leave())open(job.id);});$('#job-delete')?.addEventListener('click',()=>{if(confirm('Delete this job? Its schedule will be disabled and run history retained. An active run must be stopped separately.'))act({command:'delete',id:job.id,if_revision:job.revision});});
        $('#job-enabled-toggle')?.addEventListener('click',()=>act({command:'set_enabled',id:job.id,if_revision:job.revision,enabled:!job.enabled}));
        $('#job-run')?.addEventListener('click',()=>act({command:'run_now',id:job.id}));
        $('#job-history-refresh').onclick=()=>loadHistory();$('#job-history-more').onclick=()=>loadHistory(false);
      }
      if(job?.active_run&&$('#job-stop')){$('#job-stop').hidden=false;$('#job-stop').onclick=()=>act({command:'stop',id:job.id,run_id:job.active_run.id});}
      if($('#job-history'))$('#job-history').textContent='Loading run history…';
      const setKind=()=>{
        const script=$('#job-kind input:checked').value==='script';
        $('#job-agent').hidden=script;
        for(const [id,visible] of [['job-executable',script],['job-markdown',!script],['job-thread-mode',!script]]){
          const input=$('#'+id);input.closest('label').hidden=!visible;input.disabled=!visible;input.required=visible;
        }
        $('#job-model').disabled=script;
        if(!script){renderExecution();loadExecution();}
        if(!deleted)discover();
      };
      const setTrigger=()=>{
        const files=$('#job-trigger input:checked').value==='file',demand=$('#job-trigger input:checked').value==='watch';
        for(const [id,hide] of [['job-folder-fields',!files],['job-clock-fields',files||demand],['job-watch-fields',!demand]]){const el=$('#'+id);el.hidden=hide;el.disabled=hide;}
        const placement=$('#job-placement');for(const opt of placement.options){if(['all','selected'].includes(opt.value))opt.disabled=files;}
        if(placement.selectedOptions[0]?.disabled){placement.value='auto';placement.onchange();}
        $('#job-overlap-help').textContent=files?'Matching files queue separately. Disabling the job stops new arrivals.':'Overlapping occurrences are skipped. Disabling a job leaves its current run alone.';
        if(files||demand){previewGeneration++;clearTimeout(previewTimer);}else preview();
      };
      $('#job-trigger').onchange=()=>{dirty=true;setTrigger();};
      if((job?.snapshot.definition.directory||d.on_demand) && $('#job-run'))$('#job-run').hidden=true;
      $('#job-kind').onchange=()=>{dirty=true;setKind();};setKind();setTrigger();
      if(d.on_demand){
        $('#job-trigger').querySelectorAll('input').forEach(input=>input.disabled=true);
        $('#job-kind').hidden=true;$('.job-placement-fields').hidden=true;
        $('#job-condition').closest('details').hidden=true;
        $('#job-thread-mode').closest('label').hidden=true;
        $('#job-overlap-help').textContent='Start this job in a directory with hey-boss job watch '+job.id+'. Watching ends when you stop the command.';
      }
    }
    function renderExecution(){
      if(!editor||!$('#job-model'))return;
      const codex=$('#job-harness').value==='codex',settings=editor.execution,input=$('#job-model');
      const native=$('#job-harness').value==='hey-boss';
      input.required=!codex&&!native;
      input.closest('.job-field').hidden=native;
      $('#job-model-refresh').hidden=native;
      input.placeholder=codex?(settings?.worker_model?'Project · '+settings.worker_model:'Use project setting'):'Exact model ID';
      $('#job-model-inherit').hidden=!codex||!input.value;
      const summary=$('#job-execution-settings');summary.hidden=!codex;
      if(!codex)return;
      if(!settings){summary.textContent=editor.executionError||'Loading project execution settings…';return;}
      const mode=settings.worker_permissions??'auto',permissions=mode==='yolo'?'YOLO':mode==='auto'?'Auto':'Machine default',reasoning=settings.worker_reasoning||'Machine default';
      summary.innerHTML='<div class="job-execution-heading">From project settings</div><div class="job-execution-values"><span>Permissions <strong>'+esc(permissions)+'</strong></span><span>Reasoning <strong>'+esc(reasoning)+'</strong></span></div><p>Applied when each run starts, including resumed threads. Leave Model empty to follow the project.</p>';
    }
    async function loadExecution(){
      const current=editor,project=$('#job-project').value;
      current.execution=null;current.executionError=null;renderExecution();
      try{const value=await post({project,operation:{action:'project_settings'},...(context.host?{host:context.host}:{})});if(editor!==current||$('#job-project')?.value!==project)return;current.execution=value;renderExecution();}
      catch(e){if(editor!==current||$('#job-project')?.value!==project)return;current.executionError='Project settings could not be loaded. Runs still use the latest project settings.';renderExecution();}
    }
    async function preview(){
      clearTimeout(previewTimer);const seq=++previewGeneration,cron=$('#job-cron')?.value,zone=$('#job-timezone')?.value;if(!cron||!zone){if($('#job-preview'))$('#job-preview').textContent=$('#job-frequency')?.value==='weekly'&&!document.querySelector('[data-weekday][aria-pressed="true"]')?'Choose at least one weekday.':'Complete the schedule and timezone to see upcoming runs.';return;}
      const after=Date.now();
      try{const value=await read({command:'preview',cron,timezone:zone,after,through:after+366*9*86400000,limit:3});if(seq!==previewGeneration||!$('#job-preview'))return;
        $('#job-cron').removeAttribute('aria-invalid');$('#job-timezone').removeAttribute('aria-invalid');$('#job-preview').classList.remove('error');
        $('#job-preview').innerHTML=`<strong>${esc(summary(cron))}</strong><div class="job-help">${esc(zone)} · Next scheduled occurrences${selected&&!selected.enabled?' if enabled':''}</div><ol>${value.occurrences.map(ms=>`<li>${esc(date(ms,zone))}</li>`).join('')}</ol>`;
        if(!value.occurrences.length)$('#job-preview').innerHTML+='<p>No occurrences in the next nine years.</p>';
      }catch(e){if(seq===previewGeneration&&$('#job-preview')){$('#job-preview').textContent=e.message;$('#job-preview').classList.add('error');if(e.code==='invalid_input')$(e.message.includes('timezone')?'#job-timezone':'#job-cron').setAttribute('aria-invalid','true');}}
    }
    function renderTargets(){
      const list=$('#job-machine-list');if(!list)return;
      const choices=$('#job-machine-choices');
      const nodes=[...new Set([...machines.map(m=>m.node),...editor.targets].filter(Boolean))];
      choices.innerHTML=nodes.map(node=>{const m=machines.find(m=>m.node===node);return '<label class="job-machine-choice"><input type="checkbox" data-machine-choice="'+esc(node)+'" '+(editor.targets.includes(node)?'checked':'')+'><span>'+esc(m?.host||node)+'<small>'+esc(node)+'</small></span><small class="job-machine-state">'+(m?.state==='connected'?'Online':'Offline')+'</small></label>';}).join('');
      for(const input of choices.querySelectorAll('input')){input.disabled=$('#job-placement').value!=='selected';input.onchange=()=>{dirty=true;const node=input.dataset.machineChoice;editor.targets=input.checked?[...editor.targets,node]:editor.targets.filter(id=>id!==node);renderTargets();choices.querySelectorAll('input').forEach(el=>{if(el.dataset.machineChoice===node)el.focus();});};}
      const count=editor.targets.filter(Boolean).length;
      $('#job-selected-count').textContent=nodes.length?count+' machine'+(count===1?'':'s')+' selected':'No fleet machines are currently known. Saved selections are preserved.';
      list.innerHTML=editor.targets.map((node,i)=>{
        const choices=[...new Set([node,...machines.map(m=>m.node)].filter(Boolean))];
        return '<li><span class="job-machine-rank">'+(i+1)+'</span><label class="job-field"><span class="sr-only">Machine '+(i+1)+'</span><select data-machine="'+i+'" required><option value="">Choose a machine</option>'+choices.filter(id=>id===node||!editor.targets.includes(id)).map(id=>{const m=machines.find(m=>m.node===id);return '<option value="'+esc(id)+'" '+(id===node?'selected':'')+'>'+esc(m?.host||id)+(m?.state==='connected'?'':' · Offline')+'</option>';}).join('')+'</select></label><button class="button" type="button" data-machine-up="'+i+'" aria-label="Move machine '+(i+1)+' up" '+(i===0?'disabled':'')+'>↑</button><button class="button" type="button" data-machine-remove="'+i+'" aria-label="Remove machine '+(i+1)+'">×</button></li>';
      }).join('');
      for(const select of list.querySelectorAll('select')){select.disabled=$('#job-placement').value!=='specific';select.onchange=()=>{dirty=true;editor.targets[Number(select.dataset.machine)]=select.value;renderTargets();};}
      for(const button of list.querySelectorAll('[data-machine-up]'))button.onclick=()=>{dirty=true;const i=Number(button.dataset.machineUp);[editor.targets[i-1],editor.targets[i]]=[editor.targets[i],editor.targets[i-1]];renderTargets();};
      for(const button of list.querySelectorAll('[data-machine-remove]'))button.onclick=()=>{dirty=true;editor.targets.splice(Number(button.dataset.machineRemove),1);renderTargets();};
      $('#job-machine-help').textContent=machines.length?'Only the listed machines will be used.':'No fleet machines are currently known. Saved selections are preserved.';
    }
    async function discover(){
      const seq=++modelGeneration,script=$('#job-kind input:checked').value==='script',harness=$('#job-harness').value,saved=$('#job-model').value;
      catalogResult=null;$('#job-model-status').textContent='Discovering '+harness+' models…';$('#job-models').innerHTML='';
      try{const value=await post(script||harness==='hey-boss'?{}:{provider:harness,configured:saved?[saved]:[]},'/api/jobs/runtime');if(seq!==modelGeneration||!$('#job-model'))return;
        catalogResult=value;machines=value.machines||machines;renderTargets();if(!script&&harness==='hey-boss')$('#job-model-status').textContent='Uses GPT-6.1 Sol in the project checkout. '+(availability(machines,context.project,harness)?'':'Waiting for a project worker with the current Hey Boss desktop installation.');else if(!script)renderModels(value);
      }catch(e){if(seq===modelGeneration&&$('#job-model-status'))$('#job-model-status').textContent=e.message+' The current model is preserved.';}
    }
    function renderModels(value){
      const saved=$('#job-model').value,harness=$('#job-harness').value,options=modelChoices(value.catalog,saved);
      $('#job-models').innerHTML=options.map(m=>`<option value="${esc(m.value)}">${esc(m.label)}</option>`).join('');
      const unlisted=saved&&!options.some(m=>m.value===saved&&m.advertised);
      $('#job-model-status').textContent=[value.catalog?.error,unlisted?'Current model is not advertised. Its exact ID is preserved.':harness==='codex'&&!saved?'Using the project model, or the machine default when unset.':'Choose a discovered model or enter an exact custom ID.',`Discovered on ${value.machine}.`,editor.job?.snapshot.definition.on_demand?'Runs locally where you start watching.':availability(value.machines||[],context.project,harness)?'':'No running worker is available for this project and harness; runs will wait.'].filter(Boolean).join(' ');
    }
    async function save(event){
      event.preventDefault();if(busy||mutation.pending)return;
      const job=editor.job,definition={name:$('#job-name').value,cron:$('#job-cron').value,timezone:$('#job-timezone').value,harness:$('#job-harness').value,model:$('#job-model').value};
      if(definition.harness==='hey-boss')definition.model='';
      if($('#job-trigger input:checked').value==='file'){definition.cron='';definition.timezone=job?.snapshot.definition.timezone||Intl.DateTimeFormat().resolvedOptions().timeZone||'UTC';definition.directory={path:$('#job-directory').value,patterns:$('#job-patterns').value.split(/\r?\n/).map(s=>s.trim()).filter(Boolean)};}
      if($('#job-condition').value)definition.condition=$('#job-condition').value;
      if($('#job-kind input:checked').value==='script'){delete definition.harness;delete definition.model;definition.executable=$('#job-executable').value;}
      else if($('#job-thread-mode').value==='resume')definition.thread_mode='resume';
      if($('#job-placement').value==='all')definition.all_machines=true;
      if($('#job-placement').value==='selected'){if(!editor.targets.length){message('Select at least one machine or choose Automatic.');return;}definition.machines=[...editor.targets];definition.each_machine=true;}
      if($('#job-placement').value==='specific'){if(!editor.targets.length){message('Add at least one machine or choose Automatic.');return;}definition.machines=[...editor.targets];}
      if(job?.snapshot.definition.on_demand){definition.branch=$('#job-branch').value;definition.auto_pull=$('#job-auto-pull').checked;definition.debounce_seconds=Number($('#job-debounce').value)*Number($('#job-debounce-unit').value);if(!Number.isSafeInteger(definition.debounce_seconds)||definition.debounce_seconds<1){message('Enter a positive debounce interval.');return;}definition.on_demand=true;definition.cron='';definition.timezone='UTC';delete definition.directory;delete definition.condition;delete definition.thread_mode;delete definition.machines;delete definition.all_machines;delete definition.each_machine;}
      const operation={command:job?'edit':'create',id:job?.id||HeyBossUI.requestId(),definition,...(definition.executable?{}:{markdown:$('#job-markdown').value}),...(job?{if_revision:job.revision}:{enabled:$('#job-enabled').checked})};
      await act(operation,$('#job-project').value);
    }
    async function act(operation,project=context.project,retry=false){
      if(busy)return;const command=retry?mutation.pending?.operation?.operation?.command:operation?.command,focusedToggle=document.activeElement?.dataset?.jobToggle;if(dirty&&!retry&&!['create','edit','run_now','stop'].includes(operation.command)&&!leave())return;busy=true;pendingUI();message('');const ctx={...context,project};
      try{const result=retry?await mutation.retry():await mutation.send(operation,project,context.host);if(result.job)dirty=false;
        if(result.job&&(selected?.id===result.job.id||['create','edit'].includes(command))){selected=result.job;const destination='#'+new URLSearchParams({project:result.job.project_id,...(ctx.host?{host:ctx.host}:{}),job:result.job.id});if(location.hash!==destination){location.hash=destination;return;}await open(result.job.id);}
        else if(selectedRun)await openRun(selectedRun.snapshot.job_id,selectedRun.id,detailGeneration);
        else if(selected)await loadHistory();
        await load();
      }catch(e){message(e.code==='conflict'?(editor?'This job changed on another device. Your draft is preserved. Use Reload saved to review the latest revision before saving again.':'This job changed on another device. Refresh jobs before trying again.'):e.message);}
      finally{busy=false;pendingUI();if(focusedToggle){const control=[...document.querySelectorAll('[data-job-toggle]')].find(el=>el.dataset.jobToggle===focusedToggle);(control||document.querySelector('[data-filter][aria-pressed="true"]'))?.focus({preventScroll:true});}}
    }
    async function loadHistory(reset=true){
      const job=selected;if(!job)return;const seq=detailGeneration;
      try{const value=await read({command:'history',id:job.id,before:reset?null:historyNext,limit:20});if(seq!==detailGeneration)return;
        history=reset?value.runs:[...history,...value.runs];historyNext=value.next_cursor;
        // The active run can be older than a page of skipped overlapping occurrences.
        const latest=await read({command:'view',id:job.id});if(seq!==detailGeneration)return;
        if(latest.job.revision!==job.revision&&!dirty){await open(job.id);return;}
        const active=latest.job.active_run;
        if($('#job-stop')){$('#job-stop').hidden=!active;$('#job-stop').onclick=()=>act({command:'stop',id:job.id,run_id:active.id});}
        if($('#job-run-status'))$('#job-run-status').textContent=active?(active.reason||`${active.state==='running'?'Running':'Pending'} · Stop affects this execution only.`):job.deleted_at?'This job is deleted. Saved runs remain available.':job.snapshot.definition.on_demand?'Start with hey-boss job watch '+job.id+' in the directory to publish.':job.snapshot.definition.directory?(job.enabled?watchStatus(latest.job):'Directory trigger is disabled.'):'Run now also works while the schedule is disabled.';
        renderHistory(history,job.id);
        $('#job-history-more').hidden=!historyNext;pendingUI();
      }catch(e){if(seq===detailGeneration)message(e.message);}
    }
    function renderHistory(history,jobId){
        const openLogs=new Map([...$('#job-history').querySelectorAll('details[open][data-run-log]')].map(el=>[el.dataset.runLog,el]));
        $('#job-history').innerHTML=history.length?`<ol class="job-history-list">${history.map(run=>`<li class="job-run"><div class="job-run-top"><span class="job-badge ${esc(run.state)}">${esc(run.state)}</span><time>${runsPage?esc(date(run.scheduled_at,run.snapshot.definition.timezone,true)):`<a href="${esc(runUrl(run))}">${esc(date(run.scheduled_at,run.snapshot.definition.timezone,true))}</a>`}</time></div>${run.reason?`<p>${esc(run.reason)}</p>`:''}<p><small>${run.parent_run_id?esc(machines.find(m=>m.node===run.target_machine)?.host||run.target_machine)+' · ':run.snapshot.definition.all_machines?'All machines · ':run.snapshot.definition.each_machine?'Selected machines · ':''}${esc(source(run))} · Revision ${run.snapshot.revision} · ${esc(run.snapshot.definition.executable?'Script · '+run.snapshot.definition.executable:run.snapshot.definition.harness+' / '+(run.snapshot.definition.model||(run.snapshot.definition.harness==='hey-boss'?'GPT-6.1 Sol':'Project model')))}${run.machine&&!run.parent_run_id?` · ${esc(machines.find(m=>m.node===run.machine)?.host||run.machine)}`:''}${run.worker_id?` · Worker ${esc(run.worker_id.slice(0,8))}`:""}</small></p><div class="job-run-links">${run.task_number?`<a href="/${mobile?'issues':''}#${esc(new URLSearchParams({project:run.snapshot.project_id,issue:run.task_number,...(context.host?{host:context.host}:{})}))}">Task #${run.task_number} ↗</a>`:''}${run.session_id&&run.snapshot.definition.harness!=='hey-boss'?`<a href="/agents/session#${esc(new URLSearchParams({project:run.snapshot.project_id,host:machines.find(m=>m.node===run.machine)?.host||run.machine||'local',run:'job:'+run.id}))}">Session ↗</a>`:''}</div>${(run.watch||run.snapshot.definition.executable||run.snapshot.definition.harness==='hey-boss'&&run.state==='succeeded')&&['succeeded','failed','cancelled'].includes(run.state)&&(run.worker_id||run.machine)?`<details class="job-log" data-run-log="${esc(run.id)}"><summary>View log</summary><pre></pre><button type="button" class="button" hidden>Show more output</button></details>`:''}</li>`).join('')}</ol>`:'<p class="job-help">No runs yet. Your first execution will appear here.</p>';
        for(const detail of $('#job-history').querySelectorAll('[data-run-log]')){
          const previous=openLogs.get(detail.dataset.runLog);if(previous){detail.replaceWith(previous);continue;}
          const pre=detail.querySelector('pre'),more=detail.querySelector('button');
          let offset=0;
          async function page(){
            more.disabled=true;
            try{const value=await read({command:'log',id:jobId,run_id:detail.dataset.runLog,offset});
              pre.append(document.createTextNode(value.log??value.reason??'No output recorded.'));
              offset=value.next_log_offset;more.hidden=offset==null;
            }catch(e){message(e.message);more.hidden=false;}finally{more.disabled=false;}
          }
          detail.ontoggle=()=>{if(detail.open&&!pre.hasChildNodes()&&!more.disabled)page();};more.onclick=page;
        }
    }
    async function navigate(){
      clearTimeout(refreshTimer);generation++;detailGeneration++;dirty=false;
      const params=new URLSearchParams(location.hash.slice(1));context={project:HeyBossUI.projectId(boot.project?.id||boot.projects[0]?.id),host:mobile?null:params.get('host')||boot.backend_host||null};
      const calendarView=!runsPage&&params.get('view')==='calendar';
      $('#jobs-calendar').hidden=!calendarView;$('.jobs-layout').hidden=runsPage||calendarView;
      $('#jobs-view-list').setAttribute('aria-pressed',String(!calendarView));$('#jobs-view-calendar').setAttribute('aria-pressed',String(calendarView));
      if(calendarView&&context.project){const identity=JSON.stringify(context);calendar.show(calendarProject!==identity);calendarProject=identity;}else calendar.hide();
      picker.update(boot.projects,boot.projects.find(p=>p.id===context.project)||{id:context.project,name:context.project});const tab=$(runsPage?'#nav-runs':'#nav-jobs');tab.setAttribute('aria-current','page');const nav=tab.closest('.app-navigation');nav.scrollLeft=tab.offsetLeft-nav.clientWidth/2;
      const dialog=$('#job-dialog'),hasJob=!!params.get(runsPage?'run':'job'),wasOpen=dialog.open,previousJob=selected?.id,previousRun=selectedRun?.id;
      $('#jobs-feedback').append($('#jobs-error'),$('#jobs-retry'));
      if(hasJob){$('#job-panel').scrollTop=0;$('#job-panel').innerHTML='<h2 id="job-panel-title">Loading job…</h2>';$('#job-dialog-feedback').append($('#jobs-error'),$('#jobs-retry'));if(!dialog.open)dialog.showModal();}
      else if(dialog.open)dialog.close();
      pendingUI();rows=[];next=null;renderList();if(!context.project){$(runsPage?'#runs-status':'#jobs-status').textContent='Choose a project to continue.';return;}
      await Promise.all([load(),runsPage?null:service(),open(params.get('job'))]);
      if(wasOpen&&!hasJob&&runsPage){([...document.querySelectorAll('.runs-row')].find(el=>new URLSearchParams(el.hash.slice(1)).get('run')===previousRun)||$('#runs-refresh')).focus({preventScroll:true});}
      if(wasOpen&&!hasJob&&!runsPage){const link=[...document.querySelectorAll('.job-card')].find(el=>new URLSearchParams(el.hash.slice(1)).get('job')===previousJob);(link||$('#job-new')).focus({preventScroll:true});}
      scheduleRefresh();
    }
    function scheduleRefresh(){clearTimeout(refreshTimer);if(!document.hidden)refreshTimer=setTimeout(async()=>{if(!busy){if(!runsPage||rows.length<=50)await load();if(selectedRun)await openRun(selectedRun.snapshot.job_id,selectedRun.id,detailGeneration);if(selected)await loadHistory();if(!runsPage){await service();calendar.refresh();}}scheduleRefresh();},15000);}
    function newJob(){if(leave())location.hash=hash('new');}
    $('#runs-view').hidden=!runsPage;
    if(runsPage){
      document.title='Runs · Hey Boss';$('#jobs-title').textContent='Runs';$('.page-description').textContent='Execution history for this project.';
      $('#job-new').hidden=true;$('.jobs-topbar').hidden=true;$('#job-close').setAttribute('aria-label','Close run details');
    }
    $('#runs-refresh').onclick=()=>load();$('#runs-more').onclick=()=>load(false);
    $('#job-new').onclick=newJob;
    const closeJob=()=>{if(leave())location.hash=hash();};
    $('#job-close').onclick=closeJob;$('#job-dialog').addEventListener('cancel',event=>{event.preventDefault();closeJob();});
    $('#jobs-search').oninput=renderList;
    for(const button of document.querySelectorAll('[data-filter]'))button.onclick=()=>{filter=button.dataset.filter;renderList();};
    $('#jobs-view-list').onclick=()=>{if(leave())location.hash=hash(selected?.id);};
    $('#jobs-view-calendar').onclick=()=>{if(leave()){const params=hash();params.set('view','calendar');location.hash=params;}};
    $('#jobs-refresh').onclick=async()=>{message('');await load();await service();if(selected)await loadHistory();};$('#jobs-more').onclick=()=>load(false);$('#jobs-deleted').onchange=()=>load();
    $('#job-retry').onclick=()=>act(null,mutation.pending?.project,true);
    $('#jobs-list').onclick=event=>{const toggle=event.target.closest('[data-job-toggle]');if(toggle){const job=rows.find(j=>j.id===toggle.dataset.jobToggle);if(job&&!job.deleted_at)act({command:'set_enabled',id:job.id,if_revision:job.revision,enabled:!job.enabled});}else if(event.target.closest('a')&&!leave())event.preventDefault();};
    window.addEventListener('hashchange',()=>{if(boot)navigate();});
    window.addEventListener('beforeunload',event=>{if(dirty){event.preventDefault();event.returnValue='';}});
    document.addEventListener('visibilitychange',()=>scheduleRefresh());
    HeyBossUI.icons();
    try{const response=await fetch('/api/bootstrap');boot=await response.json();if(!response.ok||!boot.ok)throw Error(boot.error?.message||boot.error||'Could not connect');await navigate();}catch(e){message(e.message);$('#jobs-status').textContent='Unable to load jobs. Reload to reconnect.';}
  }
  return {summary,modelChoices,availability,scheduleState,filterJobs,scheduleFields,scheduleCron,start};
})();
HeyBossJobs.start();
