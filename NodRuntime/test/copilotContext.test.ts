import { afterEach, expect, setDefaultTimeout, test } from "bun:test";
import { mkdirSync, rmSync } from "node:fs";
import { join } from "node:path";
import { CopilotClient, RuntimeConnection } from "@microsoft/copilot-sdk";
import { CopilotEngine } from "../src/copilotEngine";
import type { NodContext } from "../src/protocol";
import type { RuntimeOptions } from "../src/runtime";
import { chat, folder } from "./engineChat";
import { humanWords, withoutKeychain } from "./scriptedCopilot";

setDefaultTimeout(120_000);

const ends: (() => unknown)[] = [];
afterEach(async () => {
  for (const end of ends.splice(0).reverse()) await end();
});

const prices = (max_prompt_tokens: number | undefined, long?: number) => ({
  billing: { is_premium: true, multiplier: 1, token_prices: { batch_size: 1_000_000, default: { input_price: 2, output_price: 8, cache_price: 1, max_prompt_tokens }, ...(long ? { long_context: { input_price: 4, output_price: 12, cache_price: 2, max_prompt_tokens: long } } : {}) } },
});
const model = (id: string, more: object) => ({
  id, name: id, object: "model", vendor: "OpenAI", version: id, preview: false, model_picker_enabled: true, policy: { state: "enabled", terms: "" }, supported_endpoints: ["/chat/completions"],
  capabilities: { type: "chat", family: id, object: "model_capabilities", tokenizer: "o200k_base", limits: { max_context_window_tokens: 1_000_000, max_output_tokens: 16_000, max_prompt_tokens: 936_000 }, supports: { streaming: true, tool_calls: true, reasoning_effort: ["low", "medium", "high"] } },
  ...more,
});
const models = [model("two", prices(40_000, 936_000)), model("other", prices(60_000, 936_000)), model("one", prices(50_000)), model("silent", {})];

/** Copilot's own program with a made-up account whose models come in two sizes, all on loopback. */
function account(refuses: (request: any) => string | undefined = () => undefined, calls: (request: any) => [string, object] | undefined = () => undefined) {
  const home = folder("nod-tiers-");
  mkdirSync(join(home, "temp"));
  const requests: any[] = [];
  const server = Bun.serve({
    hostname: "127.0.0.1",
    port: 0,
    idleTimeout: 0,
    async fetch(request): Promise<Response> {
      const { pathname } = new URL(request.url);
      const list = { object: "list", data: models };
      if (pathname.endsWith("/meta")) return Response.json({ models: list });
      if (pathname.endsWith("/models")) return Response.json(list);
      if (pathname.endsWith("/copilot_internal/user")) return Response.json({ login: "nobody", copilot_plan: "individual", chat_enabled: true, endpoints: { api: address } });
      if (!pathname.includes("completions")) return Response.json({});
      const body: any = await request.json();
      requests.push(body);
      const [name, input] = calls(body) ?? [];
      const refusal = refuses(body);
      if (refusal) return Response.json({ error: { message: refusal, type: "invalid_request_error" } }, { status: 400 });
      const usage = { prompt_tokens: 10, completion_tokens: 5, total_tokens: 15 };
      const base = { id: "c", created: 1, model: body.model };
      const message = name ? { role: "assistant", content: "", tool_calls: [{ index: 0, id: "call_1", type: "function", function: { name, arguments: JSON.stringify(input) } }] } : { role: "assistant", content: "ok" };
      const end = name ? "tool_calls" : "stop";
      if (!body.stream) return Response.json({ ...base, object: "chat.completion", choices: [{ index: 0, message, finish_reason: end }], usage });
      const chunk = (delta: object, finish_reason: string | null) => `data: ${JSON.stringify({ ...base, object: "chat.completion.chunk", choices: [{ index: 0, delta, finish_reason }], usage: finish_reason ? usage : null })}\n\n`;
      return new Response(chunk(message, null) + chunk({}, end) + "data: [DONE]\n\n", { headers: { "content-type": "text/event-stream" } });
    },
  });
  const address = `http://127.0.0.1:${server.port}`;
  ends.push(() => {
    server.stop(true);
    rmSync(home, { recursive: true, force: true });
  });
  const make = () =>
    new CopilotEngine({
      client: (options) =>
        new CopilotClient({
          ...options,
          github: { token: "gho_made_up", useLoggedInUser: false },
          runtime: RuntimeConnection.forSpawnedStdio({ path: withoutKeychain(home), baseDirectory: home, env: { PATH: process.env.PATH, HOME: home, TMPDIR: join(home, "temp"), COPILOT_HOME: home, COPILOT_AUTO_UPDATE: "false", COPILOT_API_URL: address, COPILOT_DEBUG_GITHUB_API_URL: address } }),
        }),
    });
  const open = (options: Partial<RuntimeOptions> = {}) => {
    const engine = make();
    const c = chat(engine, { permission: () => "allowOnce" }, { model: "two", ...options });
    ends.push(() => c.runtime.close());
    const tier = async () => {
      const { modelId, contextTier } = await (engine as any).session.rpc.model.getCurrent();
      return `${modelId} ${contextTier}`;
    };
    return { ...c, engine, tier };
  };
  return { make, open, requests };
}

async function begun(options: { context?: NodContext; refuses?: Parameters<typeof account>[0]; calls?: Parameters<typeof account>[1]; words?: string } = {}) {
  const a = account(options.refuses, options.calls);
  const c = a.open({ context: options.context });
  await c.runtime.start(options.words ?? "first words");
  await c.runtime.whenIdle();
  return { ...a, ...c };
}
const long = `${"word ".repeat(45_000)}first words`;
const asked = (request: any) => humanWords(request).map((words) => /(\w+ words)/.exec(words)?.[1]).filter(Boolean);

test("the sizes come from the account's own list", async () => {
  const listed = await account().make().listModels();
  expect(Object.fromEntries(listed.filter(({ id }) => id !== "auto").map(({ id, contextSizes }) => [id, contextSizes]))).toEqual({ two: [40_000, 936_000], other: [60_000, 936_000], one: [50_000], silent: [936_000] });
  expect(listed.find(({ id }) => id === "auto")).not.toHaveProperty("contextSizes");
});

test("Short unless somebody picked Long, and Long goes along with every change of model and level", async () => {
  const c = await begun();
  expect(await c.tier()).toBe("two default");
  expect(c.of("options").at(-1)).toMatchObject({ contextSizes: [40_000, 936_000] });
  await c.runtime.handle({ type: "setContext", context: "long" });
  await c.say("second words");
  expect(await c.tier()).toBe("two long_context");
  expect(c.of("usage").at(-1)!.contextUsed).toBeLessThan(0.05);
  await c.runtime.handle({ type: "setEffort", effort: "high" });
  expect(await c.tier()).toBe("two long_context");
  await c.runtime.handle({ type: "setModel", model: "other" });
  await c.say("third words");
  expect(await c.tier()).toBe("other long_context");
  // It has one size, and Copilot would take the tier without a word.
  await c.runtime.handle({ type: "setModel", model: "one" });
  await c.say("fourth words");
  expect(await c.tier()).toBe("one default");
  await c.runtime.handle({ type: "setModel", model: "two" });
  await c.say("fifth words");
  expect(await c.tier()).toBe("two long_context");
  await c.runtime.handle({ type: "startFresh" });
  await c.say("sixth words");
  expect(await c.tier()).toBe("two long_context");
  await c.runtime.handle({ type: "setContext", context: "short" });
  await c.say("seventh words");
  expect(await c.tier()).toBe("two default");
  expect(c.of("failure")).toHaveLength(0);
});

test("a resumed chat is as long as it was", async () => {
  const c = await begun({ context: "long" });
  await c.runtime.close();
  const again = c.open({ cwd: c.cwd, stateDir: c.stateDir, resume: c.of("sessionStarted")[0]!.conversationID });
  await again.runtime.start();
  expect(await again.tier()).toBe("two long_context");
  await again.say("second words");
  expect(asked(c.requests.at(-1))).toEqual(["first words", "second words"]);
});

test("a chat too long for Short is summed up on Long first", async () => {
  const c = await begun({ context: "long", words: long });
  expect(c.of("usage").at(-1)!.contextNeeds).toBeGreaterThan(40_000);
  await c.runtime.handle({ type: "setContext", context: "short" });
  await c.say("second words");
  expect(await c.tier()).toBe("two default");
  expect(c.of("compacted")).toHaveLength(1);
  expect(c.of("failure")).toHaveLength(0);
  expect(asked(c.requests.at(-1)).at(-1)).toBe("second words");
  expect(c.of("usage").at(-1)!.contextUsed).toBeLessThan(0.9);
});

test("a refused Long does not stop the chat, and the message is asked once", async () => {
  let refuses = false;
  const c = await begun({ context: "long", refuses: () => (refuses ? "The long context tier is not available for your plan." : undefined) });
  refuses = true;
  const { setModel } = (c.engine as any).session;
  (c.engine as any).session.setModel = function (...change: unknown[]) {
    refuses = false;
    return setModel.apply(this, change);
  };
  await c.say("second words");
  expect(await c.tier()).toBe("two default");
  expect(c.of("failure").map(({ message }) => message)).toEqual(["GitHub Copilot did not take the Long context, so this chat goes on with Short."]);
  expect(c.of("options").at(-1)!.pickedContext).toBeUndefined();
  expect(asked(c.requests.at(-1))).toEqual(["first words", "second words"]);
  expect(c.of("assistantText").at(-1)).toMatchObject({ final: true });
});

test("a tool that ran before Long was refused is not run again", async () => {
  let isShort = false;
  const ran = (request: any) => request.messages.some(({ role }: any) => role === "tool");
  const a = account(
    (request) => (ran(request) && !isShort ? "The long context tier is not available for your plan." : undefined),
    (request) => (request.messages.at(-1).role === "user" && !ran(request) && request.tools?.length > 0 ? ["bash", { command: "echo once >> ran.txt", description: "Write a line" }] : undefined),
  );
  const c = a.open({ context: "long" });
  const goShort = (c.engine as any).goShort;
  (c.engine as any).goShort = async function () {
    isShort = true;
    await goShort.call(this);
  };
  await c.runtime.start("only words");
  await c.runtime.whenIdle();
  expect(await Bun.file(join(c.cwd, "ran.txt")).text()).toBe("once\n");
  expect(c.of("failure").map(({ message }) => message)).toEqual(["GitHub Copilot did not take the Long context, so this chat goes on with Short."]);
  expect(await c.tier()).toBe("two default");
  expect(c.of("assistantText").at(-1)).toMatchObject({ final: true });
});
