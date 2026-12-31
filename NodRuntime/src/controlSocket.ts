import { connect, createServer, type Server, type Socket } from "node:net";
import { existsSync, mkdirSync, renameSync, rmSync, unlinkSync } from "node:fs";
import { dirname, join } from "node:path";
import { commandID, parseCommand, type NodCommand } from "./protocol";

/** Whoever asks takes Nod for gone after 2 to 5 seconds without a byte. */
const BEAT_MS = 1000;
const MOST_KNOWN = 200;
/** What may take long, and how long. A Nod that hangs at anything else, or longer, is noticed as one that is gone. */
const LONGEST_MS: Partial<Record<NodCommand["type"], number>> = {
  // A judge has two minutes.
  checkGoal: 125_000,
  ...Object.fromEntries(["editMessage", "sendDraft", "setModel", "setEffort", "stop", "stopHelpers", "stopCommand"].map((type) => [type, 30_000])),
};

export type CommandHandler = (command: NodCommand, id?: string) => Promise<void> | void;

/**
 * `control.sock`: one `NodCommand` per line in, one `{"ok":…}` per line out, in order.
 * Commands on one connection are handled one at a time so their replies line up with
 * the lines that asked for them. What may take long has blanks before its answer.
 */
export class ControlSocket {
  private server: Server | undefined;
  private sockets = new Set<Socket>();
  private answers = new Set<Promise<void>>();
  /** Connected, and not one whole line yet. */
  private unheard = new Set<Socket>();
  private isQuiet = false;
  /** When a command first came, by its id: one that is asked for again gets no more time. */
  private readonly began = new Map<string, number>();

  constructor(
    readonly path: string,
    private readonly handle: CommandHandler,
    private readonly beatMs = BEAT_MS,
    private readonly longestMs?: number,
  ) {}

  async listen(): Promise<void> {
    mkdirSync(dirname(this.path), { recursive: true });
    // A socket file left by a killed runtime refuses every connect; a live runtime for the
    // same node is the launcher's job to prevent, not this one's.
    if (existsSync(this.path)) unlinkSync(this.path);
    const server = createServer((socket) => this.accept(socket));
    this.server = server;
    this.isQuiet = false;
    await new Promise<void>((resolve, reject) => {
      server.once("error", reject);
      server.listen(this.path, () => {
        server.off("error", reject);
        resolve();
      });
    });
  }

  async close(): Promise<void> {
    for (const socket of this.sockets) socket.destroy();
    const server = this.server;
    this.server = undefined;
    if (server) await new Promise<void>((resolve) => server.close(() => resolve()));
    if (existsSync(this.path)) unlinkSync(this.path);
  }

  /**
   * Another process listens here next. Who has connected still gets an answer, and what gets none
   * was not carried out, so its sender may send it again. False when an answer takes too long:
   * then nobody else may take this place.
   */
  async quiet(mostMs = 1000): Promise<boolean> {
    const wait = (ready: Promise<unknown>) => Promise.race([ready, new Promise((resolve) => setTimeout(resolve, mostMs))]);
    const until = performance.now() + mostMs;
    await wait(this.takeInTheLast());
    this.server?.close();
    this.server = undefined;
    while (this.answers.size + this.unheard.size > 0 && performance.now() < until) await new Promise((resolve) => setTimeout(resolve, 5));
    if (this.answers.size > 0) return false;
    this.isQuiet = true;
    await wait(Promise.all([...this.sockets].map((socket) => new Promise((resolve) => socket.once("close", resolve).end()))));
    return true;
  }

  /** The system lets connections wait in line. One of our own behind them shows when all are in. */
  private async takeInTheLast(): Promise<void> {
    const last = join(dirname(this.path), "last.sock");
    try {
      renameSync(this.path, last);
    } catch {
      return;
    }
    await new Promise<void>((resolve) => {
      const own = connect(last, () => own.end());
      own.on("error", () => {});
      own.on("close", () => resolve());
    });
    rmSync(last, { force: true });
  }

  private accept(socket: Socket): void {
    this.sockets.add(socket);
    this.unheard.add(socket);
    socket.setEncoding("utf8");
    let buffered = "";
    let chain = Promise.resolve();
    socket.on("data", (chunk: string) => {
      if (this.isQuiet) return;
      buffered += chunk;
      let newline: number;
      while ((newline = buffered.indexOf("\n")) >= 0) {
        const line = buffered.slice(0, newline).trim();
        buffered = buffered.slice(newline + 1);
        if (line.length === 0) continue;
        this.unheard.delete(socket);
        const answer = (chain = chain.then(() => this.reply(socket, line)));
        this.answers.add(answer);
        void answer.finally(() => this.answers.delete(answer));
      }
    });
    socket.on("error", () => socket.destroy());
    socket.on("close", () => {
      this.sockets.delete(socket);
      this.unheard.delete(socket);
    });
  }

  private begun(id?: string): number {
    const now = performance.now();
    if (id === undefined) return now;
    if (!this.began.has(id)) this.began.set(id, now);
    if (this.began.size > MOST_KNOWN) this.began.delete(this.began.keys().next().value!);
    return this.began.get(id)!;
  }

  private async reply(socket: Socket, line: string): Promise<void> {
    let answer: { ok: true } | { ok: false; error: string };
    let beat: ReturnType<typeof setInterval> | undefined;
    try {
      const command = parseCommand(line);
      const id = commandID(line);
      const end = this.begun(id) + Math.min(LONGEST_MS[command.type] ?? 0, this.longestMs ?? Infinity);
      // A blank before the answer changes nothing in it, and says that somebody is at work on it.
      beat = setInterval(() => {
        if (socket.destroyed || performance.now() > end) clearInterval(beat);
        else socket.write(" ");
      }, this.beatMs);
      await this.handle(command, id);
      answer = { ok: true };
    } catch (error) {
      answer = { ok: false, error: error instanceof Error ? error.message : String(error) };
    } finally {
      clearInterval(beat);
    }
    if (!socket.destroyed) socket.write(JSON.stringify(answer) + "\n");
  }
}
