import { afterEach, describe, expect, test } from "bun:test";
import { CopilotEngine, type CopilotEngineOptions } from "../src/copilotEngine";
import { chat } from "./engineChat";
import { until } from "./fakeEngine";

type Listing = () => Promise<{ servers: { status: string }[] }>;
const servers = (...status: string[]) => ({ servers: status.map((one) => ({ status: one })) });
const never: Listing = () => new Promise(() => {});
const pending: Listing = async () => servers("connected", "pending");
const unready: [string, Listing][] = [["is never ready", pending], ["gives no answer", never]];

const open: { runtime: { close(): Promise<void> } }[] = [];
afterEach(async () => {
  for (const one of open.splice(0)) await one.runtime.close();
});

/** A whole chat over a Copilot that only lists its servers and takes messages. */
function begin(list: Listing, options: Partial<CopilotEngineOptions> = {}, before: object = {}) {
  const sent: string[] = [];
  const looks: string[] = [];
  let next = 0;
  const session = (sessionId: string) => {
    let tell = (_: object) => {};
    return {
      sessionId,
      on: (listener: typeof tell) => void (tell = listener),
      rpc: { mcp: { list: () => (looks.push(sessionId), list()) }, permissions: { setMode: async ({ mode }: object & { mode: string }) => ({ mode }) } },
      getEvents: async () => [],
      abort: async () => {},
      disconnect: async () => {},
      send: async ({ prompt }: { prompt: string }) => {
        sent.push(prompt);
        tell({ type: "session.idle", data: {} });
      },
    };
  };
  const client = { start: async () => {}, stop: async () => {}, listModels: async () => [], createSession: async () => session(`s${++next}`), resumeSession: async (id: string) => session(id) };
  const engine = new CopilotEngine({ keepsSignIns: true, client: () => client as any, ...options });
  const c = { ...chat(engine, {}, before), engine, sent, looks };
  open.push(c);
  return c;
}

const took = async (work: Promise<unknown>) => {
  const start = performance.now();
  await work;
  return performance.now() - start;
};

describe("a chat's first message waits for the tool servers", () => {
  test("until none is on its way, and the next message does not", async () => {
    let left = 3;
    const c = begin(async () => servers(left-- > 0 ? "pending" : "connected"));
    await c.runtime.start("one");
    await until(() => c.looks.length > 1);
    expect(c.sent).toEqual([]);
    await c.runtime.whenIdle();
    expect([c.sent.length, c.looks.length]).toEqual([1, 4]);
    await c.say("two");
    expect([c.sent.length, c.looks.length]).toEqual([2, 4]);
  });

  test.each([[[]], [["connected", "connected"]], [["needs-auth"]], [["failed", "disabled", "not_configured"]]])("not at all when they are %j", async (status) => {
    const c = begin(async () => servers(...status));
    await c.runtime.start("one");
    await c.runtime.whenIdle();
    expect([c.sent.length, c.looks.length]).toEqual([1, 1]);
  });

  test("in a new session and in a resumed chat too", async () => {
    const c = begin(async () => servers("connected"));
    await c.runtime.start("one");
    await c.runtime.whenIdle();
    await c.engine.restart();
    await c.say("two");
    expect(c.looks).toEqual(["s1", "s2"]);
    await c.runtime.close();
    let left = 2;
    const again = begin(async () => servers(left-- > 0 ? "pending" : "connected"), {}, { cwd: c.cwd, stateDir: c.stateDir, resume: "s1" });
    await again.runtime.start();
    await again.say("three");
    expect(again.looks).toEqual(["s1", "s1", "s1"]);
    expect(again.sent.at(-1)).toContain("three");
  });

  test.each(unready)("but not for ever for one that %s", async (_, list) => {
    const c = begin(list, { serverWait: 400 });
    await c.runtime.start();
    const ms = await took(c.say("one"));
    expect(ms).toBeGreaterThan(350);
    expect(ms).toBeLessThan(3000);
    const looks = c.looks.length;
    await c.say("two");
    expect([c.sent.length, c.looks.length]).toEqual([2, looks]);
  });

  test.each(unready)("and a stop ends it at once for one that %s: nothing is sent, the words stay", async (_, list) => {
    const c = begin(list);
    await c.runtime.start();
    c.runtime.send("the person's words", "queue");
    await until(() => c.looks.length > 0);
    expect(await took(c.runtime.stop().then(() => c.runtime.whenIdle()))).toBeLessThan(1000);
    expect(c.sent).toEqual([]);
    expect(c.of("userMessage")).toMatchObject([{ text: "the person's words" }]);
    expect(c.of("turnEnded")).toMatchObject([{ stopped: true }]);
    expect(c.of("failure")).toEqual([]);
    const looks = c.looks.length;
    c.runtime.send("more", "queue");
    await until(() => c.looks.length > looks);
    expect(c.sent).toEqual([]);
  });

  test("and a stop keeps the mail that was to begin the turn", async () => {
    let list = pending;
    const c = begin(() => list());
    await c.runtime.start();
    c.runtime.send("[graphcode] letter", "queue");
    await until(() => c.looks.length > 0);
    await c.runtime.stop();
    await c.runtime.whenIdle();
    expect(c.sent).toEqual([]);
    expect(c.of("queueChanged").at(-1)).toMatchObject({ forPerson: [{ text: "[graphcode] letter" }], waitsBecause: "stopped" });
    list = async () => servers("connected");
    await c.say("mine");
    expect(c.sent).toHaveLength(1);
    expect(c.sent[0]).toContain("letter");
    await c.say("mine");
    expect(c.sent[1]).not.toContain("letter");
  });

  test("and the end of the process loses nothing: the message goes out after the resume", async () => {
    const c = begin(pending);
    await c.runtime.start();
    c.runtime.send("one", "queue");
    await until(() => c.looks.length > 0);
    expect(await took(c.runtime.close())).toBeLessThan(1000);
    expect(c.sent).toEqual([]);
    const again = begin(async () => servers("connected"), {}, { cwd: c.cwd, stateDir: c.stateDir, resume: "s1" });
    await again.runtime.start();
    await again.runtime.whenIdle();
    expect(again.sent).toHaveLength(1);
    expect(again.sent[0]).toContain("one");
  });

  test("not when the servers cannot be listed, or no sign-in is kept", async () => {
    const broken = begin(async () => { throw new Error("no"); });
    await broken.runtime.start("one");
    await broken.runtime.whenIdle();
    expect([broken.sent.length, broken.looks.length]).toEqual([1, 1]);
    const host = begin(pending, { keepsSignIns: false });
    await host.runtime.start("one");
    await host.runtime.whenIdle();
    expect([host.sent.length, host.looks.length]).toEqual([1, 0]);
  });
});
