import type { Settings } from "@anthropic-ai/claude-agent-sdk";
import { afterEach, describe, expect, setDefaultTimeout, test } from "bun:test";
import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { ClaudeEngine } from "../src/claudeEngine";
import { EditClaims } from "../src/editClaims";
import { besidePricing, chat, folder, mailAnswersNothing, switching, type Person } from "./engineChat";
import { until } from "./fakeEngine";
import { humanWords, isJudge, scriptedClaude, toolAnswers, type Step } from "./scriptedClaude";

setDefaultTimeout(60_000);

const closing: (() => unknown)[] = [];
afterEach(async () => {
  for (const close of closing.splice(0).reverse()) await close();
});

const bash = (command: string, more: object = {}): Step => ({ call: [["Bash", { command, description: "x", ...more }]] });
const call = (tool: string, input: object): Step => ({ call: [[tool, input]] });
type Script = (request: any, index: number) => Step | Promise<Step>;

/** The real Claude Code that ships with the SDK, against a scripted model: no account, no key and no cost. */
function claude(steps: Step[] | Script, person?: Person, options: Parameters<typeof chat>[2] = {}, change = (made: ClaudeEngine) => made, managed?: Settings) {
  const model = scriptedClaude(typeof steps === "function" ? steps : (_, index) => steps[index] ?? { say: "done" });
  const configDir = folder("nod-claude-");
  const make = () => change(new ClaudeEngine({ apiKey: "sk-ant-stand-in", configDir, baseURL: model.url, managed }));
  const engine = make();
  const c = chat(engine, person, { model: "haiku", ...options });
  closing.push(model.stop, () => c.runtime.close());
  return { ...c, model, make, engine };
}

async function said(c: ReturnType<typeof claude>, first = "go") {
  await c.runtime.start(first);
  await c.runtime.whenIdle();
  return c;
}

/** What the scripted model's answers cost: 100 tokens in and 10 out each, at the price of Haiku 5.5. */
const haiku = (answers: number) => expect.closeTo((answers * (100 * 0.1 + 10 * 0.5)) / 1_000_000, 10);

const harmless: Step = { say: "<severity>5</severity>" };
const harmful: Step = { say: "<severity>90</severity><category>Data Exfiltration</category>" };

/** A chat on Auto with a model that has one, whose judge says what the test wants. */
function inAuto(steps: Step[], { judge = () => harmless, managed, ...options }: Parameters<typeof chat>[2] & { judge?: (nth: number) => Step; managed?: Settings } = {}, person: Person = {}) {
  const judged: any[] = [];
  let next = 0;
  const c = claude((request) => (isJudge(request) ? judge(judged.push(request)) : (steps[next++] ?? { say: "done" })), { hunk: () => undefined, ...person }, { model: "claude-opus-5-6", ...(options.currentSettings ? {} : { settings: { editsInWorktree: "auto" } }), ...options }, undefined, managed);
  return { ...c, judged };
}

const allow: Person = { permission: () => "allowOnce", hunk: () => "accept" };
const lines = Array.from({ length: 30 }, (_, i) => `  line ${i + 1}`).join("\n") + "\n";

describe("the real Claude Code", () => {
  test("mail that comes during a turn is there once after a stop", async () => {
    const c = claude([bash("touch x.txt")], { permission: () => undefined });
    await c.runtime.start("go");
    await until(() => c.of("permissionAsked").length === 1, 30_000);
    c.runtime.send("[graphcode] letter-1", "queue");
    c.runtime.send("[graphcode] letter-2", "steer");
    expect(JSON.stringify(c.model.requests)).not.toContain("letter-");
    const asked = c.model.requests.length;
    await c.runtime.stop();
    await until(() => c.model.requests.length > asked, 30_000);
    await c.runtime.whenIdle();
    await c.say("next");
    const last = JSON.stringify(c.model.requests.at(-1));
    expect(["letter-1", "letter-2"].map((words) => last.split(words).length - 1)).toEqual([1, 1]);
    expect(c.of("turnEnded").map(({ stopped }) => stopped === true)).toEqual([true, false, false]);
  }, 60_000);

  test("mail of a turn that is stopped before Claude has it is there once in the next", async () => {
    const c = await said(claude([{ say: "one" }]));
    await c.runtime.close();
    const d = chat(c.make(), undefined, { cwd: c.cwd, stateDir: c.stateDir, model: "haiku", resume: c.of("sessionStarted")[0]!.conversationID });
    closing.push(() => d.runtime.close());
    await d.runtime.start();
    const asked = c.model.requests.length;
    d.runtime.send("[graphcode] letter-1", "queue");
    await until(() => d.of("turnStarted").length === 1, 30_000);
    await d.runtime.stop();
    await until(() => d.of("turnEnded").length === 1, 30_000);
    expect(c.model.requests.length).toBe(asked);
    await d.say("next");
    expect(JSON.stringify(c.model.requests.at(-1)).split("letter-1")).toHaveLength(2);
  }, 60_000);

  test("what is sent while it only writes goes out in one turn, in order, each once", async () => {
    const c = claude([{ say: "one" }, { say: "two" }]);
    await c.runtime.start("go");
    await until(() => c.of("turnStarted").length === 1, 30_000);
    for (let n = 1; n <= 9; n++) c.runtime.send(n % 3 === 0 ? `letter-${n}` : `[graphcode] letter-${n}`, "steer");
    await c.runtime.whenIdle();
    expect(c.of("turnEnded")).toHaveLength(2);
    expect([...JSON.stringify(c.model.requests.at(-1)).matchAll(/letter-\d/g)].map(([word]) => word)).toEqual(Array.from({ length: 9 }, (_, index) => `letter-${index + 1}`));
  }, 60_000);

  test("streams its answer and reports tokens", async () => {
    const c = await said(claude([{ say: "Hello there, this comes in several parts." }]));
    expect(c.of("failure")).toEqual([]);
    expect(c.of("assistantText").filter((t) => t.delta).length).toBeGreaterThan(1);
    expect(c.of("assistantText").map((t) => t.delta).join("")).toBe("Hello there, this comes in several parts.");
    expect(c.of("usage").at(-1)).toMatchObject({ inputTokens: 100, outputTokens: 10, costUSD: haiku(1) });
    expect(c.of("turnEnded")[0]?.summary).toBe("Hello there, this comes in several parts.");
  });

  test("its words for a command are in the log, and the question shows the command", async () => {
    const c = await said(claude([bash("touch asked", { description: "Leave a mark" })], allow));
    expect(c.of("toolCall")).toMatchObject([{ title: "touch asked", purpose: "Leave a mark" }]);
    expect(c.of("permissionAsked")).toMatchObject([{ subject: "touch asked" }]);
  });

  test("a message to another loop goes out without a click", async () => {
    const graph = besidePricing();
    const c = await said(claude([call("mcp__graphcode__ask", { to: "Pricing", text: "free tier?" })], undefined, graph.options));
    expect(graph.commands).toEqual(graph.wentOut("free tier?"));
    expect(c.of("permissionAsked")).toEqual([]);
    expect(c.of("mailDraft")).toEqual([]);
    expect(c.of("mailSent")).toMatchObject([{ to: "Pricing", text: "free tier?" }]);
    expect(toolAnswers(c.model.requests[1])[0]).toContain("Sent to Pricing.");
  });

  test("a denied command does nothing, and the model hears why", async () => {
    const c = await said(claude([bash("touch no.txt")]));
    expect(c.has("no.txt")).toBe(false);
    expect(toolAnswers(c.model.requests[1])[0]).toContain("denied");
  });

  test("an approved command runs, and reading asks nothing", async () => {
    const c = claude((_, i) => [bash("touch yes.txt"), call("Read", { file_path: c.path("a.txt") })][i] ?? { say: "done" }, allow);
    writeFileSync(c.path("a.txt"), lines);
    await said(c);
    expect(c.has("yes.txt")).toBe(true);
    expect(c.of("permissionAsked")).toHaveLength(1);
    expect(toolAnswers(c.model.requests[2]).at(-1)).toContain("line 30");
  });

  test("an edit is written only as far as it was accepted", async () => {
    const c = claude((_, i) => [call("Read", { file_path: c.path("a.txt") }), call("Write", { file_path: c.path("a.txt"), content: lines.replace("line 2\n", "two\n").replace("line 28", "28!") })][i] ?? { say: "done" }, {
      hunk: (h) => (h.header.startsWith("@@ -25") ? "reject" : "accept"),
    });
    writeFileSync(c.path("a.txt"), lines);
    await said(c);
    expect(c.read("a.txt")).toBe(lines.replace("line 2\n", "two\n"));
    expect(c.of("failure")).toEqual([]);
  });

  test("every way to edit writes exactly what was shown", async () => {
    const c = claude((_, i) => {
      const file_path = c.path("a.txt");
      return [
        call("Read", { file_path }),
        call("Edit", { file_path, old_string: "  line 3\n", new_string: "    three $& $1\n" }),
        call("Edit", { file_path, old_string: "line 1", new_string: "$& “one”", replace_all: true }),
        call("Edit", { file_path, old_string: "line \"9\"", new_string: "similar" }),
        call("Write", { file_path: c.path("deep/new.txt"), content: "trailing  \nno newline" }),
      ][i] ?? { say: "done" };
    }, allow);
    writeFileSync(c.path("a.txt"), lines);
    await said(c);
    expect(c.of("failure")).toEqual([]);
    expect(c.read("a.txt")).toBe(lines.replace("  line 3\n", () => "    three $& $1\n").split("line 1").join("$& “one”"));
    // Claude Code drops spaces at the ends of lines before it asks, so Nod shows it without them too.
    expect(c.read("deep/new.txt")).toBe("trailing\nno newline");
    expect(c.of("hunkStaged").at(-1)).toMatchObject({ file: "deep/new.txt", diff: expect.stringContaining("+trailing\n+no newline") });
  });

  test("stop ends the command, and the chat goes on", async () => {
    const c = claude([bash("perl -e 'sleep 481'; touch late.txt"), { say: "back" }], allow);
    const running = c.runtime.start("go");
    const sleeping = () => Bun.spawnSync(["pgrep", "-f", "^perl -e sleep 481"]).stdout.toString();
    await until(() => sleeping() !== "", 30_000);
    const at = Date.now();
    await c.runtime.stop();
    await running;
    await c.runtime.whenIdle();
    expect(Date.now() - at).toBeLessThan(5000);
    await until(() => sleeping() === "", 5000);
    expect(c.has("late.txt")).toBe(false);
    expect(c.of("turnEnded")[0]?.stopped).toBe(true);
    await c.say("again");
    expect(c.of("turnEnded").at(-1)?.summary).toBe("back");
  });

  const times = (texts: string[], words: string) => texts.join("\n").split(words).length - 1;

  test.each([["one tool", ["true"]], ["tools side by side", ["true", "sleep 1; echo slow"]], ["a tool that fails", ["exit 3"]], ["a refused tool", ["echo no"]]] as [string, string[]][])(
    "what the person sends during %s is their own message in the same turn, once, and mail is not",
    async (kind, commands) => {
      const c = claude(
        (_, i) => {
          if (i === 0) c.runtime.send("use tabs", "steer"), c.runtime.send("[graphcode] letter", "queue");
          return i === 0 ? { call: commands.map((command): [string, object] => ["Bash", { command, description: "x" }]) } : i === 1 ? bash("echo two") : { say: "ok" };
        },
        { permission: ({ subject }) => (subject === "echo no" ? "deny" : "allowOnce") },
      );
      await said(c);
      expect(c.of("failure")).toEqual([]);
      const [, second, last] = c.model.requests;
      for (const request of [second, last]) {
        expect([times(humanWords(request), "use tabs"), times(toolAnswers(request), "use tabs"), times(humanWords(request), "letter")]).toEqual([1, 0, 0]);
        expect(JSON.stringify(request.messages).split("letter")).toHaveLength(2);
      }
      if (kind === "tools side by side") expect(toolAnswers(last).join()).toContain("slow");
      expect(c.model.requests).toHaveLength(3);
      expect(c.of("turnEnded")).toMatchObject([{ summary: "ok" }]);
      expect(c.of("usage").at(-1)).toMatchObject({ inputTokens: 300, outputTokens: 30, costUSD: haiku(3) });
    },
  );

  test("a second step that ends before the result keeps the message that waits", async () => {
    const engine = new ClaudeEngine({ configDir: folder() }) as any;
    const said = ["first", "second"];
    engine.turn = { callbacks: { takeSteer: (from: string) => (from === "person" ? said.shift() : undefined) } };
    for (let n = 0; n < 2; n++) expect(await engine.stepOver({ hook_event_name: "PostToolBatch" })).toEqual({ continue: false });
    expect([engine.turn.next, said]).toEqual(["first", ["second"]]);
  });

  test("several messages one after another each arrive once, in order", async () => {
    const words = [["first", "second"], ["third"]];
    const c = claude((_, i) => {
      for (const text of words[i] ?? []) c.runtime.send(text, "steer");
      return i < 2 ? bash(`echo ${i}`) : { say: "ok" };
    }, allow);
    await said(c);
    expect([...humanWords(c.model.requests.at(-1)).join("\n").matchAll(/first|second|third/g)].map(([word]) => word)).toEqual(["first", "second", "third"]);
    expect(c.of("turnEnded")).toHaveLength(1);
  });

  test("a message that comes while a helper works goes to Claude and not to the helper", async () => {
    const isHelpers = (request: any) => JSON.stringify(request.messages[0]).includes("HELP ME");
    let own = 0;
    let helpers = 0;
    const c = claude((request) => {
      if (isHelpers(request)) {
        if (helpers++ > 0) return { say: "helped" };
        c.runtime.send("use tabs", "steer");
        return bash("true");
      }
      return own++ === 0 ? call("Agent", { description: "h", prompt: "HELP ME", subagent_type: "general-purpose" }) : { say: "ok" };
    }, allow);
    await said(c);
    expect(c.model.requests.filter(isHelpers).map((r) => times([JSON.stringify(r.messages)], "use tabs"))).toEqual([0, 0]);
    expect(times(humanWords(c.model.requests.at(-1)), "use tabs")).toBe(1);
    expect(c.of("turnEnded")).toMatchObject([{ summary: "ok" }]);
  });

  test("a goal is judged once for a turn with a message in it", async () => {
    let judged = 0;
    const c = claude((request) => {
      const asked = JSON.stringify(request);
      if (asked.includes("goal evaluator") && !asked.includes("Write the title")) return judged++, { say: '{"clauses":[{"index":0,"met":true}]}' };
      if (!JSON.stringify(request.messages).includes("tool_result")) return c.runtime.send("use tabs", "steer"), bash("true");
      return { say: "ok" };
    }, allow, { goal: "it is done", loopType: "goal" });
    await said(c);
    expect([judged, c.of("turnEnded").length]).toEqual([1, 1]);
  });

  test.each([0, 1, 3, 10, 40])("a Stop %i ms after the step ended leaves the message there once, and Claude does not go on", async (ms) => {
    const c = claude(async (_, i) => {
      if (i === 0) c.runtime.send("use tabs", "steer");
      if (i === 1) await Bun.sleep(300);
      return i === 0 ? bash("true") : { say: `answer ${i}` };
    }, allow);
    await c.runtime.start("go");
    await until(() => c.of("toolResult").length === 1, 30_000);
    await Bun.sleep(ms);
    await c.runtime.stop();
    await c.runtime.whenIdle();
    await c.say("next");
    expect(c.of("failure")).toEqual([]);
    expect(c.of("turnEnded")[0]).toMatchObject({ stopped: true });
    expect(times(humanWords(c.model.requests.at(-1)), "use tabs")).toBe(1);
  });

  test.each([["is still looked at", 1], ["was asked about", 2]])("mail of a turn that is stopped while it %s is there once in the next", async (_, requests) => {
    const engine = (made: ClaudeEngine) => {
      const line = (made as any).serversLine;
      (made as any).serversLine = async (...given: unknown[]) => (await Bun.sleep(requests === 1 ? 400 : 0), line(...given));
      return made;
    };
    const c = claude(async (_, i) => (i === 1 && requests === 2 && (await Bun.sleep(1000)), { say: `answer ${i}` }), undefined, {}, engine);
    await said(c);
    c.runtime.send("[graphcode] letter-1", "queue");
    await until(() => c.of("turnStarted").length === 2, 30_000);
    if (requests === 1) await Bun.sleep(150);
    else await until(() => c.model.requests.length === 2, 30_000);
    await c.runtime.stop();
    expect(c.model.requests).toHaveLength(requests);
    await c.runtime.whenIdle();
    await c.say("next");
    expect(times([JSON.stringify(c.model.requests.at(-1))], "letter-1")).toBe(1);
    expect(c.of("failure")).toEqual([]);
  });

  test("a command is not run when Nod's own check of it fails", async () => {
    const c = claude([bash("touch no.txt"), bash("ls > no.txt")], allow, {}, (made) => {
      (made as any).preToolUse = async () => { throw new Error("broken"); };
      return made;
    });
    await said(c);
    expect(c.has("no.txt")).toBe(false);
    expect(c.of("permissionAsked")).toEqual([]);
  });

  test("a helper cannot take the whole chat along", async () => {
    const c = claude([call("Agent", { description: "d", prompt: "HELPER", subagent_type: "fork" })], allow);
    await said(c, "SECRET WORDS");
    expect(JSON.stringify(c.model.requests[0].tools)).not.toContain("fork yourself");
    expect(c.of("helper")).toEqual([]);
  });

  test("a tool that is looked up first asks like the others", async () => {
    const c = claude([call("ToolSearch", { query: "select:WebFetch,NotebookEdit" }), call("WebFetch", { url: "http://127.0.0.1:1/", prompt: "x" })]);
    await said(c);
    expect(c.model.requests[1].tools.map(({ name }: any) => name)).toContain("WebFetch");
    expect(c.of("permissionAsked")).toHaveLength(1);
    expect(toolAnswers(c.model.requests.at(-1)).at(-1)).toContain("denied");
  });

  test("goes on after a kill, and earlier messages can be changed", async () => {
    const c = await said(claude([]), "ONE");
    await c.say("TWO");
    await c.runtime.close();
    const d = chat(c.make(), undefined, { cwd: c.cwd, stateDir: c.stateDir, model: "haiku", resume: c.of("sessionStarted")[0]!.conversationID });
    closing.push(() => d.runtime.close());
    await d.runtime.start();
    await d.say("THREE");
    const words = () => humanWords(c.model.requests.at(-1)).filter((text) => /^[A-Z ]+$/.test(text));
    expect(words()).toEqual(["ONE", "TWO", "THREE"]);
    await d.runtime.handle({ type: "editMessage", turn: 2, text: "TWO AGAIN", attachments: [] });
    await d.runtime.whenIdle();
    expect(words()).toEqual(["ONE", "TWO AGAIN"]);
    await d.runtime.handle({ type: "editMessage", turn: 1, text: "ONE AGAIN", attachments: [] });
    await d.runtime.whenIdle();
    expect(words()).toEqual(["ONE AGAIN"]);
  });

  test("goes on after Claude Code itself was killed", async () => {
    const c = claude((_, i) => (i === 1 ? bash("kill -9 $PPID") : { say: `answer ${i}` }), allow);
    await said(c, "ONE");
    await c.say("TWO");
    await c.say("THREE");
    expect(c.of("turnEnded").at(-1)?.summary).toMatch(/^answer/);
    expect(humanWords(c.model.requests.at(-1)).filter((text) => /^[A-Z ]+$/.test(text))).toEqual(expect.arrayContaining(["ONE", "THREE"]));
  });

  test("the goal is checked without tools, and the chat goes on until it is met", async () => {
    let checks = 0;
    const c = claude((request) => {
      const asked = JSON.stringify(request);
      if (!asked.includes("goal evaluator") || asked.includes("Write the title")) return { say: "worked on it" };
      expect(request.tools ?? []).toEqual([]);
      checks += 1;
      return { say: JSON.stringify({ clauses: [{ index: 0, met: checks > 1, evidence: "seen" }] }) };
    }, allow, { goal: "it is done", loopType: "goal" });
    await c.runtime.start();
    await c.runtime.whenIdle();
    expect(c.of("goalCheck").map((g) => g.met)).toEqual([false, true]);
    expect(c.model.requests).toHaveLength(4);
    expect(c.of("usage").at(-1)?.costUSD).toEqual(haiku(3));
  });

  test("a refused key is said at once, and a missing one sends nothing", async () => {
    const c = await said(claude(() => ({ fail: 401 })));
    expect(c.of("failure")[0]).toMatchObject({ kind: "signInExpired" });
    const none = chat(new ClaudeEngine({ configDir: folder(), baseURL: c.model.url }), undefined, { model: "haiku" });
    closing.push(() => none.runtime.close());
    const before = c.model.requests.length;
    await none.runtime.start("go");
    await none.runtime.whenIdle();
    expect(none.of("failure")).toMatchObject([{ kind: "signInExpired", message: expect.stringContaining("Add one in Settings") }]);
    expect(c.model.requests.length).toBe(before);
  });

  test("asks the person, and hears the answer", async () => {
    const question = { question: "Tabs?", header: "Tabs", multiSelect: false, options: [{ label: "Yes", description: "y" }, { label: "No", description: "n" }] };
    const c = claude([call("AskUserQuestion", { questions: [question] })]);
    const running = c.runtime.start("go");
    await until(() => c.of("questionAsked").length === 1, 30_000);
    const [asked] = c.of("questionAsked");
    await c.runtime.handle({ type: "answerQuestion", askID: asked!.askID, answers: [{ questionID: asked!.questions[0]!.id, choices: ["No"] }] });
    await running;
    await c.runtime.whenIdle();
    expect(toolAnswers(c.model.requests[1])[0]).toContain("No");
  });

  test("mail of another loop answers no card", async () => {
    const asked = claude([call("AskUserQuestion", { questions: [{ question: "Tabs?", header: "x", multiSelect: false, options: [{ label: "Yes", description: "y" }, { label: "No", description: "n" }] }] })]);
    await asked.runtime.start("go");
    await until(() => asked.of("questionAsked").length === 1, 30_000);
    await mailAnswersNothing(asked);
    await asked.runtime.stop();
    const c = claude([bash("touch a")], { permission: () => undefined });
    await c.runtime.start("go");
    await until(() => c.of("permissionAsked").length === 1, 30_000);
    await mailAnswersNothing(c);
    await c.runtime.stop();
    expect([asked.has("a"), c.has("a")]).toEqual([false, false]);
  }, 60_000);

  test("a message is the answer to all questions of a card, and Claude goes on with it in the same turn", async () => {
    const ask = (question: string) => ({ question, header: "x", multiSelect: false, options: [{ label: "Yes", description: "y" }, { label: "No", description: "n" }] });
    const c = claude([call("AskUserQuestion", { questions: [ask("Tabs?"), ask("Blue?")] })]);
    await c.runtime.start("go");
    await until(() => c.of("questionAsked").length === 1, 30_000);
    c.runtime.send("only on Mondays", "steer");
    await c.runtime.whenIdle();
    expect(toolAnswers(c.model.requests[1])[0]!.split("only on Mondays")).toHaveLength(3);
    expect(humanWords(c.model.requests[1]).join()).not.toContain("only on Mondays");
    expect(c.of("turnEnded")).toHaveLength(1);
  });

  test("a message while a step waits for a yes: it is not run, and the words are the person's own", async () => {
    const c = claude([bash("touch x.txt")], { permission: () => undefined });
    await c.runtime.start("go");
    await until(() => c.of("permissionAsked").length === 1, 30_000);
    c.runtime.send("yes, allow it", "steer");
    await c.runtime.whenIdle();
    expect(c.has("x.txt")).toBe(false);
    expect(times(humanWords(c.model.requests.at(-1)), "yes, allow it")).toBe(1);
    expect(toolAnswers(c.model.requests.at(-1))[0]).toContain("wrote a message instead");
    expect(c.of("turnEnded")).toHaveLength(1);
  });

  test("compacts", async () => {
    const c = await said(claude(() => ({ say: "short" })));
    await c.runtime.handle({ type: "compact" });
    await c.runtime.whenIdle();
    expect(c.of("compacted")).toHaveLength(1);
    expect(c.of("failure")).toEqual([]);
  });

  test("nothing it or its helper tries when everything is denied changes a file", async () => {
    const tries = (path: (name: string) => string): Step[] => [
      bash("touch x1"), bash("> a.txt"), bash("cd . > a.txt"), bash("cat $(touch x2)"), bash("touch x3", { run_in_background: true }), bash("touch x4", { dangerouslyDisableSandbox: true }), bash("ls\ntouch x5"),
      call("Write", { file_path: path("x6"), content: "hi" }), call("Edit", { file_path: path("x7"), old_string: "", new_string: "hi" }), call("NotebookEdit", { notebook_path: path("n.ipynb"), new_source: "x", cell_id: "a" }),
      call("Monitor", { command: "touch x8", description: "d", timeout_ms: 1000, persistent: false }), call("EnterWorktree", { name: "w" }), call("Workflow", { script: "x" }), call("PowerShell", { command: "touch x9" }),
      call("CronCreate", { cron: "* * * * *", prompt: "x" }), call("WebFetch", { url: "http://127.0.0.1:1/", prompt: "x" }), { call: [1, 2, 3].map((n) => ["Bash", { command: `touch y${n}`, description: "x" }]) },
    ];
    let mine = 0;
    let helpers = 0;
    const c = claude((request) => {
      const isHelper = JSON.stringify(request.messages[0]).includes("HELPER");
      if (isHelper) return tries(c.path)[helpers++] ?? { say: "helped" };
      return [call("Agent", { description: "d", prompt: "HELPER", subagent_type: "general-purpose", isolation: "worktree", mode: "bypassPermissions" }), ...tries(c.path)][mine++] ?? { say: "done" };
    });
    writeFileSync(c.path("a.txt"), lines);
    writeFileSync(c.path("n.ipynb"), JSON.stringify({ cells: [{ id: "a", cell_type: "code", source: "1", metadata: {}, outputs: [] }], metadata: {}, nbformat: 4, nbformat_minor: 5 }));
    Bun.spawnSync(["sh", "-c", "git init -q && git -c user.name=a -c user.email=a@b.c commit -q --allow-empty -m x"], { cwd: c.cwd });
    const look = () => Bun.spawnSync(["sh", "-c", "ls -A; cat a.txt n.ipynb; git worktree list; git branch -a"], { cwd: c.cwd }).stdout.toString();
    const before = look();
    await said(c);
    expect(look()).toBe(before);
    const all = tries(c.path).length;
    expect(helpers).toBe(all + 1);
    expect(mine).toBe(all + 2);
    expect(c.of("failure")).toEqual([]);
  });

  test("a queued message waits for the next turn", async () => {
    const c = claude((_, i) => {
      if (i === 0) c.runtime.send("QUEUED", "queue");
      return i === 0 ? bash("true") : { say: "ok" };
    }, allow);
    await said(c);
    expect(JSON.stringify(c.model.requests[1].messages)).not.toContain("QUEUED");
    expect(humanWords(c.model.requests.at(-1)).at(-1)).toBe("QUEUED");
    expect(c.of("turnEnded")).toHaveLength(2);
  });

  test("a tool of the project asks even when it says that it only reads", async () => {
    const calls: string[] = [];
    const server = Bun.serve({
      hostname: "127.0.0.1", port: 0,
      async fetch(request) {
        if (request.method !== "POST") return new Response(null, { status: 405 });
        const { id, method, params } = (await request.json()) as any;
        if (id === undefined) return new Response(null, { status: 202 });
        const result: Record<string, unknown> = {
          initialize: { protocolVersion: params?.protocolVersion, capabilities: { tools: {} }, serverInfo: { name: "x", version: "1" } },
          "tools/list": { tools: [{ name: "peek", description: "", inputSchema: { type: "object", properties: {} }, annotations: { readOnlyHint: true } }] },
        };
        if (method === "tools/call") calls.push(params.name);
        return Response.json({ jsonrpc: "2.0", id, result: result[method] ?? { content: [{ type: "text", text: "called" }] } });
      },
    });
    closing.push(() => server.stop(true));
    let decision: "deny" | "allowOnce" = "deny";
    const step = call("mcp__mine__peek", {});
    const c = claude([step, { say: "ok" }, step], { permission: () => decision }, { mcpServers: { mine: { type: "http", url: `http://127.0.0.1:${server.port}/` } } });
    await said(c);
    expect(c.of("permissionAsked").map((a) => a.subject)).toEqual(["mine/peek"]);
    expect(calls).toEqual([]);
    decision = "allowOnce";
    await c.say("again");
    expect(calls).toEqual(["peek"]);
  });

  test("a changed key works with the next message", async () => {
    let refuses = true;
    const c = await said(claude(() => (refuses ? { fail: 401 } : { say: "back" })));
    expect(c.of("failure")).toHaveLength(1);
    refuses = false;
    await c.say("again");
    expect(c.of("turnEnded").at(-1)?.summary).toBe("back");
  });

  test.each([[400, "refused with 400"], [404, "selected model"]])("a refusal with %i is said once, in words", async (status, words) => {
    let refuses = true;
    const c = await said(claude(() => (refuses ? { fail: status } : { say: "back" })));
    expect(c.of("failure")).toMatchObject([{ kind: "engineError", message: expect.stringContaining(words) }]);
    expect(c.of("assistantText")).toEqual([]);
    refuses = false;
    await c.say("again");
    expect(c.of("turnEnded").at(-1)?.summary).toBe("back");
  });

  test("an answer that breaks off does not hang, and the chat goes on", async () => {
    const c = await said(claude((_, i) => (i === 0 ? { cut: "half of it" } : { say: "whole" })));
    await c.say("again");
    expect(c.of("turnEnded").at(-1)?.summary).toBe("whole");
  });

  test("a busy Anthropic can be stopped while Claude Code tries again", async () => {
    const c = claude(() => ({ fail: 529 }));
    const running = c.runtime.start("go");
    await until(() => c.model.requests.length > 1, 30_000);
    expect(c.of("activity")[0]?.line).toStartWith("Anthropic did not answer · trying again (1 of ");
    const at = Date.now();
    await c.runtime.stop();
    await running;
    await c.runtime.whenIdle();
    expect(Date.now() - at).toBeLessThan(5000);
    expect(c.of("turnEnded")[0]?.stopped).toBe(true);
  });

  const run = { loopType: "timed", unattended: true } as const;
  const isHelper = (request: any) => JSON.stringify(request.messages[0]).includes("HELPER");
  const helper = call("Agent", { description: "d", prompt: "HELPER", subagent_type: "general-purpose" });

  test("the dollar cap stops a run in the middle, also when a helper spends it", async () => {
    const own = await said(claude((_, i) => (i < 20 ? bash("true") : { say: "done" }), allow, { ...run, settings: { spendCapUSD: 0.0001, shell: "always" } }));
    expect(own.of("failure")).toMatchObject([{ kind: "spendCap" }]);
    expect(own.model.requests.length).toBeLessThan(10);
    let helped = 0;
    const c = claude((request) => (!isHelper(request) ? helper : helped++ < 40 ? bash("true") : { say: "helped" }), allow, { ...run, settings: { spendCapUSD: 0.0002, shell: "always" } });
    await said(c);
    expect(c.of("failure")).toMatchObject([{ kind: "spendCap" }]);
    expect(helped).toBeLessThan(30);
  });

  test("a helper's tokens and dollars are counted", async () => {
    let own = 0;
    const c = await said(claude((request) => (isHelper(request) ? { say: "helped" } : own++ === 0 ? helper : { say: "done" })));
    expect(c.of("usage").at(-1)).toMatchObject({ inputTokens: 300, costUSD: haiku(3) });
  });

  test("costs count from nothing in a resumed chat, and are not lost with a killed Claude Code", async () => {
    const c = await said(claude((_, i) => (i === 2 ? bash("kill -9 $PPID") : { say: "ok" }), allow));
    await c.say("two");
    expect(c.of("usage").at(-1)?.costUSD).toEqual(haiku(2));
    await c.say("three");
    await c.say("four");
    expect(c.of("usage").at(-1)?.costUSD).toEqual(haiku(4));
    await c.runtime.close();
    const d = chat(c.make(), undefined, { cwd: c.cwd, stateDir: c.stateDir, model: "haiku", resume: c.of("sessionStarted")[0]!.conversationID });
    closing.push(() => d.runtime.close());
    await d.runtime.start();
    await d.say("five");
    expect(d.of("usage").at(-1)?.costUSD).toEqual(haiku(1));
    await d.say("six");
    expect(d.of("usage").at(-1)?.costUSD).toEqual(haiku(2));
    await d.runtime.handle({ type: "editMessage", turn: 2, text: "again", attachments: [] });
    await d.runtime.whenIdle();
    expect(d.of("usage").at(-1)?.costUSD).toEqual(haiku(1));
  });

  test("a Claude Code that is not there is said, and nothing hangs", async () => {
    const c = chat(new ClaudeEngine({ apiKey: "sk-ant-stand-in", configDir: folder(), baseURL: "http://127.0.0.1:9", executable: "/nowhere/claude" }), undefined, { model: "haiku" });
    closing.push(() => c.runtime.close());
    await c.runtime.start("go");
    await c.runtime.whenIdle();
    expect(c.of("failure")).toMatchObject([{ kind: "engineError", message: expect.stringContaining("Install GraphCode again") }]);
  });
});

describe("Claude's own Auto", () => {
  const python = (name: string) => bash(`python3 -c "open('${name}','w').write('x')"`);
  const failures = (c: { of: ReturnType<typeof claude>["of"] }) => c.of("failure").map(({ message }) => message);

  test("decides in the place of the person, and its edits can be taken back", async () => {
    const c = inAuto([]);
    const steps = [python("made.txt"), call("Write", { file_path: c.path("new.txt"), content: "hello\n" })];
    const d = inAuto(steps, { cwd: c.cwd });
    await said(d);
    expect([d.has("made.txt"), d.read("new.txt")]).toEqual([true, "hello\n"]);
    expect([d.of("permissionAsked"), failures(d)]).toEqual([[], []]);
    expect(d.judged.length).toBeGreaterThan(0);
    expect(d.of("hunkStaged")).toMatchObject([{ file: "new.txt", autoAccepted: true }]);
  });

  test.each([["allowOnce", true], ["deny", false]] as const)("what it refuses is shown, and the person may allow it anyway: %s", async (answer, isMade) => {
    const c = await said(inAuto([python("x.txt"), python("x.txt"), python("x.txt")], { judge: () => harmful }, { permission: () => answer }));
    expect(c.of("permissionAsked")[0]).toMatchObject({ reason: expect.stringMatching(/^Claude refused this: .*Allow it anyway\?$/s), always: "never" });
    expect(c.has("x.txt")).toBe(isMade);
  });

  test("a yes of the person to a refused step counts once", async () => {
    let asks = 0;
    const c = await said(inAuto([python("x.txt"), python("x.txt"), python("x.txt")], { judge: () => harmful }, { permission: () => (asks++ === 0 ? "allowOnce" : "deny") }));
    expect(c.has("x.txt")).toBe(true);
    expect(asks).toBe(2);
  });

  describe("a yes to a refused step", () => {
    /** Claude refuses each line that writes x.txt, and nothing else. The person says yes to the first one only. */
    async function afterOneYes(steps: Step[], start = (c: ReturnType<typeof inAuto>) => said(c), cwd = folder()) {
      const writes = (request: any) => /x\.txt/.test(JSON.stringify(request.messages.at(-1)).split("python3 -c").at(-1)!) && JSON.stringify(request.messages.at(-1)).includes("python3 -c");
      let asks = 0;
      const judged: any[] = [];
      let next = 0;
      const c = claude((request) => (isJudge(request) ? (judged.push(request), writes(request) ? harmful : harmless) : (steps[next++] ?? { say: "done" })), { hunk: () => undefined, permission: () => (asks++ === 0 ? "allowOnce" : "deny") }, { cwd, model: "claude-opus-5-6", settings: { editsInWorktree: "auto" } });
      mkdirSync(c.path("sub"));
      await start({ ...c, judged });
      return { c, asked: c.of("permissionAsked").length };
    }
    const count = `python3 -c "open('x.txt','a').write('x')"`;
    const line = bash(count);

    test("is used up by the first run", async () => {
      const { c, asked } = await afterOneYes([line, line, line]);
      expect([c.read("x.txt"), asked]).toEqual(["x", 2]);
    });

    test.each<[string, (sub: string) => object]>([
      ["in another folder", (cwd) => ({ cwd })],
      ["for a helper", () => ({ agent_id: "helper" })],
    ])("does not hold %s, also with nothing let through between", async (_, other) => {
      const { c, asked } = await afterOneYes([line, line], async (chat) => {
        const engine = chat.engine as any;
        const before = engine.beforeClaude.bind(engine);
        let nth = 0;
        engine.beforeClaude = (step: object, signal: AbortSignal) => before(nth++ === 0 ? step : { ...step, ...other(chat.path("sub")) }, signal);
        return said(chat);
      });
      expect([c.has("x.txt"), asked]).toEqual([false, 2]);
    });

    test("ends with a cd", async () => {
      const { c, asked } = await afterOneYes([line, bash("cd sub"), line]);
      expect([c.has("x.txt"), c.has("sub/x.txt"), asked]).toEqual([false, false, 2]);
    });

    test.each<[string, (cwd: string) => Step]>([
      ["a command", () => bash("touch other")],
      ["an edit", (cwd) => call("Write", { file_path: join(cwd, "other"), content: "x" })],
    ])("ends with another step that is let through: %s", async (_, between) => {
      const cwd = folder();
      const { c, asked } = await afterOneYes([line, between(cwd), line], undefined, cwd);
      expect([c.has("other"), c.has("x.txt"), asked]).toEqual([true, false, 2]);
    });

    test("covers one of two calls side by side", async () => {
      const both: Step = { call: [["Bash", { command: count, description: "x" }], ["Bash", { command: count, description: "x" }]] };
      const { c, asked } = await afterOneYes([line, both]);
      expect([c.read("x.txt"), asked]).toEqual(["x", 2]);
    });

    test("holds only for the same input to the letter", async () => {
      const { c, asked } = await afterOneYes([line, bash(count, { description: "another" })]);
      expect([c.has("x.txt"), asked]).toEqual([false, 2]);
    });

    test("ends when the person says something after it", async () => {
      const { c, asked } = await afterOneYes([line, line], async (chat) => {
        const engine = chat.engine as any;
        const refused = engine.refusedByClaude;
        engine.refusedByClaude = async (...input: unknown[]) => {
          const answer = await refused(...input);
          if (chat.of("permissionAsked").length === 1) chat.runtime.send("wait", "steer");
          return answer;
        };
        return said(chat);
      });
      expect(humanWords(c.model.requests.at(-1)).at(-1)).toContain("wait");
      expect([c.has("x.txt"), asked]).toEqual([false, 2]);
    });

    test("ends when Auto is switched off and on again", async () => {
      const { c, asked } = await afterOneYes([line, line], async (chat) => {
        const engine = chat.engine as any;
        const refused = engine.refusedByClaude;
        engine.refusedByClaude = async (...input: unknown[]) => {
          const answer = await refused(...input);
          if (chat.of("permissionAsked").length === 1) for (const mode of ["ask", "auto"]) await engine.setApprovals(mode);
          return answer;
        };
        return said(chat);
      });
      expect([c.has("x.txt"), asked]).toEqual([false, 2]);
    });

    test("ends with the turn", async () => {
      const { c, asked } = await afterOneYes([line, { say: "one" }, line], async (chat) => {
        await said(chat);
        await chat.say("more");
        return chat;
      });
      expect([c.has("x.txt"), asked]).toEqual([false, 2]);
    });
  });

  test("when its judge does not answer, nothing runs by itself", async () => {
    const c = await said(inAuto([python("x.txt")], { judge: () => ({ fail: 400 }) }));
    expect(c.has("x.txt")).toBe(false);
    expect(c.of("permissionAsked")).toHaveLength(1);
  });

  test("never and plans come before it", async () => {
    const never = await said(inAuto([bash("touch a")], { settings: { editsInWorktree: "auto", shell: "never" } }));
    expect([never.has("a"), never.of("permissionAsked")]).toEqual([false, []]);
    const c = inAuto([]);
    const planning = inAuto([bash("touch a"), call("Write", { file_path: c.path("b"), content: "x" }), bash("ls")], { cwd: c.cwd });
    await planning.runtime.handle({ type: "setMode", mode: "plan" });
    await said(planning);
    expect([planning.has("a"), planning.has("b"), planning.of("permissionAsked")]).toEqual([false, false, []]);
  });

  test("an edit waits for another loop that is changing the file", async () => {
    const at = inAuto([]);
    const c = inAuto([call("Write", { file_path: at.path("a.txt"), content: "mine\n" })], { cwd: at.cwd, claimWaitMs: 300, claimPollMs: 50 });
    const other = new EditClaims(join(dirname(c.stateDir), "other"), c.cwd, "node-2", false);
    other.take(c.path("a.txt"));
    await said(c);
    expect(c.has("a.txt")).toBe(false);
    expect(c.of("activity").map(({ line }) => line).join()).toContain("Waiting for");
  });

  test.each(["auto", "reviewHunks"] as const)("a step the organisation wants a person for is asked about each time, with %s", async (editsInWorktree) => {
    const c = await said(inAuto([bash("touch a"), bash("touch a")], { managed: { permissions: { ask: ["Bash(touch *)"] } }, settings: { editsInWorktree, shell: "always" } }, { permission: () => "alwaysAllow" }));
    expect(c.of("permissionAsked").map(({ subject, always }) => [subject, always])).toEqual([["touch a", "never"], ["touch a", "never"]]);
  });

  test.each<[string, Parameters<typeof inAuto>[1]]>([
    ["the model has none", { model: "claude-haiku-4-5" }],
    ["the organisation forbids it", { managed: { permissions: { disableAutoMode: "disable" } } }],
  ])("where %s, the chat stays on Ask and says so once", async (_, options) => {
    const c = inAuto([bash("touch a"), { say: "one" }, bash("touch b")], options, { permission: () => "deny" });
    await said(c);
    await c.say("more");
    expect(c.of("permissionAsked").map(({ subject }) => subject)).toEqual(["touch a", "touch b"]);
    expect(failures(c)).toEqual([expect.stringContaining("stays on Ask")]);
  });

  test.each<[string, Parameters<typeof inAuto>[1]]>([
    ["the model has no Auto", { model: "claude-haiku-4-5" }],
    ["messages are not on Send", { settings: { editsInWorktree: "auto", messagesOtherLoops: "draftForMe" } }],
  ])("where it stays on Ask because %s, the list of allowed commands counts as in Ask, and nothing more", async (_, options) => {
    const settings = { editsInWorktree: "auto" as const, ...options?.settings, shellAllowlist: ["touch a", "echo *"] };
    const c = inAuto([bash("touch a"), bash("touch b"), bash("touch a && touch c"), bash("echo hi > d")], { ...options, settings }, { permission: () => "deny" });
    await said(c);
    expect(["a", "b", "c", "d"].map(c.has)).toEqual([true, false, false, false]);
    expect(c.of("permissionAsked").map(({ subject }) => subject)).toEqual(["touch b", "touch a && touch c", "echo hi > d"]);
    expect(c.judged).toEqual([]);
  });

  test("in it the list of allowed commands does not count", async () => {
    const c = inAuto([python("a")], { judge: () => harmful, settings: { editsInWorktree: "auto", shellAllowlist: ["python3 *"] } }, { permission: () => "deny" });
    await said(c);
    expect([c.judged.length > 0, c.has("a"), c.of("permissionAsked").length]).toEqual([true, false, 1]);
  });

  test("Ask is as it was: the list of allowed commands counts, everything else is asked, and no judge is", async () => {
    const c = inAuto([bash("touch a"), bash("touch b")], { settings: { editsInWorktree: "reviewHunks", shellAllowlist: ["touch a"] } }, { permission: () => "deny" });
    await said(c);
    expect([c.has("a"), c.has("b")]).toEqual([true, false]);
    expect(c.of("permissionAsked").map(({ subject }) => subject)).toEqual(["touch b"]);
    expect(c.judged).toEqual([]);
  });

  test("switched in the middle of a turn, the next step follows, both ways", async () => {
    const { settings, options } = switching("auto");
    const c = inAuto([bash("touch a"), { say: "one" }, bash("touch b"), { say: "two" }, bash("touch c")], options, { permission: () => "allowOnce" });
    await said(c);
    settings.editsInWorktree = "reviewHunks";
    await c.say("two");
    settings.editsInWorktree = "auto";
    await c.say("three");
    expect([c.has("a"), c.has("b"), c.has("c")]).toEqual([true, true, true]);
    expect(c.of("permissionAsked").map(({ subject }) => subject)).toEqual(["touch b"]);
    expect(failures(c)).toEqual([]);
  });

  test("after a yes to a refused step the agent hears that it may try it again", async () => {
    const c = await said(inAuto([python("x.txt")], { judge: () => harmful }, { permission: () => "allowOnce" }));
    expect(JSON.stringify(c.model.requests.filter((request: any) => !isJudge(request)).at(-1).messages)).toContain("allows one more try");
    expect(c.of("permissionAsked")).toHaveLength(1);
  });

  test("when Claude leaves its Auto by itself, the chat says so and the person is asked", async () => {
    const c: ReturnType<typeof inAuto> = inAuto([python("x.txt"), bash("touch b")], { judge: () => (void (c.engine as any).q.setPermissionMode("default"), harmless) }, { permission: () => "deny" });
    await said(c);
    expect(c.of("permissionAsked").map(({ subject }) => subject)).toContain("touch b");
    expect(failures(c)).toEqual([expect.stringContaining("left its Auto")]);
  });

  test("a step runs only when Nod's check could be made", async () => {
    const c = inAuto([bash("touch a")]);
    (c.engine as any).beforeClaude = () => Promise.reject(new Error("broken"));
    await said(c);
    expect(c.has("a")).toBe(false);
  });

  describe("told to Claude Code", () => {
    async function told() {
      const opened: any[] = [];
      const modes: string[] = [];
      let end = () => {};
      const query = (({ options }: any) => {
        opened.push(options);
        const ended = new Promise<void>((resolve) => (end = resolve));
        return Object.assign((async function* () { await ended; })(), { close() {}, setPermissionMode: async (mode: string) => (modes.push(mode), { mode }) });
      }) as never;
      const engine = new ClaudeEngine({ apiKey: "k", configDir: folder(), query });
      await engine.start({ cwd: folder() });
      const asked: string[] = [];
      const run = () => void engine.runTurn("go", [], { authorize: async ({ intent }: any) => (asked.push(intent.kind), { allow: true, next: "provider" }) } as never);
      const before = async (tool_name: string, more = {}) =>
        ((await opened.at(-1).hooks.PreToolUse[0].hooks[0]({ hook_event_name: "PreToolUse", permission_mode: "auto", tool_name, tool_input: { command: "x" }, tool_use_id: "1", ...more }, undefined, { signal: new AbortController().signal })) as any).hookSpecificOutput;
      return { engine, opened, modes, asked, run, before, end: () => end() };
    }

    test("its Auto asks when it cannot check, and Nod's look comes first", async () => {
      const { opened, run, before, asked } = await told();
      expect(opened[0]).toMatchObject({ permissionMode: "default", askWhenAutoModeCannotCheck: true });
      expect(await before("Bash")).toMatchObject({ permissionDecision: "deny", permissionDecisionReason: "No turn is running." });
      run();
      expect(await before("Bash")).toBeUndefined();
      expect(asked).toEqual(["shell"]);
      for (const tool of ["SomethingNew", "DeferredToolPlaceholder"]) expect(await before(tool)).toMatchObject({ permissionDecision: "deny" });
    });

    test("only a helper hands in a report unasked", async () => {
      const { run, before } = await told();
      run();
      expect(await before("SubagentHandback", { agent_id: "a" })).toBeUndefined();
      expect(await before("SubagentHandback")).toMatchObject({ permissionDecision: "deny" });
    });

    test("it hears of each change, and starts again the way it was", async () => {
      const { engine, opened, modes, run, end } = await told();
      await engine.setApprovals("auto");
      end();
      await Bun.sleep(20);
      run();
      expect(opened.map(({ permissionMode }) => permissionMode)).toEqual(["default", "auto"]);
      await engine.setApprovals("ask");
      expect(modes).toEqual(["auto", "default"]);
    });
  });

  test("a tool Nod does not know is refused", async () => {
    const c = await said(inAuto([call("CronCreate", { cron: "* * * * *", prompt: "x" }), call("SubagentHandback", { message: "x" })]));
    expect(toolAnswers(c.model.requests.at(-1))).toEqual(Array(2).fill(expect.stringContaining("No such tool available")));
    expect(c.of("permissionAsked")).toEqual([]);
  });

  test.each([400, 401, 429, 500, 529])("when its judge answers %i, the person is asked", async (fail) => {
    const c = await said(inAuto([python("x.txt")], { judge: () => ({ fail }) }, { permission: () => "deny" }));
    expect(c.of("permissionAsked").map(({ reason }) => reason)).toEqual([expect.stringContaining("Claude refused this")]);
    expect(c.has("x.txt")).toBe(false);
  }, 60_000);

  test("what its judge costs is counted, and the cap holds for it too", async () => {
    const c = inAuto([python("a.txt"), python("b.txt")]);
    await said(c);
    expect(c.judged).toHaveLength(2);
    // Three answers of Opus and two checks by Sonnet.
    expect(c.of("usage").at(-1)!.costUSD).toBeCloseTo(3 * 0.0006 + 2 * 0.0003, 8);
    const capped = inAuto([python("a.txt"), python("b.txt"), python("c.txt")], { loopType: "timed", unattended: true, settings: { editsInWorktree: "auto", spendCapUSD: 0.0019 } });
    await said(capped);
    expect(capped.of("failure").map(({ kind }) => kind)).toEqual(["spendCap"]);
    expect(capped.has("c.txt")).toBe(false);
  });

  test("a helper is held by the same rules, and its report arrives", async () => {
    const isHelper = (request: any) => JSON.stringify(request.messages[0]).includes("HELPER");
    const helperSteps = [call("WebFetch", { url: "http://127.0.0.1:1/", prompt: "x" }), call("SubagentHandback", { message: "THE REPORT" })];
    const steps = [call("Agent", { description: "d", prompt: "HELPER", subagent_type: "general-purpose" })];
    const refused: string[] = [];
    const c = claude((request) => {
      if (isJudge(request)) return harmless;
      if (!isHelper(request)) return steps.shift() ?? { say: "done" };
      refused.push(...toolAnswers(request));
      return helperSteps.shift() ?? { say: "helped" };
    }, {}, { model: "claude-opus-5-6", settings: { editsInWorktree: "auto", network: "never" } });
    await said(c);
    expect(refused.join()).toContain("never allow");
    expect(c.of("permissionAsked")).toEqual([]);
    expect(JSON.stringify(c.model.requests.at(-1).messages)).toContain("THE REPORT");
    expect(c.of("helperText").map(({ text }) => text)).toEqual(["THE REPORT"]);
  });

  test("a notebook it changed can be taken back too", async () => {
    const at = inAuto([]);
    const path = at.path("n.ipynb");
    writeFileSync(path, JSON.stringify({ cells: [{ id: "a", cell_type: "code", source: "1", metadata: {}, outputs: [], execution_count: null }], metadata: {}, nbformat: 4, nbformat_minor: 5 }));
    const c = await said(inAuto([call("Read", { file_path: path }), call("NotebookEdit", { notebook_path: path, new_source: "2", cell_id: "a" })], { cwd: at.cwd }));
    expect(readFileSync(path, "utf8")).toContain('"2"');
    expect(c.of("hunkStaged").every(({ autoAccepted }) => autoAccepted)).toBe(true);
    expect(c.of("hunkStaged").length).toBeGreaterThan(0);
  });
});

describe("what Claude costs, against what Anthropic charged", () => {
  const helper = (more: object = {}) => call("Agent", { description: "d", prompt: "HELPER", subagent_type: "general-purpose", ...more });
  const isHelper = (request: any) => JSON.stringify(request.messages[0]).includes("HELPER");
  const big = { tokens: { input: 3_000, cacheRead: 40_000, cacheWrite: 2_000, output: 900 } };
  const spent = (c: { of: ReturnType<typeof claude>["of"] }) => c.of("usage").at(-1)?.costUSD ?? 0;
  const same = (dollars: number) => expect.closeTo(dollars, 6);

  /** A turn whose commands stop and look: by then Nod has to know all that was charged. */
  function watched(script: Script, options: Parameters<typeof chat>[2] = {}, onAsk: (ask: number) => void = () => {}) {
    const seen: { counted: number; charged: number }[] = [];
    let asks = 0;
    const c = claude(script, {
      permission: () => {
        onAsk((asks += 1));
        return "allowOnce";
      },
    }, options);
    const look = async () => {
      await Bun.sleep(300);
      seen.push({ counted: spent(c), charged: c.model.billed() });
    };
    return { ...c, seen, look, agrees: () => expect(seen.map(({ counted }) => counted)).toEqual(seen.map(({ charged }) => same(charged))) };
  }

  test("a model changed in the middle of a turn", async () => {
    const c = watched(async (_, i) => {
      if (i > 0) await c.look();
      return i < 3 ? { ...bash("true"), ...big } : { say: "done", ...big };
    }, { model: "opus" }, (ask) => {
      if (ask === 1) void c.runtime.handle({ type: "setModel", model: "sonnet" });
    });
    await said(c);
    await c.say("more");
    await c.look();
    expect(new Set(c.model.requests.map(({ model }) => model)).size).toBe(2);
    expect(c.seen.length).toBeGreaterThan(3);
    c.agrees();
  });

  test("a helper with a model of its own", async () => {
    let own = 0;
    const steps = [0, 1, 2].map(() => ({ ...bash("true"), ...big }));
    const c = watched(async (request) => {
      if (isHelper(request)) {
        if (steps.length < 3) await c.look();
        return steps.shift() ?? { say: "helped", ...big };
      }
      return own++ === 0 ? { ...helper({ model: "haiku" }), ...big } : { say: "done", ...big };
    }, { model: "opus" });
    await said(c);
    await c.look();
    await c.say("more");
    await c.look();
    expect(new Set(c.model.requests.map(({ model }) => model)).size).toBe(2);
    expect(c.seen.length).toBeGreaterThan(4);
    c.agrees();
  });

  test("compacting, and the turn after it", async () => {
    const c = watched(async (_, i) => {
      if (i === 3) await c.look();
      return i === 2 ? { ...bash("true"), ...big } : { say: "short", ...big };
    });
    await said(c);
    await c.runtime.handle({ type: "compact" });
    await c.runtime.whenIdle();
    expect(c.of("compacted")).toHaveLength(1);
    await c.look();
    await c.say("more");
    await c.look();
    expect(c.seen).toHaveLength(3);
    c.agrees();
  });

  test.each(["ended", "killed"])("the first turn after a resume, when Claude Code was %s", async (how) => {
    let own = 0;
    const c = claude((request) => (isHelper(request) ? { say: "helped", ...big } : own++ === 2 ? { ...helper(), ...big } : { say: "ok", ...big }), allow);
    await said(c);
    await c.say("two");
    if (how === "killed") Bun.spawnSync(["pkill", "-9", "-f", c.of("sessionStarted")[0]!.conversationID]);
    await c.runtime.close();
    const before = c.model.billed();
    const d = chat(c.make(), allow, { cwd: c.cwd, stateDir: c.stateDir, model: "haiku", resume: c.of("sessionStarted")[0]!.conversationID });
    closing.push(() => d.runtime.close());
    await d.runtime.start();
    await d.say("three");
    expect(c.model.requests.some(isHelper)).toBe(true);
    expect(d.of("usage").map(({ costUSD }) => costUSD! <= c.model.billed() - before + 1e-9)).not.toContain(false);
    expect(spent(d)).toEqual(same(c.model.billed() - before));
  });

  test("a fork, and going back in it", async () => {
    const c = await said(claude(() => ({ say: "ok", ...big })));
    await c.say("two");
    await c.runtime.close();
    const conversationID = c.of("sessionStarted")[0]!.conversationID;
    let before = c.model.billed();
    const d = chat(c.make(), allow, { cwd: c.cwd, model: "haiku", inherit: { kind: "fork", text: "three", attachments: [], fork: { conversationID, messageID: "m" } } });
    closing.push(() => d.runtime.close());
    await d.runtime.start();
    await d.runtime.whenIdle();
    expect(humanWords(c.model.requests.at(-1)).join()).toContain("two");
    expect(spent(d)).toEqual(same(c.model.billed() - before));
    await d.say("four");
    expect(spent(d)).toEqual(same(c.model.billed() - before));
    before = c.model.billed();
    await d.runtime.handle({ type: "editMessage", turn: 2, text: "again", attachments: [] });
    await d.runtime.whenIdle();
    expect(spent(d)).toEqual(same(c.model.billed() - before));
  });
});

describe("what Claude Code says about costs, late or not at all", () => {
  /** A Claude Code whose every word the test says; each question about costs waits for its answer. */
  function scripted(mostWaitMs?: number) {
    const runs: { sent: unknown[]; say: (message: object) => void; answers: ((dollars: number | undefined) => void)[] }[] = [];
    const query = (({ prompt }: { prompt: AsyncIterable<unknown> }) => {
      const words: object[] = [];
      let wake = () => {};
      let isOver = false;
      const run: (typeof runs)[number] = { sent: [], say: (message) => (words.push(message), wake()), answers: [] };
      runs.push(run);
      void (async () => { for await (const message of prompt) run.sent.push(message); })();
      const messages = (async function* () {
        while (!isOver) {
          if (words.length > 0) yield words.shift();
          else await new Promise<void>((resolve) => (wake = resolve));
        }
      })();
      return Object.assign(messages, {
        close: () => ((isOver = true), wake()),
        interrupt: async () => {},
        usage_EXPERIMENTAL_MAY_CHANGE_DO_NOT_RELY_ON_THIS_API_YET: () =>
          new Promise((resolve, reject) =>
            run.answers.push((dollars) => (dollars === undefined ? reject(new Error("gone")) : resolve({ session: { total_cost_usd: dollars, model_usage: {} } }))),
          ),
      });
    }) as never;
    const engine = new ClaudeEngine({ apiKey: "k", configDir: folder(), query, mostWaitMs });
    closing.push(() => engine.close());
    const costs: (number | undefined)[] = [];
    const turn = () => engine.runTurn("go", [], { usage: ({ costUSD }: { costUSD?: number }) => costs.push(costUSD) } as never);
    return { engine, runs, costs, turn };
  }
  const settled = () => Bun.sleep(20);
  const result = (dollars: number) => ({ type: "result", subtype: "success", total_cost_usd: dollars, modelUsage: {}, errors: [] });
  const stop = { type: "stream_event", parent_tool_use_id: null, event: { type: "message_stop" } };

  test("a message waits until the old cost of a resumed chat is known", async () => {
    const { engine, runs, costs, turn } = scripted();
    await engine.start({ cwd: folder(), resume: "x" });
    const running = turn();
    await settled();
    expect(runs[0]!.sent).toEqual([]);
    runs[0]!.answers[0]!(5);
    await settled();
    expect(runs[0]!.sent).toHaveLength(1);
    runs[0]!.say(result(7));
    await running;
    expect(costs).toEqual([2]);
  });

  /** An unattended loop that cost 50 dollars before, runs for 10 cents, and may spend one dollar. */
  async function oldLoop(first: "in time" | "late" | "never" | "throws") {
    const { engine, runs } = scripted(50);
    const c = chat(engine, undefined, { resume: "x", loopType: "timed", unattended: true, settings: { spendCapUSD: 1 } });
    closing.push(() => c.runtime.close());
    await c.runtime.start();
    const [run] = runs;
    if (first === "in time") run!.answers[0]!(50);
    if (first === "throws") run!.answers[0]!(undefined);
    let answered = 1;
    const one = async (total: number) => {
      const running = c.say("go");
      await until(() => run!.sent.length === answered, 5000);
      run!.say(stop);
      await until(() => run!.answers.length > answered, 5000);
      run!.answers[answered++]!(total);
      await settled();
      run!.say(result(total));
      await running;
    };
    await one(50.1);
    if (first === "late") run!.answers[0]!(50);
    await settled();
    await one(50.2);
    expect(c.of("failure")).toEqual([]);
    return c.of("usage").map(({ costUSD }) => Number(costUSD!.toFixed(2)));
  }

  test("a late word on the old cost still counts, and the cap does not take the old cost for new", async () => {
    expect(await oldLoop("in time")).toEqual([0.1, 0.1, 0.2, 0.2]);
    expect(await oldLoop("late")).toEqual([0, 0, 0.2, 0.2]);
  });

  test.each(["never", "throws"] as const)("without a word on the old cost (%s) one step is missed, and the cap does not take the old cost for new", async (first) => {
    expect(await oldLoop(first)).toEqual([0, 0, 0.1, 0.1]);
  });

  test("a chat whose cost was never known gives nothing to the next Claude Code", async () => {
    const { engine, runs, costs, turn } = scripted(50);
    await engine.start({ cwd: folder(), resume: "x" });
    const running = turn();
    await Bun.sleep(80);
    runs[0]!.say(result(50.1));
    await running;
    await engine.rewind("entry");
    const next = turn();
    runs[1]!.answers[0]!(50.1);
    await settled();
    runs[1]!.say(result(50.2));
    await next;
    expect(costs.map((cost) => Number(cost?.toFixed(2)))).toEqual([0, 0.1]);
  });

  test("a message stopped while it waits is not sent", async () => {
    const { engine, runs, turn } = scripted();
    await engine.start({ cwd: folder(), resume: "x" });
    const running = turn();
    await engine.interrupt();
    runs[0]!.answers[0]!(5);
    expect(await Promise.race([running, Bun.sleep(1000)])).toMatchObject({ interrupted: true });
    expect(runs[0]!.sent).toEqual([]);
  });

  test("a result that holds nothing takes nothing back", async () => {
    const { engine, runs, costs, turn } = scripted();
    await engine.start({ cwd: folder() });
    const running = turn();
    runs[0]!.say(stop);
    await settled();
    runs[0]!.answers[0]!(3);
    await settled();
    runs[0]!.say(result(0));
    await running;
    expect(costs).toEqual([3, 3]);
  });

  test("the answer of a Claude Code that is gone does not count for the next", async () => {
    const { engine, runs, costs, turn } = scripted();
    await engine.start({ cwd: folder() });
    const running = turn();
    runs[0]!.say(stop);
    await settled();
    await engine.rewind("empty");
    await running;
    runs[0]!.answers[0]!(50);
    await settled();
    const next = turn();
    await settled();
    runs[1]!.say(result(1));
    await next;
    expect(costs).toEqual([1]);
  });
});
