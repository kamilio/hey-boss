import { randomUUID, timingSafeEqual } from "node:crypto";
import { connect, type Socket } from "node:net";
import { LabBackend, labEngines, type LabPage } from "./backend.ts";
import { BrowserError, type Command } from "./protocol.ts";
import playwright from "playwright-core/package.json";

const MAX_MESSAGE = 4 * 1024 * 1024;
const reads = new Set(["tabs", "viewport", "screenshot", "snapshot", "accessibility-snapshot", "selection", "video-status"]);
type Session = { id: string; page: LabPage; created: number; used: number; owner?: string; controlUntil: number; queue: Promise<unknown>; closing: boolean };
type Connection = { socket: Socket; session: Session; pending: Buffer; closed: boolean; used: number };

export function startLab(token: string, port = 0) {
  const backend = new LabBackend();
  const sessions = new Map<string, Session>();
  let opening = 0, stopping = false;
  function session(id: string) {
    const found = sessions.get(id);
    if (!found || found.closing) throw new BrowserError("Browser session is closed", 404);
    if (found.owner && found.controlUntil < Date.now()) {
      found.owner = undefined;
      found.page.setManualControl(false);
      void found.page.cancelInput();
    }
    return found;
  }
  async function close(found: Session) {
    found.closing = true;
    await found.queue.catch(() => {});
    await found.page.close();
    sessions.delete(found.id);
  }
  function serialize<T>(found: Session, action: () => Promise<T>): Promise<T> {
    const result = found.queue.catch(() => {}).then(() => {
      if (found.closing) throw new BrowserError("Session is closing", 409);
      return action();
    });
    found.queue = result;
    return result;
  }
  async function info(found: Session) {
    const state = await found.page.execute({ command: "tabs" }) as {title: string; url: string; tabs: unknown[]};
    return {id: found.id, engine: found.page.automation.engine, profile: found.page.profile, version: found.page.automation.version,
      createdAt: found.created, title: state.title, url: state.url, tabCount: state.tabs.length,
      paused: Boolean(found.owner), closing: found.closing, connections: found.page.automation.connections.size};
  }
  function automation(found: Session) {
    if (found.owner) throw new BrowserError("Release manual control before connecting a test", 409);
    return found.page.automation;
  }
  function connection(found: Session) {
    const target = automation(found);
    if (target.connections.size >= 8) throw new BrowserError("Session already has eight test connections", 429);
    const socket = connect(target.socketPath);
    const state: Connection = {socket, session: found, pending: Buffer.alloc(0), closed: false, used: Date.now()};
    target.connections.add(socket);
    socket.once("close", () => { target.connections.delete(socket); found.used = Date.now(); state.closed = true; });
    socket.on("error", () => {});
    socket.setTimeout(10_000, () => socket.destroy());
    socket.once("connect", () => socket.setTimeout(0));
    return state;
  }
  function incoming(state: Connection, chunk: Buffer, deliver: (message: string) => void) {
    state.pending = Buffer.concat([state.pending, chunk]);
    let end;
    while ((end = state.pending.indexOf(0)) !== -1) {
      if (end > MAX_MESSAGE) return state.socket.destroy();
      const message = state.pending.subarray(0, end).toString("utf8");
      state.pending = state.pending.subarray(end + 1);
      deliver(message);
    }
    if (state.pending.length > MAX_MESSAGE) state.socket.destroy();
  }
  function outgoing(state: Connection, message: string) {
    automation(session(state.session.id));
    if (state.closed || message.includes("\0") || Buffer.byteLength(message) + state.socket.writableLength > MAX_MESSAGE)
      throw new BrowserError("Playwright connection closed or input limit exceeded", 409);
    state.used = Date.now();
    state.socket.write(message + "\0");
  }
  const server = Bun.serve<Connection>({
    hostname: "127.0.0.1", port, maxRequestBodySize: MAX_MESSAGE, idleTimeout: 60,
    async fetch(request, server) {
      try {
        const supplied = Buffer.from(request.headers.get("authorization") ?? "");
        const expected = Buffer.from(`Bearer ${token}`);
        if (supplied.length !== expected.length || !timingSafeEqual(supplied, expected))
          throw new BrowserError("Browser Lab authentication required", 401);
        const url = new URL(request.url);
        if (request.headers.has("origin") && request.headers.get("origin") !== url.origin)
          throw new BrowserError("Cross-origin Browser Lab request rejected", 403);
        if (stopping) throw new BrowserError("Browser Lab is stopping", 503);
        const path = url.pathname.replace(/^\/browser\/api/, "");
        const method = request.method;
        if (path === "/health" && method === "GET") return Response.json({ok:true, pid:process.pid, build:process.env.HEY_BROWSER_LAB_BUILD, version:playwright.version, engines:labEngines});
        if (path === "/sessions" && method === "GET") {
          const list = await Promise.all([...sessions.values()].map(async found => {
            try { session(found.id); return await info(found); }
            catch { return {id: found.id, engine: found.page.automation.engine, profile: found.page.profile, unavailable: true, closing: found.closing}; }
          }));
          return Response.json({sessions:list, browserLab:true, engines:labEngines, playwrightVersion:playwright.version});
        }
        if (path === "/sessions" && method === "POST") {
          if (sessions.size + opening >= 16) throw new BrowserError("Browser Lab already has sixteen sessions", 429);
          const body = await request.json();
          if (!body || typeof body !== "object" || Array.isArray(body)) throw new BrowserError("Expected session options");
          opening++;
          try {
            const page = await backend.open({engine: body.engine, profile: body.profile}) as LabPage;
            const found: Session = {id:randomUUID(),page,created:Date.now(),used:Date.now(),controlUntil:0,queue:Promise.resolve(),closing:false};
            sessions.set(found.id, found);
            return Response.json(await info(found), {status:201});
          } finally { opening--; }
        }
        const match = /^\/sessions\/([a-f0-9-]{36})(?:\/(commands|control|automation|playwright))?$/.exec(path);
        if (match) {
          const found = session(match[1]);
          if (!match[2] && method === "DELETE") { await close(found); return Response.json({closed:true}); }
          if (match[2] === "automation" && method === "GET") {
            const {engine,version,playwrightVersion} = automation(found);
            return Response.json({engine,profile:found.page.profile,version,playwrightVersion,wsEndpoint:`ws://${server.hostname}:${server.port}/browser/api/sessions/${found.id}/playwright`});
          }
          if (match[2] === "playwright" && method === "GET") {
            const state = connection(found);
            if (server.upgrade(request, {data:state})) return;
            state.socket.destroy();
            throw new BrowserError("WebSocket upgrade required", 426);
          }
          const controller = request.headers.get("x-browser-controller") ?? "";
          if (match[2] === "control" && method === "POST") {
            const body = await request.json();
            if (!controller || controller.length > 100 || typeof body?.paused !== "boolean") throw new BrowserError("Manual control requires a controller and paused flag");
            if (found.owner && found.owner !== controller) throw new BrowserError("Another viewer has manual control", 409);
            const changed = Boolean(found.owner) !== body.paused;
            found.owner = body.paused ? controller : undefined;
            found.controlUntil = Date.now() + 30_000;
            if (changed) {
              await found.page.cancelInput();
              await found.queue.catch(() => {});
              found.page.setManualControl(Boolean(found.owner));
            }
            return Response.json({...await info(found), controlledByYou: found.owner === controller});
          }
          if (match[2] === "commands" && method === "POST") {
            const body = await request.json() as Command;
            if (!body || typeof body.command !== "string") throw new BrowserError("Expected browser command");
            if (!reads.has(body.command)) {
              if (!found.owner || found.owner !== controller) throw new BrowserError("Take manual control before sending input", 409);
              found.controlUntil = Date.now() + 30_000;
              found.used = Date.now();
            }
            const owner = found.owner;
            const result = await serialize(found, () => found.page.execute(body, () => {
              if (found.closing || (!reads.has(body.command) && (found.owner !== owner || found.controlUntil < Date.now())))
                throw new BrowserError("Manual control changed; input canceled", 409);
            }));
            return Response.json(result);
          }
        }
        throw new BrowserError("Unknown Browser Lab endpoint", 404);
      } catch (error) {
        return Response.json({error:error instanceof Error ? error.message : String(error)}, {status:error instanceof BrowserError ? error.status : 500});
      }
    },
    websocket: {
      maxPayloadLength:MAX_MESSAGE, backpressureLimit:MAX_MESSAGE, closeOnBackpressureLimit:true,
      open(ws) {
        ws.data.socket.on("data", chunk => incoming(ws.data, Buffer.from(chunk), message => { if (ws.send(message) < 0) ws.data.socket.pause(); }));
        ws.data.socket.once("close", () => ws.close(1001,"Browser connection closed"));
      },
      message(ws, message) { try { outgoing(ws.data, typeof message === "string" ? message : message.toString()); } catch { ws.close(1008,"Browser control changed"); ws.data.socket.destroy(); } },
      drain(ws) { ws.data.socket.resume(); },
      close(ws) { ws.data.socket.destroy(); },
    },
  });
  const timer = setInterval(() => {
    for (const found of sessions.values()) {
      if (!found.closing) session(found.id);
      if (!found.page.automation.connections.size && !found.owner && Date.now()-found.used > 30*60_000)
        void close(found).catch(() => {});
    }
  }, 10_000);
  return {server, async close() {
    stopping = true;
    clearInterval(timer);
    server.stop(true);
    await backend.close();
  }};
}
