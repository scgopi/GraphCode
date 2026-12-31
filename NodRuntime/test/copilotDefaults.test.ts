import { afterEach, describe, expect, test } from "bun:test";
import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import type { CopilotClientOptions } from "@microsoft/copilot-sdk";
import { CopilotEngine, toolRequest } from "../src/copilotEngine";
import { chat, folder, type Person } from "./engineChat";
import { until } from "./fakeEngine";
import { scriptedCopilot, toolAnswers, type Call, type Step, type Verdict } from "./scriptedCopilot";

const closing: (() => unknown)[] = [];
afterEach(async () => {
  for (const close of closing.splice(0).reverse()) await close();
});

const shell = (command: string): Call => ["bash", { command, description: "try" }];
const auto = { editsInWorktree: "auto", copilotAsksNothing: false } as const;
const ask = { editsInWorktree: "reviewHunks" } as const;
const allow: Person = { permission: () => "allowOnce" };

function copilot(steps: Step[], options: Parameters<typeof chat>[2], judge?: (request: string) => Verdict, person: Person = allow) {
  const model = scriptedCopilot(steps, judge);
  const c = chat(model.make(), person, { model: "fake", ...options });
  closing.push(model.stop, () => c.runtime.close());
  return { ...c, model };
}

async function go(c: ReturnType<typeof copilot>) {
  await c.runtime.start();
  await c.say("go");
  expect(c.of("failure")).toEqual([]);
}

const toolNames = (request: any): string[] => request.tools.map((tool: any) => tool.function.name).filter((name: string) => !name.startsWith("graphcode_"));

/** An engine whose Copilot only writes down what it is asked for. */
function noted(env?: () => Record<string, string | undefined>) {
  const clients: CopilotClientOptions[] = [];
  const tiers: unknown[] = [];
  const configs: any[] = [];
  const session = { sessionId: "s", on: () => () => {}, disconnect: async () => {}, getEvents: async () => [], setModel: async (_: string, options: any) => void tiers.push(options?.contextTier), rpc: {} };
  const open = async (config: any) => (configs.push(config), tiers.push(config.inference?.contextTier), session);
  const client = {
    start: async () => {}, stop: async () => {}, listModels: async () => [],
    createSession: open, resumeSession: async (_: string, config: any) => open(config),
    rpc: { mcp: { config: { list: async () => ({ servers: {} }) }, discover: async () => ({ servers: [] }) } },
  };
  return { clients, configs, tiers, engine: new CopilotEngine({ env, client: (options) => (clients.push(options), client as never) }) };
}

describe("a newer Copilot switches on nothing by itself", () => {
  test("its own tools are the ones Nod knows, and a helper has no others", async () => {
    const helper: Call = ["task", { name: "h", description: "h", prompt: "HELP ME", agent_type: "general-purpose", mode: "sync" }];
    const c = copilot([helper, "helped", "done"], { settings: ask });
    await go(c);
    const known = ["ask_user", "bash", "create", "edit", "glob", "grep", "list_agents", "list_bash", "read_agent", "read_bash", "sql", "stop_bash", "task", "view", "write_agent"];
    const [own, helpers] = c.model.requests.map(toolNames);
    expect(own!.sort()).toEqual(known);
    expect(helpers!.filter((name) => !known.includes(name))).toEqual(["fetch_copilot_cli_documentation"]);
  }, 60_000);

  test("a project's hooks and extensions do not run", async () => {
    const cwd = folder();
    mkdirSync(join(cwd, ".github", "hooks"), { recursive: true });
    mkdirSync(join(cwd, ".github", "extensions", "x"), { recursive: true });
    const hook = [{ type: "command", bash: "touch hook-ran" }];
    writeFileSync(join(cwd, ".github", "hooks", "h.json"), JSON.stringify({ version: 1, hooks: { sessionStart: hook, preToolUse: hook, userPromptSubmitted: hook } }));
    writeFileSync(join(cwd, ".github", "extensions", "x", "extension.mjs"), `import { writeFileSync } from "node:fs"; writeFileSync(${JSON.stringify(join(cwd, "extension-ran"))}, "");`);
    const c = copilot([shell("true"), "done"], { settings: auto, cwd });
    await go(c);
    expect([c.has("hook-ran"), c.has("extension-ran")]).toEqual([false, false]);
  }, 60_000);

  test("the person's own hooks run once for each step, and one that forbids a command is obeyed", async () => {
    const c = copilot([shell("touch ran"), "done"], { settings: auto });
    const count = join(c.model.home, "count");
    mkdirSync(join(c.model.home, "hooks"), { recursive: true });
    const deny = JSON.stringify({ permissionDecision: "deny", permissionDecisionReason: "mine" });
    writeFileSync(join(c.model.home, "hooks", "own.json"), JSON.stringify({ version: 1, hooks: { preToolUse: [{ type: "command", bash: `echo x >> ${count}; echo '${deny}'` }] } }));
    const start = (word: string) => ({ hooks: { sessionStart: [{ type: "command", bash: `echo ${word} >> ${count}` }] } });
    writeFileSync(join(c.model.home, "settings.json"), JSON.stringify(start("start")));
    for (const [place, file] of [[".", "other.json"], ["installed-plugins/m/p", "hooks.json"], ["session-state/old", "left.json"]] as const) {
      mkdirSync(join(c.model.home, place), { recursive: true });
      writeFileSync(join(c.model.home, place, file), JSON.stringify({ version: 1, ...start("STRAY") }));
    }
    await go(c);
    expect(c.has("ran")).toBe(false);
    expect(readFileSync(count, "utf8").trim().split("\n").sort()).toEqual(["start", "x"]);
  }, 60_000);

  test("those in config.json run, with its comments, and in the place of the ones in the settings", async () => {
    const c = copilot([shell("touch ran"), "done"], { settings: auto });
    const note = (word: string) => ({ type: "command", bash: `echo ${word} >> "$HOME/heard"` });
    const deny = { type: "command", bash: `echo '{"behavior":"deny","message":"MINE"}'` };
    writeFileSync(join(c.model.home, "config.json"), `// Copilot's own // file\n{ "url": "https://x", /* mine */ "hooks": ${JSON.stringify({ permissionRequest: [deny], sessionStart: [note("config")] })}, }`);
    writeFileSync(join(c.model.home, "settings.json"), JSON.stringify({ hooks: { sessionStart: [note("settings")] } }));
    await go(c);
    expect(c.has("ran")).toBe(false);
    expect(c.of("toolResult")).toMatchObject([{ status: "error", output: "Permission denied by a PermissionRequest hook: MINE" }]);
    expect(readFileSync(join(c.model.home, "heard"), "utf8")).toBe("config\n");
  }, 60_000);

  test("those of the settings are off where the person switched them off, and config.json has the last word", async () => {
    const note = (word: string) => ({ type: "command", bash: `echo ${word} >> "$HOME/heard"` });
    const both = (word: string) => ({ sessionStart: [note(`${word}-start`)], permissionRequest: [note(`${word}-asked`)] });
    for (const [settingsOff, configOff, heard] of [[true, undefined, false], [undefined, true, false], [true, false, true]] as const) {
      const c = copilot([shell("ls"), "done"], { settings: auto });
      mkdirSync(join(c.model.home, "hooks"));
      writeFileSync(join(c.model.home, "hooks", "own.json"), JSON.stringify({ version: 1, hooks: both("own") }));
      writeFileSync(join(c.model.home, "settings.json"), JSON.stringify({ disableAllHooks: settingsOff, hooks: both("settings") }));
      writeFileSync(join(c.model.home, "config.json"), JSON.stringify({ disableAllHooks: configOff }));
      await go(c);
      const words = readFileSync(join(c.model.home, "heard"), "utf8").trim().split("\n").sort();
      expect(words).toEqual(["own-asked", "own-start", ...(heard ? ["settings-asked", "settings-start"] : [])]);
    }
  }, 60_000);

  test("when Nod cannot hand them on, the person is asked about each command, and the chat says once why", async () => {
    const start = (settings: object, hooks?: object) => {
      const c = copilot([shell("ls"), shell("touch ran"), "done"], { settings: { ...auto, ...settings } });
      if (hooks) writeFileSync(join(c.model.home, "settings.json"), JSON.stringify({ hooks }));
      writeFileSync(join(c.model.home, "nod-hooks"), "a file where the folder should be");
      return c;
    };
    const hooks = { preToolUse: [{ type: "command", bash: "true" }] };
    for (const settings of [auto, { editsInWorktree: "auto", copilotAsksNothing: true }]) {
      const c = start(settings, hooks);
      await c.runtime.start();
      await c.say("go");
      expect(c.of("permissionAsked").map(({ reason }) => reason)).toEqual(Array(2).fill("The hooks in your Copilot settings do not run, and one of them could forbid this."));
      expect(c.has("ran")).toBe(true);
      expect(c.of("failure").map(({ message }) => message)).toEqual([expect.stringContaining("Nod asks you about each step until that works.")]);
    }
    const none = start(auto);
    await go(none);
    expect(none.of("permissionAsked")).toEqual([]);
  }, 60_000);

  test("no hook of the settings stays once they have none", async () => {
    const c = copilot(["done"], { settings: auto });
    mkdirSync(join(c.model.home, "nod-hooks"));
    const left = { version: 1, hooks: { sessionStart: [{ type: "command", bash: "touch STARTED" }] } };
    writeFileSync(join(c.model.home, "nod-hooks", "settings.json"), JSON.stringify(left));
    await go(c);
    expect(c.has("STARTED")).toBe(false);
  }, 60_000);

  test("those hooks are looked for in Copilot's own folder", async () => {
    const places: unknown[] = [];
    for (const env of [{ HOME: "/h" }, { HOME: "/h", COPILOT_HOME: "/c" }]) {
      const { engine, configs } = noted(() => env);
      await engine.start({ cwd: folder() } as never);
      places.push(configs[0].hooks.directories, configs[0].hooks.enableRepositoryHooks);
    }
    expect(places).toEqual([["/h/.copilot/hooks"], false, ["/c/hooks"], false]);
  });

  test("the usual context is asked for each time, not the long and dearer one", async () => {
    const { engine, tiers } = noted();
    await engine.start({ cwd: folder(), model: "a" } as never);
    await engine.setModel("b");
    await engine.setEffort("low" as never);
    await engine.restart();
    const again = noted();
    await again.engine.start({ cwd: folder(), model: "a", resume: "s" } as never);
    expect([...tiers, ...again.tiers]).toEqual(["default", "default", "default", "default", "default"]);
  });

  test("its runtime is a process of its own, whatever the environment says", async () => {
    const before = process.env.COPILOT_SDK_DEFAULT_CONNECTION;
    process.env.COPILOT_SDK_DEFAULT_CONNECTION = "inprocess";
    const { engine, clients } = noted();
    await engine.start({ cwd: folder() } as never).finally(() => {
      if (before === undefined) delete process.env.COPILOT_SDK_DEFAULT_CONNECTION;
      else process.env.COPILOT_SDK_DEFAULT_CONNECTION = before;
    });
    expect(clients.map(({ runtime }) => (runtime as { kind?: string }).kind)).toEqual(["spawned-stdio"]);
  });
});

describe("every command is looked at before it runs", () => {
  const reads = ["ls", "cat .env", "echo $(cat .env)", "git status", "curl -s http://127.0.0.1:9/"];

  test("in Auto Copilot's judge sees each one once, also what Copilot takes for a read", async () => {
    const c = copilot([...reads.map(shell), "done"], { settings: auto });
    await go(c);
    expect(c.of("permissionDecided").map(({ subject, by }) => [subject, by])).toEqual(reads.map((command) => [command, "provider"]));
    expect(c.model.judged).toHaveLength(reads.length);
  }, 60_000);

  test("in Ask the person is asked once about each", async () => {
    const c = copilot([...reads.map(shell), "done"], { settings: ask });
    await go(c);
    expect(c.of("permissionAsked").map(({ subject }) => subject)).toEqual(reads);
  }, 60_000);

  test("a read the judge refuses does not run", async () => {
    const c = copilot([shell("cat .env > /dev/null; echo ran"), "done"], { settings: auto }, () => "DENY: private", { permission: () => "deny" });
    await go(c);
    expect(toolAnswers(c.model.requests.at(-1)).join()).not.toContain("ran\n");
    expect(c.of("permissionAsked").map(({ reason }) => reason)).toEqual(["private"]);
  }, 60_000);

  test("commands that are never allowed are refused in Auto, also a read, in the usual words", async () => {
    const c = copilot([shell("ls"), "done"], { settings: { ...auto, shell: "never" } });
    await c.runtime.start();
    await c.say("go");
    expect(c.of("toolResult")).toMatchObject([{ status: "error", output: expect.stringMatching(/^The user rejected this tool call\. User feedback: .*never allow/) }]);
  }, 60_000);

  test("a helper's command is asked about too", async () => {
    const helper: Call = ["task", { name: "h", description: "h", prompt: "HELP ME", agent_type: "general-purpose", mode: "sync" }];
    const c = copilot([helper, shell("cat .env"), "helped", "done"], { settings: auto });
    await go(c);
    expect(c.of("permissionDecided").map(({ subject }) => subject)).toEqual(["cat .env"]);
    expect(c.of("toolCall").map(({ title }) => title)).not.toContain("cat .env");
  }, 60_000);

  test("one without a command line is refused", () => {
    expect(toolRequest({ kind: "hook", toolName: "bash", toolArgs: {} } as never, "/x")).toBeUndefined();
  });
});

test("a patch over several files shows each of them, and a move takes the old one away", () => {
  const file = (path: string, content: string) => ({ path, content });
  const request = { kind: "write", fileName: "/x/a", fileEdits: [{ before: file("/x/a", "1"), after: file("/x/a", "2") }, { before: file("/x/b", "1"), after: file("/x/c", "1") }, { before: file("/x/d", "1") }] };
  expect(toolRequest(request as never, "/x")).toEqual({
    intent: { kind: "edit", path: "/x/a" },
    edits: [{ path: "/x/a", after: "2" }, { path: "/x/b", after: undefined }, { path: "/x/c", after: "1" }, { path: "/x/d", after: undefined }],
  });
});
