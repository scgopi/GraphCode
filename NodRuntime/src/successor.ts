import { dlopen, FFIType, ptr } from "bun:ffi";
import { spawn } from "node:child_process";
import { statSync } from "node:fs";
import type { GateMemory } from "./permissions";
import { program } from "./program";

/** What only the memory of a run holds. A file of it could be written by the agent it holds back. */
export interface HandOver {
  gate: GateMemory;
  /** Of the run at work, which its limits count. */
  spent: { costUSD: number; tokens: number };
  goalContinuations: number;
  /** The person stopped this message while the next program was looked at. */
  stoppedID?: string;
}

const HANDED = "NOD_HANDED";
const CHECK_MS = 20_000;
/** After a program that could not take over. */
const AGAIN_MS = 10 * 60_000;
/** Linux takes no longer text than 128 KB in one variable. */
const MOST_BYTES = 100_000;

/** Taken out of the environment, so that no program Nod starts gets it. */
export function takeHanded(env: NodeJS.ProcessEnv = process.env): HandOver | undefined {
  const handed = env[HANDED];
  delete env[HANDED];
  if (!handed) return undefined;
  try {
    return JSON.parse(handed) as HandOver;
  } catch {
    return undefined;
  }
}

/** The arguments this chat goes on with. What only its beginning needs would be said again. */
export function resuming(args: string[], conversationID: string): string[] {
  const kept: string[] = [];
  for (let at = 0; at < args.length; at += 1) {
    const [name, value] = args[at]!.split(/=(.*)/s);
    if (!["--prompt", "--inherit", "--instead-of", "--resume"].includes(name!)) kept.push(args[at]!);
    else if (value === undefined) at += 1;
  }
  return [...kept, "--resume", conversationID];
}

/** Which program a file holds and that it takes these arguments. Undefined when it does not say. */
function ask(path: string, args: string[]): Promise<string | undefined> {
  return new Promise((resolve) => {
    let said = "";
    const child = spawn(path, [...args, "--check"], { stdio: ["ignore", "pipe", "ignore"], timeout: CHECK_MS, killSignal: "SIGKILL" });
    child.stdout.on("data", (part) => (said += part));
    child.on("error", () => resolve(undefined));
    child.on("close", (code) => resolve(code === 0 && /^[0-9a-f]{16}\n$/.test(said) ? said.trim() : undefined));
  });
}

/**
 * The Nod that an update has put in the place of this one. It takes over this very process, so
 * the terminal, the session and whoever watches them notice nothing.
 */
export class Successor {
  private seen: string | undefined;
  private notBefore = 0;
  private checked: string | undefined;

  constructor(
    private readonly args: string[],
    /** Not where the file really is: a host's link leads to the new version. */
    private readonly path = process.argv0.startsWith("/") ? process.argv0 : process.execPath,
    private readonly own = program,
  ) {
    this.seen = this.facts();
  }

  /** Cheap enough for every turn. */
  isThere(): boolean {
    const facts = this.facts();
    return facts !== undefined && facts !== this.seen && Date.now() >= this.notBefore;
  }

  async isReady(conversationID: string): Promise<boolean> {
    const facts = (this.checked = this.facts());
    const found = facts && (await ask(this.path, resuming(this.args, conversationID)));
    if (found && found !== this.own) return true;
    if (found) this.seen = facts;
    else this.failed();
    return false;
  }

  failed(): void {
    process.stderr.write("graphcode-nod: the installed version could not take over, so this one goes on\n");
    this.notBefore = Date.now() + AGAIN_MS;
  }

  /** Comes back only when it did not work. */
  take(conversationID: string, handed: HandOver): void {
    const words = JSON.stringify(handed);
    if (Buffer.byteLength(words) > MOST_BYTES) return;
    // The system may kill a process whose file is being written.
    if (this.facts() !== this.checked) return;
    const texts: Buffer[] = [];
    const text = (value: string) => {
      const bytes = Buffer.from(value + "\0");
      texts.push(bytes);
      return ptr(bytes);
    };
    const list = (values: string[]) => new BigUint64Array([...values.map((value) => BigInt(text(value))), 0n]);
    const args = list([this.path, ...resuming(this.args, conversationID)]);
    const env = list([...Object.entries(process.env).map(([name, value]) => `${name}=${value}`), `${HANDED}=${words}`]);
    try {
      const library = dlopen(process.platform === "darwin" ? "libSystem.B.dylib" : "libc.so.6", {
        execve: { args: [FFIType.ptr, FFIType.ptr, FFIType.ptr], returns: FFIType.i32 },
      });
      library.symbols.execve(text(this.path), ptr(args), ptr(env));
    } catch {
      // The same as a call that came back.
    }
  }

  private facts(): string | undefined {
    try {
      const { dev, ino, size, mtimeMs } = statSync(this.path);
      return [dev, ino, size, mtimeMs].join(" ");
    } catch {
      return undefined;
    }
  }
}
