import { eachRecord } from "./logLines";
import type { NodEvent } from "./protocol";

export interface Past {
  /** Turns go on being counted where an earlier process stopped. */
  lastTurn: number;
  marks: Map<number, string>;
  endMark?: string;
  /** What the last process spent. */
  costUSD: number;
}

const MOST_WORDS = 60_000;

const kept = new Set<NodEvent["type"]>(["turnStarted", "turnEnded", "rewound", "compacted", "sessionStarted", "usage"]);
const spoken = new Set<NodEvent["type"]>(["turnStarted", "rewound", "userMessage", "assistantText"]);

/** What a new process has to know of the log its predecessors wrote. */
export function readPast(path: string): Past {
  const past: Past = { lastTurn: 0, marks: new Map(), costUSD: 0 };
  let engine: string | undefined;
  eachRecord<NodEvent>(path, kept, (event) => {
    switch (event.type) {
      case "turnStarted":
        past.lastTurn = Math.max(past.lastTurn, event.turn);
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
        if (engine && engine !== event.engine) past.marks.clear();
        engine = event.engine;
        past.costUSD = 0;
        break;
      case "usage":
        past.costUSD = event.costUSD ?? past.costUSD;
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

interface Said {
  turn: number;
  who: string;
  pieces: string[];
  id?: string;
}

/** What was said, oldest first, and cut at the start when it is long. */
export function readWords(path: string): string {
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
        say({ turn: lastTurn + 1, who: "Human", pieces: [event.text] });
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
