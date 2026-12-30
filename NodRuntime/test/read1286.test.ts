import { afterEach, describe, expect, test } from "bun:test";
import { mkdirSync, mkdtempSync, readFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { EventLog } from "../src/eventLog";
import { PresenceReporter } from "../src/presence";
import type { NodEventRecord } from "../src/protocol";
import { defaultSettings } from "../src/settings";
import { NodRuntime, type LoopType } from "../src/runtime";
import { FakeEngine, tick, until } from "./fakeEngine";

/** What the runtime reads of Antigravity, with turns that are scripts. */
class AntigravityLike extends FakeEngine {
  readonly waitsForPerson = true;
  readonly keepsMail = true;
  readonly asksWhenAlone = true;
  readonly judgesNoGoals = true;
  readonly mailStartsTurn = true;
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


/** NodTranscript: receive, replaceQueue, startTurn, of this text. */
function app(records: any[], id: string) {
  let waits: string[] = []; const turns: { n: number; items: string[]; prompt?: string; open: boolean }[] = [];
  for (const r of records) {
    const last = turns.at(-1);
    if (r.type === "userMessage" && r.delivery === "steer") { if (last?.open) last.items.push(r.id); else waits.push(r.id); }
    if (r.type === "queueChanged") {
      if (r.forPerson) { const ids = r.forPerson.map((q: any) => q.id); if (last) last.items = last.items.filter((x) => !ids.includes(x)); waits = ids; }
      else waits = waits.filter((w) => !r.items.some((q: any) => q.id === w));
    }
    if (r.type === "turnStarted") { turns.push({ n: r.turn, items: waits.filter((w) => w !== r.messageID), prompt: r.messageID, open: true }); waits = []; }
    if (r.type === "turnEnded" && last) last.open = false;
  }
  return { inside: turns.filter((t) => t.items.includes(id)).map((t) => t.n), waits: waits.includes(id) };
}
const both = [["agy", () => new AntigravityLike(), "timed"], ["other", () => new FakeEngine(), "turn"]] as const;
const count = (text: string) => text.split("Heartbeat").length - 1;
const saved = (stateDir: string) => readFileSync(join(stateDir, "conversation.json"), "utf8");
for (const [name, make, loopType] of both) describe(name, () => {
  const busy = async () => {
    const engine = make(); let end = () => {};
    engine.queueTurn(() => new Promise((resolve) => (end = () => resolve({ lastMessage: "" }))));
    const c = setup(engine, loopType); await c.runtime.start("tidy"); await until(() => engine.turns.length === 1);
    return { ...c, engine, end: () => end() };
  };
  test("h: after a Stop the app is told that it is gone", async () => {
    const c = await busy();
    c.runtime.send(BEAT, "queue", [], "timer");
    const id = c.of("userMessage").find(({ text }) => text === BEAT)!.id;
    await c.runtime.stop(); c.end(); await c.runtime.whenIdle(); await tick(50);
    expect(c.engine.turns.length).toBe(1);
    expect(app(c.records, id)).toEqual({ inside: [], waits: false });
  });
  test("b: heartbeats while the engine cannot be reached do not pile up", async () => {
    const engine = make(); const e = engine as any; const c = setup(engine, loopType);
    await c.runtime.start(); await c.runtime.whenIdle();
    let ready = false; Object.defineProperty(e, "isReady", { get: () => ready, configurable: true });
    for (let n = 0; n < 5; n++) { c.runtime.send(BEAT, "queue", [], "timer"); await tick(20); await c.runtime.whenIdle(); }
    ready = true; c.runtime.send(BEAT, "queue", [], "timer"); await tick(20); await c.runtime.whenIdle();
    expect(count(engine.turns.at(-1)!)).toBeLessThanOrEqual(2);
  });
  test("q: a restart with one waiting: one turn, and no second waits", async () => {
    const c = await busy();
    c.runtime.send(BEAT, "queue", [], "timer"); await c.runtime.close();
    const again = make(); const d = setup(again, loopType, {}, c.stateDir, c.cwd);
    await d.runtime.start(); d.runtime.send(BEAT, "queue", [], "timer"); d.runtime.send(BEAT, "queue", [], "timer"); await tick(100);
    const q = (d.runtime as any).queue.length;
    const beats = again.turns.filter((t: string) => t.includes("Heartbeat")).length;
    expect(beats + q).toBeLessThanOrEqual(2);
  });
  test("mail and heartbeat together, each once", async () => {
    const c = await busy();
    c.runtime.send(BEAT, "queue", [], "timer"); c.runtime.send("[graphcode] m1", "queue"); c.runtime.send("p1", "steer"); c.runtime.send("row1", "queue");
    c.end(); await tick(50); await c.runtime.whenIdle(); await tick(50);
    const all = c.engine.turns.join("\n");
    for (const w of ["Heartbeat", "m1", "p1", "row1"]) expect([w, all.split(w).length - 1]).toEqual([w, 1]);
  });
  test("v: a heartbeat that waits is not shown inside the turn that begins before it", async () => {
    const c = await busy();
    c.runtime.send(BEAT, "queue", [], "timer"); c.runtime.send("p1", "steer");
    const id = c.of("userMessage").find(({ text }) => text === BEAT)!.id;
    c.end(); await until(() => c.engine.turns.length >= 3); await c.runtime.whenIdle();
    expect(app(c.records, id)).toEqual({ inside: [], waits: false });
  });
});
