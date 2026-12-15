import assert from 'node:assert/strict';
import {spawn, execFileSync} from 'node:child_process';
import {createServer} from 'node:https';
import {createConnection} from 'node:net';
import {readFile, unlink} from 'node:fs/promises';
import {createRequire} from 'node:module';
import {fileURLToPath} from 'node:url';
import path from 'node:path';

const require = createRequire(import.meta.url);
const {chromium, webkit} = require(process.env.PLAYWRIGHT_CORE || 'playwright-core');
const root = fileURLToPath(new URL('..', import.meta.url));
const keyPath = path.join(root, 'target/tmp/browser-key.pem');
const certPath = path.join(root, 'target/tmp/browser-cert.pem');
execFileSync('openssl', ['req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-keyout', keyPath, '-out', certPath, '-subj', '/CN=localhost', '-days', '1'], {stdio: 'ignore'});
const mime = {'.js': 'text/javascript', '.wasm': 'application/wasm'};
const server = createServer({key: await readFile(keyPath), cert: await readFile(certPath)}, async (req, res) => {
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
let bridgePort;
const upgraded = new Set();
server.on('upgrade', (req, socket, head) => {
  upgraded.add(socket);
  const upstream = createConnection({host: '127.0.0.1', port: bridgePort}, () => {
    const headers = req.rawHeaders.reduce((text, value, i) => text + value + (i % 2 ? '\r\n' : ': '), '');
    upstream.write(`GET ${req.url} HTTP/1.1\r\n${headers}\r\n`);
    if (head.length) upstream.write(head);
    socket.pipe(upstream).pipe(socket);
  });
  socket.on('close', () => { upgraded.delete(socket); upstream.destroy(); });
  socket.on('error', () => upstream.destroy());
  upstream.on('error', () => socket.destroy());
  upstream.on('close', () => socket.destroy());
});
await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
const origin = `https://127.0.0.1:${server.address().port}`;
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
      const page = await browser.newPage({ignoreHTTPSErrors: true});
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
      bridgePort = Number(bridge.match[1].split(':')[1]);
      config.bridge_url = origin.replace('https:', 'wss:') + '/tunnel';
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
          const slowReader = (await tunnel.request('/large')).body.getReader();
          let slowBytes = (await slowReader.read()).value.length;
          await new Promise(resolve => setTimeout(resolve, 100));
          while (true) { const {value, done} = await slowReader.read(); if (done) break; slowBytes += value.length; }
          if (slowBytes !== 2 * 1024 * 1024) throw new Error('Slow reader lost data');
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
      await page.evaluate(async config => {
        const alien = await window.module.createIdentity();
        for (const [settings, key] of [[config, alien.private_key], [{...config, router_public_key: alien.public_key}, window.identity.private_key]]) {
          const denied = await window.module.connect(settings, key);
          try {
            const abort = new AbortController();
            const timer = setTimeout(() => abort.abort(), 500);
            try {
              await denied.request('/hello', {signal: abort.signal});
              throw new Error('Unauthenticated peer obtained a response');
            } catch (error) { if (error.name !== 'AbortError') throw error; }
            finally { clearTimeout(timer); }
          } finally { denied.close(); }
        }
        const ipv6 = await window.module.connect({...config, tunnel_address: 'fd77::2', backend_url: 'http://[fd77::1]:8080/'}, window.identity.private_key);
        try {
          if (await (await ipv6.request('/hello')).text() !== 'hello through WireGuard') throw new Error('IPv6 failed');
        } finally { ipv6.close(); }
        window.live = await window.module.connect(config, window.identity.private_key);
        window.pending = window.live.request('/slow').then(() => false, () => true);
      }, config);
      for (const socket of upgraded) socket.destroy();
      assert.equal(await page.evaluate(() => window.pending), true, 'Disconnected requests must reject');
      await page.evaluate(async config => {
        const recovered = await window.module.connect(config, window.identity.private_key);
        try {
          if (await (await recovered.request('/hello')).text() !== 'hello through WireGuard') throw new Error('Reconnect failed');
        } finally { recovered.close(); }
      }, config);
      console.log(`${browserType.name()}: WSS, IPv4/IPv6, binary POST, concurrency, backpressure, streaming, abort, HEAD, target restriction, wrong keys, disconnect and reconnect passed`);
      peer.child.kill(); bridge.child.kill();
    } finally { await browser.close(); }
  }
} finally {
  for (const child of children) child.kill();
  for (const socket of upgraded) socket.destroy();
  await new Promise(resolve => server.close(resolve));
  await Promise.all([unlink(keyPath), unlink(certPath)]);
}
