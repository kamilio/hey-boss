import assert from 'node:assert/strict';
import {test} from 'node:test';
import {HttpResponse} from '../web/http.js';

function response(method = 'GET') {
  let parser;
  const releases = [];
  const result = new Promise((resolve, reject) => { parser = new HttpResponse(method, resolve, reject, clean => releases.push(clean === true)); });
  return {parser, result, releases};
}
const bytes = text => new TextEncoder().encode(text);

test('fragmented headers, chunk extensions, trailers and binary bodies', async () => {
  const {parser, result} = response();
  const message = bytes('HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n3;example=yes\r\na\0b\r\n2\r\ncd\r\n0\r\nX-Trailer: value\r\n\r\n');
  for (const byte of message) parser.push(Uint8Array.of(byte));
  assert.equal(await (await result).text(), 'a\0bcd');
  assert.equal(parser.done, true);
});

test('rejects ambiguous and truncated responses', async () => {
  for (const headers of ['Content-Length: 1\r\nTransfer-Encoding: chunked', 'Content-Length: 1\r\nContent-Length: 2', 'Transfer-Encoding: gzip']) {
    const {parser} = response();
    assert.throws(() => parser.push(bytes(`HTTP/1.1 200 OK\r\n${headers}\r\n\r\n`)));
  }
  const {parser, result} = response();
  parser.push(bytes('HTTP/1.1 200 OK\r\nContent-Length: 4\r\n\r\na'));
  assert.throws(() => parser.end(), /incomplete/);
  parser.fail(new Error('truncated'));
  await assert.rejects((await result).text(), /truncated/);
});

test('slow readers apply backpressure and can cancel', async () => {
  const {parser, result} = response();
  parser.push(bytes('HTTP/1.1 200 OK\r\n\r\n' + 'x'.repeat(65536)));
  assert.equal(parser.wantsData, false);
  await (await result).body.cancel();
  assert.equal(parser.done, true);
});

test('canceling a completed unread body releases the TCP connection only once', async () => {
  let parser, releases=0;
  const result=new Promise((resolve,reject)=>{parser=new HttpResponse('GET',resolve,reject,()=>releases++);});
  parser.push(bytes('HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\nabc'));
  assert.equal(releases,1);
  await (await result).body.cancel();
  assert.equal(releases,1);
  assert.equal(parser.canceled,true);
});

test('only complete, persistent HTTP/1.1 framing permits reuse', async () => {
  for (const [message, clean, body] of [
    ['HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\nabc', true, 'abc'],
    ['HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n', true, ''],
    ['HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n3\r\nabc\r\n0\r\nX-Test: done\r\n\r\n', true, 'abc'],
    ['HTTP/1.0 200 OK\r\nConnection: keep-alive\r\nContent-Length: 3\r\n\r\nabc', false, 'abc'],
    ['HTTP/1.1 200 OK\r\nConnection: keep-alive, ClOsE\r\nContent-Length: 3\r\n\r\nabc', false, 'abc'],
    ['HTTP/1.1 200 OK\r\n\r\nabc', false, 'abc'],
    ['HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\nabcEXTRA', false, 'abc'],
    ['HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\nEXTRA', false, ''],
    ['HTTP/1.1 205 Reset Content\r\nTransfer-Encoding: chunked\r\n\r\n', false, ''],
  ]) {
    const {parser, result, releases} = response();
    parser.push(bytes(message));
    if (!parser.done) parser.end();
    assert.equal(await (await result).text(), body);
    assert.deepEqual(releases, [clean], message);
  }
});

test('partial chunk trailers, cancellation and errors never release a reusable socket', async () => {
  const completed = response();
  completed.parser.push(bytes('HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n0\r\nX-Trailer: ok\r\n'));
  assert.deepEqual(completed.releases, []);
  completed.parser.push(bytes('\r\n'));
  assert.equal(await (await completed.result).text(), '');
  assert.deepEqual(completed.releases, [true]);
  const canceled = response();
  canceled.parser.push(bytes('HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\na'));
  await (await canceled.result).body.cancel();
  assert.deepEqual(canceled.releases, [false]);
  for (const trailer of ['bad trailer', 'Content-Length: 1', 'Transfer-Encoding: chunked', 'Connection: keep-alive']) {
    const {parser, result, releases} = response();
    assert.throws(() => parser.push(bytes('HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n'+trailer+'\r\n\r\n')), /trailer/);
    parser.fail(new Error('Bad trailer'));
    await assert.rejects((await result).text(), /Bad trailer/);
    assert.deepEqual(releases, [false]);
  }
});

test('reading from a full stream wakes transport only when capacity returns', async () => {
  let parser, resumed = 0;
  const response = new Promise((resolve, reject) => {
    parser = new HttpResponse('GET', resolve, reject, () => {}, () => resumed++);
  });
  parser.push(bytes('HTTP/1.1 200 OK\r\nContent-Length: 65537\r\n\r\n' + 'x'.repeat(65536)));
  const reader = (await response).body.getReader();
  assert.equal(resumed, 0);
  assert.equal((await reader.read()).value.length, 65536);
  assert.equal(resumed, 1);
  parser.push(bytes('y'));
  assert.equal((await reader.read()).value[0], 121);
  assert.equal((await reader.read()).done, true);
  assert.equal(resumed, 1);
});
