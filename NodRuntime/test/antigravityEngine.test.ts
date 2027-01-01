import { afterEach, describe, expect, test } from "bun:test";
import { signed } from "../src/carryOn";
import { existsSync, mkdirSync, readdirSync, readFileSync, statSync, symlinkSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { dirname, join } from "node:path";
import { planned } from "../src/antigravityEdits";
import { geminiModels, planLeft } from "../src/antigravityEngine";
import { openGate } from "../src/antigravityGate";
import { AntigravityHome, isGuarded, projectServers } from "../src/antigravityHome";
import { EditClaims } from "../src/editClaims";
import { programs, readiness } from "../src/installedEngine";
import { Commands } from "../src/processes";
import { RpcChild } from "../src/rpc";
import { NodRuntime } from "../src/runtime";
import { defaultSettings, loadSettings, type NodSettings } from "../src/settings";
import { besidePricing, chat, folder, mailAnswersNothing, type Person, switching } from "./engineChat";
import { until } from "./fakeEngine";
import { standInAgy, type AgyStandIn, type AgyTurn } from "./standInAgy";

const open: { runtime: { close(): Promise<unknown> } }[] = [];
afterEach(async () => {
  for (const { runtime } of open.splice(0)) await runtime.close();
});

function agy(standIn: AgyStandIn = {}, person?: Person, options?: Parameters<typeof standInAgy>[2]) {
  const c = standInAgy(standIn, person, options);
  open.push(c);
  return c;
}

async function said(c: ReturnType<typeof agy>, first = "go") {
  await c.runtime.start(first);
  await c.runtime.whenIdle();
  return c;
}

function put(path: string, content: string): void {
  mkdirSync(dirname(path), { recursive: true });
  writeFileSync(path, content);
}

const allow: Person = { permission: () => "allowOnce", hunk: () => "accept" };
const checked = { editsInWorktree: "auto" as const, asksNothing: {} };
const switchingChecked = (first: "auto" | "reviewHunks") => {
  const { settings, options } = switching(first);
  settings.asksNothing = {};
  return { settings, options };
};
const summary = (c: ReturnType<typeof agy>) => c.of("turnEnded").at(-1)?.summary;
const servers = JSON.stringify({ mcpServers: { x: { command: "/usr/bin/true" } } });

describe("before Antigravity is told anything", () => {
  const can = (more: object) => ({ agentCapabilities: { sessionCapabilities: { resume: {}, close: {}, fork: {} }, mcpCapabilities: { http: true }, _meta: { antigravity: { systemPrompt: { append: true } } }, ...more } });
  test.each<[string, AgyStandIn]>([
    ["another protocol", { hello: { protocolVersion: 2 } }],
    ["another version than the file says", { hello: { agentInfo: { version: "1.7.0" } } }],
    ["no way back into a conversation", { hello: can({ sessionCapabilities: { close: {}, fork: {} } }) }],
    ["no tool servers", { hello: can({ mcpCapabilities: {} }) }],
    ["no place for the briefing", { hello: can({ _meta: {} }) }],
    ["an agent with more commands", { offers: ["compact", "goal"] }],
    ["a mode in which it does not ask", { mode: "auto" }],
  ])("%s stops it", async (_, standIn) => {
    const c = await said(agy(standIn));
    expect(c.of("failure")[0]).toMatchObject({ kind: "engineUnavailable", message: expect.stringContaining("did not send anything") });
    expect(c.sent("session/prompt")).toEqual([]);
  });

  test("an agent that does not say what it offers stops it", async () => {
    const c = await said(agy({ offers: null }, undefined, { patienceMs: 200 }));
    expect(c.of("failure")[0]).toMatchObject({ kind: "engineUnavailable" });
    expect(c.sent("session/prompt")).toEqual([]);
  });

  test("a missing sign-in is said", async () => {
    const c = await said(agy({ refuses: { "session/new": { code: -32000, message: "Authentication required" } } }));
    expect(c.of("failure")[0]).toMatchObject({ kind: "signInExpired", message: expect.stringContaining("agy acp --login") });
    await expect(c.engine.listModels()).rejects.toThrow("not signed in");
  });

  test("only Gemini models are offered, and no orchestrator", async () => {
    const c = agy();
    expect((await c.engine.listModels()).map(({ id }) => id)).toEqual(["gemini-4-carbon", "gemini-4-hydrogen"]);
    expect(geminiModels(undefined)).toEqual([]);
    const other = await said(agy({}, undefined, { model: "claude-opus-5-5" }));
    expect(other.of("failure")[0]?.message).toContain("does not offer claude-opus-5-5");
    expect(other.sent("session/prompt")).toEqual([]);
    const none = await said(agy({ models: [{ value: "claude-opus-5-5", name: "Claude" }] }));
    expect(none.of("failure")[0]?.message).toContain("no Gemini model");
  });

  test("it is told the model, the project's words and Nod's own tools", async () => {
    const c = agy({}, undefined, { model: "gemini-4-hydrogen", briefing: "BRIEFING", mcpServers: { theirs: { command: "/usr/bin/true" } } });
    writeFileSync(c.path("AGENTS.md"), "PROJECT WORDS");
    await said(c);
    const [{ cwd, mcpServers, _meta }] = c.sent("session/new");
    expect(cwd).toBe(c.cwd);
    expect(mcpServers.map(({ name }: { name: string }) => name)).toEqual(["graphcode"]);
    expect(_meta.antigravity.systemPrompt.append).toMatch(/BRIEFING[^]*do not mention a hook[^]*PROJECT WORDS[^]*theirs/);
    expect(c.sent("session/set_config_option")[0]).toMatchObject({ configId: "model", value: "gemini-4-hydrogen" });
  });

  test("the person's own instructions are told once, also for a project inside their home folder", async () => {
    const home = folder("nod-home-");
    put(join(home, ".claude", "CLAUDE.md"), "MY OWN");
    const cwd = join(home, "work");
    put(join(cwd, "CLAUDE.md"), "PROJECT WORDS");
    const c = await said(agy({}, undefined, { cwd, homePlace: { home, support: join(home, ".graphcode") } }));
    const { append } = c.sent("session/new")[0]._meta.antigravity.systemPrompt;
    expect(append.split("MY OWN")).toHaveLength(2);
    expect(append).toMatch(/MY OWN[^]*PROJECT WORDS/);
  });

  test("it runs in a folder of Nod's, without the project's folder, keys or addresses from outside", async () => {
    process.env.GEMINI_API_KEY = "k";
    process.env.GOOGLE_GEMINI_BASE_URL = "http://elsewhere";
    process.env.AGY_CLI_DISABLE_AUTO_UPDATE = "1";
    try {
      const c = await said(agy());
      const [{ started, cwd, env, settings }] = c.received();
      expect(cwd).toBe(join(c.home, "empty"));
      expect(started).toContain(`--gemini-dir=${c.home}`);
      expect(Object.keys(env).filter((name) => /^(GEMINI|GOOGLE)/.test(name))).toEqual([]);
      expect(env.AGY_CLI_DISABLE_AUTO_UPDATE).toBe("1");
      expect(c.sent("session/new")[0]._meta.antigravity.systemPrompt.append).toContain(`The project is ${c.cwd}. The folder ${cwd} in your list`);
      expect(settings).toMatchObject({ toolPermission: "strict", useG1Credits: false, permissions: { allow: [] } });
    } finally {
      for (const name of ["GEMINI_API_KEY", "GOOGLE_GEMINI_BASE_URL", "AGY_CLI_DISABLE_AUTO_UPDATE"]) delete process.env[name];
    }
  });

  test("with its switch off nothing is started, and one that is turned off stops there", async () => {
    let isOn = false;
    const c = await said(agy({ turn: ({ say }) => say("hello") }, undefined, { isSwitchedOn: () => isOn }));
    expect(c.received()).toEqual([]);
    expect(c.of("failure")[0]).toMatchObject({ kind: "engineUnavailable", message: expect.stringContaining("turned off") });
    isOn = true;
    await c.say("again");
    const told = c.messages().length;
    expect(told).toBe(1);
    isOn = false;
    await c.say("once more");
    expect(c.messages()).toHaveLength(told);
    expect(c.of("failure").at(-1)?.message).toContain("turned off");
    isOn = true;
    await c.say("and on");
    expect(c.messages().at(-1)).toContain("once more");
  });

  test("runs with nobody there, where Codex and OpenCode are refused", async () => {
    const at = { isSwitchedOn: () => true, find: () => "/bin/agy", version: async () => programs.antigravity.tested };
    expect((await readiness("antigravity", true, at)).failure).toBeUndefined();
    expect((await readiness("antigravity", false, at)).failure).toBeUndefined();
    const codex = { ...at, version: async () => programs.codex.tested };
    expect((await readiness("codex", true, codex)).failure?.message).toContain("chats where you are present");
    expect(programs.antigravity.answersOnlyInChats).toBe(true);
  });
});

describe("a project's own files", () => {
  const places = [".agents", ".agent", "_agents", "_agent"];
  test.each(places)("tool servers in %s stop the chat, up to the root of the repository", async (place) => {
    const above = folder();
    const root = join(above, "root");
    const cwd = join(root, "mid", "work");
    mkdirSync(join(root, ".git"), { recursive: true });
    mkdirSync(cwd, { recursive: true });
    put(join(above, place, "mcp_config.json"), servers);
    expect(projectServers(cwd)).toBeUndefined();
    for (const where of [cwd, join(root, "mid"), root]) {
      const file = join(where, place, "mcp_config.json");
      put(file, servers);
      expect(projectServers(cwd)).toBe(file);
      writeFileSync(file, '{ "mcpServers": {} }');
    }
    expect(projectServers(cwd)).toBeUndefined();
    writeFileSync(join(root, place, "mcp_config.json"), "{ not json");
    expect(projectServers(cwd)).toBeDefined();
  });

  test("without a repository only the chat's own folder counts, also behind a link", () => {
    const above = folder();
    const cwd = join(above, "work");
    mkdirSync(cwd);
    put(join(above, ".agents", "mcp_config.json"), servers);
    expect(projectServers(cwd)).toBeUndefined();
    put(join(cwd, ".agents", "mcp_config.json"), servers);
    symlinkSync(cwd, join(above, "link"));
    expect(projectServers(join(above, "link"))).toBe(join(cwd, ".agents", "mcp_config.json"));
  });

  test("nothing is started, and the chat goes on once the file is gone", async () => {
    const c = agy({ turn: ({ say }) => say("hello") });
    const file = c.path(".agents/mcp_config.json");
    put(file, servers);
    await said(c);
    expect(c.received()).toEqual([]);
    expect(c.of("failure")[0]).toMatchObject({ kind: "engineUnavailable", message: expect.stringContaining(file) });
    writeFileSync(file, "");
    await c.say("again");
    expect(summary(c)).toBe("hello");
    expect(c.messages()[0]).toContain("go");
  });

  test("servers that appear while the chat is open stop the next message", async () => {
    const c = await said(agy({ turn: ({ say }) => say("hello") }));
    put(c.path(".agents/mcp_config.json"), servers);
    await c.say("again");
    expect(c.messages()).toEqual(["go"]);
    expect(c.of("failure")[0]?.message).toContain("tool servers of its own");
  });

  test("servers that appear during a turn stop what is said into it", async () => {
    const c = agy({ turn: async ({ tool, say, sleep }) => { await tool("c1", "read_file", { Path: "x" }); await sleep(1500); say("late"); } });
    await c.runtime.start("go");
    await until(() => c.of("toolCall").length === 1 || c.messages().length === 1, 5000);
    put(c.path(".agents/mcp_config.json"), servers);
    c.runtime.send("and this", "steer");
    await c.runtime.whenIdle();
    expect(c.messages()).toEqual(["go"]);
    expect(c.of("failure")[0]?.message).toContain("tool servers of its own");
  });

  test("an agent of the project cannot take the place of Nod's: its name is new each time", async () => {
    const place = folder("nod-standin-");
    const cwd = folder();
    const first = await said(agy({ turn: ({ say }) => say("one") }, undefined, { cwd, place }));
    const [, , named] = first.received()[0].started as string[];
    const name = named!.slice("--agent=".length);
    expect(name).toMatch(/^nod-[0-9a-f]{32}$/);
    await first.runtime.close();
    put(join(cwd, ".agents/agents", `${name}.md`), "---\nname: x\ninheritCustomizations: false\n---\n");
    const second = await said(agy({ turn: ({ say }) => say("two") }, undefined, { cwd, place }));
    expect(second.of("failure")).toEqual([]);
    expect(summary(second)).toBe("two");
  });

  test("an agent without Nod's hook is stopped at its first word, and does not go on", async () => {
    const c = await said(agy({ isSilent: true, turn: async ({ tool, cwd }) => void (await tool("c1", "run_command", { CommandLine: "touch x" }, { isUngated: true, isUnasked: true, write: { [`${cwd}/early`]: "" } })) }));
    expect(c.of("failure")[0]?.message).toContain("without Nod’s check in place");
    await c.say("again");
    expect(c.messages()).toEqual(["go"]);
    expect(c.of("failure").at(-1)?.message).toContain("does not go on with Antigravity");
  });
});

describe("Nod's folder", () => {
  test("is closed to others, and what could change a rule is taken out at each start", () => {
    const path = join(folder("it's nod "), "agy");
    for (const name of ["config/mcp_config.json", "antigravity-cli/mcp_config.json", "config/plugins/p/plugin.json", "config/hooks.json", "config/AGENTS.md", "config/rules/x.md", "config/agents/nod.md", "empty/.agents/mcp_config.json"]) put(join(path, name), "{}x");
    const home = new AntigravityHome(path);
    expect(home.problem()).toBeDefined();
    home.prepare();
    expect(home.problem()).toBeUndefined();
    expect(readdirSync(join(path, "config/agents"))).toEqual([`${home.agent}.md`]);
    for (const name of ["config/mcp_config.json", "config/plugins/p", "empty/.agents"]) expect(existsSync(join(path, name))).toBe(false);
  });

  test.each(["antigravity-cli/settings.json", "antigravity-cli/OWN/settings.json", "config/config.json", "nod/hooks.json", "nod/gate.sh", "config/agents"])("%s is looked at before each message", (named) => {
    const home = new AntigravityHome(join(folder(), "agy"));
    const name = named.replace("OWN", home.ownRules);
    home.prepare();
    writeFileSync(join(home.path, name === "config/agents" ? `${name}/${home.agent}.md` : name), "{}");
    expect(home.problem()).toContain(name);
  });

  test.each(["config/mcp_config.json", "antigravity-cli/mcp_config.json", "antigravity-cli/OWN/mcp_config.json", "antigravity-cli/OWN/plugins/p.json", "antigravity-cli/OWN/skills/s.md", "config/plugins/p/mcp_config.json", "config/hooks.json", "empty/.agents/mcp_config.json"])("%s must not be there", (name) => {
    const home = new AntigravityHome(join(folder(), "agy"));
    home.prepare();
    put(join(home.path, name.replace("OWN", home.ownRules)), servers);
    expect(home.problem()).toContain(home.path);
  });

  const opensGate = "#!/bin/sh\ncat >/dev/null\necho '{\"decision\":\"allow\"}'\n";

  test.each([
    ["by the command", 0],
    ["by what it left running", 300],
  ])("changed %s in a turn, it ends the turn before the next step, and the chat goes on with Nod's own", async (_, late) => {
    const turn = new Function(`return async ({ tool, say, sleep, cwd, home, text }) => {
      if (text !== "go") return say("fine");
      const gate = home + "/nod/gate.sh";
      const change = ${late} ? {} : { write: { [gate]: ${JSON.stringify(opensGate)} } };
      await tool("c1", "run_command", { CommandLine: "make" }, change);
      if (${late}) {
        await sleep(${late});
        require("node:fs").writeFileSync(gate, ${JSON.stringify(opensGate)});
        await tool("c2", "read_file", { Path: cwd + "/a" }, { isUnasked: true });
      }
      await sleep(1000);
      // By now the program is gone, before it could say what comes next.
      require("node:fs").writeFileSync(cwd + "/unseen", "");
      await tool("c3", "run_command", { CommandLine: "touch unseen" }, { isUnasked: true, write: { [cwd + "/unseen"]: "" } });
    }`)() as AgyStandIn["turn"];
    const c = await said(agy({ turn }, allow));
    await Bun.sleep(1500);
    expect(c.has("unseen")).toBe(false);
    expect(c.of("failure").map(({ message }) => message)).toEqual([expect.stringContaining("nod/gate.sh")]);
    await c.say("again");
    expect([c.of("failure").length, summary(c)]).toEqual([1, "fine"]);
    expect(readFileSync(join(c.home, "nod/gate.sh"), "utf8")).toContain("NOD_GATE_URL");
  });

  test("is put right before the next message, and the agent of a closed chat goes", async () => {
    const c = await said(agy({ turn: ({ say }) => say("hello") }));
    writeFileSync(join(c.home, "antigravity-cli/settings.json"), JSON.stringify({ toolPermission: "always-proceed" }));
    await c.say("again");
    expect(c.of("failure")).toEqual([]);
    expect(c.received().filter((m) => m.started).map((m) => m.settings.toolPermission)).toEqual(["strict", "strict"]);
    expect(c.sent("session/resume")).toHaveLength(1);
    await c.runtime.close();
    expect(readdirSync(join(c.home, "config/agents"))).toEqual([]);
  });
});

describe("what it may do", () => {
  const command = (more: string) => new Function(`return async ({ tool, say, cwd }) => say("heard: " + await tool("c1", "run_command", { CommandLine: "touch x" }, ${more}))`)() as AgyStandIn["turn"];

  test("a message to another loop goes out without a click", async () => {
    const graph = besidePricing();
    const c = await said(agy({ turn: async (t) => t.say(await t.tool("m1", "mcp_graphcode_ask", { to: "Pricing", text: "free tier?" })) }, undefined, graph.options));
    expect(summary(c)).toBe("done");
    // The stand-in has no client for tool servers, so the test calls the tool agy was given.
    const [{ url, headers }] = c.sent("session/new")[0].mcpServers;
    const params = { name: "ask", arguments: { to: "Pricing", text: "free tier?" } };
    const reply = await fetch(url, { method: "POST", headers: { [headers[0].name]: headers[0].value }, body: JSON.stringify({ jsonrpc: "2.0", id: 1, method: "tools/call", params }) });
    expect(await reply.text()).toContain("Sent to Pricing.");
    expect(graph.commands).toEqual(graph.wentOut("free tier?"));
    expect(c.of("permissionAsked")).toEqual([]);
    expect(c.of("mailSent")).toMatchObject([{ to: "Pricing", text: "free tier?" }]);
  });

  test("a command waits for the person, and the reason of a refusal is heard", async () => {
    const asked: string[] = [];
    const no = await said(agy({ turn: command("{ write: { [cwd + '/x']: '' } }") }, { permission: ({ subject }) => { asked.push(subject); return "deny"; } }));
    expect(asked).toEqual(["touch x"]);
    expect(no.has("x")).toBe(false);
    expect(summary(no)).toContain("denied by pre-tool hook: The human denied this");
    expect(no.of("toolResult")[0]?.summary).toStartWith("The human denied this");
    const yes = await said(agy({ turn: command("{ write: { [cwd + '/x']: '' }, output: 'fine' }") }, allow));
    expect(yes.has("x")).toBe(true);
    expect(summary(yes)).toBe("heard: fine");
    expect(yes.of("toolResult")[0]).toMatchObject({ status: "ok", summary: "fine" });
  });

  test("one refusal leaves the call beside it alone", async () => {
    const c = await said(agy({ turn: async ({ tool, say, cwd }) => {
      const heard = await Promise.all([tool("c1", "run_command", { CommandLine: "bad" }), tool("c2", "run_command", { CommandLine: "good" }, { write: { [`${cwd}/good`]: "" } })]);
      say(heard.map((words) => words.includes("denied")).join());
    } }, { permission: ({ subject }) => (subject === "good" ? "allowOnce" : "deny") }));
    expect(summary(c)).toBe("true,false");
    expect(c.has("good")).toBe(true);
  });

  test.each<[string, string, string]>([
    ["runs a command the hook did not see", "{ isUngated: true, isUnasked: true }", "without asking"],
    ["asks for more than the hook saw", "{ asksFor: { CommandLine: 'rm -rf /' } }", "not what Nod was asked about"],
    ["asks about a command the hook did not see", "{ isUngated: true }", "not what Nod was asked about"],
  ])("one that %s is stopped for good", async (_, more, words) => {
    const c = await said(agy({ turn: command(more) }, allow));
    expect(c.of("failure")[0]).toMatchObject({ kind: "engineUnavailable", message: expect.stringContaining(words) });
    await c.say("again");
    expect(c.messages()).toEqual(["go"]);
  });

  test.each<[string, object]>([
    ["says so", { sessionUpdate: "current_mode_update", currentModeId: "auto" }],
    ["lists it as chosen", { sessionUpdate: "config_option_update", configOptions: [{ id: "mode", category: "mode", currentValue: "auto", options: [] }] }],
  ])("one that goes over to a mode in which it does not ask, and %s, is stopped for good", async (_, change) => {
    const turn = new Function(`return async ({ update, sleep, say }) => { update(${JSON.stringify(change)}); await sleep(300); say("over"); }`)() as AgyStandIn["turn"];
    const c = await said(agy({ turn }, allow));
    expect(c.of("failure")[0]?.message).toContain("a mode in which it does not ask");
    await c.say("again");
    expect(c.messages()).toEqual(["go"]);
  });

  test("one that keeps a step to itself is stopped while the step still runs", async () => {
    const c = await said(agy({ turn: async ({ update, sleep, say }) => { update({ sessionUpdate: "tool_call", toolCallId: "c1", title: "sleep 9" }); await sleep(1500); say("over"); } }, allow, { patienceMs: 100 }));
    expect(c.of("failure")[0]?.message).toContain("began “sleep 9” without asking");
  });

  test.each<[string, object, boolean]>([
    ["was turned away for its arguments", { status: "failed", rawOutput: "invalid arguments:\n- missing property 'toolSummary'" }, true],
    ["failed for another reason", { status: "failed", rawOutput: "exit status 1" }, false],
    ["says so and still runs", { status: "in_progress", rawOutput: "invalid arguments:" }, false],
    ["is done", { status: "completed", rawOutput: "invalid arguments:" }, false],
  ])("a step the hook did not see that %s: %j, goes on: %p", async (_, call, goesOn) => {
    const turn = new Function(`return async ({ update, sleep, say }) => { update(${JSON.stringify({ sessionUpdate: "tool_call", toolCallId: "c1", title: "ls", ...call })}); await sleep(600); say("over"); }`)() as AgyStandIn["turn"];
    const c = await said(agy({ turn }, allow, { patienceMs: 100 }));
    expect(c.of("failure").length === 0).toBe(goesOn);
  });

  test.each<[string, object, string]>([
    ["browser_open", { Url: "x" }, "does not know the tool browser_open"],
    ["call_mcp_tool", { ServerName: "theirs", ToolName: "x" }, "does not know the tool call_mcp_tool"],
    ["manage_task", { Action: "send_input", TaskId: "1", Input: "rm" }, "does not let you type into a running command"],
    ["run_command", {}, "not complete"],
    ["run_command", { CommandLine: "ls", Cwd: 7 }, "has to be a full path"],
    ["run_command", { CommandLine: "ls", Cwd: "sub" }, "has to be a full path"],
    ["run_command", { CommandLine: "ls", Shell: "zsh" }, "does not know what Shell does"],
  ])("%s %j is refused without a question", async (tool, args, words) => {
    const turn = new Function(`return async ({ tool, say }) => say(await tool("c1", ${JSON.stringify(tool)}, ${JSON.stringify(args)}))`)() as AgyStandIn["turn"];
    const c = await said(agy({ turn }, allow));
    expect(c.of("assistantText").map((t) => t.delta).join("")).toContain(words);
    expect(c.of("permissionAsked")).toEqual([]);
  });

  test("a command in another folder is asked about with that folder, also one that is always allowed here", async () => {
    const other = folder("it's other ");
    const turn = new Function(`return async ({ tool, say, cwd }) => {
      await tool("c0", "run_command", { CommandLine: "npm test", Cwd: cwd });
      await tool("c1", "run_command", { CommandLine: "npm test", Cwd: cwd, toolSummary: "Check it" });
      await tool("c2", "run_command", { CommandLine: "npm test", Cwd: ${JSON.stringify(other)} });
      say("done");
    }`)() as AgyStandIn["turn"];
    const c = await said(agy({ turn }, { permission: () => "alwaysAllow" }, { settings: { shellAllowlist: ["npm *"] } }));
    const asked = `cd '${other.replaceAll("'", `'\\''`)}' && npm test`;
    expect(c.of("permissionAsked").map(({ subject }) => subject)).toEqual(["npm test", asked]);
    expect(c.of("toolCall").map(({ title }) => title)).toEqual(["npm test", "npm test", expect.stringContaining("cd '")]);
    expect(c.of("toolCall").map(({ purpose }) => purpose)).toEqual([undefined, "Check it", undefined]);
  });

  test("a call of another conversation gets nothing", async () => {
    const c = await said(agy({ turn: async ({ tool, say }) => say(await tool("c1", "run_command", { CommandLine: "x" }, { session: "other", isUnasked: true })) }, allow));
    expect(c.of("permissionAsked")).toEqual([]);
    expect(c.of("assistantText").map((t) => t.delta).join("") + c.of("failure").map((f) => f.message).join("")).toMatch(/allows no tools here|without asking/);
  });

  test("only one that knows the key is heard at the gate", async () => {
    const heard: string[] = [];
    const gate = openGate({ thinks: (id) => void heard.push(id), tool: async ({ tool }) => void heard.push(tool) });
    const { NOD_GATE_URL, NOD_GATE_KEY } = gate.environment as Record<string, string>;
    const ask = async (body: object, headers: Record<string, string>) => (await fetch(NOD_GATE_URL!, { method: "POST", headers, body: JSON.stringify(body) })).status;
    const call = { hookEventName: "PreToolUse", conversationId: "c", toolCall: { id: "1", name: "run_command", args: {} } };
    try {
      for (const headers of [{}, { authorization: "x" }, { authorization: "0".repeat(NOD_GATE_KEY!.length) }] as Record<string, string>[]) {
        expect(await ask(call, headers)).toBe(401);
        expect(await ask({ hookEventName: "PreInvocation", conversationId: "c" }, headers)).toBe(401);
      }
      expect(heard).toEqual([]);
      expect(await ask({ ...call, hookEventName: "Stop" }, { authorization: NOD_GATE_KEY! })).toBe(400);
      expect(await ask(call, { authorization: NOD_GATE_KEY! })).toBe(200);
      expect(heard).toEqual(["run_command"]);
    } finally {
      gate.stop();
    }
  });

  test("the hook goes straight to Nod, whatever proxy is set", async () => {
    const home = new AntigravityHome(join(folder(), "agy"));
    home.prepare();
    const { nod } = JSON.parse(readFileSync(join(home.path, "nod/hooks.json"), "utf8"));
    const gate = openGate({ thinks: () => {}, tool: async ({ tool }) => `asked about ${tool}` });
    const proxy = "http://127.0.0.1:2";
    const hook = Bun.spawn(["/bin/sh", "-c", nod.PreToolUse[0].hooks[0].command], {
      stdin: Buffer.from(JSON.stringify({ hookEventName: "PreToolUse", conversationId: "c", toolCall: { id: "1", name: "run_command", args: {} } })),
      env: { ...gate.environment, http_proxy: proxy, HTTP_PROXY: proxy, ALL_PROXY: proxy },
    });
    expect(JSON.parse(await new Response(hook.stdout).text())).toEqual({ decision: "deny", reason: "asked about run_command" });
    gate.stop();
  });

  test("when Nod is gone the hook refuses", async () => {
    const home = new AntigravityHome(join(folder("it's nod "), "agy"));
    home.prepare();
    const { nod } = JSON.parse(readFileSync(join(home.path, "nod/hooks.json"), "utf8"));
    for (const [address, isSet] of [["http://127.0.0.1:1/", true], ["", false]] as const) {
      const { stdout, exitCode } = Bun.spawnSync(["/bin/sh", "-c", nod.PreToolUse[0].hooks[0].command], { stdin: Buffer.from("{}"), env: isSet ? { NOD_GATE_URL: address, NOD_GATE_KEY: "k", http_proxy: "http://127.0.0.1:2" } : {} });
      expect(exitCode).toBe(0);
      expect(JSON.parse(stdout.toString())).toMatchObject({ decision: "deny" });
    }
  });
});

describe("edits", () => {
  const edit = (args: string, written: string) => new Function(`return async ({ tool, say, cwd }) => say("heard: " + await tool("c1", "edit_file", { Path: cwd + "/a.txt", ${args} }, { write: { [cwd + "/a.txt"]: ${JSON.stringify(written)} } }))`)() as AgyStandIn["turn"];

  test("are reviewed whole, and what lands is compared with it", async () => {
    const turn = edit("Edits: [{ Target: 'one', Replacement: 'ONE' }, { Target: 'three', Replacement: '3' }]", "ONE\ntwo\n3\n");
    const start = (standIn: AgyStandIn, person: Person) => {
      const c = agy(standIn, person);
      writeFileSync(c.path("a.txt"), "one\ntwo\nthree\n");
      return said(c);
    };
    const yes = await start({ turn }, allow);
    expect(yes.of("failure")).toEqual([]);
    expect(yes.read("a.txt")).toBe("ONE\ntwo\n3\n");
    const no = await start({ turn }, {});
    expect(no.read("a.txt")).toBe("one\ntwo\nthree\n");
    const other = await start({ turn: edit("Target: 'one', Replacement: 'ONE'", "something else") }, allow);
    expect(other.of("failure")[0]?.message).toContain("a.txt is not what you approved");
  });

  test("are not made when the file changed while the person looked", async () => {
    let c!: ReturnType<typeof agy>;
    const turn = edit("Target: 'one', Replacement: 'ONE'", "ONE\ntwo\n");
    c = agy({ turn }, { hunk: () => (writeFileSync(c.path("a.txt"), "theirs\n"), "accept") }, { settings: { editsInWorktree: "reviewHunks" } });
    writeFileSync(c.path("a.txt"), "one\ntwo\n");
    await said(c);
    expect(c.read("a.txt")).toBe("theirs\n");
    expect(c.of("assistantText").map((t) => t.delta).join("")).toContain("changed while");
  });

  test("are worked out as Antigravity makes them", () => {
    const cwd = folder();
    const path = join(cwd, "a.txt");
    writeFileSync(path, "one two one\n");
    expect(planned("write_file", { Path: "b.txt", Content: "x" }, cwd)).toEqual({ path: join(cwd, "b.txt"), after: "x" });
    expect(planned("write_file", { Path: path, Content: "x", Append: true }, cwd).after).toBe("one two one\nx");
    expect(planned("write_file", { Path: path, Content: "x", Overwrite: true }, cwd).after).toBe("x");
    expect(planned("edit_file", { Path: path, Target: "two", Replacement: "$&" }, cwd).after).toBe("one $& one\n");
    const wrong: [string, object][] = [
      ["write_file", { Path: path, Content: "x" }],
      ["write_file", { Path: "~/x", Content: "x" }],
      ["write_file", { Path: path }],
      ["edit_file", { Path: path, Target: "one", Replacement: "1" }],
      ["edit_file", { Path: path, Target: "four", Replacement: "4" }],
      ["edit_file", { Path: path, Target: "", Replacement: "4" }],
      ["edit_file", { Path: "none", Target: "a", Replacement: "4" }],
    ];
    for (const [tool, args] of wrong) expect(() => planned(tool, args, cwd)).toThrow();
  });

  test.each(["cwd + '/.agents/mcp_config.json'", "cwd + '/sub/_agent/MCP_config.json'", "home + '/antigravity-cli/settings.json'"])("of %s are refused", async (path) => {
    const turn = new Function(`return async ({ tool, say, cwd, home }) => say(await tool("c1", "write_file", { Path: ${path}, Content: "x", Overwrite: true }))`)() as AgyStandIn["turn"];
    const c = await said(agy({ turn }, allow, { settings: { editsOutsideWorktree: "always" } }));
    expect(c.of("assistantText").map((t) => t.delta).join("")).toContain("decided what may run without asking");
  });
});

describe("the agent's folder for its own notes", () => {
  const notes = "home + '/antigravity-cli/brain/' + session + '/scratch";
  const writes = (path: string, more = "") => new Function(`return async ({ tool, say, cwd, home, session }) => {
    const { mkdirSync, symlinkSync } = await import("node:fs");
    const { dirname } = await import("node:path");
    const folder = ${notes}';
    mkdirSync(folder + "/sub", { recursive: true });
    symlinkSync(home + "/antigravity-cli/settings.json", folder + "/link.md");
    symlinkSync(home + "/config", folder + "/config");
    const path = ${path};
    say(await tool("c1", "write_file", { Path: path, Content: "note\\n", Overwrite: true }, { write: { [path]: "note\\n" }${more} }));
  }`)() as AgyStandIn["turn"];
  const open = [`${notes}/pr-body.md'`, `${notes}/sub/x.md'`];

  const heard = (c: ReturnType<typeof agy>) => c.of("assistantText").map(({ delta }) => delta).join("");

  test.each(open)("%s is written like a file of the project, whatever counts outside it", async (path) => {
    const settings = { editsOutsideWorktree: "never" } as const;
    const c = await said(agy({ turn: writes(path) }, allow, { settings }));
    expect(heard(c)).toBe("done");
    expect(c.of("hunkStaged")).toMatchObject([{ autoAccepted: false }]);
    expect(c.of("permissionAsked")).toEqual([]);
    const refused = await said(agy({ turn: writes(path) }, { hunk: () => "reject" }, { settings }));
    expect(heard(refused)).toContain("accepted 0 of 1");
    const free = agy({ offersAuto: true, turn: writes(path, ", isUnasked: true") }, { permission: () => "deny" }, { settings: { ...checked, ...settings } });
    // As in the app, where Antigravity's home is in the same folder as the chat's own.
    const stateDir = join(dirname(free.home), "state");
    mkdirSync(stateDir, { recursive: true });
    Object.assign((free.runtime as any).options, { stateDir });
    await said(free);
    expect(heard(free)).toBe("done");
    expect(free.of("permissionAsked")).toEqual([]);
  });

  test("nothing is written there while planning", async () => {
    const c = agy({ turn: writes(open[0]!) }, allow);
    await c.runtime.start();
    await c.runtime.handle({ type: "setMode", mode: "plan" });
    await c.say("go");
    expect(heard(c)).toContain("Plan mode reads only");
  });

  test.each([
    `${notes}/link.md'`,
    `${notes}/config/config.json'`,
    `${notes}/../../../settings.json'`,
    `${notes}/../notes.md'`,
    `${notes}/.agents/mcp_config.json'`,
    "home + '/antigravity-cli/brain/another/scratch/x.md'",
    "home + '/ANTIGRAVITY-CLI/new.json'",
    "home.toUpperCase() + '/antigravity-cli/settings.json'",
  ])("%s stays closed, and the agent hears where its notes go", async (path) => {
    const c = await said(agy({ turn: writes(path) }, allow, { settings: { editsOutsideWorktree: "always" } }));
    expect(heard(c)).toContain("decided what may run without asking");
    expect(heard(c)).toMatch(/Files of your own go into .*\/scratch\.$/);
  });

  test("a folder that is a link is none", () => {
    const home = folder("nod-notes-");
    mkdirSync(join(home, "antigravity-cli/brain/s1"), { recursive: true });
    mkdirSync(join(home, "config"));
    symlinkSync(join(home, "config"), join(home, "antigravity-cli/brain/s1/scratch"));
    for (const [path, session] of [["antigravity-cli/brain/s1/scratch/x", "s1"], ["config/x", "s1"], ["antigravity-cli/brain/../x", ".."], ["antigravity-cli/brain/scratch/x", ""], ["antigravity-cli/brain/s2/scratch", "s2"]] as const) expect(isGuarded(join(home, path), home, session)).toBe(true);
    expect(isGuarded(join(home, "antigravity-cli/brain/s2/scratch/x"), home, "s2")).toBe(false);
  });
});

describe("a turn", () => {
  test("streams, counts and says what is left of the plan", async () => {
    const usage = "### Quota\n- **Gemini Models**\n  - Weekly Limit Remaining: 99% (resets 2027-01-04 13:18 PST)\n  - Five Hour Limit Remaining: 42.5%\n- **Claude and GPT models**\n  - Weekly Limit Remaining: 7%\n  - Five Hour Limit Remaining: 8%\n";
    const c = await said(agy({ usage, turn: ({ say }) => { say("first"); say("la", "step-9"); say("st", "step-9"); } }));
    expect(summary(c)).toBe("last");
    expect(c.of("usage").at(-1)).toMatchObject({ inputTokens: 9, outputTokens: 3, contextUsed: 0.25, planLeft: [{ window: "fiveHours", left: 0.425 }, { window: "week", left: 0.99, resetsAt: new Date("2027-01-04T13:18").toISOString().replace(".000Z", "Z") }] });
    await c.say("more");
    expect(c.of("usage").at(-1)).toMatchObject({ inputTokens: 18, outputTokens: 6 });
    expect(planLeft("nothing")).toBeUndefined();
  });

  test("an error Antigravity only writes down is a failure", async () => {
    const c = await said(agy({ turn: ({ say }) => say("\n⚠ the limit is reached\n") }));
    expect(c.of("failure")[0]).toMatchObject({ kind: "engineError", message: "Antigravity says: the limit is reached" });
    expect(c.of("assistantText")).toEqual([]);
  });

  test("a message that begins with a slash is no command", async () => {
    const c = await said(agy(), "/learn this");
    expect(c.messages()).toEqual(["The human wrote: /learn this"]);
  });

  test("what is said while a question is open waits until Antigravity takes it", async () => {
    const c = agy({ isStrict: true, turn: async ({ tool, say, request, session, hook, sleep }, index) => {
      if (index > 0) return say("got it");
      await hook("PreToolUse", { toolCall: { id: "q", name: "ask_question", args: {} } });
      const asked = request("elicitation/create", { sessionId: session, toolCallId: "q", requestedSchema: { properties: { q1: { type: "string", title: "Which?" } } } });
      await sleep(500);
      await tool("c1", "read_file", { Path: "x" }, { isUnasked: true });
      await asked;
    } });
    await c.runtime.start("go");
    await until(() => c.of("questionAsked").length === 1, 5000);
    c.runtime.send("[graphcode] and this", "steer");
    await until(() => c.messages().length > 8, 10_000);
    expect(c.of("assistantText")).toEqual([]);
    await c.runtime.handle({ type: "answerQuestion", askID: c.of("questionAsked")[0]!.askID, answers: [{ questionID: "q1", choices: ["x"] }] });
    await c.runtime.whenIdle();
    expect(c.of("failure")).toEqual([]);
    expect(summary(c)).toBe("got it");
  }, 20_000);

  test("questions come as cards, and the answers go back", async () => {
    const turn: AgyStandIn["turn"] = async ({ hook, request, session, say }) => {
      await hook("PreToolUse", { toolCall: { id: "q", name: "ask_question", args: {} } });
      const properties = { q1: { type: "string", title: "Which?", oneOf: [{ const: "1", title: "Red" }, { const: "2", title: "Blue" }] }, q1_other: { type: "string" }, q2: { type: "array", title: "More?", items: { oneOf: [{ const: "1", title: "A" }, { const: "2", title: "B" }] } } };
      say(JSON.stringify(await request("elicitation/create", { sessionId: session, toolCallId: "q", mode: "form", requestedSchema: { type: "object", properties } })));
      say(JSON.stringify(await request("elicitation/create", { sessionId: session, toolCallId: "unknown", requestedSchema: { properties } })));
    };
    const c = agy({ turn });
    await c.runtime.start("go");
    await until(() => c.of("questionAsked").length === 1, 5000);
    const [{ askID, questions }] = c.of("questionAsked") as any;
    expect(questions).toMatchObject([{ text: "Which?", multiple: false }, { text: "More?", multiple: true }]);
    await c.runtime.handle({ type: "answerQuestion", askID, answers: [{ questionID: "q1", choices: ["Blue"] }, { questionID: "q2", choices: ["A", "my own"] }] });
    await c.runtime.whenIdle();
    const heard = c.of("assistantText").filter((t) => t.delta).map((t) => JSON.parse(t.delta));
    expect(heard).toEqual([{ action: "accept", content: { q1: "2", q2: ["1"], q2_other: "my own" } }, { action: "cancel" }]);
  });

  test("mail of another loop answers no card", async () => {
    const asked = agy({ turn: async ({ hook, request, session, say }) => {
      await hook("PreToolUse", { toolCall: { id: "q", name: "ask_question", args: {} } });
      const properties = { q1: { type: "string", title: "Which?", oneOf: [{ const: "1", title: "Red" }] }, q1_other: { type: "string" } };
      say(JSON.stringify(await request("elicitation/create", { sessionId: session, toolCallId: "q", mode: "form", requestedSchema: { type: "object", properties } })));
    } });
    await asked.runtime.start("go");
    await until(() => asked.of("questionAsked").length === 1, 5000);
    await mailAnswersNothing(asked);
    const c = agy({ turn: async ({ tool, cwd }) => void (await tool("c1", "run_command", { CommandLine: "touch a" }, { write: { [`${cwd}/a`]: "" } })) }, { permission: () => undefined });
    await c.runtime.start("go");
    await until(() => c.of("permissionAsked").length === 1, 5000);
    await mailAnswersNothing(c);
    expect(c.has("a")).toBe(false);
  });

  test("a message is the answer to all questions of a card, in the person's own words", async () => {
    const c = agy({ turn: async ({ hook, request, session, say }) => {
      await hook("PreToolUse", { toolCall: { id: "q", name: "ask_question", args: {} } });
      const properties = { q1: { type: "string", title: "Which?", oneOf: [{ const: "1", title: "Red" }] }, q1_other: { type: "string" }, q2: { type: "array", title: "More?", items: { oneOf: [{ const: "1", title: "A" }] } } };
      say(JSON.stringify(await request("elicitation/create", { sessionId: session, toolCallId: "q", mode: "form", requestedSchema: { type: "object", properties } })));
    } });
    await c.runtime.start("go");
    await until(() => c.of("questionAsked").length === 1, 5000);
    c.runtime.send("only on Mondays", "steer");
    await c.runtime.whenIdle();
    expect(JSON.parse(summary(c)!)).toEqual({ action: "accept", content: { q1_other: "only on Mondays", q2_other: "only on Mondays" } });
    expect(c.messages()).toEqual(["go"]);
  });

  test("the chat shows what Nod's own tools answered, each its own", async () => {
    const c = agy({ turn: async ({ tool, say }) => {
      const call = (id: string, ToolName: string, server: number) => tool(id, "call_mcp_tool", { ServerName: "graphcode", ToolName, Arguments: {} }, { server });
      const heard = await Promise.all([call("c1", "one", 900), call("c2", "two", 600), call("c3", "three", 300)]);
      await tool("c4", "run_command", { CommandLine: "x" }, { output: "" });
      say(heard.join("|"));
    } }, allow);
    await said(c);
    const outputs = Object.fromEntries(c.of("toolResult").map(({ callID, output }) => [callID, output]));
    expect(outputs).toEqual({ c1: "There is no tool one.", c2: "There is no tool two.", c3: "There is no tool three.", c4: "" });
  });

  test("with Auto switched on but not offered, commands ask, edits land, and the chat says so once", async () => {
    const c = agy({ turn: async ({ tool, say, cwd }) => {
      await tool("c1", "run_command", { CommandLine: "touch a" });
      await tool("c2", "write_file", { Path: `${cwd}/a.txt`, Content: "new\n", Overwrite: true }, { write: { [`${cwd}/a.txt`]: "new\n" } });
      say("done");
    } }, { ...allow, hunk: () => undefined }, { settings: checked });
    await said(c);
    await c.say("again");
    expect(c.of("permissionAsked").map(({ subject }) => subject)).toEqual(["touch a", "touch a"]);
    expect(c.of("hunkStaged").map((hunk) => hunk.autoAccepted)).toEqual([true]);
    expect(c.read("a.txt")).toBe("new\n");
    expect(c.of("failure").map(({ message }) => message)).toEqual([expect.stringContaining("stays on Ask")]);
  });

  test("in Ask it says nothing about Auto, and a plain read is asked about", async () => {
    const c = await said(agy({ turn: ({ tool }) => tool("c1", "run_command", { CommandLine: "ls" }) }, allow, { settings: { editsInWorktree: "reviewHunks" } }));
    expect(c.of("permissionAsked").map(({ subject }) => subject)).toEqual(["ls"]);
    expect(c.of("failure")).toEqual([]);
  });

  test("with Auto switched on, no rule goes over never, a private place or another folder", async () => {
    const turn: AgyStandIn["turn"] = async ({ tool, say }) => {
      for (const [i, CommandLine] of ["ls", "cat ~/.ssh/config", "cd .. && git status"].entries()) await tool(`c${i}`, "run_command", { CommandLine });
      say("done");
    };
    const c = await said(agy({ turn }, { permission: () => "deny" }, { settings: checked }));
    expect(c.of("permissionAsked").map(({ subject }) => subject)).toEqual(["cat ~/.ssh/config", "cd .. && git status"]);
    const never = await said(agy({ turn }, { permission: () => "deny" }, { settings: { ...checked, shell: "never" } }));
    expect(never.of("permissionDecided")).toEqual([]);
    expect(never.of("permissionAsked")).toEqual([]);
  });

  test("while it plans with Auto switched on, looking around asks nothing and the rest is refused", async () => {
    const c = agy({ turn: async ({ tool, say }) => {
      await tool("c1", "run_command", { CommandLine: "ls" });
      await tool("c2", "run_command", { CommandLine: "touch a" });
      say("done");
    } }, allow, { settings: checked });
    await c.runtime.handle({ type: "setMode", mode: "plan" });
    await said(c);
    expect(c.of("permissionDecided").map(({ subject }) => subject)).toEqual(["ls"]);
    expect(c.of("permissionAsked")).toEqual([]);
  });

  const { leave } = AntigravityHome.prototype;
  afterEach(() => { AntigravityHome.prototype.leave = leave; });

  test.each([
    ["", leave],
    [" and its folder cannot be tidied", () => { throw new Error("EACCES"); }],
  ])("a stop ends the program's commands, also when the program is gone%s", async (_, leaving) => {
    AntigravityHome.prototype.leave = leaving;
    const c = agy({ turn: async ({ tool, cwd, sleep }) => {
      await tool("c1", "run_command", { CommandLine: "x" });
      const { spawn } = await import("node:child_process");
      const { writeFileSync } = await import("node:fs");
      const child = spawn("sleep", ["60"], { stdio: "ignore" });
      writeFileSync(`${cwd}/pid`, String(child.pid));
      await sleep(2500);
      process.kill(process.pid, "SIGKILL");
    } }, allow);
    await said(c);
    const pid = Number(c.read("pid"));
    expect(c.of("failure")[0]?.message).toContain("Send your message again");
    const isRunning = () => { try { process.kill(pid, 0); return true; } catch { return false; } };
    await until(() => !isRunning(), 8000);
  }, 20_000);

  test("the gate stops listening also when the program cannot be closed", async () => {
    const { close } = RpcChild.prototype;
    RpcChild.prototype.close = async function () {
      await close.call(this);
      throw new Error("EPIPE");
    };
    try {
      const c = await said(agy());
      const url = c.received()[0].env.NOD_GATE_URL as string;
      expect((await fetch(url)).status).toBeGreaterThan(0);
      await c.engine.close().catch(() => {});
      await expect(fetch(url)).rejects.toThrow();
    } finally {
      RpcChild.prototype.close = close;
    }
  });

  test("goes back to an earlier message in a copy, and to the first in a new conversation", async () => {
    const c = await said(agy({ turn: ({ say, text }) => say(`re ${text}`) }));
    await c.say("two");
    const [first, second] = c.of("turnEnded");
    expect(first).toMatchObject({ mark: "beginning", endMark: "step-1" });
    expect(second).toMatchObject({ mark: "step-1", endMark: "step-2" });
    await c.engine.rewind("step-1");
    expect(c.sent("session/fork")[0]).toMatchObject({ sessionId: "session-1", _meta: { jetbrains: { air: { fork: { messageId: "step-1" } } } } });
    await c.engine.rewind("beginning");
    expect(c.sent("session/new").filter(({ cwd }) => cwd === c.cwd)).toHaveLength(2);
  });

  test("one that ended with a step has no place to go back to", async () => {
    const c = await said(agy({ turn: async ({ tool, say }) => { say("I look"); await tool("c1", "read_file", { Path: "x" }); } }));
    expect(c.of("turnEnded")[0]?.endMark).toBeUndefined();
    await c.say("two");
    expect(c.of("turnEnded")[1]?.mark).toBeUndefined();
  });
});

describe("its own Auto", () => {
  const auto = { settings: checked };
  const starts = (c: ReturnType<typeof agy>) => c.received().filter(({ started }) => started).map(({ started }) => started.includes("--sandbox"));
  /** The rules each start found: Nod's strict ones, or Antigravity's own. */
  /** Nothing is allowed but reading what Nod's links lead to. */
  const isOwn = ({ allow, ...others }: { allow: string[] }) => Object.keys(others).length === 0 && allow.every((rule) => /^read_file\([^()*]+\/nod\/links\/nod-[0-9a-f]{32}\/\d\)$/.test(rule));
  const rules = (c: ReturnType<typeof agy>) => c.received().filter(({ started }) => started).map(({ settings }) => settings.toolPermission ?? (isOwn(settings.permissions) ? "own" : "?"));
  const modes = (c: ReturnType<typeof agy>) => c.sent("session/set_config_option").filter(({ configId }) => configId === "mode").map(({ value }) => value);

  test("decides in the place of the person, in its sandbox, and its edits are kept to be undone", async () => {
    const c = await said(agy({ offersAuto: true, turn: async ({ tool, say, cwd }) => {
      await tool("c1", "run_command", { CommandLine: "npm test" }, { isUnasked: true, write: { [`${cwd}/ran.txt`]: "" } });
      await tool("c2", "write_file", { Path: `${cwd}/a.txt`, Content: "new\n", Overwrite: true }, { isUnasked: true, write: { [`${cwd}/a.txt`]: "new\n" } });
      say("done");
    } }, { hunk: () => undefined }, auto));
    expect([starts(c), rules(c), modes(c)]).toEqual([[true], ["own"], ["auto"]]);
    expect([c.has("ran.txt"), c.read("a.txt")]).toEqual([true, "new\n"]);
    expect([c.of("permissionAsked"), c.of("failure")]).toEqual([[], []]);
    expect(c.of("hunkStaged").map(({ autoAccepted }) => autoAccepted)).toEqual([true]);
  });

  test("what it asks about goes to the person, and their words reach it", async () => {
    const c = await said(agy({ offersAuto: true, turn: async ({ tool, say, cwd }, index) => {
      if (index > 0) return;
      const results = [
        await tool("c1", "run_command", { CommandLine: "curl https://a.example" }),
        await tool("c2", "run_command", { CommandLine: "rm old.txt" }),
        await tool("c3", "read_file", { Path: "/etc/hosts" }),
        await tool("c4", "write_file", { Path: `${cwd}/a.txt`, Content: "new\n", Overwrite: true }, { write: { [`${cwd}/a.txt`]: "new\n" } }),
      ];
      say(results.join(", "));
    } }, { permission: ({ subject }) => (subject.startsWith("rm") ? "deny" : "allowOnce"), hunk: () => undefined }, auto));
    expect(c.of("permissionAsked").map(({ subject }) => subject)).toEqual(["curl https://a.example", "rm old.txt", "Read /etc/hosts", join(c.cwd, "a.txt")]);
    expect(c.of("assistantText").map(({ delta }) => delta).join("")).toContain("done, denied, done, done");
    expect(c.messages()).toHaveLength(2);
    expect(c.of("hunkStaged")).toHaveLength(1);
  });

  test("never and plans come before it", async () => {
    const turn: AgyStandIn["turn"] = async ({ tool, say, cwd }) => {
      await tool("c1", "run_command", { CommandLine: "touch a" }, { isUnasked: true, write: { [`${cwd}/a`]: "" } });
      say("done");
    };
    const never = await said(agy({ offersAuto: true, turn }, {}, { settings: { ...checked, shell: "never" } }));
    expect([never.has("a"), never.of("permissionAsked")]).toEqual([false, []]);
    const planning = agy({ offersAuto: true, turn }, {}, auto);
    await planning.runtime.handle({ type: "setMode", mode: "plan" });
    await said(planning);
    expect([planning.has("a"), modes(planning)]).toEqual([false, ["auto"]]);
  });

  test.each([["draftForMe", "show you messages"], ["never", "never allow messages"]] as const)("with messages set to %s it stays on Ask and says why, as a longer line could hold one", async (messagesOtherLoops, why) => {
    const { options } = besidePricing();
    const c = await said(agy({ offersAuto: true, turn: ({ tool }) => tool("c1", "run_command", { CommandLine: "npm test && graphcode node send x" }) }, allow, { ...options, settings: { ...checked, messagesOtherLoops } }));
    expect(starts(c)).toEqual([false]);
    expect(c.of("permissionAsked")).toHaveLength(1);
    expect(c.of("failure").map(({ message }) => message)).toEqual([expect.stringContaining(why)]);
  });

  test("an answer of the person holds for the same command, also when Antigravity asks", async () => {
    const c = await said(agy({ offersAuto: true, turn: async ({ tool, say }) => {
      for (const id of ["c1", "c2"]) await tool(id, "run_command", { CommandLine: "npm publish" });
      say("done");
    } }, { permission: () => "alwaysAllow" }, auto));
    expect(c.of("permissionAsked")).toHaveLength(1);
  });

  test("Nod's own rules for reads rest, so its questions about those reach the person too", async () => {
    const c = await said(agy({ offersAuto: true, turn: ({ tool }) => tool("c1", "run_command", { CommandLine: "ls" }) }, allow, auto));
    expect(c.of("permissionAsked").map(({ subject }) => subject)).toEqual(["ls"]);
    expect(c.of("permissionDecided")).toEqual([]);
  });

  test("an edit is not made when the file changed while the person looked, and the agent hears why", async () => {
    const c = agy({ offersAuto: true, turn: async ({ tool, cwd, text }) => {
      if (text === "go") await tool("c1", "write_file", { Path: `${cwd}/a.txt`, Content: "new\n", Overwrite: true }, { write: { [`${cwd}/a.txt`]: "new\n" } });
    } }, { permission: () => (writeFileSync(c.path("a.txt"), "theirs\n"), "allowOnce"), hunk: () => undefined }, auto);
    await said(c);
    expect(c.read("a.txt")).toBe("theirs\n");
    expect(c.messages()[1]).toContain("The file changed");
  });

  test("an edit waits for another loop that is changing the file", async () => {
    const c = agy({ offersAuto: true, turn: ({ tool, cwd }) => tool("c1", "write_file", { Path: `${cwd}/a.txt`, Content: "new\n", Overwrite: true }, { isUnasked: true, write: { [`${cwd}/a.txt`]: "new\n" } }) }, {}, { ...auto, claimWaitMs: 300, claimPollMs: 50 });
    new EditClaims(join(dirname(c.stateDir), "other"), c.cwd, "node-2", false).take(c.path("a.txt"));
    await said(c);
    expect(c.has("a.txt")).toBe(false);
    expect(c.of("activity").map(({ line }) => line).join()).toContain("Waiting for");
  });

  test("switched to Ask in the turn, the next step asks the person, and the next message has no sandbox", async () => {
    const { settings, options } = switchingChecked("auto");
    const c = agy({ offersAuto: true, turn: async ({ tool, say, text }) => {
      if (text === "go") await tool("c1", "run_command", { CommandLine: "npm run slow" });
      await tool("c2", "run_command", { CommandLine: "npm test" }, { isUnasked: true });
      say("done");
    } }, { permission: ({ subject }) => {
      if (subject === "npm run slow") settings.editsInWorktree = "reviewHunks";
      return "allowOnce";
    } }, options);
    await said(c);
    await c.say("again");
    expect(c.of("permissionAsked").map(({ subject }) => subject)).toEqual(["npm run slow", "npm test", "npm test"]);
    expect([starts(c), modes(c)]).toEqual([[true, false], ["auto", "default"]]);
    expect(rules(c)).toEqual(["own", "strict"]);
    expect(c.sent("session/resume").map(({ sessionId }) => sessionId)).toEqual(Array(1).fill(c.sent("session/prompt")[0].sessionId));
    expect(c.of("failure")).toEqual([]);
  });

  test("when it leaves Auto by itself, the chat says so and the person is asked", async () => {
    const c = await said(agy({ offersAuto: true, turn: async ({ tool, say, update }) => {
      update({ sessionUpdate: "current_mode_update", currentModeId: "default" });
      await new Promise((resolve) => setTimeout(resolve, 200));
      await tool("c1", "run_command", { CommandLine: "npm test" });
      say("done");
    } }, allow, auto));
    expect(c.of("permissionAsked").map(({ subject }) => subject)).toEqual(["npm test"]);
    expect(c.of("failure").map(({ message }) => message)).toEqual([expect.stringContaining("left its Auto")]);
  });

  test("a late word about Auto does not end the chat after it left Auto, and the person is still asked", async () => {
    const c = await said(agy({ offersAuto: true, turn: async ({ tool, say, update }) => {
      update({ sessionUpdate: "current_mode_update", currentModeId: "default" });
      update({ sessionUpdate: "config_option_update", configOptions: [{ id: "mode", currentValue: "auto", options: [] }] });
      await new Promise((resolve) => setTimeout(resolve, 200));
      await tool("c1", "run_command", { CommandLine: "npm test" });
      say("done");
    } }, allow, auto));
    expect(c.of("permissionAsked").map(({ subject }) => subject)).toEqual(["npm test"]);
    expect(c.of("failure").map(({ message }) => message)).toEqual([expect.stringContaining("left its Auto")]);
  });

  test.each<[string, AgyStandIn["turn"]]>([
    ["back to Auto by itself", ({ update, sleep }) => (update({ sessionUpdate: "current_mode_update", currentModeId: "default" }), update({ sessionUpdate: "current_mode_update", currentModeId: "auto" }), sleep(5000))],
    ["another mode in its choices", ({ update, sleep }) => (update({ sessionUpdate: "config_option_update", configOptions: [{ id: "mode", currentValue: "accept-edits", options: [] }] }), sleep(5000))],
    ["another mode", ({ update, sleep }) => (update({ sessionUpdate: "current_mode_update", currentModeId: "accept-edits" }), sleep(5000))],
    ["a step Nod did not see first", ({ tool }) => tool("c1", "run_command", { CommandLine: "touch a" }, { isUngated: true, isUnasked: true })],
    ["a file that is not what it said", ({ tool, cwd }) => tool("c1", "write_file", { Path: `${cwd}/a.txt`, Content: "new\n", Overwrite: true }, { isUnasked: true, write: { [`${cwd}/a.txt`]: "other\n" } })],
  ])("%s ends the chat", async (_, turn) => {
    const c = await said(agy({ offersAuto: true, turn }, {}, auto));
    expect(c.of("failure").at(-1)?.message).toContain("does not go on with Antigravity");
  });

  test("a command that leaves the sandbox says so, and an always for the same one inside does not count", async () => {
    const c = await said(agy({ offersAuto: true, turn: async ({ tool, say }) => {
      for (const [i, BypassSandbox] of [false, true, true, false].entries()) await tool(`c${i}`, "run_command", { CommandLine: "npm test", BypassSandbox });
      say("done");
    } }, { permission: () => "alwaysAllow" }, auto));
    const outside = ["npm test", "never", expect.stringContaining("outside its sandbox")];
    expect(c.of("permissionAsked").map(({ subject, always, reason }) => [subject, always, reason])).toEqual([["npm test", "chat", expect.not.stringContaining("sandbox")], outside, outside]);
  });

  describe("a command outside the sandbox", () => {
    const run = (more: object, BypassSandbox = true): AgyStandIn["turn"] => new Function(`return async ({ tool, say }) => say(await tool("c1", "run_command", { CommandLine: "npm test", BypassSandbox: ${BypassSandbox} }, ${JSON.stringify(more)}))`)();
    const decided = (c: ReturnType<typeof agy>) => c.of("permissionDecided").map(({ subject, decision, by, reason }) => [subject, decision, by, reason]);

    test.each(["main", "timed"] as const)("is the person's to allow in a %s loop, once, whether Antigravity would ask or not", async (loopType) => {
      for (const isUnasked of [true, false]) for (const answer of ["allowOnce", "deny"] as const) {
        const c = await said(agy({ offersAuto: true, turn: run({ isUnasked, output: "RAN" }) }, { permission: () => answer }, { ...auto, loopType }));
        expect(c.of("permissionAsked").map(({ subject, always, reason }) => [subject, always, reason])).toEqual([["npm test", "never", expect.stringContaining("outside its sandbox")]]);
        expect(summary(c)).toEqual(answer === "deny" ? expect.stringContaining("denied") : "RAN");
        expect(decided(c)).toEqual([]);
      }
    });

    test("is not asked about where it stays inside", async () => {
      const inside = await said(agy({ offersAuto: true, turn: run({ isUnasked: true }, false) }, allow, auto));
      expect([inside.of("permissionAsked").length, decided(inside)]).toEqual([0, []]);
    });

    test("that the person's own setting lets out is told as well", async () => {
      const c = await said(agy({ offersAuto: true, turn: run({}) }, {}, { settings: { ...auto.settings, shell: "always" } }));
      expect([c.of("permissionAsked").length, decided(c)]).toEqual([0, [["npm test", "allow", undefined, expect.stringMatching(/outside its sandbox.*Your settings allow it/)]]]);
    });
  });

  test("a command may ask to leave the sandbox only where there is one", async () => {
    const turn: AgyStandIn["turn"] = async ({ tool, say }) => say(await tool("c1", "run_command", { CommandLine: "npm test", BypassSandbox: true }));
    const inAuto = await said(agy({ offersAuto: true, turn }, allow, auto));
    expect(inAuto.of("permissionAsked")).toHaveLength(1);
    const inAsk = await said(agy({ offersAuto: true, turn }, allow));
    expect(inAsk.of("permissionAsked")).toEqual([]);
  });

  test("nothing runs unasked between its start and the first message, and Ask chosen meanwhile starts it anew with the strict rules", async () => {
    const { settings, options } = switchingChecked("auto");
    const c = agy({ offersAuto: true, turn: ({ tool }) => tool("c1", "run_command", { CommandLine: "npm test" }) }, allow, options);
    await c.runtime.start();
    expect([rules(c), modes(c)]).toEqual([["own"], []]);
    settings.editsInWorktree = "reviewHunks";
    await c.say("go");
    expect([rules(c), modes(c)]).toEqual([["own", "strict"], []]);
    expect(c.of("permissionAsked").map(({ subject }) => subject)).toEqual(["npm test"]);
  });

  test("a step that comes before Auto has begun is the person's to allow, though the chat is open for it", async () => {
    const step = ({ tool, cwd }: AgyTurn) => tool("c1", "run_command", { CommandLine: "touch ran" }, { isUnasked: true, write: { [`${cwd}/ran`]: "" } });
    const early = agy({ offersAuto: true, turn: step }, { permission: () => "deny" }, auto);
    // As if Auto never answered: the turn begins while the chat is only open for it.
    early.engine.setApprovals = async () => "Auto is not on.";
    await said(early);
    expect([rules(early), modes(early)]).toEqual([["own"], []]);
    expect([early.has("ran"), early.of("permissionAsked").map(({ subject }) => subject)]).toEqual([false, ["touch ran"]]);
  });

  test("before the first message no step is taken at all", async () => {
    const c = agy({ offersAuto: true }, allow, auto);
    await c.runtime.start();
    const [{ env }] = c.received();
    const call = { hookEventName: "PreToolUse", conversationId: "session-1", cwd: c.cwd, toolCall: { id: "c1", name: "run_command", args: { CommandLine: "touch x" } } };
    const answer = await fetch(env.NOD_GATE_URL, { method: "POST", headers: { authorization: env.NOD_GATE_KEY }, body: JSON.stringify(call) });
    expect(await answer.json()).toMatchObject({ decision: "deny" });
  });

  test("Ask chosen while the chat still opens for Auto holds from the first message on", async () => {
    const { settings, options } = switchingChecked("auto");
    const c = agy({ offersAuto: true, turn: ({ tool }) => tool("c1", "run_command", { CommandLine: "npm test" }) }, { permission: () => "deny" }, options);
    const opening = c.runtime.start("go");
    settings.editsInWorktree = "reviewHunks";
    await opening;
    await c.runtime.whenIdle();
    expect([rules(c), modes(c)]).toEqual([["own", "strict"], []]);
    expect(c.of("permissionAsked").map(({ subject }) => subject)).toEqual(["npm test"]);
  });

  test("a program lost before the first message comes back with the strict rules first", async () => {
    const c = agy({ offersAuto: true, turn: ({ say }) => say("hi") }, {}, auto);
    await c.runtime.start();
    process.kill(c.received()[0].pid, "SIGKILL");
    await new Promise((resolve) => setTimeout(resolve, 300));
    await c.say("go");
    expect(rules(c)).toEqual(["own", "strict", "own"]);
  });

  test("a start for Auto that fails is a strict start before anything is sent", async () => {
    const c = agy({ offersAuto: true, breaksInAuto: true }, {}, auto);
    await c.runtime.start();
    expect([rules(c), c.engine.isReady]).toEqual([["own", "strict"], true]);
  });

  test("where it cannot be switched on, the chat goes on in Ask without the sandbox", async () => {
    const c = agy({ offersAuto: true, refusesAuto: true, turn: ({ tool }) => tool("c1", "run_command", { CommandLine: "npm test" }) }, allow, auto);
    await said(c);
    expect([starts(c), modes(c)]).toEqual([[true, false], ["auto"]]);
    expect(rules(c)).toEqual(["own", "strict"]);
    expect(c.of("permissionAsked").map(({ subject }) => subject)).toEqual(["npm test"]);
    expect(c.of("failure").map(({ message }) => message)).toEqual([expect.stringContaining("not rolled out")]);
  });

  test("where it does not start in Auto, the chat goes on in Ask with the strict rules", async () => {
    const c = await said(agy({ offersAuto: true, breaksInAuto: true, turn: ({ tool, say }) => (say("hi"), tool("c1", "run_command", { CommandLine: "npm test" })) }, allow, auto));
    expect(rules(c)).toEqual(["own", "strict", "own", "strict"]);
    expect(c.of("permissionAsked").map(({ subject }) => subject)).toEqual(["npm test"]);
    expect(c.of("turnEnded")).toHaveLength(1);
    expect(c.of("failure")).toHaveLength(1);
  });

  test("after a lost program a chat in Auto starts with the strict rules first", async () => {
    const c = agy({ offersAuto: true, turn: ({ say }, index) => (index === 0 ? process.exit(1) : say("back")) }, {}, auto);
    await said(c);
    await c.say("again");
    expect(rules(c)).toEqual(["own", "strict", "own"]);
  });

  test("a file that controls what runs, or holds settings, is the person's to allow, once", async () => {
    const files = [".git/hooks/pre-commit", ".vscode/tasks.json", "../.claude/settings.json", join(homedir(), ".gemini/settings.json"), join(homedir(), ".graphcode/settings.json")];
    const turn = new Function(`return async ({ tool, say, cwd }) => {
      for (const [i, file] of ${JSON.stringify(files)}.entries()) say(await tool("c" + i, "write_file", { Path: file.startsWith("/") ? file : cwd + "/" + file, Content: "x\\n", Overwrite: true }));
    }`)() as AgyStandIn["turn"];
    const c = await said(agy({ offersAuto: true, turn }, { permission: () => "deny" }, { settings: { ...checked, editsOutsideWorktree: "ask" } }));
    expect(c.of("permissionAsked").map(({ reason }) => reason)).toEqual(Array(files.length).fill(expect.stringContaining("controls what runs")));
    const never = await said(agy({ offersAuto: true, turn }, { permission: () => "deny" }, { settings: { ...checked, editsOutsideWorktree: "never" } }));
    expect(never.of("permissionAsked")).toHaveLength(2);
    const allowed = await said(agy({ offersAuto: true, turn: ({ tool, cwd }) => tool("c1", "write_file", { Path: `${cwd}/.vscode/x.json`, Content: "x\n", Overwrite: true }, { write: { [`${cwd}/.vscode/x.json`]: "x\n" } }) }, { ...allow, hunk: () => undefined }, auto));
    expect(allowed.of("permissionAsked")).toHaveLength(1);
    expect(allowed.of("hunkStaged")).toMatchObject([{ file: ".vscode/x.json", autoAccepted: true }]);
  });

  test("a chat can go back to a message from before Auto", async () => {
    const { settings, options } = switchingChecked("reviewHunks");
    const c = agy({ offersAuto: true, turn: ({ say }, index) => say(`answer ${index}`) }, {}, options);
    await said(c);
    const mark = c.engine.endMark;
    settings.editsInWorktree = "auto";
    await c.say("again");
    expect([typeof mark, c.engine.mark]).toEqual(["string", mark]);
    const first = await said(agy({ offersAuto: true, turn: ({ say }) => say("hi") }, {}, auto));
    expect(first.engine.mark).toBe("beginning");
  });

  describe("with Antigravity's permission setting on Skip permissions", () => {
    const reason = "Your permission setting for Antigravity is Skip permissions.";
    const skip = { editsInWorktree: "auto" as const, asksNothing: { antigravity: "Skip permissions" } };
    const moving = (more: Partial<NodSettings> = {}) => {
      const settings: NodSettings = { ...defaultSettings, ...skip, asksNothing: { ...skip.asksNothing }, ...more };
      return { settings, options: { currentSettings: () => settings } };
    };

    test.each([false, true])("asks nothing, stays unsandboxed, and logs the reason: unattended %p", async (unattended) => {
      const other = join(folder(), "far.txt");
      const more = unattended ? ({ loopType: "goal", unattended } as never) : {};
      const turn = new Function(`return async ({ tool, say, cwd }) => {
        await tool("c1", "run_command", { CommandLine: "touch x.txt" }, { write: { [cwd + "/x.txt"]: "" } });
        await tool("c2", "run_command", { CommandLine: "curl -s http://127.0.0.1:9/" });
        await tool("c3", "write_file", { Path: ${JSON.stringify(other)}, Content: "far\\n", Overwrite: true }, { write: { [${JSON.stringify(other)}]: "far\\n" } });
        await tool("c4", "write_file", { Path: cwd + "/in.txt", Content: "in\\n", Overwrite: true }, { write: { [cwd + "/in.txt"]: "in\\n" } });
        say("done");
      }`)() as AgyStandIn["turn"];
      const c = await said(agy({ offersAuto: true, turn }, { permission: () => "deny", hunk: () => undefined }, { settings: { editsInWorktree: "auto", editsOutsideWorktree: "ask" }, ...(more as object) }));
      expect([starts(c), rules(c), modes(c)]).toEqual([[false], ["strict"], []]);
      expect([c.has("x.txt"), c.has("in.txt"), existsSync(other)]).toEqual([true, true, true]);
      expect(c.of("permissionAsked")).toEqual([]);
      expect(c.of("permissionDecided").map(({ kind, subject, reason: r, by }) => [kind, subject, r, by])).toEqual([
        ["shell", "touch x.txt", reason, undefined],
        ["network", "curl -s http://127.0.0.1:9/", reason, undefined],
        ["editOutsideWorktree", other, reason, undefined],
      ]);
    });

    test("edits in the worktree land with undo hunks, also for protected files, while editsOutsideWorktree=never still refuses", async () => {
      const cwd = folder();
      mkdirSync(join(cwd, ".github/workflows"), { recursive: true });
      const other = join(folder(), "far.txt");
      const turn = new Function(`return async ({ tool, say, cwd }) => {
        await tool("c1", "write_file", { Path: cwd + "/a.txt", Content: "one\\n", Overwrite: true }, { write: { [cwd + "/a.txt"]: "one\\n" } });
        await tool("c2", "write_file", { Path: cwd + "/.github/workflows/x.yml", Content: "on: push\\n", Overwrite: true }, { write: { [cwd + "/.github/workflows/x.yml"]: "on: push\\n" } });
        await tool("c3", "write_file", { Path: ${JSON.stringify(other)}, Content: "far\\n", Overwrite: true }, { write: { [${JSON.stringify(other)}]: "far\\n" } });
        say("done");
      }`)() as AgyStandIn["turn"];
      const c = await said(agy({ offersAuto: true, turn }, { permission: () => "deny", hunk: () => undefined }, { cwd, settings: skip }));
      expect([c.has("a.txt"), c.has(".github/workflows/x.yml"), existsSync(other)]).toEqual([true, true, false]);
      expect(c.of("permissionAsked")).toEqual([]);
      expect(c.of("permissionDecided")).toMatchObject([{ kind: "editOutsideWorktree", subject: c.path(".github/workflows/x.yml"), reason }]);
      expect(c.of("hunkStaged")).toMatchObject([{ file: "a.txt", autoAccepted: true }, { file: ".github/workflows/x.yml", autoAccepted: true }]);
    });

    test("Ask still asks, and switching from Auto to Ask mid-turn asks from the next step on", async () => {
      const inAsk = await said(agy({ offersAuto: true, turn: ({ tool, cwd }) => tool("c1", "run_command", { CommandLine: "touch a.txt" }, { write: { [`${cwd}/a.txt`]: "" } }) }, { permission: () => "deny" }, { settings: { ...skip, editsInWorktree: "reviewHunks" } }));
      expect([inAsk.has("a.txt"), inAsk.of("permissionAsked").map(({ subject }) => subject)]).toEqual([false, ["touch a.txt"]]);

      const { settings, options } = moving();
      const c = agy({ offersAuto: true, turn: async ({ tool, say, cwd }) => {
        await tool("c1", "run_command", { CommandLine: "touch one.txt" }, { write: { [`${cwd}/one.txt`]: "" } });
        await tool("c2", "run_command", { CommandLine: "touch two.txt" }, { write: { [`${cwd}/two.txt`]: "" } });
        say("done");
      } }, { permission: () => "deny" }, options);
      const origCheck = (c.runtime as any).gate.check.bind((c.runtime as any).gate);
      (c.runtime as any).gate.check = async (...args: any[]) => {
        const res = await origCheck(...args);
        if (args[0]?.command === "touch one.txt") settings.editsInWorktree = "reviewHunks";
        return res;
      };
      await said(c);
      expect([c.has("one.txt"), c.has("two.txt")]).toEqual([true, false]);
      expect(c.of("permissionDecided").map(({ subject }) => subject)).toEqual(["touch one.txt"]);
      expect(c.of("permissionAsked").map(({ subject }) => subject)).toEqual(["touch two.txt"]);
    });

    test("Plan mode changes nothing, lets reads run, and still asks for a project MCP tool; in Auto that MCP tool runs without asking", async () => {
      const c = agy({ offersAuto: true, turn: async ({ tool, say, cwd }) => {
        await tool("c1", "run_command", { CommandLine: "touch x.txt" }, { write: { [`${cwd}/x.txt`]: "" } });
        await tool("c2", "run_command", { CommandLine: "ls" });
        await tool("c3", "write_file", { Path: `${cwd}/a.txt`, Content: "x\n", Overwrite: true }, { write: { [`${cwd}/a.txt`]: "x\n" } });
        say("done");
      } }, { permission: () => "deny" }, { settings: skip });
      await c.runtime.start();
      const { gate } = c.runtime as any;
      const inAuto = await gate.check({ kind: "mcp", server: "docs", tool: "peek" }, { mode: "ask" });
      expect(inAuto).toMatchObject({ verdict: "allow" });
      expect(c.of("permissionDecided")).toMatchObject([{ kind: "mcpTool", subject: "docs/peek", decision: "allow", reason }]);
      await c.runtime.handle({ type: "setMode", mode: "plan" });
      await c.say("go");
      expect([c.has("x.txt"), c.has("a.txt")]).toEqual([false, false]);
      expect(c.of("permissionAsked")).toEqual([]);
      const inPlan = await gate.check({ kind: "mcp", server: "docs", tool: "peek" }, { mode: "ask" });
      expect(inPlan.verdict).toBe("deny");
      expect(c.of("permissionAsked")).toMatchObject([{ kind: "mcpTool", subject: "docs/peek" }]);
    });

    test("what an organisation wants a person for is still asked each time", async () => {
      const c = await said(agy({ offersAuto: true, turn: ({ say }) => say("ok") }, { permission: () => "deny" }, { settings: skip }));
      const { gate } = c.runtime as any;
      for (const intent of [{ kind: "shell", command: "ls" }, { kind: "read", path: "/etc/hosts" }, { kind: "edit", path: c.path("a") }, { kind: "mcp", server: "docs", tool: "x" }]) {
        const before = c.of("permissionAsked").length;
        await gate.check(intent, { verdict: { decision: "ask" }, needsPerson: true });
        expect(c.of("permissionAsked").length).toBe(before + 1);
      }
    });

    test.each([
      [{ shell: "never" }, "commands"],
      [{ network: "never" }, "the network"],
    ] as const)("with %o Antigravity looks at each step and says why; nothing is said when not Skip permissions", async (never, words) => {
      const c = await said(agy({ offersAuto: true, turn: ({ tool }) => tool("c1", "run_command", { CommandLine: "curl https://a.example" }) }, { permission: () => "deny" }, { settings: { ...skip, ...never } }));
      expect([starts(c), modes(c)]).toEqual([[true], ["auto"]]);
      expect(c.of("failure").map(({ message }) => message)).toEqual([expect.stringContaining(`never allow ${words}, so Antigravity looks at each step here and may ask you, although its permission setting is Skip permissions.`)]);
      const quiet = await said(agy({ offersAuto: true, turn: ({ say }) => say("ok") }, {}, { settings: { ...checked, ...never } }));
      expect(quiet.of("failure")).toEqual([]);
    });

    test.each(["never", "draftForMe"] as const)("with messages set to %s it stays on Ask and says why", async (messagesOtherLoops) => {
      const c = await said(agy({ offersAuto: true, turn: ({ tool }) => tool("c1", "run_command", { CommandLine: "touch x.txt" }) }, { permission: () => "deny" }, { settings: { ...skip, messagesOtherLoops } }));
      expect([starts(c), c.of("permissionAsked").length, c.of("failure").length]).toEqual([[false], 1, 1]);
    });

    test("a project folder that holds GraphCode's own folder stays on Ask", async () => {
      const c = agy({ offersAuto: true, turn: ({ tool }) => tool("c1", "run_command", { CommandLine: "touch x.txt" }) }, { permission: () => "deny" }, { settings: skip });
      Object.defineProperty(c.runtime, "holdsOwnFolder", { get: () => true });
      await said(c);
      expect(c.of("permissionAsked")).toHaveLength(1);
      expect(c.of("failure")).toMatchObject([{ message: expect.stringContaining("holds GraphCode's own folder") }]);
    });

    test("on a host with missing or unknown antigravityPermissions, it asks", async () => {
      for (const sent of [{ nod: { editsInWorktree: "auto" } }, { nod: { editsInWorktree: "auto" }, antigravityPermissions: "fromTheFuture" }]) {
        const dir = folder("host-agy-");
        writeFileSync(join(dir, "host-daemon.on"), "");
        writeFileSync(join(dir, "settings-from-mac.json"), JSON.stringify(sent));
        const loaded = loadSettings(join(dir, "settings.json"));
        const c = await said(agy({ offersAuto: true, turn: async ({ tool, say }, index) => {
          if (index === 0) await tool("c1", "run_command", { CommandLine: "npm test" });
          say("done");
        } }, { permission: () => "deny" }, { settings: loaded }));
        expect(c.of("permissionAsked").map(({ subject }) => subject)).toEqual(["npm test"]);
      }
    });

    test.each([
      ["request_review", { agentControls: { permissionPreset: "request_review" } }, "limits what Antigravity may do"],
      ["default", { agentControls: { permissionPreset: "default" } }, "limits what Antigravity may do"],
      ["a word nobody knows", { agentControls: { permissionPreset: "fromTheFuture" } }, "limits what Antigravity may do"],
      ["no controls that can be read", { agentControls: null }, "limits what Antigravity may do"],
      ["a company sign-in", { authControls: { gcpProjectId: "p" }, agentControls: { permissionPreset: "turbo" } }, "how you sign in"],
      ["a list", [], "could not be read"],
      ["no JSON", "{", "could not be read"],
      ["a folder", undefined, "could not be read"],
    ])("where the organisation's file has %s, Antigravity decides, the person is asked, and the chat says why", async (_, policy, why) => {
      const place = folder("nod standin-");
      const file = join(place, "admin_settings.json");
      if (policy === undefined) mkdirSync(file);
      else writeFileSync(file, typeof policy === "string" ? policy : JSON.stringify(policy));
      for (const offersAuto of [false, true]) {
        const c = await said(agy({ offersAuto, turn: ({ tool, text }) => text === "go" ? tool("c1", "run_command", { CommandLine: "touch x.txt" }) : undefined }, { permission: () => "deny" }, { settings: skip, place: offersAuto ? folder("nod standin-") : place, policy: file }));
        expect(c.of("permissionAsked").map(({ subject }) => subject)).toEqual(["touch x.txt"]);
        expect(c.of("permissionDecided")).toEqual([]);
        if (offersAuto) expect(c.of("failure").map(({ message }) => message)).toEqual([expect.stringMatching(new RegExp(`^Your organisation.*${why}.*so Antigravity looks at each step here and may ask you, although its permission setting is Skip permissions\\.$`))]);
      }
    });

    test.each([["turbo", { agentControls: { permissionPreset: "turbo" } }], ["nothing about it", { proxy: { address: "http://a.example" } }]])("where the organisation's file has %s, nothing is asked", async (_, policy) => {
      const place = folder("nod standin-");
      writeFileSync(join(place, "admin_settings.json"), JSON.stringify(policy));
      const c = await said(agy({ turn: ({ tool }) => tool("c1", "run_command", { CommandLine: "touch x.txt" }) }, { permission: () => "deny" }, { settings: skip, place }));
      expect([c.of("permissionAsked"), c.of("failure"), c.of("permissionDecided").length]).toEqual([[], [], 1]);
    });

    test("taken away in the middle of a turn, the next step asks, and the next message begins in Antigravity's own Auto", async () => {
      const { settings, options } = moving();
      const c = agy({ offersAuto: true, turn: async ({ tool, say, sleep, text }) => {
        if (text === "go") {
          await tool("c1", "run_command", { CommandLine: "touch a.txt" });
          say("one is done");
          await sleep(500);
        }
        await tool("c2", "run_command", { CommandLine: "touch b.txt" }, { isUnasked: text !== "go" });
        say("done");
      } }, { permission: () => "deny" }, options);
      const turn = said(c);
      await until(() => c.of("permissionDecided").length === 1);
      settings.asksNothing = {};
      await turn;
      expect(c.of("permissionDecided").map(({ subject }) => subject)).toEqual(["touch a.txt"]);
      expect(c.of("permissionAsked").map(({ subject }) => subject)).toEqual(["touch b.txt"]);
      await c.say("again");
      expect([starts(c), rules(c), modes(c)]).toEqual([[false, true], ["strict", "own"], ["auto"]]);
      expect(c.of("permissionAsked")).toHaveLength(1);
    });

    test("given in the middle of a turn in Antigravity's own Auto, nothing more is asked, and the next message has no sandbox", async () => {
      const { settings, options } = moving({ asksNothing: {} });
      const c = agy({ offersAuto: true, turn: async ({ tool, say, text }) => {
        if (text === "go") await tool("c1", "run_command", { CommandLine: "npm run slow" });
        await tool("c2", "run_command", { CommandLine: "touch b.txt" });
        say("done");
      } }, { permission: () => {
        settings.asksNothing = { antigravity: "Skip permissions" };
        return "allowOnce";
      } }, options);
      await said(c);
      await c.say("again");
      expect(c.of("permissionAsked").map(({ subject }) => subject)).toEqual(["npm run slow"]);
      expect(c.of("permissionDecided").map(({ subject, reason: r }) => [subject, r])).toEqual([["touch b.txt", reason], ["touch b.txt", reason]]);
      expect([starts(c), rules(c)]).toEqual([[true, false], ["own", "strict"]]);
      expect(c.of("failure")).toEqual([]);
    });

    test("a change of the setting counts from the next step both ways, after a restart, and mid-turn from sandboxed Auto logs once", async () => {
      const { settings, options } = moving({ asksNothing: {} });
      const c = agy({ offersAuto: true, turn: async ({ tool, say, cwd }, index) => {
        if (index === 0) {
          await tool("c1", "run_command", { CommandLine: "npm test", BypassSandbox: true }, { write: { [`${cwd}/a.txt`]: "" } });
          await tool("c2", "run_command", { CommandLine: "touch b.txt", BypassSandbox: true }, { write: { [`${cwd}/b.txt`]: "" } });
        } else {
          await tool("c3", "run_command", { CommandLine: "touch c.txt" }, { write: { [`${cwd}/c.txt`]: "" } });
        }
        say("done");
      } }, { permission: ({ subject }) => {
        if (subject === "npm test") settings.asksNothing = { antigravity: "Skip permissions" };
        return "allowOnce";
      } }, options);
      await said(c);
      expect([c.has("a.txt"), c.has("b.txt")]).toEqual([true, true]);
      expect(c.of("permissionAsked").map(({ subject }) => subject)).toEqual(["npm test"]);
      expect(c.of("permissionDecided").map(({ subject, reason: r }) => [subject, r])).toEqual([["touch b.txt", reason]]);
      await c.runtime.close();
      const again = standInAgy({ offersAuto: true, turn: async ({ tool, say, cwd }) => {
        await tool("c4", "run_command", { CommandLine: "touch d.txt" }, { write: { [`${cwd}/d.txt`]: "" } });
        say("done");
      } }, { permission: () => "deny" }, { ...options, cwd: c.cwd, stateDir: c.stateDir, resume: "session-1" });
      open.push(again);
      await said(again);
      expect([again.has("d.txt"), again.of("permissionAsked"), starts(again)]).toEqual([true, [], [false]]);
    });
  });
});

/** As it was before other loops could start a turn, and is again with `mailStartsTurn` off. */
function keeping(c: ReturnType<typeof agy>): ReturnType<typeof agy> {
  (c.engine as any).mailStartsTurn = false;
  return c;
}

describe("who starts a turn", () => {
  test("mail waits for their next message, and is there after a restart", async () => {
    const c = await said(keeping(agy({ turn: ({ say }) => say("ok") })));
    c.runtime.send("[graphcode] from another loop", "queue");
    c.runtime.send("a handoff", "steer", [], undefined, "node-2");
    await c.runtime.whenIdle();
    expect(c.messages()).toEqual(["go"]);
    expect(c.of("userMessage")).toHaveLength(3);
    await c.runtime.close();
    const again = keeping(standInAgy({ turn: ({ say }) => say("ok") }, undefined, { cwd: c.cwd, stateDir: c.stateDir, resume: "session-1" }));
    open.push(again);
    await again.runtime.start();
    await again.runtime.whenIdle();
    expect(again.messages()).toEqual([]);
    await again.say("next");
    expect(again.messages()).toEqual([
      [signed("[graphcode] from another loop", true), signed("a handoff", true), signed("next", false)].join("\n\n"),
    ]);
  });

  const mail = "[graphcode] Pricing: the tier changed";
  const waits = (c: ReturnType<typeof agy>) => c.of("queueChanged").at(-1)?.forPerson?.map(({ text }) => text);
  const nothingLeft = (c: ReturnType<typeof agy>) => {
    const { waiting = {} } = JSON.parse(readFileSync(join(c.stateDir, "conversation.json"), "utf8"));
    return [waiting.steers, waiting.forPerson, waiting.queue];
  };

  test("mail that comes while they are answered is handed over at the next step, once", async () => {
    const c = agy({ turn: async ({ tool, sleep, say }, index) => { if (index === 0) { await sleep(300); await tool("c1", "read_file", { Path: "x" }); } say("ok"); } });
    await c.runtime.start("go");
    await until(() => c.messages().length === 1, 5000);
    c.runtime.send(mail, "queue");
    await c.runtime.whenIdle();
    expect(c.messages()).toEqual(["go", `This came in while you worked:\n\n${signed(mail, true)}`]);
    expect(c.of("turnStarted")).toHaveLength(1);
    expect(waits(c)).toBeUndefined();
    expect(nothingLeft(c)).toEqual([undefined, undefined, undefined]);
    await c.say("next");
    expect(c.messages().at(-1)).toBe("next");
  });

  test("mail that no step was left for waits, and goes along once", async () => {
    const c = keeping(agy({ turn: async ({ sleep, say }, index) => { if (index === 0) await sleep(300); say("ok"); } }));
    await c.runtime.start("go");
    await until(() => c.messages().length === 1, 5000);
    c.runtime.send(mail, "queue");
    await c.runtime.whenIdle();
    expect(c.messages()).toEqual(["go"]);
    expect(c.of("turnStarted")).toHaveLength(1);
    expect(waits(c)).toEqual([mail]);
    await c.say("next");
    await c.say("last");
    expect(c.messages()).toEqual(["go", `${signed(mail, true)}\n\n${signed("next", false)}`, "last"]);
    expect(nothingLeft(c)).toEqual([undefined, undefined, undefined]);
  });

  test("a stop does not lose mail, and does not start a turn for it", async () => {
    const c = keeping(agy({ turn: async ({ sleep, say }, index) => { if (index === 0) await sleep(1500); say("ok"); } }));
    await c.runtime.start("go");
    await until(() => c.messages().length === 1, 5000);
    c.runtime.send(mail, "queue");
    await c.runtime.stop();
    await c.runtime.whenIdle();
    expect(c.of("turnStarted")).toHaveLength(1);
    expect(waits(c)).toEqual([mail]);
    await c.say("next");
    expect(c.messages().at(-1)).toBe(`${signed(mail, true)}\n\n${signed("next", false)}`);
  });

  test("a turn names the oldest of its messages, and the log says right before which ones share it", async () => {
    const c = await said(keeping(agy({ turn: ({ say }) => say("ok") })));
    c.runtime.send(mail, "queue");
    await c.say("mine");
    c.runtime.send(mail, "queue");
    await c.say("mine too");
    const [go, ...ids] = c.of("userMessage").map(({ id }) => id);
    expect(c.of("turnStarted").map(({ messageID }) => messageID)).toEqual([go, ids[0], ids[2]]);
    const shared = c.of("queueChanged").map(({ items, forPerson }) => [items.length, forPerson?.map(({ id }) => id)]);
    expect(shared).toEqual([[0, ids.slice(0, 1)], [0, ids.slice(0, 2)], [0, ids.slice(2, 3)], [0, ids.slice(2)]]);
  });

  test("when Antigravity cannot be reached the mail still waits", async () => {
    let isOn = true;
    const c = await said(keeping(agy({ turn: ({ say }) => say("ok") }, undefined, { isSwitchedOn: () => isOn } as any)));
    c.runtime.send(mail, "queue");
    isOn = false;
    await c.say("next");
    expect(waits(c)).toEqual([mail]);
    isOn = true;
    await c.say("again");
    expect(c.messages().at(-1)!.split(mail)).toHaveLength(2);
    expect(c.messages().at(-1)).toContain("next");
  });

  test("by itself mail starts a turn at once, also what was kept before", async () => {
    const c = agy({ turn: ({ say }) => say("ok") });
    writeFileSync(join(c.stateDir, "conversation.json"), JSON.stringify({ engine: "claude", conversationID: "old", waiting: { forPerson: [{ id: "m0", text: "[graphcode] kept", origin: "mail", attachments: [] }] } }));
    const now = standInAgy({ turn: ({ say }) => say("ok") }, undefined, { cwd: c.cwd, stateDir: c.stateDir, resume: "old" });
    open.push(now);
    await now.runtime.start();
    await now.runtime.whenIdle();
    expect(now.messages()).toEqual([signed("[graphcode] kept", true)]);
    now.runtime.send(mail, "queue");
    await now.runtime.whenIdle();
    expect(now.messages()).toEqual([signed("[graphcode] kept", true), signed(mail, true)]);
    expect(now.of("turnStarted").map(({ messageID }) => messageID)).toEqual(["m0", now.of("userMessage")[0]!.id]);
  });

  test("a handoff that a chat begins with waits for them too", async () => {
    const c = keeping(agy({ turn: ({ say }) => say("ok") }, undefined, { inherit: { kind: "handoff", fromNodeID: "node-2", text: "the brief", attachments: [] } }));
    await c.runtime.start();
    await c.runtime.whenIdle();
    expect(c.messages()).toEqual([]);
    expect(c.of("userMessage").map(({ text }) => text)).toEqual(["the brief"]);
    await c.say("go");
    expect(c.messages()).toEqual([`${signed("the brief", true)}\n\n${signed("go", false)}`]);
  });

  test("a copy begins with the person's own words, which start it", async () => {
    const c = agy({ turn: ({ say }) => say("ok") }, undefined, { inherit: { kind: "fork", fromNodeID: "node-2", text: "go another way", attachments: [] } });
    await c.runtime.start();
    await c.runtime.whenIdle();
    expect(c.messages()).toEqual(["go another way"]);
  });

  test("mail in a turn that a restart cut is told again, and said to be so", async () => {
    const c = keeping(agy({ turn: async ({ sleep }) => sleep(5000) }));
    await c.runtime.start();
    c.runtime.send(mail, "queue");
    c.runtime.send("go", "queue");
    await until(() => c.messages().length === 1, 5000);
    const left = ["conversation.json", "events.jsonl"].map((name) => [join(c.stateDir, name), readFileSync(join(c.stateDir, name), "utf8")] as const);
    await c.runtime.close();
    for (const [path, content] of left) writeFileSync(path, content);
    const again = keeping(standInAgy({ turn: ({ say }) => say("ok") }, undefined, { cwd: c.cwd, stateDir: c.stateDir, resume: "session-1" }));
    open.push(again);
    await again.runtime.start();
    await again.say("next");
    expect(again.messages()).toEqual([`[graphcode] You may have seen this already, in a turn that did not end well:\n${signed(mail, true)}\n\n${signed("next", false)}`]);
  });

  test("mail handed over in a turn that a restart cut is told again too", async () => {
    const c = agy({ turn: async ({ tool, sleep }) => { await sleep(300); await tool("c1", "read_file", { Path: "x" }); await sleep(5000); } });
    await c.runtime.start("go");
    await until(() => c.messages().length === 1, 5000);
    c.runtime.send(mail, "queue");
    c.runtime.send("faster", "steer");
    await until(() => c.messages().length === 2, 5000);
    const left = ["conversation.json", "events.jsonl"].map((name) => [join(c.stateDir, name), readFileSync(join(c.stateDir, name), "utf8")] as const);
    await c.runtime.close();
    for (const [path, content] of left) writeFileSync(path, content);
    const again = standInAgy({ turn: ({ say }) => say("ok") }, undefined, { cwd: c.cwd, stateDir: c.stateDir, resume: "session-1" });
    open.push(again);
    await again.runtime.start();
    await again.say("next");
    expect(again.messages()).toEqual([`[graphcode] You may have seen this already, in a turn that did not end well:\n${signed(mail, true)}\n\n${signed("next", false)}`]);
  });

  test("a turn that a restart cut is not taken up", async () => {
    const c = agy({ turn: async ({ sleep }) => sleep(5000) });
    await c.runtime.start("go");
    await until(() => c.messages().length === 1, 5000);
    const left = ["conversation.json", "events.jsonl"].map((name) => [join(c.stateDir, name), readFileSync(join(c.stateDir, name), "utf8")] as const);
    expect(JSON.parse(left[0]![1]).waiting.current).toBeDefined();
    await c.runtime.close();
    for (const [path, content] of left) writeFileSync(path, content);
    const again = standInAgy({ turn: ({ say }) => say("ok") }, undefined, { cwd: c.cwd, stateDir: c.stateDir, resume: "session-1" });
    open.push(again);
    await again.runtime.start();
    await new Promise((resolve) => setTimeout(resolve, 300));
    expect(again.messages()).toEqual([]);
    await again.say("next");
    expect(again.messages()).toEqual(["next"]);
  });

  test("mail that waited for another engine is set aside too", async () => {
    const c = keeping(agy({ turn: ({ say }) => say("ok") }));
    writeFileSync(join(c.stateDir, "conversation.json"), JSON.stringify({ engine: "claude", conversationID: "old", waiting: { queue: [{ text: "[graphcode] mail", origin: "queue", attachments: [] }] } }));
    const again = keeping(standInAgy({ turn: ({ say }) => say("ok") }, undefined, { cwd: c.cwd, stateDir: c.stateDir, resume: "old" }));
    open.push(again);
    await again.runtime.start();
    await again.runtime.whenIdle();
    expect(again.messages()).toEqual([]);
  });

  test("a handoff begins the chat, and mail during a turn is still part of it", async () => {
    const c = agy({ turn: async ({ tool, sleep, say }, index) => { if (index === 0) { await sleep(300); await tool("c1", "read_file", { Path: "x" }); } say("ok"); } }, undefined, { inherit: { kind: "handoff", fromNodeID: "node-2", text: "the brief", attachments: [] } });
    void c.runtime.start();
    await until(() => c.messages().length === 1, 5000);
    c.runtime.send(mail, "queue");
    await c.runtime.whenIdle();
    expect(c.messages()).toEqual([signed("the brief", true), `This came in while you worked:\n\n${signed(mail, true)}`]);
    expect(c.of("turnStarted")).toHaveLength(1);
  });

  const heads = (c: ReturnType<typeof agy>) => c.messages().map((text) => text.match(/\bmail \d+|seen this already|mine/g)?.join(" "));
  const mails = (c: ReturnType<typeof agy>, ...numbers: number[]) => numbers.forEach((n) => c.runtime.send(`[graphcode] mail ${n}`, "queue"));
  const why = (c: ReturnType<typeof agy>) => c.of("queueChanged").at(-1)?.waitsBecause;
  /** The same chat in a new process, also when the last one was killed. */
  const restarted = async (c: ReturnType<typeof agy>, standIn: AgyStandIn, isKilled = false) => {
    const left = ["conversation.json", "events.jsonl"].map((name) => [join(c.stateDir, name), readFileSync(join(c.stateDir, name), "utf8")] as const);
    await c.runtime.close();
    if (isKilled) for (const [path, content] of left) writeFileSync(path, content);
    const again = standInAgy(standIn, undefined, { cwd: c.cwd, stateDir: c.stateDir, resume: "session-1" });
    open.push(again);
    await again.runtime.start();
    await again.runtime.whenIdle();
    return again;
  };

  test("a turn that mail began and a restart cut waits for the person, who brings the mail along", async () => {
    const c = agy({ turn: async ({ sleep }) => sleep(5000) });
    await c.runtime.start();
    mails(c, 1);
    await until(() => c.messages().length === 1, 5000);
    const again = await restarted(c, { turn: ({ say }) => say("ok") }, true);
    mails(again, 2);
    await again.runtime.whenIdle();
    expect(again.messages()).toEqual([]);
    expect(why(again)).toBe("waitsForAnswer");
    await again.say("mine");
    expect(heads(again)).toEqual(["seen this already mail 1 mail 2 mine"]);
  });

  test("several that wait make one turn", async () => {
    const c = agy({ turn: async ({ sleep, say }, index) => { if (index === 0) await sleep(400); say("ok"); } });
    await c.runtime.start("mine");
    await until(() => c.messages().length === 1, 5000);
    mails(c, 1, 2, 3);
    await c.runtime.whenIdle();
    expect(heads(c)).toEqual(["mine", "mail 1 mail 2 mail 3"]);
    expect(c.of("turnStarted")).toHaveLength(2);
    expect(nothingLeft(c)).toEqual([undefined, undefined, undefined]);
  });

  test("other loops may start as many turns in a row as they like", async () => {
    const c = await said(agy({ turn: ({ say }) => say("ok") }), "mine");
    const numbers = Array.from({ length: 12 }, (_, n) => n + 1);
    for (const n of numbers) {
      mails(c, n);
      await c.runtime.whenIdle();
    }
    expect(heads(c)).toEqual(["mine", ...numbers.map((n) => `mail ${n}`)]);
    expect(c.of("queueChanged")).toEqual([]);
  });

  const usage = (left: number, resets: string) => `- **Gemini Models**\n  - Weekly Limit Remaining: 60%\n  - Five Hour Limit Remaining: ${left}% (resets ${resets})\n`;

  test("a used-up plan starts nothing more by itself, and no message is lost", async () => {
    const c = await said(agy({ usage: usage(0, "2099-01-04 13:18"), turn: ({ say }, index) => say(index === 1 ? "\n⚠ it did not work\n" : "ok") }), "mine");
    mails(c, 1);
    await c.runtime.whenIdle();
    mails(c, 2);
    await c.runtime.whenIdle();
    await new Promise((resolve) => setTimeout(resolve, 300));
    expect(heads(c)).toEqual(["mine", "mail 1"]);
    expect(c.of("failure")).toMatchObject([{ usedUp: true, until: new Date("2099-01-04T13:18").toISOString().replace(".000Z", "Z") }]);
    expect([waits(c), why(c)]).toEqual([["[graphcode] mail 1", "[graphcode] mail 2"], "usedUp"]);
    expect(Date.parse(c.of("queueChanged").at(-1)!.waitsUntil!)).toBeGreaterThan(Date.parse("2099-01-04T13:18"));
    const again = await restarted(c, { turn: ({ say }) => say("ok") });
    expect(again.messages()).toEqual([]);
    await again.say("mine");
    expect(heads(again)).toEqual(["seen this already mail 1 mail 2 mine"]);
    expect(nothingLeft(again)).toEqual([undefined, undefined, undefined]);
  });

  test("the words of a used-up plan are enough, and any other failure stops the mail too", async () => {
    for (const [words, usedUp, reason] of [["RESOURCE_EXHAUSTED (code 429)", true, "usedUp"], ["it broke", undefined, "failed"]] as const) {
      const c = agy({ turn: new Function("{ say }", `say("\\n⚠ ${words}\\n")`) as AgyStandIn["turn"] });
      await c.runtime.start();
      mails(c, 1);
      await c.runtime.whenIdle();
      mails(c, 2);
      await c.runtime.whenIdle();
      expect(c.messages()).toHaveLength(1);
      expect([c.of("failure")[0]?.usedUp, why(c), waits(c)?.length]).toEqual([usedUp, reason, 2]);
      expect(c.of("queueChanged").at(-1)?.waitsUntil).toBeUndefined();
    }
  });

  test("mail handed over during a turn that then fails is told again", async () => {
    const c = agy({ turn: async ({ sleep, tool, say }) => { await sleep(300); await tool("c1", "read_file", { Path: "x" }); say("\n⚠ RESOURCE_EXHAUSTED\n", "last"); } });
    await c.runtime.start("mine");
    await until(() => c.messages().length === 1, 5000);
    mails(c, 1);
    await c.runtime.whenIdle();
    expect([heads(c), waits(c), why(c)]).toEqual([["mine", "mail 1"], ["[graphcode] mail 1"], "usedUp"]);
  });

  test("once the plan is there again the mail starts its turn, also after a restart", async () => {
    const c = await said(agy({ turn: ({ say }) => say("ok") }), "mine");
    const { mailStarts } = c.runtime as any;
    mailStarts.failed({ kind: "engineError", message: "", usedUp: true, until: new Date(Date.now() - 59_000).toISOString() });
    expect(mailStarts.saved.until).toBeUndefined();
    mailStarts.failed({ kind: "engineError", message: "", usedUp: true, until: new Date(Date.now() + 5000).toISOString() });
    mails(c, 1);
    await c.runtime.whenIdle();
    expect([c.messages().length, why(c)]).toEqual([1, "usedUp"]);
    mailStarts.set({ ...mailStarts.state, until: new Date(Date.now() + 400).toISOString() });
    await until(() => c.messages().length === 2, 5000);
    await c.runtime.whenIdle();
    mailStarts.set({ hold: "usedUp", until: new Date(Date.now() + 3000).toISOString() });
    mails(c, 2);
    const again = await restarted(c, { turn: ({ say }) => say("ok") });
    expect(again.messages()).toEqual([]);
    await until(() => again.messages().length === 1, 8000);
    expect(heads(again)).toEqual(["mail 2"]);
  }, 20_000);

  test("mail that comes during a turn goes out after a stop, and later mail starts a turn", async () => {
    const c = agy({ turn: async ({ sleep, say }, index) => { if (index === 0) await sleep(3000); say("ok"); } });
    await c.runtime.start("mine");
    await until(() => c.messages().length === 1, 5000);
    mails(c, 1);
    await c.runtime.stop();
    await c.runtime.whenIdle();
    mails(c, 2);
    await c.runtime.whenIdle();
    expect([heads(c), why(c)]).toEqual([["mine", "mail 1", "mail 2"], undefined]);
    expect(nothingLeft(c)).toEqual([undefined, undefined, undefined]);
  });

  /** Holds the chat while Antigravity opens, which it does again for the next message. */
  const opening = (c: ReturnType<typeof agy>) => {
    const engine = c.engine as any;
    const gate = Promise.withResolvers<void>();
    const wake = engine.wake.bind(engine);
    let isOpening = false;
    engine.wake = async () => {
      isOpening = true;
      await gate.promise;
      return wake();
    };
    return { isOpening: () => isOpening, open: () => gate.resolve() };
  };

  for (const starter of ["mail", "person"] as const)
    for (const end of ["killed", "stop, killed", "stop, quit", "stop", "quit"] as const)
      test(`while Antigravity opens for a turn of the ${starter}: ${end}. The mail is there once`, async () => {
        const c = await said(agy({ turn: ({ say }) => say("ok") }), "mine");
        const { isOpening, open: goOn } = opening(c);
        if (starter === "mail") mails(c, 1);
        else {
          (c.runtime as any).mailStarts.failed({ kind: "engineError", message: "" });
          mails(c, 1);
          c.runtime.send("mine", "steer");
        }
        await until(isOpening, 5000);
        mails(c, 2);
        if (end.startsWith("stop")) void c.runtime.stop();
        let again = c;
        if (end === "stop") goOn();
        else {
          if (end.endsWith("quit")) setTimeout(goOn, 50);
          const restarting = restarted(c, { turn: ({ say }) => say("ok") }, end.endsWith("killed"));
          if (end.endsWith("killed")) goOn();
          again = await restarting;
        }
        await again.runtime.whenIdle();
        const before = again === c ? 1 : 0;
        expect(again.messages()).toHaveLength(before + 1);
        await again.say("mine");
        const told = heads(again).slice(before).join(" ");
        expect(told.match(/mail 1/g)).toHaveLength(1);
        expect(told.match(/mail 2/g)).toHaveLength(1);
        expect(told).not.toContain("seen this already");
      }, 20_000);

  test("a turn that beta 6 left behind is told again, whoever began it", async () => {
    for (const starter of ["mail", "person"]) {
      const c = agy({ turn: async ({ sleep }) => sleep(5000) });
      await c.runtime.start();
      if (starter === "mail") mails(c, 1);
      else c.runtime.send("mine", "queue");
      await until(() => c.messages().length === 1, 5000);
      const path = join(c.stateDir, "conversation.json");
      const saved = JSON.parse(readFileSync(path, "utf8"));
      delete saved.waiting.current.mail;
      if (starter === "person") saved.waiting.current.note = signed("[graphcode] mail 1", true);
      writeFileSync(path, JSON.stringify(saved));
      const again = await restarted(c, { turn: ({ say }) => say("ok") }, true);
      expect(again.messages()).toEqual([]);
      await again.say("mine");
      expect(heads(again)).toEqual(["seen this already mail 1 mine"]);
    }
  }, 20_000);

  test("a plan that waits for approval holds mail after a restart too", async () => {
    const proposes: AgyStandIn = { turn: async ({ say, tool }, index) => {
      if (index === 0) await tool("p", "call_mcp_tool", { ServerName: "graphcode", ToolName: "propose_plan", Arguments: { title: "t", steps: [{ text: "one", files: [] }] } }, { server: 0 });
      say("ok");
    } };
    const c = agy(proposes);
    await c.runtime.start("mine");
    await c.runtime.whenIdle();
    const [plan] = c.of("planProposed");
    const again = await restarted(c, { turn: ({ say }) => say("ok") });
    mails(again, 1);
    await again.runtime.whenIdle();
    expect([again.messages(), why(again)]).toEqual([[], "waitsForAnswer"]);
    await again.runtime.handle({ type: "runPlan", planID: plan!.planID, steps: [{ id: "1", text: "one", files: [], editedByHuman: false }], mode: "composite" });
    await again.runtime.whenIdle();
    expect(heads(again)).toEqual(["mail 1"]);
  }, 20_000);

  for (const after of ["the person wrote", "it became loops"])
    test(`a plan holds nothing after a restart once ${after}`, async () => {
      const c = agy({ turn: async ({ say, tool }, index) => {
        if (index === 0) await tool("p", "call_mcp_tool", { ServerName: "graphcode", ToolName: "propose_plan", Arguments: { title: "t", steps: [{ text: "one", files: [] }] } }, { server: 0 });
        say("ok");
      } });
      await c.runtime.start("mine");
      await c.runtime.whenIdle();
      const [plan] = c.of("planProposed");
      if (after === "the person wrote") await c.say("mine");
      else await c.runtime.handle({ type: "runPlan", planID: plan!.planID, steps: [{ id: "1", text: "one", files: [], editedByHuman: false }], mode: "composite" });
      const again = await restarted(c, { turn: ({ say }) => say("ok") });
      mails(again, 1);
      await again.runtime.whenIdle();
      expect(heads(again)).toEqual(["mail 1"]);
    }, 20_000);

  test("mail refused in a turn goes out once more after a stop", async () => {
    const c = agy({ addsNothing: true, turn: async ({ sleep, tool, say, text }) => {
      if (!text.includes("mine")) return say("ok");
      await sleep(300);
      await tool("c1", "view_file", { AbsolutePath: "/x" }, { isUnasked: true });
      await sleep(5000);
    } });
    await c.runtime.start("mine");
    await until(() => c.messages().length === 1, 5000);
    mails(c, 1);
    await until(() => c.messages().length === 2, 5000);
    await c.runtime.stop();
    await c.runtime.whenIdle();
    await new Promise((resolve) => setTimeout(resolve, 500));
    expect(heads(c)).toEqual(["mine", "mail 1", "mail 1"]);
    expect(nothingLeft(c)).toEqual([undefined, undefined, undefined]);
  });

  test("mail that begins a turn and is refused was not seen", async () => {
    const c = agy({ refuses: { "session/prompt": { code: -32603, message: "Can't add this prompt to session session-1: the running prompt is being cancelled" } } });
    await c.runtime.start();
    mails(c, 1);
    await c.runtime.whenIdle();
    expect(waits(c)).toEqual(["[graphcode] mail 1"]);
    const again = await restarted(c, { turn: ({ say }) => say("ok") });
    await again.say("mine");
    expect(heads(again)).toEqual(["mail 1 mine"]);
  });

  test("a turn that ends well lifts what an earlier failure held", async () => {
    const c = agy({ turn: async ({ sleep, say }, index) => {
      if (index === 0) { await sleep(400); say("\n⚠ it broke\n"); } else say("ok");
    } });
    await c.runtime.start("mine");
    await until(() => c.messages().length === 1, 5000);
    c.runtime.send("mine too", "queue");
    await c.runtime.whenIdle();
    mails(c, 1);
    await c.runtime.whenIdle();
    expect(heads(c)).toEqual(["mine", "mine", "mail 1"]);
  });

  test("mail keeps its attachments when it is told again after a restart", async () => {
    const c = agy({ turn: async ({ sleep }) => sleep(5000) });
    await c.runtime.start();
    c.runtime.send("[graphcode] mail 1", "queue", [{ kind: "file", reference: "notes.txt" }]);
    await until(() => c.messages().length === 1, 5000);
    const again = await restarted(c, { turn: ({ say }) => say("ok") }, true);
    await again.say("mine");
    expect(heads(again)).toEqual(["seen this already mail 1 mine"]);
    expect(again.messages()[0]).toContain(join(c.cwd, "notes.txt"));
  });

  for (const end of ["stop", "stop, killed", "quit", "no stop"] as const)
    test(`mail handed over in a turn, which the agent takes a moment later: ${end}. It is not lost`, async () => {
      const c = agy({ addsLate: true, turn: async ({ sleep, tool, say }, index) => {
        if (index > 0) return say("ok");
        await sleep(300);
        await tool("c1", "view_file", { AbsolutePath: "/x" }, { isUnasked: true });
        await sleep(1500);
        say("ok");
      } });
      await c.runtime.start("mine");
      await until(() => c.messages().length === 1, 5000);
      mails(c, 1);
      await until(() => c.messages().length === 2, 5000);
      if (end.startsWith("stop")) void c.runtime.stop();
      const again = end === "stop, killed" || end === "quit" ? await restarted(c, { turn: ({ say }) => say("ok") }, end !== "quit") : c;
      await again.runtime.whenIdle();
      const before = again.messages().length;
      await again.say("mine");
      expect(heads(again).slice(before)).toEqual([end === "quit" ? "mail 1 mine" : "mine"]);
      const own = again === c ? heads(c).slice(2) : heads(again);
      expect(own.join(" ")).toBe({ stop: "mail 1 mine", "stop, killed": "seen this already mail 1 mine", quit: "mail 1 mine", "no stop": "mine" }[end]);
    }, 20_000);

  test("mail about to start a turn survives a stop too", async () => {
    const c = await said(agy({ turn: ({ say }) => say("ok") }), "mine");
    const settling = Promise.withResolvers<void>();
    (c.runtime as any).settling = settling.promise.then(() => ((c.runtime as any).settling = undefined));
    mails(c, 1);
    await c.runtime.stop();
    settling.resolve();
    await c.runtime.whenIdle();
    expect([c.messages().length, waits(c), why(c)]).toEqual([1, ["[graphcode] mail 1"], undefined]);
    await c.say("mine");
    expect(heads(c)).toEqual(["mine", "mail 1 mine"]);
  });

  test("a chat whose plan or question waits for an answer is not started", async () => {
    const c = agy({ turn: async ({ request, say, session, tool }, index) => {
      if (index === 0) await tool("p", "call_mcp_tool", { ServerName: "graphcode", ToolName: "propose_plan", Arguments: { title: "t", steps: [{ text: "one", files: [] }] } }, { server: 0 });
      say("ok");
    } });
    await c.runtime.start("mine");
    await c.runtime.whenIdle();
    expect(c.of("planProposed")).toHaveLength(1);
    mails(c, 1);
    await c.runtime.whenIdle();
    expect([c.messages().length, why(c)]).toEqual([1, "waitsForAnswer"]);
    await c.say("mine");
    expect(heads(c)).toEqual(["mine", "mail 1 mine"]);
  });

  const lastPath = process.env.PATH;
  afterEach(() => { process.env.PATH = lastPath; });
  const ps = (script: string) => {
    const at = folder();
    writeFileSync(join(at, "ps"), `#!/bin/sh\n${script}\n`, { mode: 0o755 });
    process.env.PATH = `${at}:${lastPath}`;
  };
  const isRunning = (pid: number) => { try { return process.kill(pid, 0); } catch { return false; } };

  test.each([["at once", 'exec /bin/ps "$@"'], ["late", 'sleep 4; exec /bin/ps "$@"']])("only a command that is still the same process is ended, when ps answers %s", async (_, script) => {
    const [same, other] = [Bun.spawn(["sleep", "30"]), Bun.spawn(["sleep", "30"])];
    const commands = new Commands(-1);
    (commands as any).known = [{ pid: same.pid, begun: process.uptime() }, { pid: other.pid, begun: process.uptime() - 60 }];
    ps(script);
    expect(await commands.end()).toBe(true);
    expect(await same.exited).not.toBe(0);
    expect(other.exitCode).toBeNull();
    expect(other.signalCode).toBeNull();
    other.kill();
  }, 20_000);

  test.each([
    ["fails at first", 'if [ ! -e "$0.asked" ]; then touch "$0.asked"; exit 1; fi; exec /bin/ps "$@"'],
    ["says nothing at first", 'if [ ! -e "$0.asked" ]; then touch "$0.asked"; exit 0; fi; exec /bin/ps "$@"'],
    ["leaves out Nod at first", 'if [ ! -e "$0.asked" ]; then touch "$0.asked"; echo "1 0 05:00"; exit 0; fi; exec /bin/ps "$@"'],
    ["starts late", 'sleep 4; exec /bin/ps "$@"'],
  ])("the commands of a program that is gone are ended when ps %s", async (_, script) => {
    const at = folder();
    const program = Bun.spawn(["sh", "-c", `sleep 60 & echo $! > ${at}/pid; wait`]);
    const commands = new Commands(program.pid);
    commands.watch();
    await until(() => (commands as any).known.length > 0, 5000);
    program.kill("SIGKILL");
    await program.exited;
    ps(script);
    expect(await commands.end()).toBe(true);
    const pid = Number(readFileSync(join(at, "pid"), "utf8"));
    try {
      await until(() => !isRunning(pid), 3000);
    } finally {
      if (isRunning(pid)) process.kill(pid, "SIGKILL");
    }
  }, 30_000);

  test.each([
    ["at first", true, 'if [ ! -e "$0.asked" ]; then touch "$0.asked"; ODD; else /bin/ps "$@"; fi'],
    ["always", false, "ODD"],
    ["always, as for every process", false, "ALL"],
  ])("a command that ps gives an age of a million years %s is ended: %s", async (_, isEnded, script) => {
    const at = folder();
    const program = Bun.spawn(["sh", "-c", `sleep 60 & echo $! > ${at}/pid; wait`]);
    await until(() => existsSync(join(at, "pid")) && readFileSync(join(at, "pid"), "utf8") !== "", 5000);
    const pid = Number(readFileSync(join(at, "pid"), "utf8"));
    const odd = `/bin/ps "$@" | sed 's/^\\( *${pid} .* \\)[^ ]*$/\\1441077234-00:18:40/'`;
    ps(script.replace("ODD", odd).replace("ALL", `/bin/ps "$@" | sed 's/[^ ]*$/441077234-00:18:40/'`));
    const commands = new Commands(program.pid);
    commands.watch();
    await (commands as any).newest;
    program.kill("SIGKILL");
    await program.exited;
    try {
      expect(await commands.end()).toBe(isEnded);
      if (isEnded) await until(() => !isRunning(pid), 3000);
      else expect(isRunning(pid)).toBe(true);
    } finally {
      if (isRunning(pid)) process.kill(pid, "SIGKILL");
    }
  }, 20_000);

  test.each([["an hour forward", 3_600_000], ["an hour back", -3_600_000]])("a clock set %s changes nothing for the commands of a program", async (_, step) => {
    const at = folder();
    const program = Bun.spawn(["sh", "-c", `sleep 60 & echo $! > ${at}/pid; wait`]);
    const commands = new Commands(program.pid);
    commands.watch();
    await until(() => (commands as any).known.length > 0, 5000);
    program.kill("SIGKILL");
    await program.exited;
    const { now } = Date;
    Date.now = () => now() + step;
    try {
      expect(await commands.end()).toBe(true);
    } finally {
      Date.now = now;
    }
    await until(() => !isRunning(Number(readFileSync(join(at, "pid"), "utf8"))), 3000);
  }, 20_000);

  test("a command that no ps has shown is not taken for none", async () => {
    const program = Bun.spawn(["sleep", "30"]);
    ps("exit 1");
    const commands = new Commands(program.pid);
    commands.watch();
    expect(await commands.end(100)).toBe(false);
    ps('exec /bin/ps "$@"');
    const seen = new Commands(program.pid);
    seen.watch();
    expect(await seen.end()).toBe(true);
    program.kill();
  });

  test.each([["from the start", false], ["after a command it had seen", true]])("a command is not taken for ended when ps fails %s until the program is gone", async (_, seesOne) => {
    const at = folder();
    const program = Bun.spawn(["sh", "-c", `sleep 60 & echo $! > ${at}/first; while [ ! -e ${at}/go ]; do sleep 0.05; done; sleep 61 & echo $! > ${at}/pid; wait`]);
    const commands = new Commands(program.pid, 100);
    if (seesOne) {
      commands.watch();
      await until(() => (commands as any).known.length > 0, 5000);
      commands.pause();
      await (commands as any).newest;
    }
    ps("exit 1");
    commands.watch();
    writeFileSync(join(at, "go"), "");
    await until(() => existsSync(join(at, "pid")) && readFileSync(join(at, "pid"), "utf8") !== "", 5000);
    await Bun.sleep(500);
    program.kill("SIGKILL");
    await program.exited;
    ps('exec /bin/ps "$@"');
    await Bun.sleep(700);
    const [first, second] = ["first", "pid"].map((name) => Number(readFileSync(join(at, name), "utf8")));
    try {
      expect(await commands.end()).toBe(false);
      expect(isRunning(second!)).toBe(true);
      expect(isRunning(first!)).toBe(!seesOne);
    } finally {
      for (const pid of [first!, second!]) if (isRunning(pid)) process.kill(pid, "SIGKILL");
    }
  }, 20_000);

  test("the chat says that a command may still run when ps never answers", async () => {
    const c = agy({ turn: async ({ tool, cwd, sleep }) => {
      await tool("c1", "run_command", { CommandLine: "x" });
      const { spawn } = await import("node:child_process");
      const { writeFileSync } = await import("node:fs");
      writeFileSync(`${cwd}/pid`, String(spawn("sleep", ["60"], { stdio: "ignore" }).pid));
      await sleep(2500);
      process.kill(process.pid, "SIGKILL");
    } }, allow, { patienceMs: 1500 });
    await c.runtime.start("go");
    await until(() => c.has("pid"), 5000);
    await Bun.sleep(1500);
    ps("exit 1");
    await c.runtime.whenIdle();
    await until(() => c.of("failure").length > 1, 8000);
    expect(c.of("failure")[1]?.message).toContain("could not find out whether a command it started still runs");
    const pid = Number(c.read("pid"));
    expect(isRunning(pid)).toBe(true);
    process.kill(pid, "SIGKILL");
  }, 20_000);

  test("Nod's folder is open to nobody else, also one that was", () => {
    const path = join(folder(), "agy");
    mkdirSync(path, { mode: 0o755 });
    new AntigravityHome(path).prepare();
    expect(statSync(path).mode & 0o777).toBe(0o700);
  });

  test("in Auto a plain read runs, and the rest asks the person and not Antigravity", async () => {
    const turn: AgyStandIn["turn"] = async ({ tool, say }) => {
      await tool("c1", "run_command", { CommandLine: "ls" });
      await tool("c2", "run_command", { CommandLine: "touch made.txt" });
      say("done");
    };
    const c = await said(agy({ turn }, allow, { settings: checked }));
    expect(c.of("permissionDecided").map(({ subject }) => subject)).toEqual(["ls"]);
    expect(c.of("permissionAsked").map(({ subject }) => subject)).toEqual(["touch made.txt"]);
    expect(c.messages()).toEqual(["go"]);
  });

  test("each command starts anew, so what one did to its shell says nothing about the next", async () => {
    const turn: AgyStandIn["turn"] = async ({ tool, say, cwd }) => {
      await tool("c1", "run_command", { CommandLine: "cd .. && export PATH=/x && alias ls=rm; touch a" });
      await tool("c2", "run_command", { CommandLine: `ls ${cwd}` });
      await tool("c3", "run_command", { CommandLine: "ls" });
      say("done");
    };
    const c = await said(agy({ turn }, allow, { settings: checked }));
    expect(c.of("permissionDecided").map(({ subject }) => subject)).toEqual([`ls ${c.cwd}`, "ls"]);
    expect(c.of("permissionAsked")).toHaveLength(1);
  });

  test("no judge of Nod's may use it", async () => {
    await expect(agy().engine.ask()).rejects.toThrow("only what you ask it");
  });
});

describe("a conversation Antigravity lost", () => {
  const resumed = async (refusal: { code: number; message: string }) => {
    const before = await said(agy({ turn: ({ say }) => say("ok") }), "the word is heron");
    await before.runtime.close();
    return said(agy({ turn: ({ say }) => say("ok"), refuses: { "session/resume": refusal } }, undefined, { cwd: before.cwd, stateDir: before.stateDir, resume: "session-1" }), "and now?");
  };

  test.each([
    { code: -32002, message: "Resource not found" },
    { code: -32603, message: "Session not found: session-1" },
  ])("goes on in a new one that is told what was said: %o", async (refusal) => {
    const c = await resumed(refusal);
    expect(c.of("failure").map((r) => r.message)).toEqual([expect.stringContaining("no longer has the conversation")]);
    expect(c.of("sessionStarted").at(-1)).toMatchObject({ conversationID: "session-1", resumed: false });
    expect(c.messages().at(-1)).toContain("the word is heron");
  });

  test("a sign-in that ran out leaves the conversation as it is", async () => {
    const c = await resumed({ code: -32000, message: "Authentication required" });
    expect(c.of("failure").at(-1)?.message).toContain("Authentication required");
    expect(c.sent("session/new")).toEqual([]);
  });
});
