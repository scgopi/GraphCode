import { afterEach, describe, expect, test } from "bun:test";
import { readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import type { EngineFailure, TurnCallbacks, TurnResult } from "../src/engine";
import { chat } from "./engineChat";
import { FakeEngine, tick, until } from "./fakeEngine";

const open: { runtime: { close(): Promise<void> } }[] = [];
afterEach(async () => {
  for (const one of open.splice(0)) await one.runtime.close();
});

type Script = (callbacks: TurnCallbacks, text: string) => TurnResult | Promise<TurnResult>;
const never: Script = () => new Promise<never>(() => {});
const fail = (message = "network error", extra: Partial<EngineFailure> = {}): Script => () => ({
  lastMessage: "",
  failure: { kind: "engineError", message, ...extra },
});

function begin(engine: FakeEngine = new FakeEngine(), options: Parameters<typeof chat>[2] = {}) {
  const c = { ...chat(engine, undefined, options), engine };
  open.push(c);
  return c;
}

const mail = (c: ReturnType<typeof begin>, text: string) => c.runtime.send(`[graphcode] ${text}`, "queue");
const waits = (c: ReturnType<typeof begin>) => c.of("queueChanged").at(-1)?.forPerson?.map(({ text }) => text);
const why = (c: ReturnType<typeof begin>) => c.of("queueChanged").at(-1)?.waitsBecause;

async function restarted(c: ReturnType<typeof begin>, engine: FakeEngine, isKilled = false) {
  const left = ["conversation.json", "events.jsonl"].map((name) => [join(c.stateDir, name), readFileSync(join(c.stateDir, name), "utf8")] as const);
  await c.runtime.close();
  if (isKilled) for (const [path, content] of left) writeFileSync(path, content);
  const again = begin(engine, { cwd: c.cwd, stateDir: c.stateDir, resume: "conv-1" });
  await again.runtime.start();
  await Promise.race([again.runtime.whenIdle(), tick(150)]);
  return again;
}

describe("a letter from another loop is not lost when its turn fails", () => {
  test("the letter that began a failed turn and the one that went along both come back once, marked", async () => {
    const engine = new FakeEngine([never, fail("cancelled by queue clear")]);
    const c = begin(engine);
    await c.runtime.start("go");
    await until(() => engine.turns.length === 1);
    mail(c, "letter-1");
    mail(c, "letter-2");
    await c.runtime.stop();
    await until(() => engine.turns.length >= 2);
    await c.runtime.whenIdle();
    await c.say("next");
    const after = engine.turns.slice(2).join("\n");
    expect(["letter-1", "letter-2"].map((one) => after.split(one).length - 1)).toEqual([1, 1]);
    expect(engine.turns[2]).toContain("You may have seen this already");
    expect(engine.turns[2]!.indexOf("letter-1")).toBeLessThan(engine.turns[2]!.indexOf("letter-2"));
    expect(engine.turns[3]).toBe("next");
  });

  test.each([
    ["with the turn it began", false],
    ["because Copilot never took it", true],
  ])("a letter that comes back %s is told to the goal check once", async (_, isNotTaken) => {
    const engine = new FakeEngine([
      (callbacks, text) => {
        if (isNotTaken) callbacks.notTaken?.(text, false);
        return { lastMessage: "", ...(isNotTaken ? {} : { failure: { kind: "engineError" as const, message: "network error" } }) };
      },
      () => ({ lastMessage: "done" }),
    ]);
    engine.queueAnswer('{"clauses":[{"index":0,"met":true,"evidence":"ok"}]}');
    engine.queueAnswer('{"clauses":[{"index":0,"met":true,"evidence":"ok"}]}');
    const c = begin(engine, { loopType: "goal", goal: "Everything is done" });
    await c.runtime.start();
    mail(c, "letter-1");
    await until(() => engine.turns.length === 2);
    await c.runtime.whenIdle();
    expect(engine.asks.at(-1)!.prompt.split("letter-1")).toHaveLength(2);
  });

  test("a letter that Copilot dropped twice waits, and the goal is judged then", async () => {
    const drop: Script = (callbacks, text) => {
      callbacks.notTaken?.(text, false);
      return { lastMessage: "" };
    };
    const engine = new FakeEngine([drop, drop, drop, drop]);
    engine.queueAnswer('{"clauses":[{"index":0,"met":true,"evidence":"ok"}]}');
    const c = begin(engine, { loopType: "goal", goal: "Everything is done" });
    await c.runtime.start();
    mail(c, "letter-1");
    await until(() => engine.asks.length === 1);
    await c.runtime.whenIdle();
    await tick(50);
    expect([engine.turns.length, engine.asks.length]).toEqual([2, 1]);
    expect(waits(c)).toEqual(["[graphcode] letter-1"]);
    expect(why(c)).toBe("failed");
  });

  test("failed after the first words: the letter comes back marked as repeated", async () => {
    const engine = new FakeEngine([
      (callbacks) => {
        callbacks.text("m1", "starting on it", false);
        return { lastMessage: "starting on it", failure: { kind: "engineError", message: "connection lost" } };
      },
    ]);
    const c = begin(engine);
    await c.runtime.start();
    mail(c, "letter-1");
    await c.runtime.whenIdle();
    expect(engine.turns).toHaveLength(2);
    expect(engine.turns[1]).toContain("You may have seen this already");
    expect(engine.turns[1]).toContain("letter-1");
  });

  test("one retry then wait; letters during a failed turn wait; a letter after the second failure tries once without resetting the count; a success resets it", async () => {
    const turn1 = Promise.withResolvers<TurnResult>();
    const turn2 = Promise.withResolvers<TurnResult>();
    const engine = new FakeEngine([
      () => turn1.promise,
      () => turn2.promise,
      fail("still down"),
      () => ({ lastMessage: "ok" }),
      fail("brief blip"),
      () => ({ lastMessage: "recovered" }),
    ]);
    const c = begin(engine);
    await c.runtime.start();
    mail(c, "m1");
    await until(() => engine.turns.length === 1);
    mail(c, "m2");
    turn1.resolve({ lastMessage: "", failure: { kind: "engineError", message: "fail 1" } });
    await until(() => engine.turns.length === 2);
    mail(c, "m3");
    turn2.resolve({ lastMessage: "", failure: { kind: "engineError", message: "fail 2" } });
    await c.runtime.whenIdle();
    await tick(60);

    // Bounded at 2 turns (initial + 1 retry); m1, m2, m3 all wait in order with failure visible.
    expect(engine.turns).toHaveLength(2);
    expect(engine.turns[1]).toContain("You may have seen this already");
    expect(engine.turns[1]).toContain("m1");
    expect(engine.turns[1]).toContain("m2");
    expect(waits(c)).toEqual(["[graphcode] m1", "[graphcode] m2", "[graphcode] m3"]);
    expect(why(c)).toBe("failed");

    // The failure record stands after the last turnStarted, so the graph shows the failure while mail waits.
    const types = c.records.map(({ type }) => type);
    expect(types.lastIndexOf("failure")).toBeGreaterThan(types.lastIndexOf("turnStarted"));

    // A letter after the 2nd failure begins ONE turn (carrying m1..m3), does NOT reset the count.
    mail(c, "m4");
    await c.runtime.whenIdle();
    await tick(60);
    expect(engine.turns).toHaveLength(3);
    expect(engine.turns[2]).toContain("m1");
    expect(engine.turns[2]).toContain("m2");
    expect(engine.turns[2]).toContain("m3");
    expect(engine.turns[2]).toContain("m4");
    expect(waits(c)).toEqual(["[graphcode] m1", "[graphcode] m2", "[graphcode] m3", "[graphcode] m4"]);
    expect(why(c)).toBe("failed");

    // A succeeding turn resets the failure count so a later failure gets its one retry again.
    mail(c, "m5");
    await c.runtime.whenIdle();
    expect(engine.turns).toHaveLength(4);
    expect(engine.turns[3]).toContain("m5");

    mail(c, "m6");
    await c.runtime.whenIdle();
    expect(engine.turns).toHaveLength(6);
    expect(engine.turns[5]).toContain("You may have seen this already");
    expect(engine.turns[5]).toContain("m6");
  });

  test("Stop during a turn: no automatic retry; notTaken(true) returns unmarked, notTaken(false) returns marked", async () => {
    for (const [isSure, expectRepeated] of [[true, false], [false, true]] as const) {
      let drop = () => {};
      const engine = new FakeEngine([
        (callbacks, text) => new Promise<TurnResult>((resolve) => {
          drop = () => (callbacks.notTaken?.(text, isSure), resolve({ lastMessage: "", interrupted: true }));
        }),
      ]);
      const c = begin(engine);
      await c.runtime.start();
      mail(c, "m1");
      await until(() => engine.turns.length === 1);
      const stopping = c.runtime.stop();
      drop();
      await stopping;
      await c.runtime.whenIdle();
      await tick(50);
      expect(engine.turns).toHaveLength(1);
      expect(waits(c)).toEqual(["[graphcode] m1"]);
      await c.say("next");
      expect(engine.turns).toHaveLength(2);
      expect(engine.turns[1]).toContain("m1");
      expect(engine.turns[1]!.includes("You may have seen this already")).toBe(expectRepeated);
    }

    // A Stop that ends with a failure (without usedUp or notTaken) does not retry or re-queue heard mail.
    const gate = Promise.withResolvers<TurnResult>();
    const engine = new FakeEngine([() => gate.promise]);
    engine.interrupt = async () => gate.resolve({ lastMessage: "", failure: { kind: "engineError", message: "aborted" } });
    const c = begin(engine);
    await c.runtime.start();
    mail(c, "heard");
    await until(() => engine.turns.length === 1);
    await c.runtime.stop();
    await c.runtime.whenIdle();
    await tick(50);
    expect(engine.turns).toHaveLength(1);
    await c.say("after");
    expect(engine.turns[1]).toBe("after");
  });

  test("used-up plan: no immediate retry, later mail waits too, comes back once at until", async () => {
    const future = new Date(Date.now() + 60_000).toISOString();
    const engine = new FakeEngine([fail("plan used up", { usedUp: true, until: future })]);
    const c = begin(engine);
    await c.runtime.start();
    mail(c, "m1");
    await c.runtime.whenIdle();
    mail(c, "m2");
    await c.runtime.whenIdle();
    await tick(50);
    expect(engine.turns).toHaveLength(1);
    expect([waits(c), why(c)]).toEqual([["[graphcode] m1", "[graphcode] m2"], "usedUp"]);
    expect(c.of("queueChanged").at(-1)?.waitsUntil).toBeDefined();

    // Bring until forward so it fires once, then fails again -> stays held without a 3rd turn.
    const again = await restarted(c, new FakeEngine([fail("still broken")]));
    expect(again.engine.turns).toHaveLength(0);
    const { mailStarts } = again.runtime as unknown as { mailStarts: { set(state: object): void; state: object } };
    mailStarts.set({ ...mailStarts.state, until: new Date(Date.now() + 120).toISOString() });
    await until(() => again.engine.turns.length === 1, 5000);
    await again.runtime.whenIdle();
    await tick(60);
    expect(again.engine.turns).toHaveLength(1);
    expect(again.engine.turns[0]).toContain("You may have seen this already");
    expect(again.engine.turns[0]).toContain("m1");
    expect(again.engine.turns[0]).toContain("m2");
    expect(why(again)).toBe("failed");
  });

  test("a used-up plan that names no time is tried again after an hour, each time once, and no time is shown as the provider's", async () => {
    const usedUp = fail("plan used up", { usedUp: true });
    const c = begin(new FakeEngine([usedUp, usedUp, usedUp]));
    await c.runtime.start();
    mail(c, "m1");
    await c.runtime.whenIdle();
    mail(c, "m2");
    await c.runtime.whenIdle();
    await tick(50);
    expect([c.engine.turns.length, waits(c), why(c)]).toEqual([1, ["[graphcode] m1", "[graphcode] m2"], "usedUp"]);
    type Held = { mailStarts: { set(state: object): void; state: { until?: string } } };
    const inAnHour = (one: typeof c) => {
      const left = Date.parse((one.runtime as unknown as Held).mailStarts.state.until ?? "") - Date.now();
      return left > 3_500_000 && left <= 3_600_000;
    };
    const anHourLater = (one: typeof c) => {
      const { mailStarts } = one.runtime as unknown as Held;
      mailStarts.set({ ...mailStarts.state, until: new Date(Date.now() + 50).toISOString() });
    };
    expect(inAnHour(c)).toBe(true);

    anHourLater(c);
    await until(() => c.engine.turns.length === 2, 5000);
    await c.runtime.whenIdle();
    await tick(60);
    expect([c.engine.turns.length, why(c), inAnHour(c)]).toEqual([2, "usedUp", true]);

    // The same after a restart.
    const again = await restarted(c, new FakeEngine([() => ({ lastMessage: "ok" })]));
    expect([again.engine.turns.length, inAnHour(again)]).toEqual([0, true]);
    anHourLater(again);
    await until(() => again.engine.turns.length === 1, 5000);
    for (const words of ["m1", "m2"]) expect(again.engine.turns[0]).toContain(words);

    const shown = [...c.records, ...again.records];
    expect(shown.filter((one) => "waitsUntil" in one || (one.type === "failure" && "until" in one))).toEqual([]);
  });

  test("restart after second failure is no new attempt; count and waiting letters outlive restart", async () => {
    const engine = new FakeEngine([fail("fail 1"), fail("fail 2")]);
    const c = begin(engine);
    await c.runtime.start();
    mail(c, "m1");
    await c.runtime.whenIdle();
    expect(engine.turns).toHaveLength(2);

    const again = await restarted(c, new FakeEngine([fail("fail 3")]));
    expect(again.engine.turns).toHaveLength(0);
    expect([waits(again), why(again)]).toEqual([["[graphcode] m1"], "failed"]);

    // A new letter after restart still sees failures === 2, so if it fails it gets no extra retry.
    mail(again, "m2");
    await again.runtime.whenIdle();
    await tick(50);
    expect(again.engine.turns).toHaveLength(1);
    expect([waits(again), why(again)]).toEqual([["[graphcode] m1", "[graphcode] m2"], "failed"]);

    await again.say("human");
    expect(again.engine.turns).toHaveLength(2);
    expect(again.engine.turns[1]).toContain("m1");
    expect(again.engine.turns[1]).toContain("m2");

    // Count after 1st failure (before hold is set) also outlives a restart.
    const first = begin(new FakeEngine([fail("fail 1")]));
    await first.runtime.start();
    await first.say("p1");
    const afterOne = await restarted(first, new FakeEngine([fail("fail 2")]));
    mail(afterOne, "m3");
    await afterOne.runtime.whenIdle();
    await tick(50);
    expect(afterOne.engine.turns).toHaveLength(1);
    expect([waits(afterOne), why(afterOne)]).toEqual([["[graphcode] m3"], "failed"]);
  });

  test("after the second failure a heartbeat takes the waiting letters along", async () => {
    const c = begin(new FakeEngine([fail("fail 1"), fail("fail 2")]));
    await c.runtime.start();
    mail(c, "m1");
    mail(c, "m2");
    await c.runtime.whenIdle();
    await tick(50);
    expect([c.engine.turns.length, waits(c)]).toEqual([2, ["[graphcode] m1", "[graphcode] m2"]]);
    c.runtime.send("look again", "queue", [], "timer");
    await c.runtime.whenIdle();
    await tick(50);
    expect(c.engine.turns).toHaveLength(3);
    for (const words of ["look again", "m1", "m2", "You may have seen this already"]) expect(c.engine.turns[2]).toContain(words);
    await c.say("next");
    expect(c.engine.turns[3]).toBe("next");
  });

  test("process ended during a mail turn and resumed: carried on once, and still not lost if carry-on fails", async () => {
    const engine = new FakeEngine([never]);
    const c = begin(engine);
    await c.runtime.start();
    mail(c, "m1");
    await until(() => engine.turns.length === 1);
    const again = await restarted(c, new FakeEngine([fail("carry-on broke")]), true);
    await again.runtime.whenIdle();
    expect(again.engine.turns).toHaveLength(2);
    expect(again.engine.turns[0]).toContain("A restart cut off your last turn");
    expect(again.engine.turns[1]).toContain("You may have seen this already");
    expect(again.engine.turns[1]).toContain("m1");
  });

  test("person's own messages stay unchanged, and joined person message + waiting mail counts as the one new attempt", async () => {
    // Person's two messages: first stays with failure, second goes again.
    const solo = begin(new FakeEngine([never, fail("boom")]));
    await solo.runtime.start("go");
    await until(() => solo.engine.turns.length === 1);
    solo.runtime.send("p1", "steer");
    solo.runtime.send("p2", "steer");
    await solo.runtime.stop();
    await until(() => solo.engine.turns.length >= 2);
    await solo.runtime.whenIdle();
    await solo.say("next");
    const after = solo.engine.turns.slice(2).join("\n");
    expect(["p1", "p2"].map((one) => after.split(one).length - 1)).toEqual([0, 1]);

    // Joined person message p2 carries m1 along as the one new attempt: if that fails too, m1 waits.
    const mixed = begin(new FakeEngine([never, fail("fail 1"), fail("fail 2")]));
    await mixed.runtime.start("go");
    await until(() => mixed.engine.turns.length === 1);
    mixed.runtime.send("p1", "steer");
    mixed.runtime.send("p2", "steer");
    mail(mixed, "m1");
    await mixed.runtime.stop();
    await until(() => mixed.engine.turns.length >= 2);
    await mixed.runtime.whenIdle();
    await tick(60);
    expect(mixed.engine.turns).toHaveLength(3);
    expect(mixed.engine.turns[2]).toContain("p2");
    expect(mixed.engine.turns[2]).toContain("m1");
    expect([waits(mixed), why(mixed)]).toEqual([["[graphcode] m1"], "failed"]);
  });

  test("mail taken via takeSteer during a turn that fails is not lost", async () => {
    const engine = new FakeEngine([
      async (callbacks) => {
        await until(() => c.of("userMessage").length === 2);
        callbacks.takeSteer();
        return { lastMessage: "", failure: { kind: "engineError", message: "mid-turn fail" } };
      },
    ]);
    const c = begin(engine);
    await c.runtime.start("mine");
    await until(() => engine.turns.length === 1);
    mail(c, "steered-1");
    await c.runtime.whenIdle();
    expect(engine.turns).toHaveLength(2);
    expect(engine.turns[1]).toContain("You may have seen this already");
    expect(engine.turns[1]).toContain("steered-1");
  });

  test("an engine with keepsMail stays unchanged (holds on first failure, no automatic retry)", async () => {
    const engine = Object.assign(new FakeEngine([fail("broke")]), { keepsMail: true, mailStartsTurn: true, waitsForPerson: true });
    const c = begin(engine);
    await c.runtime.start();
    mail(c, "m1");
    await c.runtime.whenIdle();
    mail(c, "m2");
    await c.runtime.whenIdle();
    await tick(50);
    expect(engine.turns).toHaveLength(1);
    expect([waits(c), why(c)]).toEqual([["[graphcode] m1", "[graphcode] m2"], "failed"]);
  });

  test("an engine that returns mail via notTaken(false) without a failure or Stop retries once, then waits", async () => {
    const drop: Script = (callbacks, text) => (callbacks.notTaken?.(text, false), { lastMessage: "" });
    const engine = new FakeEngine([drop, drop, drop]);
    const c = begin(engine);
    await c.runtime.start();
    mail(c, "m1");
    await c.runtime.whenIdle();
    await tick(50);
    expect(engine.turns).toHaveLength(2);
    expect(engine.turns[1]).toContain("You may have seen this already");
    expect([waits(c), why(c)]).toEqual([["[graphcode] m1"], "failed"]);
  });
});
