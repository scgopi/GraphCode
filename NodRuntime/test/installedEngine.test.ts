import { describe, expect, test } from "bun:test";
import { chmodSync, mkdirSync, mkdtempSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import type { EngineSession, EngineStart, TurnResult } from "../src/engine";
import {
  compareVersions,
  engineState,
  findProgram,
  InstalledEngine,
  isSwitchedOn,
  programEnvironment,
  programs,
  readiness,
  readVersion,
  signedOut,
  versionFit,
  type Surroundings,
} from "../src/installedEngine";

const { oldest, tested } = programs.codex;

function machine(changes: Partial<{ on: boolean; program: string | undefined; version: string | undefined }> = {}): Surroundings {
  const state = { on: true, program: "/bin/codex", version: tested as string | undefined, ...changes };
  return { isSwitchedOn: () => state.on, find: () => state.program, version: async () => state.version };
}

class Fake extends InstalledEngine {
  readonly kind = "codex" as const;
  readonly canFork = true;
  opened: EngineStart[] = [];
  sent: string[] = [];
  shuts = 0;
  problem?: Error;
  async open(start: EngineStart): Promise<EngineSession> {
    if (this.problem) throw this.problem;
    this.opened.push({ ...start });
    return { conversationID: start.resume ?? "thread-1", model: "m" };
  }
  async shut() { this.shuts += 1; }
  async turn(text: string): Promise<TurnResult> { this.sent.push(text); return { lastMessage: "ok" }; }
  async rewind() { return undefined; }
  async restart() { return { conversationID: "thread-2", model: "m" }; }
  async interrupt() {}
  async setModel() {}
  async efforts() { return []; }
  async setEffort() {}
  async compact() { return { lastMessage: "" }; }
  async ask() { return ""; }
  async listModels() { return [{ id: "a", name: "A" }]; }
  end() { this.lost(); }
}

const nothing = {} as never;

describe("versions", () => {
  test("compare as numbers, and a pre-release comes first", () => {
    expect(compareVersions("0.9.0", "0.180.0")).toBeLessThan(0);
    expect(compareVersions("1.2.3", "1.2.3")).toBe(0);
    expect(compareVersions("1.2.3-beta.1", "1.2.3")).toBeLessThan(0);
    expect(compareVersions("2.0.0", "1.99.99")).toBeGreaterThan(0);
  });

  test("fit the tested range or say which side they are on", () => {
    const range = { oldest: "1.2.0", tested: "1.4.0" };
    expect(["1.1.9", "1.2.0", "1.4.0", "1.4.1", undefined].map((v) => versionFit(v, range))).toEqual(["tooOld", "tested", "tested", "newer", "unknown"]);
  });

  test("are read from what the program prints", async () => {
    const program = join(mkdtempSync(join(tmpdir(), "nod-")), "codex");
    writeFileSync(program, "#!/bin/sh\necho codex-cli 1.23.4\n");
    chmodSync(program, 0o755);
    expect(await readVersion(program)).toBe("1.23.4");
    expect(await readVersion("/nowhere/codex")).toBeUndefined();
    // `readVersion` has a limit of its own, and a busy Mac needs seconds to start a program.
  }, 20_000);
});

describe("readiness", () => {
  test("each thing in the way has words of its own", async () => {
    const words = async (at: Surroundings, unattended = false) => (await readiness("codex", unattended, at)).failure?.message;
    expect(await words(machine())).toBeUndefined();
    expect(await words(machine({ on: false }))).toContain("turned off");
    expect(await words(machine(), true)).toContain("only in chats where you are present");
    expect(await words(machine({ program: undefined }))).toContain("not installed");
    expect(await words(machine({ version: "0.1.0" }))).toContain(`Update it to ${oldest} or later`);
    expect(await words(machine({ version: undefined }))).toContain("could not read which version");
    expect(await words(machine({ version: "99.0.0" }))).toContain(`newer than ${tested}`);
  });

  test("the switch is a file, and without it the engine is off", () => {
    const dir = mkdtempSync(join(tmpdir(), "nod-"));
    expect(isSwitchedOn("codex", dir)).toBe(false);
    mkdirSync(join(dir, "nod"));
    writeFileSync(join(dir, "nod", "codex-plan.on"), "");
    expect(isSwitchedOn("codex", dir)).toBe(true);
    expect(isSwitchedOn("opencode", dir)).toBe(false);
  });

  test("a program is found on the path or where its installer puts it", () => {
    const home = mkdtempSync(join(tmpdir(), "nod-"));
    expect(findProgram("nod-no-such-program", "/usr/bin", home)).toBeUndefined();
    mkdirSync(join(home, ".local", "bin"), { recursive: true });
    writeFileSync(join(home, ".local", "bin", "nod-no-such-program"), "");
    expect(findProgram("nod-no-such-program", "/usr/bin", home)).toEndWith("/.local/bin/nod-no-such-program");
  });

  test("its commands reach the workspace of this loop, as this loop", () => {
    const loop = { GRAPHCODE_SUPPORT_DIR: "/w", GRAPHCODE_SOCKET: "/w/s", ZMX_SESSION: "graphcode-1", ZMX_DIR: "/z" };
    expect(programEnvironment({ ...loop, GRAPHCODE_NOD_PATH: "/n", NOD_STATE: "/s" })).toEqual(loop);
  });

  test("the program inherits no key and nothing of Nod's", () => {
    const passed = programEnvironment({ PATH: "/bin", OPENAI_API_KEY: "k", CODEX_HOME: "/x", OPENCODE_CONFIG: "/y", ANTHROPIC_API_KEY: "k", NOD_STATE: "/s" });
    expect(passed).toEqual({ PATH: "/bin" });
  });
});

describe("an engine that could not open", () => {
  test("sends nothing, says why, and opens with the next message once that is put right", async () => {
    const changing = { on: false };
    const engine = new Fake({ at: { ...machine(), isSwitchedOn: () => changing.on } });
    const { conversationID } = await engine.start({ cwd: "/", model: "default" });
    expect(conversationID).toStartWith("none-");
    expect(await engine.wake()).toBeUndefined();
    expect((await engine.runTurn("one", [], nothing)).failure?.message).toContain("turned off");
    expect(engine.isReady).toBe(false);
    expect(engine.sent).toEqual([]);
    changing.on = true;
    expect(await engine.wake()).toEqual({ conversationID: "thread-1", model: "m" });
    await engine.runTurn("two", [], nothing);
    expect(engine.sent).toEqual(["two"]);
    expect(engine.opened[0]).toMatchObject({ resume: undefined, model: undefined });
  });

  test("a chat that never had a conversation starts one when it is resumed", async () => {
    const engine = new Fake({ at: machine() });
    expect(await engine.start({ cwd: "/", resume: "none-123" })).toEqual({ conversationID: "thread-1", model: "m" });
    expect(engine.opened[0]!.resume).toBeUndefined();
  });

  test("signed out is a sign-in failure, and what was started is shut again", async () => {
    const engine = new Fake({ at: machine() });
    engine.problem = signedOut("codex");
    await engine.start({ cwd: "/", resume: "thread-9" });
    expect((await engine.runTurn("hi", [], nothing)).failure).toEqual({ kind: "signInExpired", message: expect.stringContaining("codex login") });
    expect(engine.shuts).toBe(1);
  });

  test("a program that ended is started again in the same conversation", async () => {
    const engine = new Fake({ at: machine() });
    await engine.start({ cwd: "/" });
    engine.end();
    expect(await engine.wake()).toEqual({ conversationID: "thread-1", model: "m" });
    expect(engine.opened[1]!.resume).toBe("thread-1");
  });
});

test("--engines says what is installed and signed in", async () => {
  const models = [{ id: "a", name: "A" }];
  const { oldest, tested: newest } = programs.codex;
  expect(await engineState("codex", async () => models, machine())).toEqual({ engine: "codex", isInstalled: true, oldest, tested: newest, version: tested, fit: "tested", isSignedIn: true, models });
  const thinks = [{ id: "a", name: "A", levels: ["low", "medium"] as const }, { id: "b", name: "B", levels: ["low"] as const }];
  expect((await engineState("codex", async () => thinks.map((model) => ({ ...model, levels: [...model.levels] })), machine())).models.map(({ defaultLevel }) => defaultLevel)).toEqual(["medium", undefined]);
  expect(await engineState("codex", async () => { throw signedOut("codex"); }, machine())).toMatchObject({ isInstalled: true, isSignedIn: false, models: [] });
  expect(await engineState("codex", async () => models, machine({ program: undefined }))).toMatchObject({ isInstalled: false, isSignedIn: false, models: [] });
  expect(await engineState("codex", async () => models, machine({ version: "0.0.1" }))).toMatchObject({ isInstalled: true, fit: "tooOld", models: [] });
});
