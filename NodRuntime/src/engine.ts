import type { NodAnswer, NodAttachment, NodContext, NodEffort, NodEngineKind, NodFailureKind, NodHelperStatus, NodPlanLeft, NodQuestion, NodSignInStep, NodToolServer, NodToolStatus } from "./protocol";
import type { LeftOut } from "./instructionChoice";
import type { McpMount } from "./mcpServers";
import type { ProviderStep, ToolIntent } from "./permissions";

export interface EngineStart {
  cwd: string;
  model?: string;
  effort?: NodEffort;
  /** For an engine with `setContext`. */
  context?: NodContext;
  /** Continue this conversation instead of starting one. */
  resume?: string;
  /** On a resume, the `endMark` the conversation had when it was opened. */
  beginning?: string;
  /** On a resume, whether the log shows no answer in this conversation. Reads the log. */
  isUnanswered?: () => boolean;
  /** Start as a copy of this conversation (a fork); engines that can't fork start fresh. */
  forkFrom?: string;
  /** A turn's `mark`: the copy ends there instead of at the newest message. */
  forkAt?: string;
  /** The newest turn's `endMark`, on a resume. */
  resumeMark?: string;
  /** Added to the engine's own system prompt, before the project's instructions, so that those win: the answer format, the briefing, the side chat. */
  systemAppend?: string;
  /** `systemAppend` without the person's files that the program loaded by itself, which are in `found`. */
  appendBeside?: (found: string) => string;
  /** Files `systemAppend` holds already, for an engine that reads the project's words itself. */
  alreadyRead?: string[];
  /** The person switched other files on or off since this conversation began. */
  readsAnew?: boolean;
  /** The graphcode server and the project's `.mcp.json` servers; nothing else is mounted. */
  mcp?: McpMount;
  /** What the first turn will want, so that an engine which needs a start of its own for Auto starts once. */
  approvals?: Approvals;
  /** Makes the chat's own temporary folder where it is missing, for an engine whose sandbox closes the usual one. */
  temporaryFolder?: () => string | undefined;
  /** Nobody is here to sign in to a tool server. */
  isUnattended?: boolean;
  /** Tool servers whose sign-in the person put away in this chat. The engine keeps it up to date. */
  putAwayServers?: Set<string>;
}

/** Thrown by `start`: the provider answers, and does not know the conversation to resume. */
export class ConversationLost extends Error {}

/** Thrown by `setModel` and `setContext`: the provider says that the chat does not fit, whatever `holds` said. */
export class ContextTooSmall extends Error {}

export interface EngineSession {
  conversationID: string;
  model: string;
  /** Nothing is in it yet, so it has the instructions of now. */
  isNew?: boolean;
}

export interface UsageReport {
  inputTokens: number;
  outputTokens: number;
  /** Dollars spent so far this process, cumulative — Claude only. */
  costUSD?: number;
  /** Copilot bills premium requests instead of dollars; cumulative. */
  premiumRequests?: number;
  /** 0…1 of the context window in use. */
  contextUsed: number;
  /** In tokens. For the runtime, not for the log. */
  contextWindow?: number;
  /** For an engine that is paid for by a plan and can say. */
  planLeft?: NodPlanLeft[];
}

export interface ToolRequest {
  intent: ToolIntent;
  /** For an edit the runtime can stage: the file and its full content afterwards. */
  edit?: FileEdit;
  /** One approval that covers several files. Every file is shown, or the runtime refuses them all. */
  edits?: FileEdit[];
  /** From an engine with `setApprovals`: its provider decides in Auto, and Nod only follows. */
  provider?: ProviderStep;
}

/** Ask is the provider's own manual mode, Auto its own automatic one. */
export type Approvals = "ask" | "auto";

export interface FileEdit {
  path: string;
  /** The whole file afterwards; `undefined` when the edit deletes it. */
  after: string | undefined;
}

/** A file the engine changed without asking first, as it was and as it is. */
export interface EditedFile extends FileEdit {
  before: string | undefined;
}

/** What the provider's own reviewer decided about a step. */
export interface ProviderReview {
  /** Its name, for the person. */
  by: string;
  intent: ToolIntent;
  allow: boolean;
  reason: string;
  /** What an Allow of the person does after a refusal, in words for them. */
  ifAllowed?: string;
}

export type Authorization =
  | { allow: true; byPerson?: boolean; /** The engine asked before its provider did, which decides now. */ next?: "provider" }
  /** `interrupt` ends the turn too — an unattended loop that hit a question it can't ask. */
  | { allow: false; message: string; interrupt?: boolean };

export interface EngineFailure {
  kind: NodFailureKind;
  message: string;
  usedUp?: boolean;
  until?: string;
}

/** What an engine reports while a turn runs; the runtime turns these into events. */
export interface TurnCallbacks {
  text(messageID: string, delta: string, final: boolean): void;
  toolCall(callID: string, tool: string, input: unknown): void;
  toolResult(callID: string, status: NodToolStatus, summary: string, output?: string, durationMs?: number): void;
  /** What the model thinks before it answers; `final` closes one stretch of it. */
  thinking(thinkingID: string, delta: string, final: boolean): void;
  helper(update: HelperUpdate): void;
  helperText(helperID: string, text: string): void;
  /** Waits for the person. Undefined when nobody will choose, so the agent should. */
  askQuestions(questions: NodQuestion[]): Promise<QuestionReply>;
  usage(report: UsageReport): void;
  /** The model whose words or steps these are, as the provider names it. Never a helper's. */
  answeredBy?(model: string): void;
  /** What keeps a turn waiting when no tool does. */
  activity?(line: string): void;
  /** With `isTurnKept` the older turns were shortened and this one goes on, so it stays in view. */
  compacted(isTurnKept?: boolean): void;
  /** Called before a gated tool runs; may wait on a human. */
  authorize(request: ToolRequest): Promise<Authorization>;
  /** Edits the provider's Auto let through, already on disk. Returns what the agent has to know about them. */
  edited(files: EditedFile[]): string | void;
  /** Resolves to true when the provider refused a step and the person allows it after all. */
  reviewed(review: ProviderReview): Promise<boolean | "bySetting">;
  /**
   * What came in for the running turn, consumed by the call. An engine that can give it a place of
   * its own asks for the person's words apart: mail of other loops must not stand as theirs.
   */
  takeSteer(from?: "person" | "others"): string | undefined;
  /** The agent did not get this text of a turn. Unless `isSure`, it may have. */
  notTaken?(text: string, isSure: boolean): void;
}

/** Another agent this one started: only what changed needs to be said again. */
export interface HelperUpdate {
  id: string;
  title?: string;
  line?: string;
  status: NodHelperStatus;
  durationMs?: number;
}

export const LEFT_TO_YOU = "The human left this to you. Take the choice you think is best, and say in your answer which one it was.";

export type QuestionReply = { answers: NodAnswer[]; isStopped?: undefined } | { answers?: undefined; message: string; isStopped?: true };

export interface TurnResult {
  /** The agent's final words this turn. */
  lastMessage: string;
  failure?: EngineFailure;
  interrupted?: boolean;
  /** Commands in the background that go on after a Stop. */
  goesOn?: string[];
  /** With `contextFull`: the engine went on to a smaller size, and the chat fits it as it is. */
  fits?: boolean;
}

/**
 * One engine behind Nod: the Claude Agent SDK or the GitHub Copilot SDK. Everything Nod
 * adds — the event log, staging, the gate, the goal — sits above this and never
 * branches on which engine it has.
 */
/** One model the signed-in account can pick, as `graphcode-nod --list-models` prints it. */
export interface ModelListing {
  id: string;
  name: string;
  /** Premium-request multiplier, when the engine bills that way. */
  multiplier?: number;
  /** Copilot's own `powerful`, `versatile` or `lightweight`, when it says so. */
  category?: string;
  /** Empty when the model has none, missing when the engine did not say. */
  levels?: NodEffort[];
  /** What the model holds, in tokens, from the smallest: two are Short and Long. Missing when the engine did not say. */
  contextSizes?: number[];
  /** See `longCostsMore`: its usual size is Short. */
  longCostsMore?: true;
  /** What Nod uses while nobody picked one; see `withDefaultLevel`. */
  defaultLevel?: NodEffort;
  /** Why the person cannot pick it here, in words for them. */
  leftOut?: string;
}

export interface Engine {
  readonly kind: NodEngineKind;
  /** Whether a side chat can start as a copy of a chat that is in the middle of a turn. */
  readonly canFork: boolean;
  /** A copied or resumed conversation goes on with the system prompt it began with, whatever `systemAppend` says. */
  readonly keepsInstructions?: boolean;
  /** It takes new ones all the same when `EngineStart.readsAnew` says so. */
  readonly canReadAnew?: boolean;
  /** Set before a start: instructions the person switched off. */
  leftOut?: LeftOut;
  /** Whether helpers come through `helper`; otherwise the call that starts one is a step like any other. */
  readonly reportsHelpers: boolean;
  /** Reports no dollars, so a token limit counts instead of the dollar cap. */
  readonly countsTokens?: boolean;
  /** Only a person works with this one: a turn that a restart cut is not taken up without them, and mail that comes during a turn is part of it. */
  readonly waitsForPerson?: boolean;
  /** With nobody there its permission questions still wait for the person, as "Needs you", rather than fail the run. */
  readonly asksWhenAlone?: boolean;
  /** Cannot judge a goal: a goal loop on it ends by `graphcode node done` or its check command. */
  readonly judgesNoGoals?: boolean;
  /** Given no model, its provider picks one. */
  readonly picksModel?: boolean;
  /** Mail is set aside, and goes along with the next turn. */
  readonly keepsMail?: boolean;
  /** Mail set aside starts a turn of its own while nothing runs, unless `MailStarts` holds it. */
  readonly mailStartsTurn?: boolean;
  /** Whether this lies in the folder the agent has for notes of its own, although that is inside one of GraphCode's. */
  isOwnNote?(path: string): boolean;
  /** Set by the runtime: something the person has to know that no turn is there to say. */
  onProblem?: (message: string) => void;
  /** Whether this program of the engine still runs what an earlier turn began. */
  leftRunning?: (pid: number, serversBegan?: number[]) => Promise<boolean>;
  /** What this session goes on without, in words for the person. */
  readonly startedWithout?: string;
  /** Set by the runtime: the tool servers that are on their way or need a sign-in. */
  onToolServers?: (servers: NodToolServer[]) => void;
  /** Those of a session that has just begun, for what was said before its `sessionStarted` counts for the one before. */
  readonly toolServersNow?: NodToolServer[];
  /** What the person chose for one of them. */
  signInServer?(id: string, step: NodSignInStep): void;
  start(options: EngineStart): Promise<EngineSession>;
  /** Called before each turn. Returns the session when this opened one that `start` could not. */
  wake?(): Promise<EngineSession | undefined>;
  /** False while the engine could not open, and so was sent nothing. */
  readonly isReady?: boolean;
  /** Runs one turn to its end. Only one turn runs at a time. */
  runTurn(text: string, attachments: NodAttachment[], callbacks: TurnCallbacks): Promise<TurnResult>;
  /** The conversation the next turn goes into, once one is open. */
  readonly openConversation?: string;
  /** Where the conversation stood before the newest turn, and where it stands now, when known. */
  readonly mark?: string;
  readonly endMark?: string;
  /** Forgets everything after `mark`. Returns the session when the engine had to open another. */
  rewind(mark: string): Promise<EngineSession | undefined>;
  /** Leaves the conversation as it is and opens an empty one. */
  restart(): Promise<EngineSession>;
  /** Starts the program again between two turns, in the same conversation, as this process has other variables now. Returns the session when it is another one. */
  renew?(servers: McpMount["servers"]): Promise<EngineSession | undefined>;
  /** When the chat closes there is less time for it: Nod itself ends soon after. */
  interrupt(isClosing?: boolean): Promise<void>;
  /** Something for the running turn is there now. For an engine that can wait with no step at work, after which it would ask. */
  steerCame?(): void;
  setModel(model: string): Promise<void>;
  /** Engines whose provider decides in Auto. Returns why it stays on Ask, in words for the person. */
  setApprovals?(approvals: Approvals): Promise<string | undefined>;
  /** In Auto the provider lets steps through that Nod never hears of. */
  readonly decidesAlone?: boolean;
  /** Its Auto is not to be had yet, so with Auto switched on Nod's own rules let plain reads and everyday work run. */
  readonly readsByRule?: boolean;
  /** Why it has to be the one who decides, whatever the person's permission setting for it is: the start of a sentence. */
  whyLimited?(): string | undefined;
  /** How hard the current model can be asked to think; empty when it offers no choice, undefined when the engine cannot say. */
  efforts(): Promise<NodEffort[] | undefined>;
  /** Without one, the model decides. */
  setEffort(effort?: NodEffort): Promise<void>;
  /** Between two turns. Only engines whose person can pick a size have it, and `holds`. Without one, the usual. */
  setContext?(context?: NodContext): Promise<void>;
  /** Whether a model holds a chat that needs this many tokens; undefined when the engine cannot say. */
  holds?(tokens: number, model: string | undefined, context?: NodContext): Promise<boolean | undefined>;
  /** What the current model holds, as far as the engine knows without much waiting. */
  contextSizes?(): Promise<number[] | undefined>;
  /** What it holds as it is set now, in tokens, once the provider said so. */
  readonly contextWindow?: number;
  /** `setContext` opens the provider's program again, which ends commands that still run in it. */
  readonly reopensForContext?: boolean;
  /** Set by the runtime: the provider refused the picked size, and the chat goes on with this one. */
  onContextRefused?: (goesOnWith: NodContext) => void;
  stopHelpers(): Promise<void>;
  /** Summarises older turns; reports `compacted` through the callbacks. */
  compact(callbacks: TurnCallbacks): Promise<TurnResult>;
  /** A one-shot question with no tools and no conversation — the goal judge and `-p`. */
  ask(prompt: string, model?: string): Promise<string>;
  /** The models this account may use, when the engine can say; undefined when it can't. */
  listModels?(): Promise<ModelListing[]>;
  /** What `listModels` learned on the way about the person's plan. */
  readonly planLeft?: NodPlanLeft[];
  close(): Promise<void>;
}

/** For providers that have no kind of their own for it: the words of Google's, OpenAI's and Anthropic's API and of Copilot. */
export function isTooLong(message: string): boolean {
  return /(input|prompt) token count.{0,40}exceed|maximum context length|exceeds? the context window|context_length_exceeded|(prompt|conversation|input) is too long/i.test(message);
}
