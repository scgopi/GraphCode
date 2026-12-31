import { expect, test } from "bun:test";
import { mkdirSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { programID } from "../src/programID";
import { chat, folder } from "./engineChat";
import { FakeEngine } from "./fakeEngine";

test("each run says which Nod it is, by the name the program gives itself", async () => {
  const asked = Bun.spawnSync([process.execPath, join(import.meta.dir, "../src/main.ts"), "--program"]);
  const own = asked.stdout.toString().trim();
  expect(own).toBe(programID());
  expect(own).toMatch(/^[0-9a-f]{16}$/);

  const c = chat(new FakeEngine());
  await c.runtime.start();
  await c.say("one");
  await c.runtime.handle({ type: "startFresh" });
  while (c.of("compacted").length === 0) await Bun.sleep(5);
  expect(c.of("sessionStarted").map((record) => record.program)).toEqual([own, own]);
  await c.runtime.close();
});

test("another source or another vendor's program is another Nod, and the place of the folder does not count", () => {
  const made = (source: string, lock = "lock", name = "a.ts") => {
    const root = folder();
    mkdirSync(join(root, "src"));
    writeFileSync(join(root, "src", name), source);
    writeFileSync(join(root, "bun.lock"), lock);
    writeFileSync(join(root, "package.json"), "{}");
    return programID(root);
  };
  expect(made("one")).toBe(made("one"));
  expect(new Set([made("one"), made("two"), made("one", "other lock"), made("one", "lock", "b.ts")]).size).toBe(4);
});

test("a plan that waited for the person can still be carried out after a restart", async () => {
  const first = chat(new FakeEngine());
  await first.runtime.start();
  await first.say("Plan it");
  await first.runtime.close();
  const engine = new FakeEngine();
  const second = chat(engine, {}, { cwd: first.cwd, stateDir: first.stateDir, resume: "conv-1" });
  await second.runtime.start();
  expect(engine.turns).toEqual([]);
  const step = { id: "1", text: "Add the cap", files: [], editedByHuman: false, doneCheck: false };
  await second.runtime.handle({ type: "runPlan", planID: "plan-1-1", steps: [step], mode: "here" });
  await second.runtime.whenIdle();
  expect(engine.turns.length).toBe(1);
  expect(engine.turns[0]).toContain("Add the cap");
  await second.runtime.close();
});
