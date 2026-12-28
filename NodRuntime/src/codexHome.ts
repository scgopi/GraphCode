import { spawn } from "node:child_process";
import { existsSync, lstatSync, mkdirSync, readFileSync, readlinkSync, renameSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";
import { EngineStop, programEnvironment, signedOut } from "./installedEngine";
import { supportDirectory } from "./settings";

/** Where the person's own Codex keeps its sign-in. */
export function personsCodexHome(env: Record<string, string | undefined> = process.env): string {
  return env.CODEX_HOME || join(homedir(), ".codex");
}

export const nodCodexHome = (): string => join(supportDirectory(), "nod", "codex");

/** Tools that act without an approval Nod can answer, or that bring the person's own tools in. */
export const switchedOff = [
  "apps",
  "auth_elicitation",
  "browser_use",
  "browser_use_external",
  "browser_use_full_cdp_access",
  "computer_use",
  "external_agent_memory_import",
  "goals",
  "guardian_approval",
  "hooks",
  "image_generation",
  "in_app_browser",
  "in_app_local_automation",
  "memories",
  "multi_agent",
  "plugin_sharing",
  "plugins",
  "remote_plugin",
  "skill_mcp_dependency_install",
  // Lets a server turn features on again.
  "statsig_gates",
  "tool_suggest",
  "workspace_dependencies",
];

const config = `# Written by GraphCode at each start. Changes here are lost.
approvals_reviewer = "user"
sandbox_mode = "read-only"
web_search = "disabled"
cli_auth_credentials_store = "file"
check_for_update_on_startup = false

[agents]
enabled = false

[analytics]
enabled = false

[feedback]
enabled = false

[features]
default_mode_request_user_input = true
${switchedOff.map((name) => `${name} = false`).join("\n")}
`;

/** Everything Codex reads that could allow a command or start a program of its own. */
const neverHere = ["rules", "hooks.json", "hooks", "plugins", "AGENTS.md", "AGENTS.override.md"];

/** The sign-in, which Nod never opens, and its locks, so that two Codex processes never renew it at the same time. */
const signIn = ["auth.json", "auth.lock", "auth.json.lock"];

/**
 * A folder of Nod's own for Codex. The person's rules can let a command run without asking,
 * and their hooks can answer an approval, so none of them may be there.
 */
export function prepareCodexHome(home = nodCodexHome()): void {
  mkdirSync(home, { recursive: true, mode: 0o700 });
  for (const name of neverHere) rmSync(join(home, name), { recursive: true, force: true });
  const file = join(home, "config.toml");
  if (!existsSync(file) || lstatSync(file).isSymbolicLink() || readFileSync(file, "utf8") !== config) {
    const fresh = `${file}.${process.pid}`;
    writeFileSync(fresh, config, { mode: 0o600 });
    renameSync(fresh, file);
  }
}

/** How Codex gets the person's access. The engine only hands on what this says. */
export interface CodexSignIn {
  /** Called before each start, once Nod's folder for Codex is there. */
  prepare(home: string): Promise<void> | void;
  /** What the program is started with to use it. */
  readonly args?: string[];
  readonly environment?: Record<string, string>;
  /** Why Codex says that nobody is signed in. */
  missing(program: string): Promise<EngineStop>;
}

/** The sign-in of the person's own Codex. Only for development, until Nod has a sign-in of its own. */
export class LinkedCodexSignIn implements CodexSignIn {
  constructor(private readonly persons = personsCodexHome()) {}

  prepare(home: string): void {
    for (const name of signIn) link(join(this.persons, name), join(home, name));
  }

  async missing(program: string): Promise<EngineStop> {
    if (!(await isSignedInElsewhere(program, this.persons))) return signedOut("codex");
    return new EngineStop({
      kind: "signInExpired",
      message: 'Codex keeps your sign-in in the Keychain, where Nod does not look. Add cli_auth_credentials_store = "file" to ~/.codex/config.toml, run “codex login” in a terminal, then send your message again.',
    });
  }
}

function link(target: string, path: string): void {
  try {
    if (readlinkSync(path) === target) return;
  } catch {
    // Not there, or not a link.
  }
  rmSync(path, { force: true });
  try {
    symlinkSync(target, path);
  } catch (error) {
    // Another chat made it in the meantime.
    if ((error as NodeJS.ErrnoException).code !== "EEXIST") throw error;
  }
}

/** The person is signed in, but in the Keychain, where only their own Codex folder finds it. */
export function isSignedInElsewhere(program: string, persons = personsCodexHome()): Promise<boolean> {
  if (existsSync(join(persons, "auth.json"))) return Promise.resolve(false);
  return new Promise((resolve) => {
    const child = spawn(program, ["login", "status"], { stdio: "ignore", env: { ...programEnvironment(), CODEX_HOME: persons } as NodeJS.ProcessEnv });
    const timer = setTimeout(() => child.kill("SIGKILL"), 15_000);
    child.on("error", () => resolve(false));
    child.on("close", (code) => {
      clearTimeout(timer);
      resolve(code === 0);
    });
  });
}
