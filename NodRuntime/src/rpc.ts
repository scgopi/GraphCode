import { spawn, type ChildProcess } from "node:child_process";
import { createInterface } from "node:readline";
import { programEnvironment } from "./installedEngine";
import { endWithAllBelow } from "./processes";

type Params = Record<string, any>;

export class RpcError extends Error {
  constructor(message: string, readonly code?: number, readonly data?: unknown) {
    super(message);
  }
}

/** JSON-RPC, one message on each line, over the pipes of a program Nod started. */
export class RpcChild {
  readonly child: ChildProcess;
  private nextID = 1;
  private waiting = new Map<number, { resolve: (value: any) => void; reject: (error: Error) => void }>();
  private isOver = false;
  private lastWords = "";
  onNotification: (method: string, params: Params) => void = () => {};
  onRequest: (method: string, params: Params) => Promise<unknown> = async (method) => {
    throw new RpcError(`Nod does not answer ${method}`, -32601);
  };
  /** The program ended without being asked to. */
  onLost: (reason: string) => void = () => {};
  /** The last moment at which the program is still there. */
  beforeClose: () => Promise<void> = async () => {};
  private readonly over: Promise<void>;

  constructor(readonly program: string, args: string[], cwd: string, environment: Record<string, string | undefined> = {}) {
    const env = { ...programEnvironment(), ...environment } as NodeJS.ProcessEnv;
    this.child = spawn(program, args, { cwd, env, stdio: ["pipe", "pipe", "pipe"] });
    this.child.stdin!.on("error", () => {});
    this.child.stderr!.on("data", (data) => (this.lastWords = (this.lastWords + data).slice(-2000)));
    createInterface({ input: this.child.stdout! }).on("line", (line) => this.receive(line));
    this.over = new Promise((resolve) => {
      const end = (why: string) => {
        if (this.isOver) return;
        this.isOver = true;
        const reason = `${program.split("/").pop()} ended by itself (${why}). ${this.lastWords.trim().split("\n").pop() ?? ""}`.trim();
        for (const { reject } of this.waiting.values()) reject(new RpcError(reason));
        this.waiting.clear();
        this.onLost(reason);
        resolve();
      };
      this.child.on("error", (error) => end(error.message));
      this.child.on("exit", (code, signal) => end(String(signal ?? code)));
    });
  }

  request(method: string, params: unknown = {}, timeoutMs?: number): Promise<any> {
    if (this.isOver) return Promise.reject(new RpcError("The program is not running."));
    const id = this.nextID++;
    return new Promise((resolve, reject) => {
      const timer = timeoutMs && setTimeout(() => {
        this.waiting.delete(id);
        reject(new RpcError(`${method} was not answered in ${timeoutMs / 1000} seconds.`));
      }, timeoutMs);
      const settle = <T>(done: (value: T) => void) => (value: T) => {
        if (timer) clearTimeout(timer);
        done(value);
      };
      this.waiting.set(id, { resolve: settle(resolve), reject: settle(reject) });
      this.write({ id, method, params });
    });
  }

  notify(method: string, params?: unknown): void {
    this.write({ method, ...(params === undefined ? {} : { params }) });
  }

  /** For one that no longer listens. */
  async end(): Promise<void> {
    this.onLost = () => {};
    if (this.isOver || !this.child.pid) return;
    await endWithAllBelow(this.child.pid);
    await this.over;
  }

  async close(): Promise<void> {
    this.onLost = () => {};
    if (!this.isOver) await this.beforeClose();
    if (this.isOver) return;
    this.child.stdin!.end();
    const soon = setTimeout(() => this.child.kill("SIGTERM"), 2000);
    const now = setTimeout(() => this.child.kill("SIGKILL"), 5000);
    await this.over;
    clearTimeout(soon);
    clearTimeout(now);
  }

  private write(message: Params): void {
    if (!this.isOver) this.child.stdin!.write(JSON.stringify({ jsonrpc: "2.0", ...message }) + "\n");
  }

  private receive(line: string): void {
    let message: Params;
    try {
      message = JSON.parse(line);
    } catch {
      return;
    }
    const { id, method, params, result, error } = message;
    if (method && id !== undefined) {
      this.onRequest(method, params ?? {}).then(
        (answer) => this.write({ id, result: answer }),
        (reason) => this.write({ id, error: { code: reason?.code ?? -32603, message: String(reason?.message ?? reason) } }),
      );
    } else if (method) this.onNotification(method, params ?? {});
    else {
      const waiting = this.waiting.get(id);
      this.waiting.delete(id);
      if (error) waiting?.reject(new RpcError(error.message ?? "It failed.", error.code, error.data));
      else waiting?.resolve(result);
    }
  }
}
