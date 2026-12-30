import { afterEach, describe, expect, test } from "bun:test";
import { readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import type { NodDelivery } from "../src/protocol";
import { chat } from "./engineChat";
import { FakeEngine, tick, until } from "./fakeEngine";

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
const words = (texts: string[]) => texts.map((text) => text.match(/\bmail \d+|seen this already|mine/g)?.join(" "));

async function restarted(c: ReturnType<typeof begin>, isKilled = false, engine = new FakeEngine()) {
  const left = ["conversation.json", "events.jsonl"].map((name) => [join(c.stateDir, name), readFileSync(join(c.stateDir, name), "utf8")] as const);
  await c.runtime.close();
  if (isKilled) for (const [path, content] of left) writeFileSync(path, content);
  const again = begin(engine, { cwd: c.cwd, stateDir: c.stateDir, resume: "conv-1" });
  await again.runtime.start();
  // A chat that waits for the person is never idle.
  await Promise.race([again.runtime.whenIdle(), tick(200)]);
  return again;
}

/** Copilot, Codex and Claude: what came during a turn goes out after a stop, once. */
describe("mail and a stop, on an engine that keeps no mail back", () => {
  for (const delivery of ["queue", "steer"] as const)
    for (const end of ["stays", "quits", "is killed"] as const)
      test(`${delivery} mail that came during the turn is told once when the chat ${end}`, async () => {
        const c = begin(new FakeEngine([never]));
        await c.runtime.start("mine");
        await until(() => c.engine.turns.length === 1);
        mail(c, 1, delivery);
        const stopping = c.runtime.stop();
        const again = end === "stays" ? c : await restarted(c, end === "is killed");
        await stopping;
        await again.runtime.whenIdle();
        await again.say("mine");
        const all = words([...new Set([...c.engine.turns, ...again.engine.turns])]).join(" ");
        expect(all.match(/mail 1/g)).toHaveLength(1);
        expect(c.of("queueChanged").every(({ waitsBecause }) => waitsBecause === undefined)).toBe(true);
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
        if (between !== "nothing") c.runtime.send("mine", "steer");
        void c.runtime.stop();
        const saved = JSON.parse(readFileSync(join(c.stateDir, "conversation.json"), "utf8")).waiting.forPerson;
        expect(saved.map(({ text }: { text: string }) => text)).toEqual(["[graphcode] mail 1"]);
        const restarting = end === "stays" ? undefined : restarted(c, end === "is killed");
        gate.resolve(undefined);
        const again = (await restarting) ?? c;
        Object.assign(again.engine, { wake: undefined });
        await again.runtime.whenIdle();
        if (between === "nothing") {
          expect(again.engine.turns).toEqual([]);
          await again.say("mine");
        }
        await again.say("mine");
        expect(words(again.engine.turns)).toEqual(["mail 1 mine", "mine"]);
      });

  test("mail that went along in a turn which was cut or failed is told again", async () => {
    for (const end of ["cut", "failed"]) {
      const c = begin(new FakeEngine([never, end === "cut" ? never : () => ({ lastMessage: "", failure: { kind: "engineError", message: "it broke" } })]));
      await c.runtime.start("mine");
      await until(() => c.engine.turns.length === 1);
      c.runtime.send("mine", "steer");
      mail(c, 1);
      await c.runtime.stop();
      await until(() => c.engine.turns.length === 2);
      expect(words(c.engine.turns)[1]).toBe("mine mail 1");
      const again = end === "cut" ? await restarted(c, true) : c;
      await again.runtime.whenIdle();
      expect(words(again.engine.turns).at(-1)).toBe(end === "cut" ? "mine mail 1" : "seen this already mail 1");
      await again.say("mine");
      expect(words(again.engine.turns).at(-1)).toBe("mine");
    }
  });

  test("a process that is killed just before a turn is in the log sends all of it once", async () => {
    const c = begin(new FakeEngine([never, never]));
    await c.runtime.start("mine");
    await until(() => c.engine.turns.length === 1);
    mail(c, 1);
    mail(c, 2);
    await c.runtime.stop();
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

  test("a cut turn that several messages of loops share is carried on with all of them", async () => {
    const c = begin(new FakeEngine([never, never]));
    await c.runtime.start("mine");
    await until(() => c.engine.turns.length === 1);
    mail(c, 1);
    mail(c, 2);
    await c.runtime.stop();
    await until(() => c.engine.turns.length === 2);
    const again = await restarted(c, true);
    expect(words(again.engine.turns)).toEqual(["mail 1 mail 2"]);
    expect(again.engine.turns[0]).toContain("A restart cut off your last turn");
  });

  test("they are told once also when the chat goes on with another provider", async () => {
    const c = begin(new FakeEngine([never, never]));
    await c.runtime.start("mine");
    await until(() => c.engine.turns.length === 1);
    mail(c, 1);
    mail(c, 2);
    await c.runtime.stop();
    await until(() => c.engine.turns.length === 2);
    const again = await restarted(c, false, new FakeEngine([], [], "copilot"));
    await again.say("mine");
    await again.say("mine");
    const last = again.engine.turns.slice(-2).map((text) => text.replace(/^[^]*?(?=<message|mine$)/, ""));
    expect(words([again.engine.turns.join(" ")])[0]!.match(/seen this already mail [12]/g)).toEqual(["seen this already mail 1", "seen this already mail 2"]);
    expect(last).toHaveLength(2);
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
