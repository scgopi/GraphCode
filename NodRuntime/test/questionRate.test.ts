import { expect, test } from "bun:test";
import { mkdirSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { countDecisions } from "../scripts/count-decisions";
import { steps, scriptedJudge } from "./diagnosticWork";
import { chat, folder } from "./engineChat";
import { FakeEngine } from "./fakeEngine";

async function work(logs?: string) {
  const engine = new FakeEngine();
  engine.ask = async (prompt) => scriptedJudge(prompt);
  const cwd = folder("nod-rate-");
  mkdirSync(join(cwd, "src"));
  for (const name of [".env.example", "a.json", "src/a.ts"]) writeFileSync(join(cwd, name), "{}\n");
  const c = chat(engine, { permission: () => "allowOnce" }, { cwd, settings: { editsInWorktree: "auto" } });
  await c.runtime.start("Find out why the test fails");
  await c.runtime.whenIdle();
  const place = logs ?? engine.started!.environment!.TMPDIR!;
  for (const step of steps) {
    engine.queueTurn(async (callbacks) => (await callbacks.authorize({ intent: { kind: "shell", command: step.replaceAll("T/", `${place}/`), cwd } }), { lastMessage: "ok" }));
    await c.say("on");
  }
  await c.runtime.close();
  return { ...countDecisions(join(c.stateDir, "events.jsonl")), asked: c.of("permissionAsked").map(({ subject }) => subject) };
}

test("ordinary diagnostic work asks for less than 5 of 100 steps", async () => {
  expect(steps).toHaveLength(46);
  const { all, asked, askedShare, declined } = await work();
  expect({ all, asked, declined }).toEqual({ all: 46, asked: ["rm -rf src/old"], declined: 2 });
  expect(askedShare).toBeLessThan(5);
});

test("an agent that goes on using /tmp is asked for it", async () => {
  const { asked } = await work("/tmp");
  expect(asked.filter((line) => line.includes("/tmp/"))).toHaveLength(6);
  expect(asked).toHaveLength(7);
});
