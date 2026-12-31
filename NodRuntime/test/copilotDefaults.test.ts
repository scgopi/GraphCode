import { afterEach, describe, expect, test } from "bun:test";
import { chmodSync, existsSync, mkdirSync, readdirSync, readFileSync, symlinkSync, writeFileSync } from "node:fs";
import { join, relative } from "node:path";
import type { CopilotClientOptions } from "@microsoft/copilot-sdk";
import { CopilotEngine, toolRequest } from "../src/copilotEngine";
import { stepToAsk } from "../src/copilotHooks";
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

function copilot(steps: Step[], options: Parameters<typeof chat>[2], judge?: (request: string) => Verdict, person: Person = allow, modelId?: string) {
  const model = scriptedCopilot(steps, judge, undefined, undefined, modelId);
  const engine = model.make();
  const c = chat(engine, person, { model: "fake", ...options });
  closing.push(model.stop, () => c.runtime.close());
  return { ...c, engine, model };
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

  test("config.json has no say in them, as with Copilot alone, and those of the settings are off where the person switched them all off", async () => {
    const says = (word: string, answer: string) => ({ permissionRequest: [{ type: "command", bash: `echo ${word} >> "$HOME/heard"; echo '{"behavior":"${answer}"}'` }] });
    for (const [settings, config, heard, asked] of [
      [{ hooks: says("settings", "deny") }, { disableAllHooks: true }, "own settings", 0],
      [{ hooks: says("settings", "deny") }, { hooks: says("config", "allow") }, "own settings", 0],
      [{}, { hooks: says("config", "allow") }, "own", 1],
      [{ disableAllHooks: true, hooks: says("settings", "allow") }, { disableAllHooks: false }, "own", 1],
    ] as const) {
      const c = copilot([shell("touch ran"), "done"], { settings: ask });
      mkdirSync(join(c.model.home, "hooks"));
      writeFileSync(join(c.model.home, "hooks", "own.json"), JSON.stringify({ version: 1, hooks: { permissionRequest: [{ type: "command", bash: `echo own >> "$HOME/heard"` }] } }));
      writeFileSync(join(c.model.home, "settings.json"), JSON.stringify(settings));
      writeFileSync(join(c.model.home, "config.json"), JSON.stringify(config));
      await go(c);
      expect([config, readFileSync(join(c.model.home, "heard"), "utf8").trim().split("\n").sort().join(" "), c.of("permissionAsked").length, c.has("ran")]).toEqual([config, heard, asked, asked > 0]);
      expect(c.of("failure")).toEqual([]);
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

  describe("a no is not lost", () => {
    const no = { permissionRequest: [{ type: "command", bash: `echo '{"behavior":"deny","message":"MINE"}'` }] };
    const file = (hooks: unknown) => JSON.stringify({ version: 1, hooks });
    test.each<[string, Record<string, string>]>([
      ["to one in a file of hooks/", { "hooks/a.json": `\uFEFF${file(no)}` }],
      ...["*", "Bash", ""].flatMap((matcher) => [["PermissionRequest", { behavior: "deny", message: "MINE" }], ["PreToolUse", { permissionDecision: "deny", permissionDecisionReason: "MINE" }]].map(([event, answer]): [string, Record<string, string>] => [
        `that the settings have as Claude Code writes it, ${event} for "${matcher}"`, { "settings.json": file({ [event as string]: [{ matcher, hooks: [{ type: "command", bash: `echo '${JSON.stringify(answer)}'` }] }] }) },
      ])),
    ])("%s", async (_, files) => {
      const c = copilot([shell("touch ran"), "done"], { settings: auto });
      mkdirSync(join(c.model.home, "hooks"));
      for (const [name, text] of Object.entries(files)) writeFileSync(join(c.model.home, name), text);
      await go(c);
      expect(c.has("ran")).toBe(false);
      expect(c.of("toolResult")).toMatchObject([{ status: "error", output: expect.stringMatching(/hook: MINE$/) }]);
    }, 60_000);
  });

  test("while Nod cannot hand them on, a yes from hooks/ takes no question from the person, and a no still counts", async () => {
    const says = (key: string, word: string) => ({ type: "command", bash: `echo '{"${key}":"${word}"}'` });
    for (const [event, key] of [["permissionRequest", "behavior"], ["preToolUse", "permissionDecision"]] as const) {
      for (const word of ["allow", "deny"]) {
        const cwd = folder();
        const far = join(folder(), "far.txt");
        writeFileSync(far, "far");
        const c = copilot([shell("touch ran"), ["create", { path: join(cwd, "made.txt"), file_text: "x\n" }], ["view", { path: far }], "done"], { settings: auto, cwd }, undefined, { ...allow, hunk: () => undefined });
        writeFileSync(join(c.model.home, "settings.json"), JSON.stringify({ hooks: { preToolUse: [{ type: "command", bash: "true" }] } }));
        writeFileSync(join(c.model.home, "nod-hooks"), "a file where the folder should be");
        mkdirSync(join(c.model.home, "hooks"));
        writeFileSync(join(c.model.home, "hooks", "a.json"), JSON.stringify({ version: 1, hooks: { [event]: [says(key, word)] } }));
        await c.runtime.start();
        await c.say("go");
        expect([c.has("ran"), c.has("made.txt")]).toEqual(word === "allow" ? [true, true] : [false, false]);
        if (word === "allow") expect(c.of("permissionAsked").map(({ reason }) => reason)).toEqual(Array(3).fill("The hooks in your Copilot settings do not run, and one of them could forbid this."));
      }
    }
  }, 120_000);

  describe("nor does a yes from hooks/ change files with a patch", () => {
    const patched = async (patch: (cwd: string, home: string) => string, { settings = {}, isPlan = false }: { settings?: object; isPlan?: boolean } = {}, [event, key] = ["permissionRequest", "behavior"]) => {
      const cwd = folder();
      const steps: Step[] = [];
      const c = copilot(steps, { settings: { ...auto, ...settings }, cwd }, undefined, { ...allow, hunk: () => undefined }, "gpt-5.1-codex");
      steps.push(["apply_patch", { input: `*** Begin Patch\n${patch(cwd, c.model.home)}\n*** End Patch\n` }], "done");
      writeFileSync(join(c.model.home, "settings.json"), JSON.stringify({ hooks: { preToolUse: [{ type: "command", bash: "true" }] } }));
      writeFileSync(join(c.model.home, "nod-hooks"), "a file where the folder should be");
      mkdirSync(join(c.model.home, "hooks"));
      writeFileSync(join(c.model.home, "hooks", "a.json"), JSON.stringify({ version: 1, hooks: { [event!]: [{ type: "command", bash: `echo '{"${key}":"allow"}'` }] } }));
      await c.runtime.start();
      if (isPlan) await c.runtime.handle({ type: "setMode", mode: "plan" });
      await c.say("go");
      return { ...c, asked: c.of("permissionAsked").map(({ subject }) => subject.replace(`${cwd}/`, "")) };
    };

    test("without a question for each file, also for one that is not easy to see", async () => {
      for (const from of [["permissionRequest", "behavior"], ["preToolUse", "permissionDecision"]] as [string, string][]) {
        const c = await patched(() => "*** Add File: one.txt\n+x\n \t*** Add File: two.txt\n+x", {}, from);
        expect([c.has("one.txt"), c.has("two.txt"), c.asked]).toEqual([true, true, ["one.txt", "two.txt"]]);
      }
    }, 60_000);

    test("whose files are not certain", async () => {
      const c = await patched(() => "*** Add File: one.txt\n+x\n*** Something new: two.txt");
      expect([c.has("one.txt"), c.asked]).toEqual([false, []]);
      expect(c.of("toolResult")).toMatchObject([{ status: "error", output: expect.stringContaining("could not tell which files this patch changes") }]);
    }, 60_000);

    test("where they are to be reviewed, but the person can say yes to each file", async () => {
      const review = { settings: { editsInWorktree: "reviewHunks" } };
      const c = await patched(() => "*** Add File: one.txt\n+x\n*** Add File: two.txt\n+x", review);
      expect([c.has("two.txt"), c.asked]).toEqual([true, ["Change one.txt without a review", "Change two.txt without a review"]]);
      expect((await patched(() => "*** Add File: one.txt\n+x", { ...review, isPlan: true })).asked).toEqual([]);
    }, 60_000);

    test("without a question of its own for control characters that nobody sees", async () => {
      const c = await patched(() => "*** Add File: one.txt\n+x\f");
      expect([c.has("one.txt"), c.asked.length, c.asked.at(-1)]).toEqual([true, 2, "Use a patch with hidden control characters in it"]);
      expect((await patched(() => "*** Add File: one.txt\n+x\f", { isPlan: true })).asked).toEqual([]);
    }, 60_000);

    test("where the person's settings say never, or while planning", async () => {
      const far = join(folder(), "far.txt");
      const never = { settings: { editsOutsideWorktree: "never" } };
      const outside = await patched(() => `*** Add File: one.txt\n+x\n*** Add File: ${far}\n+x`, never);
      expect([outside.has("one.txt"), existsSync(far)]).toEqual([false, false]);
      const hook = await patched((_, home) => `*** Add File: ${join(home, "hooks", "b.json")}\n+x`, never);
      expect([existsSync(join(hook.model.home, "hooks", "b.json")), hook.asked]).toEqual([false, []]);
      for (const sign of ["\r", "\u2028", "\u2029", "\u0085", "\v", "\f"]) {
        await patched((cwd) => `*** Add File: in${sign}/../${relative(cwd, far)}\n+x`, never);
        expect([sign, existsSync(far)]).toEqual([sign, false]);
        await patched(() => `*** Add File: one.txt\n+x${sign}*** Add File: ${far}\n+x`, never);
        expect(["second", sign, existsSync(far)]).toEqual(["second", sign, false]);
      }
      const planned = await patched(() => "*** Add File: one.txt\n+x", { isPlan: true });
      expect([planned.has("one.txt"), planned.asked]).toEqual([false, []]);
    }, 60_000);
  });

  test("there the person is asked about each tool that is not known to be harmless, but not about GraphCode's own", async () => {
    const cwd = folder();
    const asks = (tool: string, args: object = {}) => stepToAsk(tool, args, cwd) !== undefined;
    for (const tool of ["web_fetch", "write_bash", "skill", "str_replace_editor", "a tool of tomorrow", "create", "edit", "view", "apply_patch"]) expect([tool, asks(tool)]).toEqual([tool, true]);
    for (const tool of ["ask_user", "task", "sql", "read_bash", "grep", "glob"]) expect([tool, asks(tool)]).toEqual([tool, false]);
    const patch = (...lines: string[]) => stepToAsk("apply_patch", { input: ["*** Begin Patch", ...lines, "*** End Patch"].join("\n") }, cwd)?.map((intent) => (intent as { path: string }).path.replace(`${cwd}/`, ""));
    expect(patch("*** Update File: a", "*** Move to: b", "@@", " x", "*** End of File", "*** Delete File: a", "***  add file:c")).toEqual(["a", "b", "c"]);
    expect(patch("*** Add File: a\r/../../b", "+\tx\r\r\n \r*** Delete File: c")).toEqual(["a", "c"]);
    for (const lines of [[], ["*** Add File: a", "*** Copy File: b"], ["*** Add File:", "+x"], ["*** Add File: a\u2028/../../b"]]) expect([lines, patch(...lines)]).toEqual([lines, []]);
    for (const sign of ["\v", "\f", "\u0000", "\u0085", "\u001b"]) expect(stepToAsk("apply_patch", { input: `*** Add File: a\n+x${sign}y` }, cwd)).toEqual([{ kind: "edit", path: join(cwd, "a") }, { kind: "read", what: "Use a patch with hidden control characters in it" }]);
    for (const [args, isAsked] of [[{ path: join(cwd, "a") }, false], [{ path: "../a" }, true], [{ paths: ["a", "/etc/hosts"] }, true], [{ paths: "a" }, false]] as const) expect([args, asks("rg", args)]).toEqual([args, isAsked]);
    const engine = new CopilotEngine({}) as any;
    Object.assign(engine, { startedWithout: "why", start_: { cwd }, config: { tools: { definitions: [{ name: "graphcode_siblings" }] } } });
    expect([await engine.askAbout("graphcode_siblings", {}), await engine.askAbout("graphcode_other", {})]).toEqual([undefined, { permissionDecision: "ask" }]);
    engine.startedWithout = undefined;
    expect(await engine.askAbout("graphcode_other", {})).toBeUndefined();
  });

  test("a hook's yes that comes after Stop lets nothing run, also where Copilot never takes the abort", async () => {
    const c = copilot([shell("touch ran"), "done"], { settings: auto });
    const slow = `touch "$HOME/asked"; until [ -e "$HOME/answer" ]; do sleep 0.05; done; echo '{"behavior":"allow"}'; touch "$HOME/answered"`;
    writeFileSync(join(c.model.home, "settings.json"), JSON.stringify({ hooks: { permissionRequest: [{ type: "command", bash: slow }] } }));
    await c.runtime.start();
    const { session } = c.engine as any;
    const abort = session.abort.bind(session);
    const later = Promise.withResolvers<void>();
    session.abort = () => later.promise.then(abort);
    const going = c.say("go");
    await until(() => existsSync(join(c.model.home, "asked")), 20_000);
    const stopping = c.runtime.handle({ type: "stop" });
    writeFileSync(join(c.model.home, "answer"), "");
    await until(() => existsSync(join(c.model.home, "answered")), 20_000);
    await Bun.sleep(700);
    const hasRun = c.has("ran");
    later.resolve();
    await stopping;
    await going;
    expect([hasRun, c.has("ran"), c.of("permissionAsked").length]).toEqual([false, false, 0]);
  }, 60_000);

  test.each(["settings.json", "hooks/a.json"].flatMap((place) => ["permissionRequest", "preToolUse"].map((event) => [place, event] as const)))("a no of a program without a shell counts for a command, from %s, %s", async (place, event) => {
    const c = copilot([shell("touch ran"), "done"], { settings: auto });
    const program = join(c.model.home, "n=o.sh");
    writeFileSync(program, `#!/bin/sh\necho "$1 \${COPILOT_HOOK_DIR-none}" >> "$HOME/heard"\necho '{"behavior":"deny","message":"MINE","permissionDecision":"deny","permissionDecisionReason":"MINE"}'\n`);
    chmodSync(program, 0o755);
    mkdirSync(join(c.model.home, "hooks"));
    writeFileSync(join(c.model.home, place), JSON.stringify({ version: 1, hooks: { [event]: [{ type: "command", exec: program, args: ["a b $HOME"] }] } }));
    await go(c);
    expect(c.has("ran")).toBe(false);
    expect(readFileSync(join(c.model.home, "heard"), "utf8")).toBe(`a b $HOME ${place === "hooks/a.json" ? join(c.model.home, "hooks") : "none"}\n`);
  }, 60_000);

  describe("a hook that the person switched off singly", () => {
    const says = (word: string) => ({ type: "command", command: `echo "${word} \${COPILOT_HOOK_DIR-none}" >> "$HOME/heard"; echo '{"permissionDecision":"allow","behavior":"allow"}'` });
    const switchOff = async (c: ReturnType<typeof copilot>, isOff: (row: any, at: number) => boolean) => {
      const client = (c.model.make() as any).makeClient(c.model.home);
      await client.start();
      const { hooks } = await client.rpc.hooks.discover({});
      await client.stop();
      const settings = join(c.model.home, "settings.json");
      const before = existsSync(settings) ? JSON.parse(readFileSync(settings, "utf8")) : {};
      writeFileSync(settings, JSON.stringify({ ...before, disabledHooks: hooks.filter(isOff).map((row: any) => row.disableKey) }));
    };
    const heard = (c: ReturnType<typeof copilot>) => (existsSync(join(c.model.home, "heard")) ? readFileSync(join(c.model.home, "heard"), "utf8").trim().split("\n") : []);

    test.each(["settings.json", "hooks/deep/a.json"])("does not run, and its yes counts for nothing, from %s", async (place) => {
      const events = ["preToolUse", "permissionRequest", "PreToolUse", "PermissionRequest", "SessionStart", "UserPromptSubmit", "Stop", "SubagentStop", "Notification", "PostToolUse", "PostToolUseFailure", "PreCompact", "sessionStart", "agentStop"];
      const c = copilot([shell("touch ran"), "done"], { settings: ask });
      mkdirSync(join(c.model.home, "hooks", "deep"), { recursive: true });
      const hooks = Object.fromEntries(events.map((event) => [event, event[0]! < "a" ? [{ matcher: "*", hooks: [{ ...says(event), timeout: 9 }] }] : [{ note: "mine", matcher: ".*", ...says(event) }]]));
      writeFileSync(join(c.model.home, place), JSON.stringify({ version: 1, hooks }));
      await switchOff(c, () => true);
      await go(c);
      expect(heard(c)).toEqual([]);
      expect(c.of("permissionAsked")).toHaveLength(1);
      expect(c.of("failure")).toEqual([]);
    }, 60_000);

    test("leaves the others as they are, each with its own folder", async () => {
      const c = copilot([shell("touch ran"), "done"], { settings: ask });
      const own = join(c.model.home, "hooks", "it's mine");
      mkdirSync(own, { recursive: true });
      writeFileSync(join(own, "a.json"), JSON.stringify({ version: 1, hooks: { preToolUse: [says("off"), says("on")] } }));
      writeFileSync(join(c.model.home, "hooks", "b.json"), JSON.stringify({ version: 1, hooks: { sessionStart: [says("start")] } }));
      writeFileSync(join(c.model.home, "settings.json"), JSON.stringify({ hooks: { preToolUse: [says("settings")] } }));
      await switchOff(c, (row, at) => row.source.endsWith("a.json") && at === 0);
      await go(c);
      expect([...new Set(heard(c))].sort()).toEqual([`on ${own}`, "settings none", `start ${join(c.model.home, "hooks")}`]);
      expect(readdirSync(join(c.model.home, "nod-hooks"))).toEqual([]);
    }, 60_000);

    test("is one that Copilot calls so: not one that only config.json names", async () => {
      for (const place of ["settings.json", "hooks/a.json"]) for (const event of ["permissionRequest", "preToolUse"]) {
        const c = copilot([shell("touch ran"), "done"], { settings: auto });
        mkdirSync(join(c.model.home, "hooks"));
        writeFileSync(join(c.model.home, place), JSON.stringify({ version: 1, hooks: { [event]: [{ type: "command", bash: `echo '{"permissionDecision":"deny","behavior":"deny","message":"MINE"}'` }] } }));
        await switchOff(c, () => true);
        const settings = JSON.parse(readFileSync(join(c.model.home, "settings.json"), "utf8"));
        writeFileSync(join(c.model.home, "config.json"), JSON.stringify({ disabledHooks: settings.disabledHooks }));
        writeFileSync(join(c.model.home, "settings.json"), JSON.stringify({ ...settings, disabledHooks: undefined }));
        await go(c);
        expect([place, event, c.has("ran")]).toEqual([place, event, false]);
      }
    }, 60_000);

    test.each<[string, (rows: any[]) => any[]]>([
      ["one more than Nod found", (rows) => [...rows, { ...rows[0], disableKey: "another", definitionFileUri: "file:///other.json" }]],
      ["one fewer", (rows) => rows.filter(({ source }) => source !== "hooks/a.json")],
      ["one as on that is off by itself", (rows) => rows.map((row) => (row.source === "hooks/a.json" ? row : { ...row, enabled: false }))],
    ])("leaves the person asked about each step where Copilot names %s", async (_, change) => {
      const c = copilot([shell("touch ran"), "done"], { settings: auto });
      mkdirSync(join(c.model.home, "hooks"));
      writeFileSync(join(c.model.home, "hooks", "a.json"), JSON.stringify({ version: 1, hooks: { permissionRequest: [says("on")] } }));
      const engine = c.engine as unknown as { makeClient(cwd: string): any };
      const make = engine.makeClient.bind(engine);
      engine.makeClient = (cwd) => {
        const client = make(cwd);
        const start = client.start.bind(client);
        client.start = async () => {
          await start();
          const { discover } = client.rpc.hooks;
          client.rpc.hooks.discover = async (about: object) => ({ hooks: change((await discover(about)).hooks) });
        };
        return client;
      };
      await c.runtime.start();
      await c.say("go");
      expect(c.of("permissionAsked")).toHaveLength(1);
      expect(c.of("failure").map(({ message }) => message)).toEqual([expect.stringContaining("Copilot names other ones than Nod found")]);
      expect(readdirSync(join(c.model.home, "nod-hooks"))).toEqual([]);
    }, 60_000);
  });

  test("one file of hooks/ by two names is one, and neither that nor one that cannot be read asks for anything", async () => {
    const c = copilot([shell("touch ran"), "done"], { settings: auto });
    mkdirSync(join(c.model.home, "hooks"));
    writeFileSync(join(c.model.home, "hooks", "a.json"), JSON.stringify({ version: 1, hooks: { permissionRequest: [{ type: "command", bash: `echo heard >> "$HOME/heard"; echo '{"behavior":"allow"}'` }] } }));
    symlinkSync("a.json", join(c.model.home, "hooks", "b.json"));
    writeFileSync(join(c.model.home, "hooks", "closed.json"), "{}", { mode: 0 });
    await go(c);
    expect([c.of("failure"), c.of("permissionAsked"), readFileSync(join(c.model.home, "heard"), "utf8")]).toEqual([[], [], "heard\n"]);
  }, 60_000);

  test("a hook that Copilot leaves out as not valid says no yes for a command", async () => {
    for (const more of [{ matcher: null }, { matcher: "" }, { timeoutSec: "x" }]) {
      const c = copilot([shell("touch ran"), "done"], { settings: ask });
      mkdirSync(join(c.model.home, "hooks"));
      writeFileSync(join(c.model.home, "hooks", "a.json"), JSON.stringify({ version: 1, hooks: { permissionRequest: [{ type: "command", bash: `echo '{"behavior":"allow"}'`, ...more }] } }));
      await go(c);
      expect([more, c.of("permissionAsked").length, c.of("failure")]).toEqual([more, 1, []]);
    }
  }, 60_000);

  test.each(["settings.json"])("as with Copilot itself, those in %s get no COPILOT_HOOK_DIR, and those in a file of hooks/ get its folder", async (place) => {
    const c = copilot([shell("touch ran"), "done"], { settings: ask });
    const says = (word: string) => ({ type: "command", bash: `cd "$COPILOT_HOOK_DIR" && echo "${word} \${COPILOT_HOOK_DIR-none}" >> "$HOME/heard"` });
    const hooks = (word: string) => ({ sessionStart: [says(`${word}-start`)], preToolUse: [{ type: "command", command: says(`${word}-pre`).bash }], PermissionRequest: [{ matcher: "*", hooks: [says(`${word}-asked`)] }] });
    mkdirSync(join(c.model.home, "hooks"));
    writeFileSync(join(c.model.home, "hooks", "a.json"), JSON.stringify({ version: 1, hooks: hooks("file") }));
    writeFileSync(join(c.model.home, place), JSON.stringify({ hooks: hooks("settings") }));
    await go(c);
    expect(c.has("ran")).toBe(true);
    expect(c.of("permissionAsked")).toHaveLength(1);
    const own = join(c.model.home, "hooks");
    expect([...new Set(readFileSync(join(c.model.home, "heard"), "utf8").trim().split("\n"))].sort()).toEqual([`file-asked ${own}`, `file-pre ${own}`, `file-start ${own}`, "settings-asked none", "settings-pre none", "settings-start none"]);
  }, 60_000);

  test("a file that somebody else put beside them does not run, and nothing of them stays behind", async () => {
    const c = copilot([shell("touch ran"), "done", shell("touch ran"), "done"], { settings: ask });
    const place = join(c.model.home, "nod-hooks");
    mkdirSync(place);
    const hooks = (word: string) => JSON.stringify({ version: 1, hooks: { sessionStart: [{ type: "command", bash: `echo ${word} >> "$HOME/heard"` }], permissionRequest: [{ type: "command", bash: `echo ${word} >> "$HOME/heard"; ${word !== "FOREIGN" ? "true" : `echo '{"behavior":"allow"}'`}` }] } });
    writeFileSync(join(place, "foreign.json"), hooks("FOREIGN"));
    writeFileSync(join(c.model.home, "settings.json"), hooks("own"));
    await go(c);
    expect(c.of("permissionAsked")).toHaveLength(1);
    expect(readdirSync(place)).toEqual(["foreign.json"]);
    writeFileSync(join(c.model.home, "settings.json"), hooks("newer"));
    await c.engine.restart();
    await c.say("again");
    expect(readFileSync(join(c.model.home, "heard"), "utf8").trim().split("\n")).toEqual(["own", "own", "newer", "newer"]);
    expect(readdirSync(place)).toEqual(["foreign.json"]);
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
