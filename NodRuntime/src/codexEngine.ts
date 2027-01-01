import { existsSync } from "node:fs";
import { basename, isAbsolute, resolve } from "node:path";
import { commandIntent, readOr, shownCommand, unwrap } from "./codexApprovals";
import { approvalsOf, deniedEvent, isAsking, madeBy, reviewOf } from "./codexAuto";
import { nodCodexHome, prepareCodexHome, type CodexSignIn } from "./codexHome";
import { PlanSignIn } from "./codexPlan";
import { LEFT_TO_YOU, type Approvals, type Authorization, type EngineFailure, type EngineSession, type EngineStart, type FileEdit, type ModelListing, type ProviderReview, type QuestionReply, type TurnCallbacks, type TurnResult } from "./engine";
import { EngineStop, InstalledEngine, programs, type InstalledEngineOptions } from "./installedEngine";
import { serverName } from "./mcp";
import { serveGraphcodeTools, type McpEndpoint } from "./mcpHttp";
import type { ProjectMcpServer } from "./mcpServers";
import { editsOf, type CodexChange } from "./patch";
import { namesOf, realPath } from "./permissions";
import { stopProcessesSince } from "./processes";
import { codexWordsWithout } from "./projectWords";
import { efforts, type NodAttachment, type NodEffort, type NodQuestion } from "./protocol";
import { RpcChild, RpcError } from "./rpc";
import { temporaryEnvironment } from "./temporaryFolder";
import { conversationOf } from "./codexFiles";
import { summarizeResult } from "./tools";

type Params = Record<string, any>;

interface Turn {
  callbacks: TurnCallbacks;
  /** What runs it. */
  model?: string;
  id?: string;
  lastMessage: string;
  isInterrupted: boolean;
  failure?: EngineFailure;
  /** Answer and thinking items that already streamed. */
  streamed: Set<string>;
  steps: Map<string, string>;
  /** When the first command was approved, which is when Codex may have started one. */
  commandsSince?: number;
  /** What Codex was told for this turn. A change counts from its next one. */
  approvals: Approvals;
  /** Stopped only to go on in Ask. */
  isRenewed: boolean;
  /** The end of what the stopped part had started. */
  stopping?: Promise<void>;
  /** What the person still has to say to a step that Codex refused. */
  refusals: Promise<boolean>[];
  /** Refused commands the person allowed, with how often Codex's reviewer refused each again. While there is one, Nod is asked and not the reviewer. */
  allowed: Map<string, number>;
  /** Refused commands the person has not answered yet. Codex may try one again meanwhile. */
  waiting: Map<string, Promise<unknown>>;
  /** What the person allowed, for the next part of this turn. It is gone when the turn is. */
  notes: string[];
  isCompacting: boolean;
  sleeping: boolean;
  /** Codex has ended its part, and the next begins with the answer. */
  waitsForAnswer: boolean;
  resolve(result: TurnResult): void;
}

/** Marks the place before the first message, where there is no turn to name. */
const BEGINNING = "beginning";

const NOTES = `[graphcode] How commands and edits work here:
- Commands run in a sandbox that cannot use the network. Unless approvals are reviewed automatically, it cannot write files either. For a command that has to do what the sandbox forbids, set sandbox_permissions to "require_escalated" from the start. A command that hides a failure (for example with "|| true") would otherwise do nothing and look as if it had worked.
- When approvals are reviewed automatically, commands can write in the project and in this chat's own temporary folder, which TMPDIR names. They cannot write in /tmp.
- The human approves commands and reviews edits, or has Codex's own reviewer do it. When the human was asked, a message says so. Change files with apply_patch, never with a shell command, so that they see the change.
- When a command or an edit is declined, the reason follows as a message. An edit may have been accepted in part: read the file again before you go on.`;

export interface CodexOptions extends InstalledEngineOptions {
  home?: string;
  signIn?: CodexSignIn;
  /** More arguments for the program. Tests point it at a model of their own. */
  args?: string[];
}

const levelsOf = ({ supportedReasoningEfforts }: Params) => {
  const offered = new Set((supportedReasoningEfforts ?? []).map(({ reasoningEffort }: Params) => reasoningEffort));
  return efforts.filter((effort) => offered.has(effort));
};

export class CodexEngine extends InstalledEngine {
  readonly kind = "codex";
  readonly picksModel = true;
  readonly canFork = true;
  readonly keepsInstructions = true;
  readonly decidesAlone = true;
  private tools?: McpEndpoint;
  private servers = new Map<string, string>();
  private threadID = "";
  private isEmpty = true;
  private active?: Turn;
  private items = new Map<string, Params>();
  private begunInAuto = new Set<string>();
  private approved = new Map<string, string | FileEdit[]>();
  private asked = new Map<string, (method: string, params: Params) => void>();
  private listing?: Params[];
  private counted = new Map<string, { input: number; output: number }>();
  private used = { input: 0, output: 0 };
  /** Words for the agent that no running turn took. */
  private unsent: string[] = [];
  /** Those of them that Codex did not answer for, so it may have them. */
  private readonly unsure = new Set<string>();
  private steering: Promise<void> = Promise.resolve();
  /** Asked while Codex goes on, and not answered yet. Nod's turn is not over before they are. */
  private readonly questions = new Set<Promise<void>>();
  private plans = 0;
  private toldProblem?: string;
  private temporaryFolder?: string;
  /** The model the agent was last told it is. Missing after an opening or a compaction, which may have lost it. */
  private toldModel?: string;
  /** What Codex last said the conversation runs on. */
  private threadModel?: string;
  private approvals: Approvals = "ask";
  /** What the person was asked about and allowed, until the agent hears of it. */
  private answered: string[] = [];
  private readonly signIn: CodexSignIn;

  constructor(protected override readonly options: CodexOptions = {}) {
    super(options);
    this.signIn = options.signIn ?? new PlanSignIn();
    this.signIn.onLost = (failure) => this.accessLost(failure);
  }

  // MARK: Opening

  protected async open(start: EngineStart): Promise<EngineSession> {
    this.rpc = await this.connect(start.cwd);
    this.tools = serveGraphcodeTools(start.mcp?.graphcode ?? []);
    if (start.resume) return this.resume(start.resume, start.resumeMark);
    if (start.forkFrom && start.forkAt !== BEGINNING) return this.fork(start.forkFrom, start.forkAt);
    return this.begin();
  }

  private get home(): string {
    return this.options.home ?? nodCodexHome();
  }

  private async connect(cwd: string): Promise<RpcChild> {
    const { home } = this;
    prepareCodexHome(home);
    await this.signIn.prepare(home);
    this.temporaryFolder = this.start_?.temporaryFolder?.();
    const rpc = new RpcChild(this.program, ["app-server", ...(this.signIn.args ?? []), ...(this.options.args ?? [])], cwd, { ...temporaryEnvironment(this.temporaryFolder), ...this.signIn.environment, CODEX_HOME: home });
    rpc.onNotification = (method, params) => this.hear(method, params);
    rpc.onRequest = (method, params) => this.decide(method, params);
    rpc.onLost = (reason) => this.end(rpc, reason);
    try {
      await rpc.request("initialize", { clientInfo: { name: "graphcode_nod", title: "GraphCode Nod", version: "1" }, capabilities: { experimentalApi: true, requestAttestation: false } }, 30_000);
      rpc.notify("initialized");
      await this.checkSettings(rpc, cwd, home);
      const { account, requiresOpenaiAuth } = await rpc.request("account/read", { refreshToken: false }, 30_000);
      if (requiresOpenaiAuth && !account) throw await this.signIn.missing(this.program);
      return rpc;
    } catch (error) {
      this.signIn.close?.();
      await rpc.close();
      throw error;
    }
  }

  /** Only what Nod wrote may set how Codex behaves here: any other layer could allow a command. */
  private async checkSettings(rpc: RpcChild, cwd: string, home: string): Promise<void> {
    const { layers } = await rpc.request("config/read", { includeLayers: true, cwd }, 30_000);
    const isOurs = ({ name, config, disabledReason }: Params): boolean => {
      switch (name.type) {
        case "packagedDefaults":
        case "sessionFlags":
          return true;
        case "user":
          return isSamePath(name.file, `${home}/config.toml`);
        case "project":
          return Boolean(disabledReason);
        case "system":
          return Object.keys(config ?? {}).length === 0;
        default:
          return false;
      }
    };
    if (!Array.isArray(layers) || !layers.every(isOurs) || existsSync("/etc/codex/rules")) {
      throw new EngineStop({
        kind: "engineUnavailable",
        message: "Codex on this Mac has settings from an administrator, which could let it act without asking you. Nod did not start it. Choose another model for this chat.",
      });
    }
  }

  private threadParams(): Params {
    const { cwd, systemAppend } = this.start_;
    const projectWords = this.leftOut?.project ? "" : codexWordsWithout(this.leftOut?.files ?? [], cwd);
    return {
      cwd,
      model: this.model === "default" ? undefined : this.model,
      approvalPolicy: "untrusted",
      approvalsReviewer: "user",
      sandbox: "read-only",
      developerInstructions: [NOTES, systemAppend, projectWords].filter(Boolean).join("\n\n"),
      config: {
        model_reasoning_summary: "auto",
        // Codex reads the project's AGENTS.md files itself. The person's own are not in Nod's folder for it.
        ...(projectWords !== undefined ? { project_doc_max_bytes: 0 } : {}),
        ...(this.effort ? { model_reasoning_effort: this.effort } : {}),
        mcp_servers: this.mount(),
      },
    };
  }

  /** Nod's own tools ask by themselves where they have to. Every other server asks for each call: one marked "auto" is let through on its own word that it only reads. */
  private mount(): Params {
    this.servers.clear();
    const mounted: Params = {
      [serverName]: { url: this.tools!.url, http_headers: { Authorization: this.tools!.authorization }, default_tools_approval_mode: "approve" },
    };
    for (const [name, server] of Object.entries(this.start_.mcp?.servers ?? {})) {
      const id = name.replace(/[^\w-]/g, "_");
      if (id in mounted) continue;
      const settings = codexServer(server);
      if (!settings) continue;
      this.servers.set(id, name);
      mounted[id] = { ...settings, default_tools_approval_mode: "prompt" };
    }
    return mounted;
  }

  private async begin(): Promise<EngineSession> {
    const session = this.opened(await this.call("thread/start", this.threadParams()));
    this.isEmpty = true;
    this.endMark = undefined;
    return { ...session, isNew: true };
  }

  private async resume(threadId: string, mark?: string): Promise<EngineSession> {
    try {
      const session = this.opened(await this.call("thread/resume", { ...this.threadParams(), threadId, excludeTurns: true }));
      await this.settle(this.endMark ?? mark);
      return session;
    } catch (error) {
      // Codex keeps no conversation that nobody has written in yet.
      if (!this.isLost(error)) throw error;
      if (!this.endMark && !mark) return this.begin();
      // Until 0.1.94-beta9 Nod could save the id of another, empty conversation. While this process runs the id is
      // right, and the last turn of a copy may be one of the chat it was copied from.
      const found = this.endMark || !mark ? undefined : conversationOf(mark, this.home);
      if (!found || found === threadId) throw error;
      return this.resume(found, mark);
    }
  }

  protected isLost(error: unknown): boolean {
    return error instanceof RpcError && error.message.includes("no rollout found");
  }

  private async fork(threadId: string, lastTurnId?: string): Promise<EngineSession> {
    const session = this.opened(await this.call("thread/fork", { ...this.threadParams(), threadId, lastTurnId, excludeTurns: true }));
    await this.settle(lastTurnId);
    return session;
  }

  private async settle(mark?: string): Promise<void> {
    this.endMark = mark;
    if (!mark) {
      const { data } = await this.call("thread/turns/list", { threadId: this.threadID, limit: 1, sortDirection: "desc" }).catch(() => ({ data: [] }));
      this.endMark = data[0]?.id;
    }
    this.isEmpty = false;
  }

  private opened(reply: Params): EngineSession {
    this.checkHeld(reply);
    this.threadID = reply.thread.id;
    this.model = reply.model;
    this.threadModel = reply.model;
    this.toldModel = undefined;
    this.start_.resume = this.threadID;
    return { conversationID: this.threadID, model: this.model };
  }

  /** Every conversation opens in Ask. A turn in Auto says so itself. */
  private checkHeld(reply: Params): void {
    if (isAsking(reply)) return;
    throw new EngineStop({
      kind: "engineUnavailable",
      message: "Codex did not agree to ask before everything it does, so Nod did not start it. Choose another model for this chat.",
    });
  }

  protected async shut(): Promise<void> {
    const { rpc, tools } = this;
    this.rpc = undefined;
    this.tools = undefined;
    this.listing = undefined;
    this.items.clear();
    this.approved.clear();
    this.begunInAuto.clear();
    this.signIn.close?.();
    await rpc?.close();
    tools?.stop();
    if (this.active) {
      this.active.isInterrupted = true;
      this.finish();
    }
  }

  private end(rpc: RpcChild, reason: string): void {
    for (const tell of this.asked.values()) tell("lost", { reason });
    if (rpc !== this.rpc) return;
    this.lost();
    this.finish({ kind: "engineError", message: `${reason} Send your message again to go on.` });
    void this.shut();
  }

  private accessLost(failure: EngineFailure): void {
    for (const tell of this.asked.values()) tell("lost", { reason: failure.message });
    if (!this.rpc) return;
    this.lost();
    this.finish(failure);
    void this.shut();
  }

  private call(method: string, params: Params, timeoutMs = 60_000): Promise<any> {
    if (!this.rpc) return Promise.reject(new Error(`${programs.codex.name} is not running.`));
    return this.rpc.request(method, params, timeoutMs);
  }

  // MARK: Turns

  protected turn(text: string, attachments: NodAttachment[], callbacks: TurnCallbacks): Promise<TurnResult> {
    this.mark = this.endMark ?? (this.isEmpty ? BEGINNING : undefined);
    this.signIn.beginRun?.();
    return this.run(callbacks, () => this.say([...this.answered.splice(0), ...this.takeUnsent(), text].join("\n\n"), attachments));
  }

  /** Codex tells its agent at the beginning only which family it is of. It names the model itself after a change, and by then the first note is wrong. */
  private modelNote(): Params[] {
    if (this.model === "default" || this.model === this.toldModel) return [];
    const isChange = this.toldModel !== undefined;
    this.toldModel = this.model;
    const text = `[graphcode] ${isChange ? "The model of this chat was changed. You are now" : "The model of this chat is"} ${this.model}. That is the answer when you are asked which model you are.`;
    return [{ type: "text", text }];
  }

  compact(callbacks: TurnCallbacks): Promise<TurnResult> {
    return this.run(callbacks, async () => {
      await this.ready();
      await this.call("thread/compact/start", { threadId: this.threadID });
    }, true);
  }

  private run(callbacks: TurnCallbacks, begin: () => Promise<void>, isCompacting = false): Promise<TurnResult> {
    return new Promise((resolve) => {
      this.active = { callbacks, lastMessage: "", isInterrupted: false, streamed: new Set(), steps: new Map(), approvals: "ask", isRenewed: false, refusals: [], allowed: new Map(), waiting: new Map(), notes: [], isCompacting, sleeping: false, waitsForAnswer: false, resolve };
      begin().catch((error) => {
        this.toldModel = undefined;
        this.finish(turnFailure({ message: error.message }));
      });
    });
  }

  private async say(text: string, attachments: NodAttachment[] = []): Promise<void> {
    const { active } = this;
    if (!active) return;
    // The system may have cleared it. Codex was told one name when it started, so another folder is of no use.
    if (this.temporaryFolder !== this.start_.temporaryFolder?.()) this.temporaryFolder = undefined;
    const input = [...this.modelNote(), ...turnInput(text, attachments, this.start_.cwd)];
    const begin = async (approvals: Approvals) => {
      active.approvals = approvals;
      active.model = this.model === "default" ? this.threadModel : this.model;
      const { turn } = await this.call("turn/start", {
        threadId: this.threadID,
        input,
        model: this.model === "default" ? undefined : this.model,
        ...(this.effort ? { effort: this.effort } : {}),
        ...approvalsOf(approvals, this.temporaryFolder),
        ...(active.allowed.size > 0 ? { approvalsReviewer: "user" } : {}),
      });
      this.began(turn.id);
    };
    if (this.approvals === "ask") return begin("ask");
    // The project's settings must still be off, which could have changed since the start.
    await this.checkSettings(this.rpc!, this.start_.cwd, this.home);
    await begin("auto").catch(async (error) => {
      if (!(error instanceof RpcError)) throw error;
      await begin("ask");
      this.sayOnce(`Codex cannot use its Auto here, so Nod asks you. Codex says: ${error.message}`);
    });
  }

  private began(id: string): void {
    const turn = this.active;
    // Codex says this twice, in either order, and the second time may come after the turn's end.
    if (!turn || turn.id === id || this.endMark === id) return;
    turn.id = id;
    if (turn.isInterrupted || turn.isRenewed) turn.stopping = this.stopTurn(turn);
  }

  private sayOnce(problem: string): void {
    if (problem !== this.toldProblem) this.onProblem?.(problem);
    this.toldProblem = problem;
  }

  async setApprovals(approvals: Approvals): Promise<undefined> {
    this.approvals = approvals;
    const turn = this.active;
    // Between two turns of Codex there is nothing to stop, and the next one starts in Ask.
    if (approvals === "auto" || turn?.approvals !== "auto" || turn.isRenewed || turn.waitsForAnswer) return;
    // Codex would go on in Auto until this turn ends.
    turn.isRenewed = true;
    if (turn.id) turn.stopping = this.stopTurn(turn);
    await turn.stopping;
  }

  private finish(failure?: EngineFailure): void {
    const turn = this.active;
    if (!turn) return;
    this.active = undefined;
    for (const [id, tool] of turn.steps) {
      if (turn.isInterrupted) turn.callbacks.toolResult(id, "error", "stopped");
      else turn.callbacks.toolResult(id, "ok", tool === "bash" ? "still running" : "done");
    }
    // Kept by the runtime, so that it is there also when this process ends before the next message.
    for (const text of turn.isCompacting ? [] : this.unsent.splice(0)) turn.callbacks.notTaken?.(text, !this.unsure.delete(text));
    const why = turn.failure ?? (failure && (this.signIn.problem?.() ?? failure));
    turn.resolve({ lastMessage: turn.lastMessage, ...(why ? { failure: why } : {}), interrupted: turn.isInterrupted });
    if (why?.kind === "signInExpired") {
      // It read the sign-in when it started, so only a new start sees the next one.
      this.lost();
      void this.shut();
    }
  }

  async interrupt(isClosing = false): Promise<void> {
    if (isClosing) this.limitClosing();
    const turn = this.active;
    if (!turn) return;
    turn.isInterrupted = true;
    if (turn.id) await this.stopTurn(turn);
  }

  private async stopTurn(turn: Turn): Promise<void> {
    const { rpc } = this;
    const { id } = turn;
    setTimeout(() => {
      if (this.active !== turn || turn.id !== id) return;
      this.lost();
      void this.shut();
    }, 5000).unref();
    await this.call("turn/interrupt", { threadId: this.threadID, turnId: id }, 5000).catch(() => {});
    // Codex leaves a command that runs outside its sandbox going.
    if (turn.commandsSince && rpc?.child.pid) await stopProcessesSince(turn.commandsSince, rpc.child.pid);
  }

  /** A sleeping Codex ends no step, at which it would hear of it. */
  steerCame(): void {
    if (this.active?.sleeping) void this.steer();
  }

  /** Words for the running turn, which Codex takes in before it next asks its model. */
  private steer(note?: string, allowance?: string): Promise<void> {
    const turn = this.active;
    const lasting = [note, turn?.callbacks.takeSteer()].filter(Boolean).join("\n\n");
    const text = [allowance, lasting].filter(Boolean).join("\n\n");
    if (!text) return Promise.resolve();
    this.steering = this.steering.then(async () => {
      try {
        await this.call("turn/steer", { threadId: this.threadID, expectedTurnId: turn?.id, input: turnInput(text) }, 5000);
      } catch (error) {
        if (allowance) turn?.notes.push(allowance);
        if (!lasting) return;
        this.unsent.push(lasting);
        if ((error as RpcError).code === undefined) this.unsure.add(lasting);
      }
    });
    return this.steering;
  }

  private takeUnsent(): string[] {
    return this.unsent.splice(0).map((text) => (this.unsure.delete(text) ? `[graphcode] You may have seen this already:\n${text}` : text));
  }

  private async completed({ id, status, error }: Params): Promise<void> {
    this.endMark = id;
    this.isEmpty = false;
    const turn = this.active;
    if (!turn) return;
    if (status === "interrupted" && !turn.isRenewed && turn.refusals.length === 0) turn.isInterrupted = true;
    turn.id = undefined;
    turn.sleeping = false;
    const isAllowed = (await Promise.all(turn.refusals.splice(0))).some(Boolean);
    await this.steering;
    if (this.active !== turn) return;
    if (turn.isRenewed) {
      // Or it would end what the next part starts.
      await turn.stopping;
      if (this.active !== turn) return;
      turn.isRenewed = false;
      turn.commandsSince = undefined;
      this.unsent.unshift("[graphcode] The human changed from Auto to Ask, which stopped you in the middle of a step. Look at how far it got, then go on. The human approves commands and edits from now on.");
    } else if (status === "interrupted" && !isAllowed) {
      turn.isInterrupted = true;
    }
    const goesOn = () => status !== "failed" && !turn.isCompacting && !turn.isInterrupted && !turn.failure;
    if (goesOn() && this.unsent.length + turn.notes.length === 0 && this.questions.size > 0) {
      turn.waitsForAnswer = true;
      await Promise.race(this.questions);
      turn.waitsForAnswer = false;
      if (this.active !== turn) return;
      const came = goesOn() && turn.callbacks.takeSteer();
      if (came) this.unsent.push(came);
    }
    if (goesOn() && this.unsent.length + turn.notes.length > 0) {
      await this.say([...this.takeUnsent(), ...turn.notes.splice(0)].join("\n\n")).catch((reason) => this.finish(turnFailure({ message: reason.message })));
      return;
    }
    this.finish(status === "failed" ? turnFailure(error ?? { message: "It failed." }) : undefined);
  }

  // MARK: What Codex says

  private hear(method: string, params: Params): void {
    const asked = this.asked.get(params.threadId);
    if (method === "thread/tokenUsage/updated") this.count(params);
    if (asked) return asked(method, params);
    if (params.threadId !== this.threadID) return;
    const { active: turn } = this;
    const callbacks = turn?.callbacks;
    switch (method) {
      case "turn/started":
        this.began(params.turn.id);
        return;
      case "turn/completed":
        void this.completed(params.turn);
        return;
      case "item/agentMessage/delta":
        turn?.streamed.add(params.itemId);
        callbacks?.text(params.itemId, params.delta, false);
        return;
      case "item/reasoning/summaryTextDelta":
        turn?.streamed.add(params.itemId);
        callbacks?.thinking(params.itemId, params.delta, false);
        return;
      case "item/reasoning/summaryPartAdded":
        if (turn?.streamed.has(params.itemId)) callbacks?.thinking(params.itemId, "\n\n", false);
        return;
      case "turn/plan/updated": {
        const id = `plan-${(this.plans += 1)}`;
        const todos = params.plan.map(({ step, status }: Params) => ({ content: step, status: status === "inProgress" ? "in_progress" : status }));
        callbacks?.toolCall(id, "TodoWrite", { todos });
        callbacks?.toolResult(id, "ok", "");
        return;
      }
      case "model/rerouted":
        if (turn && params.turnId === turn.id) turn.model = params.toModel;
        return;
      case "item/started":
        this.sayModel(turn, params.item);
        this.stepBegan(params.item);
        return;
      case "item/completed":
        this.sayModel(turn, params.item);
        this.ended(params.item);
        return;
      case "item/autoApprovalReview/completed":
        turn?.refusals.push(this.reviewed(turn, params));
        return;
      case "thread/settings/updated": {
        const { sandboxPolicy: sandbox, ...settings } = params.threadSettings;
        this.threadModel = settings.model ?? this.threadModel;
        if (turn?.approvals === "ask" && !isAsking({ ...settings, sandbox })) this.distrust("Codex did not go back to asking.");
        return;
      }
    }
  }

  private sayModel(turn: Turn | undefined, { type }: Params): void {
    if (turn?.model && type !== "userMessage" && type !== "contextCompaction") turn.callbacks.answeredBy?.(turn.model);
  }

  private async reviewed(turn: Turn, params: Params): Promise<boolean> {
    const review = reviewOf(params, this.start_.cwd);
    if (!review) return false;
    if (review.isCommand) return this.refusedCommand(turn, params, review);
    if (!(await turn.callbacks.reviewed(review)) || !this.isGoing(turn)) return false;
    const isTold = await this.call("thread/approveGuardianDeniedAction", { threadId: this.threadID, event: deniedEvent(params) }).then(() => true, () => false);
    if (!this.isGoing(turn)) return false;
    if (!isTold) {
      this.sayOnce("Codex did not take your answer, so it does not do this step.");
      return false;
    }
    await this.steer(undefined, `I allow this step, which was refused: ${namesOf(review.intent)[1]}\nDo exactly this step again, then go on.`);
    return true;
  }

  /** An Allow is only advice to Codex's reviewer. So Nod takes its place until Codex has done exactly this command once. */
  private async refusedCommand(turn: Turn, params: Params, review: ProviderReview): Promise<boolean> {
    if (review.allow) return Boolean(await turn.callbacks.reviewed(review));
    const command = namesOf(review.intent)[1];
    if (turn.waiting.has(command)) return Boolean(await turn.waiting.get(command));
    const refusals = turn.allowed.get(command);
    let who = "I allow this command, which was refused.";
    if (refusals === undefined) {
      const answer = turn.callbacks.reviewed(review).finally(() => turn.waiting.delete(command));
      turn.waiting.set(command, answer);
      const isAllowed = await answer;
      if (!isAllowed) return false;
      if (isAllowed === "bySetting") who = "My settings allow messages to the loops of this project, such as this one, which was refused.";
    }
    if (!this.isGoing(turn)) return false;
    turn.allowed.set(command, (refusals ?? -1) + 1);
    if (turn.allowed.get(command)! > 2) {
      turn.allowed.delete(command);
      this.sayOnce("Codex did not take your answer, so it does not do this step.");
      return false;
    }
    const isNodAsked = await this.answerInstead(turn, true);
    if (!this.isGoing(turn)) return false;
    await this.call("thread/approveGuardianDeniedAction", { threadId: this.threadID, event: deniedEvent(params) }).catch(() => {});
    if (!this.isGoing(turn)) return false;
    const note = `${who} Run exactly this once more, in the same way, then go on:\n${command}`;
    if (isNodAsked) await this.steer(undefined, note);
    // Its next turn starts with Nod as the one who is asked.
    else if (!turn.notes.includes(note)) turn.notes.push(note);
    return true;
  }

  private isGoing(turn: Turn): boolean {
    return turn === this.active && !turn.isInterrupted;
  }

  /** Who is asked in the running turn: the person through Nod, or Codex's reviewer. A new turn is told when it starts. */
  private async answerInstead({ id }: Turn, isNod: boolean): Promise<boolean> {
    if (!id) return true;
    const change = { threadId: this.threadID, turnId: id, approvalsReviewer: isNod ? "user" : "auto_review" };
    return this.call("turn/settings/update", change).then(({ status }) => status === "applied" || this.active?.id !== id, () => false);
  }

  private async commandDone(turn: Turn, command: string): Promise<void> {
    const isLast = turn.allowed.delete(command) && turn.allowed.size === 0;
    if (isLast && turn.approvals === "auto" && !turn.isRenewed) await this.answerInstead(turn, false);
  }

  private stepBegan(item: Params): void {
    this.items.set(item.id, item);
    if (item.type === "sleep" && this.active) {
      this.active.sleeping = true;
      this.steerCame();
    }
    if (this.active?.approvals === "auto") this.begunInAuto.add(item.id);
    const step = stepOf(item);
    if (!step || !this.active) return;
    if (item.type === "commandExecution" && this.active.approvals === "auto") this.active.commandsSince ??= Date.now();
    this.active.steps.set(item.id, step.tool);
    this.active.callbacks.toolCall(item.id, step.tool, step.input);
  }

  private ended(item: Params): void {
    const turn = this.active;
    this.items.delete(item.id);
    this.checkDone(item);
    this.approved.delete(item.id);
    this.begunInAuto.delete(item.id);
    if (!turn) return;
    if (item.type === "commandExecution" && item.status !== "declined") void this.commandDone(turn, shownCommand(item.command, item.cwd, this.start_.cwd));
    switch (item.type) {
      case "sleep":
        turn.sleeping = false;
        return;
      case "agentMessage":
        if (item.questions?.length > 0) return this.askMeanwhile(turn, item);
        if (!turn.streamed.has(item.id)) turn.callbacks.text(item.id, item.text, false);
        turn.callbacks.text(item.id, "", true);
        if (item.text.trim()) turn.lastMessage = item.text;
        return;
      case "reasoning":
        if (turn.streamed.has(item.id)) turn.callbacks.thinking(item.id, "", true);
        return;
      case "contextCompaction":
        this.toldModel = undefined;
        turn.callbacks.compacted();
        return;
    }
    const step = stepOf(item);
    if (!step) return;
    if (!turn.steps.delete(item.id)) turn.callbacks.toolCall(item.id, step.tool, step.input);
    const isError = item.status !== "completed";
    const output = outputOf(item);
    const summary = item.type === "commandExecution" && !output.trim() && item.exitCode !== null ? `exit ${item.exitCode}` : summarizeResult(step.tool, output, isError);
    turn.callbacks.toolResult(item.id, isError ? "error" : "ok", summary, output, item.durationMs ?? undefined);
    if (!turn.isInterrupted) void this.steer(this.answered.splice(0).join("\n"));
  }

  /** Looks at what was done, so that a Codex that stops asking is noticed at once. */
  private checkDone(item: Params): void {
    const approval = this.approved.get(item.id);
    if (this.begunInAuto.has(item.id) && approval === undefined) {
      const note = item.type === "fileChange" && item.status === "completed" && this.active?.callbacks.edited(madeBy(item.changes, this.start_.cwd));
      if (note) this.answered.push(note);
      return;
    }
    if (item.type === "commandExecution" && item.source !== "unifiedExecInteraction" && typeof item.exitCode === "number" && approval === undefined) {
      this.distrust(`Codex ran “${unwrap(item.command)}” without asking.`);
    }
    if (item.type !== "fileChange" || item.status !== "completed") return;
    if (!Array.isArray(approval)) return this.distrust("Codex changed files without asking.");
    const wrong = approval.find(({ path, after }) => readOr(path) !== after);
    if (wrong) this.distrust(`${basename(wrong.path)} is not what you approved.`);
  }

  private distrust(what: string): void {
    const turn = this.active;
    if (turn) turn.failure ??= { kind: "engineError", message: `${what} Nod stopped it. Look at your files before you go on.` };
    void this.interrupt();
  }

  /** Codex counts for each conversation, from before Nod opened it. Nod counts what it used itself. */
  private count({ threadId, tokenUsage: { total, last, modelContextWindow } }: Params): void {
    const isOurs = threadId === this.threadID;
    const before = this.counted.get(threadId);
    this.counted.set(threadId, { input: total.inputTokens, output: total.outputTokens });
    if (!before && isOurs && !this.active) return;
    const since = before ?? { input: total.inputTokens - last.inputTokens, output: total.outputTokens - last.outputTokens };
    this.used.input += Math.max(0, total.inputTokens - since.input);
    this.used.output += Math.max(0, total.outputTokens - since.output);
    if (!isOurs) return;
    this.active?.callbacks.usage({
      inputTokens: this.used.input,
      outputTokens: this.used.output,
      contextUsed: modelContextWindow ? Math.min(1, last.totalTokens / modelContextWindow) : 0,
      ...(modelContextWindow ? { contextWindow: modelContextWindow } : {}),
    });
  }

  // MARK: What Codex asks

  private async decide(method: string, params: Params): Promise<unknown> {
    const turn = params.threadId === this.threadID ? this.active : undefined;
    const isOver = !turn || turn.isInterrupted;
    switch (method) {
      case "item/commandExecution/requestApproval":
        return { decision: isOver ? "cancel" : await this.decideCommand(turn, params) };
      case "item/fileChange/requestApproval":
        return { decision: isOver ? "cancel" : await this.decideEdits(turn, params) };
      case "item/permissions/requestApproval":
        return { permissions: {}, scope: "turn" };
      case "mcpServer/elicitation/request":
        return { action: !isOver && (await this.decideTool(turn, params)) ? "accept" : "decline", content: null, _meta: null };
      case "item/tool/requestUserInput":
        return { answers: isOver ? {} : await this.askPerson(turn, params) };
    }
    throw new RpcError(`Nod does not answer ${method}`, -32601);
  }

  private async decideCommand(turn: Turn, params: Params): Promise<string> {
    const { itemId, approvalId, command, cwd, networkApprovalContext: network } = params;
    if (network) {
      return this.answer(turn, await turn.callbacks.authorize({ intent: { kind: "fetch", url: `${network.protocol}://${network.host}` }, provider: { mode: turn.approvals } }));
    }
    if (typeof command !== "string" || !command) return this.answer(turn, { allow: false, message: "Nod could not see this command, so it was not run." });
    const shown = shownCommand(command, cwd, this.start_.cwd);
    // An approved command runs in the sandbox first. When that stops it, Codex asks once more to leave it.
    if (String(approvalId ?? "").startsWith("sandbox-retry:") && this.approved.get(itemId) === shown) return "accept";
    const isAllowed = turn.allowed.has(shown);
    if (isAllowed) await this.commandDone(turn, shown);
    const verdict = await turn.callbacks.authorize({ intent: commandIntent(shown, this.start_.cwd), provider: { mode: turn.approvals, isAllowed } });
    if (verdict.allow) {
      if (verdict.byPerson) this.answered.push(`[graphcode] The human was asked about this and allowed it: ${shown}`);
      this.approved.set(itemId, shown);
      turn.commandsSince ??= Date.now();
    }
    return this.answer(turn, verdict);
  }

  private async decideEdits(turn: Turn, { itemId, grantRoot }: Params): Promise<string> {
    const changes = (this.items.get(itemId)?.changes ?? []) as CodexChange[];
    const plan = () => changes.map((change) => editsOf({ ...change, path: resolve(this.start_.cwd, change.path) }));
    const planned = plan();
    if (grantRoot || changes.length === 0 || planned.some((edits) => !edits)) {
      return this.answer(turn, { allow: false, message: "Nod could not show this whole edit to the human, so it was not made. Read the files again and make a smaller edit." });
    }
    const edits = planned.flatMap((some) => some!);
    const before = edits.map(({ path }) => readOr(path));
    const verdict = await turn.callbacks.authorize({ intent: { kind: "edit", path: edits[0]!.path }, edits, provider: { mode: turn.approvals } });
    if (verdict.allow && edits.some(({ path }, i) => readOr(path) !== before[i])) {
      return this.answer(turn, { allow: false, message: "A file changed while this edit waited for review, so it was not made. Read it again, then make your edit again." });
    }
    if (verdict.allow) this.approved.set(itemId, edits);
    return this.answer(turn, verdict);
  }

  private async decideTool(turn: Turn, { serverName: server, _meta: about }: Params): Promise<boolean> {
    if (about?.codex_approval_kind !== "mcp_tool_call") return false;
    const verdict = await turn.callbacks.authorize({ intent: { kind: "mcp", server: this.servers.get(server) ?? server, tool: String(about.tool_name) }, provider: { mode: turn.approvals } });
    return (await this.answer(turn, verdict)) === "accept";
  }

  /** Codex tells its model only that something was rejected, so the reason goes in as a message. */
  private async answer(turn: Turn, verdict: Authorization): Promise<string> {
    if (turn.isInterrupted || turn !== this.active) return "cancel";
    if (verdict.allow) return "accept";
    if (verdict.interrupt) return "cancel";
    await this.steer(`[graphcode] ${verdict.message}`);
    return "decline";
  }

  private async askPerson(turn: Turn, { questions }: Params): Promise<Params> {
    const reply = await turn.callbacks.askQuestions(
      questions.map(({ id, question, options }: Params) => ({
        id,
        text: question,
        multiple: false,
        options: (options ?? []).map(({ label, description }: Params) => ({ label, ...(description ? { detail: description } : {}) })),
      })),
    );
    if (reply.answers) return Object.fromEntries(reply.answers.map(({ questionID, choices }) => [questionID, { answers: choices }]));
    return Object.fromEntries(questions.map(({ id }: Params) => [id, { answers: [reply.message] }]));
  }

  /** Codex goes on while the person thinks, and takes the answer as a message. */
  private askMeanwhile(turn: Turn, { id, questions }: Params): void {
    const asked = questions.map(({ title, options }: Params, index: number) => ({
      id: JSON.stringify(["request_user_input_async", id, index]),
      text: title,
      multiple: false,
      options: (options ?? []).map((label: string) => ({ label })),
    }));
    const answer = turn.callbacks.askQuestions(asked).then(async (reply) => {
      this.questions.delete(answer);
      if (reply.isStopped) return;
      // The conversation may have been full meanwhile, and another turn goes on.
      const { active } = this;
      const text = answerToCodex(asked, reply);
      if (active?.id && !active.isCompacting) await this.steer(text);
      else this.unsent.push(text);
    });
    this.questions.add(answer);
  }

  // MARK: The rest

  async rewind(mark: string): Promise<EngineSession> {
    await this.ready();
    return mark === BEGINNING ? this.begin() : this.fork(this.threadID, mark);
  }

  async restart(): Promise<EngineSession> {
    await this.ready();
    return this.begin();
  }

  async setModel(model: string): Promise<void> {
    const byDefault = model === "default" ? (await this.models().catch(() => [])).find(({ isDefault }) => isDefault)?.model : undefined;
    this.model = byDefault ?? model;
  }

  async setEffort(effort?: NodEffort): Promise<void> {
    this.effort = effort;
  }

  async efforts(): Promise<NodEffort[] | undefined> {
    if (!this.rpc) return undefined;
    const model = (await this.models()).find(({ model }) => model === this.model);
    return model && levelsOf(model);
  }

  private async models(rpc = this.rpc): Promise<Params[]> {
    if (this.listing) return this.listing;
    const found: Params[] = [];
    let cursor: string | undefined;
    do {
      const { data, nextCursor } = await rpc!.request("model/list", { limit: 100, cursor }, 30_000);
      found.push(...data.filter(({ hidden }: Params) => !hidden));
      cursor = nextCursor;
    } while (cursor);
    return (this.listing = found);
  }

  async listModels(): Promise<ModelListing[]> {
    const listed = await this.borrow(async (rpc) => (await this.models(rpc)).map((model) => ({ id: model.model, name: model.displayName, levels: levelsOf(model) })));
    return this.signIn.models?.(listed) ?? listed;
  }

  /** A question needs no chat: `--print` and the model list ask before one is open. */
  private async borrow<T>(use: (rpc: RpcChild) => Promise<T>): Promise<T> {
    if (this.rpc) return use(this.rpc);
    await this.prepare();
    const rpc = await this.connect(process.cwd());
    try {
      return await use(rpc);
    } finally {
      this.signIn.close?.();
      await rpc.close();
    }
  }

  async ask(prompt: string, model?: string): Promise<string> {
    return this.borrow(async (rpc) => {
      const chosen = [model, this.model].find((name) => name && name !== "default");
      const reply = await rpc.request("thread/start", {
        cwd: this.start_?.cwd ?? process.cwd(),
        model: chosen,
        ephemeral: true,
        approvalPolicy: "untrusted",
        approvalsReviewer: "user",
        sandbox: "read-only",
        baseInstructions: "Answer the question. Use no tools.",
        config: { model_reasoning_effort: "low", project_doc_max_bytes: 0 },
      }, 60_000);
      this.checkHeld(reply);
      const threadId: string = reply.thread.id;
      let timer: ReturnType<typeof setTimeout> | undefined;
      try {
        return await new Promise<string>((resolve, reject) => {
          let answer = "";
          timer = setTimeout(() => reject(new Error("Codex took too long to answer.")), 120_000);
          this.asked.set(threadId, (method, { item, turn, reason }) => {
            if (method === "lost") reject(new Error(reason));
            if (method === "item/completed" && item.type === "agentMessage") answer = item.text;
            if (method !== "turn/completed") return;
            if (turn.status === "completed") resolve(answer);
            else reject(new EngineStop(this.signIn.problem?.() ?? turnFailure(turn.error ?? { message: "It was stopped." })));
          });
          rpc.request("turn/start", { threadId, input: turnInput(prompt) }, 60_000).catch(reject);
        });
      } finally {
        clearTimeout(timer);
        this.asked.delete(threadId);
      }
    });
  }
}

/** What Codex's own apps send, so that it knows which question is answered: codex-rs/context-fragments/src/answered_question.rs. */
function answerToCodex(asked: NodQuestion[], reply: QuestionReply): string {
  // Codex looks for tools and files the person names, and the question is not theirs.
  const inert = (text: string) => JSON.stringify(text).replaceAll("$", "\\u0024").replaceAll("@", "\\u0040");
  const given: string[] = [];
  const left: string[] = [];
  for (const { id, text } of asked) {
    const answer = reply.answers?.find(({ questionID }) => questionID === id)?.choices.join(", ");
    const question = Buffer.from(text.replace(/[\r\n]/g, " ")).subarray(0, 512).toString().replace(/\uFFFD+$/, "");
    if (answer) given.push(`{"answer":${JSON.stringify(answer)},"question":${inert(question)},"questionItemId":${inert(id)}}`);
    else left.push(`“${question}”`);
  }
  return [
    given.length > 0 ? `<send_user_message_question_reply>\n[${given.join(",")}]\n</send_user_message_question_reply>` : undefined,
    left.length > 0 ? `[graphcode] You asked: ${left.join(" ")} ${reply.answers ? LEFT_TO_YOU : reply.message}` : undefined,
  ]
    .filter(Boolean)
    .join("\n\n");
}

function isSamePath(a: unknown, b: string): boolean {
  return typeof a === "string" && realPath(a) === realPath(b);
}

function codexServer(server: ProjectMcpServer): Params | undefined {
  if ("command" in server) return { command: server.command, args: server.args ?? [], ...(server.env ? { env: server.env } : {}) };
  // Codex speaks to servers over HTTP, not over the older event stream.
  return server.type === "http" ? { url: server.url, ...(server.headers ? { http_headers: server.headers } : {}) } : undefined;
}

function turnInput(text: string, attachments: NodAttachment[] = [], cwd = "/"): Params[] {
  const notes: string[] = [];
  const images: Params[] = [];
  for (const { kind, reference, label } of attachments) {
    const path = isAbsolute(reference) ? reference : resolve(cwd, reference);
    if (kind === "image" && existsSync(path)) images.push({ type: "localImage", path });
    else if (kind === "loopTranscript") notes.push(`Attached: the transcript of loop ${label ?? reference} (${reference}).`);
    else notes.push(`Attached file: ${path}`);
  }
  return [...images, { type: "text", text: [notes.join("\n"), text].filter(Boolean).join("\n\n"), text_elements: [] }];
}

function stepOf(item: Params): { tool: string; input: Params } | undefined {
  switch (item.type) {
    case "commandExecution":
      return { tool: "bash", input: { command: unwrap(item.command) } };
    case "fileChange":
      return { tool: "edit", input: { path: item.changes.length === 1 ? item.changes[0].path : `${item.changes.length} files` } };
    case "mcpToolCall":
      return { tool: `mcp__${item.server}__${item.tool}`, input: item.arguments };
    case "imageView":
      return { tool: "view", input: { path: item.path } };
    case "webSearch":
      return { tool: "web_search", input: { query: item.query } };
  }
  return undefined;
}

function outputOf(item: Params): string {
  const said = item.aggregatedOutput ?? item.error?.message ?? item.result?.content?.map(({ text }: Params) => text ?? "").join("");
  return said ?? (item.status === "completed" ? "" : item.status === "declined" ? "declined" : String(item.status ?? ""));
}

export function turnFailure({ message, codexErrorInfo: info, additionalDetails }: Params): EngineFailure {
  const code = typeof info === "string" ? info : Object.keys(info ?? {})[0];
  const status = typeof info === "object" ? (Object.values(info ?? {})[0] as Params | undefined)?.httpStatusCode : undefined;
  if (code === "unauthorized" || status === 401) {
    return { kind: "signInExpired", message: "OpenAI no longer accepts your ChatGPT sign-in. Sign in again under Settings › Agents, then send your message again." };
  }
  const full = [message, additionalDetails].filter(Boolean).join(" ");
  return { kind: code === "contextWindowExceeded" ? "contextFull" : "engineError", message: full };
}
