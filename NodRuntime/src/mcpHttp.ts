import { randomUUID, timingSafeEqual } from "node:crypto";
import type { GraphcodeTool } from "./mcp";
import { runGraphcodeTool } from "./mcpServers";

export interface McpEndpoint {
  url: string;
  /** Only the program Nod started is told this. */
  authorization: string;
  stop(): void;
}

/** The graphcode tools as an MCP server on loopback, for an engine that is another process. */
export function serveGraphcodeTools(tools: GraphcodeTool[], onAnswer: (tool: string, input: unknown, text: string) => void = () => {}): McpEndpoint {
  const authorization = `Bearer ${randomUUID()}`;
  const expected = Buffer.from(authorization);
  const server = Bun.serve({
    hostname: "127.0.0.1",
    port: 0,
    idleTimeout: 0,
    async fetch(request) {
      const given = Buffer.from(request.headers.get("authorization") ?? "");
      if (given.length !== expected.length || !timingSafeEqual(given, expected)) return new Response(null, { status: 401 });
      if (request.method !== "POST") return new Response(null, { status: 405 });
      const { id, method, params } = (await request.json()) as { id?: unknown; method: string; params?: any };
      if (id === undefined) return new Response(null, { status: 202 });
      const reply = (result: unknown) => Response.json({ jsonrpc: "2.0", id, result });
      switch (method) {
        case "initialize":
          return reply({ protocolVersion: params.protocolVersion, capabilities: { tools: {} }, serverInfo: { name: "graphcode", version: "1" } });
        case "ping":
          return reply({});
        case "tools/list":
          return reply({
            tools: tools.map(({ name, description, inputSchema, readOnly }) => ({ name, description, inputSchema, annotations: { readOnlyHint: readOnly } })),
          });
        case "tools/call": {
          const tool = tools.find(({ name }) => name === params.name);
          const { text, isError } = tool ? await runGraphcodeTool(tool, params.arguments) : { text: `There is no tool ${params.name}.`, isError: true };
          onAnswer(params.name, params.arguments ?? {}, text);
          return reply({ content: [{ type: "text", text }], isError: isError ?? false });
        }
      }
      return Response.json({ jsonrpc: "2.0", id, error: { code: -32601, message: `no ${method}` } });
    },
  });
  return { url: `http://127.0.0.1:${server.port}/mcp`, authorization, stop: () => void server.stop(true) };
}
