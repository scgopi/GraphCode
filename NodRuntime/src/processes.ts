import { execFile } from "node:child_process";

interface Row {
  pid: number;
  parent: number;
  seconds: number;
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

function rows(): Promise<Row[]> {
  looking += 1;
  return new Promise((resolve) => {
    const ps = execFile("ps", ["-axo", "pid=,ppid=,etime="], (error, out) => {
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
  const asked = Date.now();
  const all = await rows();
  // On a busy Mac `ps` starts late or answers late. The age it gives this process says when it looked.
  const age = all.find((row) => row.pid === process.pid)?.seconds ?? 0;
  const looked = Math.min(Date.now(), Math.max(asked, startedAt + age * 1000));
  const oldest = (looked - since) / 1000 + 1;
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
