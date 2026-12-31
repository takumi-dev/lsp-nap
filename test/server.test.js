'use strict';
const {test} = require('node:test');
const assert = require('node:assert/strict');
const {spawn,execFileSync} = require('node:child_process');
const {once} = require('node:events');
const fs = require('node:fs');
const {pathToFileURL} = require('node:url');
const path = require('node:path');
const os = require('node:os');

for (const adapter of ['nap.dart','nap.dill']) test(adapter+' real Dart SDK: shutdown, restart, restore edits and answer LSP requests', {timeout:65000}, async t => {
  const dir=fs.mkdtempSync(path.join(os.tmpdir(),'nap test-'));
  const file=path.join(dir,'app','main.dart');
  const uri=pathToFileURL(file).href;
  const rootUri=pathToFileURL(path.dirname(file)).href;
  fs.mkdirSync(path.dirname(file));
  const initial='int sample = 5;\nvoid main() { print(sample); }\n';
  fs.writeFileSync(file,initial);
  fs.copyFileSync(path.join(__dirname,'../src/nap.dart'),path.join(dir,'nap.dart'));
  if(adapter==='nap.dill')execFileSync('dart',['compile','kernel','nap.dart','-o','nap.dill'],{cwd:dir});
  const lease=path.join(dir,process.pid+'.idle');
  const proc=spawn('dart',[adapter,'--lsp','--client-id=VS-Code','--client-version=3.150.0'],{cwd:dir,env:{...process.env,LSP_NAP_TRACE:'1'}});
  const exit=once(proc,'exit');
  t.after(()=>{ if(proc.exitCode===null)proc.kill(); fs.rmSync(dir,{recursive:true,force:true}); });
  let data=Buffer.alloc(0), trace='', seq=0;
  const pending=new Map();
  const send=m=>{
    const msg=JSON.stringify({jsonrpc:'2.0',...m});
    proc.stdin.write('Content-Length: '+Buffer.byteLength(msg)+'\r\n\r\n'+msg);
  };
  const request=(method,params)=>new Promise((resolve,reject)=>{
    const id=++seq;
    pending.set(id,{resolve,reject});
    send({id,method,params});
  });
  proc.stderr.on('data',chunk=>{trace+=chunk;});
  proc.on('exit',code=>{for(const p of pending.values())p.reject(Error('Dart exit '+code+' '+trace));});
  const registrations = new Set();
  proc.stdout.on('data',chunk=>{
    data=Buffer.concat([data,chunk]);
    while(true){
      const idx=data.indexOf('\r\n\r\n');
      if(idx<0)return;
      const end=idx+4+Number(data.subarray(0,idx).toString().match(/Content-Length: (\d+)/i)[1]);
      if(data.length<end)return;
      const m=JSON.parse(data.subarray(idx+4,end).toString());
      data=data.subarray(end);
      if(m.method && m.id!=null){
        if(m.method==='client/registerCapability'){
          for(const x of m.params.registrations){
            assert(!registrations.has(x.id));
            registrations.add(x.id);
          }
        }
        if(m.method==='client/unregisterCapability')for(const x of m.params.unregisterations)registrations.delete(x.id);
        send({id:m.id,result:m.method==='workspace/configuration'?m.params.items.map(()=>({})):null});
      }else if(m.id!=null){
        const p=pending.get(m.id);
        assert.ok(p,'unexpected response '+m.id);
        pending.delete(m.id);
        if(m.error)p.reject(Error(JSON.stringify(m.error)));else p.resolve(m.result);
      }
    }
  });
  const waitFor=async (needle)=>{
    for(let i=0;i<180;i++){
      if(trace.includes(needle))return;
      if(proc.exitCode!==null)break;
      await new Promise(r=>setTimeout(r,100));
    }
    throw Error('Missing '+needle+' '+trace);
  };
  const caps=await request('initialize',{processId:process.pid,rootUri,workspaceFolders:[{name:'app',uri:rootUri}],capabilities:{workspace:{configuration:true},textDocument:{hover:{dynamicRegistration:true},completion:{dynamicRegistration:true},definition:{dynamicRegistration:true},synchronization:{dynamicRegistration:true}}}});
  assert.ok(caps.capabilities);
  send({method:'initialized',params:{}});
  send({method:'textDocument/didOpen',params:{textDocument:{uri,languageId:'dart',version:1,text:initial}}});
  const at={textDocument:{uri},position:{line:1,character:21}};
  assert.match(JSON.stringify(await request('textDocument/hover',at)),/int (get )?sample/);
  send({method:'textDocument/didChange',params:{textDocument:{uri,version:2},contentChanges:[{range:{start:{line:0,character:0},end:{line:0,character:15}},text:"String sample = 'あ🌱';"}]}});
  assert.match(JSON.stringify(await request('textDocument/hover',at)),/String (get )?sample/);
  fs.writeFileSync(lease,'');
  await waitFor('exited ');
  assert.match(trace,/exited \d+ 0/);
  const status=()=>JSON.parse(fs.readFileSync(lease+'.status','utf8'));
  assert.equal(status().state,'asleep');
  assert.equal(status().server,null);
  const adapterRSS=Number(trace.match(/idle adapter RSS (\d+)/)[1]);
  assert.ok(adapterRSS>0);
  t.diagnostic('Idle adapter RSS: '+(adapterRSS/1048576).toFixed(1)+' MiB');
  const start=Date.now();
  if(adapter==='nap.dart'){
    fs.unlinkSync(lease);
    await waitFor('restored');
  }
  const hover=await request('textDocument/hover',at);
  assert.match(JSON.stringify(hover),/String (get )?sample/);
  t.diagnostic('First hover after sleep: '+(Date.now()-start)+' ms');
  const def=await request('textDocument/definition',at);
  assert.match(JSON.stringify(def),/main\.dart/);
  const completion=await request('textDocument/completion',{...at,position:{line:1,character:23}});
  assert.match(JSON.stringify(completion),/"label":"sample"/);
  const pids=[...trace.matchAll(/started (\d+)/g)].map(x=>x[1]);
  assert.equal(pids.length,2);
  assert.notEqual(pids[0],pids[1]);
  assert.ok(trace.includes('restored'));
  assert.equal(status().state,'restored');
  assert.equal(status().server,Number(pids[1]));
  await request('shutdown',null);
  send({method:'exit'});
  assert.equal((await exit)[0],0);
});
