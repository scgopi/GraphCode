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

test.each([
  ["copilot", "copilotPermissions", ["allowEverything", "yoloAutopilot"], ["ask", "allowTools", "fromTheFuture", 7], "YOLO"],
  ["antigravity", "antigravityPermissions", ["skipPermissions"], ["ask", "auto", "fromTheFuture", 7], "Skip permissions"],
] as const)("%s asks nothing in Auto where GraphCode's own setting for it allows that", (engine, key, free, strict, title) => {
  const own = (text?: string) => {
    const directory = mkdtempSync(join(tmpdir(), "nod-own-"));
    if (text !== undefined) writeFileSync(join(directory, "settings.json"), text);
    return loadSettings(join(directory, "settings.json")).asksNothing[engine];
  };
  expect([own(), own("{}"), own(JSON.stringify({ [key]: null })), ...free.map((v) => own(JSON.stringify({ [key]: v })))]).toEqual(Array(3 + free.length).fill(title));
  expect(strict.map((v) => own(JSON.stringify({ [key]: v })))).toEqual(Array(strict.length).fill(undefined));
  expect(own("{")).toBeUndefined();
  const running = { ...defaultSettings, asksNothing: { [engine]: title } };
  const broken = machine({ isHost: false });
  writeFileSync(broken, "{");
  expect(loadSettings(broken, running).asksNothing[engine]).toBe(title);
});

test.each([
  ["copilot", "copilotPermissions", ["allowEverything", "yoloAutopilot"], ["ask", "new", undefined], "YOLO"],
  ["antigravity", "antigravityPermissions", ["skipPermissions"], ["ask", "auto", "new", undefined], "Skip permissions"],
] as const)("on a host the Mac's word counts for %s, and without one it asks", (engine, key, free, strict, title) => {
  const sent = (value?: unknown) => loadSettings(machine({ own: {}, sent: { nod: { editsInWorktree: "auto" }, ...(value !== undefined ? { [key]: value } : {}) } })).asksNothing[engine];
  expect(free.map((v) => sent(v))).toEqual(Array(free.length).fill(title));
  expect(strict.map((v) => sent(v))).toEqual(Array(strict.length).fill(undefined));
  expect(loadSettings(machine({})).asksNothing[engine]).toBeUndefined();
});

test.each([
  ["without the keys", JSON.stringify({ nod: { editsInWorktree: "auto" } })],
  ["with null for them", JSON.stringify({ nod: { editsInWorktree: "auto" }, copilotPermissions: null, antigravityPermissions: null, codexApprovals: null, claudePermissionMode: null })],
  ["that cannot be read", "{"],
  ["that is a list", "[]"],
])("with a file of the Mac %s no provider asks nothing on a host, whatever the host's own file says", (_, sent) => {
  const path = machine({});
  writeFileSync(path, JSON.stringify({ copilotPermissions: "allowEverything", antigravityPermissions: "skipPermissions", codexApprovals: "yolo", claudePermissionMode: "bypassPermissions" }));
  writeFileSync(join(path, "..", "settings-from-mac.json"), sent);
  const { asksNothing } = loadSettings(path);
  const { copilot, antigravity, codex, claude, opencode } = asksNothing;
  expect({ copilot, antigravity, codex, claude, opencode }).toEqual({ copilot: undefined, antigravity: undefined, codex: undefined, claude: undefined, opencode: undefined });
});

test("Codex and Claude keep to their own ways on a Mac, whatever GraphCode's setting for them is", () => {
  const path = machine({ isHost: false });
  writeFileSync(path, JSON.stringify({ codexApprovals: "yolo", claudePermissionMode: "bypassPermissions" }));
  expect(Object.keys(loadSettings(path).asksNothing).sort()).toEqual(["antigravity", "copilot"]);
});
