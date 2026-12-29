import { expect, test } from "bun:test";
import { mkdtempSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { CopilotEngine } from "../src/copilotEngine";
import { hostCopilotEnvironment } from "../src/credentials";
import { chosenEngine, engineFor } from "../src/main";
import { defaultSettings, loadSettings } from "../src/settings";

function machine(files: { own?: unknown; sent?: unknown; isHost?: boolean }): string {
  const directory = mkdtempSync(join(tmpdir(), "nod-host-"));
  if (files.isHost !== false) writeFileSync(join(directory, "host-daemon.on"), "");
  if (files.own) writeFileSync(join(directory, "settings.json"), JSON.stringify({ nod: files.own }));
  if (files.sent) writeFileSync(join(directory, "settings-from-mac.json"), JSON.stringify(files.sent));
  return join(directory, "settings.json");
}

test("a host takes the Mac's rules and keeps its own lists", () => {
  const path = machine({
    own: { shell: "always", shellAllowlist: ["make *"], projectAllowlists: { "/srv/app": ["cargo *"] }, disabledMCPServers: ["db"] },
    sent: { nod: { shell: "never", network: "always", editsInWorktree: "auto", messagesOtherLoops: "send", modelsByLoopType: { main: "m" }, shellAllowlist: ["rm *"], spendCapUSD: 3 } },
  });
  const settings = loadSettings(path, undefined, "/srv/app");
  expect(settings).toMatchObject({ engine: "copilot", shell: "never", network: "always", editsInWorktree: "auto", messagesOtherLoops: "send", modelsByLoopType: { main: "m" }, spendCapUSD: 3 });
  expect(settings.shellAllowlist).toEqual(["make *", "cargo *"]);
  expect(settings.disabledMCPServers).toEqual(["db"]);
});

test("what the Mac did not say, or says in words nobody knows, is strict", () => {
  const strict = { engine: "copilot", shell: "ask", network: "ask", editsInWorktree: "reviewHunks", editsOutsideWorktree: "never", messagesOtherLoops: "draftForMe" };
  const own = { shell: "always", network: "always", editsInWorktree: "auto", editsOutsideWorktree: "always", messagesOtherLoops: "send" };
  expect(loadSettings(machine({ own }))).toMatchObject(strict);
  expect(loadSettings(machine({ own, sent: {} }))).toMatchObject(strict);
  expect(loadSettings(machine({ own, sent: { nod: { shell: "sometimes", network: 1, editsInWorktree: "x", messagesOtherLoops: "sometimes" } } }))).toMatchObject(strict);
});

test("messages go out on a host whose Mac has no rule for them", () => {
  expect(loadSettings(machine({ sent: { nod: {} } })).messagesOtherLoops).toBe("send");
  expect(loadSettings(machine({ sent: { nod: { messagesOtherLoops: "draftForMe" } } })).messagesOtherLoops).toBe("draftForMe");
  expect(loadSettings(machine({ sent: { nod: { messagesOtherLoops: "never" } } })).messagesOtherLoops).toBe("never");
});

test("a running chat keeps its rules while the Mac's file cannot be read", () => {
  const path = machine({ own: { shell: "always" } });
  expect(loadSettings(path, { ...defaultSettings, shell: "never" }).shell).toBe("never");
});

test("the Mac's file means nothing on a machine that is no host", () => {
  expect(loadSettings(machine({ isHost: false, own: { shell: "always" }, sent: { nod: { shell: "never" } } })).shell).toBe("always");
});

test("a host uses Copilot only, and no token from its environment", () => {
  const directory = machine({}).replace(/settings\.json$/, "");
  const before = process.env.GRAPHCODE_SUPPORT_DIR;
  process.env.GRAPHCODE_SUPPORT_DIR = directory;
  try {
    for (const kind of ["claude", "codex", "opencode"] as const) expect(engineFor(kind)).toBeInstanceOf(CopilotEngine);
    writeFileSync(join(directory, "engine"), "opencode");
    expect(chosenEngine(directory)).toBeUndefined();
  } finally {
    if (before === undefined) delete process.env.GRAPHCODE_SUPPORT_DIR;
    else process.env.GRAPHCODE_SUPPORT_DIR = before;
  }
  expect(hostCopilotEnvironment({ PATH: "/bin", GH_TOKEN: "a", GITHUB_TOKEN: "b", COPILOT_GITHUB_TOKEN: "c" })).toEqual({ PATH: "/bin" });
});

test("a host's own choices of models give way to the Mac's", () => {
  const settings = loadSettings(machine({ own: { engine: "claude", modelsByLoopType: { goalBased: "opus", "copilot/goalBased": "own" } }, sent: { nod: { modelsByLoopType: { goalBased: "m" } } } }));
  expect(settings.modelsByLoopType).toEqual({ goalBased: "m" });
  expect(settings.choicesByEngine).toBeUndefined();
});
