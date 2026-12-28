import init, {Tunnel, generate_private_key, public_key} from './pkg/hey_tunnel.js';
import {HttpResponse} from './http.js';
import {getIdentity, lockIdentity} from './identity.js';
export {getIdentity} from './identity.js';

export async function createIdentity() {
  await init();
  const private_key = generate_private_key();
  return {private_key, public_key: public_key(private_key)};
}

/** Keys stay in browser storage unless the caller supplies its own identity. */
export async function connect(config, privateKey, signal) {
  await init();
  signal?.throwIfAborted();
  privateKey ??= (await getIdentity()).private_key;
  const backend = new URL(config.backend_url);
  if (!['http:', 'https:'].includes(backend.protocol)) throw new Error('Backend URL must use http: or https:');
  if (backend.username || backend.password || backend.hash) throw new Error('Invalid backend URL');
  const bridge = new URL(config.bridge_url);
  if (bridge.protocol !== 'wss:' && !(bridge.protocol === 'ws:' && ['localhost', '127.0.0.1', '[::1]'].includes(bridge.hostname))) {
    throw new Error('Use wss: for the public bridge');
  }
  if (bridge.username || bridge.password || bridge.hash) throw new Error('Invalid bridge URL');
  const unlock = await lockIdentity(privateKey);
  let engine;
  let websocket;
  try {
    const hostname = backend.hostname.replace(/^\[|\]$/g, '');
    engine = new Tunnel(privateKey, config.router_public_key, config.tunnel_address, config.backend_address || hostname, config.dns_server);
    if (backend.protocol === 'https:') engine.configure_tls(hostname, config.ca_certificate || '');
    websocket = new WebSocket(bridge);
    websocket.binaryType = 'arraybuffer';
    await new Promise((resolve, reject) => {
      const finish = error => {
        clearTimeout(timer);
        signal?.removeEventListener('abort', abort);
        if (error) { websocket.close(); reject(error); } else resolve();
      };
      const abort = () => finish(signal.reason);
      const timer = setTimeout(() => finish(new Error('Bridge connection timed out')), 10000);
      signal?.addEventListener('abort', abort, {once: true});
      websocket.onopen = () => finish();
      websocket.onerror = websocket.onclose = () => finish(new Error('Bridge connection failed'));
      if (signal?.aborted) abort();
    });
  } catch (error) { websocket?.close(); engine?.free(); await unlock(); throw error; }

  const requests = new Map();
  const idle = new Map();
  const shutdown = new AbortController();
  let closed = false;
  let established = false;
  let timer;
  let released;
  let resolveReady, rejectReady;
  const ready = new Promise((resolve, reject) => { resolveReady = resolve; rejectReady = reject; });
  const abortConnect = () => close(signal.reason);
  const leave = () => close(new Error('Page left'));
  const connectTimer = setTimeout(() => close(new Error('WireGuard authentication or private DNS lookup timed out')), 15000);
  signal?.addEventListener('abort', abortConnect, {once: true});
  globalThis.addEventListener('pagehide', leave, {once: true});
  function close(error = new Error('Tunnel closed')) {
    if (closed) return released;
    closed = true;
    shutdown.abort(error);
    clearTimeout(timer);
    clearTimeout(connectTimer);
    signal?.removeEventListener('abort', abortConnect);
    globalThis.removeEventListener('pagehide', leave);
    rejectReady(error);
    for (const request of requests.values()) request.response.fail(error);
    idle.clear();
    websocket.close();
    engine.free();
    released = unlock();
    return released;
  }
  function reusable(id, since) {
    try { return performance.now() - since < 15000 && !engine.read(id).length && !engine.finished(id); }
    catch { return false; }
  }
  let scheduled = false;
  function wake() {
    if (closed || scheduled) return;
    scheduled = true;
    queueMicrotask(() => { scheduled = false; pump(); });
  }
  function pump() {
    if (closed) return;
    clearTimeout(timer);
    try {
      engine.poll();
      for (const [id, saved] of idle) {
        if (saved.response.canceled || !reusable(id, saved.since)) { idle.delete(id); engine.close(id); }
      }
      if (!established && engine.ready()) {
        established = true;
        clearTimeout(connectTimer);
        signal?.removeEventListener('abort', abortConnect);
        resolveReady();
      }
      let progress = false;
      for (const [id, request] of requests) {
        try {
          if (request.offset < request.bytes.length) {
            const written = engine.write(id, request.bytes.subarray(request.offset, request.offset + 65536));
            request.offset += written;
            if (written) progress = true;
          }
          if (request.response.wantsData) {
            const bytes = engine.read(id);
            if (bytes.length) {
              request.response.push(bytes);
              if (request.response.wantsData) progress = true;
            }
            if (!request.response.done && request.response.wantsData && engine.finished(id)) request.response.end();
          }
        } catch (error) { request.response.fail(error instanceof Error ? error : new Error(String(error))); }
      }
      let packet;
      while ((packet = engine.take_packet()) !== undefined) {
        if (websocket.bufferedAmount > 1024 * 1024) throw new Error('Bridge is not accepting traffic');
        websocket.send(packet);
      }
      // Drain buffered TLS records while the reader has capacity. Once blocked,
      // only incoming traffic, reader demand or a protocol deadline wakes us.
      if (progress) return wake();
      let delay = engine.next_delay();
      for (const {since} of idle.values()) delay = Math.min(delay, since + 15000 - performance.now());
      timer = setTimeout(pump, Math.ceil(delay));
    } catch (error) { close(error instanceof Error ? error : new Error(String(error))); }
  }
  websocket.onmessage = event => {
    if (closed) return;
    try { engine.receive(new Uint8Array(event.data)); pump(); }
    catch (error) { close(error instanceof Error ? error : new Error(String(error))); }
  };
  websocket.onclose = websocket.onerror = () => close(new Error('Bridge connection lost'));
  if (signal?.aborted) abortConnect(); else pump();
  try { await ready; }
  catch (error) { await released; throw error; }

  return {
    get closed() { return closed; },
    close: () => close(),
    async request(path, options = {}) {
      if (closed) throw new Error('Tunnel is closed');
      const url = new URL(path, backend);
      if (url.origin !== backend.origin || url.username || url.password) throw new Error('Request must target the configured backend');
      const signal = options.signal ? AbortSignal.any([options.signal, shutdown.signal]) : shutdown.signal;
      const request = new Request(url, options);
      signal.throwIfAborted();
      const chunks = [];
      let bodyLength = 0;
      if (request.body) {
        await request.body.pipeTo(new WritableStream({
          write(chunk) {
            if (!(chunk instanceof Uint8Array)) throw new TypeError('Request body must contain bytes');
            bodyLength += chunk.length;
            if (bodyLength > 16 * 1024 * 1024) throw new Error('Request body exceeds 16 MiB');
            chunks.push(chunk.slice());
          },
        }), {signal: signal});
      }
      if (closed) throw new Error('Tunnel is closed');
      signal.throwIfAborted();
      const headers = new Headers(request.headers);
      headers.set('Origin', location.origin);
      for (const name of ['host', 'connection', 'content-length', 'transfer-encoding', 'accept-encoding', 'upgrade']) headers.delete(name);
      let head = `${request.method} ${url.pathname}${url.search} HTTP/1.1\r\nHost: ${url.host}\r\nAccept-Encoding: identity\r\nContent-Length: ${bodyLength}\r\n`;
      for (const [name, value] of headers) head += `${name}: ${value}\r\n`;
      const prefix = new TextEncoder().encode(head + '\r\n');
      const bytes = new Uint8Array(prefix.length + bodyLength);
      bytes.set(prefix);
      let offset = prefix.length;
      for (const chunk of chunks) { bytes.set(chunk, offset); offset += chunk.length; }
      let id;
      for (const [candidate, saved] of idle) {
        idle.delete(candidate);
        if (!saved.response.canceled && reusable(candidate, saved.since)) { id = candidate; break; }
        engine.close(candidate);
      }
      id ??= engine.open(Number(backend.port || (backend.protocol === 'https:' ? 443 : 80)));
      return new Promise((resolve, reject) => {
        const release = (clean = false) => {
          clearTimeout(deadline);
          signal.removeEventListener('abort', abort);
          const sent = requests.get(id)?.offset === bytes.length;
          requests.delete(id);
          const now = performance.now();
          if (clean && sent && !closed && !signal.aborted && idle.size < 2 && reusable(id, now)) idle.set(id, {since: now, response});
          else engine.close(id);
          wake();
        };
        const response = new HttpResponse(request.method, resolve, reject, release, wake);
        const abort = () => response.fail(signal.reason);
        const deadline = setTimeout(() => response.fail(new Error('Backend response timed out')), 30000);
        // Once headers arrive, streaming responses may live until canceled.
        response.resolve = value => { clearTimeout(deadline); resolve(value); };
        requests.set(id, {bytes, offset: 0, response});
        signal.addEventListener('abort', abort, {once: true});
        pump();
      });
    },
  };
}
