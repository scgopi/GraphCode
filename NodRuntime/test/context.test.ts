import { afterEach, describe, expect, setDefaultTimeout, test } from "bun:test";
import { query } from "@anthropic-ai/claude-agent-sdk";
import { ClaudeEngine } from "../src/claudeEngine";
import { chat, folder } from "./engineChat";
import { until } from "./fakeEngine";
import { scriptedClaude, type Step } from "./scriptedClaude";
import { standInAgy, type AgyStandIn } from "./standInAgy";

setDefaultTimeout(60_000);

const closing: (() => unknown)[] = [];
afterEach(async () => {
  for (const close of closing.splice(0).reverse()) await close();
});

const isSummary = (request: any) => JSON.stringify(request.messages.at(-1)).includes("<summary>");
const isHelper = (request: any) => !JSON.stringify(request.messages).includes("MAIN");

/** The last Haiku whose window is 200,000 tokens. */
const SMALL = "claude-haiku-4-5-20251001";

describe("how full a Claude chat is", () => {
  async function claude(model: string, answer: (request: any) => Step | Promise<Step>, engine: Partial<ConstructorParameters<typeof ClaudeEngine>[0]> = {}) {
    const scripted = scriptedClaude((request) => (isSummary(request) ? { say: "<summary>S</summary>", tokens: { input: 5000 } } : answer(request)));
    closing.push(scripted.stop);
    const configDir = folder("nod-claude-");
    const begin = async (options: Parameters<typeof chat>[2] = {}) => {
      const c = chat(new ClaudeEngine({ apiKey: "sk-ant-stand-in", configDir, baseURL: scripted.url, ...engine }), undefined, { model, ...options });
      closing.push(() => c.runtime.close());
      await c.runtime.start();
      return c;
    };
    const summaries = () => scripted.requests.filter(isSummary).length;
    return { begin, summaries, c: await begin() };
  }
  const used = (c: ReturnType<typeof chat>) => c.of("usage").map(({ contextUsed }) => contextUsed);

  test("is measured against the model's own window from the first turn on, also after a restart", async () => {
    const { begin, c } = await claude("sonnet", () => ({ say: "ok", tokens: { input: 250_000 } }));
    await c.say("MAIN one");
    expect(Math.max(...used(c))).toBeCloseTo(0.25, 2);
    await c.runtime.close();
    const second = await begin({ cwd: c.cwd, stateDir: c.stateDir, resume: c.of("sessionStarted")[0]!.conversationID });
    await second.say("MAIN two");
    expect(Math.max(...used(second))).toBeCloseTo(0.25, 2);
  });

  test("is not said to be more than it is while Claude Code has not told the window, and right once it has, however late", async () => {
    const told = Promise.withResolvers<void>();
    const late = (options: Parameters<typeof query>[0]) => {
      const q = query(options);
      const ask = q.getContextUsage.bind(q);
      return Object.assign(q, { getContextUsage: async (detail: Parameters<typeof ask>[0]) => (await told.promise, ask(detail)) });
    };
    let [step, before, isRight] = [0, [] as number[], false];
    const { c } = await claude("sonnet", async () => {
      step += 1;
      if (step === 2) {
        await until(() => used(c).length > 0);
        await Bun.sleep(200);
        before = used(c);
        told.resolve();
      }
      if (step === 3) isRight = await until(() => Math.abs(used(c).at(-1)! - 0.25) < 0.005).then(() => true, () => false);
      return { ...(step < 3 ? { call: [["Read", { file_path: c.path("a.txt") }]] } : { say: "ok" }), tokens: { input: 250_000 } } as Step;
    }, { query: late, mostWaitMs: 100 });
    await Bun.write(c.path("a.txt"), "a");
    await c.say("MAIN one");
    expect(before).toEqual([0]);
    expect(isRight).toBe(true);
    expect(Math.max(...used(c))).toBeCloseTo(0.25, 2);
  });

  test("is measured against the window of a model that was just chosen", async () => {
    const { c } = await claude(SMALL, () => ({ say: "ok", tokens: { input: 150_000 } }));
    await c.say("MAIN one");
    expect(used(c).at(-1)).toBeCloseTo(0.75, 2);
    await c.runtime.handle({ type: "setModel", model: "sonnet" });
    const before = used(c).length;
    await c.say("MAIN two");
    expect(Math.max(...used(c).slice(before))).toBeCloseTo(0.15, 2);
  });

  test("does not take the smaller window of a helper's model, which had it shortened at a quarter", async () => {
    let isStarted = false;
    const { c, summaries } = await claude("sonnet", (request) => {
      if (isHelper(request)) return { say: "done", tokens: { input: 3000 } };
      if (isStarted) return { say: "ok", tokens: { input: 250_000 } };
      isStarted = true;
      return { call: [["Agent", { description: "small job", prompt: "HELPER", subagent_type: "general-purpose", model: "haiku" }]], tokens: { input: 250_000 } };
    });
    await c.say("MAIN one");
    await c.say("MAIN two");
    expect(c.of("helper").at(-1)?.status).toBe("done");
    expect(summaries()).toBe(0);
    expect(c.of("compacted")).toEqual([]);
    expect(Math.max(...used(c))).toBeCloseTo(0.25, 2);
  });

  test("goes far past 400,000 tokens before Claude Code shortens it", async () => {
    let input = 100;
    const { c, summaries } = await claude("sonnet", () => ({ say: "ok", tokens: { input } }));
    await c.say("MAIN one");
    input = 700_000;
    await c.say("MAIN two");
    await c.say("MAIN three");
    expect(summaries()).toBe(0);
    expect(used(c).at(-1)).toBeCloseTo(0.7, 2);
    input = 990_000;
    await c.say("MAIN four");
    expect(summaries()).toBe(1);
  });

  test("is right at once after it was shortened", async () => {
    const { c, summaries } = await claude(SMALL, () => ({ say: "ok", tokens: { input: 194_000 } }));
    await c.say("MAIN one");
    expect(summaries()).toBe(1);
    expect(c.of("compacted")).toHaveLength(1);
    expect(Math.max(...used(c))).toBeGreaterThan(0.95);
    expect(used(c).at(-1)).toBeGreaterThan(0.01);
    expect(used(c).at(-1)).toBeLessThan(0.5);
  });
});

describe("Antigravity shortens a chat by itself", () => {
  /** The last line of a message says how many tokens its turn reports. */
  function agy(standIn: AgyStandIn = {}, options?: Parameters<typeof standInAgy>[2]) {
    const c = standInAgy({ turn: ({ text, say, update }) => {
      for (const used of text.split("\n").at(-1)!.match(/\d+/g) ?? []) update({ sessionUpdate: "usage_update", used: Number(used), size: 1_000_000 });
      say("ok");
    }, usedAfter: null, ...standIn }, undefined, options);
    closing.push(() => c.runtime.close());
    return c;
  }

  test("and the turns before are marked, but not the one that goes on", async () => {
    const c = agy();
    await c.runtime.start();
    await c.say("90000");
    await c.say("110000 119615 9992 12000");
    await c.say("13000");
    expect(c.of("compacted")).toMatchObject([{ fromTurn: 1, throughTurn: 1 }]);
  });

  test("which a slightly smaller number does not mean", async () => {
    const c = agy();
    await c.runtime.start();
    await c.say("90000");
    await c.say("70000");
    expect(c.of("compacted")).toEqual([]);
  });

  test("and a shortening the person asked for is written once", async () => {
    const c = agy();
    await c.runtime.start();
    await c.say("90000");
    await c.runtime.handle({ type: "compact" });
    await c.runtime.whenIdle();
    await c.say("9000");
    expect(c.of("compacted")).toHaveLength(1);
  });

  test("which going back, starting fresh and a restart are not", async () => {
    const c = agy();
    await c.runtime.start();
    await c.say("9000");
    await c.say("90000");
    await c.runtime.handle({ type: "editMessage", turn: 2, text: "9500", attachments: [] });
    await c.runtime.whenIdle();
    expect(c.of("rewound")).toHaveLength(1);
    expect(c.of("compacted")).toEqual([]);
    await c.say("90000");
    await c.runtime.handle({ type: "startFresh" });
    await until(() => c.of("compacted").length === 1);
    await c.say("9000");
    await c.say("90000");
    expect(c.of("compacted")).toHaveLength(1);
    await c.runtime.close();
    const second = agy({}, { place: c.place, cwd: c.cwd, stateDir: c.stateDir, resume: c.of("sessionStarted").at(-1)!.conversationID });
    await second.runtime.start();
    await second.say("9000");
    expect(second.of("failure")).toEqual([]);
    expect(second.of("compacted")).toEqual([]);
  });
});
