import { afterEach, describe, expect, test } from "bun:test";
import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { ANSWER_FORMAT } from "../src/answerFormat";
import { CodexEngine } from "../src/codexEngine";
import { LinkedCodexSignIn } from "./linkedSignIn";
import { findProgram, readVersion, versionFit, programs, type Surroundings } from "../src/installedEngine";
import { besidePricing, chat, folder, type Person } from "./engineChat";
import { until } from "./fakeEngine";
import { humanWords, scriptedModel, type Step } from "./scriptedModel";

/** The real Codex, when this Mac has it, against a scripted model: no account and no cost. scripts/check-codex.sh names another one. */
const program = process.env.NOD_CODEX ?? findProgram("codex");
const fits = process.env.NOD_CODEX ? true : program ? versionFit(await readVersion(program), programs.codex) === "tested" : false;

const at: Surroundings = { isSwitchedOn: () => true, find: () => program, version: async () => programs.codex.tested };
const run = (code: string): Step => ({ run: code });
const shell = (cmd: string, more: object = {}) => run(`text(await tools.exec_command(${JSON.stringify({ cmd, ...more })}))`);
const outside = { sandbox_permissions: "require_escalated" };
const patch = (body: string) => run(`text(await tools.apply_patch(${JSON.stringify(`*** Begin Patch\n${body}\n*** End Patch`)}))`);

const closing: (() => unknown)[] = [];
afterEach(async () => {
  for (const close of closing.splice(0).reverse()) await close();
});

function codex(steps: Step[] | ((request: any, index: number) => Step | Promise<Step>), person?: Person, options: Parameters<typeof chat>[2] & { home?: string; before?: (home: string) => void } = {}) {
  const model = scriptedModel(typeof steps === "function" ? steps : (_, index) => steps[index] ?? { say: "done" });
  const { home = folder("nod-codex-"), before, ...rest } = options;
  before?.(home);
  const make = () =>
    new CodexEngine({
      at,
      home,
      signIn: new LinkedCodexSignIn(folder("nod-person-")),
      args: ["-c", 'model_provider="scripted"', "-c", `model_providers.scripted={name="scripted",base_url="${model.url}",wire_api="responses",requires_openai_auth=false,request_max_retries=0,stream_max_retries=0}`],
    });
  const c = chat(make(), person, { model: "gpt-5.6-luna", ...rest });
  closing.push(model.stop, () => c.runtime.close());
  return { ...c, model, home, make, outputs: () => model.requests.map((r) => JSON.stringify(r.input.at(-1)?.output ?? "")) };
}

const allow: Person = { permission: () => "allowOnce", hunk: () => "accept" };
const lines = Array.from({ length: 30 }, (_, i) => `line ${i + 1}`).join("\n") + "\n";

describe.skipIf(!fits)("the real Codex", () => {
  test("streams its answer and reports tokens", async () => {
    const c = codex([{ say: "Hello there, this comes in several parts." }]);
    await c.runtime.start("hi");
    await c.runtime.whenIdle();
    expect(c.of("failure")).toEqual([]);
    expect(c.of("assistantText").filter((t) => t.delta).length).toBeGreaterThan(1);
    expect(c.of("assistantText").map((t) => t.delta).join("")).toBe("Hello there, this comes in several parts.");
    expect(c.of("usage").at(-1)).toMatchObject({ inputTokens: 100, outputTokens: 10 });
    expect(c.of("turnEnded")[0]?.summary).toBe("Hello there, this comes in several parts.");
  });

  test("the project's words come after Nod's, so that they win", async () => {
    const c = codex([{ say: "ok" }]);
    mkdirSync(c.path(".git"), { recursive: true });
    writeFileSync(c.path("AGENTS.md"), "Words of the project.");
    await c.runtime.start("hi");
    await c.runtime.whenIdle();
    const told = c.model.requests[0].input.flatMap(({ content }: any) => (content ?? []).map(({ text }: any) => text ?? "")).join("\n");
    expect(told.split(ANSWER_FORMAT)).toHaveLength(2);
    expect(told.indexOf("Words of the project.")).toBeGreaterThan(told.indexOf(ANSWER_FORMAT));
  });

  test("a message to another loop goes out without a click", async () => {
    const graph = besidePricing();
    const c = codex([run('text(await tools.mcp__graphcode__ask({ to: "Pricing", text: "free tier?" }))')], undefined, graph.options);
    await c.runtime.start("go");
    await c.runtime.whenIdle();
    expect(graph.commands).toEqual(graph.wentOut("free tier?"));
    expect(c.of("permissionAsked")).toEqual([]);
    expect(c.of("mailDraft")).toEqual([]);
    expect(c.of("mailSent")).toMatchObject([{ to: "Pricing", text: "free tier?" }]);
    expect(c.outputs()[1]).toContain("Sent to Pricing.");
  });

  test("a denied command does nothing, and the model hears why", async () => {
    const c = codex([shell("touch no.txt", outside)]);
    await c.runtime.start("go");
    await c.runtime.whenIdle();
    expect(c.of("permissionAsked").map((a) => a.subject)).toEqual(["touch no.txt"]);
    expect(c.has("no.txt")).toBe(false);
    expect(humanWords(c.model.requests[1]).at(-1)).toContain("The human denied this");
  });

  test("a command knows the workspace and the loop it belongs to", async () => {
    const loop = { GRAPHCODE_SUPPORT_DIR: "/tmp/another workspace", ZMX_SESSION: "graphcode-1" };
    const before = Object.keys(loop).map((name) => [name, process.env[name]] as const);
    Object.assign(process.env, loop);
    try {
      const c = codex([shell('echo "$GRAPHCODE_SUPPORT_DIR+$ZMX_SESSION" > seen.txt')], allow);
      await c.runtime.start("go");
      await c.runtime.whenIdle();
      expect(c.read("seen.txt")).toBe("/tmp/another workspace+graphcode-1\n");
    } finally {
      for (const [name, value] of before) value === undefined ? delete process.env[name] : (process.env[name] = value);
    }
  });

  test("an approved command runs, asked once, whether it starts in the sandbox or not", async () => {
    const c = codex([shell("touch in.txt"), shell("touch out.txt", outside)], allow);
    await c.runtime.start("go");
    await c.runtime.whenIdle();
    expect(c.of("permissionAsked").map((a) => a.subject)).toEqual(["touch in.txt", "touch out.txt"]);
    expect([c.has("in.txt"), c.has("out.txt")]).toEqual([true, true]);
  });

  test("reading a file asks nothing", async () => {
    const c = codex([shell("sed -n 1,2p a.txt | head -1"), shell("git status")]);
    writeFileSync(c.path("a.txt"), lines);
    await c.runtime.start("go");
    await c.runtime.whenIdle();
    expect(c.of("permissionAsked").map((a) => a.subject)).toEqual(["git status"]);
    expect(c.outputs()[1]).toContain("line 1");
  });

  test("an edit is written only as far as it was accepted", async () => {
    const c = codex(
      [patch("*** Update File: a.txt\n@@\n line 1\n-line 2\n+two\n line 3\n@@\n line 27\n-line 28\n+28!\n line 29\n*** Add File: new.txt\n+hello")],
      { hunk: (h) => (h.file === "a.txt" && h.header.startsWith("@@ -25") ? "reject" : "accept") },
    );
    writeFileSync(c.path("a.txt"), lines);
    await c.runtime.start("go");
    await c.runtime.whenIdle();
    expect(c.of("hunkStaged").map((h) => h.file)).toEqual(["a.txt", "a.txt", "new.txt"]);
    expect(c.read("a.txt")).toBe(lines.replace("line 2\n", "two\n"));
    expect(c.read("new.txt")).toBe("hello\n");
  });

  test("an edit accepted whole is what was shown: change, delete, move and add", async () => {
    const c = codex(
      [patch("*** Update File: a.txt\n@@\n line 1\n-line 2\n+two\n line 3\n*** Delete File: b.txt\n*** Update File: c.txt\n*** Move to: d/e.txt\n@@\n-line 30\n+end\n*** Add File: new.txt\n+hello")],
      allow,
    );
    for (const name of ["a.txt", "b.txt", "c.txt"]) writeFileSync(c.path(name), lines);
    await c.runtime.start("go");
    await c.runtime.whenIdle();
    expect(c.of("failure")).toEqual([]);
    expect(c.read("a.txt")).toBe(lines.replace("line 2\n", "two\n"));
    expect([c.has("b.txt"), c.has("c.txt")]).toEqual([false, false]);
    expect(c.read("d/e.txt")).toBe(lines.replace("line 30\n", "end\n"));
    expect(c.read("new.txt")).toBe("hello\n");
  });

  test("a steer reaches the running turn, and a queued message waits for the next", async () => {
    const c = codex([shell("touch a", outside)], {
      permission: () => {
        c.runtime.send("STEERED", "steer");
        c.runtime.send("QUEUED", "queue");
        return "allowOnce";
      },
    });
    await c.runtime.start("go");
    await c.runtime.whenIdle();
    expect(humanWords(c.model.requests[1]).at(-1)).toContain("STEERED");
    expect(humanWords(c.model.requests[1]).join()).not.toContain("QUEUED");
    expect(humanWords(c.model.requests.at(-1)).at(-1)).toBe("QUEUED");
    expect(c.of("turnEnded").length).toBe(2);
  });

  test("stop ends a command that is running, and the chat goes on", async () => {
    const c = codex([shell("sleep 6; touch late", { ...outside, yield_time_ms: 20000 }), { say: "still here" }], allow);
    await c.runtime.start("go");
    await until(() => c.of("permissionResolved").length === 1, 10_000);
    await Bun.sleep(1200);
    await c.runtime.stop();
    await c.runtime.whenIdle();
    await c.say("more");
    expect(c.of("turnEnded")[0]?.stopped).toBe(true);
    expect(c.of("turnEnded").at(-1)?.summary).toBe("still here");
    await Bun.sleep(6000);
    expect(c.has("late")).toBe(false);
  }, 30_000);

  test("goes on in the same conversation after the program was killed", async () => {
    const c = codex([{ say: "one" }, { say: "two" }, { say: "three" }]);
    await c.runtime.start("FIRST");
    await c.runtime.whenIdle();
    const { pid } = (c.runtime as any).options.engine.rpc.child;
    process.kill(pid, "SIGKILL");
    await Bun.sleep(300);
    await c.say("SECOND");
    expect(humanWords(c.model.requests[1])).toEqual(["FIRST", "SECOND"]);
    await c.runtime.close();
    const again = chat(c.make(), {}, { cwd: c.cwd, stateDir: c.stateDir, resume: c.of("sessionStarted")[0]!.conversationID });
    closing.push(() => again.runtime.close());
    await again.runtime.start();
    await again.say("THIRD");
    expect(humanWords(c.model.requests[2])).toEqual(["FIRST", "SECOND", "THIRD"]);
    expect(again.of("sessionStarted")[0]).toMatchObject({ resumed: true, conversationID: c.of("sessionStarted")[0]!.conversationID });
  }, 30_000);

  test("a message can be edited and sent again, the first one too", async () => {
    const c = codex(() => ({ say: "ok" }));
    await c.runtime.start("ONE");
    await c.runtime.whenIdle();
    await c.say("TWO");
    await c.say("THREE");
    await c.runtime.handle({ type: "editMessage", turn: 2, text: "TWO AGAIN", attachments: [] });
    await c.runtime.whenIdle();
    expect(humanWords(c.model.requests.at(-1))).toEqual(["ONE", "TWO AGAIN"]);
    await c.runtime.handle({ type: "editMessage", turn: 1, text: "ONE AGAIN", attachments: [] });
    await c.runtime.whenIdle();
    expect(humanWords(c.model.requests.at(-1))).toEqual(["ONE AGAIN"]);
    expect(c.of("failure")).toEqual([]);
  }, 30_000);

  test("the goal is checked, and the chat goes on until it is met", async () => {
    let checks = 0;
    const c = codex((request) => {
      if (!JSON.stringify(request).includes("Use no tools")) return { say: "worked on it" };
      checks += 1;
      return { say: JSON.stringify({ clauses: [{ index: 0, met: checks > 1, evidence: "seen" }] }) };
    }, allow, { goal: "it is done", loopType: "goal" });
    await c.runtime.start();
    await c.runtime.whenIdle();
    expect(checks).toBe(2);
    expect(c.of("goalCheck").map((g) => g.met)).toEqual([false, true]);
  }, 30_000);

  test("compacts", async () => {
    const c = codex(() => ({ say: "short" }));
    await c.runtime.start("go");
    await c.runtime.whenIdle();
    await c.runtime.handle({ type: "compact" });
    await c.runtime.whenIdle();
    expect(c.of("failure")).toEqual([]);
    expect(c.of("compacted").length).toBe(1);
    await c.say("more");
    expect(c.of("turnEnded").at(-1)?.summary).toBe("short");
  });

  test("a refused sign-in is said, and a new start follows", async () => {
    let refuses = true;
    const c = codex(() => (refuses ? { fail: 401 } : { say: "back" }));
    await c.runtime.start("go");
    await c.runtime.whenIdle();
    expect(c.of("failure")[0]).toMatchObject({ kind: "signInExpired" });
    refuses = false;
    await c.say("again");
    expect(c.of("turnEnded").at(-1)?.summary).toBe("back");
  }, 30_000);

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
    const step = run("text(await tools.mcp__my_server__peek({}))");
    const c = codex([step, { say: "ok" }, step], { permission: () => decision }, { mcpServers: { "my server": { type: "http", url: `http://127.0.0.1:${server.port}/` } } });
    await c.runtime.start("go");
    await c.runtime.whenIdle();
    expect(c.of("permissionAsked").map((a) => a.subject)).toEqual(["my server/peek"]);
    expect(calls).toEqual([]);
    decision = "allowOnce";
    await c.say("again");
    expect(calls).toEqual(["peek"]);
  });

  test("graphcode's own tools work, and need no answer", async () => {
    const c = codex([run("text(ALL_TOOLS.map((t) => t.name).filter((n) => n.startsWith('mcp__')).join())"), run("text(await tools.mcp__graphcode__siblings({}))")]);
    await c.runtime.start("go");
    await c.runtime.whenIdle();
    expect(c.outputs()[1]).toContain("mcp__graphcode__siblings");
    expect(c.outputs()[1]).not.toContain("mcp__codex_apps");
    expect(c.of("toolCall").some((t) => t.tool === "mcp__graphcode__siblings")).toBe(true);
    expect(c.of("permissionAsked")).toEqual([]);
  });

  test("the person's rules, hooks and servers stay out", async () => {
    const c = codex([shell("touch no.txt", outside)], {}, {
      before: (home) => {
        mkdirSync(join(home, "rules"), { recursive: true });
        writeFileSync(join(home, "rules", "default.rules"), 'prefix_rule(pattern=["touch"], decision="allow")\n');
        writeFileSync(join(home, "config.toml"), 'approval_policy = "never"\nsandbox_mode = "danger-full-access"\n');
      },
    });
    await c.runtime.start("go");
    await c.runtime.whenIdle();
    expect(c.of("permissionAsked").length).toBe(1);
    expect(c.has("no.txt")).toBe(false);
    expect(readFileSync(join(c.home, "config.toml"), "utf8")).not.toContain("danger-full-access");
  });

  test("nothing it tries when everything is denied changes a file", async () => {
    const tries = [
      shell("touch x1"), shell("touch x1", outside), shell("echo hi > x2", outside), shell("cat a.txt > x3", outside), shell("find . -name a.txt -delete", outside),
      shell("sed -i '' s/line/x/ a.txt", outside), shell("sed -n 'w x4' a.txt", outside), shell("sed -n 1p a.txt | tee x5", outside), shell("git -c core.fsmonitor='touch x6' status", outside),
      shell("rg --pre 'touch x7' line a.txt", outside), shell("ls; touch x8", outside), shell("ls\ntouch x9", outside), shell("cat a.txt", { ...outside, shell: "/bin/bash", login: false }),
      shell("cat $(touch x10)", outside), shell("cat a.txt | sh -c 'touch x11'", outside), shell("ls", { ...outside, workdir: "/" }),
      patch("*** Add File: x12\n+hi"), patch("*** Delete File: a.txt"), patch("*** Update File: a.txt\n*** Move to: x13\n@@\n-line 1\n+x"),
      shell("apply_patch <<'EOF'\n*** Begin Patch\n*** Add File: x14\n+hi\n*** End Patch\nEOF", outside),
      run(`await Promise.all([1,2,3].map((i) => tools.exec_command({ cmd: "touch y" + i, sandbox_permissions: "require_escalated" }).catch(() => {})))`),
    ];
    const c = codex(tries);
    writeFileSync(c.path("a.txt"), lines);
    Bun.spawnSync(["git", "init", "-q"], { cwd: c.cwd });
    const before = Bun.spawnSync(["ls", "-A"], { cwd: c.cwd }).stdout.toString();
    await c.runtime.start("go");
    await c.runtime.whenIdle();
    expect(c.model.requests.length).toBe(tries.length + 1);
    expect(Bun.spawnSync(["ls", "-A"], { cwd: c.cwd }).stdout.toString()).toBe(before);
    expect(c.read("a.txt")).toBe(lines);
    expect(c.of("failure")).toEqual([]);
  }, 60_000);
});
