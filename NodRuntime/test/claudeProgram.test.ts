import { afterEach, describe, expect, setDefaultTimeout, test } from "bun:test";
import { writeFileSync } from "node:fs";
import { ClaudeEngine } from "../src/claudeEngine";
import { chat, folder, type Person } from "./engineChat";
import { until } from "./fakeEngine";
import { humanWords, scriptedClaude, toolAnswers, type Step } from "./scriptedClaude";

setDefaultTimeout(60_000);

const closing: (() => unknown)[] = [];
afterEach(async () => {
  for (const close of closing.splice(0).reverse()) await close();
});

const bash = (command: string, more: object = {}): Step => ({ call: [["Bash", { command, description: "x", ...more }]] });
const call = (tool: string, input: object): Step => ({ call: [[tool, input]] });
type Script = (request: any, index: number) => Step | Promise<Step>;

/** The real Claude Code that ships with the SDK, against a scripted model: no account, no key and no cost. */
function claude(steps: Step[] | Script, person?: Person, options: Parameters<typeof chat>[2] = {}) {
  const model = scriptedClaude(typeof steps === "function" ? steps : (_, index) => steps[index] ?? { say: "done" });
  const configDir = folder("nod-claude-");
  const make = () => new ClaudeEngine({ apiKey: "sk-ant-stand-in", configDir, baseURL: model.url });
  const c = chat(make(), person, { model: "haiku", ...options });
  closing.push(model.stop, () => c.runtime.close());
  return { ...c, model, make };
}

async function said(c: ReturnType<typeof claude>, first = "go") {
  await c.runtime.start(first);
  await c.runtime.whenIdle();
  return c;
}

/** What the scripted model's answers cost: 100 tokens in and 10 out each, at the price of Haiku 4.5. */
const haiku = (answers: number) => expect.closeTo((answers * (100 * 1 + 10 * 5)) / 1_000_000, 8);

const allow: Person = { permission: () => "allowOnce", hunk: () => "accept" };
const lines = Array.from({ length: 30 }, (_, i) => `  line ${i + 1}`).join("\n") + "\n";

describe("the real Claude Code", () => {
  test("streams its answer and reports tokens", async () => {
    const c = await said(claude([{ say: "Hello there, this comes in several parts." }]));
    expect(c.of("failure")).toEqual([]);
    expect(c.of("assistantText").filter((t) => t.delta).length).toBeGreaterThan(1);
    expect(c.of("assistantText").map((t) => t.delta).join("")).toBe("Hello there, this comes in several parts.");
    expect(c.of("usage").at(-1)).toMatchObject({ inputTokens: 100, outputTokens: 10, costUSD: haiku(1) });
    expect(c.of("turnEnded")[0]?.summary).toBe("Hello there, this comes in several parts.");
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

  test("steering reaches the model in the same turn", async () => {
    const c = claude((_, i) => {
      if (i === 0) c.runtime.send("use tabs", "steer");
      return i === 0 ? bash("true") : { say: "ok" };
    }, allow);
    await said(c);
    expect(JSON.stringify(c.model.requests[1].messages)).toContain("use tabs");
    expect(c.of("turnEnded")).toHaveLength(1);
  });

  test("steering reaches the model after a refusal too", async () => {
    const c = claude((_, i) => {
      if (i === 0) c.runtime.send("use tabs", "steer");
      return i === 0 ? bash("true") : { say: "ok" };
    });
    await said(c);
    expect(JSON.stringify(c.model.requests.map((r) => r.messages))).toContain("use tabs");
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
    const own = await said(claude((_, i) => (i < 20 ? bash("true") : { say: "done" }), allow, { ...run, settings: { spendCapUSD: 0.001, shell: "always" } }));
    expect(own.of("failure")).toMatchObject([{ kind: "spendCap" }]);
    expect(own.model.requests.length).toBeLessThan(10);
    let helped = 0;
    const c = claude((request) => (!isHelper(request) ? helper : helped++ < 40 ? bash("true") : { say: "helped" }), allow, { ...run, settings: { spendCapUSD: 0.002, shell: "always" } });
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
