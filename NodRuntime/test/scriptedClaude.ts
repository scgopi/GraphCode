/** What a scripted model does next: talk, call tools by name, refuse, or break off in the middle. */
export type Step = { say: string } | { call: [tool: string, input: object][] } | { fail: number } | { cut: string };

/** An Anthropic Messages endpoint on loopback, so that the real Claude Code runs with no account, no key and no cost. */
export function scriptedClaude(script: (request: any, index: number) => Step | Promise<Step>) {
  const requests: any[] = [];
  const keys = new Set<string>();
  const server = Bun.serve({
    hostname: "127.0.0.1",
    port: 0,
    idleTimeout: 0,
    async fetch(request) {
      const { pathname } = new URL(request.url);
      keys.add(request.headers.get("x-api-key") ?? request.headers.get("authorization") ?? "none");
      if (pathname !== "/v1/messages") return Response.json({});
      const body: any = await request.json();
      const index = requests.push(body) - 1;
      const step = await script(body, index);
      if ("fail" in step) return Response.json({ type: "error", error: { type: step.fail === 401 ? "authentication_error" : "api_error", message: `refused with ${step.fail}` } }, { status: step.fail });
      const isCut = "cut" in step;
      const blocks: [object, object[]][] =
        isCut ? [[{ type: "text", text: "" }, [{ type: "text_delta", text: step.cut }]]]
        : "say" in step
          ? [[{ type: "text", text: "" }, (step.say.match(/.{1,12}/gs) ?? []).map((text) => ({ type: "text_delta", text }))]]
          : step.call.map(([name, input], i) => [{ type: "tool_use", id: `toolu_${index}_${i}`, name, input: {} }, [{ type: "input_json_delta", partial_json: JSON.stringify(input) }]]);
      const events: any[] = [
        { type: "message_start", message: { id: `msg_${crypto.randomUUID()}`, type: "message", role: "assistant", model: body.model, content: [], stop_reason: null, usage: { input_tokens: 100, output_tokens: 1 } } },
        ...blocks.flatMap(([content_block, deltas], i) => [
          { type: "content_block_start", index: i, content_block },
          ...deltas.map((delta) => ({ type: "content_block_delta", index: i, delta })),
          { type: "content_block_stop", index: i },
        ]),
        { type: "message_delta", delta: { stop_reason: "say" in step ? "end_turn" : "tool_use" }, usage: { output_tokens: 10 } },
        { type: "message_stop" },
      ];
      if (isCut) events.splice(-3);
      return new Response(events.map((event) => `event: ${event.type}\ndata: ${JSON.stringify(event)}\n\n`).join(""), { headers: { "content-type": "text/event-stream" } });
    },
  });
  return { url: `http://127.0.0.1:${server.port}`, requests, keys, stop: () => void server.stop(true) };
}

/** What the human's side of a request says, newest last, without what Claude Code adds. */
export function humanWords(request: any): string[] {
  return request.messages
    .filter(({ role }: any) => role === "user")
    .flatMap(({ content }: any) => (typeof content === "string" ? [content] : content.filter(({ type }: any) => type === "text").map(({ text }: any) => text)))
    .filter((text: string) => !text.startsWith("<system-reminder>"));
}

export function toolAnswers(request: any): string[] {
  return request.messages
    .flatMap(({ content }: any) => (Array.isArray(content) ? content : []))
    .filter(({ type }: any) => type === "tool_result")
    .map(({ content }: any) => (typeof content === "string" ? content : content.map(({ text }: any) => text ?? "").join("")));
}
