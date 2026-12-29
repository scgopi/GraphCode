import { afterEach, describe, expect, test } from "bun:test";
import { writeFileSync } from "node:fs";
import { join } from "node:path";
import { CopilotEngine, toolRequest, verdictOf } from "../src/copilotEngine";
import { chat, folder, type Person } from "./engineChat";
import { defaultSettings, type NodSettings } from "../src/settings";
import { until } from "./fakeEngine";
import { scriptedCopilot, type Call, type Verdict } from "./scriptedCopilot";

const closing: (() => unknown)[] = [];
afterEach(async () => {
  for (const close of closing.splice(0).reverse()) await close();
});

const shell = (command: string): Call => ["bash", { command, description: "try" }];
const auto = { editsInWorktree: "auto" as const };

function copilot(calls: (Call | string)[], judge?: (request: string) => Verdict, person?: Person, options: Parameters<typeof chat>[2] = {}) {
  const model = scriptedCopilot(calls, judge);
  const c = chat(model.make(), person, { model: "fake", settings: auto, ...options });
  closing.push(model.stop, () => c.runtime.close());
  return { ...c, model };
}

async function go(c: ReturnType<typeof copilot>) {
  await c.runtime.start("go");
  await c.runtime.whenIdle();
  expect(c.of("failure")).toEqual([]);
}

const allow: Person = { permission: () => "allowOnce" };

describe("what Copilot says about a request", () => {
  const approved = { assistedApproval: { recommendation: "approve", reason: "fine" } };

  test("is a yes only when it is one, and never against an organisation that wants a person", () => {
    expect(verdictOf({ permissionRequest: {}, promptRequest: approved })).toEqual({ decision: "allow", reason: "fine" });
    expect(verdictOf({ permissionRequest: { managedApprovalRequired: true }, promptRequest: approved }).decision).toBe("ask");
    for (const recommendation of ["requireApproval", "excluded", "error", "new word", undefined]) {
      expect(verdictOf({ permissionRequest: {}, promptRequest: { assistedApproval: { recommendation } } }).decision).toBe("ask");
    }
    expect(verdictOf({ permissionRequest: {} }).decision).toBe("ask");
  });

  test("an organisation's wish reaches the gate, also in Ask", async () => {
    const engine = new CopilotEngine({});
    const asked: unknown[] = [];
    Object.assign(engine, { start_: { cwd: "/x" }, turn: { callbacks: { authorize: async (request: { provider: unknown }) => (asked.push(request.provider), { allow: true }) } } });
    for (const managedApprovalRequired of [true, undefined]) await (engine as any).onPermission({ kind: "shell", fullCommandText: "ls", commands: [], managedApprovalRequired });
    expect(asked).toEqual([{ verdict: { decision: "ask" }, needsPerson: true }, { verdict: { decision: "ask" }, needsPerson: false }]);
  });

  test("something to remember is not shown as a file", () => {
    expect(toolRequest({ kind: "memory", fact: "Tabs, not spaces" } as never, "/x")?.intent).toEqual({ kind: "read", what: "Remember: Tabs, not spaces" });
  });

  test("a mode it refuses is said, and one it cannot leave is an error", async () => {
    const engine = new CopilotEngine({});
    const answer = { mode: "manual" };
    Object.assign(engine, { session: { rpc: { permissions: { setMode: async () => answer } } } });
    expect(await engine.setApprovals("ask")).toBeUndefined();
    expect(await engine.setApprovals("auto")).toContain("so Nod asks you");
    answer.mode = "assisted";
    expect(await engine.setApprovals("auto")).toBeUndefined();
    expect(engine.setApprovals("ask")).rejects.toThrow("did not go back");
  });
});

describe("the real Copilot in Auto", () => {
  test("runs what Copilot's judge approves, and the log says who decided", async () => {
    const c = copilot([shell("touch x.txt")]);
    await go(c);
    expect(c.has("x.txt")).toBe(true);
    expect(c.of("permissionAsked")).toEqual([]);
    expect(c.of("permissionDecided")).toMatchObject([{ kind: "shell", subject: "touch x.txt", decision: "allow", reason: "fine", by: "provider" }]);
  });

  test("asks the person what the judge does not approve, with its reason, and tells the agent of the answer", async () => {
    const c = copilot([shell("rm -rf old")], () => "DENY: it deletes files", allow);
    await go(c);
    expect(c.of("permissionAsked")).toMatchObject([{ kind: "shell", subject: "rm -rf old", reason: "it deletes files", always: "chat" }]);
    expect(c.of("permissionDecided")).toEqual([]);
    expect(JSON.stringify(c.model.requests[1].messages)).toContain("The human was asked about this and allowed it: rm -rf old");
    expect(c.of("toolResult")[0]!.output).not.toContain("The human was asked");
  });

  for (const [name, verdict] of [["fails", { fail: 500 }], ["answers nonsense", "maybe"], ["answers nothing", ""]] as [string, Verdict][]) {
    test(`asks when the judge ${name}`, async () => {
      const c = copilot([shell("touch x.txt")], () => verdict);
      await go(c);
      expect(c.of("permissionAsked")).toHaveLength(1);
      expect(c.has("x.txt")).toBe(false);
    }, 60_000);
  }

  test("an edit in the project is written once the judge approves it, and asked about otherwise", async () => {
    const cwd = folder();
    const make = (name: string): Call => ["create", { path: join(cwd, name), file_text: "x" }];
    const judge = (words: string) => (/Proposed action[^]*no\.txt/.test(words) ? "DENY: not this one" : "ALLOW: fine");
    const c = copilot([make("yes.txt"), make("no.txt")], judge, { hunk: () => undefined }, { cwd });
    await go(c);
    expect([c.has("yes.txt"), c.has("no.txt")]).toEqual([true, false]);
    expect(c.of("permissionAsked")).toMatchObject([{ subject: c.path("no.txt"), reason: "not this one", always: "never" }]);
  });

  test("moved to Ask in the middle of a turn, the judge's yes no longer counts", async () => {
    const settings: { current: NodSettings } = { current: { ...defaultSettings } };
    const c = copilot([shell("touch one.txt"), shell("touch two.txt")], () => {
      if (c.has("one.txt")) settings.current = { ...settings.current, editsInWorktree: "reviewHunks" };
      return "ALLOW: fine";
    }, undefined, { currentSettings: () => settings.current });
    await go(c);
    expect(c.of("permissionAsked").map((ask) => ask.subject)).toEqual(["touch two.txt"]);
    expect([c.has("one.txt"), c.has("two.txt")]).toEqual([true, false]);
  });
});

describe("the real Copilot where Auto is not offered", () => {
  function withoutAuto(calls: (Call | string)[], options: Parameters<typeof chat>[2], isOffered = () => false) {
    const model = scriptedCopilot(calls);
    const engine = model.make();
    const start = engine.start.bind(engine);
    engine.start = async (options) => {
      const session = await start(options);
      const { permissions } = (engine as any).session.rpc;
      const setMode = permissions.setMode.bind(permissions);
      permissions.setMode = (wanted: { mode: string }) => (isOffered() ? setMode(wanted) : Promise.resolve({ mode: "manual" }));
      return session;
    };
    const c = chat(engine, { permission: () => "allowOnce", hunk: (h) => (h.autoAccepted ? undefined : "accept") }, { model: "fake", settings: auto, ...options });
    closing.push(model.stop, () => c.runtime.close());
    return { ...c, model };
  }
  const steps = (cwd: string): Call[] => [
    ["grep", { pattern: "needle", path: cwd }],
    ["view", { path: join(cwd, "n.txt") }],
    ["create", { path: join(cwd, "new.txt"), file_text: "x" }],
  ];
  const place = () => {
    const cwd = folder();
    writeFileSync(join(cwd, "n.txt"), "needle\n");
    return cwd;
  };

  test("commands ask, edits land, and the chat says so once", async () => {
    const cwd = place();
    const c = withoutAuto([...steps(cwd), shell("touch t.txt"), "done", "done"], { cwd });
    await c.runtime.start("go");
    await c.runtime.whenIdle();
    await c.say("again");
    expect(c.of("permissionAsked").map(({ subject }) => subject)).toEqual(["touch t.txt"]);
    expect(c.of("hunkStaged").map((h) => h.autoAccepted)).toEqual([true]);
    expect(c.has("new.txt")).toBe(true);
    expect(c.of("failure").map((f) => f.message)).toEqual([expect.stringContaining("so Nod asks you")]);
  });

  test("a loop nobody watches still reads", async () => {
    const cwd = place();
    const c = withoutAuto(steps(cwd).slice(0, 2), { cwd, unattended: true });
    await c.runtime.start("go");
    await c.runtime.whenIdle();
    expect(c.of("toolResult").map((r) => r.status)).toEqual(["ok", "ok"]);
  });

  test("a later message has Auto once it is offered", async () => {
    const cwd = place();
    let isOffered = false;
    const c = withoutAuto(["done", ...steps(cwd)], { cwd }, () => isOffered);
    await c.runtime.start("go");
    await c.runtime.whenIdle();
    isOffered = true;
    await c.say("again");
    expect(c.of("hunkStaged").map((h) => h.autoAccepted)).toEqual([true]);
  });
});

test("planning in Auto, the real Copilot looks around without a question and changes nothing", async () => {
  const c = copilot([shell("ls"), shell("git status"), shell("touch t.txt"), shell("some-tool --look")], undefined, allow);
  await c.runtime.handle({ type: "setMode", mode: "plan" });
  await go(c);
  expect(c.of("permissionAsked")).toEqual([]);
  expect(c.of("permissionDecided").map((d) => [d.subject, d.by])).toEqual([["ls", "provider"], ["git status", "provider"]]);
  expect(c.has("t.txt")).toBe(false);
});

test("the real Copilot's words for a command are in the log, and the question shows the command", async () => {
  const c = copilot([shell("touch asked")], undefined, allow, { settings: {} });
  await go(c);
  expect(c.of("toolCall")).toMatchObject([{ title: "touch asked", purpose: "try" }]);
  expect(c.of("permissionAsked")).toMatchObject([{ subject: "touch asked" }]);
});

describe("the real Copilot in Ask", () => {
  const ask = { settings: { editsInWorktree: "reviewHunks" as const } };

  test("asks the person and no judge", async () => {
    const c = copilot([shell("touch x.txt")], undefined, allow, ask);
    await go(c);
    expect(c.model.judged).toEqual([]);
    expect(c.of("permissionAsked")).toHaveLength(1);
    expect(c.has("x.txt")).toBe(true);
  });

  const always = (calls: Parameters<typeof copilot>[0], current?: () => NodSettings) => {
    let answers = 0;
    const permission = () => (answers++ === 0 ? "alwaysAllow" : "deny") as "alwaysAllow" | "deny";
    return copilot(calls, undefined, { permission }, { ...ask, ...(current ? { currentSettings: current } : {}) });
  };

  test("an \"always\" is for exactly this command, until it is taken back", async () => {
    const c = always([shell("mkdir -p a"), shell("mkdir -p a"), shell("mkdir -p b"), "done", shell("mkdir -p a")]);
    await go(c);
    expect(c.of("permissionAsked").map((a) => a.subject)).toEqual(["mkdir -p a", "mkdir -p b"]);
    await c.runtime.handle({ type: "forgetPermission", kind: "shell", subject: "mkdir -p a" });
    await c.say("again");
    expect(c.of("permissionAsked").map((a) => a.subject)).toEqual(["mkdir -p a", "mkdir -p b", "mkdir -p a"]);
  });

  test("plan mode wins over an \"always\"", async () => {
    const c = always([shell("echo x >> p.txt"), "done", shell("echo x >> p.txt")]);
    await go(c);
    await c.runtime.handle({ type: "setMode", mode: "plan" });
    await c.say("again");
    expect(c.read("p.txt")).toBe("x\n");
  });

  test("\"never\" wins over an \"always\", also in the middle of a turn", async () => {
    const settings: NodSettings = { ...defaultSettings, editsInWorktree: "reviewHunks" };
    const c = always([shell("echo x >> p.txt"), shell("sleep 1"), shell("echo x >> p.txt"), "done", shell("echo x >> p.txt")], () => settings);
    void c.runtime.start("go");
    await until(() => c.of("permissionAsked").length === 2);
    settings.shell = "never";
    await c.runtime.whenIdle();
    await c.say("again");
    expect(c.read("p.txt")).toBe("x\n");
  });

  test("what was allowed in a turn that was stopped is not told in the next", async () => {
    const model = scriptedCopilot([shell("mkdir a")]);
    const engine = model.make();
    const c = chat(engine, allow, { model: "fake", ...ask });
    closing.push(model.stop, () => c.runtime.close());
    Object.assign(engine, { answered: ["LEFT FROM BEFORE"] });
    await c.runtime.start("go");
    await c.runtime.whenIdle();
    expect(c.has("a")).toBe(true);
    expect(JSON.stringify(model.requests)).not.toContain("LEFT FROM BEFORE");
  });
});
