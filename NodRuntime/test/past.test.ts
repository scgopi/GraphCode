import { describe, expect, test } from "bun:test";
import { mkdtempSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { EventLog } from "../src/eventLog";
import { eachLine } from "../src/logLines";
import { readPast, readWords } from "../src/past";
import type { NodEvent } from "../src/protocol";

const folder = mkdtempSync(join(tmpdir(), "nod-past-"));
let files = 0;

function file(text: string): string {
  const path = join(folder, `${(files += 1)}.jsonl`);
  writeFileSync(path, text);
  return path;
}

const line = (event: object, seq: number) => JSON.stringify({ v: 1, seq: seq + 1, at: "2026-12-28T10:00:00Z", ...event });
const logOf = (...events: NodEvent[]) => file(events.map(line).join("\n") + "\n");

const begins = (engine: string) => ({ type: "sessionStarted", engine, model: "m", conversationID: "c", resumed: false }) as NodEvent;
const turn = (number: number) => ({ type: "turnStarted", turn: number, origin: "user" }) as NodEvent;
const asks = (text: string) => ({ type: "userMessage", id: "u", text, delivery: "queue", attachments: [] }) as NodEvent;
const says = (number: number, messageID: string, delta: string) => ({ type: "assistantText", turn: number, messageID, delta }) as NodEvent;
const ends = (number: number) => ({ type: "turnEnded", turn: number, mark: `m${number}`, endMark: `e${number}` }) as unknown as NodEvent;
const rewound = (fromTurn: number) => ({ type: "rewound", fromTurn }) as unknown as NodEvent;
const costs = (costUSD: number) => ({ type: "usage", costUSD }) as unknown as NodEvent;

describe("what a new process knows of the log", () => {
  test("nothing, without a log", () => {
    expect(readPast(join(folder, "none"))).toEqual({ lastTurn: 0, marks: new Map(), costUSD: 0 });
    expect(readWords(join(folder, "none"))).toBe("");
  });

  test("the pieces of an answer are one answer, also when two come mixed", () => {
    const log = logOf(asks("Hi"), turn(1), says(1, "a", "One "), says(1, "b", "Two "), says(1, "a", "and one"), says(1, "b", "and two"));
    expect(readWords(log)).toBe("Human: Hi\n\nNod: One and one\n\nNod: Two and two");
  });

  test("a rewound answer is gone, and its id can come back", () => {
    const log = logOf(asks("A"), turn(1), says(1, "a", "kept"), ends(1), asks("B"), turn(2), says(2, "b", "gone"), ends(2), rewound(2), says(2, "b", "new"), says(1, "a", " still"));
    expect(readWords(log)).toBe("Human: A\n\nNod: kept still\n\nNod: new");
    expect(readPast(log)).toMatchObject({ lastTurn: 2, marks: new Map([[1, "m1"]]), endMark: "m2" });
  });

  test("another provider clears the marks and the cost, not the words", () => {
    const log = logOf(begins("claude"), asks("A"), turn(1), says(1, "a", "x"), costs(2), ends(1), begins("copilot"));
    expect(readPast(log)).toMatchObject({ marks: new Map(), endMark: "e1", costUSD: 0 });
    expect(readWords(log)).toBe("Human: A\n\nNod: x");
  });

  test("cut lines are passed over, and a tool's output is not taken for an event", () => {
    const events = [turn(1), says(1, "a", "one"), says(1, "a", " lost"), { type: "toolResult", output: '{"type":"rewound","fromTurn":1}' }, says(1, "a", " two"), turn(2)].map(line);
    events[2] = events[2]!.slice(0, -9);
    events.push('{"v":1,"seq":9,"at":"2026-12-28T10:00:00Z","type":"turnStarted","turn":7');
    const log = file(events.join("\n"));
    expect(readWords(log)).toBe("Nod: one two");
    expect(readPast(log).lastTurn).toBe(2);
  });

  test("a record with its fields in another order counts too", () => {
    const log = file('{"type":"turnStarted","turn":4,"v":1}\n');
    expect(readPast(log).lastTurn).toBe(4);
  });

  test.each([59_990, 59_994, 59_995, 59_996, 200_000])("only the last words are given, with an answer of %d letters", (length) => {
    const all = `Human: first\n\nNod: ${"é".repeat(length)}`;
    const words = readWords(logOf(asks("first"), turn(1), says(1, "a", "é".repeat(length))));
    expect(words === (all.length > 60_000 ? `…\n${all.slice(-60_000)}` : all)).toBe(true);
  });
});

describe("the lines of a log", () => {
  test("come whole when they are longer than a piece, or a letter lies across two", () => {
    const texts = ["é".repeat(700_000), "", "x".repeat(3_000_000), "😀".repeat(300_001), "last"];
    for (const end of ["", "\n"]) {
      const read: string[] = [];
      eachLine(file(texts.join("\n") + end), (bytes, start, stop) => read.push(bytes.toString("utf8", start, stop)));
      expect(read.length).toBe(texts.length);
      expect(read.every((text, i) => text === texts[i])).toBe(true);
    }
  });
});

describe("a long chat", () => {
  /** How much more processor time ten times the chat takes: about 10 when it grows evenly, near 100 when every piece looks through all. */
  function growth(work: (turns: number) => () => void): number {
    const least = (run: () => void) =>
      Math.min(
        ...Array.from({ length: 5 }, () => {
          const before = process.cpuUsage();
          run();
          const { user, system } = process.cpuUsage(before);
          return user + system;
        }),
      );
    const short = work(1_500);
    const long = work(15_000);
    short();
    return least(long) / least(short);
  }

  const chat = (turns: number) =>
    logOf(...Array.from({ length: turns }, (_, i) => [asks("why"), turn(i + 1), says(i + 1, `a${i}`, "be"), says(i + 1, `a${i}`, "cause"), ends(i + 1)]).flat());

  test("is read in time that grows with its length and no faster", () => {
    expect(growth((turns) => {
      const log = chat(turns);
      return () => void [readPast(log), readWords(log)];
    })).toBeLessThan(30);
  }, 60_000);
});

test("numbering goes on after a last record longer than the tail that is read", () => {
  for (const length of [70_000, 300_000, 5_000_000]) {
    const path = file(`${line(turn(1), 0)}\n${line({ type: "toolResult", output: "x".repeat(length) }, 1)}\n`);
    expect(new EventLog(path).lastSeq).toBe(2);
  }
});
