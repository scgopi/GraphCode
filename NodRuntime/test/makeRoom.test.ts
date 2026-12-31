import { afterEach, describe, expect, setDefaultTimeout, test } from "bun:test";
import { ClaudeEngine } from "../src/claudeEngine";
import { CodexEngine } from "../src/codexEngine";
import { findProgram, programs, readVersion, versionFit } from "../src/installedEngine";
import type { TurnCallbacks, TurnResult } from "../src/engine";
import { chat, folder, type Person } from "./engineChat";
import { FakeEngine, tick, type TurnScript, until } from "./fakeEngine";
import { LinkedCodexSignIn } from "./linkedSignIn";
import { scriptedClaude } from "./scriptedClaude";
import { FULL as COPILOT_FULL, scriptedCopilot } from "./scriptedCopilot";
import { scriptedModel } from "./scriptedModel";
import { standInAgy } from "./standInAgy";

setDefaultTimeout(60_000);

const closing: (() => unknown)[] = [];
afterEach(async () => {
  for (const close of closing.splice(0).reverse()) await close();
});

const FULL: TurnResult = { lastMessage: "", failure: { kind: "contextFull", message: "too long" } };
const used = (cb: TurnCallbacks, contextUsed: number, contextWindow?: number) => cb.usage({ inputTokens: 1, outputTokens: 1, contextUsed, contextWindow });
const step = (cb: TurnCallbacks, id: string, command: string) => {
  cb.toolCall(id, "Bash", { command });
  cb.toolResult(id, "ok", "fine");
};

class Shortened extends FakeEngine {
  shortenings = 0;
  /** What each shortening does; one that is not there works. */
  outcomes: ((callbacks: TurnCallbacks) => Promise<TurnResult> | TurnResult)[] = [];
  override async compact(callbacks: TurnCallbacks): Promise<TurnResult> {
    this.shortenings += 1;
    const outcome = this.outcomes.shift();
    if (outcome) return outcome(callbacks);
    callbacks.compacted();
    used(callbacks, 0.05);
    return { lastMessage: "" };
  }
}

function open(scripts: TurnScript[], outcomes: Shortened["outcomes"] = [], options?: Parameters<typeof chat>[2]) {
  const engine = new Shortened(scripts);
  engine.outcomes = outcomes;
  const c = chat(engine, {}, options);
  closing.push(() => c.runtime.close());
  return { ...c, engine };
}
const refuses = () => {
  throw new Error("offline");
};

describe("between two turns", () => {
  test.each([
    [0.89, 1_000_000, 0],
    [0.9, 1_000_000, 1],
    [0.9, undefined, 1],
    [0.84, 200_000, 0],
    [0.86, 200_000, 1],
    [0.76, 128_000, 0],
    [0.77, 128_000, 1],
    [0.59, 32_000, 0],
    [0.61, 32_000, 1],
  ])("a chat %p full of %p tokens is shortened %p times", async (full, window, times) => {
    const c = open([(cb) => (used(cb, full, window), { lastMessage: "ok" })]);
    await c.runtime.start("one");
    await c.runtime.whenIdle();
    expect(c.engine.shortenings).toBe(times);
    expect(c.of("failure")).toEqual([]);
    expect(JSON.stringify(c.of("usage"))).not.toContain("contextWindow");
  });

  test("nothing the program says meanwhile is in the chat, and a message that comes is sent once afterwards", async () => {
    const held = Promise.withResolvers<void>();
    const c = open([(cb) => (used(cb, 0.95), { lastMessage: "ok" })], [
      async (cb) => {
        cb.text("m", "Compacting conversation", true);
        cb.thinking("t", "hm", true);
        cb.activity?.("Compacting");
        step(cb, "x", "compact");
        await held.promise;
        cb.compacted();
        used(cb, 0.05);
        return { lastMessage: "Compacted" };
      },
    ]);
    await c.runtime.start("one");
    await until(() => c.engine.shortenings === 1);
    c.runtime.send("two", "steer");
    await tick(20);
    expect(c.engine.turns).toEqual(["one"]);
    held.resolve();
    await c.runtime.whenIdle();
    expect(c.engine.turns).toEqual(["one", "two"]);
    expect([...c.of("assistantText"), ...c.of("thinking"), ...c.of("toolCall"), ...c.of("activity")]).toEqual([]);
    expect(c.of("compacted")).toHaveLength(1);
    expect(c.of("compacted")[0]).not.toHaveProperty("isAsked");
  });

  test("one failure is not told, and the next turn tries again", async () => {
    const c = open([(cb) => (used(cb, 0.96), { lastMessage: "ok" }), (cb) => (used(cb, 0.97), { lastMessage: "ok" })], [refuses]);
    await c.runtime.start("one");
    await c.runtime.whenIdle();
    expect([c.engine.shortenings, c.of("failure").length]).toEqual([1, 0]);
    await c.say("two");
    expect([c.engine.shortenings, c.of("failure").length, c.of("compacted").length]).toEqual([2, 0, 1]);
  });

  test("the second failure is told with its reason, and it is not tried after each turn from then on", async () => {
    const full: TurnScript = (cb) => (used(cb, 0.96), { lastMessage: "ok" });
    const c = open([full, full, full], [refuses, refuses]);
    await c.runtime.start("one");
    await c.runtime.whenIdle();
    await c.say("two");
    expect(c.of("failure")).toMatchObject([{ kind: "contextFull", message: expect.stringContaining("offline") }]);
    c.engine.outcomes = [refuses, refuses];
    await c.say("three");
    expect(c.engine.shortenings).toBeLessThanOrEqual(3);
  });

  test("a chat that is full again after each shortening is not shortened again and again", async () => {
    const full: TurnScript = (cb) => (used(cb, 0.93), { lastMessage: "ok" });
    const c = open(Array.from({ length: 8 }, () => full), Array.from({ length: 8 }, () => (cb: TurnCallbacks) => (cb.compacted(), used(cb, 0.92), { lastMessage: "" })));
    await c.runtime.start("0");
    await c.runtime.whenIdle();
    for (let i = 1; i < 4; i++) await c.say(String(i));
    expect(c.engine.shortenings).toBe(2);
    expect(c.of("turnEnded")).toHaveLength(4);
    expect(c.of("failure")).toEqual([]);
  });

  test("a long chat that fills up slowly is shortened each time", async () => {
    const fills: TurnScript = (cb) => {
      for (let i = 0; i < 4; i++) step(cb, `s${i}`, `echo ${i}`);
      used(cb, 0.93);
      return { lastMessage: "ok" };
    };
    const c = open([fills, fills, fills, fills]);
    await c.runtime.start("0");
    await c.runtime.whenIdle();
    for (let i = 1; i < 4; i++) await c.say(String(i));
    expect(c.engine.shortenings).toBe(4);
  });

  test("typed, it says so in its record, and a failure at once", async () => {
    const c = open([], [(cb) => (cb.compacted(), { lastMessage: "" }), refuses]);
    await c.runtime.start("one");
    await c.runtime.whenIdle();
    await c.runtime.handle({ type: "compact" });
    await c.runtime.whenIdle();
    expect(c.of("compacted")).toMatchObject([{ isAsked: true }]);
    await c.runtime.handle({ type: "compact" });
    await c.runtime.whenIdle();
    expect(c.of("failure")).toMatchObject([{ kind: "contextFull", message: expect.stringContaining("offline") }]);
  });
});

describe("in the middle of a turn", () => {
  test("the same turn goes on, and is told what is done and must not be done again", async () => {
    const c = open([
      (cb) => {
        step(cb, "a", "git push origin main");
        step(cb, "b", "graphcode node send /p X hello");
        return FULL;
      },
      () => ({ lastMessage: "finished" }),
    ]);
    await c.runtime.start("ship it");
    await c.runtime.whenIdle();
    expect(c.engine.shortenings).toBe(1);
    expect(c.engine.turns).toHaveLength(2);
    expect(c.engine.turns[1]).toContain("<request>\nship it\n</request>");
    expect(c.engine.turns[1]).toMatch(/- git push origin main \(done: fine\)\n- graphcode node send \/p X hello \(done: fine\)/);
    expect(c.engine.turns[1]).toContain("Do nothing that is marked done a second time");
    expect(c.of("turnStarted")).toHaveLength(1);
    expect(c.of("turnEnded")).toMatchObject([{ summary: "finished" }]);
    expect(c.of("userMessage")).toHaveLength(1);
    expect(c.of("failure")).toEqual([]);
  });

  test("what was steered into it goes on with it, and what comes meanwhile is sent once", async () => {
    const c = open([
      async (cb) => {
        c.runtime.send("and tests", "steer");
        await until(() => c.of("userMessage").length === 2);
        cb.takeSteer();
        return FULL;
      },
      () => ({ lastMessage: "finished" }),
    ], [
      async (cb) => {
        c.runtime.send("later", "queue");
        await tick(10);
        cb.compacted();
        return { lastMessage: "" };
      },
    ]);
    await c.runtime.start("ship it");
    await c.runtime.whenIdle();
    expect(c.engine.turns).toHaveLength(3);
    expect(c.engine.turns[1]).toContain("and tests");
    expect(c.engine.turns[1]).not.toContain("later");
    expect(c.engine.turns[2]).toBe("later");
  });

  test("a message the program gave back is not sent a second time, nor what went along with it", async () => {
    const c = open([
      (cb) => (cb.notTaken?.("LEFT OVER", true), { lastMessage: "ok" }),
      (cb, text) => (cb.notTaken?.(text, false), FULL),
      () => ({ lastMessage: "finished" }),
    ]);
    await c.runtime.start("one");
    await c.runtime.whenIdle();
    await c.say("ship it");
    expect(c.engine.turns[1]).toContain("LEFT OVER");
    expect(c.engine.turns[2]).toContain("LEFT OVER");
    await c.say("next");
    expect(c.engine.turns.slice(3)).toEqual(["next"]);
  });

  test("a shortening that made nothing shorter is a failure, though the program reports none", async () => {
    const nothing = () => ({ lastMessage: "" });
    const c = open([() => FULL], [nothing, nothing]);
    await c.runtime.start("ship it");
    await c.runtime.whenIdle();
    expect([c.engine.turns.length, c.engine.shortenings]).toEqual([1, 2]);
    expect(c.of("failure")).toMatchObject([{ kind: "contextFull", message: expect.stringContaining("nothing left to shorten") }]);
  });

  test("full again at once is a failure, and the person hears of it once", async () => {
    const c = open([() => FULL, () => FULL, () => FULL, () => FULL]);
    await c.runtime.start("ship it");
    await c.runtime.whenIdle();
    expect(c.engine.turns.length).toBeLessThanOrEqual(3);
    expect(c.of("failure")).toMatchObject([{ kind: "contextFull", message: expect.stringContaining("full again right after") }]);
    expect(c.of("turnEnded")).toHaveLength(1);
  });

  test("a shortening that fails is tried once more", async () => {
    const c = open([() => FULL, () => ({ lastMessage: "finished" })], [refuses]);
    await c.runtime.start("ship it");
    await c.runtime.whenIdle();
    expect(c.engine.shortenings).toBe(2);
    expect(c.of("failure")).toEqual([]);
    const d = open([() => FULL], [refuses, refuses]);
    await d.runtime.start("ship it");
    await d.runtime.whenIdle();
    expect(d.engine.shortenings).toBe(2);
    expect(d.of("failure")).toMatchObject([{ message: expect.stringContaining("offline") }]);
  });

  test("a turn that goes on long enough is shortened as often as it needs", async () => {
    const works: TurnScript = (cb) => {
      for (let i = 0; i < 3; i++) step(cb, crypto.randomUUID(), `echo ${i}`);
      return FULL;
    };
    const c = open([works, works, works, works, () => ({ lastMessage: "finished" })]);
    await c.runtime.start("ship it");
    await c.runtime.whenIdle();
    expect(c.engine.shortenings).toBe(4);
    expect(c.of("failure")).toEqual([]);
    expect(c.engine.turns.at(-1)!.match(/^- echo/gm)).toHaveLength(12);
  });

  test("a stop while it is shortened ends the turn, without a failure", async () => {
    const c = open([() => FULL], [() => new Promise((resolve) => setTimeout(() => resolve({ lastMessage: "", interrupted: true }), 100))]);
    await c.runtime.start("ship it");
    await until(() => c.engine.shortenings === 1);
    await c.runtime.handle({ type: "stop" });
    await c.runtime.whenIdle();
    expect(c.engine.turns).toHaveLength(1);
    expect(c.of("failure")).toEqual([]);
    expect(c.of("turnEnded")).toMatchObject([{ stopped: true }]);
  });

  test("the goal is checked after it, and the plan and the checklist stay", async () => {
    const c = open([
      (cb) => {
        cb.toolCall("t", "TodoWrite", { todos: [{ content: "a", status: "in_progress", activeForm: "a" }] });
        cb.toolResult("t", "ok", "");
        return FULL;
      },
      () => ({ lastMessage: "finished" }),
    ], [], { goal: "it is done", loopType: "goal" });
    c.engine.queueAnswer(JSON.stringify({ clauses: [{ index: 0, met: true, evidence: "seen" }] }));
    await c.runtime.start("ship it");
    await c.runtime.whenIdle();
    expect(c.of("goalCheck")).toMatchObject([{ met: true }]);
    expect(c.of("checklist")).toHaveLength(1);
  });
});

const codexProgram = process.env.NOD_CODEX ?? findProgram("codex");
const hasCodex = process.env.NOD_CODEX ? true : codexProgram ? versionFit(await readVersion(codexProgram), programs.codex) === "tested" : false;

test("a chat too full for its own summary can still be started fresh, from Nod's log", async () => {
  const c = open([() => ({ lastMessage: "ok" }), () => FULL]);
  await c.runtime.start("never touch legacy.js");
  await c.runtime.whenIdle();
  await c.runtime.handle({ type: "startFresh" });
  await until(() => c.engine.restarts === 1 && c.of("compacted").length === 1);
  await c.runtime.whenIdle();
  await c.say("next");
  expect(c.engine.turns.at(-1)).toContain("never touch legacy.js");
  expect(c.of("failure")).toEqual([]);
});

/** Each command adds a line, so that one that runs twice shows. */
describe("a real program whose chat is full after a command goes on with the same turn, and the command ran once", () => {
  const yes: Person = { permission: () => "allowOnce", hunk: () => "accept" };
  const command = "echo x >> count.txt";

  function went(c: ReturnType<typeof chat>, isFinished = true) {
    expect(c.read("count.txt")).toBe("x\n");
    expect(c.of("turnStarted")).toHaveLength(1);
    expect(c.of("turnEnded")).toHaveLength(1);
    expect(c.of("userMessage")).toHaveLength(1);
    expect(c.of("failure").map(({ kind }) => kind)).toEqual(isFinished ? [] : ["contextFull"]);
    expect(c.of("assistantText").map(({ delta }) => delta).join("")).toBe(isFinished ? "DONE" : "");
    expect(JSON.stringify(c.of("activity"))).not.toMatch(/compact|shorten|summar/i);
  }

  test.each([1, 9])("Claude, which shortens once by itself: full %p times", async (times) => {
    let refused = 0;
    let requests = 0;
    const model = scriptedClaude((request) => {
      if (JSON.stringify(request.messages.at(-1)).includes("<summary>")) return { say: "<summary>S</summary>", tokens: { input: 5000 } };
      if (requests++ === 0) return { call: [["Bash", { command, description: "count" }]], tokens: { input: 150_000 } };
      return refused++ < times ? { fail: 400, because: "prompt is too long: 214000 tokens > 200000 maximum" } : { say: "DONE", tokens: { input: 6000 } };
    });
    const c = chat(new ClaudeEngine({ apiKey: "sk-ant-stand-in", configDir: folder("nod-claude-"), baseURL: model.url }), yes, { model: "haiku" });
    closing.push(model.stop, () => c.runtime.close());
    await c.runtime.start();
    await c.say("go");
    went(c, times === 1);
    expect(requests).toBeLessThan(6);
  });

  test.skipIf(!hasCodex).each([1, 9])("Codex: full %p times", async (times) => {
    let requests = 0;
    const model = scriptedModel((request) => {
      if (/CONTEXT CHECKPOINT/i.test(JSON.stringify(request.input.at(-1)))) return { say: "THE SUMMARY" };
      if (requests++ === 0) return { run: `text(await tools.exec_command(${JSON.stringify({ cmd: command })}))` };
      // Until it is shortened: Codex may ask again by itself when a note reaches it just then.
      const isShort = JSON.stringify(request.input).includes(`- ${command} (done`);
      return !isShort || times > 1 ? { full: true } : { say: "DONE" };
    });
    const engine = new CodexEngine({
      at: { isSwitchedOn: () => true, find: () => codexProgram, version: async () => programs.codex.tested },
      home: folder("nod-codex-"),
      signIn: new LinkedCodexSignIn(folder("nod-person-")),
      args: ["-c", 'model_provider="scripted"', "-c", `model_providers.scripted={name="scripted",base_url="${model.url}",wire_api="responses",requires_openai_auth=false,request_max_retries=0,stream_max_retries=0}`],
    });
    const c = chat(engine, yes, { model: "gpt-5.6-luna" });
    closing.push(model.stop, () => c.runtime.close());
    await c.runtime.start();
    await c.say("go");
    went(c, times === 1);
    expect(requests).toBeLessThan(6);
    if (times === 1) expect(JSON.stringify(model.requests.at(-1).input.at(-1))).toContain(`- ${command} (done`);
  });

  test("Copilot", async () => {
    const model = scriptedCopilot([["bash", { command, description: "count" }], COPILOT_FULL, "THE SUMMARY", "DONE"], undefined, undefined, () => {});
    const c = chat(model.make(), yes, { model: "fake" });
    closing.push(model.stop, () => c.runtime.close());
    await c.runtime.start();
    await c.say("go");
    went(c);
    expect(JSON.stringify(model.requests.at(-1).messages)).toContain(`- ${command} (done`);
    expect(JSON.stringify(model.requests.at(-1).messages)).toContain("THE SUMMARY");
  });

  test("Antigravity's stand-in, with the words of Google's API", async () => {
    const c = standInAgy({ turn: async ({ tool, say, text, cwd }, index) => {
      if (index > 0) return say(text.includes("- echo x >> count.txt (done") ? "DONE" : "NOT TOLD");
      await tool("a", "run_command", { CommandLine: "echo x >> count.txt" }, { write: { [`${cwd}/count.txt`]: "x\n" } });
      say("⚠ The input token count (1200000) exceeds the maximum number of tokens allowed (1048576).");
    } }, yes);
    closing.push(() => c.runtime.close());
    await c.runtime.start();
    await c.say("go");
    went(c);
    expect(c.of("toolCall")).toHaveLength(1);
  });
});

/** The person writes while the command runs, and the chat is full before the model hears of it. */
describe("a real program whose chat is full just as the person's message is on its way: the same turn goes on with it", () => {
  const command = "echo x >> count.txt";
  const yes: Person = { permission: () => "allowOnce" };
  function heard(c: ReturnType<typeof chat>, requests: any[]) {
    expect(c.read("count.txt")).toBe("x\n");
    expect(c.of("failure")).toEqual([]);
    expect(c.of("userMessage").filter(({ text }) => text === "STEERED")).toHaveLength(1);
    expect(c.of("compacted").length).toBeGreaterThan(0);
    expect(c.of("turnStarted")).toHaveLength(1);
    const goesOn = requests.at(-1);
    const said = JSON.stringify((goesOn.messages ?? goesOn.input).at(-1)).split("The conversation was full in the middle of your turn")[1] ?? "";
    // A program may add the person's older messages to its own summary, before this.
    if (said) expect(said.split("STEERED")).toHaveLength(2);
    else expect(JSON.stringify(goesOn).split("STEERED")).toHaveLength(2);
  }

  test("Claude", async () => {
    let refused = 0;
    let requests = 0;
    const model = scriptedClaude((request) => {
      if (JSON.stringify(request.messages.at(-1)).includes("<summary>")) return { say: "<summary>S</summary>", tokens: { input: 5000 } };
      if (requests === 0) c.runtime.send("STEERED", "steer");
      if (requests++ === 0) return { call: [["Bash", { command, description: "count" }]], tokens: { input: 150_000 } };
      return refused++ < 1 ? { fail: 400, because: "prompt is too long: 214000 tokens > 200000 maximum" } : { say: "DONE", tokens: { input: 6000 } };
    });
    const c = chat(new ClaudeEngine({ apiKey: "sk-ant-stand-in", configDir: folder("nod-claude-"), baseURL: model.url }), yes, { model: "haiku" });
    closing.push(model.stop, () => c.runtime.close());
    await c.runtime.start();
    await c.say("go");
    heard(c, model.requests);
  });

  test.skipIf(!hasCodex)("Codex", async () => {
    let isShort = false;
    let requests = 0;
    const model = scriptedModel((request) => {
      if (/CONTEXT CHECKPOINT/i.test(JSON.stringify(request.input.at(-1)))) return (isShort = true), { say: "THE SUMMARY" };
      if (requests === 0) c.runtime.send("STEERED", "steer");
      if (requests++ === 0) return { run: `text(await tools.exec_command(${JSON.stringify({ cmd: command })}))` };
      // Codex drops an answer that the message overtakes, and asks again.
      return isShort ? { say: "DONE" } : { full: true };
    });
    const engine = new CodexEngine({
      at: { isSwitchedOn: () => true, find: () => codexProgram, version: async () => programs.codex.tested },
      home: folder("nod-codex-"),
      signIn: new LinkedCodexSignIn(folder("nod-person-")),
      args: ["-c", 'model_provider="scripted"', "-c", `model_providers.scripted={name="scripted",base_url="${model.url}",wire_api="responses",requires_openai_auth=false,request_max_retries=0,stream_max_retries=0}`],
    });
    const c = chat(engine, yes, { model: "gpt-5.6-luna" });
    closing.push(model.stop, () => c.runtime.close());
    await c.runtime.start();
    await c.say("go");
    heard(c, model.requests);
  });

  test("Copilot", async () => {
    const model = scriptedCopilot([["bash", { command: `sleep 0.5; ${command}`, description: "count" }], COPILOT_FULL, "THE SUMMARY", "DONE"], undefined, undefined, () => {});
    const c = chat(model.make(), yes, { model: "fake" });
    closing.push(model.stop, () => c.runtime.close());
    await c.runtime.start();
    void until(() => c.of("toolCall").length > 0, 30_000).then(() => c.runtime.send("STEERED", "steer"));
    await c.say("go");
    heard(c, model.requests);
  });
});
