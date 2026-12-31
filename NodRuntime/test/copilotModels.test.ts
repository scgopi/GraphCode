import { afterEach, expect, test } from "bun:test";
import { mkdirSync, mkdtempSync, realpathSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { CopilotClient, RuntimeConnection } from "@microsoft/copilot-sdk";
import { CopilotEngine } from "../src/copilotEngine";
import { listed } from "../src/level";
import { withoutKeychain } from "./scriptedCopilot";

const ends: (() => void)[] = [];
afterEach(() => ends.splice(0).forEach((end) => end()));

/** Copilot's own program with a made-up account on loopback. */
function account(models: object[]) {
  const home = realpathSync(mkdtempSync(join(tmpdir(), "nod-models-")));
  mkdirSync(join(home, "temp"));
  const server = Bun.serve({
    hostname: "127.0.0.1",
    port: 0,
    fetch(request): Response {
      const { pathname } = new URL(request.url);
      if (pathname.endsWith("/models")) return Response.json({ object: "list", data: models });
      if (pathname.endsWith("/copilot_internal/user")) return Response.json({ login: "nobody", copilot_plan: "individual", chat_enabled: true, endpoints: { api: address } });
      if (pathname.endsWith("/meta")) return Response.json({ models: { object: "list", data: models } });
      return Response.json({}, { status: 404 });
    },
  });
  const address = `http://127.0.0.1:${server.port}`;
  ends.push(() => {
    server.stop(true);
    rmSync(home, { recursive: true, force: true });
  });
  return new CopilotEngine({
    client: (options) =>
      new CopilotClient({
        ...options,
        github: { token: "gho_made_up", useLoggedInUser: false },
        runtime: RuntimeConnection.forSpawnedStdio({ path: withoutKeychain(home), baseDirectory: home, env: { PATH: process.env.PATH, HOME: home, TMPDIR: join(home, "temp"), COPILOT_HOME: home, COPILOT_AUTO_UPDATE: "false", COPILOT_API_URL: address, COPILOT_DEBUG_GITHUB_API_URL: address } }),
      }),
  });
}

const model = (id: string, more: object = {}) => ({
  id,
  name: id,
  object: "model",
  vendor: "x",
  version: id,
  preview: false,
  model_picker_enabled: true,
  capabilities: { type: "chat", family: id, object: "model_capabilities", tokenizer: "o200k_base", limits: { max_context_window_tokens: 128_000 }, supports: { streaming: true, tool_calls: true } },
  supported_endpoints: ["/chat/completions"],
  ...more,
});

test("Copilot names the models that are switched off, and Nod tells them apart from those of the person", async () => {
  const engine = account([
    model("on", { policy: { state: "enabled", terms: "" } }),
    model("off", { policy: { state: "disabled", terms: "" } }),
    model("undecided", { policy: { state: "unconfigured", terms: "" } }),
    model("no-word"),
    model("hidden", { model_picker_enabled: false }),
  ]);

  const { models, unavailable } = listed(await engine.listModels());

  expect(models?.map(({ id }) => id).filter((id) => id !== "auto")).toEqual(["on", "undecided", "no-word"]);
  expect(unavailable?.map(({ id }) => id)).toEqual(["off"]);
}, 30_000);
