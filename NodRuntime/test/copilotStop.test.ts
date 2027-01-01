import { afterEach, describe, expect, test } from "bun:test";
import { endWithAllBelow, hasLeftRunning } from "../src/processes";
import { chat } from "./engineChat";
import { until } from "./fakeEngine";
import { programServer } from "./slowServers";
import { humanWords, scriptedCopilot, type Step } from "./scriptedCopilot";

const LINE = "Copilot did not stop, so Nod ended it. Your next message goes on in this chat.";
const waits = { stop: 700, close: 500 };
const isAlive = (pid: number) => {
  // One that is over and was not yet fetched by its parent still has its number.
  const state = Bun.spawnSync(["ps", "-o", "stat=", "-p", String(pid)]).stdout.toString().trim();
  return state !== "" && !state.startsWith("Z");
};
const running = (mark: string) => Bun.spawnSync(["pgrep", "-f", `^sleep ${mark}$`]).stdout.toString().split("\n").filter(Boolean).map(Number);
const soon = <T,>(work: Promise<T>, ms = 6000) => Promise.race([work.then(() => "over"), Bun.sleep(ms).then(() => "still waits")]);

type Fault = "never answers the abort" | "answers and never goes idle";
const faults: Fault[] = ["never answers the abort", "answers and never goes idle"];
const ends: (() => void)[] = [];
afterEach(() => ends.splice(0).forEach((end) => end()));

let count = 0;
async function atWork(fault: Fault, then: Step[] = []) {
  const mark = `${7000 + (process.pid % 1000)}.${(count += 1)}`;
  const model = scriptedCopilot([["bash", { command: `echo ran >> ran.txt; sleep ${mark}`, description: "wait" }], ...then]);
  const engine = model.makeKeeping(false, { stopWaits: waits } as object) as any;
  const c = chat(engine, { permission: () => "allowOnce" }, { model: "fake", settings: { editsInWorktree: "auto" } });
  await c.runtime.start("go");
  await until(() => running(mark).length > 0, 20_000);
  const program: number = engine.client.cliProcess.pid;
  ends.push(() => {
    for (const pid of [program, ...running(mark)]) try { process.kill(pid, "SIGKILL"); } catch {}
    model.stop();
  });
  const fail = () => {
    if (fault === "never answers the abort") process.kill(program, "SIGSTOP");
    else engine.session.abort = async () => {};
  };
  return { c, engine, model, program, mark, fail, conversation: c.of("sessionStarted")[0]!.conversationID };
}
const said = (request: any) => humanWords(request).join("\n");
const times = (text: string, part: string) => text.split(part).length - 1;

describe.each(faults)("a Copilot that %s", (fault) => {
  test("is over at a Stop, with its command, and the next message goes on in the same conversation", async () => {
    const { c, model, program, mark, fail, conversation } = await atWork(fault);
    fail();
    c.runtime.send("[graphcode] a letter", "queue");
    void c.runtime.stop();
    const asked = model.requests.length;
    expect(await soon(until(() => c.of("turnEnded").length === 1, 60_000))).toBe("over");
    expect([running(mark), isAlive(program)]).toEqual([[], false]);
    expect(await soon(c.runtime.whenIdle(), 20_000)).toBe("over");
    await c.say("next");
    expect(c.of("failure").map(({ message }) => message)).toEqual([LINE]);
    expect(c.of("turnEnded")[0]).toMatchObject({ stopped: true });
    const words = said(model.requests.at(-1));
    expect([times(words, "\ngo"), times(words, "a letter"), times(words, "next")]).toEqual([1, 1, 1]);
    expect(model.requests.length).toBe(asked + 2);
    expect(c.read("ran.txt")).toBe("ran\n");
    expect(new Set(c.of("sessionStarted").map(({ conversationID }) => conversationID))).toEqual(new Set([conversation]));
    await c.runtime.close();
  }, 60_000);

  test("is over when the chat closes, with its command, and is taken up again as it was", async () => {
    const { c, model, program, mark, fail, conversation } = await atWork(fault);
    fail();
    const began = Date.now();
    expect(await soon(c.runtime.close())).toBe("over");
    expect(Date.now() - began).toBeLessThan(2500);
    expect([running(mark), isAlive(program)]).toEqual([[], false]);
    expect(c.of("failure")).toEqual([]);
    const again = chat(model.make(), { permission: () => "allowOnce" }, { model: "fake", cwd: c.cwd, stateDir: c.stateDir, resume: conversation });
    await again.runtime.start();
    await again.runtime.whenIdle();
    await again.say("next");
    const words = said(model.requests.at(-1));
    expect([times(words, "\n\ngo"), times(words, "A restart cut off your last turn"), times(words, "next")]).toEqual([1, 1, 1]);
    expect(c.read("ran.txt")).toBe("ran\n");
    await again.runtime.close();
  }, 60_000);
});

test("a silent Copilot that does nothing is over as well when the chat closes", async () => {
  const model = scriptedCopilot([]);
  const engine = model.makeKeeping(false, { stopWaits: waits } as object) as any;
  const c = chat(engine, {}, { model: "fake" });
  await c.runtime.start("go");
  await c.runtime.whenIdle();
  const program: number = engine.client.cliProcess.pid;
  ends.push(() => { try { process.kill(program, "SIGKILL"); } catch {} model.stop(); });
  process.kill(program, "SIGSTOP");
  expect(await soon(c.runtime.close())).toBe("over");
  expect(isAlive(program)).toBe(false);
}, 60_000);

test.each(["before it is sent", "when it is sent"])("a first message that Copilot never got, %s, leaves a chat that works", async (when) => {
  const model = scriptedCopilot([]);
  const engine = model.makeKeeping(false, { stopWaits: waits } as object) as any;
  const c = chat(engine, {}, { model: "fake" });
  await c.runtime.start();
  const program: number = engine.client.cliProcess.pid;
  ends.push(() => { try { process.kill(program, "SIGKILL"); } catch {} model.stop(); });
  const { session } = engine;
  const send = session.send.bind(session);
  session.send = (message: any) => {
    process.kill(program, "SIGSTOP");
    return send(message);
  };
  if (when === "before it is sent") process.kill(program, "SIGSTOP");
  c.runtime.send("first", "queue");
  await until(() => when === "before it is sent" ? engine.isAsking : engine.turn !== undefined, 20_000);
  void c.runtime.stop();
  expect(await soon(c.runtime.whenIdle())).toBe("over");
  await c.say("next");
  expect(times(said(model.requests.at(-1)), "next")).toBe(1);
  expect(c.of("failure").map(({ message }) => message)).toEqual([LINE]);
  await c.runtime.close();
}, 60_000);

test("a silent Copilot that shortens the chat is over at a Stop", async () => {
  const model = scriptedCopilot(["one", "two"], undefined, undefined, () => new Promise(() => {}));
  const engine = model.makeKeeping(false, { stopWaits: waits } as object) as any;
  const c = chat(engine, {}, { model: "fake" });
  await c.runtime.start("go");
  await c.runtime.whenIdle();
  const program: number = engine.client.cliProcess.pid;
  ends.push(() => { try { process.kill(program, "SIGKILL"); } catch {} model.stop(); });
  void c.runtime.handle({ type: "compact" } as any).catch(() => {});
  await until(() => engine.compacting !== undefined);
  process.kill(program, "SIGSTOP");
  void c.runtime.stop();
  expect(await soon(c.runtime.whenIdle())).toBe("over");
  await c.say("next");
  expect(times(said(model.requests.at(-1)), "\ngo")).toBe(1);
  expect(c.of("failure").map(({ message }) => message)).toEqual([LINE]);
  await c.runtime.close();
}, 60_000);

test("a message that comes while a silent shortening is ended waits for the new Copilot", async () => {
  const model = scriptedCopilot(["one"], undefined, undefined, () => new Promise(() => {}));
  const engine = model.makeKeeping(false, { stopWaits: waits } as object) as any;
  const c = chat(engine, {}, { model: "fake" });
  await c.runtime.start("go");
  await c.runtime.whenIdle();
  const program: number = engine.client.cliProcess.pid;
  ends.push(() => { try { process.kill(program, "SIGKILL"); } catch {} model.stop(); });
  void engine.compact({}).catch(() => {});
  await until(() => engine.compacting !== undefined);
  process.kill(program, "SIGSTOP");
  void engine.interrupt();
  await engine.wake();
  expect([isAlive(program), engine.isReady, engine.client.cliProcess.pid === program]).toEqual([false, true, false]);
  await c.runtime.close();
}, 60_000);

test("a Stop leaves a healthy Copilot and its command in the background alone, and the end of that command ends no later turn", async () => {
  const [server, mark] = [1, 2].map(() => `${7000 + (process.pid % 1000)}.${(count += 1)}`) as [string, string];
  const model = scriptedCopilot([["bash", { command: `sleep ${server}`, description: "server", mode: "async" }], "ok", ["bash", { command: `sleep ${mark}`, description: "x" }], "all done"]);
  const engine = model.makeKeeping(false, { stopWaits: { stop: 3000, close: 500 } } as object) as any;
  const c = chat(engine, { permission: () => "allowOnce" }, { model: "fake", settings: { editsInWorktree: "auto" } });
  await c.runtime.start("go");
  await until(() => running(server).length > 0, 20_000);
  const program: number = engine.client.cliProcess.pid;
  ends.push(() => {
    for (const pid of [program, ...running(server), ...running(mark)]) try { process.kill(pid, "SIGKILL"); } catch {}
    model.stop();
  });
  await until(() => model.requests.length === 2, 10_000);
  await Bun.sleep(300);
  const began = Date.now();
  await c.runtime.stop();
  expect(await soon(c.runtime.whenIdle())).toBe("over");
  expect(Date.now() - began).toBeLessThan(2000);
  expect(c.of("turnEnded")[0]).toMatchObject({ stopped: true, goesOn: ["sleep"] });
  await Bun.sleep(3200);
  expect([running(server).length, isAlive(program), c.of("failure")]).toEqual([1, true, []]);
  void c.say("next");
  await until(() => running(mark).length > 0, 20_000);
  process.kill(running(server)[0]!, "SIGTERM");
  await Bun.sleep(1500);
  expect([running(mark).length, c.of("turnEnded").length]).toEqual([1, 1]);
  process.kill(running(mark)[0]!, "SIGTERM");
  expect(await soon(c.runtime.whenIdle())).toBe("over");
  expect(engine.client.cliProcess.pid).toBe(program);
  expect(c.of("assistantText").findLast(({ final }) => final)).toMatchObject({ turn: 2 });
  expect(c.records.map((record) => JSON.stringify(record)).join("")).toContain("all done");
  expect(c.of("turnEnded").at(-1)!.stopped).toBeUndefined();
  await c.runtime.close();
}, 60_000);

test("a Stop names the command that goes on, and not the one it ended", async () => {
  const [server, mark] = [1, 2].map(() => `${7000 + (process.pid % 1000)}.${(count += 1)}`) as [string, string];
  const model = scriptedCopilot([["bash", { command: `sleep ${server}`, description: "server", mode: "async", detach: true }], "ok", ["bash", { command: `sleep ${mark}`, description: "x" }], "ok", ["bash", { command: `sleep ${mark}`, description: "x" }]]);
  const engine = model.makeKeeping(false, { stopWaits: { stop: 3000, close: 500 } } as object) as any;
  const c = chat(engine, { permission: () => "allowOnce" }, { model: "fake", settings: { editsInWorktree: "auto" } });
  await c.runtime.start("go");
  await c.runtime.whenIdle();
  const program: number = engine.client.cliProcess.pid;
  ends.push(() => {
    for (const pid of [program, ...running(server), ...running(mark)]) try { process.kill(pid, "SIGKILL"); } catch {}
    model.stop();
  });
  for (const [turn, goesOn] of [[2, ["sleep"]], [3, undefined]] as const) {
    void c.say("next");
    await until(() => running(mark).length > 0, 20_000);
    if (turn === 3) process.kill(running(server)[0]!, "SIGTERM");
    await Bun.sleep(1200);
    await c.runtime.stop();
    expect(await soon(c.runtime.whenIdle())).toBe("over");
    expect(running(mark)).toEqual([]);
    if (turn === 2) {
      expect(running(server)).toHaveLength(1);
      await c.say("a word");
    }
    const ended = c.of("turnEnded").filter(({ stopped }) => stopped).at(-1)!;
    expect([ended.goesOn, c.of("failure")]).toEqual([goesOn ? [...goesOn] : undefined, []]);
  }
  await c.runtime.close();
}, 60_000);

test("a Copilot whose earlier command still runs says that this ended too", async () => {
  const [server, mark] = [1, 2].map(() => `${7000 + (process.pid % 1000)}.${(count += 1)}`) as [string, string];
  const model = scriptedCopilot([["bash", { command: `sleep ${server}`, description: "server", mode: "async" }], "ok", ["bash", { command: `sleep ${mark}`, description: "x" }]]);
  const engine = model.makeKeeping(false, { stopWaits: waits } as object) as any;
  const c = chat(engine, { permission: () => "allowOnce" }, { model: "fake", settings: { editsInWorktree: "auto" } });
  await c.runtime.start("go");
  await until(() => running(server).length > 0, 20_000);
  const program: number = engine.client.cliProcess.pid;
  ends.push(() => {
    for (const pid of [program, ...running(server), ...running(mark)]) try { process.kill(pid, "SIGKILL"); } catch {}
    model.stop();
  });
  await Bun.sleep(1200);
  await c.runtime.stop();
  await c.runtime.whenIdle();
  expect([running(server).length, c.of("failure")]).toEqual([1, []]);
  void c.say("next");
  await until(() => running(mark).length > 0, 20_000);
  process.kill(program, "SIGSTOP");
  await c.runtime.stop();
  await c.runtime.whenIdle();
  expect([running(server), running(mark)]).toEqual([[], []]);
  expect(c.of("failure").map(({ message }) => message)).toEqual([LINE.replace("ended it.", "ended it, and with it what earlier commands had left running.")]);
  await c.runtime.close();
}, 60_000);

test("a tool server that began while an earlier turn worked is no command that was left", async () => {
  const [first, mark] = [1, 2].map(() => `${7000 + (process.pid % 1000)}.${(count += 1)}`) as [string, string];
  const model = scriptedCopilot([["bash", { command: `sleep ${first}`, description: "x" }], "ok", ["bash", { command: `sleep ${mark}`, description: "x" }]]);
  const server = programServer(model.home, "look");
  const engine = model.makeKeeping(false, { stopWaits: waits } as object) as any;
  engine.whenMessageIsOut = () => until(() => running(first).length > 0, 20_000);
  const c = chat(engine, { permission: () => "allowOnce" }, { model: "fake", settings: { editsInWorktree: "auto" }, mcpServers: { workiq: server.entry } } as any);
  await c.runtime.start("go");
  await until(() => running(first).length > 0 && server.running().length > 0, 20_000);
  const program: number = engine.client.cliProcess.pid;
  ends.push(() => {
    for (const pid of [program, ...server.running(), ...running(first), ...running(mark)]) try { process.kill(pid, "SIGKILL"); } catch {}
    model.stop();
  });
  await Bun.sleep(1500);
  process.kill(running(first)[0]!, "SIGTERM");
  await c.runtime.whenIdle();
  void c.say("next");
  await until(() => running(mark).length > 0, 20_000);
  expect(server.running()).toHaveLength(1);
  process.kill(program, "SIGSTOP");
  await c.runtime.stop();
  await c.runtime.whenIdle();
  expect(server.running()).toEqual([]);
  expect(c.of("failure").map(({ message }) => message)).toEqual([LINE]);
  await c.runtime.close();
}, 60_000);

test("a Copilot that stops in time stays, and nothing is said", async () => {
  const { c, engine, program } = await atWork(faults[0]!);
  await c.runtime.stop();
  await c.runtime.whenIdle();
  await Bun.sleep(1000);
  expect([isAlive(program), engine.client.cliProcess.pid, c.of("failure")]).toEqual([true, program, []]);
  await c.say("next");
  expect(c.of("turnEnded")).toHaveLength(2);
  await c.runtime.close();
}, 60_000);

test("a chat that does not open again at once says why, keeps the message's place, and opens at the next one", async () => {
  const { c, engine, model, fail, conversation } = await atWork(faults[0]!);
  fail();
  void c.runtime.stop();
  await c.runtime.whenIdle();
  const { makeClient } = engine;
  engine.makeClient = () => {
    throw new Error("no program");
  };
  await c.say("next");
  expect(c.of("failure").map(({ message }) => message)).toEqual([LINE, "no program"]);
  engine.makeClient = makeClient;
  await c.say("again");
  const words = said(model.requests.at(-1));
  expect([times(words, "\n\ngo"), times(words, "next"), times(words, "again")]).toEqual([1, 1, 1]);
  expect(c.of("sessionStarted").at(-1)!.conversationID).toBe(conversation);
  expect(c.read("ran.txt")).toBe("ran\n");
  await c.runtime.close();
}, 60_000);

test("a close does not wait for the time a Stop has, and a second Stop does not give more", async () => {
  const { c, engine, program, mark, fail } = await atWork(faults[0]!);
  fail();
  engine.stopLimit.waits = {};
  delete engine.options.stopWaits;
  const left = () => Math.round((engine.stopLimit.at - Date.now()) / 100) / 10;
  void c.runtime.stop();
  expect(left()).toBeCloseTo(10, 0);
  const { at } = engine.stopLimit;
  await Bun.sleep(200);
  void c.runtime.stop();
  expect(engine.stopLimit.at).toBe(at);
  const began = Date.now();
  await c.runtime.close();
  // Nod's own process is gone 3 s after it began to close.
  expect(Date.now() - began).toBeLessThan(2700);
  expect([running(mark), isAlive(program)]).toEqual([[], false]);
}, 60_000);

describe("a program that is ended with everything below it", () => {
  const begin = (script: string) => {
    const { pid } = Bun.spawn(["bash", "-c", script], { stdio: ["ignore", "ignore", "ignore"] });
    ends.push(() => {
      for (const one of [pid, ...running(`8${process.pid}`)]) try { process.kill(one, "SIGKILL"); } catch {}
    });
    return pid;
  };
  const mark = `8${process.pid}`;

  test("takes a command along that does not want to end", async () => {
    const pid = begin(`(trap '' TERM; exec sleep ${mark}) & wait`);
    await until(() => running(mark).length === 1);
    await endWithAllBelow(pid);
    await Bun.sleep(100);
    expect([running(mark), isAlive(pid)]).toEqual([[], false]);
  });

  test("still runs what an earlier turn began, and no tool server or later command counts as that", async () => {
    const began = performance.now();
    const pid = begin(`sleep ${mark} & wait`);
    await until(() => running(mark).length === 1);
    await Bun.sleep(2200);
    const left = (before: number[], servers?: number[]) => hasLeftRunning(new Set(before), pid, servers);
    const [command] = running(mark);
    expect(await left([command!])).toBe(true);
    expect(await left([command!], [began])).toBe(false);
    expect(await left([command!], [began - 5000])).toBe(true);
    expect(await left([pid])).toBe(false);
    expect(await left([])).toBe(false);
  });

  test.skipIf(process.platform !== "darwin")("runs nothing with an idle shell, or with what keeps the Mac awake", async () => {
    const below = (name: string, parent: number) => Bun.spawnSync(["pgrep", "-P", String(parent), "-x", name]).stdout.toString().split("\n").filter(Boolean).map(Number);
    const pid = begin(`bash -c 'kill -STOP $$; :' & /usr/bin/caffeinate -t 20 & wait`);
    await until(() => below("bash", pid).length === 1 && below("caffeinate", pid).length === 1);
    const [idle] = below("bash", pid);
    const [awake] = below("caffeinate", pid);
    ends.push(() => [idle!, awake!].forEach((one) => { try { process.kill(one, "SIGKILL"); } catch {} }));
    expect(await hasLeftRunning(new Set([idle!]), pid)).toBe(false);
    expect(await hasLeftRunning(new Set([awake!]), pid)).toBe(false);
  });

  test("starts nothing more, though a shell below does not want to end", async () => {
    const pid = begin(`(trap : TERM; while :; do sleep ${mark}; done) & wait`);
    await until(() => running(mark).length === 1);
    await endWithAllBelow(pid);
    await Bun.sleep(300);
    expect([running(mark), isAlive(pid)]).toEqual([[], false]);
  });

  test("starts nothing more meanwhile", async () => {
    const pid = begin(`while :; do sleep ${mark}; done`);
    await until(() => running(mark).length === 1);
    await endWithAllBelow(pid);
    await Bun.sleep(300);
    expect([running(mark), isAlive(pid)]).toEqual([[], false]);
  });
});
