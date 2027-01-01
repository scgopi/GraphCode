// The TypeScript side of GraphcodeKit/Sources/Domain/NodProtocol.swift. PROTOCOL.md is the
// prose version; the three change together.

export const PROTOCOL_VERSION = 1;

export type NodEngineKind = "claude" | "copilot" | "codex" | "opencode" | "antigravity";
export type NodDelivery = "queue" | "steer";
export type NodTurnOrigin = "user" | "queue" | "steer" | "handoff" | "mail" | "timer" | "goalCheck";
export type NodPermissionKind = "shell" | "network" | "editOutsideWorktree" | "messageLoop" | "mcpTool";
export type NodPermissionDecision = "allowOnce" | "alwaysAllow" | "deny";
export type NodHunkDecision = "accept" | "reject" | "comment";
export type NodToolStatus = "running" | "ok" | "error";
/** Why mail starts no turn: the person stopped the chat, or has to answer it, the last turn failed, or the plan is used up. */
export type NodMailWait = "stopped" | "waitsForAnswer" | "failed" | "usedUp";
export type NodFailureKind =
  | "signInExpired"
  | "contextFull"
  | "spendCap"
  | "permissionUnavailable"
  | "engineError"
  | "engineUnavailable";

export interface NodAttachment {
  kind: "file" | "image" | "loopTranscript";
  reference: string;
  label?: string;
}

export interface NodGoalClause {
  text: string;
  met: boolean;
  evidence?: string;
}

export interface NodPlanStep {
  id: string;
  text: string;
  files: string[];
  size?: "small" | "medium" | "large";
  editedByHuman: boolean;
}

/** How much of a chat the model holds, for models that come in two sizes. */
export type NodContext = "short" | "long";
export type NodEffort = "low" | "medium" | "high" | "xhigh" | "max";
/** `plan` reads only, and proposes steps to approve. */
export type NodMode = "work" | "plan";
export type NodConflictDecision = "wait" | "change" | "cancel";
export type NodHelperStatus = "running" | "done" | "failed" | "stopped";

export interface NodChecklistItem {
  id: string;
  text: string;
  status: "open" | "current" | "done";
}

export interface NodQuestion {
  id: string;
  text: string;
  /** More than one choice may be picked. */
  multiple: boolean;
  options: { label: string; detail?: string }[];
}

export interface NodAnswer {
  questionID: string;
  /** Labels of the options picked, or the person's own words. */
  choices: string[];
}

export interface NodLines {
  first: number;
  last: number;
}

export interface NodQueued {
  id: string;
  text: string;
  attachments: NodAttachment[];
  /** Being changed by the person: it keeps its place and does not start. */
  held: boolean;
}

/** One of the person's own files, from their home folder. With a `problem` not all of it is used, or none. */
export interface NodInstructions {
  path: string;
  problem?: string;
  isUnused?: boolean;
}

export type NodEvent =
  | { type: "sessionStarted"; engine: NodEngineKind; model: string; conversationID: string; resumed: boolean; sameRun?: boolean; program?: string; renews?: boolean; instructions?: NodInstructions[] }
  /** `messageID` is the `userMessage` it answers. Absent up to 0.1.94-beta5, and when Nod itself began the turn. */
  | { type: "turnStarted"; turn: number; origin: NodTurnOrigin; messageID?: string }
  | {
      type: "userMessage";
      id: string;
      text: string;
      delivery: NodDelivery;
      attachments: NodAttachment[];
      fromNodeID?: string;
    }
  | { type: "assistantText"; turn: number; messageID: string; delta: string; final: boolean }
  | { type: "toolCall"; turn: number; callID: string; tool: string; title: string; purpose?: string; command?: string }
  | {
      type: "toolResult";
      callID: string;
      status: NodToolStatus;
      summary: string;
      output?: string;
      durationMs?: number;
    }
  | {
      type: "hunkStaged";
      turn: number;
      hunkID: string;
      file: string;
      header: string;
      diff: string;
      added: number;
      removed: number;
      autoAccepted: boolean;
    }
  | { type: "hunkResolved"; hunkID: string; decision: NodHunkDecision; note?: string }
  | {
      type: "permissionAsked";
      askID: string;
      kind: NodPermissionKind;
      subject: string;
      reason: string;
      answerableFromCard: boolean;
      /** What "always" can mean here, when the provider keeps it. Missing where Nod does. */
      always?: "chat" | "never";
    }
  /** `inChat`: the person did not pick on the card but sent a message, which closed it. The same on the two below. */
  | { type: "permissionResolved"; askID: string; decision: NodPermissionDecision; inChat?: boolean }
  /** An "always" was taken back: the next one like it is asked about again. */
  | { type: "permissionForgotten"; kind: NodPermissionKind; subject: string }
  | {
      type: "permissionDecided";
      kind: NodPermissionKind;
      subject: string;
      decision: "allow" | "deny";
      reason: string;
      by?: "provider";
    }
  | { type: "goalCheck"; turn: number; evaluatorModel: string; clauses: NodGoalClause[]; met: boolean }
  | { type: "turnEnded"; turn: number; filesChanged: number; added: number; removed: number; summary?: string; stopped?: boolean; cut?: boolean; goesOn?: string[]; mark?: string; endMark?: string }
  /** These turns are no longer part of the conversation: the message that began them was sent again. */
  | { type: "rewound"; fromTurn: number; throughTurn: number }
  | {
      type: "usage";
      inputTokens: number;
      outputTokens: number;
      costUSD?: number;
      premiumRequests?: number;
      contextUsed: number;
      /** The smallest context, in tokens, that this chat still fits in as it is. Only where the person can pick a size. */
      contextNeeds?: number;
      planLeft?: NodPlanLeft[];
    }
  | { type: "planProposed"; planID: string; title: string; steps: NodPlanStep[]; version?: number; changes?: string[] }
  | { type: "planResolved"; planID: string; mode: "here" | "composite"; steps: number; loops?: number; nodeID?: string }
  | { type: "thinking"; turn: number; thinkingID: string; delta: string; final: boolean; durationMs?: number }
  | { type: "checklist"; turn: number; listID: string; items: NodChecklistItem[] }
  | {
      type: "helper";
      turn: number;
      helperID: string;
      title: string;
      line?: string;
      status: NodHelperStatus;
      durationMs?: number;
    }
  | { type: "helperText"; helperID: string; text: string }
  | { type: "questionAsked"; turn: number; askID: string; questions: NodQuestion[] }
  /** No answers: the choice was left to Nod, or the turn was stopped. */
  | { type: "questionResolved"; askID: string; answers: NodAnswer[]; stopped?: boolean; inChat?: boolean }
  /** Nobody was there to ask, so no `questionAsked` came before it: an app would show that as Needs you. */
  | { type: "questionResolved"; askID: string; answers: []; stopped?: never; turn: number; unasked: NodQuestion[] }
  | {
      type: "conflictAsked";
      turn: number;
      askID: string;
      file: string;
      other: "main" | "side" | "loop";
      otherLines?: NodLines;
      ownLines?: NodLines;
    }
  | { type: "conflictResolved"; askID: string; decision: NodConflictDecision; inChat?: boolean }
  /** `forPerson` goes along with the next turn. `waitsBecause` says why it does not start one, and `waitsUntil` when a used-up plan is back, if that is known. */
  | { type: "queueChanged"; items: NodQueued[]; forPerson?: NodQueued[]; waitsBecause?: NodMailWait; waitsUntil?: string }
  | {
      type: "options";
      model?: string;
      /** What somebody picked, or "default" while the provider picks. */
      pickedModel?: string;
      /** What answered last, as the provider names it. Missing from a pick until its first answer. */
      answeringModel?: string;
      mode: NodMode;
      /** For apps up to 0.1.94-beta4, which know three levels: see `olderLevel`. */
      effort?: NodEffort;
      efforts: NodEffort[];
      /** What the model thinks on now. */
      level?: NodEffort;
      /** Missing or empty when there is nothing to pick from. */
      levels?: NodEffort[];
      /** What somebody picked or saved, which this model may not offer. */
      pickedLevel?: NodEffort;
      /** What this model holds, in tokens, when the provider says so: two are Short and Long. */
      contextSizes?: number[];
      /** What somebody picked or saved. Missing means the provider's usual size. */
      pickedContext?: NodContext;
      /** Long requests cost more for each token, so the usual size of this model is Short. */
      longCostsMore?: true;
      commands: string[];
    }
  | { type: "mailDraft"; draftID: string; toNodeID: string; inReplyTo?: string; text: string }
  | { type: "mailSent"; messageID: string; toNodeID: string; to?: string; inReplyTo?: string; text: string; isUnconfirmed?: true }
  | { type: "compacted"; fromTurn: number; throughTurn: number; /** Somebody typed `/compact`. */ isAsked?: boolean }
  | { type: "activity"; line: string }
  | { type: "toolServers"; servers: NodToolServer[] }
  /** `usedUp`: the person's plan has nothing left, until `until` when the provider says. */
  | { type: "failure"; kind: NodFailureKind; message: string; usedUp?: boolean; until?: string };

/** What is left of the plan the person signed in with, over one stretch of time. */
export interface NodPlanLeft {
  window: "fiveHours" | "week" | "month";
  /** 0…1. */
  left: number;
  resetsAt?: string;
  /** Nothing is left, and the provider allows no more. */
  isUsedUp?: boolean;
}

export type NodEventRecord = NodEvent & { v: number; seq: number; at: string };

export type NodCommand =
  /** `origin: "timer"` marks a heartbeat; nothing else may claim an origin from outside. */
  | { type: "send"; text: string; delivery: NodDelivery; attachments: NodAttachment[]; origin?: "timer"; openCards?: string[] }
  | { type: "stop" }
  | { type: "resolveHunk"; hunkID: string; decision: NodHunkDecision; note?: string }
  | { type: "resolvePermission"; askID: string; decision: NodPermissionDecision }
  | { type: "forgetPermission"; kind: NodPermissionKind; subject: string }
  /** `composite` only notes that the app made loops of the plan, `nodeID` being the one that holds them. */
  | { type: "runPlan"; planID: string; steps: NodPlanStep[]; mode: "here" | "composite"; loops?: number; nodeID?: string }
  | { type: "fork"; messageID: string }
  | { type: "sendDraft"; draftID: string; text: string }
  | { type: "compact" }
  | { type: "setModel"; model: string }
  | { type: "markGoalDone"; goal?: string; by?: string }
  | { type: "setGoal"; goal: string }
  | { type: "checkGoal" }
  | { type: "answerQuestion"; askID: string; answers: NodAnswer[] }
  | { type: "resolveConflict"; askID: string; decision: NodConflictDecision }
  | { type: "stopHelpers" }
  | { type: "setMode"; mode: NodMode }
  | { type: "setEffort"; effort: NodEffort }
  | { type: "setContext"; context: NodContext }
  | { type: "holdQueued"; id: string }
  | { type: "editQueued"; id: string; text: string; attachments: NodAttachment[] }
  | { type: "removeQueued"; id: string }
  | { type: "sendQueuedNow"; id: string; openCards?: string[] }
  /** Goes back to before `turn` and sends this in place of the message that began it. */
  | { type: "editMessage"; turn: number; text: string; attachments: NodAttachment[] }
  /** Takes back the edits of the newest turn, once it was stopped. */
  | { type: "undoEdits"; turn: number }
  | { type: "stopCommand"; callID: string }
  /** A new conversation that begins with a summary of this one. */
  | { type: "startFresh" }
  | { type: "renew" }
  | { type: "signInServer"; id: string; step: NodSignInStep };

/** A tool server that is on its way, or that needs a sign-in. */
export interface NodToolServer {
  id: string;
  /** Missing when it is no plain word. */
  name?: string;
  host?: string;
  from?: "settings" | "project" | "plugin" | "unknown";
  state: "needsSignIn" | "pageComing" | "pageReady" | "pageOpen" | "didNotFinish" | "signedIn" | "didNotStart" | "starting" | "started";
  /** Where the sign-in page is, once that is known. */
  pageHost?: string;
  /** Nobody can sign in from this chat. */
  isLineOnly?: true;
  /** The person put it away in this chat, and `begin` brings it back. */
  isPutAway?: true;
  /** With `didNotStart`: Nod did not start it, because the last time it had not answered after 60 seconds. */
  didHangLastTime?: true;
}

export type NodSignInStep = "begin" | "open" | "putAway" | "start";

/** What this runtime takes beyond version 1's first commands, so an app can hide the rest. */
export const ADDED_COMMANDS: (NodCommand["type"] | "commandID")[] = [
  "checkGoal", "answerQuestion", "resolveConflict", "stopHelpers", "setMode", "setEffort", "setContext",
  "holdQueued", "editQueued", "removeQueued", "sendQueuedNow", "editMessage", "undoEdits", "stopCommand",
  "startFresh", "forgetPermission", "signInServer", "renew", "setGoal",
  // No command: this Nod carries out one that is sent again under the same `commandID` only once.
  "commandID",
];

/**
 * Second precision, as in PROTOCOL.md: Foundation's `.iso8601` strategy accepts fractional
 * seconds on current macOS but not on every release the app supports.
 */
export function wireDate(date: Date): string {
  return date.toISOString().replace(/\.\d{3}Z$/, "Z");
}

const deliveries = new Set(["queue", "steer"]);
const hunkDecisions = new Set(["accept", "reject", "comment"]);
const permissionKinds = new Set(["shell", "network", "editOutsideWorktree", "messageLoop", "mcpTool"]);
const permissionDecisions = new Set(["allowOnce", "alwaysAllow", "deny"]);
const conflictDecisions = new Set(["wait", "change", "cancel"]);
const modes = new Set(["work", "plan"]);
const signInSteps = new Set(["begin", "open", "putAway", "start"]);
/** From the least to the most. */
export const efforts: NodEffort[] = ["low", "medium", "high", "xhigh", "max"];
/** From the least to the most. */
export const contexts: NodContext[] = ["short", "long"];
const attachmentKinds = new Set(["file", "image", "loopTranscript"]);

export function commandID(line: string): string | undefined {
  const id = (JSON.parse(line) as { commandID?: unknown }).commandID;
  return typeof id === "string" ? id : undefined;
}

/**
 * Validates one control-socket line into a command, mirroring `NodCommand`'s Swift decoder:
 * an unknown type or a missing required field is an error, unknown extra fields are ignored.
 */
export function parseCommand(line: string): NodCommand {
  let raw: unknown;
  try {
    raw = JSON.parse(line);
  } catch {
    throw new Error("not JSON");
  }
  if (typeof raw !== "object" || raw === null || Array.isArray(raw)) throw new Error("not an object");
  const o = raw as Record<string, unknown>;
  const str = (key: string): string => {
    const value = o[key];
    if (typeof value !== "string") throw new Error(`${String(o.type)}: missing ${key}`);
    return value;
  };
  const optStr = (key: string): string | undefined => {
    const value = o[key];
    if (value === undefined || value === null) return undefined;
    if (typeof value !== "string") throw new Error(`${String(o.type)}: ${key} is not a string`);
    return value;
  };
  const oneOf = <T extends string>(key: string, allowed: Set<string>): T => {
    const value = str(key);
    if (!allowed.has(value)) throw new Error(`${String(o.type)}: bad ${key} ${value}`);
    return value as T;
  };
  const turn = (): number => {
    if (typeof o.turn !== "number" || !Number.isInteger(o.turn)) throw new Error(`${String(o.type)}: missing turn`);
    return o.turn;
  };
  const openCards = () => (Array.isArray(o.openCards) ? { openCards: o.openCards.map(String) } : {});
  switch (o.type) {
    case "send": {
      const attachments = Array.isArray(o.attachments) ? o.attachments.map(parseAttachment) : [];
      const delivery = o.delivery === undefined ? "queue" : oneOf<NodDelivery>("delivery", deliveries);
      return { type: "send", text: str("text"), delivery, attachments, ...(o.origin === "timer" ? { origin: "timer" as const } : {}), ...openCards() };
    }
    case "stop":
    case "compact":
    case "checkGoal":
    case "stopHelpers":
    case "startFresh":
    case "renew":
      return { type: o.type };
    case "markGoalDone": {
      const goal = optStr("goal");
      const by = optStr("by");
      return {
        type: "markGoalDone",
        ...(goal !== undefined ? { goal } : {}),
        ...(by !== undefined ? { by } : {}),
      };
    }
    case "setGoal":
      return { type: "setGoal", goal: str("goal") };
    case "stopCommand":
      return { type: "stopCommand", callID: str("callID") };
    case "undoEdits":
      return { type: "undoEdits", turn: turn() };
    case "editMessage":
      return {
        type: "editMessage",
        turn: turn(),
        text: str("text"),
        attachments: Array.isArray(o.attachments) ? o.attachments.map(parseAttachment) : [],
      };
    case "answerQuestion":
      if (!Array.isArray(o.answers)) throw new Error("answerQuestion: missing answers");
      return { type: "answerQuestion", askID: str("askID"), answers: o.answers.map(parseAnswer) };
    case "resolveConflict":
      return { type: "resolveConflict", askID: str("askID"), decision: oneOf<NodConflictDecision>("decision", conflictDecisions) };
    case "setMode":
      return { type: "setMode", mode: oneOf<NodMode>("mode", modes) };
    case "setEffort":
      return { type: "setEffort", effort: oneOf<NodEffort>("effort", new Set(efforts)) };
    case "setContext":
      return { type: "setContext", context: oneOf<NodContext>("context", new Set(contexts)) };
    case "holdQueued":
    case "removeQueued":
      return { type: o.type, id: str("id") };
    case "sendQueuedNow":
      return { type: o.type, id: str("id"), ...openCards() };
    case "editQueued":
      return {
        type: "editQueued",
        id: str("id"),
        text: str("text"),
        attachments: Array.isArray(o.attachments) ? o.attachments.map(parseAttachment) : [],
      };
    case "resolveHunk":
      return {
        type: "resolveHunk",
        hunkID: str("hunkID"),
        decision: oneOf<NodHunkDecision>("decision", hunkDecisions),
        note: optStr("note"),
      };
    case "resolvePermission":
      return {
        type: "resolvePermission",
        askID: str("askID"),
        decision: oneOf<NodPermissionDecision>("decision", permissionDecisions),
      };
    case "forgetPermission":
      return { type: "forgetPermission", kind: oneOf<NodPermissionKind>("kind", permissionKinds), subject: str("subject") };
    case "signInServer":
      return { type: "signInServer", id: str("id"), step: oneOf<NodSignInStep>("step", signInSteps) };
    case "runPlan": {
      if (!Array.isArray(o.steps)) throw new Error("runPlan: missing steps");
      const mode = str("mode");
      if (mode !== "here" && mode !== "composite") throw new Error(`runPlan: bad mode ${mode}`);
      return { type: "runPlan", planID: str("planID"), steps: o.steps.map(parseStep), mode, ...(typeof o.loops === "number" ? { loops: o.loops } : {}), ...(typeof o.nodeID === "string" ? { nodeID: o.nodeID } : {}) };
    }
    case "fork":
      return { type: "fork", messageID: str("messageID") };
    case "sendDraft":
      return { type: "sendDraft", draftID: str("draftID"), text: str("text") };
    case "setModel":
      return { type: "setModel", model: str("model") };
    default:
      throw new Error(`unknown Nod command ${String(o.type)}`);
  }
}

function parseAnswer(value: unknown): NodAnswer {
  const o = (value ?? {}) as Record<string, unknown>;
  if (typeof o.questionID !== "string" || !Array.isArray(o.choices)) throw new Error("answer: missing questionID or choices");
  return { questionID: o.questionID, choices: o.choices.filter((c): c is string => typeof c === "string" && c.trim() !== "") };
}

function parseAttachment(value: unknown): NodAttachment {
  const o = (value ?? {}) as Record<string, unknown>;
  if (typeof o.kind !== "string" || !attachmentKinds.has(o.kind)) throw new Error("attachment: bad kind");
  if (typeof o.reference !== "string") throw new Error("attachment: missing reference");
  return {
    kind: o.kind as NodAttachment["kind"],
    reference: o.reference,
    label: typeof o.label === "string" ? o.label : undefined,
  };
}

function parseStep(value: unknown): NodPlanStep {
  const o = (value ?? {}) as Record<string, unknown>;
  if (typeof o.id !== "string" || typeof o.text !== "string") throw new Error("plan step: missing id or text");
  return {
    id: o.id,
    text: o.text,
    files: Array.isArray(o.files) ? o.files.filter((f): f is string => typeof f === "string") : [],
    size: o.size === "small" || o.size === "medium" || o.size === "large" ? o.size : undefined,
    editedByHuman: o.editedByHuman === true,
  };
}
