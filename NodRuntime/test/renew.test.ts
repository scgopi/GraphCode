import { afterEach, describe, expect, setDefaultTimeout, test } from "bun:test";
import { existsSync } from "node:fs";
import { ClaudeEngine } from "../src/claudeEngine";
import { CodexEngine } from "../src/codexEngine";
import { CopilotEngine } from "../src/copilotEngine";
import { hostCopilotEnvironment } from "../src/credentials";
import { findProgram, programs, readVersion, versionFit } from "../src/installedEngine";
import type { Engine } from "../src/engine";
import { chat, folder, type Person } from "./engineChat";
import { until } from "./fakeEngine";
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
}

/** The second answer runs a command that writes down what the program has of the variable. */
const real: Record<string, (line: string) => Made> = {
  claude: (line) => {
    const model = scriptedClaude((_, index) => (index === 1 ? { call: [["Bash", { command: line, description: "x" }]] } : { say: `answer ${index}` }));
    closing.push(model.stop);
    return { engine: new ClaudeEngine({ apiKey: "sk-ant-stand-in", configDir: folder("nod-claude-"), baseURL: model.url }), model: "haiku", requests: model.requests };
  },
  copilot: (line) => {
    const model = scriptedCopilot(["answer 0", ["bash", { command: line, description: "x" }], "answer 2"]);
    closing.push(model.stop);
    return { engine: model.make(), model: "fake", requests: model.requests };
  },
  ...(hasCodex
    ? {
        codex: (line: string) => {
          const model = scriptedModel(inOrder([{ say: "answer 0" }, { run: `text(await tools.exec_command(${JSON.stringify({ cmd: line, sandbox_permissions: "require_escalated" })}))` }, { say: "answer 2" }]));
          closing.push(model.stop);
          const engine = new CodexEngine({
            at: { isSwitchedOn: () => true, find: () => found, version: async () => programs.codex.tested },
            home: folder("nod-codex-"),
            signIn: new LinkedCodexSignIn(folder("nod-person-")),
            args: ["-c", 'model_provider="scripted"', "-c", `model_providers.scripted={name="scripted",base_url="${model.url}",wire_api="responses",requires_openai_auth=false,request_max_retries=0,stream_max_retries=0}`],
          });
          return { engine, model: "gpt-5.6-luna", requests: model.requests };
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
});

test.each([["auto", true], ["reviewHunks", false]] as const)("Antigravity is started once more in the rules it had (%s), with the new variables", async (editsInWorktree, isAuto) => {
  const c = standInAgy({ offersAuto: true, turn: ({ say }) => say("ok") }, undefined, { settings: { editsInWorktree } });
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
  const engine = new CopilotEngine({ env: () => hostCopilotEnvironment(), client: (options) => (seen.push(options.env as never), client as never) });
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
  const session = { sessionId: "old", on: () => () => {}, disconnect: async () => {}, getEvents: async () => [], send: async () => {}, rpc: {} };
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
