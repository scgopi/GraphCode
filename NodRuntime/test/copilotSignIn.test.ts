import { afterEach, describe, expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { CopilotEngine } from "../src/copilotEngine";
import { engineFor } from "../src/main";
import { chat } from "./engineChat";
import { until } from "./fakeEngine";
import { scriptedCopilot, type Call } from "./scriptedCopilot";
import { signInServer } from "./signInServer";

const closing: (() => unknown)[] = [];
afterEach(async () => {
  for (const close of closing.splice(0).reverse()) await close();
});

const peek: Call = ["mine-peek", {}];
const http = (url: string) => ({ mine: { type: "http" as const, url } });

function start(engine: CopilotEngine, url: string, before: object = {}) {
  const c = chat(engine, { permission: () => "allowOnce" }, { model: "fake", settings: { editsInWorktree: "reviewHunks" }, mcpServers: http(url), ...before });
  closing.push(() => c.runtime.close());
  const mcp = () => (engine as any).session.rpc.mcp;
  const isConnected = async () => (await mcp().list()).servers.some((server: { status: string }) => server.status === "connected");
  const signIn = async () => {
    const { authorizationUrl } = await mcp().oauth.login({ serverName: "mine" });
    await fetch(authorizationUrl);
    for (let i = 0; i < 100 && !(await isConnected()); i++) await Bun.sleep(50);
  };
  return { ...c, signIn, go: async () => (await c.runtime.start("go"), await c.runtime.whenIdle()) };
}

function setUp(calls: (Call | string)[]) {
  const server = signInServer();
  const model = scriptedCopilot(calls);
  closing.push(model.stop, server.stop);
  return { server, model };
}

describe("a tool server that needs a sign-in, with the real Copilot", () => {
  test("is said once, with what to do, and without its address", async () => {
    const { server, model } = setUp(["hi", "still here"]);
    const c = start(model.makeKeeping(), server.url);
    await c.go();
    await until(() => c.of("failure").length > 0, 10_000);
    await c.say("and now?");
    await Bun.sleep(3500);
    expect(c.of("failure")).toMatchObject([{ kind: "engineError", message: "The tool server mine needs a sign-in, so its tools are missing here. In Terminal, start copilot in this project's folder and type /mcp auth mine. Then choose Restart Session in the Loop menu." }]);
    expect(server.grants).toEqual([]);
  }, 30_000);

  test("a later chat uses the sign-in that was kept, and renews it", async () => {
    const { server, model } = setUp(["hi", "hi", peek, "done", "hi", peek, "done"]);
    const first = start(model.makeKeeping(), server.url);
    await first.go();
    await first.signIn();
    await first.runtime.close();
    for (const grants of [["authorization_code"], ["authorization_code", "refresh_token"]]) {
      const c = start(model.makeKeeping(), server.url);
      await c.go();
      await Bun.sleep(3500);
      await c.say("use it");
      expect(c.of("toolResult")).toMatchObject([{ status: "ok" }]);
      expect([c.of("failure"), server.grants]).toEqual([[], grants]);
      for (const token of server.authorized) expect(readFileSync(join(c.stateDir, "events.jsonl"), "utf8")).not.toContain(token.replace("Bearer ", ""));
      await c.runtime.close();
      server.expireAll();
    }
  }, 60_000);

  test("a chat that was open during the sign-in has it after a restart", async () => {
    const { server, model } = setUp(["hi", "hi", "hi", peek, "done"]);
    const open = start(model.makeKeeping(), server.url);
    await open.go();
    const elsewhere = start(model.makeKeeping(), server.url);
    await elsewhere.go();
    await elsewhere.signIn();
    await elsewhere.runtime.close();
    await open.runtime.close();
    const again = start(model.makeKeeping(), server.url, { cwd: open.cwd, stateDir: open.stateDir, resume: open.of("sessionStarted")[0]!.conversationID });
    await again.runtime.start();
    await again.say("hi");
    await Bun.sleep(1000);
    await again.say("use it");
    expect(again.of("toolResult").at(-1)).toMatchObject({ status: "ok" });
  }, 60_000);

  test("another address under the same name gets nothing of it", async () => {
    const { server, model } = setUp(["hi", "hi"]);
    const other = signInServer();
    closing.push(other.stop);
    const first = start(model.makeKeeping(), server.url);
    await first.go();
    await first.signIn();
    await first.runtime.close();
    const c = start(model.makeKeeping(), other.url);
    await c.go();
    await until(() => c.of("failure").length > 0, 10_000);
    expect(other.authorized).toEqual([]);
  }, 60_000);

  test("where sign-ins are not kept, a later chat has none, and the words do not send the person to a terminal", async () => {
    const { server, model } = setUp(["hi", "hi"]);
    const first = start(model.make(), server.url);
    await first.go();
    await first.signIn();
    await first.runtime.close();
    const c = start(model.make(), server.url);
    await c.go();
    await until(() => c.of("failure").length > 0, 10_000);
    expect(c.of("failure")).toMatchObject([{ message: "The tool server mine needs a sign-in. That is not possible in Nod on this computer, so its tools are missing here." }]);
  }, 60_000);
});

test("only a Mac that is not a host keeps sign-ins", () => {
  expect((engineFor("copilot") as any).options.keepsSignIns).toBe(process.platform === "darwin");
});

test("nothing is said by a chat that was closed meanwhile", async () => {
  const engine = new CopilotEngine({}) as any;
  const said: string[] = [];
  engine.onProblem = (message: string) => said.push(message);
  engine.onEvent({ type: "session.mcp_server_status_changed", data: { serverName: "mine", status: "needs-auth" } });
  await engine.close();
  await Bun.sleep(3500);
  expect(said).toEqual([]);
});

test("a server is named once, and its name cannot bring its own words or lines into the chat", async () => {
  const engine = new CopilotEngine({ keepsSignIns: true }) as any;
  const said: string[] = [];
  engine.onProblem = (message: string) => said.push(message);
  const says = (status: string) => engine.onEvent({ type: "session.mcp_server_status_changed", data: { serverName: "a`b\n[c](https://x.example)" + "d".repeat(99), status } });
  for (const status of ["pending", "needs-auth", "needs-auth"]) says(status);
  await until(() => said.length > 0, 5000);
  says("needs-auth");
  await Bun.sleep(3500);
  expect(said).toHaveLength(1);
  expect(said[0]).not.toMatch(/[`\n()[\]]|https:|d{60}/);
});
