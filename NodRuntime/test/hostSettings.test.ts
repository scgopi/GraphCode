import { expect, test } from "bun:test";
import { mkdirSync, mkdtempSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { CopilotEngine } from "../src/copilotEngine";
import { hostCopilotEnvironment } from "../src/credentials";
import type { Engine } from "../src/engine";
import { asked, chosenEngine, conversationEngine, engineFor, main } from "../src/main";
import { defaultSettings, engineKinds, loadSettings } from "../src/settings";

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

async function printed(argv: string[], makeEngine = engineFor): Promise<string> {
  const write = process.stdout.write;
  let said = "";
  process.stdout.write = ((text: string) => Boolean((said += text))) as typeof write;
  try {
    await main(argv, makeEngine);
  } finally {
    process.stdout.write = write;
  }
  return said;
}

async function answered(argv: string[]): Promise<unknown[]> {
  let got: unknown[] = [];
  await printed(argv, (kind) => ({ ask: async (...said: unknown[]) => ((got = [kind, ...said]), ""), close: async () => {} }) as unknown as Engine);
  return got;
}

test("the Mac's file means nothing on a machine that is no host", () => {
  expect(loadSettings(machine({ isHost: false, own: { shell: "always" }, sent: { nod: { shell: "never" } } })).shell).toBe("always");
});

test("a host uses Copilot only, and no token from its environment", async () => {
  const directory = machine({}).replace(/settings\.json$/, "");
  const before = process.env.GRAPHCODE_SUPPORT_DIR;
  process.env.GRAPHCODE_SUPPORT_DIR = directory;
  try {
    mkdirSync(join(directory, "nod"));
    for (const flag of ["codex-plan.on", "opencode.on", "antigravity.on"]) writeFileSync(join(directory, "nod", flag), "");
    for (const kind of engineKinds.filter((kind) => kind !== "copilot")) {
      expect(engineFor(kind)).toBeInstanceOf(CopilotEngine);
      expect((engineFor(kind) as any).options.keepsSignIns).toBeUndefined();
      writeFileSync(join(directory, "engine"), kind);
      expect(chosenEngine(directory)).toBeUndefined();
      writeFileSync(join(directory, "conversation.json"), JSON.stringify({ engine: kind }));
      expect(conversationEngine(directory)).toBeUndefined();
      // A fork made on the Mac is launched with the engine, model and level of its chat.
      expect(asked({ engine: kind, model: "m", level: "high" }, defaultSettings)).toEqual({ engine: "copilot" });
      expect(loadSettings(machine({ own: { engineID: kind, loopEngineID: kind }, sent: { nod: { engineID: kind } } }))).toMatchObject({ engine: "copilot", loopEngine: "copilot" });
      expect(await answered(["-p", "hello", "--engine", kind, "--model", "m"])).toEqual(["copilot", "hello", undefined]);
    }
    expect(await printed(["--engines"])).toBe('{"engines":[]}\n');
    expect(asked({ engine: "copilot", model: "gpt-5.5", level: "low" }, defaultSettings)).toEqual({ engine: "copilot", model: "gpt-5.5", level: "low" });
  } finally {
    if (before === undefined) delete process.env.GRAPHCODE_SUPPORT_DIR;
    else process.env.GRAPHCODE_SUPPORT_DIR = before;
  }
  expect(hostCopilotEnvironment({ PATH: "/bin", GH_TOKEN: "a", GITHUB_TOKEN: "b", COPILOT_GITHUB_TOKEN: "c" })).toEqual({ PATH: "/bin" });
});

test("elsewhere a chat gets the engine and model it was launched with", () => {
  expect(asked({ engine: "claude", model: "opus" }, defaultSettings)).toEqual({ engine: "claude", model: "opus" });
});

test("a host's own choices of models give way to the Mac's", () => {
  const settings = loadSettings(machine({ own: { engine: "claude", modelsByLoopType: { goalBased: "opus", "copilot/goalBased": "own" } }, sent: { nod: { modelsByLoopType: { goalBased: "m" } } } }));
  expect(settings.modelsByLoopType).toEqual({ goalBased: "m" });
  expect(settings.choicesByEngine).toBeUndefined();
});

test("Copilot asks nothing in Auto where GraphCode's own setting for it is YOLO, which it is until somebody changes it", () => {
  const own = (text?: string) => {
    const directory = mkdtempSync(join(tmpdir(), "nod-own-"));
    if (text !== undefined) writeFileSync(join(directory, "settings.json"), text);
    return loadSettings(join(directory, "settings.json")).copilotAsksNothing;
  };
  expect([own(), own("{}"), own('{"copilotPermissions":null}'), own('{"copilotPermissions":"allowEverything"}'), own('{"copilotPermissions":"yoloAutopilot"}')]).toEqual([true, true, true, true, true]);
  expect(["ask", "allowTools", "fromTheFuture", 7].map((copilotPermissions) => own(JSON.stringify({ copilotPermissions })))).toEqual([false, false, false, false]);
  expect(own("{")).toBe(false);
  const running = { ...defaultSettings, copilotAsksNothing: true };
  const broken = machine({ isHost: false });
  writeFileSync(broken, "{");
  expect(loadSettings(broken, running).copilotAsksNothing).toBe(true);
});

test("on a host the Mac's word counts for that, and without one Copilot asks", () => {
  const sent = (copilotPermissions?: unknown) => loadSettings(machine({ own: {}, sent: { nod: { editsInWorktree: "auto" }, copilotPermissions } })).copilotAsksNothing;
  expect([sent("allowEverything"), sent("yoloAutopilot"), sent("ask"), sent("new"), sent()]).toEqual([true, true, false, false, false]);
  expect(loadSettings(machine({})).copilotAsksNothing).toBe(false);
});
