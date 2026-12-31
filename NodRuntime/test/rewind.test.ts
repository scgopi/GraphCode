import { afterEach, describe, expect, test } from "bun:test";
import { spawn, type ChildProcess } from "node:child_process";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import type { Options, Query } from "@anthropic-ai/claude-agent-sdk";
import { ClaudeEngine } from "../src/claudeEngine";
import type { TurnCallbacks } from "../src/engine";
import { EventLog } from "../src/eventLog";
import { PresenceReporter } from "../src/presence";
import { elapsedSeconds, stopProcessesSince } from "../src/processes";
import type { NodEvent, NodEventRecord } from "../src/protocol";
import { NodRuntime, type RuntimeOptions } from "../src/runtime";
import { defaultSettings } from "../src/settings";
import { FakeEngine, tick, until, type TurnScript } from "./fakeEngine";

type Of<T extends NodEvent["type"]> = Extract<NodEventRecord, { type: T }>;

function chat(engine: FakeEngine, options: Partial<RuntimeOptions> & { root?: string } = {}) {
  const root = options.root ?? mkdtempSync(join(tmpdir(), "nod-rewind-"));
  const cwd = join(root, "project");
  const stateDir = join(root, "nod", "main");
  mkdirSync(cwd, { recursive: true });
  mkdirSync(stateDir, { recursive: true });
  const log = new EventLog(join(stateDir, "events.jsonl"));
  const records: NodEventRecord[] = [];
  log.onRecord((r) => records.push(r));
  const presence = new PresenceReporter("graphcode-node-1", async () => {}, join(root, "support"));
  const runtime = new NodRuntime({
    nodeID: "node-1",
    cwd,
    stateDir,
    loopType: "main",
    settings: { ...defaultSettings },
    engine,
    log,
    presence,
    ...options,
  });
  const all = <T extends NodEvent["type"]>(type: T) => records.filter((r): r is Of<T> => r.type === type);
  const say = async (text: string) => {
    await runtime.handle({ type: "send", text, delivery: "queue", attachments: [] });
    await runtime.whenIdle();
  };
  const kept = () => JSON.parse(readFileSync(join(stateDir, "conversation.json"), "utf8"));
  return { runtime, records, all, say, cwd, root, kept };
}

const writes =
  (file: string, after: string, stops = true): TurnScript =>
  async (cb) => {
    const reply = await cb.authorize({ intent: { kind: "edit", path: file }, edit: { path: file, after } });
    if (reply.allow) writeFileSync(file, after);
    if (stops) await new Promise(() => {});
    return { lastMessage: "ok" };
  };

describe("sending a message again", () => {
  test("goes back to before it, and the new one takes its place", async () => {
    const engine = new FakeEngine();
    const { runtime, all, say } = chat(engine);
    await runtime.start();
    for (const text of ["one", "two", "three"]) await say(text);
    await runtime.handle({ type: "editMessage", turn: 2, text: "two, better", attachments: [] });
    await runtime.whenIdle();
    expect(engine.rewinds).toEqual(["before-2"]);
    expect(all("rewound")).toMatchObject([{ fromTurn: 2, throughTurn: 3 }]);
    expect(engine.turns.at(-1)).toBe("two, better");
    expect(all("turnStarted").map((e) => e.turn)).toEqual([1, 2, 3, 4]);
    expect(all("sessionStarted").length).toBe(1);
    await expect(runtime.handle({ type: "editMessage", turn: 3, text: "gone", attachments: [] })).rejects.toThrow("can no longer go back");
    await runtime.handle({ type: "editMessage", turn: 1, text: "one, better", attachments: [] });
    expect(engine.rewinds.at(-1)).toBe("before-1");
  });

  test("a session the engine had to open again is said, and counts its costs from nothing", async () => {
    const engine = new FakeEngine();
    engine.reopened = { conversationID: "conv-9", model: "fake-model" };
    const { runtime, all, say, kept } = chat(engine);
    await runtime.start();
    await say("one");
    await runtime.handle({ type: "editMessage", turn: 1, text: "again", attachments: [] });
    await runtime.whenIdle();
    expect(all("sessionStarted").at(-1)).toMatchObject({ conversationID: "conv-9", resumed: true });
    expect(kept().conversationID).toBe("conv-9");
  });

  test("is refused while Nod works, and after the chat was shortened", async () => {
    const engine = new FakeEngine([() => ({ lastMessage: "ok" }), () => new Promise(() => {})]);
    const { runtime, say, all } = chat(engine);
    await runtime.start();
    await say("one");
    await runtime.handle({ type: "send", text: "two", delivery: "queue", attachments: [] });
    await until(() => all("turnStarted").length === 2);
    await expect(runtime.handle({ type: "editMessage", turn: 1, text: "x", attachments: [] })).rejects.toThrow("still working");
    await runtime.handle({ type: "stop" });
    await runtime.whenIdle();
    await runtime.handle({ type: "compact" });
    await runtime.whenIdle();
    await expect(runtime.handle({ type: "editMessage", turn: 1, text: "x", attachments: [] })).rejects.toThrow("can no longer go back");
    expect(engine.rewinds).toEqual([]);
  });

  test("still works after a restart, and turns go on being counted", async () => {
    const first = chat(new FakeEngine());
    await first.runtime.start();
    await first.say("one");
    await first.say("two");
    const engine = new FakeEngine();
    const second = chat(engine, { root: first.root, resume: "conv-1" });
    await second.runtime.start();
    expect(engine.started?.resumeMark).toBe("after-2");
    await second.say("three");
    expect(second.all("turnStarted")[0]?.turn).toBe(3);
    await second.runtime.handle({ type: "editMessage", turn: 2, text: "two, better", attachments: [] });
    expect(engine.rewinds).toEqual(["before-2"]);
  });
});

describe("starting fresh", () => {
  test("opens an empty conversation that is told the summary once", async () => {
    const engine = new FakeEngine([() => ({ lastMessage: "ok" }), () => ({ lastMessage: "We renamed Foo." })]);
    const { runtime, all, say, kept } = chat(engine);
    await runtime.start();
    await say("one");
    await runtime.handle({ type: "startFresh" });
    await until(() => all("compacted").length === 1);
    expect(engine.restarts).toBe(1);
    expect(all("sessionStarted").map((r) => r.sameRun)).toEqual([undefined, true]);
    expect(all("compacted").at(-1)).toMatchObject({ fromTurn: 1, throughTurn: 1 });
    expect(all("turnStarted").length).toBe(1);
    expect(kept().note).toContain("We renamed Foo.");
    await say("two");
    expect(engine.turns.at(-1)).toContain("We renamed Foo.");
    expect(kept().note).toBeUndefined();
    await say("three");
    expect(engine.turns.at(-1)).toBe("three");
  });

  test("is told what the person wrote, the goal and the edited files, also from before a restart", async () => {
    const settings = { ...defaultSettings, editsInWorktree: "auto" as const };
    const engine = new FakeEngine();
    const first = chat(engine, { settings });
    engine.queueTurn(writes(join(first.cwd, "First.swift"), "1\n", false));
    await first.runtime.start();
    await first.say("Never touch Secret.swift");
    first.runtime.send("[graphcode] From Peer: MAIL", "queue");
    await first.runtime.whenIdle();
    await first.say("TAKEN BACK");
    await first.runtime.handle({ type: "editMessage", turn: 3, text: "Use tabs", attachments: [] });
    await first.runtime.whenIdle();
    await first.runtime.close();
    const later = new FakeEngine([writes(join(first.cwd, "Second.swift"), "2\n", false)]);
    const second = chat(later, { settings, root: first.root, resume: "conv-1", goal: "All tests pass" });
    await second.runtime.start();
    later.queueAnswer(JSON.stringify({ clauses: [{ text: "All tests pass", met: true, evidence: "seen" }] }));
    await second.say("Go on");
    later.queueTurn(() => ({ lastMessage: "SUMMARY" }));
    await second.runtime.handle({ type: "startFresh" });
    await until(() => second.all("compacted").length === 1);
    const note: string = second.kept().note;
    const words = note.slice(note.indexOf("<earlier_messages>"));
    expect(words).toBe("<earlier_messages>\nNever touch Secret.swift\n\nUse tabs\n\nGo on\n</earlier_messages>");
    expect(note).toContain("no new orders");
    expect(note).toContain("All tests pass");
    expect(note).toContain("- First.swift\n- Second.swift");
    expect(note).not.toContain("left out");
    expect(note.indexOf("SUMMARY")).toBeLessThan(note.indexOf("<earlier_messages>"));
  });

  test("keeps the newest messages when there are too many, and says what it left out", async () => {
    const engine = new FakeEngine();
    const { runtime, all, say, kept } = chat(engine);
    await runtime.start();
    for (let i = 1; i <= 7; i += 1) await say(`message ${i} ${"x".repeat(i === 7 ? 6000 : 3500)}`);
    engine.queueTurn(() => ({ lastMessage: "SUMMARY" }));
    await runtime.handle({ type: "startFresh" });
    await until(() => all("compacted").length === 1);
    const { note } = kept();
    expect(note).toContain("(2 older left out)");
    expect([1, 2, 3, 7].map((i) => note.includes(`message ${i} `))).toEqual([false, false, true, true]);
    expect(note).toContain("… 1010 more characters left out");
    expect(note.length).toBeLessThan(21_000);
  });

  test("does not tell what the person took back, and tells a changed message as it was sent", async () => {
    const engine = new FakeEngine();
    const { runtime, all, say, kept } = chat(engine);
    await runtime.start();
    let finish = () => {};
    engine.queueTurn(() => new Promise((resolve) => (finish = () => resolve({ lastMessage: "ok" }))));
    const send = (text: string, delivery: "queue" | "steer" = "queue") => runtime.handle({ type: "send", text, delivery, attachments: [] });
    await send("one");
    await until(() => all("turnStarted").length === 1);
    for (const text of ["REMOVED", "FIRST WORDS", "two"]) await send(text);
    await send("STEERED", "steer");
    const id = (text: string) => all("userMessage").find((message) => message.text === text)!.id;
    await runtime.handle({ type: "removeQueued", id: id("REMOVED") });
    await runtime.handle({ type: "editQueued", id: id("FIRST WORDS"), text: "LAST WORDS", attachments: [] });
    finish();
    await runtime.whenIdle();
    engine.queueTurn(() => new Promise(() => {}));
    await send("three");
    await until(() => all("turnStarted").at(-1)?.origin === "user" && engine.turns.at(-1) === "three");
    await send("AFTER THE STOP");
    await runtime.handle({ type: "stop" });
    await runtime.whenIdle();
    await say("four");
    engine.queueTurn(() => ({ lastMessage: "SUMMARY" }));
    await runtime.handle({ type: "startFresh" });
    await until(() => all("compacted").length === 1);
    const words = /<earlier_messages>\n([^]*)\n<\/earlier_messages>/.exec(kept().note)![1]!;
    expect(words.split("\n\n")).toEqual(["one", "LAST WORDS", "two", "STEERED", "three", "AFTER THE STOP", "four"]);
  });

  test("does not tell what was taken back while a loop's message was answered", async () => {
    const engine = new FakeEngine();
    const { runtime, all, kept } = chat(engine);
    await runtime.start();
    const finish: (() => void)[] = [];
    for (let i = 0; i < 2; i++) engine.queueTurn(() => new Promise((resolve) => finish.push(() => resolve({ lastMessage: "ok" }))));
    const send = (text: string) => runtime.handle({ type: "send", text, delivery: "queue", attachments: [] });
    await send("one");
    await until(() => finish.length === 1);
    await send("[graphcode] Pricing: mail");
    finish[0]!();
    await until(() => finish.length === 2);
    await send("REMOVED");
    await runtime.handle({ type: "removeQueued", id: all("userMessage").at(-1)!.id });
    finish[1]!();
    await runtime.whenIdle();
    engine.queueTurn(() => ({ lastMessage: "SUMMARY" }));
    await runtime.handle({ type: "startFresh" });
    await until(() => all("compacted").length === 1);
    expect(/<earlier_messages>\n([^]*)\n<\/earlier_messages>/.exec(kept().note)![1]).toBe("one");
  });

  test("tells all of what shared one turn", async () => {
    const engine = new FakeEngine();
    const { runtime, all, kept } = chat(engine);
    for (const text of ["one", "two", "three"]) runtime.send(text, "steer");
    await runtime.start();
    await runtime.whenIdle();
    expect(engine.turns).toHaveLength(1);
    engine.queueTurn(() => ({ lastMessage: "SUMMARY" }));
    await runtime.handle({ type: "startFresh" });
    await until(() => all("compacted").length === 1);
    expect(/<earlier_messages>\n([^]*)\n<\/earlier_messages>/.exec(kept().note)![1]!.split("\n\n")).toEqual(["one", "two", "three"]);
  });

  test("tells what the agent got while its engine woke up", async () => {
    const engine = new FakeEngine();
    let wake = () => {};
    const waking = Object.assign(engine, { wake: () => new Promise<undefined>((resolve) => (wake = () => resolve(undefined))) });
    const { runtime, all, kept } = chat(engine);
    await runtime.start();
    const send = (text: string, delivery: "queue" | "steer" = "queue") => runtime.handle({ type: "send", text, delivery, attachments: [] });
    const remove = (text: string) => runtime.handle({ type: "removeQueued", id: all("userMessage").find((message) => message.text === text)!.id });
    await send("one");
    await send("REMOVED");
    await remove("REMOVED");
    await send("STEERED", "steer");
    waking.wake = async () => undefined;
    wake();
    await until(() => all("turnStarted").length > 0);
    await runtime.whenIdle();
    let finish = () => {};
    engine.queueTurn(() => new Promise((resolve) => (finish = () => resolve({ lastMessage: "ok" }))));
    await send("two");
    await until(() => engine.turns.at(-1) === "two");
    await send("REMOVED LATER");
    await remove("REMOVED LATER");
    finish();
    await runtime.whenIdle();
    expect(engine.turns.join()).toContain("STEERED");
    engine.queueTurn(() => ({ lastMessage: "SUMMARY" }));
    await runtime.handle({ type: "startFresh" });
    await until(() => all("compacted").length === 1);
    const words = /<earlier_messages>\n([^]*)\n<\/earlier_messages>/.exec(kept().note)![1]!;
    expect(words.split("\n\n")).toEqual(["one", "STEERED", "two"]);
  });

  test("loses no note that waits, and tells a message that came meanwhile only once", async () => {
    const engine = new FakeEngine();
    const { runtime, all, say, cwd } = chat(engine, { settings: { ...defaultSettings, editsInWorktree: "auto" } });
    await runtime.start();
    await say("one");
    engine.queueTurn(writes(join(cwd, "New.swift"), "new\n"));
    await runtime.handle({ type: "send", text: "two", delivery: "queue", attachments: [] });
    await until(() => existsSync(join(cwd, "New.swift")));
    await runtime.handle({ type: "stop" });
    await until(() => all("turnEnded").length === 2);
    await runtime.handle({ type: "undoEdits", turn: 2 });
    let finish = () => {};
    engine.queueTurn(() => new Promise((resolve) => (finish = () => resolve({ lastMessage: "SUMMARY" }))));
    await runtime.handle({ type: "startFresh" });
    await until(() => engine.turns.length === 3);
    await runtime.handle({ type: "send", text: "WAITS", delivery: "queue", attachments: [] });
    finish();
    await until(() => engine.turns.length === 4);
    await runtime.whenIdle();
    const told = engine.turns.slice(engine.turns.findIndex((text) => text.includes("SUMMARY"))).join("\n");
    expect(told).toContain("undid the edits of the stopped turn");
    expect(told.split("WAITS")).toHaveLength(2);
  });

  test("leaves the chat as it was when there is no summary", async () => {
    const engine = new FakeEngine([() => ({ lastMessage: "ok" }), () => ({ lastMessage: " " })]);
    const { runtime, all, say } = chat(engine);
    await runtime.start();
    await say("one");
    await runtime.handle({ type: "startFresh" });
    await until(() => all("failure").length === 1);
    expect(all("failure")[0]?.message).toContain("goes on as it was");
    expect(engine.restarts).toBe(0);
    expect(all("compacted")).toEqual([]);
    await say("two");
    expect(engine.turns.at(-1)).toBe("two");
  });
});

describe("a stopped fresh start", () => {
  test("ends the summary and keeps what was sent meanwhile", async () => {
    const engine = new FakeEngine([() => ({ lastMessage: "ok" }), () => new Promise(() => {})]);
    const { runtime, all, say } = chat(engine);
    await runtime.start();
    await say("one");
    await runtime.handle({ type: "startFresh" });
    await runtime.handle({ type: "stop" });
    await until(() => all("failure").length === 1);
    await say("two");
    expect(engine.turns.at(-1)).toBe("two");
    expect(engine.restarts).toBe(0);
  });
});

describe("another model provider", () => {
  test("is told what was said, and does not get the other one's conversation or model", async () => {
    const first = chat(new FakeEngine([(cb) => (cb.text("m1", "It is 42.", true), { lastMessage: "It is 42." })]));
    await first.runtime.start();
    await first.runtime.handle({ type: "setModel", model: "opus" });
    await first.say("What is it?");
    const engine = new FakeEngine([], [], "copilot");
    const second = chat(engine, { root: first.root, resume: "conv-1" });
    await second.runtime.start();
    expect(engine.started?.resume).toBeUndefined();
    expect(engine.started?.model).toBeUndefined();
    await second.say("And now?");
    expect(engine.turns[0]).toContain("Human: What is it?\n\nNod: It is 42.");
    await expect(second.runtime.handle({ type: "editMessage", turn: 1, text: "x", attachments: [] })).rejects.toThrow("can no longer go back");
  });
});

describe("forks and side chats", () => {
  const fork = { conversationID: "main", messageID: "m", mark: "before-3" };

  test("a fork copies the chat up to its mark, or starts from the brief when there is nothing to copy", async () => {
    const inherit = { kind: "fork" as const, text: "go on", attachments: [], fork };
    const engine = new FakeEngine();
    await chat(engine, { inherit }).runtime.start();
    expect(engine.started).toMatchObject({ forkFrom: "main", forkAt: "before-3" });
    const without = new FakeEngine();
    without.failsToFork = true;
    await chat(without, { inherit }).runtime.start();
    expect(without.started?.forkFrom).toBeUndefined();
  });

  test("a side chat that could not be copied is given the words, also later", async () => {
    const sideChat = { kind: "sideChat" as const, text: "Nod: built", attachments: [], fork: { conversationID: "main", messageID: "" } };
    const engine = new FakeEngine();
    engine.failsToFork = true;
    const first = chat(engine, { sideChat });
    await first.runtime.start();
    expect(engine.started?.systemAppend).toContain("Nod: built");
    const later = new FakeEngine();
    await chat(later, { sideChat, root: first.root, resume: "conv-1" }).runtime.start();
    expect(later.started?.systemAppend).toContain("Nod: built");
  });
});

test("a system that refuses the handover leaves the chat as it was, and it is not tried again at once", async () => {
  const steps: string[] = [];
  let isThere = true;
  const successor = { isThere: () => isThere, isReady: async () => true, take: () => void steps.push("take"), failed: () => void (steps.push("failed"), (isThere = false)) };
  const engine = new FakeEngine();
  engine.close = async () => void steps.push("close");
  const it = chat(engine, { successor, onLeaving: async () => void steps.push("leaving"), onStaying: async () => void steps.push("staying") });
  await it.runtime.start();
  await it.say("one");
  await it.say("two");
  expect(steps).toEqual(["leaving", "close", "take", "failed", "staying"]);
  expect(engine.turns).toEqual(["one", "two"]);
  expect(engine.started?.resume).toBe("conv-1");
  expect(it.all("sessionStarted").map(({ sameRun }) => sameRun)).toEqual([undefined, true]);
  expect(it.all("failure")).toEqual([]);
});

test("while somebody waits for an answer, nothing is handed over", async () => {
  const steps: string[] = [];
  const engine = new FakeEngine();
  engine.close = async () => void steps.push("close");
  const it = chat(engine, {
    successor: { isThere: () => true, isReady: async () => true, take: () => void steps.push("take"), failed: () => {} },
    onLeaving: async () => false,
    onStaying: async () => void steps.push("staying"),
  });
  await it.runtime.start();
  await it.say("one");
  expect(steps).toEqual(["staying"]);
  expect(engine.turns).toEqual(["one"]);
});

test.each(["before it is asked", "during the look at the new one", "while nobody is let in any more"])("shortening an idle chat is not cut: %s", async (when) => {
  const steps: string[] = [];
  let shortened = () => {};
  const engine = new FakeEngine();
  engine.close = async () => void steps.push("close");
  engine.compact = () => (steps.push("shorten"), new Promise((resolve) => (shortened = () => resolve({ lastMessage: "" }))));
  const compact = () => void it.runtime.handle({ type: "compact" });
  const successor = {
    isThere: () => false,
    isReady: async () => (steps.push("look"), when.startsWith("during") && compact(), true),
    take: () => void steps.push("take"),
    failed: () => {},
  };
  const it = chat(engine, { successor, onLeaving: async () => void (when.startsWith("while") && compact()), onStaying: async () => void steps.push("staying") });
  await it.runtime.start();
  await it.say("one");
  if (when.startsWith("before")) compact();
  await it.runtime.handle({ type: "renew" });
  await until(() => steps.includes("shorten"));
  await new Promise((resolve) => setTimeout(resolve, 50));
  expect(steps).toEqual({ b: ["shorten"], d: ["look", "shorten"], w: ["look", "shorten", "staying"] }[when[0]!]!);
  shortened();
  await it.say("two");
  expect(engine.turns.at(-1)).toContain("two");
});

describe("undoing a stopped turn", () => {
  async function stopped(setup: (cwd: string) => { file: string; after: string }, options = {}) {
    const engine = new FakeEngine();
    const it = chat(engine, { settings: { ...defaultSettings, editsInWorktree: "auto" }, ...options });
    const { file, after } = setup(it.cwd);
    engine.queueTurn(writes(file, after));
    await it.runtime.start();
    await it.runtime.handle({ type: "send", text: "go", delivery: "queue", attachments: [] });
    await until(() => existsSync(file) && readFileSync(file, "utf8") === after);
    await it.runtime.handle({ type: "stop" });
    await it.runtime.whenIdle();
    return { ...it, engine, file };
  }

  test("an installed Nod waits, because only this process can still undo them", async () => {
    let asked = 0;
    const successor = { isThere: () => false, isReady: async () => (asked++, false), take: () => {}, failed: () => {} };
    const it = await stopped((cwd) => ({ file: join(cwd, "A.swift"), after: "new\n" }), { successor });
    await it.runtime.handle({ type: "renew" });
    expect(asked).toBe(0);
    await it.runtime.handle({ type: "undoEdits", turn: 1 });
    await it.runtime.handle({ type: "renew" });
    await until(() => asked === 1);
  });

  test("puts the file back and tells the agent", async () => {
    const it = await stopped((cwd) => {
      writeFileSync(join(cwd, "A.swift"), "old\n");
      return { file: join(cwd, "A.swift"), after: "new\n" };
    });
    await it.runtime.handle({ type: "undoEdits", turn: 1 });
    expect(readFileSync(it.file, "utf8")).toBe("old\n");
    expect(it.all("hunkResolved").at(-1)?.decision).toBe("reject");
    await it.say("next");
    expect(it.engine.turns.at(-1)).toContain("undid the edits of the stopped turn");
    await expect(it.runtime.handle({ type: "undoEdits", turn: 1 })).rejects.toThrow("can no longer be undone");
  });

  test("is not taken up again by the next process, and neither is the turn", async () => {
    const engine = new FakeEngine();
    const { runtime, all, cwd, root, kept } = chat(engine, { settings: { ...defaultSettings, editsInWorktree: "auto" } });
    const file = join(cwd, "a.txt");
    writeFileSync(file, "1\n");
    engine.queueTurn(writes(file, "2\n"));
    await runtime.start("change it");
    await until(() => readFileSync(file, "utf8") === "2\n");
    await runtime.stop();
    await runtime.whenIdle();
    await runtime.handle({ type: "undoEdits", turn: all("turnEnded")[0]!.turn });
    expect(kept().waiting.current).toBeUndefined();
    await runtime.close();
    const next = new FakeEngine();
    const second = chat(next, { root, resume: "conv-1" });
    await second.runtime.start();
    await tick(20);
    expect(next.turns).toEqual([]);
    expect(readFileSync(file, "utf8")).toBe("1\n");
  });

  test("removes a file the turn made", async () => {
    const it = await stopped((cwd) => ({ file: join(cwd, "New.swift"), after: "new\n" }));
    await it.runtime.handle({ type: "undoEdits", turn: 1 });
    expect(existsSync(it.file)).toBe(false);
  });

  test("touches nothing when a file has changed since", async () => {
    const it = await stopped((cwd) => {
      writeFileSync(join(cwd, "A.swift"), "old\n");
      return { file: join(cwd, "A.swift"), after: "new\n" };
    });
    writeFileSync(it.file, "mine\n");
    await expect(it.runtime.handle({ type: "undoEdits", turn: 1 })).rejects.toThrow("has changed since");
    expect(readFileSync(it.file, "utf8")).toBe("mine\n");
  });
});

describe("stopping one command", () => {
  const started: ChildProcess[] = [];
  afterEach(() => started.splice(0).forEach((child) => child.kill("SIGKILL")));

  test("ends what began since, with its children, and nothing older", async () => {
    const older = spawn("sleep", ["30"]);
    started.push(older);
    await tick(2600);
    const since = Date.now();
    const command = spawn("sh", ["-c", "sleep 30; true"]);
    started.push(command);
    await tick(200);
    expect(await stopProcessesSince(since)).toBe(true);
    await until(() => command.exitCode !== null || command.signalCode !== null);
    expect(older.exitCode ?? older.signalCode).toBeNull();
  }, 10_000);

  test.each([
    ["answers late", 'said=$(/bin/ps "$@"); sleep 3; echo "$said"'],
    ["starts late", 'sleep 3; exec /bin/ps "$@"'],
    ["first gives the newest an age of a million years", `if [ ! -e "$0.asked" ]; then touch "$0.asked"; /bin/ps "$@" | sed 's/ 00:0[01]$/ 441077234-00:18:40/'; else exec /bin/ps "$@"; fi`],
  ])("ends the command and nothing older when ps %s", async (_, script) => {
    const folder = mkdtempSync(join(tmpdir(), "nod-ps-"));
    writeFileSync(join(folder, "ps"), `#!/bin/sh\n${script}\n`, { mode: 0o755 });
    const older = spawn("sleep", ["30"]);
    started.push(older);
    await tick(2600);
    const since = Date.now();
    const command = spawn("sleep", ["30"]);
    started.push(command);
    const path = process.env.PATH;
    process.env.PATH = `${folder}:${path}`;
    try {
      expect(await stopProcessesSince(since)).toBe(true);
    } finally {
      process.env.PATH = path;
    }
    await until(() => command.exitCode !== null || command.signalCode !== null);
    expect(older.exitCode ?? older.signalCode).toBeNull();
  }, 20_000);

  test.each([
    ["ps gives every process an age of a million years", 0, `/bin/ps "$@" | sed 's/[^ ]*$/441077234-00:18:40/'`],
    ["the clock was set an hour forward meanwhile", 3_600_000, 'exec /bin/ps "$@"'],
    ["the clock was set an hour back meanwhile", -3_600_000, 'exec /bin/ps "$@"'],
  ])("ends nothing older when %s", async (_, step, script) => {
    const folder = mkdtempSync(join(tmpdir(), "nod-ps-"));
    writeFileSync(join(folder, "ps"), `#!/bin/sh\n${script}\n`, { mode: 0o755 });
    const older = spawn("sleep", ["30"]);
    started.push(older);
    await tick(2600);
    const since = Date.now();
    started.push(spawn("sleep", ["30"]));
    const path = process.env.PATH;
    const { now } = Date;
    process.env.PATH = `${folder}:${path}`;
    Date.now = () => now() + step;
    try {
      await stopProcessesSince(since);
    } finally {
      Date.now = now;
      process.env.PATH = path;
    }
    await tick(300);
    expect(older.exitCode ?? older.signalCode).toBeNull();
  }, 20_000);

  test("does not take its own look at the processes for a command", async () => {
    await tick(2600);
    const since = Date.now();
    expect(await Promise.all([1, 2, 3].map(() => stopProcessesSince(since)))).toEqual([false, false, false]);
  }, 20_000);

  test("says so when nothing runs, such as before the command was allowed", async () => {
    await tick(2600);
    expect(await stopProcessesSince(Date.now())).toBe(false);
  }, 10_000);

  test("reads every form of elapsed time", () => {
    expect(["00:07", "01:02:03", "2-00:00:01"].map(elapsedSeconds)).toEqual([7, 3723, 172_801]);
  });

  test("is refused while its permission is not settled", async () => {
    const engine = new FakeEngine();
    engine.queueTurn(async (cb) => {
      cb.toolCall("c1", "Bash", { command: "rm -rf build" });
      await cb.authorize({ intent: { kind: "shell", command: "rm -rf build" } });
      return { lastMessage: "ok" };
    });
    const { runtime, all } = chat(engine);
    await runtime.start();
    await runtime.handle({ type: "send", text: "go", delivery: "queue", attachments: [] });
    await until(() => all("permissionAsked").length > 0);
    await expect(runtime.handle({ type: "stopCommand", callID: "c1" })).rejects.toThrow("not started yet");
    await runtime.handle({ type: "resolvePermission", askID: all("permissionAsked")[0]!.askID, decision: "deny" });
    await runtime.whenIdle();
  });

  test("is refused for a command that is over", async () => {
    const { runtime } = chat(new FakeEngine());
    await runtime.start();
    await expect(runtime.handle({ type: "stopCommand", callID: "none" })).rejects.toThrow("already over");
  });
});

describe("the Claude engine", () => {
  const callbacks = new Proxy({}, { get: () => () => undefined }) as unknown as TurnCallbacks;

  function claude() {
    const opened: Options[] = [];
    const replies: { uuid: string }[] = [];
    const query = ((args: { prompt: AsyncIterable<unknown>; options: Options }) => {
      opened.push(args.options);
      let isOpen = true;
      return {
        async *[Symbol.asyncIterator]() {
          for await (const _ of args.prompt) {
            if (!isOpen) return;
            const { uuid } = replies.shift()!;
            yield { type: "assistant", uuid, parent_tool_use_id: null, message: { id: uuid, content: [{ type: "text", text: "ok" }], usage: {} } };
            yield { type: "result", subtype: "success", result: "ok", total_cost_usd: 0.1, usage: {}, modelUsage: {} };
          }
        },
        interrupt: async () => {},
        setModel: async () => {},
        close: () => void (isOpen = false),
      } as unknown as Query;
    }) as unknown as typeof import("@anthropic-ai/claude-agent-sdk").query;
    const engine = new ClaudeEngine({ apiKey: "sk-test", configDir: mkdtempSync(join(tmpdir(), "nod-cfg-")), query });
    const say = async (uuid: string) => {
      replies.push({ uuid });
      await engine.runTurn("hi", [], callbacks);
      return engine.mark!;
    };
    return { engine, opened, say };
  }

  test("goes back to the entry before a turn, and to an empty conversation before the first", async () => {
    const { engine, opened, say } = claude();
    const { conversationID } = await engine.start({ cwd: "/tmp" });
    expect(opened[0]).toMatchObject({ sessionId: conversationID });
    const first = await say("a1");
    const second = await say("a2");
    expect(engine.endMark).toBe("a2");
    expect((await engine.rewind(second)).conversationID).toBe(conversationID);
    expect(opened[1]).toMatchObject({ resume: conversationID, resumeSessionAt: "a1" });
    const fresh = await engine.rewind(first);
    expect(fresh.conversationID).not.toBe(conversationID);
    expect(opened[2]).toMatchObject({ sessionId: fresh.conversationID });
    expect(opened[2]?.resume).toBeUndefined();
  });

  test("a copy ends at its mark, and can go back to where it began", async () => {
    const { engine, opened, say } = claude();
    const { conversationID } = await engine.start({ cwd: "/tmp", forkFrom: "main", forkAt: "a7" });
    expect(opened[0]).toMatchObject({ resume: "main", forkSession: true, sessionId: conversationID, resumeSessionAt: "a7" });
    const session = await engine.rewind(await say("b1"));
    expect(opened[1]).toMatchObject({ resume: "main", forkSession: true, sessionId: session.conversationID, resumeSessionAt: "a7" });
  });

  test("a copy that ends before the first message is empty", async () => {
    const { engine, opened } = claude();
    await engine.start({ cwd: "/tmp", forkFrom: "main", forkAt: "empty" });
    expect(opened[0]?.resume).toBeUndefined();
    const again = claude();
    await again.engine.start({ cwd: "/tmp", forkFrom: "middle", forkAt: "copy:main@a7" });
    expect(again.opened[0]).toMatchObject({ resume: "main", resumeSessionAt: "a7" });
  });
});
