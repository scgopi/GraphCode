export interface ServerStartOptions {
  /** Ends once the server has answered or failed. Only one is started at a time. */
  start(name: string): Promise<unknown>;
  /** It has not answered within the limit. */
  gaveUp?(name: string): void;
  /** How long a server may take, in milliseconds. */
  limit?: number;
  /** Those that start only when somebody asks. */
  held?: string[];
}

/** Copilot itself gives up after 60 seconds, and until then it neither stops the server nor starts another. */
const usual = 55_000;

/** Brings up a session's tool servers beside its turns, one after the other. */
export class ServerStart {
  private left: string[];
  /** Those to start once the session can take them. */
  private first?: string[];
  private readonly connecting = new Set<string>();
  private readonly over = new AbortController();
  private last: Promise<unknown> = Promise.resolve();

  constructor(
    private readonly names: string[],
    private readonly options: ServerStartOptions,
  ) {
    this.left = names.filter((name) => !options.held?.includes(name));
    this.first = [...this.left];
  }

  /** The servers whose tools may still come by themselves. */
  get coming(): string[] {
    return this.names.filter((name) => this.left.includes(name) || this.connecting.has(name));
  }

  has(name: string): boolean {
    return this.names.includes(name);
  }

  heard(name: string, status: string): void {
    if (status === "pending") this.connecting.add(name);
    else this.connecting.delete(name);
  }

  run(): Promise<unknown> {
    const first = this.first ?? [];
    this.first = undefined;
    return (this.last = this.each(first));
  }

  /** One that was given up, behind whatever is being started now. */
  again(name: string): void {
    this.left.push(name);
    if (this.first) return void this.first.push(name);
    this.last = this.last.then(() => this.each([name]));
  }

  close(): void {
    this.over.abort();
  }

  private async each(names: string[]): Promise<void> {
    for (const name of names) {
      if (this.over.signal.aborted) return;
      const isLate = setTimeout(() => {
        this.connecting.delete(name);
        this.left = this.left.filter((one) => one !== name);
        if (!this.over.signal.aborted) this.options.gaveUp?.(name);
      }, this.options.limit ?? usual);
      await this.options.start(name).catch(() => {});
      clearTimeout(isLate);
      this.left = this.left.filter((one) => one !== name);
    }
  }
}

/** One line for the agent about servers that hung the last time and were not started. */
export function heldLine(names: string[]): string | undefined {
  if (names.length === 0) return undefined;
  return `Tool servers that are not started, because they did not start in 60 seconds last time: ${listed(names)}. Their tools are not there, and waiting does not bring them. If you need one of them, say plainly that this server is not started, and go on with the rest.`;
}

/** A project chooses its servers' names, so one that could be read as words of ours is left out. */
function listed(names: string[]): string {
  const known = names.filter((name) => /^[A-Za-z0-9_-]{1,40}$/.test(name));
  const others = names.length - known.length;
  return [...known, ...(others ? [`${others} more`] : [])].join(", ");
}

/** One line for the agent, so that it does not take a tool that is on its way for one it has not got. */
export function comingLine(names: string[]): string | undefined {
  if (names.length === 0) return undefined;
  return `Tool servers that were still starting when this message was sent: ${listed(names)}. Their tools join while you work, as soon as each is ready. If you need one of them, do the rest of the work first. If it is still not there then, say plainly that the server is still starting, not that you have no such tool.`;
}
