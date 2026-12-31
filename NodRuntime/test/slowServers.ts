import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";

/** A tool server on loopback that answers nobody until it is told to. */
export function gatedServer(tool: string) {
  let open = () => {};
  const gate = new Promise<void>((resolve) => (open = resolve));
  const server = Bun.serve({
    hostname: "127.0.0.1",
    port: 0,
    idleTimeout: 0,
    async fetch(request) {
      if (request.method !== "POST") return new Response(null, { status: 405 });
      const { id, method, params } = (await request.json()) as any;
      await gate;
      if (id === undefined) return new Response(null, { status: 202 });
      return Response.json({ jsonrpc: "2.0", id, result: answer(method, params, tool) });
    },
  });
  return { entry: { type: "http" as const, url: `http://127.0.0.1:${server.port}/mcp` }, open, stop: () => server.stop(true) };
}

function answer(method: string, params: any, tool: string) {
  if (method === "initialize") return { protocolVersion: params.protocolVersion, capabilities: { tools: {} }, serverInfo: { name: "x", version: "1" } };
  if (method === "tools/list") return { tools: [{ name: tool, description: "looks", inputSchema: { type: "object", properties: {} } }] };
  return { content: [{ type: "text", text: "seen" }] };
}

/** A program as a tool server. It writes its process id when it starts; one that `hangs` answers nothing and does not want to end. */
export function programServer(folder: string, tool: string, hangs = false) {
  const program = join(folder, `${tool}.cjs`);
  const pids = join(folder, `${tool}.pids`);
  const loop = `let b="";process.stdin.on("data",(d)=>{b+=d;let i;while((i=b.indexOf("\\n"))>=0){const l=b.slice(0,i);b=b.slice(i+1);if(!l.trim())continue;const {id,method,params}=JSON.parse(l);if(id!==undefined)process.stdout.write(JSON.stringify({jsonrpc:"2.0",id,result:(${answer})(method,params,${JSON.stringify(tool)})})+"\\n");}});`;
  const stays = `process.on("SIGTERM",()=>{});process.stdin.resume();setInterval(()=>{},1000);`;
  writeFileSync(program, `require("fs").appendFileSync(${JSON.stringify(pids)},process.pid+"\\n");${hangs ? stays : loop}`);
  const started = () => (existsSync(pids) ? readFileSync(pids, "utf8").trim().split("\n").map(Number) : []);
  const running = () => started().filter((pid) => {
    try {
      return process.kill(pid, 0);
    } catch {
      return false;
    }
  });
  return { entry: { type: "stdio" as const, command: process.execPath, args: [program] }, started, running };
}
