import assert from 'node:assert/strict';
import {test} from 'node:test';
import {HttpResponse} from '../web/http.js';

function response(method = 'GET') {
  let parser;
  const result = new Promise((resolve, reject) => { parser = new HttpResponse(method, resolve, reject, () => {}); });
  return {parser, result};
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
});
