const decoder = new TextDecoder('iso-8859-1');

// Incremental HTTP/1 response parsing; TCP and WireGuard provide transport.
export class HttpResponse {
  constructor(method, resolve, reject, release, resume) {
    this.method = method;
    this.resolve = resolve;
    this.reject = reject;
    this.release = release;
    this.resume = resume;
    this.buffer = new Uint8Array();
    this.state = 'headers';
    this.remaining = 0;
    this.done = false;
  }

  get wantsData() {
    return !this.done && (!this.controller || this.controller.desiredSize > 0);
  }

  push(bytes) {
    const buffer = new Uint8Array(this.buffer.length + bytes.length);
    buffer.set(this.buffer);
    buffer.set(bytes, this.buffer.length);
    this.buffer = buffer;
    this.parse();
  }

  line() {
    for (let i = 0; i + 1 < this.buffer.length; i++) {
      if (this.buffer[i] === 13 && this.buffer[i + 1] === 10) {
        const line = decoder.decode(this.buffer.subarray(0, i));
        this.buffer = this.buffer.slice(i + 2);
        return line;
      }
    }
    if (this.buffer.length > 65536) throw new Error('HTTP line too long');
    return null;
  }

  parse() {
    if (this.parsing) return;
    this.parsing = true;
    try { this.drain(); }
    finally { this.parsing = false; }
  }

  drain() {
    while (!this.done) {
      if (this.state === 'headers') {
        const text = decoder.decode(this.buffer);
        const end = text.indexOf('\r\n\r\n');
        if (end < 0) {
          if (this.buffer.length > 65536) throw new Error('HTTP headers too large');
          return;
        }
        if (end > 65536) throw new Error('HTTP headers too large');
        const lines = text.slice(0, end).split('\r\n');
        const status = /^HTTP\/1\.[01] (\d{3})(?: (.*))?$/.exec(lines.shift());
        if (!status) throw new Error('Invalid HTTP status');
        const code = Number(status[1]);
        this.buffer = this.buffer.slice(end + 4);
        if (code >= 100 && code < 200 && code !== 101) continue;
        if (code < 200 || code > 599) throw new Error('Unsupported HTTP status');
        const headers = new Headers();
        for (const line of lines) {
          const colon = line.indexOf(':');
          if (colon <= 0 || /^[ \t]/.test(line)) throw new Error('Invalid HTTP header');
          headers.append(line.slice(0, colon), line.slice(colon + 1).trim());
        }
        const transfer = headers.get('transfer-encoding');
        const length = headers.get('content-length');
        if (transfer && (transfer.toLowerCase() !== 'chunked' || length !== null)) throw new Error('Ambiguous HTTP framing');
        if (length !== null && (!/^\d+$/.test(length) || !Number.isSafeInteger(Number(length)))) throw new Error('Invalid Content-Length');
        const encoding = headers.get('content-encoding');
        if (encoding && encoding.toLowerCase() !== 'identity') throw new Error('Backend ignored Accept-Encoding: identity');
        const noBody = this.method === 'HEAD' || [204, 205, 304].includes(code);
        this.persistent = text.startsWith('HTTP/1.1 ') &&
          !(headers.get('connection') || '').toLowerCase().split(',').some(token => token.trim() === 'close') &&
          (!noBody || !transfer && (this.method === 'HEAD' || code === 304 || !Number(length)));
        this.state = transfer ? 'chunk-size' : length !== null ? 'length' : 'eof';
        this.remaining = Number(length);
        const stream = noBody ? null : new ReadableStream({
          start: controller => { this.controller = controller; },
          pull: () => {
            if (this.parsing) return;
            try {
              this.parse();
              if (this.wantsData) this.resume?.();
            } catch (error) { this.fail(error); }
          },
          cancel: () => { this.canceled = true; if(this.done)return;this.done = true; this.release(); },
        }, {highWaterMark: 65536, size: chunk => chunk.byteLength});
        headers.delete('transfer-encoding');
        headers.delete('connection');
        this.resolve(new Response(stream, {status: code, statusText: status[2] || '', headers}));
        if (noBody) { this.finish(); return; }
      } else if (this.state === 'chunk-size') {
        const line = this.line();
        if (line === null) return;
        const size = line.split(';', 1)[0];
        if (!/^[0-9a-f]+$/i.test(size)) throw new Error('Invalid HTTP chunk size');
        this.remaining = Number.parseInt(size, 16);
        if (!Number.isSafeInteger(this.remaining)) throw new Error('HTTP chunk too large');
        this.state = this.remaining ? 'chunk' : 'trailers';
      } else if (this.state === 'chunk-end') {
        if (this.buffer.length < 2) return;
        if (this.buffer[0] !== 13 || this.buffer[1] !== 10) throw new Error('Invalid HTTP chunk ending');
        this.buffer = this.buffer.slice(2);
        this.state = 'chunk-size';
      } else if (this.state === 'trailers') {
        const line = this.line();
        if (line === null) return;
        if (!line) this.finish();
        else {
          const colon = line.indexOf(':');
          if (colon <= 0 || /^[ \t]/.test(line) || /^(content-length|transfer-encoding|connection|upgrade)$/i.test(line.slice(0, colon)))
            throw new Error('Invalid HTTP trailer');
          new Headers([[line.slice(0, colon), line.slice(colon + 1).trim()]]);
        }
      } else {
        if (this.state !== 'eof' && this.remaining === 0) {
          if (this.state === 'length') this.finish();
          else this.state = 'chunk-end';
          continue;
        }
        if (!this.wantsData || !this.buffer.length) return;
        const count = this.state === 'eof' ? this.buffer.length : Math.min(this.remaining, this.buffer.length);
        this.controller.enqueue(this.buffer.slice(0, count));
        this.buffer = this.buffer.slice(count);
        if (this.state !== 'eof') this.remaining -= count;
      }
    }
  }

  end() {
    this.parse();
    if (this.done) return;
    if (this.state === 'eof' && !this.buffer.length) this.finish();
    else throw new Error('Backend closed an incomplete HTTP response');
  }

  finish() {
    if (this.done) return;
    this.done = true;
    this.controller?.close();
    this.release(this.persistent && this.state !== 'eof' && this.buffer.length === 0);
  }

  fail(error) {
    if (this.done) return;
    this.done = true;
    this.reject(error);
    this.controller?.error(error);
    this.release();
  }
}
