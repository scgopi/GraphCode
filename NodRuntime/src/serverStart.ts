export interface ServerStartOptions {
  /** Ends once the server has answered. Only one is started at a time. */
  start(name: string): Promise<unknown>;
  stop(name: string): Promise<unknown>;
  /** It did not answer in its second try, or in one the person asked for. */
  gaveUp?(name: string): void;
  /** How long a server may take, and how long in its second try, in milliseconds. */
  limits?: [first: number, second: number];
}

const usual: [number, number] = [5000, 60_000];

/** Brings up a session's tool servers beside its turns. One that takes long goes behind the others, for they wait for it. */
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
    const [first, second] = this.options.limits ?? usual;
    return (this.last = this.each([...this.names], first, true).then((slow) => this.each(slow, second, false)));
  }

  /** One that was given up, behind whatever is being started now. */
  again(name: string): void {
    this.left.push(name);
    this.last = this.last.then(() => this.each([name], (this.options.limits ?? usual)[1], false));
  }

  close(): void {
    this.over.abort();
  }

  private async each(names: string[], limit: number, triesAgain: boolean): Promise<string[]> {
    const late: string[] = [];
    for (const name of names) {
      if (this.over.signal.aborted) break;
      const isUp = await this.isUpWithin(name, limit);
      if (this.over.signal.aborted) break;
      if (!isUp) {
        await this.options.stop(name).catch(() => {});
        this.connecting.delete(name);
        if (triesAgain) late.push(name);
        else this.options.gaveUp?.(name);
      }
      if (isUp || !triesAgain) this.left = this.left.filter((one) => one !== name);
    }
    return late;
  }

  private async isUpWithin(name: string, limit: number): Promise<boolean> {
    let timer: ReturnType<typeof setTimeout> | undefined;
    const isLate = new Promise<boolean>((resolve) => {
      timer = setTimeout(() => resolve(false), limit);
      this.over.signal.addEventListener("abort", () => resolve(false), { once: true });
    });
    const isOver = this.options.start(name).then(() => true, () => true);
    return Promise.race([isOver, isLate]).finally(() => clearTimeout(timer));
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
