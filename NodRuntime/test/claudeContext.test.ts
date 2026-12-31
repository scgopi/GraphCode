import { afterEach, describe, expect, setDefaultTimeout, test } from "bun:test";
import { join } from "node:path";
import { ClaudeEngine } from "../src/claudeEngine";
import type { NodCommand, NodContext } from "../src/protocol";
import type { RuntimeOptions } from "../src/runtime";
import { chat, folder } from "./engineChat";
import { humanWords, scriptedClaude, type Step } from "./scriptedClaude";

setDefaultTimeout(120_000);

const closing: (() => unknown)[] = [];
afterEach(async () => {
  for (const close of closing.splice(0).reverse()) await close();
});

/** The real Claude Code. Its beta header is what asks Anthropic for more than 200,000 tokens. */
function claude(script: (request: any, index: number) => Step, options: Partial<RuntimeOptions> = {}, model = "opus") {
  const scripted = scriptedClaude(script);
  closing.push(scripted.stop);
  const configDir = folder("nod-claude-");
  const make = () => new ClaudeEngine({ apiKey: "sk-test", configDir, baseURL: scripted.url });
  const c = chat(make(), { permission: () => "allowOnce" }, { model, ...options });
  closing.push(() => c.runtime.close());
  return { ...c, make, requests: scripted.requests };
}
const filling = (input: number): Step => ({ say: "ok", tokens: { input } });

test("reads both sizes of every model from Claude Code", async () => {
  const models = await new ClaudeEngine({ configDir: folder("nod-claude-") }).listModels();
  for (const id of ["opus", "sonnet", "haiku"]) expect(models.find((one) => one.id === id)?.contextSizes).toEqual([200_000, 1_000_000]);
  expect(models.filter((one) => one.longCostsMore).map(({ id }) => id)).toEqual(["haiku"]);
});

test("begins as long or short as asked, and reports the size really used", async () => {
  const sizes = async (context: NodContext | undefined, model: string) => {
    const c = claude(() => filling(100_000), { context }, model);
    await c.runtime.start("go");
    await c.runtime.whenIdle();
    return Math.round(c.of("usage").at(-1)!.contextUsed * 100) / 100;
  };
  expect(await Promise.all([sizes(undefined, "opus"), sizes("short", "opus"), sizes(undefined, "haiku"), sizes("long", "haiku")])).toEqual([0.1, 0.5, 0.5, 0.1]);
});

test("Short in the middle of a chat keeps the conversation, and nothing is summed up while it fits", async () => {
  const c = claude(() => filling(100_000));
  await c.runtime.start("first words");
  await c.runtime.whenIdle();
  await c.runtime.handle({ type: "setContext", context: "short" });
  await c.say("second words");
  expect(humanWords(c.requests.at(-1)).filter((words) => /words$/.test(words))).toEqual(["first words", "second words"]);
  expect(c.of("compacted")).toHaveLength(0);
  expect(c.of("usage").at(-1)!.contextUsed).toBeCloseTo(0.5, 1);
  await c.runtime.handle({ type: "setContext", context: "long" });
  await c.say("third words");
  expect(c.of("usage").at(-1)!.contextUsed).toBeCloseTo(0.1, 1);
  expect(c.of("failure")).toHaveLength(0);
});

test("a chat too long for Short is summed up on Long first", async () => {
  const c = claude((request) => (JSON.stringify(request.messages.at(-1)).includes("summary") ? { say: "<summary>what was said</summary>", tokens: { input: 300_000 } } : filling(c.requests.length === 1 ? 300_000 : 5000)));
  await c.runtime.start("first words");
  await c.runtime.whenIdle();
  await c.runtime.handle({ type: "setContext", context: "short" });
  await c.say("second words");
  expect(c.of("compacted")).toHaveLength(1);
  expect(JSON.stringify(c.requests.at(-1))).toContain("what was said");
  expect(humanWords(c.requests.at(-1)).at(-1)).toBe("second words");
  expect(c.of("failure")).toHaveLength(0);
  expect(c.of("usage").at(-1)!.contextUsed).toBeLessThan(0.2);
});

test("a chat goes on with Short when Anthropic refuses Long", async () => {
  let refuses = false;
  const c = claude(() => (refuses && c.of("options").at(-1)?.pickedContext !== "short" ? { fail: 400, because: "Usage credits are required for long context" } : filling(1000)));
  await c.runtime.start("first words");
  await c.runtime.whenIdle();
  refuses = true;
  await c.say("second words");
  expect(c.of("options").at(-1)!.pickedContext).toBe("short");
  expect(c.of("failure").map(({ message }) => message)).toEqual(["Claude did not take the Long context, so this chat goes on with Short."]);
  expect(c.of("assistantText").filter(({ final }) => final)).toHaveLength(2);
  expect(humanWords(c.requests.at(-1)).filter((words) => /words$/.test(words))).toEqual(["first words", "second words"]);
  await c.say("third words");
  expect(c.of("usage").at(-1)!.contextUsed).toBeLessThan(0.1);
  expect(c.of("failure")).toHaveLength(1);
});

test("Long refused at the very first message still gets its answer", async () => {
  const c = claude(() => (c.of("options").at(-1)?.pickedContext !== "short" ? { fail: 400, because: "Usage credits are required for long context" } : filling(1000)));
  await c.runtime.start("only words");
  await c.runtime.whenIdle();
  expect(c.of("failure")).toHaveLength(1);
  expect(c.of("assistantText").at(-1)).toMatchObject({ final: true });
  expect(humanWords(c.requests.at(-1)).at(-1)).toBe("only words");
});

test("a tool that ran before Long was refused is not run again", async () => {
  let asked = 0;
  const c = claude((request) => {
    if (JSON.stringify(request.messages.at(-1)).includes("detailed summary")) return { say: "<summary>what was said</summary>" };
    asked += 1;
    if (asked === 1) return { call: [["Bash", { command: "echo once >> ran.txt", description: "Write a line" }]] };
    return c.of("options").at(-1)?.pickedContext !== "short" ? { fail: 400, because: "Usage credits are required for long context" } : filling(1000);
  });
  await c.runtime.start("only words");
  await c.runtime.whenIdle();
  expect(await Bun.file(join(c.cwd, "ran.txt")).text()).toBe("once\n");
  expect(c.of("failure").map(({ message }) => message)).toEqual(["Claude did not take the Long context, so this chat goes on with Short."]);
  expect(c.of("assistantText").at(-1)).toMatchObject({ final: true });
});

/** Nod's own meter shortens only between two turns, so in one it is Claude Code's limit that counts. */
describe("within one long turn too", () => {
  const isSummary = (request: any) => JSON.stringify(request.messages.at(-1)).includes("<summary>");

  /** A turn that grows to 220,000 tokens in four steps, after the chat was changed. */
  async function longTurn(model: string, context?: NodContext, change?: NodCommand[]) {
    let step = 0;
    let shortened = 0;
    let isLong = !change;
    const c = claude((request) => {
      if (isSummary(request)) {
        shortened += 1;
        return { say: "<summary>S</summary>", tokens: { input: 5000 } };
      }
      if (!isLong) return filling(20_000);
      step += 1;
      if (step > 4) return { say: "done", tokens: { input: 10_000 } };
      return { call: [["Bash", { command: `echo ${step}`, description: "x" }]], tokens: { input: shortened ? 20_000 : 100_000 + 30_000 * step } };
    }, { context }, model);
    await c.runtime.start("first words");
    await c.runtime.whenIdle();
    if (change) {
      for (const command of change) await c.runtime.handle(command);
      isLong = true;
      await c.say("second words");
    }
    expect(c.of("failure")).toHaveLength(0);
    expect(c.of("turnEnded")).toHaveLength(change ? 2 : 1);
    return { shortened, used: Math.round(c.of("usage").at(-1)!.contextUsed * 100) / 100 };
  }
  const short = { shortened: 1, used: 0.05 };
  const long = { shortened: 0, used: 0.01 };

  test("Short holds for every model, and Long stays long", async () => {
    const models = (await new ClaudeEngine({ configDir: folder("nod-claude-") }).listModels()).filter(({ contextSizes }) => contextSizes?.length === 2);
    expect(models.length).toBeGreaterThan(2);
    for (const { id } of models) expect([id, await longTurn(id, "short"), await longTurn(id, "long")]).toEqual([id, short, long]);
    expect(await longTurn("haiku")).toEqual(short);
  });

  test("after another size or model in a chat that goes on", async () => {
    expect(await longTurn("opus", undefined, [{ type: "setContext", context: "short" }])).toEqual(short);
    expect(await longTurn("opus", "short", [{ type: "setContext", context: "long" }])).toEqual(long);
    expect(await longTurn("opus", undefined, [{ type: "setModel", model: "haiku" }])).toEqual(short);
    expect(await longTurn("haiku", undefined, [{ type: "setModel", model: "opus" }])).toEqual(long);
    expect(await longTurn("opus", "short", [{ type: "setModel", model: "sonnet" }])).toEqual(short);
  });
});
