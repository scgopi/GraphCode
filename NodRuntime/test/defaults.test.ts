import { expect, test } from "bun:test";
import { mkdtempSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { chatStart, chosenEngine, chosenModel } from "../src/main";
import { defaultSettings, loadSettings, settingsFor } from "../src/settings";

test("Nod runs uncapped unless a person sets a spend cap", () => {
  expect(defaultSettings.spendCapUSD).toBe(0);
});

test("commands allowed in one project are allowed only there", () => {
  const dir = mkdtempSync(join(tmpdir(), "nod-"));
  const path = join(dir, "settings.json");
  writeFileSync(path, JSON.stringify({ nod: { shellAllowlist: ["git status"], projectAllowlists: { "/work/a": ["make *"] } } }));
  expect(loadSettings(path, undefined, "/work/a").shellAllowlist).toEqual(["git status", "make *"]);
  expect(loadSettings(path, undefined, "/work/b").shellAllowlist).toEqual(["git status"]);
  expect(loadSettings(path, undefined, "constructor").shellAllowlist).toEqual(["git status"]);
});

test("a chat keeps the engine that was chosen for it", () => {
  const dir = mkdtempSync(join(tmpdir(), "nod-"));
  expect(chosenEngine(dir)).toBeUndefined();
  writeFileSync(join(dir, "engine"), "copilot\n");
  expect(chosenEngine(dir)).toBe("copilot");
  writeFileSync(join(dir, "engine"), "something newer");
  expect(chosenEngine(dir)).toBeUndefined();
});

test("a model is remembered with the engine it was chosen on", () => {
  const dir = mkdtempSync(join(tmpdir(), "nod-"));
  expect(chosenModel(dir)).toBeUndefined();
  writeFileSync(join(dir, "engine-model"), "gpt-5.6-luna\n");
  expect(chosenModel(dir)).toBe("gpt-5.6-luna");
});

test("a newer engine is read from its own key, and an unknown one leaves the older key", () => {
  const path = join(mkdtempSync(join(tmpdir(), "nod-")), "settings.json");
  const engineOf = (nod: object) => {
    writeFileSync(path, JSON.stringify({ nod }));
    return loadSettings(path).engine;
  };
  expect(engineOf({ engine: "copilot", engineID: "codex" })).toBe("codex");
  expect(engineOf({ engine: "copilot", engineID: "from-the-future" })).toBe("copilot");
  expect(engineOf({ engine: "copilot" })).toBe("copilot");
});

function settingsFrom(nod: object) {
  const path = join(mkdtempSync(join(tmpdir(), "nod-")), "settings.json");
  writeFileSync(path, JSON.stringify({ nod }));
  return loadSettings(path);
}

test("messages go out by themselves until a person chooses otherwise", () => {
  const policy = (nod: object) => settingsFrom(nod).messagesOtherLoops;
  expect(defaultSettings.messagesOtherLoops).toBe("send");
  expect(policy({})).toBe("send");
  expect(policy({ messagesOtherLoops: "draftForMe" })).toBe("send");
  expect(policy({ messagesOtherLoops: "draftForMe", messagesSendByDefault: true })).toBe("draftForMe");
  expect(policy({ messagesOtherLoops: "never" })).toBe("never");
  expect(policy({ messagesOtherLoops: "from-the-future" })).toBe("draftForMe");
});

const perEngine = {
  engine: "claude",
  modelsByLoopType: { goalBased: "opus", "copilot/goalBased": "gpt-6-sol", "copilot/goalEvaluator": "gpt-6-luna", "later/goalBased": "x", broken: 3 },
  goalEvaluatorModel: "haiku",
};

test("each engine has its own models", () => {
  const settings = settingsFrom(perEngine);
  expect(settings.modelsByLoopType).toEqual({ goalBased: "opus" });
  expect(settings.goalEvaluatorModel).toBe("haiku");
  expect(settingsFor(settings, "copilot")).toMatchObject({ engine: "copilot", modelsByLoopType: { goalBased: "gpt-6-sol" }, goalEvaluatorModel: "gpt-6-luna" });
  expect(settingsFor(settings, "codex")).toMatchObject({ engine: "codex", modelsByLoopType: {}, goalEvaluatorModel: undefined });
});

test("the plain models are those of the engine older releases read", () => {
  const settings = settingsFrom({ engine: "claude", engineID: "codex", modelsByLoopType: { goalBased: "opus", "codex/goalBased": "gpt-5.6-sol" } });
  expect(settings).toMatchObject({ engine: "codex", modelsByLoopType: { goalBased: "gpt-5.6-sol" } });
  expect(settingsFor(settings, "claude").modelsByLoopType).toEqual({ goalBased: "opus" });
});

test("a new default moves no chat that was started", () => {
  const dir = mkdtempSync(join(tmpdir(), "nod-"));
  const settings = settingsFrom(perEngine);
  const asked = { engine: "copilot" as const, model: "gpt-6-sol" };
  expect(chatStart(dir, asked, settings, "goal")).toEqual(asked);
  writeFileSync(join(dir, "conversation.json"), JSON.stringify({ engine: "claude", model: "sonnet" }));
  expect(chatStart(dir, asked, settings, "goal")).toEqual({ engine: "claude", model: "opus" });
  writeFileSync(join(dir, "engine"), "copilot");
  expect(chatStart(dir, { engine: "claude", model: "opus" }, settings, "goal")).toEqual({ engine: "copilot", model: "gpt-6-sol" });
  writeFileSync(join(dir, "engine-model"), "gpt-5.5");
  expect(chatStart(dir, asked, settings, "goal")).toEqual({ engine: "copilot", model: "gpt-5.5" });
});
