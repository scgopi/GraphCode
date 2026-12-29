import { afterEach, describe, expect, setDefaultTimeout, test } from "bun:test";
import { ClaudeEngine } from "../src/claudeEngine";
import { CodexEngine } from "../src/codexEngine";
import { LinkedCodexSignIn } from "../src/codexHome";
import type { Engine } from "../src/engine";
import { findProgram, programs, readVersion, versionFit } from "../src/installedEngine";
import { chat, folder } from "./engineChat";
import { FakeEngine } from "./fakeEngine";
import { scriptedClaude } from "./scriptedClaude";
import { scriptedModel } from "./scriptedModel";

setDefaultTimeout(60_000);

const NOTE = "This is a side chat.";
const times = (text: string | undefined) => (text ?? "").split(NOTE).length - 1;
const copyOf = (conversationID: string) => ({ kind: "sideChat", text: "Nod: built", attachments: [], fork: { conversationID, messageID: "" } });

const closing: (() => unknown)[] = [];
afterEach(async () => {
  for (const close of closing.splice(0).reverse()) await close();
});

describe("a side chat that is a copy", () => {
  type Place = { cwd: string; stateDir: string };
  const side = (options: { keeps?: boolean; at?: Place; resume?: string } = {}) => {
    const engine = new FakeEngine();
    engine.keepsInstructions = options.keeps ?? true;
    return { engine, ...chat(engine, undefined, { sideChat: copyOf("main"), resume: options.resume, ...(options.at ? { cwd: options.at.cwd, stateDir: options.at.stateDir } : {}) }) };
  };

  test("is told so with its first message, once, and the person's words stay their own", async () => {
    const { engine, runtime, say, of } = side();
    await runtime.start();
    await say("one");
    await say("two");
    expect(engine.turns.map(times)).toEqual([1, 0]);
    expect(engine.turns[0]).toEndWith("\n\none");
    expect(of("userMessage").map(({ text }) => text)).toEqual(["one", "two"]);
  });

  test("is told after a restart before its first message, and not again after the next", async () => {
    const first = side();
    await first.runtime.start();
    const second = side({ at: first, resume: "conv-1" });
    await second.runtime.start();
    await second.say("one");
    const third = side({ at: first, resume: "conv-1" });
    await third.runtime.start();
    await third.say("two");
    expect([...second.engine.turns, ...third.engine.turns].map(times)).toEqual([1, 0]);
  });

  test("is told again when its first message is changed, not when a later one is", async () => {
    const { engine, runtime, say } = side();
    await runtime.start();
    await say("one");
    await say("two");
    await runtime.handle({ type: "editMessage", turn: 2, text: "two, changed", attachments: [] });
    await runtime.whenIdle();
    await runtime.handle({ type: "editMessage", turn: 1, text: "one, changed", attachments: [] });
    await runtime.whenIdle();
    expect(engine.turns.map(times)).toEqual([1, 0, 0, 1]);
  });

  test("is not told in a message by an engine that takes new instructions, or when nothing was copied", async () => {
    for (const { keeps, fails } of [{ keeps: false, fails: false }, { keeps: true, fails: true }]) {
      const { engine, runtime, say } = side({ keeps });
      engine.failsToFork = fails;
      await runtime.start();
      await say("one");
      expect([times(engine.started?.systemAppend), ...engine.turns.map(times)]).toEqual([1, 0]);
    }
  });
});

const codex = findProgram("codex");
const hasCodex = codex ? versionFit(await readVersion(codex), programs.codex) === "tested" : false;

/** The real program against a scripted model: no account and no cost. */
const real: [string, boolean, () => { requests: any[]; make: () => Engine; model: string }][] = [
  ["Claude Code", true, () => {
    const model = scriptedClaude(() => ({ say: "ok" }));
    closing.push(model.stop);
    const configDir = folder("nod-claude-");
    return { requests: model.requests, model: "haiku", make: () => new ClaudeEngine({ apiKey: "sk-ant-stand-in", configDir, baseURL: model.url }) };
  }],
  ["Codex", hasCodex, () => {
    const model = scriptedModel(() => ({ say: "ok" }));
    closing.push(model.stop);
    const home = folder("nod-codex-");
    const signIn = new LinkedCodexSignIn(folder("nod-person-"));
    const at = { isSwitchedOn: () => true, find: () => codex, version: async () => programs.codex.tested };
    const args = ["-c", 'model_provider="scripted"', "-c", `model_providers.scripted={name="scripted",base_url="${model.url}",wire_api="responses",requires_openai_auth=false,request_max_retries=0,stream_max_retries=0}`];
    return { requests: model.requests, model: "gpt-5.6-luna", make: () => new CodexEngine({ at, home, signIn, args }) };
  }],
];

for (const [name, isHere, open] of real) {
  test.skipIf(!isHere)(`${name}: the copy of a chat hears once that it is a side chat, also when it starts again first`, async () => {
    const { requests, make, model } = open();
    const begin = async (options: Parameters<typeof chat>[2]) => {
      const c = chat(make(), undefined, { model, ...options });
      closing.push(() => c.runtime.close());
      await c.runtime.start();
      return c;
    };
    const main = await begin({});
    await main.say("MAIN WORDS");
    const conversationID = main.of("sessionStarted").at(-1)!.conversationID;
    const sideChat = copyOf(conversationID);

    const first = await begin({ cwd: main.cwd, sideChat });
    await first.runtime.close();
    // The app resumes no side chat that never had a turn, it copies again.
    const again = await begin({ cwd: main.cwd, stateDir: first.stateDir, sideChat });
    for (const text of ["SIDE ONE", "SIDE TWO"]) {
      await again.say(text);
      const request = JSON.stringify(requests.findLast((sent) => JSON.stringify(sent).includes(text)));
      expect(request).toContain("MAIN WORDS");
      expect(times(request)).toBe(1);
    }
    expect(again.of("failure")).toEqual([]);
  });
}
