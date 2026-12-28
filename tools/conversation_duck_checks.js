// Exercise the phone playback queue while the daemon ducks and restores speech.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');
const source = fs.readFileSync('src/conversation_web/app.js', 'utf8');
const play = vm.runInNewContext(source.slice(source.indexOf('function position(v)'), source.indexOf('function resetVoiceChat(v)')) + source.slice(source.indexOf('function play(v, r)'), source.indexOf('async function pump(v)')) + '\nplay', {Uint8Array, Int16Array, atob});
let stopped = 0;
const gains = [], destinations = [];
const v = {
  ctx: {currentTime: 4,
    createBuffer: (_, length, rate) => ({duration:length/rate, getChannelData:() => new Float32Array(length)}),
    createBufferSource: () => ({connect: target => destinations.push(target), start() {}, stop() {stopped++;}})},
  output: {gain:{setTargetAtTime: value => gains.push(value)}},
  nodes:new Set(), segments:[], gen:1, played:0, received:0, end:0
};
play(v, {generation:1, offset:0, pcm:btoa('\0\0\0\0'), rate:16000, volume:1});
assert.equal(v.nodes.size, 1);
assert.equal(destinations[0], v.output);
const queued = [...v.nodes][0];
play(v, {generation:1, volume:0.22});
assert.equal(gains.at(-1), 0.22);
assert.equal([...v.nodes][0], queued, 'Ducking must keep scheduled audio playing');
assert.equal(stopped, 0);
play(v, {generation:1, volume:1});
assert.equal(gains.at(-1), 1);
assert.equal(v.received, 2, 'Restoring volume must preserve the playback cursor');
play(v, {generation:1, paused:true, volume:0.22});
assert.equal(stopped, 1, 'A real interruption must stop already scheduled audio');
assert.equal(v.nodes.size, 0);
assert.equal(v.received, v.played);
console.log('PASS phone acknowledgment ducking, restoration and interruption');

// Drive the actual scheduler with a deterministic audio clock. A slow packet
// must not move the next boundary while earlier samples are still playing.
const packet={generation:2,rate:16000,offset:0,pcm:btoa('\0'.repeat(9600))};
const reserve=()=>Math.round((v.segments.at(-1).at-v.ctx.currentTime)*1000);
v.gaps=v.longestGap=0;
v.rtt=10;
play(v,packet);
assert.equal(reserve(),40,'Fast LAN startup');
const end=v.end;
v.ctx.currentTime+=.19;
v.rtt=190;
play(v,{...packet,offset:v.received});
assert.equal(v.segments.at(-1).at,end);
assert.equal(v.gaps,0);
v.rtt=12;
play(v,{...packet,generation:3});
assert.ok(reserve()>=175 && reserve()<=200,'Jitter raises the next startup reserve');
for(let i=0;i<20;i++)play(v,{generation:3});
play(v,{...packet,generation:4});
assert.equal(reserve(),40,'Recovery after stable delivery');
v.ctx.currentTime=v.end+.11;
play(v,{...packet,generation:4,offset:v.received});
assert.equal(v.gaps,1);
assert.equal(reserve(),150,'A late packet increases the rebuffer margin');
v.rtt=4200;
play(v,{...packet,generation:5});
assert.equal(reserve(),200,'A large spike cannot add unbounded delay');
for(let i=0;i<20;i++){v.rtt=220;play(v,{generation:5});}
play(v,{...packet,generation:6});
assert.equal(reserve(),110,'Steady high latency keeps an intermediate margin');
console.log('PASS adaptive reserve: 40ms clean, 110ms steady remote, 200ms cap, contiguous jitter playback and recovery');
