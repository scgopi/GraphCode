import { randomUUID, timingSafeEqual } from "node:crypto";

type Params = Record<string, any>;

export interface GatedCall {
  conversation: string;
  id: string;
  tool: string;
  args: Params;
}

/** `undefined` lets the call through to Antigravity's own question, which Nod answers as well. */
export type Refusal = string | undefined;

export interface GateListener {
  /** Antigravity is about to ask its model. */
  thinks(conversation: string): void;
  tool(call: GatedCall): Promise<Refusal>;
}

export interface Gate {
  environment: Record<string, string>;
  stop(): void;
}

/** Where the hook in Antigravity waits for Nod before every tool. */
export function openGate(listener: GateListener): Gate {
  const key = randomUUID();
  const expected = Buffer.from(key);
  const server = Bun.serve({
    hostname: "127.0.0.1",
    port: 0,
    idleTimeout: 0,
    async fetch(request) {
      const given = Buffer.from(request.headers.get("authorization") ?? "");
      if (given.length !== expected.length || !timingSafeEqual(given, expected)) return new Response(null, { status: 401 });
      const { hookEventName, conversationId, toolCall } = (await request.json()) as Params;
      if (hookEventName === "PreInvocation") {
        listener.thinks(conversationId);
        return Response.json({});
      }
      if (hookEventName !== "PreToolUse" || typeof toolCall?.name !== "string") return new Response(null, { status: 400 });
      const refusal = await listener.tool({ conversation: conversationId, id: toolCall.id, tool: toolCall.name, args: toolCall.args ?? {} });
      return Response.json(refusal === undefined ? {} : { decision: "deny", reason: refusal });
    },
  });
  return { environment: { NOD_GATE_URL: `http://127.0.0.1:${server.port}/`, NOD_GATE_KEY: key }, stop: () => void server.stop(true) };
}
