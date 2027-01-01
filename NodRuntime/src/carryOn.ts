import { closeSync, fsyncSync, openSync, readFileSync, renameSync, writeSync } from "node:fs";
import { join } from "node:path";
import type { MailState } from "./mailStarts";
import type { NodAttachment, NodTurnOrigin } from "./protocol";

export interface Pending {
  /** The `userMessage` it came from; absent for what the runtime queues itself. */
  id?: string;
  text: string;
  origin: NodTurnOrigin;
  attachments: NodAttachment[];
  fromNodeID?: string;
  /** Written by the person, though it names the loop that theirs was copied from. */
  isPersons?: boolean;
  /** Holds messages that each say who sent them. */
  isSigned?: boolean;
  /** Sent, and not put into the queue: it goes as soon as it can, with all else that was sent, before the queue. */
  isSent?: boolean;
  /** When it was sent, never the same for two. In one turn they stand in this order. */
  at?: number;
  /** Being changed by the person: it keeps its place and does not start. */
  held?: boolean;
  /** Takes up a turn that a restart cut. It does so once: cut as well, it is not taken up again. */
  carriesOn?: boolean;
  /** Mail carried inside a `carriesOn` turn, kept in case that turn fails too. */
  carriedMail?: Pending[];
  /** The agent may have seen it in a turn that failed or was cut. */
  isRepeated?: boolean;
  /** Launch-time opening prompt whose author is not known to be the person. */
  isOpeningBrief?: boolean;
  /** The goal text itself sent as turn 1 when no prompt or brief was given. */
  isGoalPrompt?: boolean;
  /** Accepted before the current goal was set; not evidence for the new goal. */
  isPriorGoal?: boolean;
}

export interface Steer {
  id?: string;
  text: string;
  attachments: NodAttachment[];
  fromNodeID?: string;
  fromOthers?: boolean;
  isOpeningBrief?: boolean;
  isGoalPrompt?: boolean;
  isPriorGoal?: boolean;
  at?: number;
}

/** The turn at work. */
export interface Current {
  turn: number;
  /** Its turn is in the log, but it waits for a shortening: the agent has not got it. */
  isHeld?: boolean;
  message: Pending;
  /** The note that went ahead of the message. */
  note?: string;
  /** What was handed over while it ran; for an engine that waits for the person, only the mail in it. */
  heard?: string;
  /** The mail that waited and that the agent got in it. None of it is in `note` or `heard`. */
  mail?: Pending[];
  /** The messages after it in the queue that went along in this turn. */
  joined?: Pending[];
  /** What this process had spent when the run began, so a run keeps its cap over a restart. */
  costBaseline: number;
}

export interface SavedPersonMessage {
  id?: string;
  text: string;
  inReplyToQuestion?: string;
  turn?: number;
  at?: number;
}

/** What `conversation.json` keeps under `waiting` for the process after this one. */
export interface Waiting {
  /** Ids of the messages it has taken. One whose answer was lost comes again. */
  taken?: string[];
  queue?: Pending[];
  steers?: Steer[];
  /** Mail that goes along with the next turn. */
  forPerson?: Pending[];
  mail?: MailState;
  current?: Current;
  /** The goal was being judged. */
  checking?: boolean;
  /** The goal is not judged before a message comes. */
  goalRests?: boolean;
  /** "Goal not met after N checks" was already written for the current run. */
  goalLimitReported?: boolean;
  /** Nothing starts before the person says something. */
  paused?: boolean;
  lastRequest?: string;
  goalMet?: { goal: string; turn: number };
  personMessages?: { goal: string; messages: SavedPersonMessage[] };
}

const MAX_READ_PERSON_MESSAGES = 64;
const MAX_READ_PERSON_CHARS = 32_000;

/** Validates saved person messages from `conversation.json`; ignores damaged or oversized fields. */
export function readSavedPersonMessages(raw: unknown, activeGoal: string | undefined): SavedPersonMessage[] {
  if (!activeGoal || typeof raw !== "object" || raw === null || Array.isArray(raw)) return [];
  const obj = raw as Record<string, unknown>;
  if (typeof obj.goal !== "string" || obj.goal.trim() !== activeGoal.trim()) return [];
  if (!Array.isArray(obj.messages) || obj.messages.length > MAX_READ_PERSON_MESSAGES) return [];
  const result: SavedPersonMessage[] = [];
  let totalChars = 0;
  for (const entry of obj.messages) {
    if (typeof entry !== "object" || entry === null || Array.isArray(entry)) return [];
    const item = entry as Record<string, unknown>;
    if (typeof item.text !== "string") return [];
    if (item.id !== undefined && typeof item.id !== "string") return [];
    if (item.inReplyToQuestion !== undefined && typeof item.inReplyToQuestion !== "string") return [];
    if (item.turn !== undefined && (typeof item.turn !== "number" || !Number.isInteger(item.turn) || item.turn < 0)) return [];
    if (item.at !== undefined && (typeof item.at !== "number" || !Number.isFinite(item.at))) return [];
    totalChars += item.text.length + (item.inReplyToQuestion?.length ?? 0);
    if (totalChars > MAX_READ_PERSON_CHARS) return [];
    result.push({
      ...(item.id ? { id: item.id } : {}),
      text: item.text,
      ...(item.inReplyToQuestion ? { inReplyToQuestion: item.inReplyToQuestion } : {}),
      ...(item.turn !== undefined ? { turn: item.turn } : {}),
      ...(item.at !== undefined ? { at: item.at } : {}),
    });
  }
  return result;
}

const FILE = "conversation.json";

export function readWaiting(stateDir: string): Waiting {
  return (readSaved(stateDir).waiting ?? {}) as Waiting;
}

/** Whole or not at all, also when the process or the Mac ends in the middle of it. */
export function saveConversation(stateDir: string, conversation: Record<string, unknown>, keepsTheRest = false): void {
  const path = join(stateDir, FILE);
  const whole = keepsTheRest ? { ...readSaved(stateDir), ...conversation } : conversation;
  const file = openSync(`${path}.new`, "w");
  try {
    writeSync(file, JSON.stringify(whole, null, 2) + "\n");
    fsyncSync(file);
  } finally {
    closeSync(file);
  }
  renameSync(`${path}.new`, path);
}

function readSaved(stateDir: string): Record<string, unknown> {
  try {
    return JSON.parse(readFileSync(join(stateDir, FILE), "utf8")) as Record<string, unknown>;
  } catch {
    return {};
  }
}

/** Other loops and graphcode itself type their messages with this in front. */
export function isMail(text: string): boolean {
  return text.startsWith("[graphcode] ");
}

const HUMAN = "the human";
const OTHERS = "another loop or GraphCode, not the human";

/** A message in one text with others. What stands in it cannot end it and go on as somebody else. */
export function signed(text: string, fromOthers: boolean): string {
  return `<message from="${fromOthers ? OTHERS : HUMAN}">\n${text.replace(/<(?=\s*\/?\s*message\b)/gi, "&lt;")}\n</message>`;
}

export const holdsSigned = (text: string | undefined): boolean => text?.includes(`<message from="${OTHERS}">`) ?? false;

interface Said {
  text: string;
  fromOthers?: boolean;
}

export const needNames = (messages: Said[]): boolean => messages.some(({ text, fromOthers }) => text && fromOthers);

/** Only the human's own words may stand without a name. */
export function together(messages: Said[]): string {
  const said = messages.filter(({ text }) => text);
  const needsNames = needNames(said);
  return said.map(({ text, fromOthers = false }) => (needsNames ? signed(text, fromOthers) : text)).join("\n\n");
}

const MOST_STEPS = 60;

/** For a turn whose conversation was full: the summary that took the place of what came before may leave a step out. */
export function goOnText(request: string, done: string[], isWhole = false): string {
  const shown = done.slice(-MOST_STEPS).map((step) => `- ${step}`);
  const leftOut = done.length - shown.length;
  const steps = `Nod's log of the steps that are over in this turn, oldest first${leftOut > 0 ? ` (${leftOut} older left out)` : ""}:\n${shown.join("\n")}\n\nDo nothing that is marked done a second time: no command, no message, no edit.`;
  const why = isWhole ? "Your turn was cut off in the middle." : "The conversation was full in the middle of your turn, so a summary took the place of what came before.";
  return `[graphcode] ${why} Nobody said anything new. This is what the turn was asked:

<request>
${request}
</request>

${done.length > 0 ? `${steps} Go on from there.` : "No step was done yet."} Say nothing about the ${isWhole ? "cut" : "summary"}.`;
}

export function carryOnText(request: string): string {
  return `[graphcode] A restart cut off your last turn before it was done. This is what that turn was asked:

<request>
${request}
</request>

Look first at what is already done: the files, git, and what your commands left behind. A command that was running then may still be at work: look for its process, and if it is there wait for it instead of starting it a second time. Then carry on from there, without starting over. Do not repeat a command with an effect outside this folder, such as a push, a message, a release or a payment, before you have checked whether it went through. A question or permission request that was open is closed now: ask again if you still need the answer.`;
}
