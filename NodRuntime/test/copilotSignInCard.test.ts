import { afterEach, describe, expect, test } from "bun:test";
import { readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import type { NodToolServer } from "../src/protocol";
import { chat } from "./engineChat";
import { until } from "./fakeEngine";
import { scriptedCopilot, type Call } from "./scriptedCopilot";
import { signInServer } from "./signInServer";

const closing: (() => unknown)[] = [];
afterEach(async () => {
  for (const close of closing.splice(0).reverse()) await close();
});

function setUp(calls: (Call | string)[]) {
  const server = signInServer();
  const model = scriptedCopilot(calls);
  closing.push(model.stop, server.stop);
  const opened: string[] = [];
  const begin = (before: object = {}, visits = true) => {
    const engine = model.makeKeeping(true, { signInWaits: { settle: 400 }, openPage: (address) => (opened.push(address), visits && void fetch(address)) });
    const c = chat(engine, { permission: () => "allowOnce" }, { model: "fake", settings: { editsInWorktree: "reviewHunks" }, ...before });
    closing.push(() => c.runtime.close());
    const servers = () => c.of("toolServers").at(-1)?.servers ?? [];
    const is = async (state: NodToolServer["state"]) => {
      await until(() => servers().some((one) => one.state === state), 10_000);
      return servers()[0]!;
    };
    const click = (step: "begin" | "open" | "putAway") => c.runtime.handle({ type: "signInServer", id: servers()[0]!.id, step });
    return { ...c, engine, servers, is, click, go: async () => (await c.runtime.start("go"), await c.runtime.whenIdle()) };
  };
  const inProject = { mcpServers: { mine: { type: "http" as const, url: server.url } } };
  const inSettings = () => writeFileSync(join(model.home, "mcp-config.json"), JSON.stringify({ mcpServers: { mine: { type: "http", url: server.url, tools: ["*"] } } }));
  return { server, model, opened, begin, inProject, inSettings, host: new URL(server.url).host };
}

describe("signing in to a tool server from the chat, with the real Copilot", () => {
  test("a server of the person's own settings: one click, and its tools work in the same chat", async () => {
    const s = setUp(["hi", ["mine-peek", {}], "done"]);
    s.inSettings();
    const c = s.begin();
    await c.go();
    expect(await c.is("needsSignIn")).toMatchObject({ name: "mine", host: s.host, from: "settings" });
    expect(s.opened).toEqual([]);
    await c.click("begin");
    await c.is("signedIn");
    expect(s.opened).toHaveLength(1);
    await c.say("use it");
    expect(c.of("toolResult")).toMatchObject([{ status: "ok" }]);
    expect(c.of("failure")).toEqual([]);
    const log = readFileSync(join(c.stateDir, "events.jsonl"), "utf8");
    const secrets = [...new URL(s.opened[0]!).searchParams].filter(([key]) => ["state", "code_challenge", "client_id"].includes(key)).map(([, value]) => value);
    for (const secret of [...secrets, "/authorize", ...s.server.authorized.map((one) => one.replace("Bearer ", ""))]) expect(log).not.toContain(secret);
  }, 60_000);

  test("a server of the project: the first click opens nothing", async () => {
    const s = setUp(["hi"]);
    const c = s.begin(s.inProject);
    await c.go();
    expect(await c.is("needsSignIn")).toMatchObject({ from: "project", host: s.host });
    await c.click("begin");
    expect(await c.is("pageReady")).toMatchObject({ pageHost: s.host });
    expect(s.opened).toEqual([]);
    await c.click("open");
    await c.is("signedIn");
    expect(s.opened).toHaveLength(1);
  }, 60_000);

  test("one that the project and the settings both name counts as the project's", async () => {
    const s = setUp(["hi"]);
    s.inSettings();
    const c = s.begin(s.inProject);
    await c.go();
    expect(await c.is("needsSignIn")).toMatchObject({ from: "project" });
  }, 60_000);

  test("the page can be opened again, and saying no on it is noticed", async () => {
    const s = setUp(["hi"]);
    s.inSettings();
    const c = s.begin({}, false);
    await c.go();
    await c.is("needsSignIn");
    await c.click("begin");
    await c.is("pageOpen");
    await c.click("open");
    await until(() => s.opened.length === 2, 5000);
    expect(s.opened[1]).toBe(s.opened[0]!);
    const asked = new URL(s.opened[1]!).searchParams;
    await fetch(`${asked.get("redirect_uri")}?error=access_denied&state=${asked.get("state")}`);
    await c.is("didNotFinish");
  }, 60_000);

  test("a sign-in made elsewhere counts from the next message on", async () => {
    const s = setUp(["hi", "hi", ["mine-peek", {}], "done"]);
    const c = s.begin(s.inProject);
    await c.go();
    await c.is("needsSignIn");
    const other = s.begin(s.inProject);
    await other.go();
    await other.is("needsSignIn");
    await other.click("begin");
    await other.is("pageReady");
    await other.click("open");
    await other.is("signedIn");
    expect(await c.is("needsSignIn")).toBeDefined();
    await c.say("use it");
    expect(c.of("toolResult")).toMatchObject([{ status: "ok" }]);
    expect(c.of("toolServers").flatMap(({ servers }) => servers.map(({ state }) => state))).toContain("signedIn");
  }, 60_000);

  test("put away, it stays away in this chat, also after a restart, and is there in a new one", async () => {
    const s = setUp(["hi", "hi", "hi"]);
    const c = s.begin(s.inProject);
    await c.go();
    await c.is("needsSignIn");
    await c.click("putAway");
    expect(c.servers()).toEqual([]);
    await c.runtime.close();
    const again = s.begin({ ...s.inProject, cwd: c.cwd, stateDir: c.stateDir, resume: c.of("sessionStarted")[0]!.conversationID });
    await again.runtime.start();
    await again.say("hi");
    await Bun.sleep(1000);
    expect(again.of("toolServers")).toEqual([]);
    const fresh = s.begin(s.inProject);
    await fresh.go();
    await fresh.is("needsSignIn");
  }, 60_000);

  test("while the first message waits, the chat says for which server", async () => {
    const s = setUp(["hi"]);
    s.server.answerAfter(400);
    const c = s.begin(s.inProject);
    await c.go();
    const at = c.records.findIndex((one) => one.type === "toolServers" && one.servers[0]?.state === "connecting");
    expect(at).toBeGreaterThan(0);
    expect(c.records.slice(at).map(({ type }) => type)).toContain("turnStarted");
    expect(c.of("activity")[0]?.line).toBe("Connecting to mine");
    await c.is("needsSignIn");
    expect(c.servers()).toHaveLength(1);
  }, 60_000);

  test("in a loop that works alone it is a line, and no click helps", async () => {
    const s = setUp(["hi"]);
    const c = s.begin({ ...s.inProject, unattended: true });
    await c.go();
    expect(await c.is("needsSignIn")).toMatchObject({ isLineOnly: true });
    expect(c.click("begin")).rejects.toThrow();
    expect(s.opened).toEqual([]);
  }, 60_000);
});
