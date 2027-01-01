import { randomUUID } from "node:crypto";
import { existsSync, readFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { extname, isAbsolute, resolve } from "node:path";
import {
  query,
  type HookCallback,
  type HookJSONOutput,
  type ModelInfo,
  type ModelUsage,
  type Options,
  type PreToolUseHookInput,
  type PermissionResult,
  type Query,
  type SDKMessage,
  type SDKUserMessage,
} from "@anthropic-ai/claude-agent-sdk";
import { claudeEnvironment } from "./credentials";
import type { Approvals, Authorization, Engine, EngineFailure, EngineSession, EngineStart, HelperUpdate, ModelListing, ToolRequest, TurnCallbacks, TurnResult } from "./engine";
import { readOr } from "./codexApprovals";
import { claudeMcpServers, type McpMount } from "./mcpServers";
import type { LeftOut } from "./instructionChoice";
import type { ProviderVerdict } from "./permissions";
import { projectWords } from "./projectWords";
import { longCostsMore, sizeFor } from "./contextSize";
import { efforts, type NodAttachment, type NodContext, type NodEffort, type NodQuestion } from "./protocol";
import { endWithAllBelow } from "./processes";
import { comingLine } from "./serverStart";
import { CLOSE_MS, endedLine, StopLimit, type StopWaits } from "./stopLimit";
import { summarizeResult } from "./tools";

/** Tools that only look, or only keep the agent's own notes. Every other one is asked about. */
const FREE_TOOLS = new Set([
  "Read", "Glob", "Grep", "AskUserQuestion", "TodoWrite", "TaskCreate", "TaskGet", "TaskList", "TaskUpdate", "TaskOutput", "TaskStop", "ToolSearch",
]);
const RESOURCE_TOOLS = ["ListMcpResourcesTool", "ReadMcpResourceTool"];
const ASKED_TOOLS = ["Bash", "Edit", "Write", "NotebookEdit", "WebFetch", "WebSearch", ...RESOURCE_TOOLS];
const HELPER_TOOLS = new Set(["Agent", "Task"]);
/** How a helper hands in its report. Claude Code gives it to helpers by itself. */
const REPORT_TOOL = "SubagentHandback";

const DEFAULT_CONTEXT_WINDOW = 200_000;
const MOST_CONTEXT = 1_000_000;
interface Spent {
  input: number;
  output: number;
  cost: number;
}

const NOTHING: Spent = { input: 0, output: 0, cost: 0 };
const combine = (a: Spent, b: Spent, sign = 1): Spent => ({ input: a.input + sign * b.input, output: a.output + sign * b.output, cost: a.cost + sign * b.cost });

/** Claude Code answers this within milliseconds; one that cannot must not hold up a message. */
const MOST_WAIT_MS = 10_000;
const STATUS_MS = 500;

/** An async iterable that is fed from outside: the streaming-input prompt of a long-lived query. */
class Inbox<T> implements AsyncIterable<T> {
  private items: T[] = [];
  private waiting?: (result: IteratorResult<T>) => void;
  private done = false;

  push(item: T): void {
    if (this.waiting) {
      const resolve = this.waiting;
      this.waiting = undefined;
      resolve({ value: item, done: false });
    } else this.items.push(item);
  }

  end(): void {
    this.done = true;
    this.waiting?.({ value: undefined, done: true });
  }

  [Symbol.asyncIterator](): AsyncIterator<T> {
    return {
      next: () => {
        if (this.items.length > 0) return Promise.resolve({ value: this.items.shift()!, done: false });
        if (this.done) return Promise.resolve({ value: undefined, done: true });
        return new Promise((resolve) => (this.waiting = resolve));
      },
    };
  }
}

const levelsOf = ({ supportedEffortLevels }: ModelInfo) => efforts.filter((effort) => supportedEffortLevels?.includes(effort));

const isNotFound = ({ failure, interrupted }: TurnResult) => !interrupted && failure !== undefined && NOT_FOUND.test(failure.message);

/** What becomes of a message that was sent with a `uuid`. The SDK passes it on, but its types leave it out. */
interface Lifecycle {
  type: "command_lifecycle";
  command_uuid: string;
  state: string;
}

interface ActiveTurn {
  callbacks: TurnCallbacks;
  lastMessage: string;
  textByMessage: Map<string, string>;
  failure?: EngineFailure;
  interrupted: boolean;
  isThinking?: boolean;
  /** What the person allowed after Claude had refused it. The next step that is let through uses it up, whichever it is. */
  allowedAnyway: string[];
  hasLeftAuto?: boolean;
  /** What this turn goes on with once Claude Code has ended its own. */
  next?: string;
  /** What Claude Code got last. It keeps a message that it has not begun with, and a Stop then goes past it. */
  sent?: { text: string; uuid: string; isBegun: boolean; isKept?: boolean };
  over: Promise<TurnResult>;
  resolve: (result: TurnResult) => void;
}

export interface ClaudeEngineOptions {
  /** From Nod's Keychain entry; without one every turn fails with `signInExpired`. */
  apiKey?: string;
  /** Claude Code's config directory, Nod's own rather than `~/.claude`. */
  configDir: string;
  /** Where requests go instead of Anthropic; only tests set it. */
  baseURL?: string;
  /** How long a message waits for the cost of a resumed chat; only tests set it. */
  mostWaitMs?: number;
  /** Claude Code to run; the SDK's bundled build when absent. */
  executable?: string;
  /** Rules of an organisation; only tests set them. */
  managed?: Options["managedSettings"];
  /** How long Claude Code has to stop, and to end when the chat closes. */
  stopWaits?: StopWaits;
  /** The SDK's `query`; tests pass a fake to see the options a session opens with. */
  query?: typeof query;
}

/** Claude Code then takes every model for one that holds 200,000 tokens. */
const SHORT = { CLAUDE_CODE_DISABLE_1M_CONTEXT: "1" };
/** Claude Code's words when the account may not send more than that. */
const LONG_REFUSED = /(extra usage is|usage credits( are)?) required for (long|1M) context|1M context is not available/i;

const EMPTY = "empty";
const COPY = "copy:";
const NOT_FOUND = /No conversation found with session ID/;
const GONE = "Claude Code no longer has this conversation, so Nod can not go on with it. What was said is still here to read. Open a new chat to go on.";
const REVIEWED = "GraphCode Nod reviews this tool call";
const NO_AUTO = "Claude has no Auto for this model, or your organisation does not allow it, so this chat stays on Ask.";
const HOOK_SECONDS = 86_400;
const unknownTool = (tool: string) => `Nod does not know the tool ${tool}, so it was not run.`;
/** A step as the person saw it: the same words in another folder can mean other files. */
const stepKey = (step: Pick<PreToolUseHookInput, "tool_name" | "tool_input" | "cwd" | "agent_id">) => JSON.stringify([step.tool_name, step.tool_input, step.cwd, step.agent_id]);

const isEntry = (mark: string) => mark !== EMPTY && !mark.startsWith(COPY);

const TITLE = "GraphCode Nod";
const NO_KEY = "Nod needs an Anthropic API key. Add one in Settings › Agents › Nod.";
const KEY_REJECTED = "The Anthropic API key was rejected. Update it in Settings › Agents › Nod.";

/**
 * The Claude Agent SDK engine: one long-lived streaming-input query per session, so
 * turns share a Claude Code process. In Ask every gated tool is forced through `canUseTool` by
 * a PreToolUse "ask", which is what makes Nod's gate authoritative over the human's own
 * Claude Code allow rules. In Auto that hook refuses what Nod refuses and leaves the rest to
 * Claude. What the person says meanwhile ends Claude Code's turn at the next
 * step and begins another one, all inside one turn of Nod: sent into its running turn, Claude
 * Code would put it into a tool's result. Mail of other loops does go there.
 */
export class ClaudeEngine implements Engine {
  readonly kind = "claude" as const;
  readonly canFork = true;
  readonly keepsInstructions = true;
  readonly canReadAnew = true;
  leftOut?: LeftOut;
  readonly reportsHelpers = true;
  readonly reopensForContext = true;
  onContextRefused?: (goesOnWith: NodContext) => void;
  private q?: Query;
  private inbox?: Inbox<SDKUserMessage>;
  private start_?: EngineStart;
  private conversationID = "";
  private model = "";
  private turn?: ActiveTurn;
  /** What this session spent outside the Claude Code that runs now. */
  private spentBefore = NOTHING;
  /** Claude Code's own totals: they go on from what a resumed conversation cost, if it was saved. */
  private totals = NOTHING;
  /** Undefined while nobody knows it, which is not the same as nothing. */
  private totalsAtOpen?: Spent = NOTHING;
  private opened: Promise<void> = Promise.resolve();
  private isCounting = false;
  private countsAgain = false;
  /** Not known until Claude Code has said it, or the first turn has ended. */
  contextWindow?: number;
  private windowAsked?: object;
  private contextTokens = 0;
  private contextUsed = 0;
  private recounting?: Promise<void>;
  private promptTokens = 0;
  private toolNames = new Map<string, string>();
  private consumer?: Promise<void>;
  private effort?: NodEffort;
  private context?: NodContext;
  /** A tool ran in this turn, so sending its message once more could do something twice. */
  private hasWorked = false;
  /** By a model's name, what `listModels` read. */
  private sizes?: Promise<Map<string, number[]>>;
  private words = "";
  /** Where the shell stood when a tool was about to run, by the tool's use. */
  private shellFolders = new Map<string, string>();
  private approvals: Approvals = "ask";
  /** Files as they were before an edit that Claude decides about, by the tool's use. */
  private before = new Map<string, { path: string; text: string | undefined }>();
  onProblem?: (message: string) => void;
  leftRunning?: (pid: number, serversBegan?: number[]) => Promise<boolean>;
  /** The helpers at work, each with the tool call that started it. */
  private helpers = new Map<string, string>();
  private thinkingBlocks = 0;
  /** Stream deltas carry no message id; the message_start before them does. */
  private streamMessageID = "";
  mark?: string;
  /** The newest entry this conversation could be resumed at; see `opening`. */
  endMark?: string;

  /** The process of the newest one. */
  private pid?: number;
  /** Its tool servers begin with it. */
  private programBegan = 0;
  /** The one Nod had to end. What it leaves unanswered means nothing. */
  private silent?: Query;
  /** Before a turn Claude Code is told whether it has to ask, and a Stop can come then. */
  private isAsking = false;
  private readonly stopLimit: StopLimit;

  constructor(private readonly options: ClaudeEngineOptions) {
    this.stopLimit = new StopLimit((isClosing) => this.endSilent(isClosing), options.stopWaits);
  }

  async start(start: EngineStart): Promise<EngineSession> {
    this.start_ = start;
    this.conversationID = start.resume ?? randomUUID();
    this.model = start.model ?? "sonnet";
    this.effort = start.effort;
    this.context = start.context;
    if (start.resume) {
      this.endMark = start.resumeMark;
      if (this.options.apiKey) this.open({ resume: this.conversationID });
    } else {
      this.endMark = start.forkFrom ? `${COPY}${start.forkFrom}${start.forkAt ? `@${start.forkAt}` : ""}` : EMPTY;
      if (this.options.apiKey) this.open(this.opening(this.endMark));
    }
    return { conversationID: this.conversationID, model: this.model };
  }

  /**
   * A mark is the id of an entry of this conversation, `empty`, or `copy:` with the
   * conversation it began as a copy of.
   */
  private opening(mark: string): Partial<Options> {
    if (mark === EMPTY || mark === `@${EMPTY}`) return { sessionId: this.conversationID };
    if (!mark.startsWith(COPY)) return { resume: this.conversationID, resumeSessionAt: mark };
    const [, from, at] = /^copy:([^@]+)(?:@(.+))?$/.exec(mark)!;
    if (at === EMPTY) return { sessionId: this.conversationID };
    // The copied chat may have begun as a copy itself, and this is the point before its first turn.
    if (at?.startsWith(COPY)) return this.opening(at);
    return { resume: from, forkSession: true, sessionId: this.conversationID, ...(at ? { resumeSessionAt: at } : {}) };
  }

  async rewind(mark: string): Promise<EngineSession> {
    await this.shut();
    if (mark === EMPTY || mark.startsWith(COPY)) this.conversationID = randomUUID();
    this.endMark = mark;
    this.settle();
    this.spentBefore = { ...this.spentBefore, cost: 0 };
    const opening = this.opening(mark);
    if (this.options.apiKey) this.open(opening);
    return { conversationID: this.conversationID, model: this.model, isNew: !opening.resume };
  }

  async restart(): Promise<EngineSession> {
    this.contextTokens = this.contextUsed = 0;
    return this.rewind(EMPTY);
  }

  get openConversation(): string {
    return this.conversationID;
  }

  private environment() {
    return claudeEnvironment(this.options.apiKey ?? "", this.options.configDir, process.env, this.options.baseURL);
  }

  private open(conversation: Partial<Options>): void {
    const start = this.start_!;
    this.settle();
    if (conversation.resume) this.totalsAtOpen = undefined;
    this.words = this.leftOut?.project ? "" : projectWords(start.cwd, undefined, start.alreadyRead);
    this.inbox = new Inbox();
    const options: Options = {
      cwd: start.cwd,
      model: this.model,
      ...conversation,
      permissionMode: this.approvals === "auto" ? "auto" : "default",
      askWhenAutoModeCannotCheck: true,
      // Without one Claude Code asks a model for a title that nobody sees.
      title: TITLE,
      // Claude Code gets new tools with new versions, and some run commands. Only those Nod knows are offered.
      tools: [...FREE_TOOLS, ...ASKED_TOOLS, ...HELPER_TOOLS],
      includePartialMessages: true,
      thinking: { type: "adaptive", display: "summarized" },
      ...(this.effort ? { effort: this.effort } : {}),
      forwardSubagentText: true,
      // A project's settings can run commands and send the key elsewhere before anyone is asked.
      settingSources: [],
      systemPrompt: { type: "preset", preset: "claude_code", append: [start.systemAppend, this.words].filter(Boolean).join("\n\n"), ...(start.readsAnew ? { snapshot: false } : {}) },
      // Only what Nod mounts: the project's .mcp.json minus disabledMCPServers, read by the runtime.
      mcpServers: start.mcp ? claudeMcpServers(start.mcp) : {},
      strictMcpConfig: true,
      canUseTool: (tool, input, { signal, toolUseID, decisionReason }) => this.canUseTool(tool, input, toolUseID, signal, decisionReason),
      hooks: {
        // These wait for the person and for other loops. A hook that fails would otherwise let the step through.
        PreToolUse: [{ hooks: [this.preToolUse], timeout: HOOK_SECONDS, onFailure: "block" }],
        PostToolUse: [{ hooks: [this.edited] }],
        PermissionDenied: [{ hooks: [this.refusedByClaude], timeout: HOOK_SECONDS }],
        PostToolBatch: [{ hooks: [this.stepOver] }],
        UserPromptSubmit: [{ hooks: [this.serversLine] }],
      },
      ...(this.options.managed ? { managedSettings: this.options.managed } : {}),
      // Else Claude Code shortens a chat near 400,000 tokens, whatever its model holds, and says nothing of it.
      settings: { autoCompactWindow: MOST_CONTEXT },
      settingsDelivery: "initialize",
      // Else the first message waits until every server has answered, or 30 seconds, and a helper can take the whole chat along.
      env: { ...this.environment(), CLAUDE_CODE_MCP_STARTUP_WAIT_MS: "0", CLAUDE_CODE_FORK_SUBAGENT: "0", ...(this.context === "short" ? SHORT : {}) },
      ...(this.options.executable ? { pathToClaudeCodeExecutable: this.options.executable } : {}),
      stderr: () => {},
    };
    this.pid = undefined;
    // The SDK has this option and does not list it.
    const watched = { ...options, onProcessSpawned: (pid: number) => {
      this.pid = pid;
      this.programBegan = performance.now();
    } };
    this.q = (this.options.query ?? query)({ prompt: this.inbox, options: watched });
    this.consumer = this.consume(this.q);
    void this.readWindow();
    this.opened = conversation.resume ? this.readTotalsAtOpen(this.q) : Promise.resolve();
  }

  /** Claude Code does not tell its model about a server that is still starting. */
  private serversLine: HookCallback = async () => {
    if (Object.keys(this.start_?.mcp?.servers ?? {}).length === 0) return {};
    const known = await Promise.race([this.q?.mcpServerStatus().catch(() => []), Bun.sleep(STATUS_MS)]);
    const additionalContext = comingLine((known ?? []).filter(({ status }) => status === "pending").map(({ name }) => name));
    return additionalContext ? { hookSpecificOutput: { hookEventName: "UserPromptSubmit", additionalContext } } : {};
  };

  async runTurn(text: string, attachments: NodAttachment[], callbacks: TurnCallbacks): Promise<TurnResult> {
    if (!this.options.apiKey) return { lastMessage: "", failure: { kind: "signInExpired", message: NO_KEY } };
    // A conversation nobody has written in yet does not exist, and cannot be resumed.
    if (!this.q) this.openAgain();
    this.mark = this.endMark;
    this.hasWorked = false;
    let result = await this.oneTurn(text, attachments, callbacks);
    if (this.context !== "short" && !result.interrupted && LONG_REFUSED.test(result.failure?.message ?? "")) {
      const fits = this.contextTokens < DEFAULT_CONTEXT_WINDOW;
      const startsOver = fits && !this.hasWorked;
      await this.goShort(startsOver ? this.mark : undefined);
      // The runtime goes on with the turn, so that nothing is done twice, and makes room before if it has to.
      if (!startsOver) return { ...result, fits, failure: { kind: "contextFull", message: result.failure!.message } };
      result = await this.oneTurn(text, attachments, callbacks);
    }
    if (!isNotFound(result)) return result;
    const { isUnanswered, beginning = EMPTY } = this.start_!;
    const gone: TurnResult = { ...result, failure: { kind: "engineError", message: GONE } };
    if (!isUnanswered?.()) return gone;
    // Claude Code keeps no conversation before its first message, so it is opened the way it began.
    await this.shut();
    this.endMark = isEntry(beginning) ? EMPTY : beginning;
    this.mark = this.endMark;
    this.open(this.opening(this.endMark));
    const again = await this.oneTurn(text, attachments, callbacks);
    return isNotFound(again) ? gone : again;
  }

  /** Claude Code refuses Auto for a model that has none, and where an organisation forbids it. */
  async setApprovals(approvals: Approvals): Promise<string | undefined> {
    if (!this.options.apiKey || (approvals === "ask" && this.approvals === "ask")) return undefined;
    if (!this.q) this.openAgain();
    const q = this.q!;
    if (this.turn) this.turn.allowedAnyway = [];
    this.isAsking = true;
    try {
      return await this.tellApprovals(q, approvals);
    } catch (error) {
      if (this.silent === q) return undefined;
      throw error;
    } finally {
      this.isAsking = false;
      if (!this.turn) this.stopLimit.over();
    }
  }

  private async tellApprovals(q: Query, approvals: Approvals): Promise<string | undefined> {
    if (approvals === "ask") {
      await q.setPermissionMode("default");
      this.approvals = "ask";
      return undefined;
    }
    const refused = await q.setPermissionMode("auto").then(
      (answer) => answer?.mode !== "auto",
      (error) => {
        if (this.silent === q) throw error;
        return true;
      },
    );
    this.approvals = refused ? "ask" : "auto";
    return refused ? NO_AUTO : undefined;
  }

  private async goShort(mark?: string): Promise<void> {
    this.context = "short";
    this.onContextRefused?.("short");
    await this.shut();
    // Claude Code has begun this conversation, so it cannot begin once more under its id.
    this.open(mark !== undefined && isEntry(mark) ? this.opening(mark) : { resume: this.conversationID });
  }

  /** The variable counts at the start of Claude Code, so it starts again. */
  async setContext(context?: NodContext): Promise<void> {
    if (context === this.context) return;
    this.context = context;
    if (!this.q) return;
    await this.shut();
    this.openAgain();
    await this.readWindow();
  }

  async holds(tokens: number, model = this.model, context?: NodContext): Promise<boolean | undefined> {
    if (tokens <= DEFAULT_CONTEXT_WINDOW) return true;
    this.sizes ??= this.listModels().then((models) => new Map(models.map(({ id, contextSizes = [] }) => [id, contextSizes])));
    const size = sizeFor(context, (await this.sizes.catch(() => undefined))?.get(model)) ?? (context === "short" ? DEFAULT_CONTEXT_WINDOW : undefined);
    return size === undefined ? undefined : tokens <= size;
  }

  private openAgain(): void {
    this.open(this.endMark && !isEntry(this.endMark) ? this.opening(this.endMark) : { resume: this.conversationID });
  }

  async renew(servers: McpMount["servers"]): Promise<undefined> {
    if (this.start_?.mcp) this.start_.mcp = { ...this.start_.mcp, servers };
    if (!this.q) return;
    await this.shut();
    this.openAgain();
  }

  private oneTurn(text: string, attachments: NodAttachment[], callbacks: TurnCallbacks): Promise<TurnResult> {
    const { promise, resolve } = Promise.withResolvers<TurnResult>();
    const turn: ActiveTurn = { callbacks, lastMessage: "", textByMessage: new Map(), interrupted: false, allowedAnyway: [], over: promise, resolve };
    this.turn = turn;
    void this.opened.then(() => {
      if (this.turn !== turn) return;
      if (turn.interrupted) {
        callbacks.notTaken?.(text, true);
        this.finishTurn();
      } else this.push(turn, text, attachments);
    });
    return promise;
  }

  private push(turn: ActiveTurn, text: string, attachments: NodAttachment[] = []): void {
    const uuid = randomUUID();
    turn.sent = { text, uuid, isBegun: false };
    this.inbox?.push({ ...userMessage(text, attachments, this.start_!.cwd), uuid });
  }

  async interrupt(isClosing = false): Promise<void> {
    const { turn } = this;
    if (!turn && !this.isAsking) return;
    this.stopLimit.begin(isClosing);
    if (!turn) return;
    turn.interrupted = true;
    // The message has to be on its way before the Stop.
    if (turn.sent && !turn.sent.isBegun) await Bun.sleep(0);
    const q = this.q as { interrupt(options: { cancelQueued: boolean }): Promise<unknown> } | undefined;
    // One that ends over it does not answer any more.
    await Promise.race([q?.interrupt({ cancelQueued: true }).catch(() => {}), turn.over]);
  }

  async setModel(model: string): Promise<void> {
    this.model = model;
    await this.q?.setModel(model);
    await this.readWindow();
  }

  async efforts(): Promise<NodEffort[] | undefined> {
    const models = (await this.q?.supportedModels().catch(() => [])) ?? [];
    const model = models.find((m) => m.value === this.model) ?? models.find((m) => m.resolvedModel === this.model);
    return model && levelsOf(model);
  }

  async setEffort(effort?: NodEffort): Promise<void> {
    this.effort = effort;
    await this.q?.applyFlagSettings({ effortLevel: effort ?? null });
  }

  async listModels(): Promise<ModelListing[]> {
    const [long, short] = await Promise.all([this.readModels(), this.readModels("short").catch(() => [])]);
    return long.map(({ model, size }) => {
      const smaller = short.find((one) => one.model.value === model.value)?.size;
      const sizes = [...new Set([smaller, size].filter((one) => one !== undefined))].sort((a, b) => a - b);
      const { value: id, displayName: name, resolvedModel } = model;
      return { id, name, levels: levelsOf(model), ...(sizes.length > 0 ? { contextSizes: sizes } : {}), ...(longCostsMore(resolvedModel ?? id) ? { longCostsMore: true as const } : {}) };
    });
  }

  /** Claude Code knows its models and what they hold by itself, so this needs no key and sends no message. */
  private async readModels(context?: NodContext): Promise<{ model: ModelInfo; size?: number }[]> {
    const inbox = new Inbox<SDKUserMessage>();
    const q = (this.options.query ?? query)({
      prompt: inbox,
      options: {
        cwd: tmpdir(),
        settingSources: [],
        tools: [],
        env: { ...this.environment(), ANTHROPIC_API_KEY: "none", ANTHROPIC_BASE_URL: "http://127.0.0.1:9", ...(context === "short" ? SHORT : {}) },
        ...(this.options.executable ? { pathToClaudeCodeExecutable: this.options.executable } : {}),
        stderr: () => {},
      },
    });
    try {
      const read: { model: ModelInfo; size?: number }[] = [];
      for (const model of await q.supportedModels()) {
        const size = await this.within(q.setModel(model.value).then(() => q.getContextUsage({ detail: "summary" }))).catch(() => undefined);
        read.push({ model, ...(size?.rawMaxTokens ? { size: size.rawMaxTokens } : {}) });
      }
      return read;
    } finally {
      inbox.end();
      q.close();
    }
  }

  async stopHelpers(): Promise<void> {
    await Promise.all([...this.helpers.keys()].map((id) => this.q?.stopTask(id).catch(() => {})));
  }

  async compact(callbacks: TurnCallbacks): Promise<TurnResult> {
    const result = await this.runTurn("/compact", [], callbacks);
    await this.recounting;
    return result;
  }

  private async readWindow(): Promise<void> {
    const { q } = this;
    const asked = (this.windowAsked = {});
    // However late it comes: a busy Mac can take longer than anything waits.
    try {
      const said = await q?.getContextUsage({ detail: "summary" });
      if (asked !== this.windowAsked || !said?.rawMaxTokens) return;
      this.contextWindow = said.rawMaxTokens;
      if (this.contextTokens > 0) this.turn?.callbacks.usage(this.usageReport());
    } catch {}
  }

  /** What is left after shortening is otherwise only known with the next answer. */
  private async recount({ callbacks }: ActiveTurn): Promise<void> {
    const { total = 0 } = (await this.askContext()) ?? {};
    if (total <= 0) return;
    this.contextTokens = total;
    callbacks.usage(this.usageReport());
  }

  /** Claude Code answers this itself, without a request to Anthropic. */
  private async askContext(): Promise<{ total: number } | undefined> {
    const { q } = this;
    try {
      const said = await this.within(Promise.resolve(q?.getContextUsage({ detail: "summary" })));
      return said && q === this.q ? { total: said.totalTokens } : undefined;
    } catch {
      return undefined;
    }
  }

  async ask(prompt: string, model?: string): Promise<string> {
    if (!this.options.apiKey) throw new Error(NO_KEY);
    const q = query({
      prompt,
      options: {
        cwd: this.start_?.cwd ?? process.cwd(),
        ...(model || this.model ? { model: model || this.model } : {}),
        tools: [],
        maxTurns: 1,
        permissionMode: "dontAsk",
        settingSources: [],
        persistSession: false,
        title: TITLE,
        strictMcpConfig: true,
        env: this.environment(),
        ...(this.options.executable ? { pathToClaudeCodeExecutable: this.options.executable } : {}),
        stderr: () => {},
      },
    });
    let text = "";
    for await (const message of q) {
      if (message.type === "system" && message.subtype === "api_retry" && isSignInRetry(message.error, message.error_status)) {
        q.close();
        throw new Error(KEY_REJECTED);
      }
      if (message.type === "assistant" && !message.parent_tool_use_id) {
        const failure = assistantFailure(message.error, textOf(message.message.content));
        if (failure) throw new Error(failure.message);
        text = textOf(message.message.content);
      }
      if (message.type === "result") {
        this.spentBefore = combine(this.spentBefore, totalsOf(message.total_cost_usd, message.modelUsage));
        if (message.subtype === "success" && message.result) text = message.result;
        else if (message.subtype !== "success") throw new Error(message.errors.join("; ") || message.subtype);
      }
    }
    return text;
  }

  private async endSilent(isClosing: boolean): Promise<void> {
    const { q, pid } = this;
    this.silent = q;
    // The next message opens another one.
    this.q = undefined;
    this.inbox = undefined;
    const tookMore = !isClosing && pid !== undefined && (await this.leftRunning?.(pid, [this.programBegan]));
    if (pid) await endWithAllBelow(pid);
    if (!isClosing) this.onProblem?.(endedLine("Claude", tookMore));
    q?.close();
  }

  async close(): Promise<void> {
    const { pid } = this;
    const limit = setTimeout(() => pid && void endWithAllBelow(pid), this.options.stopWaits?.close ?? CLOSE_MS);
    await this.shut();
    clearTimeout(limit);
  }

  private async shut(): Promise<void> {
    this.inbox?.end();
    this.q?.close();
    await this.consumer?.catch(() => {});
  }

  private preToolUse: HookCallback = async (input, _, { signal }) => {
    if (input.hook_event_name !== "PreToolUse") return {};
    if (HELPER_TOOLS.has(input.tool_name)) {
      // One left in the background would answer after the turn, when nobody listens any more.
      // A worktree or looser rules of its own are nothing a helper may take unasked.
      const { isolation: _, mode: __, ...asked } = input.tool_input as Record<string, unknown>;
      const prompt = [asked.prompt, this.words].filter(Boolean).join("\n\n");
      const updatedInput = { ...asked, prompt, run_in_background: false };
      return { hookSpecificOutput: { hookEventName: "PreToolUse", permissionDecision: "allow", updatedInput } };
    }
    if (FREE_TOOLS.has(input.tool_name) || (input.tool_name === REPORT_TOOL && input.agent_id)) return {};
    if (input.permission_mode === "auto") return this.beforeClaude(input, signal);
    this.leftAuto();
    if (input.cwd) this.shellFolders.set(input.tool_use_id, input.cwd);
    return {
      hookSpecificOutput: {
        hookEventName: "PreToolUse",
        permissionDecision: "ask",
        permissionDecisionReason: REVIEWED,
      },
    };
  };

  /** An edit Claude made without asking, which can be taken back like any other. */
  private edited: HookCallback = async (input) => {
    if (input.hook_event_name !== "PostToolUse") return {};
    const file = this.before.get(input.tool_use_id);
    if (!file || !this.before.delete(input.tool_use_id)) return {};
    const after = readOr(file.path);
    const words = after === file.text ? undefined : this.turn?.callbacks.edited([{ path: file.path, before: file.text, after }]);
    return words ? { hookSpecificOutput: { hookEventName: "PostToolUse", additionalContext: words } } : {};
  };

  /** A helper's steps come here as well, and nothing of this is for a helper. */
  private stepOver: HookCallback = async (input) => {
    const { turn } = this;
    if (input.hook_event_name !== "PostToolBatch" || input.agent_id || !turn || turn.interrupted) return {};
    const mail = turn.callbacks.takeSteer("others");
    turn.next ??= turn.callbacks.takeSteer("person");
    return {
      ...(turn.next ? { continue: false } : {}),
      ...(mail ? { hookSpecificOutput: { hookEventName: "PostToolBatch", additionalContext: mail } } : {}),
    };
  };

  /** In Auto: Nod looks first, and leaves to Claude what it has nothing against. */
  private async beforeClaude(step: PreToolUseHookInput, signal: AbortSignal): Promise<HookJSONOutput> {
    const { tool_name, tool_input, tool_use_id, cwd } = step;
    const decided = (permissionDecision: "allow" | "deny", permissionDecisionReason?: string): HookJSONOutput => ({
      hookSpecificOutput: { hookEventName: "PreToolUse", permissionDecision, ...(permissionDecisionReason ? { permissionDecisionReason } : {}) },
    });
    const { turn } = this;
    if (!turn) return decided("deny", "No turn is running.");
    const request = this.requestFor(tool_name, tool_input as Record<string, unknown>, cwd);
    if (!request) return decided("deny", unknownTool(tool_name));
    const verdict = await unlessStopped(signal, turn.callbacks.authorize({ ...request, provider: { mode: "auto", isUndecided: true } }));
    if (!verdict.allow) {
      if (verdict.interrupt) void this.interrupt();
      return decided("deny", verdict.message);
    }
    const isAllowedAnyway = turn.allowedAnyway.includes(stepKey(step));
    turn.allowedAnyway = [];
    const isOpen = verdict.next === "provider";
    if (isOpen && request.intent.kind === "edit" && request.intent.path) this.before.set(tool_use_id, { path: request.intent.path, text: readOr(request.intent.path) });
    return isOpen && !isAllowedAnyway ? {} : decided("allow");
  }

  /** The person may allow what Claude refused. Claude then tries the same step again. */
  private refusedByClaude: HookCallback = async (input, _, { signal }) => {
    const { turn } = this;
    if (input.hook_event_name !== "PermissionDenied" || !turn?.callbacks.reviewed) return {};
    this.before.delete(input.tool_use_id);
    const request = this.requestFor(input.tool_name, input.tool_input as Record<string, unknown>, input.cwd);
    if (!request) return {};
    const isAllowed = await unlessStopped(signal, turn.callbacks.reviewed({ by: "Claude", intent: request.intent, allow: false, reason: input.reason }), false);
    if (!isAllowed || turn !== this.turn || turn.interrupted) return {};
    turn.allowedAnyway.push(stepKey(input));
    return { hookSpecificOutput: { hookEventName: "PermissionDenied", retry: true } };
  };

  private leftAuto(): void {
    if (this.approvals !== "auto" || !this.turn || this.turn.hasLeftAuto) return;
    this.turn.hasLeftAuto = true;
    this.onProblem?.("Claude left its Auto, so Nod asks you.");
  }

  private requestFor(tool: string, input: Record<string, unknown>, cwd?: string): ToolRequest | undefined {
    const request = toolRequest(tool, input, this.start_!.cwd);
    if (cwd && request?.intent.kind === "shell") request.intent.cwd = cwd;
    return request;
  }

  private async canUseTool(tool: string, input: Record<string, unknown>, id: string, signal: AbortSignal, reason?: string): Promise<PermissionResult> {
    const turn = this.turn;
    if (!turn) return { behavior: "deny", message: "No turn is running." };
    if (tool === "AskUserQuestion") return askQuestions(input, turn.callbacks);
    const request = this.requestFor(tool, input, this.shellFolders.get(id));
    this.shellFolders.delete(id);
    this.before.delete(id);
    if (!request) return { behavior: "deny", message: unknownTool(tool) };
    // Nod's own question brings its reason, and so does Claude's judge. A rule of the organisation has none.
    const needsPerson = reason === undefined;
    const verdict: ProviderVerdict = { decision: "ask", reason: reason ?? "" };
    const provider = reason === REVIEWED ? { mode: "ask" as const, isNodsInAsk: true } : { needsPerson, ...(needsPerson ? {} : { mode: "auto" as const, verdict }) };
    const aborted = new Promise<PermissionResult>((resolve) =>
      signal.addEventListener("abort", () => resolve({ behavior: "deny", message: "The turn was stopped." }), { once: true }),
    );
    const decided = turn.callbacks.authorize({ ...request, provider }).then<PermissionResult>((authorization) =>
      authorization.allow
        ? { behavior: "allow", updatedInput: input }
        : { behavior: "deny", message: authorization.message, interrupt: authorization.interrupt },
    );
    const result = await Promise.race([decided, aborted]);
    if (result.behavior === "deny" && result.interrupt) turn.interrupted = true;
    return result;
  }

  private async consume(q: Query): Promise<void> {
    try {
      for await (const message of q) this.onMessage(message);
      this.ended({ kind: "engineError", message: "Claude Code exited." });
    } catch (error) {
      this.ended(classifyError(error));
    } finally {
      if (this.q === q) {
        this.q = undefined;
        this.inbox = undefined;
      }
    }
  }

  /** Claude Code itself ended. A Stop in the middle of a hook does that, and then the message is not in the conversation. */
  private ended(failure: EngineFailure): void {
    const { turn } = this;
    if (turn?.interrupted && turn.sent && !turn.sent.isBegun) turn.callbacks.notTaken?.(turn.sent.text, false);
    this.finishTurn(turn?.interrupted ? undefined : failure);
  }

  private finishTurn(failure?: EngineFailure): void {
    const turn = this.turn;
    if (!turn) return;
    this.turn = undefined;
    this.stopLimit.over();
    if (turn.next) turn.callbacks.notTaken?.(turn.next, true);
    turn.resolve({ lastMessage: turn.lastMessage, failure: failure ?? turn.failure, interrupted: turn.interrupted });
  }

  private onMessage(message: SDKMessage | Lifecycle): void {
    const turn = this.turn;
    switch (message.type) {
      case "command_lifecycle":
        // A Stop came before Claude Code had begun with it, and no result follows.
        if (turn?.sent && message.state === "cancelled" && message.command_uuid === turn.sent.uuid) {
          turn.callbacks.notTaken?.(turn.sent.text, true);
          this.finishTurn();
        }
        return;
      case "system":
        if (message.subtype === "init") this.model = message.model;
        else if (message.subtype === "status") {
          const { user_message_uuids: asked } = message as { user_message_uuids?: string[] };
          if (turn?.sent && asked?.includes(turn.sent.uuid)) turn.sent.isKept = true;
        } else if (message.subtype === "compact_boundary") {
          this.endMark = undefined;
          turn?.callbacks.compacted();
          if (turn) this.recounting = this.recount(turn);
        }
        else if (message.subtype === "task_started" && message.task_type === "local_agent" && !message.skip_transcript) {
          this.helpers.set(message.task_id, message.tool_use_id ?? "");
          turn?.callbacks.helper({ id: message.task_id, title: message.description, status: "running" });
        } else if (message.subtype === "task_progress" && this.helpers.has(message.task_id)) {
          turn?.callbacks.helper({
            id: message.task_id,
            line: message.summary ?? message.description,
            status: "running",
            durationMs: message.usage.duration_ms,
          });
        } else if (message.subtype === "task_notification" && this.helpers.delete(message.task_id)) {
          turn?.callbacks.helper({
            id: message.task_id,
            status: helperStatus(message.status),
            ...(message.usage ? { durationMs: message.usage.duration_ms } : {}),
          });
        }
        else if (message.subtype === "api_retry" && turn && isSignInRetry(message.error, message.error_status)) {
          // Claude Code retries a rejected key with backoff for minutes; a sign-in problem
          // is the human's to fix, so the turn stops now and says so.
          turn.failure = { kind: "signInExpired", message: KEY_REJECTED };
          void this.interrupt();
        } else if (message.subtype === "api_retry") {
          turn?.callbacks.activity?.(`Anthropic did not answer · trying again (${message.attempt} of ${message.max_retries})`);
        }
        return;
      case "auth_status":
        if (message.error && turn) turn.failure = { kind: "signInExpired", message: message.error };
        return;
      case "stream_event": {
        if (!turn || message.parent_tool_use_id) return;
        if (turn.sent) turn.sent.isBegun = true;
        const event = message.event;
        if (event.type === "message_start") {
          this.streamMessageID = event.message.id;
          turn.callbacks.answeredBy?.(event.message.model);
        }
        // A message begins with a count of one or so, and says how long it became when it is over.
        if (event.type === "message_delta") this.contextTokens = this.promptTokens + event.usage.output_tokens;
        if (event.type === "message_stop") void this.count();
        if (event.type === "content_block_start" && event.content_block.type === "thinking") {
          this.thinkingBlocks += 1;
          turn.callbacks.thinking(`t${this.thinkingBlocks}`, "", false);
          turn.isThinking = true;
        }
        if (event.type === "content_block_delta" && event.delta.type === "thinking_delta") {
          turn.callbacks.thinking(`t${this.thinkingBlocks}`, event.delta.thinking, false);
        }
        if (event.type === "content_block_stop" && turn.isThinking) {
          turn.isThinking = false;
          turn.callbacks.thinking(`t${this.thinkingBlocks}`, "", true);
        }
        if (event.type === "content_block_delta" && event.delta.type === "text_delta") {
          const id = this.streamMessageID;
          turn.textByMessage.set(id, (turn.textByMessage.get(id) ?? "") + event.delta.text);
          turn.callbacks.text(id, event.delta.text, false);
        }
        return;
      }
      case "assistant": {
        if (!turn) return;
        if (message.parent_tool_use_id) {
          const helper = [...this.helpers].find(([, call]) => call === message.parent_tool_use_id)?.[0];
          const report = message.message.content.flatMap((block) => (block.type === "tool_use" && block.name === REPORT_TOOL ? [String((block.input as { message?: unknown }).message ?? "")] : []));
          const said = [textOf(message.message.content), ...report].filter(Boolean).join("\n\n");
          if (helper && said.trim()) turn.callbacks.helperText(helper, said);
          void this.count();
          return;
        }
        const failure = assistantFailure(message.error, textOf(message.message.content));
        if (failure) {
          // Its text is Claude Code speaking of the failure, not an answer.
          turn.failure ??= failure;
          return;
        }
        this.endMark = message.uuid;
        // Claude Code also speaks for itself, for one after a command of its own.
        if (message.message.model !== "<synthetic>") turn.callbacks.answeredBy?.(message.message.model);
        const id = message.message.id;
        for (const block of message.message.content) {
          if (block.type === "text") {
            if (!turn.textByMessage.has(id) && block.text) turn.callbacks.text(id, block.text, false);
            turn.textByMessage.set(id, block.text);
            turn.callbacks.text(id, "", true);
            if (block.text.trim()) turn.lastMessage = block.text;
          } else if (block.type === "tool_use") {
            this.toolNames.set(block.id, block.name);
            this.hasWorked = true;
            turn.callbacks.toolCall(block.id, block.name, block.input);
          }
        }
        const { input_tokens, output_tokens, cache_read_input_tokens, cache_creation_input_tokens } = message.message.usage;
        this.promptTokens = input_tokens + (cache_read_input_tokens ?? 0) + (cache_creation_input_tokens ?? 0);
        this.contextTokens = this.promptTokens + output_tokens;
        return;
      }
      case "user": {
        if (!turn || message.parent_tool_use_id) return;
        const content = message.message.content;
        if (!Array.isArray(content)) return;
        if (message.uuid && content.some((block) => typeof block === "object" && block?.type === "tool_result")) this.endMark = message.uuid;
        for (const block of content) {
          if (typeof block !== "object" || block === null || block.type !== "tool_result") continue;
          const output = toolResultText(block.content);
          const tool = this.toolNames.get(block.tool_use_id) ?? "";
          const isError = block.is_error === true;
          turn.callbacks.toolResult(block.tool_use_id, isError ? "error" : "ok", summarizeResult(tool, output, isError), output);
        }
        return;
      }
      case "result": {
        // Helpers may run on a smaller model, and are in this list as well.
        this.contextWindow = message.modelUsage?.[this.model]?.contextWindow || this.contextWindow || DEFAULT_CONTEXT_WINDOW;
        this.takeTotals(totalsOf(message.total_cost_usd, message.modelUsage));
        turn?.callbacks.usage(this.usageReport());
        if (turn && message.subtype !== "success" && !turn.interrupted) {
          turn.failure ??= resultFailure(message.subtype, message.errors, message.terminal_reason);
        }
        if (turn && message.terminal_reason === "prompt_too_long") {
          turn.failure = { kind: "contextFull", message: "The conversation no longer fits the model's context window." };
        }
        if (turn?.next && !turn.interrupted && !turn.failure) {
          const { next } = turn;
          turn.next = undefined;
          turn.allowedAnyway = [];
          this.push(turn, next);
          return;
        }
        // Stopped in the middle of a hook, Claude Code ends itself, and would take the next message with it.
        if (turn?.interrupted && message.subtype !== "success" && !message.terminal_reason) return void this.q?.close();
        // A Stop before the message was asked about drops it from the conversation.
        if (turn?.interrupted && turn.sent && !turn.sent.isBegun && !turn.sent.isKept) turn.callbacks.notTaken?.(turn.sent.text, true);
        this.finishTurn();
        return;
      }
    }
  }

  /**
   * What a resumed conversation cost before belongs to an earlier session. The message waits for the
   * answer only so long, but a late one still counts: it was asked for before anything was sent.
   */
  private async readTotalsAtOpen(q: Query): Promise<void> {
    const answer = askTotals(q).then((totals) => {
      if (this.q !== q || !totals) return;
      if (!this.totalsAtOpen || totals.cost < this.totalsAtOpen.cost) this.totalsAtOpen = totals;
      this.takeTotals(totals);
    });
    await this.within(answer);
  }

  private async within<T>(answer: Promise<T>): Promise<T | undefined> {
    let timer: Timer | undefined;
    const late = new Promise<undefined>((resolve) => (timer = setTimeout(resolve, this.options.mostWaitMs ?? MOST_WAIT_MS)));
    return Promise.race([answer, late]).finally(() => clearTimeout(timer));
  }

  /** Asks Claude Code what was spent, helpers and compacting included, so that the cap holds in the middle of a turn. */
  private async count(): Promise<void> {
    this.countsAgain = true;
    if (this.isCounting) return;
    this.isCounting = true;
    while (this.countsAgain && this.q) {
      this.countsAgain = false;
      const q: Query = this.q;
      const totals = await this.within(askTotals(q));
      if (this.q !== q || !totals) continue;
      this.takeTotals(totals);
      this.turn?.callbacks.usage(this.usageReport());
    }
    this.isCounting = false;
  }

  private takeTotals(totals: Spent): void {
    // A result after a crash can hold nothing, and an answer can come after a newer one.
    if (totals.cost >= this.totals.cost && totals.input >= this.totals.input) this.totals = totals;
    // Better to miss one step than to take everything the chat ever cost for new.
    this.totalsAtOpen ??= totals;
  }

  private spent(): Spent {
    return combine(this.spentBefore, combine(this.totals, this.totalsAtOpen ?? this.totals, -1));
  }

  private settle(): void {
    this.spentBefore = this.spent();
    this.totals = this.totalsAtOpen = NOTHING;
  }

  private usageReport() {
    const { input, output, cost } = this.spent();
    if (this.contextWindow) this.contextUsed = Math.min(1, this.contextTokens / this.contextWindow);
    return { inputTokens: input, outputTokens: output, costUSD: cost, contextUsed: this.contextUsed, contextWindow: this.contextWindow };
  }
}

function totalsOf(cost: number, models: Record<string, ModelUsage> = {}): Spent {
  return Object.values(models).reduce(
    (sum, m) => combine(sum, { input: m.inputTokens + m.cacheReadInputTokens + m.cacheCreationInputTokens, output: m.outputTokens, cost: 0 }),
    { ...NOTHING, cost },
  );
}

async function askTotals(q: Query): Promise<Spent | undefined> {
  try {
    const { session } = await q.usage_EXPERIMENTAL_MAY_CHANGE_DO_NOT_RELY_ON_THIS_API_YET({ skipBehaviors: true });
    return totalsOf(session.total_cost_usd, session.model_usage);
  } catch {
    return undefined;
  }
}

function helperStatus(status: "completed" | "failed" | "stopped"): HelperUpdate["status"] {
  return status === "completed" ? "done" : status;
}

/** Claude Code takes the answers back inside the question's own input, by the question's words. */
async function askQuestions(input: Record<string, unknown>, callbacks: TurnCallbacks): Promise<PermissionResult> {
  const asked = (Array.isArray(input.questions) ? input.questions : []) as {
    question?: string;
    multiSelect?: boolean;
    options?: { label?: string; description?: string }[];
  }[];
  const questions = asked.map(
    (q, index): NodQuestion => ({
      id: String(index + 1),
      text: q.question ?? "",
      multiple: q.multiSelect === true,
      options: (q.options ?? []).flatMap((o) => (o.label ? [{ label: o.label, ...(o.description ? { detail: o.description } : {}) }] : [])),
    }),
  );
  const reply = await callbacks.askQuestions(questions);
  if (!reply.answers) return { behavior: "deny", message: reply.message };
  const answers = Object.fromEntries(
    reply.answers.map((a) => [questions.find((q) => q.id === a.questionID)?.text ?? a.questionID, a.choices.join(", ")]),
  );
  return { behavior: "allow", updatedInput: { ...input, answers } };
}

function userMessage(text: string, attachments: NodAttachment[], cwd: string): SDKUserMessage {
  const content: Array<Record<string, unknown>> = [];
  const notes: string[] = [];
  for (const attachment of attachments) {
    const path = isAbsolute(attachment.reference) ? attachment.reference : resolve(cwd, attachment.reference);
    if (attachment.kind === "image" && existsSync(path)) {
      const media = { ".png": "image/png", ".jpg": "image/jpeg", ".jpeg": "image/jpeg", ".gif": "image/gif", ".webp": "image/webp" }[
        extname(path).toLowerCase()
      ];
      if (media) {
        content.push({ type: "image", source: { type: "base64", media_type: media, data: readFileSync(path).toString("base64") } });
        continue;
      }
    }
    if (attachment.kind === "loopTranscript") notes.push(`Attached: the transcript of loop ${attachment.label ?? attachment.reference} (${attachment.reference}).`);
    else notes.push(`Attached file: ${path}`);
  }
  content.push({ type: "text", text: notes.length > 0 ? `${notes.join("\n")}\n\n${text}` : text });
  return {
    type: "user",
    message: { role: "user", content: content.length === 1 ? (content[0]!.text as string) : (content as never) },
    parent_tool_use_id: null,
  };
}

function unlessStopped(signal: AbortSignal, answer: Promise<Authorization>): Promise<Authorization>;
function unlessStopped<T>(signal: AbortSignal, answer: Promise<T>, stopped: T): Promise<T>;
function unlessStopped(signal: AbortSignal, answer: Promise<unknown>, stopped: unknown = { allow: false, message: "The turn was stopped." }): Promise<unknown> {
  if (signal.aborted) return Promise.resolve(stopped);
  return Promise.race([answer, new Promise((resolve) => signal.addEventListener("abort", () => resolve(stopped), { once: true }))]);
}

/** Maps a Claude Code tool call onto the gate's vocabulary, computing an edit's result for staging. */
export function toolRequest(tool: string, input: Record<string, unknown>, cwd: string): ToolRequest | undefined {
  const str = (key: string) => (typeof input[key] === "string" ? (input[key] as string) : "");
  const path = (key: string) => {
    const value = str(key);
    return value ? (isAbsolute(value) ? value : resolve(cwd, value)) : "";
  };
  switch (tool) {
    case "Bash":
      return { intent: { kind: "shell", command: str("command") } };
    case "WebFetch":
      return { intent: { kind: "fetch", url: str("url") } };
    case "WebSearch":
      return { intent: { kind: "fetch", url: `search: ${str("query")}` } };
    case "Write": {
      const file = path("file_path");
      return { intent: { kind: "edit", path: file }, edit: { path: file, after: str("content") } };
    }
    case "Edit":
    case "MultiEdit": {
      const file = path("file_path");
      const edits =
        tool === "Edit"
          ? [{ old_string: str("old_string"), new_string: str("new_string"), replace_all: input.replace_all === true }]
          : ((input.edits as { old_string: string; new_string: string; replace_all?: boolean }[]) ?? []);
      const before = existsSync(file) ? readFileSync(file, "utf8") : "";
      const after = applyEdits(before, edits);
      return { intent: { kind: "edit", path: file }, ...(after === undefined ? {} : { edit: { path: file, after } }) };
    }
    case "NotebookEdit":
      return { intent: { kind: "edit", path: path("notebook_path") } };
  }
  if (RESOURCE_TOOLS.includes(tool)) return { intent: { kind: "mcp", server: str("server") || "every server", tool: "resources" } };
  if (tool.startsWith("mcp__")) {
    const [, server = "", name = ""] = tool.split("__");
    return { intent: { kind: "mcp", server, tool: name } };
  }
  return FREE_TOOLS.has(tool) || HELPER_TOOLS.has(tool) ? { intent: { kind: "read" } } : undefined;
}

/** Claude Code's Edit semantics; undefined when the tool itself would refuse the edit. */
export function applyEdits(text: string, edits: { old_string: string; new_string: string; replace_all?: boolean }[]): string | undefined {
  let result = text;
  for (const edit of edits) {
    if (edit.old_string === "") {
      if (result !== "") return undefined;
      result = edit.new_string;
      continue;
    }
    const count = result.split(edit.old_string).length - 1;
    if (count === 0 || (count > 1 && !edit.replace_all)) return undefined;
    result = edit.replace_all
      ? result.split(edit.old_string).join(edit.new_string)
      : result.replace(edit.old_string, () => edit.new_string);
  }
  return result;
}

function textOf(content: unknown): string {
  if (!Array.isArray(content)) return "";
  return content
    .filter((b): b is { type: "text"; text: string } => b?.type === "text")
    .map((b) => b.text)
    .join("");
}

function toolResultText(content: unknown): string {
  if (typeof content === "string") return content;
  if (Array.isArray(content)) return textOf(content);
  return "";
}

function assistantFailure(error: string | undefined, said = ""): EngineFailure | undefined {
  switch (error) {
    case undefined:
      return undefined;
    case "authentication_failed":
    case "oauth_org_not_allowed":
    case "verification_required":
    case "cloud_credential_error":
      return { kind: "signInExpired", message: KEY_REJECTED };
    case "max_output_tokens":
      return undefined;
    default:
      return { kind: "engineError", message: said.trim() || `Claude reported ${error.replace(/_/g, " ")}.` };
  }
}

export function isSignInRetry(error: string | undefined, status: number | null): boolean {
  return status === 401 || status === 403 || assistantFailure(error)?.kind === "signInExpired";
}

function resultFailure(subtype: string, errors: string[], terminal?: string): EngineFailure {
  if (subtype === "error_max_budget_usd") return { kind: "spendCap", message: "The Claude budget for this session ran out." };
  const detail = errors.filter(Boolean).join("; ");
  return { kind: "engineError", message: detail || `Claude stopped: ${terminal ?? subtype}` };
}

function classifyError(error: unknown): EngineFailure {
  const message = error instanceof Error ? error.message : String(error);
  if (/native binary not found/i.test(message)) {
    return { kind: "engineError", message: "Claude Code is missing from this copy of GraphCode. Install GraphCode again." };
  }
  if (/auth|login|api key|401|403/i.test(message)) return { kind: "signInExpired", message };
  return { kind: "engineError", message };
}
