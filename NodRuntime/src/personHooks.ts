import { spawn } from "node:child_process";
import { existsSync, readFileSync, readdirSync, realpathSync, statSync } from "node:fs";
import { dirname, extname, isAbsolute, join, resolve } from "node:path";

type Env = Record<string, string | undefined>;
type Hook = Record<string, unknown>;
export type HookAnswer = { allow: true } | { allow: false; message: string; interrupt: boolean };

const FAILED: HookAnswer = { allow: false, message: "Permission request hook failed", interrupt: false };

/**
 * The person's `permissionRequest` and `notification` hooks for a command. Copilot 2 goes past them once a
 * `preToolUse` handler answers "ask", which Nod has to, so they run here, by the rules Copilot itself has for them.
 */
export class PersonHooks {
  /** Read once, as Copilot does: what is written there during the chat gives nobody a yes. */
  private readonly files: { folder: string; content: Record<string, unknown> }[];
  private readonly env: Env;

  constructor(
    directories: string[],
    private readonly cwd: string,
    env: Env,
    private readonly sessionId: () => string | undefined,
  ) {
    this.env = forHooks(env);
    this.files = directories.flatMap((directory) => hookFiles(directory)).flatMap((path) => {
      const content = read(path);
      return content ? [{ folder: dirname(path), content }] : [];
    });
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
    return this.files.flatMap(({ folder, content }) => this.findIn(content, event, subject).map((hook) => ({ ...hook, folder })));
  }

  private findIn(file: Record<string, unknown>, event: string, subject: string): Hook[] {
    if (file.disableAllHooks === true || (file.version !== undefined && file.version !== 1)) return [];
    const hooks = (file.hooks ?? {}) as Record<string, unknown>;
    const plain = list(hooks[event]).filter((hook) => matches(hook.matcher, [subject]));
    // The way Claude Code writes them: with its own tool names, and with groups.
    const grouped = list(hooks[capital(event)])
      .filter(({ matcher }) => matcher === "" || matcher === "*" || matches(matcher, [subject, capital(subject)]))
      .flatMap((group) => ("hooks" in group ? list(group.hooks) : [group]));
    return [...plain, ...grouped].filter((hook) => canRun(hook, this.env));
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
    const env = { ...this.env, COPILOT_CLI: "1", COPILOT_PROJECT_DIR: this.cwd, CLAUDE_PROJECT_DIR: this.cwd, ...(hook.env as Env | undefined), COPILOT_HOOK_DIR: String(hook.folder), COPILOT_HOOK_DEPTH: "1" };
    return new Promise((done, fail) => {
      if (over.aborted) return fail(new Error("stopped"));
      const command = String(hook.bash ?? hook.command ?? "exit 1");
      const child = spawn(existsSync("/bin/bash") ? "/bin/bash" : "bash", ["-c", command], { cwd: folder, env, detached: true, stdio: ["pipe", "pipe", "ignore"] });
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
const list = (value: unknown): Hook[] => (Array.isArray(value) ? value.filter((one) => one && typeof one === "object") : []);

function matches(matcher: unknown, names: string[]): boolean {
  if (matcher === undefined) return true;
  try {
    const whole = new RegExp(`^(?:${String(matcher)})$`);
    return names.some((name) => whole.test(name));
  } catch {
    return false;
  }
}

/** What Copilot leaves out as not valid, it leaves out here too. */
function canRun(hook: Hook, env: Env): boolean {
  if (hook.type === "http") {
    const url = URL.parse(String(hook.url));
    const isHere = url !== null && ["localhost", "127.0.0.1", "[::1]"].includes(url.hostname);
    return url?.protocol === "https:" || (url?.protocol === "http:" && (env.COPILOT_HOOK_ALLOW_HTTP_AUTH_HOOKS === "1" || (isHere && env.COPILOT_HOOK_ALLOW_LOCALHOST === "1")));
  }
  return (hook.type ?? "command") === "command" && [hook.bash, hook.command, hook.powershell].some((one) => typeof one === "string" && one !== "");
}

function answerOf(said: unknown): HookAnswer | undefined {
  const { behavior, message, interrupt } = (said ?? {}) as Record<string, unknown>;
  if (behavior === "allow") return { allow: true };
  if (behavior !== "deny") return undefined;
  return { allow: false, message: typeof message === "string" && message ? message : "Permission denied by hook.", interrupt: interrupt === true };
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
      return about?.isFile() && extname(name).toLowerCase() === ".json" ? [path] : [];
    });
  } catch {
    return [];
  }
}

/** A file that may hold comments, as Copilot writes its config.json. */
export function readCommented(path: string): Record<string, unknown> | undefined {
  try {
    const plain = readFileSync(path, "utf8").replace(/"(?:\\.|[^"\\])*"|\/\/.*|\/\*[\s\S]*?\*\/|,(?=\s*[}\]])/g, (part) => (part.startsWith('"') ? part : ""));
    return JSON.parse(plain) as Record<string, unknown>;
  } catch {
    return undefined;
  }
}

function read(path: string): Record<string, unknown> | undefined {
  try {
    const file: unknown = JSON.parse(readFileSync(path, "utf8"));
    return file && typeof file === "object" ? (file as Record<string, unknown>) : undefined;
  } catch {
    return undefined;
  }
}
