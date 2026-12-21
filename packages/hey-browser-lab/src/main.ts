import { mkdir, readFile, rename, writeFile, unlink } from "node:fs/promises";

await mkdir("scratch", {recursive:true, mode:0o700});
process.env.TMPDIR = `${process.cwd()}/scratch`;
const token = (await readFile("token", "utf8")).trim();
if (token.length < 32) throw Error("Browser Lab token is missing; run hey-boss browser-lab setup");
const {startLab} = await import("./server.ts");
const lab = startLab(token);
await writeFile("endpoint.json.new", JSON.stringify({url:lab.server.url.origin, pid:process.pid}), {mode:0o600});
await rename("endpoint.json.new", "endpoint.json");
console.log(`Browser Lab listening on ${lab.server.url.origin}`);
let stopping = false;
async function stop() {
  if (stopping) return;
  stopping = true;
  await lab.close();
  await unlink("endpoint.json").catch(() => {});
  process.exit(0);
}
process.on("SIGINT", stop);
process.on("SIGTERM", stop);
