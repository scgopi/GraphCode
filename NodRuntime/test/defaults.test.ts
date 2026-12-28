import { expect, test } from "bun:test";
import { mkdtempSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { chosenEngine } from "../src/main";
import { defaultSettings, loadSettings } from "../src/settings";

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
