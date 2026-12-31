import { afterEach, expect, test } from "bun:test";
import { writeFileSync } from "node:fs";
import { ClaudeEngine } from "../src/claudeEngine";
import { chat, folder } from "./engineChat";
import { until } from "./fakeEngine";
import { scriptedClaude, type Step } from "./scriptedClaude";
import { gatedServer, programServer } from "./slowServers";

const closing: (() => unknown)[] = [];
afterEach(async () => {
  for (const close of closing.splice(0).reverse()) await close();
});

const untilReady: Step = { call: [["Bash", { command: "until [ -f ready ]; do sleep 0.1; done", description: "wait" }]] };

/** The real Claude Code against a scripted model. */
function begin(steps: Step[], mcpServers: object, change: (engine: any) => void = () => {}) {
  const requests: any[] = [];
  const model = scriptedClaude((request) => {
    if (!request.tools?.length) return { say: "ok" };
    requests.push(request);
    return steps[requests.length - 1] ?? { say: "done" };
  });
  const engine = new ClaudeEngine({ apiKey: "sk-ant-stand-in", configDir: folder("nod-claude-"), baseURL: model.url });
  change(engine);
  const c = chat(engine, { permission: () => "allowOnce" }, { model: "haiku", mcpServers } as any);
  closing.push(model.stop, () => c.runtime.close());
  const said = (at: number) => JSON.stringify(requests[at].messages);
  const status = async () => ((await (engine as any).q.mcpServerStatus()) as { name: string; status: string }[]).find(({ name }) => name === "mine")?.status;
  return { ...c, requests, status, has: (at: number, tool: string) => requests[at].tools.some(({ name }: any) => name === tool), told: (at: number, tool: string) => said(at).includes(`\\n${tool}`), said };
}

const line = "still starting when this message was sent: mine.";

test("Claude's first message goes out before a server has answered, and its tools join the running turn", async () => {
  const server = gatedServer("look");
  closing.push(server.stop);
  const c = begin([untilReady, { call: [["ToolSearch", { query: "select:mcp__mine__look" }]] }, { call: [["mcp__mine__look", {}]] }, { say: "done" }], { mine: server.entry });
  await c.runtime.start("go");
  await until(() => c.requests.length === 1, 20_000);
  expect(c.told(0, "mcp__mine__look")).toBe(false);
  expect(c.said(0)).toContain(line);
  server.open();
  while ((await c.status()) !== "connected") await Bun.sleep(50);
  writeFileSync(c.path("ready"), "");
  await c.runtime.whenIdle();
  expect(c.told(1, "mcp__mine__look")).toBe(true);
  expect(c.has(2, "mcp__mine__look")).toBe(true);
  expect(c.of("toolResult").at(-1)).toMatchObject({ status: "ok" });
  expect(c.of("failure")).toEqual([]);
}, 60_000);

test("no line is said about a server that is there", async () => {
  const c = begin([], { mine: programServer(folder(), "look").entry });
  await c.runtime.start();
  await c.say("first");
  while ((await c.status()) !== "connected") await Bun.sleep(50);
  await c.say("second");
  const { messages } = c.requests.at(-1);
  expect(JSON.stringify(messages.slice(messages.findLastIndex(({ role }: any) => role === "assistant")))).not.toContain("still starting");
  expect(c.told(c.requests.length - 1, "mcp__mine__look")).toBe(true);
}, 60_000);

test("a server that never answers holds nothing, and its program ends with the chat", async () => {
  const server = programServer(folder(), "look", true);
  const c = begin([], { mine: server.entry });
  await c.runtime.start();
  const at = performance.now();
  await c.say("go");
  expect(performance.now() - at).toBeLessThan(15_000);
  expect(c.said(0)).toContain(line);
  await until(() => server.started().length === 1, 5000);
  await c.runtime.close();
  await until(() => server.running().length === 0, 15_000);
}, 60_000);

test("a question about the servers that is not answered holds nothing either", async () => {
  const c = begin([], { mine: programServer(folder(), "look").entry }, (engine) => {
    const open = engine.open.bind(engine);
    engine.open = (conversation: object) => {
      open(conversation);
      engine.q.mcpServerStatus = () => new Promise(() => {});
    };
  });
  await c.runtime.start("go");
  await c.runtime.whenIdle();
  expect(c.of("failure")).toEqual([]);
  expect(c.said(0)).not.toContain("still starting");
}, 30_000);
