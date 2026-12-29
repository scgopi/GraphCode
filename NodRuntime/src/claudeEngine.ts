import { randomUUID } from "node:crypto";
import { existsSync, readFileSync } from "node:fs";
import { extname, isAbsolute, resolve } from "node:path";
import {
  query,
  type HookCallback,
  type ModelUsage,
  type Options,
  type PermissionResult,
  type Query,
  type SDKMessage,
  type SDKUserMessage,
} from "@anthropic-ai/claude-agent-sdk";
import { claudeEnvironment } from "./credentials";
import type { Engine, EngineFailure, EngineSession, EngineStart, HelperUpdate, ToolRequest, TurnCallbacks, TurnResult } from "./engine";
import { claudeMcpServers } from "./mcpServers";
import { projectWords } from "./projectWords";
import { efforts, type NodAttachment, type NodEffort, type NodQuestion } from "./protocol";
import { summarizeResult } from "./tools";

/** Tools that only look, or only keep the agent's own notes. Every other one is asked about. */
const FREE_TOOLS = new Set([
  "Read", "Glob", "Grep", "AskUserQuestion", "TodoWrite", "TaskCreate", "TaskGet", "TaskList", "TaskUpdate", "TaskOutput", "TaskStop", "ToolSearch",
]);
const RESOURCE_TOOLS = ["ListMcpResourcesTool", "ReadMcpResourceTool"];
const ASKED_TOOLS = ["Bash", "Edit", "Write", "NotebookEdit", "WebFetch", "WebSearch", ...RESOURCE_TOOLS];
const HELPER_TOOLS = new Set(["Agent", "Task"]);

const DEFAULT_CONTEXT_WINDOW = 200_000;
/** What a token costs beside a plain input token, near enough the same for every Claude model. */
const WEIGHT = { input: 1, cacheWrite: 1.25, cacheRead: 0.1, output: 5 };

/** Dollars for an input token until Claude Code has reported a real cost; rather too much than too little. */
function firstPrice(model: string): number {
  const perMillion = /haiku/.test(model) ? 1 : /sonnet/.test(model) ? 3 : /opus/.test(model) ? 5 : 10;
  return perMillion / 1_000_000;
}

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

const isNotFound = ({ failure, interrupted }: TurnResult) => !interrupted && failure !== undefined && NOT_FOUND.test(failure.message);

interface ActiveTurn {
  callbacks: TurnCallbacks;
  lastMessage: string;
  textByMessage: Map<string, string>;
  failure?: EngineFailure;
  interrupted: boolean;
  isThinking?: boolean;
  resolve: (result: TurnResult) => void;
}

export interface ClaudeEngineOptions {
  /** From Nod's Keychain entry; without one every turn fails with `signInExpired`. */
  apiKey?: string;
  /** Claude Code's config directory, Nod's own rather than `~/.claude`. */
  configDir: string;
  /** Where requests go instead of Anthropic; only tests set it. */
  baseURL?: string;
  /** Claude Code to run; the SDK's bundled build when absent. */
  executable?: string;
  /** The SDK's `query`; tests pass a fake to see the options a session opens with. */
  query?: typeof query;
}

const EMPTY = "empty";
const COPY = "copy:";
const NOT_FOUND = /No conversation found with session ID/;
const GONE = "Claude Code no longer has this conversation, so Nod can not go on with it. What was said is still here to read. Open a new chat to go on.";
const isEntry = (mark: string) => mark !== EMPTY && !mark.startsWith(COPY);

const TITLE = "GraphCode Nod";
const NO_KEY = "Nod needs an Anthropic API key. Add one in Settings › Agents › Nod.";
const KEY_REJECTED = "The Anthropic API key was rejected. Update it in Settings › Agents › Nod.";

/**
 * The Claude Agent SDK engine: one long-lived streaming-input query per session, so
 * turns share a Claude Code process. Every gated tool is forced through `canUseTool` by
 * a PreToolUse "ask", which is what makes Nod's gate authoritative over the human's own
 * Claude Code allow rules; steering rides the PostToolUse hook's `additionalContext`.
 */
export class ClaudeEngine implements Engine {
  readonly kind = "claude" as const;
  readonly canFork = true;
  readonly keepsInstructions = true;
  readonly reportsHelpers = true;
  private q?: Query;
  private inbox?: Inbox<SDKUserMessage>;
  private start_?: EngineStart;
  private conversationID = "";
  private model = "";
  private turn?: ActiveTurn;
  /** The output tokens counted so far, by message. */
  private countedOutput = new Map<string, number>();
  private tokens = { input: 0, output: 0 };
  /** Dollars this session spent, as far as Claude Code has reported them. */
  private spent = 0;
  /** Weighted tokens used since that report, and what one costs. */
  private unreported = 0;
  private price?: number;
  /** Claude Code's own total, which goes on across its processes for some resumed conversations and not for others. */
  private reported?: number;
  private contextWindow = DEFAULT_CONTEXT_WINDOW;
  private contextTokens = 0;
  private toolNames = new Map<string, string>();
  private consumer?: Promise<void>;
  private effort?: NodEffort;
  private words = "";
  /** Where the shell stood when a tool was about to run, by the tool's use. */
  private shellFolders = new Map<string, string>();
  /** The helpers at work, each with the tool call that started it. */
  private helpers = new Map<string, string>();
  private thinkingBlocks = 0;
  /** Stream deltas carry no message id; the message_start before them does. */
  private streamMessageID = "";
  mark?: string;
  /** The newest entry this conversation could be resumed at; see `opening`. */
  endMark?: string;

  constructor(private readonly options: ClaudeEngineOptions) {}

  async start(start: EngineStart): Promise<EngineSession> {
    this.start_ = start;
    this.conversationID = start.resume ?? randomUUID();
    this.model = start.model ?? "sonnet";
    this.effort = start.effort;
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
    await this.close();
    if (mark === EMPTY || mark.startsWith(COPY)) this.conversationID = randomUUID();
    this.endMark = mark;
    this.spent = 0;
    this.unreported = 0;
    if (this.options.apiKey) this.open(this.opening(mark));
    return { conversationID: this.conversationID, model: this.model };
  }

  async restart(): Promise<EngineSession> {
    this.contextTokens = 0;
    return this.rewind(EMPTY);
  }

  private environment() {
    return claudeEnvironment(this.options.apiKey ?? "", this.options.configDir, process.env, this.options.baseURL);
  }

  private open(conversation: Partial<Options>): void {
    const start = this.start_!;
    // What an earlier process used and never reported stays counted.
    this.spent = this.cost();
    this.unreported = 0;
    this.reported = conversation.resume ? undefined : 0;
    this.words = projectWords(start.cwd);
    this.inbox = new Inbox();
    const options: Options = {
      cwd: start.cwd,
      model: this.model,
      ...conversation,
      permissionMode: "default",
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
      systemPrompt: { type: "preset", preset: "claude_code", append: [start.systemAppend, this.words].filter(Boolean).join("\n\n") },
      // Only what Nod mounts: the project's .mcp.json minus disabledMCPServers, read by the runtime.
      mcpServers: start.mcp ? claudeMcpServers(start.mcp) : {},
      strictMcpConfig: true,
      canUseTool: (tool, input, { signal, toolUseID }) => this.canUseTool(tool, input, toolUseID, signal),
      hooks: {
        PreToolUse: [{ hooks: [this.preToolUse] }],
        PostToolUse: [{ hooks: [this.postToolUse] }],
      },
      env: this.environment(),
      ...(this.options.executable ? { pathToClaudeCodeExecutable: this.options.executable } : {}),
      stderr: () => {},
    };
    this.q = (this.options.query ?? query)({ prompt: this.inbox, options });
    this.consumer = this.consume(this.q);
  }

  async runTurn(text: string, attachments: NodAttachment[], callbacks: TurnCallbacks): Promise<TurnResult> {
    if (!this.options.apiKey) return { lastMessage: "", failure: { kind: "signInExpired", message: NO_KEY } };
    // A conversation nobody has written in yet does not exist, and cannot be resumed.
    if (!this.q) this.open(this.endMark && !isEntry(this.endMark) ? this.opening(this.endMark) : { resume: this.conversationID });
    this.mark = this.endMark;
    const result = await this.oneTurn(text, attachments, callbacks);
    if (!isNotFound(result)) return result;
    const { isUnanswered, beginning = EMPTY } = this.start_!;
    const gone: TurnResult = { ...result, failure: { kind: "engineError", message: GONE } };
    if (!isUnanswered?.()) return gone;
    // Claude Code keeps no conversation before its first message, so it is opened the way it began.
    await this.close();
    this.endMark = isEntry(beginning) ? EMPTY : beginning;
    this.mark = this.endMark;
    this.open(this.opening(this.endMark));
    const again = await this.oneTurn(text, attachments, callbacks);
    return isNotFound(again) ? gone : again;
  }

  private oneTurn(text: string, attachments: NodAttachment[], callbacks: TurnCallbacks): Promise<TurnResult> {
    return new Promise<TurnResult>((resolve) => {
      this.turn = { callbacks, lastMessage: "", textByMessage: new Map(), interrupted: false, resolve };
      this.inbox!.push(userMessage(text, attachments, this.start_!.cwd));
    });
  }

  async interrupt(): Promise<void> {
    if (!this.turn) return;
    this.turn.interrupted = true;
    await this.q?.interrupt().catch(() => {});
  }

  async setModel(model: string): Promise<void> {
    if (model !== this.model) {
      this.spent = this.cost();
      this.unreported = 0;
      this.price = undefined;
    }
    this.model = model;
    await this.q?.setModel(model);
  }

  async efforts(): Promise<NodEffort[]> {
    const models = (await this.q?.supportedModels().catch(() => [])) ?? [];
    const model = models.find((m) => m.value === this.model) ?? models.find((m) => m.resolvedModel === this.model);
    return efforts.filter((effort) => model?.supportedEffortLevels?.includes(effort));
  }

  async setEffort(effort: NodEffort): Promise<void> {
    this.effort = effort;
    await this.q?.applyFlagSettings({ effortLevel: effort });
  }

  async stopHelpers(): Promise<void> {
    await Promise.all([...this.helpers.keys()].map((id) => this.q?.stopTask(id).catch(() => {})));
  }

  compact(callbacks: TurnCallbacks): Promise<TurnResult> {
    return this.runTurn("/compact", [], callbacks);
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
        this.spent += message.total_cost_usd;
        if (message.subtype === "success" && message.result) text = message.result;
        else if (message.subtype !== "success") throw new Error(message.errors.join("; ") || message.subtype);
      }
    }
    return text;
  }

  async close(): Promise<void> {
    this.inbox?.end();
    this.q?.close();
    await this.consumer?.catch(() => {});
  }

  private preToolUse: HookCallback = async (input) => {
    if (input.hook_event_name !== "PreToolUse") return {};
    if (HELPER_TOOLS.has(input.tool_name)) {
      // One left in the background would answer after the turn, when nobody listens any more.
      // A worktree or looser rules of its own are nothing a helper may take unasked.
      const { isolation: _, mode: __, ...asked } = input.tool_input as Record<string, unknown>;
      const prompt = [asked.prompt, this.words].filter(Boolean).join("\n\n");
      const updatedInput = { ...asked, prompt, run_in_background: false };
      return { hookSpecificOutput: { hookEventName: "PreToolUse", permissionDecision: "allow", updatedInput } };
    }
    if (FREE_TOOLS.has(input.tool_name)) return {};
    if (input.cwd) this.shellFolders.set(input.tool_use_id, input.cwd);
    return {
      hookSpecificOutput: {
        hookEventName: "PreToolUse",
        permissionDecision: "ask",
        permissionDecisionReason: "GraphCode Nod reviews this tool call",
      },
    };
  };

  private postToolUse: HookCallback = async (input) => {
    if (input.hook_event_name !== "PostToolUse") return {};
    const steer = this.turn?.callbacks.takeSteer();
    return steer ? { hookSpecificOutput: { hookEventName: "PostToolUse", additionalContext: steer } } : {};
  };

  private async canUseTool(tool: string, input: Record<string, unknown>, id: string, signal: AbortSignal): Promise<PermissionResult> {
    const turn = this.turn;
    if (!turn) return { behavior: "deny", message: "No turn is running." };
    if (tool === "AskUserQuestion") return askQuestions(input, turn.callbacks);
    const request = toolRequest(tool, input, this.start_!.cwd);
    const cwd = this.shellFolders.get(id);
    this.shellFolders.delete(id);
    if (cwd !== undefined && request?.intent.kind === "shell") request.intent.cwd = cwd;
    if (!request) return { behavior: "deny", message: `Nod does not know the tool ${tool}, so it was not run.` };
    const aborted = new Promise<PermissionResult>((resolve) =>
      signal.addEventListener("abort", () => resolve({ behavior: "deny", message: "The turn was stopped." }), { once: true }),
    );
    const decided = turn.callbacks.authorize(request).then<PermissionResult>((authorization) =>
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
      this.finishTurn({ kind: "engineError", message: "Claude Code exited." });
    } catch (error) {
      this.finishTurn(classifyError(error));
    } finally {
      if (this.q === q) {
        this.q = undefined;
        this.inbox = undefined;
      }
    }
  }

  private finishTurn(failure?: EngineFailure): void {
    const turn = this.turn;
    if (!turn) return;
    this.turn = undefined;
    turn.resolve({ lastMessage: turn.lastMessage, failure: failure ?? turn.failure, interrupted: turn.interrupted });
  }

  private onMessage(message: SDKMessage): void {
    const turn = this.turn;
    switch (message.type) {
      case "system":
        if (message.subtype === "init") this.model = message.model;
        else if (message.subtype === "compact_boundary") {
          this.endMark = undefined;
          turn?.callbacks.compacted();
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
        const event = message.event;
        if (event.type === "message_start") this.streamMessageID = event.message.id;
        if (event.type === "message_delta") this.recordOutput(this.streamMessageID, event.usage.output_tokens, true);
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
          const said = textOf(message.message.content);
          if (helper && said.trim()) turn.callbacks.helperText(helper, said);
          this.recordUsage(message.message.id, message.message.usage, false);
          return;
        }
        const failure = assistantFailure(message.error, textOf(message.message.content));
        if (failure) {
          // Its text is Claude Code speaking of the failure, not an answer.
          turn.failure ??= failure;
          return;
        }
        this.endMark = message.uuid;
        const id = message.message.id;
        for (const block of message.message.content) {
          if (block.type === "text") {
            if (!turn.textByMessage.has(id) && block.text) turn.callbacks.text(id, block.text, false);
            turn.textByMessage.set(id, block.text);
            turn.callbacks.text(id, "", true);
            if (block.text.trim()) turn.lastMessage = block.text;
          } else if (block.type === "tool_use") {
            this.toolNames.set(block.id, block.name);
            turn.callbacks.toolCall(block.id, block.name, block.input);
          }
        }
        this.recordUsage(id, message.message.usage, true);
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
        for (const usage of Object.values(message.modelUsage ?? {})) {
          if (usage.contextWindow > 0) this.contextWindow = usage.contextWindow;
        }
        this.settleCost(message.total_cost_usd, message.modelUsage ?? {});
        turn?.callbacks.usage(this.usageReport());
        if (turn && message.subtype !== "success" && !turn.interrupted) {
          turn.failure ??= resultFailure(message.subtype, message.errors, message.terminal_reason);
        }
        if (turn && message.terminal_reason === "prompt_too_long") {
          turn.failure = { kind: "contextFull", message: "The conversation no longer fits the model's context window." };
        }
        this.finishTurn();
        return;
      }
    }
  }

  private recordUsage(messageID: string, usage: unknown, isOwn: boolean): void {
    // Claude Code repeats a message's usage on every content block; count each message once.
    if (!usage || this.countedOutput.has(messageID)) return;
    const u = usage as Record<string, number | undefined>;
    const [input, cacheRead, cacheWrite] = [u.input_tokens ?? 0, u.cache_read_input_tokens ?? 0, u.cache_creation_input_tokens ?? 0];
    const prompt = input + cacheRead + cacheWrite;
    this.tokens.input += prompt;
    this.unreported += weigh({ input, cacheRead, cacheWrite, output: 0 });
    if (isOwn) this.contextTokens = prompt;
    this.countedOutput.set(messageID, 0);
    this.recordOutput(messageID, u.output_tokens ?? 0, isOwn);
  }

  /** A message begins with a count of one or so, and says how long it became when it is over. */
  private recordOutput(messageID: string, output: number, isOwn: boolean): void {
    const counted = this.countedOutput.get(messageID);
    if (counted === undefined) return;
    const more = Math.max(0, output - counted);
    this.countedOutput.set(messageID, counted + more);
    this.tokens.output += more;
    this.unreported += more * WEIGHT.output;
    if (isOwn) this.contextTokens += more;
    this.turn?.callbacks.usage(this.usageReport());
  }

  private cost(): number {
    return this.spent + this.unreported * (this.price ?? firstPrice(this.model));
  }

  /** Puts what Claude Code reports in the place of what was estimated since its last report. */
  private settleCost(total: number, models: Record<string, ModelUsage>): void {
    let since = total - (this.reported ?? 0);
    if (this.reported === undefined) {
      // The first report of a resumed conversation may hold what it cost before; only our part of it counts.
      const all = Object.values(models).reduce(
        (sum, m) => sum + weigh({ input: m.inputTokens, cacheRead: m.cacheReadInputTokens, cacheWrite: m.cacheCreationInputTokens, output: m.outputTokens }),
        0,
      );
      if (all > this.unreported) since = (total * this.unreported) / all;
    }
    this.reported = total;
    if (since <= 0) return;
    this.spent += since;
    if (this.unreported > 0) this.price = since / this.unreported;
    this.unreported = 0;
  }

  private usageReport() {
    return {
      inputTokens: this.tokens.input,
      outputTokens: this.tokens.output,
      costUSD: this.cost(),
      contextUsed: Math.min(1, this.contextTokens / this.contextWindow),
    };
  }
}

function weigh(tokens: Record<keyof typeof WEIGHT, number>): number {
  return tokens.input * WEIGHT.input + tokens.cacheWrite * WEIGHT.cacheWrite + tokens.cacheRead * WEIGHT.cacheRead + tokens.output * WEIGHT.output;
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
