"use strict";
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const vm = require("node:vm");

class Node {
  constructor(tag = "div") { this.tagName=tag; this.children=[];this.textContent="";this.value="";this.checked=false;this.disabled=false;this.dataset={};this.listeners={};this.classList={toggle(){}};this.elements=new Proxy({}, {get:(o,k)=>o[k]||(o[k]=new Node("input"))}); }
  append(...nodes) { this.children.push(...nodes); }
  appendChild(node) { this.append(node);return node; }
  replaceChildren(...nodes) { this.children=[...nodes]; }
  addEventListener(name, handler) { (this.listeners[name]??=[]).push(handler); }
  setAttribute() {}
  set innerHTML(_) { throw Error("Unsafe HTML insertion"); }
}
function harness(name) {
  const nodes=new Map(), timers=[], requests=[], saved=new Map();
  const query=selector=>{
    const field=/^\[name=([^\]]+)\]$/.exec(selector);
    if(field)return query("#setup-form").elements[field[1]];
    if(!nodes.has(selector))nodes.set(selector,new Node());
    return nodes.get(selector);
  };
  const sandbox={ console, URL, Date, Math, encodeURIComponent, AbortController,
    document:{querySelector:query,getElementById:id=>query('#'+id),querySelectorAll:()=>[],createElement:tag=>new Node(tag)},
    setTimeout:fn=>{timers.push(fn);return timers.length;},clearTimeout(){},
    sessionStorage:{getItem:key=>saved.get(key),setItem:(key,value)=>saved.set(key,value),removeItem:key=>saved.delete(key)},
    confirm:()=>true,alert(){},prompt:()=>null, navigator:{clipboard:{writeText:async text=>saved.set("clipboard",text)}},window:{open(){}},
    fetch:async(url,options)=>{requests.push({url,options});return {ok:true,json:async()=>sandbox.response(url,options)};},
    response:()=>({schemaVersion:1,revision:"r1",components:[]})
  };
  vm.createContext(sandbox);
  let source=fs.readFileSync(path.join(__dirname,name),"utf8").match(/<script>([\s\S]*?)<\/script>/)[1].replace("{{DASHBOARD_PORT}}","17870");
  source=source.replace("initializeComponents();statusLoop();","").replace("resetNgrokProfileForm(); refreshNgrokProfiles(); initializeComponents(); statusLoop();","");
  vm.runInContext(source,sandbox,{filename:name});
  return {sandbox,query,requests,saved,run:script=>vm.runInContext(script,sandbox)};
}
async function inventoryOrder(name) {
  const {run,query,sandbox,requests}=harness(name);
  const now=Date.now(), stamp=offset=>new Date(now+offset).toISOString();
  const fresh={revision:"new",checkedAt:stamp(-1000),components:[
    {id:"hermes-agent",installState:"unknown",detail:"Two installations",actions:[{id:"update",enabled:false}]}
  ]};
  const old={revision:"old",checkedAt:stamp(-60000),components:[
    {id:"hermes-agent",installState:"installed",installedVersion:"cli-only",
     latest:{state:"current",version:"upstream",checkedAt:stamp(-900000)},actions:[{id:"update",enabled:true}]}
  ]};
  sandbox.fresh=fresh;
  sandbox.old=old;
  const row=()=>query("#component-rows").children.find(r=>r.dataset.componentId==="hermes-agent").children;
  let delayed;
  const slowResponse=new Promise(resolve=>{delayed=resolve;});
  sandbox.response=()=>slowResponse;
  const pending=run("refreshComponents()");
  run("renderComponents(fresh); attachManagementStatus({inventory:old})");
  assert.equal(run("management.inventory.revision"),"new","old Host poll replaced newer discovery");
  assert.match(row()[5].textContent,/Two installations/);
  assert.equal(row()[6].children[0].disabled,true);
  delayed(old);await pending;
  assert.equal(run("management.inventory.revision"),"new","late components response replaced newer status");
  assert.match(query("#components-state").textContent,/Conflicting inventory/);
  assert.equal(row()[6].children[0].disabled,true);
  old.checkedAt=stamp(-500);
  run("attachManagementStatus({inventory:old})");
  assert.equal(run("management.inventory.revision"),"old","a newer scan can report a different revision");
  assert.match(row()[3].textContent,/stale/);
  assert.match(row()[3].textContent,/upstream/);
  assert.equal(row()[6].children[0].disabled,true);
  await run("requestComponentAction(old.components[0],old.components[0].actions[0])");
  assert.equal(requests.length,1,"expired upstream data must not issue a request");
  old.components[0].latest.checkedAt=stamp(-5000);
  run("attachManagementStatus({inventory:old})");
  assert.equal(row()[6].children[0].disabled,false);
  run("attachManagementStatus({inventory:fresh})");
  assert.equal(row()[6].children[0].disabled,true,"disagreeing revisions suspend even a fresh enabled update");
  await run("requestComponentAction(old.components[0],old.components[0].actions[0])");
  assert.equal(requests.length,1);
  run("attachManagementStatus({inventory:old})");
  assert.equal(row()[6].children[0].disabled,false);
  sandbox.confirm=()=>{old.components[0].latest.checkedAt=stamp(-901000);return true;};
  await run("requestComponentAction(old.components[0],old.components[0].actions[0])");
  assert.equal(requests.length,1,"recheck expiry after confirmation");
  old.components[0].latest.checkedAt=stamp(60000);
  run("attachManagementStatus({inventory:old})");
  assert.equal(row()[6].children[0].disabled,true);
  old.components[0].id="devspace-tray-fork";
  old.components[0].actions[0].id="install";
  run("renderComponents(old)");
  assert.equal(query("#component-rows").children.find(r=>r.dataset.componentId==="devspace-tray-fork").children[6].children[0].disabled,false);
}
async function exercise(name) {
  await inventoryOrder(name);
  const h=harness(name), {run,query,sandbox,requests}=h;
  run("renderComponents()");
  assert.equal(query("#component-rows").children.length,12,"all component rows exist without discovery");
  assert(query("#component-rows").children.every(row=>row.children[1].textContent==="unknown / unknown"));
  sandbox.inventory={revision:"r1",checkedAt:"local time",remoteCheckedAt:"older remote time",components:[
    {id:"node",label:"Node.js",installState:"installed",runtimeState:"running",installedVersion:"22",source:{kind:"managed",dirty:false},latest:{state:"unavailable",reason:"offline"},actions:[{id:"update",label:"Update",enabled:false,reason:"Cannot check latest"}]},
    {id:"hermes-gpt",label:"<script>literal label</script>",installState:"missing",runtimeState:"stopped",source:{kind:"git",dirty:true},latest:{state:"available",version:"2",tag:"v2"},tested:{version:"1"},actions:[{id:"install",label:"Install",enabled:true}]}
  ]};
  run("renderComponents(inventory)");
  const rows=query("#component-rows").children;
  assert.equal(rows[0].children[1].textContent,"installed / running","offline latest does not erase installation");
  assert.match(rows[0].children[3].textContent,/offline/);
  assert.equal(rows[0].children[6].children[0].disabled,true);
  const hermes=rows.find(row=>row.dataset.componentId==="hermes-gpt");
  assert.equal(hermes.children[0].textContent,"<script>literal label</script>");
  assert.match(hermes.children[5].textContent,/Local changes present/);
  assert.match(hermes.children[3].textContent,/Tag: v2/);
  assert.match(hermes.children[4].textContent,/"version":"1"/);
  const unavailableAction=sandbox.inventory.components[1].actions[0];
  unavailableAction.enabled=false;unavailableAction.reason="Hermes 資料回復尚未支援";
  run("renderComponents(inventory)");
  const blockedHermes=query("#component-rows").children.find(row=>row.dataset.componentId==="hermes-gpt");
  assert.equal(blockedHermes.children[6].children[0].disabled,true);
  assert.equal(blockedHermes.children[6].children[1].textContent,unavailableAction.reason);
  const requestsBefore=requests.length;
  await run('requestComponentAction(inventory.components[1],inventory.components[1].actions[0])');
  assert.equal(requests.length,requestsBefore,"unavailable action must not send a request");
  unavailableAction.enabled=true;delete unavailableAction.reason;
  sandbox.response=(url)=>url==="/api/components/action"?{ok:true,jobId:"j1"}:{};
  await run('requestComponentAction(inventory.components[1],inventory.components[1].actions[0])');
  const posted=JSON.parse(requests.find(r=>r.url==="/api/components/action").options.body);
  assert.equal(posted.expectedRevision,"r1");assert.equal(posted.componentId,"hermes-gpt");assert(posted.requestId);
  assert.equal(run("management.jobId"),"j1");
  assert.equal(h.saved.get("devspace-management-job"),"j1");
  assert.equal(query("#components-refresh").disabled,true);
  let resolveJob;
  sandbox.response=()=>new Promise(resolve=>{resolveJob=resolve;});
  const first=run("pollManagementJob()");
  await Promise.resolve();await Promise.resolve();
  const count=requests.length;
  await run("pollManagementJob()");
  assert.equal(requests.length,count,"slow job request remains single flight");
  resolveJob({id:"j1",phase:"queued",lines:[]});await first;
  assert.equal(run("management.jobId"),"j1","queued is not terminal");
  sandbox.response=()=>{throw Error("temporary disconnect");};
  await run("pollManagementJob()");
  assert.match(query("#job-state").textContent,/Reconnecting/);
  assert.equal(run("management.jobId"),"j1","disconnect retains durable job");
  sandbox.response=url=>url.startsWith("/api/job")?{id:"j1",phase:"rollback_failed",error:"fixture failure",lines:[]}:{revision:"r2",components:[]};
  run(name==="devspace-stack-setup.html"?"refresh = async()=>{}":"refreshStatus = async()=>{}");
  await run("pollManagementJob()");
  assert.equal(run("management.jobId"),null,"rollback failure releases poll and keeps error visible");
  assert.match(query("#job-state").textContent,/fixture failure/);
  run('attachManagementStatus({activeJobId:"j1",activeJob:{id:"j1",phase:"running"}})');
  assert.equal(run("management.jobId"),null,"stale status cannot restart completed job");
  run('attachManagementStatus({activeJobId:"j2",activeJob:{id:"j2",phase:"queued"}})');
  assert.equal(run("management.jobId"),"j2","page reconnects to another active job");
  run('attachManagementStatus({activeJobId:"older-status",activeJob:{id:"older-status",phase:"running"}})');
  assert.equal(run("management.jobId"),"j2","late status cannot replace the job being tracked");
}
(async()=>{
  const recovery=harness("devspace-control-center.html");
  const valid={id:"20261217-100000-1234abcd",changeType:"configuration",timestamp:"2026-12-17T02:00:00Z",before:{port:10},after:{port:11}};
  recovery.sandbox.response=()=>[{id:null,before:null,after:null},{...valid,id:"runtime-other"},{...valid,after:null},valid];
  await recovery.run("refreshBackups()");
  const cards=recovery.query("#backup-list").children;
  assert.equal(cards.length,1,"only valid configuration entries have rollback cards");
  assert.equal(cards[0].children.at(-1).textContent,"Rollback");
  recovery.sandbox.response=()=>[{id:null,before:null,after:null}];
  await recovery.run("refreshBackups()");
  assert.equal(recovery.query("#backup-list").children[0].tagName,"p","no action for unrelated snapshots");
  let finishOld;
  const pending=new Promise(resolve=>{finishOld=resolve;});
  recovery.sandbox.response=()=>pending;
  const stale=recovery.run("refreshBackups()");
  await new Promise(resolve=>setImmediate(resolve));
  recovery.sandbox.response=()=>[];
  await recovery.run("refreshBackups()");
  finishOld([valid]);
  await stale;
  assert.equal(recovery.query("#backup-list").children.length,1,"late responses cannot append stale rollback cards");
  assert.equal(recovery.query("#backup-list").children[0].tagName,"p","newest backup list wins");
  await exercise("devspace-stack-setup.html");
  await exercise("devspace-control-center.html");
  const control = harness("devspace-control-center.html");
  control.sandbox.usage = { domain:"<img src=x onerror=alert(1)>", persistenceEnabled:true, periods:{today:{devspace:2,hermes:3,watchdog:1,other:4,total:10,localOrUnknown:9}}, error:"History unavailable" };
  control.run('renderRequestUsage(document.querySelector("#usage-test"), usage)');
  const usageNodes = control.query("#usage-test").children;
  assert.equal(usageNodes[1].textContent, control.sandbox.usage.domain, "domain rendered as literal text");
  assert.equal(usageNodes[2].children[0].children[1].children[0].children[5].textContent, "10", "total is not doubled by local counts");
  assert.equal(usageNodes.at(-1).textContent, "History unavailable", "persistence errors remain visible");
  control.run('refreshStatus=async()=>{}; refreshNgrokProfiles=async()=>{}');
  control.sandbox.response=()=>({devspaceUrl:"https://old.invalid/mcp",hermesUrl:"https://old.invalid/hermes/mcp"});
  await control.run('restoreNgrokAccount()');
  assert.equal(JSON.parse(control.requests.find(r=>r.url==="/api/ngrok/restore").options.body).confirmation, "RESTORE PREVIOUS NGROK");
  assert.match(control.query("#ngrok-switch-urls").textContent, /old.invalid/);
  assert.equal(control.query("#restore-ngrok-account").disabled, false);
  control.sandbox.profileFixture={id:"p1",name:"Backup B",endpointMode:"AgentEndpoint",publicDomain:"https://backup-b.example.test",devspaceUrl:"https://backup-b.example.test/alpha/devspace_chatgpt/mcp",hermesUrl:"https://backup-b.example.test/alpha/hermes_chatgpt/mcp",testStatus:"ready",testedUtc:"2026-09-11T00:00:00Z",testDetail:"candidate verified",active:false};
  control.run("renderNgrokProfiles([profileFixture])");
  const profileRow=control.query("#ngrok-profiles-body").children[0];
  assert.match(profileRow.children[2].children[1].textContent,/devspace_chatgpt\/mcp/,"profile renders DevSpace MCP URL");
  assert.match(profileRow.children[2].children[2].textContent,/hermes_chatgpt\/mcp/,"profile renders Hermes MCP URL");
  assert.equal(profileRow.children[3].children[0].children[1].textContent,"READY","preflight state is visible");
  const profileActions=profileRow.children[4].children[0];
  assert.deepEqual(profileActions.children.map(button=>button.textContent),["Test","Switch","Copy URLs","Edit","Delete"]);
  await control.run("copyNgrokProfileUrls(profileFixture)");
  assert.match(control.saved.get("clipboard"),/backup-b\.example\.test\/alpha\/hermes_chatgpt\/mcp/,"copy action includes candidate MCP URLs");
  control.sandbox.response=url=>url==="/api/ngrok/profile/test"?{success:true,status:"ready",message:"synthetic ready",profiles:[control.sandbox.profileFixture]}:{};
  await control.run("testSavedNgrokProfile(profileFixture, document.querySelector('#profile-test-button'))");
  assert(control.requests.some(r=>r.url==="/api/ngrok/profile/test"),"profile Test uses the non-destructive preflight API");
  const h=harness("devspace-stack-setup.html");
  h.sandbox.initial={state:"Existing",configurationFingerprint:"original",defaults:{machineName:"station",allowedRoots:"D:\\projects",endpointMode:"AgentEndpoint",fullAccess:true},packageVersion:"1",tray:{}};
  h.run("fill(initial)");
  const form=h.query("#setup-form");
  form.elements.machineName.value="my unsaved station";
  form.listeners.input[0]({target:{name:"machineName"}});
  form.elements.ngrokAuthToken.value="unsaved secret";
  form.listeners.input[0]({target:{name:"ngrokAuthToken"}});
  h.sandbox.next={...h.sandbox.initial,configurationFingerprint:"external update",defaults:{...h.sandbox.initial.defaults,machineName:"different station"}};
  h.run("fill(next)");
  assert.equal(form.elements.machineName.value,"my unsaved station","refresh preserves form edits");
  assert.equal(form.elements.ngrokAuthToken.value,"unsaved secret","refresh does not clear pending secret");
  assert.equal(h.run("readForm().configurationFingerprint"),"original","dirty form keeps original conflict fingerprint");
  const tray={installed:true,checking:true,running:false,dashboard:""};
  h.sandbox.response=()=>({...h.sandbox.next,tray});
  await h.run("refresh()");
  assert.equal(h.query("#tray-state").textContent,"Checking Tray heartbeat");
  Object.assign(tray,{checking:false,running:true,dashboard:"http://127.0.0.1:8777/"});
  await h.run("refresh()");
  assert.equal(h.query("#tray-state").textContent,"Tray heartbeat active");
  assert.ok(h.query("#summary").children.some(node=>node.textContent===tray.dashboard));
  h.sandbox.response=()=>{throw Error("connection lost")};
  await h.run("refresh()");
  assert.equal(h.query("#tray-state").textContent,"Tray status unavailable");
  assert.equal(h.query("#summary").children.length,0);
  assert.equal(h.run("detected"),null);
  h.sandbox.response=()=>h.sandbox.next;
  await h.run("refresh()");
  assert.equal(form.elements.machineName.value,"my unsaved station");
  assert.equal(form.elements.ngrokAuthToken.value,"unsaved secret");
  assert.equal(h.run("readForm().configurationFingerprint"),"original");
  form.elements.ngrokAuthToken.value="";
  assert.equal(h.run("readForm().ngrokAuthToken"),"","blank secret keeps current token");
  assert.equal(h.run("readForm().fullAccess"),true,"refresh preserves existing full access setting");
  assert.equal(h.run('"updatePackageFromGithub" in readForm()'),false);
  assert.equal(h.run('"updateHermesSource" in readForm()'),false);
  form.elements.allowedRoots.value="D:\\submitted-root";
  form.listeners.input[0]({target:{name:"allowedRoots"}});
  let acceptApply;
  h.sandbox.response=()=>new Promise(resolve=>{acceptApply=resolve;});
  const applying=h.run("apply({preventDefault(){}})");
  await new Promise(setImmediate);
  form.elements.machineName.value="edit made during submit";
  form.listeners.input[0]({target:{name:"machineName"}});
  form.elements.ngrokAuthToken.value="new secret typed during submit";
  form.listeners.input[0]({target:{name:"ngrokAuthToken"}});
  acceptApply({ok:true,jobId:"apply-fixture"});
  await applying;
  assert.equal(form.elements.ngrokAuthToken.value,"new secret typed during submit","accepting prior submit preserves a newer secret edit");
  assert.equal(h.run('editedFields.has("machineName")'),true,"accepting prior submit preserves newer field edit tracking");
  h.sandbox.running={...h.sandbox.next,defaults:{...h.sandbox.next.defaults,allowedRoots:"D:\\server-default"}};
  h.run("fill(running)");
  assert.equal(form.elements.allowedRoots.value,"D:\\submitted-root","running install preserves submitted non-secret fields instead of resetting to server defaults");

  const retry=harness("devspace-stack-setup.html");
  retry.sandbox.initial={state:"Fresh",configurationFingerprint:"fresh-fingerprint",defaults:{machineName:"fresh",mcpNameSuffix:"fresh",allowedRoots:"D:\\",hermesDir:"D:\\hermes",endpointMode:"AgentEndpoint",publicDomain:"https://fresh.example.test",installDevspace:true,installHermes:true,installTray:true,installTools:true,userMode:true,noLegacyPoller:true,fullAccess:true,ngrokAuthTokenConfigured:false},packageVersion:"1",tray:{}};
  retry.run("fill(initial)");
  const retryForm=retry.query("#setup-form");
  retryForm.elements.ngrokAuthToken.value="retry-secret";
  retry.sandbox.response=()=>({ok:true,jobId:"retry-failed"});
  await retry.run("apply({preventDefault(){}})");
  assert.equal(retryForm.elements.ngrokAuthToken.value,"retry-secret","submitted token remains while install is running");
  retry.run("refreshComponents=async()=>{};refresh=async()=>{}");
  retry.sandbox.response=url=>url.startsWith("/api/job")?{id:"retry-failed",phase:"failed",error:"fixture prerequisite failure",lines:[]}:{};
  await retry.run("pollManagementJob()");
  assert.equal(retryForm.elements.ngrokAuthToken.value,"retry-secret","failed install keeps token for retry");
  retry.sandbox.response=()=>({ok:true,jobId:"retry-success"});
  await retry.run("apply({preventDefault(){}})");
  assert.equal(retryForm.elements.ngrokAuthToken.value,"retry-secret","retry keeps the same token until success");
  retry.sandbox.response=url=>url.startsWith("/api/job")?{id:"retry-success",phase:"completed",lines:[]}:{};
  await retry.run("pollManagementJob()");
  assert.equal(retryForm.elements.ngrokAuthToken.value,"","successful install clears the submitted token");
  console.log("watchdog UI tests passed (mock DOM, offline inventory, delayed job requests, edited forms, retry secrets).");
})().catch(error=>{console.error(error);process.exitCode=1;});
