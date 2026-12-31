import { createHash, randomUUID } from "node:crypto";
import { existsSync, mkdirSync, readFileSync, renameSync, writeFileSync } from "node:fs";
import { dirname, isAbsolute, join } from "node:path";

const MOST = 200;
const DAY = 24 * 60 * 60 * 1000;

/**
 * The tool servers that ran into Copilot's time limit when they last started, for all chats of this computer.
 * Until such a one has answered, no chat has the tools of any server, so for a day it starts only when somebody asks.
 */
export class HungServers {
  constructor(
    private readonly path: string,
    private readonly pause = DAY,
    private readonly now: () => number = Date.now,
  ) {}

  has(mark: string): boolean {
    return this.left(mark) > 0;
  }

  /** How long it is still left alone, in milliseconds. */
  left(mark: string): number {
    const since = this.read().get(mark);
    return since === undefined || since > this.now() ? 0 : Math.max(0, since + this.pause - this.now());
  }

  add(mark: string): void {
    const known = this.read();
    known.delete(mark);
    this.write([...known, [mark, this.now()] as const].slice(-MOST));
  }

  remove(mark: string): void {
    const known = this.read();
    if (known.delete(mark)) this.write([...known]);
  }

  private read(): Map<string, number> {
    return new Map(readMarks(this.path).filter(([, since]) => Number.isFinite(since)) as [string, number][]);
  }

  private write(marks: (readonly [string, number])[]): void {
    writeMarks(this.path, marks);
  }
}

export function readMarks(path: string): [string, unknown][] {
  try {
    const found: unknown = JSON.parse(readFileSync(path, "utf8"));
    return Array.isArray(found) ? [] : Object.entries(found as object);
  } catch {
    return [];
  }
}

/** What cannot be written is only not remembered. */
export function writeMarks(path: string, marks: (readonly [string, unknown])[]): void {
  try {
    const fresh = `${path}.${randomUUID()}`;
    mkdirSync(dirname(path), { recursive: true });
    writeFileSync(fresh, JSON.stringify(Object.fromEntries(marks)), { mode: 0o600 });
    renameSync(fresh, path);
  } catch {}
}

/** The same `node tools/server.js` is another program in another project. */
function isOfFolder(settings: unknown, cwd: string): boolean {
  const { command, args, cwd: own } = (settings ?? {}) as { command?: unknown; args?: unknown; cwd?: unknown };
  if (typeof own === "string") return !isAbsolute(own);
  return [command, ...(Array.isArray(args) ? args : [])].some((word) => typeof word === "string" && word !== "" && !isAbsolute(word) && existsSync(join(cwd, word)));
}

/** Changes with the server's settings and with the variables they name, and tells none of them. */
export function markOf(name: string, settings: unknown, env: Record<string, string | undefined>, cwd?: string): string {
  const text = JSON.stringify([name, settings], (_, value) =>
    value && typeof value === "object" && !Array.isArray(value) ? Object.fromEntries(Object.entries(value).sort(([a], [b]) => (a < b ? -1 : 1))) : value,
  );
  const variables = [...text.matchAll(/\$\{?([A-Za-z_]\w*)/g)].map(([, variable]) => [variable, env[variable!] ?? null]);
  return createHash("sha256").update(JSON.stringify([text, variables, cwd && isOfFolder(settings, cwd) ? cwd : null])).digest("hex");
}
