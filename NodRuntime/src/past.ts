import { existsSync, readFileSync } from "node:fs";
import type { NodEvent } from "./protocol";

export interface Past {
  /** Turns go on being counted where an earlier process stopped. */
  lastTurn: number;
  marks: Map<number, string>;
  endMark?: string;
  /** What the last process spent. */
  costUSD: number;
  /** What was said, oldest first, and cut at the start when it is long. */
  words: string;
}

const MOST_WORDS = 60_000;

/** What a new process has to know of the log its predecessors wrote. */
export function readPast(path: string): Past {
  const past: Past = { lastTurn: 0, marks: new Map(), costUSD: 0, words: "" };
  if (!existsSync(path)) return past;
  let engine: string | undefined;
  let said: { turn: number; who: string; text: string; id?: string }[] = [];
  for (const line of readFileSync(path, "utf8").split("\n")) {
    if (!line.startsWith("{")) continue;
    let event: NodEvent;
    try {
      event = JSON.parse(line) as NodEvent;
    } catch {
      continue;
    }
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
        said = said.filter((s) => s.turn < event.fromTurn);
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
      case "userMessage":
        said.push({ turn: past.lastTurn + 1, who: "Human", text: event.text });
        break;
      case "assistantText": {
        const same = said.find((s) => s.id === event.messageID);
        if (same) same.text += event.delta;
        else said.push({ turn: event.turn, who: "Nod", text: event.delta, id: event.messageID });
        break;
      }
    }
  }
  const words = said
    .filter((s) => s.text.trim())
    .map((s) => `${s.who}: ${s.text.trim()}`)
    .join("\n\n");
  past.words = words.length > MOST_WORDS ? `…\n${words.slice(-MOST_WORDS)}` : words;
  return past;
}
