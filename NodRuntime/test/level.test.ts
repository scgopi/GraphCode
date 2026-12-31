import { afterEach, describe, expect, setDefaultTimeout, test } from "bun:test";
import type { CopilotClient } from "@microsoft/copilot-sdk";
import { mkdtempSync, readFileSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { ClaudeEngine } from "../src/claudeEngine";
import { CopilotEngine } from "../src/copilotEngine";
import { EventLog } from "../src/eventLog";
import { levelFor, olderLevel, olderLevels } from "../src/level";
import { chatStart } from "../src/main";
import { PresenceReporter } from "../src/presence";
import { efforts, type NodEffort, type NodEventRecord } from "../src/protocol";
import { NodRuntime, type RuntimeOptions } from "../src/runtime";
import { defaultSettings } from "../src/settings";
import { chat as engineChat, folder } from "./engineChat";
import { FakeEngine, tick, until } from "./fakeEngine";
import { humanWords, scriptedClaude } from "./scriptedClaude";

setDefaultTimeout(60_000);

const closing: (() => unknown)[] = [];
afterEach(async () => {
  for (const close of closing.splice(0).reverse()) await close();
});

type Said = Extract<NodEventRecord, { type: "options" }>;

/** An engine whose levels depend on the model, and which notes the level each message went out on. */
class LevelEngine extends FakeEngine {
  sent: (NodEffort | undefined)[] = [];
  told: (NodEffort | undefined)[] = [];
  fails = false;
  constructor(readonly offers: Record<string, NodEffort[] | undefined>, kind: "claude" | "copilot" = "claude") {
    super([], [], kind);
  }
  override async start(options: Parameters<FakeEngine["start"]>[0]) {
    this.effort = options.effort;
    return super.start(options);
  }
  override async efforts() {
    return this.offers[this.model];
  }
  override async setEffort(effort?: NodEffort) {
    if (this.fails) throw new Error("no");
    this.told.push(effort);
    this.effort = effort;
  }
  override async runTurn(...turn: Parameters<FakeEngine["runTurn"]>) {
    this.sent.push(this.effort);
    return super.runTurn(...turn);
  }
}

function chat(engine: FakeEngine, options: Partial<RuntimeOptions> & { root?: string } = {}) {
  const root = options.root ?? mkdtempSync(join(tmpdir(), "nod-level-"));
  const log = new EventLog(join(root, "events.jsonl"));
  const said: Said[] = [];
  const records: NodEventRecord[] = [];
  log.onRecord((record) => records.push(record));
  const of = <T extends NodEventRecord["type"]>(type: T) => records.filter((r) => r.type === type) as Extract<NodEventRecord, { type: T }>[];
  log.onRecord((record) => record.type === "options" && said.push(record));
  const presence = new PresenceReporter(undefined, async () => {}, root);
  const runtime = new NodRuntime({ nodeID: "n", cwd: root, stateDir: root, loopType: "main", settings: { ...defaultSettings }, engine, log, presence, model: "full", ...options });
  const saved = () => JSON.parse(readFileSync(join(root, "conversation.json"), "utf8"));
  return { runtime, root, said, saved, of };
}

const offers: Record<string, NodEffort[] | undefined> = { full: efforts, short: ["low", "medium", "high"], none: [], odd: ["low", "high"], silent: undefined };

describe("the rule", () => {
  test("Medium when nobody picked, and only if the model has it", () => {
    expect(levelFor(undefined, efforts)).toBe("medium");
    expect(levelFor(undefined, ["low", "high"])).toBeUndefined();
    expect(levelFor(undefined, [])).toBeUndefined();
  });

  test("a picked level stays, or gives way to the nearest lower one", () => {
    expect(levelFor("max", efforts)).toBe("max");
    expect(levelFor("max", ["low", "medium", "high"])).toBe("high");
    expect(levelFor("medium", ["low", "high"])).toBe("low");
    expect(levelFor("low", ["medium", "high"])).toBeUndefined();
  });

  test("an older app hears only the three levels it knows", () => {
    expect(efforts.map(olderLevel)).toEqual(["low", "medium", "high", "high", "high"]);
    expect(olderLevels(efforts)).toEqual(["low", "medium", "high"]);
    expect(olderLevels(["low", "max"])).toEqual(["low"]);
  });
});

describe("a chat", () => {
  test("sends Medium with its first message when nobody picked, and saves no pick", async () => {
    const engine = new LevelEngine(offers);
    const c = chat(engine);
    await c.runtime.start("go");
    await c.runtime.whenIdle();
    expect(engine.sent).toEqual(["medium"]);
    expect(c.said.at(-1)).toMatchObject({ level: "medium", levels: efforts, effort: "medium", efforts: ["low", "medium", "high"] });
    expect(c.said.at(-1)!.pickedLevel).toBeUndefined();
    expect(c.saved()).toMatchObject({ level: "medium" });
    expect(c.saved().effort).toBeUndefined();
  });

  test("sends no level to a model without Medium, or one nobody can speak for", async () => {
    for (const model of ["odd", "none", "silent"]) {
      const engine = new LevelEngine(offers);
      const c = chat(engine, { model });
      await c.runtime.start("go");
      await c.runtime.whenIdle();
      expect([model, engine.sent, engine.told]).toEqual([model, [undefined], []]);
      expect(c.said.at(-1)!.levels ?? []).toEqual(offers[model] ?? []);
    }
  });

  test("starts on the level that was saved with its model", async () => {
    const engine = new LevelEngine(offers);
    const c = chat(engine, { level: "xhigh" });
    await c.runtime.start("go");
    await c.runtime.whenIdle();
    expect(engine.sent).toEqual(["xhigh"]);
    expect(c.said.at(-1)).toMatchObject({ level: "xhigh", pickedLevel: "xhigh", effort: "high" });
  });

  test("takes a lower level where the model has no Max, and Max again later", async () => {
    const engine = new LevelEngine(offers);
    const c = chat(engine);
    await c.runtime.start();
    await c.runtime.handle({ type: "setEffort", effort: "max" });
    const on = async (model: string) => {
      await c.runtime.handle({ type: "setModel", model });
      const { level, pickedLevel } = c.said.at(-1)!;
      return [engine.effort, level, pickedLevel];
    };
    expect(await on("short")).toEqual(["high", "high", "max"]);
    expect(await on("none")).toEqual([undefined, undefined, "max"]);
    expect(await on("full")).toEqual(["max", "max", "max"]);
  });

  test("keeps the pick and what was sent when it starts again", async () => {
    const first = chat(new LevelEngine(offers), { model: "short" });
    await first.runtime.start();
    await first.runtime.handle({ type: "setEffort", effort: "max" });
    expect(first.saved()).toMatchObject({ effort: "high", pickedLevel: "max", level: "high" });
    const engine = new LevelEngine(offers);
    const second = chat(engine, { root: first.root, resume: "conv-1", model: "short", level: "low" });
    await second.runtime.start("again");
    await second.runtime.whenIdle();
    expect(engine.started!.effort).toBe("high");
    expect([engine.sent, engine.told]).toEqual([["high"], []]);
    expect(second.said.at(-1)!.pickedLevel).toBe("max");
  });

  test("does not start a model without levels on the picked one", async () => {
    const first = chat(new LevelEngine(offers), { model: "none" });
    await first.runtime.start();
    await first.runtime.handle({ type: "setEffort", effort: "max" });
    const engine = new LevelEngine(offers);
    await chat(engine, { root: first.root, resume: "conv-1", model: "none" }).runtime.start();
    expect(engine.started!.effort).toBeUndefined();
  });

  test("reads the level a release up to 0.1.94-beta4 saved", async () => {
    const root = mkdtempSync(join(tmpdir(), "nod-level-"));
    writeFileSync(join(root, "conversation.json"), JSON.stringify({ engine: "claude", model: "full", conversationID: "conv-1", effort: "low" }));
    const engine = new LevelEngine(offers);
    const c = chat(engine, { root, resume: "conv-1" });
    await c.runtime.start("go");
    await c.runtime.whenIdle();
    expect(engine.started!.effort).toBe("low");
    expect(engine.sent).toEqual(["low"]);
  });

  test("says so when the engine does not take a level, and stays where it was", async () => {
    const engine = new LevelEngine(offers);
    const c = chat(engine);
    await c.runtime.start("go");
    await c.runtime.whenIdle();
    engine.fails = true;
    await expect(c.runtime.handle({ type: "setEffort", effort: "max" })).rejects.toThrow("could not be changed");
    expect(c.said.at(-1)).toMatchObject({ level: "medium" });
    expect(c.said.at(-1)!.pickedLevel).toBeUndefined();
  });

  test("does not wait for ever for an engine that says nothing about levels", async () => {
    const engine = new LevelEngine(offers);
    engine.efforts = () => new Promise(() => {});
    const c = chat(engine);
    await c.runtime.start("go");
    await tick(50);
    expect(engine.sent).toEqual([]);
    await until(() => engine.sent.length === 1, 7000);
    expect(engine.sent).toEqual([undefined]);
  });

  test("can be stopped while it waits for the levels", async () => {
    const engine = new LevelEngine(offers);
    let answer = (_: NodEffort[]) => {};
    engine.efforts = () => new Promise((resolve) => (answer = resolve));
    const c = chat(engine);
    await c.runtime.start("go");
    await tick();
    c.runtime.send("next", "queue");
    await c.runtime.stop();
    answer(efforts);
    await c.runtime.whenIdle();
    expect(engine.sent).toHaveLength(1);
    expect(c.of("turnEnded").map(({ stopped }) => stopped === true)).toEqual([true, false]);
    const said = c.of("userMessage").map(({ id }) => id);
    expect(c.of("turnStarted").map(({ messageID }) => messageID)).toEqual(said);
  });

  test("a stop while it waits tells a loop's message once", async () => {
    const engine = Object.assign(new LevelEngine(offers), { keepsMail: true, mailStartsTurn: true });
    let answer = (_: NodEffort[]) => {};
    engine.efforts = () => new Promise((resolve) => (answer = resolve));
    const c = chat(engine);
    await c.runtime.start();
    await tick();
    c.runtime.send("[graphcode] letter", "queue");
    await tick();
    await c.runtime.stop();
    answer(efforts);
    await c.runtime.whenIdle();
    c.runtime.send("next", "steer");
    await c.runtime.whenIdle();
    expect(engine.turns.join(" ").split("letter")).toHaveLength(2);
  });

  test("closes at once while it waits, and keeps the message for the next start", async () => {
    const engine = new LevelEngine(offers);
    engine.efforts = () => new Promise(() => {});
    const c = chat(engine);
    await c.runtime.start("go");
    const begun = Date.now();
    await c.runtime.close();
    expect(Date.now() - begun).toBeLessThan(1000);
    expect(engine.sent).toEqual([]);
    expect(JSON.stringify(c.saved())).toContain('"go"');
  });

  test("moved to another provider starts on the level picked with it", () => {
    const dir = mkdtempSync(join(tmpdir(), "nod-level-"));
    const start = (level?: string) => chatStart(dir, { engine: "claude", model: "opus", level }, defaultSettings, "main").level;
    expect([start("max"), start("ultra"), start()]).toEqual(["max", undefined, undefined]);
    writeFileSync(join(dir, "engine"), "copilot");
    expect(start("max")).toBeUndefined();
    writeFileSync(join(dir, "engine-level"), "xhigh\n");
    expect(start("max")).toBe("xhigh");
  });
});

describe("the real Claude Code", () => {
  const claude = () => {
    const model = scriptedClaude(() => ({ say: "ok" }));
    closing.push(model.stop);
    return { model, engine: new ClaudeEngine({ apiKey: "sk-ant-stand-in", configDir: folder("nod-claude-"), baseURL: model.url }) };
  };

  test("lists its models and their levels without a key, a message or a request", async () => {
    const engine = new ClaudeEngine({ configDir: folder("nod-claude-") });
    const listed = Object.fromEntries((await engine.listModels()).map(({ id, levels }) => [id, levels]));
    expect(listed).toMatchObject({ opus: efforts, sonnet: efforts, haiku: efforts });
  });

  test("gets Medium, then the picked level, then none for a model without levels", async () => {
    const { model, engine } = claude();
    const c = engineChat(engine, undefined, { model: "sonnet" });
    closing.push(() => c.runtime.close());
    await c.runtime.start("one");
    await c.runtime.whenIdle();
    await c.runtime.handle({ type: "setEffort", effort: "max" });
    c.runtime.send("two", "queue");
    await c.runtime.whenIdle();
    await c.runtime.handle({ type: "setModel", model: "claude-haiku-4-5-20251001" });
    c.runtime.send("three", "queue");
    await c.runtime.whenIdle();
    const levels = ["one", "two", "three"].map((text) => model.requests.findLast((request) => humanWords(request).at(-1) === text)?.output_config?.effort);
    expect(levels).toEqual(["medium", "max", undefined]);
  });
});

describe("Copilot", () => {
  const listed = async (quota: () => Promise<unknown>, resets?: string) => {
    const calls: string[] = [];
    const client = {
      start: async () => {},
      stop: async () => [],
      listModels: async () => [
        { id: "a", name: "A", capabilities: {}, supportedReasoningEfforts: ["low", "xhigh"] },
        { id: "auto", name: "Auto", capabilities: {} },
      ],
      rpc: {
        account: {
          getQuota: () => (calls.push("getQuota"), quota()),
          getCurrentAuth: async () => (calls.push("getCurrentAuth"), { authInfo: { copilotUser: { quota_reset_date_utc: resets } } }),
        },
      },
    } as unknown as CopilotClient;
    const engine = new CopilotEngine({ client: () => client });
    const models = await engine.listModels();
    return { models, planLeft: engine.planLeft, calls };
  };
  const premium = (values: object) => async () => ({
    quotaSnapshots: { premium_interactions: { isUnlimitedEntitlement: false, remainingPercentage: 71, usageAllowedWithExhaustedQuota: false, overageAllowedWithExhaustedQuota: false, resetDate: "2026-12-28T00:00:00Z", ...values } },
  });

  test("says which levels each model has, and what is left of the month", async () => {
    const { models, planLeft, calls } = await listed(premium({}), "2027-01-01T00:00:00.000Z");
    expect(models.map(({ id, levels }) => [id, levels])).toEqual([["a", ["low", "xhigh"]], ["auto", []]]);
    expect(planLeft).toEqual([{ window: "month", left: 0.71, resetsAt: "2027-01-01T00:00:00Z" }]);
    expect(calls).toEqual(["getQuota", "getCurrentAuth"]);
  });

  test("never takes the time of the answer for the day the plan resets", async () => {
    expect((await listed(premium({}))).planLeft).toEqual([{ window: "month", left: 0.71 }]);
  });

  test("is never sent a level for a model it picked itself, which would pin that model", async () => {
    const calls: unknown[][] = [];
    const session = {
      sessionId: "s",
      on: () => {},
      getEvents: async () => [{ type: "session.model_change", data: { newModel: "a" } }],
      setModel: async (...call: unknown[]) => void calls.push(call),
    };
    const client = {
      start: async () => {},
      listModels: async () => [{ id: "a", name: "A", capabilities: {}, supportedReasoningEfforts: [...efforts] }],
      resumeSession: async () => session,
    } as unknown as CopilotClient;
    const levelsOn = async (model?: string) => {
      const engine = new CopilotEngine({ client: () => client });
      await engine.start({ cwd: tmpdir(), resume: "s", model } as any);
      const levels = await engine.efforts();
      await engine.setEffort("medium");
      return levels;
    };
    expect(await levelsOn()).toBeUndefined();
    expect(calls).toEqual([]);
    expect(await levelsOn("a")).toEqual(efforts);
    expect(calls).toEqual([["a", { contextTier: "default", reasoningEffort: "medium" }]]);
  });

  test("a plan is used up only when GitHub allows no more", async () => {
    const left = async (values: object) => (await listed(premium({ remainingPercentage: 0, ...values }))).planLeft;
    expect(await left({})).toEqual([{ window: "month", left: 0, isUsedUp: true }]);
    expect(await left({ overageAllowedWithExhaustedQuota: true })).toEqual([{ window: "month", left: 0 }]);
  });

  test("lists its models when the plan is unlimited, not told, or refused", async () => {
    for (const quota of [premium({ isUnlimitedEntitlement: true }), async () => ({ quotaSnapshots: {} }), async () => Promise.reject(new Error("no"))]) {
      const { models, planLeft } = await listed(quota);
      expect([models.length, planLeft]).toEqual([2, undefined]);
    }
  });
});
