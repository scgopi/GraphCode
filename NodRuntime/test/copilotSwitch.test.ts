import { expect, test } from "bun:test";
import { mkdtempSync, realpathSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { CopilotEngine } from "../src/copilotEngine";
import { ContextTooSmall } from "../src/engine";
import { chat } from "./engineChat";
import { withoutKeychain } from "./scriptedCopilot";

const model = (id: string, most: number) => ({
  id, name: id, object: "model", vendor: "anthropic", version: id, preview: false, model_picker_enabled: true, supported_endpoints: ["/chat/completions"],
  policy: { state: "enabled", terms: "" }, billing: { is_premium: false, multiplier: 0 },
  capabilities: {
    type: "chat", family: id, object: "model_capabilities", tokenizer: "o200k_base",
    limits: { max_context_window_tokens: most, max_prompt_tokens: most, max_output_tokens: 4096 },
    supports: { streaming: true, tool_calls: true },
  },
});

/** The real Copilot with an account on loopback that has a large and a small model. */
function account() {
  const asked: string[] = [];
  const data = [model("claude-sonnet-4.5", 200_000), model("claude-haiku-4.5", 40_000)];
  const server = Bun.serve({
    hostname: "127.0.0.1",
    port: 0,
    async fetch(request) {
      const { pathname, origin } = new URL(request.url);
      if (pathname.endsWith("/meta")) return Response.json({ models: { object: "list", data } });
      if (pathname.endsWith("/user")) return Response.json({ login: "nobody", id: 1, copilot_plan: "individual", chat_enabled: true, endpoints: { api: origin } });
      if (!pathname.endsWith("/chat/completions")) return Response.json({}, { status: 404 });
      const body = (await request.json()) as any;
      asked.push(body.model);
      const message = { role: "assistant", content: "answer" };
      const base = { id: "r", created: 1, model: body.model };
      const usage = { prompt_tokens: Math.round(JSON.stringify(body).length / 4), completion_tokens: 5, total_tokens: 5 };
      if (!body.stream) return Response.json({ ...base, object: "chat.completion", choices: [{ index: 0, message, finish_reason: "stop" }], usage });
      const chunk = (delta: object, finish: string | null) => `data: ${JSON.stringify({ ...base, object: "chat.completion.chunk", choices: [{ index: 0, delta, finish_reason: finish }], usage: finish ? usage : null })}\n\n`;
      return new Response(chunk(message, null) + chunk({}, "stop") + "data: [DONE]\n\n", { headers: { "content-type": "text/event-stream" } });
    },
  });
  const home = realpathSync(mkdtempSync(join(tmpdir(), "nod-switch-")));
  const at = `http://127.0.0.1:${server.port}`;
  const env = { PATH: "/usr/bin:/bin", HOME: home, TMPDIR: home, COPILOT_HOME: home, COPILOT_GITHUB_TOKEN: "gho_stand_in", COPILOT_API_URL: at, COPILOT_DEBUG_GITHUB_API_URL: at, COPILOT_AUTO_UPDATE: "false" };
  return { asked, stop: () => server.stop(true), engine: new CopilotEngine({ env: () => env, cliPath: withoutKeychain(home), githubToken: "gho_stand_in" }) };
}

test("a chat too long for a smaller model is summed up on the one it has, and then changes", async () => {
  const { asked, engine, stop } = account();
  const c = chat(engine, { permission: () => "allowOnce" }, { model: "claude-sonnet-4.5" });
  try {
    await c.runtime.start();
    await c.say("word ".repeat(60_000));
    await c.runtime.handle({ type: "setModel", model: "claude-haiku-4.5" });
    expect(new Set(asked)).toEqual(new Set(["claude-sonnet-4.5"]));
    await c.say("and now");
    expect(asked.at(-1)).toBe("claude-haiku-4.5");
    expect(c.of("compacted")).toHaveLength(1);
    expect(c.of("failure")).toEqual([]);
  } finally {
    await c.runtime.close();
    stop();
  }
}, 60_000);

test("a change Copilot does not make leaves the model as it was", async () => {
  const { asked, engine, stop } = account();
  const c = chat(engine, { permission: () => "allowOnce" }, { model: "claude-sonnet-4.5" });
  try {
    await c.runtime.start();
    await c.say("word ".repeat(60_000));
    await expect(engine.setModel("claude-haiku-4.5")).rejects.toThrow(ContextTooSmall);
    expect((engine as any).model).toBe("claude-sonnet-4.5");
    await c.say("go on");
    expect(asked.at(-1)).toBe("claude-sonnet-4.5");
  } finally {
    await c.runtime.close();
    stop();
  }
}, 60_000);
