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
