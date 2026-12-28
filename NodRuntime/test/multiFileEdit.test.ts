import { expect, test } from "bun:test";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import type { Authorization, FileEdit } from "../src/engine";
import { EventLog } from "../src/eventLog";
import { PresenceReporter } from "../src/presence";
import type { NodEventRecord } from "../src/protocol";
import { NodRuntime } from "../src/runtime";
import { defaultSettings, type NodSettings } from "../src/settings";
import { FakeEngine, until } from "./fakeEngine";

const lines = Array.from({ length: 30 }, (_, i) => `line ${i + 1}`).join("\n") + "\n";

type Staged = Extract<NodEventRecord, { type: "hunkStaged" }>;

function chat(settings: Partial<NodSettings> = { editsInWorktree: "reviewHunks" }, tokenCap = 0) {
  const cwd = realpathSync(mkdtempSync(join(tmpdir(), "nod-files-")));
  const stateDir = join(cwd, ".state", "main");
  mkdirSync(stateDir, { recursive: true });
  const log = new EventLog(join(stateDir, "events.jsonl"));
  const records: NodEventRecord[] = [];
  log.onRecord((r) => records.push(r));
  const engine = new FakeEngine([], [], "codex");
  const runtime = new NodRuntime({
    nodeID: "node-1", cwd, stateDir, loopType: "main", settings: { ...defaultSettings, tokenCap, ...settings }, engine, log,
    presence: new PresenceReporter("z", async () => {}, join(cwd, ".support")),
  });
  const path = (name: string) => join(cwd, name);
  for (const name of ["a.txt", "b.txt", "c.txt"]) writeFileSync(path(name), lines);
  let answer: Promise<Authorization> | undefined;
  const ask = (edits: FileEdit[]) =>
    engine.queueTurn(async (callbacks) => {
      answer = callbacks.authorize({ intent: { kind: "edit", path: edits[0]?.path ?? "" }, edits });
      await answer;
      return { lastMessage: "done" };
    });
  const staged = () => records.filter((r) => r.type === "hunkStaged") as Staged[];
  return { runtime, engine, records, path, ask, staged, answer: () => answer!, read: (name: string) => readFileSync(path(name), "utf8") };
}

test("every file of one edit is shown, and nothing is written before the last answer", async () => {
  const c = chat();
  c.ask([
    { path: c.path("a.txt"), after: lines.replace("line 2\n", "two\n").replace("line 28\n", "28!\n") },
    { path: c.path("b.txt"), after: undefined },
    { path: c.path("new.txt"), after: "hello\n" },
  ]);
  await c.runtime.start("go");
  await until(() => c.staged().length === 4);
  expect(c.staged().map((h) => h.file)).toEqual(["a.txt", "a.txt", "b.txt", "new.txt"]);
  for (const hunk of c.staged().slice(0, 3)) await c.runtime.handle({ type: "resolveHunk", hunkID: hunk.hunkID, decision: "accept" });
  expect(c.read("a.txt")).toBe(lines);
  expect(existsSync(c.path("b.txt"))).toBe(true);
  await c.runtime.handle({ type: "resolveHunk", hunkID: c.staged()[3]!.hunkID, decision: "accept" });
  expect(await c.answer()).toEqual({ allow: true });
  await c.runtime.whenIdle();
});

test("when one part is refused, Nod writes the accepted parts of every file and the tool is refused", async () => {
  const c = chat();
  c.ask([
    { path: c.path("a.txt"), after: lines.replace("line 2\n", "two\n").replace("line 28\n", "28!\n") },
    { path: c.path("b.txt"), after: undefined },
    { path: c.path("c.txt"), after: undefined },
    { path: c.path("new.txt"), after: "hello\n" },
  ]);
  await c.runtime.start("go");
  await until(() => c.staged().length === 5);
  const decisions = ["accept", "reject", "accept", "reject", "accept"] as const;
  for (const [i, hunk] of c.staged().entries()) await c.runtime.handle({ type: "resolveHunk", hunkID: hunk.hunkID, decision: decisions[i]! });
  const answer = await c.answer();
  expect(answer).toMatchObject({ allow: false });
  expect((answer as { message: string }).message).toContain("accepted 3 of 5 hunks");
  expect(c.read("a.txt")).toBe(lines.replace("line 2\n", "two\n"));
  expect(existsSync(c.path("b.txt"))).toBe(false);
  expect(c.read("c.txt")).toBe(lines);
  expect(c.read("new.txt")).toBe("hello\n");
  await c.runtime.whenIdle();
});

test("one file outside the folder refuses the whole edit before anything is shown", async () => {
  const c = chat();
  c.ask([{ path: c.path("a.txt"), after: "x\n" }, { path: "/private/tmp/nod-elsewhere.txt", after: "x\n" }]);
  await c.runtime.start("go");
  await c.runtime.whenIdle();
  expect(await c.answer()).toMatchObject({ allow: false });
  expect(c.staged()).toEqual([]);
});

test("what cannot be shown is refused: no file, one file twice, or a change with nothing to see", async () => {
  for (const make of [
    () => [],
    (c: ReturnType<typeof chat>) => [{ path: c.path("a.txt"), after: "x\n" }, { path: `${c.path("")}/./a.txt`, after: "y\n" }],
    (c: ReturnType<typeof chat>) => [{ path: c.path("a.txt"), after: "x\n" }, { path: c.path("empty.txt"), after: "" }],
  ] as ((c: ReturnType<typeof chat>) => FileEdit[])[]) {
    const c = chat();
    c.ask(make(c));
    await c.runtime.start("go");
    await c.runtime.whenIdle();
    expect(await c.answer()).toMatchObject({ allow: false });
    expect(c.staged()).toEqual([]);
  }
});

test("in Auto every file is listed as accepted and the tool writes them", async () => {
  const c = chat({ editsInWorktree: "auto" });
  c.ask([{ path: c.path("a.txt"), after: "x\n" }, { path: c.path("b.txt"), after: undefined }]);
  await c.runtime.start("go");
  await c.runtime.whenIdle();
  expect(await c.answer()).toEqual({ allow: true });
  expect(c.staged().map((h) => [h.file, h.autoAccepted])).toEqual([["a.txt", true], ["b.txt", true]]);
});

test("a token limit stops an engine that reports no dollars, also while a person watches", async () => {
  const c = chat({}, 1000);
  Object.assign(c.engine, { countsTokens: true });
  const usage = (tokens: number) => c.engine.queueTurn((callbacks) => {
    callbacks.usage({ inputTokens: tokens, outputTokens: 0, contextUsed: 0 });
    return { lastMessage: "ok" };
  });
  usage(900);
  await c.runtime.start("one");
  await c.runtime.whenIdle();
  usage(1800);
  c.runtime.send("two", "queue");
  await c.runtime.whenIdle();
  expect(c.records.some((r) => r.type === "failure")).toBe(false);
  usage(2900);
  c.runtime.send("three", "queue");
  await c.runtime.whenIdle();
  expect(c.records.find((r) => r.type === "failure")).toMatchObject({ kind: "spendCap", message: expect.stringContaining("1,000 tokens") });
  expect(c.engine.interrupted).toBe(1);
});

test("the token limit leaves engines with a bill of their own alone", async () => {
  const c = chat({}, 1000);
  c.engine.queueTurn((callbacks) => {
    callbacks.usage({ inputTokens: 5000, outputTokens: 0, contextUsed: 0 });
    return { lastMessage: "ok" };
  });
  await c.runtime.start("one");
  await c.runtime.whenIdle();
  expect(c.records.some((r) => r.type === "failure")).toBe(false);
});

test("a note for the agent waits until the engine can take it", async () => {
  const c = chat();
  const engine = c.engine as FakeEngine & { isReady?: boolean; wake?: () => Promise<undefined | { conversationID: string; model: string }> };
  engine.isReady = false;
  engine.wake = async () => undefined;
  engine.queueTurn(() => ({ lastMessage: "", failure: { kind: "engineError", message: "not installed" } }));
  await c.runtime.start();
  (c.runtime as unknown as { addNote(note: string): void }).addNote("[graphcode] remember this");
  c.runtime.send("one", "queue");
  await c.runtime.whenIdle();
  engine.wake = async () => {
    engine.isReady = true;
    return { conversationID: "conv-9", model: "m" };
  };
  c.runtime.send("two", "queue");
  await c.runtime.whenIdle();
  expect(engine.turns[1]).toMatch(/^\[graphcode\] remember this\n\n\[graphcode\] You could not be reached .*\none\n\ntwo$/);
  expect(c.records.filter((r) => r.type === "sessionStarted").at(-1)).toMatchObject({ engine: "codex", conversationID: "conv-9", resumed: false });
});
