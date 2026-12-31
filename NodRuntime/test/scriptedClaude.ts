/** What a scripted model does next: talk, call tools by name, refuse, or break off in the middle. */
export type Step = ({ say: string } | { call: [tool: string, input: object][] } | { fail: number; because?: string } | { cut: string }) & { tokens?: Partial<Tokens>; /** The model that answers in place of the one asked for. */ as?: string };

interface Tokens {
  input: number;
  cacheRead: number;
  cacheWrite: number;
  output: number;
}

/** Dollars for a million tokens, from Anthropic's list; Haiku 5.5 costs five times as much for a prompt over 100,000 tokens. */
const prices: [RegExp, Tokens][] = [
  [/haiku-4-5/, { input: 1, cacheRead: 0.1, cacheWrite: 1.25, output: 5 }],
  // For a prompt of at most 100,000 tokens.
  [/haiku-5-5/, { input: 0.1, cacheRead: 0.01, cacheWrite: 0.125, output: 0.5 }],
  [/sonnet-5-[56]/, { input: 2, cacheRead: 0.1, cacheWrite: 2.5, output: 10 }],
  [/fable-5-2/, { input: 8, cacheRead: 0.2, cacheWrite: 10, output: 40 }],
  // The judge of Claude Code.
  [/sonnet-5$/, { input: 2, cacheRead: 0.2, cacheWrite: 2.5, output: 10 }],
  [/opus-5-[56]/, { input: 4, cacheRead: 0.2, cacheWrite: 5, output: 20 }],
];

/** An Anthropic Messages endpoint on loopback, so that the real Claude Code runs with no account, no key and no cost. */
export function scriptedClaude(script: (request: any, index: number) => Step | Promise<Step>) {
  const requests: any[] = [];
  const keys = new Set<string>();
  let billed = 0;
  const server = Bun.serve({
    hostname: "127.0.0.1",
    port: 0,
    idleTimeout: 0,
    async fetch(request) {
      const { pathname } = new URL(request.url);
      keys.add(request.headers.get("x-api-key") ?? request.headers.get("authorization") ?? "none");
      if (pathname !== "/v1/messages") return Response.json({});
      const body: any = await request.json();
      // Claude Code tries a model it does not list with one token before it changes to it.
      if (body.max_tokens === 1) return Response.json({ id: "msg_check", type: "message", role: "assistant", model: body.model, content: [], stop_reason: "max_tokens", usage: { input_tokens: 1, output_tokens: 1 } });
      const index = requests.push(body) - 1;
      const step = await script(body, index);
      if ("fail" in step) return Response.json({ type: "error", error: { type: step.fail === 401 ? "authentication_error" : step.fail === 400 ? "invalid_request_error" : "api_error", message: step.because ?? `refused with ${step.fail}` } }, { status: step.fail });
      const isCut = "cut" in step;
      const tokens: Tokens = { input: 100, cacheRead: 0, cacheWrite: 0, output: 10, ...step.tokens };
      const price = prices.find(([model]) => model.test(body.model))?.[1];
      if (!price) throw new Error(`no price for ${body.model}`);
      const rate = /haiku-5-5/.test(body.model) && tokens.input + tokens.cacheRead + tokens.cacheWrite > 100_000 ? 5 : 1;
      for (const kind of Object.keys(price) as (keyof Tokens)[]) billed += (tokens[kind] * price[kind] * rate) / 1_000_000;
      // Claude Code's own judge asks for its answer in one piece.
      if (!body.stream) {
        const said = "say" in step ? step.say : "";
        const stop = (body.stop_sequences ?? []).find((word: string) => said.includes(word)) ?? null;
        return Response.json({ id: `msg_${crypto.randomUUID()}`, type: "message", role: "assistant", model: body.model, content: [{ type: "text", text: stop ? said.slice(0, said.indexOf(stop)) : said }], stop_reason: stop ? "stop_sequence" : "end_turn", stop_sequence: stop, usage: { input_tokens: tokens.input, output_tokens: tokens.output, cache_read_input_tokens: tokens.cacheRead, cache_creation_input_tokens: tokens.cacheWrite } });
      }
      const blocks: [object, object[]][] =
        isCut ? [[{ type: "text", text: "" }, [{ type: "text_delta", text: step.cut }]]]
        : "say" in step
          ? [[{ type: "text", text: "" }, (step.say.match(/.{1,12}/gs) ?? []).map((text) => ({ type: "text_delta", text }))]]
          : step.call.map(([name, input], i) => [{ type: "tool_use", id: `toolu_${index}_${i}`, name, input: {} }, [{ type: "input_json_delta", partial_json: JSON.stringify(input) }]]);
      const events: any[] = [
        { type: "message_start", message: { id: `msg_${crypto.randomUUID()}`, type: "message", role: "assistant", model: step.as ?? body.model, content: [], stop_reason: null, usage: { input_tokens: tokens.input, cache_read_input_tokens: tokens.cacheRead, cache_creation_input_tokens: tokens.cacheWrite, output_tokens: 1 } } },
        ...blocks.flatMap(([content_block, deltas], i) => [
          { type: "content_block_start", index: i, content_block },
          ...deltas.map((delta) => ({ type: "content_block_delta", index: i, delta })),
          { type: "content_block_stop", index: i },
        ]),
        { type: "message_delta", delta: { stop_reason: "say" in step ? "end_turn" : "tool_use" }, usage: { output_tokens: tokens.output } },
        { type: "message_stop" },
      ];
      if (isCut) events.splice(-3);
      return new Response(events.map((event) => `event: ${event.type}\ndata: ${JSON.stringify(event)}\n\n`).join(""), { headers: { "content-type": "text/event-stream" } });
    },
  });
  return { url: `http://127.0.0.1:${server.port}`, requests, keys, billed: () => billed, stop: () => void server.stop(true) };
}

/** Whether Claude Code asks its own judge about a step, and not the chat's model. */
export const isJudge = ({ stream, tools }: any): boolean => !stream && !tools?.length;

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
