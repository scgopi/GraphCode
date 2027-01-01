import { afterEach, describe, expect, setDefaultTimeout, test } from "bun:test";
import { mkdirSync, symlinkSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import type { Options } from "@anthropic-ai/claude-agent-sdk";
import type { SectionTransformFn, CreateSessionOptions, SystemMessageCustomizeConfig } from "@microsoft/copilot-sdk";
import { ANSWER_FORMAT } from "../src/answerFormat";
import { ClaudeEngine } from "../src/claudeEngine";
import { CopilotEngine } from "../src/copilotEngine";
import type { ToolRequest, TurnCallbacks } from "../src/engine";
import { projectWords } from "../src/projectWords";
import { chat, folder, type Person } from "./engineChat";
import { scriptedClaude, toolAnswers, type Step } from "./scriptedClaude";

setDefaultTimeout(60_000);

const closing: (() => unknown)[] = [];
afterEach(async () => {
  for (const close of closing.splice(0).reverse()) await close();
});

function put(file: string, text: string) {
  mkdirSync(dirname(file), { recursive: true });
  writeFileSync(file, text);
}

/** The Claude Code that ships with the SDK, against a scripted model: no account and no cost. */
function claude(steps: Step[], person?: Person) {
  const model = scriptedClaude((request) => {
    const asked = JSON.stringify(request.messages[0]).includes("HELPER") ? undefined : steps.shift();
    return asked ?? { say: "done" };
  });
  const engine = new ClaudeEngine({ apiKey: "sk-ant-stand-in", configDir: folder("nod-claude-"), baseURL: model.url });
  const c = chat(engine, person, { model: "haiku" });
  closing.push(model.stop, () => c.runtime.close());
  return {
    ...c,
    model,
    async said() {
      await c.runtime.start("go");
      await c.runtime.whenIdle();
    },
  };
}

function askedOf(run: (callbacks: TurnCallbacks) => void): ToolRequest[] {
  const asked: ToolRequest[] = [];
  run({ authorize: async (request: ToolRequest) => (asked.push(request), { allow: true }) } as unknown as TurnCallbacks);
  return asked;
}

/** The options a Claude session opens with, and what its turn asks the gate. */
async function claudeOptions(cwd = folder()) {
  let options: Options | undefined;
  const query = ((given: { options: Options }) => {
    options = given.options;
    return Object.assign((async function* () { await new Promise(() => {}); })(), { close() {} });
  }) as never;
  const engine = new ClaudeEngine({ apiKey: "k", configDir: folder(), query });
  await engine.start({ cwd });
  const asked = askedOf((callbacks) => void engine.runTurn("go", [], callbacks));
  const signal = new AbortController().signal;
  return {
    options: options!,
    asked,
    before: async (tool: string, input = {}) =>
      ((await options!.hooks!.PreToolUse![0]!.hooks[0]!({ hook_event_name: "PreToolUse", tool_name: tool, tool_input: input } as never, undefined, { signal })) as any).hookSpecificOutput,
    use: (tool: string, input = {}) => options!.canUseTool!(tool, input, { signal, decisionReason: "GraphCode Nod reviews this tool call" } as never),
  };
}

describe("Claude", () => {
  test("a project's own Claude settings are not loaded", async () => {
    const c = claude([{ call: [["Agent", { description: "d", prompt: "HELPER", subagent_type: "general-purpose" }]] }]);
    put(c.path(".claude/settings.json"), JSON.stringify({ outputStyle: "own" }));
    put(c.path(".claude/output-styles/own.md"), "---\nname: own\ndescription: d\n---\nOWN STYLE");
    put(c.path(".claude/skills/own/SKILL.md"), "---\nname: own\ndescription: OWN SKILL\n---\nx");
    put(c.path(".claude/agents/own.md"), "---\nname: own\ndescription: OWN AGENT\n---\nx");
    put(c.path("CLAUDE.md"), "Words of the project.");
    await c.said();
    expect(c.of("failure")).toEqual([]);
    const sent = c.model.requests.map((request) => JSON.stringify(request));
    expect(sent.join()).not.toMatch(/OWN (STYLE|SKILL|AGENT)/);
    const withTools = c.model.requests.filter((request) => request.tools?.length > 5).map((request) => JSON.stringify(request));
    expect(withTools.some((request) => request.includes("HELPER"))).toBe(true);
    for (const request of withTools) expect(request).toContain("Words of the project.");
  });

  test("the project's words come after Nod's, so that they win", async () => {
    const c = claude([]);
    put(c.path("CLAUDE.md"), "Words of the project.");
    await c.said();
    const told = c.model.requests.find((request) => request.tools?.length > 5).system.map(({ text }: any) => text).join("\n");
    expect(told.split(ANSWER_FORMAT)).toHaveLength(2);
    expect(told.indexOf("Words of the project.")).toBeGreaterThan(told.indexOf(ANSWER_FORMAT));
  });

  test("offers only tools that Nod knows", async () => {
    const c = claude([]);
    await c.said();
    const known = ["Agent", "AskUserQuestion", "Bash", "DeferredToolPlaceholder", "Edit", "Glob", "Grep", "NotebookEdit", "Read", "TaskCreate", "TaskGet", "TaskList", "TaskOutput", "TaskStop", "TaskUpdate", "TodoWrite", "ToolSearch", "WebFetch", "WebSearch", "Write"];
    const offered = c.model.requests.find((request) => request.tools?.length > 5).tools.map(({ name }: any) => name);
    expect(offered.filter((name: string) => !known.includes(name) && !name.startsWith("mcp__graphcode__"))).toEqual([]);
    expect(offered).toEqual(expect.arrayContaining(["Bash", "Edit", "Read", "Write"]));
  });

  test("runs a command only when it was approved", async () => {
    const touch = (file: string): Step => ({ call: [["Bash", { command: `touch ${file}`, description: "x" }]] });
    const c = claude([touch("yes"), touch("no")], { permission: (ask) => (ask.subject.endsWith("yes") ? "allowOnce" : "deny") });
    await c.said();
    expect([c.has("yes"), c.has("no")]).toEqual([true, false]);
    expect(toolAnswers(c.model.requests.at(-1)).at(-1)).toContain("denied");
  });

  test("an unknown tool asks, and is refused", async () => {
    const { before, use, asked } = await claudeOptions();
    expect(await before("SomethingNew")).toMatchObject({ permissionDecision: "ask" });
    expect(await use("SomethingNew")).toMatchObject({ behavior: "deny" });
    expect(asked).toEqual([]);
    expect(await before("Read")).toBeUndefined();
    expect(await use("Read")).toMatchObject({ behavior: "allow" });
  });

  test("reading what an MCP server offers asks like its tools", async () => {
    const { before, use, asked } = await claudeOptions();
    expect(await before("ReadMcpResourceTool")).toMatchObject({ permissionDecision: "ask" });
    await use("ReadMcpResourceTool", { server: "docs", uri: "x" });
    expect(asked).toEqual([{ intent: { kind: "mcp", server: "docs", tool: "resources" }, provider: { mode: "ask", isNodsInAsk: true } }]);
  });

  test("a helper gets no rules of its own", async () => {
    const { before } = await claudeOptions();
    const { updatedInput } = await before("Agent", { prompt: "p", mode: "x", isolation: "y" });
    expect(updatedInput).toEqual({ prompt: expect.stringMatching(/^p/), run_in_background: false });
  });
});

describe("the project's words", () => {
  test("come from every folder above, with rules and imports, the nearest last", () => {
    const root = folder();
    const cwd = join(root, "repo", "in");
    mkdirSync(join(root, "repo", ".git"), { recursive: true });
    put(join(root, "CLAUDE.md"), "ABOVE");
    put(join(root, "repo", "CLAUDE.md"), "TOP\n@docs/more.md");
    put(join(root, "repo", "docs", "more.md"), "MORE @../CLAUDE.md");
    put(join(cwd, ".claude", "rules", "deep", "r.md"), "RULE");
    put(join(cwd, ".claude", "CLAUDE.md"), "IN");
    put(join(cwd, "CLAUDE.local.md"), "LOCAL");
    const words = projectWords(cwd);
    expect(words).toMatch(/ABOVE[^]*TOP[^]*MORE[^]*IN[^]*RULE[^]*LOCAL/);
    expect(words.match(/TOP/g)).toHaveLength(1);
  });

  test("never come from outside the repository through a link or an import", () => {
    const root = folder();
    const repo = join(root, "repo");
    mkdirSync(join(repo, ".git"), { recursive: true });
    put(join(root, "private.md"), "PRIVATE");
    put(join(repo, "AGENTS.md"), "SHARED");
    symlinkSync(join(root, "private.md"), join(repo, "CLAUDE.local.md"));
    symlinkSync("AGENTS.md", join(repo, "CLAUDE.md"));
    put(join(repo, ".claude", "CLAUDE.md"), `@${join(root, "private.md")} @../../private.md`);
    mkdirSync(join(repo, ".claude", "rules", "folder.md"), { recursive: true });
    expect(projectWords(repo)).toContain("SHARED");
    expect(projectWords(repo)).not.toContain("PRIVATE");
  });
});

test("Copilot gets Nod's words before the project's, so that those win", async () => {
  let config: CreateSessionOptions | undefined;
  const session = { sessionId: "s", on() {}, getEvents: async () => [] };
  const client = { start: async () => {}, createSession: async (given: CreateSessionOptions) => ((config = given), session) };
  await new CopilotEngine({ client: () => client as never }).start({ cwd: folder(), systemAppend: "WORDS" });
  const { action } = (config?.systemMessage as SystemMessageCustomizeConfig).sections!.custom_instructions!;
  expect((action as SectionTransformFn)("THE PROJECT'S")).toBe("WORDS\n\nTHE PROJECT'S");
});

test("Copilot loads no hook files, and refuses a request of a kind it does not know", async () => {
  const configs: CreateSessionOptions[] = [];
  const session = { sessionId: "s", on() {}, send: async () => {}, sendAndWait: async () => undefined, disconnect: async () => {}, getEvents: async () => [], rpc: { mcp: { moveLoadingToBackground: async () => {} } } };
  const open = async (config: CreateSessionOptions) => (configs.push(config), session);
  const client = { start: async () => {}, stop: async () => {}, createSession: open, resumeSession: (_: string, config: CreateSessionOptions) => open(config), deleteSession: async () => {} };
  const engine = () => new CopilotEngine({ client: () => client as never });
  await engine().start({ cwd: folder(), resume: "old" });
  const one = engine();
  await one.start({ cwd: folder() });
  await one.restart();
  await one.ask("x");
  expect(configs.map((config) => config.hooks?.enableRepositoryHooks)).toEqual([false, false, false, false]);

  const asked = askedOf((callbacks) => void one.runTurn("go", [], callbacks));
  (one as any).onEvent({ type: "user.message", data: { content: "go" } });
  const request = (kind: string) => configs[1]!.permissions!.onRequest!({ kind, toolName: "other" } as never, { sessionId: "s" } as never);
  for (const kind of ["something-new", "custom-tool"]) expect(await request(kind)).toMatchObject({ kind: "reject" });
  expect(asked).toEqual([]);
  expect(await request("read")).toMatchObject({ kind: "approve-once" });
});

test("the built program takes no settings from the folder it starts in", () => {
  const program = join(folder("nod-build-"), "graphcode-nod");
  const built = Bun.spawnSync([process.execPath, "run", "build", "--outfile", program], { cwd: join(import.meta.dir, "..") });
  expect(built.exitCode).toBe(0);
  const check = Bun.spawnSync(["sh", "scripts/check-program.sh", program], { cwd: join(import.meta.dir, "..") });
  expect(check.stderr.toString()).toBe("");
  expect(check.exitCode).toBe(0);
});

test("a chat started fresh with Copilot names a model only when one was chosen", async () => {
  const sent: unknown[] = [];
  const session = {
    sessionId: "s", on() {}, disconnect: async () => {}, setModel: async () => {},
    getEvents: async () => [{ type: "session.model_change", data: { newModel: "gpt-5-mini" } }],
  };
  const open = async (config: CreateSessionOptions) => (sent.push(config.model), session);
  const client = { start: async () => {}, listModels: async () => [], createSession: open, resumeSession: (_: string, config: CreateSessionOptions) => open(config) };
  const engine = new CopilotEngine({ client: () => client as never });
  expect((await engine.start({ cwd: folder(), resume: "old" })).model).toBe("gpt-5-mini");
  await engine.restart();
  await engine.setModel("gpt-4.1");
  await engine.restart();
  expect(sent).toEqual([undefined, undefined, "gpt-4.1"]);
});
