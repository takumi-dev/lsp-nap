'use strict';
const assert=require('node:assert/strict');
const {test}=require('node:test');
const {Gate,Clock}=require('../src/policy');
const base={focused:true, visible:[], dirty:[], enabled:true};
const dart={languageId:'dart'};
const rust={languageId:'rust'};
function idle(overrides={}, lang='dart', at=600000, minutes=10) {
  return new Clock(0).evaluate(lang,{...base,...overrides},at,minutes).sleep;
}
for (const [label,state,expected] of [
  ['visible in split', {visible:[rust,dart]}, false],
  ['background window', {visible:[dart],focused:false}, true],
  ['dirty background file', {focused:false,dirty:[dart]}, false],
  ['unrelated file', {visible:[rust],dirty:[rust]}, true],
  ['debugging or task', {busy:true}, false],
  ['pinned', {pinned:true}, false],
  ['disabled', {enabled:false}, false],
  ['dependency file', {visible:[{fileName:'/app/pubspec.yaml'}]}, false],
  ['hidden', {}, true]
])test(label,()=>assert.equal(idle(state),expected));

test('Rust project metadata keeps Rust awake',()=>{
  assert.equal(idle({visible:[{fileName:'C:\\app\\Cargo.toml'}]},'rust'),false);
});
test('deadline, invalid preferences and clock rollback',()=>{
  for(const timeout of [0,-1,1e8,Infinity,NaN,null,undefined]){
    assert.equal(idle({},'dart',599999,timeout),false);
    assert.equal(idle({},'dart',600000,timeout),true);
  }
  assert.equal(idle({},'dart',-1),false);
  assert.equal(idle({},'dart',60000,1),true);
});
test('independent timers after repeated edits',()=>{
  const clock=new Clock(0);
  for(let n=1;n<=100000;n++)clock.touch(rust,n);
  assert.ok(clock.evaluate('dart',base,600000,10).sleep);
  assert.ok(!clock.evaluate('rust',base,600000,10).sleep);
  assert.ok(clock.evaluate('rust',base,700000,10).sleep);
});
test('do not double-stop or miss a wake in flight',async()=>{
  const calls=[];
  const gate=new Gate(async s=>{calls.push(s);});
  const stopped = gate.set(true);
  await Promise.resolve();
  await Promise.all([stopped,gate.set(true),gate.set(false)]);
  assert.deepEqual(calls,[true,false]);
  assert.ok(!gate.sleeping);
});
test('failure does not count as a stop and can retry',async()=>{
  let n=0;
  const gate=new Gate(async()=>{if(!n++)throw Error('missing command');});
  await assert.rejects(gate.set(true));
  assert.ok(!gate.sleeping);
  await gate.set(true);
  assert.ok(gate.sleeping);
});
