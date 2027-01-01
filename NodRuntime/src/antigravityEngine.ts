import { basename, isAbsolute } from "node:path";
import { AcpEngine, type AcpTurn, type Params } from "./acp";
import { NoSuchEdit, planned } from "./antigravityEdits";
import { openGate, type Gate, type GatedCall, type Refusal } from "./antigravityGate";
import { policyLimit } from "./antigravityPolicy";
import { AntigravityHome, isGuarded, isNote, notesFolder, projectServers } from "./antigravityHome";
import { NoJudge } from "./autoDecider";
import { inFolder, readOr } from "./codexApprovals";
import { isTooLong } from "./engine";
import type { Approvals, Authorization, EngineFailure, EngineSession, EngineStart, FileEdit, ModelListing, ToolRequest, TurnCallbacks, TurnResult } from "./engine";
import { EngineStop, signedOut, fitOf, type InstalledEngineOptions, surroundings, turnedOff } from "./installedEngine";
import { serverName } from "./mcp";
import { serveGraphcodeTools, type McpEndpoint } from "./mcpHttp";
import { Commands } from "./processes";
import { forAntigravity, projectWords } from "./projectWords";
import { efforts, type NodAnswer, type NodEffort, type NodPlanLeft, type NodQuestion } from "./protocol";
import { RpcChild, RpcError } from "./rpc";
import { pathForGit } from "./sandboxedGit";
import { gitPartsOf, writableInSandbox } from "./worktreeGit";

/** Marks the place before the first message. */
const BEGINNING = "beginning";

/** The commands of Nod's agent. The one Antigravity takes when it does not find Nod's has more. */
const OWN_COMMANDS = new Set(["compact", "plan", "grill-me", "learn", "usage"]);

const EDITS = new Set(["write_file", "edit_file"]);

export interface AntigravityOptions extends InstalledEngineOptions {
  /** Nod's own folder for Antigravity's settings and conversations. The sign-in stays where Antigravity keeps it. */
  home?: string;
  /** Where an organisation puts its rules for Antigravity on this machine. */
  policy?: string;
  /** How long Nod waits for what has to come before it calls the start, or a step, wrong. */
  patienceMs?: number;
}

interface Approval {
  args: Params;
  edit?: FileEdit;
  before?: string;
  /** Nod has nothing against it, and Antigravity decides. It may still ask the person. */
  open?: ToolRequest;
}

interface Running {
  rpc: RpcChild;
  home: AntigravityHome;
  gate: Gate;
  commands: Commands;
  /** Antigravity's Auto needs its command sandbox, which only a start can switch on. */
  isSandboxed: boolean;
  /** The commands each conversation offers. */
  offered: Map<string, string[]>;
  /** Whether a command was let through. It can change Nod's folder, and with it the hook. */
  hasRunCommand?: boolean;
  /** What was said in conversations that are not the chat. */
  aside: Map<string, string>;
  close(): Promise<void>;
}

export class AntigravityEngine extends AcpEngine {
  readonly kind = "antigravity";
  readonly picksModel = true;
  readonly canFork = true;
  readonly waitsForPerson = true;
  readonly keepsMail = true;
  readonly asksWhenAlone = true;
  readonly judgesNoGoals = true;
  readonly mailStartsTurn: boolean = true;
  private running?: Running;
  private tools?: McpEndpoint;
  private choices: Params[] = [];
  /** Something was done past the gate: this chat does not go on. */
  private distrusted?: EngineStop;
  private isStale = false;
  /** Whether commands in the sandbox may read what git keeps of this worktree elsewhere. */
  private showsGit = false;
  /** The turn whose model calls the hook has announced. */
  private announced?: AcpTurn;
  private asked = new Set<string>();
  /** What the turn at work has said and done so far, by id. */
  private heard = new Set<string>();
  /** The same of the turns stopped in this program, which may still send something of them. */
  private readonly ofStopped = new Set<string>();
  /** Calls a stopped turn left behind, which were refused. */
  private readonly refusedLate = new Set<string>();
  /** From a stopped turn until the next one is announced. */
  private isAfterStop = false;
  /** The turn before whose announcement something was said. */
  private unplaced?: AcpTurn;
  private approved = new Map<string, Approval>();
  /** Undefined until Antigravity was asked for its Auto. */
  private offersAuto?: boolean;
  private approvals: Approvals = "ask";
  /** What Nod's own tools answered, until Antigravity says that the call is done. */
  private answers: { tool: string; input: unknown; text: string }[] = [];
  private overdue = new Map<string, ReturnType<typeof setTimeout>>();
  private questions = 0;
  private isEmpty = true;
  /** A conversation this process began and has sent nothing to. */
  private begun?: string;
  /** The newest thing said, unless a step came after it. */
  private lastSaid?: string;
  private spent = { input: 0, output: 0 };
  private spending = { input: 0, output: 0 };
  private context = 0;
  contextWindow?: number;
  /** Tokens in this conversation at the last report, or 0 when the next one has nothing to be compared with. */
  private lastUsed = 0;
  planLeft?: NodPlanLeft[];
  private wantsSandbox = false;
  private isSwitching = false;
  private usageSession?: string;

  constructor(protected override readonly options: AntigravityOptions = {}) {
    super(options);
  }

  /** Nod's own rules stand in where Antigravity does not decide. */
  get readsByRule(): boolean {
    return this.approvals === "ask";
  }

  whyLimited(): string | undefined {
    return policyLimit(this.options.policy);
  }

  isOwnNote(path: string): boolean {
    return this.running !== undefined && isNote(path, this.running.home.path, this.session);
  }

  // MARK: Opening

  protected async open(start: EngineStart): Promise<EngineSession> {
    if (this.distrusted) throw this.distrusted;
    // Only once: after a lost program the strict rules come first.
    const { approvals } = start;
    delete start.approvals;
    if (approvals === "auto") {
      this.wantsSandbox = true;
      try {
        return await this.open(start);
      } catch {
        await this.shut();
      }
    }
    const servers = projectServers(start.cwd);
    if (servers) throw new EngineStop({ kind: "engineUnavailable", message: startsServers(servers) });
    // Only a start that is meant for Auto finds Antigravity's own rules, any later one the strict ones.
    const isForAuto = this.wantsSandbox;
    this.wantsSandbox = false;
    this.approvals = "ask";
    this.running = await this.launch(isForAuto);
    this.rpc = this.running.rpc;
    this.attach(this.running);
    this.tools = serveGraphcodeTools(start.mcp?.graphcode ?? [], (tool, input, text) => this.answers.push({ tool, input, text }));
    if (start.resume) {
      const reply = await this.call("session/resume", { ...this.place, sessionId: start.resume }, 120_000).catch((error) => {
        if (this.begun !== start.resume || !this.isLost(error, start.resume!)) throw error;
        return undefined;
      });
      // Nobody has written in it yet, so nothing is lost with it.
      if (!reply) return this.begin();
      this.isEmpty = false;
      this.endMark = start.resumeMark;
      return this.opened(start.resume, reply);
    }
    if (start.forkFrom && start.forkAt !== BEGINNING) return this.fork(start.forkFrom, start.forkAt);
    return this.begin();
  }

  private async launch(isSandboxed = false): Promise<Running> {
    const home = new AntigravityHome(this.options.home);
    home.prepare();
    const gate = openGate({
      thinks: (conversation) => {
        if (this.running?.gate === gate && conversation === this.session) {
          this.announced = this.active;
          if (this.active) this.isAfterStop = false;
        }
      },
      tool: async (call) => (this.running?.gate === gate ? this.decide(call) : NO_TOOLS),
    });
    const foreign = Object.keys(process.env).filter((name) => /^(GEMINI|GOOGLE_|ANTIGRAVITY|AGY_)/.test(name) && name !== "AGY_CLI_DISABLE_AUTO_UPDATE");
    const path = isSandboxed ? pathForGit(process.env.PATH) : undefined;
    const rpc = new RpcChild(
      this.program,
      ["acp", `--gemini-dir=${home.path}`, `--agent=${home.agent}`, "--disable-telemetry", "--log-file=/dev/null", ...(isSandboxed ? ["--sandbox", `--cli_dir_name=${home.ownRules}`] : [])],
      home.empty,
      { ...Object.fromEntries(foreign.map((name) => [name, undefined])), ...gate.environment, ...(path ? { PATH: path } : {}) },
    );
    const commands = new Commands(rpc.child.pid ?? -1);
    rpc.beforeClose = () => commands.lastLook();
    const running: Running = {
      rpc, home, gate, commands, isSandboxed,
      offered: new Map(),
      aside: new Map(),
      close: async () => {
        for (const step of [() => rpc.close(), () => gate.stop(), () => home.leave()]) {
          try {
            await step();
          } catch {
            // Whatever fails here, the commands have to end. A later start sweeps the folder.
          }
        }
        if (!(await commands.end(this.options.patienceMs))) this.onProblem?.(MAY_STILL_RUN);
      },
    };
    listenAside(running);
    try {
      const { protocolVersion, agentCapabilities: can, agentInfo } = await rpc.request(
        "initialize",
        {
          protocolVersion: 1,
          clientInfo: { name: "graphcode_nod", title: "GraphCode Nod", version: "1" },
          clientCapabilities: { fs: { readTextFile: false, writeTextFile: false }, terminal: false, elicitation: { form: {} } },
        },
        60_000,
      );
      const sessions = can?.sessionCapabilities ?? {};
      const missing = [
        protocolVersion !== 1 && "the protocol",
        fitOf("antigravity", agentInfo?.version, this.options.at) !== "tested" && "the version",
        !(sessions.resume && sessions.close && sessions.fork) && "conversations",
        !can?.mcpCapabilities?.http && "tool servers",
        !can?._meta?.antigravity?.systemPrompt?.append && "instructions",
      ].filter(Boolean);
      if (missing.length > 0) throw unlike(`${missing.join(", ")}`);
      return running;
    } catch (error) {
      await running.close();
      throw error;
    }
  }

  private attach(running: Running): void {
    const { rpc } = running;
    this.listen(rpc);
    const { onRequest } = rpc;
    listenAside(running, rpc.onNotification);
    rpc.onRequest = (method, params) => (method === "elicitation/create" ? this.askPerson(params) : onRequest(method, params));
  }

  private get place(): Params {
    const { url, authorization } = this.tools!;
    const { cwd, systemAppend, mcp, alreadyRead } = this.start_;
    const others = Object.keys(mcp?.servers ?? {});
    const words = [
      systemAppend,
      REFUSALS,
      `The project is ${cwd}. The folder ${this.running!.home.empty} in your list of workspaces is Nod's own and stays empty: do not look there, and do not mention it.`,
      this.leftOut?.project ? undefined : projectWords(cwd, forAntigravity, alreadyRead) || projectWords(cwd, undefined, alreadyRead),
      others.length > 0 ? `This project has tool servers of its own (${others.join(", ")}). They are not available in this chat. If the human asks for one, say that Nod does not start a project's tool servers for Antigravity.` : undefined,
    ];
    return {
      cwd,
      mcpServers: [{ type: "http", name: serverName, url, headers: [{ name: "Authorization", value: authorization }] }],
      _meta: { antigravity: { systemPrompt: { append: words.filter(Boolean).join("\n\n") } } },
    };
  }

  private async begin(): Promise<EngineSession> {
    const reply = await this.call("session/new", this.place, 120_000).catch(explained);
    this.isEmpty = true;
    this.endMark = undefined;
    this.begun = reply.sessionId;
    return this.opened(reply.sessionId, reply);
  }

  protected isLost(error: unknown, conversationID: string): boolean {
    return error instanceof RpcError && (error.code === -32002 || error.message.includes(`Session not found: ${conversationID}`));
  }

  private async fork(from: string, mark?: string): Promise<EngineSession> {
    const place = this.place;
    const at = mark ? { jetbrains: { air: { fork: { messageId: mark } } } } : {};
    const reply = await this.call("session/fork", { ...place, sessionId: from, _meta: { ...place._meta, ...at } }, 120_000).catch(explained);
    this.isEmpty = false;
    this.endMark = mark;
    return this.opened(reply.sessionId, reply);
  }

  private async opened(sessionId: string, { configOptions, modes }: Params): Promise<EngineSession> {
    this.choices = configOptions ?? [];
    await this.confirm(sessionId, modes);
    this.session = sessionId;
    this.lastUsed = 0;
    const usable = this.usable();
    if (usable.length === 0) throw new EngineStop({ kind: "engineUnavailable", message: "Your Antigravity sign-in offers no Gemini model. Choose another model for this chat." });
    const wanted = this.model === "default" ? this.choice("model")?.currentValue : this.model;
    if (!usable.some(({ id }) => id === wanted) && this.model !== "default") {
      throw new EngineStop({ kind: "engineUnavailable", message: `Your Antigravity sign-in does not offer ${this.model}. Choose another model for this chat.` });
    }
    await this.choose("model", usable.find(({ id }) => id === wanted)?.id ?? usable[0]!.id);
    if (this.effort) await this.setEffort(this.effort);
    this.start_.resume = sessionId;
    return { conversationID: sessionId, model: this.model };
  }

  /** Antigravity falls back to its own agent without a word when it does not find Nod's. */
  private async confirm(sessionId: string, modes: Params | undefined): Promise<void> {
    const { offered } = this.running!;
    for (let waited = 0; !offered.has(sessionId) && waited < (this.options.patienceMs ?? 10_000); waited += 50) await new Promise((resolve) => setTimeout(resolve, 50));
    const commands = offered.get(sessionId);
    if (!commands || commands.some((name) => !OWN_COMMANDS.has(name))) throw unlike("the agent");
    if (modes?.currentModeId !== "default" || (this.choice("mode")?.currentValue ?? "default") !== "default") throw unlike("the mode");
  }

  protected override async shut(): Promise<void> {
    const { running, tools, usageSession } = this;
    this.running = undefined;
    this.tools = undefined;
    this.usageSession = undefined;
    this.isStale = false;
    this.isAfterStop = false;
    this.ofStopped.clear();
    this.refusedLate.clear();
    this.forgetCalls();
    try {
      await super.shut();
    } finally {
      await running?.close();
    }
    if (usageSession) running?.home.forget(usageSession);
    tools?.stop();
  }

  /** A chat that waited may find its surroundings changed. It opens again, or says why not, before anything is sent. */
  override async wake(): Promise<EngineSession | undefined> {
    if (this.isReady && !this.active && (this.hindrance() || (this.isAfterStop && !(await this.isAwake())))) {
      this.lost();
      await this.shut();
    }
    return super.wake();
  }

  /** It has answered the stop, and may hang all the same. The next message would then wait for good. */
  private async isAwake(): Promise<boolean> {
    try {
      // The mode it is in already: of what it answers at once, this one goes to the conversation itself.
      await this.call("session/set_mode", { sessionId: this.session, modeId: this.approvals === "auto" ? "auto" : "default" }, AWAKE_MS);
      return true;
    } catch (error) {
      return error instanceof RpcError && error.code !== undefined;
    }
  }

  /** Comes last before a command runs, so that whatever is new among git's files counts for it. */
  private async showGit(): Promise<void> {
    if (!this.running?.isSandboxed) return;
    const { home } = this.running;
    // Git's own work can look strange for a moment. What was shut already is not worth the wait.
    const parts = await gitPartsOf(this.start_.cwd, this.showsGit ? 1000 : 0, writableInSandbox(this.start_.cwd, home.path));
    home.show(parts);
    this.showsGit = parts.length > 0;
  }

  private hindrance(): string | undefined {
    if (!(this.options.at ?? surroundings).isSwitchedOn(this.kind)) return turnedOff(this.kind);
    const servers = projectServers(this.start_.cwd);
    return servers ? startsServers(servers) : this.running?.home.problem();
  }

  // MARK: Turns

  protected override run(callbacks: TurnCallbacks, prompt: Params[], isCompacting = false, text?: string): Promise<TurnResult> {
    this.mark = this.isEmpty ? BEGINNING : this.endMark;
    this.endMark = undefined;
    this.isEmpty = false;
    this.begun = undefined;
    this.lastSaid = undefined;
    // Antigravity takes a message that begins with a slash for one of its own commands.
    const [first, ...rest] = prompt;
    const isCommand = !isCompacting && /^\s*\//.test(first!.text);
    return super.run(callbacks, isCommand ? [{ ...first, text: `The human wrote: ${first!.text}` }, ...rest] : prompt, isCompacting, text);
  }

  /** Antigravity reads the project's tool servers and its own settings again at each message. */
  protected override async send(prompt: Params[]): Promise<Params> {
    const turn = this.active!;
    const isFirst = turn.prompts.length === 0;
    const hindrance = this.hindrance();
    if (hindrance) {
      this.isStale = true;
      const failure: EngineFailure = { kind: "engineUnavailable", message: hindrance };
      if (!isFirst) {
        turn.failure ??= failure;
        void this.interrupt();
      }
      throw new EngineStop(failure);
    }
    for (let tries = 0; ; ) {
      try {
        return await super.send(prompt);
      } catch (error) {
        const isBusy = !isFirst && error instanceof RpcError && error.code === -32603 && this.active === turn && !turn.isInterrupted;
        // It takes no message while a question of its own is open.
        if (!isBusy || (this.questions === 0 && ++tries > 5)) throw error;
        await new Promise((resolve) => setTimeout(resolve, 300));
        if (this.active !== turn || turn.isInterrupted) throw error;
      }
    }
  }

  protected override isRefused(error: unknown): boolean {
    return error instanceof EngineStop || (error instanceof RpcError && error.message.startsWith("Can't add this prompt"));
  }

  protected override answered(_turn: AcpTurn, { usage }: Params): void {
    const { input, output } = tokens(usage);
    this.spent = { input: this.spent.input + input, output: this.spent.output + output };
    this.spending = { input: 0, output: 0 };
    this.report();
  }

  protected async settle(): Promise<void> {
    const turn = this.active!;
    if (!turn.isInterrupted && !turn.failure && !turn.isCompacting) this.endMark = this.lastSaid;
    const left = turn.isInterrupted ? undefined : await Promise.race([this.readPlan(), turn.stopped.promise, new Promise<undefined>((resolve) => setTimeout(resolve, 3000))]);
    if (turn.isInterrupted) await this.endCommands(turn);
    else if (this.unplaced === turn && this.announced !== turn) this.distrust(UNCHECKED);
    if (!left) return;
    this.planLeft = left;
    this.report();
  }

  /** Antigravity ends the commands it knows of. One that runs on without its parent is known only here. */
  private async endCommands({ commandsSince }: AcpTurn): Promise<void> {
    const { running } = this;
    if (commandsSince === undefined || !running) return;
    // Where that cannot be told, the whole program ends, which says so to the person.
    if (!(await running.commands.end(this.options.patienceMs, commandsSince))) this.isStale = true;
  }

  protected override finish(failure?: EngineFailure): void {
    if (!this.active) return;
    const why = this.active.failure ?? failure;
    if (why && !this.active.isInterrupted) this.active.failure = isTooLong(why.message) ? { kind: "contextFull", message: why.message } : this.usedUp(why);
    if (this.active.isInterrupted) {
      this.isAfterStop = true;
      for (const id of [...this.heard, ...this.asked]) this.ofStopped.add(id);
    }
    super.finish(failure);
    this.forgetCalls();
    this.running?.commands.pause();
    if (!this.distrusted && !this.isStale) return;
    this.lost();
    void this.shut();
  }

  /** Antigravity has no kind for it: what is left of the plan tells, and its words where it could not be asked. */
  private usedUp(failure: EngineFailure): EngineFailure {
    const empty = (this.planLeft ?? []).filter(({ left, resetsAt }) => left <= 0 && !(resetsAt && Date.parse(resetsAt) <= Date.now()));
    if (empty.length === 0 && !USED_UP.test(failure.message)) return failure;
    const until = empty.map(({ resetsAt }) => resetsAt).sort().at(-1);
    return { ...failure, usedUp: true, ...(until ? { until } : {}) };
  }

  private forgetCalls(): void {
    for (const timer of this.overdue.values()) clearTimeout(timer);
    this.overdue.clear();
    this.asked.clear();
    this.heard.clear();
    this.approved.clear();
    this.answers = [];
  }

  protected async explain(error: Error): Promise<EngineFailure> {
    if (error instanceof EngineStop) return error.failure;
    if (error instanceof RpcError && error.code === -32000) return signedOut("antigravity").failure;
    return { kind: "engineError", message: error.message };
  }

  protected override distrust(what: string): void {
    if (this.distrusted) return;
    this.distrusted = new EngineStop({ kind: "engineUnavailable", message: `${what} Nod stopped it, and this chat does not go on with Antigravity. Look at your files, then choose another model.` });
    if (this.active) {
      this.active.failure = this.distrusted.failure;
      return super.distrust(what);
    }
    this.lost();
    void this.shut();
  }

  async compact(callbacks: TurnCallbacks): Promise<TurnResult> {
    await this.ready();
    const result = await this.run(callbacks, [{ type: "text", text: "/compact" }], true);
    this.lastUsed = 0;
    if (!result.failure && !result.interrupted) callbacks.compacted();
    return result;
  }

  // MARK: What Antigravity says

  protected override hear(update: Params): void {
    const turn = this.active;
    const kind: string = update.sessionUpdate;
    if (kind === "current_mode_update") {
      if (!this.expects(update.currentModeId)) return this.distrust(OTHER_MODE);
      if (update.currentModeId === "default" && this.approvals === "auto" && !this.isSwitching) this.leftAuto();
    }
    if (kind === "config_option_update") {
      this.choices = update.configOptions ?? this.choices;
      // This can still name the mode before a change, so it says nothing about having left Auto.
      const mode = this.choice("mode")?.currentValue ?? "default";
      const isLate = mode === "auto" && this.running?.isSandboxed;
      if (!isLate && !this.expects(mode)) return this.distrust(OTHER_MODE);
    }
    if (!turn || turn.isCompacting) return super.hear(update);
    if (kind === "usage_update") {
      this.spending = tokens(update._meta?.antigravity?.turnUsage);
      // Antigravity shortens a long conversation by itself and does not say so.
      if (update.used < this.lastUsed / 2) turn.callbacks.compacted(true);
      this.lastUsed = update.used ?? this.lastUsed;
    }
    const isWords = kind === "agent_message_chunk" || kind === "agent_thought_chunk";
    const id: string | undefined = isWords ? update.messageId : kind === "tool_call" || kind === "tool_call_update" ? update.toolCallId : undefined;
    if (id !== undefined && kind !== "tool_call" && this.ofStopped.has(id) && !this.asked.has(id)) return;
    if (id !== undefined && this.refusedLate.has(id) && !this.asked.has(id) && update.status !== "completed") return;
    if (kind === "agent_message_chunk" && turn.message === undefined && /^\s*⚠ /.test(update.content?.text ?? "")) {
      turn.failure ??= { kind: "engineError", message: `Antigravity says: ${update.content.text.replace(/^\s*⚠ /, "").trim()}` };
      return;
    }
    if (id !== undefined && this.isAfterStop && this.announced !== turn) {
      if (!isWords) return this.startAnew();
      // Of the stopped turn, unless this one ends without having been announced.
      this.unplaced = turn;
      return;
    }
    if ((isWords || kind === "tool_call") && this.announced !== turn) return this.distrust(UNCHECKED);
    if (kind === "tool_call" && this.isOpenedUp()) return;
    if (id !== undefined) this.heard.add(id);
    if (isWords || kind === "tool_call") turn.callbacks.answeredBy?.(this.choice("model")?.currentValue ?? this.model);
    if (kind === "agent_message_chunk") this.lastSaid = update.messageId;
    if (kind === "tool_call") {
      this.lastSaid = undefined;
      if (wasNeverStarted(update)) return;
      this.expect(update);
    }
    if (isWords) return super.hear({ ...update, messageId: `${this.session}/${update.messageId}` });
    super.hear(kind === "tool_call_update" ? { ...update, content: this.output(update) } : update);
    if (kind === "tool_call_update" && this.active === turn && !turn.isInterrupted && (update.status === "completed" || update.status === "failed")) this.isOpenedUp();
  }

  /** Antigravity reads the hook anew at each step, so after a command it may no longer lead to Nod. The program then ends, the chat goes on. */
  private isOpenedUp(): boolean {
    const file = this.running?.hasRunCommand ? this.running.home.changed() : undefined;
    if (!file) return false;
    this.isStale = true;
    this.finish({ kind: "engineError", message: `Nod’s own settings for Antigravity were changed while it worked (${file}), so it might have acted without asking you. Nod stopped it. Send your message again to go on with Nod’s settings.` });
    return true;
  }

  /** A step from before the stop that nobody can place: the program ends with it, the chat goes on. */
  private startAnew(): void {
    this.isStale = true;
    this.finish({ kind: "engineError", message: "Antigravity was still at a step of what you stopped, so Nod ended it. Send your message again to go on." });
  }

  /** Antigravity says that one of Nod's own tools is done, but not what it answered. */
  private output(update: Params): Params[] {
    const mcp = update.status === "completed" || update.status === "failed" ? mcpCall(update.name ?? "", update.rawInput ?? {}) : undefined;
    const at = mcp ? this.answers.findIndex(({ tool, input }) => tool === mcp.tool && Bun.deepEquals(input, mcp.input)) : -1;
    const [answer] = at < 0 ? [] : this.answers.splice(at, 1);
    const texts = said(update);
    return texts.length > 0 || !answer ? texts : [{ type: "content", content: { type: "text", text: answer.text } }];
  }

  protected override countContext(used: number, size: number): void {
    this.context = used;
    this.contextWindow = size;
    this.report();
  }

  private report(): void {
    this.active?.callbacks.usage({
      inputTokens: this.spent.input + this.spending.input,
      outputTokens: this.spent.output + this.spending.output,
      contextUsed: this.context,
      ...(this.contextWindow ? { contextWindow: this.contextWindow } : {}),
      ...(this.planLeft ? { planLeft: this.planLeft } : {}),
    });
  }

  /** Antigravity answers this itself, without its model. */
  private async readPlan(): Promise<NodPlanLeft[] | undefined> {
    const { running } = this;
    if (!running || running.home.problem()) return undefined;
    try {
      this.usageSession ??= (await running.rpc.request("session/new", { cwd: running.home.empty, mcpServers: [] }, 30_000)).sessionId as string;
      running.aside.set(this.usageSession, "");
      await running.rpc.request("session/prompt", { sessionId: this.usageSession, prompt: [{ type: "text", text: "/usage" }] }, 30_000);
      return planLeft(running.aside.get(this.usageSession)!);
    } catch {
      return undefined;
    }
  }

  // MARK: What Antigravity may do

  /** The hook asks this before every tool. */
  private async decide({ conversation, id, tool, args }: GatedCall): Promise<Refusal> {
    const turn = this.active;
    // A call that a stopped turn left behind comes before the model of this one was asked.
    if (!turn || turn.isInterrupted || conversation !== this.session || this.announced !== turn) {
      if (conversation === this.session && (this.isAfterStop || turn?.isInterrupted)) this.refusedLate.add(id);
      return NO_TOOLS;
    }
    this.asked.add(id);
    clearTimeout(this.overdue.get(id));
    if (tool !== "ask_question") this.stepBegan(turn, id, ...shown(tool, args, this.start_.cwd));
    const refusal = await this.judge(turn, id, tool, args);
    if (refusal === undefined && tool === "run_command") await this.showGit();
    if (turn !== this.active || turn.isInterrupted) return "The human stopped this turn.";
    this.steer(turn);
    return refusal;
  }

  private async judge(turn: AcpTurn, id: string, tool: string, args: Params): Promise<Refusal> {
    if (EDITS.has(tool)) return this.judgeEdit(turn, id, tool, args);
    const intent = intentOf(tool, args, this.start_.cwd, this.running!.isSandboxed);
    if (typeof intent === "string") return intent;
    const request = intent && { intent };
    if (!request || request.intent.kind === "read") {
      this.approved.set(id, { args, ...(request && this.approvals === "auto" ? { open: request } : {}) });
      return undefined;
    }
    const verdict = await this.authorize(turn, request);
    if (!verdict.allow) return this.refused(verdict);
    if (request.intent.kind === "shell") {
      turn.commandsSince ??= Date.now();
      this.running!.hasRunCommand = true;
      this.running?.commands.watch();
    }
    this.approved.set(id, { args, ...(verdict.next ? { open: request } : {}) });
    return undefined;
  }

  private async judgeEdit(turn: AcpTurn, id: string, tool: string, args: Params): Promise<Refusal> {
    let edit: FileEdit;
    try {
      edit = planned(tool, args, this.start_.cwd);
    } catch (error) {
      if (error instanceof NoSuchEdit) return error.message;
      throw error;
    }
    const { path: home } = this.running!.home;
    if (isGuarded(edit.path, home, this.session)) return `Nod does not let you change this file: it lies where it is decided what may run without asking. Files of your own go into ${notesFolder(home, this.session)}.`;
    const before = readOr(edit.path);
    const request: ToolRequest = { intent: { kind: "edit", path: edit.path }, edits: [edit] };
    const verdict = await this.authorize(turn, request);
    if (!verdict.allow) return this.refused(verdict);
    if (readOr(edit.path) !== before) return CHANGED;
    this.approved.set(id, { args, edit, before, ...(verdict.next ? { open: request } : {}) });
    return undefined;
  }

  /** In Auto Nod looks first, and leaves to Antigravity what it has nothing against. */
  private authorize(turn: AcpTurn, request: ToolRequest): Promise<Authorization> {
    return turn.callbacks.authorize({ ...request, provider: this.approvals === "auto" ? { mode: "auto", isUndecided: true } : IN_ASK });
  }

  private refused({ interrupt, message }: { message: string; interrupt?: boolean }): Refusal {
    if (interrupt) void this.interrupt();
    return message;
  }

  /** Antigravity's own question comes after the hook's, about the same call. */
  protected async permit({ sessionId, toolCall }: Params): Promise<string> {
    if (sessionId !== this.session || !this.active || this.active.isInterrupted) return "deny";
    const turn = this.active;
    const approval = this.approved.get(toolCall.toolCallId);
    if (!approval && (this.ofStopped.has(toolCall.toolCallId) || this.refusedLate.has(toolCall.toolCallId))) return "deny";
    if (!approval || !Bun.deepEquals(approval.args, toolCall.rawInput ?? {})) {
      this.distrust(`Antigravity wanted to do “${toolCall.title}”, which is not what Nod was asked about.`);
      return "deny";
    }
    if (!approval.open) return "allow";
    const verdict = await turn.callbacks.authorize({ ...approval.open, provider: { mode: "auto", verdict: { decision: "ask", reason: "Antigravity asks you about this one." } } });
    if (turn !== this.active || turn.isInterrupted) return "deny";
    if (verdict.allow) {
      if (approval.edit && readOr(approval.edit.path) !== approval.before) {
        this.say(turn, [{ type: "text", text: CHANGED }]);
        return "deny";
      }
      approval.open = undefined;
      if (approval.args.CommandLine !== undefined) await this.showGit();
      return turn === this.active && !turn.isInterrupted ? "allow" : "deny";
    }
    this.approved.delete(toolCall.toolCallId);
    if (verdict.interrupt) void this.interrupt();
    // Antigravity tells its model only that it was refused, not what the person said.
    else this.say(turn, [{ type: "text", text: verdict.message }]);
    return "deny";
  }

  private expect({ toolCallId: id, title }: Params): void {
    if (this.asked.has(id)) return;
    this.overdue.set(id, setTimeout(() => this.distrust(`Antigravity began “${title}” without asking.`), this.options.patienceMs ?? 20_000));
  }

  protected checkDone({ toolCallId: id, status, title }: Params): void {
    clearTimeout(this.overdue.get(id));
    const approval = this.approved.get(id);
    this.approved.delete(id);
    if (this.active?.isInterrupted) return;
    if (!this.asked.has(id) || (status === "completed" && !approval)) return this.distrust(`Antigravity did “${title}” without asking.`);
    if (status === "completed" && approval?.edit && readOr(approval.edit.path) !== approval.edit.after) return this.distrust(`${basename(approval.edit.path)} is not what you approved.`);
    if (status !== "completed" || !approval?.open || !approval.edit || !this.active) return;
    const { path, after } = approval.edit;
    const note = this.active.callbacks.edited([{ path, before: approval.before, after }]);
    if (note) this.say(this.active, [{ type: "text", text: note }]);
  }

  private async askPerson({ sessionId, toolCallId, requestedSchema }: Params): Promise<Params> {
    const turn = this.active;
    if (!turn || turn.isInterrupted || sessionId !== this.session || !this.approved.has(toolCallId)) return { action: "cancel" };
    const fields = Object.entries<Params>(requestedSchema?.properties ?? {}).filter(([name]) => !name.endsWith("_other"));
    this.questions += 1;
    try {
      const reply = await turn.callbacks.askQuestions(fields.map(([id, field]) => question(id, field)));
      return { action: "accept", content: answersFor(fields, reply.answers, reply.answers ? "" : reply.message) };
    } finally {
      this.questions -= 1;
    }
  }

  // MARK: The rest

  async rewind(mark: string): Promise<EngineSession | undefined> {
    await this.ready();
    return mark === BEGINNING ? this.begin() : this.fork(this.session, mark);
  }

  async restart(): Promise<EngineSession> {
    await this.ready();
    return this.begin();
  }

  private choice(id: string): Params | undefined {
    return this.choices.find((option) => option.id === id);
  }

  private async choose(id: string, value: string): Promise<void> {
    const { configOptions } = await this.call("session/set_config_option", { sessionId: this.session, configId: id, value }, 60_000);
    this.choices = configOptions ?? this.choices;
    if (this.choice(id)?.currentValue !== value) throw new Error(`Antigravity did not change to ${value}.`);
    if (id === "model") this.model = value;
  }

  async setApprovals(approvals: Approvals): Promise<string | undefined> {
    if (approvals === "auto") return this.toAuto();
    if (this.approvals === "auto") await this.switchMode("default");
    this.approvals = "ask";
    if (this.running?.isSandboxed && !this.active) await this.reopen(false);
    return undefined;
  }

  private async toAuto(): Promise<string | undefined> {
    if (this.approvals === "auto") return undefined;
    if (this.offersAuto === false) return NO_AUTO;
    if (!this.running?.isSandboxed && this.active) return "Auto begins with your next message.";
    try {
      if (!this.running?.isSandboxed) await this.reopen(true);
      this.offersAuto = (this.choice("mode")?.options ?? []).some(({ value }: Params) => value === "auto");
      if (!this.offersAuto) throw new Error(NO_AUTO);
      await this.switchMode("auto");
      return undefined;
    } catch (error) {
      if (!this.active) await this.reopen(false);
      return (error as Error).message;
    }
  }

  private async switchMode(mode: "auto" | "default"): Promise<void> {
    this.isSwitching = true;
    if (mode === "auto") this.approvals = "auto";
    try {
      await this.choose("mode", mode);
    } catch (error) {
      if (mode === "auto") this.approvals = "ask";
      throw error;
    } finally {
      this.isSwitching = false;
    }
  }

  private expects(mode: string): boolean {
    return mode === "default" || (mode === "auto" && this.approvals === "auto");
  }

  private leftAuto(): void {
    this.approvals = "ask";
    this.onProblem?.("Antigravity left its Auto, so Nod asks you for the rest of this turn.");
  }

  /** The same conversation in a new start of the program. */
  private async reopen(isSandboxed: boolean): Promise<EngineSession | undefined> {
    const { isEmpty, endMark } = this;
    this.approvals = "ask";
    this.wantsSandbox = isSandboxed;
    this.lost();
    await this.shut();
    this.start_.resumeMark = endMark;
    const session = await this.ready();
    this.isEmpty = isEmpty;
    return session;
  }

  /** In the rules it had, so that Auto needs no second start. */
  protected override async openAgain(): Promise<EngineSession | undefined> {
    return this.reopen(this.running?.isSandboxed === true).catch(() => undefined);
  }

  async setModel(model: string): Promise<void> {
    if (!this.isReady) this.model = model;
    else {
      const usable = this.usable();
      const chosen = model === "default" ? usable[0] : usable.find(({ id }) => id === model);
      if (!chosen) throw new Error(`Your Antigravity sign-in does not offer ${model}.`);
      await this.choose("model", chosen.id);
    }
  }

  async setEffort(effort?: NodEffort): Promise<void> {
    this.effort = effort;
    if (effort && (await this.efforts()).includes(effort)) await this.choose("thought_level", effort);
  }

  async efforts(): Promise<NodEffort[]> {
    const offered = new Set(this.choice("thought_level")?.options.map(({ value }: Params) => value));
    return efforts.filter((effort) => offered.has(effort));
  }

  private usable(): ModelListing[] {
    return geminiModels(this.choice("model"));
  }

  async listModels(): Promise<ModelListing[]> {
    if (this.running) return this.usable();
    await this.prepare();
    const running = await this.launch();
    try {
      const { sessionId, configOptions } = await running.rpc.request("session/new", { cwd: running.home.empty, mcpServers: [] }, 60_000).catch(explained);
      running.home.forget(sessionId);
      return geminiModels(configOptions?.find(({ id }: Params) => id === "model"));
    } finally {
      await running.close();
    }
  }

  /** Google was not asked yet whether its plans may answer what no person asked. */
  async ask(): Promise<string> {
    throw new NoJudge("Antigravity answers only what you ask it in a chat.", "With Antigravity, Auto asks you about everything that no fixed rule settles.");
  }
}

const USED_UP = /RESOURCE_EXHAUSTED|quota|exhausted your capacity|(usage|rate).?limit/i;
const MAY_STILL_RUN =
  "Antigravity is gone, and Nod could not find out whether a command it started still runs. Look for it in Activity Monitor or with ps, then send your message to go on.";
const REFUSALS =
  'When you read "tool call denied by pre-tool hook", the words after it say who decided: the human, or Nod by its rules. Tell the human it in those terms, such as "You refused the command", and do not mention a hook.';
const OTHER_MODE = "Antigravity changed to a mode in which it does not ask.";
const CHANGED = "The file changed while this edit waited for review, so it was not made. Read it again, then make your edit again.";
const IN_ASK = { mode: "ask" } as const;
const NO_AUTO = "Antigravity does not offer its own Auto to your sign-in, so this chat stays on Ask. Commands that only read, and everyday work with git, still run without a question.";
const UNCHECKED = "Antigravity went to work without Nod’s check in place.";
const AWAKE_MS = 3000;
const NO_TOOLS = "Nod allows no tools here.";

const startsServers = (file: string) =>
  `This project starts tool servers of its own (${file}). Antigravity would run them before you were asked, so Nod did not start it. Remove that file, or choose another model for this chat.`;

function unlike(what: string): EngineStop {
  return new EngineStop({
    kind: "engineUnavailable",
    message: `Antigravity did not start the way Nod needs it to ask you before it acts (${what}), so Nod did not send anything. Choose another model for this chat.`,
  });
}

function explained(error: Error): never {
  throw error instanceof RpcError && error.code === -32000 ? signedOut("antigravity") : error;
}

function listenAside({ rpc, offered, aside }: Running, next: RpcChild["onNotification"] = () => {}): void {
  rpc.onNotification = (method, params) => {
    const { sessionId, update } = params;
    if (update?.sessionUpdate === "available_commands_update") offered.set(sessionId, (update.availableCommands ?? []).map(({ name }: Params) => name));
    if (!aside.has(sessionId)) next(method, params);
    else if (update?.sessionUpdate === "agent_message_chunk") aside.set(sessionId, aside.get(sessionId)! + (update.content?.text ?? ""));
  };
}

/** Models of other companies cost the same plan more, and an orchestrator starts agents of its own. */
export function geminiModels(option: Params | undefined): ModelListing[] {
  return (option?.options ?? []).filter(({ value }: Params) => /^gemini-/.test(value) && !/orchestrator/.test(value)).map(({ value, name }: Params) => ({ id: value, name }));
}

function tokens(usage: Params | undefined): { input: number; output: number } {
  const { inputTokens = 0, cachedReadTokens = 0, cachedWriteTokens = 0, outputTokens = 0 } = usage ?? {};
  return { input: inputTokens + cachedReadTokens + cachedWriteTokens, output: outputTokens };
}

/** What `/usage` says about the Gemini models, whose limits are not those of the others. */
export function planLeft(text: string): NodPlanLeft[] | undefined {
  const [, group = ""] = /^- \*\*Gemini Models\*\*\n((?:[ \t]+.*(?:\n|$))*)/m.exec(text) ?? [];
  const windows: [NodPlanLeft["window"], string][] = [["fiveHours", "Five Hour"], ["week", "Weekly"]];
  const found = windows.flatMap(([window, name]): NodPlanLeft[] => {
    const [, percent, day] = new RegExp(`${name} Limit Remaining: (\\d+(?:\\.\\d+)?)%(?: \\(resets (\\d{4}-\\d\\d-\\d\\d \\d\\d:\\d\\d))?`).exec(group) ?? [];
    if (percent === undefined) return [];
    const resets = day ? new Date(day.replace(" ", "T")) : undefined;
    return [{ window, left: Math.min(1, Number(percent) / 100), ...(resets && !Number.isNaN(resets.getTime()) ? { resetsAt: resets.toISOString().replace(".000Z", "Z") } : {}) }];
  });
  return found.length > 0 ? found : undefined;
}

/** Antigravity turns a call with wrong arguments away by itself, before any hook, and says so in its first word on it. */
const wasNeverStarted = ({ status, rawOutput }: Params): boolean => status === "failed" && typeof rawOutput === "string" && rawOutput.startsWith("invalid arguments:");

/** A command puts its words in `rawOutput` alone, and a refusal says first that it came from a hook. */
function said({ content, rawOutput }: Params): Params[] {
  const refusal = typeof rawOutput === "string" && /^tool call denied by pre-tool hook: ([\s\S]*)/.exec(rawOutput)?.[1];
  if (refusal) return [{ type: "content", content: { type: "text", text: refusal } }];
  const texts = (content ?? []).filter(({ type }: Params) => type === "content");
  if (texts.length > 0 || typeof rawOutput?.output !== "string") return texts;
  return [{ type: "content", content: { type: "text", text: rawOutput.output.replaceAll("\r\n", "\n") } }];
}

const COMMAND_FIELDS = new Set(["CommandLine", "Cwd", "WaitMsBeforeAsync", "IsDaemon", "NotificationTimeoutSeconds", "toolSummary"]);

function commandProblem(args: Params, isSandboxed: boolean): string | undefined {
  if (typeof args.CommandLine !== "string") return "This command is not complete, so it was not run.";
  if (args.Cwd !== undefined && !(typeof args.Cwd === "string" && isAbsolute(args.Cwd))) return "Cwd has to be a full path, so this was not run.";
  const unknown = Object.keys(args).filter((name) => !COMMAND_FIELDS.has(name) && !(isSandboxed && name === "BypassSandbox" && typeof args[name] === "boolean"));
  return unknown.length > 0 ? `Nod does not know what ${unknown.join(", ")} does to a command, so it was not run. Leave it out.` : undefined;
}

/** The folder is part of the question, so that nothing allowed in this one runs unasked in another. */
const commandIn = ({ CommandLine, Cwd }: Params, cwd: string): string => inFolder(String(CommandLine), typeof Cwd === "string" ? Cwd : undefined, cwd);

/** What a tool wants to do; undefined for one that only looks or asks, and words for one Nod does not let through. */
function intentOf(tool: string, args: Params, cwd: string, isSandboxed: boolean): ToolRequest["intent"] | string | undefined {
  switch (tool) {
    case "read_file":
      return { kind: "read", path: String(args.Path) };
    case "ask_question":
      return undefined;
    case "run_command":
      return commandProblem(args, isSandboxed) ?? { kind: "shell", command: commandIn(args, cwd), cwd, ...(args.BypassSandbox === true ? { leavesSandbox: true } : {}) };
    case "manage_task":
      return ["list", "status", "kill"].includes(args.Action) ? undefined : "Nod does not let you type into a running command. Start it again with what it needs.";
  }
  const mcp = mcpCall(tool, args);
  return mcp ? { kind: "mcp", server: mcp.server, tool: mcp.tool } : `Nod does not know the tool ${tool}, so it was not run.`;
}

function mcpCall(tool: string, args: Params): { server: string; tool: string; input: unknown } | undefined {
  if (tool === "call_mcp_tool" && args.ServerName === serverName && typeof args.ToolName === "string") return { server: serverName, tool: args.ToolName, input: args.Arguments ?? {} };
  const prefix = `mcp_${serverName}_`;
  return tool.startsWith(prefix) ? { server: serverName, tool: tool.slice(prefix.length), input: args } : undefined;
}

function shown(tool: string, args: Params, cwd: string): [string, unknown] {
  const mcp = mcpCall(tool, args);
  if (mcp) return [`mcp__${mcp.server}__${mcp.tool}`, mcp.input];
  if (tool === "run_command") return ["bash", { command: commandIn(args, cwd), description: args.toolSummary }];
  if (tool === "read_file") return ["read", { path: String(args.Path) }];
  if (EDITS.has(tool)) return ["edit", { path: String(args.Path) }];
  return [tool, args];
}

const optionsOf = (field: Params): Params[] => field.oneOf ?? field.items?.oneOf ?? field.items?.anyOf ?? (field.enum ?? field.items?.enum ?? []).map((name: string) => ({ const: name, title: name }));

function question(id: string, field: Params): NodQuestion {
  return { id, text: field.title ?? field.description ?? "", multiple: field.type === "array", options: optionsOf(field).map(({ title, const: value }) => ({ label: title ?? value })) };
}

function answersFor(fields: [string, Params][], answers: NodAnswer[] | undefined, message: string): Params {
  const content: Params = {};
  for (const [id, field] of fields) {
    const choices = answers ? (answers.find(({ questionID }) => questionID === id)?.choices ?? []) : [message];
    const picked = choices.flatMap((choice) => optionsOf(field).find(({ title, const: value }) => (title ?? value) === choice)?.const ?? []);
    const own = choices.filter((choice) => !optionsOf(field).some(({ title, const: value }) => (title ?? value) === choice));
    if (picked.length > 0) content[id] = field.type === "array" ? picked : picked[0];
    if (own.length > 0) content[`${id}_other`] = own.join("\n");
  }
  return content;
}
