import { afterEach, describe, expect, test } from "bun:test";
import { chat } from "./engineChat";
import { until } from "./fakeEngine";
import { scriptedCopilot, type Call } from "./scriptedCopilot";

const closing: (() => unknown)[] = [];
afterEach(async () => {
  for (const close of closing.splice(0).reverse()) await close();
});

function begin(calls: (Call | string)[], beforeSummary?: () => void | Promise<void>) {
  const model = scriptedCopilot(calls, undefined, undefined, beforeSummary ?? (() => {}));
  const engine = model.make();
  const c = chat(engine, { permission: () => "allowOnce" }, { model: "fake" });
  closing.push(model.stop, () => c.runtime.close());
  const compact = async () => {
    await c.runtime.handle({ type: "compact" });
    await c.runtime.whenIdle();
  };
  const last = () => JSON.stringify(model.requests.at(-1)?.messages);
  const said = () => c.of("assistantText").map(({ delta }) => delta).join("|");
  return { ...c, engine, model, compact, last, said };
}

/** The first turn reports that the context is as full as this. */
function fill({ engine, model }: ReturnType<typeof begin>, currentTokens: number) {
  const one = engine as unknown as { onEvent(event: object): void };
  const hear = one.onEvent.bind(one);
  one.onEvent = (event: any) => hear(event.type === "session.usage_info" && model.requests.length < 2 ? { ...event, data: { ...event.data, currentTokens } } : event);
}

describe("shortening a Copilot chat, with the real Copilot", () => {
  test("puts a summary in the place of what came before, and says nothing in the chat", async () => {
    const c = begin(["FIRST", "SECOND", "THE SUMMARY", "THIRD"]);
    await c.runtime.start("one");
    await c.runtime.whenIdle();
    await c.say("two");
    const reports = c.of("usage").length;
    await c.compact();
    expect(c.of("compacted")).toMatchObject([{ fromTurn: 1, throughTurn: 2 }]);
    expect(c.of("usage").length).toBeGreaterThan(reports);
    await c.say("three");
    expect(c.last()).toContain("THE SUMMARY");
    expect(c.last()).not.toContain("SECOND");
    expect(c.last()).not.toContain("/compact");
    expect(c.said()).not.toContain("SUMMARY");
    expect(c.of("compacted")).toHaveLength(1);
    expect(c.of("failure")).toEqual([]);
  }, 30_000);

  test("happens by itself after a turn that nearly fills the context", async () => {
    const c = begin(["FIRST", "THE SUMMARY", "SECOND"]);
    await c.runtime.start();
    fill(c, 127_000);
    await c.say("one");
    expect(c.of("compacted")).toHaveLength(1);
    expect(c.of("usage").at(-1)!.contextUsed).toBeLessThan(0.5);
    await c.say("two");
    expect(c.last()).toContain("THE SUMMARY");
    expect(c.of("compacted")).toHaveLength(1);
  }, 30_000);

  test("holds a message that comes meanwhile, and marks one shortening", async () => {
    const written = Promise.withResolvers<void>();
    const c = begin(["FIRST", "THE SUMMARY", "SECOND"], () => written.promise);
    await c.runtime.start("one");
    await c.runtime.whenIdle();
    const over = c.compact();
    const said = c.say("two");
    await Bun.sleep(300);
    expect(c.of("turnEnded")).toHaveLength(1);
    written.resolve();
    await over;
    await said;
    expect(c.last()).toContain("THE SUMMARY");
    expect(c.last()).toContain("two");
    expect(c.of("compacted")).toHaveLength(1);
    expect(c.of("turnEnded")).toHaveLength(2);
  }, 30_000);

  test.each(["with a message that waits", "without one"])("ends at a stop %s, also when the summary never comes, and is no failure", async (kind) => {
    let summaries = 0;
    const c = begin(["FIRST", "SECOND"], () => (summaries++, new Promise(() => {})));
    await c.runtime.start("one");
    await c.runtime.whenIdle();
    const over = c.compact();
    await until(() => summaries === 1, 5000);
    if (kind === "with a message that waits") {
      void c.say("NEVER THIS");
      await until(() => c.of("turnStarted").length === 2);
    }
    await c.runtime.handle({ type: "stop" });
    await Promise.race([over, Bun.sleep(5000).then(() => Promise.reject(new Error("it goes on")))]);
    expect(c.of("failure")).toEqual([]);
    expect(c.of("compacted")).toEqual([]);
    await c.say("three");
    expect(c.last()).toContain("FIRST");
    expect(c.last()).not.toContain("NEVER THIS");
  }, 30_000);

  test("does not keep the chat from closing when the summary never comes", async () => {
    let summaries = 0;
    const c = begin(["FIRST"], () => (summaries++, new Promise(() => {})));
    await c.runtime.start();
    fill(c, 127_000);
    void c.say("one");
    await until(() => summaries === 1, 10_000);
    await Promise.race([c.runtime.close(), Bun.sleep(8000).then(() => Promise.reject(new Error("it stays open")))]);
    expect(c.of("failure")).toEqual([]);
  }, 30_000);

  test("leaves a later stop as it is: the command ends", async () => {
    const c = begin(["FIRST", "THE SUMMARY", ["bash", { command: "touch begun; sleep 2; touch late", description: "wait" }], "never"]);
    await c.runtime.start("one");
    await c.runtime.whenIdle();
    await c.compact();
    const said = c.say("two");
    await until(() => c.has("begun"), 10_000);
    await c.runtime.handle({ type: "stop" });
    await said;
    await Bun.sleep(2500);
    expect(c.has("late")).toBe(false);
  }, 30_000);

  test("says why it failed, and the chat goes on with all it had", async () => {
    const c = begin(["FIRST", "SECOND"], () => {
      throw new Error("no such luck");
    });
    await c.runtime.start("one");
    await c.runtime.whenIdle();
    await c.compact();
    expect(c.of("failure")).toMatchObject([{ message: "Compacting failed: 400 no such luck" }]);
    expect(c.of("compacted")).toEqual([]);
    await c.say("two");
    expect(c.last()).toContain("FIRST");
  }, 30_000);

  test("does nothing in a chat that has not begun", async () => {
    const c = begin([]);
    await c.runtime.start();
    await c.compact();
    expect(c.of("failure")).toEqual([]);
    expect(c.of("compacted")).toEqual([]);
    expect(c.model.requests).toEqual([]);
  }, 30_000);
});
