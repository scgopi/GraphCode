import { afterEach, expect, test } from "bun:test";
import { mkdtempSync, readFileSync } from "node:fs";
import { connect } from "node:net";
import { join } from "node:path";
import { ControlSocket, type CommandHandler } from "../src/controlSocket";
import type { TurnResult } from "../src/engine";
import { EventLog } from "../src/eventLog";
import type { NodCommand } from "../src/protocol";
import { chat } from "./engineChat";
import { FakeEngine, until } from "./fakeEngine";

const closing: (() => unknown)[] = [];
afterEach(async () => {
  for (const close of closing.splice(0).reverse()) await close();
});

async function serve(handle: CommandHandler, beatMs?: number) {
  const control = new ControlSocket(join(mkdtempSync(join("/tmp", "nod-")), "control.sock"), handle, beatMs);
  await control.listen();
  closing.push(() => control.close());
  /** As the app asks: one connection, and nobody there once it is silent for `patienceMs`. */
  const ask = (command: NodCommand, patienceMs: number) =>
    new Promise<string>((resolve) => {
      let said = "";
      const socket = connect(control.path, () => socket.write(JSON.stringify(command) + "\n"));
      socket.setEncoding("utf8").setTimeout(patienceMs, () => (socket.destroy(), resolve("no reply")));
      socket.on("data", (more: string) => {
        said += more;
        if (said.includes("\n")) resolve((socket.destroy(), said));
      });
    });
  return ask;
}

async function idleChat(options: Parameters<typeof chat>[2] = {}, engine = new FakeEngine()) {
  const shortenings: ReturnType<typeof Promise.withResolvers<TurnResult>>[] = [];
  engine.compact = async (callbacks) => {
    const one = Promise.withResolvers<TurnResult>();
    shortenings.push(one);
    const result = await one.promise;
    if (!result.failure && !result.interrupted) callbacks.compacted();
    return result;
  };
  const c = chat(engine, {}, options);
  closing.push(() => c.runtime.close());
  await c.runtime.start("one");
  await c.runtime.whenIdle();
  return { ...c, engine, shortenings, ask: await serve((command) => c.runtime.handle(command)) };
}

const done: TurnResult = { lastMessage: "" };
const failed = (message: string): TurnResult => ({ lastMessage: "", failure: { kind: "contextFull", message } });

test("shortening an idle chat is answered before it is over, and happens once however often it is asked", async () => {
  const c = await idleChat();
  for (let i = 0; i < 3; i++) expect(await c.ask({ type: "compact" }, 500)).toBe('{"ok":true}\n');
  expect(c.of("compacted")).toEqual([]);
  c.shortenings[0]!.resolve(done);
  await c.runtime.whenIdle();
  expect(c.shortenings).toHaveLength(1);
  expect(c.of("compacted")).toMatchObject([{ isAsked: true }]);
  expect(c.of("failure")).toEqual([]);
});

test("a message sent meanwhile begins its turn, and goes to the agent once the chat is shorter", async () => {
  const c = await idleChat();
  await c.ask({ type: "compact" }, 500);
  await c.ask({ type: "send", text: "two", delivery: "steer", attachments: [] }, 500);
  await until(() => c.of("turnStarted").length === 2);
  await Bun.sleep(50);
  expect(c.engine.turns).toEqual(["one"]);
  c.shortenings[0]!.resolve(done);
  await c.runtime.whenIdle();
  expect(c.engine.turns).toEqual(["one", "two"]);
});

test("Stop calls off a message that waits for the shortening", async () => {
  const c = await idleChat();
  c.engine.interrupt = async () => c.shortenings[0]!.resolve({ lastMessage: "", interrupted: true });
  await c.ask({ type: "compact" }, 500);
  await c.ask({ type: "send", text: "two", delivery: "steer", attachments: [] }, 500);
  await until(() => c.of("turnStarted").length === 2);
  const inside = c.runtime as unknown as { current?: object; writeConversation(): void };
  const { writeConversation } = inside;
  const saved: (object | undefined)[] = [];
  inside.writeConversation = () => (saved.push(inside.current), writeConversation.call(inside));
  expect(await c.ask({ type: "stop" }, 500)).toBe('{"ok":true}\n');
  await c.runtime.whenIdle();
  // Or a crash right then would send it after all.
  expect(saved.filter(Boolean)).toEqual([]);
  expect(c.engine.turns).toEqual(["one"]);
  expect(c.of("turnEnded").at(-1)).toMatchObject({ stopped: true });
  expect(c.of("failure")).toEqual([]);
});

test.each([false, true])("what came along with a message that is called off is not lost, kept as mail: %s", async (keepsMail) => {
  const c = await idleChat();
  Object.assign(c.engine, { keepsMail });
  c.engine.interrupt = async () => c.shortenings[0]!.resolve({ lastMessage: "", interrupted: true });
  (c.runtime as unknown as { addNote(note: string): void }).addNote("[graphcode] A NOTE");
  await c.ask({ type: "compact" }, 500);
  const hello: NodCommand = { type: "send", text: "[graphcode] a loop says hello", delivery: "steer", attachments: [] };
  if (keepsMail) await c.runtime.handle(hello);
  void c.runtime.handle({ type: "send", text: "two", delivery: "steer", attachments: [] });
  if (!keepsMail) void c.runtime.handle(hello);
  await until(() => c.of("turnStarted").length === 2);
  await c.runtime.handle({ type: "stop" });
  await c.runtime.whenIdle();
  await c.say("three");
  const heard = c.engine.turns.slice(1).join("\n");
  expect(heard.match(/a loop says hello/g)).toHaveLength(1);
  expect(heard.match(/A NOTE/g)).toHaveLength(1);
  expect(heard).toContain("three");
});

test("a fresh start waits for the shortening, and nothing is shortened while it writes its summary", async () => {
  const c = await idleChat();
  const summary = Promise.withResolvers<TurnResult>();
  await c.ask({ type: "compact" }, 500);
  let isAsked = false;
  c.engine.runTurn = () => ((isAsked = true), summary.promise);
  await c.ask({ type: "startFresh" }, 500);
  await Bun.sleep(50);
  expect(isAsked).toBe(false);
  c.shortenings[0]!.resolve(done);
  await until(() => isAsked);
  await c.ask({ type: "compact" }, 500);
  expect(c.shortenings).toHaveLength(1);
  summary.resolve({ lastMessage: "What was said." });
  await until(() => c.engine.restarts === 1);
});

test("the provider's program is not started again in the middle of a shortening", async () => {
  const c = await idleChat();
  let isRenewed = false;
  Object.assign(c.engine, { renew: async () => void (isRenewed = true) });
  await c.ask({ type: "compact" }, 500);
  const renewing = c.runtime.renewEngine(() => ({ mcpServers: {} }));
  await Bun.sleep(50);
  expect(isRenewed).toBe(false);
  c.shortenings[0]!.resolve(done);
  await renewing;
  expect(isRenewed).toBe(true);
});

test("a shortening that fails takes nothing from the turn that waited for it", async () => {
  const says = (met: boolean) => () => `{"clauses":[{"index":0,"met":${met},"evidence":"built"}]}`;
  const c = await idleChat({ loopType: "goal", goal: "It builds", maxGoalContinuations: 0 }, new FakeEngine([], [says(false), says(true)]));
  await c.ask({ type: "compact" }, 500);
  await c.ask({ type: "send", text: "two", delivery: "steer", attachments: [] }, 500);
  await until(() => c.of("turnStarted").length === 2);
  const answer = Promise.withResolvers<TurnResult>();
  c.engine.queueTurn(() => answer.promise);
  c.shortenings[0]!.resolve(failed("offline"));
  await until(() => c.engine.turns.length === 2);
  // So that a restart from here on carries it on.
  const { current } = JSON.parse(readFileSync(join(c.stateDir, "conversation.json"), "utf8")).waiting;
  expect(current).toMatchObject({ turn: 2, message: { text: "two" } });
  expect(current.isHeld).toBeUndefined();
  answer.resolve(done);
  await c.runtime.whenIdle();
  expect(c.of("goalCheck")).toHaveLength(2);
});

test("a shortening that fails is told, each time", async () => {
  const c = await idleChat();
  for (const why of ["offline", "still offline"]) {
    await c.ask({ type: "compact" }, 500);
    c.shortenings.at(-1)!.resolve(failed(why));
    await c.runtime.whenIdle();
  }
  expect(c.of("failure").map(({ message }) => message)).toEqual(["offline", "still offline"]);
});

test("no message is changed while the conversation is being shortened", async () => {
  const c = await idleChat();
  await c.ask({ type: "compact" }, 500);
  const change = c.runtime.handle({ type: "editMessage", turn: 1, text: "better", attachments: [] });
  change.catch(() => {});
  await Bun.sleep(50);
  expect(c.engine.rewinds).toEqual([]);
  c.shortenings[0]!.resolve(done);
  await expect(change).rejects.toThrow("can no longer go back");
  expect(c.engine.rewinds).toEqual([]);
});

test("whoever asks for something slow hears that Nod is at it, and then the true answer", async () => {
  const ask = await serve(async ({ type }) => {
    await Bun.sleep(400);
    if (type === "editMessage") throw new Error("refused");
  }, 50);
  const [yes, no] = await Promise.all([ask({ type: "checkGoal" }, 200), ask({ type: "editMessage", turn: 1, text: "x", attachments: [] }, 200)]);
  expect(yes).toMatch(/^ +\{"ok":true\}\n$/);
  expect(JSON.parse(no)).toEqual({ ok: false, error: "refused" });
});

test("the sign of life comes sooner than the daemon gives up", async () => {
  const ask = await serve(() => Bun.sleep(2300));
  expect(JSON.parse(await ask({ type: "checkGoal" }, 1900))).toEqual({ ok: true });
});

/** The runtime behind its real socket, asked as the app asks when an answer was lost: again, with the same id. */
async function twice(command: NodCommand, options: Parameters<typeof chat>[2] = {}, engine = new FakeEngine()) {
  const c = chat(engine, {}, options);
  closing.push(() => c.runtime.close());
  await c.runtime.start(options.goal ? undefined : "one");
  await c.runtime.whenIdle();
  const ask = await serve((it, id) => c.runtime.handle(it, id));
  const again = () => ask({ ...command, commandID: "id-1" } as never, 2000);
  return { ...c, engine, ask, answers: async () => [await again(), await again()].map((line) => JSON.parse(line)), atOnce: () => Promise.all([again(), again()]) };
}
const ok = { ok: true };

test("a message that is sent again after a lost answer is there once", async () => {
  const c = await twice({ type: "send", text: "two", delivery: "steer", attachments: [] });
  expect(await c.answers()).toEqual([ok, ok]);
  await c.runtime.whenIdle();
  expect(c.engine.turns).toEqual(["one", "two"]);
  await c.ask({ type: "send", text: "two", delivery: "steer", attachments: [] }, 2000);
  await c.runtime.whenIdle();
  expect(c.engine.turns).toEqual(["one", "two", "two"]);
});

test("also when Nod was ended before it could answer, and started again", async () => {
  const before = await twice({ type: "send", text: "two", delivery: "queue", attachments: [] });
  const cut = Promise.withResolvers<TurnResult>();
  before.engine.runTurn = () => cut.promise;
  before.engine.interrupt = async () => cut.resolve({ lastMessage: "", interrupted: true });
  await before.runtime.handle({ type: "send", text: "two", delivery: "queue", attachments: [] }, "id-1");
  const engine = new FakeEngine();
  const after = chat(engine, {}, { stateDir: before.stateDir, cwd: before.cwd, resume: "conv-1" });
  closing.push(() => after.runtime.close());
  await after.runtime.start();
  await after.runtime.handle({ type: "send", text: "two", delivery: "queue", attachments: [] }, "id-1");
  await after.runtime.whenIdle();
  expect(after.of("userMessage")).toEqual([]);
  expect(engine.turns).toHaveLength(1);
});

test("a message that could not be saved is taken when it comes again", async () => {
  const c = await twice({ type: "send", text: "two", delivery: "steer", attachments: [] });
  const inside = c.runtime as unknown as { writeConversation(): void; taken: string[] };
  const { writeConversation } = inside;
  inside.writeConversation = () => {
    throw new Error("disk full");
  };
  await expect(c.runtime.handle({ type: "send", text: "two", delivery: "steer", attachments: [] }, "id-2")).rejects.toThrow("disk full");
  inside.writeConversation = writeConversation;
  expect(inside.taken).toEqual([]);
});

test("a message is changed once, also when it is asked for again meanwhile", async () => {
  const c = await twice({ type: "editMessage", turn: 1, text: "better", attachments: [] });
  const rewind = c.engine.rewind.bind(c.engine);
  c.engine.rewind = async (mark) => (await Bun.sleep(100), rewind(mark));
  expect((await c.atOnce()).map((line) => JSON.parse(line))).toEqual([ok, ok]);
  expect(await c.answers()).toEqual([ok, ok]);
  await c.runtime.whenIdle();
  expect(c.engine.rewinds).toHaveLength(1);
  expect(c.engine.turns).toEqual(["one", "better"]);
});

test("the goal is judged once", async () => {
  const met = '{"clauses":[{"index":0,"met":true,"evidence":"built"}]}';
  const judge = Array.from({ length: 5 }, () => () => met);
  const c = await twice({ type: "checkGoal" }, { loopType: "goal", goal: "It builds" }, new FakeEngine([], judge));
  expect(c.of("goalCheck")).toHaveLength(1);
  expect(await c.answers()).toEqual([ok, ok]);
  expect(c.of("goalCheck")).toHaveLength(2);
});

test("a mail draft goes out once", async () => {
  const c = await twice({ type: "sendDraft", draftID: "d1", text: "hello" });
  new EventLog(join(c.stateDir, "events.jsonl")).append({ type: "mailDraft", draftID: "d1", toNodeID: "n2", text: "hello" } as never);
  const sent: unknown[] = [];
  const { graph } = c.runtime as unknown as { graph: { daemon: { graphCommand: unknown } } };
  graph.daemon = { graphCommand: async (_: string, command: unknown) => void sent.push(command) };
  expect(await c.answers()).toEqual([ok, ok]);
  expect(sent).toHaveLength(1);
  expect(c.of("mailSent")).toHaveLength(1);
});

test("Stop, sent again, does not stop what came after it", async () => {
  const c = await twice({ type: "stop" });
  await c.ask({ type: "stop", commandID: "id-1" } as never, 2000);
  let isStopped = false;
  c.engine.interrupt = async () => void (isStopped = true);
  c.engine.queueTurn(async () => (await Bun.sleep(100), { lastMessage: "" }));
  void c.say("two");
  await until(() => c.of("turnStarted").length === 2);
  await c.ask({ type: "stop", commandID: "id-1" } as never, 2000);
  await c.runtime.whenIdle();
  expect(isStopped).toBe(false);
});

test("an approved plan begins once", async () => {
  const steps = [{ id: "1", text: "Build it", files: [], editedByHuman: false }];
  const c = await twice({ type: "runPlan", planID: "p", mode: "here", steps });
  expect(await c.answers()).toEqual([ok, ok]);
  await c.runtime.whenIdle();
  expect(c.of("planResolved")).toHaveLength(1);
  expect(c.engine.turns).toHaveLength(2);
});

test("one that was refused is refused again in the same words", async () => {
  const c = await twice({ type: "editMessage", turn: 9, text: "x", attachments: [] });
  const [first, second] = await c.answers();
  expect(first.ok).toBe(false);
  expect(second).toEqual(first);
});

test("a Nod that is gone, or that hangs at a command, falls silent, and asking again buys it no time", async () => {
  const control = new ControlSocket(join(mkdtempSync(join("/tmp", "nod-")), "control.sock"), () => new Promise(() => {}), 50, 400);
  await control.listen();
  const ask = async () => {
    const since = performance.now();
    const answer = await new Promise<string>((resolve) => {
      const socket = connect(control.path, () => socket.write('{"type":"setModel","model":"m","commandID":"a"}\n'));
      socket.setTimeout(200, () => (socket.destroy(), resolve("no reply")));
      socket.on("error", () => resolve("gone")).on("close", () => resolve("gone"));
      socket.resume();
    });
    return { answer, ms: performance.now() - since };
  };
  const first = await ask();
  expect(first.answer).toBe("no reply");
  expect(first.ms).toBeWithin(500, 1200);
  const second = await ask();
  expect(second.answer).toBe("no reply");
  expect(second.ms).toBeLessThan(400);
  const asking = ask();
  await Bun.sleep(50);
  await control.close();
  expect((await asking).answer).toBe("gone");
  expect((await ask()).answer).toBe("gone");
});

test("a Nod that hangs at what is always quick is noticed as soon as before", async () => {
  const ask = await serve(() => new Promise(() => {}), 50);
  const since = performance.now();
  expect(await ask({ type: "send", text: "x", delivery: "steer", attachments: [] }, 200)).toBe("no reply");
  expect(performance.now() - since).toBeLessThan(400);
});
