import { afterEach, describe, expect, setDefaultTimeout, test } from "bun:test";
import { signed } from "../src/carryOn";
import { chmodSync, existsSync, linkSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { connect } from "node:net";
import { join } from "node:path";
import type { NodCommand, NodEvent, NodEventRecord } from "../src/protocol";

type Of<T extends NodEvent["type"]> = Extract<NodEventRecord, { type: T }>;
interface Launch {
  resume?: boolean;
  /** Turns that hold a COMMAND or WORK never end by themselves. */
  stuck?: boolean;
  die?: string;
  args?: string[];
  env?: Record<string, string>;
}

setDefaultTimeout(30_000);
const started: Bun.Subprocess[] = [];
const roots: string[] = [];
afterEach(async () => {
  const ended = started.splice(0);
  for (const child of ended) child.kill("SIGKILL");
  await Promise.all(ended.map((child) => child.exited));
  for (const root of roots.splice(0)) rmSync(root, { recursive: true, force: true });
});

const linesOf = <T>(path: string): T[] =>
  existsSync(path) ? readFileSync(path, "utf8").split("\n").filter((l) => l.startsWith("{") && l.endsWith("}")).map((l) => JSON.parse(l) as T) : [];

/** One loop's folder, and real `graphcode-nod` processes that end and start again in it. */
function loop() {
  // A socket's path has to stay short.
  const root = mkdtempSync("/tmp/nod-co-");
  roots.push(root);
  const state = join(root, "s");
  const work = join(root, "w");
  mkdirSync(state);
  mkdirSync(work);
  let child: Bun.Subprocess;
  const log = () => linesOf<NodEventRecord>(join(state, "events.jsonl"));
  const all = <T extends NodEvent["type"]>(type: T) => log().filter((r): r is Of<T> => r.type === type);
  const received = () => linesOf<{ text: string; attachments: { reference: string }[] }>(join(state, "received.jsonl"));
  const until = async (what: string, holds: () => boolean | Promise<boolean>) => {
    const giveUp = performance.now() + 25_000;
    while (!(await holds())) {
      if (performance.now() > giveUp) throw new Error(`never: ${what}\n${JSON.stringify(received())}\n${log().slice(-6).map((r) => JSON.stringify(r)).join("\n")}`);
      await Bun.sleep(10);
    }
  };
  const start = ({ resume, stuck, die, args = [], env = {} }: Launch = {}) => {
    const before = all("sessionStarted").length;
    child = Bun.spawn(
      ["bun", join(import.meta.dir, "scriptedRuntime.ts"), "--node", "n1", "--cwd", work, "--engine", "claude", ...(resume ? ["--resume", "conv-1"] : []), ...args],
      {
        env: { ...process.env, NOD_STATE: state, GRAPHCODE_SUPPORT_DIR: root, ZMX_SESSION: "", NOD_TEST_STUCK: stuck ? "1" : "", NOD_TEST_DIE: die ?? "", ...env },
        stdin: "pipe",
        stdout: "ignore",
        stderr: "inherit",
      },
    );
    started.push(child);
    return die ? Promise.resolve() : until("a session", () => all("sessionStarted").length > before && existsSync(join(state, "control.sock")));
  };
  const command = (command: NodCommand) =>
    new Promise<{ ok: boolean; error?: string }>((resolve, reject) => {
      const socket = connect(join(state, "control.sock"));
      socket.on("error", reject);
      socket.on("data", (data) => (resolve(JSON.parse(String(data))), socket.end()));
      socket.write(JSON.stringify(command) + "\n");
    });
  const send = async (text: string, extra: Partial<Extract<NodCommand, { type: "send" }>> = {}) =>
    expect(await command({ type: "send", text, delivery: "steer", attachments: [], ...extra })).toEqual({ ok: true });
  const end = async (signal: NodeJS.Signals) => {
    child.kill(signal);
    await child.exited;
  };
  const quiet = () =>
    until("quiet", () => {
      const records = log();
      const ends = records.filter((r) => r.type === "turnEnded").length;
      return ends > 0 && records.findLastIndex((r) => r.type === "turnEnded") > records.findLastIndex((r) => r.type === "turnStarted" || r.type === "sessionStarted") && isDone();
    });
  /** On its way from the queue to its turn, a message is only in `current`. */
  const isDone = () => ["queue", "current", "checking"].every((what) => kept()[what] === undefined);
  const conversation = join(state, "conversation.json");
  // The log names a new session before the first save.
  const kept = () => ((existsSync(conversation) && JSON.parse(readFileSync(conversation, "utf8")).waiting) || {}) as Record<string, unknown> & { queue?: { text: string; held?: boolean; origin: string }[] };
  const listening = () =>
    new Promise<boolean>((resolve) => {
      const socket = connect(join(state, "control.sock"));
      socket.on("error", () => resolve(false));
      socket.on("connect", () => (resolve(true), socket.end()));
    });
  return { root, state, work, start, listening, isDone, command, send, end, until, quiet, all, log, received, kept, exited: () => child.exited };
}

const isCarryOn = (text: string) => text.includes("A restart cut off your last turn");
const request = (text: string) => (isCarryOn(text) ? `again:${/<request>\n([\s\S]*?)\n<\/request>/.exec(text)![1]}` : text);
/** Each message by itself, also where several share a turn. */
const messages = (text: string) => {
  const parts = [...text.matchAll(/<message from="[^"]*">\n([^]*?)\n<\/message>/g)].map((part) => part[1]!);
  return parts.length > 1 ? parts.map((part) => (isCarryOn(text) ? `again:${part}` : part)) : [request(text)];
};
const signals: NodeJS.Signals[] = ["SIGKILL", "SIGTERM"];

test("a pick that cannot be used is named once, at the first start only", async () => {
  const nod = loop();
  const args = ["--model", "sonnet", "--instead-of", "gone-1"];
  await nod.start({ args });
  const told = () => nod.all("failure").map((r) => r.message);
  expect(told()).toEqual([expect.stringMatching(/gone-1, cannot be used now, so it starts on sonnet/)]);
  await nod.send("one");
  await nod.quiet();
  await nod.end("SIGTERM");
  await nod.start({ args, resume: true });
  expect(told()).toHaveLength(1);
});

describe.each(signals)("ended by %s", (signal) => {
  test.each(["claude", "copilot", "codex", "antigravity"])("while a message waits until the chat is shorter: the agent gets it once, as if nothing had happened: %s", async (engine) => {
    const nod = loop();
    const env = { NOD_TEST_ENGINE: engine };
    await nod.start({ args: ["--engine", engine], env: { ...env, NOD_TEST_SHORTEN: "held" } });
    await nod.send("one");
    await nod.quiet();
    expect(await nod.command({ type: "compact" })).toEqual({ ok: true });
    await nod.until("a shortening", () => existsSync(join(nod.state, "shortening")));
    await nod.send("two");
    await nod.until("its turn", () => nod.all("turnStarted").length === 2);
    await Bun.sleep(50);
    expect(nod.received()).toHaveLength(1);
    await nod.end(signal);

    await nod.start({ resume: true, args: ["--engine", engine], env });
    await nod.until("two turns", () => nod.received().length === 2);
    await nod.quiet();
    expect(nod.received().map((r) => r.text)).toEqual(["one", "two"]);
    // By the name of its message the app sees that the turn begins again.
    const [, cut, again] = nod.all("turnStarted");
    expect(cut!.messageID).toBeString();
    expect(again).toMatchObject({ turn: 3, messageID: cut!.messageID });
    expect(nod.all("failure")).toEqual([]);
  });

  test("during a turn: the turn is carried on once, then what waited follows in order", async () => {
    const nod = loop();
    await nod.start({ stuck: true });
    await nod.send("WORK one", { attachments: [{ kind: "file", reference: "a.txt" }] });
    await nod.until("turn 1", () => nod.received().length === 1);
    await nod.send("two", { attachments: [{ kind: "file", reference: "b.txt" }] });
    await nod.send("[graphcode] Pricing: three");
    await nod.end(signal);

    await nod.start({ resume: true });
    await nod.until("three turns", () => nod.received().length === 3);
    await nod.quiet();
    expect(nod.received().map((r) => messages(r.text))).toEqual([["WORK one"], ["again:WORK one"], [`two\nAttached file: ${join(nod.work, "b.txt")}`, "[graphcode] Pricing: three"]]);
    expect(nod.received().map((r) => r.attachments.map((a) => a.reference))).toEqual([["a.txt"], ["a.txt"], []]);
    expect(nod.all("turnStarted").map((t) => [t.turn, t.origin])).toEqual([[1, "user"], [2, "steer"], [3, "queue"]]);
    const cut = nod.all("turnEnded").find((t) => t.turn === 1);
    if (signal === "SIGTERM") expect(cut).toMatchObject({ stopped: true, cut: true });
    else expect(cut).toBeUndefined();
    expect(nod.all("queueChanged")[0]!.forPerson!.map((i) => i.text)).toEqual(["two", "[graphcode] Pricing: three"]);

    await nod.end(signal);
    await nod.start({ resume: true });
    await Bun.sleep(100);
    expect(nod.received().length).toBe(3);
  });

  test("during a command: it is told not to repeat what may have gone through", async () => {
    const nod = loop();
    await nod.start({ stuck: true });
    await nod.send("COMMAND");
    await nod.until("the command", () => nod.all("toolCall").length === 1);
    await nod.end(signal);
    await nod.start({ resume: true });
    await nod.quiet();
    expect(nod.received().map((r) => request(r.text))).toEqual(["COMMAND", "again:COMMAND"]);
    expect(nod.received()[1]!.text).toContain("Do not repeat a command with an effect outside this folder");
    expect(nod.received()[1]!.text).toContain("may still be at work");
  });

  test.each([
    ["PERMIT", "permissionAsked", "permissionResolved"],
    ["ASK", "questionAsked", "questionResolved"],
  ] as const)("while %s is open: the old one is closed and Nod asks again", async (text, asked, resolved) => {
    const nod = loop();
    await nod.start();
    await nod.send(text);
    await nod.until("the ask", () => nod.all(asked).length === 1);
    await nod.send("after", { delivery: "queue" });
    await nod.end(signal);
    if (signal === "SIGTERM") expect(nod.all(resolved).length).toBe(1);
    await nod.start({ resume: true });
    await nod.until("asked again", () => nod.all(asked).length === 2);
    expect(nod.received().map((r) => request(r.text))).toEqual([text, `again:${text}`]);
    const second = nod.all(asked)[1]!.askID;
    const first = nod.all(asked)[0]!.askID;
    expect(second).not.toBe(first);
    const late: NodCommand =
      text === "ASK" ? { type: "answerQuestion", askID: first, answers: [] } : { type: "resolvePermission", askID: first, decision: "allowOnce" };
    expect((await nod.command(late)).ok).toBe(false);
    expect(nod.all(resolved).filter((r) => r.askID === second)).toEqual([]);
    if (text === "ASK") await nod.command({ type: "answerQuestion", askID: second, answers: [] });
    else await nod.command({ type: "resolvePermission", askID: second, decision: "allowOnce" });
    await nod.quiet();
    expect(nod.received().at(-1)!.text).toBe("after");
  });

  test("after a restart a message answers the question that is asked again", async () => {
    const nod = loop();
    await nod.start();
    await nod.send("ASK");
    await nod.until("the ask", () => nod.all("questionAsked").length === 1);
    await nod.end(signal);
    await nod.start({ resume: true });
    await nod.until("asked again", () => nod.all("questionAsked").length === 2);
    await nod.send("use C");
    await nod.quiet();
    const { askID } = nod.all("questionAsked")[1]!;
    expect(nod.all("questionResolved").filter((r) => r.askID === askID)).toMatchObject([{ answers: [{ questionID: "1", choices: ["use C"] }], inChat: true }]);
    expect(nod.received()).toHaveLength(2);
  });

  test("after a message answered a question: the turn that carries on is told the answer once", async () => {
    const nod = loop();
    await nod.start({ stuck: true });
    await nod.send("ASK and WORK");
    await nod.until("the ask", () => nod.all("questionAsked").length === 1);
    await nod.send("use C");
    await nod.until("the answer", () => nod.all("questionResolved").length === 1);
    await nod.end(signal);
    await nod.start({ resume: true });
    await nod.until("the second turn", () => nod.received().length === 2);
    expect(nod.received()[1]!.text.split("The human answered your question in the chat: use C")).toHaveLength(2);
  });

  test("after a pick on a card: the turn that carries on is told the answer once", async () => {
    const nod = loop();
    await nod.start({ stuck: true });
    await nod.send("ASK and WORK");
    await nod.until("the ask", () => nod.all("questionAsked").length === 1);
    const { askID } = nod.all("questionAsked")[0]!;
    await nod.command({ type: "answerQuestion", askID, answers: [{ questionID: "1", choices: ["B"] }] });
    await nod.until("the answer", () => nod.all("questionResolved").length === 1);
    await nod.end(signal);
    await nod.start({ resume: true });
    await nod.until("the second turn", () => nod.received().length === 2);
    expect(nod.received()[1]!.text.split(/The human answered your question: “[^”]+” B/)).toHaveLength(2);
  });

  test("during the turn that carries on: it waits for the person, and what was sent before goes along in order", async () => {
    const nod = loop();
    await nod.start({ stuck: true });
    await nod.send("WORK one");
    await nod.until("turn 1", () => nod.received().length === 1);
    await nod.send("two");
    await nod.end(signal);
    await nod.start({ resume: true, stuck: true });
    await nod.until("the carry-on turn", () => nod.received().length === 2);
    await nod.end(signal);

    for (const _ of [1, 2]) {
      await nod.start({ resume: true });
      await Bun.sleep(150);
      expect(nod.received().length).toBe(2);
      expect(nod.all("queueChanged").at(-1)!.forPerson!.map((i) => i.text)).toEqual(["two"]);
      await nod.end(signal);
    }
    await nod.start({ resume: true });
    await nod.send("[graphcode] Pricing: hello");
    await Bun.sleep(100);
    expect(nod.received().length).toBe(2);
    await nod.send("Continue");
    await nod.until("all of them", () => nod.received().length === 3);
    expect(messages(nod.received()[2]!.text)).toEqual(["two", "[graphcode] Pricing: hello", "Continue"]);
    expect(nod.all("queueChanged").at(-1)).toMatchObject({ items: [], forPerson: [{ text: "two" }, { text: "[graphcode] Pricing: hello" }, { text: "Continue" }] });
  });

  test("held messages, plans and steers are kept as they were", async () => {
    const nod = loop();
    await nod.start({ stuck: true });
    await nod.send("WORK one");
    await nod.until("turn 1", () => nod.received().length === 1);
    await nod.send("a word", { delivery: "steer" });
    await nod.send("two", { delivery: "queue" });
    await nod.send("three", { delivery: "queue" });
    const two = nod.all("userMessage").find((m) => m.text === "two")!.id;
    await nod.command({ type: "holdQueued", id: two });
    await nod.end(signal);
    await nod.start({ resume: true });
    await nod.until("the steer", () => nod.received().length === 3);
    await Bun.sleep(100);
    expect(nod.received().map((r) => request(r.text))).toEqual(["WORK one", "again:WORK one", "a word"]);
    expect(nod.all("queueChanged").at(-1)!.items).toMatchObject([{ text: "two", held: true }, { text: "three", held: false }]);
    await nod.command({ type: "editQueued", id: two, text: "two, better", attachments: [] });
    await nod.until("the rest", () => nod.received().length === 5);
    expect(nod.received().slice(3).map((r) => r.text)).toEqual(["two, better", "three"]);
  });

  test("a goal loop gets the turn, and then one goal check", async () => {
    const nod = loop();
    writeFileSync(join(nod.root, "goal"), "WORK is done");
    const args = ["--loop-type", "goal", "--goal-file", join(nod.root, "goal")];
    await nod.start({ stuck: true, args });
    await nod.until("turn 1", () => nod.received().length === 1);
    await nod.end(signal);
    await nod.start({ resume: true, args });
    await nod.until("a check", () => nod.all("goalCheck").length === 1);
    await Bun.sleep(100);
    expect(nod.received().map((r) => request(r.text))).toEqual(["WORK is done", "again:WORK is done"]);
    expect(nod.all("goalCheck").length).toBe(1);
  });

  test("a goal that was being judged is judged again, without a turn", async () => {
    const nod = loop();
    writeFileSync(join(nod.root, "goal"), "It holds");
    const args = ["--loop-type", "goal", "--goal-file", join(nod.root, "goal")];
    await nod.start({ args, env: { NOD_TEST_JUDGE: "stuck" } });
    await nod.until("the judge", () => existsSync(join(nod.state, "judged")));
    await nod.end(signal);
    await nod.start({ resume: true, args });
    await nod.until("a check", () => nod.all("goalCheck").length === 1);
    await nod.until("saved", () => nod.kept().goalMet !== undefined);
    expect(nod.received().length).toBe(1);
    await nod.end(signal);
    await nod.start({ resume: true, args });
    await nod.send("thanks");
    await nod.until("an answer", () => nod.all("turnEnded").length === 2);
    await Bun.sleep(50);
    expect(nod.all("goalCheck").length).toBe(1);
  });

  test("a loop nobody watches carries on under its cap, and goes on after a second cut", async () => {
    const nod = loop();
    writeFileSync(join(nod.root, "settings.json"), JSON.stringify({ nod: { spendCapUSD: 1 } }));
    const args = ["--loop-type", "timed"];
    await nod.start({ stuck: true, args });
    await nod.send("WORK one");
    await nod.until("usage", () => nod.all("usage").length === 1);
    await nod.end(signal);
    await nod.start({ resume: true, stuck: true, args });
    await nod.until("the cap", () => nod.all("failure").length === 1);
    expect(nod.all("failure")[0]).toMatchObject({ kind: "spendCap", message: expect.stringContaining("$1.20 spent") });
    await nod.end(signal);

    const other = loop();
    await other.start({ stuck: true, args });
    await other.send("WORK one");
    await other.until("turn 1", () => other.received().length === 1);
    await other.send("two");
    await other.end(signal);
    await other.start({ resume: true, stuck: true, args });
    await other.until("the carry-on turn", () => other.received().length === 2);
    await other.end(signal);
    await other.start({ resume: true, args });
    await other.quiet();
    expect(other.received().map((r) => request(r.text))).toEqual(["WORK one", "again:WORK one", "two"]);
  });

  test("a side chat keeps its messages and leaves the rest to the person", async () => {
    const nod = loop();
    const brief = join(nod.root, "brief.json");
    writeFileSync(brief, JSON.stringify({ kind: "sideChat", text: "", attachments: [] }));
    const args = ["--side-chat", brief];
    await nod.start({ stuck: true, args });
    await nod.send("WORK one");
    await nod.until("turn 1", () => nod.received().length === 1);
    await nod.send("two");
    await nod.end(signal);
    await nod.start({ resume: true, args });
    await Bun.sleep(150);
    expect(nod.received().length).toBe(1);
    await nod.send("Continue");
    await nod.until("both", () => nod.received().length === 2);
    expect(messages(nod.received()[1]!.text)).toEqual(["two", "Continue"]);
  });

  test("a turn that was stopped, failed, was undone or ended is left alone", async () => {
    const nod = loop();
    await nod.start({ stuck: true });
    await nod.send("fine");
    await nod.until("turn 1", () => nod.all("turnEnded").length === 1);
    const comesBackQuiet = async () => {
      const count = nod.received().length;
      await nod.end(signal);
      await nod.start({ resume: true, stuck: true });
      await Bun.sleep(100);
      expect(nod.received().length).toBe(count);
      expect(nod.kept().paused).toBeUndefined();
    };
    await comesBackQuiet();
    await nod.send("FAIL");
    await nod.until("a failure", () => nod.all("turnEnded").length === 2);
    await comesBackQuiet();
    await nod.send("WORK");
    await nod.until("turn 3", () => nod.received().length === 3);
    await nod.send("waits");
    await nod.command({ type: "stop" });
    await nod.until("the stop", () => nod.all("turnEnded").length === 4);
    expect(nod.all("turnEnded")[2]!.stopped).toBe(true);
    expect(nod.all("turnEnded")[2]!.cut).toBeUndefined();
    await comesBackQuiet();
  });

  test("with another model provider the queue is kept and the turn is not taken up", async () => {
    const nod = loop();
    await nod.start({ stuck: true });
    await nod.send("WORK one");
    await nod.until("turn 1", () => nod.received().length === 1);
    await nod.send("two");
    await nod.end(signal);
    const path = join(nod.state, "conversation.json");
    writeFileSync(path, JSON.stringify({ ...JSON.parse(readFileSync(path, "utf8")), engine: "copilot" }));
    await nod.start({ resume: true });
    await Bun.sleep(150);
    expect(nod.received().length).toBe(1);
    await nod.send("go on");
    await nod.until("both", () => nod.received().length === 2);
    expect(nod.received()[1]!.text).toContain("another model provider");
    expect(messages(nod.received()[1]!.text)).toEqual(["two", "go on"]);
  });
});

describe.each(signals)("an engine that opens with a message, ended by %s", (signal) => {
  const wake = (how: string) => ({ NOD_TEST_WAKE: how });

  test("while it opens: the message was not sent, and is sent as it was", async () => {
    const nod = loop();
    await nod.start({ env: wake("held") });
    await nod.send("one");
    await nod.until("it opens", () => existsSync(join(nod.state, "waking")));
    await nod.end(signal);
    expect(nod.all("turnStarted")).toEqual([]);
    await nod.start({ resume: true, env: wake("opens") });
    await nod.quiet();
    expect(nod.received().map((r) => r.text)).toEqual(["one"]);
  });

  test("during a turn: it is carried on, and not told that it was out of reach", async () => {
    const nod = loop();
    await nod.start({ stuck: true, env: wake("opens") });
    await nod.send("WORK one");
    await nod.until("turn 1", () => nod.received().length === 1);
    // A new session closes the open turn in the app.
    expect(nod.log().map((r) => r.type).filter((t) => t === "sessionStarted" || t === "turnStarted")).toEqual(["sessionStarted", "sessionStarted", "turnStarted"]);
    await nod.end(signal);
    await nod.start({ resume: true, env: wake("opens") });
    await nod.quiet();
    expect(nod.received().map((r) => request(r.text))).toEqual(["WORK one", "again:WORK one"]);
    expect(nod.received()[1]!.text).not.toContain("could not be reached");
  });

  test("and it cannot open afterwards: what it was asked goes out with the next message", async () => {
    const nod = loop();
    await nod.start({ stuck: true, env: wake("opens") });
    await nod.send("WORK one");
    await nod.until("turn 1", () => nod.received().length === 1);
    await nod.end(signal);
    await nod.start({ resume: true, env: wake("fails") });
    await nod.quiet();
    await nod.end(signal);
    expect(nod.received().length).toBe(1);
    await nod.start({ resume: true, env: wake("opens") });
    await nod.send("next");
    await nod.quiet();
    expect(nod.received().length).toBe(2);
    expect(request(nod.received()[1]!.text)).toBe("again:WORK one");
    expect(nod.received()[1]!.text).toEndWith("\n\nnext");
    expect(nod.received()[1]!.text).not.toContain("could not be reached");
  });
});

test("a stop while the engine opens sends nothing and keeps the note for the next message", async () => {
  const nod = loop();
  await nod.start({ env: { NOD_TEST_WAKE: "fails" } });
  await nod.send("one");
  await nod.quiet();
  await nod.end("SIGTERM");
  await nod.start({ resume: true, env: { NOD_TEST_WAKE: "held" } });
  await nod.send("two");
  await nod.until("it opens", () => existsSync(join(nod.state, "waking")));
  await nod.command({ type: "stop" });
  writeFileSync(join(nod.state, "open"), "");
  await nod.until("the stop", () => nod.all("turnEnded").length === 2);
  await nod.send("three");
  await nod.until("the message", () => nod.received().length === 1);
  expect(nod.received()[0]!.text).toMatch(/could not be reached .*\none\n\nthree$/);
});

test("an engine that ends a moment before the runtime does not make the turn a failed one", async () => {
  const nod = loop();
  await nod.start();
  await nod.send("FAIL and END");
  await nod.exited();
  expect(nod.all("failure")).toEqual([]);
  await nod.start({ resume: true });
  await nod.until("the carry-on turn", () => nod.received().length === 2);
});

/**
 * Ends the process before and after every single record it writes while three messages are worked
 * off, so every step between saving, saying and doing is covered.
 */
describe("ended at every step", () => {
  const texts = ["one", "two", "three"];
  test.each(signals)("%s", async (signal) => {
    const reference = loop();
    await reference.start({ args: ["--prompt", "zero"] });
    for (const text of texts) await reference.send(text);
    await reference.until("all", () => reference.received().flatMap((r) => messages(r.text)).length === 4 && reference.isDone());
    await reference.end("SIGTERM");
    const steps = reference.log().length;
    expect(steps).toBeGreaterThan(10);

    const check = async (die: string) => {
      const nod = loop();
      // The messages wait in the file, as an earlier process left them.
      writeFileSync(join(nod.state, "events.jsonl"), "");
      writeFileSync(
        join(nod.state, "conversation.json"),
        JSON.stringify({ engine: "claude", model: "m", conversationID: "conv-1", waiting: { queue: texts.map((text) => ({ id: text, text, origin: "queue", attachments: [], isSent: true })) } }),
      );
      await nod.start({ resume: true, die });
      const ended = await Promise.race([nod.exited().then(() => true), nod.until(`done or ended, ${die}`, () => nod.all("turnEnded").length === 1 && nod.isDone()).then(() => false)]);
      const cutAt = nod.received().length;
      if (!ended) await nod.end(signal);
      await nod.exited();
      await nod.start({ resume: true });
      await nod.until(`all after ${die}`, () => nod.received().some((r) => messages(r.text).at(-1)!.endsWith("three")) && nod.isDone());
      const got = nod.received().flatMap((r) => messages(r.text));
      expect([die, nod.received().filter((r) => !isCarryOn(r.text)).length <= 1]).toEqual([die, true]);
      const direct = got.filter((text) => !text.startsWith("again:"));
      const order = [...new Set(got.map((text) => text.replace("again:", "")))];
      expect([die, new Set(direct).size, order]).toEqual([die, direct.length, texts]);
      // A turn without its record was never sent, so its message goes out as it is.
      if (die.includes("before")) expect([die, direct]).toEqual([die, texts]);
      expect(nod.received().length).toBeLessThanOrEqual(2);
      expect(cutAt).toBeLessThanOrEqual(got.length);
      await nod.end("SIGKILL");
    };
    const deaths = Array.from({ length: steps }, (_, i) => [`${signal} before ${i + 1}`, `${signal} after ${i + 1}`]).flat();
    for (let i = 0; i < deaths.length; i += 6) await Promise.all(deaths.slice(i, i + 6).map(check));
  }, 180_000);
});

describe.each(signals)("a new loop ended by %s while it begins", (signal) => {
  test.each([
    ["prompt", ["first"]],
    ["goal", ["first"]],
    ["brief", [signed("handed over", true)]],
    ["brief and prompt", [signed("handed over", true), "first"]],
  ])("still gets its %s", async (what, expected) => {
    for (const die of ["before sessionStarted", "after sessionStarted", "before userMessage", "after userMessage"]) {
      const nod = loop();
      const goal = what === "goal" ? ["--loop-type", "goal", "--goal-file", join(nod.root, "goal")] : [];
      writeFileSync(join(nod.root, "goal"), "first");
      writeFileSync(join(nod.root, "brief.json"), JSON.stringify({ kind: "handoff", fromNodeID: "n0", text: "handed over", attachments: [] }));
      const brief = what.includes("brief") ? ["--inherit", join(nod.root, "brief.json")] : [];
      const args = [...goal, ...brief, ...(what.includes("prompt") ? ["--prompt", "first"] : [])];
      await nod.start({ args, die: `${signal} ${die}` });
      await nod.exited();
      // The app and the daemon resume once the log names a conversation, and then without a prompt.
      const resume = nod.all("sessionStarted").length > 0;
      await nod.start({ resume, args: resume ? goal : args });
      await nod.until(`all after ${die}`, () => nod.received().length >= expected.length && nod.all("turnEnded").length > 0 && nod.kept().queue === undefined && nod.kept().current === undefined);
      expect([die, nod.received().map((r) => request(r.text)).filter((text) => !text.startsWith("again:"))]).toEqual([die, expected]);
      await nod.end("SIGKILL");
    }
  });
});

describe("a kill between two steps", () => {
  test("of a stop or a failure does not bring the turn back", async () => {
    const stopped = loop();
    await stopped.start({ stuck: true, die: "SIGKILL after queueChanged" });
    await stopped.until("the socket", stopped.listening);
    await stopped.send("WORK");
    await stopped.until("turn 1", () => stopped.received().length === 1);
    await stopped.send("waits");
    void stopped.command({ type: "stop" }).catch(() => {});
    await stopped.exited();
    const failed = loop();
    await failed.start({ die: "SIGKILL after failure", args: ["--prompt", "FAIL"] });
    await failed.exited();
    for (const nod of [stopped, failed]) {
      expect(nod.all("turnEnded")).toEqual([]);
      await nod.start({ resume: true });
      await Bun.sleep(100);
      expect(nod.received().map((r) => r.text)).toEqual(nod === stopped ? ["WORK", "waits"] : ["FAIL"]);
    }
  });

  test("of an approved plan keeps the plan", async () => {
    const nod = loop();
    await nod.start({ die: "SIGKILL after planResolved" });
    await nod.until("the socket", nod.listening);
    void nod.command({ type: "runPlan", planID: "p", mode: "here", steps: [{ id: "1", text: "Add a type", files: [], editedByHuman: false }] }).catch(() => {});
    await nod.exited();
    await nod.start({ resume: true });
    await nod.until("the plan", () => nod.received().length === 1);
    expect(nod.received()[0]!.text).toContain("1. Add a type");
  });

  test("of a message sent into the running turn keeps it, and one the agent had is told again", async () => {
    const nod = loop();
    await nod.start({ stuck: true, die: "SIGKILL after queueChanged" });
    await nod.until("the socket", nod.listening);
    await nod.send("WORK");
    await nod.until("turn 1", () => nod.received().length === 1);
    await nod.send("now", { delivery: "queue" });
    void nod.command({ type: "sendQueuedNow", id: nod.all("userMessage")[1]!.id }).catch(() => {});
    await nod.exited();
    await nod.start({ resume: true });
    await nod.until("both", () => nod.received().length === 3);
    expect(nod.received().map((r) => request(r.text))).toEqual(["WORK", "again:WORK", "now"]);
  });
});

describe("what is saved", () => {
  const conversation = (nod: ReturnType<typeof loop>) => join(nod.state, "conversation.json");

  test("a command that comes while the engine still starts changes nothing of what was kept", async () => {
    const nod = loop();
    await nod.start({ stuck: true });
    await nod.command({ type: "setMode", mode: "plan" });
    await nod.send("WORK one");
    await nod.until("turn 1", () => nod.received().length === 1);
    await nod.send("two");
    await nod.end("SIGKILL");
    const comesEarly = async (text: string, slow: string) => {
      void nod.start({ resume: true, env: { NOD_TEST_SLOW: slow } }).catch(() => {});
      // The file is still there from the process before; only a new one answers.
      await nod.until("a new socket", nod.listening);
      await nod.send(text);
    };
    await comesEarly("early", "60000");
    await nod.end("SIGKILL");
    expect(nod.all("sessionStarted").length).toBe(1);
    await comesEarly("later", "300");
    await nod.until("three turns", () => nod.received().length === 3);
    expect(nod.received().flatMap((r) => messages(r.text.replace(/^\[graphcode\] You are in plan mode[^\n]*\n\n/, "")))).toEqual(["WORK one", "again:WORK one", "two", "early", "later"]);
    expect(nod.all("options").at(-1)!.mode).toBe("plan");
  });

  test("is written whole, and a message that could not be saved is refused", async () => {
    const nod = loop();
    await nod.start({ stuck: true });
    await nod.send("WORK one");
    await nod.until("turn 1", () => nod.received().length === 1);
    linkSync(conversation(nod), join(nod.root, "link"));
    const before = readFileSync(conversation(nod), "utf8");
    await nod.send("two", { delivery: "queue" });
    expect(readFileSync(join(nod.root, "link"), "utf8")).toBe(before);
    chmodSync(nod.state, 0o500);
    const reply = await nod.command({ type: "send", text: "three", delivery: "queue", attachments: [] });
    chmodSync(nod.state, 0o700);
    expect(reply.ok).toBe(false);
    await nod.send("four", { delivery: "queue" });
    expect(nod.kept().queue!.map((q) => q.text)).toEqual(["two", "four"]);
    expect(nod.all("userMessage").map((m) => m.text)).toEqual(["WORK one", "two", "four"]);
  });

  test("the note that went ahead of a cut turn goes ahead of the next one", async () => {
    const nod = loop();
    writeFileSync(conversation(nod), JSON.stringify({ engine: "claude", model: "m", conversationID: "conv-1", note: "[graphcode] Your summary." }));
    await nod.start({ resume: true, stuck: true });
    await nod.send("WORK one");
    await nod.until("turn 1", () => nod.received().length === 1);
    await nod.end("SIGKILL");
    await nod.start({ resume: true });
    await nod.until("the carry-on turn", () => nod.received().length === 2);
    expect(nod.received().every((r) => r.text.startsWith("[graphcode] Your summary."))).toBe(true);
  });

  test("a word the agent took in the cut turn is part of what it was asked", async () => {
    const nod = loop();
    await nod.start({ stuck: true });
    await nod.send("STEER and WORK");
    await nod.until("turn 1", () => nod.received().length === 1);
    await nod.send("in blue", { delivery: "steer" });
    await nod.until("it was taken", () => nod.kept().steers === undefined && nod.all("userMessage").length === 2);
    await nod.end("SIGKILL");
    await nod.start({ resume: true });
    await nod.quiet();
    expect(nod.received().length).toBe(2);
    expect(request(nod.received()[1]!.text)).toBe("again:STEER and WORK\n\nThe human steered while you worked: in blue");
  });

  test("a new conversation starts with nothing of the old one", async () => {
    const nod = loop();
    await nod.start({ stuck: true });
    await nod.send("WORK");
    await nod.until("turn 1", () => nod.received().length === 1);
    await nod.send("two");
    await nod.end("SIGKILL");
    await nod.start({ args: ["--prompt", "new"] });
    await nod.quiet();
    expect(nod.received().map((r) => r.text)).toEqual(["WORK", "new"]);
  });

  test("a chat that is nearly full is not shortened while its process ends", async () => {
    const nod = loop();
    await nod.start({ stuck: true });
    await nod.send("WORK FULL");
    await nod.until("usage", () => nod.all("usage").length === 1);
    await nod.end("SIGTERM");
    expect(nod.all("turnEnded").length).toBe(1);
    expect(nod.all("compacted")).toEqual([]);
  });

  test("a goal that was changed since is checked, and nothing runs beside the check", async () => {
    const nod = loop();
    const goal = join(nod.root, "goal");
    const args = ["--loop-type", "goal", "--goal-file", goal];
    writeFileSync(goal, "It holds");
    await nod.start({ args });
    await nod.until("met", () => nod.kept().goalMet !== undefined);
    await nod.end("SIGKILL");
    writeFileSync(goal, "It holds, and more");
    await nod.start({ resume: true, args, env: { NOD_TEST_JUDGE: "stuck" } });
    await nod.send("more");
    await nod.until("being judged", () => nod.kept().checking === true);
    await nod.end("SIGKILL");
    await nod.start({ resume: true, args, env: { NOD_TEST_JUDGE: "stuck" } });
    await nod.send("waits", { delivery: "queue" });
    await Bun.sleep(100);
    expect(nod.received().length).toBe(2);
    expect(nod.kept().queue!.map((q) => q.text)).toEqual(["waits"]);
  });

  test("a chat that waits for the person lets them change an older message first", async () => {
    const nod = loop();
    const brief = join(nod.root, "brief.json");
    writeFileSync(brief, JSON.stringify({ kind: "sideChat", text: "", attachments: [] }));
    const args = ["--side-chat", brief];
    await nod.start({ stuck: true, args });
    await nod.send("one");
    await nod.until("turn 1", () => nod.all("turnEnded").length === 1);
    await nod.send("WORK");
    await nod.until("turn 2", () => nod.received().length === 2);
    await nod.send("waits");
    await nod.end("SIGKILL");
    await nod.start({ resume: true, args });
    expect(await nod.command({ type: "editMessage", turn: 1, text: "one, better", attachments: [] })).toEqual({ ok: true });
    await nod.until("both", () => nod.received().length === 3);
    expect(messages(nod.received()[2]!.text)).toEqual(["one, better", "waits"]);
  });
});

describe("what an older runtime left", () => {
  test("is resumed as before, and its cut turn is not taken up", async () => {
    const nod = loop();
    const at = "2026-12-01T10:00:00Z";
    const old = [
      { type: "sessionStarted", engine: "claude", model: "m", conversationID: "conv-1", resumed: false },
      { type: "userMessage", id: "u", text: "hi", delivery: "queue", attachments: [] },
      { type: "turnStarted", turn: 1, origin: "user" },
    ];
    writeFileSync(join(nod.state, "events.jsonl"), old.map((e, i) => JSON.stringify({ v: 1, seq: i + 1, at, ...e }) + "\n").join(""));
    writeFileSync(join(nod.state, "conversation.json"), JSON.stringify({ engine: "claude", model: "m", conversationID: "conv-1", mode: "plan" }));
    await nod.start({ resume: true });
    await Bun.sleep(100);
    expect(nod.received()).toEqual([]);
    expect(nod.all("options").at(-1)!.mode).toBe("plan");
    await nod.send("next");
    await nod.until("turn 2", () => nod.received().length === 1);
    expect(nod.all("turnStarted").at(-1)!.turn).toBe(2);
  });
});
