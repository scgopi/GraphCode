import { afterEach, describe, expect, setDefaultTimeout, test } from "bun:test";
import { ClaudeEngine } from "../src/claudeEngine";
import { CodexEngine } from "../src/codexEngine";
import { findProgram, programs, readVersion, versionFit } from "../src/installedEngine";
import { defaultSettings } from "../src/settings";
import { chat, folder } from "./engineChat";
import { until } from "./fakeEngine";
import { LinkedCodexSignIn } from "./linkedSignIn";
import { humanWords, scriptedClaude } from "./scriptedClaude";
import { inOrder, scriptedModel } from "./scriptedModel";
import { standInAgy } from "./standInAgy";

setDefaultTimeout(60_000);

const LINE = "Claude did not stop, so Nod ended it. Your next message goes on in this chat.";
const LONGER = LINE.replace("ended it.", "ended it, and with it what earlier commands had left running.");
const ends: (() => void)[] = [];
afterEach(() => ends.splice(0).forEach((end) => end()));

const isAlive = (pid: number) => {
  const state = Bun.spawnSync(["ps", "-o", "stat=", "-p", String(pid)]).stdout.toString().trim();
  return state !== "" && !state.startsWith("Z");
};
const running = (mark: string) => Bun.spawnSync(["pgrep", "-f", `^sleep ${mark}$`]).stdout.toString().split("\n").filter(Boolean).map(Number);
const childOf = (name: string) => Number(Bun.spawnSync(["pgrep", "-nP", String(process.pid), name]).stdout.toString());
const soon = <T,>(work: Promise<T>, ms = 6000) => Promise.race([work.then(() => "over"), Bun.sleep(ms).then(() => "still waits")]);
const times = (text: string, part: string) => text.split(part).length - 1;
let count = 0;
const newMark = () => `${6000 + (process.pid % 1000)}.${(count += 1)}`;
const endLater = (pid: number, mark: string) =>
  ends.push(() => {
    for (const one of [pid, ...running(mark)]) try { process.kill(one, "SIGKILL"); } catch {}
  });
/** Nod's own process is gone 3 s after it began to close. */
async function closed(c: { runtime: { close(): Promise<unknown> } }, pid: number, mark: string) {
  const began = Date.now();
  const how = await soon(c.runtime.close(), 12_000);
  return { how, isInTime: Date.now() - began < 2700, commands: running(mark), isAlive: isAlive(pid) };
}
const allGone = { how: "over", isInTime: true, commands: [], isAlive: false };

describe("Claude Code", () => {
  type Fault = "never answers the Stop" | "answers and never ends the turn";
  const faults: Fault[] = ["never answers the Stop", "answers and never ends the turn"];

  function claude(command?: string, options: Parameters<typeof chat>[2] = {}, stopWaits: object | undefined = { stop: 700, close: 500 }) {
    const model = scriptedClaude((_, index) => (index === 0 && command ? { call: [["Bash", { command, description: "x" }]] } : { say: "done" }));
    const configDir = folder("nod-claude-");
    const make = () => new ClaudeEngine({ apiKey: "sk-ant-stand-in", configDir, baseURL: model.url, stopWaits } as ConstructorParameters<typeof ClaudeEngine>[0]) as any;
    const engine = make();
    const c = chat(engine, { permission: () => "allowOnce" }, { model: "haiku", ...options });
    ends.push(model.stop);
    const program = (): number => childOf("claude");
    return { c, engine, model, make, program };
  }
  async function atWork(fault: Fault) {
    const mark = newMark();
    const made = claude(`echo ran >> ran.txt; sleep ${mark}`);
    await made.c.runtime.start("go");
    await until(() => running(mark).length > 0, 20_000);
    const program = made.program();
    endLater(program, mark);
    if (fault === "never answers the Stop") process.kill(program, "SIGSTOP");
    else made.engine.q.interrupt = async () => {};
    return { ...made, mark, program };
  }
  const said = (request: any) => humanWords(request).join("\n");

  describe.each(faults)("that %s", (fault) => {
    test("is over at a Stop, with its command, and the next message goes on in the same conversation", async () => {
      const { c, model, mark, program } = await atWork(fault);
      const { conversationID } = c.of("sessionStarted")[0]!;
      c.runtime.send("[graphcode] a letter", "queue");
      const asked = model.requests.length;
      void c.runtime.stop();
      expect(await soon(until(() => c.of("turnEnded").length === 1, 60_000))).toBe("over");
      expect([running(mark), isAlive(program)]).toEqual([[], false]);
      expect(await soon(c.runtime.whenIdle(), 20_000)).toBe("over");
      await c.say("next");
      expect(c.of("failure").map(({ message }) => message)).toEqual([LINE]);
      expect(c.of("turnEnded")[0]).toMatchObject({ stopped: true });
      const words = said(model.requests.at(-1));
      expect([times(words, "go\n"), times(words, "a letter"), times(words, "next")]).toEqual([1, 1, 1]);
      expect(model.requests.length).toBe(asked + 2);
      expect(c.read("ran.txt")).toBe("ran\n");
      expect(new Set(c.of("sessionStarted").map((one) => one.conversationID))).toEqual(new Set([conversationID]));
      await c.runtime.close();
    });

    test("is over when the chat closes, with its command, and the chat can be taken up", async () => {
      const { c, model, make, mark, program } = await atWork(fault);
      expect(await closed(c, program, mark)).toEqual(allGone);
      expect(c.of("failure")).toEqual([]);
      const again = chat(make(), { permission: () => "allowOnce" }, { model: "haiku", cwd: c.cwd, stateDir: c.stateDir, resume: c.of("sessionStarted")[0]!.conversationID });
      await again.runtime.start();
      await again.runtime.whenIdle();
      await again.say("next");
      const words = said(model.requests.at(-1));
      expect([times(words, "A restart cut off your last turn"), times(words, "next")]).toEqual([1, 1]);
      expect(c.read("ran.txt")).toBe("ran\n");
      await again.runtime.close();
    });
  });

  test("that is silent and does nothing is over as well when the chat closes", async () => {
    const { c, program } = claude(undefined, {}, {});
    await c.runtime.start("go");
    await c.runtime.whenIdle();
    const pid = program();
    endLater(pid, "none");
    process.kill(pid, "SIGSTOP");
    expect(await closed(c, pid, "none")).toEqual(allGone);
  });

  test("that is silent before a turn has begun is over at a Stop", async () => {
    let approvals: "ask" | "auto" = "ask";
    const { c, engine, model, program } = claude(undefined, { model: "claude-opus-5-6", currentSettings: () => ({ ...defaultSettings, editsInWorktree: approvals === "auto" ? "auto" : "reviewHunks" }) } as object);
    await c.runtime.start("go");
    await c.runtime.whenIdle();
    const pid = program();
    endLater(pid, "none");
    process.kill(pid, "SIGSTOP");
    let isAsked = false;
    const { setPermissionMode } = engine.q;
    engine.q.setPermissionMode = (mode: string) => {
      isAsked = true;
      return setPermissionMode.call(engine.q, mode);
    };
    approvals = "auto";
    c.runtime.send("second", "queue");
    await until(() => isAsked, 20_000);
    void c.runtime.stop();
    expect(await soon(c.runtime.whenIdle())).toBe("over");
    await c.say("next");
    expect(times(said(model.requests.at(-1)), "next")).toBe(1);
    expect(c.of("failure").map(({ message }) => message)).toEqual([LINE]);
    await c.runtime.close();
  });

  test.each([
    ["left something running", true],
    ["left nothing", false],
  ])("whose earlier command %s says so only then", async (_, isLeft) => {
    const [server, mark] = [newMark(), newMark()];
    const model = scriptedClaude(async (_, index) => {
      // What begins with Claude counts as a tool server.
      if (index === 0) await Bun.sleep(3500);
      if (index === 0) return { call: [["Bash", { command: isLeft ? `sleep ${server}` : "sleep 0.1", description: "x", ...(isLeft ? { run_in_background: true } : {}) }]] };
      return index === 2 ? { call: [["Bash", { command: `sleep ${mark}`, description: "x" }]] } : { say: "ok" };
    });
    const engine = new ClaudeEngine({ apiKey: "sk-ant-stand-in", configDir: folder("nod-claude-"), baseURL: model.url, stopWaits: { stop: 700, close: 500 } });
    const c = chat(engine, { permission: () => "allowOnce" }, { model: "haiku" });
    ends.push(model.stop);
    await c.runtime.start("go");
    await c.runtime.whenIdle();
    void c.say("next");
    await until(() => running(mark).length > 0, 20_000);
    const pid = childOf("claude");
    endLater(pid, mark);
    endLater(pid, server);
    expect(running(server).length).toBe(isLeft ? 1 : 0);
    process.kill(pid, "SIGSTOP");
    await c.runtime.stop();
    await c.runtime.whenIdle();
    expect([running(server), running(mark)]).toEqual([[], []]);
    expect(c.of("failure").map(({ message }) => message)).toEqual([isLeft ? LONGER : LINE]);
    await c.runtime.close();
  });

  test("that stops in time stays, and nothing is said", async () => {
    const mark = newMark();
    const { c, program } = claude(`sleep ${mark}`);
    await c.runtime.start("go");
    await until(() => running(mark).length > 0, 20_000);
    const pid = program();
    endLater(pid, mark);
    await c.runtime.stop();
    await c.runtime.whenIdle();
    await Bun.sleep(1000);
    expect([isAlive(pid), program(), c.of("failure")]).toEqual([true, pid, []]);
    await c.runtime.close();
  });
});

const codexProgram = process.env.NOD_CODEX ?? findProgram("codex");
const fits = process.env.NOD_CODEX ? true : codexProgram ? versionFit(await readVersion(codexProgram), programs.codex) === "tested" : false;

describe.skipIf(!fits)("Codex", () => {
  test.each(["at work", "at work after a Stop", "at rest", "before it has said that the turn began"])("that is silent %s is over when the chat closes", async (when) => {
    const mark = newMark();
    const run = `text(await tools.exec_command(${JSON.stringify({ cmd: `sleep ${mark}`, sandbox_permissions: "require_escalated" })}))`;
    const model = scriptedModel(inOrder(when.startsWith("at work") ? [{ run }] : [{ say: "one" }]));
    ends.push(model.stop);
    const engine = new CodexEngine({
      at: { isSwitchedOn: () => true, find: () => codexProgram, version: async () => programs.codex.tested },
      home: folder("nod-codex-"),
      signIn: new LinkedCodexSignIn(folder("nod-person-")),
      args: ["-c", 'model_provider="scripted"', "-c", `model_providers.scripted={name="scripted",base_url="${model.url}",wire_api="responses",requires_openai_auth=false,request_max_retries=0,stream_max_retries=0}`],
    }) as any;
    const c = chat(engine, { permission: () => "allowOnce" }, { model: "gpt-5.6-luna" });
    await c.runtime.start("go");
    if (when.startsWith("at work")) await until(() => running(mark).length > 0, 20_000);
    else await c.runtime.whenIdle();
    const { pid } = engine.rpc.child;
    endLater(pid, mark);
    process.kill(pid, "SIGSTOP");
    if (when.startsWith("before")) {
      c.runtime.send("second", "queue");
      await until(() => engine.active !== undefined, 20_000);
      expect(engine.active.id).toBeUndefined();
    }
    if (when.endsWith("a Stop")) void c.runtime.stop();
    expect(await closed(c, pid, mark)).toEqual(allGone);
    expect(c.of("failure")).toEqual([]);
  });
});

describe("Antigravity", () => {
  test.each(["at work", "at rest"])("that is silent %s is over when the chat closes", async (when) => {
    const c = standInAgy({ turn: when === "at work" ? ({ sleep }) => sleep(60_000) : ({ say }) => say("ok") }, { permission: () => "allowOnce" });
    await c.runtime.start("one");
    if (when === "at work") await until(() => c.messages().length === 1, 10_000);
    else await c.runtime.whenIdle();
    const { pid } = (c.engine as any).rpc.child;
    endLater(pid, "none");
    process.kill(pid, "SIGSTOP");
    expect(await closed(c, pid, "none")).toEqual(allGone);
    expect(c.of("failure")).toEqual([]);
  });
});
