import { afterAll, afterEach, beforeAll, expect, setDefaultTimeout, test } from "bun:test";
import { copyFileSync, existsSync, mkdirSync, mkdtempSync, readFileSync, renameSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { connect } from "node:net";
import { join } from "node:path";
import type { NodCommand, NodEvent, NodEventRecord } from "../src/protocol";
import { resuming, takeHanded } from "../src/successor";

type Of<T extends NodEvent["type"]> = Extract<NodEventRecord, { type: T }>;

setDefaultTimeout(60_000);
const OLD = "a".repeat(16);
const NEW = "b".repeat(16);
const programs = mkdtempSync("/tmp/nod-su-p-");
const roots: string[] = [];
const started: Bun.Subprocess[] = [];

beforeAll(async () => {
  await Promise.all([OLD, NEW, "broken", "changing"].map(async (name) => {
    const build = Bun.spawn(["bun", "build", join(import.meta.dir, "scriptedRuntime.ts"), "--compile", "--define", `BUILD="${name}"`, "--outfile", join(programs, name)], { stdout: "ignore", stderr: "pipe" });
    if ((await build.exited) !== 0) throw new Error(await new Response(build.stderr).text());
  }));
});
afterEach(async () => {
  const ended = started.splice(0);
  for (const child of ended) child.kill("SIGKILL");
  await Promise.all(ended.map((child) => child.exited));
  for (const root of roots.splice(0)) {
    if (existsSync(join(root, "s/left"))) for (const pid of readFileSync(join(root, "s/left"), "utf8").trim().split("\n")) try { process.kill(Number(pid)); } catch {}
    rmSync(root, { recursive: true, force: true });
  }
});
afterAll(() => rmSync(programs, { recursive: true, force: true }));

const linesOf = (path: string) => (existsSync(path) ? readFileSync(path, "utf8").split("\n").filter(Boolean) : []);

/** A chat whose program is a file, as an installed one is, and can be replaced while it runs. */
function installed({ isLink = false, args = [] as string[], settings = {}, goal = "", env = {} } = {}) {
  const root = mkdtempSync("/tmp/nod-su-");
  roots.push(root);
  const [state, work, program] = [join(root, "s"), join(root, "w"), join(root, "current")];
  mkdirSync(state);
  mkdirSync(work);
  writeFileSync(join(root, "settings.json"), JSON.stringify({ nod: { shellAllowlist: [], ...settings } }));
  const put = (name: string) => {
    if (isLink) symlinkSync(join(programs, name), `${program}.new`);
    else copyFileSync(join(programs, name), `${program}.new`);
    renameSync(`${program}.new`, program);
  };
  put(OLD);
  if (goal) {
    writeFileSync(join(root, "goal"), goal);
    args = ["--loop-type", "goal", "--goal-file", join(root, "goal"), "--unattended", ...args];
  }
  const child = Bun.spawn([program, "--node", "n1", "--cwd", work, "--engine", "claude", "--prompt", goal ? "HOLD" : "FIRST", ...args], {
    env: { ...process.env, NOD_STATE: state, GRAPHCODE_SUPPORT_DIR: root, ZMX_SESSION: "", ...env },
    stdin: "pipe",
    stdout: "ignore",
    stderr: Bun.file(join(root, "stderr")),
  });
  started.push(child);
  const log = () => linesOf(join(state, "events.jsonl")).filter((line) => line.endsWith("}")).map((line) => JSON.parse(line) as NodEventRecord);
  const all = <T extends NodEvent["type"]>(type: T) => log().filter((record): record is Of<T> => record.type === type);
  const until = async (what: string, holds: () => boolean) => {
    const giveUp = performance.now() + 20_000;
    while (!holds()) {
      if (performance.now() > giveUp) throw new Error(`never: ${what}\n${linesOf(join(state, "builds"))}\n${log().slice(-8).map((record) => JSON.stringify(record)).join("\n")}`);
      await Bun.sleep(10);
    }
  };
  const once = (command: NodCommand) =>
    new Promise<{ ok: boolean; error?: string }>((resolve, reject) => {
      const socket = connect(join(state, "control.sock"));
      socket.on("error", reject);
      socket.on("data", (data) => (resolve(JSON.parse(String(data))), socket.end()));
      socket.on("close", () => reject(new Error("no answer")));
      socket.write(JSON.stringify(command) + "\n");
    });
  /** As the app does: what nobody took is sent again. */
  const command = async (command: NodCommand) => {
    for (;;) {
      try {
        return await once(command);
      } catch (error) {
        if ((error as Error).message === "no answer") throw error;
        await Bun.sleep(20);
      }
    }
  };
  return {
    root, state, put, all, until, command, child,
    builds: () => linesOf(join(state, "builds")).map((line) => line.split(" ")),
    said: () => linesOf(join(state, "received.jsonl")).map((line) => (JSON.parse(line) as { text: string }).text),
    send: async (text: string, delivery: "queue" | "steer" = "queue") => expect(await command({ type: "send", text, delivery, attachments: [] })).toEqual({ ok: true }),
    go: () => writeFileSync(join(state, "go"), ""),
    turns: (count: number) => until(`${count} turns`, () => all("turnEnded").length === count),
  };
}

test.each([false, true])("an update is taken up after the turn and before the next message (link: %p)", async (isLink) => {
  const nod = installed({ isLink });
  await nod.turns(1);
  await nod.send("HOLD two");
  await nod.until("turn 2", () => nod.all("turnStarted").length === 2);
  await nod.send("three");
  await nod.send("four");
  nod.put(NEW);
  await Bun.sleep(200);
  expect(nod.builds().length).toBe(1);
  nod.go();
  await nod.turns(4);
  expect(nod.said()).toEqual(["FIRST", "HOLD two", "three", "four"]);
  const [before, after] = nod.builds();
  expect(before).toEqual([OLD, String(nod.child.pid), "new"]);
  expect(after).toEqual([NEW, String(nod.child.pid), "handed"]);
  expect(nod.builds().length).toBe(2);
  const types = nod.all("sessionStarted");
  expect(types.map(({ resumed, sameRun, renews }) => [resumed, sameRun, renews])).toEqual([[false, undefined, true], [true, true, true]]);
  expect(types[1]!.seq).toBeGreaterThan(nod.all("turnEnded")[1]!.seq);
  expect(types[1]!.seq).toBeLessThan(nod.all("turnStarted")[2]!.seq);
  expect([...nod.all("failure"), ...nod.all("activity")]).toEqual([]);
  expect(readFileSync(join(nod.state, "running"), "utf8")).toBe(String(nod.child.pid));
  nod.child.kill("SIGTERM");
  expect(await nod.child.exited).toBe(0);
  expect(existsSync(join(nod.state, "running"))).toBe(false);
});

test("a chat that ends with an error nobody caught still says that it runs", async () => {
  const nod = installed({ env: { NOD_TEST_THROW: "1" } });
  await nod.turns(1);
  writeFileSync(join(nod.state, "throw"), "");
  expect(await nod.child.exited).not.toBe(0);
  expect(nod.child.signalCode).toBeNull();
  expect(readFileSync(join(nod.state, "running"), "utf8")).toBe(String(nod.child.pid));
});

test("an idle chat takes it up when asked, and a message right then arrives once", async () => {
  const nod = installed();
  await nod.turns(1);
  nod.put(NEW);
  expect(await nod.command({ type: "renew" })).toEqual({ ok: true });
  const sent = Array.from({ length: 30 }, (_, i) => `message ${i}.`);
  for (const text of sent) {
    await nod.send(text);
    await Bun.sleep(25);
  }
  await nod.turns(31);
  expect(nod.said()).toEqual(["FIRST", ...sent]);
  expect(nod.builds().map(([build]) => build)).toEqual([OLD, NEW]);
});

test("what the person allowed until a restart stays allowed, and is in no file", async () => {
  const nod = installed();
  await nod.turns(1);
  await nod.send("PERMIT one");
  await nod.until("the question", () => nod.all("permissionAsked").length === 1);
  await nod.command({ type: "resolvePermission", askID: nod.all("permissionAsked")[0]!.askID, decision: "alwaysAllow" });
  await nod.turns(2);
  nod.put(NEW);
  await nod.send("PERMIT two");
  await nod.turns(3);
  expect(nod.builds().length).toBe(2);
  expect(nod.all("permissionAsked").length).toBe(1);
  expect(readFileSync(join(nod.state, "conversation.json"), "utf8")).not.toContain("git push");
});

test("a run's limit counts what was spent before the update", async () => {
  const nod = installed({ goal: "HOLD until done", settings: { spendCapUSD: 1 }, env: { NOD_TEST_JUDGE: "no" } });
  await nod.until("turn 1", () => nod.all("turnStarted").length === 1);
  nod.put(NEW);
  nod.go();
  await nod.until("the limit", () => nod.all("failure").length > 0);
  expect(nod.builds().length).toBe(2);
  expect(nod.all("failure")[0]).toMatchObject({ kind: "spendCap", message: expect.stringContaining("$1.20 spent") });
  expect(nod.all("turnStarted").length).toBe(2);
});

test("one that cannot take over is left alone, and the chat goes on", async () => {
  const nod = installed();
  await nod.turns(1);
  nod.put("broken");
  await nod.send("two");
  await nod.turns(2);
  await nod.command({ type: "renew" });
  await nod.send("three");
  await nod.turns(3);
  expect(readFileSync(join(nod.root, "stderr"), "utf8")).toContain("could not take over");
  expect(nod.builds()).toEqual([[OLD, String(nod.child.pid), "new"]]);
  expect(nod.all("sessionStarted").length).toBe(1);
  expect(nod.all("failure")).toEqual([]);
});

test("a file that changed after its check does not take over", async () => {
  const nod = installed();
  await nod.turns(1);
  nod.put("changing");
  await nod.send("two");
  await nod.turns(2);
  expect(nod.builds()).toEqual([[OLD, String(nod.child.pid), "new"]]);
  expect(nod.said()).toEqual(["FIRST", "two"]);
  expect(readFileSync(join(nod.root, "stderr"), "utf8")).toContain("could not take over");
  expect(nod.all("failure")).toEqual([]);
});

test("a run's limit counts what was spent before a handover that did not work", async () => {
  const nod = installed({ goal: "HOLD until done", settings: { spendCapUSD: 1 }, env: { NOD_TEST_JUDGE: "no" } });
  await nod.until("turn 1", () => nod.all("turnStarted").length === 1);
  nod.put("changing");
  nod.go();
  await nod.until("the limit", () => nod.all("failure").length > 0 || nod.all("turnStarted").length > 2);
  expect(nod.all("sessionStarted").map(({ sameRun }) => sameRun)).toEqual([undefined, true]);
  expect(nod.all("failure")[0]).toMatchObject({ kind: "spendCap", message: expect.stringContaining("$1.20 spent") });
});

test("a command in the background is not ended", async () => {
  const nod = installed();
  await nod.turns(1);
  await nod.send("LEAVE it");
  await nod.turns(2);
  nod.put(NEW);
  await nod.command({ type: "renew" });
  await nod.send("three");
  await nod.turns(3);
  // The command was there before this turn, and is no less at work for it.
  await Bun.sleep(300);
  await nod.command({ type: "renew" });
  await Bun.sleep(1500);
  expect(nod.builds().length).toBe(1);
  const left = Number(readFileSync(join(nod.state, "left"), "utf8"));
  process.kill(left);
  await Bun.sleep(100);
  await nod.send("four");
  await nod.turns(4);
  expect(nod.builds().length).toBe(2);
});

test("an open question holds it back until the turn is over", async () => {
  const nod = installed();
  await nod.turns(1);
  await nod.send("ASK me");
  await nod.until("the question", () => nod.all("questionAsked").length === 1);
  nod.put(NEW);
  await nod.command({ type: "renew" });
  await Bun.sleep(300);
  expect(nod.builds().length).toBe(1);
  await nod.command({ type: "answerQuestion", askID: nod.all("questionAsked")[0]!.askID, answers: [{ questionID: "1", choices: ["A"] }] });
  await nod.turns(2);
  await nod.command({ type: "renew" });
  await nod.until("the new one", () => nod.builds().length === 2);
});

test("asked for while a waiting message is being changed, nothing happens", async () => {
  const nod = installed();
  await nod.turns(1);
  await nod.send("HOLD two");
  await nod.until("turn 2", () => nod.all("turnStarted").length === 2);
  await nod.send("three");
  await nod.command({ type: "holdQueued", id: nod.all("userMessage").find(({ text }) => text === "three")!.id });
  nod.go();
  await nod.turns(2);
  await Bun.sleep(200);
  nod.put(NEW);
  await nod.command({ type: "renew" });
  await Bun.sleep(500);
  expect(readFileSync(join(nod.root, "stderr"), "utf8")).toBe("");
  expect(nod.builds().length).toBe(1);
});

test("what only a beginning needs is not said again", () => {
  expect(resuming(["--node", "n", "--prompt", "Go", "--inherit=/x", "--resume", "old", "--goal-file", "g"], "c")).toEqual(["--node", "n", "--goal-file", "g", "--resume", "c"]);
});

test("what is handed over is taken out of the environment", () => {
  const env = { NOD_HANDED: '{"goalContinuations":2}', PATH: "/bin" } as NodeJS.ProcessEnv;
  expect(takeHanded(env)?.goalContinuations).toBe(2);
  expect(env).toEqual({ PATH: "/bin" });
  expect(takeHanded({ NOD_HANDED: "no" })).toBeUndefined();
});
