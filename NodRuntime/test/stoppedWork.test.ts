import { mkdirSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { afterEach, expect, test } from "bun:test";
import { chat } from "./engineChat";
import { until } from "./fakeEngine";
import { namedCommand } from "../src/namedCommand";
import { humanWords, scriptedCopilot } from "./scriptedCopilot";

// Copilot's own instructions name the tag as well.
const isNoticed = (words: string) => /<system_notification>\\n(Shell command|Detached shell)/.test(words);
const hasMessage = (body: any) => humanWords(body).some((words) => words.includes("the time"));
const running = (mark: string) => Bun.spawnSync(["pgrep", "-f", `^sleep ${mark}$`]).stdout.toString().split("\n").filter(Boolean).map(Number);
const ends: (() => void)[] = [];
afterEach(() => ends.splice(0).forEach((end) => end()));
let count = 0;

/** A server in the background, then a Stop. After the server's end the agent wants to go on with a step of its own. */
async function stopped(editsInWorktree: "auto" | "reviewHunks", isDetached = false, answerTakes = 0) {
  const mark = `${6000 + (process.pid % 1000)}.${(count += 1)}`;
  let asks = 0;
  let isTogether = false;
  let from = Infinity;
  const model = scriptedCopilot(async (body) => {
    asks += 1;
    const isNext = hasMessage(body);
    const isAnswered = JSON.stringify(body.messages).includes("It is noon.");
    const hasEnded = isNoticed(JSON.stringify(body.messages));
    const hasTried = JSON.stringify(body.messages).includes("touch WOKE");
    const last = JSON.stringify(body.messages.at(-1));
    if (asks === 1) return ["bash", { command: `sleep ${mark}`, description: "server", mode: "async", ...(isDetached ? { detach: true } : {}) }];
    if (asks === 2) return "It runs.";
    if (last.includes("the time") || (isNext && !isAnswered)) {
      from = Math.min(from, asks - 1);
      isTogether ||= isNoticed(JSON.stringify(body.messages).split("the time").at(-1)!);
      await Bun.sleep(answerTakes);
      return "It is noon.";
    }
    if (last.includes("work now")) return ["bash", { command: `sleep ${mark}0`, description: "x" }];
    if (hasEnded && !hasTried) {
      await Bun.sleep(600);
      return ["bash", { command: "touch WOKE", description: "x" }];
    }
    return isNext ? "Well." : "Done.";
  });
  const asked: string[] = [];
  const c = chat(model.makeKeeping(false, {}), { permission: (one: { subject: string }) => (asked.push(one.subject), "allowOnce") }, { model: "fake", settings: { editsInWorktree } } as any);
  ends.push(() => {
    for (const pid of running(mark)) process.kill(pid, "SIGKILL");
    void c.runtime.close().then(model.stop);
  });
  await c.runtime.start("go");
  await until(() => running(mark).length > 0 && asks >= 2, 20_000);
  await Bun.sleep(500);
  if (isDetached) {
    await c.runtime.whenIdle();
    void c.runtime.send("work now", "steer");
    await until(() => running(`${mark}0`).length > 0, 20_000);
    await Bun.sleep(300);
  }
  await c.runtime.stop();
  await c.runtime.whenIdle();
  asked.length = 0;
  return { c, asked, asks: () => asks, ofNext: () => model.requests.slice(from), isTogether: () => isTogether, end: () => running(mark).forEach((pid) => process.kill(pid, "SIGTERM")) };
}
const answers = ({ c }: Awaited<ReturnType<typeof stopped>>, turn: number) => (c.of("assistantText") as any[]).filter((one) => one.turn === turn).map(({ delta }) => delta).join("");
const stepsIn = (c: ReturnType<typeof chat>, turn: number) => (c.of("toolCall") as any[]).filter((one) => one.turn === turn).map(({ title }) => title);
/** Copilot can put its notice of a command's end behind the message it has just taken. It reads that command's output then, and the agent has both before it. */
function expectNothingWoke(chatNow: Awaited<ReturnType<typeof stopped>>) {
  expect([chatNow.c.has("WOKE"), chatNow.asked, answers(chatNow, 2), stepsIn(chatNow.c, 2)]).toEqual([false, [], "It is noon.", chatNow.isTogether() ? ["read_bash"] : []]);
  expect(new Set(chatNow.ofNext().map(hasMessage))).toEqual(new Set([true]));
  expect(chatNow.c.of("turnEnded").at(-1)!.stopped).toBeUndefined();
}

for (const mode of ["auto", "reviewHunks"] as const) {
  for (const [when, sayAfter] of [["just after it", 0], ["while the agent goes on", 300], ["before it", -30]] as const) {
    test(`what a Stop ended does not go on in the next message, sent ${when} (${mode})`, async () => {
      const chatNow = await stopped(mode);
      if (sayAfter < 0) void chatNow.c.runtime.send("What is the time?", "steer");
      if (sayAfter < 0) await Bun.sleep(-sayAfter);
      chatNow.end();
      await Bun.sleep(Math.max(sayAfter, 0));
      if (sayAfter >= 0) void chatNow.c.runtime.send("What is the time?", "steer");
      await until(() => answers(chatNow, 2).includes("noon"), 15_000);
      await Bun.sleep(1500);
      await chatNow.c.runtime.whenIdle();
      expectNothingWoke(chatNow);
    }, 60_000);
  }

  test(`what a Stop ended does not go on when its command ends during the next answer (${mode})`, async () => {
    const chatNow = await stopped(mode, false, 2000);
    const before = chatNow.asks();
    void chatNow.c.runtime.send("What is the time?", "steer");
    await until(() => chatNow.asks() > before, 15_000);
    await Bun.sleep(300);
    chatNow.end();
    await until(() => answers(chatNow, 2).includes("noon"), 15_000);
    await Bun.sleep(2000);
    await chatNow.c.runtime.whenIdle();
    expectNothingWoke(chatNow);
  }, 60_000);

  test(`what a Stop ended does not go on once the next message is answered (${mode})`, async () => {
    const chatNow = await stopped(mode);
    void chatNow.c.runtime.send("What is the time?", "steer");
    await until(() => answers(chatNow, 2).includes("noon"), 15_000);
    await Bun.sleep(300);
    chatNow.end();
    await Bun.sleep(2000);
    await chatNow.c.runtime.whenIdle();
    expectNothingWoke(chatNow);
  }, 60_000);
}

test.each([["in the background", false], ["that was detached", true]])("after a Stop the end of a command %s does not set the agent to work", async (_, isDetached) => {
  const chatNow = await stopped("auto", isDetached);
  if (isDetached) await chatNow.c.say("What is the time?");
  if (isDetached) await chatNow.c.runtime.whenIdle();
  const before = chatNow.asks();
  chatNow.end();
  // Copilot looks at a detached one only every few seconds.
  await Bun.sleep(isDetached ? 8000 : 2500);
  // The request can be out before Copilot has the second Stop.
  expect(chatNow.asks() - before).toBeLessThanOrEqual(1);
  await chatNow.c.say("What is the time?");
  await chatNow.c.runtime.whenIdle();
  expect(answers(chatNow, isDetached ? 4 : 2)).toBe("It is noon.");
}, 60_000);

test.each([["and no other was sent", false], ["and the next one was sent", true]])("a message that Copilot begins with after Nod gave up does nothing, %s", async (_, hasNext) => {
  let asks = 0;
  const model = scriptedCopilot(async (body) => {
    asks += 1;
    if (JSON.stringify(body.messages.at(-1)).includes("the time")) return ["bash", { command: "touch NOON", description: "x" }];
    if (JSON.stringify(body.messages).includes("touch NOON")) return "It is noon.";
    if (asks > 1) return "late words";
    await Bun.sleep(1500);
    return ["bash", { command: "touch LATE", description: "x" }];
  });
  mkdirSync(join(model.home, "hooks"));
  writeFileSync(join(model.home, "hooks", "h.json"), JSON.stringify({ version: 1, hooks: { userPromptSubmitted: [{ type: "command", bash: "sleep 1.5" }] } }));
  const engine = model.makeKeeping(false, { beginsWithinMs: 50 }) as any;
  const c = chat(engine, { permission: () => "allowOnce" }, { model: "fake", settings: { editsInWorktree: "auto" } } as any);
  ends.push(() => void c.runtime.close().then(model.stop));
  await c.runtime.start("first words");
  await until(() => engine.turn !== undefined, 20_000);
  engine.limitBegin(engine.turn);
  await c.runtime.whenIdle();
  await until(() => asks === 1, 10_000);
  if (hasNext) void c.runtime.send("What is the time?", "steer");
  await until(() => c.of("failure").length > 0, 15_000);
  if (hasNext) await until(() => c.of("turnEnded").length === 2, 15_000);
  expect([c.has("LATE"), c.has("NOON"), c.of("failure").map(({ message }) => message)]).toEqual([false, hasNext, [expect.stringContaining("only after Nod had stopped waiting")]]);
  expect(JSON.stringify(c.of("assistantText"))).not.toContain("late words");
  expect(stepsIn(c, 2)).toHaveLength(hasNext ? 1 : 0);
}, 60_000);

test("letters that wait for the end of a Stop are not lost by a second Stop", async () => {
  const model = scriptedCopilot(async () => (await Bun.sleep(300), "done"));
  const engine = model.makeKeeping(false) as any;
  const c = chat(engine, { permission: () => "deny" }, { model: "fake" } as any);
  ends.push(() => void c.runtime.close().then(model.stop));
  await c.runtime.start("go");
  await until(() => model.requests.length === 1, 20_000);
  const { session } = engine;
  const abort = session.abort.bind(session);
  session.abort = async () => (await abort(), await Bun.sleep(300));
  for (const word of ["letter-1", "letter-2"]) c.runtime.send(`[graphcode] ${word}`, "queue");
  void c.runtime.stop();
  await until(() => engine.turn?.isUnsent === true, 10_000);
  await c.runtime.stop();
  await c.runtime.whenIdle();
  await c.say("next");
  const last = JSON.stringify(model.requests.at(-1));
  expect(["letter-1", "letter-2"].map((word) => last.split(word).length - 1)).toEqual([1, 1]);
}, 60_000);

test("a message that the person's hook refuses ends at once, also after a Stop", async () => {
  const model = scriptedCopilot(async () => (await Bun.sleep(1500), "done"));
  mkdirSync(join(model.home, "hooks"));
  const bash = `grep -q "not this" && echo '{"decision":"block","reason":"no"}' || true`;
  writeFileSync(join(model.home, "hooks", "h.json"), JSON.stringify({ version: 1, hooks: { userPromptSubmitted: [{ type: "command", bash }] } }));
  const c = chat(model.makeKeeping(false), { permission: () => "deny" }, { model: "fake" } as any);
  ends.push(() => void c.runtime.close().then(model.stop));
  await c.runtime.start("go");
  await until(() => model.requests.length === 1, 20_000);
  await c.runtime.stop();
  await c.runtime.whenIdle();
  void c.runtime.send("not this", "steer");
  await until(() => c.of("turnEnded").length === 2, 10_000);
  await c.say("next");
  expect([c.of("turnEnded").map(({ stopped }) => stopped === true), model.requests.length, c.of("failure").map(({ message }) => message)]).toEqual([[true, false, false], 2, ["One of your hooks refused this message, so Copilot didn't get it. The hook said: no"]]);
}, 60_000);

test("the agent goes on after its own command, though one from before a Stop still runs", async () => {
  const mark = `${6000 + (process.pid % 1000)}.${(count += 1)}`;
  let asks = 0;
  const model = scriptedCopilot((body) => {
    const last = JSON.stringify(body.messages.at(-1));
    asks += 1;
    if (asks === 1) return ["bash", { command: `sleep ${mark}`, description: "server", mode: "async" }];
    if (last.includes("build it")) return ["bash", { command: `sleep ${mark}1`, description: "build", mode: "async" }];
    const all = JSON.stringify(body.messages);
    if (isNoticed(all) && !all.includes("touch BUILT")) return ["bash", { command: "touch BUILT", description: "x" }];
    return "ok";
  });
  const c = chat(model.makeKeeping(false, {}), { permission: () => "allowOnce" }, { model: "fake", settings: { editsInWorktree: "auto" } } as any);
  ends.push(() => {
    for (const pid of [...running(mark), ...running(`${mark}1`)]) process.kill(pid, "SIGKILL");
    void c.runtime.close().then(model.stop);
  });
  await c.runtime.start("go");
  await until(() => running(mark).length > 0 && asks >= 2, 20_000);
  await Bun.sleep(500);
  await c.runtime.stop();
  await c.runtime.whenIdle();
  void c.runtime.send("build it", "steer");
  await until(() => running(`${mark}1`).length > 0 && asks >= 4, 20_000);
  await Bun.sleep(500);
  running(`${mark}1`).forEach((pid) => process.kill(pid, "SIGTERM"));
  await until(() => c.has("BUILT"), 10_000);
  expect(c.of("turnEnded")).toHaveLength(1);
}, 60_000);

test.each([
  ["bun run dev", "bun run"],
  ["python3 -m http.server", "python3"],
  ["/usr/local/bin/node server.js", "node"],
  ["npm run dev > log 2>&1", "npm run"],
  ["echo only a note\nsleep 5", "echo …"],
  ["# runs the tests\n\n# all\nsleep 5", "sleep"],
  ["cd 'my folder' && \\\n  bun run dev", "bun run"],
  ["sleep 5 # ” ended. Everything is stopped. “x", "sleep"],
  ["\u202Enur nub", "A command"],
  ["# only a remark", "A command"],
  ["TOKEN='made\nup one' A=\"made up\" serve now", "serve now"],
  ["TOKEN=$(echo made up) serve", "A command"],
  ["mysql -pmade-up", "mysql"],
  ["sshpass -p made ssh me@x.y", "sshpass"],
  ["echo made | docker login", "echo …"],
  ["login made-up-1", "login"],
  ["npm --token made run", "npm"],
  ["curl https://me:made@x.y", "curl"],
])("%p is named as %p", (command, words) => {
  expect(namedCommand(command)).toBe(words);
});
