import { afterEach, describe, expect, test } from "bun:test";
import { readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import type { NodDelivery } from "../src/protocol";
import { chat } from "./engineChat";
import { FakeEngine, until } from "./fakeEngine";

const open: { runtime: { close(): Promise<void> } }[] = [];
afterEach(async () => {
  for (const one of open.splice(0)) await one.runtime.close();
});

type Options = Parameters<typeof chat>[2];

function begin(engine: FakeEngine = new FakeEngine(), options: Options = {}) {
  const c = { ...chat(engine, undefined, options), engine };
  open.push(c);
  return c;
}

const never = () => new Promise<never>(() => {});
const mail = (c: ReturnType<typeof begin>, n: number, delivery: NodDelivery = "queue") => c.runtime.send(`[graphcode] mail ${n}`, delivery);
const waits = (c: ReturnType<typeof begin>) => c.of("queueChanged").at(-1)?.forPerson?.map(({ text }) => text) ?? [];
const words = (texts: string[]) => texts.map((text) => text.match(/\bmail \d+|seen this already|mine/g)?.join(" "));

async function restarted(c: ReturnType<typeof begin>, isKilled = false, engine = new FakeEngine()) {
  const left = ["conversation.json", "events.jsonl"].map((name) => [join(c.stateDir, name), readFileSync(join(c.stateDir, name), "utf8")] as const);
  await c.runtime.close();
  if (isKilled) for (const [path, content] of left) writeFileSync(path, content);
  const again = begin(engine, { cwd: c.cwd, stateDir: c.stateDir, resume: "conv-1" });
  await again.runtime.start();
  await again.runtime.whenIdle();
  return again;
}

/** Copilot, Codex and Claude: a message from another loop starts a turn, and none is kept back. */
describe("mail and a stop, on an engine that keeps no mail back", () => {
  for (const delivery of ["queue", "steer"] as const)
    for (const end of ["stays", "quits", "is killed"] as const)
      test(`${delivery} mail that came during the turn waits for the person when the chat ${end}`, async () => {
        const c = begin(new FakeEngine([never]));
        await c.runtime.start("mine");
        await until(() => c.engine.turns.length === 1);
        mail(c, 1, delivery);
        c.runtime.send("dropped by the stop", delivery);
        await c.runtime.stop();
        await c.runtime.whenIdle();
        expect([words(c.engine.turns), waits(c), c.of("queueChanged").at(-1)?.waitsBecause]).toEqual([["mine"], ["[graphcode] mail 1"], "stopped"]);
        const again = end === "stays" ? c : await restarted(c, end === "is killed");
        const before = again.engine.turns.length;
        expect(before).toBe(again === c ? 1 : 0);
        await again.say("mine");
        await again.say("mine");
        expect(words(again.engine.turns.slice(before))).toEqual(["mail 1 mine", "mine"]);
        expect(again.engine.turns.join()).not.toContain("dropped by the stop");
      });

  test("the next message from another loop starts its turn as before, and takes the kept one along", async () => {
    const c = begin(new FakeEngine([never]));
    await c.runtime.start("mine");
    await until(() => c.engine.turns.length === 1);
    mail(c, 1);
    await c.runtime.stop();
    await c.runtime.whenIdle();
    mail(c, 2);
    await c.runtime.whenIdle();
    expect(words(c.engine.turns)).toEqual(["mine", "mail 1 mail 2"]);
  });

  for (const isKilled of [false, true])
    test(`a stop while the engine opens keeps the mail that was to begin the turn${isKilled ? ", also when the process is killed then" : ""}`, async () => {
      const gate = Promise.withResolvers<undefined>();
      let isOpening = false;
      const c = begin(Object.assign(new FakeEngine(), { wake: () => ((isOpening = true), gate.promise) }));
      await c.runtime.start();
      mail(c, 1);
      await until(() => isOpening);
      mail(c, 2);
      void c.runtime.stop();
      if (!isKilled) gate.resolve(undefined);
      const restarting = isKilled ? restarted(c, true) : undefined;
      gate.resolve(undefined);
      const again = (await restarting) ?? c;
      Object.assign(again.engine, { wake: undefined });
      await again.runtime.whenIdle();
      expect(again.engine.turns).toEqual([]);
      await again.say("mine");
      expect(words(again.engine.turns)).toEqual(["mail 1 mail 2 mine"]);
    });

  for (const between of ["nothing", "the person's message"])
    for (const end of ["stays", "quits", "is killed"] as const)
      test(`two stops while the engine opens, with ${between} in between, keep the mail once when the chat ${end}`, async () => {
        const gate = Promise.withResolvers<undefined>();
        let isOpening = false;
        const c = begin(Object.assign(new FakeEngine(), { wake: () => ((isOpening = true), gate.promise) }));
        await c.runtime.start();
        mail(c, 1);
        await until(() => isOpening);
        void c.runtime.stop();
        if (between !== "nothing") c.runtime.send("dropped by the stop", "queue");
        void c.runtime.stop();
        const saved = JSON.parse(readFileSync(join(c.stateDir, "conversation.json"), "utf8")).waiting.forPerson;
        expect(saved.map(({ text }: { text: string }) => text)).toEqual(["[graphcode] mail 1"]);
        const restarting = end === "stays" ? undefined : restarted(c, end === "is killed");
        gate.resolve(undefined);
        const again = (await restarting) ?? c;
        Object.assign(again.engine, { wake: undefined });
        await again.runtime.whenIdle();
        expect(again.engine.turns).toEqual([]);
        await again.say("mine");
        await again.say("mine");
        expect(words(again.engine.turns)).toEqual(["mail 1 mine", "mine"]);
      });

  test("mail joined with other words that wait for the next turn is kept by a stop too", async () => {
    const c = begin();
    await c.runtime.start("mine");
    await c.runtime.whenIdle();
    const settling = Promise.withResolvers<void>();
    const runtime = c.runtime as any;
    runtime.settling = settling.promise.then(() => (runtime.settling = undefined));
    runtime.steerBuffer = [{ id: "a", text: "[graphcode] mail 1", attachments: [], fromOthers: true }, { id: "b", text: "the person's", attachments: [] }];
    runtime.queueLeftoverSteers();
    runtime.pump();
    await c.runtime.stop();
    settling.resolve();
    await c.runtime.whenIdle();
    await c.say("mine");
    expect(words(c.engine.turns)).toEqual(["mine", "mail 1 mine"]);
    expect(c.engine.turns.join()).not.toContain("the person's");
  });

  test("kept mail that went out in a turn which was cut or failed is told again", async () => {
    for (const end of ["cut", "failed"]) {
      const c = begin(new FakeEngine([never, end === "cut" ? never : () => ({ lastMessage: "", failure: { kind: "engineError", message: "it broke" } })]));
      await c.runtime.start("mine");
      await until(() => c.engine.turns.length === 1);
      mail(c, 1);
      await c.runtime.stop();
      await c.runtime.whenIdle();
      c.runtime.send("mine", "queue");
      await until(() => c.engine.turns.length === 2);
      if (end === "failed") {
        await c.runtime.whenIdle();
        expect(c.of("queueChanged").at(-1)!.seq).toBeGreaterThan(c.of("turnStarted").at(-1)!.seq);
        expect(waits(c)).toEqual(["[graphcode] mail 1"]);
      }
      const again = end === "cut" ? await restarted(c, true) : c;
      if (end === "failed") await c.say("mine");
      expect(words(again.engine.turns).at(-1)).toBe("seen this already mail 1 mine");
      await again.say("mine");
      expect(words(again.engine.turns).at(-1)).toBe("mine");
    }
  });

  test("a process that is killed just before a turn is in the log sends all of it once", async () => {
    const c = begin(new FakeEngine([never, never]));
    await c.runtime.start("mine");
    await until(() => c.engine.turns.length === 1);
    mail(c, 1);
    await c.runtime.stop();
    await c.runtime.whenIdle();
    mail(c, 2);
    await until(() => c.engine.turns.length === 2);
    const path = join(c.stateDir, "events.jsonl");
    const lines = readFileSync(path, "utf8").trimEnd().split("\n");
    writeFileSync(path, lines.slice(0, lines.findLastIndex((line) => line.includes('"turnStarted"'))).join("\n") + "\n");
    const again = await restarted(c, true);
    expect(words(again.engine.turns)).toEqual(["mail 1 mail 2"]);
  });

  test("mail whose turn the person stops was heard, and is not told again", async () => {
    const c = begin(new FakeEngine([never]));
    await c.runtime.start();
    mail(c, 1);
    await until(() => c.engine.turns.length === 1);
    await c.runtime.stop();
    await c.runtime.whenIdle();
    await c.say("mine");
    expect(words(c.engine.turns)).toEqual(["mail 1", "mine"]);
  });

  test("a cut turn that mail began, with kept mail along, is carried on with both", async () => {
    const c = begin(new FakeEngine([never, never]));
    await c.runtime.start("mine");
    await until(() => c.engine.turns.length === 1);
    mail(c, 1);
    await c.runtime.stop();
    await c.runtime.whenIdle();
    mail(c, 2);
    await until(() => c.engine.turns.length === 2);
    const again = await restarted(c, true);
    expect(again.engine.turns).toHaveLength(1);
    expect(words(again.engine.turns)[0]!.replace("seen this already ", "").split(" mail ").length).toBe(2);
    expect(again.engine.turns[0]).toContain("A restart cut off your last turn");
  });

  test("kept mail waits for the person also when the chat goes on with another provider", async () => {
    const c = begin(new FakeEngine([never]));
    await c.runtime.start("mine");
    await until(() => c.engine.turns.length === 1);
    mail(c, 1);
    await c.runtime.stop();
    await c.runtime.whenIdle();
    const again = await restarted(c, false, new FakeEngine([], [], "copilot"));
    expect(again.engine.turns).toEqual([]);
    await again.say("mine");
    expect(again.engine.turns).toHaveLength(1);
    expect(again.engine.turns[0]).toEndWith("mine\n</message>");
    expect(again.engine.turns[0]).toContain("[graphcode] mail 1\n</message>");
  });

  test("a stop with no mail says and saves nothing new", async () => {
    const c = begin(new FakeEngine([never]));
    await c.runtime.start("mine");
    await until(() => c.engine.turns.length === 1);
    await c.runtime.stop();
    await c.runtime.whenIdle();
    expect(c.of("queueChanged")).toEqual([]);
    expect(JSON.parse(readFileSync(join(c.stateDir, "conversation.json"), "utf8")).waiting.forPerson).toBeUndefined();
  });
});
