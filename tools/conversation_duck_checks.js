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
