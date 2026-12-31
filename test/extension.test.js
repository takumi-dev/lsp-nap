'use strict';
// Exercise the packaged entry point against the small VS Code surface it uses.
const {test} = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const {createRequire} = require('node:module');
const {setImmediate: flush} = require('node:timers/promises');

test('extension requests idle, resets on focus and guards debug sessions', async t => {
  const root = process.env.NAP_PACKAGE_ROOT || path.resolve(__dirname,'..');
  const entry = path.join(root,'src/extension.js');
  const storage = fs.mkdtempSync(path.join(os.tmpdir(),'nap-host-'));
  const lease = path.join(storage,process.pid+'.idle');
  const events = {}, actions = {}, called = [];
  const config = {dart:true,rust:true,idleMinutes:1};
  let now=1000, copied;
  t.mock.method(Date,'now',()=>now);
  const listeners = names => Object.fromEntries(names.map(k=>[k, fn=>{ events[k]=fn; }]));
  const vscode = {
    window:{
      ...listeners(['onDidChangeWindowState','onDidChangeVisibleTextEditors','onDidChangeActiveTextEditor']),
      visibleTextEditors:[],state:{focused:true},
      createOutputChannel:()=>({appendLine(){},show(){}}), showInformationMessage(){}
    },
    workspace:{
      ...listeners(['onDidOpenTextDocument','onDidChangeTextDocument','onDidCloseTextDocument',
        'onDidChangeConfiguration','onDidSaveTextDocument']),
      textDocuments:[], isTrusted:true,
      getConfiguration:()=>({get:key=>config[key]})
    },
    commands:{
      registerCommand:(k,fn)=>{actions[k]=fn;},
      getCommands:async()=>['rust-analyzer.stopServer','rust-analyzer.startServer'],
      executeCommand:async cmd=>{called.push(cmd);}
    },
    tasks:{...listeners(['onDidStartTask','onDidEndTask']),taskExecutions:[]},
    debug:listeners(['onDidStartDebugSession','onDidTerminateDebugSession']),
    extensions:{getExtension:()=>({isActive:true})},
    env:{clipboard:{writeText:async str=>{copied=str;}}}
  };
  const api={exports:{}};
  const local=createRequire(entry);
  const load=new Function('module','require',fs.readFileSync(entry,'utf8'));
  load(api,k=>k==='vscode'?vscode:local(k));
  const ctx={globalStorageUri:{fsPath:storage},subscriptions:[],asAbsolutePath:n=>path.join(root,n)};
  api.exports.activate(ctx);
  t.after(async()=>{await api.exports.deactivate(); fs.rmSync(storage,{recursive:true,force:true});});
  await actions['lspNap.setupDart']();
  assert.equal(copied,path.join(storage,'nap.dart'));
  assert.ok(fs.existsSync(copied));
  config.analyzerPath=copied;
  events.onDidChangeConfiguration();
  await flush();
  now+=60000;
  actions['lspNap.status']();
  await flush();
  assert.equal(fs.statSync(lease).size,0);
  assert.deepEqual(called,['rust-analyzer.stopServer']);
  vscode.window.visibleTextEditors=[{document:{languageId:'dart'}}];
  events.onDidChangeVisibleTextEditors();
  actions['lspNap.restDart']();
  assert.ok(!fs.existsSync(lease));
  events.onDidStartDebugSession({id:'a'});
  events.onDidStartDebugSession({id:'b'});
  events.onDidTerminateDebugSession({id:'a'});
  await flush();
  assert.deepEqual(called,['rust-analyzer.stopServer','rust-analyzer.startServer']);
  vscode.window.state.focused=false;
  now+=120000;
  events.onDidChangeWindowState();
  assert.ok(!fs.existsSync(lease));
  events.onDidTerminateDebugSession({id:'b'});
  now+=60000;
  actions['lspNap.status']();
  assert.ok(fs.existsSync(lease));
  await api.exports.deactivate();
  assert.ok(!fs.existsSync(lease));
});
