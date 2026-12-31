import { spawn } from "node:child_process";
import { existsSync, readlinkSync, rmSync, symlinkSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";
import { signInFiles, type CodexSignIn } from "../src/codexHome";
import { EngineStop, programEnvironment, signedOut } from "../src/installedEngine";

/** Where the person's own Codex keeps its sign-in. */
export function personsCodexHome(env: Record<string, string | undefined> = process.env): string {
  return env.CODEX_HOME || join(homedir(), ".codex");
}

/** The sign-in of the person's own Codex. Kept out of src, so that no program we build can use it. */
export class LinkedCodexSignIn implements CodexSignIn {
  constructor(private readonly persons = personsCodexHome()) {}

  prepare(home: string): void {
    for (const name of signInFiles) link(join(this.persons, name), join(home, name));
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
