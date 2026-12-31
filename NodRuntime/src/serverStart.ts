export interface ServerStartOptions {
  /** Ends once the server has answered or failed. Only one is started at a time. */
  start(name: string): Promise<unknown>;
  /** It has not answered within the limit. */
  gaveUp?(name: string): void;
  /** How long a server may take, in milliseconds. */
  limit?: number;
}

/** Copilot itself gives up after 60 seconds, and until then it neither stops the server nor starts another. */
const usual = 55_000;

/** Brings up a session's tool servers beside its turns, one after the other. */
export class ServerStart {
  private left: string[];
  private readonly connecting = new Set<string>();
  private readonly over = new AbortController();
  private last: Promise<unknown> = Promise.resolve();

  constructor(
    private readonly names: string[],
    private readonly options: ServerStartOptions,
  ) {
    this.left = [...names];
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
    return (this.last = this.each([...this.names]));
  }

  /** One that was given up, behind whatever is being started now. */
  again(name: string): void {
    this.left.push(name);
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

/** One line for the agent, so that it does not take a tool that is on its way for one it has not got. */
export function comingLine(names: string[]): string | undefined {
  if (names.length === 0) return undefined;
  // A project chooses its servers' names, so one that could be read as words of ours is left out.
  const known = names.filter((name) => /^[A-Za-z0-9_-]{1,40}$/.test(name));
  const others = names.length - known.length;
  const list = [...known, ...(others ? [`${others} more`] : [])].join(", ");
  return `Tool servers that were still starting when this message was sent: ${list}. Their tools join while you work, as soon as each is ready. If you need one of them, do the rest of the work first. If it is still not there then, say plainly that the server is still starting, not that you have no such tool.`;
}
