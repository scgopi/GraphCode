import { isMail } from "./carryOn";
import { eachRecord } from "./logLines";
import type { NodEvent } from "./protocol";

export interface Past {
  /** Turns go on being counted where an earlier process stopped. */
  lastTurn: number;
  marks: Map<number, string>;
  endMark?: string;
  /** What the last process spent. */
  costUSD: number;
  /** The newest `contextNeeds` of this conversation. */
  contextNeeds?: number;
  /** Proposed, and nothing came of it yet. */
  openPlan?: { id: string; version: number };
}

const MOST_WORDS = 60_000;
const MOST_REQUESTS = 20_000;
const MOST_OF_ONE = 5_000;
const MOST_FILES = 100;

const kept = new Set<NodEvent["type"]>(["turnStarted", "turnEnded", "rewound", "compacted", "sessionStarted", "usage", "planProposed", "planResolved"]);
const edits = new Set<NodEvent["type"]>(["hunkStaged", "hunkResolved"]);
const queueing = new Set<NodEvent["type"]>(["sessionStarted", "turnStarted", "turnEnded", "userMessage", "queueChanged"]);
const spoken = new Set<NodEvent["type"]>(["turnStarted", "rewound", "userMessage", "assistantText"]);

/** What a new process has to know of the log its predecessors wrote. */
export function readPast(path: string): Past {
  const past: Past = { lastTurn: 0, marks: new Map(), costUSD: 0 };
  let engine: string | undefined;
  eachRecord<NodEvent>(path, kept, (event) => {
    switch (event.type) {
      case "turnStarted":
        past.lastTurn = Math.max(past.lastTurn, event.turn);
        past.openPlan = undefined;
        break;
      case "planProposed":
        past.openPlan = { id: event.planID, version: event.version ?? 1 };
        break;
      case "planResolved":
        past.openPlan = undefined;
        break;
      case "turnEnded":
        if (event.mark !== undefined) past.marks.set(event.turn, event.mark);
        past.endMark = event.endMark;
        break;
      case "rewound":
        past.endMark = past.marks.get(event.fromTurn);
        for (const turn of [...past.marks.keys()]) if (turn >= event.fromTurn) past.marks.delete(turn);
        break;
      case "compacted":
        past.marks.clear();
        break;
      case "sessionStarted":
        // The marks before this name places in a conversation another provider holds.
        if ((engine && engine !== event.engine) || !event.resumed) {
          past.marks.clear();
          past.contextNeeds = undefined;
        }
        engine = event.engine;
        past.costUSD = 0;
        break;
      case "usage":
        past.costUSD = event.costUSD ?? past.costUSD;
        past.contextNeeds = event.contextNeeds;
        break;
    }
  });
  return past;
}

const signs = new Set<NodEvent["type"]>(["sessionStarted", "rewound", "assistantText", "thinking", "toolCall"]);

/**
 * Whether the log shows this conversation from its beginning, and no answer in it. A log that was
 * lost or cut does not, though every resume adds a `sessionStarted`.
 */
export function isUnanswered(path: string, conversationID: string): boolean {
  let isThis = false;
  let isBegun = false;
  let isAnswered = false;
  let isRewound = false;
  eachRecord<NodEvent>(path, signs, (event) => {
    if (event.type === "sessionStarted") {
      isThis = event.conversationID === conversationID;
      // Going back to the first message opens another conversation, which is not called new.
      if (isThis && (!event.resumed || isRewound)) isBegun = true;
    } else if (event.type !== "rewound" && isThis) isAnswered = true;
    isRewound = event.type === "rewound";
  });
  return isBegun && !isAnswered;
}

/** The newest failure, if no session has started after it. */
export function failureSinceStart(path: string): string | undefined {
  let message: string | undefined;
  eachRecord<NodEvent>(path, new Set(["failure", "sessionStarted"]), (event) => {
    message = event.type === "failure" ? event.message : undefined;
  });
  return message;
}

interface Said {
  turn: number;
  who: string;
  pieces: string[];
  id?: string;
  /** The `userMessage` of the person, which mail is not. */
  request?: string;
}

function everythingSaid(path: string): Said[] {
  let lastTurn = 0;
  let said: Said[] = [];
  const answers = new Map<string, Said>();
  const say = (words: Said) => {
    // An answer comes in hundreds of pieces, which take far more room than its text.
    const before = said.at(-1);
    if (before) before.pieces = [before.pieces.join("")];
    said.push(words);
  };
  eachRecord<NodEvent>(path, spoken, (event) => {
    switch (event.type) {
      case "turnStarted":
        lastTurn = Math.max(lastTurn, event.turn);
        break;
      case "rewound":
        said = said.filter((s) => {
          if (s.turn < event.fromTurn) return true;
          if (s.id !== undefined) answers.delete(s.id);
          return false;
        });
        break;
      case "userMessage":
        say({ turn: lastTurn + 1, who: "Human", pieces: [event.text], ...(event.fromNodeID || isMail(event.text) ? {} : { request: event.id }) });
        break;
      case "assistantText": {
        const same = answers.get(event.messageID);
        if (same) {
          same.pieces.push(event.delta);
          break;
        }
        const answer = { turn: event.turn, who: "Nod", pieces: [event.delta], id: event.messageID };
        say(answer);
        answers.set(event.messageID, answer);
        break;
      }
    }
  });
  return said;
}

/** What was said, oldest first, and cut at the start when it is long. */
export function readWords(path: string): string {
  const said = everythingSaid(path);
  const last: string[] = [];
  let length = 0;
  // One letter more than is used says that there was more.
  for (let i = said.length - 1; i >= 0 && length <= MOST_WORDS; i -= 1) {
    const text = said[i]!.pieces.join("").trim();
    if (!text) continue;
    const words = `${said[i]!.who}: ${text}`;
    length += words.length + (last.length > 0 ? 2 : 0);
    last.push(words);
  }
  const words = last.reverse().join("\n\n");
  return words.length > MOST_WORDS ? `…\n${words.slice(-MOST_WORDS)}` : words;
}

export interface Work {
  /** The person's messages word for word, oldest first. */
  requests: string[];
  /** How many older ones did not fit. */
  leftOut: number;
  /** The newest last. */
  files: string[];
}

/** What the person asked for in this chat, and the files its edits changed. */
export function readWork(path: string, waiting: ReadonlySet<string | undefined>): Work {
  const { withdrawn, changed } = queueHistory(path);
  const all = everythingSaid(path)
    .filter(({ request }) => request !== undefined && !waiting.has(request) && !withdrawn.has(request))
    .map(({ request, pieces }) => (changed.get(request!) ?? pieces.join("")).trim())
    .filter(Boolean)
    .map((text) => (text.length > MOST_OF_ONE ? `${text.slice(0, MOST_OF_ONE)}\n… ${text.length - MOST_OF_ONE} more characters left out` : text));
  let length = 0;
  let first = all.length;
  while (first > 0 && length + all[first - 1]!.length <= MOST_REQUESTS) length += all[--first]!.length;
  return { requests: all.slice(first), leftOut: first, files: editedFiles(path) };
}

/** Messages the person took back or changed while they waited. In doubt a message counts as told. */
function queueHistory(path: string): { withdrawn: Set<string>; changed: Map<string, string> } {
  const withdrawn = new Set<string>();
  const changed = new Map<string, string>();
  let queue: string[] = [];
  let isBusy = false;
  eachRecord<NodEvent>(path, queueing, (event) => {
    switch (event.type) {
      case "sessionStarted":
      case "turnEnded":
        isBusy = false;
        break;
      case "turnStarted":
        isBusy = true;
        // These two bring words of Nod's own, and the queue stays as it was.
        if (event.messageID) queue = queue.filter((id) => id !== event.messageID);
        else if (event.origin !== "steer" && event.origin !== "goalCheck") queue.shift();
        break;
      case "userMessage":
        if (event.delivery !== "steer" && !event.fromNodeID && !isMail(event.text)) queue.push(event.id);
        break;
      case "queueChanged": {
        const left = new Set(event.items.map(({ id }) => id));
        // These go along in a turn with the first one.
        const joined = new Set(event.forPerson?.map(({ id }) => id));
        queue = queue.filter((id) => !joined.has(id));
        // The first one may have left the queue for a turn that is logged only once its engine is awake.
        for (const id of isBusy ? queue : queue.slice(1)) if (!left.has(id)) withdrawn.add(id);
        for (const { id, text } of event.items) changed.set(id, text);
        queue = [...left];
        break;
      }
    }
  });
  return { withdrawn, changed };
}

function editedFiles(path: string): string[] {
  const hunks: { file: string; isMade: boolean }[] = [];
  // In older logs every process counts its hunks from h1 again.
  const newest = new Map<string, { isMade: boolean }>();
  eachRecord<NodEvent>(path, edits, (event) => {
    if (event.type === "hunkStaged") {
      const hunk = { file: event.file, isMade: event.autoAccepted };
      hunks.push(hunk);
      newest.set(event.hunkID, hunk);
    } else if (event.type === "hunkResolved") {
      const hunk = newest.get(event.hunkID);
      if (hunk) hunk.isMade = event.decision === "accept";
    }
  });
  const files = hunks.filter(({ isMade }) => isMade).map(({ file }) => file);
  return [...new Set(files.reverse())].slice(0, MOST_FILES).reverse();
}
