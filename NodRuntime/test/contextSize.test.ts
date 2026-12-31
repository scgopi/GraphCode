import { afterEach, expect, test } from "bun:test";
import { mkdtempSync, readFileSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { readBrief } from "../src/brief";
import { contextNeededFor, isNearlyFull, longCostsMore, takeContext, usualContext } from "../src/contextSize";
import type { EngineStart, TurnCallbacks, TurnResult } from "../src/engine";
import { EventLog } from "../src/eventLog";
import { chatStart } from "../src/main";
import { PresenceReporter } from "../src/presence";
import type { NodContext, NodEngineKind, NodEventRecord } from "../src/protocol";
import { NodRuntime, type RuntimeOptions } from "../src/runtime";
import { defaultSettings } from "../src/settings";
import { FakeEngine, tick, until } from "./fakeEngine";

const closing: (() => unknown)[] = [];
afterEach(async () => {
  for (const close of closing.splice(0).reverse()) await close();
});

const sizes: Record<string, number[]> = { big: [200_000, 1_000_000], other: [200_000, 1_000_000], haiku: [200_000, 1_000_000], small: [128_000] };

/** Holds what its model and size say, and keeps in order what it was told and sent. */
class SizedEngine extends FakeEngine {
  did: string[] = [];
  context?: NodContext;
  onContextRefused?: (goesOnWith: NodContext) => void;
  reopensForContext = false;
  shortening: (callbacks: TurnCallbacks) => Promise<TurnResult> | TurnResult = (callbacks) => {
    callbacks.compacted();
    this.report(callbacks, 20_000);
    return { lastMessage: "" };
  };
  constructor(kind: NodEngineKind = "copilot") {
    super([], [], kind);
  }
  private sizeOf(model = this.model, context = this.context) {
    const own = sizes[model]!;
    return context === "long" ? own.at(-1)! : own[0]!;
  }
  get contextWindow() {
    return this.sizeOf();
  }
  report(callbacks: TurnCallbacks, tokens: number) {
    callbacks.usage({ inputTokens: 1, outputTokens: 1, contextUsed: tokens / this.contextWindow, contextWindow: this.contextWindow });
  }
  override async start(options: EngineStart) {
    this.context = options.context;
    return super.start(options);
  }
  override async runTurn(...turn: Parameters<FakeEngine["runTurn"]>) {
    this.did.push(`send ${this.model} ${this.context}`);
    return super.runTurn(...turn);
  }
  override async setModel(model: string) {
    this.did.push(`model ${model}`);
    await super.setModel(model);
  }
  async setContext(context?: NodContext) {
    this.did.push(`context ${context}`);
    this.context = context;
  }
  async holds(tokens: number, model = this.model, context?: NodContext) {
    return tokens <= this.sizeOf(model, context);
  }
  async contextSizes() {
    return sizes[this.model];
  }
  override async compact(callbacks: TurnCallbacks): Promise<TurnResult> {
    this.did.push("sum up");
    return this.shortening(callbacks);
  }
}

function chat(engine: FakeEngine, options: Partial<RuntimeOptions> & { root?: string } = {}) {
  const root = options.root ?? mkdtempSync(join(tmpdir(), "nod-size-"));
  const log = new EventLog(join(root, "events.jsonl"));
  const records: NodEventRecord[] = [];
  log.onRecord((record) => records.push(record));
  const of = <T extends NodEventRecord["type"]>(type: T) => records.filter((r) => r.type === type) as Extract<NodEventRecord, { type: T }>[];
  const runtime = new NodRuntime({
    nodeID: "n", cwd: root, stateDir: root, loopType: "main", settings: { ...defaultSettings }, engine, log,
    presence: new PresenceReporter(undefined, async () => {}, root), model: "big", ...options,
  });
  closing.push(() => runtime.close());
  const saved = () => JSON.parse(readFileSync(join(root, "conversation.json"), "utf8"));
  const send = async (text = "go on") => {
    const before = of("turnEnded").length;
    await runtime.handle({ type: "send", text, delivery: "queue", attachments: [] });
    await until(() => of("turnEnded").length > before);
    await tick(20);
  };
  return { runtime, root, of, saved, send };
}

/** A chat whose first turn filled this many tokens. */
async function filled(tokens: number, options: Parameters<typeof chat>[1] = {}, kind?: NodEngineKind) {
  const engine = new SizedEngine(kind);
  engine.queueTurn((callbacks) => {
    engine.report(callbacks, tokens);
    return { lastMessage: "ok" };
  });
  const c = chat(engine, options);
  await c.runtime.start();
  await c.send("first");
  engine.did = [];
  return { ...c, engine };
}

test("the needed size is where shortening would begin", () => {
  for (const tokens of [1, 30_000, 76_799, 100_000, 169_999, 170_000, 180_000, 500_000, 899_999]) {
    const needed = contextNeededFor(tokens);
    expect(isNearlyFull(tokens / needed, needed)).toBe(false);
    expect(isNearlyFull(tokens / (needed - 2), needed - 2)).toBe(true);
  }
});

test("each provider begins with its usual size and offers a choice only where it has one", async () => {
  expect(usualContext).toEqual({ claude: "long", copilot: "short" });
  for (const [kind, context] of [["claude", "long"], ["copilot", "short"]] as const) {
    const engine = new SizedEngine(kind);
    const { runtime, of } = chat(engine);
    await runtime.start();
    await until(() => of("options").at(-1)?.contextSizes !== undefined);
    expect(engine.context).toBe(context);
    expect(of("options").at(-1)).toMatchObject({ contextSizes: [200_000, 1_000_000] });
    expect(of("options").at(-1)!.pickedContext).toBeUndefined();
    expect(of("options").at(-1)!.commands).toContain("setContext");
  }
  const plain = chat(new FakeEngine([], [], "codex"));
  await plain.runtime.start();
  expect(plain.of("options").at(-1)!.commands).not.toContain("setContext");
  expect(plain.runtime.handle({ type: "setContext", context: "long" })).rejects.toThrow("no choice");
});

test("a pick counts from the next message", async () => {
  const { runtime, engine, of, send, saved } = await filled(100_000);
  await runtime.handle({ type: "setContext", context: "long" });
  expect(of("options").at(-1)!.pickedContext).toBe("long");
  expect(engine.did).toEqual([]);
  await send();
  expect(engine.did).toEqual(["context long", "send big long"]);
  expect(of("usage").at(-1)).toMatchObject({ contextUsed: 0.1, contextNeeds: contextNeededFor(100_000) });
  expect(saved()).toMatchObject({ pickedContext: "long", context: "long" });
});

test("a pick during a turn waits for its end", async () => {
  const { runtime, engine, of, send } = await filled(1000);
  let end = () => {};
  engine.queueTurn(() => new Promise((resolve) => (end = () => resolve({ lastMessage: "ok" }))));
  void runtime.handle({ type: "send", text: "long work", delivery: "queue", attachments: [] });
  await until(() => engine.did.length === 1);
  await runtime.handle({ type: "setContext", context: "long" });
  expect(engine.did).toEqual(["send big short"]);
  end();
  await until(() => of("turnEnded").length === 2);
  await send();
  expect(engine.did).toEqual(["send big short", "context long", "send big long"]);
});

test("a chat that is too long is summed up on the old size, and nothing is said about it", async () => {
  const { runtime, engine, of, send } = await filled(400_000, { context: "long" });
  await runtime.handle({ type: "setContext", context: "short" });
  await send();
  expect(engine.did).toEqual(["sum up", "context short", "send big short"]);
  expect(of("compacted")).toHaveLength(1);
  expect(of("compacted")[0]!.isAsked).toBeUndefined();
  expect(of("failure")).toHaveLength(0);
  expect(of("usage").at(-1)!.contextUsed).toBeCloseTo(0.1);
});

test("a chat that fits is not summed up", async () => {
  const { runtime, engine, send } = await filled(100_000, { context: "long" });
  await runtime.handle({ type: "setContext", context: "short" });
  await send();
  expect(engine.did).toEqual(["context short", "send big short"]);
});

test("a model that holds less waits and is reached the same way; one that holds as much is there at once", async () => {
  const { runtime, engine, of, send, saved } = await filled(150_000);
  await runtime.handle({ type: "setModel", model: "other" });
  expect(engine.did).toEqual(["model other"]);
  await runtime.handle({ type: "setModel", model: "small" });
  expect(of("options").at(-1)).toMatchObject({ model: "small" });
  expect(of("options").at(-1)!.contextSizes).toBeUndefined();
  expect(saved()).toMatchObject({ model: "small", chosenModel: "small", modelBefore: { model: "other" } });
  await send();
  expect(engine.did).toEqual(["model other", "sum up", "model small", "send small short"]);
  expect(of("options").at(-1)).toMatchObject({ model: "small", contextSizes: [128_000] });
  expect(saved().modelBefore).toBeUndefined();
});

test("when the summing up fails the chat goes on as it was and says so", async () => {
  for (const shortening of [
    () => ({ lastMessage: "", failure: { kind: "engineError" as const, message: "Offline." } }),
    () => ({ lastMessage: "" }),
    (callbacks: TurnCallbacks) => {
      callbacks.compacted();
      callbacks.usage({ inputTokens: 1, outputTokens: 1, contextUsed: 0.4, contextWindow: 1_000_000 });
      return { lastMessage: "" };
    },
  ]) {
    const { runtime, engine, of, send, saved } = await filled(400_000, { context: "long" });
    engine.shortening = shortening;
    await runtime.handle({ type: "setModel", model: "small" });
    await runtime.handle({ type: "setContext", context: "short" });
    await send();
    expect(engine.did).toEqual(["sum up", "send big long"]);
    expect(of("failure")).toHaveLength(1);
    expect(of("failure")[0]!.message).toStartWith("The switch did not work, so this chat goes on as it was.");
    expect(of("options").at(-1)).toMatchObject({ model: "big", pickedContext: "long" });
    expect(saved()).toMatchObject({ model: "big", pickedContext: "long" });
  }
});

test("a stop during the summing up keeps the size without a complaint", async () => {
  const { runtime, engine, of, send } = await filled(400_000, { context: "long" });
  let end = (_: TurnResult) => {};
  engine.shortening = () => new Promise((resolve) => (end = resolve));
  engine.interrupt = async () => end({ lastMessage: "", interrupted: true });
  await runtime.handle({ type: "setContext", context: "short" });
  void runtime.handle({ type: "send", text: "go on", delivery: "queue", attachments: [] });
  await until(() => engine.did.length === 1);
  await runtime.stop();
  await until(() => of("options").at(-1)?.pickedContext === "long");
  expect(of("failure")).toHaveLength(0);
  await until(() => !runtime.isBusy);
  engine.did = [];
  await send("again");
  expect(engine.did).toEqual(["send big long"]);
});

test("a refused Long does not stop the chat", async () => {
  const { runtime, engine, of, send, saved } = await filled(1000);
  engine.setContext = async () => {
    engine.context = "short";
    engine.onContextRefused?.("short");
  };
  await runtime.handle({ type: "setContext", context: "long" });
  await send();
  expect(engine.did).toEqual(["send big short"]);
  expect(of("failure").map(({ message }) => message)).toEqual([expect.stringContaining("did not take the Long context, so this chat goes on with Short.")]);
  expect(of("options").at(-1)!.pickedContext).toBeUndefined();
  expect(saved().context).toBe("short");
});

test("a size that could not be set is not shown as set", async () => {
  const { runtime, engine, of, send, saved } = await filled(1000);
  engine.setContext = async () => {
    throw new Error("Gone.");
  };
  await runtime.handle({ type: "setContext", context: "long" });
  await send();
  expect(of("failure")).toHaveLength(1);
  expect(of("options").at(-1)!.pickedContext).toBeUndefined();
  expect(saved().context).toBe("short");
});

test("a resumed chat keeps its size, whatever it is launched with now", async () => {
  const first = await filled(400_000, { context: "long" });
  await first.runtime.handle({ type: "setContext", context: "short" });
  await first.runtime.close();
  const engine = new SizedEngine();
  const again = chat(engine, { root: first.root, resume: "conv-1", context: "long" });
  await again.runtime.start();
  expect(engine.started?.context).toBe("long");
  expect(again.of("options").at(-1)!.pickedContext).toBeUndefined();
  await again.send();
  expect(engine.did).toEqual(["sum up", "context short", "send big short"]);
});

test("a model that waited for its turn still waits after a restart", async () => {
  const first = await filled(150_000);
  await first.runtime.handle({ type: "setModel", model: "small" });
  await first.runtime.close();
  const engine = new SizedEngine();
  const again = chat(engine, { root: first.root, resume: "conv-1" });
  await again.runtime.start();
  expect(engine.started?.model).toBe("big");
  expect(again.of("options").at(-1)!.model).toBe("small");
  await again.send();
  expect(engine.did).toEqual(["sum up", "model small", "send small short"]);
});

test("a fork, a side chat and a child loop begin with the size, on the same provider only", async () => {
  const path = join(mkdtempSync(join(tmpdir(), "nod-brief-")), "brief.json");
  for (const engine of ["copilot", "claude"]) {
    writeFileSync(path, JSON.stringify({ kind: "handoff", text: "go", attachments: [], context: { engine, size: "long" } }));
    const brief = readBrief(path);
    for (const from of [{ inherit: brief }, { sideChat: brief }]) {
      const sized = new SizedEngine();
      await chat(sized, from).runtime.start();
      expect(sized.started?.context).toBe(engine === "copilot" ? "long" : "short");
    }
  }
  writeFileSync(path, JSON.stringify({ kind: "handoff", text: "go", context: { engine: "copilot", size: "huge" } }));
  expect(readBrief(path).context).toBeUndefined();
});

test("a size chosen with a provider goes with it, and one named at the launch only for its own", () => {
  const dir = mkdtempSync(join(tmpdir(), "nod-start-"));
  const start = (asked: Parameters<typeof chatStart>[1]) => chatStart(dir, asked, defaultSettings, "main");
  expect(start({ engine: "copilot", context: "long" }).context).toBe("long");
  expect(start({ engine: "copilot", context: "huge" })).not.toHaveProperty("context");
  writeFileSync(join(dir, "engine"), "claude");
  expect(start({ engine: "copilot", context: "long" }).context).toBeUndefined();
  writeFileSync(join(dir, "engine-context"), "short\n");
  expect(start({ engine: "copilot", context: "long" }).context).toBe("short");
});

test("a model whose long requests cost more starts with Short, and gets Long only when somebody picks it there", async () => {
  for (const [model, expected] of [["haiku", "short"], ["big", "long"]] as const) {
    const engine = new SizedEngine("claude");
    const { runtime, of } = chat(engine, { model });
    await runtime.start();
    expect(engine.context).toBe(expected);
    expect(of("options").at(-1)!.longCostsMore).toBe(model === "haiku" ? true : undefined);
  }
  expect(["claude-haiku-5-5", "claude-haiku-5.5", "claude-haiku-5-5-20261001", "claude-haiku-4-5", "claude-opus-5-6", undefined].map(longCostsMore)).toEqual([true, true, true, false, false, false]);

  const { runtime, engine, of, send } = await filled(400_000, {}, "claude");
  // Long is usual here, so this is no pick that could follow the chat to the dearer model.
  await runtime.handle({ type: "setContext", context: "long" });
  await runtime.handle({ type: "setModel", model: "haiku" });
  await send();
  expect(engine.did).toEqual(["sum up", "context short", "model haiku", "send haiku short"]);
  await runtime.handle({ type: "setContext", context: "long" });
  await send();
  expect(of("options").at(-1)).toMatchObject({ pickedContext: "long", longCostsMore: true });
  await runtime.handle({ type: "setModel", model: "big" });
  await send();
  expect(engine.did.slice(4)).toEqual(["context long", "send haiku long", "model big", "send big long"]);
});

test("a model picked while the chat is summed up is the one that counts", async () => {
  for (const [second, isShorter] of [["other", true], ["haiku", true], ["other", false]] as const) {
    const { runtime, engine, of, saved } = await filled(150_000);
    let end = () => {};
    engine.shortening = (callbacks) =>
      new Promise((resolve) => {
        end = () => {
          if (isShorter) {
            callbacks.compacted();
            engine.report(callbacks, 20_000);
          }
          resolve({ lastMessage: "" });
        };
      });
    await runtime.handle({ type: "setModel", model: "small" });
    void runtime.handle({ type: "send", text: "go", delivery: "queue", attachments: [] });
    await until(() => engine.did.includes("sum up"));
    await runtime.handle({ type: "setModel", model: second });
    end();
    await until(() => of("turnEnded").length === 2);
    expect(engine.did).toEqual(["sum up", `model ${second}`, `send ${second} short`]);
    expect(of("options").at(-1)!.model).toBe(second);
    expect(of("failure")).toHaveLength(0);
    expect(saved()).toMatchObject({ model: second, chosenModel: second });
  }
});

test("a size picked while the chat is summed up is the one that counts", async () => {
  const { runtime, engine, of } = await filled(400_000, { context: "long" });
  let end = () => {};
  engine.shortening = (callbacks) =>
    new Promise((resolve) => {
      end = () => {
        callbacks.compacted();
        engine.report(callbacks, 20_000);
        resolve({ lastMessage: "" });
      };
    });
  await runtime.handle({ type: "setContext", context: "short" });
  void runtime.handle({ type: "send", text: "go", delivery: "queue", attachments: [] });
  await until(() => engine.did.includes("sum up"));
  await runtime.handle({ type: "setContext", context: "long" });
  end();
  await until(() => of("turnEnded").length === 2);
  expect(engine.did).toEqual(["sum up", "send big long"]);
});

test("a level picked together with a model that waits comes along with it", async () => {
  for (const [kind, tokens, model] of [["copilot", 150_000, "small"], ["claude", 1000, "haiku"]] as const) {
    const { runtime, engine, send, saved } = await filled(tokens, {}, kind);
    const levels: unknown[] = [];
    engine.efforts = async () => ["low", "high"];
    engine.setEffort = async (level) => void levels.push(`${engine.model} ${level}`);
    await runtime.handle({ type: "setModel", model });
    await runtime.handle({ type: "setEffort", effort: "low" });
    expect(saved().pickedLevel).toBe("low");
    expect(levels).toEqual([]);
    await send();
    expect(levels).toEqual([`${model} low`]);
    expect(engine.did.at(-1)).toBe(`send ${model} short`);
  }
});

test("Long never comes along to a model whose long requests cost more", async () => {
  const { runtime, engine, of, send } = await filled(1000);
  await runtime.handle({ type: "setContext", context: "long" });
  await send();
  await runtime.handle({ type: "setModel", model: "haiku" });
  expect(of("options").at(-1)!.pickedContext).toBeUndefined();
  await send();
  expect(engine.did.slice(2)).toEqual(["context short", "model haiku", "send haiku short"]);

  const brief = { kind: "handoff", text: "go", attachments: [], context: { engine: "copilot", size: "long" as const } };
  for (const from of [{ inherit: brief }, { sideChat: brief }]) {
    const child = new SizedEngine();
    await chat(child, { model: "haiku", ...from }).runtime.start();
    expect(child.started?.context).toBe("short");
  }

  const dir = mkdtempSync(join(tmpdir(), "nod-start-"));
  const settings = { ...defaultSettings, choicesByEngine: { copilot: { modelsByLoopType: { sketch: "claude-haiku-5.5" } } } };
  const ofLaunch = (model?: string) => chatStart(dir, { engine: "copilot", model, context: "long" }, settings, "main");
  expect(ofLaunch()).toMatchObject({ model: "claude-haiku-5.5" });
  expect(ofLaunch().context).toBeUndefined();
  expect(ofLaunch("claude-haiku-5.5").context).toBe("long");
});

test("Long saved for one model is not used when the provider itself chooses a dearer one", async () => {
  const engine = new SizedEngine();
  const start = engine.start.bind(engine);
  engine.start = async (options) => {
    const session = await start(options);
    engine.model = "haiku";
    return { ...session, model: "haiku" };
  };
  const { runtime, root, send } = chat(engine, { model: undefined, context: "long" });
  await runtime.start();
  await send();
  expect(engine.did).toEqual(["context short", "send haiku short"]);
  await runtime.handle({ type: "setContext", context: "long" });
  await send();
  await runtime.close();

  engine.did = [];
  const again = chat(engine, { root, resume: "conv-1", model: undefined });
  await again.runtime.start();
  await again.send();
  expect(engine.did).toEqual(["send haiku long"]);
});

test("Short picked on one model stays on the way over a model where it is usual", async () => {
  const { runtime, engine, send } = await filled(1000, {}, "claude");
  await runtime.handle({ type: "setContext", context: "short" });
  await send();
  for (const model of ["haiku", "other"]) {
    await runtime.handle({ type: "setModel", model });
    await send();
  }
  expect(engine.did.at(-1)).toBe("send other short");
});

test("a change to a dearer model that fails halfway never leaves Long on it", async () => {
  for (const failing of ["setContext", "setModel"] as const) {
    const { runtime, engine, of, send, saved } = await filled(1000, {}, "claude");
    engine[failing] = async () => {
      throw new Error("Gone.");
    };
    await runtime.handle({ type: "setModel", model: "haiku" });
    await send();
    const isSizeKept = failing === "setContext";
    expect(engine.did.at(-1)).toBe(isSizeKept ? "send big long" : "send big short");
    expect(of("failure").map(({ message }) => message)).toEqual([`The switch did not work, so this chat goes on ${isSizeKept ? "as it was" : "with Short"}. Gone.`]);
    expect(of("options").at(-1)).toMatchObject({ model: "big" });
    expect(saved().context).toBe(isSizeKept ? "long" : "short");
  }
});

test("a size named at the launch is not passed on to what the chat starts", () => {
  const env: NodeJS.ProcessEnv = { NOD_CONTEXT: "long", PATH: "/bin" };
  expect(takeContext(env)).toBe("long");
  expect(env).toEqual({ PATH: "/bin" });
  expect(takeContext({ NOD_CONTEXT: "" })).toBe("");
  expect(readFileSync(join(import.meta.dir, "../src/main.ts"), "utf8")).toContain("context: takeContext()");
});

test("a change away from a dearer model that fails never leaves Long on it", async () => {
  const { runtime, engine, of, send } = await filled(1000, { model: "haiku" });
  engine.setModel = async () => {
    throw new Error("Gone.");
  };
  await runtime.handle({ type: "setContext", context: "long" });
  await runtime.handle({ type: "setModel", model: "big" });
  await send();
  expect(engine.did).toEqual(["send haiku short"]);
  expect(of("options").at(-1)).toMatchObject({ model: "haiku" });
  expect(of("options").at(-1)!.pickedContext).toBeUndefined();
  expect(of("failure").map(({ message }) => message)).toEqual(["The switch did not work, so this chat goes on as it was. Gone."]);
});
