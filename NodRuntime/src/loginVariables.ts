import { closeSync, constants, existsSync, fstatSync, mkdirSync, openSync, readFileSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { supportDirectory } from "./settings";

export type Variables = Record<string, string>;
type Environment = Record<string, string | undefined>;

/** Everything the person's shell sets, as the app or `graphcoded` last read it. Only ever in memory. */
export const GIVEN = "NOD_VARIABLES";
/** When the shell said them, in seconds since 1970. */
export const GIVEN_AT = "NOD_VARIABLES_AT";
/** Set where no login shell ran before Nod, so that the variables of this process are not the person's. */
export const DIRECT = "NOD_DIRECT";

/** A shell may hang on a slow disk for minutes, and what it says then is still good for the next chat. */
export const MOST_MS = 180_000;
/** On the very first start, when no copy is kept, the chat waits this long. With one only its first message does. */
export const FIRST_MS = 3_000;
/** What was given is whole, so only a change since then is missed by not waiting. */
export const GIVEN_MS = 1_000;
const FRESH_MS = 600_000;
/** Nobody waits for such a loop, and a command of it that misses a key fails. */
export const ALONE_MS = 30_000;

const isName = (name: string) => /^[A-Za-z_]\w*$/.test(name);
/** What belongs to this process and not to the shell that was read. */
const isOwn = (name: string) => /^(NOD_|ZMX_|GRAPHCODE_|XPC_|__CF|TERM|SHELL_SESSION)|^(PWD|OLDPWD|SHLVL|_|COLUMNS|LINES)$|TTY$/.test(name);

// MARK: Reading

const END = "\0nod-end\0";
/** An interactive bash closes all below this one. */
const CHANNEL = 21;
const TELL = `/usr/bin/env -0 >&${CHANNEL}; printf '\\0nod-end\\0' >&${CHANNEL}`;
const zsh = () => ["/bin/zsh", "/usr/bin/zsh", "/usr/local/bin/zsh"].find((path) => existsSync(path));

const bash = () => ["/bin/bash", "/usr/bin/bash"].find((path) => existsSync(path));

/** The shells a session goes through: bash as `zmx` starts it, then zsh as every agent is started. Should the first lead nowhere, zsh alone. */
function shells(): string[][] {
  const inner = zsh();
  const outer = bash();
  if (!inner) return outer ? [[outer, "-i", "-l", "-c", TELL]] : [];
  const alone = [inner, "-i", "-l", "-c", TELL];
  return outer ? [[outer, "-i", "-l", "-c", 'exec "$0" "$@"', ...alone], alone] : [alone];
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

/**
 * Before the shell takes its place, this leaves a helper in its group that ends the group once Nod is
 * gone, however that ended: a zsh in the middle of opening its closed terminal hears nothing but KILL.
 * Its parent is gone at once, so that the shell has no child it did not start.
 */
const MOVE = `exec ${CHANNEL}>&3 3>&-
trap '' HUP
( ( read -r -u 4; kill -KILL -$$ ) & )
trap - HUP
exec 4<&-
exec "$0" "$@"`;

/** In a terminal of its own, as start files look for one, and in a session of its own, so that it cannot take the terminal of Nod. */
async function askShell(way: string[], limitMs: number, env: Environment): Promise<Variables | undefined> {
  const mover = bash();
  if (!mover) return undefined;
  const child = Bun.spawn([mover, "-c", MOVE, ...way], {
    stdio: ["ignore", "ignore", "ignore", "pipe", "pipe"],
    terminal: { cols: 80, rows: 24, data() {} },
    env: { TERM: "xterm-256color", ...Object.fromEntries(Object.entries(env).filter(([name]) => !/^(NOD_|ZMX_SESSION)/.test(name))) },
  });
  const end = () => {
    // Closing the terminal ends what the shell started in groups of their own.
    child.terminal?.close();
    try {
      process.kill(-child.pid, "SIGKILL");
    } catch {
      // It is over already.
    }
  };
  // It would go on hanging without Nod.
  process.once("exit", end);
  let said = Buffer.alloc(0);
  const answer = (async () => {
    for await (const data of Bun.file(child.stdio[3] as number).stream()) {
      said = Buffer.concat([said, data]);
      const text = said.toString("utf8");
      if (text.endsWith(END)) return parse(text.slice(0, -END.length));
    }
    return undefined;
  })().catch(() => undefined);
  let timer: ReturnType<typeof setTimeout> | undefined;
  const tooLong = new Promise<undefined>((resolve) => (timer = setTimeout(() => resolve(undefined), limitMs)));
  // Something the shell left running may hold the channel open, so its end alone is not waited for.
  const over = child.exited.then(() => Bun.sleep(200)).then(() => undefined);
  try {
    return await Promise.race([answer, tooLong, over]);
  } finally {
    clearTimeout(timer);
    process.off("exit", end);
    end();
    // Nobody else does, and only after the group is over: what ends it must not find a group of that number later.
    closeSync(child.stdio[4] as number);
  }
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

/** New in every shell although nothing was changed, so no reason to start a program again. */
const isPerShell = (name: string) => /SESSION_(KEY|ID)$|^FNM_MULTISHELL_PATH$/.test(name);
const settled = (value?: string) => value?.replace(/\/fnm_multishells\/[^/:]+/g, "/fnm_multishells");

/** Whether it changed anything. The temporary folder stays the one of this process: `zmx` finds its sessions by it. */
export function apply(variables: Variables, env: Environment = process.env): boolean {
  let isChanged = false;
  for (const [name, value] of Object.entries(variables)) {
    if (isOwn(name) || (name === "TMPDIR" && env.TMPDIR) || env[name] === value) continue;
    isChanged ||= !isPerShell(name) && settled(env[name]) !== settled(value);
    env[name] = value;
  }
  return isChanged;
}

/** The same for an answer of the shell itself, which says all there is: what it does not have is gone, if it is one of `names`. What the libraries of Nod set for themselves is none of the shell's business. */
export function applyWhole(variables: Variables, names: string[], env: Environment = process.env): boolean {
  const gone = names.filter((name) => env[name] !== undefined && isName(name) && !isOwn(name) && name !== "TMPDIR" && !(name in variables));
  for (const name of gone) delete env[name];
  return apply(variables, env) || gone.some((name) => !isPerShell(name));
}

// MARK: The kept copy

export const keptFile = (support = supportDirectory()) => join(support, "nod", "variables.json");

const SECRET_NAME = /KEY|TOKEN|SECRET|PASS|PWD|AUTH|CRED|COOKIE|SESSION|PRIVATE|BEARER|JWT|DSN|LICEN[CS]E|SIGNATURE|WEBHOOK|(^|_)(PIN|PAT|SAS)(_|$)/i;
const PLACE_NAME = /^(HOME|SHELL|HOMEBREW_(PREFIX|CELLAR|REPOSITORY)|\w+_(HOME|DIR|ROOT|PREFIX))$/;
const PLACES_NAME = /^(PATH|MANPATH|INFOPATH)$/;
const WORD_NAME = /^(USER|LOGNAME|LANG|LANGUAGE|LC_\w+|TZ|EDITOR|VISUAL|PAGER|MANPAGER|CLICOLOR)$/;
const PROXY_NAME = /^(https?|all|ftp|no)_proxy$/i;
const isPlace = (value: string) => /^\/(?!\/)[^:?@=]*$/.test(value);

/**
 * What may lie on the disk: only what is known to be harmless by its name and looks it. Everything
 * else comes from the shell a moment later.
 */
export function withoutSecrets(variables: Variables): Variables {
  const kept: Variables = {};
  for (const [name, value] of Object.entries(variables)) {
    if (PLACES_NAME.test(name)) {
      const places = value.split(":").filter(isPlace);
      if (places.length > 0) kept[name] = places.join(":");
    } else if (SECRET_NAME.test(name)) continue;
    else if (PLACE_NAME.test(name) ? isPlace(value) : WORD_NAME.test(name) ? /^[\w./ -]{0,60}$/.test(value) : PROXY_NAME.test(name) && /^((https?|socks5h?):\/\/)?[\w.*,:[\]-]*\/?$/.test(value)) kept[name] = value;
  }
  return kept;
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
  read?: (env: Environment) => Promise<Variables | undefined>;
  firstMs?: number;
  /** Called when the wait begins, so that the chat can say what it waits for. */
  onWait?: () => void;
}

export interface Start {
  from: "shell" | "given" | "kept" | "none";
  /** What the shell says after Nod went on without it. Undefined when that is not waited for or nothing came. */
  later?: Promise<Variables | undefined>;
  /** All there were at the start. */
  names?: string[];
  /** Given, and read from the shell only minutes ago. */
  isFresh?: boolean;
}

/** How long the first message waits for the shell. */
export function firstTurnWait({ from, isFresh }: Start, isAlone: boolean): number {
  if (isAlone) return ALONE_MS;
  // It waited already where nothing was kept.
  if (from === "none") return 0;
  if (from === "given") return isFresh ? 0 : GIVEN_MS;
  return FIRST_MS;
}

function takeIsFresh(env: Environment): boolean {
  const age = Date.now() - Number(env[GIVEN_AT] || Number.NaN) * 1000;
  delete env[GIVEN_AT];
  return age >= 0 && age < FRESH_MS;
}

/**
 * Gives this process variables to start with, before anything reads them. It never waits when some
 * were given or kept. The shell is asked in any case, with what this process had before: only its
 * answer counts, and what was taken out of its files must not come back from an older one.
 */
export async function takeVariables({ env = process.env, file = keptFile(), read, firstMs = FIRST_MS, onWait }: StartOptions = {}): Promise<Start> {
  const isDirect = env[DIRECT] !== undefined;
  delete env[DIRECT];
  const isFresh = takeIsFresh(env);
  const given = takeGiven(env);
  if (!isDirect) return { from: "shell" };
  const before = { ...env };
  const later = (read ?? ((env) => readLoginVariables(MOST_MS, env)))(before).then((found) => {
    if (found) keep(found, file);
    return found;
  }, () => undefined);
  if (given) {
    apply(given, env);
    return { from: "given", later, names: Object.keys(env), isFresh };
  }
  const kept = readKept(file);
  if (kept) {
    apply(kept, env);
    return { from: "kept", later, names: Object.keys(env) };
  }
  onWait?.();
  const first = await Promise.race([later, new Promise<undefined>((resolve) => setTimeout(resolve, firstMs))]);
  if (first) {
    applyWhole(first, Object.keys(env), env);
    return { from: "shell" };
  }
  apply({ PATH: withUsualPlaces(env.PATH ?? "", env.HOME) }, env);
  return { from: "none", later, names: Object.keys(env) };
}

function withUsualPlaces(path: string, home?: string): string {
  const usual = [...(home ? [join(home, ".local", "bin")] : []), "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"];
  return [...new Set([...path.split(":").filter(Boolean), ...usual])].join(":");
}
