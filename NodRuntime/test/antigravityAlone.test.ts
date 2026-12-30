import { afterEach, describe, expect, test } from "bun:test";
import { mkdirSync, mkdtempSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { EventLog } from "../src/eventLog";
import { PresenceReporter } from "../src/presence";
import type { NodEventRecord } from "../src/protocol";
import { defaultSettings } from "../src/settings";
import { NodRuntime, type LoopType } from "../src/runtime";
import { FakeEngine, until } from "./fakeEngine";

/** What the runtime reads of Antigravity, with turns that are scripts. */
class AntigravityLike extends FakeEngine {
  readonly waitsForPerson = true;
  readonly keepsMail = true;
  readonly asksWhenAlone = true;
  readonly judgesNoGoals = true;
  constructor() {
    super([], [], "antigravity");
  }
}

const open: NodRuntime[] = [];
afterEach(async () => {
  for (const runtime of open.splice(0)) await runtime.close();
});

function setup(engine: FakeEngine, loopType: LoopType, more: { goal?: string; unattended?: boolean } = {}, after?: string, inCwd?: string) {
  const cwd = inCwd ?? mkdtempSync(join(tmpdir(), "nod-agy-alone-"));
  const stateDir = after ?? join(cwd, ".state", "main");
  mkdirSync(stateDir, { recursive: true });
  const log = new EventLog(join(stateDir, "events.jsonl"));
  const records: NodEventRecord[] = [];
  log.onRecord((r) => records.push(r));
  const labels: string[][] = [];
  const presence = new PresenceReporter("graphcode-node-1", async (args) => void labels.push(args), join(cwd, ".support"));
  const runtime = new NodRuntime({ nodeID: "node-1", cwd, stateDir, loopType, settings: defaultSettings, engine, log, presence, ...(after ? { resume: "conv-1" } : {}), ...more });
  open.push(runtime);
  const of = <T extends NodEventRecord["type"]>(type: T) => records.filter((r) => r.type === type) as Extract<NodEventRecord, { type: T }>[];
  return { runtime, records, labels, of, stateDir, cwd };
}

const BEAT = "[graphcode] Heartbeat — run one pass of your task now: tidy";

for (const [loopType, unattended] of [["timed", undefined], ["goal", true]] as const)
  test(`a ${loopType} loop${unattended ? " in a group" : ""} on Antigravity waits as Needs you instead of failing`, async () => {
    const engine = new AntigravityLike();
    let verdict: unknown;
    engine.queueTurn(async (cb) => {
      verdict = await cb.authorize({ intent: { kind: "shell", command: "swift package resolve" } });
      return { lastMessage: "done" };
    });
    const c = setup(engine, loopType, { unattended });
    await c.runtime.start("nightly deps");
    await until(() => c.of("permissionAsked").length === 1);
    expect(c.labels.some((args) => args.join(" ").includes("awaitingInput"))).toBe(true);
    expect(c.of("failure")).toEqual([]);
    await c.runtime.handle({ type: "resolvePermission", askID: c.of("permissionAsked")[0]!.askID, decision: "allowOnce" });
    await c.runtime.whenIdle();
    expect(verdict).toMatchObject({ allow: true });
    expect(c.of("failure")).toEqual([]);
  });

test("another engine in a timed loop still fails the run rather than wait", async () => {
  const engine = new FakeEngine();
  engine.queueTurn(async (cb) => {
    await cb.authorize({ intent: { kind: "shell", command: "swift package resolve" } });
    return { lastMessage: "", interrupted: true };
  });
  const c = setup(engine, "timed");
  await c.runtime.start("nightly deps");
  await c.runtime.whenIdle();
  expect(c.of("permissionAsked")).toEqual([]);
  expect(c.of("failure")[0]).toMatchObject({ kind: "permissionUnavailable" });
});

test("while a question waits, one heartbeat waits at most, and a loop's same words are kept", async () => {
  const engine = new AntigravityLike();
  engine.queueTurn(async (cb) => {
    await cb.authorize({ intent: { kind: "shell", command: "rm -rf build" } });
    return { lastMessage: "done" };
  });
  const c = setup(engine, "timed");
  await c.runtime.start("tidy");
  await until(() => c.of("permissionAsked").length === 1);
  for (let i = 0; i < 3; i++) c.runtime.send(BEAT, "queue", [], "timer");
  c.runtime.send(BEAT, "queue");
  const r = c.runtime as unknown as { queue: { origin?: string }[]; steerBuffer: { text: string }[] };
  expect(r.queue.filter(({ origin }) => origin === "timer").length).toBe(1);
  // The same words from a loop are mail, which goes along with the running turn.
  expect(r.steerBuffer.map(({ text }) => text)).toEqual([BEAT]);
  await c.runtime.handle({ type: "resolvePermission", askID: c.of("permissionAsked")[0]!.askID, decision: "deny" });
  await c.runtime.whenIdle();
  await until(() => engine.turns.length >= 2);
  await c.runtime.whenIdle();
  expect(engine.turns.join("\n").split("Heartbeat").length - 1).toBe(2);
});

test("a heartbeat starts a turn on Antigravity, where mail from another loop would wait for the person", async () => {
  const engine = new AntigravityLike();
  const c = setup(engine, "timed");
  await c.runtime.start();
  await c.runtime.whenIdle();
  c.runtime.send("[graphcode] mail from a loop", "queue");
  await c.runtime.whenIdle();
  expect(engine.turns).toEqual([]);
  c.runtime.send(BEAT, "queue", [], "timer");
  await c.runtime.whenIdle();
  expect(engine.turns.length).toBe(1);
  expect(engine.turns[0]).toContain("Heartbeat");
});

test("a goal on Antigravity is never judged, says how it ends, and is met when marked done", async () => {
  const engine = new AntigravityLike();
  const c = setup(engine, "goal", { goal: "the build is green" });
  await c.runtime.start();
  await c.runtime.whenIdle();
  expect(engine.asks).toEqual([]);
  expect(c.of("goalCheck")).toEqual([]);
  expect(engine.turns.length).toBe(1);
  expect(c.of("activity").map((a) => a.line)).toContain("Nothing checks this goal: the loop ends with graphcode node done or its check command.");
  await c.runtime.handle({ type: "markGoalDone" });
  await c.runtime.whenIdle();
  expect(c.of("goalCheck").at(-1)).toMatchObject({ met: true });
});

describe("a heartbeat turn that did not end well is not kept as mail", () => {
  const FIRST = "[graphcode] Heartbeat — run one pass of your task now: first";
  const SECOND = "[graphcode] Heartbeat — run one pass of your task now: second";
  const never = () => new Promise<never>(() => {});
  const onlySecond = (text: string | undefined) => [text?.includes("second"), text?.includes("first")];

  test("it failed", async () => {
    const engine = new AntigravityLike();
    engine.queueTurn(() => ({ lastMessage: "", failure: { kind: "engineError", message: "lost" } }));
    const c = setup(engine, "timed");
    await c.runtime.start();
    c.runtime.send(FIRST, "queue", [], "timer");
    await until(() => c.of("failure").length === 1);
    await c.runtime.whenIdle();
    c.runtime.send(SECOND, "queue", [], "timer");
    await until(() => engine.turns.length === 2);
    await c.runtime.whenIdle();
    expect(onlySecond(engine.turns[1])).toEqual([true, false]);
  });

  test("it was stopped while it opened", async () => {
    const engine = new AntigravityLike();
    const c = setup(engine, "timed");
    await c.runtime.start();
    c.runtime.send(FIRST, "queue", [], "timer");
    await c.runtime.stop();
    await c.runtime.whenIdle();
    c.runtime.send(SECOND, "queue", [], "timer");
    await until(() => engine.turns.some((text) => text.includes("second")));
    await c.runtime.whenIdle();
    expect(engine.turns.map(onlySecond)).toEqual([[true, false]]);
  });

  test("the process ended during it", async () => {
    const engine = new AntigravityLike();
    engine.queueTurn(never);
    const c = setup(engine, "timed");
    await c.runtime.start();
    c.runtime.send(FIRST, "queue", [], "timer");
    await until(() => engine.turns.length === 1);
    await c.runtime.close();
    const again = new AntigravityLike();
    const d = setup(again, "timed", {}, c.stateDir, c.cwd);
    await d.runtime.start();
    await d.runtime.whenIdle();
    d.runtime.send(SECOND, "queue", [], "timer");
    await until(() => again.turns.some((text) => text.includes("second")));
    await d.runtime.whenIdle();
    expect(again.turns.map(onlySecond)).toEqual([[true, false]]);
  });
});
