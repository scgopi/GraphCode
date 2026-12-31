import { afterEach, describe, expect, setDefaultTimeout, test } from "bun:test";
import { readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { ClaudeEngine } from "../src/claudeEngine";
import { chat, folder } from "./engineChat";
import { FakeEngine } from "./fakeEngine";
import { scriptedClaude, type Step as ClaudeStep } from "./scriptedClaude";
import { scriptedCopilot, type Step } from "./scriptedCopilot";
import { standInAgy } from "./standInAgy";
import { standInCodex } from "./standInCodex";

setDefaultTimeout(60_000);

const closing: (() => unknown)[] = [];
afterEach(async () => {
  for (const close of closing.splice(0).reverse()) await close();
});

type Chat = ReturnType<typeof chat>;
function open<T extends Chat>(c: T): T {
  closing.push(() => c.runtime.close());
  return c;
}

const models = (c: Chat) => {
  const { pickedModel, answeringModel } = c.of("options").at(-1)!;
  return [pickedModel, answeringModel];
};
const answered = (c: Chat) => [...new Set(c.of("options").map(({ answeringModel }) => answeringModel))];
const answers = (...said: string[]) => (cb: any) => {
  for (const model of said) cb.answeredBy(model);
  return { lastMessage: "ok" };
};

describe("the model that answers", () => {
  const picking = (engine = new FakeEngine([], [], "codex")) => Object.assign(engine, { picksModel: true });

  test("is said once for each change, and not before the first answer", async () => {
    const engine = new FakeEngine([answers("a", "a"), answers("a"), answers("b")]);
    const c = open(chat(engine, {}, { model: "a" }));
    await c.runtime.start("go");
    expect(c.of("options")[0]!.answeringModel).toBeUndefined();
    await c.runtime.whenIdle();
    expect(models(c)).toEqual(["a", "a"]);
    const before = c.of("options").length;
    await c.say("more");
    expect(c.of("options")).toHaveLength(before);
    await c.say("more");
    expect(models(c)).toEqual(["a", "b"]);
  });

  test("a provider that picks by itself is told apart from the model it picked", async () => {
    const c = open(chat(picking(), {}));
    await c.runtime.start();
    expect(c.of("options").at(-1)).toMatchObject({ model: "fake-model", pickedModel: "default" });
    await c.runtime.handle({ type: "setModel", model: "x" });
    expect(models(c)).toEqual(["x", undefined]);
    await c.runtime.handle({ type: "setModel", model: "default" });
    expect(models(c)).toEqual(["default", undefined]);
  });

  test("a new pick waits for its own first answer, also when the turn before still speaks", async () => {
    const engine = new FakeEngine([
      async (cb) => {
        cb.answeredBy!("old");
        await c.runtime.handle({ type: "setModel", model: "new" });
        cb.answeredBy!("old");
        return { lastMessage: "ok" };
      },
      answers("other"),
    ]);
    const c: Chat = open(chat(engine, {}, { model: "old" }));
    await c.runtime.start("go");
    await c.runtime.whenIdle();
    expect(models(c)).toEqual(["new", undefined]);
    await c.say("more");
    expect(models(c)).toEqual(["new", "other"]);
  });

  test("is still known after a restart, and forgotten with another provider", async () => {
    const c = open(chat(picking(new FakeEngine([answers("real")], [], "codex")), {}));
    await c.runtime.start("go");
    await c.runtime.whenIdle();
    await c.runtime.close();
    const again = open(chat(picking(), {}, { stateDir: c.stateDir, resume: "conv-1" }));
    await again.runtime.start();
    expect(models(again)).toEqual(["default", "real"]);
    await again.runtime.close();
    const other = open(chat(new FakeEngine([], [], "claude"), {}, { stateDir: c.stateDir, resume: "conv-1", model: "sonnet" }));
    await other.runtime.start();
    expect(models(other)).toEqual(["sonnet", undefined]);
  });

  test("is forgotten when its model is gone at the next start, and kept when the chat went back to the provider's own pick", async () => {
    class Starts extends FakeEngine {
      constructor(private on: string, turns: any[] = []) { super(turns, [], "codex"); }
      override async start(options: any) { return { ...(await super.start(options)), model: this.on }; }
    }
    const c = open(chat(picking(new Starts("old", [answers("old")])), {}, { model: "old" }));
    await c.runtime.start("go");
    await c.runtime.whenIdle();
    expect(models(c)).toEqual(["old", "old"]);
    await c.runtime.close();
    const again = open(chat(picking(new Starts("new", [answers("new")])), {}, { stateDir: c.stateDir, resume: "conv-1" }));
    await again.runtime.start();
    expect(again.of("options").every(({ answeringModel }) => answeringModel === undefined)).toBe(true);
    expect(models(again)).toEqual(["new", undefined]);
    await again.say("more");
    expect(models(again)).toEqual(["new", "new"]);
    await again.runtime.handle({ type: "setModel", model: "default" });
    await again.say("more");
    await again.runtime.close();
    const file = join(c.stateDir, "conversation.json");
    const saved = JSON.parse(readFileSync(file, "utf8"));
    expect(saved.model).toBe("default");
    writeFileSync(file, JSON.stringify({ ...saved, answeringModel: "new" }));
    const last = open(chat(picking(new Starts("new")), {}, { stateDir: c.stateDir, resume: "conv-1" }));
    await last.runtime.start();
    expect(models(last)).toEqual(["default", "new"]);
  });

  test("a file of an older Nod knows none", async () => {
    const stateDir = join(folder(), "main");
    const first = open(chat(new FakeEngine(), {}, { stateDir }));
    await first.runtime.close();
    writeFileSync(join(stateDir, "conversation.json"), JSON.stringify({ engine: "claude", conversationID: "conv-1", model: "sonnet" }));
    const c = open(chat(new FakeEngine(), {}, { stateDir, resume: "conv-1" }));
    await c.runtime.start();
    expect(models(c)).toEqual(["sonnet", undefined]);
    expect(readFileSync(join(stateDir, "conversation.json"), "utf8")).not.toContain("answeringModel");
  });
});

describe("the real Claude Code", () => {
  function claude(script: (request: any, index: number) => ClaudeStep, model: string) {
    const scripted = scriptedClaude(script);
    closing.push(scripted.stop);
    return open(chat(new ClaudeEngine({ apiKey: "sk-ant-stand-in", configDir: folder("nod-claude-"), baseURL: scripted.url }), {}, { model }));
  }

  test("a model that takes over is the one that answers", async () => {
    const c = claude((_, index) => ({ say: "ok", ...(index > 0 ? { as: "claude-opus-5-5" } : {}) }), "haiku");
    await c.runtime.start("go");
    await c.runtime.whenIdle();
    expect(models(c)).toEqual(["haiku", expect.stringContaining("claude-haiku-4-5")]);
    await c.say("more");
    expect(models(c)).toEqual(["haiku", "claude-opus-5-5"]);
  });

  test("a helper's model never is", async () => {
    let own = 0;
    const c = claude((request) => {
      if (JSON.stringify(request.messages).includes("HELPER") && !JSON.stringify(request.messages).includes("MAIN")) return { say: "done" };
      return own++ === 0 ? { call: [["Agent", { description: "small job", prompt: "HELPER", subagent_type: "general-purpose", model: "haiku" }]] } : { say: "ok" };
    }, "sonnet");
    await c.runtime.start("MAIN");
    await c.runtime.whenIdle();
    expect(c.of("helper").at(-1)?.status).toBe("done");
    expect(answered(c)).toEqual([undefined, expect.stringContaining("sonnet")]);
  });
});

describe("the real Copilot", () => {
  /** Every answer of the script comes from one model, so `by` says which one a text is to come from. */
  async function copilot(steps: Step[], by: Record<string, string>) {
    const model = scriptedCopilot(steps);
    closing.push(model.stop);
    const engine = model.make() as any;
    const hear = engine.onEvent.bind(engine);
    engine.onEvent = (event: any) => {
      if (event.type !== "assistant.message") return hear(event);
      const { parentToolCallId: _, ...data } = event.data;
      hear({ ...event, data: { ...data, model: by[data.content] ?? data.model } });
    };
    const c = open(chat(engine, {}, {}));
    await c.runtime.start("go");
    await c.runtime.whenIdle();
    expect(c.of("failure")).toEqual([]);
    return { ...c, model };
  }

  test("its own pick is named with each answer", async () => {
    const c = await copilot(["one", "two"], { two: "mai-code-2-flash" });
    expect(models(c)).toEqual(["default", "fake"]);
    await c.say("more");
    expect(models(c)).toEqual(["default", "mai-code-2-flash"]);
  });

  test("a helper's model never is", async () => {
    const task = { agent_type: "general-purpose", name: "small", description: "small job", prompt: "HELPER", mode: "sync" };
    const c = await copilot([["task", task], "done", "ok"], { done: "the-helper", ok: "the-main" });
    expect(JSON.stringify(c.model.requests[1].messages)).toContain("HELPER");
    expect(answered(c)).not.toContain("the-helper");
    expect(models(c)[1]).toBe("the-main");
  });
});

describe("Codex", () => {
  const run = async (standIn: Parameters<typeof standInCodex>[0], options: Parameters<typeof standInCodex>[2] = {}) => {
    const c = open(standInCodex(standIn, {}, options));
    await c.runtime.start("go");
    await c.runtime.whenIdle();
    return c;
  };

  test("its own pick is named with the first answer", async () => {
    const c = await run({ turn: ({ say }) => say("hi") });
    expect(c.of("options")[0]!.answeringModel).toBeUndefined();
    expect(models(c)).toEqual(["default", "model-a"]);
  });

  test("a turn it gives to another model is that model's, and the next one is not", async () => {
    const c = await run({
      turn: ({ notify, say }, index) => {
        if (index === 0) notify("model/rerouted", { fromModel: "model-b", toModel: "model-c", reason: "highRiskCyberActivity" });
        say("hi");
      },
    }, { model: "model-b" });
    expect(answered(c)).toEqual([undefined, "model-c"]);
    await c.say("more");
    expect(models(c)[1]).toBe("model-a");
  });

  test("another conversation's model is not taken for its own", async () => {
    const c = await run({
      turn: ({ notify, say }) => {
        say("hi");
        notify("model/rerouted", { threadId: "helper", toModel: "model-c" });
        notify("item/started", { threadId: "helper", item: { type: "agentMessage", id: "h", text: "" } });
      },
    });
    expect(answered(c)).toEqual([undefined, "model-a"]);
  });
});

describe("Antigravity", () => {
  test("its own pick is named, and followed when Antigravity changes it", async () => {
    const c = open(standInAgy({
      turn: ({ say, update }, index) => {
        if (index === 1) update({ sessionUpdate: "config_option_update", configOptions: [{ id: "model", currentValue: "gemini-4-hydrogen", options: [] }] });
        say("hi");
      },
    }));
    await c.runtime.start("go");
    await c.runtime.whenIdle();
    expect(models(c)).toEqual(["default", "gemini-4-carbon"]);
    await c.say("more");
    expect(models(c)).toEqual(["default", "gemini-4-hydrogen"]);
  });
});
