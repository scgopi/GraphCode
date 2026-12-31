import { expect, test } from "bun:test";
import { mkdtempSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { planLeft } from "../src/antigravityEngine";
import { EventLog } from "../src/eventLog";
import { parseCommand, type NodEvent } from "../src/protocol";

const domain = join(import.meta.dir, "..", "..", "GraphcodeKit", "Sources", "Domain");
const protocolSwift = [join(domain, "NodProtocol.swift"), join(domain, "NodProtocol+Coding.swift")];
const swiftc = Bun.which("swiftc");

const everyEvent: NodEvent[] = [
  { type: "sessionStarted", engine: "copilot", model: "gpt-5", conversationID: "c", resumed: true },
  { type: "sessionStarted", engine: "codex", model: "gpt-5.6-luna", conversationID: "c", resumed: false },
  { type: "sessionStarted", engine: "opencode", model: "default", conversationID: "c", resumed: false },
  { type: "sessionStarted", engine: "antigravity", model: "gemini-4-carbon", conversationID: "c", resumed: false },
  { type: "sessionStarted", engine: "claude", model: "opus", conversationID: "c", resumed: false, sameRun: true, program: "0123456789abcdef", renews: true },
  { type: "turnStarted", turn: 1, origin: "goalCheck" },
  { type: "userMessage", id: "u", text: "hi", delivery: "queue", attachments: [{ kind: "file", reference: "A.swift" }], fromNodeID: "9B3408F9-9B16-447F-A439-FC2AA8C02D06" },
  { type: "assistantText", turn: 1, messageID: "m", delta: "Found it.", final: true },
  { type: "toolCall", turn: 1, callID: "c1", tool: "Grep", title: 'Search "UsageGate"' },
  { type: "toolResult", callID: "c1", status: "ok", summary: "6 hits", output: "…", durationMs: 400 },
  { type: "hunkStaged", turn: 1, hunkID: "h1", file: "A.swift", header: "@@ -1,1 +1,1 @@", diff: "@@\n-a\n+b", added: 1, removed: 1, autoAccepted: false },
  { type: "hunkResolved", hunkID: "h1", decision: "comment", note: "use 51" },
  { type: "permissionAsked", askID: "p1", kind: "editOutsideWorktree", subject: "/etc/hosts", reason: "r", answerableFromCard: false },
  { type: "permissionAsked", askID: "p2", kind: "shell", subject: "ls", reason: "r", answerableFromCard: true, always: "chat" },
  { type: "permissionResolved", askID: "p1", decision: "alwaysAllow" },
  { type: "permissionForgotten", kind: "mcpTool", subject: "tracker/create_issue" },
  { type: "permissionDecided", kind: "shell", subject: "swift test", decision: "allow", reason: "Runs the tests." },
  { type: "permissionDecided", kind: "shell", subject: "swift test", decision: "allow", reason: "Fine.", by: "provider" },
  { type: "goalCheck", turn: 1, evaluatorModel: "haiku", clauses: [{ text: "a", met: true, evidence: "e" }, { text: "b", met: false }], met: false },
  { type: "turnEnded", turn: 1, filesChanged: 1, added: 2, removed: 1, summary: "s" },
  { type: "turnEnded", turn: 2, filesChanged: 0, added: 0, removed: 0, stopped: true, cut: true },
  { type: "usage", inputTokens: 10, outputTokens: 5, costUSD: 0.01, premiumRequests: 1, contextUsed: 0.42, contextNeeds: 466667 },
  { type: "usage", inputTokens: 10, outputTokens: 5, contextUsed: 0.42, planLeft: planLeft("- **Gemini Models**\n  - Weekly Limit Remaining: 99% (resets 2027-01-04 13:18 PST)\n")! },
  { type: "planProposed", planID: "p", title: "t", steps: [{ id: "1", text: "x", files: [], editedByHuman: false }] },
  { type: "planProposed", planID: "p2", title: "t", steps: [], version: 2, changes: ["step 1 uses SQLite"] },
  { type: "planResolved", planID: "p", mode: "composite", steps: 4, loops: 3, nodeID: "9B3408F9-9B16-447F-A439-FC2AA8C02D06" },
  { type: "thinking", turn: 1, thinkingID: "t1", delta: "Let me see.", final: true, durationMs: 6000 },
  { type: "checklist", turn: 1, listID: "l1", items: [{ id: "1", text: "Add a type", status: "current" }] },
  { type: "helper", turn: 1, helperID: "a1", title: "Look", line: "Reading A.swift", status: "running", durationMs: 40 },
  { type: "helperText", helperID: "a1", text: "Found three." },
  { type: "questionAsked", turn: 1, askID: "q1-1", questions: [{ id: "1", text: "Which key?", multiple: false, options: [{ label: "A", detail: "d" }, { label: "B" }] }] },
  { type: "questionResolved", askID: "q1-1", answers: [{ questionID: "1", choices: ["A"] }], stopped: true },
  { type: "conflictAsked", turn: 1, askID: "c1-1", file: "A.swift", other: "main", otherLines: { first: 28, last: 29 }, ownLines: { first: 34, last: 34 } },
  { type: "conflictResolved", askID: "c1-1", decision: "wait" },
  { type: "queueChanged", items: [{ id: "u", text: "hi", attachments: [], held: true }] },
  { type: "options", model: "opus", mode: "plan", effort: "high", efforts: ["low", "medium", "high"], commands: ["setMode"] },
  { type: "options", mode: "work", effort: "high", efforts: ["low", "medium", "high"], level: "max", levels: ["low", "medium", "high", "xhigh", "max"], pickedLevel: "max", contextSizes: [200000, 936000], pickedContext: "long", commands: [] },
  { type: "mailDraft", draftID: "d", toNodeID: "9B3408F9-9B16-447F-A439-FC2AA8C02D06", text: "402" },
  { type: "mailSent", messageID: "d", toNodeID: "9B3408F9-9B16-447F-A439-FC2AA8C02D06", to: "Pricing", inReplyTo: "u", text: "402", isUnconfirmed: true },
  { type: "compacted", fromTurn: 1, throughTurn: 9 },
  { type: "rewound", fromTurn: 2, throughTurn: 4 },
  { type: "activity", line: "Running swift test · turn 4" },
  { type: "failure", kind: "spendCap", message: "m" },
  { type: "failure", kind: "engineUnavailable", message: "m" },
  { type: "failure", kind: "engineError", message: "m", usedUp: true, until: "2026-12-28T17:25:00Z" },
];

test.skipIf(!swiftc)(
  "the app's NodProtocol.swift decodes every event the runtime writes, and the runtime parses every command the app sends",
  () => {
    const dir = mkdtempSync(join(tmpdir(), "nod-contract-"));
    const log = new EventLog(join(dir, "events.jsonl"));
    for (const event of everyEvent) log.append(event);
    const binary = join(dir, "contract");
    const build = Bun.spawnSync([swiftc!, "-O", "-module-name", "Contract", ...protocolSwift, join(import.meta.dir, "swift", "main.swift"), "-o", binary]);
    expect(build.stderr.toString()).not.toContain("error:");
    expect(build.exitCode).toBe(0);
    const run = Bun.spawnSync([binary, log.path]);
    const out = run.stdout.toString().trim().split("\n");
    expect(out.filter((l) => !l.startsWith("OK") && !l.startsWith("CMD"))).toEqual([]);
    expect(out.filter((l) => l.startsWith("OK")).length).toBe(everyEvent.length);
    expect(run.exitCode).toBe(0);
    const commands = out.filter((l) => l.startsWith("CMD ")).map((l) => parseCommand(l.slice(4)));
    expect(commands.map((c) => c.type)).toEqual([
      "send", "stop", "resolveHunk", "resolvePermission", "runPlan", "fork", "sendDraft", "compact", "setModel", "markGoalDone",
      "checkGoal", "answerQuestion", "resolveConflict", "stopHelpers", "setMode", "setEffort", "setContext",
      "holdQueued", "editQueued", "removeQueued", "sendQueuedNow", "editMessage", "undoEdits",
      "stopCommand", "startFresh", "runPlan", "forgetPermission", "send", "send", "renew",
    ]);
    // Only a heartbeat may name its origin from outside.
    expect(commands[27]).toEqual({ type: "send", text: "beat", delivery: "queue", attachments: [], origin: "timer" });
    expect(commands[28]).toEqual({ type: "send", text: "not a beat", delivery: "queue", attachments: [] });
    expect(commands[0]).not.toHaveProperty("origin");
    expect(commands[21]).toMatchObject({ type: "editMessage", turn: 3, text: "better", attachments: [{ reference: "A.swift" }] });
    expect(commands[22]).toEqual({ type: "undoEdits", turn: 3 });
    expect(commands[23]).toEqual({ type: "stopCommand", callID: "c1" });
    expect(commands[11]).toEqual({ type: "answerQuestion", askID: "q1", answers: [{ questionID: "1", choices: ["A", "B"] }] });
    expect(commands[18]).toEqual({ type: "editQueued", id: "u", text: "hello", attachments: [{ kind: "file", reference: "A.swift", label: undefined }] });
    expect(commands[25]).toMatchObject({ mode: "composite", loops: 3, nodeID: "9B3408F9-9B16-447F-A439-FC2AA8C02D06" });
    expect(commands[26]).toEqual({ type: "forgetPermission", kind: "shell", subject: "a \"b\"\nc" });
    expect(commands[0]).toMatchObject({ delivery: "steer", attachments: [{ kind: "loopTranscript", reference: "A1", label: "Pricing" }] });
    expect(commands[4]).toMatchObject({ steps: [{ files: ["A.swift"], size: "small", editedByHuman: true }] });
  },
  180_000,
);
