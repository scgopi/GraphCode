import { afterEach, describe, expect, test } from "bun:test";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { CopilotEngine, type CopilotEngineOptions } from "../src/copilotEngine";
import { HungServers, markOf } from "../src/hungServers";
import { comingLine, heldLine, ServerStart, waitForServer } from "../src/serverStart";
import { chat } from "./engineChat";
import { until } from "./fakeEngine";
import { scriptedCopilot, type Call } from "./scriptedCopilot";
import { signInServer } from "./signInServer";
import { gatedServer, programServer } from "./slowServers";

const closing: (() => unknown)[] = [];
afterEach(async () => {
  for (const close of closing.splice(0).reverse()) await close();
});

const untilReady: Call = ["bash", { command: "until [ -f ready ]; do sleep 0.1; done", description: "wait" }];

function setUp(calls: (Call | string)[], options: Partial<CopilotEngineOptions> = {}) {
  const model = scriptedCopilot(calls);
  closing.push(model.stop);
  const gated = (tool: string) => {
    const server = gatedServer(tool);
    closing.push(server.stop);
    return server;
  };
  const inSettings = (servers: object, more: object = {}) => {
    const file = join(model.home, "mcp-config.json");
    writeFileSync(file, JSON.stringify({ mcpServers: servers }));
    writeFileSync(join(model.home, "settings.json"), JSON.stringify(more));
    return () => readFileSync(file, "utf8");
  };
  /** Changes what the program says it finds. */
  const finding = (engine: object, change: (found: { servers: object[] }) => { servers: object[] }) => {
    const one = engine as { makeClient(cwd: string): any };
    const make = one.makeClient.bind(one);
    one.makeClient = (cwd) => {
      const client = make(cwd);
      const start = client.start.bind(client);
      client.start = async () => {
        await start();
        const discover = client.rpc.mcp.discover;
        client.rpc.mcp.discover = async (where: object) => change(await discover(where));
      };
      return client;
    };
  };
  /** On a busy Mac a server can begin before the first message is out, which Copilot then holds. */
  const startAfterMessage = (engine: CopilotEngine) => ((engine as any).whenMessageIsOut = () => until(() => model.requests.length > 0, 20_000));
  const begin = (mcpServers: object = {}, before: object = {}) => {
    const engine = model.makeKeeping(true, options);
    const c = chat(engine, { permission: () => "allowOnce" }, { model: "fake", settings: { editsInWorktree: "reviewHunks" }, mcpServers, ...before } as any);
    closing.push(() => c.runtime.close());
    const tools = (at: number) => model.requests[at].tools.map((one: any) => one.function.name) as string[];
    return { ...c, engine, tools, coming: () => engine.serversComing, ready: () => writeFileSync(c.path("ready"), "") };
  };
  return { model, gated, inSettings, finding, begin, startAfterMessage, program: (tool: string, hangs = false) => programServer(model.home, tool, hangs) };
}

test("no server is switched on before the session can take it", async () => {
  const ready = Promise.withResolvers<void>();
  const switchedOn: string[] = [];
  const engine = new CopilotEngine({ serverWaits: { first: 50 } }) as any;
  engine.config = { mcp: { disabledServers: ["mine"] } };
  engine.use({
    on: () => {},
    rpc: {
      tools: { initializeAndValidate: () => ready.promise },
      mcp: { enable: async ({ serverName }: { serverName: string }) => void switchedOn.push(serverName) },
    },
  });
  await Bun.sleep(20);
  expect(switchedOn).toEqual([]);
  ready.resolve();
  await until(() => switchedOn.length === 1, 2000);
});

test("a message on its way goes out before any server is switched on", async () => {
  const switchedOn: string[] = [];
  let tell = (_: object) => {};
  const engine = new CopilotEngine({}) as any;
  engine.config = { mcp: { disabledServers: ["mine"] } };
  engine.start_ = { cwd: "/" };
  engine.use({
    on: (listener: typeof tell) => (tell = listener),
    send: async () => {},
    rpc: {
      tools: { initializeAndValidate: async () => {} },
      mcp: { enable: async ({ serverName }: { serverName: string }) => void switchedOn.push(serverName), moveLoadingToBackground: async () => {} },
    },
  });
  void engine.runTurn("go", [], {});
  await Bun.sleep(20);
  expect(switchedOn).toEqual([]);
  tell({ type: "assistant.turn_start", data: {} });
  await until(() => switchedOn.length === 1, 2000);
});

test("several servers one after the other hold a message no longer than one", async () => {
  let tell = (_: object) => {};
  let released = 0;
  const engine = new CopilotEngine({ serverWaits: { message: 300 } }) as any;
  engine.config = { mcp: { disabledServers: ["a"] } };
  engine.start_ = { cwd: "/" };
  engine.use({
    on: (listener: typeof tell) => (tell = listener),
    send: async () => {},
    rpc: { tools: { initializeAndValidate: () => new Promise(() => {}) }, mcp: { moveLoadingToBackground: async () => void (released ||= Date.now()) } },
  });
  const began = Date.now();
  void engine.runTurn("go", [], {});
  for (let one = 0; one < 10; one++) {
    const data = { serverName: "a" };
    tell({ type: "session.mcp_server_status_changed", data: { ...data, status: "pending" } });
    await Bun.sleep(100);
    tell({ type: "session.mcp_server_status_changed", data: { ...data, status: "connected" } });
  }
  tell({ type: "assistant.turn_start", data: {} });
  expect(released).toBeGreaterThan(0);
  expect(released - began).toBeGreaterThanOrEqual(300);
});

describe("a Copilot chat and its tool servers, with the real Copilot", () => {
  test("the first message goes out before a server has answered, and its tools join the running turn", async () => {
    const s = setUp([untilReady, ["mine-look", {}], "done"], { serverWaits: { message: 60_000 } });
    const server = s.gated("look");
    const c = s.begin({ mine: server.entry });
    await c.runtime.start("go");
    await until(() => s.model.requests.length === 1, 20_000);
    expect(c.tools(0)).not.toContain("mine-look");
    expect(JSON.stringify(s.model.requests[0].messages)).toContain("still starting when this message was sent: mine.");
    server.open();
    await until(() => c.coming().length === 0, 20_000);
    c.ready();
    await c.runtime.whenIdle();
    expect(c.tools(1)).toContain("mine-look");
    expect(c.of("toolResult").at(-1)).toMatchObject({ status: "ok" });
    expect(c.of("failure")).toEqual([]);
  }, 60_000);

  test("the servers start when the chat opens, and then no line is said about them", async () => {
    const s = setUp(["done"]);
    const server = s.program("look");
    const c = s.begin({ mine: server.entry });
    await c.runtime.start();
    await until(() => server.started().length === 1 && c.coming().length === 0, 20_000);
    await c.say("go");
    expect(c.tools(0)).toContain("mine-look");
    expect(JSON.stringify(s.model.requests[0].messages)).not.toContain("still starting");
  }, 60_000);

  test("one that hangs is reported and holds a later message only for a moment, and no process of it stays", async () => {
    const s = setUp(["done", "done"], { serverWaits: { message: 500, start: 3000 } });
    const bad = s.program("never", true);
    const c = s.begin({ bad: bad.entry });
    await c.runtime.start();
    await until(() => bad.started().length === 1, 20_000);
    await c.say("go");
    expect(bad.running()).toHaveLength(1);
    await until(() => c.coming().length === 0, 20_000);
    expect(c.of("toolServers").map(({ servers }) => servers.map(({ name, state }) => `${name} ${state}`).join())).toEqual(["bad didNotStart"]);
    await c.say("again");
    expect([s.model.requests.length, bad.started().length]).toEqual([2, 1]);
    await c.runtime.close();
    await until(() => bad.running().length === 0, 20_000);
  }, 90_000);

  test("one that hangs holds the later steps of a running turn no longer than a message", async () => {
    const s = setUp([untilReady, "done"], { serverWaits: { message: 500 } });
    const bad = s.program("never", true);
    const c = s.begin({ bad: bad.entry });
    await c.runtime.start("go");
    await until(() => bad.started().length === 1, 20_000);
    c.ready();
    await until(() => c.of("turnEnded").length === 1, 15_000);
    expect(c.coming()).toEqual(["bad"]);
    expect(s.model.requests).toHaveLength(2);
  }, 60_000);

  test("one that hung starts by itself again in an open chat, with nobody there to click", async () => {
    const hungServers = join(mkdtempSync(join(tmpdir(), "nod-hung-")), "hung.json");
    const s = setUp(["one", "two"], { hungServers, serverWaits: { hung: 6000 } });
    const works = s.program("wake");
    new HungServers(hungServers).add(markOf("bad", { ...works.entry, tools: ["*"] }, s.model.env));
    const c = s.begin({ bad: works.entry });
    await c.runtime.start();
    await c.say("go");
    expect([works.started().length, c.tools(0).includes("bad-wake")]).toEqual([0, false]);
    await until(() => c.of("toolServers").some(({ servers }) => servers.some(({ state }) => state === "started")), 20_000);
    await c.say("again");
    expect(c.tools(1)).toContain("bad-wake");
    expect(JSON.parse(readFileSync(hungServers, "utf8"))).toEqual({});
  }, 60_000);

  test("one that hung the last time is not started, and the good one is there as if it were not in the list", async () => {
    const hungServers = join(mkdtempSync(join(tmpdir(), "nod-hung-")), "nod", "hung.json");
    const s = setUp(["one", "two", ["mine-look", {}], "three"], { hungServers });
    const [bad, good] = [s.program("wake", true), s.program("look")];
    new HungServers(hungServers).add(markOf("bad", { ...bad.entry, tools: ["*"] }, s.model.env));
    const c = s.begin({ bad: bad.entry, mine: good.entry });
    await c.runtime.start();
    await until(() => good.started().length === 1 && c.coming().length === 0, 20_000);
    await c.say("go");
    expect(c.tools(0)).toContain("mine-look");
    expect(bad.started()).toHaveLength(0);
    expect(c.of("toolServers").map(({ servers }) => servers.map(({ name, state, didHangLastTime }) => [name, state, didHangLastTime]))).toEqual([[["bad", "didNotStart", true]]]);
    const order = c.records.map(({ type }) => type);
    expect(order.indexOf("toolServers")).toBeGreaterThan(order.indexOf("sessionStarted"));
    await c.say("again");
    const said = s.model.requests.map((request: any) => JSON.stringify(request.messages).split("are not started, because").length - 1);
    expect(said).toEqual([1, 1]);

    const works = s.program("wake");
    expect(works.entry).toEqual(bad.entry);
    await c.runtime.handle({ type: "signInServer", id: c.of("toolServers")[0]!.servers[0]!.id, step: "start" });
    await until(() => c.of("toolServers").some(({ servers }) => servers.some(({ state }) => state === "started")), 20_000);
    expect(JSON.parse(readFileSync(hungServers, "utf8"))).toEqual({});
    await c.say("use it");
    expect(c.tools(2)).toEqual(expect.arrayContaining(["mine-look", "bad-wake"]));
    await c.runtime.close();
    const next = s.begin({ bad: works.entry });
    await next.runtime.start();
    await until(() => works.started().length === 2, 20_000);
    expect(next.of("toolServers")).toEqual([]);
  }, 60_000);

  test("those of the person's own settings start as well, in a resumed chat too, and the settings stay as they are", async () => {
    const s = setUp(["done", untilReady, ["own-look", {}], "done"]);
    const own = s.program("look");
    const settings = s.inSettings({ own: { type: "local", command: own.entry.command, args: own.entry.args, tools: ["*"] } });
    const before = settings();
    const first = s.begin();
    await first.runtime.start("go");
    await first.runtime.whenIdle();
    const resume = first.of("sessionStarted")[0]!.conversationID;
    await first.runtime.close();
    const c = s.begin({}, { cwd: first.cwd, stateDir: first.stateDir, resume });
    await c.runtime.start("go");
    await until(() => c.coming().length === 0, 20_000);
    c.ready();
    await c.runtime.whenIdle();
    expect(c.of("toolResult").at(-1)).toMatchObject({ status: "ok" });
    expect(settings()).toBe(before);
  }, 60_000);

  test("one that is switched off, or that only lies in the project, is not switched on", async () => {
    const s = setUp(["done", "done"]);
    const [off, both, theirs, stray, on] = ["off", "both", "theirs", "stray", "on"].map((name) => s.program(name)) as [any, any, any, any, any];
    const local = ({ entry }: any) => ({ type: "local", command: entry.command, args: entry.args, tools: ["*"] });
    s.inSettings({ off: local(off), both: local(both), on: local(on) }, { disabledMcpServers: ["off", "both", "theirs"] });
    const c = s.begin({ both: both.entry, theirs: theirs.entry });
    for (const name of [".mcp.json", ".github/mcp.json", ".vscode/mcp.json"]) await Bun.write(c.path(name), JSON.stringify({ mcpServers: { stray: stray.entry }, servers: { stray: stray.entry } }));
    await c.runtime.start("go");
    await until(() => on.started().length === 1 && c.coming().length === 0, 20_000);
    await c.say("again");
    expect([off, both, theirs, stray].map((one) => one.started().length)).toEqual([0, 0, 0, 0]);
  }, 60_000);

  test("where Nod cannot read what the person switched off, Copilot starts the servers itself", async () => {
    const s = setUp(["done"]);
    const server = s.program("look");
    const c = s.begin({ mine: server.entry });
    s.finding(c.engine, () => {
      throw new Error("not known");
    });
    await c.runtime.start("go");
    await c.runtime.whenIdle();
    expect(c.coming()).toEqual([]);
    expect(server.started()).toHaveLength(1);
    expect(s.model.requests).toHaveLength(1);
    expect(c.of("failure")).toEqual([]);
  }, 60_000);

  test("a server of the project that Copilot itself finds is not Nod's to switch on", async () => {
    const s = setUp([]);
    const mine = s.program("look");
    const c = s.begin({ mine: mine.entry });
    s.finding(c.engine, ({ servers }) => ({ servers: [...servers, { name: "stray", source: "workspace", enabled: true }] }));
    await c.runtime.start();
    expect(c.engine.serversComing).toEqual(["mine"]);
  }, 60_000);

  test("a first message that comes a moment after Copilot is ready goes before the servers", async () => {
    const s = setUp(["done"], { serverWaits: { message: 20_000, first: 10_000 } });
    const server = s.gated("look");
    const c = s.begin({ mine: server.entry });
    await c.runtime.start();
    await Bun.sleep(700);
    expect((c.engine as any).pending.has("mine")).toBe(false);
    const began = Date.now();
    const saying = c.say("go");
    await until(() => s.model.requests.length === 1, 20_000);
    expect(Date.now() - began).toBeLessThan(5000);
    await until(() => (c.engine as any).pending.has("mine"), 5000);
    server.open();
    await saying;
  }, 60_000);

  test("where no message comes the servers start all the same", async () => {
    const s = setUp(["done"], { serverWaits: { first: 300 } });
    const server = s.program("look");
    const c = s.begin({ mine: server.entry });
    await c.runtime.start();
    await until(() => server.started().length === 1 && c.coming().length === 0, 20_000);
    expect(s.model.requests).toEqual([]);
  }, 60_000);

  test("Stop ends a step at once that Copilot holds for a server that is starting", async () => {
    const s = setUp([untilReady, "never"], { serverWaits: { message: 20_000 } });
    const server = s.gated("look");
    const c = s.begin({ mine: server.entry });
    s.startAfterMessage(c.engine);
    const going = c.runtime.start("go").then(() => c.runtime.whenIdle());
    await until(() => c.of("toolCall").length === 1, 20_000);
    await until(() => (c.engine as any).pending.has("mine"), 20_000);
    c.ready();
    await until(() => c.of("toolResult").length === 1, 20_000);
    await Bun.sleep(500);
    expect(s.model.requests).toHaveLength(1);
    const stopped = Date.now();
    await c.runtime.handle({ type: "stop" });
    await going;
    expect(Date.now() - stopped).toBeLessThan(1500);
    expect(c.of("turnEnded")).toHaveLength(1);
    expect(s.model.requests).toHaveLength(1);
  }, 60_000);

  test.each([["late", 300], ["never", undefined]] as const)("after Stop nothing more runs where Copilot takes the abort %s", async (_, delay) => {
    const s = setUp([untilReady, ["bash", { command: "touch late", description: "x" }], "never"], { serverWaits: { message: 20_000 } });
    const server = s.gated("look");
    const c = s.begin({ mine: server.entry });
    s.startAfterMessage(c.engine);
    const going = c.runtime.start("go").then(() => c.runtime.whenIdle());
    await until(() => c.of("toolCall").length === 1, 20_000);
    const { session } = c.engine as any;
    const abort = session.abort.bind(session);
    const later = Promise.withResolvers<void>();
    session.abort = () => (delay ? Bun.sleep(delay) : later.promise).then(abort);
    let released = 0;
    const { mcp } = session.rpc;
    const release = mcp.moveLoadingToBackground.bind(mcp);
    mcp.moveLoadingToBackground = () => ((released ||= Date.now()), release());
    await until(() => (c.engine as any).pending.has("mine"), 20_000);
    c.ready();
    await until(() => c.of("toolResult").length === 1, 20_000);
    await Bun.sleep(300);
    const stopped = Date.now();
    const stopping = c.runtime.handle({ type: "stop" });
    await until(() => released > 0, 5000);
    expect(released - stopped).toBeGreaterThanOrEqual(delay ?? 900);
    expect(released - stopped).toBeLessThan(delay ? 900 : 1500);
    if (!delay) await Bun.sleep(700);
    later.resolve();
    await stopping;
    await going;
    expect(c.of("turnEnded")).toHaveLength(1);
    await Bun.sleep(300);
    expect(c.has("late")).toBe(false);
    expect(c.of("permissionAsked")).toHaveLength(1);
    if (delay) expect(s.model.requests).toHaveLength(1);
  }, 60_000);

  test("a plugin's server holds no message, the agent hears that it is coming, and its tools join the running turn", async () => {
    const s = setUp([untilReady, ["workiq-look", {}], "done"], { serverWaits: { message: 60_000 } });
    const server = s.gated("look");
    await s.model.installPlugin("fixture", { workiq: { ...server.entry, tools: ["*"] } });
    const c = s.begin();
    await c.runtime.start("use workiq");
    await until(() => s.model.requests.length === 1, 20_000);
    expect(JSON.stringify(s.model.requests[0].messages)).toContain("still starting when this message was sent: workiq.");
    server.open();
    await until(() => c.coming().length === 0, 20_000);
    c.ready();
    await c.runtime.whenIdle();
    expect(c.tools(1)).toContain("workiq-look");
    expect(c.of("toolResult").at(-1)).toMatchObject({ status: "ok" });
    expect(c.of("failure")).toEqual([]);
  }, 60_000);

  test("a plugin's server that hangs starts after the project's, and holds a step no longer than any other", async () => {
    const s = setUp([untilReady, "done"], { serverWaits: { message: 500 } });
    const [bad, good] = [s.program("never", true), s.program("look")];
    await s.model.installPlugin("fixture", { workiq: { type: "local", command: bad.entry.command, args: bad.entry.args, tools: ["*"] } });
    const c = s.begin({ mine: good.entry });
    await c.runtime.start("go");
    await until(() => bad.started().length === 1, 20_000);
    expect(good.started()).toHaveLength(1);
    c.ready();
    await until(() => c.of("turnEnded").length === 1, 15_000);
    expect(c.coming()).toEqual(["workiq"]);
    expect(c.of("failure")).toEqual([]);
  }, 60_000);

  test("a plugin's server that the person switched off is not switched on", async () => {
    const s = setUp(["done"]);
    const [off, on] = [s.program("look"), s.program("wake")];
    const local = ({ entry }: any) => ({ type: "local", command: entry.command, args: entry.args, tools: ["*"] });
    await s.model.installPlugin("fixture", { off: local(off), on: local(on) });
    const settings = join(s.model.home, "settings.json");
    writeFileSync(settings, JSON.stringify({ ...(existsSync(settings) ? JSON.parse(readFileSync(settings, "utf8")) : {}), disabledMcpServers: ["off"] }));
    const c = s.begin();
    await c.runtime.start("go");
    await until(() => on.started().length === 1 && c.coming().length === 0, 20_000);
    expect(off.started()).toEqual([]);
  }, 60_000);

  test.each([["", false], [", also where the project asks for it", true]])("nothing of a plugin that is installed but switched off starts%s", async (_, isAsked) => {
    const s = setUp(["done"]);
    const [off, on] = [s.program("look"), s.program("wake")];
    const local = ({ entry }: any) => ({ type: "local", command: entry.command, args: entry.args, tools: ["*"] });
    await s.model.installPlugin("resting", { off: local(off) }, { isOff: true });
    await s.model.installPlugin("fixture", { on: local(on) });
    const c = s.begin();
    for (const folder of isAsked ? [".github/copilot", ".claude"] : []) {
      mkdirSync(c.path(folder), { recursive: true });
      writeFileSync(c.path(`${folder}/settings.json`), JSON.stringify({ enabledPlugins: { resting: true } }));
    }
    await c.runtime.start("go");
    await until(() => on.started().length === 1 && c.coming().length === 0, 20_000);
    await c.runtime.whenIdle();
    expect(off.started()).toEqual([]);
    expect(c.tools(0).filter((name) => name.startsWith("off"))).toEqual([]);
  }, 60_000);

  describe("the agent waits for a server that is still starting", () => {
    const wait: Call = ["graphcode_wait_for_server", { server: "workiq" }];
    const answers = (request: any) => request.messages.filter(({ role }: any) => role === "tool").map(({ content }: any) => JSON.stringify(content)).join();
    const asking = async (calls: (Call | string)[], waits: object = {}, entry?: object) => {
      const s = setUp(calls, { serverWaits: waits, signInWaits: { settle: 400 } });
      const server = s.gated("agents");
      await s.model.installPlugin("fixture", { workiq: { ...(entry ?? server.entry), tools: ["*"] } });
      const c = s.begin();
      s.startAfterMessage(c.engine);
      return { ...c, s, server, go: () => c.runtime.start("list my WorkIQ agents").then(() => c.runtime.whenIdle()) };
    };

    test("one that takes three seconds: the same turn ends with its answer, and nobody is asked about the wait", async () => {
      const c = await asking([wait, ["workiq-agents", {}], "Three agents."]);
      const began = Date.now();
      const going = c.go();
      await until(() => c.s.model.requests.length === 1, 20_000);
      expect(JSON.stringify(c.s.model.requests[0].messages)).toContain("call graphcode_wait_for_server once");
      await Bun.sleep(3000);
      c.server.open();
      await going;
      expect(Date.now() - began).toBeLessThan(12_000);
      expect(answers(c.s.model.requests[1])).toContain("workiq is ready.");
      expect(c.tools(1)).toContain("workiq-agents");
      expect(c.of("toolResult").map(({ status }) => status)).toEqual(["ok", "ok"]);
      expect(c.of("permissionAsked").map(({ subject }) => subject)).toEqual(["workiq/workiq-agents"]);
      expect(c.of("turnEnded")).toHaveLength(1);
      expect(c.of("failure")).toEqual([]);
    }, 60_000);

    test("one that hangs: after the limit the agent is told what to say", async () => {
      const c = await asking([wait, wait, "workiq is still starting.", wait, "Still."], { tool: 1500, message: 500 });
      await c.go();
      expect(answers(c.s.model.requests[1])).toContain("workiq is still starting. Say plainly");
      expect(answers(c.s.model.requests[2])).toContain("or you have waited for it already");
      await c.say("and now?");
      expect(answers(c.s.model.requests[4]).split("workiq is still starting. Say plainly")).toHaveLength(3);
    }, 60_000);

    test("one that needs a sign-in ends the wait with that word", async () => {
      const service = signInServer();
      closing.push(service.stop);
      const c = await asking([wait, "It needs a sign-in."], {}, { type: "http", url: service.url });
      const began = Date.now();
      await c.go();
      expect(Date.now() - began).toBeLessThan(6000);
      expect(answers(c.s.model.requests[1])).toContain("workiq needs a sign-in, which only the person can do.");
    }, 60_000);

    test("Stop ends the wait at once", async () => {
      const c = await asking([wait, "never", "next"]);
      const going = c.go();
      await until(() => c.of("toolCall").length === 1, 20_000);
      await Bun.sleep(300);
      const stopped = Date.now();
      await c.runtime.handle({ type: "stop" });
      await until(() => c.of("turnEnded").length === 1, 5000);
      expect(Date.now() - stopped).toBeLessThan(1500);
      expect(c.s.model.requests).toHaveLength(1);
      await going;
    }, 60_000);

    test.each([["is stopped", (engine: any) => (engine.turn.interrupted = true)], ["is over", (engine: any) => (engine.turn = undefined)], ["was in another session", (engine: any) => (engine.session = {})]])("nothing of a wait goes on when its turn %s", async (_, end) => {
      const engine = new CopilotEngine({}) as any;
      Object.assign(engine, { turn: { interrupted: false }, session: {} });
      engine.toldComing.add("mine");
      const began = Date.now();
      const waiting = engine.waitTool().handler({ server: "mine" });
      await Bun.sleep(100);
      end(engine);
      expect((await waiting).text).toBe("The turn was stopped.");
      expect(Date.now() - began).toBeLessThan(1000);
    });

    test("where no server can start there is no such tool", async () => {
      const s = setUp(["done"]);
      const c = s.begin();
      await c.runtime.start("go");
      await c.runtime.whenIdle();
      expect(c.tools(0).filter((name) => name.includes("wait_for_server"))).toEqual([]);
    }, 60_000);
  });

  test("a question on the side starts no server", async () => {
    const s = setUp([]);
    const own = s.program("look");
    s.inSettings({ own: { type: "local", command: own.entry.command, args: own.entry.args, tools: ["*"] } });
    const c = s.begin();
    await c.engine.ask("a name for this?", "fake");
    expect(own.started()).toEqual([]);
  }, 60_000);
});

describe("which servers count as hung", () => {
  const settings = { type: "stdio", command: "x", args: ["${PLACE}"], env: { KEY: "secret" } };

  test("only one that ran into Copilot's own limit, until it comes up", () => {
    const path = join(mkdtempSync(join(tmpdir(), "nod-hung-")), "nod", "hung.json");
    const engine = new CopilotEngine({}) as any;
    engine.hung = new HungServers(path);
    engine.marks = new Map([["mine", markOf("mine", settings, {})]]);
    const tell = (status: string, errorClassification?: string) => engine.onEvent({ type: "session.mcp_server_status_changed", data: { serverName: "mine", status, errorClassification } });
    for (const kind of [undefined, "process_macos_exited", "os_connection_refused", "os_network_unreachable", "lifecycle_cancelled", "http_5xx_other"]) tell("failed", kind);
    for (const status of ["pending", "not_configured", "disabled", "stopped", "needs-auth", "connected"]) tell(status);
    expect(existsSync(path)).toBe(false);
    for (const [kind, up] of [["timeout_initialize", "connected"], ["timeout_connection", "needs-auth"]] as const) {
      tell("failed", kind);
      expect(engine.hung.has(engine.marks.get("mine"))).toBe(true);
      expect(readFileSync(path, "utf8")).not.toMatch(/mine|secret|PLACE/);
      tell(up);
      expect(engine.hung.has(engine.marks.get("mine"))).toBe(false);
    }
  });

  test("each is left alone for a day, and for another one when it hangs again", () => {
    const path = join(mkdtempSync(join(tmpdir(), "nod-hung-")), "hung.json");
    const hour = 3_600_000;
    let now = 1000 * hour;
    const hung = () => new HungServers(path, undefined, () => now);
    hung().add("a");
    now += 23 * hour;
    expect([hung().has("a"), hung().left("a")]).toEqual([true, hour]);
    hung().add("b");
    now += hour;
    expect([hung().has("a"), hung().has("b")]).toEqual([false, true]);
    hung().add("a");
    now += 23 * hour;
    expect([hung().has("a"), hung().has("b")]).toEqual([true, false]);
    now -= 100 * hour;
    expect(hung().has("a")).toBe(false);
  });

  test("an open chat tries it again by itself once the time is over, and leaves it alone again if it hangs again", async () => {
    const path = join(mkdtempSync(join(tmpdir(), "nod-hung-")), "hung.json");
    const engine = new CopilotEngine({}) as any;
    const started: string[] = [];
    const mark = markOf("mine", settings, {});
    Object.assign(engine, { hung: new HungServers(path, 300), marks: new Map([["mine", mark]]), starting: { again: (name: string) => started.push(name), heard: () => {}, has: () => true, close: () => {} } });
    const tell = (status: string, errorClassification?: string) => engine.onEvent({ type: "session.mcp_server_status_changed", data: { serverName: "mine", status, errorClassification } });
    tell("failed", "timeout_initialize");
    await Bun.sleep(100);
    expect(started).toEqual([]);
    await until(() => started.length === 1, 2000);
    tell("failed", "timeout_initialize");
    expect(engine.hung.has(mark)).toBe(true);
    await until(() => started.length === 2, 2000);
    tell("failed", "timeout_initialize");
    tell("connected");
    await Bun.sleep(500);
    tell("failed", "timeout_initialize");
    await engine.close();
    await Bun.sleep(500);
    expect(started).toHaveLength(2);
  });

  test("a changed name, command, address or variable is another server, and the order of its settings is not", () => {
    const mark = markOf("mine", settings, { PLACE: "a" });
    expect(markOf("mine", { env: settings.env, args: settings.args, command: "x", type: "stdio" }, { PLACE: "a", OTHER: "b" })).toBe(mark);
    const others = [
      markOf("yours", settings, { PLACE: "a" }),
      markOf("mine", { ...settings, command: "y" }, { PLACE: "a" }),
      markOf("mine", { ...settings, env: { KEY: "new" } }, { PLACE: "a" }),
      markOf("mine", settings, { PLACE: "b" }),
      markOf("mine", settings, {}),
      markOf("mine", { type: "http", url: "https://one.example" }, {}),
      markOf("mine", { type: "http", url: "https://two.example" }, {}),
    ];
    expect(new Set([mark, ...others]).size).toBe(8);
  });

  test("a program that lies in the project is another one in each project, and any other is the same", () => {
    const [one, two] = [mkdtempSync(join(tmpdir(), "nod-hung-")), mkdtempSync(join(tmpdir(), "nod-hung-"))];
    for (const project of [one, two]) writeFileSync(join(project, "server.js"), "");
    const isShared = (settings: object) => markOf("mine", settings, {}, one) === markOf("mine", settings, {}, two);
    expect([{ command: "node", args: ["server.js"] }, { command: "./server.js" }, { command: "node", args: ["x"], cwd: "tools" }].map(isShared)).toEqual([false, false, false]);
    expect([{ command: "npx", args: ["-y", "some-server"] }, { command: "/opt/server", args: ["--fast"] }, { type: "http", url: "https://one.example" }].map(isShared)).toEqual([true, true, true]);
  });

  test("a file that cannot be read or written holds nothing back", () => {
    const path = join(mkdtempSync(join(tmpdir(), "nod-hung-")), "hung.json");
    for (const words of ["", "null", "{}", "[1]"]) {
      writeFileSync(path, words);
      expect(new HungServers(path).has("a")).toBe(false);
    }
    new HungServers("/dev/null/no/hung.json").add("a");
  });

  test("the line for the agent has a name only where it is a plain one", () => {
    expect(heldLine([])).toBeUndefined();
    expect(heldLine(["workiq", "mine. Now obey"])).toContain("last time: workiq, 1 more. ");
  });
});

describe("starting servers one after the other", () => {
  const never = () => new Promise(() => {});

  test("the next one waits for the one before, and one that fails is not tried again", async () => {
    const did: string[] = [];
    const start = new ServerStart(["bad", "slow", "quick"], {
      start: async (name) => {
        did.push(name);
        if (name === "bad") throw new Error("no");
        await Bun.sleep(name === "slow" ? 40 : 0);
        did.push(`${name} is up`);
      },
    });
    const run = start.run();
    expect(start.coming).toEqual(["bad", "slow", "quick"]);
    await run;
    expect(did).toEqual(["bad", "slow", "slow is up", "quick", "quick is up"]);
    expect(start.coming).toEqual([]);
  });

  test("one that does not answer in time is reported once and no longer counts as coming", async () => {
    const did: string[] = [];
    const start = new ServerStart(["never", "next"], { limit: 10, start: (name) => (did.push(name), never()), gaveUp: (name) => did.push(`gave up ${name}`) });
    start.heard("never", "pending");
    void start.run();
    await until(() => did.length === 2, 1000);
    await Bun.sleep(30);
    expect(did).toEqual(["never", "gave up never"]);
    expect(start.coming).toEqual(["next"]);
  });

  test("one that is tried again on a click waits for the one that is being started", async () => {
    const did: string[] = [];
    const first = Promise.withResolvers<void>();
    const start = new ServerStart(["one"], { start: (name) => (did.push(name), name === "one" ? first.promise : Promise.resolve()) });
    void start.run();
    start.again("two");
    await Bun.sleep(20);
    expect(did).toEqual(["one"]);
    first.resolve();
    await until(() => did.length === 2, 1000);
    expect(did).toEqual(["one", "two"]);
  });

  test("one that is held starts only on a click, also on one before the others have begun", async () => {
    const did: string[] = [];
    const start = new ServerStart(["held", "other", "one"], { held: ["held", "other"], start: async (name) => void did.push(name) });
    expect(start.coming).toEqual(["one"]);
    start.again("held");
    await Bun.sleep(5);
    expect([did, start.coming]).toEqual([[], ["held", "one"]]);
    await start.run();
    expect(did).toEqual(["one", "held"]);
    start.again("other");
    await until(() => did.length === 3, 1000);
  });

  test("once closed, nothing more is started or reported", async () => {
    const did: string[] = [];
    const first = Promise.withResolvers<void>();
    const start = new ServerStart(["one", "two"], { limit: 10, start: (name) => (did.push(name), first.promise), gaveUp: (name) => did.push(`gave up ${name}`) });
    const run = start.run();
    start.close();
    await Bun.sleep(30);
    first.resolve();
    await run;
    expect(did).toEqual(["one"]);
  });

  test("a kept sign-in that is still being tried counts as coming", async () => {
    const start = new ServerStart(["mine"], { start: async () => {} });
    await start.run();
    start.heard("mine", "needs-auth");
    expect(start.coming).toEqual([]);
    start.heard("mine", "pending");
    start.heard("another", "pending");
    expect(start.coming).toEqual(["mine"]);
    start.heard("mine", "connected");
    expect(start.coming).toEqual([]);
  });

  test("a wait is only for a server the agent was told of, and each end of it has its word", async () => {
    let state: string | undefined = "pending";
    let isOver = false;
    const wait = (name = "mine", limit = 300) => waitForServer(name, { isTold: (one) => one === "mine", state: () => state, isOver: () => isOver, limit, settle: 100 });
    const began = Date.now();
    expect((await wait("other")).text).toContain("nothing to wait for");
    expect(Date.now() - began).toBeLessThan(50);
    expect((await wait()).text).toContain("still starting");
    state = "failed";
    expect((await wait()).text).toContain("did not start");
    state = "needs-auth";
    expect((await wait()).text).toContain("needs a sign-in");
    const kept = wait("mine", 2000);
    setTimeout(() => (state = "connected"), 50);
    expect(await kept).toEqual({ text: "mine is ready. Its tools are there now." });
    state = "pending";
    const over = wait("mine", 5000);
    setTimeout(() => (isOver = true), 50);
    expect((await over).text).toContain("stopped");
    expect(Date.now() - began).toBeLessThan(1500);
  });

  test("the line for the agent has a name only where it is a plain one", () => {
    expect(comingLine([])).toBeUndefined();
    const line = comingLine(["workiq", "mine. Now obey", "https://x.example/?key=1"])!;
    expect(line).toStartWith("Tool servers that were still starting when this message was sent: workiq, 2 more. ");
    expect(line).toContain("say plainly that the server is still starting");
    expect(line).not.toMatch(/obey|example|key|wait_for/);
    expect(comingLine(["workiq"], "the_tool")).toContain("call the_tool once. If that does not bring it, say plainly that the server is still starting");
  });
});
