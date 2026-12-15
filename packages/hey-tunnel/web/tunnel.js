import init, {Tunnel, generate_private_key, public_key} from './pkg/hey_tunnel.js';
import {HttpResponse} from './http.js';

export async function createIdentity() {
  await init();
  const private_key = generate_private_key();
  return {private_key, public_key: public_key(private_key)};
}

/** The caller stores its private key locally; never put it in served config. */
export async function connect(config, privateKey) {
  await init();
  const backend = new URL(config.backend_url);
  if (backend.protocol !== 'http:') throw new Error('Backend URL must currently use http: inside WireGuard');
  if (backend.username || backend.password || backend.hash) throw new Error('Invalid backend URL');
  const bridge = new URL(config.bridge_url);
  if (bridge.protocol !== 'wss:' && !(bridge.protocol === 'ws:' && ['localhost', '127.0.0.1', '[::1]'].includes(bridge.hostname))) {
    throw new Error('Use wss: for the public bridge');
  }
  const engine = new Tunnel(privateKey, config.router_public_key, config.tunnel_address, backend.hostname.replace(/^\[|\]$/g, ''));
  const websocket = new WebSocket(bridge);
  websocket.binaryType = 'arraybuffer';
  try {
    await new Promise((resolve, reject) => {
      const timer = setTimeout(() => { websocket.close(); reject(new Error('Bridge connection timed out')); }, 10000);
      websocket.onopen = () => { clearTimeout(timer); resolve(); };
      websocket.onerror = websocket.onclose = () => { clearTimeout(timer); reject(new Error('Bridge connection failed')); };
    });
  } catch (error) { engine.free(); throw error; }

  const requests = new Map();
  let closed = false;
  let timer;
  function close(error = new Error('Tunnel closed')) {
    if (closed) return;
    closed = true;
    clearTimeout(timer);
    for (const request of requests.values()) request.response.fail(error);
    websocket.close();
    engine.free();
  }
  function pump() {
    if (closed) return;
    clearTimeout(timer);
    try {
      engine.poll();
      for (const [id, request] of requests) {
        try {
          if (request.offset < request.bytes.length) {
            request.offset += engine.write(id, request.bytes.subarray(request.offset));
          }
          if (request.response.wantsData) {
            const bytes = engine.read(id);
            if (bytes.length) request.response.push(bytes);
            if (!request.response.done && request.response.wantsData && engine.finished(id)) request.response.end();
          }
        } catch (error) { request.response.fail(error instanceof Error ? error : new Error(String(error))); }
      }
      engine.poll();
      let packet;
      while ((packet = engine.take_packet()) !== undefined) {
        if (websocket.bufferedAmount > 1024 * 1024) throw new Error('Bridge is not accepting traffic');
        websocket.send(packet);
      }
      timer = setTimeout(pump, requests.size ? 20 : 1000);
    } catch (error) { close(error instanceof Error ? error : new Error(String(error))); }
  }
  websocket.onmessage = event => {
    if (closed) return;
    try { engine.receive(new Uint8Array(event.data)); pump(); }
    catch (error) { close(error instanceof Error ? error : new Error(String(error))); }
  };
  websocket.onclose = websocket.onerror = () => close(new Error('Bridge connection lost'));
  pump();

  return {
    close: () => close(),
    async request(path, options = {}) {
      if (closed) throw new Error('Tunnel is closed');
      const url = new URL(path, backend);
      if (url.origin !== backend.origin || url.username || url.password) throw new Error('Request must target the configured backend');
      const request = new Request(url, options);
      request.signal.throwIfAborted();
      const body = new Uint8Array(await request.arrayBuffer());
      if (body.length > 16 * 1024 * 1024) throw new Error('Request body exceeds 16 MiB');
      if (closed) throw new Error('Tunnel is closed');
      request.signal.throwIfAborted();
      const headers = new Headers(request.headers);
      for (const name of ['host', 'connection', 'content-length', 'transfer-encoding', 'accept-encoding', 'upgrade']) headers.delete(name);
      let head = `${request.method} ${url.pathname}${url.search} HTTP/1.1\r\nHost: ${url.host}\r\nConnection: close\r\nAccept-Encoding: identity\r\nContent-Length: ${body.length}\r\n`;
      for (const [name, value] of headers) head += `${name}: ${value}\r\n`;
      const prefix = new TextEncoder().encode(head + '\r\n');
      const bytes = new Uint8Array(prefix.length + body.length);
      bytes.set(prefix); bytes.set(body, prefix.length);
      const id = engine.open(Number(backend.port || 80));
      return new Promise((resolve, reject) => {
        const release = () => {
          clearTimeout(deadline);
          request.signal.removeEventListener('abort', abort);
          requests.delete(id);
          engine.close(id);
        };
        const response = new HttpResponse(request.method, resolve, reject, release);
        const abort = () => response.fail(request.signal.reason);
        const deadline = setTimeout(() => response.fail(new Error('Backend response timed out')), 30000);
        // Once headers arrive, streaming responses may live until canceled.
        response.resolve = value => { clearTimeout(deadline); resolve(value); };
        requests.set(id, {bytes, offset: 0, response});
        request.signal.addEventListener('abort', abort, {once: true});
        pump();
      });
    },
  };
}
