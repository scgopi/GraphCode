import { createHash, randomUUID } from "node:crypto";
import { mkdirSync, readFileSync, renameSync, writeFileSync } from "node:fs";
import { dirname } from "node:path";

const MOST = 200;

/**
 * The tool servers that ran into Copilot's time limit when they last started, for all chats of this computer.
 * Until such a one has answered, no chat has the tools of any server, so it starts only when somebody asks.
 */
export class HungServers {
  constructor(private readonly path: string) {}

  has(mark: string): boolean {
    return this.read().includes(mark);
  }

  add(mark: string): void {
    this.write([...this.read().filter((one) => one !== mark), mark].slice(-MOST));
  }

  remove(mark: string): void {
    const known = this.read();
    if (known.includes(mark)) this.write(known.filter((one) => one !== mark));
  }

  private read(): string[] {
    try {
      const found: unknown = JSON.parse(readFileSync(this.path, "utf8"));
      return Array.isArray(found) ? found.filter((one) => typeof one === "string") : [];
    } catch {
      return [];
    }
  }

  /** A server that is not remembered is only started once more. */
  private write(marks: string[]): void {
    try {
      const fresh = `${this.path}.${randomUUID()}`;
      mkdirSync(dirname(this.path), { recursive: true });
      writeFileSync(fresh, JSON.stringify(marks), { mode: 0o600 });
      renameSync(fresh, this.path);
    } catch {}
  }
}

/** Changes with the server's settings and with the variables they name, and tells none of them. */
export function markOf(name: string, settings: unknown, env: Record<string, string | undefined>): string {
  const text = JSON.stringify([name, settings], (_, value) =>
    value && typeof value === "object" && !Array.isArray(value) ? Object.fromEntries(Object.entries(value).sort(([a], [b]) => (a < b ? -1 : 1))) : value,
  );
  const variables = [...text.matchAll(/\$\{?([A-Za-z_]\w*)/g)].map(([, variable]) => [variable, env[variable!] ?? null]);
  return createHash("sha256").update(JSON.stringify([text, variables])).digest("hex");
}
