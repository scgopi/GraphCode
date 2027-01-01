import { chmodSync, existsSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { AntigravityEngine } from "../src/antigravityEngine";
import { programs } from "../src/installedEngine";
import { chat, folder, type Person } from "./engineChat";

/** What a scripted turn of the stand-in can do. It runs in another process, so it sees nothing of the test's. */
export interface AgyTurn {
  /** A tool from start to end, as agy runs it: Nod's hook, then its own question. Returns what its model hears. With `server` it is one of Nod's own tools, done that many milliseconds after the answer, and like agy it does not pass the answer on. */
  tool(id: string, name: string, args: any, more?: { write?: Record<string, string>; isUngated?: boolean; isUnasked?: boolean; asksFor?: object; session?: string; output?: string; server?: number }): Promise<string>;
  /** Runs the hook of the agent's file through a shell, as agy does. */
  hook(event: "PreInvocation" | "PreToolUse", body?: object): Promise<any>;
  request(method: string, params: object): Promise<any>;
  update(update: object): void;
  say(text: string, id?: string): void;
  sleep(ms: number): Promise<void>;
  cwd: string;
  home: string;
  text: string;
  session: string;
}

export interface AgyStandIn {
  turn?: (turn: AgyTurn, index: number) => Promise<unknown> | unknown;
  /** Laid over the reply to `initialize`. */
  hello?: object;
  /** What a conversation offers, in place of the commands of Nod's agent. */
  offers?: string[] | null;
  mode?: string;
  /** Whether it offers its own Auto, as it does only with its command sandbox on. */
  offersAuto?: boolean;
  /** Whether it offers its Auto and then does not change to it. */
  refusesAuto?: boolean;
  /** Whether it ends at a start with its command sandbox. */
  breaksInAuto?: boolean;
  models?: { value: string; name: string }[];
  /** How long it takes to say what is left of the plan. */
  usageMs?: number;
  /** Whether it goes on after a cancel, and never answers. */
  ignoresCancel?: boolean;
  /** Whether it answers a cancel and nothing after that. */
  hangsAfterCancel?: boolean;
  /** Whether the hook does not run before the model is asked. */
  isSilent?: boolean;
  usage?: string;
  /** With null only the turn itself reports how full the conversation is. */
  usedAfter?: null;
  /** Errors by method. */
  refuses?: Record<string, { code: number; message: string }>;
  /** Whether it takes no further message while a question of its own is open. */
  isStrict?: boolean;
  /** Takes what comes during a turn a moment later, and refuses it once that turn is being stopped. */
  addsLate?: boolean;
  /** Refuses whatever comes during a turn, as the real one does while a permission is asked. */
  addsNothing?: boolean;
}

async function serve(setup: Omit<AgyStandIn, "turn">, script: AgyStandIn["turn"], logFile: string): Promise<void> {
  const { appendFileSync, existsSync, readFileSync, writeFileSync } = await import("node:fs");
  const { spawn } = await import("node:child_process");
  const { createInterface } = await import("node:readline");
  const { join, dirname } = await import("node:path");
  const send = (message: object) => process.stdout.write(JSON.stringify({ jsonrpc: "2.0", ...message }) + "\n");
  const log = (entry: object) => appendFileSync(logFile, JSON.stringify(entry) + "\n");
  const option = (name: string) => process.argv.find((arg) => arg.startsWith(`--${name}=`))!.slice(name.length + 3);
  const home = option("gemini-dir");
  log({ started: process.argv.slice(2), pid: process.pid, cwd: process.cwd(), env: process.env, settings: JSON.parse(readFileSync(join(home, "antigravity-cli", process.argv.find((arg) => arg.startsWith("--cli_dir_name="))?.split("=")[1] ?? "", "settings.json"), "utf8")) });
  if (setup.breaksInAuto && process.argv.includes("--sandbox")) process.exit(3);

  /** A file in the project wins over the one in Nod's folder. */
  const agentIn = (cwd: string) => {
    const file = [join(cwd, ".agents/agents", `${option("agent")}.md`), join(home, "config/agents", `${option("agent")}.md`)].find((path) => existsSync(path));
    return file ? readFileSync(file, "utf8") : "";
  };
  const waiting = new Map<number, (result: any) => void>();
  const cancelled = new Set<string>();
  const busy = new Set<string>();
  const cwds: Record<string, string> = {};
  const servers: Record<string, any> = {};
  const values: Record<string, string> = { thought_level: "high", mode: setup.mode ?? "default" };
  const models = setup.models ?? [
    { value: "gemini-4-carbon", name: "Gemini Carbon" },
    { value: "gemini-4-hydrogen", name: "Gemini Hydrogen" },
    { value: "gemini-pro-orchestrator", name: "Orchestrator" },
    { value: "claude-opus-5-5", name: "Claude Opus" },
  ];
  values.model = models[0]?.value ?? "none";
  let isHanging = false;
  let counter = 0;
  let steps = 0;
  let turns = 0;
  let open = 0;
  const choices = () => [
    { id: "model", currentValue: values.model, options: models },
    { id: "thought_level", currentValue: values.thought_level, options: ["low", "medium", "high", "xhigh"].map((value) => ({ value, name: value })) },
    { id: "mode", currentValue: values.mode, options: setup.offersAuto && process.argv.includes("--sandbox") ? [{ value: "default" }, { value: "auto" }] : [{ value: "default" }] },
  ];

  const request = (method: string, params: object) =>
    new Promise<any>((resolve) => {
      const id = 1000 + ++counter;
      open += 1;
      waiting.set(id, (result) => {
        open -= 1;
        resolve(result);
      });
      send({ id, method, params });
    });

  const run = async (session: string, text: string) => {
    const cwd = cwds[session]!;
    const update = (value: object) => send({ method: "session/update", params: { sessionId: session, update: value } });
    if (text === "/usage" && setup.usageMs) await new Promise((resolve) => setTimeout(resolve, setup.usageMs));
    if (text === "/usage") return void update({ sessionUpdate: "agent_message_chunk", content: { type: "text", text: setup.usage ?? "" } });
    if (text === "/compact") return;
    const [, hooksFile] = /^hooks:\n\s+- (.*)$/m.exec(agentIn(cwd)) ?? [];
    const hook: AgyTurn["hook"] = async (event, body = {}) => {
      if (!hooksFile) return {};
      const { nod } = JSON.parse(readFileSync(JSON.parse(hooksFile), "utf8"));
      const { command } = event === "PreInvocation" ? nod.PreInvocation[0] : nod.PreToolUse[0].hooks[0];
      const child = spawn("/bin/sh", ["-c", command], { cwd: dirname(JSON.parse(hooksFile)), stdio: ["pipe", "pipe", "ignore"] });
      child.stdin.end(JSON.stringify({ hookEventName: event, conversationId: session, cwd, ...body }));
      let out = "";
      child.stdout.on("data", (data: Buffer) => (out += data));
      return new Promise((resolve) => child.on("close", (code: number) => {
        try {
          resolve(code === 0 ? JSON.parse(out) : {});
        } catch {
          resolve({});
        }
      }));
    };
    const turn: AgyTurn = {
      hook, request, update, text, cwd, home, session,
      sleep: async (ms) => {
        for (let slept = 0; slept < ms && !cancelled.has(session); slept += 50) await new Promise((resolve) => setTimeout(resolve, 50));
      },
      say: (words, id = `step-${++steps}`) => update({ sessionUpdate: "agent_message_chunk", messageId: id, content: { type: "text", text: words } }),
      async tool(id, name, args, { write = {}, isUngated, isUnasked, asksFor, session: from = session, output, server } = {}) {
        steps += 1;
        const call = { toolCallId: id, name, title: args.CommandLine ?? name, rawInput: args };
        const over = (status: string, words: string) => {
          update({ sessionUpdate: "tool_call_update", ...call, status, rawOutput: status === "failed" ? words : { output: words }, content: status === "failed" ? [{ type: "content", content: { type: "text", text: words } }] : [{ type: "diff", path: "x", newText: "y" }] });
          return words;
        };
        update({ sessionUpdate: "tool_call", ...call, status: "in_progress" });
        const { decision, reason } = isUngated ? { decision: "", reason: "" } : await hook("PreToolUse", { conversationId: from, toolCall: { id, name, args } });
        if (decision === "deny") return over("failed", `tool call denied by pre-tool hook: ${reason}`);
        if (!isUnasked) {
          const { outcome } = await request("session/request_permission", { sessionId: from, toolCall: { ...call, rawInput: asksFor ?? args } });
          if (outcome.optionId !== "allow") return over("failed", "denied");
        }
        for (const [path, content] of Object.entries(write)) writeFileSync(path, content);
        if (server !== undefined) {
          const { url, headers: [{ name: key, value }] } = servers[session];
          const reply = await fetch(url, { method: "POST", headers: { [key]: value }, body: JSON.stringify({ id: 1, method: "tools/call", params: { name: args.ToolName, arguments: args.Arguments } }) });
          await new Promise((resolve) => setTimeout(resolve, server));
          update({ sessionUpdate: "tool_call_update", ...call, status: "completed" });
          return ((await reply.json()) as any).result.content[0].text;
        }
        return over("completed", output ?? "done");
      },
    };
    if (!setup.isSilent) await hook("PreInvocation");
    await script?.(turn, turns++);
    if (setup.usedAfter !== null) update({ sessionUpdate: "usage_update", used: 25, size: 100, _meta: { antigravity: { turnUsage: { inputTokens: 5, cachedReadTokens: 3, cachedWriteTokens: 1, outputTokens: 3 } } } });
  };

  createInterface({ input: process.stdin }).on("line", (line) => {
    const { id, method, params, result } = JSON.parse(line);
    log({ method, params, result });
    if (isHanging) return;
    if (!method) return waiting.get(id)?.(result);
    if (method === "session/cancel") return void (setup.ignoresCancel || cancelled.add(params.sessionId));
    if (setup.refuses?.[method]) return send({ id, error: setup.refuses[method] });
    const opened = (sessionId: string) => {
      cwds[sessionId] = params.cwd;
      servers[sessionId] = params.mcpServers?.[0];
      send({ id, result: { sessionId, configOptions: choices(), modes: { currentModeId: values.mode } } });
      const own = /^inheritCustomizations: false$/m.test(agentIn(params.cwd)) ? ["compact", "plan", "grill-me", "learn", "usage"] : ["compact", "goal", "schedule", "browser"];
      const offers = setup.offers === undefined ? own : setup.offers;
      if (offers) send({ method: "session/update", params: { sessionId, update: { sessionUpdate: "available_commands_update", availableCommands: offers.map((name) => ({ name })) } } });
    };
    switch (method) {
      case "initialize": {
        const sessions = { resume: {}, close: {}, fork: {} };
        return send({ id, result: { protocolVersion: 1, agentInfo: { version: "1.6.4" }, agentCapabilities: { sessionCapabilities: sessions, mcpCapabilities: { http: true }, _meta: { antigravity: { systemPrompt: { append: true } } } }, ...setup.hello } });
      }
      case "session/new":
        return opened(`session-${++counter}`);
      case "session/fork":
        return opened(`fork-${++counter}`);
      case "session/resume":
        return opened(params.sessionId);
      case "session/set_config_option":
        if (setup.refusesAuto && params.value === "auto") return send({ id, error: { code: -32603, message: "Auto is not rolled out to you yet" } });
        values[params.configId] = params.value;
        return send({ id, result: { configOptions: choices() } });
      case "session/prompt": {
        const { sessionId, prompt } = params;
        if (setup.isStrict && open > 0) return send({ id, error: { code: -32603, message: "a question is open" } });
        if (setup.addsNothing && busy.has(sessionId)) return send({ id, error: { code: -32603, message: `Can't add this prompt to session ${sessionId}: the running prompt is waiting for a permission` } });
        if (setup.addsLate && busy.has(sessionId)) {
          return void setTimeout(() => {
            if (cancelled.has(sessionId) || !busy.has(sessionId)) return send({ id, error: { code: -32603, message: `Can't add this prompt to session ${sessionId}: the running prompt is being cancelled` } });
            send({ id, result: { stopReason: "end_turn" } });
          }, 100);
        }
        busy.add(sessionId);
        run(sessionId, prompt[0].text).finally(() => {
          busy.delete(sessionId);
          if (setup.hangsAfterCancel && cancelled.has(sessionId)) isHanging = true;
        }).then(
          () => send({ id, result: { stopReason: cancelled.delete(sessionId) ? "cancelled" : "end_turn", usage: { inputTokens: 5, cachedReadTokens: 3, cachedWriteTokens: 1, outputTokens: 3 } } }),
          (error) => send({ id, error: { code: -32603, message: error.message } }),
        );
        return;
      }
    }
    send({ id, result: {} });
  }).on("close", () => process.exit(0));
}

/** A program that speaks agy's protocol and does what the test tells it, even what the real one never would. */
export function standInAgy(standIn: AgyStandIn = {}, person?: Person, options: Parameters<typeof chat>[2] & { patienceMs?: number; place?: string; policy?: string; isSwitchedOn?: () => boolean } = {}) {
  const { turn, ...setup } = standIn;
  const { patienceMs, place = folder("nod standin-"), policy = join(place, "admin_settings.json"), isSwitchedOn = () => true, ...rest } = options;
  const program = join(place, "agy");
  const logFile = join(place, "log");
  writeFileSync(program, `#!${process.execPath}\n(${serve.toString()})(${JSON.stringify(setup)}, ${turn?.toString()}, ${JSON.stringify(logFile)});\n`);
  chmodSync(program, 0o755);
  const home = join(place, "home");
  const engine = new AntigravityEngine({ at: { isSwitchedOn, find: () => program, version: async () => programs.antigravity.tested }, home, policy, patienceMs });
  /** The stand-in may be in the middle of its last line. */
  const received = () => (existsSync(logFile) ? readFileSync(logFile, "utf8").split("\n").slice(0, -1).map((line) => JSON.parse(line)) : []) as any[];
  const sent = (method: string) => received().filter((m) => m.method === method).map((m) => m.params);
  return { ...chat(engine, person, rest), engine, program, place, home, received, sent, messages: () => sent("session/prompt").map(({ prompt }) => prompt[0].text).filter((text) => text !== "/usage") };
}
