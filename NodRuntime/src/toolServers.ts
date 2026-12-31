import { createHash } from "node:crypto";
import type { NodSignInStep, NodToolServer } from "./protocol";

export interface ServerSource {
  from: NonNullable<NodToolServer["from"]>;
  url?: string;
}

export interface ToolServersOptions {
  /** Gives the page's address, or none when the server is connected already. */
  login(name: string): Promise<string | undefined>;
  source(name: string): Promise<ServerSource>;
  open(address: string): void;
  /** Tries one again that was given up. */
  start(name: string): void;
  report(servers: NodToolServer[]): void;
  /** Nobody is here to sign in, or it would not be kept. */
  isClosed: boolean;
  /** Nobody is here at all. */
  isUnattended?: boolean;
  /** Ids of those the person put away in this chat. */
  putAway: Set<string>;
  waits?: Partial<Waits>;
}

interface Waits {
  /** Copilot says "needs-auth" for a moment also where a kept sign-in is good. */
  settle: number;
  login: number;
  finish: number;
}

interface Entry {
  name: string;
  source: ServerSource;
  state: NodToolServer["state"];
  pageHost?: string;
  isFetching?: boolean;
  didHangLastTime?: boolean;
  /** Counts what the person did, so that an answer that comes too late counts for nothing. */
  step: number;
  timer?: ReturnType<typeof setTimeout>;
}

const usual: Waits = { settle: 1000, login: 30_000, finish: 300_000 };

/** The tool servers of one session that need a sign-in. It goes on beside the turns, and none waits for it. */
export class ToolServers {
  private readonly entries = new Map<string, Entry>();
  private readonly settling = new Map<string, ReturnType<typeof setTimeout>>();
  private readonly waits: Waits;
  private said = "[]";
  private isOver = false;

  constructor(private readonly options: ToolServersOptions) {
    this.waits = { ...usual, ...options.waits };
  }

  heard(name: string, status: string): void {
    if (this.isOver) return;
    clearTimeout(this.settling.get(name));
    this.settling.delete(name);
    const entry = this.entries.get(name);
    if (status === "needs-auth") {
      this.settling.set(name, setTimeout(() => void this.settled(name), this.waits.settle));
    } else if (status === "failed" && entry?.state === "starting") {
      entry.didHangLastTime = false;
      this.change(entry, "didNotStart");
    } else if (status === "connected" && entry) {
      this.change(entry, isAboutStarting(entry.state) ? "started" : "signedIn");
      this.entries.delete(name);
      this.options.putAway.delete(idOf(name));
    } else if (status === "failed" && entry?.state === "didNotStart") {
      // Copilot's own limit, after Nod's: the way to start it stays.
      return;
    } else if ((status === "failed" || status === "disabled") && entry) {
      clearTimeout(entry.timer);
      this.entries.delete(name);
      this.say();
    }
  }

  /** Not started this time, and in the list when somebody next asks for it. */
  hold(name: string): void {
    this.entries.set(name, { name, source: { from: "unknown" }, state: "didNotStart", didHangLastTime: true, step: 0 });
  }

  didNotStart(name: string): void {
    if (this.isOver) return;
    const known = this.entries.get(name);
    if (known && !isAboutStarting(known.state)) return;
    const entry: Entry = known ?? { name, source: { from: "unknown" }, state: "didNotStart", step: 0 };
    entry.didHangLastTime = false;
    this.entries.set(name, entry);
    this.change(entry, "didNotStart");
  }

  /** An error is for a step that does not fit; what comes of a good one is reported. */
  signIn(id: string, step: NodSignInStep): void {
    const entry = [...this.entries.values()].find(({ name }) => idOf(name) === id);
    if (!entry) throw new Error("this server needs no sign-in");
    if (step === "start" || isAboutStarting(entry.state)) {
      if (step !== "start" || entry.state !== "didNotStart" || this.options.isUnattended) throw new Error("this does not fit what the server does now");
      this.change(entry, "starting");
      this.options.start(entry.name);
      return;
    }
    if (step === "putAway") {
      this.options.putAway.add(id);
      this.change(entry, "needsSignIn");
      return;
    }
    if (!this.canSignIn(entry)) throw new Error("nobody can sign in to this server here");
    if (entry.isFetching) return;
    if (step === "begin") this.options.putAway.delete(id);
    if (step === "open" && entry.state !== "pageReady" && entry.state !== "pageOpen") throw new Error("no page is there to open");
    if (step === "begin" && entry.state !== "needsSignIn" && entry.state !== "didNotFinish") throw new Error("this sign-in has begun already");
    void this.fetchPage(entry, step);
  }

  close(): void {
    this.isOver = true;
    for (const timer of this.settling.values()) clearTimeout(timer);
    for (const { timer } of this.entries.values()) clearTimeout(timer);
  }

  private async settled(name: string): Promise<void> {
    this.settling.delete(name);
    const known = this.entries.get(name);
    if (known && !isAboutStarting(known.state)) {
      if (known.state === "pageOpen" && !known.isFetching) this.change(known, "didNotFinish");
      return;
    }
    const entry: Entry = { name, source: { from: "unknown" }, state: "needsSignIn", step: 0 };
    this.entries.set(name, entry);
    entry.source = await this.options.source(name).catch(() => entry.source);
    this.say();
  }

  private async fetchPage(entry: Entry, step: NodSignInStep): Promise<void> {
    const shown = entry.pageHost;
    entry.isFetching = true;
    clearTimeout(entry.timer);
    const mine = ++entry.step;
    if (step === "begin") this.change(entry, "pageComing");
    let timer: ReturnType<typeof setTimeout> | undefined;
    const late = new Promise<never>((_, reject) => (timer = setTimeout(() => reject(new Error("no answer")), this.waits.login)));
    try {
      const address = await Promise.race([this.options.login(entry.name), late]);
      if (this.isOver || entry.step !== mine || this.entries.get(entry.name) !== entry) return;
      if (address === undefined) return this.change(entry, "didNotFinish", true);
      const page = pageOf(address);
      entry.pageHost = page.host;
      const isAgreed = step === "open" ? page.host === shown : entry.source.from === "settings";
      if (!isAgreed) return this.change(entry, "pageReady");
      this.options.open(page.href);
      this.change(entry, "pageOpen");
      entry.timer = setTimeout(() => this.change(entry, "didNotFinish"), this.waits.finish);
    } catch {
      if (!this.isOver && entry.step === mine) this.change(entry, "didNotFinish");
    } finally {
      clearTimeout(timer);
      if (entry.step === mine) entry.isFetching = false;
    }
  }

  /** `unlessConnected`: the server is told to be connected already, which `heard` says. */
  private change(entry: Entry, state: Entry["state"], unlessConnected = false): void {
    if (this.isOver || this.entries.get(entry.name) !== entry) return;
    clearTimeout(entry.timer);
    if (unlessConnected) {
      entry.timer = setTimeout(() => this.change(entry, state), this.waits.settle);
      return;
    }
    if (state === "needsSignIn") {
      entry.step++;
      entry.isFetching = false;
      entry.pageHost = undefined;
    }
    entry.state = state;
    this.say();
  }

  private canSignIn({ source }: Entry): boolean {
    return !this.options.isClosed && source.from !== "plugin";
  }

  private say(): void {
    if (this.isOver) return;
    const servers = this.list();
    const text = JSON.stringify(servers);
    if (text === this.said) return;
    this.said = text;
    this.options.report(servers);
  }

  /** What is to be said of them now; from then on only a change is reported. */
  now(): NodToolServer[] {
    const servers = this.isOver ? [] : this.list();
    this.said = JSON.stringify(servers);
    return servers;
  }

  private list(): NodToolServer[] {
    const servers: NodToolServer[] = [];
    for (const entry of this.entries.values()) {
      const id = idOf(entry.name);
      if (this.options.putAway.has(id) && entry.state !== "signedIn" && !entry.didHangLastTime) {
        if (entry.state === "needsSignIn") servers.push({ id, ...named(entry.name), state: entry.state, ...(this.canSignIn(entry) ? { isPutAway: true as const } : { isLineOnly: true as const }) });
        continue;
      }
      if (isAboutStarting(entry.state)) {
        servers.push({ id, ...named(entry.name), state: entry.state, ...(entry.state === "didNotStart" && entry.didHangLastTime ? { didHangLastTime: true as const } : {}), ...(this.options.isUnattended ? { isLineOnly: true as const } : {}) });
        continue;
      }
      const host = hostOf(entry.source.url);
      servers.push({
        id,
        ...named(entry.name),
        ...(host ? { host } : {}),
        from: entry.source.from,
        state: entry.state,
        ...(entry.pageHost && (entry.state === "pageReady" || entry.state === "pageOpen") ? { pageHost: entry.pageHost } : {}),
        ...(this.canSignIn(entry) ? {} : { isLineOnly: true as const }),
      });
    }
    return servers;
  }
}

const isAboutStarting = (state: NodToolServer["state"]) => state === "didNotStart" || state === "starting" || state === "started";

export function idOf(name: string): string {
  return createHash("sha256").update(name).digest("hex").slice(0, 16);
}

/** A project chooses its servers' names, so one that could be read as words of ours is left out. */
function named(name: string): { name?: string } {
  return /^[A-Za-z0-9_-]{1,40}$/.test(name) ? { name } : {};
}

function hostOf(url: string | undefined): string | undefined {
  return url && URL.canParse(url) ? new URL(url).host || undefined : undefined;
}

/** The address of a sign-in page that may be opened. The error carries nothing of it. */
export function pageOf(address: string): URL {
  const url = URL.canParse(address) ? new URL(address) : undefined;
  const isHere = url?.protocol === "http:" && ["127.0.0.1", "[::1]", "localhost"].includes(url.hostname);
  if (!url || (url.protocol !== "https:" && !isHere) || url.username || url.password) throw new Error("this page is not opened");
  return url;
}
