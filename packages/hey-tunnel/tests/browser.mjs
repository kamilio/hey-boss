import assert from 'node:assert/strict';
import {spawn} from 'node:child_process';
import {createServer} from 'node:http';
import {readFile} from 'node:fs/promises';
import {createRequire} from 'node:module';
import {fileURLToPath} from 'node:url';
import path from 'node:path';

const require = createRequire(import.meta.url);
const {chromium, webkit} = require(process.env.PLAYWRIGHT_CORE || 'playwright-core');
const root = fileURLToPath(new URL('..', import.meta.url));
const mime = {'.js': 'text/javascript', '.wasm': 'application/wasm'};
const server = createServer(async (req, res) => {
  const pathname = new URL(req.url, 'http://localhost').pathname;
  if (pathname === '/') { res.end('<!doctype html><title>Tunnel interoperability</title>'); return; }
  if (pathname === '/favicon.ico') { res.writeHead(204).end(); return; }
  const filename = path.resolve(root, 'web', '.' + pathname);
  if (!filename.startsWith(path.join(root, 'web') + path.sep)) { res.writeHead(403).end(); return; }
  try {
    res.setHeader('Content-Type', mime[path.extname(filename)] || 'application/octet-stream');
    res.end(await readFile(filename));
  } catch { res.writeHead(404).end(); }
});
await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
const origin = `http://127.0.0.1:${server.address().port}`;
const children = new Set();
function start(command, args, pattern) {
  return new Promise((resolve, reject) => {
    const child = spawn(command, args, {cwd: root, stdio: ['ignore', 'pipe', 'pipe']});
    children.add(child);
    let output = '';
    const timer = setTimeout(() => reject(new Error(`Startup timed out: ${command}\n${output}`)), 10000);
    const onData = bytes => {
      output += bytes;
      const match = pattern.exec(output);
      if (match) { clearTimeout(timer); resolve({child, match}); }
    };
    child.stdout.on('data', onData);
    child.stderr.on('data', onData);
    child.on('error', error => { clearTimeout(timer); reject(error); });
    child.on('exit', code => { clearTimeout(timer); children.delete(child); reject(new Error(`${command} exited (${code}): ${output}`)); });
  });
}

try {
  for (const browserType of [chromium, webkit]) {
    const browser = await browserType.launch({headless: true, ...(browserType === chromium ? {channel: 'chrome'} : {})});
    try {
      const page = await browser.newPage();
      page.on('pageerror', error => console.error('browser:', error));
      page.on('console', message => { if (message.type() === 'error') console.error('browser:', message.text()); });
      page.on('requestfailed', request => console.error('request failed:', request.url(), request.failure()));
      await page.goto(origin);
      const publicKey = await page.evaluate(async () => {
        window.module = await import('/tunnel.js');
        window.identity = await window.module.createIdentity();
        return window.identity.public_key;
      });
      const peer = await start('./target/interop-peer', ['-client-key', publicKey], /\{"backend_url"[^\n]+\}/);
      const config = JSON.parse(peer.match[0]);
      const bridge = await start('./target/release/hey-tunnel', ['--listen', '127.0.0.1:0', '--router-endpoint', config.router_endpoint, '--origin', origin], /listening on (127\.0\.0\.1:\d+)/);
      config.bridge_url = `ws://${bridge.match[1]}/tunnel`;
      const result = await page.evaluate(async config => {
        const tunnel = await window.module.connect(config, window.identity.private_key);
        try {
          const hello = await tunnel.request('/hello');
          const text = await hello.text();
          const marker = hello.headers.get('x-private-backend');
          const body = Uint8Array.from({length: 200000}, (_, i) => i % 251);
          const echoResponse = await tunnel.request('/echo', {method: 'POST', body});
          const echo = new Uint8Array(await echoResponse.arrayBuffer());
          if (body.length !== echo.length || !body.every((byte, i) => byte === echo[i])) throw new Error('Binary POST mismatch');
          const concurrent = await Promise.all(Array.from({length: 4}, async () => (await tunnel.request('/hello')).text()));
          const large = await (await tunnel.request('/large')).text();
          if (large.length !== 2 * 1024 * 1024 || /[^w]/.test(large)) throw new Error('Large response mismatch');
          const stream = (await tunnel.request('/stream')).body.getReader();
          const chunks = [];
          while (true) { const {value, done} = await stream.read(); if (done) break; chunks.push(new TextDecoder().decode(value)); }
          const abort = new AbortController();
          const slow = tunnel.request('/slow', {signal: abort.signal}).then(() => false, e => e.name === 'AbortError');
          setTimeout(() => abort.abort(), 100);
          if (!await slow) throw new Error('Abort did not cancel request');
          const head = await tunnel.request('/hello', {method: 'HEAD'});
          if (await head.text() !== '') throw new Error('HEAD returned a body');
          await tunnel.request('http://10.254.254.99/').then(() => { throw new Error('Escaped backend restriction'); }, () => {});
          return {text, marker, concurrent: concurrent.length, streamed: chunks.length, streamText: chunks.join('')};
        } catch (error) { console.error(error.stack || String(error)); throw error; }
        finally { tunnel.close(); }
      }, config);
      assert.equal(result.text, 'hello through WireGuard');
      assert.equal(result.marker, 'wireguard-go');
      assert.equal(result.concurrent, 4);
      assert.ok(result.streamed > 1, 'Response should stream before completion');
      assert.equal(result.streamText, 'data: 0\n\ndata: 1\n\ndata: 2\n\n');
      console.log(`${browserType.name()}: HTTP, binary POST, concurrent requests, 2 MiB body, streaming, abort, HEAD, destination restriction passed`);
      peer.child.kill(); bridge.child.kill();
    } finally { await browser.close(); }
  }
} finally {
  for (const child of children) child.kill();
  await new Promise(resolve => server.close(resolve));
}
