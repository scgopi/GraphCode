import { expect, test } from "bun:test";
import type { CopilotClientOptions } from "@github/copilot-sdk";
import { ClaudeEngine } from "../src/claudeEngine";
import { CopilotEngine } from "../src/copilotEngine";
import { folder } from "./engineChat";
import { standInAgy } from "./standInAgy";
import { standInCodex } from "./standInCodex";

const environment = { TMPDIR: "/t/nod-1", ZMX_DIR: "/z" };

test("Claude Code starts with the chat's temporary folder", async () => {
  let env: Record<string, string | undefined> | undefined;
  const query = (({ options }: { options: { env: typeof env } }) => ((env = options.env), { async *[Symbol.asyncIterator]() {}, close() {}, supportedModels: async () => [] })) as never;
  const engine = new ClaudeEngine({ apiKey: "k", configDir: folder(), query });
  await engine.start({ cwd: folder(), environment });
  expect(env).toMatchObject({ ...environment, ANTHROPIC_API_KEY: "k" });
  await engine.close();
});

test("Copilot too, with the rest of what Nod was started with", async () => {
  let given: CopilotClientOptions | undefined;
  const session = { sessionId: "s", on() {}, getEvents: async () => [] };
  const client = { start: async () => {}, createSession: async () => session };
  await new CopilotEngine({ client: (options) => ((given = options), client as never) }).start({ cwd: folder(), environment });
  expect(given?.env).toMatchObject({ ...environment, PATH: process.env.PATH });
  await new CopilotEngine({ env: { ONLY: "1" }, client: (options) => ((given = options), client as never) }).start({ cwd: folder(), environment });
  expect(given?.env).toEqual({ ONLY: "1", ...environment });
});

test.each([
  ["Codex", standInCodex],
  ["Antigravity", standInAgy],
])("%s too", async (_, standIn) => {
  const c = standIn({ turn: ({ say }: { say(text: string): void }) => say(`${process.env.TMPDIR} ${process.env.ZMX_DIR}`) } as never);
  await c.runtime.start("go");
  await c.runtime.whenIdle();
  expect(c.of("turnEnded")[0]?.summary).toMatch(/\/nod-\w{6} \/.*zmx/);
  await c.runtime.close();
});
