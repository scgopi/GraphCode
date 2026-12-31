import { chmodSync, existsSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { CodexEngine } from "../src/codexEngine";
import { LinkedCodexSignIn } from "./linkedSignIn";
import { programs } from "../src/installedEngine";
import { chat, folder, type Person } from "./engineChat";

/** What a scripted turn of the stand-in can do. It runs in another process, so it sees nothing of the test's. */
export interface StandInTurn {
  notify(method: string, params?: object): void;
  /** A command from start to end; returns Codex's reading of Nod's answer. */
  command(id: string, command: string, more?: { exitCode?: number | null; params?: object; isUnasked?: boolean }): Promise<string>;
  edit(id: string, changes: object[], more?: { status?: string; params?: object; write?: Record<string, string>; isUnasked?: boolean }): Promise<string>;
  ask(method: string, params: object): Promise<any>;
  say(text: string): void;
  sleep(ms: number): Promise<void>;
  cwd: string;
  text: string;
  threadId: string;
}

export interface StandIn {
  account?: object | null;
  layers?: object[];
  thread?: object;
  /** Methods the program never answers. */
  silent?: string[];
  refuses?: Record<string, string>;
  /** Whatever is said in one go also arrives in one go, so its answer to a request is no longer ahead. */
  isAtOnce?: boolean;
  turn?: (turn: StandInTurn, index: number) => Promise<void> | void;
}

async function serve(setup: Omit<StandIn, "turn">, script: StandIn["turn"], logFile: string): Promise<void> {
  const { appendFileSync, writeFileSync } = await import("node:fs");
  const { createInterface } = await import("node:readline");
  let unsaid = "";
  const send = (message: object) => {
    if (!setup.isAtOnce) return void process.stdout.write(JSON.stringify(message) + "\n");
    if (!unsaid) setImmediate(() => (process.stdout.write(unsaid), (unsaid = "")));
    unsaid += JSON.stringify(message) + "\n";
  };
  const waiting = new Map<number, (result: any) => void>();
  const thread = { approvalPolicy: "untrusted", approvalsReviewer: "user", sandbox: { type: "readOnly", networkAccess: false }, model: "model-a", ...setup.thread };
  const cwd = process.cwd();
  let threads = 0;
  let turns = 0;
  let asks = 0;
  const run = async (threadId: string, turnId: string, text: string, index: number) => {
    const notify = (method: string, params: object = {}) => send({ method, params: { threadId, turnId, ...params } });
    const ask = (method: string, params: object) =>
      new Promise<any>((resolve) => {
        const id = 1000 + asks++;
        waiting.set(id, resolve);
        send({ id, method, params: { threadId, turnId, ...params } });
      });
    const turn: StandInTurn = {
      notify, ask, cwd, text, threadId,
      sleep: (ms) => new Promise((resolve) => setTimeout(resolve, ms)),
      say: (words) => notify("item/completed", { item: { type: "agentMessage", id: `m${Math.random()}`, text: words } }),
      async command(id, command, { exitCode = 0, params = {}, isUnasked } = {}) {
        const item = { type: "commandExecution", id, command, cwd, source: "agent", status: "inProgress", aggregatedOutput: null, exitCode: null, durationMs: null };
        notify("item/started", { item });
        const decision = isUnasked ? "accept" : (await ask("item/commandExecution/requestApproval", { itemId: id, kind: "command", command, cwd, ...params })).decision;
        notify("item/completed", { item: { ...item, ...(decision === "accept" ? { status: exitCode === 0 ? "completed" : "failed", exitCode } : { status: "declined" }) } });
        return decision;
      },
      async edit(id, changes, { params = {}, write = {}, isUnasked } = {}) {
        notify("item/started", { item: { type: "fileChange", id, changes, status: "inProgress" } });
        const decision = isUnasked ? "accept" : (await ask("item/fileChange/requestApproval", { itemId: id, ...params })).decision;
        if (decision === "accept") for (const [path, content] of Object.entries(write)) writeFileSync(path, content);
        notify("item/completed", { item: { type: "fileChange", id, changes, status: decision === "accept" ? "completed" : "declined" } });
        return decision;
      },
    };
    notify("turn/started", { turn: { id: turnId } });
    await script?.(turn, index);
    notify("turn/completed", { turn: { id: turnId, status: interrupted.has(turnId) ? "interrupted" : "completed", error: null } });
  };
  const interrupted = new Set<string>();
  createInterface({ input: process.stdin }).on("line", (line) => {
    appendFileSync(logFile, line + "\n");
    const { id, method, params, result, error } = JSON.parse(line);
    if (!method) {
      waiting.get(id)?.(result ?? { error });
      return;
    }
    if (id === undefined || setup.silent?.includes(method)) return;
    if (setup.refuses?.[method]) return send({ id, error: { code: -32600, message: setup.refuses[method] } });
    const reply = (value: object) => send({ id, result: value });
    switch (method) {
      case "account/read": return reply({ account: setup.account === undefined ? { type: "chatgpt" } : setup.account, requiresOpenaiAuth: true });
      case "config/read": return reply({ config: {}, layers: setup.layers ?? [{ name: { type: "user", file: `${process.env.CODEX_HOME}/config.toml` }, config: {} }] });
      case "thread/start": return reply({ ...thread, thread: { id: `thread-${++threads}` } });
      case "thread/fork": return reply({ ...thread, thread: { id: `fork-${++threads}` } });
      case "thread/resume": return reply({ ...thread, thread: { id: params.threadId } });
      case "thread/turns/list": return reply({ data: [{ id: "turn-before" }] });
      case "model/list": return reply({ data: [{ model: "model-a", displayName: "A", supportedReasoningEfforts: [{ reasoningEffort: "low" }, { reasoningEffort: "ultra" }] }, { model: "model-b", displayName: "B", isDefault: true, supportedReasoningEfforts: [] }, { model: "secret", displayName: "S", hidden: true, supportedReasoningEfforts: [] }], nextCursor: null });
      case "turn/interrupt": interrupted.add(params.turnId); return reply({});
      case "turn/start": {
        const index = turns++;
        reply({ turn: { id: `turn-${index}` } });
        void run(params.threadId, `turn-${index}`, params.input.at(-1).text, index);
        return;
      }
    }
    reply({});
  }).on("close", () => process.exit(0));
}

/** A program that speaks Codex's protocol and does what the test tells it, even what the real one never would. */
export function standInCodex(standIn: StandIn = {}, person?: Person, options: Parameters<typeof chat>[2] = {}) {
  const { turn, ...setup } = standIn;
  const place = folder("nod-standin-");
  const program = join(place, "codex");
  const logFile = join(place, "log");
  writeFileSync(program, `#!${process.execPath}\nif (process.argv[2] === "login") process.exit(process.env.CODEX_HOME.includes("keychain") ? 0 : 1);\n(${serve.toString()})(${JSON.stringify(setup)}, ${turn?.toString()}, ${JSON.stringify(logFile)});\n`);
  chmodSync(program, 0o755);
  const engine = new CodexEngine({
    at: { isSwitchedOn: () => true, find: () => program, version: async () => programs.codex.tested },
    home: join(place, "home"),
    signIn: new LinkedCodexSignIn(join(place, "person")),
  });
  /** The stand-in may be in the middle of its last line. */
  const received = () => (existsSync(logFile) ? readFileSync(logFile, "utf8").split("\n").slice(0, -1).map((line) => JSON.parse(line)) : []) as any[];
  return { ...chat(engine, person, options), engine, program, place, received, sent: (method: string) => received().filter((m) => m.method === method).map((m) => m.params) };
}
