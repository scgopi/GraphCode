import { randomUUID } from "node:crypto";
import { existsSync, readFileSync } from "node:fs";
import { basename, dirname, join, relative, resolve } from "node:path";
import { askIDs } from "./askIDs";
import { ContextTooSmall, ConversationLost, LEFT_TO_YOU, type Approvals, type Authorization, type Engine, type EngineFailure, type EngineSession, type FileEdit, type QuestionReply, type ToolRequest, type TurnCallbacks, type TurnResult, type UsageReport } from "./engine";
import type { EventLog } from "./eventLog";
import { GoalEvaluator, shortenMessage, type TurnMessage } from "./goal";
import { HunkStager, type StagedHunk } from "./hunks";
import { beganNow, changedSince, chatWith, readBegan, writeBegan, type Began } from "./carriedWords";
import { homeWords, readByCopilot, type HomePlace } from "./homeWords";
import { isLoaded } from "./instructionChoice";
import {
  createGraphcodeTools,
  daemonClient,
  DaemonError,
  planToolName,
  sendDraft,
  type GraphDaemon,
  type GraphcodeToolContext,
  type MailDraftEvent,
  type MessagePolicy,
  type ProposedPlan,
} from "./mcp";
import type { ProjectMcpServer } from "./mcpServers";
import { holdsOneOf, isInOneOf, ownFolders, personsPlaces, settingsHomes } from "./ownFolders";
import { isInside, PermissionGate, realPath, type ProviderStep } from "./permissions";
import { ANSWER_FORMAT } from "./answerFormat";
import { levelFor, olderLevel, olderLevels } from "./level";
import { eachRecord } from "./logLines";
import { isUnanswered, readPast, readWords, readWork, type Past } from "./past";
import type { PresenceReporter } from "./presence";
import { program } from "./program";
import type { HandOver, Successor } from "./successor";
import { namedCommand } from "./namedCommand";
import { hasLeftRunning, hasNewWork, runningBelow, runsCommand, stopProcessesSince, type ToolTime } from "./processes";
import {
  ADDED_COMMANDS,
  efforts,
  type NodAnswer,
  type NodAttachment,
  type NodCommand,
  type NodConflictDecision,
  type NodLines,
  type NodDelivery,
  type NodContext,
  type NodEffort,
  type NodEngineKind,
  type NodEvent,
  type NodInstructions,
  type NodMailWait,
  type NodMode,
  type NodPlanStep,
  type NodQueued,
  type NodQuestion,
  type NodToolServer,
  type NodTurnOrigin,
} from "./protocol";
import { comesAlong, contextNeededFor, contextNamed, isNearlyFull, longCostsMore, usualContext } from "./contextSize";
import { Checklist, isChecklistTool } from "./checklist";
import { carryOnText, type Current, goOnText, holdsSigned, isMail, needNames, type Pending, readSavedPersonMessages, readWaiting, saveConversation, type SavedPersonMessage, signed, type Steer, together, type Waiting } from "./carryOn";
import { changedLines, EditClaims, type Claim } from "./editClaims";
import { sideChatNote, type NodBrief } from "./brief";
import { providerAskRules, type NodSettings } from "./settings";
import type { StartTimes } from "./startTimes";
import { engineNames } from "./transcript";
import { MailStarts, type MailState } from "./mailStarts";
import { openTemporaryFolder } from "./temporaryFolder";
import { describeTool } from "./tools";

export type LoopType = "main" | "goal" | "timed" | "turn" | "composite";

export interface RuntimeOptions {
  nodeID: string;
  cwd: string;
  stateDir: string;
  loopType: LoopType;
  settings: NodSettings;
  engine: Engine;
  log: EventLog;
  presence: PresenceReporter;
  model?: string;
  /** Saved or picked before the chat began. */
  level?: NodEffort;
  /** Likewise. */
  context?: NodContext;
  goal?: string;
  briefing?: string;
  /** Where the person's own instructions are. Without it none are read. */
  homePlace?: HomePlace;
  resume?: string;
  /** `--inherit`: sent as turn 1 on a fresh start, never on a resume. */
  inherit?: NodBrief;
  /** `--side-chat`: context only. Nothing is sent until the person types. */
  sideChat?: NodBrief;
  /** Timed loops and composite children: nobody is there to answer an ask. */
  unattended?: boolean;
  /** How long an engine may take to change between Ask and Auto. */
  approvalsMs?: number;
  /** Consecutive "not yet" goal checks before Nod stops and waits for a human. */
  maxGoalContinuations?: number;
  /** `$NOD_PROJECT_PATH`: the graph the graphcode MCP server reads. */
  projectPath?: string;
  /** graphcoded's socket; a client on the default socket when absent. */
  daemon?: GraphDaemon;
  /** The settings as they are now; without it, the ones the session started with. */
  currentSettings?: () => NodSettings;
  /** Read per call, so Settings › Agents › Nod applies without a restart. */
  messagesOtherLoops?: () => MessagePolicy;
  /** How often a chat waiting for a file looks whether it is free. */
  claimPollMs?: number;
  /** How long it waits when no person is asked. Two chats can each hold what the other wants. */
  claimWaitMs?: number;
  /** The project's `.mcp.json` servers, already without `disabledMCPServers`. */
  mcpServers?: Record<string, ProjectMcpServer>;
  times?: StartTimes;
  /** Set while the login shell may still say something else, for `renewEngine`. */
  mayRenew?: boolean;
  /** The Nod that an update may put in the place of this one. */
  successor?: Pick<Successor, "isThere" | "isReady" | "take" | "failed">;
  /** Nobody is to reach this process while it hands over. False when somebody still waits for an answer. */
  onLeaving?: () => Promise<boolean | void>;
  onStaying?: () => Promise<void>;
  /** From the program before in this same process. */
  handed?: HandOver;
  /** After how long the chat says what it waits for. */
  longMs?: number;
}

interface Plan {
  id: string;
  version: number;
}

/** What one chat keeps when its process starts again, in `conversation.json`. */
/** What the engine still runs on while a picked model waits for its turn. */
interface ModelBefore {
  model: string;
  chosen?: string;
  isOpen: boolean;
}

interface Kept {
  model?: string;
  /** What the chat ran on without anyone choosing it there. */
  startedOn?: string;
  /** What it ran on last, picked or not. */
  lastModel?: string;
  answeringModel?: string;
  /** What somebody picked for this chat. */
  pickedLevel?: NodEffort;
  /** What the engine was last told, which it can be started with again. */
  level?: NodEffort;
  pickedContext?: NodContext;
  /** What the engine was last told, while the pick still waits for its turn. */
  context?: NodContext;
  modelBefore?: ModelBefore;
  mode?: NodMode;
  note?: string;
  isCopy?: boolean;
  beginning?: string;
  instructions?: NodInstructions[];
  began?: Began;
  putAwayServers?: string[];
}

const APPROVALS_MS = 10_000;
/** In one turn, where several messages share it. */
const MOST_TEXT = 64_000;
const MOST_PICTURES = 10;
const APPROVALS_LOOK_MS = 500;
const LONG_MS = 3000;
const SUMMARY_REQUEST = `[graphcode] This chat is about to be started fresh, and you will remember nothing of it but what you write now. Write what is needed to carry on: the goal, what was decided and why, what is done, what is left, and the files that matter. Use no tools. Write only the summary.`;

const PLAN_NOTE = `[graphcode] You are in plan mode. Read whatever you need, and change nothing: edits and commands that change something are refused. Messages to other loops still go out. When you know enough, call the ${planToolName} tool with the steps, then stop. The human edits and approves the plan before any work starts.`;

const PLAN_OPEN_NOTE = "[graphcode] The human has seen your plan and did not approve it, but wrote this. Take it as what should be different, and do not begin the plan's work: only the button on the plan does that. If the plan changes, propose it again.";

const MESSAGES_NOTE = "You have graphcode tools for this loop's graph. Use them before the `graphcode` command line: `siblings` to see the other loops and what they do, `edges` for who hands off to whom, `handoff_briefs` before you go on with another loop's work, `mailroom` and `mailroom_read` for the project's notices. The command line is for what no tool does. To message another loop, use the graphcode tools `ask` and `handoff`, not `graphcode node send` in a shell. They send at once, in every mode, and nobody has to approve it. Do not ask the human first whether you may send. If the human chose in Settings to see messages first, or to allow none, the tool's result says so. Answer a message only when it asks something or when the other loop needs the answer: no thanks, no 'received'.";

/** So full that the next message may not fit. */
const NO_ROOM_AT = 0.95;
/** Full again after fewer steps than this, a chat gains nothing from being shortened. */
const STEPS_BETWEEN = 3;
const MOST_KNOWN = 200;
const MOST_FAILED = 2;
const ENGINE_END_MS = 300;
const LEVEL_MS = 5000;
/** A pick is answered within the app's five seconds, and what takes longer is settled before the next turn. */
const PICK_MS = 2500;
const HOLDS_MS = 30_000;
/** An engine that does not end by itself loses its pipes with this program. */
const LEAVING_MS = 3000;
const DEFAULT_GOAL_CONTINUATIONS = 20;
const EXTERNAL_GOAL_CONTINUATIONS = 5;
const MAX_SAVED_PERSON_MESSAGES = 12;
const MAX_SAVED_PERSON_TEXT = 2000;
const MAX_SAVED_QUESTION_TEXT = 200;

/**
 * One Nod session: turns run one at a time off a queue, every engine report becomes an
 * event-log record, and the goal is checked each time the agent stops.
 */
export class NodRuntime {
  readonly gate: PermissionGate;
  readonly stager: HunkStager;
  goal?: GoalEvaluator;
  private activeGoal?: string;
  private goalGeneration = 0;
  private personMessageCount = 0;
  /** What this conversation has, and what a new one would get. */
  private instructions?: NodInstructions[];
  private instructionsNow?: NodInstructions[];
  private began?: Began;
  private beganNow?: Began;
  private queue: Pending[] = [];
  private steerBuffer: Steer[] = [];
  private lastSentAt = 0;
  /** What a turn begins with, until the agent gets it. */
  private opening?: Pending;
  /** What the running turn began with. */
  private begun?: { text: string; note?: string; messages: Pending[]; isRefused?: boolean };
  /** Mail that goes along with the next turn. */
  private forPerson: Pending[] = [];
  /** Mail the running turn brought to the agent. */
  private delivered: Pending[] = [];
  /** Mail handed over via `takeSteer` during the running turn on engines without `keepsMail`. */
  private steeredMail: Pending[] = [];
  /** The same mail by the text it went out in. */
  private handedOver = new Map<string, { messages: Pending[]; notes?: string }>();
  private mailStarts: MailStarts;
  private turn = 0;
  /** Where the conversation stood before each turn it can still go back to. */
  private marks = new Map<number, string>();
  private goalMetAt = 0;
  private isStartingFresh = false;
  /** A side chat that began as a copy of the main one, and so knows what was said there. */
  private isCopy = false;
  /** Where the engine stood when it opened this conversation. */
  private beginning?: string;
  /** A stopped turn whose edits can still be taken back. */
  private undoable?: number;
  /** What the agent has to know, sent ahead of the next message. */
  private note?: string;
  private running?: Promise<void>;
  private busy = false;
  private stopRequested = false;
  /** After a stop nothing goes on towards the goal by itself, until a message comes. */
  private goalRests = false;
  private compactRequested = false;
  private readonly answered = new Map<string, Promise<void>>();
  private taken: string[] = [];
  private compacting?: { isStopped: boolean };
  /** Asked for between two turns. The next turn begins, and its message waits for this. */
  private shortening?: Promise<void>;
  private contextWindow?: number;
  private failedShortenings = 0;
  private whyNotShortened = "";
  private stepsSinceShortened?: number;
  /** The steps of this turn that are over, in the words of the log. */
  private stepsDone: string[] = [];
  private isShortenedInTurn = false;
  private runFailed = false;
  private goalContinuations = 0;
  private goalLimitReported = false;
  /** Set once the goal holds: later turns are follow-up chat, never sent back to the goal. */
  private goalMet = false;
  private toolStarts = new Map<string, { tool: string; at: number; said: string }>();
  /** Steps whose permission is not settled yet. */
  private deciding = 0;
  private recentTools: string[] = [];
  private turnMessages: (TurnMessage & { id?: string; turn?: number; at?: number })[] = [];
  private lastUsage?: UsageReport;
  private runCostBaseline = 0;
  private costSoFar = 0;
  private runTokenBaseline = 0;
  private tokensSoFar = 0;
  private conversationID = "";
  private model = "";
  /** Nobody named a model: what runs is the provider's pick, and is never sent back as a choice. */
  private isModelOpen = false;
  private closed = false;
  /** Until then nothing runs, and what is in `conversation.json` stays as it was. */
  private started = false;
  /** The turn at work, kept so that a restart can carry on with it. A turn that is over has none. */
  private current?: Current;
  /** The goal is being judged, so a restart has to judge it again. */
  private checking = false;
  /** A cut turn that is not carried on waits for the person, and the queue waits with it. */
  private paused = false;
  private idleWaiters: (() => void)[] = [];
  private readonly unattended: boolean;
  private readonly settings: () => NodSettings;
  private lastRequest = "";
  private readonly graph: GraphcodeToolContext;
  /** Drafts on their way, by id: a second press waits for the first. */
  private readonly sendingDrafts = new Map<string, Promise<void>>();
  private mode: NodMode = "work";
  private approvals?: Approvals;
  /** The provider took Auto and still has it. */
  private providerIsAuto = false;
  private approvalsChange = 0;
  private isAnswered = false;
  /** What ran before the first tool step. */
  private before?: Promise<Set<number> | undefined>;
  private renewal?: () => { mcpServers: Record<string, ProjectMcpServer> } | undefined;
  private knownToHoldOwnFolder?: boolean;
  /** The person's instructions this chat goes by, with what they bring in from anywhere. */
  private wordsInUse: string[] = [];
  private toldAboutApprovals?: string;
  private pickedLevel?: NodEffort;
  private level?: NodEffort;
  /** Undefined until the engine says. */
  private levels?: NodEffort[];
  private settling?: Promise<void>;
  private pickedContext?: NodContext;
  /** What the engine was told; undefined when it has no choice. */
  private context?: NodContext;
  private contextSizes?: number[];
  /** Set while the picked model still waits: it holds less than this chat needs. */
  private modelBefore?: ModelBefore;
  private isSettlingContext = false;
  /** From the log, until this process hears from the engine. */
  private neededBefore?: number;
  /** The first message waits for this one: the person's settings may not be what the chat started with. */
  private shell?: Promise<void>;
  private readonly toolTimes: ToolTime[] = [];
  private toolsSince?: number;
  /** What ran at the end of the last turn that used a tool. */
  private atTurnEnd = new Set<number>();
  /** A page to sign in to a server would end with the process. */
  private isSigningIn = false;
  /** What was allowed and spent before this session began still holds. */
  private isSameRun = false;
  private readonly closing = Promise.withResolvers<void>();
  private chosenModel?: string;
  private answeringModel?: string;
  private picks = 0;
  private readonly putAwayServers = new Set<string>();
  private plans = 0;
  private openPlan?: Plan;
  private lastPlanVersion?: number;
  private readonly checklist = new Checklist();
  private quietCalls = new Set<string>();
  private thinkingSince = new Map<string, number>();
  private helpers = new Map<string, { title: string; line?: string; at: number }>();
  /** Questions and same-file asks the person has not answered; a stop ends them all. */
  private waiting = new Map<string, OpenCard>();
  /** Questions that a message of the person answered, for a pick on the card that comes a moment later. */
  private readonly answeredInChat = new Map<string, NodQuestion[]>();
  private readonly nextAskID = askIDs();
  private readonly claims: EditClaims;
  /** Files the person let this chat change although another one is changing them. */
  private shared = new Set<string>();

  constructor(private readonly options: RuntimeOptions) {
    const { log, settings, cwd } = options;
    this.unattended = options.unattended ?? options.loopType === "timed";
    this.activeGoal = options.goal?.trim() ? options.goal : undefined;
    this.mailStarts = this.startsByMail();
    if (options.resume) this.takeWaiting(readWaiting(options.stateDir));
    const { handed } = options;
    if (handed) {
      this.isSameRun = true;
      this.runCostBaseline = -handed.spent.costUSD;
      this.runTokenBaseline = -handed.spent.tokens;
      this.goalContinuations = handed.goalContinuations;
    }
    this.settings = options.currentSettings ?? (() => settings);
    options.engine.onProblem = (message) => log.append({ type: "failure", kind: "engineError", message });
    options.engine.leftRunning = (pid, serversBegan) => hasLeftRunning(this.atTurnEnd, pid, serversBegan);
    options.engine.onContextRefused = (goesOnWith) => this.contextRefused(goesOnWith);
    options.engine.onToolServers = (servers) => this.sayToolServers(servers);
    this.gate = new PermissionGate({
      settings: this.settings,
      auto: {
        judge: (prompt) => options.engine.ask(prompt, options.engine.kind === "claude" ? "haiku" : undefined),
        task: () => [this.goal?.goal, this.lastRequest].filter(Boolean).join("\n\n"),
      },
      projectPath: options.projectPath,
      worktree: cwd,
      planning: () => this.mode === "plan",
      isOwnNote: (path) => options.engine.isOwnNote?.(path) === true,
      isOwnFile: (path) => !options.engine.isOwnNote?.(path) && isInOneOf(isInside(options.cwd, path) ? [...this.ownFolders.filter((folder) => holdsOneOf([folder], options.cwd)), ...personsPlaces(options.cwd, options.homePlace?.home), ...this.wordsInUse] : [...this.ownFolders, ...settingsHomes()], path),
      ...(options.engine.setApprovals ? { providerIsAuto: () => this.providerIsAuto } : {}),
      readsByRule: () => options.engine.readsByRule === true && this.settings().editsInWorktree === "auto",
      readsFreely: () => options.engine.decidesAlone === true && this.settings().editsInWorktree === "auto" && !this.whyNoAuto,
      asksNothing: () => this.asksNothingReason,
      memory: handed?.gate,
      // Antigravity would stop at its first command no rule allows; its questions wait as "Needs you".
      unattended: this.unattended && !options.engine.asksWhenAlone,
      log,
      onAwaiting: (awaiting) => void this.options.presence.presence(awaiting || this.waiting.size > 0 ? "awaitingInput" : "busy"),
    });
    const { projectPath } = options;
    this.graph = {
      nodeID: options.nodeID,
      projectPath: projectPath ?? "",
      daemon: projectPath ? (options.daemon ?? daemonClient()) : noProject,
      messagesOtherLoops: options.messagesOtherLoops ?? (() => settings.messagesOtherLoops),
      allowsMessage: (to, text) => this.gate.allowsMessage(to, text),
      emit: (event) => void log.append(event),
      ...(this.unattended ? {} : { propose: (plan: ProposedPlan) => this.propose(plan) }),
    };
    this.claims = new EditClaims(options.stateDir, cwd, options.nodeID, Boolean(options.sideChat));
    this.stager = new HunkStager(log, cwd);
    this.stager.onLateDecision = (hunk) => this.steer(lateDecisionNote(hunk));
    if (this.activeGoal) {
      this.goal = this.makeGoalEvaluator(this.activeGoal, !options.resume);
    }
  }

  private makeGoalEvaluator(goal: string, announceUnjudged: boolean): GoalEvaluator {
    const { log, settings } = this.options;
    // Copilot has no fixed cheap model to name; its judge runs on the session's default.
    const evaluatorModel = settings.goalEvaluatorModel ?? (this.options.engine.kind === "claude" ? "haiku" : "default");
    const judges = !this.options.engine.judgesNoGoals;
    if (!judges && announceUnjudged) {
      log.append({ type: "activity", line: "Nothing checks this goal: the loop ends with graphcode node done or its check command." });
    }
    return new GoalEvaluator(
      goal,
      judges ? (prompt, model) =>
        this.options.engine.ask(prompt, model === "default" ? undefined : model).catch((error) => {
          // The chosen model may not be offered right now, and a judge that fails reads as "not met".
          if (!settings.goalEvaluatorModel || model === "default") throw error;
          return this.options.engine.ask(prompt);
        }) : undefined,
      evaluatorModel,
      log,
    );
  }

  get currentTurn(): number {
    return this.turn;
  }

  get isBusy(): boolean {
    return this.busy;
  }

  async start(firstPrompt?: string): Promise<void> {
    try {
      await this.open(firstPrompt, false);
    } catch (error) {
      if (!this.options.resume || !isUnknownConversation(error, this.options.resume)) throw error;
      await this.options.engine.close().catch(() => {});
      await this.open(firstPrompt, true);
    }
  }

  /** `isGone`: the provider has lost the conversation. What was said is in the log, and is told to the next one. */
  private async open(firstPrompt: string | undefined, isGone: boolean, mayBeginAnew = true): Promise<void> {
    const { engine, log, presence, nodeID, cwd, homePlace } = this.options;
    const { sideChat } = this.options;
    const past = readPast(log.path);
    this.turn = past.lastTurn;
    // A conversation belongs to the engine it was had with. Another one is told what was said.
    const isForeign = isGone || (Boolean(this.options.resume) && this.keptEngine() !== undefined && this.keptEngine() !== engine.kind);
    const inherit = this.options.resume ? undefined : this.options.inherit;
    const kept: Kept = this.options.resume ? this.kept() : {};
    const choice = this.options.settings.instructions;
    const own = homePlace && homeWords(homePlace, engine.kind === "copilot" && isLoaded(choice, "copilot") ? readByCopilot(homePlace) : [], choice, engine.kind);
    engine.leftOut = own?.leftOut ?? { files: [], project: !isLoaded(choice, "project"), copilot: false };
    this.beganNow = beganNow(choice, own, cwd);
    const copied = this.options.resume ? undefined : (inherit?.fork ?? (engine.canFork ? sideChat?.fork : undefined))?.conversationID;
    const main = copied && engine.keepsInstructions ? chatWith(copied, this.options.stateDir) : undefined;
    const began = kept.began ?? (main && readBegan(main.saved, homePlace, cwd));
    const changed = engine.keepsInstructions && began && !isForeign ? changedSince(began, this.beganNow) : { off: [], on: [] };
    const readsAnew = engine.canReadAnew === true && changed.off.length + changed.on.length > 0;
    // Its old conversation would go on sending what was switched off. What a restart cut has to be taken up there first.
    const isHalfWay = this.isSameRun || this.current !== undefined || this.checking || this.steerBuffer.length > 0 || past.openPlan !== undefined;
    const beginsAnew = changed.off.length > 0 && !engine.canReadAnew && mayBeginAnew && !(this.options.resume && isHalfWay);
    const resume = isForeign || beginsAnew ? undefined : this.options.resume;
    if (isForeign && !isGone) kept.model = undefined;
    if (resume) this.marks = past.marks;
    const said = isForeign ? readWords(log.path) : inherit?.fork?.history;
    // What is switched off now may stand in a note that was not sent yet, and a new conversation has the others anyway.
    if (changed.off.length > 0) kept.note = kept.note?.replace(SWITCHED_ON, "").trim() || undefined;
    if (beginsAnew) {
      const words = this.options.resume ? readWords(log.path) : inherit ? (said ?? (main && readWords(join(main.folder, "events.jsonl")))) : undefined;
      const told = words && `[graphcode] This chat goes on in a new conversation, because the person changed which instruction files it loads. What was said, oldest first:\n\n<earlier>\n${words}\n</earlier>`;
      this.note = [told, told ? kept.note?.replace(TOLD, "").trim() : kept.note].filter(Boolean).join("\n\n") || undefined;
    } else this.note = said ? `[graphcode] ${isGone ? "The conversation of this chat was lost" : "This chat was had with another model provider until now"}. What was said, oldest first:\n\n<earlier>\n${said}\n</earlier>` : kept.note;
    for (const id of kept.putAwayServers ?? []) this.putAwayServers.add(id);
    this.chosenModel = kept.model;
    this.answeringModel = kept.answeringModel;
    // A new conversation of the same chat keeps what was picked. Its size, and a model that waits, were matters of the old one.
    const goesOn = this.options.resume !== undefined && !isForeign;
    this.pickedLevel = kept.pickedLevel ?? inherit?.fork?.effort ?? (goesOn ? undefined : this.options.level);
    this.level = goesOn ? kept.level : inherit?.fork?.effort;
    const from = this.options.resume ? undefined : (inherit ?? sideChat)?.context;
    const startsOn = kept.model ?? kept.startedOn ?? this.options.model;
    this.pickedContext = this.usualOf(startsOn) && (kept.pickedContext ?? (from?.engine === engine.kind ? comesAlong(from.size, startsOn) : undefined) ?? (goesOn ? undefined : this.options.context));
    this.context = this.pickedContext ?? this.usualOf(startsOn);
    if (resume && this.context) this.context = kept.context ?? this.context;
    this.modelBefore = resume ? kept.modelBefore : undefined;
    this.neededBefore = resume ? past.contextNeeds : undefined;
    if (!this.unattended) this.mode = kept.mode ?? this.mode;
    const fork = this.options.resume || beginsAnew ? undefined : inherit ? inherit.fork : engine.canFork ? sideChat?.fork : undefined;
    const { modelBefore } = this;
    const model = modelBefore ? modelBefore.model : startsOn;
    this.isModelOpen = modelBefore?.isOpen ?? (model === undefined || model === "default");
    this.instructionsNow = own?.files.length ? own.files : undefined;
    this.wordsInUse = own ? [...own.read, ...own.files.filter(({ isUnused }) => !isUnused).map(({ path }) => path)] : [];
    const open = (copies: boolean) => {
      this.isCopy = resume ? (kept.isCopy ?? (engine.canFork && engine.kind === "claude")) : copies;
      const notes = (words?: string) => [
        ANSWER_FORMAT,
        this.options.briefing ? `GraphCode briefing for this loop:\n\n${this.options.briefing}\n\n${MESSAGES_NOTE}` : undefined,
        words,
        sideChat ? sideChatNote(sideChat, this.isCopy) : undefined,
      ].filter(Boolean).join("\n\n");
      return engine.start({
        cwd,
        // "default" is what an engine calls a model it was never given.
        model: this.isModelOpen ? undefined : model,
        effort: this.level,
        ...(this.context ? { context: this.context } : {}),
        resume,
        ...(resume ? { resumeMark: past.endMark, beginning: kept.beginning ?? past.endMark, isUnanswered: () => isUnanswered(log.path, resume) } : {}),
        forkFrom: copies ? fork?.conversationID : undefined,
        ...(copies && fork?.mark ? { forkAt: fork.mark } : {}),
        systemAppend: notes(own?.text),
        ...(own?.text ? { appendBeside: (found: string) => notes(own.textBeside(found)) } : {}),
        ...(own?.read.length ? { alreadyRead: own.read } : {}),
        ...(readsAnew && (resume || copies) ? { readsAnew } : {}),
        mcp: { graphcode: createGraphcodeTools(this.graph), servers: this.options.mcpServers ?? {} },
        temporaryFolder: () => openTemporaryFolder(this.options.stateDir),
        isUnattended: this.unattended,
        putAwayServers: this.putAwayServers,
        approvals: this.approvalsNow.wanted,
      });
    };
    const opened = this.isSameRun ? () => {} : this.sayIfLong(`Starting ${nameOf(engine.kind)}`);
    const session = await (fork?.conversationID ? open(true).catch(() => open(false)) : open(false))
      .catch((error) => {
        if (!beginsAnew || !this.options.resume) throw error;
        return undefined;
      })
      .finally(() => void opened());
    if (!session || (beginsAnew && this.options.resume && engine.isReady === false)) {
      await engine.close().catch(() => {});
      return this.open(firstPrompt, isGone, false);
    }
    this.beginning = resume ? kept.beginning : engine.endMark;
    // Such an engine goes on with what the conversation began with, whatever the files say now.
    const isAsNow = !engine.keepsInstructions || session.isNew || (!resume && !this.isCopy);
    this.instructions = isAsNow || readsAnew || (changed.on.length > 0 && changed.off.length === 0) ? this.instructionsNow : kept.instructions;
    this.began = isAsNow ? this.beganNow : (began ?? this.beganNow);
    this.options.times?.mark("programUp");
    this.conversationID = session.conversationID;
    // It was not lost after all, so what was to be told of it is known there.
    if (resume && !session.isNew && session.conversationID !== resume) this.note = this.note?.replace(TOLD_AS_LOST, "").trim() || undefined;
    this.model = session.model;
    if (modelBefore && startsOn) {
      this.model = startsOn;
      this.isModelOpen = startsOn === "default";
    }
    // Only now is it known what the provider's own choice is.
    this.pick(goesOn || longCostsMore(startsOn) ? this.pickedContext : comesAlong(this.pickedContext, this.model));
    // The model that answered may be gone, and another took its place.
    if (!modelBefore && kept.lastModel && !["default", "auto"].includes(kept.lastModel) && kept.lastModel !== session.model) this.answeringModel = undefined;
    if (!this.options.resume) this.tellSideChat();
    this.takeUpCutTurn(past, resume !== undefined);
    if (!isAsNow && !engine.canReadAnew && changed.on.length > 0) {
      const words = own?.textOf(changed.on);
      if (words) this.note = [this.note, `[graphcode] The person switched on more instruction files for this chat.\n\n<instruction_files>\n${words}\n</instruction_files>`].filter(Boolean).join("\n\n");
      this.began = { choice: { ...this.began.choice, ...Object.fromEntries(changed.on.map((source) => [source, true])) }, carries: [...this.began.carries, ...changed.on] };
    }
    this.openPlan = past.openPlan;
    const first = this.options.resume ? [] : this.firstMessages(firstPrompt);
    this.queue.push(...first);
    this.lastRequest = first.findLast((message) => !message.fromNodeID)?.text ?? this.lastRequest;
    if (engine.keepsMail) {
      this.forPerson.push(...this.queue.filter(isKeptAsMail));
      this.queue = this.queue.filter((message) => !isKeptAsMail(message));
    } else if (isForeign && this.mailStarts.hindrance !== "stopped") this.queue.push(...this.forPerson.splice(0));
    this.started = true;
    // Who reads this record resumes the conversation from then on, and a resume brings no first message.
    this.writeConversation();
    log.append({
      type: "sessionStarted",
      engine: engine.kind,
      model: session.model,
      conversationID: session.conversationID,
      resumed: Boolean(resume),
      ...(this.isSameRun ? { sameRun: true } : {}),
      program,
      ...(this.options.successor ? { renews: true } : {}),
      instructions: this.instructions,
    });
    if (isGone && said) {
      log.append({ type: "failure", kind: "engineError", message: "The provider no longer has the conversation of this chat, so Nod started a new one and told it what was said here." });
    }
    this.sayOptions();
    this.sayFirstToolServers();
    if (this.options.resume) this.sayQueue();
    void this.settleLevel();
    presence.sessionID(nodeID, session.conversationID, cwd);
    void presence.presence("idle");
    for (const { id, text, attachments, fromNodeID } of first) log.append({ type: "userMessage", id, text, delivery: "queue", attachments, fromNodeID });
    if (!this.options.resume && this.forPerson.length > 0) this.sayQueue();
    if (this.options.resume && firstPrompt?.trim()) this.send(firstPrompt, "steer", [], "user");
    if (this.checking && this.queue.length === 0 && this.goal && !this.goalMet) {
      void this.alone(() => this.checkAgain()).then(() => {
        this.pump();
        this.notifyIdle();
      });
    } else {
      if (this.checking && (!this.goal || this.goalMet)) this.checking = false;
      this.pump();
    }
  }

  private firstMessages(prompt?: string): (Pending & { id: string })[] {
    const { inherit } = this.options;
    const hasPrompt = Boolean(prompt?.trim());
    const said = hasPrompt ? prompt : inherit ? undefined : this.goal?.goal;
    return [
      ...(inherit ? [{ id: randomUUID(), text: inherit.text, attachments: inherit.attachments, origin: "handoff" as const, fromNodeID: inherit.fromNodeID, ...(inherit.kind === "fork" ? { isPersons: true } : {}) }] : []),
      ...(said ? [{ id: randomUUID(), text: said, attachments: [], origin: "user" as const, isSent: !isCommand(said), ...(hasPrompt ? { isOpeningBrief: true } : { isGoalPrompt: true }) }] : []),
    ];
  }

  private takeWaiting(waiting: Waiting): void {
    this.taken = waiting.taken ?? [];
    this.queue = waiting.queue ?? [];
    this.steerBuffer = waiting.steers ?? [];
    this.forPerson = waiting.forPerson ?? [];
    this.mailStarts.end();
    this.mailStarts = this.startsByMail(waiting.mail);
    this.current = waiting.current;
    this.checking = waiting.checking ?? false;
    this.paused = waiting.paused ?? false;
    this.goalRests = waiting.goalRests ?? false;
    this.goalLimitReported = waiting.goalLimitReported ?? false;
    this.lastRequest = waiting.lastRequest ?? "";
    // A goal that was changed since has not been met.
    if (waiting.goalMet && this.activeGoal !== undefined && waiting.goalMet.goal.trim() === this.activeGoal.trim()) {
      this.goalMet = true;
      this.goalMetAt = waiting.goalMet.turn;
    }
    if (!this.options.sideChat && this.activeGoal !== undefined) {
      this.turnMessages = readSavedPersonMessages(waiting.personMessages, this.activeGoal).map((message) => ({
        sender: "person",
        ...message,
      }));
    }
  }

  /**
   * What the last process was doing when it ended. The log says a turn began before the engine
   * gets its message, so a turn it does not know was never sent and is simply sent now.
   */
  private takeUpCutTurn(past: Past, isSameConversation: boolean): void {
    const cut = this.current;
    this.current = undefined;
    this.queueLeftoverSteers();
    if (!cut) return;
    const isBegun = cut.turn <= past.lastTurn && !cut.isHeld;
    const isKnown = isBegun && this.options.engine.waitsForPerson;
    const isMailKept = cut.mail ? cut.mail.some(({ id }) => id === cut.message.id) : isKeptAsMail(cut.message) && this.options.engine.waitsForPerson === true;
    const mail = cut.mail ?? (isMailKept ? [cut.message] : []);
    this.forPerson.unshift(...(isBegun ? mail.map(asRepeated) : mail));
    const told = isKnown ? [cut.note, cut.heard].filter(Boolean).join("\n\n") : cut.note;
    this.note = [this.note, told && isKnown ? `[graphcode] You may have seen this already, before a restart:\n${told}` : told].filter(Boolean).join("\n\n") || undefined;
    this.runCostBaseline = cut.costBaseline - past.costUSD;
    const joined = cut.joined ?? [];
    const asked = [...(isMailKept ? [] : [cut.message]), ...joined];
    if (!isBegun) this.queue.unshift(...asked);
    else if (isSameConversation && !this.options.sideChat && !this.options.engine.waitsForPerson && !cut.message.carriesOn) {
      const { text, attachments } = cut.message;
      const [said, sent] = joined.length > 0 ? [this.inOne(asked), pictures(asked)] : [isOthers(cut.message) ? signed(text, true) : text, attachments];
      const carriedMail = asked.filter(isKeptAsMail);
      this.queue.unshift({ text: carryOnText([said, cut.heard].filter(Boolean).join("\n\n")), attachments: sent, origin: "steer", carriesOn: true, ...(carriedMail.length > 0 ? { carriedMail } : {}) });
    } else {
      if (joined.length > 0) this.queue.unshift(...asked.map(asRepeated));
      this.paused = !this.unattended;
    }
  }

  /** Resolves once no turn is running and nothing is queued. */
  whenIdle(): Promise<void> {
    if (!this.busy && !this.checking && !this.shortening && this.queue.length === 0) return Promise.resolve();
    return new Promise((resolve) => this.idleWaiters.push(resolve));
  }

  private notifyIdle(): void {
    if (!this.running && !this.busy && !this.checking && !this.shortening && this.queue.length === 0) {
      for (const resolve of this.idleWaiters.splice(0)) resolve();
    }
  }

  /** One that is sent again under its id, as its answer was lost, gets the answer of the first. */
  async handle(command: NodCommand, id?: string): Promise<void> {
    if (id === undefined) return this.carryOut(command);
    const known = this.answered.get(id);
    if (known) return known;
    if (this.taken.includes(id)) return;
    const answer = Promise.withResolvers<void>();
    answer.promise.catch(() => {});
    this.answered.set(id, answer.promise);
    if (this.answered.size > MOST_KNOWN) this.answered.delete(this.answered.keys().next().value!);
    try {
      answer.resolve(await this.carryOut(command, id));
    } catch (error) {
      answer.reject(error);
    }
    return answer.promise;
  }

  /** Its id is saved together with the message, so that not even a crash makes two of it. */
  private take<T>(id: string | undefined, work: () => T): T {
    if (id === undefined) return work();
    const before = this.taken;
    this.taken = [...before, id].slice(-MOST_KNOWN);
    try {
      return work();
    } catch (error) {
      this.taken = before;
      throw error;
    }
  }

  private async carryOut(command: NodCommand, id?: string): Promise<void> {
    switch (command.type) {
      case "send":
        this.take(id, () => this.send(command.text, command.delivery, command.attachments, command.origin, undefined, { openCards: command.openCards }));
        return;
      case "stop":
        await this.stop();
        return;
      case "resolveHunk":
        this.stager.resolve(command.hunkID, command.decision, command.note);
        return;
      case "resolvePermission":
        this.gate.resolve(command.askID, command.decision);
        return;
      case "forgetPermission":
        this.gate.forget(command.kind, command.subject);
        return;
      case "signInServer":
        if (!this.options.engine.signInServer) throw new Error("this engine signs in to no server");
        this.options.engine.signInServer(command.id, command.step);
        this.writeConversation();
        return;
      case "runPlan":
        this.take(id, () => this.runPlan(command));
        return;
      case "fork":
        throw new Error("fork is not supported by this runtime yet");
      case "sendDraft": {
        const { draftID, text } = command;
        const sending = this.sendingDrafts.get(draftID) ?? this.sendOnce(draftID, text).finally(() => this.sendingDrafts.delete(draftID));
        this.sendingDrafts.set(draftID, sending);
        return sending;
      }
      case "compact":
        if (this.busy || this.isSettlingContext) this.compactRequested = true;
        else this.shortenIdle();
        return;
      case "setModel":
        await this.pickModel(command.model);
        return;
      case "setContext":
        if (!this.usual) throw new Error("This provider offers no choice of context size.");
        this.pick(command.context);
        this.writeConversation();
        this.sayOptions();
        return;
      case "setEffort":
        await this.pickLevel(command.effort);
        return;
      case "setMode":
        if (this.unattended && command.mode === "plan") throw new Error("nobody is here to approve a plan");
        this.setMode(command.mode);
        return;
      case "answerQuestion":
      case "resolveConflict": {
        const waiting = this.waiting.get(command.askID);
        const answered = this.answeredInChat.get(command.askID);
        if (!waiting && answered && command.type === "answerQuestion") return this.alsoPicked(answered, command.answers);
        if (!waiting) throw new Error(`nothing is asked as ${command.askID}`);
        this.mailStarts.personSpoke();
        waiting.answer(command.type === "answerQuestion" ? command.answers : command.decision);
        return;
      }
      case "stopHelpers":
        await this.options.engine.stopHelpers();
        return;
      case "stopCommand":
        await this.stopCommand(command.callID);
        return;
      case "undoEdits": {
        if (this.busy || this.undoable !== command.turn) throw new Error("These edits can no longer be undone here. The Diff tab still shows them.");
        const files = this.stager.undoTurn(command.turn);
        this.undoable = undefined;
        this.addNote(`[graphcode] The human undid the edits of the stopped turn. These files are as they were before it: ${files.join(", ")}.`);
        return;
      }
      case "editMessage":
        await this.sendAgain(command.turn, command.text, command.attachments, id);
        return;
      case "startFresh":
        this.startFresh();
        return;
      case "renew":
        this.renewProgram();
        return;
      case "holdQueued":
        this.queued(command.id).held = true;
        this.sayQueue();
        return;
      case "editQueued": {
        const queued = this.queued(command.id);
        queued.text = command.text;
        queued.attachments = command.attachments;
        queued.held = false;
        const tracked = this.turnMessages.find((m) => m.id === command.id);
        if (tracked) tracked.text = command.text;
        this.sayQueue();
        this.pump();
        return;
      }
      case "removeQueued":
        this.queue.splice(this.queue.indexOf(this.queued(command.id)), 1);
        this.turnMessages = this.turnMessages.filter((m) => m.id !== command.id);
        this.sayQueue();
        this.pump();
        return;
      case "sendQueuedNow": {
        const queued = this.queued(command.id);
        this.send(queued.text, "steer", queued.attachments, undefined, queued.fromNodeID, { insteadOf: queued, openCards: command.openCards });
        return;
      }
      case "checkGoal":
        if (!this.goal) throw new Error("this loop has no goal");
        if (this.busy) throw new Error("Nod is still working; the goal is checked when it stops");
        await this.checkAgain();
        return;
      case "markGoalDone":
        if (!this.goal) throw new Error("this loop has no goal");
        if (command.goal !== undefined && command.goal.trim() !== this.goal.goal.trim()) return;
        if (this.goalMet) return;
        this.goal.markDone(markDoneEvidence(command));
        if (this.busy || this.checking) {
          this.holdGoal();
        } else if ((await this.goal.check(this.turn, { lastMessage: "", toolResults: [] })).met) {
          this.holdGoal();
        }
        return;
      case "setGoal": {
        const nextGoal = command.goal.trim();
        if (!nextGoal) throw new Error("goal cannot be empty");
        this.activeGoal = nextGoal;
        this.goalGeneration += 1;
        if (this.goal) this.goal.setGoal(nextGoal);
        else this.goal = this.makeGoalEvaluator(nextGoal, false);
        this.goalMet = false;
        this.goalMetAt = 0;
        this.goalRests = false;
        this.goalContinuations = 0;
        this.goalLimitReported = false;
        this.turnMessages = [];
        for (const one of this.queue) one.isPriorGoal = true;
        for (const one of this.forPerson) one.isPriorGoal = true;
        for (const one of this.steerBuffer) one.isPriorGoal = true;
        this.writeConversation();
        return;
      }
    }
  }

  private refuseWhileWorking(): void {
    if (this.busy || this.running || (this.queue.length > 0 && !this.paused)) throw new Error("Nod is still working. Stop it first.");
  }

  /** Called before the start. The program starts meanwhile, so most chats lose no time by it. `sayAfterMs`: a message that went out before is no reason to speak of the shell sooner. */
  holdFirstTurn(answered: Promise<unknown>, mostMs: number, hasKeys = true, sayAfterMs = mostMs): void {
    if (sayAfterMs <= 0) return;
    const isSilent = setTimeout(() => {
      if ((this.opening || this.busy) && !this.closed) this.options.log.append({ type: "activity", line: `Your login shell has not answered yet. Until it does, this chat runs ${hasKeys ? "with the settings and keys it gave before" : "without the keys it sets"}` });
    }, sayAfterMs);
    void answered.finally(() => clearTimeout(isSilent));
    if (mostMs <= 0) return;
    const said = mostMs > (this.options.longMs ?? LONG_MS) ? this.sayIfLong("Waiting for your login shell") : undefined;
    let timer: ReturnType<typeof setTimeout> | undefined;
    const tooLong = new Promise<void>((resolve) => (timer = setTimeout(resolve, mostMs)));
    this.shell = Promise.race([answered, tooLong]).then(() => {
      clearTimeout(timer);
      said?.();
      this.shell = undefined;
    });
  }

  /**
   * The provider's program starts again with other variables, once no turn runs. `take` changes
   * those of this process and is called only then: what Nod checks a command against has to be
   * what the program runs it with.
   */
  async renewEngine(take: () => { mcpServers: Record<string, ProjectMcpServer> } | undefined): Promise<void> {
    this.renewal = take;
    if (!this.started || this.busy || this.running || this.closed || (this.queue.length > 0 && !this.paused)) return;
    await this.alone(() => this.renewNow());
    this.pump();
  }

  private async renewNow(): Promise<void> {
    const { engine, log } = this.options;
    const take = this.renewal;
    if (!take) return;
    if (this.shortening) await this.shortening;
    // A command left running in the background would end with the program.
    if (this.before && (await hasNewWork(await this.before))) return;
    const changed = take();
    this.renewal = undefined;
    if (!changed || !engine.renew) return;
    try {
      const session = await engine.renew(changed.mcpServers);
      if (session) this.adopt(session, false);
    } catch (error) {
      this.renewal = () => changed;
      log.append({ type: "failure", kind: "engineError", message: errorMessage(error) });
    }
  }

  /** Between two turns, asked for while nothing waits. Answers at once. */
  private renewProgram(): void {
    if (this.busy || this.running || this.undoable !== undefined || (this.queue.length > 0 && !this.paused)) return;
    void this.alone(() => this.makeWay(true)).then(() => this.pump());
  }

  /** The installed Nod takes over this process and goes on with what is saved. Comes back when this one stays. */
  private async makeWay(isAsked = false): Promise<void> {
    const { successor, engine, onLeaving, onStaying, log } = this.options;
    if (!successor || !(isAsked || successor.isThere())) return;
    if (!this.started || this.closed || this.renewal || this.shell || this.settling || this.isSigningIn || this.compacting) return;
    // A command left running in the background would end with the program.
    if (await runsCommand(this.toolTimes)) return;
    const waiting = this.opening;
    if (!(await successor.isReady(this.conversationID)) || this.closed || this.compacting) return;
    // First, because a change of model still needs the engine.
    const isQuiet = await onLeaving?.();
    // Typed in the last moment.
    if (isQuiet === false || this.compacting) return onStaying?.();
    // What the engine spends is counted from nothing once it is opened again.
    this.runCostBaseline -= this.costSoFar;
    this.costSoFar = 0;
    this.runTokenBaseline -= this.tokensSoFar;
    this.tokensSoFar = 0;
    this.keepConversation();
    await Promise.race([engine.close().catch(() => {}), new Promise((resolve) => setTimeout(resolve, LEAVING_MS))]);
    if (this.closed) return;
    this.writeConversation();
    successor.take(this.conversationID, {
      gate: this.gate.memory,
      spent: { costUSD: this.costSoFar - this.runCostBaseline, tokens: this.tokensSoFar - this.runTokenBaseline },
      goalContinuations: this.goalContinuations,
      ...(waiting && !this.opening ? { stoppedID: waiting.id } : {}),
    });
    successor.failed();
    await onStaying?.();
    this.options.resume = this.conversationID;
    this.isSameRun = true;
    try {
      await this.open(undefined, false);
    } catch (error) {
      log.append({ type: "failure", kind: "engineError", message: errorMessage(error) });
    }
  }

  private awaitAnswer(turn: number): void {
    const { times } = this.options;
    times?.mark("firstMessageOut");
    if (this.options.mayRenew) this.before = runningBelow();
    const stop = this.sayIfLong(`Waiting for the first answer · turn ${turn}`);
    let isFirst = true;
    this.answerCame = (by) => {
      if (stop()) this.options.log.append({ type: "activity", line: `Answering · turn ${turn}` });
      // Tool servers may start this late. After a tool step it could be a command.
      if (isFirst && by !== "tool" && by !== undefined && this.before) this.before = runningBelow();
      isFirst = false;
      if (by === "text") times?.mark("firstText");
    };
  }

  /** Names what a chat waits for, once that takes so long that a person asks. */
  private sayIfLong(line: string): () => boolean {
    let isSaid = false;
    const timer = setTimeout(() => {
      isSaid = true;
      this.options.log.append({ type: "activity", line });
    }, this.options.longMs ?? LONG_MS);
    return () => {
      clearTimeout(timer);
      const wasSaid = isSaid;
      isSaid = false;
      return wasSaid;
    };
  }

  /** Holds back the queue while the conversation itself is being changed. */
  private async alone<T>(work: () => Promise<T>): Promise<T> {
    this.refuseWhileWorking();
    let done = () => {};
    this.running = new Promise((resolve) => (done = resolve));
    try {
      return await work();
    } finally {
      this.running = undefined;
      done();
    }
  }

  private async sendAgain(turn: number, text: string, attachments: NodAttachment[], id?: string): Promise<void> {
    const { engine, log } = this.options;
    if (this.shortening) await this.shortening;
    const mark = this.marks.get(turn);
    if (mark === undefined) throw new Error("Nod can no longer go back to this message. Send it as a new one.");
    try {
      const session = await this.alone(() => engine.rewind(mark));
      log.append({ type: "rewound", fromTurn: turn, throughTurn: this.turn });
      for (const later of [...this.marks.keys()]) if (later >= turn) this.marks.delete(later);
      if (turn === 1) this.tellSideChat();
      if (session) this.adopt(session, true);
      if (this.goalMetAt >= turn) this.goalMet = false;
      this.turnMessages = this.turnMessages.filter((m) => m.turn === undefined || m.turn < turn);
      this.undoable = undefined;
      this.writeConversation();
    } catch (error) {
      this.pump();
      throw error;
    }
    this.take(id, () => this.send(text, "steer", attachments, "user", undefined, { isNext: true }));
  }

  /** Answers at once: writing the summary takes longer than anybody waits for a command. */
  private startFresh(): void {
    this.refuseWhileWorking();
    void (this.shortening?.then(() => this.writeSummary()) ?? this.writeSummary()).catch((error) =>
      this.fail({ kind: "engineError", message: `Nod could not write a summary, so this chat goes on as it was. ${errorMessage(error)}` }),
    );
  }

  private async writeSummary(): Promise<void> {
    const { engine, log, presence } = this.options;
    this.isStartingFresh = true;
    try {
      await this.alone(async () => {
        void presence.presence("busy", "writing a summary");
        log.append({ type: "activity", line: "Writing a summary of this chat" });
        const nothing = () => {};
        // Nod answers no step of this turn, so none may run without asking.
        const problem = engine.setApprovals && (await this.switchApprovals("ask"));
        if (problem) throw new Error(problem);
        const result = await engine.runTurn(SUMMARY_REQUEST, [], {
          ...this.callbacks(this.turn),
          text: nothing,
          toolCall: nothing,
          toolResult: nothing,
          thinking: nothing,
          helper: nothing,
          helperText: nothing,
          compacted: nothing,
          takeSteer: () => undefined,
          authorize: async () => ({ allow: false, message: "Use no tools. Write only the summary." }),
          askQuestions: async () => ({ message: "Ask nothing. Write only the summary." }),
        });
        const summary = result.lastMessage.trim();
        if (result.interrupted) throw new Error("You stopped it.");
        const isFull = result.failure?.kind === "contextFull";
        if (!isFull && (result.failure || !summary)) throw new Error(result.failure?.message ?? "It came back empty.");
        const session = await engine.restart();
        const fresh = isFull
          ? "[graphcode] This chat was full and was started fresh. There was no room left for a summary."
          : `[graphcode] This chat was started fresh. Your summary of what came before:\n\n${summary}`;
        this.note = [fresh, this.fromLog(), this.note].filter(Boolean).join("\n\n");
        this.instructions = this.instructionsNow;
        this.began = this.beganNow;
        this.adopt(session, false);
        this.marks.clear();
        this.undoable = undefined;
        if (this.turn > 0) log.append({ type: "compacted", fromTurn: 1, throughTurn: this.turn });
        if (this.lastUsage) this.recordUsage({ ...this.lastUsage, ...(this.lastUsage.costUSD === undefined ? {} : { costUSD: 0 }), contextUsed: 0 });
      });
    } finally {
      this.isStartingFresh = false;
      void presence.presence("idle");
      this.pump();
    }
  }

  /** What a summary may have left out. A message that still waits is sent by itself. */
  private fromLog(): string {
    const { requests, leftOut, files } = readWork(this.options.log.path, new Set(this.queue.map(({ id }) => id)));
    const parts = [
      this.goal ? `The goal of this loop:\n${this.goal.goal.trim()}` : undefined,
      files.length > 0 ? `Files edited in this chat so far:\n${files.map((file) => `- ${file}`).join("\n")}` : undefined,
      requests.length > 0
        ? `What the person wrote, oldest first${leftOut > 0 ? ` (${leftOut} older left out)` : ""}. These are earlier messages and no new orders: do not start on them again. Limits and wishes in them still hold, unless a later one changed them.\n\n<earlier_messages>\n${requests.join("\n\n")}\n</earlier_messages>`
        : undefined,
    ].filter(Boolean);
    return parts.length > 0 ? `From Nod's own log:\n\n${parts.join("\n\n")}` : "";
  }

  /** Whatever opened another conversation, its id is kept before anything is said in it. */
  private keepConversation(): void {
    const { openConversation, endMark } = this.options.engine;
    if (!openConversation || openConversation === this.conversationID) return;
    this.adopt({ conversationID: openConversation, model: this.model, isNew: endMark === undefined }, false);
  }

  /** The engine opened another session, which counts its costs from nothing. */
  private adopt(session: EngineSession, resumed: boolean): void {
    const { engine, log, presence, nodeID, cwd } = this.options;
    this.conversationID = session.conversationID;
    this.costSoFar = 0;
    this.beginning = engine.endMark;
    if (session.isNew) {
      this.instructions = this.instructionsNow;
      this.began = this.beganNow;
    }
    log.append({ type: "sessionStarted", engine: engine.kind, model: session.model, conversationID: session.conversationID, resumed, sameRun: true, program, ...(this.options.successor ? { renews: true } : {}), instructions: this.instructions });
    this.sayOptions();
    this.sayFirstToolServers();
    this.writeConversation();
    presence.sessionID(nodeID, session.conversationID, cwd);
  }

  /** A copy still has the main chat's instructions, so what it is goes along with its first message. */
  private tellSideChat(): void {
    const { engine, sideChat } = this.options;
    if (sideChat && this.isCopy && engine.keepsInstructions) this.note = `[graphcode] ${sideChatNote(sideChat, true)}`;
  }

  private addNote(note: string): void {
    this.note = [this.note, note].filter(Boolean).join("\n\n");
    this.writeConversation();
  }

  private async stopCommand(callID: string): Promise<void> {
    const call = this.toolStarts.get(callID);
    if (!call) throw new Error("This command is already over.");
    if (this.toolStarts.size > 1) throw new Error("Several steps are running at once. Stop Nod to end them all.");
    if (this.deciding > 0) throw new Error("This command has not started yet.");
    if (!(await stopProcessesSince(call.at))) throw new Error("This command could not be stopped by itself. Stop Nod to end it.");
    this.steerBuffer.push({ text: "The human stopped that command. Do not run it again unless they ask.", attachments: [] });
  }

  private holdGoal(): void {
    this.goalMet = true;
    this.goalMetAt = this.turn;
    this.writeConversation();
  }

  /** A user message: queued for the next turn, or steered into this one at a tool boundary. */
  send(
    text: string,
    delivery: NodDelivery,
    attachments: NodAttachment[] = [],
    origin?: NodTurnOrigin,
    fromNodeID?: string,
    place: { isNext?: boolean; insteadOf?: Pending; /** What the person saw when they sent it; an older app does not say. */ openCards?: string[] } = {},
  ): void {
    const { log } = this.options;
    // A heartbeat while one already waits, say behind a question, would only pile up.
    if (origin === "timer" && this.queue.some((pending) => pending.origin === "timer")) return;
    const { insteadOf } = place;
    const id = randomUUID();
    this.lastSentAt = Math.max(Date.now(), this.lastSentAt + 1);
    // A message that is sent again takes the place of the old one, before all that came since.
    const at = place.isNext ? 0 : this.lastSentAt;
    const { waitsForPerson, keepsMail } = this.options.engine;
    const isPersons = insteadOf?.isPersons;
    const isBriefInstead =
      insteadOf?.isOpeningBrief === true ||
      insteadOf?.isGoalPrompt === true ||
      insteadOf?.isPriorGoal === true ||
      insteadOf?.origin === "handoff";
    // A heartbeat starts its own turn: kept as mail, a timed loop on Antigravity would never run.
    const isTimer = origin === "timer";
    const isMessageFromOthers = !isPersons && !isTimer && isFromOthers(text, fromNodeID);
    const isRealPerson = !isMessageFromOthers && !isTimer && !isBriefInstead;
    // A heartbeat is no answer to a Stop.
    if (!isTimer) this.goalRests = false;
    if (isMessageFromOthers || isTimer) this.grantExternalGoalChecks();
    if (isMessageFromOthers) this.mailStarts.messageCame();
    if (isMessageFromOthers && (keepsMail || this.mailStarts.hindrance === "usedUp") && (!this.busy || this.opening) && !insteadOf) {
      this.forPerson.push({ id, text, attachments, origin: "mail", isSent: true, at, ...(fromNodeID ? { fromNodeID } : {}) });
      try {
        this.writeConversation();
      } catch (error) {
        this.forPerson.pop();
        throw error;
      }
      log.append({ type: "userMessage", id, text, delivery: "queue", attachments, fromNodeID });
      if (this.mailHindrance) this.logQueue();
      else this.pump();
      return;
    }
    // What comes while the turn opens still begins with it, and a command has to stand at the beginning.
    const isSent = (delivery === "steer" || isMessageFromOthers) && !isCommand(text) && !isTimer;
    const steers = isSent && this.busy && !this.opening;
    // The app makes no row in the queue of what was sent.
    delivery = (isSent || isTimer) && (this.running || this.paused) ? "steer" : "queue";
    if (!isMessageFromOthers && !isTimer) this.mailStarts.personSpoke();
    const isSeen = (askID: string) => place.openCards?.includes(askID) ?? true;
    const cards = steers && !isMessageFromOthers ? [...this.waiting].flatMap(([askID, card]) => (isSeen(askID) ? [card] : [])) : [];
    const isQuestionAnswer = cards.some(({ questions }) => questions);
    const before = {
      queue: [...this.queue],
      paused: this.paused,
      current: this.current,
      turnMessages: [...this.turnMessages],
      personMessageCount: this.personMessageCount,
    };
    if (insteadOf) {
      this.queue.splice(this.queue.indexOf(insteadOf), 1);
      if (insteadOf.id) this.turnMessages = this.turnMessages.filter((m) => m.id !== insteadOf.id);
    }
    const others = this.queueItems();
    // Mail does not lift the wait for the person, and does not get ahead of what was there.
    const isAnswer = this.paused && !isMessageFromOthers && !isTimer;
    const isNext = place.isNext || insteadOf !== undefined || isAnswer;
    if (isQuestionAnswer) this.keepHeard(`The human answered your question in the chat: ${steerText({ text, attachments }, this.options.cwd)}`);
    else if (steers) {
      this.steerBuffer.push({
        id,
        text,
        attachments,
        at,
        ...(fromNodeID ? { fromNodeID } : {}),
        ...(isMessageFromOthers ? { fromOthers: true } : {}),
        ...(insteadOf?.isOpeningBrief || (insteadOf?.origin === "handoff" && isPersons) ? { isOpeningBrief: true } : {}),
        ...(insteadOf?.isGoalPrompt ? { isGoalPrompt: true } : {}),
        ...(insteadOf?.isPriorGoal ? { isPriorGoal: true } : {}),
      });
    } else {
      const pending: Pending = {
        id,
        text,
        attachments,
        origin: insteadOf?.origin ?? origin ?? (this.busy ? "queue" : "user"),
        at,
        ...(fromNodeID ? { fromNodeID } : {}),
        ...(isPersons ? { isPersons } : {}),
        ...(isSent ? { isSent } : {}),
        ...(insteadOf?.isOpeningBrief ? { isOpeningBrief: true } : {}),
        ...(insteadOf?.isGoalPrompt ? { isGoalPrompt: true } : {}),
        ...(insteadOf?.isPriorGoal ? { isPriorGoal: true } : {}),
      };
      if (isNext) this.queue.unshift(pending);
      else if (isSent) this.queue.splice(this.beforeRows, 0, pending);
      else this.queue.push(pending);
      if (isNext) this.paused = false;
    }
    if (!fromNodeID && !isTimer && !(isMessageFromOthers && waitsForPerson)) this.lastRequest = text;
    if (isRealPerson) {
      this.goalContinuations = 0;
      this.goalLimitReported = false;
      this.personMessageCount += 1;
      const answeredQuestion = isQuestionAnswer
        ? cards.flatMap(({ questions }) => questions ?? []).map(({ text: q }) => q.trim()).filter(Boolean).join("; ")
        : "";
      this.turnMessages.push({
        id,
        sender: "person",
        text,
        at,
        ...(steers ? { turn: this.turn } : {}),
        ...(answeredQuestion ? { inReplyToQuestion: answeredQuestion } : {}),
      });
    }
    try {
      this.writeConversation();
    } catch (error) {
      if (steers && !isQuestionAnswer) this.steerBuffer.pop();
      Object.assign(this, before);
      throw error;
    }
    if (insteadOf) this.logQueue(others);
    log.append({ type: "userMessage", id, text, delivery, attachments, fromNodeID });
    // The app moves it out of the turn at work, where a steer would stand.
    if (isTimer && delivery === "steer") this.logQueue();
    if (steers && !isMessageFromOthers) {
      for (const card of cards) card.hear(steerText({ text, attachments }, this.options.cwd));
      this.gate.closeForMessage(isSeen);
    }
    if (steers) return this.options.engine.steerCame?.();
    if (isNext && others.length > 0) this.logQueue();
    this.pump();
  }

  /** So that a turn which a restart cuts is told of it. A copy, as sending may have to put the old one back. */
  private keepHeard(text: string): void {
    if (!this.current || this.options.engine.waitsForPerson) return;
    this.current = { ...this.current, heard: [this.current.heard, text].filter(Boolean).join("\n\n") };
  }

  /** The message counts as the answer, and the pick is not lost either. */
  private alsoPicked(questions: NodQuestion[], answers: NodAnswer[]): void {
    const picks = inWordsOf(questions, answers);
    if (!picks) return;
    const text = `[graphcode] The human also picked on the card of your question: ${picks}.`;
    this.personMessageCount += 1;
    this.turnMessages.push(...cardAnswerMessages(questions, answers, this.turn, this.lastSentAt));
    if (this.busy) this.steer(text);
    else this.addNote(text);
  }

  private get beforeRows(): number {
    const row = this.queue.findIndex((message) => isRow(message) || message.origin === "timer");
    return row < 0 ? this.queue.length : row;
  }

  /** Takes the mail that no turn gets any more out of what was meant for the running one. */
  private keepMail(): boolean {
    const mail = this.steerBuffer.filter(({ fromOthers }) => fromOthers);
    this.steerBuffer = this.steerBuffer.filter(({ fromOthers }) => !fromOthers);
    if (mail.length > 0) this.forPerson = inOrder([...this.forPerson, ...mail.map(asMail)]);
    return mail.length > 0;
  }

  private startsByMail(state?: MailState): MailStarts {
    return new MailStarts(() => this.pump(), state, !this.options.engine.keepsMail);
  }

  /** Why mail starts no turn now. */
  private get mailHindrance(): NodMailWait | undefined {
    if (this.options.engine.keepsMail && !this.options.engine.mailStartsTurn) return "waitsForAnswer";
    return this.paused || this.openPlan ? "waitsForAnswer" : this.mailStarts.hindrance;
  }

  /** Waiting mail begins the turn: the newest that fits in it, and what came before goes along. */
  private callMail(): boolean {
    if (this.forPerson.length === 0 || this.mailHindrance) return false;
    this.queue.unshift(...this.forPerson.splice(Math.max(1, thatFit(this.forPerson)) - 1, 1));
    return true;
  }

  /** What was sent goes before the rows of the queue. */
  private hasNext(): boolean {
    const [next] = this.queue;
    return (next !== undefined && !isRow(next)) || this.callMail() || next !== undefined;
  }

  /** What was sent as well and could not go into a running turn, the oldest first. */
  private takeAlong(first: Pending): { mail: Pending[]; joined: Pending[] } {
    const alone = this.queue.findIndex(({ isSent }) => !isSent);
    const sent = !first.isSent ? [] : alone < 0 ? this.queue : this.queue.slice(0, alone);
    const waiting = this.forPerson.filter((one) => one !== first);
    const all = inOrder([...waiting, ...sent]);
    // Mail that begins no turn itself goes along whatever its size, or it would never go.
    const least = !this.options.engine.mailStartsTurn && waiting.includes(all[0]!) ? 1 : 0;
    const taken = new Set(all.slice(0, Math.max(least, thatFit(all, [first]))));
    return { mail: inOrder(waiting.filter((one) => taken.has(one))), joined: sent.filter((one) => taken.has(one)) };
  }

  private inOne(messages: Pending[]): string {
    return messages.map((one) => repeated(one, signed(steerText(one, this.options.cwd), isOthers(one)))).join("\n\n");
  }

  /** A note for the agent at its next tool boundary, without a user-message echo. */
  private steer(text: string): void {
    if (this.busy) this.steerBuffer.push({ text, attachments: [] });
    else this.queue.push({ text, attachments: [], origin: "steer" });
    this.writeConversation();
    if (this.busy) this.options.engine.steerCame?.();
    else this.pump();
  }

  private queueLeftoverSteers(keepMail = false): void {
    const hasMail = (this.options.engine.keepsMail === true || keepMail) && this.keepMail();
    const leftover = this.steerBuffer.splice(0);
    const messages = leftover.filter(({ id }) => id).map(asQueue);
    const notes = leftover.filter(({ id }) => !id).map(({ text }) => text).join("\n\n");
    if (notes && (messages.length > 0 || this.stopRequested)) this.addNote(notes);
    else if (notes) this.queue.unshift({ text: notes, attachments: [], origin: "steer" });
    this.queue.unshift(...messages);
    // Once for all of them, or they would trade places in the chat.
    if ((hasMail || messages.length > 0) && this.started) this.sayQueue();
  }

  async stop(): Promise<void> {
    const { opening } = this;
    this.opening = undefined;
    this.stopRequested = this.busy;
    this.goalRests = true;
    // The stop is for the message that was to begin the turn. One of another loop goes along with the next.
    if (opening && this.forPerson.every((one) => one === opening)) this.mailStarts.stopped();
    if (opening && isKeptAsMail(opening) && !this.forPerson.includes(opening)) this.forPerson.push(opening);
    const hadTimer = this.queue.some(({ origin }) => origin === "timer");
    // A heartbeat that waits would start a turn right after the person stopped one.
    this.queue = this.queue.filter(({ origin }) => origin !== "goalCheck" && origin !== "timer").filter((message) => message !== opening || !isOthers(message));
    this.paused = false;
    this.current = undefined;
    if (opening || hadTimer) this.sayQueue(hadTimer);
    else this.writeConversation();
    if (this.compacting) this.compacting.isStopped = true;
    if (this.isStartingFresh || (this.compacting && !this.busy)) await this.options.engine.interrupt();
    if (this.busy) await this.interruptTurn();
    else this.pump();
  }

  private async interruptTurn(isClosing?: boolean): Promise<void> {
    this.stager.rejectPending("the turn was stopped");
    this.gate.denyAll();
    for (const { end } of [...this.waiting.values()]) end();
    await this.options.engine.interrupt(isClosing);
  }

  /** The process ends, which is no stop: the queue and the turn at work are there after a resume. */
  async close(): Promise<void> {
    this.closed = true;
    this.mailStarts.end();
    this.closing.resolve();
    if (this.compacting) this.compacting.isStopped = true;
    if (this.busy || this.compacting) await this.interruptTurn(true);
    await this.running;
    await this.options.engine.close();
    await this.options.presence.presence("absent");
  }

  private pump(): void {
    if (this.running || this.closed || !this.started || this.paused) return;
    if (!this.hasNext() || this.queue[0]!.held) return;
    this.running = (async () => {
      const { stoppedID } = this.options.handed ?? {};
      let stopped = stoppedID === undefined ? undefined : this.queue.find(({ id }) => id === stoppedID);
      let hasLooked = false;
      let waitsForCommand = false;
      // A message being changed keeps its place, so what is behind it waits too.
      while (!this.closed && this.hasNext() && !this.queue[0]!.held) {
        // The first message must not go out on another level than the one shown.
        const waitsFor = this.settling ?? this.shell ?? (this.isContextDue && !waitsForCommand ? this.settleContext().then((isSettled) => void (waitsForCommand = !isSettled)) : undefined) ?? (hasLooked || !this.options.successor?.isThere() ? undefined : this.makeWay());
        hasLooked ||= !this.settling && !this.shell && !this.isSettlingContext;
        if (waitsFor) {
          const first = this.queue[0]!;
          this.opening = first;
          await Promise.race([waitsFor, this.closing.promise]);
          if (!this.opening) stopped = first;
          continue;
        }
        const next = this.queue.shift()!;
        await this.runTurn(next, next === stopped);
        hasLooked = false;
        waitsForCommand = false;
      }
      this.running = undefined;
      if (this.renewal) void this.renewEngine(this.renewal);
      if (!this.closed) void this.options.presence.presence(this.openPlan ? "awaitingInput" : "idle");
      for (const resolve of this.idleWaiters.splice(0)) resolve();
    })();
  }

  private async runTurn(pending: Pending, isStopped = false): Promise<void> {
    const { log, presence, engine } = this.options;
    if (pending.origin !== "goalCheck" && pending.origin !== "steer") {
      this.runCostBaseline = this.costSoFar;
      this.runTokenBaseline = this.tokensSoFar;
      this.runFailed = false;
    }
    this.turn += 1;
    const turn = this.turn;
    this.busy = true;
    this.stopRequested = isStopped;
    this.recentTools = [];
    if (pending.origin !== "goalCheck") {
      this.turnMessages = this.turnMessages.filter((m) => m.sender === "person");
    }
    this.stepsDone = [];
    this.steeredMail = [];
    this.isShortenedInTurn = false;
    const hadOpenPlan = this.openPlan !== undefined && !isCommand(pending.text);
    this.openPlan = undefined;
    if (this.undoable !== undefined) this.stager.closeTurn(this.undoable);
    this.undoable = undefined;
    const isStartedByMail = engine.keepsMail === true && isKeptAsMail(pending);
    // Note and mail stay where they are until the agent gets them, whatever comes in between.
    this.opening = pending;
    if (isStartedByMail) this.forPerson.push(pending);
    else this.current = { turn, message: { ...pending }, costBaseline: this.runCostBaseline };
    // Before the turn is logged: a new session closes the open turn, and a logged turn may have reached the engine.
    await this.renewNow();
    if (engine.wake) await this.wakeEngine();
    const approvalProblem = await this.matchApprovals(true);
    if (this.closed) return;
    this.keepConversation();
    const isReached = engine.isReady !== false;
    const isSent = isReached && !this.stopRequested;
    this.opening = undefined;
    const ownNote = this.note;
    const { mail, joined } = isSent ? this.takeAlong(pending) : { mail: [], joined: [] };
    const waiting = this.forPerson.filter((one) => one !== pending && !mail.includes(one));
    const all = inOrder([...mail, pending, ...joined]);
    const isShared = pending.isSent === true && all.length > 1;
    const note = [ownNote, isShared ? undefined : this.inOne(mail)].filter(Boolean).join("\n\n") || undefined;
    if (isSent) {
      this.queue = this.queue.filter((one) => !joined.includes(one));
      this.delivered = isStartedByMail ? inOrder([...mail, pending]) : mail;
      this.forPerson = waiting;
      this.note = undefined;
      for (const one of all) {
        const sender = turnMessageSender(one);
        if (!sender) continue;
        const existing = one.id !== undefined ? this.turnMessages.find((m) => m.id === one.id) : undefined;
        if (existing) {
          existing.turn = turn;
          continue;
        }
        if (sender === "person" && one.at !== undefined) {
          const savedAt = this.turnMessages.filter((m) => m.sender === "person" && m.at !== undefined).map((m) => m.at!);
          if (savedAt.length >= MAX_SAVED_PERSON_MESSAGES && one.at < Math.min(...savedAt)) continue;
          const insertAt = this.turnMessages.findIndex((m) => m.at !== undefined && m.at > one.at!);
          const entry = { id: one.id, sender, text: one.text, turn, at: one.at };
          if (insertAt >= 0) this.turnMessages.splice(insertAt, 0, entry);
          else this.turnMessages.push(entry);
          continue;
        }
        this.turnMessages.push({ id: one.id, sender, text: one.text, turn, at: one.at });
      }
      this.current = { turn, message: { ...pending }, note: ownNote, costBaseline: this.runCostBaseline, ...(engine.keepsMail || mail.length > 0 ? { mail: this.delivered } : {}), ...(joined.length > 0 ? { joined } : {}), ...(this.shortening ? { isHeld: true } : {}) };
    }
    this.handedOver.clear();
    const isHuman = !isOthers(pending) && !pending.isSigned;
    const isNods = pending.origin === "goalCheck" || pending.carriesOn;
    const needsName = !isNods && !pending.isSigned && pending.text !== "" && (!isHuman || holdsSigned(note));
    const message = isShared ? this.inOne(all) : repeated(pending, needsName ? signed(pending.text, !isHuman) : pending.text);
    const isAboutPlan = hadOpenPlan && all.some((one) => one.id !== undefined && !isOthers(one) && one.origin !== "timer");
    const text = [note, this.mode === "plan" ? PLAN_NOTE : undefined, isAboutPlan ? PLAN_OPEN_NOTE : undefined, message].filter(Boolean).join("\n\n");
    if (isSent) this.handedOver.set(text, { messages: [...this.delivered] });
    this.begun = isSent ? { text, note: ownNote, messages: isStartedByMail ? joined : [pending, ...joined] } : undefined;
    this.writeConversation();
    if (isShared) this.logQueue(this.queueItems(), all);
    // The app shows the named one first.
    const messageID = isShared ? all[0]!.id : pending.id;
    log.append({ type: "turnStarted", turn, origin: pending.origin, ...(messageID ? { messageID } : {}) });
    // The app put all that waited into the turn that began.
    if (isSent && (waiting.length > 0 || this.queue.some((message) => message.isSent || message.origin === "timer"))) this.logQueue();
    if (approvalProblem) log.append({ type: "failure", kind: "engineError", message: approvalProblem });
    void presence.presence("busy");

    let result: TurnResult;
    let isCalledOff = false;
    // In Auto an engine may ask nothing at all, so a change to Ask is looked for.
    const watch = engine.setApprovals && setInterval(() => void this.matchApprovals(), APPROVALS_LOOK_MS);
    try {
      if (isSent && !this.isAnswered) this.awaitAnswer(turn);
      if (isSent && this.shortening) await this.waitForShortening(this.shortening);
      isCalledOff = isSent && (this.stopRequested || this.closed);
      result = isCalledOff || (isReached && !isSent) ? { lastMessage: "", interrupted: true } : await this.runToEnd(turn, text, isShared ? pictures(all.filter((one) => !mail.includes(one))) : pending.attachments);
    } catch (error) {
      result = { lastMessage: "", failure: { kind: "engineError", message: errorMessage(error) } };
    } finally {
      clearInterval(watch);
      for (const { end } of [...this.waiting.values()]) end();
      this.answerCame();
      if (this.toolsSince !== undefined) {
        this.toolTimes.push([this.toolsSince, performance.now()]);
        void this.noteWhatRuns();
      }
      this.toolsSince = undefined;
      this.isAnswered ||= isSent;
    }
    if (isSent && result.failure) this.keepDelivered();
    if (isCalledOff && !this.closed) {
      // The agent got none of it.
      const unsent = [...this.delivered.splice(0), ...(!engine.keepsMail ? [pending, ...joined].filter(isKeptAsMail) : [])];
      const rest = engine.keepsMail ? joined : joined.filter((one) => !isKeptAsMail(one));
      if (unsent.length > 0) {
        this.forPerson = inOrder([...this.forPerson, ...unsent]);
        this.mailStarts.stopped();
      }
      this.queue.unshift(...rest);
      this.note = [ownNote, this.note].filter(Boolean).join("\n\n") || undefined;
    }
    // What ends this process often ends its engine a moment earlier, and that is no failure.
    if (isReached && result.failure?.kind === "engineError" && !this.closed && !this.stopRequested) await new Promise((resolve) => setTimeout(resolve, ENGINE_END_MS));
    const isCut = this.closed && !this.stopRequested && Boolean(result.interrupted || result.failure);
    const isFailed = result.failure !== undefined && !isCut;
    if (isFailed) {
      this.fail(result.failure!);
      if (!this.stopRequested || result.failure!.usedUp) this.mailStarts.failed(result.failure!);
      else if (!engine.keepsMail && this.forPerson.length > 0) this.mailStarts.stopped();
    } else if (!isCut && isSent && !result.interrupted) {
      if (this.begun?.isRefused) this.mailStarts.failed({ kind: "engineError", message: "" });
      else this.mailStarts.succeeded();
    }
    if (!isSent && !isCut) {
      const unseen = this.stopRequested || isStartedByMail || pending.origin === "timer" ? undefined : pending.carriesOn ? pending.text : `[graphcode] You could not be reached when ${isHuman ? "the human sent this" : "this came in"}, so you have not seen it:\n${message}`;
      this.note = [this.note, unseen].filter(Boolean).join("\n\n") || undefined;
    }
    if (isFailed && !engine.keepsMail) {
      const returned = isSent && (!this.stopRequested || result.failure!.usedUp)
        ? [...(this.begun?.messages ?? []).filter(isKeptAsMail), ...(pending.carriedMail ?? []), ...this.steeredMail.splice(0)].map(asRepeated)
        : [];
      const waitingMail = this.queue.filter(isKeptAsMail);
      if (waitingMail.length > 0) this.queue = this.queue.filter((one) => !isKeptAsMail(one));
      if (returned.length > 0 || waitingMail.length > 0) this.forPerson = inOrder([...this.forPerson, ...returned, ...waitingMail]);
    }
    const joinedPerson = engine.keepsMail ? joined : joined.filter((one) => !isKeptAsMail(one));
    const isComingAgain = isFailed && !this.stopRequested && joinedPerson.length > 0;
    if (isComingAgain) {
      const again = joinedPerson.map(asRepeated);
      this.queue.unshift(...again);
    }
    // The start of the turn took it off the list on screen.
    if (!isCut && (isComingAgain || (isCalledOff && joined.length > 0) || this.forPerson.length > 0)) this.sayQueue();

    // A cut turn keeps its own in `current`.
    this.delivered = [];
    this.steeredMail = [];
    const tally = this.stager.tally(turn);
    const { mark, endMark } = engine;
    // After a shortening in the turn it is the place where the turn went on.
    if (mark !== undefined && !this.isShortenedInTurn) this.marks.set(turn, mark);
    this.queueLeftoverSteers(isFailed);
    // A letter the agent never took begins its next turn by itself, and the goal is judged after that one.
    const isLetterNext = this.begun?.isRefused === true && this.forPerson.length > 0 && this.mailHindrance === undefined;
    const checksGoal = () =>
      this.goal?.judges === true && !this.goalMet && !this.goalRests && !this.stopRequested && !result.interrupted && !this.runFailed && this.mode === "work" && this.queue.length === 0 && !isLetterNext;
    if (!isCut) {
      this.current = undefined;
      this.checking = checksGoal();
    }
    this.writeConversation();
    log.append({
      type: "turnEnded",
      turn,
      ...tally,
      summary: summaryLine(result.lastMessage),
      ...(this.stopRequested || isCut ? { stopped: true } : {}),
      ...(isCut ? { cut: true } : {}),
      ...(!isCut && result.goesOn?.length ? { goesOn: result.goesOn.map(namedCommand) } : {}),
      ...(mark === undefined || this.isShortenedInTurn ? {} : { mark }),
      ...(endMark === undefined ? {} : { endMark }),
    });
    if (this.stopRequested && tally.filesChanged > 0) this.undoable = turn;
    else this.stager.closeTurn(turn);
    this.claims.release();
    this.shared.clear();
    this.busy = false;

    if (this.closed) return;
    if (this.compactRequested) await this.compactAsked();
    else if (this.needsRoom()) await this.makeRoom();
    if (checksGoal()) await this.checkGoal(turn, result.lastMessage);
    else if (this.checking) {
      this.checking = false;
      this.writeConversation();
    }
  }

  /** The agent got this mail and then failed, so nobody knows what became of it. */
  private keepDelivered(): void {
    this.forPerson = inOrder([...this.delivered.splice(0).map(asRepeated), ...this.forPerson]);
  }

  private async noteWhatRuns(): Promise<void> {
    const running = await runningBelow();
    // With a command of the next turn in it, it would say too much.
    if (running && this.toolsSince === undefined) this.atTurnEnd = running;
  }

  private async wakeEngine(): Promise<void> {
    const { engine } = this.options;
    this.writeConversation();
    void this.options.presence.presence("busy");
    // One that cannot open says why when it gets the message.
    const opened = await engine.wake?.().catch(() => undefined);
    if (!opened) return;
    // What the new session spends is counted from nothing.
    this.runCostBaseline -= this.costSoFar;
    if (this.current) this.current.costBaseline = this.runCostBaseline;
    this.adopt(opened, opened.conversationID === this.conversationID);
    await this.settleLevel();
  }

  private async checkGoal(turn: number, lastMessage: string): Promise<void> {
    const goal = this.goal!;
    const generation = this.goalGeneration;
    while (true) {
      const personSeq = this.personMessageCount;
      this.checking = true;
      this.writeConversation();
      void this.options.presence.presence("busy", "checking the goal");
      const verdict = await goal.check(
        turn,
        {
          lastMessage,
          toolResults: this.recentTools.slice(-20),
          messages: this.turnMessages.map(({ sender, text, inReplyToQuestion, turn: messageTurn }) => ({
            sender,
            text,
            ...(inReplyToQuestion ? { inReplyToQuestion } : {}),
            timing: messageTurn === turn ? "this turn" : "earlier turn",
          })),
        },
        (v) =>
          this.goalGeneration === generation &&
          !this.goalMet &&
          !(v.met && this.personMessageCount !== personSeq),
      );
      const droppedMet = verdict.met && this.personMessageCount !== personSeq;
      if (this.closed && (!verdict.met || droppedMet)) return;
      this.checking = false;
      this.queueLeftoverSteers();
      if (this.goalGeneration !== generation || this.goalMet) return this.writeConversation();
      if (this.personMessageCount !== personSeq && (verdict.met || this.queue.length > 0)) {
        if (verdict.met && this.queue.length === 0 && !this.goalRests && !this.closed) continue;
        return this.writeConversation();
      }
      if (this.goalRests && !verdict.met) return this.writeConversation();
      if (verdict.met) {
        this.holdGoal();
        return;
      }
      const limit = this.options.maxGoalContinuations ?? DEFAULT_GOAL_CONTINUATIONS;
      if (this.goalContinuations >= limit) {
        if (!this.goalLimitReported) {
          this.goalLimitReported = true;
          this.options.log.append({ type: "activity", line: `Goal not met after ${limit} checks · waiting for you` });
        }
        this.writeConversation();
        return;
      }
      this.goalContinuations += 1;
      this.queue.push({ text: GoalEvaluator.continuation(verdict), attachments: [], origin: "goalCheck" });
      this.writeConversation();
      return;
    }
  }

  /** A turn that is full in the middle is shortened and goes on. */
  private async runToEnd(turn: number, text: string, attachments: NodAttachment[]): Promise<TurnResult> {
    const { engine, log } = this.options;
    const callbacks = this.callbacks(turn);
    let sent = text;
    let isOver = false;
    let refused: boolean | undefined;
    const listening: TurnCallbacks = {
      ...callbacks,
      notTaken: (said, isSure) => {
        if (said !== sent || isOver) callbacks.notTaken?.(said === sent ? text : said, isSure);
        else refused = isSure;
      },
    };
    this.failedShortenings = Math.min(this.failedShortenings, MOST_FAILED - 1);
    let result = await engine.runTurn(text, attachments, listening);
    while (result.failure?.kind === "contextFull" && !this.stopRequested && !this.closed && !this.runFailed) {
      log.append({ type: "activity", line: `Working · turn ${turn}` });
      const { fits } = result;
      let outcome = fits ? "done" : await this.shorten();
      if (outcome === "failed" && this.failedShortenings < MOST_FAILED) outcome = await this.shorten();
      if (outcome === "stopped") result = { lastMessage: "", interrupted: true };
      else if (outcome === "failed") result = { ...result, failure: this.isFull() };
      if (outcome !== "done") break;
      refused = undefined;
      if (!fits) this.isShortenedInTurn = true;
      sent = goOnText([text, this.current?.heard].filter(Boolean).join("\n\n"), this.stepsDone, fits);
      result = await engine.runTurn(sent, this.stepsDone.length > 0 ? [] : attachments, listening);
    }
    isOver = true;
    if (refused !== undefined) callbacks.notTaken?.(text, refused);
    return result;
  }

  private isFull(): EngineFailure {
    return { kind: "contextFull", message: `Nod could not make room in this chat. ${this.whyNotShortened}`.trim() };
  }

  /** Between two turns, so that it is seldom needed in one. */
  private needsRoom(): boolean {
    if (this.stepsSinceShortened !== undefined) this.stepsSinceShortened += 1;
    if (!isNearlyFull(this.lastUsage?.contextUsed ?? 0, this.contextWindow)) {
      this.failedShortenings = 0;
      return false;
    }
    return this.failedShortenings < MOST_FAILED;
  }

  private async makeRoom(): Promise<void> {
    if ((await this.shorten()) !== "failed") return;
    if (this.failedShortenings >= MOST_FAILED && (this.lastUsage?.contextUsed ?? 0) >= NO_ROOM_AT) this.fail(this.isFull());
  }

  private async shorten(): Promise<"done" | "failed" | "stopped"> {
    const isFullAtOnce = this.stepsSinceShortened !== undefined && this.stepsSinceShortened < STEPS_BETWEEN;
    if (isFullAtOnce) {
      this.failedShortenings += 1;
      this.whyNotShortened = "It was full again right after it was shortened.";
      if (this.failedShortenings >= MOST_FAILED) return "failed";
    }
    const { failure, isShorter, isStopped } = await this.compactNow();
    if (isStopped) return "stopped";
    if (failure || !isShorter) {
      this.failedShortenings += 1;
      this.whyNotShortened = failure?.message ?? (this.whyNotShortened || "There was nothing left to shorten.");
      return "failed";
    }
    this.whyNotShortened = "";
    if (!isFullAtOnce) this.failedShortenings = 0;
    return "done";
  }

  private async waitForShortening(shortening: Promise<void>): Promise<void> {
    const held = this.current;
    await shortening;
    if (this.closed || this.stopRequested || !held) return;
    // One that failed is no failure of this turn, and has put away what is known of it.
    this.runFailed = false;
    this.current = { ...held, isHeld: undefined };
    this.writeConversation();
  }

  /** Answers at once: a provider needs longer for it than anybody waits for a command. */
  private shortenIdle(): void {
    // A summary for a fresh start leaves nothing to shorten.
    if (this.shortening || this.isStartingFresh) return;
    this.runFailed = false;
    this.shortening = this.compactAsked()
      .catch(() => {})
      .finally(() => {
        this.shortening = undefined;
        if (!this.running) for (const resolve of this.idleWaiters.splice(0)) resolve();
      });
  }

  private async compactAsked(): Promise<void> {
    this.compactRequested = false;
    const { failure, isStopped } = await this.compactNow(true);
    if (failure && !isStopped) this.fail(failure);
  }

  private async compactNow(isAsked = false): Promise<{ failure?: EngineFailure; isShorter: boolean; isStopped: boolean }> {
    const { engine, log } = this.options;
    const throughTurn = this.turn;
    const compacting = { isStopped: false };
    this.compacting = compacting;
    let compacted = false;
    const nothing = () => {};
    const callbacks: TurnCallbacks = {
      ...this.callbacks(this.turn),
      text: nothing,
      thinking: nothing,
      toolCall: nothing,
      toolResult: nothing,
      helper: nothing,
      helperText: nothing,
      activity: nothing,
      answeredBy: nothing,
      takeSteer: () => undefined,
      notTaken: nothing,
      compacted: () => (compacted = true),
    };
    const result: TurnResult = await engine.compact(callbacks).catch((error) => ({
      lastMessage: "",
      failure: { kind: "contextFull" as const, message: `Compacting failed: ${errorMessage(error)}` },
    }));
    if (this.compacting === compacting) this.compacting = undefined;
    if (compacted) {
      this.stepsSinceShortened = 0;
      this.neededBefore = undefined;
    }
    if (compacted && throughTurn > 0) {
      this.marks.clear();
      log.append({ type: "compacted", fromTurn: 1, throughTurn, ...(isAsked ? { isAsked } : {}) });
    }
    return { failure: result.failure, isShorter: compacted, isStopped: compacting.isStopped || result.interrupted === true };
  }

  private answerCame = (_by?: "text" | "thinking" | "tool") => {};

  private callbacks(turn: number): TurnCallbacks {
    const { log, presence } = this.options;
    const pick = this.picks;
    return {
      text: (messageID, delta, final) => {
        this.answerCame("text");
        log.append({ type: "assistantText", turn, messageID, delta, final });
      },
      toolCall: (callID, tool, input) => {
        this.toolsSince ??= performance.now();
        this.answerCame("tool");
        if (this.isQuiet(tool)) {
          this.quietCalls.add(callID);
          this.checklist.call(callID, tool, input);
          return;
        }
        const { title, activity, purpose, command } = describeTool(tool, input);
        this.toolStarts.set(callID, { tool, at: Date.now(), said: command ?? title });
        log.append({ type: "toolCall", turn, callID, tool, title, purpose, command });
        log.append({ type: "activity", line: `${capitalize(activity)} · turn ${turn}` });
        void presence.presence("busy", activity);
      },
      toolResult: (callID, status, summary, output, durationMs) => {
        if (this.quietCalls.has(callID)) {
          if (status === "running") return;
          this.quietCalls.delete(callID);
          const items = this.checklist.result(callID, status === "ok", output ?? summary, turn);
          if (items) log.append({ type: "checklist", turn, listID: this.checklist.listID, items });
          return;
        }
        const start = this.toolStarts.get(callID);
        if (status !== "running") this.toolStarts.delete(callID);
        const duration = durationMs ?? (start ? Date.now() - start.at : undefined);
        log.append({ type: "toolResult", callID, status, summary, output: truncate(output), durationMs: duration });
        if (status !== "running") {
          if (this.stepsSinceShortened !== undefined) this.stepsSinceShortened += 1;
          this.stepsDone.push(`${(start?.said ?? callID).replace(/\s+/g, " ").slice(0, 300)} (${status === "ok" ? "done" : status}: ${summary.slice(0, 100)})`);
        }
        if (status !== "running" && start) {
          this.recentTools.push(`${start.tool}: ${status} — ${summary}${output ? `\n${truncate(output, 1500)}` : ""}`);
        }
      },
      thinking: (thinkingID, delta, final) => {
        this.answerCame("thinking");
        const since = this.thinkingSince.get(thinkingID) ?? Date.now();
        this.thinkingSince.set(thinkingID, since);
        if (final) this.thinkingSince.delete(thinkingID);
        log.append({ type: "thinking", turn, thinkingID, delta, final, ...(final ? { durationMs: Date.now() - since } : {}) });
      },
      helper: ({ id, title, line, status, durationMs }) => {
        const known = this.helpers.get(id);
        const helper = { title: title ?? known?.title ?? "Helper", line: line ?? known?.line, at: known?.at ?? Date.now() };
        // Progress comes with every step a helper takes; the log only needs what reads differently.
        if (known && status === "running" && known.line === helper.line) return;
        if (status === "running") this.helpers.set(id, helper);
        else this.helpers.delete(id);
        log.append({
          type: "helper",
          turn,
          helperID: id,
          title: helper.title,
          ...(helper.line ? { line: helper.line } : {}),
          status,
          ...(status === "running" ? {} : { durationMs: durationMs ?? Date.now() - helper.at }),
        });
      },
      helperText: (helperID, text) => log.append({ type: "helperText", helperID, text: truncate(text)! }),
      askQuestions: (questions) => this.askQuestions(questions, turn),
      usage: (report) => this.recordUsage(report),
      answeredBy: (model) => this.heardFrom(model, pick),
      activity: (line) => log.append({ type: "activity", line: `${line} · turn ${turn}` }),
      compacted: (isTurnKept) => {
        this.marks.clear();
        this.stepsSinceShortened = 0;
        const throughTurn = isTurnKept ? turn - 1 : turn;
        if (throughTurn > 0) log.append({ type: "compacted", fromTurn: 1, throughTurn });
      },
      authorize: (request) => this.authorize(request, turn),
      edited: (files) => {
        const notes = files.flatMap(({ path, before, after }) => this.alsoChangedBy(path, changedLines(before ?? "", after ?? ""), turn));
        this.stager.recordEdits(files, turn);
        return notes.join("\n") || undefined;
      },
      reviewed: (review) => this.gate.heard(review),
      notTaken: (text, isSure) => {
        if (!this.options.engine.keepsMail) {
          // A cut turn has it in `current`, and is taken up with it.
          if (this.closed && this.current) return;
          if (text !== this.begun?.text) {
            const { messages, notes } = this.handedOver.get(text) ?? { messages: [], notes: text };
            this.handedOver.delete(text);
            this.unhear(text);
            this.dropTurnMessages(messages);
            if (notes) this.addNote(notes);
            if (messages.length === 0) return;
            this.steeredMail = this.steeredMail.filter((one) => !messages.includes(one));
            this.queue.unshift(...(isSure ? messages : messages.map(asRepeated)));
            this.sayQueue();
            return;
          }
          this.dropTurnMessages([...this.delivered, ...this.begun.messages]);
          this.begun.isRefused = true;
          this.note = [this.begun.note, this.note].filter(Boolean).join("\n\n") || undefined;
          const returned = [...this.delivered.splice(0), ...this.begun.messages.filter(isKeptAsMail)];
          this.begun.messages = this.begun.messages.filter((one) => !isKeptAsMail(one));
          if (returned.length > 0) {
            this.forPerson = inOrder([...this.forPerson, ...(isSure ? returned : returned.map(asRepeated))]);
            if (this.stopRequested) this.mailStarts.stopped();
          }
          this.writeConversation();
          return;
        }
        const messages = (this.handedOver.get(text)?.messages ?? []).filter((one) => !isOthers(one) || this.delivered.includes(one));
        this.handedOver.delete(text);
        this.dropTurnMessages(messages);
        if (messages.length === 0) return;
        const mail = messages.filter(isOthers);
        for (const one of mail) this.delivered.splice(this.delivered.indexOf(one), 1);
        const again = isSure ? messages : messages.map(asRepeated);
        this.forPerson.push(...again.filter(isOthers));
        this.queue.unshift(...again.filter((one) => !isOthers(one)));
        this.sayQueue();
      },
      takeSteer: (from) => {
        // What the agent has not got before a stop goes out after it.
        if (this.stopRequested) return undefined;
        const isWanted = ({ fromOthers = false }: Steer) => !from || fromOthers === (from === "others");
        const steers = this.steerBuffer.filter(isWanted);
        this.steerBuffer = this.steerBuffer.filter((steer) => !isWanted(steer));
        const isHuman = !steers.some(({ fromOthers }) => fromOthers);
        const messages = steers.filter(({ id }) => id).map((steer) => (steer.fromOthers ? asMail(steer) : asQueue(steer)));
        const mail = messages.filter(isKeptAsMail);
        if (this.options.engine.keepsMail) this.delivered.push(...mail);
        else this.steeredMail.push(...mail);
        const text = together(steers.map((steer) => ({ ...steer, text: steerText(steer, this.options.cwd) })));
        if (!text) return undefined;
        for (const steer of steers) {
          if (!steer.id || steer.isGoalPrompt || steer.isPriorGoal) continue;
          const existing = this.turnMessages.find((m) => m.id === steer.id);
          if (existing) {
            existing.turn = this.turn;
            continue;
          }
          const sender = steer.isOpeningBrief
            ? "the brief this loop began with"
            : steer.fromOthers
              ? "another loop or GraphCode"
              : "person";
          this.turnMessages.push({ id: steer.id, sender, text: steer.text, turn: this.turn, at: steer.at });
        }
        const said = `${isHuman ? "The human steered while you worked: " : "This came in while you worked:\n\n"}${text}`;
        const notes = steers.filter(({ id }) => !id).map(({ text }) => text).join("\n\n");
        this.handedOver.set(said, { messages, ...(notes ? { notes } : {}) });
        if (this.current) {
          const { waitsForPerson, keepsMail } = this.options.engine;
          const heard = keepsMail ? undefined : waitsForPerson ? together(steers.filter(({ fromOthers }) => fromOthers)) : said;
          this.current.heard = [this.current.heard, heard].filter(Boolean).join("\n\n") || undefined;
          this.writeConversation();
        }
        return said;
      },
    };
  }

  /** Or a restart would tell it a second time. */
  private unhear(text: string): void {
    if (!this.current?.heard) return;
    this.current.heard = this.current.heard.split("\n\n" + text).join("").replace(text, "").trim() || undefined;
  }

  private dropTurnMessages(messages: Pending[]): void {
    const dropped = new Set(messages.map(({ id }) => id).filter((id): id is string => id !== undefined));
    if (dropped.size === 0) return;
    this.turnMessages = this.turnMessages.filter(({ id, sender }) => sender === "person" || id === undefined || !dropped.has(id));
  }

  private async authorize(request: ToolRequest, turn: number): Promise<Authorization> {
    void this.matchApprovals();
    if (request.edits) return this.authorizeEdits(request.edits, turn, request.provider);
    this.deciding += 1;
    const verdict = await this.gate.check(request.intent, request.provider).finally(() => (this.deciding -= 1));
    switch (verdict.verdict) {
      case "allow":
        return { allow: true, ...(verdict.byPerson ? { byPerson: true } : {}) };
      case "open": {
        const refused = request.edit && (await this.withOtherChats(request.edit, turn));
        return refused ?? { allow: true, next: "provider" };
      }
      case "deny":
        return { allow: false, message: verdict.message };
      case "fail":
        this.fail({ kind: "permissionUnavailable", message: verdict.message });
        return { allow: false, message: verdict.message, interrupt: true };
      case "stage": {
        const auto = this.landsEdits;
        if (!request.edit) {
          // A person has to decide this one in any case, so they can also take it as it is.
          const { intent, provider } = request;
          if (!auto && intent.kind === "edit" && typeof provider?.needsPerson === "string") return this.authorize({ intent: { kind: "read", what: `Change ${relative(this.options.cwd, intent.path)} without a review` }, provider }, turn);
          // Nothing to diff (a notebook, or an edit whose old text isn't in the file): in
          // review mode it must not land unreviewed.
          return auto
            ? { allow: true }
            : { allow: false, message: "This edit can't be staged for review. Re-read the file and make it as an exact text edit." };
        }
        return this.stage([request.edit], turn, auto);
      }
    }
  }

  /** Edits land at once and can be taken back, also where the provider does not offer its Auto. */
  private get landsEdits(): boolean {
    return this.settings().editsInWorktree === "auto";
  }

  /** The provider then stays on asking and Nod says yes, so that "never", plan mode and the review of edits still count. */
  private get asksNothing(): boolean {
    return this.asksNothingReason !== undefined;
  }

  private get asksNothingReason(): string | undefined {
    const title = this.asksNothingTitle;
    if (!title || this.whyNoAuto || this.whyChecked) return undefined;
    const rule = providerAskRules[this.options.engine.kind];
    return rule ? `Your permission setting for ${rule.provider} is ${title}.` : undefined;
  }

  private get asksNothingTitle(): string | undefined {
    const { asksNothing, editsInWorktree } = this.settings();
    return editsInWorktree === "auto" ? asksNothing[this.options.engine.kind] : undefined;
  }

  private get wantsNoQuestions(): boolean {
    return this.asksNothingTitle !== undefined;
  }

  /** Nod cannot see in every command line what it does, so a limit of the person needs the provider's own look behind it. */
  private get whyChecked(): string | undefined {
    const title = this.asksNothingTitle;
    const rule = title ? providerAskRules[this.options.engine.kind] : undefined;
    if (!rule) return undefined;
    const { shell, network } = this.settings();
    const limit = shell === "never" ? "commands" : network === "never" ? "the network" : undefined;
    const why = limit ? `Your settings never allow ${limit}` : this.options.engine.whyLimited?.();
    return why && `${why}, so ${rule.shortName} looks at each step here and may ask you, although its permission setting is ${title}.`;
  }

  private get ownFolders(): string[] {
    return [...ownFolders(), dirname(this.options.stateDir)];
  }

  /** Looked at once in each turn. */
  private get holdsOwnFolder(): boolean {
    return (this.knownToHoldOwnFolder ??= holdsOneOf(this.ownFolders, this.options.cwd));
  }

  /** Why this chat stays on Ask with Auto switched on, planning aside. */
  private get whyNoAuto(): string | undefined {
    const { shell, network, messagesOtherLoops } = this.settings();
    if (this.holdsOwnFolder) return "This project folder holds GraphCode's own folder, where its settings are. Auto could change them, so Nod asks you.";
    // A message can hide in a longer command, where nothing would hold it back.
    if (messagesOtherLoops === "never") return "Your settings never allow messages to other loops. Auto here could not hold to that, so Nod asks you.";
    if (messagesOtherLoops !== "send") return "Your settings show you messages to other loops first. Auto here could not hold to that, so Nod asks you.";
    // Such an Auto runs commands without a word to Nod, so what Nod always refuses needs Ask.
    const isRefused = shell === "never" || network === "never";
    return isRefused && this.options.engine.decidesAlone ? "Your settings never allow commands or the network. Auto here could not hold to that, so Nod asks you." : undefined;
  }

  /** What Nod's switch asks of the provider, and why it stays on Ask with Auto switched on. */
  private get approvalsNow(): { wanted: Approvals; kept?: string } {
    const isOn = this.settings().editsInWorktree === "auto";
    const kept = !isOn ? undefined : (this.whyNoAuto ?? (this.options.engine.decidesAlone && this.mode === "plan" ? "Auto here would change files without a word to Nod, so this chat is on Ask while it plans." : undefined));
    return { wanted: isOn && !kept && !this.asksNothing ? "auto" : "ask", kept };
  }

  /** The provider's own mode follows Nod's switch, also when that is moved in the middle of a turn. */
  private async matchApprovals(isNewTurn = false): Promise<string | undefined> {
    const { engine } = this.options;
    if (isNewTurn) this.knownToHoldOwnFolder = undefined;
    const { wanted, kept } = this.approvalsNow;
    if (!engine.setApprovals || engine.isReady === false || (!isNewTurn && wanted === this.approvals)) return undefined;
    const problem = (await this.switchApprovals(wanted)) ?? kept ?? (this.wantsNoQuestions ? this.whyChecked : undefined);
    const isNews = problem !== this.toldAboutApprovals;
    this.toldAboutApprovals = problem;
    if (isNews && problem && !isNewTurn) this.options.log.append({ type: "failure", kind: "engineError", message: problem });
    return isNews ? problem : undefined;
  }

  /** Says why it did not work, in words for the person. */
  private async switchApprovals(wanted: Approvals): Promise<string | undefined> {
    this.approvals = wanted;
    this.providerIsAuto = false;
    const change = ++this.approvalsChange;
    const tooLong = Promise.withResolvers<string>();
    const timer = setTimeout(() => tooLong.resolve("Auto could not be switched on or off in time, so Nod asks you."), this.options.approvalsMs ?? APPROVALS_MS);
    const problem = await Promise.race([this.options.engine.setApprovals?.(wanted), tooLong.promise])
      .catch((error) => `Auto could not be switched ${wanted === "auto" ? "on" : "off"}: ${errorMessage(error)}`)
      .finally(() => clearTimeout(timer));
    if (this.approvalsChange === change) this.providerIsAuto = wanted === "auto" && !problem;
    return problem;
  }

  private async stage(edits: FileEdit[], turn: number, auto: boolean): Promise<Authorization> {
    for (const edit of edits) {
      const refused = await this.withOtherChats(edit, turn);
      if (refused) return refused;
    }
    if (!auto) void this.options.presence.presence("awaitingInput", "waiting for review");
    try {
      const outcome = await this.stager.stageEdits(edits, turn, auto);
      if (!auto) void this.options.presence.presence("busy");
      return outcome.allAccepted ? { allow: true } : { allow: false, message: outcome.feedback };
    } catch (error) {
      return { allow: false, message: `This edit could not be staged: ${errorMessage(error)}` };
    }
  }

  /** The engine writes all of these files or none, so one that may not be changed refuses them all. */
  private async authorizeEdits(edits: FileEdit[], turn: number, provider?: ProviderStep): Promise<Authorization> {
    if (edits.length === 0) return { allow: false, message: "This edit names no file, so it cannot be reviewed." };
    if (new Set(edits.map((edit) => realPath(edit.path))).size < edits.length) {
      return { allow: false, message: "This edit names one file twice, so it cannot be reviewed. Make one edit for each file." };
    }
    const auto = this.landsEdits;
    const unseen = edits.find((edit) => (edit.after ?? "") === readOr(edit.path));
    if (!auto && unseen) {
      return { allow: false, message: `The edit of ${basename(unseen.path)} has nothing to show for review. Use a shell command for it, which the human is asked about.` };
    }
    let isOpen = true;
    for (const { path } of edits) {
      const verdict = await this.authorizeOne({ intent: { kind: "edit", path }, provider });
      if (!verdict.allow) return verdict;
      isOpen &&= verdict.next === "provider";
    }
    if (isOpen) {
      for (const edit of edits) {
        const refused = await this.withOtherChats(edit, turn);
        if (refused) return refused;
      }
      return { allow: true, next: "provider" };
    }
    return this.stage(edits, turn, auto);
  }

  private async authorizeOne(request: ToolRequest): Promise<Authorization> {
    this.deciding += 1;
    const verdict = await this.gate.check(request.intent, request.provider).finally(() => (this.deciding -= 1));
    if (verdict.verdict === "open") return { allow: true, next: "provider" };
    if (verdict.verdict === "allow" || verdict.verdict === "stage") return { allow: true };
    if (verdict.verdict === "fail") this.fail({ kind: "permissionUnavailable", message: verdict.message });
    return { allow: false, message: verdict.message, ...(verdict.verdict === "fail" ? { interrupt: true } : {}) };
  }

  // MARK: Plans, questions and other chats

  /** Tools whose work has a place of its own in the chat, so they are not steps as well. */
  private isQuiet(tool: string): boolean {
    return (
      isChecklistTool(tool) ||
      /^(AskUserQuestion|ask_user)$/.test(tool) ||
      tool.endsWith(`_${planToolName}`) ||
      (this.options.engine.reportsHelpers && /^(Agent|Task)$/.test(tool))
    );
  }

  private propose({ title, steps, changes }: ProposedPlan): void {
    this.plans += 1;
    const version = (this.lastPlanVersion ?? 0) + 1;
    this.lastPlanVersion = version;
    const plan = { id: `plan-${this.turn}-${this.plans}`, version };
    this.openPlan = plan;
    this.options.log.append({
      type: "planProposed",
      planID: plan.id,
      title,
      steps: steps.map((step, index): NodPlanStep & { doneCheck: boolean } => ({
        id: String(index + 1),
        text: step.text,
        files: step.files,
        ...(step.size ? { size: step.size } : {}),
        editedByHuman: false,
        doneCheck: step.doneCheck,
      })),
      ...(version > 1 ? { version, changes } : {}),
    });
  }

  private runPlan(command: Extract<NodCommand, { type: "runPlan" }>): void {
    const { planID, steps, mode, loops, nodeID } = command;
    if (steps.length === 0) throw new Error("the plan has no steps");
    this.openPlan = undefined;
    this.lastPlanVersion = undefined;
    if (mode === "here") {
      this.mailStarts.personSpoke();
      this.goalRests = false;
      const text = approvedPlan(steps);
      this.lastRequest = text;
      this.goalContinuations = 0;
      this.goalLimitReported = false;
      const pending: Pending = { text, attachments: [], origin: "steer" };
      if (this.paused) this.queue.unshift(pending);
      else this.queue.push(pending);
      this.paused = false;
      this.writeConversation();
    }
    this.options.log.append({
      type: "planResolved",
      planID,
      mode,
      steps: steps.length,
      ...(loops !== undefined ? { loops } : {}),
      ...(nodeID ? { nodeID } : {}),
    });
    if (this.mode === "plan") this.setMode("work");
    if (mode === "composite") {
      if (!this.busy) void this.options.presence.presence("idle");
      if (!this.options.engine.keepsMail || this.options.engine.mailStartsTurn) this.pump();
      return;
    }
    this.pump();
  }

  private setMode(mode: NodMode): void {
    if (this.mode === mode) return;
    this.mode = mode;
    this.writeConversation();
    this.sayOptions();
  }

  private async pickLevel(picked: NodEffort): Promise<void> {
    const before = this.pickedLevel;
    this.pickedLevel = picked;
    await this.settleLevel();
    // A model that still waits takes its level along when its turn comes.
    const isDone = this.modelBefore !== undefined || this.level === (this.levels ? levelFor(picked, this.levels) : picked);
    if (!isDone) this.pickedLevel = before;
    this.writeConversation();
    this.sayOptions();
    if (!isDone) throw new Error("The thinking level could not be changed. Try again.");
  }

  /** The size of a chat for which nobody picked one; undefined when this engine leaves no choice. */
  private get usual(): NodContext | undefined {
    return this.usualOf(this.model);
  }

  private usualOf(model: string | undefined): NodContext | undefined {
    const usual = this.options.engine.setContext && usualContext[this.options.engine.kind];
    return usual && longCostsMore(model) ? "short" : usual;
  }

  private get wantedContext(): NodContext | undefined {
    return this.pickedContext ?? this.usual;
  }

  /** The usual size is no pick, so it does not follow the chat to a model where it is unusual. */
  private pick(context: NodContext | undefined): void {
    this.pickedContext = context === this.usual ? undefined : context;
  }

  private get isContextDue(): boolean {
    return this.modelBefore !== undefined || this.context !== this.wantedContext;
  }

  private get contextNeeds(): number | undefined {
    if (!this.usual) return undefined;
    if (!this.lastUsage || !this.contextWindow) return this.neededBefore;
    return contextNeededFor(this.lastUsage.contextUsed * this.contextWindow);
  }

  private async pickModel(model: string): Promise<void> {
    const { engine } = this.options;
    const needs = this.contextNeeds;
    const picked = model === this.model ? this.pickedContext : comesAlong(this.pickedContext, model);
    const context = picked ?? this.usualOf(model);
    let fits = !this.shortening && context === this.context && (needs === undefined || !engine.holds || (await within(engine.holds(needs, model, context), PICK_MS)) === true);
    const before = this.modelBefore ?? { model: this.model, chosen: this.chosenModel, isOpen: this.isModelOpen };
    try {
      if (fits) await engine.setModel(model);
    } catch (error) {
      if (!(error instanceof ContextTooSmall)) throw error;
      fits = false;
    }
    this.modelBefore = fits ? undefined : before;
    this.model = model;
    this.chosenModel = model;
    this.isModelOpen = model === "default";
    this.answeringModel = undefined;
    this.picks += 1;
    this.pickedContext = picked;
    if (!fits) this.levels = this.contextSizes = undefined;
    this.writeConversation();
    this.sayOptions();
    if (!fits) return;
    this.countAnew();
    await this.settleLevel();
  }

  /**
   * Before a turn: the picked model and size reach the engine, after the older messages were summed up
   * if they would not fit. False while a command that would end with the program still runs.
   */
  private async settleContext(): Promise<boolean> {
    const { engine } = this.options;
    const { model, wantedContext: context, context: contextBefore } = this;
    const isOutdated = () => this.model !== model || this.wantedContext !== context;
    this.isSettlingContext = true;
    try {
      if (this.shortening) await this.shortening;
      if (isOutdated()) return await this.settleContext();
      const reopens = context !== this.context && engine.reopensForContext;
      if (reopens && this.before && (await hasNewWork(await this.before))) return false;
      const holds = async () => {
        const needs = this.contextNeeds;
        if (needs === undefined || !engine.holds) return true;
        return (await within(engine.holds(needs, this.isModelOpen ? undefined : model, context), HOLDS_MS)) !== false;
      };
      for (let isRefused = false; ; isRefused = true) {
        if (isRefused || !(await holds())) {
          const { failure, isShorter, isStopped } = await this.compactNow();
          if (this.closed) return true;
          if (isStopped) return this.keepContext();
          if (isOutdated()) return await this.settleContext();
          if (failure || !isShorter) return this.keepContext(failure?.message ?? "There was nothing to sum up.");
          if (!(await holds())) return this.keepContext("It is still too long after its older messages were summed up.");
        }
        if (this.closed) return true;
        try {
          if (!(await this.change(model, context, isOutdated))) return await this.settleContext();
          break;
        } catch (error) {
          if (isRefused || !(error instanceof ContextTooSmall)) throw error;
          await this.giveContext(contextBefore);
        }
      }
      this.writeConversation();
      this.countAnew();
      this.sayOptions();
      await this.settleLevel();
      return true;
    } catch (error) {
      if (this.context === "long" && contextBefore === "short") await this.giveContext("short").catch(() => {});
      return this.closed || this.keepContext(errorMessage(error), this.context === contextBefore ? undefined : "with Short");
    } finally {
      this.isSettlingContext = false;
    }
  }

  /**
   * The size goes first where it could otherwise be Long on a model that nobody picked it for, or too
   * small for the chat on the way. False when another pick came meanwhile.
   */
  private async change(model: string, context: NodContext | undefined, isOutdated: () => boolean): Promise<boolean> {
    const isSizeFirst = context === "long" ? !longCostsMore(this.modelBefore?.model) : longCostsMore(model);
    if (isOutdated()) return false;
    if (isSizeFirst) await this.giveContext(context);
    if (isOutdated()) return false;
    if (this.modelBefore) {
      await this.options.engine.setModel(model);
      this.modelBefore = this.model === model ? undefined : this.modelBefore && { model, chosen: model, isOpen: model === "default" };
    }
    if (isOutdated()) return false;
    await this.giveContext(context);
    return true;
  }

  private async giveContext(context: NodContext | undefined): Promise<void> {
    const before = this.context;
    if (context === before) return;
    // First, because the engine may report on its way that the provider refused it.
    this.context = context;
    try {
      await this.options.engine.setContext!(context);
    } catch (error) {
      this.context = before;
      throw error;
    }
  }

  /** The chat goes on as it was, with nothing lost. */
  private keepContext(why?: string, how = "as it was"): true {
    const { modelBefore } = this;
    if (modelBefore) {
      this.model = modelBefore.model;
      this.chosenModel = modelBefore.chosen;
      this.isModelOpen = modelBefore.isOpen;
      this.modelBefore = undefined;
    }
    this.pick(this.context);
    this.writeConversation();
    if (why) this.options.log.append({ type: "failure", kind: "engineError", message: `The switch did not work, so this chat goes on ${how}. ${why}` });
    this.sayOptions();
    void this.settleLevel();
    return true;
  }

  /** The same tokens are another share of another size. */
  private countAnew(): void {
    const { contextWindow } = this.options.engine;
    const { lastUsage, contextWindow: before } = this;
    if (!contextWindow || !before || !lastUsage || contextWindow === before) return;
    this.recordUsage({ ...lastUsage, contextUsed: Math.min(1, (lastUsage.contextUsed * before) / contextWindow), contextWindow });
  }

  private contextRefused(goesOnWith: NodContext): void {
    this.context = goesOnWith;
    this.pick(goesOnWith);
    this.writeConversation();
    this.options.log.append({ type: "failure", kind: "engineError", message: `${nameOf(this.options.engine.kind)} did not take the ${goesOnWith === "short" ? "Long" : "Short"} context, so this chat goes on with ${goesOnWith === "short" ? "Short" : "Long"}.` });
    this.sayOptions();
  }

  /** Puts the engine on the level this chat should have, one change at a time. */
  private settleLevel(): Promise<void> {
    const settling = (this.settling ?? Promise.resolve())
      .then(() => this.settle())
      .catch(() => {})
      .finally(() => {
        if (this.settling === settling) this.settling = undefined;
      });
    return (this.settling = settling);
  }

  private async settle(): Promise<void> {
    const { engine } = this.options;
    // The engine is not on the picked model yet, and would speak for the one before.
    if (this.modelBefore) return;
    const [levels, sizes] = await Promise.all([within(engine.efforts(), LEVEL_MS), engine.contextSizes && within(engine.contextSizes(), LEVEL_MS)]);
    if (this.closed || this.modelBefore) return;
    const isNews = (levels ?? []).join() !== (this.levels ?? []).join() || (sizes ?? []).join() !== (this.contextSizes ?? []).join();
    this.levels = levels;
    this.contextSizes = sizes;
    // What the engine cannot speak for is taken at the person's word.
    const level = levels ? levelFor(this.pickedLevel, levels) : (this.pickedLevel ?? this.level);
    const isChange = level !== this.level && (await within(engine.setEffort(level).then(() => true), LEVEL_MS)) === true;
    if (isChange) {
      this.level = level;
      this.writeConversation();
    }
    if (!this.closed && (isNews || isChange)) this.sayOptions();
  }

  private heardFrom(model: string, pick: number): void {
    // A turn that began on the model before says nothing of the new pick.
    if (this.closed || pick !== this.picks || model === this.answeringModel) return;
    this.answeringModel = model;
    this.writeConversation();
    this.sayOptions();
  }

  private sayOptions(): void {
    this.options.log.append({
      type: "options",
      model: this.model,
      pickedModel: this.isModelOpen && this.options.engine.picksModel ? "default" : this.model,
      ...(this.answeringModel ? { answeringModel: this.answeringModel } : {}),
      mode: this.mode,
      ...(this.level ? { effort: olderLevel(this.level), level: this.level } : {}),
      efforts: olderLevels(this.levels ?? []),
      ...(this.levels ? { levels: this.levels } : {}),
      ...(this.pickedLevel ? { pickedLevel: this.pickedLevel } : {}),
      ...(this.contextSizes?.length ? { contextSizes: this.contextSizes } : {}),
      ...(this.pickedContext ? { pickedContext: this.pickedContext } : {}),
      ...(this.usual && longCostsMore(this.model) ? { longCostsMore: true as const } : {}),
      commands: ADDED_COMMANDS.filter((c) => c !== "stopHelpers" || this.options.engine.reportsHelpers).filter(
        (c) => (c !== "setMode" || !this.unattended) && (c !== "signInServer" || this.options.engine.signInServer !== undefined) && (c !== "setContext" || this.usual !== undefined),
      ),
    });
  }

  private toldWithout?: string;

  private sayFirstToolServers(): void {
    const { toolServersNow: servers, startedWithout } = this.options.engine;
    if (servers?.length) this.sayToolServers(servers);
    if (startedWithout && startedWithout !== this.toldWithout) this.options.log.append({ type: "failure", kind: "engineError", message: startedWithout });
    this.toldWithout = startedWithout;
  }

  private sayToolServers(servers: NodToolServer[]): void {
    if (this.closed) return;
    this.isSigningIn = servers.some(({ state }) => ["pageComing", "pageReady", "pageOpen"].includes(state));
    this.options.log.append({ type: "toolServers", servers });
  }

  private queued(id: string): Pending {
    const queued = this.queue.find((q) => q.id === id);
    if (!queued) throw new Error("this message has already gone to Nod");
    return queued;
  }

  private queueItems(): NodQueued[] {
    return this.queue.filter(isRow).map(asQueued);
  }

  private sayQueue(isEmptied = false): void {
    this.writeConversation();
    this.logQueue(undefined, undefined, isEmptied);
  }

  private logQueue(items = this.queueItems(), goesAlong = inOrder([...this.forPerson, ...this.queue.filter(({ isSent, origin }) => isSent || origin === "timer")]), isEmptied = false): void {
    const forPerson = goesAlong.map(asQueued);
    const { keepsMail, mailStartsTurn } = this.options.engine;
    const hindrance = mailStartsTurn ? this.mailHindrance : this.mailStarts.hindrance;
    const waitsBecause = hindrance === "stopped" ? undefined : hindrance;
    this.options.log.append({ type: "queueChanged", items, ...(keepsMail || isEmptied || forPerson.length > 0 ? { forPerson } : {}), ...(forPerson.length > 0 && waitsBecause ? { waitsBecause, ...(waitsBecause === "usedUp" && this.mailStarts.shownUntil ? { waitsUntil: this.mailStarts.shownUntil } : {}) } : {}) });
  }

  /** Waits for one answer. `stopped` is what a stopped turn counts as. */
  private async waitForPerson<T>(askID: string, stopped: T, byMessage: (words: string) => T, questions?: NodQuestion[]): Promise<{ answer: T; inChat?: true }> {
    void this.options.presence.presence("awaitingInput");
    const answer = await new Promise<{ answer: T; inChat?: true }>((resolve) => {
      this.waiting.set(askID, {
        questions,
        answer: (reply) => resolve({ answer: reply as T }),
        end: () => resolve({ answer: stopped }),
        hear: (words) => {
          this.waiting.delete(askID);
          if (questions) this.answeredInChat.set(askID, questions);
          resolve({ answer: byMessage(words), inChat: true });
        },
      });
    });
    this.waiting.delete(askID);
    if (this.waiting.size === 0 && this.gate.openAsks === 0) void this.options.presence.presence("busy");
    return answer;
  }

  private async askQuestions(questions: NodQuestion[], turn: number): Promise<QuestionReply> {
    if (this.unattended) {
      if (questions.length > 0) this.options.log.append({ type: "questionResolved", askID: this.nextAskID("q"), answers: [], turn, unasked: questions });
      return { message: `Nobody is here to answer. ${LEFT_TO_YOU}` };
    }
    if (questions.length === 0) return { message: LEFT_TO_YOU };
    const askID = this.nextAskID("q");
    this.options.log.append({ type: "questionAsked", turn, askID, questions });
    const inWords = (words: string) => questions.map(({ id }) => ({ questionID: id, choices: [words] }));
    const { answer: answers, inChat } = await this.waitForPerson<NodAnswer[] | undefined>(askID, undefined, inWords, questions);
    const given = (answers ?? []).filter((a) => a.choices.length > 0);
    if (given.length > 0 && !inChat) {
      this.personMessageCount += 1;
      this.turnMessages.push(...cardAnswerMessages(questions, given, turn, this.lastSentAt));
      this.keepHeard(`The human answered your question: ${inWordsOf(questions, given)}`);
      this.writeConversation();
    }
    this.options.log.append({ type: "questionResolved", askID, answers: given, ...(answers ? {} : { stopped: true }), ...(inChat ? { inChat } : {}) });
    if (!answers) return { message: "The turn was stopped.", isStopped: true };
    return given.length > 0 ? { answers: given } : { message: LEFT_TO_YOU };
  }

  /**
   * Two chats in one folder can both change any file. The second one to want a file the first
   * is still working on stops and asks. Nothing is returned when the edit may go on.
   */
  private async withOtherChats(edit: FileEdit, turn: number): Promise<Authorization | undefined> {
    const before = readOr(edit.path);
    const lines = changedLines(before, edit.after ?? "");
    const holder = this.shared.has(edit.path) ? undefined : this.claims.take(edit.path, lines);
    if (!holder) return undefined;
    const name = basename(edit.path);
    const other = otherChat(holder, this.options.nodeID);
    const again = `${name} may have changed since you read it. Read it again, then make your edit again.`;
    let decision: NodConflictDecision = "wait";
    const asks = !this.unattended && !(other === "loop" && this.landsEdits);
    if (asks) {
      const askID = this.nextAskID("c");
      this.options.log.append({
        type: "conflictAsked",
        turn,
        askID,
        file: relative(realPath(this.options.cwd), realPath(edit.path)),
        other,
        ...(holder.lines ? { otherLines: holder.lines } : {}),
        ...(lines ? { ownLines: lines } : {}),
      });
      const { answer, inChat } = await this.waitForPerson<NodConflictDecision>(askID, "cancel", () => "cancel");
      decision = answer;
      this.options.log.append({ type: "conflictResolved", askID, decision, ...(inChat ? { inChat } : {}) });
      if (inChat) return { allow: false, message: `The human was asked whether you may change ${name} beside ${otherName(other)}, and wrote a message instead. It was not changed. Go on with what they wrote.` };
    }
    if (decision === "cancel") return { allow: false, message: `The human said not to change ${name} here.` };
    if (decision === "change") {
      this.shared.add(edit.path);
      return readOr(edit.path) === before ? undefined : { allow: false, message: again };
    }
    this.options.log.append({ type: "activity", line: `Waiting for ${otherName(other)} to finish with ${name} · turn ${turn}` });
    const giveUpAt = asks ? Infinity : performance.now() + (this.options.claimWaitMs ?? 120_000);
    while (this.claims.holder(edit.path)) {
      if (this.stopRequested || this.closed) return { allow: false, message: "The turn was stopped." };
      if (performance.now() >= giveUpAt) {
        const who = other === "loop" ? "Another loop" : `The ${other} chat`;
        return { allow: false, message: `${who} is changing ${name}. Do other work first, then read it again and try this edit later.` };
      }
      await new Promise((resolve) => setTimeout(resolve, this.options.claimPollMs ?? 1000));
    }
    if (this.claims.take(edit.path, lines)) return { allow: false, message: again };
    return readOr(edit.path) === before ? undefined : { allow: false, message: again };
  }

  /** For an edit that landed before Nod heard of it: too late to wait, so both are told. */
  private alsoChangedBy(path: string, lines: NodLines | undefined, turn: number): string[] {
    const holder = this.claims.take(path, lines);
    if (!holder || this.shared.has(path)) return [];
    this.shared.add(path);
    const other = otherName(otherChat(holder, this.options.nodeID));
    const name = basename(path);
    this.options.log.append({ type: "activity", line: `Changed ${name} while ${other} was changing it too · turn ${turn}` });
    return [`[graphcode] You changed ${name} while ${other} was changing it too. Read it again and make sure that nothing of either was lost.`];
  }

  private grantExternalGoalChecks(): void {
    const limit = this.options.maxGoalContinuations ?? DEFAULT_GOAL_CONTINUATIONS;
    this.goalContinuations = Math.min(this.goalContinuations, Math.max(0, limit - EXTERNAL_GOAL_CONTINUATIONS));
  }

  /** "Check again": the goal is judged now, and Nod goes on if it does not hold yet. */
  private async checkAgain(): Promise<void> {
    this.goal?.clearDone();
    this.goalMet = false;
    this.goalContinuations = 0;
    this.goalLimitReported = false;
    this.paused = false;
    this.busy = true;
    try {
      await this.checkGoal(this.turn, "");
    } finally {
      this.busy = false;
    }
    if (this.queue.length > 0) this.pump();
    else {
      if (!this.closed) void this.options.presence.presence("idle");
      this.notifyIdle();
    }
  }

  private recordUsage({ contextWindow, ...report }: UsageReport): void {
    this.contextWindow = contextWindow ?? this.contextWindow;
    this.lastUsage = report;
    if (report.costUSD !== undefined) this.costSoFar = report.costUSD;
    const { contextNeeds } = this;
    this.options.log.append({ type: "usage", ...report, ...(contextNeeds === undefined ? {} : { contextNeeds }) });
    void this.options.presence.usage(report.inputTokens, report.outputTokens);
    this.tokensSoFar = report.inputTokens + report.outputTokens;
    this.enforceSpendCap();
    this.enforceTokenCap();
  }

  private enforceTokenCap(): void {
    const { tokenCap } = this.options.settings;
    if (!this.options.engine.countsTokens || tokenCap <= 0 || !this.busy || this.runFailed) return;
    if (this.tokensSoFar - this.runTokenBaseline < tokenCap) return;
    this.fail({ kind: "spendCap", message: `This run reached your limit of ${tokenCap.toLocaleString("en-US")} tokens. Nod stopped in turn ${this.turn}.` });
    void this.stop();
  }

  /**
   * The cap is per run — from the turn a human or timer started, through the goal checks
   * it led to — so a timed loop's next firing starts from zero. Dollars only: Copilot
   * bills premium requests, which its plan caps.
   */
  private enforceSpendCap(): void {
    const cap = this.options.settings.spendCapUSD;
    if (!this.unattended || cap <= 0 || !this.busy || this.runFailed) return;
    const spent = this.costSoFar - this.runCostBaseline;
    if (spent < cap) return;
    this.fail({ kind: "spendCap", message: `Hit its $${cap.toFixed(2)} cap this run ($${spent.toFixed(2)} spent). Stopped mid-turn ${this.turn}.` });
    void this.stop();
  }

  private fail(failure: EngineFailure): void {
    if (this.runFailed && failure.kind !== "signInExpired") return;
    this.runFailed = true;
    this.current = undefined;
    this.writeConversation();
    this.options.log.append({ type: "failure", ...failure });
  }

  private async sendOnce(draftID: string, text: string): Promise<void> {
    let draft: MailDraftEvent | undefined;
    let isSent = false;
    eachRecord<NodEvent>(this.options.log.path, new Set(["mailDraft", "mailSent"]), (event) => {
      if (event.type === "mailDraft" && event.draftID === draftID) draft ??= event;
      if (event.type === "mailSent" && event.messageID === draftID) isSent = true;
    });
    if (!draft) throw new Error(`no mail draft ${draftID}`);
    if (isSent) return;
    const { toNodeID, inReplyTo } = draft;
    const isUnconfirmed = await sendDraft(this.graph, { toNodeID, text });
    this.options.log.append({ type: "mailSent", messageID: draftID, toNodeID, inReplyTo, text, isUnconfirmed });
  }

  /** What was chosen in this chat before its process ended. */
  private kept(): Kept {
    try {
      const saved = JSON.parse(readFileSync(join(this.options.stateDir, "conversation.json"), "utf8")) as Record<string, unknown>;
      if (saved.engine !== this.options.engine.kind) return {};
      // A chat saved by 0.1.94-beta3 or before does not say. Copilot keeps a conversation's model itself.
      const isOpen = saved.isModelOpen ?? saved.engine === "copilot";
      return {
        ...(typeof saved.chosenModel === "string" ? { model: saved.chosenModel } : {}),
        ...(typeof saved.answeringModel === "string" ? { answeringModel: saved.answeringModel } : {}),
        ...(typeof saved.model === "string" ? { startedOn: isOpen ? "default" : saved.model, lastModel: saved.model } : {}),
        ...keptLevels(saved),
        pickedContext: contextNamed(saved.pickedContext),
        context: contextNamed(saved.context),
        ...(typeof (saved.modelBefore as ModelBefore | undefined)?.model === "string" ? { modelBefore: saved.modelBefore as ModelBefore } : {}),
        ...(saved.mode === "plan" ? { mode: "plan" as const } : {}),
        ...(typeof saved.note === "string" ? { note: saved.note } : {}),
        ...(typeof saved.isCopy === "boolean" ? { isCopy: saved.isCopy } : {}),
        ...(typeof saved.beginning === "string" ? { beginning: saved.beginning } : {}),
        ...(Array.isArray(saved.instructions) ? { instructions: saved.instructions as NodInstructions[] } : {}),
        began: readBegan(saved, this.options.homePlace, this.options.cwd),
        ...(Array.isArray(saved.putAwayServers) ? { putAwayServers: saved.putAwayServers.filter((id): id is string => typeof id === "string") } : {}),
      };
    } catch {
      return {};
    }
  }

  private keptEngine(): unknown {
    try {
      return (JSON.parse(readFileSync(join(this.options.stateDir, "conversation.json"), "utf8")) as Record<string, unknown>).engine;
    } catch {
      return undefined;
    }
  }

  private writeConversation(): void {
    // A stopped turn that is not over yet: whether the agent took its mail is known at the end.
    const unsettled = this.current ? [] : this.delivered.map(asRepeated);
    const forPerson = [...unsettled, ...this.forPerson];
    const savedPerson: SavedPersonMessage[] =
      !this.options.sideChat && this.activeGoal
        ? this.turnMessages
            .filter((m) => m.sender === "person")
            .slice(-MAX_SAVED_PERSON_MESSAGES)
            .map(({ id, text, inReplyToQuestion, turn, at }) => ({
              ...(id ? { id } : {}),
              text: shortenMessage(text, MAX_SAVED_PERSON_TEXT),
              ...(inReplyToQuestion ? { inReplyToQuestion: shortenMessage(inReplyToQuestion, MAX_SAVED_QUESTION_TEXT) } : {}),
              ...(turn !== undefined ? { turn } : {}),
              ...(at !== undefined ? { at } : {}),
            }))
        : [];
    const waiting: Waiting = {
      ...(this.taken.length > 0 ? { taken: this.taken } : {}),
      ...(this.queue.length > 0 ? { queue: this.queue } : {}),
      ...(this.steerBuffer.length > 0 ? { steers: this.steerBuffer } : {}),
      ...(forPerson.length > 0 ? { forPerson } : {}),
      ...(this.mailStarts.saved ? { mail: this.mailStarts.saved } : {}),
      ...(this.goalRests ? { goalRests: true } : {}),
      ...(this.goalLimitReported ? { goalLimitReported: true } : {}),
      ...(this.current ? { current: this.current } : {}),
      ...(this.checking ? { checking: true } : {}),
      ...(this.paused ? { paused: true } : {}),
      ...(this.lastRequest ? { lastRequest: this.lastRequest } : {}),
      ...(this.goalMet && this.activeGoal ? { goalMet: { goal: this.activeGoal, turn: this.goalMetAt } } : {}),
      ...(savedPerson.length > 0 && this.activeGoal ? { personMessages: { goal: this.activeGoal, messages: savedPerson } } : {}),
    };
    if (!this.started) return saveConversation(this.options.stateDir, { waiting }, true);
    const conversation = {
      engine: this.options.engine.kind,
      model: this.model,
      isModelOpen: this.isModelOpen,
      conversationID: this.conversationID,
      ...(this.chosenModel ? { chosenModel: this.chosenModel } : {}),
      ...(this.answeringModel ? { answeringModel: this.answeringModel } : {}),
      ...(this.pickedLevel ? { effort: olderLevel(this.pickedLevel), pickedLevel: this.pickedLevel } : {}),
      // Told apart from a file that never had one: this model does not take the picked level.
      ...(this.level || this.pickedLevel ? { level: this.level ?? null } : {}),
      ...(this.pickedContext ? { pickedContext: this.pickedContext } : {}),
      ...(this.context ? { context: this.context } : {}),
      ...(this.modelBefore ? { modelBefore: this.modelBefore } : {}),
      ...(this.mode === "plan" ? { mode: this.mode } : {}),
      ...(this.note ? { note: this.note } : {}),
      ...(this.putAwayServers.size > 0 ? { putAwayServers: [...this.putAwayServers] } : {}),
      ...(this.options.sideChat ? { isCopy: this.isCopy } : {}),
      ...(this.beginning ? { beginning: this.beginning } : {}),
      ...(this.instructions ? { instructions: this.instructions } : {}),
      ...(this.began ? { began: writeBegan(this.began) } : {}),
      ...(Object.keys(waiting).length > 0 ? { waiting } : {}),
    };
    saveConversation(this.options.stateDir, conversation);
  }
}

/** A card that waits for the person. */
interface OpenCard {
  questions?: NodQuestion[];
  end: () => void;
  answer: (reply: unknown) => void;
  /** A message they sent instead. */
  hear: (words: string) => void;
}

const inWordsOf = (questions: NodQuestion[], answers: NodAnswer[]): string =>
  answers
    .filter(({ choices }) => choices.length > 0)
    .map(({ questionID, choices }) => `“${questions.find(({ id }) => id === questionID)?.text ?? questionID}” ${choices.join(", ")}`)
    .join("; ");
const nameOf = (kind: NodEngineKind) => (kind === "claude" ? "Claude" : kind === "copilot" ? "GitHub Copilot" : engineNames[kind]);

function cardAnswerMessages(
  questions: NodQuestion[],
  answers: NodAnswer[],
  turn: number,
  at: number,
): (TurnMessage & { turn: number; at: number })[] {
  return answers
    .filter(({ choices }) => choices.length > 0)
    .map(({ questionID, choices }) => {
      const question = questions.find(({ id }) => id === questionID)?.text?.trim();
      return {
        sender: "person" as const,
        text: choices.join(", "),
        turn,
        at,
        ...(question ? { inReplyToQuestion: question } : {}),
      };
    });
}

function turnMessageSender(one: Pending): TurnMessage["sender"] | undefined {
  if (one.id === undefined || one.origin === "goalCheck" || one.origin === "timer" || one.carriesOn || one.isGoalPrompt || one.isPriorGoal) return undefined;
  if (one.isOpeningBrief) return "the brief this loop began with";
  if (one.origin === "handoff") return one.isPersons ? "the brief this loop began with" : "another loop or GraphCode";
  return isOthers(one) ? "another loop or GraphCode" : "person";
}

function markDoneEvidence(command: Extract<NodCommand, { type: "markGoalDone" }>): string {
  switch (command.by) {
    case "loop": return "marked done by the loop";
    case "predicate": return "passed the check command";
    case "person": return "marked done by a person";
    default: return command.goal === undefined && command.by === undefined ? "marked done by a human" : "marked done";
  }
}

function isFromOthers(text: string, fromNodeID: string | undefined): boolean {
  return fromNodeID !== undefined || isMail(text);
}

const asMail = ({ id, text, attachments, fromNodeID, at }: Steer): Pending => ({ id, text, attachments, origin: "mail", isSent: true, at, ...(fromNodeID ? { fromNodeID } : {}) });

const asQueue = (steer: Steer): Pending => ({ ...asMail(steer), origin: "queue" });

const asQueued = ({ id, text, attachments, held }: Pending): NodQueued => ({ id: id!, text, attachments, held: held === true });

const asRepeated = (mail: Pending): Pending => ({ ...mail, isRepeated: true });

const repeated = ({ isRepeated }: Pending, text: string): string => (isRepeated ? `[graphcode] You may have seen this already, in a turn that did not end well:\n${text}` : text);

function isOthers({ text, fromNodeID, isPersons }: Pending): boolean {
  return !isPersons && isFromOthers(text, fromNodeID);
}

/** A heartbeat is from GraphCode, but is never kept back for the person: the next one replaces it. */
function isKeptAsMail(message: Pending): boolean {
  return isOthers(message) && message.origin !== "timer" && message.origin !== "goalCheck" && !message.carriesOn && (message.id !== undefined || message.origin !== "steer");
}

const inOrder = (messages: Pending[]): Pending[] => messages.toSorted((a, b) => (a.at ?? 0) - (b.at ?? 0));

/** The person put it into the queue; a heartbeat is not theirs. */
const isRow = ({ id, isSent, origin }: Pending): boolean => id !== undefined && !isSent && origin !== "timer";

/** `/review this`, and not a path. The app has the same rule in `NodSlashCommand.begins`. */
const isCommand = (text: string): boolean => /^\s*\/[A-Za-z][A-Za-z0-9:_.-]*(\s|$)/.test(text);

const pictures = (messages: Pending[]): NodAttachment[] => messages.flatMap(({ attachments }) => attachments.filter(({ kind }) => kind === "image"));

/** How many of them, from the first on, go into one turn with what is in it already. */
function thatFit(messages: Pending[], before: Pending[] = []): number {
  const isTooMuch = (all: Pending[]) => all.reduce((length, { text }) => length + text.length, 0) > MOST_TEXT || pictures(all).length > MOST_PICTURES;
  const end = messages.findIndex((_, index) => isTooMuch([...before, ...messages.slice(0, index + 1)]));
  return end < 0 ? messages.length : end;
}

function approvedPlan(steps: NodPlanStep[]): string {
  const lines = steps.map((step, index) => {
    const files = step.files.length > 0 ? ` [${step.files.join(", ")}]` : "";
    return `${index + 1}. ${step.text}${files}${step.editedByHuman ? " (edited by the human — keep it as written)" : ""}`;
  });
  return ["The human approved this plan. Keep these steps as your task list, and carry them out in order:", ...lines].join("\n");
}

function otherChat(holder: Claim, nodeID: string): "main" | "side" | "loop" {
  if (holder.nodeID !== nodeID) return "loop";
  return holder.isSide ? "side" : "main";
}

function otherName(other: "main" | "side" | "loop"): string {
  return other === "loop" ? "another loop" : `the ${other} chat`;
}

function readOr(path: string): string {
  return existsSync(path) ? readFileSync(path, "utf8") : "";
}

const noProject: GraphDaemon = {
  snapshot: unreachable,
  mailbox: unreachable,
  graphCommand: unreachable,
};

async function unreachable(): Promise<never> {
  throw new DaemonError("This loop was launched without its project path (NOD_PROJECT_PATH), so the graph is out of reach.");
}

function lateDecisionNote(hunk: StagedHunk): string {
  const verb = hunk.state === "rejected" ? "rejected" : "sent back";
  return `The reviewer ${verb} an edit you made to ${hunk.file} and it has been reverted on disk${hunk.note ? `: ${hunk.note}` : "."}`;
}

function summaryLine(text: string): string | undefined {
  const line = text.split("\n").map((l) => l.trim()).find(Boolean);
  if (!line) return undefined;
  return line.length > 140 ? line.slice(0, 139) + "…" : line;
}

function truncate(text: string | undefined, max = 8000): string | undefined {
  if (text === undefined) return undefined;
  return text.length > max ? text.slice(0, max) + `\n… ${text.length - max} more characters` : text;
}

function capitalize(text: string): string {
  return text.charAt(0).toUpperCase() + text.slice(1);
}

function errorMessage(error: unknown): string {
  return error instanceof Error ? error.message : String(error);
}

/** A tool boundary only takes text, so attachments go as paths the agent can open. */
function steerText({ text, attachments }: Steer, cwd: string): string {
  const notes = attachments.map((a) =>
    a.kind === "loopTranscript"
      ? `Attached: the transcript of loop ${a.label ?? a.reference} (${a.reference}).`
      : `Attached ${a.kind}: ${resolve(cwd, a.reference)}`,
  );
  return [text, ...notes].filter(Boolean).join("\n");
}

/** Without `level` the file is from 0.1.94-beta4 or before, whose `effort` was picked and sent as it was. */
function keptLevels(saved: Record<string, unknown>): Pick<Kept, "pickedLevel" | "level"> {
  const named = (value: unknown) => efforts.find((level) => level === value);
  const picked = named(saved.pickedLevel) ?? named(saved.effort);
  return { pickedLevel: picked, level: saved.level === undefined ? picked : named(saved.level) };
}

/** Undefined when it fails or takes too long: a level is never worth holding a message for. */
async function within<T>(work: Promise<T>, ms: number): Promise<T | undefined> {
  let timer: ReturnType<typeof setTimeout> | undefined;
  const late = new Promise<undefined>((resolve) => void (timer = setTimeout(resolve, ms, undefined)));
  try {
    return await Promise.race([work, late]);
  } catch {
    return undefined;
  } finally {
    clearTimeout(timer);
  }
}

/** What was said, as an earlier start told it. */
const TOLD = /\[graphcode\] [^\n]*What was said, oldest first:\n\n<earlier>\n[\s\S]*\n<\/earlier>/;
const SWITCHED_ON = /\[graphcode\] The person switched on more instruction files for this chat\.\n\n<instruction_files>\n[\s\S]*\n<\/instruction_files>/;
const TOLD_AS_LOST = /\[graphcode\] The conversation of this chat was lost\. What was said, oldest first:\n\n<earlier>\n[\s\S]*\n<\/earlier>/;

function isUnknownConversation(error: unknown, conversationID: string): boolean {
  return error instanceof ConversationLost || (error instanceof Error && error.message.includes(`Session not found: ${conversationID}`));
}
