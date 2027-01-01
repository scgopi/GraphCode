import { spawn } from "node:child_process";
import { randomUUID } from "node:crypto";
import { existsSync, realpathSync } from "node:fs";
import { homedir } from "node:os";
import { delimiter, join } from "node:path";
import { ConversationLost, type Engine, type EngineFailure, type EngineSession, type EngineStart, type ModelListing, type TurnCallbacks, type TurnResult } from "./engine";
import type { NodAttachment, NodEffort, NodEngineKind } from "./protocol";
import type { LeftOut } from "./instructionChoice";
import type { McpMount } from "./mcpServers";
import { supportDirectory } from "./settings";
import { withDefaultLevel } from "./level";
import { listedVersions } from "./testedVersions";
import type { RpcChild } from "./rpc";
import { CLOSE_MS } from "./stopLimit";

export type InstalledKind = Extract<NodEngineKind, "codex" | "opencode" | "antigravity">;

/** A program the person installed and keeps up to date. Nod only starts it. */
export interface Program {
  name: string;
  command: string;
  /** The oldest version Nod can hold to its approvals. */
  oldest: string;
  /** The newest one a full trial was run with. */
  tested: string;
  install: string;
  signIn: string;
  /** Answers only what is asked in a chat: titles, commit messages and goal checks go elsewhere. */
  answersOnlyInChats?: boolean;
  /** May run timed loops and loops in a group, where its questions wait as "Needs you". */
  withNobodyThere?: boolean;
}

export const programs: Record<InstalledKind, Program> = {
  codex: {
    name: "Codex",
    command: "codex",
    oldest: "0.180.0",
    tested: "0.180.0",
    install: "Install it from developers.openai.com/codex, then send your message again.",
    signIn: "codex login",
  },
  opencode: {
    name: "OpenCode",
    command: "opencode",
    oldest: "1.18.33",
    tested: "1.18.33",
    install: "Install it from opencode.ai, then send your message again.",
    signIn: "opencode auth login",
  },
  antigravity: {
    name: "Antigravity",
    command: "agy",
    oldest: "1.6.4",
    tested: "1.6.4",
    install: "Install its command line, agy, from antigravity.google, then send your message again.",
    signIn: "agy acp --login",
    answersOnlyInChats: true,
    withNobodyThere: true,
  },
};

export const isInstalledKind = (kind: string): kind is InstalledKind => kind in programs;

export type VersionFit = "tested" | "newer" | "tooOld" | "unknown";

/** `listed` can only add single versions to the range this build was tested with. */
export function versionFit(version: string | undefined, { oldest, tested }: Pick<Program, "oldest" | "tested">, listed: readonly string[] = []): VersionFit {
  if (!version) return "unknown";
  if (compareVersions(version, oldest) < 0) return "tooOld";
  return compareVersions(version, tested) > 0 && !listed.includes(version) ? "newer" : "tested";
}

export const fitOf = (kind: InstalledKind, version: string | undefined, at: Surroundings = surroundings): VersionFit => versionFit(version, programs[kind], at.listed?.(kind));

const newestTested = (kind: InstalledKind, at: Surroundings): string => [programs[kind].tested, ...(at.listed?.(kind) ?? [])].reduce((a, b) => (compareVersions(b, a) > 0 ? b : a));

/** A pre-release comes before the version it leads to. */
export function compareVersions(a: string, b: string): number {
  const [left, right] = [a, b].map((v) => {
    const [numbers = "", early] = v.split("+")[0]!.split(/-(.*)/);
    return { numbers: numbers.split(".").map(Number), early };
  }) as [{ numbers: number[]; early?: string }, { numbers: number[]; early?: string }];
  for (let i = 0; i < 3; i++) {
    const difference = (left.numbers[i] ?? 0) - (right.numbers[i] ?? 0);
    if (difference !== 0) return difference;
  }
  return Number(Boolean(right.early)) - Number(Boolean(left.early));
}

export function findProgram(
  command: string,
  path = process.env.PATH ?? "",
  home = homedir(),
): string | undefined {
  const folders = [...path.split(delimiter).filter(Boolean), "/opt/homebrew/bin", "/usr/local/bin", join(home, ".local", "bin"), join(home, `.${command}`, "bin")];
  const found = folders.map((folder) => join(folder, command)).find((file) => existsSync(file));
  return found && realpathSync(found);
}

export function readVersion(program: string, timeoutMs = 15_000): Promise<string | undefined> {
  return new Promise((resolve) => {
    let said = "";
    const child = spawn(program, ["--version"], { stdio: ["ignore", "pipe", "ignore"], env: programEnvironment() });
    const timer = setTimeout(() => child.kill("SIGKILL"), timeoutMs);
    child.stdout.on("data", (data) => (said += data));
    child.on("error", () => resolve(undefined));
    child.on("close", () => {
      clearTimeout(timer);
      resolve(/\d+\.\d+\.\d+(?:-[\w.]+)?/.exec(said)?.[0]);
    });
  });
}

/** Without these `graphcode` in one of its commands asks the default workspace, and does not know which loop calls. */
const OF_THE_LOOP = ["GRAPHCODE_SUPPORT_DIR", "GRAPHCODE_SOCKET", "ZMX_SESSION", "ZMX_DIR"];

/** What another agent's CLI must not inherit: Nod's own variables, and keys that would bill someone else. */
export function programEnvironment(parent: Record<string, string | undefined> = process.env): Record<string, string | undefined> {
  return Object.fromEntries(
    Object.entries(parent).filter(([name]) => OF_THE_LOOP.includes(name) || !/^(CLAUDE|ANTHROPIC|OPENAI|CODEX|OPENCODE|NOD_|GRAPHCODE|ZMX)/.test(name)),
  );
}

/**
 * Present while the engine's switch is on for this install; the app mirrors its ramp here.
 * Codex has a new name: 0.1.94-beta3 takes `codex.on` as leave to use the person's own sign-in.
 */
export function isSwitchedOn(kind: InstalledKind, directory = supportDirectory()): boolean {
  return existsSync(join(directory, "nod", kind === "codex" ? "codex-plan.on" : `${kind}.on`));
}

/** Everything about the machine an installed engine asks before it starts. */
export interface Surroundings {
  isSwitchedOn(kind: InstalledKind): boolean;
  find(command: string): string | undefined;
  version(program: string): Promise<string | undefined>;
  /** Versions tested after this build. */
  listed?(kind: InstalledKind): string[];
}

export const surroundings: Surroundings = { isSwitchedOn, find: findProgram, version: readVersion, listed: listedVersions };

export type Readiness = { program: string; version: string; failure?: undefined } | { failure: EngineFailure; version?: string; program?: string };

export const turnedOff = (kind: InstalledKind): string => `${programs[kind].name} is turned off in this version of GraphCode. Choose another model for this chat.`;

export async function readiness(kind: InstalledKind, unattended: boolean, at: Surroundings = surroundings): Promise<Readiness> {
  const { name, command, oldest, install } = programs[kind];
  const refuse = (message: string): { failure: EngineFailure } => ({ failure: { kind: "engineUnavailable", message } });
  if (!at.isSwitchedOn(kind)) return refuse(turnedOff(kind));
  if (unattended && !programs[kind].withNobodyThere) return refuse(`${name} works only in chats where you are present. Choose GitHub Copilot or Claude for this loop.`);
  const program = at.find(command);
  if (!program) return refuse(`${name} is not installed on this Mac. ${install}`);
  const version = await at.version(program);
  switch (fitOf(kind, version, at)) {
    case "unknown":
      return { ...refuse(`Nod could not read which version of ${name} is installed, so it did not start it.`), program };
    case "tooOld":
      return { ...refuse(`${name} ${version} is too old for Nod. Update it to ${oldest} or later, then send your message again.`), program, version };
    // What is checked at each start cannot show that a version nobody tried still asks before it acts.
    case "newer":
      return { ...refuse(`Nod was not tested with ${name} ${version} yet, so it did not start it. It works with ${newestTested(kind, at)}. GraphCode looks for newly tested versions each time it starts.`), program, version };
    default:
      return { program, version: version! };
  }
}

/** A chat whose engine never opened has no conversation of its own to go back to. */
const NOTHING_YET = "none-";

export interface InstalledEngineOptions {
  unattended?: boolean;
  at?: Surroundings;
}

/**
 * An engine that runs a program the person installed. One that is missing, too old, signed
 * out or switched off does not end the chat: each message tries again, so it goes on as soon
 * as the person has put that right.
 */
export abstract class InstalledEngine implements Engine {
  onProblem?: (message: string) => void;
  abstract readonly kind: InstalledKind;
  abstract readonly canFork: boolean;
  readonly reportsHelpers: boolean = false;
  readonly countsTokens = true;
  leftOut?: LeftOut;
  mark?: string;
  endMark?: string;
  protected model = "default";
  protected effort?: NodEffort;
  protected start_!: EngineStart;
  protected program = "";
  protected rpc?: RpcChild;
  private isOpen = false;
  private leaving?: ReturnType<typeof setTimeout>;
  private failure?: EngineFailure;
  private hasLostConversation = false;
  private waking?: Promise<EngineSession | undefined>;

  constructor(protected readonly options: InstalledEngineOptions = {}) {}

  /** Starts the program and opens the conversation. Throws an `EngineStop` for what the person has to put right. */
  protected abstract open(start: EngineStart): Promise<EngineSession>;
  protected abstract shut(): Promise<void>;
  protected abstract turn(text: string, attachments: NodAttachment[], callbacks: TurnCallbacks): Promise<TurnResult>;
  /** Whether the provider refused to resume because it does not know the conversation. */
  protected isLost(_error: unknown, _conversationID: string): boolean {
    return false;
  }

  abstract rewind(mark: string): Promise<EngineSession | undefined>;
  abstract restart(): Promise<EngineSession>;
  abstract interrupt(isClosing?: boolean): Promise<void>;
  abstract setModel(model: string): Promise<void>;
  abstract efforts(): Promise<NodEffort[] | undefined>;
  abstract setEffort(effort?: NodEffort): Promise<void>;
  abstract compact(callbacks: TurnCallbacks): Promise<TurnResult>;
  abstract ask(prompt: string, model?: string): Promise<string>;
  abstract listModels(): Promise<ModelListing[]>;

  get isReady(): boolean {
    return this.isOpen;
  }

  get openConversation(): string | undefined {
    return this.isOpen ? this.start_.resume : undefined;
  }

  async stopHelpers(): Promise<void> {}

  async start(start: EngineStart): Promise<EngineSession> {
    const resume = start.resume?.startsWith(NOTHING_YET) ? undefined : start.resume;
    this.start_ = { ...start, resume, model: start.model === "default" ? undefined : start.model };
    this.model = start.model ?? "default";
    this.effort = start.effort;
    const session = await this.wake();
    // A copy that cannot be made is for the caller to know, not something to try again.
    if (start.forkFrom && this.failure?.kind === "engineError") throw new Error(this.failure.message);
    if (this.hasLostConversation) throw new ConversationLost(this.failure?.message);
    return session ?? { conversationID: resume ?? `${NOTHING_YET}${randomUUID()}`, model: this.model };
  }

  /** A message can come while the chat still opens. It waits for that one start, whose caller is told of the session. */
  async wake(): Promise<EngineSession | undefined> {
    if (this.waking) {
      await this.waking;
      return undefined;
    }
    this.waking = this.wakeUp();
    try {
      return await this.waking;
    } finally {
      this.waking = undefined;
    }
  }

  /** For what needs the program outside a turn. */
  protected async ready(): Promise<EngineSession | undefined> {
    const session = await this.wake();
    if (!this.isOpen) throw new EngineStop(this.failure ?? { kind: "engineError", message: `${programs[this.kind].name} is not running.` });
    return session;
  }

  private async wakeUp(): Promise<EngineSession | undefined> {
    if (this.isOpen) return undefined;
    this.failure = undefined;
    this.hasLostConversation = false;
    try {
      await this.prepare();
      const session = await this.open(this.start_);
      this.isOpen = true;
      this.start_.resume = session.conversationID;
      return session;
    } catch (error) {
      await this.shut().catch(() => {});
      this.failure = failureOf(error);
      this.hasLostConversation = this.start_.resume !== undefined && this.isLost(error, this.start_.resume);
      return undefined;
    }
  }

  async renew(servers: McpMount["servers"]): Promise<EngineSession | undefined> {
    await this.waking;
    if (this.start_.mcp) this.start_.mcp = { ...this.start_.mcp, servers };
    if (!this.isOpen) return undefined;
    const before = this.start_.resume;
    const session = await this.openAgain();
    return session?.conversationID === before ? undefined : session;
  }

  protected async openAgain(): Promise<EngineSession | undefined> {
    this.start_.resumeMark = this.endMark;
    this.lost();
    await this.shut();
    return this.wake();
  }

  /** The program ended by itself: the next message starts it again, in the same conversation. */
  protected lost(): void {
    this.isOpen = false;
  }

  protected async prepare(): Promise<void> {
    const ready = await readiness(this.kind, this.options.unattended ?? false, this.options.at);
    if (ready.failure) throw new EngineStop(ready.failure);
    this.program = ready.program;
  }

  async runTurn(text: string, attachments: NodAttachment[], callbacks: TurnCallbacks): Promise<TurnResult> {
    if (!this.isOpen) return { lastMessage: "", failure: this.failure ?? { kind: "engineError", message: `${programs[this.kind].name} is not running.` } };
    return this.turn(text, attachments, callbacks);
  }

  /** From the first of the steps of closing on, whatever they wait for. */
  protected limitClosing(): void {
    const { rpc } = this;
    this.leaving ??= setTimeout(async () => {
      await (rpc ?? this.rpc)?.end();
      this.lost();
      await this.shut();
    }, CLOSE_MS);
  }

  async close(): Promise<void> {
    this.limitClosing();
    this.isOpen = false;
    await this.shut();
    clearTimeout(this.leaving);
    this.leaving = undefined;
  }
}

/** An error that already carries the words for the person. */
export class EngineStop extends Error {
  constructor(readonly failure: EngineFailure) {
    super(failure.message);
  }
}

export function failureOf(error: unknown): EngineFailure {
  if (error instanceof EngineStop) return error.failure;
  return { kind: "engineError", message: error instanceof Error ? error.message : String(error) };
}

export function signedOut(kind: InstalledKind): EngineStop {
  const { name, signIn } = programs[kind];
  return new EngineStop({ kind: "signInExpired", message: `${name} is not signed in. Run “${signIn}” in a terminal, then send your message again.` });
}

/** One line of `graphcode-nod --engines`: what the app shows beside each installed engine. */
export interface EngineState {
  engine: InstalledKind;
  isInstalled: boolean;
  isSignedIn: boolean;
  version?: string;
  fit?: VersionFit;
  oldest: string;
  tested: string;
  /** Why it cannot be used, in words for the person. */
  problem?: string;
  models: ModelListing[];
  leftOut?: ModelListing[];
}

export async function engineState(kind: InstalledKind, listModels: () => Promise<ModelListing[]>, at: Surroundings = surroundings): Promise<EngineState> {
  const ready = await readiness(kind, false, at);
  const seen = {
    engine: kind,
    isInstalled: ready.program !== undefined,
    oldest: programs[kind].oldest,
    tested: newestTested(kind, at),
    ...(ready.version ? { version: ready.version, fit: fitOf(kind, ready.version, at) } : {}),
  };
  if (ready.failure) return { ...seen, isSignedIn: false, problem: ready.failure.message, models: [] };
  try {
    const listed = await listModels();
    const leftOut = listed.filter((model) => model.leftOut);
    return { ...seen, isSignedIn: true, models: listed.filter((model) => !model.leftOut).map(withDefaultLevel), ...(leftOut.length > 0 ? { leftOut } : {}) };
  } catch (error) {
    const failure = failureOf(error);
    return { ...seen, isSignedIn: failure.kind !== "signInExpired", problem: failure.message, models: [] };
  }
}
