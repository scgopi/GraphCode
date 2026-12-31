import { spawn } from "node:child_process";
import { existsSync, readFileSync, readdirSync, realpathSync, statSync } from "node:fs";
import { dirname, extname, isAbsolute, join, resolve } from "node:path";
import { hooksFor, type Hook, type HookFile } from "./copilotHooks";

type Env = Record<string, string | undefined>;
export type HookAnswer = { allow: true } | { allow: false; message: string; interrupt: boolean };

const FAILED: HookAnswer = { allow: false, message: "Permission request hook failed", interrupt: false };

/**
 * The person's `permissionRequest` and `notification` hooks for a command. Copilot 2 goes past them once a
 * `preToolUse` handler answers "ask", which Nod has to, so they run here, by the rules Copilot itself has for them.
 */
export class PersonHooks {
  private readonly env: Env;

  constructor(
    private readonly files: HookFile[],
    private readonly cwd: string,
    env: Env,
    private readonly sessionId: () => string | undefined,
  ) {
    this.env = forHooks(env);
  }

  /** Undefined when no hook has an opinion. A no counts whatever the others say, also of one that fails. */
  async permission(tool: string, command: string, stopped: AbortSignal): Promise<HookAnswer | undefined> {
    const input = { hookName: "permissionRequest", ...this.about(), toolName: tool, toolInput: { command }, permissionSuggestions: [] };
    let answer: HookAnswer | undefined;
    for (const hook of this.find("permissionRequest", tool)) {
      const found = await this.ask(hook, JSON.stringify(input), stopped).catch(() => FAILED);
      if (stopped.aborted) return FAILED;
      if (found === FAILED) return answer?.allow === false ? answer : FAILED;
      if (found && answer?.allow !== false) answer = found;
    }
    return answer;
  }

  notify(command: string): void {
    const type = "permission_prompt";
    const input = { ...this.about(), message: `Run command: ${command}`, title: "Permission needed", hook_event_name: "Notification", notification_type: type };
    for (const hook of this.find("notification", type)) void this.ask(hook, JSON.stringify(input)).catch(() => {});
  }

  private about() {
    return { sessionId: this.sessionId(), timestamp: Date.now(), cwd: this.cwd };
  }

  private find(event: string, subject: string): Hook[] {
    return this.files.flatMap((file) => this.findIn(file, event, subject).map((hook) => ({ ...hook, folder: file.folder })));
  }

  private findIn(file: HookFile, event: string, subject: string): Hook[] {
    const { disableAllHooks, version = 1 } = file.content;
    if (disableAllHooks === true || version !== 1) return [];
    // Those written the way Claude Code does it can use its tool names.
    const isFor = ({ matcher, _vsCodeCompat }: Hook) => (_vsCodeCompat ? !matcher || matcher === "*" || matches(matcher, [subject, capital(subject)]) : matches(matcher, [subject]));
    return hooksFor(file, event).filter((hook) => isFor(hook) && canRun(hook, this.env));
  }

  private async ask(hook: Hook, input: string, stopped?: AbortSignal): Promise<HookAnswer | undefined> {
    const seconds = Number(hook.timeoutSec ?? hook.timeout ?? 30);
    const late = AbortSignal.timeout((seconds > 0 ? seconds : 30) * 1000);
    const over = AbortSignal.any(stopped ? [late, stopped] : [late]);
    try {
      const said = (await (hook.type === "http" ? this.post(hook, input, over) : this.run(hook, input, over))).trim();
      return said ? answerOf(JSON.parse(said)) : undefined;
    } catch (error) {
      if (late.aborted && !(error instanceof SyntaxError)) return undefined;
      if (error === forbidden) return { allow: false, message: "Permission denied by hook.", interrupt: false };
      throw error;
    }
  }

  private run(hook: Hook, input: string, over: AbortSignal): Promise<string> {
    const folder = typeof hook.cwd === "string" ? resolve(this.cwd, hook.cwd) : this.cwd;
    const env = { ...this.env, COPILOT_CLI: "1", COPILOT_PROJECT_DIR: this.cwd, CLAUDE_PROJECT_DIR: this.cwd, ...(hook.env as Env | undefined), COPILOT_HOOK_DIR: hook.folder as string | undefined, COPILOT_HOOK_DEPTH: "1" };
    return new Promise((done, fail) => {
      if (over.aborted) return fail(new Error("stopped"));
      const [program, args] = typeof hook.exec === "string" ? [hook.exec, (hook.args as string[] | undefined) ?? []] : [existsSync("/bin/bash") ? "/bin/bash" : "bash", ["-c", String(hook.bash ?? "exit 1")]];
      const child = spawn(program, args, { cwd: folder, env, detached: true, stdio: ["pipe", "pipe", "ignore"] });
      let said = "";
      let hasEnded = false;
      const isNo = () => {
        try {
          return answerOf(JSON.parse(said))?.allow === false;
        } catch {
          return false;
        }
      };
      // A child it left behind can hold the output open. A no is not lost to that, nor to the time limit.
      const end = () => {
        over.removeEventListener("abort", end);
        if (!hasEnded) {
          try {
            process.kill(-child.pid!, "SIGKILL");
          } catch {}
        }
        child.stdout.destroy();
        if (hasEnded || isNo()) done(said);
        else fail(new Error("stopped"));
      };
      over.addEventListener("abort", end, { once: true });
      child.stdout.setEncoding("utf8").on("data", (text: string) => {
        said += text;
        if (hasEnded && isNo()) end();
      });
      child.on("exit", (code) => {
        hasEnded = true;
        if (code !== 0) fail(code === 2 ? forbidden : new Error(`ended with ${code}`));
        else if (isNo()) end();
      });
      child.stdin.on("error", () => {});
      child.stdin.end(input);
      child.on("error", fail);
      child.on("close", (code) => {
        over.removeEventListener("abort", end);
        if (code === 0) done(said);
        else fail(code === 2 ? forbidden : new Error(`ended with ${code}`));
      });
    });
  }

  private async post(hook: Hook, input: string, over: AbortSignal): Promise<string> {
    const open = new Set(Array.isArray(hook.allowedEnvVars) ? hook.allowedEnvVars : []);
    const filled = (text: string) => text.replace(/\$\{(\w+)\}|\$(\w+)/g, (_, a, b) => (open.has(a ?? b) ? (this.env[a ?? b] ?? "") : ""));
    const headers = Object.fromEntries(Object.entries((hook.headers ?? {}) as Record<string, string>).map(([key, value]) => [key, filled(String(value))]));
    const reply = await fetch(String(hook.url), { method: "POST", headers: { "content-type": "application/json", ...headers }, body: input, signal: over, redirect: "error" });
    if (!reply.ok) throw new Error(`answered ${reply.status}`);
    return await reply.text();
  }
}

/** What Copilot itself keeps from a hook, and Nod's own keys. */
const kept = /^(OTEL_.*|COPILOT_(OTEL_.*|PROVIDER_.*|LOKI_TOKEN.*|API_URL|FEEDBACK_API_URL|GITHUB_TOKEN|SDK_AUTH_TOKEN|AGENT_MODEL|AGENT_REASONING_EFFORT|OFFLINE)|GITHUB_(COPILOT_API_TOKEN|COPILOT_GITHUB_TOKEN|MCP_SERVER_TOKEN)|ANTHROPIC_API_KEY|OPENAI_API_KEY|NOD_.*_KEY)$/;

function forHooks(env: Env): Env {
  const given = Object.fromEntries(Object.entries(env).filter(([name]) => !kept.test(name)));
  // As Copilot does: git takes no repository that a project only pretends to be.
  return given.GIT_CONFIG_COUNT ? given : { ...given, GIT_CONFIG_COUNT: "1", GIT_CONFIG_KEY_0: "safe.bareRepository", GIT_CONFIG_VALUE_0: "explicit" };
}

const forbidden = new Error("The hook ended with 2.");
const capital = (text: string) => text.charAt(0).toUpperCase() + text.slice(1);

function matches(matcher: unknown, names: string[]): boolean {
  if (matcher === undefined) return true;
  try {
    const whole = new RegExp(`^(?:${String(matcher)})$`);
    return names.some((name) => whole.test(name));
  } catch {
    return false;
  }
}

/** Copilot leaves out one that names a program and a command line, or whose `args` are no list of words. */
function canExec({ exec, args = [], bash, command, powershell }: Hook): boolean {
  return typeof exec === "string" && [bash, command, powershell].every((one) => one === undefined) && Array.isArray(args) && args.every((one) => typeof one === "string");
}

/** What Copilot leaves out as not valid, it leaves out here too. */
function canRun(hook: Hook, env: Env): boolean {
  if (hook.type === "http") {
    const url = URL.parse(String(hook.url));
    const isHere = url !== null && ["localhost", "127.0.0.1", "[::1]"].includes(url.hostname);
    return url?.protocol === "https:" || (url?.protocol === "http:" && (env.COPILOT_HOOK_ALLOW_HTTP_AUTH_HOOKS === "1" || (isHere && env.COPILOT_HOOK_ALLOW_LOCALHOST === "1")));
  }
  if (hook.exec !== undefined) return hook.type === "command" && canExec(hook);
  return hook.type === "command" && [hook.bash, hook.powershell].some((one) => typeof one === "string" && one !== "");
}

function answerOf(said: unknown): HookAnswer | undefined {
  const { behavior, message, interrupt } = (said ?? {}) as Record<string, unknown>;
  if (behavior === "allow") return { allow: true };
  if (behavior !== "deny") return undefined;
  return { allow: false, message: typeof message === "string" && message ? message : "Permission denied by hook.", interrupt: interrupt === true };
}

/** Each file with hooks below these folders, as Copilot looks for them. */
export function readHooks(directories: string[]): HookFile[] {
  return directories.flatMap((directory) => hookFiles(directory)).flatMap((path) => {
    const content = read(path);
    return content ? [{ folder: dirname(path), content }] : [];
  });
}

function hookFiles(directory: string, seen = new Set<string>()): string[] {
  try {
    const real = realpathSync(directory);
    if (!isAbsolute(real) || seen.has(real)) return [];
    seen.add(real);
    return readdirSync(directory).filter((name) => !name.startsWith(".")).flatMap((name) => {
      const path = join(directory, name);
      const about = statSync(path, { throwIfNoEntry: false });
      if (about?.isDirectory()) return hookFiles(path, seen);
      if (!about?.isFile() || extname(name).toLowerCase() !== ".json") return [];
      const file = realFile(path);
      if (!file || seen.has(file)) return [];
      seen.add(file);
      return [path];
    });
  } catch {
    return [];
  }
}

/** Undefined for one that may not be read, which has nothing to say. */
function realFile(path: string): string | undefined {
  try {
    return realpathSync(path);
  } catch {
    return undefined;
  }
}

/** Copilot reads past a byte order mark, which JSON.parse does not. */
const textOf = (path: string) => readFileSync(path, "utf8").replace(/^\uFEFF/, "");

function read(path: string): Record<string, unknown> | undefined {
  try {
    const file: unknown = JSON.parse(textOf(path));
    return file && typeof file === "object" ? (file as Record<string, unknown>) : undefined;
  } catch {
    return undefined;
  }
}
