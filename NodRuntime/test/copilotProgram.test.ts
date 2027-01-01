import { afterEach, describe, expect, test } from "bun:test";
import { existsSync, mkdirSync, symlinkSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import type { CopilotSession } from "@microsoft/copilot-sdk";
import { CopilotEngine, toolRequest, verdictOf } from "../src/copilotEngine";
import { chat, folder, mailAnswersNothing, type Person } from "./engineChat";
import { defaultSettings, type NodSettings } from "../src/settings";
import { until } from "./fakeEngine";
import { humanWords, scriptedCopilot, toolAnswers, type Call, type Step, type Verdict } from "./scriptedCopilot";

const closing: (() => unknown)[] = [];
afterEach(async () => {
  for (const close of closing.splice(0).reverse()) await close();
});

const shell = (command: string): Call => ["bash", { command, description: "try" }];
const auto = { editsInWorktree: "auto" as const, asksNothing: {} };
const yolo = { editsInWorktree: "auto", asksNothing: { copilot: "YOLO" } } as const;

function copilot(calls: Step[], judge?: (request: string) => Verdict, person?: Person, options: Parameters<typeof chat>[2] = {}) {
  const model = scriptedCopilot(calls, judge);
  const engine = model.make();
  const c = chat(engine, person, { model: "fake", settings: auto, ...options });
  closing.push(model.stop, () => c.runtime.close());
  return { ...c, engine, model };
}

/** The script calls a server's tool at once, so its servers are up before the message. */
async function go(c: ReturnType<typeof copilot>) {
  await c.runtime.start();
  // The servers start with the first message, and these tests need their tools in it.
  (c.engine as any).comes.resolve();
  await until(() => c.engine.serversComing.length === 0, 10_000);
  await c.say("go");
  expect(c.of("failure")).toEqual([]);
}

const allow: Person = { permission: () => "allowOnce" };

test("the real Copilot has the person's own instructions once, also after it compacts", async () => {
  const home = folder("nod-home-");
  mkdirSync(join(home, ".claude"));
  writeFileSync(join(home, ".claude", "CLAUDE.md"), "MY OWN");
  const c = copilot(["FIRST ANSWER", "two", "THE SUMMARY"], undefined, undefined, { homePlace: { home, support: join(home, ".graphcode") } });
  const told = () => JSON.stringify(c.model.requests.at(-1)).split("MY OWN").length - 1;
  await go(c);
  await c.say("more");
  expect(told()).toBe(1);
  const { session } = c.engine as unknown as { session: CopilotSession };
  expect(await session.rpc.history.compact()).toMatchObject({ success: true });
  const before = c.model.requests.length;
  await c.say("again");
  expect(c.model.requests.length).toBeGreaterThan(before);
  expect(told()).toBe(1);
  const sent = JSON.stringify(c.model.requests.at(-1));
  expect(sent).toContain("THE SUMMARY");
  expect(sent).not.toContain("FIRST ANSWER");
}, 30_000);

test.each(["a link", "a copy"])("the real Copilot has them once in a project inside the home folder where CLAUDE.md is %s of AGENTS.md", async (kind) => {
  const home = folder("nod-home-");
  for (const name of [".claude", ".graphcode", "work"]) mkdirSync(join(home, name));
  const agents = join(home, ".graphcode", "AGENTS.md");
  const claude = join(home, ".claude", "CLAUDE.md");
  writeFileSync(agents, "MY OWN");
  if (kind === "a link") symlinkSync(agents, claude);
  else writeFileSync(claude, "MY OWN");
  const c = copilot(["one"], undefined, undefined, { cwd: join(home, "work"), homePlace: { home, support: join(home, ".graphcode") } });
  await go(c);
  expect(JSON.stringify(c.model.requests.at(-1)).split("MY OWN")).toHaveLength(2);
}, 30_000);

describe("the real Copilot has them once, whether it finds ~/.claude/CLAUDE.md by itself or not,", () => {
  const git = (cwd: string, ...args: string[]) => {
    const { exitCode, stderr } = Bun.spawnSync(["git", "-c", "user.name=t", "-c", "user.email=t@t", ...args], { cwd });
    if (exitCode !== 0) throw new Error(stderr.toString());
  };
  const kinds = ["no repository", "a repository", "a folder in a repository", "a worktree"] as const;
  const places = ["in the home folder", "in the home folder, with ~/.claude as a link", "beside the place where the link ~/.claude leads to"] as const;

  test.each(places.flatMap((place) => kinds.map((kind) => [place, kind] as const)))("in a project %s: %s", async (place, kind) => {
    const [home, disk] = [folder("nod-home-"), folder("nod-disk-")];
    const claude = place === "in the home folder" ? home : disk;
    mkdirSync(join(claude, ".claude"));
    if (claude === disk) symlinkSync(join(disk, ".claude"), join(home, ".claude"));
    writeFileSync(join(claude, ".claude", "CLAUDE.md"), "MY OWN");
    const project = join(place.startsWith("beside") ? disk : home, "work", "project");
    const cwd = kind === "a folder in a repository" ? join(project, "sub") : kind === "a worktree" ? join(project, "..", "tree") : project;
    mkdirSync(kind === "a worktree" ? project : cwd, { recursive: true });
    if (kind !== "no repository") git(project, "init", "-q");
    if (kind === "a worktree") {
      git(project, "commit", "-q", "--allow-empty", "-m", "a");
      git(project, "worktree", "add", "-q", cwd);
    }
    const c = copilot(["one"], undefined, undefined, { cwd, homePlace: { home, support: join(home, ".graphcode") } });
    await go(c);
    expect(JSON.stringify(c.model.requests.at(-1)).split("MY OWN")).toHaveLength(2);
    expect(c.of("sessionStarted")[0]!.instructions).toEqual([{ path: join(home, ".claude", "CLAUDE.md") }]);
  }, 30_000);

  test("a project that only says one of their words somewhere does not take it away", async () => {
    const [home, cwd] = [folder("nod-home-"), folder("nod-project-")];
    mkdirSync(join(home, ".claude"));
    writeFileSync(join(home, ".claude", "CLAUDE.md"), "Dutch");
    writeFileSync(join(cwd, "AGENTS.md"), "Never write Dutch here.");
    const c = copilot(["one"], undefined, undefined, { cwd, homePlace: { home, support: join(home, ".graphcode") } });
    await go(c);
    expect(JSON.stringify(c.model.requests.at(-1)).split("Dutch")).toHaveLength(3);
  }, 30_000);

  test("in a home folder that is a repository", async () => {
    const home = folder("nod-home-");
    mkdirSync(join(home, ".claude"));
    mkdirSync(join(home, "work"));
    writeFileSync(join(home, ".claude", "CLAUDE.md"), "MY OWN");
    git(home, "init", "-q");
    const c = copilot(["one"], undefined, undefined, { cwd: join(home, "work"), homePlace: { home, support: join(home, ".graphcode") } });
    await go(c);
    expect(JSON.stringify(c.model.requests.at(-1)).split("MY OWN")).toHaveLength(2);
  }, 30_000);
});

/** A project's server on loopback with one tool, which may say of itself that it only reads. */
function projectServer(readOnlyHint: boolean, name = "my server") {
  const calls: string[] = [];
  const server = Bun.serve({
    hostname: "127.0.0.1",
    port: 0,
    async fetch(request) {
      if (request.method !== "POST") return new Response(null, { status: 405 });
      const { id, method, params } = (await request.json()) as any;
      if (id === undefined) return new Response(null, { status: 202 });
      if (method === "tools/call") calls.push(params.name);
      const result =
        method === "initialize" ? { protocolVersion: params.protocolVersion, capabilities: { tools: {} }, serverInfo: { name: "x", version: "1" } }
        : method === "tools/list" ? { tools: [{ name: "peek", description: "looks", inputSchema: { type: "object", properties: {} }, annotations: { readOnlyHint } }] }
        : { content: [{ type: "text", text: "seen" }] };
      return Response.json({ jsonrpc: "2.0", id, result });
    },
  });
  closing.push(() => server.stop(true));
  return { calls, mcpServers: { [name]: { type: "http" as const, url: `http://127.0.0.1:${server.port}/` } } };
}

const peek: Call = ["my-server-peek", {}];
const peekAsked = { kind: "mcpTool", subject: "my server/my-server-peek" };

describe.each([true, false])("a tool of the project that says readOnlyHint: %p of itself, with the real Copilot", (readOnlyHint) => {
  const ask = { editsInWorktree: "reviewHunks" } as const;

  test("asks once in Ask, and runs only after a yes", async () => {
    const { calls, mcpServers } = projectServer(readOnlyHint);
    let answer: "deny" | "allowOnce" = "deny";
    const c = copilot([peek, "done", peek], undefined, { permission: () => answer }, { settings: ask, mcpServers });
    await go(c);
    expect([c.of("permissionAsked"), calls]).toMatchObject([[peekAsked], []]);
    answer = "allowOnce";
    await c.say("again");
    expect([c.of("permissionAsked"), calls]).toMatchObject([[peekAsked, peekAsked], ["peek"]]);
  });

  test("asks while planning", async () => {
    const { calls, mcpServers } = projectServer(readOnlyHint);
    const c = copilot([peek], undefined, { permission: () => "deny" }, { settings: auto, mcpServers });
    await c.runtime.start();
    await c.runtime.handle({ type: "setMode", mode: "plan" });
    await c.say("go");
    expect([c.of("permissionAsked"), calls]).toMatchObject([[peekAsked], []]);
  });

  test("goes to Copilot's judge in Auto, and to the person where that says no", async () => {
    const { calls, mcpServers } = projectServer(readOnlyHint);
    let verdict = "ALLOW: fine";
    const c = copilot([peek, "done", peek], () => verdict, { permission: () => "deny" }, { mcpServers });
    await go(c);
    expect([c.of("permissionAsked"), calls, c.model.judged.length]).toEqual([[], ["peek"], 1]);
    verdict = "REVIEW: not sure";
    await c.say("again");
    expect([c.of("permissionAsked"), calls]).toMatchObject([[peekAsked], ["peek"]]);
  });

  test("runs without a question or a judge while Copilot's setting is YOLO, and is in the log", async () => {
    const { calls, mcpServers } = projectServer(readOnlyHint);
    const c = copilot([peek, "done", peek], undefined, { permission: () => "deny" }, { settings: yolo, mcpServers });
    await go(c);
    expect([c.of("permissionAsked"), c.model.judged, calls]).toEqual([[], [], ["peek"]]);
    expect(c.of("permissionDecided")).toMatchObject([{ kind: "mcpTool", subject: "my server/my-server-peek" }]);
    await c.runtime.handle({ type: "setMode", mode: "plan" });
    await c.say("again");
    expect([c.of("permissionAsked"), calls]).toMatchObject([[peekAsked], ["peek"]]);
  });

  test("asks when a sub-agent calls it, and after a restart", async () => {
    const { calls, mcpServers } = projectServer(readOnlyHint);
    const task: Call = ["task", { agent_type: "general-purpose", name: "x", description: "look", prompt: "look", mode: "sync" }];
    const options = { settings: ask, mcpServers };
    const person: Person = { permission: () => "deny" };
    const c = copilot([task, peek, "looked", "done", peek], undefined, person, options);
    await go(c);
    expect(c.of("permissionAsked")).toMatchObject([peekAsked]);
    await c.runtime.close();
    const again = chat(c.model.make(), person, { model: "fake", ...options, cwd: c.cwd, stateDir: c.stateDir, resume: c.of("sessionStarted")[0]!.conversationID });
    closing.push(() => again.runtime.close());
    await again.runtime.start();
    await again.say("more");
    expect(again.of("permissionAsked").at(-1)).toMatchObject(peekAsked);
    expect(calls).toEqual([]);
  });
});

describe.each(["graphcode-x", "graphcode", "my-server"])("a project's server called %s is never taken for GraphCode's own", (name) => {
  const card = { kind: "mcpTool", subject: `${name === "graphcode" ? "graphcode (not GraphCode's own)" : name}/${name}-peek` };

  test.each([["ask", true], ["ask", false], ["plan", true], ["plan", false]] as const)("%s, with Copilot's list of tools: %p", async (mode, hasList) => {
    const { calls, mcpServers } = projectServer(true, name);
    const c = copilot([[`${name}-peek`, {}]], undefined, { permission: () => "deny" }, { settings: { editsInWorktree: "reviewHunks" }, mcpServers });
    await c.runtime.start();
    if (!hasList) Object.defineProperty((c.runtime as any).options.engine.session.rpc.tools, "getCurrentMetadata", { value: async () => ({ tools: null }) });
    if (mode === "plan") await c.runtime.handle({ type: "setMode", mode });
    await c.say("go");
    expect([c.of("permissionAsked"), calls]).toMatchObject([[card], []]);
  });
});

describe("whom a tool of Copilot belongs to", () => {
  const about = async (name: string, getCurrentMetadata: () => Promise<unknown>, mounted: string[] = []) => {
    const engine = new CopilotEngine({}) as any;
    const asked: unknown[] = [];
    Object.assign(engine, { config: { mcp: { servers: Object.fromEntries(mounted.map((one) => [one, {}])) } }, start_: { cwd: "/x" }, session: { rpc: { tools: { getCurrentMetadata } } }, turn: { isHeard: true, callbacks: { authorize: async ({ intent }: { intent: unknown }) => (asked.push(intent), { allow: true }) } } });
    const answer = await engine.askAbout(name);
    if (answer) await engine.onPermission({ kind: "hook", toolName: name, toolArgs: {} });
    return [answer, asked];
  };
  const list = async () => ({ tools: [{ name: "bash" }, { name: "web-look" }, { name: "a-b-peek", mcpServerName: "a b" }] });
  const isAsked = (server: string, tool: string) => [{ permissionDecision: "ask" }, [{ kind: "mcp", server, tool }]];

  test("its own tools go their usual way, a server's are asked about", async () => {
    expect(await about("web-look", list)).toEqual([undefined, []]);
    expect(await about("a-b-peek", list)).toEqual(isAsked("a b", "a-b-peek"));
  });

  test("one that is not in the list, or without a list, is judged by its name", async () => {
    for (const none of [list, async () => ({ tools: null }), async () => Promise.reject(new Error("closed"))]) {
      expect(await about("other-peek", none)).toEqual(isAsked("other-peek", "other-peek"));
      expect(await about("graphcode-peek", none)).toEqual(isAsked("graphcode-peek", "graphcode-peek"));
      expect(await about("my-server-b-peek", none, ["my", "my server.b", "my server"])).toEqual(isAsked("my server.b", "my-server-b-peek"));
      expect(await about("session_store_sql", none)).toEqual([undefined, []]);
    }
  });

  test("a server with GraphCode's name is another one, also in Copilot's usual request", () => {
    expect(toolRequest({ kind: "mcp", serverName: "graphcode", toolName: "graphcode-peek" } as never, "/x")?.intent).toEqual({ kind: "mcp", server: "graphcode (not GraphCode's own)", tool: "graphcode-peek" });
  });

  test("a question about a tool nobody asked Nod about is refused", async () => {
    expect(toolRequest({ kind: "hook", toolName: "x-peek" } as never, "/x")).toBeUndefined();
  });
});

describe("a message that crosses the end of Copilot's turn", () => {
  const ORDERS = ["heard idle answer", "heard answer idle", "answer heard idle", "idle heard answer", "idle answer heard", "answer idle heard", "idle heard"];

  /** An engine in a turn, with a session that is a script. */
  let isUnheard = false;
  function scripted(...says: string[]) {
    const engine = new CopilotEngine({ beginsWithinMs: 50 }) as any;
    const sent: { answer(): void; refuse(): void }[] = [];
    const back: unknown[] = [];
    const thoughts: string[] = [];
    const aborts: boolean[] = [];
    engine.start_ = { cwd: "/x" };
    engine.session = { abort: () => (aborts.push(engine.turn !== undefined), Bun.sleep(20)), rpc: { mcp: { moveLoadingToBackground: async () => {} }, tasks: { list: async () => ({ tasks: [] }) } }, send: ({ mode }: { mode?: string }) => (mode ? new Promise<string>((resolve, reject) => sent.push({ answer: () => resolve(""), refuse: () => reject(new Error("refused")) })) : Promise.resolve("")) };
    const callbacks = { takeSteer: () => says.shift(), notTaken: (...one: unknown[]) => back.push(one), thinking: (_: string, text: string) => thoughts.push(text), text() {}, toolCall() {}, toolResult() {} };
    const hear = (type: string, data = {}, agentId?: string) => engine.onEvent({ type, id: type, data, agentId });
    const turn = engine.runTurn("go", [], callbacks);
    if (!isUnheard) hear("user.message", { content: "go" });
    // After one that worked it is said in Copilot's hook, which a script has not got.
    for (const toolCallId of says.map((_, at) => String(at))) {
      hear("tool.execution_start", { toolCallId, toolName: "bash" });
      hear("tool.execution_complete", { toolCallId, success: false });
    }
    return { engine, sent, back, thoughts, aborts, hear, callbacks, end: () => Promise.race([turn, Bun.sleep(2000).then(() => "never ended")]) };
  }

  test.each(ORDERS.flatMap((order) => [[order, "begins"], [order, "stays silent"]]))("ends the turn and is not lost (%s, then Copilot %s)", async (order, then) => {
    const { engine, sent, back, hear, end } = scripted("use tabs");
    for (const step of order.split(" ")) {
      if (step === "answer") sent[0]!.answer();
      else hear(step === "idle" ? "session.idle" : "user.message", { content: "use tabs" });
      await Bun.sleep(1);
    }
    const isLate = order.indexOf("idle") < order.indexOf("heard");
    if (isLate && then === "begins") {
      await Bun.sleep(150);
      hear("assistant.turn_start");
      await Bun.sleep(700);
      expect(engine.turn).toBeDefined();
      hear("assistant.message", { messageId: "2", content: "more" });
      hear("session.idle");
    }
    expect(await end()).toMatchObject({ lastMessage: isLate && then === "begins" ? "more" : "" });
    expect(back).toEqual(isLate && then === "stays silent" ? [["use tabs", false]] : []);
  });

  test.each(["heard", "answered"])("goes on with one that was %s when another is refused", async (how) => {
    const { sent, back, hear, end } = scripted("use tabs", "and spaces");
    hear("session.idle");
    if (how === "heard") hear("user.message", { content: "use tabs" });
    sent[0]!.answer();
    await Bun.sleep(1);
    sent[1]!.refuse();
    await Bun.sleep(10);
    if (how === "answered") hear("user.message", { content: "use tabs" });
    hear("assistant.turn_start");
    hear("assistant.message", { messageId: "2", content: "more" });
    hear("session.idle");
    expect(await end()).toMatchObject({ lastMessage: "more" });
    expect(back).toEqual([["and spaces", false]]);
  });

  test("comes back only after Copilot has the Stop, which would hit it otherwise", async () => {
    const { engine, back, aborts, hear, end } = scripted("use tabs");
    hear("session.idle");
    const stopped = engine.interrupt();
    expect([back, aborts]).toEqual([[], [true]]);
    await stopped;
    expect(await end()).toMatchObject({ interrupted: true });
    expect(back).toEqual([["use tabs", false]]);
  });

  test("is over at a Stop with the end of all work, which would hit the next turn otherwise", async () => {
    const { engine, hear, end } = scripted();
    await engine.interrupt();
    hear("assistant.idle", { aborted: true });
    expect((engine as any).turn).toBeDefined();
    hear("session.idle", { aborted: true });
    expect((engine as any).turn).toBeUndefined();
    expect(await end()).toMatchObject({ interrupted: true });
    let asked = 0;
    engine.session.rpc.tasks.list = async () => ((asked += 1), { tasks: [] });
    await Bun.sleep(600);
    expect(asked).toBe(0);
  });

  test.each([
    ["aborted, before Copilot begins", { aborted: true }, false],
    ["aborted, while Copilot works", { aborted: true }, true],
    ["not aborted, before Copilot begins", {}, false],
  ])("a late report of a stopped turn's end does not end the next one (%s)", async (_, late, hasBegun) => {
    const { engine, hear, end, callbacks } = scripted();
    await engine.interrupt();
    hear("assistant.idle", { aborted: true });
    expect(await end()).toMatchObject({ interrupted: true });
    const next = engine.runTurn("next", [], callbacks);
    await Bun.sleep(1);
    const begin = () => (hear("user.message", { content: "next" }), hear("assistant.turn_start"));
    if (hasBegun) begin();
    hear("session.idle", late);
    expect(engine.turn).toMatchObject({ interrupted: false });
    if (!hasBegun) begin();
    await Bun.sleep(800);
    hear("assistant.message", { messageId: "2", content: "all of it" });
    hear("session.idle");
    expect(await Promise.race([next, Bun.sleep(1000)])).toMatchObject({ interrupted: false, lastMessage: "all of it" });
  });

  test("a turn that Copilot never begins ends, though its only report was taken for an earlier one's", async () => {
    const { engine, hear, end, callbacks } = scripted();
    await engine.interrupt();
    hear("assistant.idle", { aborted: true });
    await end();
    const next = engine.runTurn("next", [], callbacks);
    await Bun.sleep(1);
    hear("session.idle");
    await Bun.sleep(300);
    expect(engine.turn).toBeDefined();
    expect(await Promise.race([next, Bun.sleep(1500)])).toMatchObject({ interrupted: false, lastMessage: "" });
    const said: string[] = [];
    engine.onProblem = (line: string) => said.push(line);
    hear("assistant.turn_start");
    hear("assistant.message", { messageId: "2", content: " " });
    expect(said).toEqual([]);
    hear("assistant.message", { messageId: "3", content: "an answer" });
    hear("assistant.message", { messageId: "4", content: "more" });
    expect(said).toEqual(["Copilot answered only after Nod had stopped waiting, so the answer is not shown here. Ask Nod to repeat it."]);
  });

  test("a turn that fails before Copilot begins ends, though the report of a stopped one is still owed", async () => {
    const { engine, hear, end, callbacks } = scripted();
    await engine.interrupt();
    hear("assistant.idle", { aborted: true });
    await end();
    const next = engine.runTurn("next", [], callbacks);
    await Bun.sleep(1);
    hear("session.error", { errorType: "query", message: "no" });
    hear("session.idle");
    expect(await Promise.race([next, Bun.sleep(200)])).toMatchObject({ interrupted: false, failure: { message: expect.any(String) } });
  });

  test.each(["came late", "came in time"])("only one report is taken for a stopped turn's (%s)", async (when) => {
    const { engine, hear, end, callbacks } = scripted();
    await engine.interrupt();
    engine.hasBackground = true;
    hear("assistant.idle", { aborted: true });
    if (when === "came in time") hear("session.idle", { aborted: true });
    await end();
    engine.onProblem = () => expect.unreachable();
    if (when === "came late") hear("session.idle", { aborted: true });
    hear("assistant.message", { messageId: "9", content: "its own words" });
    const next = engine.runTurn("next", [], callbacks);
    await Bun.sleep(1);
    hear("user.message", { content: "next" });
    hear("assistant.turn_start");
    hear("session.idle", { aborted: true });
    expect(await Promise.race([next, Bun.sleep(1000)])).toMatchObject({ interrupted: true });
  });

  test("a step before the turn's own message is refused, and so are a question and what the person's hook allows", async () => {
    isUnheard = true;
    const { engine, hear, callbacks } = scripted();
    isUnheard = false;
    const asked: unknown[] = [];
    Object.assign(callbacks, { authorize: async (one: unknown) => (asked.push(one), { allow: true }) });
    engine.personHooks = { permission: async () => (asked.push("hook"), { allow: true }), notify() {} };
    const steps = [{ kind: "shell", fullCommandText: "ls", intention: "x" }, { kind: "hook", toolName: "bash", toolArgs: { command: "ls" } }];
    const refused = { kind: "reject", feedback: "No turn is running." };
    const answers = async () => [await engine.onPermission(steps[0]), await engine.onPermission(steps[1])];
    expect(await answers()).toEqual([refused, refused]);
    hear("user.message", { content: "go", source: "skill-x" });
    hear("assistant.turn_start");
    expect(await answers()).toEqual([refused, refused]);
    expect([asked, engine.turnAtWork()]).toEqual([[], undefined]);
    hear("user.message", { content: "go" });
    expect(await answers()).toEqual([{ kind: "approve-once" }, { kind: "approve-once" }]);
    hear("assistant.idle");
    engine.leftByStop.add("0");
    hear("system.notification", { kind: { type: "shell_completed", shellId: "0" } });
    expect(await answers()).toEqual([refused, refused]);
    engine.turn.unheard.push("and more");
    hear("user.message", { content: "and more" });
    expect(await answers()).toEqual([{ kind: "approve-once" }, { kind: "approve-once" }]);
  });

  test("a turn begins with its own message, not with the same words of an earlier one", async () => {
    isUnheard = true;
    const { engine, hear, callbacks } = scripted();
    isUnheard = false;
    const shown: string[] = [];
    const said: string[] = [];
    engine.onProblem = (line: string) => said.push(line);
    Object.assign(callbacks, { text: (_: string, delta: string) => delta && shown.push(delta), toolCall: (id: string) => shown.push(id), toolResult: (id: string) => shown.push(id), thinking: (_: string, delta: string) => shown.push(delta) });
    engine.limitBegin(engine.turn);
    await Bun.sleep(700);
    expect(engine.turn).toBeUndefined();
    engine.session.send = async () => "mine";
    const next = engine.runTurn("go", [], callbacks);
    await Bun.sleep(1);
    const work = (id: string) => {
      hear("assistant.turn_start");
      hear("assistant.reasoning_delta", { reasoningId: `r${id}`, deltaContent: `thought ${id}` });
      hear("assistant.message_delta", { messageId: id, deltaContent: `words ${id}` });
      hear("assistant.message", { messageId: id, content: `words ${id}` });
      hear("tool.execution_start", { toolCallId: `call ${id}`, toolName: "bash" });
      hear("tool.execution_complete", { toolCallId: `call ${id}`, success: true });
    };
    hear("user.message", { content: "go", messageId: "earlier" });
    work("old");
    expect([shown, said.length, engine.turnAtWork()]).toEqual([[], 1, undefined]);
    hear("session.idle");
    expect(engine.turn).toBeDefined();
    hear("user.message", { content: "go", messageId: "mine" });
    work("new");
    expect(shown).toEqual(["thought new", "words new", "call new", "call new"]);
    hear("session.idle");
    expect(await next).toMatchObject({ lastMessage: "words new", interrupted: false });
    expect(said).toHaveLength(1);
  });

  test.each([
    ["left by a Stop, before its last words", "0", false, false],
    ["left by a Stop, before a step of its own", "0", true, true],
    ["of its own, before its last words", "1", false, true],
  ])("the end of a command %s", async (_, shellId, hasStep, goesOn) => {
    const { engine, hear } = scripted();
    engine.leftByStop.add("0");
    const end = (id: string) => hear("system.notification", { kind: { type: "shell_completed", shellId: id } });
    hear("assistant.turn_start");
    end("0");
    if (shellId === "1") end("1");
    hear("assistant.message", { messageId: "1", content: "words", toolRequests: hasStep ? [{ name: "bash" }] : [] });
    if (hasStep) expect(engine.turnAtWork()).toBeDefined();
    hear("assistant.turn_start");
    hear("assistant.message", { messageId: "2", content: "", toolRequests: [{ name: "bash" }] });
    expect(engine.turnAtWork() !== undefined).toBe(goesOn);
    hear("user.message", { content: "a skill", source: "skill-x" });
    expect(engine.turnAtWork() !== undefined).toBe(goesOn);
    hear("assistant.turn_start");
    hear("assistant.message", { messageId: "3", content: "done", toolRequests: [] });
    expect(engine.turnAtWork() !== undefined).toBe(goesOn);
    hear("user.message", { content: "and more" });
    expect(engine.turnAtWork()).toBeDefined();
  });

  test("the end of a helper sets its agent to work again, also after that of a command left by a Stop", () => {
    const { engine, hear } = scripted();
    engine.leftByStop.add("0");
    hear("assistant.message", { messageId: "1", content: "I wait", toolRequests: [] });
    hear("system.notification", { kind: { type: "shell_completed", shellId: "0" } });
    expect(engine.turnAtWork()).toBeUndefined();
    hear("system.notification", { kind: { type: "instruction_discovered" } });
    expect(engine.turnAtWork()).toBeUndefined();
    hear("system.notification", { kind: { type: "agent_completed", agentId: "a" } });
    expect(engine.turnAtWork()).toBeDefined();
  });

  const unconfirmed = "Copilot didn't confirm this message, so Nod ran nothing and can't show the answer. Please send it again.";

  test.each([
    ["is dropped", undefined, { lines: [unconfirmed], lastMessage: "" }],
    ["goes on all the same", undefined, { lines: [], lastMessage: "the answer" }],
    ["was heard before", "heard", { lines: [], lastMessage: "the answer" }],
    ["is answered as usual", "usual", { lines: [], lastMessage: "the answer" }],
  ])("Copilot says only that its answer was aborted, and the message %s", async (then, order, { lines, lastMessage }) => {
    isUnheard = true;
    const { engine, hear, end } = scripted();
    isUnheard = false;
    const said: string[] = [];
    engine.onProblem = (line: string) => said.push(line);
    if (!order) hear("assistant.idle", { aborted: true });
    if (then !== "is dropped") {
      hear("user.message", { content: "go" });
      if (order === "heard") hear("assistant.idle", { aborted: true });
      hear("assistant.turn_start");
      await Bun.sleep(700);
      expect(engine.turn).toBeDefined();
      hear("assistant.message", { messageId: "1", content: "the answer" });
      hear("assistant.idle");
      hear("session.idle");
    }
    expect(await end()).toMatchObject({ interrupted: false, lastMessage });
    expect(said).toEqual(lines);
  });

  test.each([
    ["aborted after its words", true, { aborted: true }],
    ["over without a word of the message", false, {}],
  ])("a turn that Copilot calls %s is not told as one it does not confirm", async (_, isHeard, data) => {
    isUnheard = !isHeard;
    const { engine, hear, end } = scripted();
    isUnheard = false;
    const said: string[] = [];
    engine.onProblem = (line: string) => said.push(line);
    if (isHeard) {
      hear("assistant.turn_start");
      hear("assistant.message", { messageId: "1", content: "the answer" });
    }
    hear("assistant.idle", data);
    hear("session.idle");
    await end();
    expect([engine.turn, said]).toEqual([undefined, []]);
  });

  test("a second aborted end after a Stop does not end the next message", async () => {
    const { engine, hear, aborts, callbacks, end } = scripted();
    engine.options.beginsWithinMs = 5000;
    hear("assistant.turn_start");
    await engine.interrupt();
    hear("session.idle", { aborted: true });
    expect(await end()).toMatchObject({ interrupted: true });
    const next = engine.runTurn("next", [], callbacks);
    await Bun.sleep(1);
    hear("session.idle", { aborted: true });
    hear("user.message", { content: "next" });
    hear("session.idle", { aborted: true });
    hear("assistant.turn_start");
    hear("assistant.message", { messageId: "2", content: "the answer" });
    hear("session.idle");
    expect(await Promise.race([next, Bun.sleep(1000)])).toMatchObject({ interrupted: false, lastMessage: "the answer" });
    expect(aborts).toHaveLength(1);
  });

  test("a turn that Copilot calls aborted by itself is no Stop: what it does after that is not ended", async () => {
    const { hear, aborts, end } = scripted();
    hear("assistant.turn_start");
    hear("session.idle", { aborted: true });
    expect(await end()).toMatchObject({ interrupted: true });
    hear("assistant.turn_start");
    expect(aborts).toEqual([]);
  });

  test.each(["the gate", "the person's hook"])("what a refusal of %s ended does not go on by itself", async (who) => {
    const { engine, hear, aborts, callbacks, end } = scripted();
    const no = { allow: false, message: "no", interrupt: true };
    Object.assign(callbacks, { authorize: async () => no });
    engine.personHooks = { permission: async () => no, notify() {} };
    hear("assistant.turn_start");
    const request = who === "the gate" ? { kind: "shell", fullCommandText: "ls", intention: "x" } : { kind: "hook", toolName: "bash", toolArgs: { command: "ls" } };
    expect(await engine.onPermission(request)).toMatchObject({ kind: "reject" });
    hear("session.idle", { aborted: true });
    expect(await end()).toMatchObject({ interrupted: true });
    expect(aborts).toHaveLength(1);
    hear("assistant.turn_start");
    expect(aborts).toHaveLength(2);
  });

  test.each([
    ["a Stop", "is answered"],
    ["a refusal", "is answered"],
    ["a Stop", "is never answered"],
  ])("the next message waits for Copilot's answer to the abort of %s, which %s", async (who, then) => {
    const { engine, hear, callbacks, end } = scripted();
    const answer = Promise.withResolvers<void>();
    engine.session.abort = () => answer.promise;
    const sent: string[] = [];
    engine.session.send = async ({ prompt }: { prompt: string }) => (sent.push(prompt), "id");
    hear("assistant.turn_start");
    if (who === "a Stop") void engine.interrupt();
    else {
      Object.assign(callbacks, { authorize: async () => ({ allow: false, message: "no", interrupt: true }) });
      await engine.onPermission({ kind: "shell", fullCommandText: "ls", intention: "x" });
    }
    hear("session.idle", { aborted: true });
    await end();
    void engine.runTurn("next", [], callbacks);
    await Bun.sleep(100);
    expect(sent).toEqual([]);
    if (then === "is answered") answer.resolve();
    await Bun.sleep(then === "is answered" ? 5 : 2100);
    expect(sent).toEqual(["next"]);
  });

  test("a Stop while the next message waits for that answer ends the turn at once, and nothing is sent", async () => {
    const { engine, hear, back, callbacks, end } = scripted();
    const answer = Promise.withResolvers<void>();
    engine.session.abort = () => answer.promise;
    const sent: string[] = [];
    engine.session.send = async ({ prompt }: { prompt: string }) => (sent.push(prompt), "id");
    hear("assistant.turn_start");
    void engine.interrupt();
    hear("session.idle", { aborted: true });
    await end();
    const next = engine.runTurn("next", [], callbacks);
    void engine.interrupt();
    expect(await Promise.race([next, Bun.sleep(500)])).toMatchObject({ interrupted: true });
    answer.resolve();
    await Bun.sleep(5);
    expect(sent).toEqual([]);
    expect(back).toEqual([["next", true]]);
  });

  test("a Stop while the next message waits for Copilot to shorten the chat returns it as unsent", async () => {
    const { engine, hear, back, callbacks, end } = scripted();
    hear("session.idle");
    await end();
    const compacting = Promise.withResolvers<void>();
    engine.compacting = compacting.promise;
    engine.session.rpc.history = { abortManualCompaction: async () => {} };
    const sent: string[] = [];
    engine.session.send = async ({ prompt }: { prompt: string }) => (sent.push(prompt), "id");
    const next = engine.runTurn("next", [], callbacks);
    await engine.interrupt();
    expect(await Promise.race([next, Bun.sleep(500)])).toMatchObject({ interrupted: true });
    compacting.resolve();
    await Bun.sleep(5);
    expect(sent).toEqual([]);
    expect(back).toEqual([["next", true]]);
  });

  test.each([
    ["Stop and send fails", "sendFails", [["go", false]]],
    ["Stop and Copilot never reports the message", "stopUnheard", [["go", false]]],
    ["Copilot drops the message without a Stop", "dropped", [["go", false]]],
    ["a hook refuses the message", "refused", []],
    ["Copilot reported the message before Stop", "heard", []],
  ])("when a turn ends after %s, notTaken is called only if Copilot never confirmed it", async (_, kind, expected) => {
    isUnheard = kind !== "heard";
    const { engine, back, hear, end } = scripted();
    isUnheard = false;
    if (kind === "sendFails") {
      void engine.interrupt();
      engine.finishTurn({ kind: "engineError", message: "Message admission cancelled by queue clear" });
    } else if (kind === "stopUnheard" || kind === "heard") {
      void engine.interrupt();
      hear("session.idle", { aborted: true });
    } else if (kind === "dropped") {
      hear("assistant.idle", { aborted: true });
    } else if (kind === "refused") {
      hear("session.warning", { warningType: "policy_blocked", message: "nope" });
      hear("session.idle");
    }
    await end();
    expect(back).toEqual(expected);
  });

  test("a refusal that comes after its turn does not abort the next one", async () => {
    const { engine, hear, aborts, callbacks, end } = scripted();
    const late = Promise.withResolvers<object>();
    Object.assign(callbacks, { authorize: () => late.promise });
    hear("assistant.turn_start");
    const answer = engine.onPermission({ kind: "shell", fullCommandText: "ls", intention: "x" });
    await Bun.sleep(5);
    hear("session.idle");
    await end();
    void engine.runTurn("next", [], callbacks);
    late.resolve({ allow: false, message: "no", interrupt: true });
    expect(await answer).toMatchObject({ kind: "reject" });
    expect([aborts, engine.turn.interrupted]).toEqual([[], false]);
  });

  test.each([
    ["and nothing follows", false],
    ["and an error of this one came before", true],
  ])("an aborted end before the message is confirmed, %s", async (_, hasError) => {
    isUnheard = true;
    const { engine, hear, end } = scripted();
    isUnheard = false;
    const said: string[] = [];
    engine.onProblem = (line: string) => said.push(line);
    if (hasError) hear("session.error", { errorType: "other", message: "broken" });
    hear("session.idle", { aborted: true });
    expect(engine.turn === undefined).toBe(hasError);
    await end();
    expect([engine.turn, said]).toEqual([undefined, hasError ? [] : [unconfirmed]]);
  });

  test("a message that a hook refuses ends its turn at once, not one of another turn", async () => {
    const { engine, hear, callbacks, end } = scripted();
    engine.options.beginsWithinMs = 5000;
    hear("session.idle");
    await end();
    engine.session.send = async () => "mine";
    const said: string[] = [];
    engine.onProblem = (line: string) => said.push(line);
    const next = engine.runTurn("next", [], callbacks);
    await Bun.sleep(1);
    hear("assistant.turn_start");
    hear("session.warning", { warningType: "policy_blocked", originatingMessageId: "earlier" });
    hear("session.idle", { aborted: true });
    expect(engine.turn).toBeDefined();
    hear("session.warning", { warningType: "policy_blocked", originatingMessageId: "mine" });
    hear("session.idle", { aborted: true });
    expect(await Promise.race([next, Bun.sleep(1000).then(() => "never ended")])).toMatchObject({ lastMessage: "" });
    expect(said).toEqual(["One of your hooks refused this message, so Copilot didn't get it."]);
  });

  test.each([
    ["mine", true],
    ["earlier", false],
  ])("a refusal that comes before Copilot's id for the message counts by that id (%s)", async (refused, ends) => {
    const { engine, hear, callbacks, end } = scripted();
    engine.options.beginsWithinMs = 5000;
    hear("session.idle");
    await end();
    const id = Promise.withResolvers<string>();
    engine.session.send = () => id.promise;
    const said: string[] = [];
    engine.onProblem = (line: string) => said.push(line);
    const next = engine.runTurn("next", [], callbacks);
    await Bun.sleep(1);
    hear("session.warning", { warningType: "policy_blocked", message: "not that", originatingMessageId: refused });
    hear("session.idle");
    expect([engine.turn !== undefined, said]).toEqual([true, []]);
    id.resolve("mine");
    await Bun.sleep(1);
    expect([engine.turn === undefined, said]).toEqual([ends, ends ? ["One of your hooks refused this message, so Copilot didn't get it. The hook said: not that"] : []]);
    if (ends) return;
    hear("user.message", { content: "next", messageId: "mine" });
    hear("assistant.turn_start");
    hear("assistant.message", { messageId: "2", content: "the answer" });
    hear("session.idle");
    expect(await next).toMatchObject({ interrupted: false, lastMessage: "the answer" });
  });

  test.each([
    ["never", [unconfirmed]],
    ["after the answer", [unconfirmed]],
    ["before the last words", []],
    ["before a step", []],
    ["never, and the person stopped it", []],
    ["never, and Copilot told an error", []],
  ])("a message that Copilot works on without a word of having it, reported %s", async (when, lines) => {
    isUnheard = true;
    const { engine, hear, end } = scripted();
    isUnheard = false;
    const said: string[] = [];
    engine.onProblem = (line: string) => said.push(line);
    hear("assistant.turn_start");
    if (when === "before the last words") hear("user.message", { content: "go" });
    if (when === "before a step") {
      hear("user.message", { content: "go" });
      hear("tool.execution_start", { toolCallId: "1", toolName: "bash" });
      hear("tool.execution_complete", { toolCallId: "1", success: true });
    } else hear("assistant.message", { messageId: "1", content: "the answer" });
    if (when.endsWith("stopped it")) await engine.interrupt();
    if (when.endsWith("an error")) hear("session.error", { errorType: "other", message: "broken" });
    hear("session.idle", { aborted: when.endsWith("stopped it") });
    if (when === "after the answer") hear("user.message", { content: "go" });
    await end();
    expect(engine.turn).toBeUndefined();
    hear("assistant.message", { messageId: "2", content: "more" });
    expect(said).toEqual(lines);
  });

  test("the next message waits until what was stopped has ended once more", async () => {
    const { engine, hear, end, callbacks } = scripted();
    await engine.interrupt();
    hear("session.idle", { aborted: true });
    await end();
    const order: string[] = [];
    engine.session.abort = async () => (order.push("stop"), await Bun.sleep(100), order.push("stopped"));
    engine.session.send = async ({ prompt }: { prompt: string }) => (order.push(prompt), "");
    hear("assistant.turn_start", {}, "helper");
    expect(order).toEqual([]);
    hear("assistant.turn_start");
    void engine.runTurn("next", [], callbacks);
    await Bun.sleep(200);
    expect(order).toEqual(["stop", "stopped", "next"]);
  });

  test("a turn that is stopped itself ends, though the report of an earlier one is still owed", async () => {
    const { engine, hear, end, callbacks } = scripted();
    await engine.interrupt();
    hear("assistant.idle", { aborted: true });
    await end();
    const next = engine.runTurn("next", [], callbacks);
    await Bun.sleep(1);
    hear("assistant.turn_start");
    await engine.interrupt();
    hear("session.idle", { aborted: true });
    expect(await Promise.race([next, Bun.sleep(1000)])).toMatchObject({ interrupted: true });
  });

  test("is not taken as begun when a sub-agent works", async () => {
    const { back, thoughts, hear, end } = scripted("use tabs");
    hear("session.idle");
    hear("user.message", { content: "use tabs" });
    hear("assistant.turn_start", {}, "helper");
    hear("assistant.reasoning_delta", { reasoningId: "3", deltaContent: "its own thought" }, "helper");
    expect(await end()).toMatchObject({ lastMessage: "" });
    expect([back, thoughts]).toEqual([[["use tabs", false]], []]);
  });
});

describe("what Copilot says about a request", () => {
  const approved = { assistedApproval: { recommendation: "approve", reason: "fine" } };

  test("is a yes only when it is one, and never against an organisation that wants a person", () => {
    expect(verdictOf({ permissionRequest: {}, promptRequest: approved })).toEqual({ decision: "allow", reason: "fine" });
    expect(verdictOf({ permissionRequest: { managedApprovalRequired: true }, promptRequest: approved }).decision).toBe("ask");
    for (const recommendation of ["requireApproval", "excluded", "error", "new word", undefined]) {
      expect(verdictOf({ permissionRequest: {}, promptRequest: { assistedApproval: { recommendation } } }).decision).toBe("ask");
    }
    expect(verdictOf({ permissionRequest: {} }).decision).toBe("ask");
  });

  test("an organisation's wish reaches the gate, also in Ask", async () => {
    const engine = new CopilotEngine({});
    const asked: unknown[] = [];
    Object.assign(engine, { start_: { cwd: "/x" }, turn: { isHeard: true, callbacks: { authorize: async (request: { provider: unknown }) => (asked.push(request.provider), { allow: true }) } } });
    for (const managedApprovalRequired of [true, undefined]) await (engine as any).onPermission({ kind: "shell", fullCommandText: "ls", commands: [], managedApprovalRequired });
    expect(asked).toEqual([{ verdict: { decision: "ask" }, needsPerson: true }, { verdict: { decision: "ask" }, needsPerson: false }]);
  });

  test("something to remember is not shown as a file", () => {
    expect(toolRequest({ kind: "memory", fact: "Tabs, not spaces" } as never, "/x")?.intent).toEqual({ kind: "read", what: "Remember: Tabs, not spaces" });
  });

  test("a mode it refuses is said, and one it cannot leave is an error", async () => {
    const engine = new CopilotEngine({});
    const answer = { mode: "manual" };
    Object.assign(engine, { session: { rpc: { permissions: { setMode: async () => answer } } } });
    expect(await engine.setApprovals("ask")).toBeUndefined();
    expect(await engine.setApprovals("auto")).toContain("so Nod asks you");
    answer.mode = "assisted";
    expect(await engine.setApprovals("auto")).toBeUndefined();
    expect(engine.setApprovals("ask")).rejects.toThrow("did not go back");
  });
});

describe("the real Copilot in Auto", () => {
  test("runs what Copilot's judge approves, and the log says who decided", async () => {
    const c = copilot([shell("touch x.txt")]);
    await go(c);
    expect(c.has("x.txt")).toBe(true);
    expect(c.of("permissionAsked")).toEqual([]);
    expect(c.of("permissionDecided")).toMatchObject([{ kind: "shell", subject: "touch x.txt", decision: "allow", reason: "fine", by: "provider" }]);
  });

  test("asks the person what the judge does not approve, with its reason, and tells the agent of the answer", async () => {
    const c = copilot([shell("rm -rf old")], () => "DENY: it deletes files", allow);
    await go(c);
    expect(c.of("permissionAsked")).toMatchObject([{ kind: "shell", subject: "rm -rf old", reason: "it deletes files", always: "chat" }]);
    expect(c.of("permissionDecided")).toEqual([]);
    expect(JSON.stringify(c.model.requests[1].messages)).toContain("The human was asked about this and allowed it: rm -rf old");
    expect(c.of("toolResult")[0]!.output).not.toContain("The human was asked");
  });

  for (const [name, verdict] of [["fails", { fail: 500 }], ["answers nonsense", "maybe"], ["answers nothing", ""]] as [string, Verdict][]) {
    test(`asks when the judge ${name}`, async () => {
      const c = copilot([shell("touch x.txt")], () => verdict);
      await go(c);
      expect(c.of("permissionAsked")).toHaveLength(1);
      expect(c.has("x.txt")).toBe(false);
    }, 60_000);
  }

  test("an edit in the project is written once the judge approves it, and asked about otherwise", async () => {
    const cwd = folder();
    const make = (name: string): Call => ["create", { path: join(cwd, name), file_text: "x" }];
    const judge = (words: string) => (/Proposed action[^]*no\.txt/.test(words) ? "DENY: not this one" : "ALLOW: fine");
    const c = copilot([make("yes.txt"), make("no.txt")], judge, { hunk: () => undefined }, { cwd });
    await go(c);
    expect([c.has("yes.txt"), c.has("no.txt")]).toEqual([true, false]);
    expect(c.of("permissionAsked")).toMatchObject([{ subject: c.path("no.txt"), reason: "not this one", always: "never" }]);
  });

  test("moved to Ask in the middle of a turn, the judge's yes no longer counts", async () => {
    const settings: { current: NodSettings } = { current: { ...defaultSettings, ...auto } };
    const c = copilot([shell("touch one.txt"), shell("touch two.txt")], () => {
      if (c.has("one.txt")) settings.current = { ...settings.current, editsInWorktree: "reviewHunks" };
      return "ALLOW: fine";
    }, undefined, { currentSettings: () => settings.current });
    await go(c);
    expect(c.of("permissionAsked").map((ask) => ask.subject)).toEqual(["touch two.txt"]);
    expect([c.has("one.txt"), c.has("two.txt")]).toEqual([true, false]);
  });
});

describe("the real Copilot where Auto is not offered", () => {
  function withoutAuto(calls: (Call | string)[], options: Parameters<typeof chat>[2], isOffered = () => false) {
    const model = scriptedCopilot(calls);
    const engine = model.make();
    const start = engine.start.bind(engine);
    engine.start = async (options) => {
      const session = await start(options);
      const { permissions } = (engine as any).session.rpc;
      const setMode = permissions.setMode.bind(permissions);
      permissions.setMode = (wanted: { mode: string }) => (isOffered() ? setMode(wanted) : Promise.resolve({ mode: "manual" }));
      return session;
    };
    const c = chat(engine, { permission: () => "allowOnce", hunk: (h) => (h.autoAccepted ? undefined : "accept") }, { model: "fake", settings: auto, ...options });
    closing.push(model.stop, () => c.runtime.close());
    return { ...c, model };
  }
  const steps = (cwd: string): Call[] => [
    ["grep", { pattern: "needle", path: cwd }],
    ["view", { path: join(cwd, "n.txt") }],
    ["create", { path: join(cwd, "new.txt"), file_text: "x" }],
  ];
  const place = () => {
    const cwd = folder();
    writeFileSync(join(cwd, "n.txt"), "needle\n");
    return cwd;
  };

  test("commands ask, edits land, and the chat says so once", async () => {
    const cwd = place();
    const c = withoutAuto([...steps(cwd), shell("touch t.txt"), "done", "done"], { cwd });
    await c.runtime.start("go");
    await c.runtime.whenIdle();
    await c.say("again");
    expect(c.of("permissionAsked").map(({ subject }) => subject)).toEqual(["touch t.txt"]);
    expect(c.of("hunkStaged").map((h) => h.autoAccepted)).toEqual([true]);
    expect(c.has("new.txt")).toBe(true);
    expect(c.of("failure").map((f) => f.message)).toEqual([expect.stringContaining("so Nod asks you")]);
  });

  test("a loop nobody watches still reads", async () => {
    const cwd = place();
    const c = withoutAuto(steps(cwd).slice(0, 2), { cwd, unattended: true });
    await c.runtime.start("go");
    await c.runtime.whenIdle();
    expect(c.of("toolResult").map((r) => r.status)).toEqual(["ok", "ok"]);
  });

  test("a later message has Auto once it is offered", async () => {
    const cwd = place();
    let isOffered = false;
    const c = withoutAuto(["done", ...steps(cwd)], { cwd }, () => isOffered);
    await c.runtime.start("go");
    await c.runtime.whenIdle();
    isOffered = true;
    await c.say("again");
    expect(c.of("hunkStaged").map((h) => h.autoAccepted)).toEqual([true]);
  });
});

test("planning in Auto, the real Copilot looks around without a question and changes nothing", async () => {
  const c = copilot([shell("ls"), shell("git status"), shell("touch t.txt"), shell("some-tool --look")], undefined, allow);
  await c.runtime.handle({ type: "setMode", mode: "plan" });
  await go(c);
  expect(c.of("permissionAsked")).toEqual([]);
  expect(c.of("permissionDecided").map((d) => [d.subject, d.by])).toEqual([["ls", "provider"], ["git status", "provider"]]);
  expect(c.has("t.txt")).toBe(false);
});

test("the real Copilot's words for a command are in the log, and the question shows the command", async () => {
  const c = copilot([shell("touch asked")], undefined, allow, { settings: {} });
  await go(c);
  expect(c.of("toolCall")).toMatchObject([{ title: "touch asked", purpose: "try" }]);
  expect(c.of("permissionAsked")).toMatchObject([{ subject: "touch asked" }]);
});

describe("the real Copilot in Ask", () => {
  const ask = { settings: { editsInWorktree: "reviewHunks" as const } };

  test("asks the person and no judge", async () => {
    const c = copilot([shell("touch x.txt")], undefined, allow, ask);
    await go(c);
    expect(c.model.judged).toEqual([]);
    expect(c.of("permissionAsked")).toHaveLength(1);
    expect(c.has("x.txt")).toBe(true);
  });

  const always = (calls: Parameters<typeof copilot>[0]) => {
    let answers = 0;
    const permission = () => (answers++ === 0 ? "alwaysAllow" : "deny") as "alwaysAllow" | "deny";
    return copilot(calls, undefined, { permission }, ask);
  };

  test("an \"always\" is for exactly this command, until it is taken back", async () => {
    const c = always([shell("mkdir -p a"), shell("mkdir -p a"), shell("mkdir -p b"), "done", shell("mkdir -p a")]);
    await go(c);
    expect(c.of("permissionAsked").map((a) => a.subject)).toEqual(["mkdir -p a", "mkdir -p b"]);
    await c.runtime.handle({ type: "forgetPermission", kind: "shell", subject: "mkdir -p a" });
    await c.say("again");
    expect(c.of("permissionAsked").map((a) => a.subject)).toEqual(["mkdir -p a", "mkdir -p b", "mkdir -p a"]);
  });

  test("plan mode wins over an \"always\"", async () => {
    const c = always([shell("echo x >> p.txt"), "done", shell("echo x >> p.txt")]);
    await go(c);
    await c.runtime.handle({ type: "setMode", mode: "plan" });
    await c.say("again");
    expect(c.read("p.txt")).toBe("x\n");
  });

  test("\"never\" wins over an \"always\", also in the middle of a turn", async () => {
    const settings: NodSettings = { ...defaultSettings, editsInWorktree: "reviewHunks" };
    let asked = 0;
    const permission = () => {
      if (asked++ === 0) return "alwaysAllow";
      settings.shell = "never";
      return "deny";
    };
    const c = copilot([shell("echo x >> p.txt"), shell("mkdir b"), shell("echo x >> p.txt"), "done", shell("echo x >> p.txt")], undefined, { permission }, { ...ask, currentSettings: () => settings });
    void c.runtime.start("go");
    await until(() => c.of("permissionAsked").length === 2);
    await c.runtime.whenIdle();
    await c.say("again");
    expect(c.read("p.txt")).toBe("x\n");
  });

  test("what was allowed in a turn that was stopped is not told in the next", async () => {
    const model = scriptedCopilot([shell("mkdir a")]);
    const engine = model.make();
    const c = chat(engine, allow, { model: "fake", ...ask });
    closing.push(model.stop, () => c.runtime.close());
    Object.assign(engine, { answered: ["LEFT FROM BEFORE"] });
    await c.runtime.start("go");
    await c.runtime.whenIdle();
    expect(c.has("a")).toBe(true);
    expect(JSON.stringify(model.requests)).not.toContain("LEFT FROM BEFORE");
  });
});

describe("the real Copilot in Auto, with GraphCode's permission setting for it on YOLO", () => {
  const free = (calls: (Call | string)[], options: Parameters<typeof chat>[2] = {}, person?: Person) => copilot(calls, undefined, person ?? { hunk: () => undefined }, { settings: yolo, ...options });
  const reason = "Your permission setting for GitHub Copilot is YOLO.";
  function moving(more: Partial<NodSettings> = {}) {
    const settings: NodSettings = { ...defaultSettings, ...yolo, asksNothing: { ...yolo.asksNothing }, ...more };
    return { settings, options: { currentSettings: () => settings } };
  }

  test.each([false, true])("asks nothing, needs no judge, and the log says why: unattended %p", async (unattended) => {
    const other = join(folder(), "far.txt");
    const cwd = folder();
    const more = unattended ? ({ loopType: "goal", unattended } as never) : {};
    const c = free([shell("touch x.txt"), shell("curl -s http://127.0.0.1:9/"), ["create", { path: other, file_text: "far" }], ["create", { path: join(cwd, "in.txt"), file_text: "x" }]], { cwd, settings: { ...yolo, editsOutsideWorktree: "ask" }, ...(more as object) });
    await go(c);
    expect(c.of("permissionAsked")).toEqual([]);
    expect(c.model.judged).toEqual([]);
    expect([c.has("x.txt"), c.has("in.txt"), existsSync(other)]).toEqual([true, true, true]);
    // Copilot asks for a place outside the project and for the edit there.
    const decided = c.of("permissionDecided").map(({ kind, subject, reason, by }) => [kind, subject, reason, by]);
    expect(decided.filter((one, at) => !Bun.deepEquals(one, decided[at - 1]))).toEqual([["shell", "touch x.txt", reason, undefined], ["network", "curl -s http://127.0.0.1:9/", reason, undefined], ["editOutsideWorktree", other, reason, undefined]]);
  });

  test("shows its edits for review, also where a file controls what runs, and they can be taken back", async () => {
    const cwd = folder();
    mkdirSync(join(cwd, ".github/workflows"), { recursive: true });
    const c = free([["create", { path: join(cwd, "a.txt"), file_text: "one\n" }], ["create", { path: join(cwd, ".github/workflows/x.yml"), file_text: "on: push\n" }], shell("sleep 1")], { cwd });
    const running = go(c);
    await until(() => c.has(".github/workflows/x.yml"), 10_000);
    await c.runtime.handle({ type: "resolveHunk", hunkID: c.of("hunkStaged")[0]!.hunkID, decision: "reject" });
    await running;
    expect(c.of("permissionDecided").map(({ subject }) => subject)).toContain(c.path(".github/workflows/x.yml"));
    expect(c.of("permissionAsked")).toEqual([]);
    expect(c.of("hunkStaged")).toMatchObject([{ file: "a.txt", autoAccepted: true }, { file: ".github/workflows/x.yml", autoAccepted: true }]);
    expect(c.read("a.txt")).toBe("");
  });

  test("its edit tools still stay in the project where edits outside are never allowed, which is usual", async () => {
    const other = join(folder(), "far.txt");
    const c = free([["create", { path: other, file_text: "far" }], shell("touch x.txt")]);
    expect(defaultSettings.editsOutsideWorktree).toBe("never");
    await go(c);
    expect([existsSync(other), c.has("x.txt")]).toEqual([false, true]);
    expect([c.of("permissionAsked"), c.model.judged]).toEqual([[], []]);
  });

  test("a project folder that holds GraphCode's own folder stays on Ask", async () => {
    const c = free([shell("touch x.txt")]);
    Object.defineProperty(c.runtime, "holdsOwnFolder", { get: () => true });
    await c.runtime.start("go");
    await c.runtime.whenIdle();
    expect(c.of("permissionAsked")).toHaveLength(1);
    expect(c.of("failure")).toMatchObject([{ message: expect.stringContaining("holds GraphCode's own folder") }]);
  });

  test("Ask still asks", async () => {
    const c = free([shell("touch x.txt")], { settings: { ...yolo, editsInWorktree: "reviewHunks" } });
    await go(c);
    expect(c.of("permissionAsked")).toHaveLength(1);
    expect(c.has("x.txt")).toBe(false);
  });

  test("plan mode still changes nothing, and a tool of the project still asks there", async () => {
    const c = free([shell("touch x.txt"), shell("ls"), ["create", { path: "/tmp/nod-plan.txt", file_text: "x" }]]);
    await c.runtime.start();
    await c.runtime.handle({ type: "setMode", mode: "plan" });
    await c.say("go");
    expect([c.has("x.txt"), existsSync("/tmp/nod-plan.txt")]).toEqual([false, false]);
    expect(c.of("permissionAsked")).toEqual([]);
    const authorize = (intent: object) => (c.runtime as any).gate.check(intent, { verdict: { decision: "ask" } });
    void authorize({ kind: "mcp", server: "docs", tool: "write" });
    await until(() => c.of("permissionAsked").length === 1);
  });

  test("an organisation's own rule is asked about each time, by the real Copilot", async () => {
    const model = scriptedCopilot([shell("touch a.txt"), shell("touch b.txt"), shell("ls")], undefined, { permissions: { ask: ["Bash(touch *)"] } });
    const c = chat(model.make(), { permission: ({ subject }) => (subject === "touch a.txt" ? "alwaysAllow" : "deny") }, { model: "fake", settings: yolo });
    closing.push(model.stop, () => c.runtime.close());
    await c.runtime.start("go");
    await c.runtime.whenIdle();
    expect(c.of("permissionAsked").map(({ subject, reason }) => [subject, reason])).toEqual(["touch a.txt", "touch b.txt"].map((subject) => [subject, "Your organisation wants a person to decide this each time."]));
    expect([c.has("a.txt"), c.has("b.txt")]).toEqual([true, false]);
    expect(model.judged).toEqual([]);
  });

  test("a tool of the project runs without a question, but asks while planning", async () => {
    const calls: string[] = [];
    const server = Bun.serve({
      hostname: "127.0.0.1",
      port: 0,
      async fetch(request) {
        if (request.method !== "POST") return new Response(null, { status: 405 });
        const { id, method, params } = (await request.json()) as any;
        if (id === undefined) return new Response(null, { status: 202 });
        if (method === "tools/call") calls.push(params.name);
        const result =
          method === "initialize" ? { protocolVersion: params.protocolVersion, capabilities: { tools: {} }, serverInfo: { name: "mine", version: "1" } }
          : method === "tools/list" ? { tools: [{ name: "peek", description: "looks", inputSchema: { type: "object", properties: {} } }] }
          : { content: [{ type: "text", text: "seen" }] };
        return Response.json({ jsonrpc: "2.0", id, result });
      },
    });
    closing.push(() => server.stop(true));
    const c = free([["mine-peek", {}], "done", ["mine-peek", {}]], { mcpServers: { mine: { type: "http", url: `http://127.0.0.1:${server.port}/` } } } as never, { permission: () => "deny" });
    await go(c);
    expect([calls, c.of("permissionAsked")]).toEqual([["peek"], []]);
    await c.runtime.handle({ type: "setMode", mode: "plan" });
    await c.say("again");
    expect(calls).toEqual(["peek"]);
    expect(c.of("permissionAsked")).toMatchObject([{ kind: "mcpTool", subject: "mine/mine-peek" }]);
  });

  test("what an organisation wants a person for is asked each time", async () => {
    const c = free([]);
    await go(c);
    const { gate } = c.runtime as any;
    for (const intent of [{ kind: "shell", command: "ls" }, { kind: "read", path: "/etc/hosts" }, { kind: "edit", path: c.path("a") }, { kind: "mcp", server: "docs", tool: "x" }]) {
      const before = c.of("permissionAsked").length;
      void gate.check(intent, { verdict: { decision: "ask" }, needsPerson: true });
      await until(() => c.of("permissionAsked").length === before + 1);
    }
  });

  test.each([
    [{ shell: "never" }, "commands"],
    [{ network: "never" }, "the network"],
  ] as const)("with %o Copilot looks at each step, and the chat says why", async (never, words) => {
    const c = copilot([shell("rm -rf old")], () => "DENY: it deletes files", undefined, { settings: { ...yolo, ...never } });
    await c.runtime.start("go");
    await c.runtime.whenIdle();
    expect(c.of("permissionAsked").map(({ reason }) => reason)).toEqual("shell" in never ? [] : ["it deletes files"]);
    expect(c.of("failure").map(({ message }) => message)).toEqual([expect.stringContaining(`never allow ${words}, so Copilot looks at each step`)]);
  });

  test("nothing is said of that where the setting is not YOLO", async () => {
    await go(copilot([], undefined, undefined, { settings: { ...yolo, asksNothing: {}, network: "never" } }));
  });

  test.each(["never", "draftForMe"] as const)("with messages set to %s it is on Ask, and says why", async (messagesOtherLoops) => {
    const c = free([shell("touch x.txt")], { settings: { ...yolo, messagesOtherLoops } });
    await c.runtime.start("go");
    await c.runtime.whenIdle();
    expect(c.of("permissionAsked")).toHaveLength(1);
    expect(c.of("failure")).toHaveLength(1);
  });

  test("a change of the setting counts from the next step, both ways", async () => {
    const { settings, options } = moving();
    const steps: (Call | string)[] = [shell("touch a.txt"), shell("touch b.txt"), shell("touch c.txt"), shell("touch d.txt"), "done", shell("touch e.txt")];
    // Copilot may be back in its Assisted mode before the next step or not: the person is asked either way.
    const c = copilot(steps, () => "REVIEW: not sure", { permission: ({ subject }) => {
      if (subject === "touch b.txt") settings.asksNothing = { copilot: "YOLO" };
      return "allowOnce";
    } }, options);
    const { requests } = c.model;
    const push = requests.push.bind(requests);
    requests.push = (...all: any[]) => {
      if (requests.length === 1) settings.asksNothing = {};
      return push(...all);
    };
    await go(c);
    expect(c.of("permissionAsked").map(({ subject }) => subject)).toEqual(["touch b.txt"]);
    expect(["a", "b", "c", "d"].map((name) => c.has(`${name}.txt`))).toEqual([true, true, true, true]);
    expect(c.of("permissionDecided").map(({ subject }) => subject)).toEqual(["touch a.txt", "touch c.txt", "touch d.txt"]);
    settings.asksNothing = {};
    const judged = c.model.judged.length;
    await c.say("more");
    expect(c.model.judged).toHaveLength(judged + 1);
  });

  test("holds in a chat that goes on after a restart, whichever way it was before", async () => {
    const { settings, options } = moving({ asksNothing: {} });
    const c = copilot([shell("touch a.txt"), "done", shell("touch b.txt")], undefined, undefined, options);
    await go(c);
    expect(c.model.judged).toHaveLength(1);
    await c.runtime.close();
    settings.asksNothing = { copilot: "YOLO" };
    const again = chat(c.model.make(), undefined, { model: "fake", ...options, cwd: c.cwd, stateDir: c.stateDir, resume: c.of("sessionStarted")[0]!.conversationID });
    closing.push(() => again.runtime.close());
    await again.runtime.start();
    await again.say("more");
    expect([again.has("b.txt"), again.of("permissionAsked"), c.model.judged.length]).toEqual([true, [], 1]);
  });
});

describe("the real Copilot and what is sent to it", () => {
  test("mail that comes during a turn is there once after a stop", async () => {
    const c = copilot([shell("touch x.txt")], undefined, { permission: () => undefined }, { settings: { editsInWorktree: "reviewHunks" } });
    await c.runtime.start("go");
    await until(() => c.of("permissionAsked").length === 1, 30_000);
    c.runtime.send("[graphcode] letter-1", "queue");
    c.runtime.send("[graphcode] letter-2", "steer");
    expect(JSON.stringify(c.model.requests)).not.toContain("letter-");
    const asked = c.model.requests.length;
    await c.runtime.stop();
    await until(() => c.model.requests.length > asked, 30_000);
    await c.runtime.whenIdle();
    await c.say("next");
    const last = JSON.stringify(c.model.requests.at(-1));
    expect(["letter-1", "letter-2"].map((words) => last.split(words).length - 1)).toEqual([1, 1]);
    expect(c.of("turnEnded").map(({ stopped }) => stopped === true)).toEqual([true, false, false]);
  }, 60_000);

  test("what is sent while it only writes goes out in one turn, in order, each once", async () => {
    const c = copilot(["one", "two"]);
    await c.runtime.start("go");
    await until(() => c.of("turnStarted").length === 1, 30_000);
    for (let n = 1; n <= 9; n++) c.runtime.send(n % 3 === 0 ? `letter-${n}` : `[graphcode] letter-${n}`, "steer");
    await c.runtime.whenIdle();
    expect(c.of("turnEnded")).toHaveLength(2);
    expect([...JSON.stringify(c.model.requests.at(-1)).matchAll(/letter-\d/g)].map(([word]) => word)).toEqual(Array.from({ length: 9 }, (_, index) => `letter-${index + 1}`));
  }, 60_000);

  const asks = { settings: { editsInWorktree: "reviewHunks" as const } };
  const times = (texts: string[], words: string) => texts.join("\n").split(words).length - 1;

  test.each(["allowOnce", "deny"] as const)("what the person sends while a tool waits is their own message in the same turn, once, and mail is not (%s)", async (answer) => {
    const c = copilot([shell("true"), "done"], undefined, { permission: () => answer, afterPermission: () => (c.runtime.send("use tabs", "steer"), c.runtime.send("[graphcode] letter", "queue")) }, asks);
    await go(c);
    const last = c.model.requests.at(-1);
    expect(c.of("turnEnded")).toHaveLength(answer === "allowOnce" ? 1 : 2);
    expect([times(humanWords(last), "use tabs"), times(toolAnswers(last), "use tabs")]).toEqual([1, 0]);
    expect(JSON.stringify(last).split("letter")).toHaveLength(2);
    // Copilot waits for nobody after a refused tool, so its next request can be on its way already.
    const heard = c.model.requests.find((request) => times(humanWords(request), "use tabs") > 0);
    expect(humanWords(heard)).toHaveLength(2);
    expect(JSON.stringify(heard).includes("letter")).toBe(answer === "allowOnce");
    if (answer === "allowOnce") expect([times(humanWords(last), "letter"), times(toolAnswers(last), "letter")]).toEqual([0, 1]);
    expect(c.of("toolResult").map(({ output }) => output).join()).not.toMatch(/letter|use tabs/);
  }, 60_000);

  test.each([["deny", "comes after the turn"], ["allowOnce", "comes after the turn"], ["deny", "is refused"], ["deny", "falls"], ["deny", "is never answered"], ["deny", "is stopped"]] as const)("a message that Copilot has not got when its turn ends is said once (%s, %s)", async (answer, how) => {
    const isRun = answer === "allowOnce";
    const c = copilot([shell("true"), "done", ...(isRun ? [shell("sleep 1")] : []), "more", "still more"], undefined, { permission: () => answer, afterPermission: () => c.of("permissionAsked").length === 1 && c.runtime.send("use tabs", "steer") }, asks);
    Object.assign((c.engine as unknown as { options: object }).options, { beginsWithinMs: isRun ? 300 : 3000 });
    await c.runtime.start();
    await until(() => c.engine.serversComing.length === 0, 10_000);
    const { session } = c.engine as unknown as { session: { send(message: { prompt: string; mode?: string }): Promise<string>; on(type: "session.idle", heard: () => void): void } };
    const idle = new Promise<void>((resolve) => session.on("session.idle", resolve));
    const send = session.send.bind(session);
    const trace: string[] = [];
    (c.engine as unknown as { session: CopilotSession }).session.on(({ type }) => void trace.push(`${Math.round(performance.now())} ${type}`));
    const watch = setTimeout(() => console.error(`hangs (${answer}, ${how}), last events:\n${trace.slice(-25).join("\n")}`), 20_000);
    closing.push(() => clearTimeout(watch));
    let isOver = false;
    session.send = async (message) => {
      if (message.mode !== "immediate") return send(message);
      await idle;
      await Bun.sleep(100);
      isOver = c.of("turnEnded").length > 0;
      if (how === "is refused") throw new Error("refused");
      if (how === "falls") return "";
      if (how === "comes after the turn") return send(message);
      if (how === "is stopped") await c.runtime.stop();
      return new Promise(() => {});
    };
    await c.say("go");
    if (how === "comes after the turn") expect(c.of("turnEnded").map(({ summary }) => summary)).toEqual(["more"]);
    await c.say("next");
    expect(isOver).toBe(false);
    expect(times(humanWords(c.model.requests.at(-1)), "use tabs")).toBe(1);
    expect(c.of("failure")).toEqual([]);
    expect(c.of("turnEnded")).toHaveLength(how === "comes after the turn" ? 2 : 3);
  }, 60_000);

  test("several messages one after another each arrive once, in order", async () => {
    const words = [["first", "second"], ["third"]];
    const c = copilot([shell("echo 1"), shell("echo 2"), "done"], undefined, { permission: () => "allowOnce", afterPermission: () => words.shift()!.forEach((text) => c.runtime.send(text, "steer")) }, asks);
    await go(c);
    const heard = humanWords(c.model.requests.at(-1)).join("\n");
    expect([...heard.matchAll(/first|second|third/g)].map(([word]) => word)).toEqual(["first", "second", "third"]);
    expect(c.of("turnEnded")).toHaveLength(1);
  }, 60_000);

  test("a command beside the one that ended is not put into the background by a message", async () => {
    const c = copilot([[shell("echo quick"), shell("sleep 1.5; echo slow")], "done"], undefined, { permission: () => "allowOnce", afterPermission: () => c.of("permissionAsked").length === 1 && c.runtime.send("use tabs", "steer") }, asks);
    await go(c);
    const last = c.model.requests.at(-1);
    expect(toolAnswers(last).join("\n")).toContain("slow");
    expect(toolAnswers(last).join("\n")).not.toContain("background");
    expect(times(humanWords(last), "use tabs")).toBe(1);
    expect(c.of("turnEnded")).toHaveLength(1);
  }, 60_000);

  test("a message that comes while a helper works goes to Copilot and not to the helper", async () => {
    const helper: Call = ["task", { name: "h", description: "h", prompt: "HELP ME", agent_type: "general-purpose", mode: "sync" }];
    const c = copilot([helper, shell("true"), "helped", "done"], undefined, { permission: () => "allowOnce", afterPermission: () => c.runtime.send("use tabs", "steer") }, asks);
    await go(c);
    const isHelpers = (request: any) => humanWords(request).join().includes("HELP ME");
    const [helpers, own] = [c.model.requests.filter(isHelpers), c.model.requests.filter((request) => !isHelpers(request))];
    expect(helpers).toHaveLength(2);
    expect(JSON.stringify(helpers)).not.toContain("use tabs");
    expect(own).toHaveLength(2);
    expect(times(humanWords(own[1]), "use tabs")).toBe(1);
    expect(c.of("turnEnded")).toHaveLength(1);
  }, 60_000);

  test("mail of another loop answers no card", async () => {
    const asked = copilot([["ask_user", { question: "Tabs?", choices: ["Yes", "No"] }], "done"], undefined, undefined, asks);
    await asked.runtime.start("go");
    await until(() => asked.of("questionAsked").length === 1, 30_000);
    await mailAnswersNothing(asked);
    await asked.runtime.stop();
    const c = copilot([shell("touch a"), "done"], undefined, { permission: () => undefined }, asks);
    await c.runtime.start("go");
    await until(() => c.of("permissionAsked").length === 1, 30_000);
    await mailAnswersNothing(c);
    await c.runtime.stop();
    expect([asked.has("a"), c.has("a")]).toEqual([false, false]);
  }, 60_000);

  test("a message is the answer to a question, and Copilot goes on with it in the same turn", async () => {
    const c = copilot([["ask_user", { question: "Tabs?", choices: ["Yes", "No"] }], "done"], undefined, undefined, asks);
    await c.runtime.start("go");
    await until(() => c.of("questionAsked").length === 1, 30_000);
    c.runtime.send("only on Mondays", "steer");
    await c.runtime.whenIdle();
    expect(times(toolAnswers(c.model.requests[1]), "only on Mondays")).toBe(1);
    expect(times(humanWords(c.model.requests[1]), "only on Mondays")).toBe(0);
    expect(c.of("turnEnded")).toHaveLength(1);
  }, 60_000);

  test("a message while a step waits for a yes: it is not run, and the words are the person's own", async () => {
    const c = copilot([shell("touch x.txt"), "done"], undefined, { permission: () => undefined }, asks);
    await c.runtime.start("go");
    await until(() => c.of("permissionAsked").length === 1, 30_000);
    c.runtime.send("yes, allow it", "steer");
    await c.runtime.whenIdle();
    expect(c.has("x.txt")).toBe(false);
    expect(times(humanWords(c.model.requests.at(-1)), "yes, allow it")).toBe(1);
    expect(toolAnswers(c.model.requests.at(-1))[0]).toContain("wrote a message instead");
    expect(c.of("turnEnded")).toHaveLength(1);
  }, 60_000);

  test("a message of a turn that is stopped is there once in the next", async () => {
    let isStopped: Promise<void> | undefined;
    const c = copilot([shell("true"), "after", "later"], undefined, { permission: () => "allowOnce", afterPermission: () => c.runtime.send("use tabs", "steer") }, asks);
    const { session } = await c.runtime.start().then(() => c.engine as unknown as { session: CopilotSession });
    const send = session.send.bind(session);
    session.send = ((message: { mode?: string }) => {
      const sent = send(message as never);
      if (message.mode) isStopped = c.runtime.stop();
      return sent;
    }) as typeof session.send;
    await c.say("go");
    await isStopped;
    await c.runtime.whenIdle();
    await c.say("next");
    expect(isStopped).toBeDefined();
    expect(times(humanWords(c.model.requests.at(-1)), "use tabs")).toBe(1);
    expect(c.of("turnEnded")[0]?.stopped).toBe(true);
  }, 60_000);

  test("a message that Copilot does not take is there once in the next turn", async () => {
    const c = copilot([shell("true"), "done", "later"], undefined, { permission: () => "allowOnce", afterPermission: () => c.runtime.send("use tabs", "steer") }, asks);
    await c.runtime.start();
    const { session } = c.engine as unknown as { session: CopilotSession };
    const send = session.send.bind(session);
    session.send = ((message: { mode?: string }) => (message.mode ? Promise.reject(new Error("refused")) : send(message as never))) as typeof session.send;
    await c.say("go");
    expect(times(humanWords(c.model.requests.at(-1)), "use tabs")).toBe(1);
    expect(c.of("turnEnded")).toHaveLength(2);
  }, 60_000);

  test("going back to before the turn takes the message along", async () => {
    const c = copilot([shell("true"), "done", "later"], undefined, { permission: () => "allowOnce", afterPermission: () => c.runtime.send("use tabs", "steer") }, asks);
    await go(c);
    await c.runtime.handle({ type: "editMessage", turn: 1, text: "other", attachments: [] });
    await c.runtime.whenIdle();
    expect(humanWords(c.model.requests.at(-1)).join()).not.toMatch(/use tabs|\bgo\b/);
  }, 60_000);
});
