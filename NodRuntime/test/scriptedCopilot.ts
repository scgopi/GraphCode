import { chmodSync, mkdirSync, mkdtempSync, realpathSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { CopilotClient, RuntimeConnection, type CopilotClientOptions, type SessionInferenceOptions, type SessionPolicyOptions } from "@microsoft/copilot-sdk";
import { copilotRuntime } from "../src/agentRuntimes";
import { CopilotEngine, type CopilotEngineOptions } from "../src/copilotEngine";

export type Call = [tool: string, input: object];
/** Several calls in one step run side by side. */
export type Step = Call | Call[] | string;

export const FULL = "\0full";
export type Verdict = string | { fail: number };

/** The real Copilot runtime with a model and a judge that are scripts on loopback: no account, no cost, and a home of its own. */
export function scriptedCopilot(calls: Step[] | ((body: any) => Step | Promise<Step>), judge: (request: string) => Verdict = () => "ALLOW: fine", organisation?: SessionPolicyOptions["managedSettings"], beforeSummary?: () => void | Promise<void>, modelId = "gpt-4.1") {
  const listed = typeof calls === "function" ? [] : calls;
  const home = realpathSync(mkdtempSync(join(tmpdir(), "nod-copilot-")));
  mkdirSync(join(home, "temp"));
  const judged: string[] = [];
  const requests: any[] = [];
  let next = 0;
  const server = Bun.serve({
    hostname: "127.0.0.1",
    port: 0,
    idleTimeout: 0,
    async fetch(request) {
      if (request.method === "GET") return Response.json({ object: "list", data: [{ id: "fake", object: "model" }] });
      const body: any = await request.json();
      const isAgent = (body.tools ?? []).some((tool: any) => tool.function?.name === "bash");
      let message: object;
      let end = "stop";
      if (isAgent && beforeSummary && JSON.stringify(body.messages.at(-1)).includes("detailed summary")) {
        try {
          await beforeSummary();
        } catch (error) {
          return Response.json({ error: { message: (error as Error).message } }, { status: 400 });
        }
      }
      if (isAgent) {
        requests.push(body);
        // Copilot tries a refused request again, and the chat stays full until it is asked for a summary.
        const isFull = listed[next] === FULL && !/detailed summary/i.test(wordsOf(body.messages.at(-1)?.content));
        if (listed[next] === FULL && !isFull) next += 1;
        const step = isFull ? FULL : typeof calls === "function" ? await calls(body) : (listed[next++] ?? "done");
        if (step === FULL) return Response.json({ error: { message: "This model's maximum context length is 128000 tokens. However, your messages resulted in 140000 tokens.", type: "invalid_request_error", code: "context_length_exceeded" } }, { status: 400 });
        if (typeof step === "string") message = { role: "assistant", content: step };
        else {
          end = "tool_calls";
          const together = (typeof step[0] === "string" ? [step] : step) as Call[];
          message = { role: "assistant", content: "", tool_calls: together.map(([name, input], index) => ({ index, id: `call_${next}${index ? `_${index}` : ""}`, type: "function", function: { name, arguments: JSON.stringify(input) } })) };
        }
      } else {
        const words = JSON.stringify(body.messages);
        judged.push(words);
        const verdict = judge(words);
        if (typeof verdict !== "string") return Response.json({ error: { message: "refused" } }, { status: verdict.fail });
        message = { role: "assistant", content: verdict };
      }
      const usage = { prompt_tokens: 10, completion_tokens: 5, total_tokens: 15 };
      const base = { id: "c", created: 1, model: body.model };
      if (!body.stream) return Response.json({ ...base, object: "chat.completion", choices: [{ index: 0, message, finish_reason: end }], usage });
      const chunk = (delta: object, finish: string | null) =>
        `data: ${JSON.stringify({ ...base, object: "chat.completion.chunk", choices: [{ index: 0, delta, finish_reason: finish }], usage: finish ? usage : null })}\n\n`;
      return new Response(chunk(message, null) + chunk({}, end) + "data: [DONE]\n\n", { headers: { "content-type": "text/event-stream" } });
    },
  });
  const scripted: SessionInferenceOptions = {
    providers: [{ name: "script", type: "openai", baseUrl: `http://127.0.0.1:${server.port}/v1`, apiKey: "x", wireApi: "completions" }],
    models: [{ provider: "script", id: "fake", modelId, wireModel: "fake" }],
    defaultProvider: "script",
  };
  const env: Record<string, string | undefined> = { PATH: process.env.PATH, HOME: home, TMPDIR: join(home, "temp"), COPILOT_HOME: home, COPILOT_OFFLINE: "true", COPILOT_AUTO_UPDATE: "false" };
  const client = (options: CopilotClientOptions) => {
    const real = new CopilotClient({
      ...options,
      github: { useLoggedInUser: false },
      runtime: RuntimeConnection.forSpawnedStdio({ path: (options.runtime as { path?: string }).path, workingDirectory: (options.runtime as { workingDirectory?: string }).workingDirectory, baseDirectory: home, env: { ...env, ...(process.env.SAID_LATER ? { SAID_LATER: process.env.SAID_LATER } : {}) } }),
    });
    const { createSession, resumeSession } = real;
    // Offline Copilot has no pick of its own.
    real.createSession = (config) => createSession.call(real, { ...config, model: config.model ?? "fake", inference: { ...config.inference, ...scripted }, github: { capi: { enabled: false } }, ...(organisation ? { policy: { managedSettings: organisation } } : {}) });
    real.resumeSession = (id, config) => resumeSession.call(real, id, { ...config, inference: { ...config.inference, ...scripted }, github: { capi: { enabled: false } } });
    return real;
  };
  // Never the hooks of whoever runs the tests.
  const own = { settingsHooks: join(home, "nod-hooks"), env: () => env };
  const make = () => new CopilotEngine({ client, ...own });
  const makeKeeping = (keepsSignIns = true, options: Partial<CopilotEngineOptions> = {}) =>
    new CopilotEngine({ client, ...own, keepsSignIns, cliPath: withoutKeychain(home), openPage: () => {}, ...options });
  /** Puts a plugin with these servers into the home of this Copilot. */
  const installPlugin = async (name: string, mcpServers: object, { isOff = false } = {}) => {
    const source = join(home, `plugin-${name}`);
    mkdirSync(source);
    writeFileSync(join(source, "plugin.json"), JSON.stringify({ name, version: "1.0.0", description: "A test plugin", mcpServers }));
    const installer = client({ mode: "coding-agent", runtime: RuntimeConnection.forSpawnedStdio({ path: withoutKeychain(home) }) });
    await installer.start();
    await installer.rpc.plugins.install({ source });
    if (isOff) await installer.rpc.plugins.disable({ names: [name] });
    await installer.stop();
  };
  return { home, env, make, makeKeeping, installPlugin, judged, requests, stop: () => server.stop(true) };
}

/** Copilot's own program, kept away from the Keychain of whoever runs the tests: it then keeps sign-ins in its folder. */
export function withoutKeychain(home: string): string {
  if (process.platform !== "darwin") return copilotRuntime()!;
  const program = join(home, "copilot-runtime");
  const closed = ["com.apple.SecurityServer", "com.apple.securityd.xpc", "com.apple.securityd", "com.apple.security.agent"].map((name) => `(global-name "${name}")`).join(" ");
  writeFileSync(program, `#!/bin/sh\nexec /usr/bin/sandbox-exec -p '(version 1)(allow default)(deny mach-lookup ${closed})' '${copilotRuntime()}' "$@"\n`);
  chmodSync(program, 0o755);
  return program;
}

const wordsOf = (content: any): string => (typeof content === "string" ? content : (content ?? []).map(({ text }: any) => text ?? "").join(""));

/** What the human's side of a request says, newest last. */
export const humanWords = (request: any): string[] => request.messages.filter(({ role }: any) => role === "user").map(({ content }: any) => wordsOf(content)).filter((words: string) => !words.startsWith("<system_reminder>"));

export const toolAnswers = (request: any): string[] => request.messages.filter(({ role }: any) => role === "tool").map(({ content }: any) => wordsOf(content));
