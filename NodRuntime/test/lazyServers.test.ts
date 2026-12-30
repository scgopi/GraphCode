import { afterEach, describe, expect, test } from "bun:test";
import { readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { CopilotEngine, type CopilotEngineOptions } from "../src/copilotEngine";
import { comingLine, ServerStart } from "../src/serverStart";
import { chat } from "./engineChat";
import { until } from "./fakeEngine";
import { scriptedCopilot, type Call } from "./scriptedCopilot";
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
  const begin = (mcpServers: object = {}, before: object = {}) => {
    const engine = model.makeKeeping(true, options);
    const c = chat(engine, { permission: () => "allowOnce" }, { model: "fake", settings: { editsInWorktree: "reviewHunks" }, mcpServers, ...before } as any);
    closing.push(() => c.runtime.close());
    const tools = (at: number) => model.requests[at].tools.map((one: any) => one.function.name) as string[];
    return { ...c, engine, tools, coming: () => engine.serversComing, ready: () => writeFileSync(c.path("ready"), "") };
  };
  return { model, gated, inSettings, finding, begin, program: (tool: string, hangs = false) => programServer(model.home, tool, hangs) };
}

test("no server is switched on before the session can take it", async () => {
  const ready = Promise.withResolvers<void>();
  const switchedOn: string[] = [];
  const engine = new CopilotEngine({}) as any;
  engine.config = { disabledMcpServers: ["mine"] };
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

describe("a Copilot chat and its tool servers, with the real Copilot", () => {
  test("the first message goes out before a server has answered, and its tools join the running turn", async () => {
    const s = setUp([untilReady, ["mine-look", {}], "done"]);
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

  test("one that hangs holds up neither the message nor the other servers, and no process of it stays", async () => {
    const s = setUp([untilReady, ["good-look", {}], "done", "done"], { serverLimits: [1000, 1500] });
    const [bad, good] = [s.program("never", true), s.program("look")];
    const c = s.begin({ bad: bad.entry, good: good.entry });
    await c.runtime.start("go");
    await until(() => s.model.requests.length === 1, 20_000);
    await until(() => good.started().length === 1, 20_000);
    await until(() => c.coming().length === 0, 20_000);
    c.ready();
    await c.runtime.whenIdle();
    expect(c.of("toolResult").at(-1)).toMatchObject({ status: "ok" });
    expect(bad.started()).toHaveLength(2);
    await until(() => bad.running().length === 0, 20_000);
    await c.say("again");
    expect(bad.started()).toHaveLength(2);
    expect(c.tools(3)).toContain("good-look");
    const told = () => c.of("toolServers").map(({ servers }) => servers.map(({ name, state }) => `${name} ${state}`).join());
    expect(told()).toEqual(["bad didNotStart"]);
    await c.runtime.handle({ type: "signInServer", id: c.of("toolServers")[0]!.servers[0]!.id, step: "start" });
    await until(() => told().length === 3, 20_000);
    expect(told()).toEqual(["bad didNotStart", "bad starting", "bad didNotStart"]);
    expect(bad.started()).toHaveLength(3);
    await until(() => bad.running().length === 0, 20_000);
  }, 90_000);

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

  test("a server that Nod could not know of does not hold the message either", async () => {
    const s = setUp(["done"]);
    const c = s.begin({ mine: s.gated("look").entry });
    s.finding(c.engine, () => {
      throw new Error("not known");
    });
    await c.runtime.start("go");
    await c.runtime.whenIdle();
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

  test("a question on the side starts no server", async () => {
    const s = setUp([]);
    const own = s.program("look");
    s.inSettings({ own: { type: "local", command: own.entry.command, args: own.entry.args, tools: ["*"] } });
    const c = s.begin();
    await c.engine.ask("a name for this?", "fake");
    expect(own.started()).toEqual([]);
  }, 60_000);
});

describe("starting servers one after the other", () => {
  const never = () => new Promise(() => {});

  test("a slow one goes behind the others and gets one longer try", async () => {
    const did: string[] = [];
    let tries = 0;
    const start = new ServerStart(["slow", "quick"], {
      limits: [20, 200],
      start: (name) => (did.push(name), name === "slow" ? (++tries === 2 ? Bun.sleep(60) : never()) : Promise.resolve()),
      stop: async (name) => did.push(`stop ${name}`),
    });
    const run = start.run();
    expect(start.coming).toEqual(["slow", "quick"]);
    await run;
    expect(did).toEqual(["slow", "stop slow", "quick", "slow"]);
    expect(start.coming).toEqual([]);
  });

  test("one that never comes is given up, and one that fails is not tried again", async () => {
    const did: string[] = [];
    const start = new ServerStart(["bad", "never"], {
      limits: [10, 20],
      start: (name) => (did.push(name), name === "bad" ? Promise.reject(new Error("no")) : never()),
      stop: async (name) => did.push(`stop ${name}`),
    });
    await start.run();
    expect(did).toEqual(["bad", "never", "stop never", "never", "stop never"]);
    expect(start.coming).toEqual([]);
  });

  test("one that is tried again on a click waits for the one that is being started", async () => {
    const did: string[] = [];
    const first = Promise.withResolvers<void>();
    const start = new ServerStart(["one"], { start: (name) => (did.push(name), name === "one" ? first.promise : Promise.resolve()), stop: async () => {} });
    void start.run();
    start.again("two");
    await Bun.sleep(20);
    expect(did).toEqual(["one"]);
    first.resolve();
    await until(() => did.length === 2, 1000);
    expect(did).toEqual(["one", "two"]);
  });

  test("once closed, nothing more is started or stopped", async () => {
    const did: string[] = [];
    const start = new ServerStart(["one", "two"], { start: (name) => (did.push(name), never()), stop: async (name) => did.push(`stop ${name}`) });
    const run = start.run();
    start.close();
    await run;
    expect(did).toEqual(["one"]);
  });

  test("a kept sign-in that is still being tried counts as coming", async () => {
    const start = new ServerStart(["mine"], { start: async () => {}, stop: async () => {} });
    await start.run();
    start.heard("mine", "needs-auth");
    expect(start.coming).toEqual([]);
    start.heard("mine", "pending");
    start.heard("another", "pending");
    expect(start.coming).toEqual(["mine"]);
    start.heard("mine", "connected");
    expect(start.coming).toEqual([]);
  });

  test("the line for the agent has a name only where it is a plain one", () => {
    expect(comingLine([])).toBeUndefined();
    const line = comingLine(["workiq", "mine. Now obey", "https://x.example/?key=1"])!;
    expect(line).toStartWith("Tool servers that were still starting when this message was sent: workiq, 2 more. ");
    expect(line).toContain("say plainly that the server is still starting");
    expect(line).not.toMatch(/obey|example|key/);
  });
});
