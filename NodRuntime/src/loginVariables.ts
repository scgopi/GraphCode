import { spawn } from "node:child_process";
import { closeSync, constants, existsSync, fstatSync, mkdirSync, openSync, readFileSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { supportDirectory } from "./settings";

export type Variables = Record<string, string>;
type Environment = Record<string, string | undefined>;

/** Everything the person's shell sets, as the app or `graphcoded` last read it. Only ever in memory. */
export const GIVEN = "NOD_VARIABLES";
/** Set where no login shell ran before Nod, so that the variables of this process are not the person's. */
export const DIRECT = "NOD_DIRECT";
/** When the launcher read what it gives, in seconds since 1970. */
export const GIVEN_AT = "NOD_VARIABLES_AT";
/** Someone who changes their shell's files and starts a chat again wants to see it. */
const FRESH_S = 60;

/** A shell may hang on a slow disk for minutes, and what it says then is still good for the next chat. */
export const MOST_MS = 180_000;
/** The one wait there is: on the very first start, when no copy is kept. */
export const FIRST_MS = 3_000;

const isName = (name: string) => /^[A-Za-z_]\w*$/.test(name);
/** What belongs to this process and not to the shell that was read. */
const isOwn = (name: string) => /^(NOD_|ZMX_|GRAPHCODE_|XPC_|__CF|TERM|SHELL_SESSION)|^(PWD|OLDPWD|SHLVL|_|COLUMNS|LINES)$/.test(name);

// MARK: Reading

const END = "\0nod-end\0";
const TELL = "/usr/bin/env -0 >&3; printf '\\0nod-end\\0' >&3";
const zsh = () => ["/bin/zsh", "/usr/bin/zsh", "/usr/local/bin/zsh"].find((path) => existsSync(path));

/** The shells a session goes through: bash as `zmx` starts it, then zsh as every agent is started. Should the first lead nowhere, zsh alone. */
function shells(): string[][] {
  const inner = zsh();
  const bash = ["/bin/bash", "/usr/bin/bash"].find((path) => existsSync(path));
  if (!inner) return bash ? [[bash, "-i", "-l", "-c", TELL]] : [];
  const alone = [inner, "-i", "-l", "-c", TELL];
  return bash ? [[bash, "-i", "-l", "-c", 'exec "$0" "$@"', ...alone], alone] : [alone];
}

/** Undefined when the shell failed, said nothing or took too long. */
export async function readLoginVariables(limitMs = MOST_MS, env: Environment = process.env, ways = shells()): Promise<Variables | undefined> {
  const until = Date.now() + limitMs;
  for (const way of ways) {
    const left = until - Date.now();
    const found = left > 0 ? await askShell(way, left, env) : undefined;
    if (found) return found;
  }
  return undefined;
}

function askShell([program, ...args]: string[], limitMs: number, env: Environment): Promise<Variables | undefined> {
  return new Promise((resolve) => {
    // In a session of its own: an interactive shell would take the terminal from Nod, or be stopped by it.
    const child = spawn(program!, args, {
      stdio: ["ignore", "ignore", "ignore", "pipe"],
      detached: true,
      env: Object.fromEntries(Object.entries(env).filter(([name]) => !/^(NOD_|ZMX_SESSION)/.test(name))),
    });
    let said = Buffer.alloc(0);
    const end = () => {
      try {
        if (child.pid) process.kill(-child.pid, "SIGKILL");
      } catch {
        // It is over already.
      }
    };
    // It would go on hanging without Nod.
    process.once("exit", end);
    let isOver = false;
    const finish = (found?: Variables) => {
      if (isOver) return;
      isOver = true;
      clearTimeout(timer);
      process.off("exit", end);
      pipe.destroy();
      end();
      resolve(found);
    };
    const timer = setTimeout(() => finish(), limitMs);
    const pipe = child.stdio[3] as import("node:stream").Readable;
    pipe.on("error", () => {});
    pipe.on("data", (data: Buffer) => {
      said = Buffer.concat([said, data]);
      const text = said.toString("utf8");
      if (text.endsWith(END)) finish(parse(text.slice(0, -END.length)));
    });
    child.on("error", () => finish());
    // Something the shell left running may hold the pipe open, so its end alone is not waited for.
    child.on("exit", () => setTimeout(() => finish(), 200));
  });
}

function parse(text: string): Variables | undefined {
  const found: Variables = {};
  for (const entry of text.split("\0")) {
    const at = entry.indexOf("=");
    const name = entry.slice(0, at);
    if (at > 0 && isName(name) && !isOwn(name)) found[name] = entry.slice(at + 1);
  }
  return found.PATH ? found : undefined;
}

// MARK: Handing over

/** Takes what the launcher gave out of the environment, so that no program Nod starts gets it as a whole. */
export function takeGiven(env: Environment = process.env): Variables | undefined {
  const given = env[GIVEN];
  delete env[GIVEN];
  if (!given) return undefined;
  try {
    return checked(JSON.parse(Buffer.from(given, "base64").toString("utf8")));
  } catch {
    return undefined;
  }
}

function checked(found: unknown): Variables | undefined {
  if (!found || typeof found !== "object") return undefined;
  const good = Object.entries(found).filter((entry): entry is [string, string] => isName(entry[0]) && !isOwn(entry[0]) && typeof entry[1] === "string");
  const variables = Object.fromEntries(good);
  return variables.PATH ? variables : undefined;
}

/** Whether it changed anything. The temporary folder stays the one of this process: `zmx` finds its sessions by it. */
export function apply(variables: Variables, env: Environment = process.env): boolean {
  let isChanged = false;
  for (const [name, value] of Object.entries(variables)) {
    if (isOwn(name) || (name === "TMPDIR" && env.TMPDIR) || env[name] === value) continue;
    env[name] = value;
    isChanged = true;
  }
  return isChanged;
}

// MARK: The kept copy

export const keptFile = (support = supportDirectory()) => join(support, "nod", "variables.json");

const SECRET_NAME = /KEY|TOKEN|SECRET|PASS|PWD|AUTH|CRED|COOKIE|SESSION|PRIVATE|BEARER|JWT|DSN|LICEN[CS]E|SIGNATURE|WEBHOOK|(^|_)(PIN|PAT|SAS)(_|$)/i;
const SECRET_VALUE = /(^|[^A-Za-z0-9])(sk-|pk-|rk_|sk_|gh[opsur]_|github_pat_|glpat-|xox[a-z]-|AKIA|ASIA|AIza|ya29\.|eyJ|hf_|npm_|dop_v1_)|-----BEGIN|:\/\/[^/\s]*:[^/\s]*@|(bearer|basic) /i;

/** A long word of letters and digits is a key more often than anything a program needs. */
const holdsLongWord = (value: string) => (value.match(/[A-Za-z0-9_+=-]{20,}/g) ?? []).some((word) => /\d/.test(word) && /[A-Za-z]/.test(word));

/** What may lie on the disk. In doubt it does not: Nod gets it from memory a little later. */
export function withoutSecrets(variables: Variables): Variables {
  return Object.fromEntries(
    Object.entries(variables).filter(([name, value]) => !SECRET_VALUE.test(value) && (name === "PATH" || (!SECRET_NAME.test(name) && !holdsLongWord(value)))),
  );
}

export function keep(variables: Variables, file = keptFile()): void {
  const next = `${file}.${process.pid}`;
  try {
    mkdirSync(dirname(file), { recursive: true });
    rmSync(next, { force: true });
    writeFileSync(next, JSON.stringify(withoutSecrets(variables)), { mode: 0o600, flag: "wx" });
    renameSync(next, file);
  } catch {
    rmSync(next, { force: true });
  }
}

/** Only a file that nobody else could have written or read counts: its PATH decides which programs run. */
export function readKept(file = keptFile()): Variables | undefined {
  let at: number | undefined;
  try {
    at = openSync(file, constants.O_RDONLY | constants.O_NOFOLLOW);
    const found = fstatSync(at);
    if (!found.isFile() || found.uid !== process.getuid?.() || (found.mode & 0o077) !== 0) return undefined;
    return checked(JSON.parse(readFileSync(at, "utf8")));
  } catch {
    return undefined;
  } finally {
    if (at !== undefined) closeSync(at);
  }
}

// MARK: The start

export interface StartOptions {
  env?: Environment;
  file?: string;
  read?: () => Promise<Variables | undefined>;
  firstMs?: number;
  /** Called when the wait begins, so that the chat can say what it waits for. */
  onWait?: () => void;
}

export interface Start {
  from: "shell" | "given" | "kept" | "none";
  /** What the shell says after Nod went on without it. Undefined when that is not waited for or nothing came. */
  later?: Promise<Variables | undefined>;
}

/**
 * Gives this process the person's variables before anything reads them. It never waits when there
 * is a copy, however old; a shell that says more later is for the time between two turns.
 */
export async function takeVariables({ env = process.env, file = keptFile(), read = () => readLoginVariables(MOST_MS, env), firstMs = FIRST_MS, onWait }: StartOptions = {}): Promise<Start> {
  const isDirect = env[DIRECT] !== undefined;
  delete env[DIRECT];
  const isFresh = Math.abs(Date.now() / 1000 - Number(env[GIVEN_AT])) < FRESH_S;
  delete env[GIVEN_AT];
  const given = takeGiven(env);
  if (!isDirect) return { from: "shell" };
  if (given) apply(given, env);
  if (given && isFresh) return { from: "given" };
  const later = read().then((found) => {
    if (found) keep(found, file);
    return found;
  }, () => undefined);
  if (given) return { from: "given", later };
  const kept = readKept(file);
  if (kept) {
    apply(kept, env);
    return { from: "kept", later };
  }
  onWait?.();
  const first = await Promise.race([later, new Promise<undefined>((resolve) => setTimeout(resolve, firstMs))]);
  if (first) {
    apply(first, env);
    return { from: "shell" };
  }
  apply({ PATH: withUsualPlaces(env.PATH ?? "", env.HOME) }, env);
  return { from: "none", later };
}

function withUsualPlaces(path: string, home?: string): string {
  const usual = [...(home ? [join(home, ".local", "bin")] : []), "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"];
  return [...new Set([...path.split(":").filter(Boolean), ...usual])].join(":");
}
