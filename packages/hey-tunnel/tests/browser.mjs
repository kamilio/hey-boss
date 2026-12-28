import assert from 'node:assert/strict';
import {spawn, execFileSync} from 'node:child_process';
import {createServer} from 'node:https';
import {createConnection} from 'node:net';
import {connect as connectTLS} from 'node:tls';
import {readFile, unlink} from 'node:fs/promises';
import {createRequire} from 'node:module';
import {fileURLToPath} from 'node:url';
import path from 'node:path';
import {startKernelPeer} from './kernel.mjs';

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
let bridgeTLS = false;
const upgraded = new Set();
server.on('upgrade', (req, socket, head) => {
  upgraded.add(socket);
  function connected() {
    const headers = req.rawHeaders.reduce((text, value, i) => text + value + (i % 2 ? '\r\n' : ': '), '');
    upstream.write(`GET ${req.url} HTTP/1.1\r\n${headers}\r\n`);
    if (head.length) upstream.write(head);
    socket.pipe(upstream).pipe(socket);
  }
  const upstream = bridgeTLS
    ? connectTLS({host: '127.0.0.1', port: bridgePort, rejectUnauthorized: false}, connected)
    : createConnection({host: '127.0.0.1', port: bridgePort}, connected);
  socket.on('close', () => { upgraded.delete(socket); upstream.destroy(); });
  socket.on('error', () => upstream.destroy());
  upstream.on('error', () => socket.destroy());
  upstream.on('close', () => socket.destroy());
});
await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
const origin = `https://127.0.0.1:${server.address().port}`;
const children = new Set();
const kernels = new Set();
const kernelMode = process.argv.includes('--kernel');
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
  for (const browserType of [webkit, chromium]) {
    const browser = await browserType.launch({headless: true, ...(browserType === chromium ? {channel: 'chrome'} : {})});
    try {
      const context = await browser.newContext({ignoreHTTPSErrors: true});
      const page = await context.newPage();
      const connections = [];
      page.on('websocket', socket => {
        const stats = {handshakes: 0, sessions: new Set()};
        connections.push(stats);
        socket.on('framesent', ({payload}) => {
          if (!Buffer.isBuffer(payload) || payload.length < 8) return;
          if (payload.readUInt32LE(0) === 1) stats.handshakes++;
          if (payload.readUInt32LE(0) === 4) stats.sessions.add(payload.readUInt32LE(4));
        });
      });
      page.on('pageerror', error => console.error('browser:', error));
      page.on('console', message => { if (message.type() === 'error') console.error('browser:', message.text()); });
      page.on('requestfailed', request => console.error('request failed:', request.url(), request.failure()));
      await page.goto(origin);
      const publicKey = await page.evaluate(async () => {
        window.module = await import('/tunnel.js');
        const identities = await Promise.all([window.module.getIdentity(), window.module.getIdentity()]);
        if (identities[0].public_key !== identities[1].public_key) throw new Error('Concurrent identity creation disagreed');
        window.identity = identities[0];
        return window.identity.public_key;
      });
      const kernel = kernelMode ? await startKernelPeer(publicKey, origin, certPath, keyPath) : null;
      if (kernel) { kernels.add(kernel); await kernel.verifyIsolation(); }
      const peer = kernel ? null : await start('./target/interop-peer', ['-client-key', publicKey], /\{"backend_url"[^\n]+\}/);
      const config = kernel ? kernel.config : JSON.parse(peer.match[0]);
      // The loopback test proxy multiplexes more than ten scenarios per client.
      const bridge = kernel ? null : await start('./target/release/hey-tunnel', ['--listen', '127.0.0.1:0', '--router-endpoint', config.router_endpoint, '--origin', origin, '--proxy-limits'], /listening on (127\.0\.0\.1:\d+)/);
      bridgePort = Number((kernel ? kernel.address : bridge.match[1]).split(':')[1]);
      bridgeTLS = !!kernel;
      config.bridge_url = origin.replace('https:', 'wss:') + '/tunnel';
      await page.evaluate(async config => { window.live = await window.module.connect(config); }, config);
      const otherTab = await page.context().newPage();
      try {
        await otherTab.goto(origin);
        const denial = await otherTab.evaluate(async config => {
          try { const tunnel = await (await import('/tunnel.js')).connect(config); await tunnel.close(); return ''; }
          catch (error) { return String(error); }
        }, config);
        assert.match(denial, /already connected in another tab/);
      } finally { await otherTab.close(); }
      await page.evaluate(async () => {
        const {Tunnel} = await import('/pkg/hey_tunnel.js');
        const poll = Tunnel.prototype.poll;
        let wakes = 0;
        Tunnel.prototype.poll = function () { wakes++; return poll.call(this); };
        try {
          await new Promise(resolve => setTimeout(resolve, 1250));
          if (wakes) throw new Error(`Idle tunnel woke ${wakes} times before its first deadline`);
        } finally {
          Tunnel.prototype.poll = poll;
          await window.live.close();
        }
      });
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
          const slow = tunnel.request('/slow', {signal: abort.signal}).then(() => false, error => {
            if (error.name !== 'AbortError') throw error;
            return true;
          });
          setTimeout(() => abort.abort(), 100);
          if (!await slow) throw new Error('Abort did not cancel request');
          const oversized = new ReadableStream({pull(controller) { controller.enqueue(new Uint8Array(1024 * 1024)); }});
          await tunnel.request('/echo', {method: 'POST', body: oversized, duplex: 'half'})
            .then(() => { throw new Error('Unbounded upload accepted'); }, error => {
              if (!String(error).includes('16 MiB')) throw error;
            });
          const stalledAbort = new AbortController();
          let canceled = false;
          const stalled = new ReadableStream({cancel() { canceled = true; }});
          const upload = tunnel.request('/echo', {method: 'POST', body: stalled, duplex: 'half', signal: stalledAbort.signal})
            .then(() => false, error => error.name === 'AbortError');
          setTimeout(() => stalledAbort.abort(), 20);
          if (!await upload) throw new Error('Stalled upload did not abort');
          if (!canceled) throw new Error('Aborted upload source was not canceled');
          const head = await tunnel.request('/hello', {method: 'HEAD'});
          if (await head.text() !== '') throw new Error('HEAD returned a body');
          await tunnel.request('http://10.254.254.99/').then(() => { throw new Error('Escaped backend restriction'); }, () => {});
          let closeCanceled = false;
          const pendingBody = new ReadableStream({cancel() { closeCanceled = true; }});
          const pendingUpload = tunnel.request('/echo', {method: 'POST', body: pendingBody, duplex: 'half'})
            .then(() => false, () => true);
          await new Promise(resolve => setTimeout(resolve, 20));
          await tunnel.close();
          if (!await pendingUpload || !closeCanceled) throw new Error('Closing the tunnel did not cancel a pending upload');
          return {text, marker, concurrent: concurrent.length, streamed: chunks.length, streamText: chunks.join('')};
        } catch (error) { console.error(error.stack || String(error)); throw error; }
        finally { await tunnel.close(); }
      }, config);
      assert.equal(result.text, 'hello through WireGuard');
      assert.equal(result.marker, config.marker || 'wireguard-go');
      assert.equal(result.concurrent, 4);
      assert.ok(result.streamed > 1, 'Response should stream before completion');
      assert.equal(result.streamText, 'data: 0\n\ndata: 1\n\ndata: 2\n\n');
      await page.evaluate(async config => {
        const alien = await window.module.createIdentity();
        for (const [settings, key] of [[config, alien.private_key], [{...config, router_public_key: alien.public_key}, window.identity.private_key]]) {
          const abort = new AbortController();
          const timer = setTimeout(() => abort.abort(), 500);
          try {
            const denied = await window.module.connect(settings, key, abort.signal);
            await denied.close();
            throw new Error('Unauthenticated peer connected');
          } catch (error) { if (error.name !== 'AbortError') throw error; }
          finally { clearTimeout(timer); }
        }
        const ipv6 = await window.module.connect({...config, tunnel_address: config.ipv6_tunnel_address || 'fd77::2', backend_url: 'http://[fd77::1]:8080/'}, window.identity.private_key);
        try {
          if (await (await ipv6.request('/hello')).text() !== 'hello through WireGuard') throw new Error('IPv6 failed');
        } finally { await ipv6.close(); }
        await window.module.connect({...config, dns_server: '10.254.254.1', backend_url: 'http://missing.internal/'})
          .then(async tunnel => { await tunnel.close(); throw new Error('Missing DNS name resolved'); }, error => {
            if (!String(error).includes('DNS')) throw error;
          });
        for (const settings of [
          {...config, backend_url: 'https://10.254.254.1:8443/'},
          {...config, dns_server: '10.254.254.1', backend_url: 'https://backend.internal:8443/'},
          {...config, tunnel_address: config.ipv6_tunnel_address || 'fd77::2', dns_server: 'fd77::1', backend_url: 'https://backend.internal:8443/'},
        ]) {
          const secure = await window.module.connect(settings);
          try {
            const data = new Uint8Array(200000).fill(77);
            const echo = new Uint8Array(await (await secure.request('/echo', {method: 'POST', body: data})).arrayBuffer());
            if (echo.length !== data.length || echo.some(byte => byte !== 77)) throw new Error('HTTPS binary request failed');
            const response = await secure.request('/large');
            if ((await response.text()).length !== 2*1024*1024) throw new Error('HTTPS large response failed');
          } finally { await secure.close(); }
        }
        for (const settings of [
          {...config, ca_certificate: '', backend_url: 'https://10.254.254.1:8443/'},
          {...config, dns_server: '10.254.254.1', backend_url: 'https://wrong.internal:8443/'},
          {...config, dns_server: '10.254.254.1', backend_url: 'https://expired.internal:8444/'},
        ]) {
          const secure = await window.module.connect(settings);
          try {
            await secure.request('/hello').then(() => { throw new Error('Invalid TLS certificate accepted'); }, error => {
              if (!String(error).includes('TLS:')) throw error;
            });
          } finally { await secure.close(); }
        }
        window.live = await window.module.connect(config, window.identity.private_key);
        window.pending = window.live.request('/commits', {method: 'POST', body: 'apply once'}).then(() => false, () => true);
        const deadline = Date.now() + 10000;
        while (await (await window.live.request('/commits')).text() !== '1') {
          if (Date.now() > deadline) throw new Error('POST did not reach the backend');
          await new Promise(resolve => setTimeout(resolve, 20));
        }
      }, config);
      for (const socket of upgraded) socket.destroy();
      assert.equal(await page.evaluate(() => window.pending), true, 'Disconnected requests must reject');
      await page.evaluate(async config => {
        const recovered = await window.module.connect(config, window.identity.private_key);
        try {
          if (await (await recovered.request('/hello')).text() !== 'hello through WireGuard') throw new Error('Reconnect failed');
          if (await (await recovered.request('/commits')).text() !== '1') throw new Error('Interrupted POST was replayed');
        } finally { await recovered.close(); }
      }, config);
      await page.reload();
      assert.equal(await page.evaluate(async () => (await (await import('/tunnel.js')).getIdentity()).public_key), publicKey, 'Identity must survive reload');
      if (kernel) {
        await kernel.impair();
        try {
          await page.evaluate(async config => {
            const tunnel = await (await import('/tunnel.js')).connect(config);
            try {
              const body = Uint8Array.from({length: 250000}, (_, i) => i % 251);
              const echo = new Uint8Array(await (await tunnel.request('/echo', {method: 'POST', body})).arrayBuffer());
              if (echo.length !== body.length || !echo.every((byte, i) => byte === body[i])) throw new Error('Lossy VPN corrupted upload');
              const large = await (await tunnel.request('/large')).text();
              if (large.length !== 2*1024*1024 || /[^w]/.test(large)) throw new Error('Lossy VPN corrupted download');
            } finally { await tunnel.close(); }
          }, config);
          const loss = await kernel.exec('tc', '-s', 'qdisc', 'show', 'dev', 'eth0');
          assert.match(loss, /dropped [1-9]\d*/, 'Network impairment must actually drop packets');
          console.log(`${browserType.name()}: kernel VPN survives 2% packet loss, duplication and delay`);
        } finally { await kernel.restore(); }
        await page.evaluate(async config => {
          window.live = await (await import('/tunnel.js')).connect(config);
          await (await window.live.request('/hello')).text();
        }, config);
        await kernel.exec('iptables', '-I', 'FORWARD', '1', '-i', 'wg0', '-j', 'DROP');
        try {
          await page.evaluate(async () => {
            await window.live.request('/hello', {signal: AbortSignal.timeout(1500)}).then(() => { throw new Error('Blocked forwarding still reached backend'); }, error => {
              if (error.name !== 'TimeoutError') throw error;
            });
          });
        } finally { await kernel.exec('iptables', '-D', 'FORWARD', '-i', 'wg0', '-j', 'DROP'); }
        await page.evaluate(async () => {
          try {
            if (await (await window.live.request('/hello')).text() !== 'hello through WireGuard') throw new Error('Forwarding recovery failed');
          } finally { await window.live.close(); }
        });
        console.log(`${browserType.name()}: blocked forwarding fails closed and recovers; interrupted POST applied once`);
        await page.evaluate(async config => {
          window.live = await (await import('/tunnel.js')).connect(config);
          await (await window.live.request('/hello')).text();
        }, config);
        await kernel.revoke();
        try {
          await page.evaluate(async config => {
            try {
              await window.live.request('/hello', {signal: AbortSignal.timeout(1500)}).then(() => { throw new Error('Revoked active peer reached backend'); }, error => {
                if (error.name !== 'TimeoutError') throw error;
              });
            } finally { await window.live.close(); }
            const signal = AbortSignal.timeout(1500);
            try { const tunnel = await (await import('/tunnel.js')).connect(config, undefined, signal); await tunnel.close(); throw new Error('Revoked peer authenticated'); }
            catch (error) { if (error.name !== 'TimeoutError') throw error; }
          }, config);
        } finally { await kernel.enroll(); }
        await page.evaluate(async config => {
          const module = await import('/tunnel.js');
          const tunnel = await module.connect({...config, tunnel_address: '10.77.0.99'});
          try {
            await tunnel.request('/hello', {signal: AbortSignal.timeout(1500)}).then(() => { throw new Error('Router accepted forged source IP'); }, error => {
              if (error.name !== 'TimeoutError') throw error;
            });
          } finally { await tunnel.close(); }
        }, config);
        console.log(`${browserType.name()}: kernel peer revocation and AllowedIPs source checks passed`);
      }
      const standalone = kernel ? null : await start('./target/release/hey-tunnel', ['--listen', '127.0.0.1:0', '--router-endpoint', config.router_endpoint, '--origin', origin, '--tls-cert', certPath, '--tls-key', keyPath], /listening on (127\.0\.0\.1:\d+)/);
      const standaloneAddress = kernel ? kernel.address : standalone.match[1];
      try {
        await page.evaluate(async config => {
          const tunnel = await (await import('/tunnel.js')).connect(config);
          try { if (await (await tunnel.request('/hello')).text() !== 'hello through WireGuard') throw new Error('Standalone WSS failed'); }
          finally { await tunnel.close(); }
        }, {...config, bridge_url: `wss://${standaloneAddress}/tunnel`});
        if (browserType === chromium) {
          console.log('chromium: verifying keepalive and session rekey over 125 seconds');
          await page.evaluate(async config => {
            const tunnel = await (await import('/tunnel.js')).connect(config);
            try {
              await (await tunnel.request('/hello')).text();
              await new Promise(resolve => setTimeout(resolve, 125000));
              await (await tunnel.request('/hello')).text();
              await new Promise(resolve => setTimeout(resolve, 500));
              if (await (await tunnel.request('/hello')).text() !== 'hello through WireGuard') throw new Error('Rekey failed');
            } finally { await tunnel.close(); }
          }, {...config, bridge_url: `wss://${standaloneAddress}/tunnel`});
          assert.ok(connections.at(-1).handshakes >= 2, 'Client must reauthenticate after session age limit');
          assert.ok(connections.at(-1).sessions.size >= 2, 'Client must send encrypted data under a new session');
        }
      } finally { standalone?.child.kill(); }
      console.log(`${browserType.name()}: HTTP/HTTPS, private DNS, certificate rejection, durable identity, WSS, IPv4/IPv6, streaming, wrong keys, cancellation and reconnect passed`);
      if (kernel) {
        console.log(`kernel VPN counters: ${await kernel.exec('wg', 'show', 'wg0', 'transfer')}`);
        await kernel.close(); kernels.delete(kernel);
      }
      peer?.child.kill(); bridge?.child.kill();
    } finally { await browser.close(); }
  }
} finally {
  for (const child of children) child.kill();
  for (const kernel of kernels) await kernel.close();
  for (const socket of upgraded) socket.destroy();
  await new Promise(resolve => server.close(resolve));
  await Promise.all([unlink(keyPath), unlink(certPath)]);
}
