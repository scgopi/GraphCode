import { describe, expect, test } from "bun:test";
import { ANSWER_FORMAT } from "../src/answerFormat";
import { chat } from "./engineChat";
import { FakeEngine } from "./fakeEngine";

const times = (text: string | undefined) => (text ?? "").split(ANSWER_FORMAT).length - 1;
const fork = { conversationID: "main", messageID: "m" };

describe("how answers are written", () => {
  test.each<[string, Parameters<typeof chat>[2]]>([
    ["a main chat", {}],
    ["a chat with a briefing", { briefing: "THE BRIEFING" }],
    ["a resumed chat", { resume: "conv-1" }],
    ["a fork", { inherit: { kind: "fork", text: "go on", attachments: [], fork } }],
    ["a side chat", { sideChat: { kind: "sideChat", text: "Nod: built", attachments: [], fork } }],
    ["a loop with a goal", { goal: "Build it" }],
  ])("%s is told once, before all else", async (_, options) => {
    const engine = new FakeEngine();
    await chat(engine, undefined, options).runtime.start();
    expect(times(engine.started?.systemAppend)).toBe(1);
    expect(engine.started?.systemAppend).toStartWith(ANSWER_FORMAT);
    if (options?.briefing) expect(engine.started?.systemAppend).toContain("THE BRIEFING");
  });

  test("the goal check is not told", async () => {
    const engine = new FakeEngine();
    const { runtime } = chat(engine, undefined, { goal: "Build it", loopType: "goal" });
    await runtime.start();
    await runtime.whenIdle();
    expect(engine.asks.length).toBeGreaterThan(0);
    expect(engine.asks.map(({ prompt }) => times(prompt))).toEqual(engine.asks.map(() => 0));
  });
});
