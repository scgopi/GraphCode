import { afterEach, describe, expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { CopilotEngine } from "../src/copilotEngine";
import { engineFor } from "../src/main";
import { chat } from "./engineChat";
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
  const status = async () => (await mcp().list()).servers[0]?.status;
  const connected = async () => {
    for (let i = 0; i < 200 && (await status()) !== "connected"; i++) await Bun.sleep(50);
    expect(await status()).toBe("connected");
  };
  /** Copilot connects a server with the first message, while the model may answer already. */
  const goOn = async () => (await connected(), await c.say("use it"));
  const signIn = async () => {
    const { authorizationUrl } = await mcp().oauth.login({ serverName: "mine" });
    await fetch(authorizationUrl);
    await connected();
  };
  return { ...c, signIn, status, goOn, go: async () => (await c.runtime.start("go"), await c.runtime.whenIdle()) };
}

async function signedIn(engine: CopilotEngine, url: string) {
  const c = start(engine, url);
  await c.go();
  await c.signIn();
  await c.runtime.close();
}

function setUp(calls: (Call | string)[], seconds?: number) {
  const server = signInServer(seconds);
  const model = scriptedCopilot(calls);
  closing.push(model.stop, server.stop);
  return { server, model };
}

describe("a tool server that needs a sign-in, with the real Copilot", () => {
  test("a later chat uses the sign-in that was kept, and it is not in the chat's log", async () => {
    const { server, model } = setUp(["hi", "hi", peek, "done"]);
    await signedIn(model.makeKeeping(), server.url);
    const c = start(model.makeKeeping(), server.url);
    await c.go();
    await c.goOn();
    expect(c.of("toolResult")).toMatchObject([{ status: "ok" }]);
    expect(server.grants).toEqual(["authorization_code"]);
    const log = readFileSync(join(c.stateDir, "events.jsonl"), "utf8");
    for (const token of server.authorized) expect(log).not.toContain(token.replace("Bearer ", ""));
  }, 60_000);

  test.each([0, 400, 1500])("the first answer has the tools of a server that takes %i ms for each of its own", async (ms) => {
    const { server, model } = setUp(["hi", peek, "done"]);
    await signedIn(model.makeKeeping(), server.url);
    server.answerAfter(ms);
    const c = start(model.makeKeeping(), server.url);
    await c.go();
    expect(c.of("toolResult")).toMatchObject([{ status: "ok" }]);
    expect(model.requests[1].tools.map((tool: any) => tool.function.name)).toContain("mine-peek");
  }, 60_000);

  test("without a sign-in the first message does not wait out the limit", async () => {
    const { server, model } = setUp(["hi"]);
    server.answerAfter(200);
    const c = start(model.makeKeeping(), server.url);
    await c.runtime.start();
    const begun = performance.now();
    await c.say("go");
    expect(performance.now() - begun).toBeLessThan(6000);
    expect(server.authorized).toEqual([]);
    expect(model.requests).toHaveLength(1);
  }, 60_000);

  test("one that has run out is renewed", async () => {
    const { server, model } = setUp(["hi", "hi", peek, "done"], 2);
    await signedIn(model.makeKeeping(), server.url);
    await Bun.sleep(2500);
    const c = start(model.makeKeeping(), server.url);
    await c.go();
    await c.goOn();
    expect(c.of("toolResult")).toMatchObject([{ status: "ok" }]);
    expect(server.grants).toContain("refresh_token");
  }, 60_000);

  test("a chat that was open during the sign-in has it after a restart", async () => {
    const { server, model } = setUp(["hi", "hi", "hi", peek, "done"]);
    const open = start(model.makeKeeping(), server.url);
    await open.go();
    await signedIn(model.makeKeeping(), server.url);
    await open.runtime.close();
    const again = start(model.makeKeeping(), server.url, { cwd: open.cwd, stateDir: open.stateDir, resume: open.of("sessionStarted")[0]!.conversationID });
    await again.runtime.start();
    await again.say("hi");
    await again.goOn();
    expect(again.of("toolResult").at(-1)).toMatchObject({ status: "ok" });
  }, 60_000);

  test("another address under the same name gets nothing of it", async () => {
    const { server, model } = setUp(["hi", "hi"]);
    const other = signInServer();
    closing.push(other.stop);
    await signedIn(model.makeKeeping(), server.url);
    const c = start(model.makeKeeping(), other.url);
    await c.go();
    expect(await c.status()).toBe("needs-auth");
    expect(other.authorized).toEqual([]);
  }, 60_000);

  test("where sign-ins are not kept, a later chat has none", async () => {
    const { server, model } = setUp(["hi", "hi"]);
    await signedIn(model.makeKeeping(false), server.url);
    const c = start(model.makeKeeping(false), server.url);
    await c.go();
    expect(await c.status()).toBe("needs-auth");
  }, 60_000);
});

test("only a Mac that is not a host keeps sign-ins", () => {
  expect((engineFor("copilot") as any).options.keepsSignIns).toBe(process.platform === "darwin");
});
