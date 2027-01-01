import { existsSync, readlinkSync, realpathSync } from "node:fs";
import { homedir } from "node:os";
import { basename, dirname, isAbsolute, join, relative, resolve } from "node:path";
import { askIDs } from "./askIDs";
import { decideAutomatically, isPlainRead, isProtected, knownByRule, type AutoJudge, type AutoVerdict } from "./autoDecider";
import type { Approvals, ProviderReview } from "./engine";
import type { EventLog } from "./eventLog";
import { onlySendsMessages } from "./graphcodeLine";
import { expandWildcards, sensitivePath, touchesPrivate, type Where } from "./privatePlaces";
import { routineRead, type ReadContext } from "./routineReads";
import { plainParts, type Word } from "./shellLine";
import { planToolName, serverName } from "./mcp";
import type { NodPermissionDecision, NodPermissionKind } from "./protocol";
import type { Ask, NodSettings } from "./settings";

/** What a tool call wants to do, as far as the gate cares. Engines map their own tools onto it. */
export type ToolIntent =
  | { kind: "read"; path?: string; /** Words for the person when it is no file. */ what?: string }
  /**
   * `cwd` where each command gets a new shell; without it, one shell goes on through them all.
   * An "always" for a command in the provider's sandbox says nothing about the same one outside it.
   */
  | { kind: "shell"; command: string; cwd?: string; leavesSandbox?: boolean }
  | { kind: "fetch"; url: string }
  | { kind: "edit"; path: string }
  | { kind: "mcp"; server: string; tool: string }
  | { kind: "messageLoop"; subject: string };

/** What the provider makes of a step in its own Auto. */
export interface ProviderVerdict {
  decision: "allow" | "ask";
  reason?: string;
}

export interface ProviderStep {
  /** The person already allowed exactly this, once. */
  isAllowed?: boolean;
  /** Missing outside Auto, and when none came: then the person decides. */
  verdict?: ProviderVerdict;
  /** A person has to decide this step, each time: an organisation wants it, or for the reason given. */
  needsPerson?: boolean | string;
  /** What the turn this step belongs to was begun in, where that lasts until it ends. */
  mode?: Approvals;
  /** The provider decides after Nod: only what Nod refuses, or knows already, is settled here. */
  isUndecided?: boolean;
  /** Not in this provider's Auto: with Nod's switch on Ask its own rules decide, and with it on Auto its list of allowed commands still counts. */
  isNodsInAsk?: boolean;
}

export type GateVerdict =
  | { verdict: "allow"; byPerson?: boolean; bySetting?: boolean }
  /** Nod has nothing against it, so it is the provider's to decide. */
  | { verdict: "open" }
  /** An edit inside the worktree: allowed, but through the hunk stager. */
  | { verdict: "stage" }
  | { verdict: "deny"; message: string }
  /** An unattended loop needed a human; the run fails rather than waiting. */
  | { verdict: "fail"; message: string };

export interface GateOptions {
  /** Read on every check, so a policy changed mid-chat applies to the next tool call. */
  settings: () => NodSettings;
  worktree: string;
  projectPath?: string;
  /** Timed loops and composite children: nobody is there to answer. */
  unattended: boolean;
  log: EventLog;
  /** Called when an ask opens and when the last one closes, for presence. */
  onAwaiting?: (awaiting: boolean) => void;
  /** Plan mode: whatever would change something is refused, and nobody is asked. */
  planning?: () => boolean;
  /** Files that hold GraphCode's own settings. */
  isOwnFile?: (path: string) => boolean;
  /** Whether the agent may write there as it does in the project. */
  isOwnNote?: (path: string) => boolean;
  /** Whether the provider's Auto is really on, which can differ from the setting. */
  providerIsAuto?: () => boolean;
  /** While planning: this provider's Auto would run a command that only reads without a check. */
  readsFreely?: () => boolean;
  /** Whether Nod's own rules let plain reads and everyday work run, for a provider whose Auto is not to be had. */
  readsByRule?: () => boolean;
  /** Reason string when the person's setting for this provider asks nothing in Auto, so Nod gives the yes itself. */
  asksNothing?: () => string | undefined;
  /** Auto mode decides what would otherwise be asked; without a judge everything is asked. */
  auto?: { judge: AutoJudge; task: () => string };
  /** Of the program before, when this one took its place in the same run. */
  memory?: GateMemory;
}

type ShellState = Pick<ReadContext, "cwd" | "isAstray" | "isChanged"> & { isAddress?: boolean };

/** What makes the same words mean another program in the next command. */
const changesShell =
  /(^|[;&|({\n]|\bthen\b|\bdo\b)\s*(?:(?:builtin|command|noglob|nocorrect)\s+)*(alias|unalias|source|eval|function|hash|enable|autoload|setopt|shopt|exec|\.)\s|\(\s*\)|\b(PATH|CDPATH|FPATH|HOME|GIT_\w+|BASH_ENV|ENV|ZDOTDIR|LD_\w+|DYLD_\w+)\+?=|(^|[;&|({\n])\s*(path|fpath|aliases|galiases|saliases|functions|commands)(\[|\+?=)|(^|[;&|({\n])\s*(read|printf\s+-v|mapfile|readarray)\s[^;&|\n]*\b(PATH|path)\b/;

const OUTSIDE = "outside its sandbox, where it can reach everything you can";
const ORGANISATION = "Your organisation wants a person to decide this each time.";

/** What the person allowed until Nod starts again, and what Auto counts. */
export interface GateMemory {
  allowed: string[];
  made: [string, string][];
  declined: [number, number];
}

interface OpenAsk {
  kind: NodPermissionKind;
  subject: string;
  /** Whether an "always" may be kept, in memory, until this chat starts again. */
  canKeep: boolean;
  resolve: (decision: NodPermissionDecision | "message") => void;
}

/**
 * Gates shell, network, out-of-worktree and project-MCP work by `NodSettings` and the shell allowlist.
 * Reads, searches and in-worktree edits never ask here — edits are reviewed as hunks.
 */
export class PermissionGate {
  private asks = new Map<string, OpenAsk>();
  private sessionAllowed = new Set<string>();
  /** The worktrees this chat made by rule, and their branches. */
  private readonly made: Map<string, string> = new Map();
  /** What an earlier command may have left behind in a shell that goes on. */
  private shell: "asStarted" | "elsewhere" | "changed" = "asStarted";
  private readonly nextID = askIDs();
  private readonly closedByMessage = new Set<string>();
  private stops = 0;
  private declinedInARow = 0;
  private declinedInAll = 0;

  constructor(private readonly options: GateOptions) {
    const { memory } = options;
    if (!memory) return;
    this.sessionAllowed = new Set(memory.allowed);
    this.made = new Map(memory.made);
    [this.declinedInARow, this.declinedInAll] = memory.declined;
  }

  get memory(): GateMemory {
    return { allowed: [...this.sessionAllowed], made: [...this.made], declined: [this.declinedInARow, this.declinedInAll] };
  }

  get openAsks(): number {
    return this.asks.size;
  }

  async check(intent: ToolIntent, provider?: ProviderStep): Promise<GateVerdict> {
    const verdict = await this.judge(intent, provider);
    if (intent.kind === "shell" && intent.leavesSandbox && verdict.verdict === "allow" && !verdict.byPerson && !verdict.bySetting) {
      const [kind, subject] = namesOf(intent);
      this.options.log.append({ type: "permissionDecided", kind, subject, decision: "allow", reason: `Runs ${OUTSIDE}. Your settings allow it, so nobody was asked.` });
    }
    return verdict;
  }

  private async judge(intent: ToolIntent, provider?: ProviderStep): Promise<GateVerdict> {
    const settings = this.options.settings();
    const shell = this.shellFor(intent);
    if (this.sendsMessages(intent, settings, shell)) {
      if (settings.messagesOtherLoops === "never") return deny("messageLoop", "graphcode node send");
      if (!provider?.needsPerson) return { verdict: "allow" };
    }
    if (this.options.planning?.() && changesSomething(intent, { ...this.options, ...shell })) {
      return {
        verdict: "deny",
        message: `Plan mode reads only. Put this in the plan, and propose it with ${planToolName}.`,
      };
    }
    if (provider && !(provider.isNodsInAsk && settings.editsInWorktree !== "auto")) return this.followProvider(intent, provider, settings, shell);
    switch (intent.kind) {
      case "read":
        return { verdict: "allow" };
      case "edit":
        if (isInside(this.options.worktree, intent.path)) {
          if (settings.editsInWorktree !== "auto" || !this.controlsWhatRuns(intent.path)) {
            return { verdict: "stage" };
          }
          const verdict = await this.ask("editOutsideWorktree", intent.path, "Changes a file that controls what runs here.");
          return verdict.verdict === "allow" ? { verdict: "stage" } : verdict;
        }
        return this.byPolicy(settings.editsOutsideWorktree, "editOutsideWorktree", intent.path,
          "Edits a file outside this loop's worktree.");
      case "shell": {
        if (this.isListed(intent, settings, shell)) return { verdict: "allow" };
        const network = usesNetwork(intent.command);
        if (network) {
          if (settings.shell === "never") return deny("shell", intent.command);
          return this.byPolicy(settings.network, "network", intent.command,
            "Reaches the network. Not in this project's allowlist.", shell);
        }
        return this.byPolicy(settings.shell, "shell", intent.command, "Not in this project's allowlist.", shell);
      }
      case "fetch":
        if (this.isListed(intent, settings, shell)) return { verdict: "allow" };
        return this.byPolicy(settings.network, "network", intent.url, "Fetches a URL.", { isAddress: true });
      case "mcp":
        // graphcode's own tools apply messagesOtherLoops themselves, as drafts or refusals.
        if (intent.server === serverName) return { verdict: "allow" };
        return this.ask("mcpTool", `${intent.server}/${intent.tool}`, "Calls a tool on one of this project's MCP servers.");
      case "messageLoop":
        if (settings.messagesOtherLoops === "send") return { verdict: "allow" };
        if (settings.messagesOtherLoops === "never") return deny("messageLoop", intent.subject);
        return this.ask("messageLoop", intent.subject, "Sends a message to another loop.");
    }
  }

  private isListed(intent: ToolIntent, { shellAllowlist, network }: NodSettings, shell: ShellState): boolean {
    if (intent.kind === "shell") return matchesAllowlist(intent.command, shellAllowlist, { ...this.options, ...shell });
    return intent.kind === "fetch" && network !== "never" && shellAllowlist.includes(exactly(intent.url));
  }

  private controlsWhatRuns(path: string): boolean {
    const { worktree, isOwnFile } = this.options;
    const named = resolve(worktree, path);
    return isProtected(relative(worktree, named)) || isProtected(relative(realPath(worktree), realPath(named))) || (isOwnFile?.(named) ?? false);
  }

  /**
   * Nod adds no rule of its own: in Auto the provider decides, in Ask the person does. An "always"
   * is the person's, for exactly this command or this one tool. The provider hears of it as one yes after the
   * other, so that plan mode and "never" still count.
   */
  private async followProvider(intent: ToolIntent, { verdict, needsPerson, mode, isUndecided, isAllowed, isNodsInAsk }: ProviderStep, settings: NodSettings, shell: ShellState): Promise<GateVerdict> {
    const whyPerson = typeof needsPerson === "string" ? needsPerson : ORGANISATION;
    const isPlanning = this.options.planning?.() ?? false;
    const isAuto = settings.editsInWorktree === "auto" && (this.options.providerIsAuto?.() ?? true) && mode !== "ask";
    // What a tool does is not known, so while planning only the person answers for it.
    const asksPerson = isPlanning && intent.kind === "mcp";
    const readsFreely = isPlanning && intent.kind === "shell" && this.options.readsFreely?.();
    const isOpen = isUndecided && isAuto;
    const freeReason = !asksPerson && !needsPerson ? this.options.asksNothing?.() : undefined;
    const isFree = freeReason !== undefined;
    const log = (kind: NodPermissionKind, subject: string) => this.options.log.append({ type: "permissionDecided", kind, subject, decision: "allow", reason: freeReason! });
    const answer: ProviderVerdict | undefined = readsFreely ? { decision: "allow" } : isAuto && !asksPerson ? verdict : undefined;
    const decide = (policy: Ask, kind: NodPermissionKind, subject: string, reason: string): Promise<GateVerdict> | GateVerdict => {
      if (policy === "never") return deny(kind, subject);
      if (isAllowed) return { verdict: "allow" };
      if (needsPerson) return this.askPerson(kind, subject, whyPerson, "never");
      if (policy === "always") return { verdict: "allow" };
      // A slash in the server's name could make its tool look like one of another server.
      const canKeep = (intent.kind === "shell" && !intent.leavesSandbox) || intent.kind === "fetch" || (intent.kind === "mcp" && !intent.server.includes("/"));
      if (isFree) {
        log(kind, subject);
        return { verdict: "allow", bySetting: true };
      }
      const isKept = canKeep && !asksPerson && this.sessionAllowed.has(key(kind, subject));
      if (isKept) return { verdict: "allow" };
      const read = intent.kind === "shell" && this.options.readsByRule?.() ? knownByRule(subject, { ...this.options, made: this.made, ...shell }) : undefined;
      if (read) {
        this.options.log.append({ type: "permissionDecided", kind, subject, decision: "allow", reason: read });
        return { verdict: "allow" };
      }
      // The provider's Auto may say yes to this by itself, and nothing would hold the command.
      if (isOpen && intent.kind === "shell" && intent.leavesSandbox) return this.askPerson(kind, subject, `Antigravity wants to run this ${OUTSIDE}.`, "never");
      if (isOpen && !asksPerson) return { verdict: "open" };
      if (answer?.decision !== "allow") return this.askPerson(kind, subject, answer?.reason || reason, canKeep ? "chat" : "never");
      this.options.log.append({ type: "permissionDecided", kind, subject, decision: "allow", reason: answer.reason ?? "", by: "provider" });
      return { verdict: "allow" };
    };
    if (isNodsInAsk && this.isListed(intent, settings, shell)) return { verdict: "allow" };
    switch (intent.kind) {
      case "read":
        if (!needsPerson && (isFree || answer?.decision !== "ask")) return { verdict: "allow" };
        return this.askPerson("shell", intent.what ?? `Read ${intent.path ?? "a file"}`, needsPerson ? whyPerson : (answer?.reason ?? ""), "never");
      case "edit": {
        const isIn = isInside(this.options.worktree, intent.path) || this.options.isOwnNote?.(intent.path) === true;
        if (isOpen && (isIn || settings.editsOutsideWorktree !== "never") && this.controlsWhatRuns(intent.path)) {
          const asked = await this.askPerson("editOutsideWorktree", intent.path, "Changes a file that controls what runs here.", "never");
          return asked.verdict === "allow" ? { verdict: "stage" } : asked;
        }
        if (isOpen && isIn) return { verdict: "open" };
        if (!isIn) {
          return decide(settings.editsOutsideWorktree, "editOutsideWorktree", intent.path, "Edits a file outside this loop's worktree.");
        }
        // Shown for review, which is the person's answer.
        if (settings.editsInWorktree !== "auto") return { verdict: "stage" };
        if (isFree) {
          if (this.controlsWhatRuns(intent.path)) log("editOutsideWorktree", intent.path);
          return { verdict: "stage" };
        }
        const isKnown = isAuto ? answer?.decision === "allow" : !this.controlsWhatRuns(intent.path);
        if (!needsPerson && isKnown) return { verdict: "stage" };
        const why = answer?.reason || (isAuto ? "Changes a file." : "Changes a file that controls what runs here.");
        const asked = await this.askPerson("editOutsideWorktree", intent.path, needsPerson ? whyPerson : why, "never");
        return asked.verdict === "allow" ? { verdict: "stage" } : asked;
      }
      case "shell":
        if (!usesNetwork(intent.command)) return decide(settings.shell, "shell", intent.command, "Runs a command.");
        if (settings.shell === "never") return deny("shell", intent.command);
        return decide(settings.network, "network", intent.command, "Reaches the network.");
      case "fetch":
        return decide(settings.network, "network", intent.url, "Fetches a URL.");
      case "mcp":
        if (intent.server === serverName && !needsPerson) return { verdict: "allow" };
        return decide("ask", "mcpTool", `${intent.server}/${intent.tool}`, "Calls a tool on one of this project's MCP servers.");
      case "messageLoop":
        return this.check(intent);
    }
  }

  /** The same as Nod's own message tools, whichever way the agent takes. Where the human wants to see messages first, the line is asked about like any other. */
  private sendsMessages(intent: ToolIntent, settings: NodSettings, shell: ShellState): boolean {
    const { projectPath, worktree } = this.options;
    if (intent.kind !== "shell" || !projectPath || shell.isChanged) return false;
    return settings.shell !== "never" && settings.messagesOtherLoops !== "draftForMe" && onlySendsMessages(intent.command, { projectPath, worktree });
  }

  private shellFor(intent: ToolIntent): ShellState {
    if (intent.kind !== "shell") return {};
    if (intent.cwd !== undefined) return { cwd: intent.cwd };
    const before = this.shell;
    if (changesShell.test(intent.command)) this.shell = "changed";
    else if (before === "asStarted" && /\b(cd|pushd|popd|chdir)\b/.test(intent.command)) this.shell = "elsewhere";
    return { isAstray: before === "elsewhere", isChanged: before === "changed" };
  }

  /** Whether auto mode sends this itself; anything it is unsure of stays a draft for the human. */
  async allowsMessage(to: string, text: string): Promise<boolean> {
    const stops = this.stops;
    const verdict = await this.decide("messageLoop", to, text);
    if (verdict?.decision !== "allow" || stops !== this.stops) return false;
    this.logDecision("messageLoop", to, verdict);
    return true;
  }

  /** Undefined when auto mode is off, so the human answers as they always have. */
  private async decide(kind: NodPermissionKind, subject: string, message?: string, shell: ShellState = {}): Promise<AutoVerdict | undefined> {
    const { auto, worktree, projectPath } = this.options;
    if (!auto || this.options.settings().editsInWorktree !== "auto") return undefined;
    const verdict = await decideAutomatically({ kind, subject, worktree, projectPath, task: auto.task(), message, made: this.made, ...shell }, auto.judge);
    // Claude Code's own limits: past them the agent is arguing with the judge, not working.
    if (verdict.decision === "deny" && (this.declinedInARow >= 3 || this.declinedInAll >= 20)) {
      return { decision: "ask", reason: `Auto keeps declining: ${verdict.reason}` };
    }
    return verdict;
  }

  private logDecision(kind: NodPermissionKind, subject: string, { decision, reason }: AutoVerdict): void {
    if (decision === "ask") return;
    this.declinedInARow = decision === "deny" ? this.declinedInARow + 1 : 0;
    if (decision === "deny") this.declinedInAll += 1;
    this.options.log.append({ type: "permissionDecided", kind, subject, decision, reason });
  }

  resolve(askID: string, decision: NodPermissionDecision): void {
    const ask = this.asks.get(askID);
    if (!ask) throw new Error(this.closedByMessage.has(askID) ? "Your message came first, so this was not done." : `no open ask ${askID}`);
    this.asks.delete(askID);
    if (decision === "alwaysAllow" && ask.canKeep) this.sessionAllowed.add(key(ask.kind, ask.subject));
    this.options.log.append({ type: "permissionResolved", askID, decision });
    if (this.asks.size === 0) this.options.onAwaiting?.(false);
    ask.resolve(decision);
  }

  /** The person sent a message instead. Whatever it says, it allows nothing. */
  closeForMessage(isSeen: (askID: string) => boolean = () => true): void {
    const open = [...this.asks].filter(([askID]) => isSeen(askID));
    for (const [askID, ask] of open) {
      this.asks.delete(askID);
      this.closedByMessage.add(askID);
      this.options.log.append({ type: "permissionResolved", askID, decision: "deny", inChat: true });
      ask.resolve("message");
    }
    if (open.length > 0 && this.asks.size === 0) this.options.onAwaiting?.(false);
  }

  /** Takes back an "always". Also logged when nothing was kept, as after a restart: the log is what says so. */
  forget(kind: NodPermissionKind, subject: string): void {
    this.sessionAllowed.delete(key(kind, subject));
    this.options.log.append({ type: "permissionForgotten", kind, subject });
  }

  /** A stopped turn takes its open asks with it. */
  denyAll(): void {
    this.stops += 1;
    for (const askID of [...this.asks.keys()]) this.resolve(askID, "deny");
  }

  private byPolicy(policy: Ask, kind: NodPermissionKind, subject: string, reason: string, shell?: ShellState): Promise<GateVerdict> | GateVerdict {
    if (policy === "always") return { verdict: "allow" };
    if (policy === "never") return deny(kind, subject);
    return this.ask(kind, subject, reason, shell);
  }

  private async ask(kind: NodPermissionKind, subject: string, reason: string, shell?: ShellState): Promise<GateVerdict> {
    if (this.sessionAllowed.has(key(kind, subject))) return { verdict: "allow" };
    const stops = this.stops;
    const verdict = await this.decide(kind, subject, undefined, shell);
    if (stops !== this.stops) return { verdict: "deny", message: "The turn was stopped." };
    if (verdict) {
      if (verdict.decision !== "ask") {
        this.logDecision(kind, subject, verdict);
        return verdict.decision === "allow"
          ? { verdict: "allow" }
          : { verdict: "deny", message: `Auto mode declined to ${describe(kind)} \`${subject}\`: ${verdict.reason} Find another way, or tell the human why it is needed.` };
      }
      reason = verdict.reason || reason;
    }
    return this.askPerson(kind, subject, reason);
  }

  /** A review the provider made by itself. After a refusal the person may allow the step. */
  async heard({ by, intent, allow, reason, ifAllowed }: ProviderReview): Promise<boolean | "bySetting"> {
    const [kind, subject] = namesOf(intent);
    const settings = this.options.settings();
    if (!allow && settings.messagesOtherLoops === "send" && this.sendsMessages(intent, settings, {})) {
      this.options.log.append({ type: "permissionDecided", kind, subject, decision: "allow", reason: `${by} refused this message. It is sent, because your setting for messages to other loops is Send.` });
      return "bySetting";
    }
    if (allow || this.options.unattended) {
      this.options.log.append({ type: "permissionDecided", kind, subject, decision: allow ? "allow" : "deny", reason, by: "provider" });
      return false;
    }
    return (await this.askPerson(kind, subject, [`${by} refused this: ${reason} Allow it anyway?`, ifAllowed].filter(Boolean).join(" "), "never")).verdict === "allow";
  }

  private async askPerson(kind: NodPermissionKind, subject: string, reason: string, always?: "chat" | "never"): Promise<GateVerdict> {
    if (this.options.unattended) {
      return {
        verdict: "fail",
        message: `This loop runs unattended and cannot stop to ask: ${describe(kind)} \`${subject}\`. ${reason}`,
      };
    }
    const askID = this.nextID("p");
    const decision = await new Promise<NodPermissionDecision | "message">((resolve) => {
      this.asks.set(askID, { kind, subject, canKeep: always !== "never", resolve });
      this.options.log.append({
        type: "permissionAsked",
        askID,
        kind,
        subject,
        reason,
        answerableFromCard: kind === "shell" && isReadOnlyCommand(subject),
        ...(always ? { always } : {}),
      });
      if (this.asks.size === 1) this.options.onAwaiting?.(true);
    });
    if (decision === "message") {
      return { verdict: "deny", message: `The human was asked to let you ${describe(kind)}, \`${subject}\`, and wrote a message instead. This was not done. Go on with what they wrote.` };
    }
    if (decision !== "deny") {
      this.declinedInARow = 0;
      this.declinedInAll = 0;
    }
    return decision === "deny"
      ? { verdict: "deny", message: `The human denied this: ${describe(kind)} \`${subject}\`.` }
      : { verdict: "allow", ...(always ? { byPerson: true } : {}) };
  }
}

/** A message changes nothing here, and what a project's own server does cannot be known. */
function changesSomething(intent: ToolIntent, where: ReadContext): boolean {
  switch (intent.kind) {
    case "read":
    case "fetch":
      return false;
    case "shell":
      return !isPlainRead(intent.command) && routineRead(intent.command, where) === undefined;
    case "mcp":
    case "messageLoop":
      return false;
    case "edit":
      return true;
  }
}

/** How the person reads a step: what kind it is, and its words. */
export function namesOf(intent: ToolIntent): [NodPermissionKind, string] {
  switch (intent.kind) {
    case "read":
      return ["shell", `Read ${intent.path ?? "a file"}`];
    case "edit":
      return ["editOutsideWorktree", intent.path];
    case "shell":
      return [usesNetwork(intent.command) ? "network" : "shell", intent.command];
    case "fetch":
      return ["network", intent.url];
    case "mcp":
      return ["mcpTool", `${intent.server}/${intent.tool}`];
    case "messageLoop":
      return ["messageLoop", intent.subject];
  }
}

function deny(kind: NodPermissionKind, subject: string): GateVerdict {
  return { verdict: "deny", message: `Nod's settings never allow this: ${describe(kind)} \`${subject}\`.` };
}

function describe(kind: NodPermissionKind): string {
  switch (kind) {
    case "shell": return "run a command";
    case "network": return "reach the network";
    case "editOutsideWorktree": return "edit outside the worktree";
    case "messageLoop": return "message another loop";
    case "mcpTool": return "use an MCP tool";
  }
}

function key(kind: NodPermissionKind, subject: string): string {
  return `${kind}\u0000${subject}`;
}

/**
 * Compared as real paths: engines report symlink-resolved paths (`/private/tmp/…` for a
 * worktree opened as `/tmp/…`), and a file that doesn't exist yet resolves through its
 * nearest existing ancestor.
 */
export function isInside(root: string, path: string): boolean {
  const rel = relative(realPath(resolve(root)), realPath(resolve(root, path)));
  return rel === "" || (!rel.startsWith("..") && !isAbsolute(rel));
}

/** Where writing to `path` would land. A link to something that is not there yet leads there as well. */
export function realPath(path: string, linksLeft = 40): string {
  const parent = dirname(path);
  // The system follows a link before it goes back, `realpathSync` after.
  if (path.split("/").includes("..")) {
    const folder = realPath(parent, linksLeft);
    return basename(path) === ".." ? dirname(folder) : realPath(join(folder, basename(path)), linksLeft);
  }
  if (existsSync(path)) return realpathSync(path);
  if (parent === path) return path;
  const folder = realPath(parent, linksLeft);
  const named = join(folder, basename(path));
  const target = linksLeft > 0 ? linkTarget(named) : undefined;
  return target === undefined ? named : realPath(isAbsolute(target) ? target : `${folder}/${target}`, linksLeft - 1);
}

function linkTarget(path: string): string | undefined {
  try {
    return readlinkSync(path);
  } catch {
    return undefined;
  }
}

/** An entry that stands for one line, letter by letter. No older release matches anything with it. */
export const exactly = (line: string): string => `= ${line.trim()}`;

const quoted = /'[^']*'|"(?:[^"\\]|\\.)*"|\\./gs;
const toNowhere = /(?:[12]?>>?|&>>?)\s*\/dev\/null\b|[12]?>&[12]\b/g;
const startsOther =
  /^git\b.*\s(--(output|ext-diff|textconv|upload-pack|receive-pack|exec|open-files-in-pager|no-index)\b|-O)|^find\b.*\s-(exec|execdir|ok|okdir|delete|fprint\w*|fls)\b|^rg\b.*\s(--(pre|hostname-bin|follow)\b|-\w*L)|^[ef]?grep\b.*\s(-\w*[RS]|--dereference-recursive\b)|^diff\b.*\s(-\w*r|--recursive\b)|^sort\b.*\s(-\w*o|--(output|compress-program)\b)/s;

interface Further {
  /** Whole names, or single letters that may stand in a cluster (`-rS`). */
  short?: RegExp;
  /** Without their dashes. A program may take any shortened form of one. */
  long?: string[];
}

const grep: Further = { short: /^-[^-]*[RS]/, long: ["dereference-recursive"] };
const further: Record<string, Further> = {
  git: { short: /^-[^-]*O/, long: ["output", "ext-diff", "textconv", "upload-pack", "receive-pack", "exec", "open-files-in-pager", "no-index"] },
  find: { short: /^-(exec|execdir|ok|okdir|delete|fprint\w*|fls)$/ },
  rg: { short: /^-[^-]*L/, long: ["pre", "hostname-bin", "follow"] },
  grep,
  egrep: grep,
  fgrep: grep,
  diff: { short: /^-[^-]*r/, long: ["recursive"] },
  sort: { short: /^-[^-]*o/, long: ["output", "compress-program"] },
};
const namesFurther = new RegExp(`(^|[\\s/{,=(])(${Object.keys(further).join("|")})(?=$|[\\s,})])`);

/** Whether a wildcard would hand over a file that is named like an option. */
function mayBeOption({ text, isOpen }: Word, folder: string | undefined): boolean {
  if (!isOpen) return false;
  const found = folder && expandWildcards(resolve(folder, text.split("/")[0]!));
  return !found || found.some((path) => basename(path).startsWith("-"));
}

/** Whether a command starts, writes or reaches more than its first words say, however its options are written. */
function goesFurther(part: string, folder: string | undefined, home: string): boolean {
  if (startsOther.test(part)) return true;
  const plain = plainParts(part, home);
  // What the shell would still work out may turn into any option.
  if (plain?.length !== 1) return /^[{$]/.test(part) || namesFurther.test(part.replace(/['"\\]/g, ""));
  const [program, ...words] = plain[0]!.words;
  const name = basename(program!.text);
  if (!Object.hasOwn(further, name)) return false;
  const { short, long = [] } = further[name]!;
  return words.some((word) => {
    if (mayBeOption(word, folder) || short?.test(word.text)) return true;
    const given = /^--([^=]+)/.exec(word.text)?.[1];
    return given !== undefined && long.some((option) => option.startsWith(given) || given.startsWith(`${option}-`));
  });
}

/** What nobody meant to allow with a `*`: a second command, a file written, another program, a private place. */
function reachesFurther(command: string, where?: Where): boolean {
  const bare = command.replace(quoted, "").replace(toNowhere, "").replaceAll("&&", "");
  return /[<>&]|\*\*/.test(bare) || (where ? touchesPrivate(command, where) : sensitivePath.test(command));
}

/**
 * Allowlist patterns are words: `*` alone matches any number of further words (`swift test
 * *`), `*` inside a word is a wildcard, and `a|b|c` is one word of alternatives
 * (`git status|diff|log`). A compound command is allowed only if every part is, and a
 * command with substitutions never is — its real argv isn't known until it runs.
 */
export function matchesAllowlist(command: string, patterns: string[], where?: Where): boolean {
  if (patterns.length === 0) return false;
  if (patterns.includes(exactly(command))) return true;
  if (/`|\$\(|<\(|>\(/.test(command)) return false;
  const parts = command.split(/&&|\|\||;|\||\n/).map((p) => p.trim()).filter(Boolean);
  if (parts.length === 0) return false;
  const matching = (each: string[]) => each.map(patternRegex);
  const exact = matching(patterns.filter((pattern) => !pattern.includes("*") && !pattern.startsWith("= ")));
  const open = matching(patterns.filter((pattern) => pattern.includes("*") && !pattern.startsWith("= ")));
  const others = parts.filter((part) => !exact.some((re) => re.test(part)));
  if (others.length === 0) return true;
  if (reachesFurther(command, where)) return false;
  const folder = parts.some((part) => /^\W*cd\b/.test(part)) ? undefined : (where?.cwd ?? where?.worktree);
  const home = where?.home ?? homedir();
  return others.every((part) => open.some((re) => re.test(part)) && !goesFurther(part, folder, home));
}

function patternRegex(pattern: string): RegExp {
  const words = pattern.trim().split(/\s+/);
  let source = "";
  words.forEach((word, i) => {
    if (word === "*") {
      source += i === 0 ? "\\S+(?:\\s+\\S+)*" : "(?:\\s+\\S+)*";
      return;
    }
    const alternatives = word.split("|").map((alt) => alt.split("*").map(escape).join("\\S*"));
    source += (i === 0 ? "" : "\\s+") + `(?:${alternatives.join("|")})`;
  });
  return new RegExp(`^${source}$`);
}

function escape(text: string): string {
  return text.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
}

const networkCommands: RegExp[] = [
  /^(curl|wget|ssh|scp|sftp|rsync|nc|ncat|telnet|ping|dig|nslookup|ftp|gh|brew)\b/,
  /^git\s+(clone|fetch|pull|push|ls-remote|remote\s+update|submodule\s+(update|sync))\b/,
  /^(npm|pnpm|yarn|bun)\s+(install|i|add|ci|update|upgrade|publish|dlx|create)\b/,
  /^(npx|bunx|pnpx|uvx)\b/,
  /^(pip3?|uv\s+pip|pipx)\s+install\b/,
  /^(uv|poetry)\s+(add|sync|lock|install)\b/,
  /^swift\s+package\s+(resolve|update|reset)\b/,
  /^(cargo)\s+(install|fetch|update|add|publish)\b/,
  /^go\s+(get|install|mod\s+download)\b/,
  /^(docker|podman)\s+(pull|push|login)\b/,
  /^(gem|bundle)\s+(install|update)\b/,
  /^(pod)\s+(install|update|repo)\b/,
  /^tuist\s+install\b/,
];

export function usesNetwork(command: string): boolean {
  return command
    .split(/&&|\|\||;|\||\n/)
    .map((part) => part.trim().replace(/^(sudo|env(\s+\w+=\S+)*|time)\s+/, ""))
    .some((part) => networkCommands.some((re) => re.test(part)));
}

const readOnlyHeads = /^(ls|cat|head|tail|wc|grep|rg|find|pwd|which|file|stat|du|df|tree|echo|git\s+(status|diff|log|show|branch|blame))\b/;

export function isReadOnlyCommand(command: string): boolean {
  if (/[>]|`|\$\(|-delete\b|-exec\b/.test(command)) return false;
  return command
    .split(/&&|\|\||;|\|/)
    .map((part) => part.trim())
    .filter(Boolean)
    .every((part) => readOnlyHeads.test(part));
}
