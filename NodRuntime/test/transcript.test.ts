import { expect, test } from "bun:test";
import type { NodEngineKind } from "../src/protocol";
import { Transcript } from "../src/transcript";

test("the first line names the engine that runs", () => {
  const first = (engine: NodEngineKind) => {
    let text = "";
    new Transcript((more) => (text += more)).render({ v: 1, seq: 1, at: "", type: "sessionStarted", engine, model: "m", conversationID: "c", resumed: false });
    return text.trim();
  };
  expect((["claude", "copilot", "codex", "opencode"] as const).map(first)).toEqual([
    "● Nod · m via Claude Agent SDK",
    "● Nod · m via GitHub Copilot SDK",
    "● Nod · m via Codex",
    "● Nod · m via OpenCode",
  ]);
});

test("a question nobody was asked says so, and is not one to answer", () => {
  let text = "";
  const questions = [{ id: "q1", text: "Which?", multiple: false, options: [{ label: "A" }] }];
  new Transcript((more) => (text += more)).render({ v: 1, seq: 1, at: "", type: "questionResolved", askID: "q-1", answers: [], turn: 1, unasked: questions });
  expect(text.trim()).toBe("? Which? — Nobody was asked, Nod decides.");
});
