import { spawn } from "node:child_process";
import { randomUUID } from "node:crypto";
import { existsSync } from "node:fs";
import { homedir } from "node:os";
import { dirname, isAbsolute, join, resolve } from "node:path";
import {
  CopilotClient,
  ModelSwitchConfirmationRequiredError,
  RuntimeConnection,
  type CopilotClientOptions,
  type CopilotSession,
  type SessionOptionsBase,
  type Model,
  type PermissionRequest,
  type PermissionRequestResult,
  type SessionEvent,
} from "@microsoft/copilot-sdk";
import { ContextTooSmall } from "./engine";
import type {
  Approvals,
  Engine,
  EngineFailure,
  EngineSession,
  EngineStart,
  FileEdit,
  ModelListing,
  ToolRequest,
  TurnCallbacks,
  TurnResult,
} from "./engine";
import { isTooLong } from "./engine";
import type { LeftOut } from "./instructionChoice";
import { realPath } from "./permissions";
import { endWithAllBelow } from "./processes";
import { isAlive } from "./editClaims";
import type { ProviderVerdict, ToolIntent } from "./permissions";
import { lend, onlyHeard, stepToAsk, withFolder, type HookFile } from "./copilotHooks";
import { PersonHooks, readHooks } from "./personHooks";
import { serverName } from "./mcp";
import { copilotGraphcodeTools, copilotMcpServers, copilotToolPrefix, type McpMount } from "./mcpServers";
import { efforts, wireDate, type NodAttachment, type NodContext, type NodEffort, type NodPlanLeft, type NodSignInStep, type NodToolServer } from "./protocol";
import { sizeFor } from "./contextSize";
import { CLOSE_MS, endedLine, StopLimit, type StopWaits } from "./stopLimit";
import { HungServers, markOf } from "./hungServers";
import type { GraphcodeTool } from "./mcp/tools";
import { heldLine, ServerStart, waitForServer, waitToolName, missingLine, namesForAgent } from "./serverStart";
import { ServerTools } from "./serverTools";
import { ToolServers, type ServerSource, type ToolServersOptions } from "./toolServers";
import { summarizeResult } from "./tools";

interface ActiveTurn {
  callbacks: TurnCallbacks;
  lastMessage: string;
  streamed: Set<string>;
  failure?: EngineFailure;
  interrupted: boolean;
  /** Copilot has taken the abort, and begins nothing more in this turn. */
  isAborted?: boolean;
  /** The end of all work was reported. */
  isAllOver?: boolean;
  goesOn?: string[];
  premiumCounted: boolean;
  /** What the person said meanwhile, until Copilot has it in the conversation. */
  unheard: string[];
  /** Copilot works on the message. */
  isOut: boolean;
  text: string;
  prompt?: string;
  /** What Copilot calls this turn's message. */
  messageID?: string;
  /** Copilot has reported this turn's own message. What it does before that belongs to an earlier turn. */
  isHeard?: boolean;
  /** It waits for the end of what was before. */
  isUnsent?: boolean;
  /** Nod ended it, for a Stop or a refusal. Copilot also calls a turn aborted that nobody ended. */
  isStopped?: boolean;
  /** The message that a hook of the person refused while this turn waited, which can be one of an earlier turn. */
  refusal?: { id?: string; reason: string; isOver?: boolean };
  /** Copilot worked or was aborted without a word of having the message, and nothing is shown of the turn. */
  isUnconfirmed?: boolean;
  /** Its last words had no step with them, so Copilot goes on only when something new comes. */
  isResting?: boolean;
  /** What ended in the background since its last step began, and is not yet told to the model. */
  ended?: "left" | "own";
  /** The end of a command from before a Stop made Copilot go on with what was stopped. */
  isWoken?: boolean;
  /** Copilot was made to go on while a server was starting. Until its own turn ends, it has the tools of none. */
  isWithoutServers?: boolean;
  /** That, for the step it is held for now. */
  wasLetGo?: boolean;
  /** Letting go, until Copilot says whether anything was held. */
  lettingGo?: Promise<void>;
  /** What Nod sent so that the tools come. */
  bringing?: string;
  /** Those whose tools the agent has heard are not there. */
  told: Set<string>;
  /** Those the agent waits for or has waited for. Another one that starts now would hold its next step. */
  waitedFor: Set<string>;
  /** Since when the next step may start: since the message, or since the last tool of the step before. */
  waitsSince?: number;
  out: ReturnType<typeof Promise.withResolvers<void>>;
  stopped: AbortController;
  /** Those of them that Copilot has not even answered for. */
  onTheWay: Set<string>;
  /** Copilot had ended its turn before it got what is on the way. It begins one of its own with that. */
  isIdle: boolean;
  idleLimit?: ReturnType<typeof setTimeout>;
  /** What Copilot heard since then, until it begins. */
  heardIdle: string[];
  resolve: (result: TurnResult) => void;
}

/** What a newer runtime may switch on by itself stays as it was: it can cost more, or run something nobody was asked about. */
const asBefore = {
  // Without one, the model's own preference counts, which can be the long and dearer one.
  inference: { contextTier: "default" },
  tools: {
    programmaticToolCalling: { enabled: false },
    imageGeneration: { enabled: false },
    manageScheduleEnabled: false,
    excludedTools: ["run_dynamic_workflow", "dynamic_workflows_manage"],
  },
  skills: { includedBuiltinSkills: [] },
  // A project's hook files run commands before anyone is asked.
  hooks: { enableRepositoryHooks: false },
  extensions: { enabled: false, requireRepositoryTrust: true },
} satisfies Partial<SessionOptionsBase>;

export interface CopilotEngineOptions {
  /** A token from Nod's Keychain entry; without it the Copilot CLI's own login is used. */
  githubToken?: string;
  /** The Copilot runtime to spawn; the SDK's bundled one when absent. */
  cliPath?: string;
  /** The runtime's environment at each start; this process's when absent. */
  env?: () => Record<string, string | undefined>;
  /** Keeps a tool server's sign-in for later chats, where Copilot CLI keeps its own. Needs a Keychain: without one it would lie in a plain file. */
  keepsSignIns?: boolean;
  serverWaits?: { message?: number; start?: number; hung?: number; tool?: number };
  /** Where it is kept which tool servers hung. Without it each one starts by itself. */
  hungServers?: string;
  /** Where it is kept what each tool server offered when it was last up. */
  serverTools?: string;
  /** A folder of Nod's own for the hooks in the person's Copilot settings. Without it only their hook files run. */
  settingsHooks?: string;
  /** How long Copilot has, after its turn, to get a message that is on its way. To begin with it, it has twelve times that. */
  beginsWithinMs?: number;
  /** How long Copilot has to stop, and to end when the chat closes. */
  stopWaits?: StopWaits;
  /** Opens a sign-in page. */
  openPage?: (address: string) => void;
  signInWaits?: ToolServersOptions["waits"];
  /** Tests pass a fake client to see the config a session opens with. */
  client?: (options: CopilotClientOptions) => CopilotClient;
}

/**
 * The GitHub Copilot SDK engine. Copilot asks permission through one handler for every
 * shell, write, URL and MCP request, so the gate sits there; a write carries the file's
 * new contents, which is all hunk staging needs. What the person says meanwhile goes to the
 * running turn as a message of their own, once no tool runs; mail of other loops rides
 * `onPostToolUse`'s `additionalContext`, which Copilot puts into the tool's result.
 */
export class CopilotEngine implements Engine {
  readonly kind = "copilot" as const;
  readonly canFork = true;
  readonly reportsHelpers = false;
  readonly picksModel = true;
  onContextRefused?: (goesOnWith: NodContext) => void;
  onProblem?: (message: string) => void;
  leftRunning?: (pid: number, serversBegan?: number[]) => Promise<boolean>;
  private serversBegan: number[] = [];
  private client?: CopilotClient;
  private session?: CopilotSession;
  private start_?: EngineStart;
  private turn?: ActiveTurn;
  /** The shortening somebody asked for, while it lasts. */
  private compacting?: Promise<void>;
  private model = "";
  private isModelOpen = false;
  private isWrittenIn = false;
  /** Copilot has a message in this conversation, and so has kept it. */
  private isKept = false;
  /** The conversation of a Copilot that Nod had to end, until the next message opens it again. */
  private ended?: string;
  private whyNot?: EngineFailure;
  /** Before a turn Copilot is told whether it has to ask, and a Stop can come then. */
  private isAsking = false;
  /** Something ran in the background since this Copilot began. */
  private hasBackground = false;
  /** A stopped turn ended before its end of all work was reported, and that can still come. */
  private isEndOwed = false;
  /** Nod ended a turn that Copilot had not begun. */
  private hasGivenUp = false;
  /** What was stopped must not go on by itself. */
  private wasStopped = false;
  /** The commands a Stop left running. Undefined when Copilot did not say which. */
  private leftByStop?: Set<string> = new Set();
  private aborting?: Promise<void>;
  /** Copilot works on something that is not the message of the turn at work. */
  private isElsewhere = false;
  private readonly stopLimit: StopLimit;
  private effort?: NodEffort;
  private context?: NodContext;
  /** A tool ran in this turn, so sending its message once more could do something twice. */
  private hasWorked = false;
  /** Whether what the model holds was chosen with `context`; a model with one size, and one Copilot picks, get none. */
  private isLong = false;
  private tokens = { input: 0, output: 0 };
  private premiumRequests = 0;
  private contextUsed = 0;
  contextWindow?: number;
  private tools = new Map<string, { name: string; at: number; shownIn?: ActiveTurn }>();
  /** Copilot folds `additionalContext` into the tool's result; it is cut back out for the card. */
  private injected: string[] = [];
  /** What the person allowed, for the agent, which otherwise takes it for something nobody was asked about. */
  private answered: string[] = [];
  /** Servers Copilot started by itself that have not answered yet. */
  private readonly strays = new Set<string>();
  /** Since when each server is starting. */
  private readonly pending = new Map<string, number>();
  /** Keyed by the very object the SDK hands to `onPermissionRequest`, so that no verdict can count for another request. */
  private verdicts = new WeakMap<object, ProviderVerdict>();
  private config: SessionOptionsBase = {};
  private starting?: ServerStart;
  private hung?: HungServers;
  private offers?: ServerTools;
  startedWithout?: string;
  private personHooks?: PersonHooks;
  /** Steps of this turn that the person was asked about before Copilot came with its own question. */
  private readonly askedAlready = new Set<string>();
  private marks = new Map<string, string>();
  /** What the agent calls each of them. */
  private names = new Map<string, string>();
  private readonly retries = new Map<string, ReturnType<typeof setTimeout>>();
  /** Servers that were not started, until the agent has heard of it. */
  private untold: string[] = [];
  /** Resolves with the first message of the session. */
  private comes = Promise.withResolvers<void>();
  /** Those the agent was told are still starting, and has not waited for since. */
  private readonly toldComing = new Set<string>();
  private readonly serverStates = new Map<string, string>();
  /** Which server a tool belongs to, by the name the model calls it. */
  private servers = new Map<string, string>();
  private toolServers?: ToolServers;
  private readonly putAwayServers = new Set<string>();
  /** When a sign-in made elsewhere was last looked for. */
  mark?: string;
  leftOut?: LeftOut;
  planLeft?: NodPlanLeft[];
  onToolServers?: (servers: NodToolServer[]) => void;

  constructor(private readonly options: CopilotEngineOptions) {
    this.stopLimit = new StopLimit((isClosing) => this.endSilent(isClosing), options.stopWaits);
  }

  async start(start: EngineStart): Promise<EngineSession> {
    this.start_ = start;
    this.isWrittenIn ||= start.resume !== undefined || start.forkFrom !== undefined;
    this.effort = start.effort;
    this.context = start.context;
    const client = this.client ?? this.makeClient(start.cwd);
    if (!this.client) await client.start();
    this.client = client;
    this.isLong = await this.takesLong(start.model);
    this.hung = this.options.hungServers ? new HungServers(this.options.hungServers, this.options.serverWaits?.hung) : undefined;
    this.offers = this.options.serverTools ? new ServerTools(this.options.serverTools) : undefined;
    const mcpServers = copilotMcpServers(start.mcp ?? { graphcode: [], servers: {} });
    const startable = await serversToStart(client, start.cwd, mcpServers);
    const env = this.options.env?.() ?? process.env;
    const resume = start.resume ?? (start.forkFrom ? await this.copy(client, start.forkFrom, start.forkAt) : undefined);
    const { directories, takeAway } = await this.handOnHooks(client, start.cwd, env);
    this.marks = new Map(Object.entries(startable).map(([name, settings]) => [name, markOf(name, settings, env, start.cwd)]));
    this.names = namesForAgent([...this.marks.keys()]);
    const config: SessionOptionsBase = {
      model: start.model,
      workingDirectory: start.cwd,
      ...asBefore,
      events: { streaming: true },
      inference: this.inference(start.effort),
      // Appended, it would stand after the project's instructions and count for more.
      systemMessage: start.systemAppend ? { mode: "customize", sections: { custom_instructions: { action: (found) => `${start.appendBeside?.(found) ?? start.systemAppend}\n\n${found}` } } } : undefined,
      permissions: { onRequest: (request) => this.onPermission(request) },
      interaction: {
        onUserInputRequest: async ({ question, choices }) => {
          const turn = this.turnAtWork();
          if (!turn) return { answer: "No turn is running.", wasFreeform: true };
          const reply = await turn.callbacks.askQuestions([
            { id: "1", text: question, multiple: false, options: (choices ?? []).map((label) => ({ label })) },
          ]);
          const answer = reply?.answers?.[0]?.choices.join(", ");
          if (answer === undefined) return { answer: reply && !reply.answers ? reply.message : "Decide yourself.", wasFreeform: true };
          return { answer, wasFreeform: !choices?.includes(answer) };
        },
      },
      tools: { ...asBefore.tools, definitions: copilotGraphcodeTools([...(start.mcp?.graphcode ?? []), ...(Object.keys(startable).length > 0 ? [this.waitTool()] : [])]) },
      mcp: {
        servers: mcpServers,
        // Copilot holds a message until every server has answered, so they are switched on beside it.
        disabledServers: Object.keys(startable),
        oauthTokenStorage: this.options.keepsSignIns ? "persistent" : "in-memory",
      },
      // The person's own hooks, which Copilot no longer looks for by itself; they can forbid a command.
      hooks: { ...asBefore.hooks, directories, handlers: {
        onUserPromptSubmitted: async ({ prompt }) => {
          const additionalContext = [await this.serversLine(prompt), heldLine(this.untold.splice(0).map((name) => this.names.get(name)!))].filter(Boolean).join("\n\n");
          return additionalContext ? { additionalContext } : undefined;
        },
        onPreToolUse: ({ toolName, toolArgs }) => this.askAbout(toolName, toolArgs),
        onPostToolUse: async ({ sessionId, agentId, toolCallId }) => {
          // A helper's tools come here as well, and nothing of this is for a helper.
          const isOwn = !agentId && sessionId === this.session?.sessionId;
          if (isOwn && [...this.tools.keys()].every((id) => id === toolCallId)) await this.sayInTime();
          const note = [...this.answered.splice(0), isOwn && this.turn?.isWithoutServers ? await this.serversLine() : undefined, isOwn ? this.turnAtWork()?.callbacks.takeSteer("others") : undefined].filter(Boolean).join("\n\n");
          if (!note) return undefined;
          this.injected.push(note);
          return { additionalContext: note };
        },
      } },
    };
    this.config = config;
    const session = await (resume ? client.resumeSession(resume, config) : client.createSession({ ...config, sessionId: randomUUID() })).finally(takeAway);
    await leaveOut(session, start.cwd, this.leftOut);
    this.use(session);
    this.isKept = resume !== undefined;
    this.isModelOpen = start.model === undefined;
    this.model = start.model ?? (await this.currentModel()) ?? "default";
    return { conversationID: this.session!.sessionId, model: this.model };
  }

  get openConversation(): string | undefined {
    return this.session?.sessionId ?? this.ended;
  }

  get isReady(): boolean {
    return this.ended === undefined;
  }

  /** Opens the conversation again after Nod had to end Copilot. */
  async wake(): Promise<EngineSession | undefined> {
    if (this.stopLimit.at) await this.compacting;
    if (!this.ended) return undefined;
    this.whyNot = undefined;
    try {
      return await this.openAgain(this.ended);
    } catch (error) {
      this.whyNot = classify(error);
      throw error;
    }
  }

  private use(session: CopilotSession): void {
    this.session = session;
    this.hasBackground = false;
    this.isEndOwed = false;
    this.wasStopped = this.isElsewhere = false;
    this.leftByStop = new Set();
    this.toolServers?.close();
    this.toolServers = new ToolServers({
      login: async (name) => (await session.rpc.mcp.oauth.login({ serverName: name, clientName: "GraphCode", callbackSuccessMessage: "You can go back to GraphCode." })).authorizationUrl,
      source: (name) => this.sourceOf(session, name),
      open: this.options.openPage ?? openInBrowser,
      report: (servers) => this.onToolServers?.(servers),
      start: (name) => {
        this.comes.resolve();
        this.startAgain(name);
      },
      isClosed: !this.options.keepsSignIns || this.start_?.isUnattended === true,
      isUnattended: this.start_?.isUnattended === true,
      putAway: this.start_?.putAwayServers ?? this.putAwayServers,
      waits: this.options.signInWaits,
    });
    session.on((event) => {
      if (this.session === session) this.onEvent(event);
    });
    this.starting?.close();
    this.starting = undefined;
    this.forgetRetries();
    this.toldComing.clear();
    this.serverStates.clear();
    this.comes = Promise.withResolvers();
    const names = this.config.mcp?.disabledServers;
    if (!names?.length) return;
    const { mcp, tools } = session.rpc;
    const held = names.filter((name) => this.hung?.has(this.marks.get(name) ?? ""));
    this.untold = [...held];
    for (const name of held) {
      this.toolServers.hold(name);
      this.tryLater(name);
    }
    const starting = new ServerStart([...names], {
      held,
      start: (serverName) => {
        this.serversBegan.push(performance.now());
        return mcp.enable({ serverName });
      },
      mayStart: (name) => !this.turn || (this.turn.isOut && (this.turn.waitedFor.size === 0 || this.turn.waitedFor.has(name))),
      gaveUp: (name) => this.toolServers?.didNotStart(name),
      limit: this.options.serverWaits?.start,
    });
    this.starting = starting;
    // Before this Copilot has nothing yet to switch a server on in. The first message goes first: one that finds a server
    // starting is held, and once let go it has the tools of none.
    void tools.initializeAndValidate().then(() => this.whenMessageIsOut()).then(() => starting.run()).catch(() => {});
  }

  /**
   * Copilot holds a message, and each further step of a turn, until a server that is starting has answered,
   * and lets go only of what it already has. Until that server has answered or failed, what is let go has the
   * tools of no server, so one of ours gets a moment; one that Copilot started by itself gets none.
   * A stop ends nothing that is held.
   */
  private async letGo(): Promise<void> {
    const { turn, session } = this;
    const patience = this.options.serverWaits?.message ?? 4000;
    let stoppedAt: number | undefined;
    while (turn && this.turn === turn && this.session === session) {
      const { waitsSince } = turn;
      if (turn.interrupted) stoppedAt ??= Date.now();
      const isLate = (since?: number) => since !== undefined && Date.now() - since > patience;
      // Let go before it has the abort, Copilot asks the model once more and can run what that answers.
      const canEnd = turn.isAborted || (stoppedAt !== undefined && Date.now() - stoppedAt > 1000);
      if (session && (turn.interrupted ? canEnd : (waitsSince !== undefined && (this.strays.size > 0 || !this.starting || isLate(waitsSince) || [...this.pending.values()].some(isLate))))) await (turn.lettingGo = this.goOn(session, turn));
      await new Promise((resolve) => setTimeout(resolve, 100));
    }
  }

  private async goOn({ rpc }: CopilotSession, turn: ActiveTurn): Promise<void> {
    const done = await rpc.mcp.moveLoadingToBackground().catch(() => undefined);
    if (!done?.movedToBackground) return;
    turn.isWithoutServers = turn.wasLetGo = true;
    // Tools it had are gone as well.
    for (const name of turn.told) if (this.serverStates.get(name) === "connected") turn.told.delete(name);
  }

  /** What the agent has to know about tools that are not there, each once in a turn. `prompt` is the message it is said with. */
  private async serversLine(prompt?: string): Promise<string | undefined> {
    const { turn } = this;
    // Copilot asks for this as soon as it goes on, which can be before it says that it was held.
    await Promise.race([turn?.lettingGo, new Promise((resolve) => setTimeout(resolve, 1000))]);
    if (turn?.bringing) {
      if (turn.bringing !== prompt) return undefined;
      turn.bringing = undefined;
      // It can have been held and let go once more.
      turn.isWithoutServers = turn.wasLetGo === true;
    }
    const { serversComing } = this;
    const missing = [...this.marks.keys()].filter((name) => !turn?.told.has(name) && (serversComing.includes(name) || (turn?.isWithoutServers && this.serverStates.get(name) === "connected")));
    for (const name of missing) {
      this.toldComing.add(name);
      turn?.told.add(name);
    }
    return missingLine(missing.map((name) => ({ name: this.names.get(name)!, offer: this.offers?.of(this.marks.get(name)!) })), copilotToolPrefix + waitToolName);
  }

  /** Copilot looks for its tools anew with each message, so one of Nod's own brings them into the same turn of Nod. */
  private async bringTools(session: CopilotSession, turn: ActiveTurn, name: string): Promise<boolean> {
    if (!turn.isWithoutServers || turn.interrupted) return false;
    if (turn.bringing) return true;
    turn.bringing = `[Nod] ${name} is ready. Go on with what the last message asked for.`;
    await session.send({ prompt: turn.bringing, mode: "enqueue" });
    return true;
  }

  private async learn(session: CopilotSession, serverName: string, mark: string): Promise<void> {
    if (!this.offers) return;
    const { tools } = await session.rpc.mcp.listTools({ serverName });
    this.offers.learn(mark, tools);
  }

  /** Nobody clicks in an unattended loop, and a chat can stay open for days. */
  private tryLater(name: string): void {
    clearTimeout(this.retries.get(name));
    const left = this.hung?.left(this.marks.get(name) ?? "") ?? 0;
    if (left === 0) return;
    const retry = setTimeout(() => {
      // Another chat may have tried in the meantime.
      if (this.hung?.has(this.marks.get(name) ?? "")) return this.tryLater(name);
      this.startAgain(name);
    }, left);
    retry.unref();
    this.retries.set(name, retry);
  }

  private forgetRetries(): void {
    for (const retry of this.retries.values()) clearTimeout(retry);
    this.retries.clear();
  }

  private startAgain(name: string): void {
    this.untold = this.untold.filter((one) => one !== name);
    // Else a wait takes the end of the last start for this one's.
    this.serverStates.delete(name);
    this.starting?.again(name);
  }

  private async whenMessageIsOut(): Promise<void> {
    if (!this.turn) await this.comes.promise;
    const { turn } = this;
    if (turn && !turn.isOut) await turn.out.promise;
  }

  /** Tool servers whose tools may still come by themselves. */
  get serversComing(): string[] {
    return this.starting?.coming ?? [];
  }

  private waitTool(): GraphcodeTool {
    return {
      name: waitToolName,
      description: "Waits, at most 45 seconds, for a tool server whose tools Nod has said are not there yet. Only when the message needs that server, and then before anything else.",
      inputSchema: { type: "object", properties: { server: { type: "string", description: "Its name, as Nod said it" } }, required: ["server"] },
      readOnly: true,
      handler: async ({ server }) => {
        const { turn, session } = this;
        const wanted = [...this.names].find(([, name]) => name === server)?.[0] ?? "";
        const isTold = this.toldComing.delete(wanted);
        if (isTold) {
          turn?.waitedFor.add(wanted);
          this.starting?.hurry(wanted);
        }
        const answer = await waitForServer(String(server), {
          isTold,
          isHeld: () => this.pending.size > 0,
          bring: async () => !!turn && !!session && this.bringTools(session, turn, String(server)),
          state: () => this.serverStates.get(wanted),
          isOver: () => !turn || turn.interrupted || this.turn !== turn || this.session !== session,
          limit: this.options.serverWaits?.tool,
          settle: this.options.signInWaits?.settle,
        });
        if (answer.isError) turn?.waitedFor.delete(wanted);
        return answer;
      },
    };
  }

  get toolServersNow(): NodToolServer[] {
    return this.toolServers?.now() ?? [];
  }

  signInServer(id: string, step: NodSignInStep): void {
    if (!this.toolServers) throw new Error("Copilot session is not running.");
    this.toolServers.signIn(id, step);
  }

  /** Copilot's list does not say it. Only what is surely the person's own counts as that. */
  private async sourceOf(session: CopilotSession, name: string): Promise<ServerSource> {
    const project = this.start_?.mcp?.servers[name];
    if (project) return { from: "project", ...("url" in project ? { url: project.url } : {}) };
    const client = this.client!;
    const [{ servers: listed }, { servers: found }, { servers: own }] = await Promise.all([
      session.rpc.mcp.list(),
      client.rpc.mcp.discover({ workingDirectory: this.start_!.cwd }),
      client.rpc.mcp.config.list(),
    ]);
    const server = listed.find((one) => one.name === name);
    if (server?.sourcePlugin || server?.owned || server?.source === "plugin") return { from: "plugin", ...(server.url ? { url: server.url } : {}) };
    const places = found.filter((one) => one.name === name);
    const { url } = (own[name] ?? {}) as { url?: string };
    return places.length === 1 && places[0]!.source === "user" && url ? { from: "settings", url } : { from: "unknown" };
  }

  private async copy(client: CopilotClient, sessionId: string, toEventId?: string): Promise<string> {
    return (await client.rpc.sessions.fork({ sessionId, ...(toEventId ? { toEventId } : {}) })).sessionId;
  }

  async rewind(mark: string): Promise<undefined> {
    await this.wake();
    if (!this.session) throw new Error("Copilot session is not running.");
    await this.session.rpc.history.truncate({ eventId: mark });
    this.mark = undefined;
  }

  async restart(): Promise<EngineSession> {
    await this.wake();
    const old = this.session;
    const { directories, takeAway } = await this.handOnHooks(this.client!, this.config.workingDirectory!, this.options.env?.() ?? process.env);
    const session = await this.client!.createSession({
      ...this.config,
      hooks: { ...this.config.hooks, directories },
      model: this.isModelOpen ? undefined : this.model,
      inference: this.inference(this.effort),
      sessionId: randomUUID(),
    }).finally(takeAway);
    await leaveOut(session, this.config.workingDirectory!, this.leftOut);
    this.use(session);
    this.mark = undefined;
    this.contextUsed = 0;
    await old?.disconnect().catch(() => {});
    return { conversationID: session.sessionId, model: this.model };
  }

  async renew(servers: McpMount["servers"]): Promise<EngineSession | undefined> {
    const { start_: start } = this;
    const resume = this.openConversation ?? start?.resume;
    if (!resume || !start) return undefined;
    await this.shut();
    this.client = undefined;
    this.session = undefined;
    return this.openAgain(resume, servers);
  }

  private async openAgain(resume: string, servers = this.start_!.mcp?.servers): Promise<EngineSession | undefined> {
    const { start_: start, isWrittenIn } = this;
    const again: EngineStart = {
      ...start!,
      context: this.context,
      model: this.isModelOpen ? undefined : this.model,
      effort: this.effort,
      forkFrom: undefined,
      ...(start!.mcp && servers ? { mcp: { ...start!.mcp, servers } } : {}),
    };
    try {
      await this.start({ ...again, resume });
      this.ended = undefined;
      return undefined;
    } catch (error) {
      // Copilot keeps no conversation that nobody has written in yet. Any other must not be lost: the next message tries again.
      if (this.ended ? this.isKept : isWrittenIn) throw error;
      const session = await this.start({ ...again, resume: undefined });
      this.ended = undefined;
      return session;
    }
  }

  private inference(effort?: NodEffort): SessionOptionsBase["inference"] {
    return { ...asBefore.inference, ...(this.isLong ? { contextTier: "long_context" as const } : {}), ...(effort ? { reasoningEffort: effort } : {}) };
  }

  private makeClient(cwd: string): CopilotClient {
    const { cliPath: path, env, githubToken: token } = this.options;
    const options: CopilotClientOptions = {
      mode: "coding-agent",
      // Never inside Nod, where a crash of the runtime would end the chat.
      runtime: RuntimeConnection.forSpawnedStdio({ workingDirectory: cwd, ...(env ? { env: env() } : {}), ...(path ? { path } : {}) }),
      observability: { logLevel: "error" },
      github: token ? { token, useLoggedInUser: false } : { useLoggedInUser: true },
    };
    return this.options.client ? this.options.client(options) : new CopilotClient(options);
  }

  private async currentModel(): Promise<string | undefined> {
    const events = await this.session?.getEvents().catch(() => []);
    for (const event of [...(events ?? [])].reverse()) {
      if (event.type === "session.model_change") return (event.data as { newModel?: string }).newModel;
      if (event.type === "session.start") return (event.data as { selectedModel?: string }).selectedModel;
    }
    return undefined;
  }

  async runTurn(text: string, attachments: NodAttachment[], callbacks: TurnCallbacks): Promise<TurnResult> {
    this.hasWorked = false;
    const result = await this.oneTurn(text, attachments, callbacks);
    if (!this.isLong || result.interrupted || !LONG_REFUSED.test(result.failure?.message ?? "")) return result;
    const { mark } = this;
    let fits = true;
    try {
      if (!this.hasWorked && mark) await this.rewind(mark);
      await this.goShort();
    } catch (error) {
      if (!(error instanceof ContextTooSmall)) return result;
      fits = false;
    }
    // The runtime goes on with the turn, so that nothing is done twice, and makes room before if it has to.
    return this.hasWorked || !fits ? { ...result, fits, failure: { kind: "contextFull", message: result.failure!.message } } : this.oneTurn(text, attachments, callbacks);
  }

  private oneTurn(text: string, attachments: NodAttachment[], callbacks: TurnCallbacks): Promise<TurnResult> {
    const session = this.session;
    if (!session && this.ended && !this.whyNot) return Promise.resolve({ lastMessage: "", interrupted: true });
    if (!session) return Promise.resolve({ lastMessage: "", failure: this.whyNot ?? { kind: "engineError", message: "Copilot session is not running." } });
    this.isWrittenIn = true;
    this.mark = undefined;
    this.answered = [];
    return new Promise<TurnResult>((resolve) => {
      const turn: ActiveTurn = { text, callbacks, lastMessage: "", streamed: new Set(), interrupted: false, premiumCounted: false, unheard: [], isOut: false, told: new Set(), waitedFor: new Set(), waitsSince: Date.now(), out: Promise.withResolvers(), stopped: new AbortController(), onTheWay: new Set(), isIdle: false, heardIdle: [], resolve };
      this.turn = turn;
      turn.prompt = withNotes(text, attachments);
      this.askedAlready.clear();
      this.comes.resolve();
      const send = () =>
        void session
          .send({ prompt: turn.prompt!, attachments: fileAttachments(attachments, this.start_!.cwd) })
          .then((id) => {
            turn.messageID = id ?? "";
            if (this.turn === turn && turn.refusal?.isOver && isRefused(turn)) this.finishTurn();
          })
          .catch((error) => this.session === session && this.finishTurn(classify(error)));
      void this.letGo();
      const { compacting, aborting } = this;
      if (!compacting && !aborting) return send();
      turn.isUnsent = true;
      void Promise.all([compacting, aborting]).then(() => {
        turn.isUnsent = false;
        if (this.turn === turn) send();
      });
    });
  }

  async interrupt(isClosing = false): Promise<void> {
    if (this.turn) this.turn.interrupted = this.turn.isStopped = true;
    if (!this.turn && !this.compacting && !this.isAsking) return;
    this.stopLimit.begin(isClosing);
    if (this.compacting) {
      // Copilot has not got the message that waits for this.
      if (this.turn?.isUnsent) this.turn.callbacks.notTaken?.(this.turn.text, true);
      this.finishTurn();
      await this.session?.rpc.history.abortManualCompaction().catch(() => {});
      return;
    }
    const { turn } = this;
    if (!turn) return;
    if (turn.isUnsent) {
      turn.callbacks.notTaken?.(turn.text, true);
      return this.finishTurn();
    }
    const aborted = this.abort();
    if (!turn.isIdle) return void (await aborted);
    // The end of the turn sends what comes next, and an abort after it would hit that.
    await Promise.race([aborted, new Promise((resolve) => setTimeout(resolve, 2000))]);
    if (this.turn === turn && turn.isIdle) this.finishTurn();
  }

  async setModel(model: string): Promise<void> {
    const { model: before, isModelOpen } = this;
    this.model = model;
    this.isModelOpen = false;
    try {
      const effort = this.effort && (await this.efforts())?.includes(this.effort) ? this.effort : undefined;
      await this.tell(effort);
    } catch (error) {
      this.model = before;
      this.isModelOpen = isModelOpen;
      throw error;
    }
  }

  /** Copilot forgets the size with each change of model or level that does not name it. */
  private async tell(effort?: NodEffort): Promise<void> {
    const { session, isLong: wasLong } = this;
    this.isLong = await this.takesLong(this.model);
    try {
      await session?.setModel(this.model, this.inference(effort));
    } catch (error) {
      const isLong = this.isLong;
      this.isLong = wasLong;
      if (isTooSmall(error)) throw new ContextTooSmall("This chat is too long for it.");
      if (!isLong || !LONG_REFUSED.test(errorWords(error))) throw error;
      await this.goShort();
      return;
    }
    if (this.isLong && session && (await session.rpc.model.getCurrent()).contextTier !== "long_context") await this.goShort();
    const size = sizeFor(this.context, await this.contextSizes());
    if (size) this.resize(size);
  }

  private async goShort(): Promise<void> {
    this.isLong = false;
    try {
      await this.session?.setModel(this.model, this.inference(this.effort));
    } catch (error) {
      this.isLong = true;
      throw isTooSmall(error) ? new ContextTooSmall("This chat is too long for it.") : error;
    }
    this.context = "short";
    this.onContextRefused?.("short");
  }

  private resize(window: number): void {
    if (this.contextWindow) this.contextUsed = Math.min(1, (this.contextUsed * this.contextWindow) / window);
    this.contextWindow = window;
  }

  private async sizesOf(model: string | undefined): Promise<number[] | undefined> {
    const found = model && (await this.client?.listModels().catch(() => []))?.find(({ id }) => id === model);
    return found ? sizesOf(found) : undefined;
  }

  private async takesLong(model: string | undefined): Promise<boolean> {
    return this.context === "long" && (await this.sizesOf(model))?.length === 2;
  }

  async contextSizes(): Promise<number[] | undefined> {
    return this.isModelOpen ? undefined : this.sizesOf(this.model);
  }

  async holds(tokens: number, model: string | undefined, context?: NodContext): Promise<boolean | undefined> {
    const size = sizeFor(context, await this.sizesOf(model));
    return size === undefined ? undefined : tokens <= size;
  }

  async setContext(context?: NodContext): Promise<void> {
    const before = this.context;
    this.context = context;
    if (this.isModelOpen) return;
    try {
      await this.tell(this.effort);
    } catch (error) {
      this.context = before;
      throw error;
    }
  }

  /** A level goes to Copilot together with a model's name, which would make its own pick a choice. */
  async efforts(): Promise<NodEffort[] | undefined> {
    if (this.isModelOpen) return undefined;
    const models = (await this.client?.listModels().catch(() => [])) ?? [];
    const model = models.find((m) => m.id === this.model);
    return model && levelsOf(model);
  }

  async setEffort(effort?: NodEffort): Promise<void> {
    this.effort = effort;
    if (!this.isModelOpen) await this.tell(effort);
  }

  async setApprovals(approvals: Approvals): Promise<string | undefined> {
    const { session } = this;
    if (!session) return undefined;
    const wanted = approvals === "auto" ? "assisted" : "manual";
    this.isAsking = true;
    const answer = await session.rpc.permissions.setMode({ mode: wanted }).catch((error) => {
      if (this.session === session) throw error;
      return undefined;
    }).finally(() => {
      this.isAsking = false;
      if (!this.turn && !this.compacting) this.stopLimit.over();
    });
    if (!answer) return undefined;
    const { mode } = answer;
    if (mode === wanted) return undefined;
    if (wanted === "manual") throw new Error("Copilot did not go back to asking.");
    return "Copilot does not offer its assisted permissions here, so Nod asks you.";
  }

  async stopHelpers(): Promise<void> {}

  async compact(callbacks: TurnCallbacks): Promise<TurnResult> {
    await this.wake();
    const { session } = this;
    if (!session) throw new Error("Copilot session is not running.");
    const over = Promise.withResolvers<void>();
    this.compacting = over.promise;
    try {
      const { contextWindow } = await session.rpc.history.compact();
      if (contextWindow && contextWindow.tokenLimit > 0) {
        this.contextWindow = contextWindow.tokenLimit;
        this.contextUsed = Math.min(1, contextWindow.currentTokens / contextWindow.tokenLimit);
      }
      callbacks.compacted();
      callbacks.usage(this.report());
    } catch (error) {
      const message = errorWords(error);
      if (!/^nothing to compact/i.test(message)) throw new Error(message);
    } finally {
      this.compacting = undefined;
      this.stopLimit.over();
      over.resolve();
    }
    return { lastMessage: "" };
  }

  async ask(prompt: string, model?: string): Promise<string> {
    const client = this.client ?? this.makeClient(this.start_?.cwd ?? process.cwd());
    if (!this.client) await client.start();
    const cwd = this.start_?.cwd ?? process.cwd();
    const session = await client.createSession({
      model: model || this.model || undefined,
      workingDirectory: cwd,
      ...asBefore,
      instructions: { skipCustomInstructions: true },
      mcp: { disabledServers: Object.keys(await serversToStart(client, cwd, {})) },
      tools: { ...asBefore.tools, availableTools: [] },
      permissions: { onRequest: () => ({ kind: "reject" }) },
    });
    try {
      const reply = await session.sendAndWait({ prompt }, 120_000);
      return (reply?.data as { content?: string } | undefined)?.content ?? "";
    } finally {
      await session.disconnect().catch(() => {});
      await client.deleteSession(session.sessionId).catch(() => {});
      if (!this.client) await client.stop();
    }
  }

  /** The SDK's own list for this account. Models its policy has switched off are left out, with the reason. */
  async listModels(): Promise<ModelListing[]> {
    const client = this.makeClient(process.cwd());
    await client.start();
    try {
      const [models, planLeft] = await Promise.all([client.listModels(), readPlan(client)]);
      this.planLeft = planLeft;
      return models
        .map((model) => ({
          id: model.id,
          name: model.name,
          ...(model.billing?.multiplier !== undefined ? { multiplier: model.billing.multiplier } : {}),
          ...categoryOf(model),
          levels: levelsOf(model),
          ...(sizesOf(model) ? { contextSizes: sizesOf(model) } : {}),
          ...(model.policy?.state === "disabled" ? { leftOut: "Switched off for your account in GitHub's Copilot settings." } : {}),
        }));
    } finally {
      await client.stop();
    }
  }

  /** The turn that Copilot's words belong to now. */
  private turnHeard(): ActiveTurn | undefined {
    const { turn } = this;
    return turn?.isHeard && !turn.isWoken ? turn : undefined;
  }

  /** The turn that a step of Copilot's belongs to now. */
  private turnAtWork(): ActiveTurn | undefined {
    const turn = this.turnHeard();
    return turn?.interrupted ? undefined : turn;
  }

  /** Copilot drops a message that comes before it has answered this, so the next one waits, but not for a silent Copilot. */
  private async abort(): Promise<void> {
    const answered = this.session?.abort().catch(() => {});
    const aborting = Promise.race([answered, new Promise<void>((resolve) => setTimeout(resolve, 2000))]).then(() => {
      if (this.aborting === aborting) this.aborting = undefined;
    });
    this.aborting = aborting;
    await answered;
  }

  private async endStopped(turn: ActiveTurn): Promise<void> {
    if (this.turn !== turn) return;
    const asked = this.session?.rpc.tasks.list().catch(() => undefined);
    const known = await Promise.race([asked, new Promise<undefined>((resolve) => setTimeout(resolve, 500))]);
    if (this.turn !== turn) return;
    // Copilot goes on calling a detached command "running" after its end.
    const left = known?.tasks.flatMap((task) => (task.type === "shell" && task.status === "running" && task.pid && isAlive(task.pid) ? [task] : []));
    turn.goesOn = left?.map(({ command }) => command);
    this.leftByStop = left && new Set(left.map(({ id }) => id));
    this.isEndOwed ||= !turn.isAllOver;
    this.finishTurn();
  }

  private async endSilent(isClosing: boolean): Promise<void> {
    const { client, session } = this;
    // From here on nothing it still says counts.
    this.ended = session?.sessionId;
    this.client = undefined;
    this.session = undefined;
    this.letServersGo();
    const pid = pidOf(client);
    const tookMore = !isClosing && pid !== undefined && (await this.leftRunning?.(pid, this.serversBegan));
    await endProgram(client);
    if (!isClosing) this.onProblem?.(endedLine("Copilot", tookMore));
    this.finishTurn();
  }

  private letServersGo(): void {
    this.starting?.close();
    this.forgetRetries();
    this.toolServers?.close();
  }

  async close(): Promise<void> {
    const { client } = this;
    const limit = setTimeout(() => void endProgram(client), this.options.stopWaits?.close ?? CLOSE_MS);
    await this.shut();
    clearTimeout(limit);
  }

  private async shut(): Promise<void> {
    this.letServersGo();
    await this.session?.disconnect().catch(() => {});
    await this.client?.stop().catch(() => {});
  }

  /** Before Copilot hears that its last tool is over: the next step begins at once, and a message sent then is a step late. */
  private async sayInTime(): Promise<void> {
    await Promise.race([this.sayMeanwhile(), new Promise((resolve) => setTimeout(resolve, 1000))]);
  }

  /** Only once no tool runs: Copilot puts a command into the background when a message comes. */
  private async sayMeanwhile(): Promise<void> {
    const { turn, session } = this;
    const prompt = turn?.interrupted || !turn?.isHeard ? undefined : turn?.callbacks.takeSteer("person");
    if (!turn || !session || !prompt) return;
    turn.unheard.push(prompt);
    turn.onTheWay.add(prompt);
    await session.send({ prompt, mode: "immediate" }).then(
      () => {
        turn.onTheWay.delete(prompt);
        // Nothing follows when Copilot let it fall with the turn.
        if (turn.isIdle) this.limitIdle(turn);
      },
      () => {
        turn.onTheWay.delete(prompt);
        if (heard(turn, prompt)) turn.callbacks.notTaken?.(prompt, false);
        if (this.turn === turn && turn.isIdle && turn.unheard.length + turn.heardIdle.length === 0) this.finishTurn();
      },
    );
  }

  private begins(turn: ActiveTurn | undefined): void {
    if (!turn?.heardIdle.length) return;
    clearTimeout(turn.idleLimit);
    turn.isIdle = false;
    turn.heardIdle = [];
  }

  private limitIdle(turn: ActiveTurn): void {
    clearTimeout(turn.idleLimit);
    // It can hold a message it has got while a tool server starts.
    const limit = (this.options.beginsWithinMs ?? 5000) * (turn.heardIdle.length > 0 ? 12 : 1);
    turn.idleLimit = setTimeout(() => this.turn === turn && turn.isIdle && this.finishTurn(), limit);
  }

  /** The report that was taken for an earlier turn's can have been the only one of this turn. */
  private limitBegin(turn: ActiveTurn): void {
    clearTimeout(turn.idleLimit);
    turn.idleLimit = setTimeout(() => {
      if (this.turn !== turn || turn.isOut) return;
      if (this.compacting) return this.limitBegin(turn);
      this.hasGivenUp = !turn.isUnconfirmed;
      this.finishTurn();
    }, (this.options.beginsWithinMs ?? 5000) * 12);
  }

  private finishTurn(failure?: EngineFailure): void {
    const turn = this.turn;
    if (!turn) return;
    clearTimeout(turn.idleLimit);
    this.turn = undefined;
    if (!this.compacting) this.stopLimit.over();
    this.wasStopped = turn.isStopped === true;
    if (isRefused(turn) && !turn.isStopped) this.onProblem?.(["One of your hooks refused this message, so Copilot didn't get it.", turn.refusal?.reason].filter(Boolean).join(" The hook said: "));
    else if (turn.isUnconfirmed && !turn.isStopped && !failure && !turn.failure) {
      this.onProblem?.("Copilot didn't confirm this message, so Nod ran nothing and can't show the answer. Please send it again.");
    }
    turn.stopped.abort();
    turn.out.resolve();
    if (!turn.isHeard && !turn.isUnsent && !isRefused(turn)) turn.callbacks.notTaken?.(turn.text, false);
    for (const prompt of turn.unheard.splice(0).reverse()) turn.callbacks.notTaken?.(prompt, failure === undefined && !turn.onTheWay.has(prompt));
    if (!turn.interrupted) for (const prompt of turn.heardIdle.reverse()) turn.callbacks.notTaken?.(prompt, false);
    turn.resolve({ lastMessage: turn.lastMessage, failure: failure ?? turn.failure, interrupted: turn.interrupted, ...(turn.goesOn ? { goesOn: turn.goesOn } : {}) });
  }

  /** Each tool of a server goes through the gate, whatever it says of itself. */
  private async askAbout(name: string, args?: unknown): Promise<{ permissionDecision: "ask"; permissionDecisionReason?: string } | undefined> {
    // Copilot's Auto runs a command it takes for a read without a word to anyone, and asks twice about others.
    if (shellTools.has(name)) return { permissionDecision: "ask", permissionDecisionReason: everyCommand };
    const known = await this.session?.rpc.tools.getCurrentMetadata().catch(() => undefined);
    const tool = known?.tools?.find((one) => one.name === name);
    // A sub-agent can have tools that this list leaves out; those of a server are called "server-tool".
    const server = tool ? tool.mcpServerName : name.includes("-") ? (this.mountedServer(name) ?? name) : undefined;
    if (!server) {
      // Otherwise a hook that says yes is all that Copilot asks.
      const isOwn = this.config.tools?.definitions?.some((one) => one.name === name);
      return this.startedWithout && !isOwn && stepToAsk(name, args, this.start_!.cwd) ? { permissionDecision: "ask" } : undefined;
    }
    this.servers.set(name, server);
    return { permissionDecision: "ask" };
  }

  private mountedServer(tool: string): string | undefined {
    const plain = (text: string) => text.toLowerCase().replace(/[^a-z0-9]+/g, "-");
    const fitting = Object.keys(this.config.mcp?.servers ?? {}).filter((server) => plain(tool).startsWith(`${plain(server)}-`));
    return fitting.sort((a, b) => b.length - a.length)[0];
  }

  /** Copilot takes hooks only from folders and reads them once, so those in the settings go into a new one that holds nothing else. */
  private async handOnHooks(client: CopilotClient, cwd: string, env: Record<string, string | undefined>): Promise<{ directories: string[]; takeAway: () => void }> {
    this.startedWithout = undefined;
    const home = copilotHome(env);
    // Never the folder above: Copilot takes hooks from any file below, also from old chats and from plugins.
    const directories = [join(home, "hooks")];
    // Read once, as Copilot does: what is written there during the chat gives nobody a yes.
    const own = readHooks(directories);
    let files = own;
    let takeAway = () => {};
    const { settingsHooks: place } = this.options;
    try {
      if (place) {
        // Not config.json: Copilot takes no hooks from there, nor that they are off.
        const { hooks, disableAllHooks } = (await client.rpc.user.settings.get()).settings;
        const settings: HookFile[] = hooks?.value ? [{ content: { version: 1, disableAllHooks: disableAllHooks?.value ?? false, hooks: hooks.value } }] : [];
        const heard = await onlyHeard(client, [...settings, ...own], place);
        // Copilot runs what is in a folder it is given, also what the person switched off.
        const isCopied = heard.hasOff;
        const lent = heard.files.filter(({ folder }) => isCopied || !folder);
        if (lent.length > 0) {
          const { folder, takeAway: take } = lend(place, lent.map(withFolder));
          directories.splice(isCopied ? 0 : 1, 1, folder);
          takeAway = take;
        }
        ({ files } = heard);
      }
    } catch (error) {
      // One of them can be a no the person counts on, so this is not the same as none.
      const why = (error as { code?: string }).code ?? (error as Error).message;
      this.startedWithout = `The hooks in your Copilot settings do not run, because Nod could not hand them on (${why}). Nod asks you about each step until that works.`;
    }
    this.personHooks = new PersonHooks(files, cwd, env, () => this.session?.sessionId);
    return { directories, takeAway };
  }

  private async onPermission(request: PermissionRequest): Promise<PermissionRequestResult> {
    const turn = this.turnAtWork();
    if (!turn) return { kind: "reject", feedback: "No turn is running." } as PermissionRequestResult;
    const steps = this.startedWithout && request.kind === "hook" && !shellTools.has(request.toolName) && !this.servers.has(request.toolName) ? stepToAsk(request.toolName, request.toolArgs, this.start_!.cwd) : undefined;
    if (steps?.length === 0) return await this.refuse(turn, request, "Nod could not tell which files this patch changes, so it was not run. Name each file on a line of its own, and no line may begin with *** otherwise.");
    const asked = steps ? { intent: steps[0]! } : toolRequest(request, this.start_!.cwd, this.servers);
    if (!asked) return { kind: "reject", feedback: `Nod does not know this kind of request (${request.kind}), so it was not run.` } as PermissionRequestResult;
    if (request.kind === "hook" && asked.intent.kind === "shell") {
      const { command } = asked.intent;
      const answer = await this.personHooks?.permission(request.toolName, command, turn.stopped.signal);
      if (this.turn !== turn || turn.interrupted || turn.stopped.signal.aborted) return { kind: "reject", feedback: "No turn is running." } as PermissionRequestResult;
      if (answer?.allow && !this.startedWithout) return { kind: "approve-once" } as PermissionRequestResult;
      if (answer?.allow === false) return await this.refuse(turn, request, `${deniedByHook}${answer.message}`, answer.interrupt);
      this.personHooks?.notify(command);
    }
    // The SDK calls this before it passes on the event with Copilot's verdict.
    await new Promise((resolve) => setTimeout(resolve, 0));
    for (const one of steps ? steps.map((intent): ToolRequest => ({ intent })) : [asked]) {
      const authorization = await turn.callbacks.authorize({ ...one, provider: { verdict: this.verdicts.get(request) ?? { decision: "ask" }, needsPerson: needsPerson(request) || (this.startedWithout !== undefined && request.kind !== "custom-tool" && !this.askedAlready.has(request.toolCallId ?? "") && HOOKS_MISSING) } });
      if (!authorization.allow) return await this.refuse(turn, request, authorization.message, authorization.interrupt);
      if (authorization.byPerson) this.answered.push(`The human was asked about this and allowed it: ${summaryOf(one.intent)}`);
    }
    if (steps) this.askedAlready.add(request.toolCallId ?? "");
    return { kind: "approve-once" } as PermissionRequestResult;
  }

  private async refuse(turn: ActiveTurn, request: PermissionRequest, feedback: string, interrupt?: boolean): Promise<PermissionRequestResult> {
    // An abort after the turn's end would make Copilot drop the message of the next.
    if (interrupt && this.turn === turn) {
      turn.interrupted = turn.isStopped = true;
      this.stopLimit.begin();
      void this.abort();
    } else if ([...this.tools.keys()].every((id) => id === request.toolCallId)) {
      await this.sayInTime();
    }
    return { kind: "reject", feedback } as PermissionRequestResult;
  }

  private onEvent(event: SessionEvent): void {
    const turn = this.turn;
    const data = event.data as Record<string, unknown>;
    // Sub-agent traffic stays inside its parent's card. Its questions are the person's all the same.
    if (event.agentId && event.type !== "permission.requested") return;
    switch (event.type) {
      case "session.mcp_server_status_changed": {
        const { serverName, status } = event.data;
        this.serverStates.set(serverName, status);
        this.starting?.heard(serverName, status);
        this.toolServers?.heard(serverName, status);
        const mark = this.marks.get(serverName);
        if (mark && status === "failed" && outOfTime.has(event.data.errorClassification ?? "")) {
          this.hung?.add(mark);
          this.tryLater(serverName);
        }
        if (mark && status === "connected" && this.session) void this.learn(this.session, serverName, mark).catch(() => {});
        if (mark && (status === "connected" || status === "needs-auth")) {
          this.hung?.remove(mark);
          clearTimeout(this.retries.get(serverName));
        }
        // One that Nod did not know of: Copilot started it by itself and holds the message for it.
        if (status !== "pending") this.pending.delete(serverName);
        else if (!this.pending.has(serverName)) this.pending.set(serverName, Date.now());
        if (status === "pending" && !this.starting?.has(serverName)) this.strays.add(serverName);
        else this.strays.delete(serverName);
        return;
      }
      case "assistant.turn_start":
        this.begins(turn);
        if (!turn && this.wasStopped && event.agentId === undefined && !this.compacting && !this.isAsking) void this.abort();
        this.isElsewhere = !turn?.isHeard;
        if (turn) turn.isUnconfirmed = !turn.isHeard;
        if (turn?.isHeard) {
          turn.isResting = false;
          turn.ended = undefined;
          turn.isOut = true;
          turn.wasLetGo = false;
          turn.waitsSince = undefined;
          turn.out.resolve();
        }
        return;
      case "assistant.turn_end":
        // What Nod sent comes next, and can be held as well.
        if (turn?.bringing) turn.waitsSince = Date.now();
        return;
      case "permission.requested":
        this.verdicts.set(event.data.permissionRequest, verdictOf(event.data));
        return;
      case "user.message":
        this.isKept = true;
        if (!turn) return;
        if (isMessageOf(turn, event.data)) {
          this.mark ??= event.id;
          this.hasGivenUp = false;
          turn.isHeard = true;
          turn.isResting = turn.isWoken = false;
        } else {
          // After its own message only what was said within this turn can come.
          if (turn.isHeard && !data.source) {
            turn.isResting = turn.isWoken = false;
            turn.ended = undefined;
          }
          if (!heard(turn, event.data.content) || !turn.isIdle) return;
          turn.heardIdle.push(event.data.content);
          this.limitIdle(turn);
        }
        return;
      case "assistant.message_delta": {
        this.begins(turn);
        const id = String(data.messageId);
        turn?.streamed.add(id);
        this.turnHeard()?.callbacks.text(id, String(data.deltaContent ?? ""), false);
        return;
      }
      case "assistant.reasoning_delta": {
        this.begins(turn);
        const id = String(data.reasoningId);
        turn?.streamed.add(id);
        this.turnHeard()?.callbacks.thinking(id, String(data.deltaContent ?? ""), false);
        return;
      }
      case "assistant.reasoning": {
        if (!turn || !this.turnHeard()) return;
        const id = String(data.reasoningId);
        turn.callbacks.thinking(id, turn.streamed.has(id) ? "" : String(data.content ?? ""), true);
        return;
      }
      case "assistant.message": {
        if (!turn || !this.turnHeard()) {
          if (!this.hasGivenUp || !String(data.content ?? "").trim()) return;
          this.hasGivenUp = false;
          this.onProblem?.("Copilot answered only after Nod had stopped waiting, so the answer is not shown here. Ask Nod to repeat it.");
          return;
        }
        this.begins(turn);
        const id = String(data.messageId);
        const content = String(data.content ?? "");
        if (!turn.streamed.has(id) && content) turn.callbacks.text(id, content, false);
        turn.callbacks.text(id, "", true);
        if (typeof data.model === "string" && event.agentId === undefined) turn.callbacks.answeredBy?.(data.model);
        if (content.trim()) {
          turn.lastMessage = content;
          turn.isUnconfirmed = false;
        }
        turn.isResting = !(data.toolRequests as unknown[] | undefined)?.length;
        if (turn.isResting && turn.ended) turn.isWoken = turn.ended === "left";
        return;
      }
      case "tool.execution_start": {
        this.begins(turn);
        const id = String(data.toolCallId);
        const name = String(data.toolName ?? "tool");
        const shownIn = this.turnHeard();
        if (shownIn) shownIn.isUnconfirmed = false;
        this.tools.set(id, { name, at: Date.now(), shownIn });
        this.hasWorked = true;
        shownIn?.callbacks.toolCall(id, name, data.arguments);
        return;
      }
      case "tool.execution_complete": {
        const id = String(data.toolCallId);
        const tool = this.tools.get(id);
        this.tools.delete(id);
        const ok = data.success === true;
        const result = data.result as { content?: string } | undefined;
        const error = data.error as { message?: string } | undefined;
        let output = ok ? (result?.content ?? "") : (error?.message ?? result?.content ?? "failed");
        if (output.startsWith(refusedByHook)) {
          const why = output.slice(refusedByHook.length);
          output = why.startsWith(deniedByHook) ? why : `The user rejected this tool call. User feedback: ${why}`;
        }
        const note = this.injected.find((one) => output.includes(one));
        if (note) {
          output = output
            .replace(note, "")
            .replace(/\s*Additional guidance from postToolUse hooks:\s*$/, "")
            .trim();
          this.injected.splice(this.injected.indexOf(note), 1);
        }
        // After a refused or a failed tool no hook comes.
        if (this.tools.size === 0) {
          if (turn) turn.waitsSince = Date.now();
          void this.sayMeanwhile();
        }
        if (tool?.shownIn === turn) turn?.callbacks.toolResult(id, ok ? "ok" : "error", summarizeResult(tool?.name ?? "", output, !ok), output, tool ? Date.now() - tool.at : undefined);
        return;
      }
      case "assistant.usage": {
        this.tokens.input += Number(data.inputTokens ?? 0) + Number(data.cacheReadTokens ?? 0) + Number(data.cacheWriteTokens ?? 0);
        this.tokens.output += Number(data.outputTokens ?? 0);
        // One premium request per user turn, at the model's multiplier.
        if (turn && !turn.premiumCounted && typeof data.cost === "number") {
          turn.premiumCounted = true;
          this.premiumRequests += data.cost;
        }
        turn?.callbacks.usage(this.report());
        return;
      }
      case "session.usage_info": {
        const limit = Number(data.tokenLimit ?? 0);
        if (limit > 0) this.contextWindow = limit;
        if (limit > 0) this.contextUsed = Math.min(1, Number(data.currentTokens ?? 0) / limit);
        turn?.callbacks.usage(this.report());
        return;
      }
      case "session.compaction_complete":
        if (data.success === true && !this.compacting) turn?.callbacks.compacted();
        return;
      case "session.warning":
        if (turn && !turn.isHeard && data.warningType === "policy_blocked" && (!turn.messageID || turn.messageID === data.originatingMessageId)) {
          turn.refusal = { id: data.originatingMessageId as string | undefined, reason: String(data.message ?? "").replace(/\s+/g, " ").trim().slice(0, 200) };
        }
        return;
      case "session.model_change":
        if (typeof data.newModel === "string") this.model = data.newModel;
        return;
      case "session.error": {
        if (turn) turn.failure = sessionFailure(String(data.errorType ?? ""), String(data.message ?? "Copilot reported an error."));
        return;
      }
      case "abort":
        if (turn?.interrupted) turn.isAborted = true;
        return;
      case "assistant.idle":
        // A command in the background keeps the end of all work back. The other one, when it comes, would hit the next turn.
        if (turn?.isHeard && event.agentId === undefined) turn.isResting = true;
        if (!turn || data.aborted !== true) return;
        if (turn.interrupted) setTimeout(() => void this.endStopped(turn), 500);
        else if (!turn.isHeard) {
          // For a message it dropped, this can be all that comes.
          turn.isUnconfirmed = true;
          this.limitBegin(turn);
        }
        return;
      case "session.idle": {
        const isElsewhere = this.isElsewhere && turn?.isHeard === undefined;
        this.isElsewhere = false;
        // What has not begun cannot be aborted: after a Stop that word is still about the turn before.
        const isEarlier = data.aborted === true && turn !== undefined && !turn.isOut && !turn.failure;
        const isOwed = !turn?.interrupted && !(turn && isRefused(turn)) && (isEarlier || ((this.isEndOwed || isElsewhere) && (data.aborted === true || !(turn?.isOut || turn?.failure))));
        if (!turn?.interrupted) this.isEndOwed = false;
        const isIDMissing = turn?.refusal !== undefined && turn.messageID === undefined && !turn.interrupted;
        if (isIDMissing) turn.refusal!.isOver = true;
        if (isOwed || isIDMissing) {
          // Copilot drops a message it has only just got when an abort comes.
          if (isEarlier) turn!.isUnconfirmed = true;
          if (turn && !turn.isOut) this.limitBegin(turn);
          return;
        }
        if (turn && data.aborted === true) turn.interrupted = true;
        if (turn) turn.isAllOver = true;
        if (turn && !turn.interrupted && !turn.failure && turn.unheard.length > 0) {
          turn.isIdle = true;
          turn.waitsSince = Date.now();
          this.limitIdle(turn);
          return;
        }
        if (turn?.interrupted && this.hasBackground) void this.endStopped(turn);
        else this.finishTurn();
        return;
      }
      case "system.notification": {
        const { type, shellId } = (data.kind ?? {}) as { type?: string; shellId?: string };
        const isShell = type === "shell_completed" || type === "shell_detached_completed";
        if (!isShell && type !== "agent_completed" && type !== "agent_idle") return;
        // A Stop leaves no helper.
        const isLeft = isShell && (!this.leftByStop || this.leftByStop.delete(String(shellId)));
        if (turn?.isResting) turn.isWoken = isLeft;
        else if (turn?.isHeard) turn.ended = isLeft ? (turn.ended ?? "left") : "own";
        if (!turn && isLeft) this.wasStopped = true;
        return;
      }
      case "session.background_tasks_changed":
        this.hasBackground = true;
        return;
    }
  }

  private report() {
    return {
      inputTokens: this.tokens.input,
      outputTokens: this.tokens.output,
      premiumRequests: Math.round(this.premiumRequests),
      contextUsed: this.contextUsed,
      ...(this.contextWindow ? { contextWindow: this.contextWindow } : {}),
    };
  }
}

/**
 * The servers Copilot would start by itself: those Nod mounts, those of the person's own settings and those of plugins.
 * One that is switched off there is left out, and is Copilot's to handle.
 */
async function serversToStart(client: CopilotClient, cwd: string, mounted: object): Promise<Record<string, unknown>> {
  try {
    const [{ servers: own }, { servers: found }, { settings }] = await Promise.all([
      client.rpc.mcp.config.list(),
      client.rpc.mcp.discover({ workingDirectory: cwd }),
      client.rpc.user.settings.get(),
    ]);
    // What is found leaves out a name that is switched off and comes only from the project.
    const named = settings.disabledMcpServers?.value ?? [];
    if (!Array.isArray(named)) return {};
    const off = new Set([...named, ...found.filter((one) => !one.enabled).map(({ name }) => name)]);
    const servers: Record<string, unknown> = { ...own, ...mounted };
    // They start one after the other, and the person's own come first.
    for (const { name, source, sourcePlugin, sourcePluginVersion } of found) if (source === "plugin") servers[name] ??= { plugin: sourcePlugin, version: sourcePluginVersion };
    return Object.fromEntries(Object.entries(servers).filter(([name]) => !off.has(name)));
  } catch {
    // Copilot knows which ones the person switched off, so it starts them itself, and the chat opens after them.
    return {};
  }
}


/** The address goes to nobody but the browser: it is in no log and no event. */
function openInBrowser(address: string): void {
  spawn("/usr/bin/open", [address], { stdio: "ignore" }).on("error", () => {}).unref();
}

/** Only a clear yes counts. A judge that failed, or an organisation that wants a person, is a question. */
export function verdictOf({ permissionRequest, promptRequest }: { permissionRequest: object; promptRequest?: object }): ProviderVerdict {
  const said = (promptRequest as { assistedApproval?: { recommendation?: string; reason?: string } } | undefined)?.assistedApproval;
  return { decision: said?.recommendation === "approve" && !needsPerson(permissionRequest) ? "allow" : "ask", reason: said?.reason };
}

function needsPerson(request: object): boolean {
  return (request as { managedApprovalRequired?: boolean }).managedApprovalRequired === true;
}

function summaryOf(intent: ToolIntent): string {
  switch (intent.kind) {
    case "shell": return intent.command;
    case "fetch": return intent.url;
    case "edit": return `edit ${intent.path}`;
    case "mcp": return `${intent.server}/${intent.tool}`;
    case "read": return intent.what ?? `read ${intent.path ?? "a file"}`;
    case "messageLoop": return intent.subject;
  }
}

/** GraphCode's own tools reach Copilot as custom tools; the gate lets a server of that name through. */
const notOurs = (server: string) => (server === serverName ? `${serverName} (not GraphCode's own)` : server);

function copilotHome(env: Record<string, string | undefined>): string {
  return env.COPILOT_HOME || join(env.HOME || homedir(), ".copilot");
}

/** Every file of one patch. A file that moves is gone from its old place. */
function plannedEdits(request: PermissionRequest): FileEdit[] {
  if (request.kind !== "write") return [];
  return (request.fileEdits ?? []).flatMap(({ before, after }) => [
    ...(before && before.path !== after?.path ? [{ path: before.path, after: undefined }] : []),
    ...(after ? [{ path: after.path, after: after.content }] : []),
  ]);
}

/** How Copilot says that a server did not answer within its 60 seconds. */
const outOfTime = new Set(["timeout_initialize", "timeout_connection"]);
const shellTools = new Set(["bash", "powershell"]);

const everyCommand = "Every command is looked at before it runs";
const HOOKS_MISSING = "The hooks in your Copilot settings do not run, and one of them could forbid this.";
const deniedByHook = "Permission denied by a PermissionRequest hook: ";
const refusedByHook = `Denied by user via preToolUse hook prompt: ${everyCommand}. The user provided the following feedback: `;

export function toolRequest(request: PermissionRequest, cwd: string, servers = new Map<string, string>()): ToolRequest | undefined {
  const r = request as unknown as Record<string, unknown> & { kind: string };
  const str = (key: string) => (typeof r[key] === "string" ? (r[key] as string) : "");
  const abs = (path: string) => (isAbsolute(path) ? path : resolve(cwd, path));
  switch (r.kind) {
    case "shell":
      return { intent: { kind: "shell", command: str("fullCommandText") } };
    case "write": {
      const path = abs(str("resolvedPath") || str("fileName"));
      const edits = plannedEdits(request);
      if (edits.length > 1) return { intent: { kind: "edit", path }, edits };
      const after = typeof r.newFileContents === "string" ? r.newFileContents : undefined;
      return { intent: { kind: "edit", path }, ...(after === undefined ? {} : { edit: { path, after } }) };
    }
    case "url":
      return { intent: { kind: "fetch", url: str("url") } };
    case "mcp":
      return { intent: { kind: "mcp", server: notOurs(str("serverName")), tool: str("toolName") } };
    case "hook": {
      if (shellTools.has(str("toolName"))) {
        const command = (r.toolArgs as { command?: unknown } | undefined)?.command;
        return typeof command === "string" ? { intent: { kind: "shell", command } } : undefined;
      }
      const server = servers.get(str("toolName"));
      return server ? { intent: { kind: "mcp", server: notOurs(server), tool: str("toolName") } } : undefined;
    }
    case "custom-tool": {
      const name = str("toolName");
      if (name.startsWith(copilotToolPrefix)) return { intent: { kind: "mcp", server: serverName, tool: name.slice(copilotToolPrefix.length) } };
      return undefined;
    }
    case "read":
      return { intent: { kind: "read", path: abs(str("path")) } };
    case "memory":
      return { intent: { kind: "read", what: `Remember: ${str("fact") || str("subject")}` } };
  }
  return undefined;
}

function isMessageOf({ messageID, prompt }: ActiveTurn, reported: { messageId?: string; content: string; source?: string }): boolean {
  if (messageID && reported.messageId) return messageID === reported.messageId;
  return !reported.source && reported.content === prompt;
}

function isRefused({ refusal, messageID }: ActiveTurn): boolean {
  return refusal !== undefined && (!messageID || !refusal.id || refusal.id === messageID);
}

/** True when it was still waiting. */
function heard({ unheard }: ActiveTurn, prompt: string): boolean {
  const at = unheard.indexOf(prompt);
  if (at >= 0) unheard.splice(at, 1);
  return at >= 0;
}

function sessionFailure(errorType: string, message: string): EngineFailure {
  switch (errorType) {
    case "authentication":
    case "authorization":
      return { kind: "signInExpired", message: `Copilot sign-in expired. ${message}` };
    case "context_limit":
      return { kind: "contextFull", message };
    default:
      return { kind: isTooLong(message) ? "contextFull" : "engineError", message };
  }
}

function errorWords(error: unknown): string {
  const message = error instanceof Error ? error.message : String(error);
  return message.replace(/^Request \S+ failed with message: /, "").replace(/^host-rethrow: /, "");
}

const pidOf = (client: CopilotClient | undefined) => (client as unknown as { cliProcess?: { pid?: number } } | undefined)?.cliProcess?.pid;

async function endProgram(client: CopilotClient | undefined): Promise<void> {
  // The SDK ends the program alone, and leaves what it runs.
  const pid = pidOf(client);
  if (pid) await endWithAllBelow(pid);
  await client?.forceStop().catch(() => {});
}

function classify(error: unknown): EngineFailure {
  const message = error instanceof Error ? error.message : String(error);
  if (/auth|login|token|401|403/i.test(message)) return { kind: "signInExpired", message };
  return { kind: "engineError", message };
}

function withNotes(text: string, attachments: NodAttachment[]): string {
  const notes = attachments
    .filter((a) => a.kind === "loopTranscript")
    .map((a) => `Attached: the transcript of loop ${a.label ?? a.reference} (${a.reference}).`);
  return notes.length > 0 ? `${notes.join("\n")}\n\n${text}` : text;
}

function fileAttachments(attachments: NodAttachment[], cwd: string) {
  return attachments
    .filter((a) => a.kind !== "loopTranscript")
    .map((a) => (isAbsolute(a.reference) ? a.reference : resolve(cwd, a.reference)))
    .filter((path) => existsSync(path))
    .map((path) => ({ type: "file" as const, path }));
}

/** In the answer, but not in the SDK's own type for it. */
const categoryOf = (model: Model) => {
  const { modelPickerCategory: category } = model as { modelPickerCategory?: unknown };
  return typeof category === "string" ? { category } : {};
};
const levelsOf = ({ supportedReasoningEfforts }: Model) => efforts.filter((effort) => supportedReasoningEfforts?.includes(effort));

/** What a prompt may hold, without the room for the answer. */
function sizesOf({ billing, capabilities }: Model): number[] | undefined {
  const { maxPromptTokens, longContext } = billing?.tokenPrices ?? {};
  const short = maxPromptTokens ?? capabilities?.limits?.max_prompt_tokens;
  const long = longContext?.maxPromptTokens;
  if (!short) return undefined;
  return long && long > short ? [short, long] : [short];
}

const isTooSmall = (error: unknown) => error instanceof ModelSwitchConfirmationRequiredError;

const LONG_REFUSED = /long[ _-]?context|context[ _]?tier/i;

const PLAN_MS = 5000;

/**
 * GitHub's answer about the account, which costs nothing. The runtime asks for it once, and
 * `getQuota` alone would give the time of its answer as the date the plan resets.
 */
async function readPlan(client: CopilotClient): Promise<NodPlanLeft[] | undefined> {
  const ask = async () => {
    const { quotaSnapshots } = await client.rpc.account.getQuota({});
    const { authInfo } = await client.rpc.account.getCurrentAuth();
    return { quota: quotaSnapshots.premium_interactions, resets: authInfo?.copilotUser?.quota_reset_date_utc };
  };
  const late = new Promise<undefined>((resolve) => setTimeout(resolve, PLAN_MS).unref());
  const answer = await Promise.race([ask(), late]).catch(() => undefined);
  const quota = answer?.quota;
  if (!quota || quota.isUnlimitedEntitlement || !Number.isFinite(quota.remainingPercentage)) return undefined;
  const left = Math.min(1, Math.max(0, quota.remainingPercentage / 100));
  const resets = new Date(answer.resets ?? NaN);
  const goesOn = quota.usageAllowedWithExhaustedQuota || quota.overageAllowedWithExhaustedQuota;
  return [
    {
      window: "month",
      left,
      ...(Number.isNaN(resets.getTime()) ? {} : { resetsAt: wireDate(resets) }),
      ...(left === 0 && !goesOn ? { isUsedUp: true } : {}),
    },
  ];
}

/** Copilot finds instruction files by itself. Before the first message it can be told which not to send; a resumed session has to be told again. */
async function leaveOut({ rpc }: CopilotSession, cwd: string, leftOut: LeftOut | undefined): Promise<void> {
  if (!leftOut || (!leftOut.project && !leftOut.copilot && leftOut.files.length === 0)) return;
  const folders = [resolve(cwd)];
  while (dirname(folders.at(-1)!) !== folders.at(-1)) folders.push(dirname(folders.at(-1)!));
  // A project's file is named from the top of the repository, which only Copilot knows.
  const isOff = (path: string) => folders.some((folder) => leftOut.files.includes(realPath(resolve(folder, path))));
  const { sources } = await rpc.instructions.getSources();
  const disabledSources = sources
    .filter(({ location, sourcePath }) => (location === "user" ? leftOut.copilot : leftOut.project) || isOff(sourcePath))
    .map(({ id }) => id);
  if (disabledSources.length === 0) return;
  const { success } = await rpc.options.update({ instructions: { disabledSources } });
  if (!success) throw new Error("Copilot did not leave out the instruction files you switched off, so Nod did not start it.");
}
