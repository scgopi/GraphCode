/** What a scripted model does next: talk, or run JavaScript with Codex's tools. */
export type Step = { say: string } | { run: string } | { call: string; namespace?: string; with: object } | { fail: number } | { full: true };

/** What Codex's reviewer answers. */
export const review = (outcome: "allow" | "deny", rationale = `It says ${outcome}.`): Step => ({ say: JSON.stringify({ outcome, risk_level: outcome === "deny" ? "high" : "low", user_authorization: "medium", rationale }) });

/**
 * One step after the other. Codex drops an answer when a note comes while it is written, and asks anew: that
 * step comes again. When only Nod's note about a yes comes after the last words of a turn, the turn has no next step.
 */
export function inOrder(steps: Step[]) {
  let next = 0;
  let last: Step | undefined;
  let isKept = (_: any) => true;
  return (request: any, index: number): Step => {
    if (!isKept(request)) next--;
    else if (last && "say" in last && endsWithNote(request)) return last;
    const step = steps[next++] ?? { say: "done" };
    last = step;
    if ("run" in step || "call" in step) isKept = ({ input }) => input.some(({ call_id }: any) => call_id === `call${index}`);
    else if ("say" in step) isKept = ({ input }) => input.some(({ role, content }: any) => role === "assistant" && content.some(({ text }: any) => text === step.say));
    else isKept = () => true;
    return step;
  };
}

function endsWithNote({ input }: any): boolean {
  const { role, content } = input.at(-1);
  const text = role === "user" ? content.map(({ text }: any) => text ?? "").join("") : "";
  return /^\[graphcode\] The human was asked about this and allowed it: [^\n]*$/.test(text);
}

/** An OpenAI Responses endpoint on loopback, so that the real Codex runs with no account and no cost. */
export function scriptedModel(script: (request: any, index: number) => Step | Promise<Step>, judge?: (request: any, index: number) => Step) {
  const requests: any[] = [];
  const reviews: any[] = [];
  const server = Bun.serve({
    hostname: "127.0.0.1",
    port: 0,
    idleTimeout: 0,
    async fetch(request) {
      const { pathname } = new URL(request.url);
      if (pathname.endsWith("/models")) return Response.json({ models: [], data: [] });
      if (!pathname.endsWith("/responses")) return new Response(null, { status: 404 });
      const bytes = new Uint8Array(await request.arrayBuffer());
      const body = JSON.parse(new TextDecoder().decode(request.headers.get("content-encoding") === "zstd" ? Bun.zstdDecompressSync(bytes) : bytes));
      const isReview = request.headers.get("x-openai-subagent") === "guardian";
      const index = isReview ? 1000 + reviews.push(body) - 1 : requests.push(body) - 1;
      const step = isReview ? (judge?.(body, index - 1000) ?? { fail: 500 }) : await script(body, index);
      if ("fail" in step) return Response.json({ error: { message: `refused with ${step.fail}` } }, { status: step.fail });
      if ("full" in step) {
        const failed = { type: "response.failed", response: { id: `r${index}`, status: "failed", error: { code: "context_length_exceeded", message: "Your input exceeds the context window of this model." } } };
        return new Response(`event: ${failed.type}\ndata: ${JSON.stringify(failed)}\n\n`, { headers: { "content-type": "text/event-stream" } });
      }
      return new Response(events(step, index), { headers: { "content-type": "text/event-stream" } });
    },
  });
  return { url: `http://127.0.0.1:${server.port}/v1`, requests, reviews, stop: () => void server.stop(true) };
}

function events(step: Exclude<Step, { fail: number } | { full: true }>, index: number): string {
  const id = `r${index}`;
  const said: Record<string, unknown>[] = [{ type: "response.created", response: { id } }];
  let item: Record<string, unknown>;
  if ("say" in step) {
    item = { type: "message", role: "assistant", id: `m${index}`, content: [{ type: "output_text", text: step.say }] };
    said.push({ type: "response.output_item.added", output_index: 0, item: { ...item, content: [] } });
    for (const delta of step.say.match(/.{1,12}/gs) ?? []) said.push({ type: "response.output_text.delta", item_id: item.id, output_index: 0, content_index: 0, delta });
  } else if ("call" in step) item = { type: "function_call", id: `c${index}`, call_id: `call${index}`, name: step.call, ...(step.namespace ? { namespace: step.namespace } : {}), arguments: JSON.stringify(step.with) };
  else item = { type: "custom_tool_call", id: `c${index}`, call_id: `call${index}`, name: "exec", input: step.run };
  said.push({ type: "response.output_item.done", output_index: 0, item });
  const usage = { input_tokens: 100, input_tokens_details: { cached_tokens: 0 }, output_tokens: 10, output_tokens_details: { reasoning_tokens: 0 }, total_tokens: 110 };
  said.push({ type: "response.completed", response: { id, usage } });
  return said.map((event) => `event: ${event.type}\ndata: ${JSON.stringify(event)}\n\n`).join("");
}

/** What the human's side of a request says, newest last. */
export function humanWords(request: any): string[] {
  return request.input
    .filter(({ role }: any) => role === "user")
    .map(({ content }: any) => content.map(({ text }: any) => text ?? "").join(""))
    .filter((text: string) => !text.startsWith("<environment_context"));
}
