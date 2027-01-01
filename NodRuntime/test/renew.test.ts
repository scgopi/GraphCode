import { afterEach, describe, expect, setDefaultTimeout, test } from "bun:test";
import { existsSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { ClaudeEngine } from "../src/claudeEngine";
import { CodexEngine } from "../src/codexEngine";
import { CopilotEngine } from "../src/copilotEngine";
import { hostCopilotEnvironment } from "../src/credentials";
import { findProgram, programs, readVersion, versionFit } from "../src/installedEngine";
import type { Engine } from "../src/engine";
import { chat, folder, type Person } from "./engineChat";
import { FakeEngine, until } from "./fakeEngine";
import { LinkedCodexSignIn } from "./linkedSignIn";
import { scriptedClaude } from "./scriptedClaude";
import { scriptedCopilot } from "./scriptedCopilot";
import { inOrder, scriptedModel } from "./scriptedModel";
import { standInAgy } from "./standInAgy";

setDefaultTimeout(60_000);

const closing: (() => unknown)[] = [];
afterEach(async () => {
  for (const close of closing.splice(0).reverse()) await close();
  delete process.env.SAID_LATER;
});

const allow: Person = { permission: () => "allowOnce", hunk: () => "accept" };
const LINE = 'printf %s "$SAID_LATER" > "$OUT"';
const found = process.env.NOD_CODEX ?? findProgram("codex");
const hasCodex = found !== undefined && (process.env.NOD_CODEX !== undefined || versionFit(await readVersion(found), programs.codex) === "tested");

interface Made {
  engine: Engine;
  model: string;
  requests: any[];
  /** The same program on the same folders, as after a restart of the chat. */
  again: () => Engine;
}

/** The second answer runs a command that writes down what the program has of the variable. */
const real: Record<string, (line: string) => Made> = {
  claude: (line) => {
    const model = scriptedClaude((_, index) => (index === 1 ? { call: [["Bash", { command: line, description: "x" }]] } : { say: `answer ${index}` }));
    closing.push(model.stop);
    const configDir = folder("nod-claude-");
    const again = () => new ClaudeEngine({ apiKey: "sk-ant-stand-in", configDir, baseURL: model.url });
    return { engine: again(), again, model: "haiku", requests: model.requests };
  },
  copilot: (line) => {
    const model = scriptedCopilot(["answer 0", ["bash", { command: line, description: "x" }], "answer 2"]);
    closing.push(model.stop);
    return { engine: model.make(), again: model.make, model: "fake", requests: model.requests };
  },
  ...(hasCodex
    ? {
        codex: (line: string) => {
          const model = scriptedModel(inOrder([{ say: "answer 0" }, { run: `text(await tools.exec_command(${JSON.stringify({ cmd: line, sandbox_permissions: "require_escalated" })}))` }, { say: "answer 2" }]));
          closing.push(model.stop);
          const home = folder("nod-codex-");
          const again = () => new CodexEngine({
            at: { isSwitchedOn: () => true, find: () => found, version: async () => programs.codex.tested },
            home,
            signIn: new LinkedCodexSignIn(folder("nod-person-")),
            args: ["-c", 'model_provider="scripted"', "-c", `model_providers.scripted={name="scripted",base_url="${model.url}",wire_api="responses",requires_openai_auth=false,request_max_retries=0,stream_max_retries=0}`],
          });
          return { engine: again(), again, model: "gpt-5.6-luna", requests: model.requests };
        },
      }
    : {}),
};

const later = () => {
  process.env.SAID_LATER = "from the shell";
  return { mcpServers: {} };
};

describe.each(Object.keys(real))("the real %s started again between two turns", (name) => {
  function begin() {
    const cwd = folder();
    const out = `${cwd}/out.txt`;
    const made = real[name]!(LINE.replace("$OUT", out));
    const c = chat(made.engine, allow, { cwd, model: made.model });
    closing.push(() => c.runtime.close());
    return { ...c, ...made, out };
  }
  const ids = (c: ReturnType<typeof begin>) => new Set(c.of("sessionStarted").map(({ conversationID }) => conversationID)).size;

  test("goes on in the same conversation, with the variables the shell said later", async () => {
    const c = begin();
    await c.runtime.start("FIRST WORDS");
    await c.runtime.whenIdle();
    await c.runtime.renewEngine(later);
    await c.say("SECOND WORDS");
    expect(c.of("failure")).toEqual([]);
    expect(existsSync(c.out)).toBe(true);
    expect(c.read("out.txt")).toBe("from the shell");
    const sent = JSON.stringify(c.requests.at(-1));
    expect(["FIRST WORDS", "answer 0", "SECOND WORDS"].map((words) => sent.split(words).length - 1)).toEqual([1, 1, 1]);
    expect(ids(c)).toBe(1);
  });

  test("a chat nobody wrote in yet takes its first message once", async () => {
    const c = begin();
    await c.runtime.start();
    await c.runtime.renewEngine(later);
    await c.say("FIRST WORDS");
    expect(c.of("failure")).toEqual([]);
    expect(JSON.stringify(c.requests.at(-1)).split("FIRST WORDS")).toHaveLength(2);
    expect(c.of("turnEnded")).toHaveLength(1);
  });

  test("a copy of a chat that nobody wrote in yet still knows what it was copied from", async () => {
    const c = begin();
    await c.runtime.start("FIRST WORDS");
    await c.runtime.whenIdle();
    const copy = chat(c.again(), allow, { cwd: c.cwd, model: c.model, inherit: { kind: "fork", fromNodeID: "node-0", text: "", attachments: [], fork: { conversationID: c.of("sessionStarted")[0]!.conversationID, messageID: "m" } } as never });
    closing.push(() => copy.runtime.close());
    // Its first message waits for the shell, and the second start comes before it.
    const answered = Promise.withResolvers<void>();
    copy.runtime.holdFirstTurn(answered.promise, 20_000, true);
    await copy.runtime.start();
    await copy.runtime.renewEngine(later);
    answered.resolve();
    await copy.say("SECOND WORDS");
    expect(copy.of("failure")).toEqual([]);
    const sent = JSON.stringify(c.requests.find((request) => JSON.stringify(request).includes("SECOND WORDS")));
    expect(sent).toContain("FIRST WORDS");
  });

  test("and has the same conversation after a restart, with nothing told a second time", async () => {
    const c = begin();
    await c.runtime.start();
    await c.runtime.renewEngine(later);
    expect(c.of("sessionStarted").at(-1)!.conversationID).toBe(c.engine.openConversation!);
    await c.say("FIRST WORDS");
    await c.runtime.close();
    const saved = JSON.parse(readFileSync(join(c.stateDir, "conversation.json"), "utf8")).conversationID;
    expect(c.of("sessionStarted").at(-1)!.conversationID).toBe(saved);
    const d = chat(c.again(), allow, { cwd: c.cwd, stateDir: c.stateDir, model: c.model, resume: saved });
    closing.push(() => d.runtime.close());
    await d.runtime.start();
    await d.say("SECOND WORDS");
    expect(d.of("failure")).toEqual([]);
    expect(d.of("sessionStarted").map(({ conversationID, resumed }) => [conversationID, resumed])).toEqual([[saved, true]]);
    const sent = JSON.stringify(c.requests.find((request) => JSON.stringify(request).includes("SECOND WORDS")));
    expect(["FIRST WORDS", "answer 0", "SECOND WORDS"].map((words) => sent.split(words).length - 1)).toEqual([1, 1, 1]);
  });
});

test.each([["auto", true], ["reviewHunks", false]] as const)("Antigravity is started once more in the rules it had (%s), with the new variables", async (editsInWorktree, isAuto) => {
  const c = standInAgy({ offersAuto: true, turn: ({ say }) => say("ok") }, undefined, { settings: { editsInWorktree, asksNothing: {} } });
  closing.push(() => c.runtime.close());
  await c.runtime.start("one");
  await c.runtime.whenIdle();
  const starts = () => c.received().filter(({ started }) => started);
  const before = starts().length;
  await c.runtime.renewEngine(later);
  await c.say("two");
  expect(starts()).toHaveLength(before + 1);
  expect(starts().at(-1).started.includes("--sandbox")).toBe(isAuto);
  expect(starts().at(-1).env.SAID_LATER).toBe("from the shell");
  expect(c.messages()).toHaveLength(2);
  expect(new Set(c.of("sessionStarted").map(({ conversationID }) => conversationID)).size).toBe(1);
  await until(() => c.of("turnEnded").length === 2);
  expect(c.of("failure")).toEqual([]);
});

test("on a host Copilot starts again with what the shell said later, still without a token meant for others", async () => {
  const seen: (Record<string, string | undefined> | undefined)[] = [];
  const session = { sessionId: "s", on: () => () => {}, disconnect: async () => {}, getEvents: async () => [], rpc: {} };
  const client = { start: async () => {}, stop: async () => {}, createSession: async () => session, resumeSession: async () => session, rpc: { mcp: { config: { list: async () => ({ servers: {} }) }, discover: async () => ({ servers: [] }) } } };
  const engine = new CopilotEngine({ env: () => hostCopilotEnvironment(), client: (options) => (seen.push((options.runtime as { env?: never }).env), client as never) });
  await engine.start({ cwd: folder() });
  process.env.SAID_LATER = "from the shell";
  const token = process.env.GH_TOKEN;
  process.env.GH_TOKEN = "for others";
  await engine.renew({});
  if (token === undefined) delete process.env.GH_TOKEN;
  else process.env.GH_TOKEN = token;
  expect(seen.map((env) => [env?.SAID_LATER, env?.GH_TOKEN])).toEqual([[undefined, undefined], ["from the shell", undefined]]);
});

test.each(["written in", "resumed", "copied"])("a Copilot chat that was %s is never swapped for an empty one", async (kind) => {
  let isBroken = false;
  const made: string[] = [];
  const session = { sessionId: "old", on: () => () => {}, disconnect: async () => {}, getEvents: async () => [], send: async () => {}, rpc: { mcp: { moveLoadingToBackground: async () => {} } } };
  const client = { start: async () => {}, stop: async () => {}, createSession: async () => (made.push("new"), session), resumeSession: async (id: string) => { if (isBroken) throw new Error("busy"); made.push(id); return session; }, rpc: { sessions: { fork: async () => ({ sessionId: "old" }) }, mcp: { config: { list: async () => ({ servers: {} }) }, discover: async () => ({ servers: [] }) } } };
  const engine = new CopilotEngine({ client: () => client as never });
  await engine.start({ cwd: folder(), ...(kind === "resumed" ? { resume: "old" } : kind === "copied" ? { forkFrom: "main" } : {}) });
  if (kind === "written in") void engine.runTurn("words", [], {} as never);
  isBroken = true;
  await expect(engine.renew({})).rejects.toThrow("busy");
  isBroken = false;
  await engine.renew({});
  expect(made).toEqual([kind === "written in" ? "new" : "old", "old"]);
});

/** What beta 9 left behind: the id of the empty conversation that came before the second start. */
describe.skipIf(!hasCodex)("a Codex chat that was saved with a wrong id", () => {
  async function wrong(options: { isCopied?: boolean } = {}) {
    const made = real.codex!("true");
    const cwd = folder();
    const c = chat(made.engine, allow, { cwd, model: made.model });
    closing.push(() => c.runtime.close());
    await c.runtime.start("FIRST WORDS");
    await c.runtime.whenIdle();
    const right = c.of("sessionStarted")[0]!.conversationID;
    if (options.isCopied) {
      const copy = chat(made.again(), allow, { cwd, model: made.model, inherit: { kind: "fork", fromNodeID: "node-0", text: "COPIED", attachments: [], fork: { conversationID: right, messageID: "m" } } as never });
      await copy.runtime.start();
      await copy.runtime.whenIdle();
      await copy.runtime.close();
    }
    await c.runtime.close();
    const id = "01a2c855-b1b9-7000-8000-000000000000";
    const saved = join(c.stateDir, "conversation.json");
    const reopen = async (change: (saved: any) => void = () => {}) => {
      const now = { ...JSON.parse(readFileSync(saved, "utf8")), conversationID: id };
      change(now);
      writeFileSync(saved, JSON.stringify(now));
      const d = chat(made.again(), allow, { cwd, stateDir: c.stateDir, model: made.model, resume: id });
      closing.push(() => d.runtime.close());
      await d.runtime.start();
      await d.say("LATER WORDS");
      return { ...d, sent: JSON.stringify(made.requests.findLast((request) => JSON.stringify(request).includes("LATER WORDS"))), savedID: () => JSON.parse(readFileSync(saved, "utf8")).conversationID };
    };
    return { ...c, right, reopen, home: (made.engine as any).home as string };
  }

  test.each(["alone", "beside a copy of it", "beside a chat that names its turn"])("finds its own again, %s", async (kind) => {
    const c = await wrong({ isCopied: kind === "beside a copy of it" });
    if (kind === "beside a chat that names its turn") {
      const [file] = [...new Bun.Glob("sessions/**/*.jsonl").scanSync({ cwd: c.home, absolute: true })];
      const other = "01a2c855-0000-7000-8000-000000000001";
      const turn = c.of("turnEnded")[0]!.endMark!;
      const lines = readFileSync(file!, "utf8").replaceAll(c.right, other).replaceAll(turn, "01a2c855-0000-7000-8000-000000000002");
      writeFileSync(file!.replace(c.right, other), `${lines}${JSON.stringify({ type: "event_msg", payload: { type: "note", turn_id: turn } })}\n`);
    }
    const d = await c.reopen();
    expect(d.of("failure")).toEqual([]);
    expect([d.of("sessionStarted")[0]!.conversationID, d.savedID()]).toEqual([c.right, c.right]);
    expect(["FIRST WORDS", "answer 0", "LATER WORDS"].map((words) => d.sent.split(words).length - 1)).toEqual([1, 1, 1]);
  });

  test.each(["running", "started again"])("a copy that lost its own never goes on in the original: %s", async (kind) => {
    const made = real.codex!("true");
    const cwd = folder();
    const c = chat(made.engine, allow, { cwd, model: made.model });
    await c.runtime.start("FIRST WORDS");
    await c.runtime.whenIdle();
    await c.runtime.close();
    const original = c.of("sessionStarted")[0]!.conversationID;
    const fork = { conversationID: original, messageID: "m", mark: c.of("turnEnded")[0]!.endMark };
    const copy = chat(made.again(), allow, { cwd, model: made.model, inherit: { kind: "fork", fromNodeID: "node-0", text: "", attachments: [], fork } } as never);
    closing.push(() => copy.runtime.close());
    const answered = Promise.withResolvers<void>();
    copy.runtime.holdFirstTurn(answered.promise, 20_000, true);
    await copy.runtime.start();
    const own = copy.of("sessionStarted")[0]!.conversationID;
    expect(own).not.toBe(original);
    const files = () => [...new Bun.Glob("sessions/**/*.jsonl").scanSync({ cwd: (made.engine as any).home, absolute: true })];
    const lose = () => files().filter((file) => file.includes(own)).forEach((file) => rmSync(file));
    let last = copy;
    if (kind === "running") {
      lose();
      await copy.runtime.renewEngine(later);
      answered.resolve();
    } else {
      answered.resolve();
      await copy.runtime.close();
      lose();
      last = { ...copy, ...chat(made.again(), allow, { cwd, stateDir: copy.stateDir, model: made.model, resume: own }) };
      closing.push(() => last.runtime.close());
      await last.runtime.start();
    }
    await last.say("LATER WORDS");
    expect(readFileSync(files().find((file) => file.includes(original))!, "utf8")).not.toContain("LATER WORDS");
    expect(JSON.parse(readFileSync(join(copy.stateDir, "conversation.json"), "utf8")).conversationID).not.toBe(original);
  });

  test("and is not told again what a restart was about to tell it", async () => {
    const c = await wrong();
    const d = await c.reopen((saved) => (saved.note = "[graphcode] The conversation of this chat was lost. What was said, oldest first:\n\n<earlier>\nHuman: FIRST WORDS\n</earlier>\n\nANOTHER NOTE"));
    expect(d.sent).not.toContain("<earlier>");
    expect(d.sent).toContain("ANOTHER NOTE");
  });

  test.each(["there is no such file", "two files have it", "that conversation went on after it"])("goes on as before when %s", async (kind) => {
    const c = await wrong();
    const [file] = [...new Bun.Glob("sessions/**/*.jsonl").scanSync({ cwd: c.home, absolute: true })];
    if (kind === "two files have it") writeFileSync(file!.replace(c.right, "01a2c855-0000-7000-8000-000000000001"), readFileSync(file!, "utf8").replaceAll(c.right, "01a2c855-0000-7000-8000-000000000001"));
    else if (kind === "there is no such file") rmSync(file!);
    else writeFileSync(file!, `${readFileSync(file!, "utf8")}${JSON.stringify({ type: "turn_context", payload: { turn_id: "01a2c855-0000-7000-8000-000000000002" } })}\n`);
    const d = await c.reopen();
    expect(d.of("failure")).toMatchObject([{ message: expect.stringContaining("no longer has the conversation") }]);
    expect(d.sent).toContain("<earlier>");
    expect(d.sent).toContain("FIRST WORDS");
  });
});

test.each([[-32002, "gone"], [-32603, "Session not found: session-1"]])("an Antigravity chat nobody wrote in yet, which it does not keep (%p), goes on in the next one and saves that", async (code, message) => {
  const c = standInAgy({ turn: ({ say }) => say("ok"), refuses: { "session/resume": { code, message } } });
  closing.push(() => c.runtime.close());
  await c.runtime.start();
  await c.runtime.renewEngine(later);
  await c.say("FIRST WORDS");
  expect(c.of("failure")).toEqual([]);
  expect(c.messages()).toHaveLength(1);
  const used = c.sent("session/prompt").findLast(({ prompt }) => prompt[0].text.includes("FIRST WORDS")).sessionId;
  expect(JSON.parse(readFileSync(join(c.stateDir, "conversation.json"), "utf8")).conversationID).toBe(used);
  expect(c.of("sessionStarted").at(-1)!.conversationID).toBe(used);
});

test("but one that was written in is not given up", async () => {
  const c = standInAgy({ turn: ({ say }) => say("ok"), refuses: { "session/resume": { code: -32002, message: "gone" } } });
  closing.push(() => c.runtime.close());
  await c.runtime.start("FIRST WORDS");
  await c.runtime.whenIdle();
  await c.runtime.renewEngine(later);
  await c.say("SECOND WORDS");
  expect(c.of("failure").length).toBeGreaterThan(0);
  expect(c.messages()).toHaveLength(1);
});

test("a conversation that an engine opened without a word is saved before anything is said in it", async () => {
  const engine = Object.assign(new FakeEngine(), { openConversation: "conv-1" as string });
  const c = chat(engine);
  closing.push(() => c.runtime.close());
  await c.runtime.start();
  engine.openConversation = "conv-2";
  let saved = "";
  engine.queueTurn(() => {
    saved = JSON.parse(readFileSync(join(c.stateDir, "conversation.json"), "utf8")).conversationID;
    return { lastMessage: "ok" };
  });
  await c.say("go");
  expect(saved).toBe("conv-2");
  const types = c.records.map(({ type }) => type);
  expect(types.lastIndexOf("sessionStarted")).toBeLessThan(types.indexOf("turnStarted"));
});

test("an update that takes over is told of the conversation that is really open, and of all that was spent", async () => {
  const engine = Object.assign(new FakeEngine([(cb) => (cb.usage({ inputTokens: 40, outputTokens: 2, contextUsed: 0.1, costUSD: 0.7 }), { lastMessage: "ok" })]), { openConversation: "conv-1" });
  const taken: unknown[] = [];
  const successor = { isThere: () => false, isReady: async () => true, take: (id: string, { spent }: { spent: unknown }) => void taken.push([id, spent]), failed: () => {} };
  const c = chat(engine, {}, { successor: successor as never });
  closing.push(() => c.runtime.close());
  await c.runtime.start("one");
  await c.runtime.whenIdle();
  engine.openConversation = "conv-2";
  await until(() => {
    if (taken.length === 0) void c.runtime.handle({ type: "renew" });
    return taken.length > 0;
  });
  expect(taken[0]).toEqual(["conv-2", { costUSD: 0.7, tokens: 42 }]);
});
