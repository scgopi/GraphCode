import { execFile, spawn } from "node:child_process";

interface Row {
  pid: number;
  parent: number;
  /** Undefined when `ps` cannot say. */
  seconds?: number;
  name: string;
}

interface Look {
  all: Row[];
  /** The age of this process. Against it an age means the same whatever the clock was set to. */
  own?: number;
}

/** `[[dd-]hh:]mm:ss`, which every `ps` prints. */
export function elapsedSeconds(text: string): number {
  const [days, clock] = text.includes("-") ? text.split("-") : ["0", text];
  return clock!.split(":").reduce((sum, part) => sum * 60 + Number(part), 0) + Number(days) * 86_400;
}

/**
 * On Linux `ps` gives a process that began while it looked an age of a million years, and in a
 * container with an uptime of its own it can give that to all of them.
 */
function ageOf(etime: string): number | undefined {
  const seconds = elapsedSeconds(etime);
  return seconds > 100 * 365 * 86_400 ? undefined : seconds;
}

const startedAt = Date.now() - process.uptime() * 1000;
/** Every `ps` that may be in the answer of another one: they are no part of a command. */
const ownLooks = new Set<number | undefined>();
let looking = 0;

/** Undefined when `ps` gave no answer. A good one always has this process in it. */
async function look(): Promise<Look | undefined> {
  let all = await rows();
  for (let again = 0; again < 3 && all.some(({ seconds }) => seconds === undefined); again++) {
    await new Promise((resolve) => setTimeout(resolve, 50));
    all = await rows();
  }
  const own = all.find(({ pid }) => pid === process.pid);
  return own && { all, own: own.seconds };
}

function rows(): Promise<Row[]> {
  looking += 1;
  return new Promise((resolve) => {
    const ps = execFile("ps", ["-axo", "pid=,ppid=,ucomm=,etime="], { timeout: 10_000 }, (error, out) => {
      const own = new Set(ownLooks);
      looking -= 1;
      if (looking === 0) ownLooks.clear();
      if (error) return resolve([]);
      resolve(
        out.split("\n").flatMap((line) => {
          const [pid, parent, ...rest] = line.trim().split(/\s+/);
          const etime = rest.pop();
          return pid && parent && etime && !own.has(Number(pid)) ? [{ pid: Number(pid), parent: Number(parent), seconds: ageOf(etime), name: rest.join(" ") }] : [];
        }),
      );
    });
    ownLooks.add(ps.pid);
  });
}

/** A part of Codex that runs its tools. `ps` cuts the name after 15 letters. */
const helper = /^codex-code-mode/;

/** What this process started, directly or not, no earlier than `since`. */
async function startedSince(since: number, root: number): Promise<number[]> {
  const seen = await look();
  if (seen?.own === undefined) return [];
  const { all, own } = seen;
  // Of the two readings of now the earlier one: a clock that was set must not make older processes look new.
  const oldest = (Math.min(Date.now(), startedAt + own * 1000) - since) / 1000 + 1;
  const found: number[] = [];
  const visit = (parent: number) => {
    for (const row of all) {
      if (row.parent !== parent) continue;
      visit(row.pid);
      if (row.seconds !== undefined && row.seconds <= oldest && !helper.test(row.name)) found.push(row.pid);
    }
  };
  visit(root);
  return found;
}

function below(all: Row[], root: number): Row[] {
  const direct = all.filter(({ parent }) => parent === root);
  return direct.flatMap((row) => [row, ...below(all, row.pid)]);
}

/** What runs below this process now. Undefined when `ps` did not say. */
export async function runningBelow(root = process.pid): Promise<Set<number> | undefined> {
  const seen = await look();
  return seen && new Set(below(seen.all, root).map(({ pid }) => pid));
}

const shells = /^-?(ba|z|da|fi|k)?sh$/;

/** Whether something runs below this process that did not `before`. In doubt it does. A shell that only waits does not count. */
export async function hasNewWork(before: Set<number> | undefined, root = process.pid): Promise<boolean> {
  const seen = await look();
  if (!seen || !before) return true;
  return below(seen.all, root).some(({ pid, name }) => !before.has(pid) && !helper.test(name) && !(shells.test(name) && !seen.all.some(({ parent }) => parent === pid)));
}

/** From the first tool of a turn to the turn's end, by `performance.now()`. */
export type ToolTime = [from: number, to: number];

/**
 * Whether a command goes on after its turn. The engine is a child of this process and has its
 * commands below it, and tool servers too. Those begin before the first tool. In doubt it does.
 */
export async function runsCommand(times: ToolTime[], root = process.pid): Promise<boolean> {
  if (times.length === 0) return false;
  const seen = await look();
  if (!seen) return true;
  const now = performance.now();
  return below(seen.all, root).some(({ pid, parent, name, seconds }) => {
    if (parent === root || helper.test(name) || (shells.test(name) && !seen.all.some((row) => row.parent === pid))) return false;
    // `ps` has whole seconds.
    return seconds === undefined || times.some(([from, to]) => seconds <= (now - from) / 1000 + 1 && seconds >= (now - to) / 1000 - 2);
  });
}

/** Claude keeps the Mac awake with one of its own. */
const keepsAwake = /^caffeinate$/;

/**
 * Whether a program still runs a command that was there `before`, at the end of an earlier turn.
 * Only what is sure counts: `ps` has whole seconds, and a tool server that was started then is no command.
 */
export async function hasLeftRunning(before: Set<number>, root: number, serversBegan: number[] = []): Promise<boolean> {
  const { all = [] } = (before.size > 0 && (await look())) || {};
  const now = performance.now();
  return all.some(({ pid, parent, name, seconds }) => {
    if (parent !== root || !before.has(pid) || seconds === undefined || keepsAwake.test(name)) return false;
    if (shells.test(name) && !all.some((row) => row.parent === pid)) return false;
    const began = now - seconds * 1000;
    return !serversBegan.some((at) => began >= at - 1000 && began <= at + 2000);
  });
}

/** Ends a program that no longer listens, with everything below it. Held first, it starts nothing more meanwhile. */
export async function endWithAllBelow(root: number): Promise<void> {
  signal([root], "SIGSTOP");
  const found = below((await look())?.all ?? [], root);
  signal(found.map(({ pid }) => pid), "SIGTERM");
  let left = found;
  for (let tries = 0; tries < 4 && left.length > 0; tries++) {
    await new Promise((resolve) => setTimeout(resolve, 50));
    const now = new Map((await look())?.all.map((row) => [row.pid, row]));
    // A younger one under the same number is another program.
    left = left.filter(({ pid, seconds = 0 }) => (now.get(pid)?.seconds ?? -1) >= seconds);
  }
  // A shell that did not end can have begun another command meanwhile.
  signal(left.map(({ pid }) => pid), "SIGSTOP");
  const late = left.length > 0 ? below((await look())?.all ?? [], root) : [];
  signal([...new Set([...left, ...late].map(({ pid }) => pid)), root], "SIGKILL");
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

/** Holds a program until the function it returns is called, or until this process is gone, however it ends. */
function hold(pid: number): () => void {
  const guard = spawn("/bin/sh", ["-c", `read -r _; kill -CONT ${pid}`], { stdio: ["pipe", "ignore", "ignore"], detached: true });
  guard.on("error", () => {});
  guard.stdin.on("error", () => {});
  guard.unref();
  if (guard.pid) signal([pid], "SIGSTOP");
  return () => {
    signal([pid], "SIGCONT");
    guard.stdin.end();
  };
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
  /** In seconds after this process. */
  begun: number;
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
  private wasWatched = false;

  constructor(private readonly root: number, private readonly everyMs = 1000) {}

  watch(): void {
    if (this.timer) return;
    this.wasWatched = true;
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

  /** Before the program is ended: a look that comes back after that finds none of its commands. Held meanwhile, it starts nothing more. */
  async lastLook(): Promise<void> {
    if (!this.wasWatched) return;
    const release = hold(this.root);
    const { newest } = this;
    this.newest = (async () => {
      await newest;
      if (!this.timer && !this.isBlind) return;
      this.isBlind = true;
      await this.look();
    })();
    let limit: ReturnType<typeof setTimeout> | undefined;
    await Promise.race([this.newest, new Promise((resolve) => (limit = setTimeout(resolve, 2000)))]);
    clearTimeout(limit);
    release();
  }

  private async look(): Promise<void> {
    const seen = await look();
    if (seen?.own === undefined) {
      this.isBlind = true;
      return;
    }
    const { all, own } = seen;
    let isUnsure = false;
    const visit = (parent: number) => {
      for (const { pid, parent: of, seconds } of all) {
        if (of !== parent) continue;
        if (seconds === undefined) isUnsure = true;
        else if (!this.known.some((one) => one.pid === pid)) this.known.push({ pid, begun: own - seconds });
        visit(pid);
      }
    };
    visit(this.root);
    // Once the program is gone, its commands have another parent and are not found here.
    if (isUnsure) this.isBlind = true;
    else if (all.some(({ pid }) => pid === this.root)) this.isBlind = false;
  }

  /** Ends what is still running of them, or of those begun at `since` or later. False when `ps` did not say, so one may go on. */
  async end(patienceMs = 10_000, since?: number): Promise<boolean> {
    clearInterval(this.timer);
    this.timer = undefined;
    await this.newest;
    // The program goes on, so what it started since the last look can still be found.
    if (since !== undefined) await this.look();
    const until = performance.now() + patienceMs;
    // Shorter: in some containers `ps` never gives an age.
    const agesUntil = performance.now() + Math.min(patienceMs, 2000);
    const hasAges = ({ all, own }: Look) => own !== undefined && !all.some(({ pid, seconds }) => seconds === undefined && this.known.some((one) => one.pid === pid));
    const left = async () => {
      let seen = await look();
      let seenAt = performance.now();
      while (seen ? !hasAges(seen) && performance.now() < agesUntil : performance.now() < until) {
        await new Promise((resolve) => setTimeout(resolve, 200));
        const next = await look();
        // By an old one a stranger's program could be ended: a pid is given out again.
        if (!next && performance.now() - seenAt < 3000) continue;
        seen = next;
        seenAt = performance.now();
      }
      if (!seen) return undefined;
      const { all, own } = seen;
      // `ps` tells ages by the clock on the wall, in whole seconds.
      const from = since !== undefined && own !== undefined ? own - (Date.now() - since) / 1000 - 2 : -Infinity;
      return this.known.filter(({ pid, begun }) => {
        if (begun < from) return false;
        const row = all.find((one) => one.pid === pid);
        if (!row) return false;
        if (own === undefined || row.seconds === undefined) {
          this.isBlind = true;
          return false;
        }
        // A pid is given out again: the time it began at tells the two apart.
        return Math.abs(own - row.seconds - begun) < 3;
      }).map(({ pid }) => pid);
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
