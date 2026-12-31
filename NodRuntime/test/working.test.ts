import { describe, expect, test } from "bun:test";
import { mkdirSync, mkdtempSync, readFileSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { Checklist } from "../src/checklist";
import { changedLines, EditClaims } from "../src/editClaims";
import type { Authorization, QuestionReply } from "../src/engine";
import { EventLog } from "../src/eventLog";
import { createGraphcodeTools, type ProposedPlan } from "../src/mcp";
import { claudeGraphcodeTools } from "../src/mcpServers";
import { PermissionGate } from "../src/permissions";
import { PresenceReporter } from "../src/presence";
import { parseCommand, type NodAttachment, type NodEvent, type NodEventRecord } from "../src/protocol";
import { NodRuntime, type RuntimeOptions } from "../src/runtime";
import { defaultSettings } from "../src/settings";
import { FakeEngine, tick, until, type TurnScript } from "./fakeEngine";

type Of<T extends NodEvent["type"]> = Extract<NodEventRecord, { type: T }>;

function chat(engine: FakeEngine, options: Partial<RuntimeOptions> & { root?: string; name?: string } = {}) {
  const root = options.root ?? mkdtempSync(join(tmpdir(), "nod-work-"));
  const cwd = join(root, "project");
  const stateDir = join(root, "nod", options.name ?? "main");
  mkdirSync(cwd, { recursive: true });
  mkdirSync(stateDir, { recursive: true });
  const log = new EventLog(join(stateDir, "events.jsonl"));
  const records: NodEventRecord[] = [];
  log.onRecord((r) => records.push(r));
  const labels: string[] = [];
  const presence = new PresenceReporter("graphcode-node-1", async (args) => void labels.push(...args), join(root, "support"));
  const runtime = new NodRuntime({
    nodeID: "node-1",
    cwd,
    stateDir,
    loopType: "main",
    settings: { ...defaultSettings },
    engine,
    log,
    presence,
    claimPollMs: 5,
    ...options,
  });
  const all = <T extends NodEvent["type"]>(type: T) => records.filter((r): r is Of<T> => r.type === type);
  return { runtime, records, all, labels, presence, cwd, root, stateDir };
}

const propose = async (engine: FakeEngine, plan: Record<string, unknown>) => {
  const tool = engine.started!.mcp!.graphcode.find((t) => t.name === "propose_plan")!;
  return tool.handler(plan);
};

describe("questions", () => {
  const questions = [
    { id: "1", text: "Which key?", multiple: false, options: [{ label: "A" }, { label: "B" }] },
    { id: "2", text: "Where?", multiple: true, options: [{ label: "Web" }, { label: "Mac" }] },
  ];

  test("wait for the person, and their answers reach the agent", async () => {
    let reply: QuestionReply | undefined;
    const engine = new FakeEngine([async (cb) => ((reply = await cb.askQuestions(questions)), { lastMessage: "" })]);
    const { runtime, all, labels, presence } = chat(engine);
    await runtime.start("go");
    await until(() => all("questionAsked").length === 1);
    await presence.flush();
    expect(labels).toContain("presence=awaitingInput");
    const { askID } = all("questionAsked")[0]!;
    const answers = [{ questionID: "1", choices: ["B"] }, { questionID: "2", choices: ["Web", "Mac"] }];
    await runtime.handle({ type: "answerQuestion", askID, answers });
    await runtime.whenIdle();
    expect(reply).toEqual({ answers });
    expect(all("questionResolved")[0]).toMatchObject({ askID, answers });
    expect(runtime.handle({ type: "answerQuestion", askID, answers })).rejects.toThrow("nothing is asked");
  });

  const open = async (delivery: "steer" | "queue", text: string, attachments: NodAttachment[] = [], origin?: "timer") => {
    let reply: QuestionReply | undefined;
    const steers: (string | undefined)[] = [];
    const engine = new FakeEngine([async (cb) => ((reply = await cb.askQuestions(questions)), steers.push(cb.takeSteer()), { lastMessage: "" })]);
    const c = chat(engine);
    await c.runtime.start("go");
    await until(() => c.all("questionAsked").length === 1);
    c.runtime.send(text, delivery, attachments, origin);
    await Bun.sleep(20);
    return { ...c, engine, steers, askID: c.all("questionAsked")[0]!.askID, reply: () => reply };
  };
  const inWords = (words: string) => questions.map(({ id }) => ({ questionID: id, choices: [words] }));

  test("a message the person sends is the answer to all of them, once", async () => {
    const c = await open("steer", "neither, use C");
    await c.runtime.whenIdle();
    expect(c.reply()).toEqual({ answers: inWords("neither, use C") });
    expect(c.all("questionResolved")).toMatchObject([{ askID: c.askID, answers: inWords("neither, use C"), inChat: true }]);
    expect([c.steers, c.engine.turns]).toEqual([[undefined], ["go"]]);
    const order = c.records.map(({ type }) => type).filter((type) => /userMessage|questionResolved/.test(type));
    expect(order.slice(-2)).toEqual(["userMessage", "questionResolved"]);
  });

  test("a picture goes along with the answer", async () => {
    const c = await open("steer", "", [{ kind: "image", reference: "/x/shot.png" }]);
    expect(c.reply()).toEqual({ answers: inWords("Attached image: /x/shot.png") });
  });

  test.each([["a message put into the queue", "queue", "later", undefined], ["mail", "steer", "[graphcode] hello", undefined], ["a heartbeat", "steer", "tick", "timer"]] as const)("%s answers nothing", async (_, delivery, text, origin) => {
    const c = await open(delivery, text, [], origin);
    expect([c.reply(), c.all("questionResolved")]).toEqual([undefined, []]);
    await c.runtime.handle({ type: "answerQuestion", askID: c.askID, answers: [{ questionID: "1", choices: ["A"] }] });
    await c.runtime.whenIdle();
    expect(c.reply()).toEqual({ answers: [{ questionID: "1", choices: ["A"] }] });
    const reached = [...c.steers, ...c.engine.turns.slice(1)].filter((words) => words?.includes(text));
    expect(reached).toHaveLength(1);
  });

  test("a pick right after the message is not lost, and a message right after the pick is not either", async () => {
    let finish = () => {};
    const heard: (string | undefined)[] = [];
    const replies: QuestionReply[] = [];
    const engine = new FakeEngine([
      async (cb) => {
        for (let n = 0; n < 2; n++) replies.push(await cb.askQuestions(questions));
        await new Promise<void>((resolve) => (finish = resolve));
        heard.push(cb.takeSteer());
        return { lastMessage: "" };
      },
    ]);
    const { runtime, all } = chat(engine);
    await runtime.start("go");
    await until(() => all("questionAsked").length === 1);
    runtime.send("use C", "steer");
    const pick = [{ questionID: "1", choices: ["B"] }];
    await runtime.handle({ type: "answerQuestion", askID: all("questionAsked")[0]!.askID, answers: pick });
    await until(() => all("questionAsked").length === 2);
    await runtime.handle({ type: "answerQuestion", askID: all("questionAsked")[1]!.askID, answers: pick });
    runtime.send("and tabs", "steer");
    await until(() => replies.length === 2);
    await Bun.sleep(10);
    finish();
    await runtime.whenIdle();
    expect(replies).toEqual([{ answers: inWords("use C") }, { answers: pick }]);
    expect(heard[0]).toContain("“Which key?” B");
    expect(heard[0]).toContain("and tabs");
  });

  test("a turn that is cut after the answer is told of it", async () => {
    const engine = new FakeEngine([async (cb) => (await cb.askQuestions(questions), new Promise(() => {}))]);
    const { runtime, all, stateDir } = chat(engine);
    await runtime.start("go");
    await until(() => all("questionAsked").length === 1);
    runtime.send("use C", "steer");
    expect(JSON.parse(readFileSync(join(stateDir, "conversation.json"), "utf8")).waiting.current.heard).toBe("The human answered your question in the chat: use C");
  });

  test.each([["yes, run it", "steer", true], ["[graphcode] yes, run it", "steer", false], ["yes, run it", "queue", false]] as const)("%s, sent with %s while a step waits for a yes, allows nothing", async (text, delivery, isPersons) => {
    let answer: unknown;
    let steer: string | undefined;
    const engine = new FakeEngine([async (cb) => ((answer = await cb.authorize({ intent: { kind: "shell", command: "make" } })), (steer = cb.takeSteer()), { lastMessage: "" })]);
    const { runtime, all } = chat(engine);
    await runtime.start("go");
    await until(() => all("permissionAsked").length === 1);
    const { askID } = all("permissionAsked")[0]!;
    runtime.send(text, delivery);
    await Bun.sleep(20);
    if (!isPersons) {
      expect([answer, all("permissionResolved")]).toEqual([undefined, []]);
      await runtime.handle({ type: "resolvePermission", askID, decision: "deny" });
      return;
    }
    await runtime.whenIdle();
    expect(answer).toMatchObject({ allow: false, message: expect.stringContaining("wrote a message instead") });
    expect(all("permissionResolved")).toMatchObject([{ askID, decision: "deny", inChat: true }]);
    expect(steer).toBe("The human steered while you worked: yes, run it");
    expect(runtime.handle({ type: "resolvePermission", askID, decision: "alwaysAllow" })).rejects.toThrow("Your message came first");
  });

  test("the person is still waited for when only one of two cards is answered", async () => {
    const { runtime, all, labels, presence } = chat(new FakeEngine([async (cb) => {
      const answer = cb.askQuestions(questions);
      await cb.authorize({ intent: { kind: "shell", command: "make" } });
      await answer;
      return { lastMessage: "" };
    }]));
    await runtime.start("go");
    await until(() => all("permissionAsked").length === 1);
    await runtime.handle({ type: "resolvePermission", askID: all("permissionAsked")[0]!.askID, decision: "deny" });
    await presence.flush();
    expect(labels.filter((label) => label.startsWith("presence=")).at(-1)).toBe("presence=awaitingInput");
    await runtime.stop();
  });

  test.each(["askQuestions", "authorize"] as const)("a message that was sent before the card was on screen is an ordinary one: %s", async (kind) => {
    let answer: unknown;
    const steers: (string | undefined)[] = [];
    const ask: TurnScript = async (cb) => {
      answer = await (kind === "askQuestions" ? cb.askQuestions(questions) : cb.authorize({ intent: { kind: "shell", command: "make" } }));
      steers.push(cb.takeSteer());
      return { lastMessage: "" };
    };
    const { runtime, all } = chat(new FakeEngine([ask, ask]));
    const [asked, resolved] = kind === "askQuestions" ? (["questionAsked", "questionResolved"] as const) : (["permissionAsked", "permissionResolved"] as const);
    await runtime.start("go");
    await until(() => all(asked).length === 1);
    await runtime.handle(parseCommand(JSON.stringify({ type: "send", text: "and tabs", delivery: "steer", openCards: [] })));
    await runtime.handle(parseCommand(JSON.stringify({ type: "send", text: "not yours", delivery: "steer", openCards: ["other"] })));
    await Bun.sleep(20);
    expect([answer, all(resolved)]).toEqual([undefined, []]);
    const { askID } = all(asked)[0]!;
    if (kind === "askQuestions") await runtime.handle({ type: "answerQuestion", askID, answers: [{ questionID: "1", choices: ["A"] }] });
    else await runtime.handle({ type: "resolvePermission", askID, decision: "allowOnce" });
    await runtime.whenIdle();
    expect(steers).toEqual(["The human steered while you worked: and tabs\n\nnot yours"]);

    runtime.send("again", "steer");
    await until(() => all(asked).length === 2);
    await runtime.handle(parseCommand(JSON.stringify({ type: "send", text: "yes", delivery: "steer", openCards: [all(asked)[1]!.askID] })));
    await runtime.whenIdle();
    expect(all(resolved)).toMatchObject([{ askID }, { askID: all(asked)[1]!.askID, inChat: true }]);
  });

  test("of two cards a message closes the one that was on screen", async () => {
    const answers: unknown[] = [];
    const { runtime, all, labels, presence } = chat(new FakeEngine([async (cb) => {
      const shell = (command: string) => cb.authorize({ intent: { kind: "shell", command } }).then((answer) => answers.push(answer));
      await Promise.all([shell("make"), shell("make test")]);
      return { lastMessage: "" };
    }]));
    await runtime.start("go");
    await until(() => all("permissionAsked").length === 2);
    const [first, second] = all("permissionAsked");
    await runtime.handle(parseCommand(JSON.stringify({ type: "send", text: "no", delivery: "steer", openCards: [first!.askID] })));
    await Bun.sleep(20);
    expect(all("permissionResolved")).toMatchObject([{ askID: first!.askID, inChat: true }]);
    await presence.flush();
    expect(labels.filter((label) => label.startsWith("presence=")).at(-1)).toBe("presence=awaitingInput");
    await runtime.handle({ type: "resolvePermission", askID: second!.askID, decision: "deny" });
    await runtime.whenIdle();
    expect(answers).toHaveLength(2);
  });

  test("a message in the queue that is sent now answers only what was on screen", async () => {
    const { runtime, all } = chat(new FakeEngine([async (cb) => (await cb.askQuestions(questions), { lastMessage: "" })]));
    await runtime.start("go");
    await until(() => all("questionAsked").length === 1);
    for (const text of ["one", "two"]) runtime.send(text, "queue");
    const [one, two] = all("userMessage").slice(-2);
    await runtime.handle(parseCommand(JSON.stringify({ type: "sendQueuedNow", id: one!.id, openCards: [] })));
    await Bun.sleep(20);
    expect(all("questionResolved")).toEqual([]);
    await runtime.handle(parseCommand(JSON.stringify({ type: "sendQueuedNow", id: two!.id })));
    await runtime.whenIdle();
    expect(all("questionResolved")).toMatchObject([{ answers: inWords("two"), inChat: true }]);
  });

  test("a message to an open plan says that the plan is not approved, and mail does not", async () => {
    const steps = [{ text: "one", files: ["a"] }];
    const engine = new FakeEngine([]);
    engine.queueTurn(async () => (await propose(engine, { title: "T", steps }), { lastMessage: "" }));
    const { runtime, all } = chat(engine);
    await runtime.start("go");
    await runtime.whenIdle();
    runtime.send("make it smaller", "steer");
    await runtime.whenIdle();
    expect(engine.turns[1]).toMatch(/did not approve it[^]*do not begin the plan's work[^]*make it smaller$/);
    expect(all("planResolved")).toEqual([]);
    runtime.send("and now?", "steer");
    await runtime.whenIdle();
    expect(engine.turns[2]).toBe("and now?");
  });

  test("left to Nod, stopped, or asked with nobody there", async () => {
    const replies: QuestionReply[] = [];
    const ask: TurnScript = async (cb) => {
      replies.push(await cb.askQuestions(questions));
      return { lastMessage: "" };
    };
    const { runtime, all } = chat(new FakeEngine([ask, ask]));
    await runtime.start("go");
    await until(() => all("questionAsked").length === 1);
    await runtime.handle({ type: "answerQuestion", askID: all("questionAsked")[0]!.askID, answers: [] });
    await runtime.whenIdle();
    expect(replies[0]).toMatchObject({ message: expect.stringContaining("left this to you") });
    runtime.send("again", "queue");
    await until(() => all("questionAsked").length === 2);
    await runtime.stop();
    await until(() => replies.length === 2);
    expect(all("questionResolved")[1]).toMatchObject({ answers: [], stopped: true });

    const alone = chat(new FakeEngine([ask]), { unattended: true });
    await alone.runtime.start("go");
    await alone.runtime.whenIdle();
    expect(replies[2]).toMatchObject({ message: expect.stringContaining("Nobody is here") });
    expect(alone.all("questionAsked")).toEqual([]);
    expect(alone.all("questionResolved")).toMatchObject([{ turn: 1, answers: [], unasked: questions }]);
    expect(alone.labels).not.toContain("presence=awaitingInput");
  });
});

describe("plan mode", () => {
  const edit = (path: string) => ({ intent: { kind: "edit" as const, path }, edit: { path, after: "x\n" } });

  test("changes nothing, proposes, and works once the plan is approved", async () => {
    const verdicts: Authorization[] = [];
    const engine = new FakeEngine();
    const { runtime, all, cwd, labels, presence } = chat(engine);
    engine.queueTurn(async (cb) => {
      verdicts.push(await cb.authorize(edit(join(cwd, "A.swift"))));
      verdicts.push(await cb.authorize({ intent: { kind: "shell", command: "swift build" } }));
      verdicts.push(await cb.authorize({ intent: { kind: "shell", command: "ls | head -3" } }));
      verdicts.push(await cb.authorize({ intent: { kind: "mcp", server: "graphcode", tool: "ask" } }));
      cb.toolCall("c1", "mcp__graphcode__propose_plan", {});
      await propose(engine, { title: "Move prices", steps: [{ text: "Add a type", files: ["A.swift"], size: "small" }, { text: "" }, { text: "Run the tests", doneCheck: true }] });
      cb.toolResult("c1", "ok", "done");
      return { lastMessage: "Here is the plan." };
    });
    await runtime.start();
    await runtime.handle({ type: "setMode", mode: "plan" });
    runtime.send("Move the prices", "queue");
    await runtime.whenIdle();
    await presence.flush();
    expect(verdicts.map((v) => v.allow)).toEqual([false, false, true, true]);
    expect(engine.turns[0]).toContain("plan mode");
    expect(engine.turns[0]).toEndWith("Move the prices");
    expect(all("userMessage")[0]!.text).toBe("Move the prices");
    expect(all("toolCall")).toEqual([]);
    const plan = all("planProposed")[0]!;
    expect(plan.steps).toMatchObject([{ id: "1", text: "Add a type", files: ["A.swift"], size: "small" }, { id: "2", doneCheck: true }]);
    expect(plan.version).toBeUndefined();
    expect(labels.at(-2)).toBe("presence=awaitingInput");

    engine.queueTurn(async (cb) => {
      verdicts.push(await cb.authorize(edit(join(cwd, "A.swift"))));
      return { lastMessage: "" };
    });
    await runtime.handle({ type: "runPlan", planID: plan.planID, steps: plan.steps.slice(0, 1), mode: "here" });
    await runtime.whenIdle();
    expect(verdicts.at(-1)).toEqual({ allow: true });
    expect(engine.turns[1]).toContain("1. Add a type [A.swift]");
    expect(engine.turns[1]).not.toContain("plan mode");
    expect(all("planResolved")[0]).toMatchObject({ planID: plan.planID, mode: "here", steps: 1 });
    expect(all("userMessage").length).toBe(1);
    expect(all("options").at(-1)!.mode).toBe("work");
  });

  test("a changed plan is the next version and says what is different", async () => {
    const engine = new FakeEngine();
    const { runtime, all } = chat(engine);
    const steps = [{ text: "One" }];
    engine.queueTurn(async () => (await propose(engine, { title: "T", steps }), { lastMessage: "" }));
    engine.queueTurn(async () => (await propose(engine, { title: "T", steps, changes: ["step 1 is smaller"] }), { lastMessage: "" }));
    engine.queueTurn(async () => (await propose(engine, { title: "Next", steps }), { lastMessage: "" }));
    await runtime.start("a");
    await runtime.whenIdle();
    runtime.send("smaller", "queue");
    await runtime.whenIdle();
    expect(all("planProposed")[1]).toMatchObject({ version: 2, changes: ["step 1 is smaller"] });
    await runtime.handle({ type: "runPlan", planID: all("planProposed")[1]!.planID, steps: [{ id: "1", text: "One", files: [], editedByHuman: false }], mode: "composite", loops: 1 });
    runtime.send("another", "queue");
    await runtime.whenIdle();
    expect(all("planProposed")[2]!.version).toBeUndefined();
  });

  test("does not run on towards a goal, and is not for a loop nobody watches", async () => {
    const engine = new FakeEngine();
    const { runtime, all } = chat(engine, { loopType: "goal", goal: "It builds" });
    await runtime.handle({ type: "setMode", mode: "plan" });
    await runtime.start();
    await runtime.whenIdle();
    expect(all("goalCheck")).toEqual([]);
    const alone = chat(new FakeEngine(), { unattended: true });
    await alone.runtime.start();
    expect(alone.runtime.handle({ type: "setMode", mode: "plan" })).rejects.toThrow("nobody");
    expect(alone.all("options")[0]!.commands).not.toContain("setMode");
  });

  test("the plan tool reaches the Claude engine with its steps as a list", async () => {
    let got: ProposedPlan | undefined;
    const tools = createGraphcodeTools({
      nodeID: "n", projectPath: "", daemon: {} as never, messagesOtherLoops: () => "never", emit: () => {},
      propose: (plan) => (got = plan),
    });
    const tool = claudeGraphcodeTools(tools).find((t) => t.name === "propose_plan")!;
    const { z } = await import("zod");
    const args = z.object(tool.inputSchema as never).parse({ title: "T", steps: [{ text: "One", files: ["a"], size: "large" }] });
    await tool.handler(args as never, {});
    expect(got).toEqual({ title: "T", changes: [], steps: [{ text: "One", files: ["a"], size: "large", doneCheck: false }] });
    expect(() => z.object(tool.inputSchema as never).parse({ title: "T", steps: "One" })).toThrow();
    const empty = await tool.handler({ title: "T", steps: [] } as never, {});
    expect(empty.isError).toBe(true);
  });

  test("the gate refuses what changes something and asks nobody", async () => {
    const log = new EventLog(join(mkdtempSync(join(tmpdir(), "nod-gate-")), "events.jsonl"));
    const gate = new PermissionGate({ settings: () => ({ ...defaultSettings, shell: "always" }), worktree: "/tmp/w", unattended: false, log, planning: () => true });
    for (const command of ["rm -rf x", "git commit -m x", "ls > a", "cat a; touch b", "find . -delete"]) {
      expect((await gate.check({ kind: "shell", command })).verdict).toBe("deny");
    }
    expect((await gate.check({ kind: "shell", command: "rg foo | head" })).verdict).toBe("allow");
    expect((await gate.check({ kind: "messageLoop", subject: "x" })).verdict).toBe("allow");
    for (const tool of ["ask", "handoff"]) expect((await gate.check({ kind: "mcp", server: "graphcode", tool })).verdict).toBe("allow");
    expect((await gate.check({ kind: "mcp", server: "graphcode", tool: "siblings" })).verdict).toBe("allow");
    expect(gate.openAsks).toBe(0);
  });
});

describe("two chats, one file", () => {
  const change = (path: string, after: string) => ({ intent: { kind: "edit" as const, path }, edit: { path, after } });

  /** The main chat has `a.txt` in a turn that ends when `finish` is called. */
  async function mainAtWork() {
    const engine = new FakeEngine();
    const main = chat(engine);
    const file = join(main.cwd, "a.txt");
    writeFileSync(file, "1\n2\n3\n4\n5\n");
    let finish = () => {};
    engine.queueTurn(async (cb) => {
      await cb.authorize(change(file, "1\nTWO\n3\n4\n5\n"));
      await new Promise<void>((resolve) => (finish = resolve));
      return { lastMessage: "" };
    });
    await main.runtime.start("go");
    await until(() => main.all("hunkStaged").length === 1);
    const sideEngine = new FakeEngine();
    const side = chat(sideEngine, { root: main.root, name: "side", sideChat: { kind: "sideChat", fromNodeID: "node-1", text: "", attachments: [] } });
    const verdicts: Authorization[] = [];
    sideEngine.queueTurn(async (cb) => {
      verdicts.push(await cb.authorize(change(file, "1\n2\n3\n4\nFIVE\n")));
      if (verdicts[0]!.allow) verdicts.push(await cb.authorize(change(file, "1\n2\n3\nFOUR\n5\n")));
      return { lastMessage: "" };
    });
    await side.runtime.start("change it");
    await until(() => side.all("conflictAsked").length === 1);
    return { main, side, verdicts, file, finish: () => finish() };
  }

  test("the second one asks, and says which lines each of them has", async () => {
    const { side, verdicts, main, finish } = await mainAtWork();
    const ask = side.all("conflictAsked")[0]!;
    expect(ask).toMatchObject({ file: "a.txt", other: "main", otherLines: { first: 2, last: 2 }, ownLines: { first: 5, last: 5 } });
    expect(side.all("hunkStaged")).toEqual([]);
    await side.runtime.handle({ type: "resolveConflict", askID: ask.askID, decision: "cancel" });
    await side.runtime.whenIdle();
    expect(verdicts).toEqual([{ allow: false, message: "The human said not to change a.txt here." }]);
    finish();
    await main.runtime.whenIdle();
  });

  test("waiting ends when the other turn does, and a changed file has to be read again", async () => {
    const { side, verdicts, file, main, finish } = await mainAtWork();
    await side.runtime.handle({ type: "resolveConflict", askID: side.all("conflictAsked")[0]!.askID, decision: "wait" });
    await tick(30);
    expect(verdicts).toEqual([]);
    writeFileSync(file, "1\nTWO\n3\n4\n5\n");
    finish();
    await main.runtime.whenIdle();
    await side.runtime.whenIdle();
    expect(verdicts[0]).toMatchObject({ allow: false, message: expect.stringContaining("Read it again") });
  });

  test("allowed once, it is not asked again this turn", async () => {
    const { side, verdicts, main, finish } = await mainAtWork();
    await side.runtime.handle({ type: "resolveConflict", askID: side.all("conflictAsked")[0]!.askID, decision: "change" });
    await side.runtime.whenIdle();
    expect(verdicts).toEqual([{ allow: true }, { allow: true }]);
    expect(side.all("conflictAsked").length).toBe(1);
    finish();
    await main.runtime.whenIdle();
  });

  test("a stop ends the question and the wait", async () => {
    const { side, verdicts, main, finish } = await mainAtWork();
    await side.runtime.handle({ type: "resolveConflict", askID: side.all("conflictAsked")[0]!.askID, decision: "wait" });
    await side.runtime.stop();
    await until(() => verdicts.length === 1);
    expect(verdicts[0]!.allow).toBe(false);
    finish();
    await main.runtime.whenIdle();
  });

  /** Two loops: each changes a file of its own, then wants the other's. */
  async function crossed(one: Partial<RuntimeOptions>, two: Partial<RuntimeOptions>) {
    const root = mkdtempSync(join(tmpdir(), "nod-crossed-"));
    const engines = [new FakeEngine(), new FakeEngine()];
    const loops = [one, two].map((options, i) => chat(engines[i]!, { root, name: `loop-${i}`, nodeID: `node-${i}`, claimWaitMs: 40, ...options }));
    const files = ["a.txt", "b.txt"].map((name) => join(root, "project", name));
    for (const file of files) writeFileSync(file, "1\n");
    const verdicts: Authorization[][] = [[], []];
    let ready = 0;
    engines.forEach((engine, i) =>
      engine.queueTurn(async (cb) => {
        verdicts[i]!.push(await cb.authorize(change(files[i]!, `${i}\n`)));
        ready += 1;
        await until(() => ready === 2);
        verdicts[i]!.push(await cb.authorize(change(files[1 - i]!, `${i}\n`)));
        return { lastMessage: "" };
      }),
    );
    await Promise.all(loops.map((loop) => loop.runtime.start("go")));
    return { loops, verdicts };
  }

  const refusal = /^Another loop is changing [ab]\.txt\. Do other work first/;

  test.each([
    ["timed loops", { unattended: true }],
    ["loops in Auto", {}],
  ])("%s that each hold what the other wants both go on", async (_, options) => {
    const { loops, verdicts } = await crossed(options, options);
    await Promise.all(loops.map((loop) => loop.runtime.whenIdle()));
    for (const [own] of verdicts) expect(own).toEqual({ allow: true });
    expect(verdicts.some(([, others]) => !others!.allow && refusal.test(others!.message))).toBe(true);
    for (const loop of loops) expect(loop.all("conflictAsked")).toEqual([]);
  });

  test("outside Auto another loop's file is still asked about", async () => {
    const settings = { ...defaultSettings, editsInWorktree: "reviewHunks" as const };
    const main = await mainAtWork();
    const engine = new FakeEngine([async (cb) => (await cb.authorize(change(main.file, "x\n")), { lastMessage: "" })]);
    const loop = chat(engine, { root: main.main.root, name: "other", nodeID: "node-2", settings });
    await loop.runtime.start("go");
    await until(() => loop.all("conflictAsked").length === 1);
    expect(loop.all("conflictAsked")[0]).toMatchObject({ other: "loop" });
    await loop.runtime.handle({ type: "resolveConflict", askID: loop.all("conflictAsked")[0]!.askID, decision: "cancel" });
    await loop.runtime.whenIdle();
    await main.side.runtime.stop();
    main.finish();
    await main.main.runtime.whenIdle();
  });

  test("a claim of a process that is gone, or of this chat, holds nobody up", () => {
    const root = mkdtempSync(join(tmpdir(), "nod-claims-"));
    const one = new EditClaims(join(root, "one"), root, "n", false);
    const two = new EditClaims(join(root, "two"), root, "n", true);
    const file = join(root, "a.txt");
    expect(one.take(file, { first: 1, last: 2 })).toBeUndefined();
    expect(one.take(file, { first: 7, last: 7 })).toBeUndefined();
    expect(two.take(file)).toMatchObject({ chat: "one", isSide: false, lines: { first: 1, last: 7 } });
    expect(two.take(join(root, "b.txt"))).toBeUndefined();
    const path = (one as unknown as { path(file: string): string }).path(file);
    writeFileSync(path, readFileSync(path, "utf8").replace(`"pid":${process.pid}`, '"pid":99999999'));
    expect(two.take(file)).toBeUndefined();
    expect(one.holder(file)?.chat).toBe("two");
    two.release();
    expect(one.holder(file)).toBeUndefined();
  });

  test("the lines an edit touches", () => {
    expect(changedLines("a\nb\nc\n", "a\nB\nc\n")).toEqual({ first: 2, last: 2 });
    expect(changedLines("a\nb\n", "a\nx\nb\n")).toEqual({ first: 2, last: 2 });
    expect(changedLines("", "a\n")).toEqual({ first: 1, last: 1 });
    expect(changedLines("a\n", "a\n")).toBeUndefined();
  });
});

describe("the queue", () => {
  test("a message being changed keeps its place and does not start", async () => {
    let finish = () => {};
    const engine = new FakeEngine([async () => (await new Promise<void>((r) => (finish = r)), { lastMessage: "" })]);
    const { runtime, all } = chat(engine);
    await runtime.start("first");
    await until(() => runtime.isBusy);
    for (const text of ["two", "three", "four"]) runtime.send(text, "queue");
    const ids = all("userMessage").map((m) => m.id);
    await runtime.handle({ type: "holdQueued", id: ids[1]! });
    expect(all("queueChanged").at(-1)!.items.map((i) => [i.text, i.held])).toEqual([["two", true], ["three", false], ["four", false]]);
    await runtime.handle({ type: "removeQueued", id: ids[2]! });
    finish();
    await until(() => all("turnEnded").length === 1);
    await tick(20);
    expect(engine.turns).toEqual(["first"]);
    await runtime.handle({ type: "editQueued", id: ids[1]!, text: "two, better", attachments: [] });
    await runtime.whenIdle();
    expect(engine.turns).toEqual(["first", "two, better", "four"]);
    expect(runtime.handle({ type: "holdQueued", id: ids[3]! })).rejects.toThrow("already gone");
  });

  test("one sent now joins the running turn, and a stop leaves the queue, whose next one goes out", async () => {
    let finish = () => {};
    let steer: string | undefined;
    const engine = new FakeEngine([
      async (cb) => (await new Promise<void>((r) => (finish = r)), (steer = cb.takeSteer()), { lastMessage: "" }),
      async () => (await new Promise<void>(() => {}), { lastMessage: "" }),
      async () => (await new Promise<void>(() => {}), { lastMessage: "" }),
    ]);
    const { runtime, all } = chat(engine);
    await runtime.start("first");
    await until(() => runtime.isBusy);
    runtime.send("two", "queue");
    runtime.send("three", "queue");
    await runtime.handle({ type: "sendQueuedNow", id: all("userMessage")[1]!.id });
    expect(all("userMessage").at(-1)).toMatchObject({ text: "two", delivery: "steer" });
    finish();
    await until(() => all("turnStarted").length === 2);
    expect(steer).toContain("two");
    runtime.send("four", "queue");
    runtime.send("five", "queue");
    await runtime.stop();
    await until(() => all("turnStarted").length === 3);
    expect(engine.turns).toEqual(["first", "three", "four"]);
    expect((runtime as any).queue.map(({ text }: { text: string }) => text)).toEqual(["five"]);
  });
});

describe("what the chat shows of the work", () => {
  test("a checklist from Claude's task tools, updated in place, and never as steps", async () => {
    const engine = new FakeEngine([
      async (cb) => {
        cb.toolCall("a", "TaskCreate", { subject: "Add a type", description: "d" });
        cb.toolResult("a", "ok", "s", "Task #1 created successfully: Add a type");
        cb.toolCall("b", "TaskCreate", { subject: "Use it", description: "d" });
        cb.toolResult("b", "ok", "s", "Task #2 created successfully: Use it");
        cb.toolCall("c", "TaskUpdate", { taskId: "1", status: "in_progress" });
        cb.toolResult("c", "ok", "s", "Updated task #1 status");
        cb.toolCall("d", "TaskUpdate", { taskId: "1", status: "completed" });
        cb.toolResult("d", "error", "no");
        cb.toolCall("e", "TaskList", {});
        cb.toolResult("e", "ok", "s");
        return { lastMessage: "" };
      },
    ]);
    const { runtime, all } = chat(engine);
    await runtime.start("go");
    await runtime.whenIdle();
    expect(all("toolCall")).toEqual([]);
    expect(all("checklist").length).toBe(3);
    expect(all("checklist").at(-1)).toMatchObject({ listID: "l1", items: [{ id: "1", text: "Add a type", status: "current" }, { id: "2", text: "Use it", status: "open" }] });
  });

  test("a finished list is left alone by the next turn's tasks", () => {
    const list = new Checklist();
    const add = (id: string, turn: number) => (list.call(id, "TaskCreate", { subject: id }), list.result(id, true, `Task #${id} created`, turn));
    const done = (id: string, turn: number) => (list.call(id, "TaskUpdate", { taskId: id, status: "completed" }), list.result(id, true, "", turn));
    add("1", 1);
    done("1", 1);
    expect(add("2", 1)?.length).toBe(2);
    expect(list.listID).toBe("l1");
    done("2", 1);
    expect(add("3", 2)).toEqual([{ id: "3", text: "3", status: "open" }]);
    expect(list.listID).toBe("l2");
  });

  test("Copilot's check boxes", () => {
    const list = new Checklist();
    list.call("a", "update_todo", { todos: "- [x] One\n- [ ] Two\n- [ ] Three" });
    expect(list.result("a", true, "", 1)?.map((i) => i.status)).toEqual(["done", "current", "open"]);
  });

  test("thinking says how long it took, and helpers only what changed", async () => {
    const engine = new FakeEngine([
      async (cb) => {
        cb.thinking("t1", "", false);
        await tick(15);
        cb.thinking("t1", "Hm.", false);
        cb.thinking("t1", "", true);
        cb.toolCall("c", "Agent", { description: "Look" });
        cb.helper({ id: "a", title: "Look", status: "running" });
        cb.helper({ id: "a", line: "Reading A.swift", status: "running" });
        cb.helper({ id: "a", line: "Reading A.swift", status: "running", durationMs: 9 });
        cb.helperText("a", "Found three.");
        cb.helper({ id: "a", status: "done", durationMs: 70 });
        cb.toolResult("c", "ok", "s");
        return { lastMessage: "" };
      },
    ]);
    const { runtime, all } = chat(engine);
    await runtime.start("go");
    await runtime.whenIdle();
    expect(all("thinking").at(-1)!.durationMs).toBeGreaterThanOrEqual(14);
    expect(all("thinking").map((t) => t.delta).join("")).toBe("Hm.");
    expect(all("toolCall")).toEqual([]);
    expect(all("helper")).toMatchObject([
      { title: "Look", status: "running" },
      { title: "Look", line: "Reading A.swift", status: "running" },
      { title: "Look", line: "Reading A.swift", status: "done", durationMs: 70 },
    ]);
    await runtime.handle({ type: "stopHelpers" });
    expect(engine.helpersStopped).toBe(1);
  });
});

describe("choices of a chat", () => {
  test("model, effort and mode are kept when its process starts again", async () => {
    const engine = new FakeEngine();
    engine.offeredEfforts = ["low", "medium", "high"];
    const first = chat(engine);
    await first.runtime.start();
    await until(() => first.all("options").length === 2);
    expect(first.all("options").at(-1)!.efforts).toEqual(["low", "medium", "high"]);
    await first.runtime.handle({ type: "setEffort", effort: "low" });
    await first.runtime.handle({ type: "setModel", model: "opus" });
    await first.runtime.handle({ type: "setMode", mode: "plan" });
    expect(engine.effort).toBe("low");
    const again = new FakeEngine();
    const second = chat(again, { root: first.root, resume: "conv-1", model: "sonnet" });
    await second.runtime.start();
    expect(again.started).toMatchObject({ model: "opus", effort: "low" });
    expect(second.all("options")[0]).toMatchObject({ mode: "plan", effort: "low" });
    const fresh = new FakeEngine();
    await chat(fresh, { root: first.root, model: "sonnet" }).runtime.start();
    expect(fresh.started).toMatchObject({ model: "sonnet" });
    expect(fresh.started!.effort).toBeUndefined();
  });

  test("the goal is judged again when asked, and work goes on if it does not hold", async () => {
    const met = '{"clauses":[{"index":0,"met":true,"evidence":"built"}]}';
    const engine = new FakeEngine([], [() => met, () => met.replace("true", "false"), () => met]);
    const { runtime, all } = chat(engine, { loopType: "goal", goal: "It builds" });
    await runtime.start();
    await runtime.whenIdle();
    expect(all("goalCheck").length).toBe(1);
    await runtime.handle({ type: "checkGoal" });
    await runtime.whenIdle();
    expect(all("goalCheck").map((c) => c.met)).toEqual([true, false, true]);
    expect(engine.turns.length).toBe(2);
    expect(chat(new FakeEngine()).runtime.handle({ type: "checkGoal" })).rejects.toThrow("no goal");
  });
});
