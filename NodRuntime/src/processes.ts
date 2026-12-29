import { execFile } from "node:child_process";

interface Row {
  pid: number;
  parent: number;
  seconds: number;
}

interface Look {
  all: Row[];
  /** When `ps` looked. */
  at: number;
}

/** `[[dd-]hh:]mm:ss`, which every `ps` prints. */
export function elapsedSeconds(text: string): number {
  const [days, clock] = text.includes("-") ? text.split("-") : ["0", text];
  return clock!.split(":").reduce((sum, part) => sum * 60 + Number(part), 0) + Number(days) * 86_400;
}

const startedAt = Date.now() - process.uptime() * 1000;
/** Every `ps` that may be in the answer of another one: they are no part of a command. */
const ownLooks = new Set<number | undefined>();
let looking = 0;

/** Undefined when `ps` gave no answer. A good one always has this process in it. */
async function look(): Promise<Look | undefined> {
  const asked = Date.now();
  const all = await rows();
  // On a busy Mac `ps` starts late or answers late. The age it gives this process says when it looked.
  const own = all.find((row) => row.pid === process.pid);
  return own && { all, at: Math.min(Date.now(), Math.max(asked, startedAt + own.seconds * 1000)) };
}

function rows(): Promise<Row[]> {
  looking += 1;
  return new Promise((resolve) => {
    const ps = execFile("ps", ["-axo", "pid=,ppid=,etime="], { timeout: 10_000 }, (error, out) => {
      const own = new Set(ownLooks);
      looking -= 1;
      if (looking === 0) ownLooks.clear();
      if (error) return resolve([]);
      resolve(
        out.split("\n").flatMap((line) => {
          const [pid, parent, etime] = line.trim().split(/\s+/);
          return pid && parent && etime && !own.has(Number(pid)) ? [{ pid: Number(pid), parent: Number(parent), seconds: elapsedSeconds(etime) }] : [];
        }),
      );
    });
    ownLooks.add(ps.pid);
  });
}

/** What this process started, directly or not, no earlier than `since`. */
async function startedSince(since: number, root: number): Promise<number[]> {
  const seen = await look();
  if (!seen) return [];
  const { all, at } = seen;
  const oldest = (at - since) / 1000 + 1;
  const found: number[] = [];
  const visit = (parent: number) => {
    for (const row of all) {
      if (row.parent !== parent) continue;
      visit(row.pid);
      if (row.seconds <= oldest) found.push(row.pid);
    }
  };
  visit(root);
  return found;
}

function signal(pids: number[], name: NodeJS.Signals): void {
  for (const pid of pids) {
    try {
      process.kill(pid, name);
    } catch {
      // Already over.
    }
  }
}

/**
 * Ends the command that began at `since`. No SDK can end one command and keep the turn, but
 * the command is a child of this process, and nothing older than it is touched.
 */
export async function stopProcessesSince(since: number, root = process.pid): Promise<boolean> {
  const pids = await startedSince(since, root);
  if (pids.length === 0) return false;
  signal(pids, "SIGTERM");
  setTimeout(async () => {
    const left = new Set(await startedSince(since, root));
    signal(pids.filter((pid) => left.has(pid)), "SIGKILL");
  }, 3000).unref();
  return true;
}

interface Started {
  pid: number;
  at: number;
}

/**
 * The commands of a program, kept while it runs: once it is gone, they are nobody's children
 * and could not be told from anything else on this machine.
 */
export class Commands {
  private known: Started[] = [];
  private timer?: ReturnType<typeof setInterval>;
  /** Commands may run that no `ps` has shown yet. */
  private isBlind = false;
  private newest: Promise<void> = Promise.resolve();

  constructor(private readonly root: number, private readonly everyMs = 1000) {}

  watch(): void {
    if (this.timer) return;
    this.isBlind = true;
    this.newest = this.look();
    this.timer = setInterval(() => (this.newest = this.look()), this.everyMs);
    this.timer.unref();
  }

  /** What was started stays known; what it starts from now on does not. */
  pause(): void {
    if (!this.timer) return;
    clearInterval(this.timer);
    this.timer = undefined;
    this.newest = this.look();
  }

  private async look(): Promise<void> {
    const seen = await look();
    if (!seen) {
      this.isBlind = true;
      return;
    }
    const { all, at } = seen;
    // Once the program is gone, its commands have another parent and are not found here.
    if (all.some(({ pid }) => pid === this.root)) this.isBlind = false;
    const visit = (parent: number) => {
      for (const { pid, parent: of, seconds } of all) {
        if (of !== parent) continue;
        if (!this.known.some((one) => one.pid === pid)) this.known.push({ pid, at: at - seconds * 1000 });
        visit(pid);
      }
    };
    visit(this.root);
  }

  /** Ends what is still running of them. False when `ps` did not say, so one may go on. */
  async end(patienceMs = 10_000): Promise<boolean> {
    clearInterval(this.timer);
    this.timer = undefined;
    await this.newest;
    const until = Date.now() + patienceMs;
    const left = async () => {
      let seen = await look();
      while (!seen && Date.now() < until) {
        await new Promise((resolve) => setTimeout(resolve, 200));
        seen = await look();
      }
      if (!seen) return undefined;
      const { all, at: now } = seen;
      const running = new Map(all.map(({ pid, seconds }) => [pid, now - seconds * 1000]));
      // A pid is given out again: the time it began at tells the two apart.
      return this.known.filter(({ pid, at }) => running.has(pid) && Math.abs(running.get(pid)! - at) < 3000).map(({ pid }) => pid);
    };
    const pids = this.known.length > 0 ? await left() : [];
    if (!pids) return false;
    if (pids.length === 0) return !this.isBlind;
    signal(pids, "SIGTERM");
    await new Promise((resolve) => setTimeout(resolve, 1000));
    const stubborn = await left();
    signal(stubborn ?? [], "SIGKILL");
    return stubborn !== undefined && !this.isBlind;
  }
}
