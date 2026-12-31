import { afterEach, describe, expect, setDefaultTimeout, test } from "bun:test";
import { existsSync, lstatSync, mkdirSync, readlinkSync, renameSync, symlinkSync, writeFileSync, readFileSync } from "node:fs";
import { join } from "node:path";
import { isReading, shellWords, shownCommand, unwrap } from "../src/codexApprovals";
import { CodexEngine, turnFailure } from "../src/codexEngine";
import { prepareCodexHome } from "../src/codexHome";
import { LinkedCodexSignIn } from "./linkedSignIn";
import { serveGraphcodeTools } from "../src/mcpHttp";
import { applyUnified, editsOf } from "../src/patch";
import { folder, type Person } from "./engineChat";
import { tick, until } from "./fakeEngine";
import { standInCodex, type StandIn } from "./standInCodex";

setDefaultTimeout(30_000);

const open: { runtime: { close(): Promise<unknown> } }[] = [];
afterEach(async () => {
  for (const { runtime } of open.splice(0)) await runtime.close();
});

function codex(standIn: StandIn = {}, person?: Person, options?: Parameters<typeof standInCodex>[2]) {
  const c = standInCodex(standIn, person, options);
  open.push(c);
  return c;
}

async function said(c: ReturnType<typeof codex>, first = "go") {
  await c.runtime.start(first);
  await c.runtime.whenIdle();
  return c;
}

const allow: Person = { permission: () => "allowOnce", hunk: () => "accept" };

describe("before Codex is told anything", () => {
  test("a missing sign-in is said, and nothing is sent", async () => {
    const c = await said(codex({ account: null }));
    expect(c.of("failure")[0]).toMatchObject({ kind: "signInExpired", message: expect.stringContaining("codex login") });
    expect(c.sent("thread/start")).toEqual([]);
  });

  test("a sign-in in the Keychain has words of its own", async () => {
    const c = codex({ account: null });
    (c.engine as any).signIn = new LinkedCodexSignIn(join(c.place, "keychain"));
    await said(c);
    expect(c.of("failure")[0]?.message).toContain("Keychain");
  });

  test("the engine starts Codex with what the sign-in says, and nothing else", async () => {
    const c = codex({ turn: ({ say }) => say(`${process.env.PLAN_KEY} ${process.argv.slice(2).join(" ")}`) });
    (c.engine as any).signIn = { prepare: () => {}, args: ["-c", "x=1"], environment: { PLAN_KEY: "k" }, missing: async () => new Error("never") };
    await said(c);
    expect(c.of("turnEnded")[0]?.summary).toBe("k app-server -c x=1");
  });

  const user = (home: string) => ({ name: { type: "user", file: `${home}/config.toml` }, config: {} });
  test.each([
    ["an administrator's", { name: { type: "mdm", domain: "d", key: "k" }, config: {} }],
    ["a company's", { name: { type: "enterpriseManaged", id: "1", name: "Acme" }, config: {} }],
    ["the whole Mac's", { name: { type: "system", file: "/etc/codex/config.toml" }, config: { approval_policy: "never" } }],
    ["a trusted project's", { name: { type: "project", dotCodexFolder: "/x/.codex" }, config: {} }],
    ["another home's", user("/somewhere/else")],
  ])("%s settings stop it", async (_, layer) => {
    const c = await said(codex({ layers: [layer] }));
    expect(c.of("failure")[0]).toMatchObject({ kind: "engineUnavailable", message: expect.stringContaining("administrator") });
    expect(c.sent("thread/start")).toEqual([]);
  });

  test.each([
    { approvalPolicy: "on-request" },
    { approvalsReviewer: "auto_review" },
    { sandbox: { type: "workspaceWrite", networkAccess: false } },
    { sandbox: { type: "readOnly", networkAccess: true } },
  ])("a conversation that is not held to asking is not used: %o", async (thread) => {
    const c = await said(codex({ thread }));
    expect(c.of("failure")[0]).toMatchObject({ kind: "engineUnavailable", message: expect.stringContaining("did not agree to ask") });
    expect(c.sent("turn/start")).toEqual([]);
    await expect(c.engine.ask("a question")).rejects.toThrow("did not agree to ask");
  });

  test("it is asked for the strictest settings, each server for every call", async () => {
    const c = await said(codex({}, {}, { mcpServers: { "my docs": { type: "http", url: "http://x/" }, old: { type: "sse", url: "http://y/" }, run: { command: "x", env: { A: "1" } } } }));
    const [start] = c.sent("thread/start");
    expect(start).toMatchObject({ approvalPolicy: "untrusted", approvalsReviewer: "user", sandbox: "read-only" });
    expect(Object.keys(start.config.mcp_servers)).toEqual(["graphcode", "my_docs", "run"]);
    expect(Object.values(start.config.mcp_servers).map((s: any) => s.default_tools_approval_mode)).toEqual(["approve", "prompt", "prompt"]);
  });
});

describe("the folder Codex runs in", () => {
  const made = () => {
    const place = folder();
    const [home, person] = [join(place, "home"), join(place, "person")];
    mkdirSync(home);
    mkdirSync(person);
    return { home, person };
  };

  test("has nothing that could allow a command, and helper agents are off", () => {
    const { home, person } = made();
    mkdirSync(join(home, "rules"));
    for (const name of ["rules/default.rules", "hooks.json", "AGENTS.md", "config.toml"]) writeFileSync(join(home, name), "allow");
    prepareCodexHome(home);
    expect(["rules", "hooks.json", "AGENTS.md"].filter((name) => existsSync(join(home, name)))).toEqual([]);
    const settings = readFileSync(join(home, "config.toml"), "utf8");
    for (const line of ['approvals_reviewer = "user"', 'sandbox_mode = "read-only"', "[agents]\nenabled = false", "hooks = false", "plugins = false", "guardian_approval = false"]) expect(settings).toContain(line);
  });

  test("a settings file that is a link is replaced, not written through", () => {
    const { home, person } = made();
    writeFileSync(join(person, "config.toml"), "theirs");
    symlinkSync(join(person, "config.toml"), join(home, "config.toml"));
    prepareCodexHome(home);
    expect(readFileSync(join(person, "config.toml"), "utf8")).toBe("theirs");
    renameSync(join(home, "config.toml"), join(person, "same.toml"));
    symlinkSync(join(person, "same.toml"), join(home, "config.toml"));
    prepareCodexHome(home);
    expect(lstatSync(join(home, "config.toml")).isSymbolicLink()).toBe(false);
  });

  test("links the sign-in and its locks, and follows a person who moved them", () => {
    const { home, person } = made();
    writeFileSync(join(home, "auth.json"), "a copy");
    new LinkedCodexSignIn("/earlier").prepare(home);
    new LinkedCodexSignIn(person).prepare(home);
    expect(["auth.json", "auth.lock", "auth.json.lock"].map((name) => readlinkSync(join(home, name)))).toEqual(["auth.json", "auth.lock", "auth.json.lock"].map((name) => join(person, name)));
  });
});

describe("a command", () => {
  test("is shown as the person would type it, with its folder when that is another one", () => {
    expect(unwrap(`/bin/zsh -lc 'echo '\\''hi'\\'' > "a b"'`)).toBe(`echo 'hi' > "a b"`);
    expect(unwrap(`/bin/bash -c "ls \\$HOME"`)).toBe("ls $HOME");
    expect(unwrap("/tmp/zsh -lc ls")).toBe("/tmp/zsh -lc ls");
    expect(unwrap("/bin/zsh -lc ls extra")).toBe("/bin/zsh -lc ls extra");
    expect(shownCommand("/bin/zsh -lc ls", "/", folder())).toBe("cd '/' && ls");
    expect(shellWords("a 'b")).toBeUndefined();
  });

  test("counts as reading only when it can do nothing else", () => {
    expect(["cat a", "ls -la src", "rg foo | head -5", "sed -n 1,20p a.txt", "sed -n '3p' src/a.ts | head -2", "sed -n '1,3p;26,30p' a"].filter((c) => !isReading(c, "/work"))).toEqual([]);
    const others = ["git status", "sed -n 'w x' a", "sed -n 1p a > b", "sed -n 1p;ls a", "sed -n '1p;w x' a", "sed -i s/a/b/ a", "sed -n 1p -i a", "sed -n 1p '-i' a", "sed -n 1p a | sh", "cat a; rm a", "cat $(x)", "find . -delete", "rg --pre x y", "ls | git hash-object -w a", "cd '/' && ls", "FOO=1 ls", "write_stdin --session-id 1 'ls'"];
    expect(others.filter((c) => isReading(c, "/work"))).toEqual([]);
  });

  test("that leaves the sandbox is asked about once, unless it is another command", async () => {
    const c = await said(codex({
      turn: async ({ ask, notify, cwd }) => {
        const item = { type: "commandExecution", id: "c1", command: "touch a", cwd, source: "agent" };
        notify("item/started", { item });
        const one = (command: string, approvalId?: string) => ask("item/commandExecution/requestApproval", { itemId: "c1", kind: "command", command, cwd, approvalId });
        await one("touch a");
        await one("touch a", "sandbox-retry:1");
        await one("touch a", "another");
        await one("touch b", "sandbox-retry:2");
      },
    }, allow));
    expect(c.of("permissionAsked").map((a) => a.subject)).toEqual(["touch a", "touch a", "touch b"]);
  });

  test("a host is asked about as the network, typing into a terminal as a command", async () => {
    const c = await said(codex({
      turn: async ({ ask, cwd }) => {
        await ask("item/commandExecution/requestApproval", { itemId: "c", command: "curl x", cwd, networkApprovalContext: { host: "example.com", protocol: "https" } });
        await ask("item/commandExecution/requestApproval", { itemId: "c", kind: "writeStdin", command: "write_stdin --session-id 4 'rm x'", cwd });
      },
    }));
    expect(c.of("permissionAsked").map((a) => [a.kind, a.subject])).toEqual([["network", "https://example.com"], ["shell", "write_stdin --session-id 4 'rm x'"]]);
  });

  test("that Nod cannot see is refused", async () => {
    const c = await said(codex({ turn: async ({ ask, cwd }) => void (await ask("item/commandExecution/requestApproval", { itemId: "c", cwd })) }, allow));
    expect(c.received().find((m) => m.id === 1000).result).toEqual({ decision: "decline" });
  });
});

describe("what Codex asks outside the chat's own turn", () => {
  test("is refused, from another conversation or when nothing runs", async () => {
    const c = codex({
      turn: async ({ ask, notify, sleep }) => {
        await ask("item/commandExecution/requestApproval", { threadId: "other", itemId: "x", command: "touch a" });
        notify("turn/completed", { turn: { id: "turn-0", status: "completed" } });
        await sleep(50);
        await ask("item/fileChange/requestApproval", { itemId: "x" });
        await ask("item/permissions/requestApproval", { permissions: { fileSystem: { write: ["/"] } } });
        await ask("mcpServer/elicitation/request", { serverName: "graphcode", _meta: { codex_approval_kind: "mcp_tool_call", tool_name: "ask" } });
        await ask("applyPatchApproval", {});
      },
    }, allow);
    await said(c);
    await until(() => c.received().filter((m) => m.id >= 1000).length === 5);
    expect(c.received().filter((m) => m.id >= 1000).map((m) => m.result ?? m.error.code)).toEqual([
      { decision: "cancel" }, { decision: "cancel" }, { permissions: {}, scope: "turn" }, { action: "decline", content: null, _meta: null }, -32601,
    ]);
    expect(c.of("permissionAsked")).toEqual([]);
  });

  test("a server that asks for words of its own gets none", async () => {
    const c = await said(codex({ turn: async ({ ask }) => void (await ask("mcpServer/elicitation/request", { serverName: "docs", mode: "form", message: "Your password?" })) }, allow));
    expect(c.received().find((m) => m.id === 1000).result.action).toBe("decline");
  });

  test("a question goes to the person and back", async () => {
    const c = codex({ turn: async ({ ask, say }) => say(JSON.stringify(await ask("item/tool/requestUserInput", { questions: [{ id: "q", question: "Which?", options: [{ label: "A", description: "first" }] }] }))) });
    await c.runtime.start("go");
    await until(() => c.of("questionAsked").length === 1);
    expect(c.of("questionAsked")[0]?.questions).toEqual([{ id: "q", text: "Which?", multiple: false, options: [{ label: "A", detail: "first" }] }]);
    await c.runtime.handle({ type: "answerQuestion", askID: c.of("questionAsked")[0]!.askID, answers: [{ questionID: "q", choices: ["A"] }] });
    await c.runtime.whenIdle();
    expect(c.of("turnEnded")[0]?.summary).toBe('{"answers":{"q":{"answers":["A"]}}}');
  });
});

describe("an edit", () => {
  test("that cannot be shown whole is refused whole", async () => {
    const c = codex({
      turn: async ({ edit, cwd }) => {
        const good = { path: `${cwd}/new.txt`, kind: { type: "add" }, diff: "hi\n" };
        await edit("e1", [good, { path: `${cwd}/a.txt`, kind: { type: "update" }, diff: "@@ -1 +1 @@\n-not there\n+x\n" }]);
        await edit("e2", []);
        await edit("e3", [good], { params: { grantRoot: "/" } });
        await edit("e4", [good, { path: `${cwd}/b`, kind: { type: "something new" }, diff: "" }]);
      },
    }, allow);
    writeFileSync(c.path("a.txt"), "one\n");
    await said(c);
    expect(c.of("hunkStaged")).toEqual([]);
    expect(c.received().filter((m) => m.id >= 1000).map((m) => m.result.decision)).toEqual(["decline", "decline", "decline", "decline"]);
    expect(c.sent("turn/steer")[0].input[0].text).toContain("could not show this whole edit");
  });

  test("of a file that changed while it was reviewed is refused", async () => {
    const c = codex({ turn: async ({ edit, cwd }) => void (await edit("e", [{ path: `${cwd}/a.txt`, kind: { type: "update" }, diff: "@@ -1 +1 @@\n-one\n+two\n" }], { write: { [`${cwd}/a.txt`]: "two\n" } })) }, {
      hunk: () => (writeFileSync(c.path("a.txt"), "theirs\n"), "accept"),
    });
    writeFileSync(c.path("a.txt"), "one\n");
    await said(c);
    expect(c.read("a.txt")).toBe("theirs\n");
  });

  test.each([
    ["a command nobody approved", async (t: any) => void (await t.command("c", "touch a", { isUnasked: true })), "without asking"],
    ["an edit nobody approved", async (t: any) => void (await t.edit("e", [{ path: "a", kind: { type: "add" }, diff: "" }], { isUnasked: true })), "without asking"],
    ["a file that is not as approved", async (t: any) => void (await t.edit("e", [{ path: `${t.cwd}/n.txt`, kind: { type: "add" }, diff: "hi\n" }], { write: { [`${t.cwd}/n.txt`]: "other\n" } })), "n.txt is not what you approved"],
  ])("%s stops the turn and is said", async (_, turn, words) => {
    const c = await said(codex({ turn }, allow));
    expect(c.of("failure")[0]?.message).toContain(words);
    await until(() => c.sent("turn/interrupt").length === 1);
  });

  test("a turn that is over before the answer to its start is stopped once", async () => {
    const c = await said(codex({ isAtOnce: true, turn: async ({ command }) => void (await command("c", "touch a", { isUnasked: true })) }, allow));
    await until(() => c.sent("turn/interrupt").length > 0);
    await tick(200);
    expect(c.sent("turn/interrupt")).toHaveLength(1);
  });

  test("a turn that is said to begin twice is stopped once", async () => {
    const c = await said(
      codex({
        turn: async ({ command, notify, sleep }) => {
          await command("c", "touch a", { isUnasked: true });
          await sleep(200);
          notify("turn/started", { turn: { id: "turn-0" } });
          await sleep(200);
        },
      }, allow),
    );
    expect(c.sent("turn/interrupt")).toHaveLength(1);
  });

  test("is worked out exactly or not at all", () => {
    const before = "a\nb\nc\nd\n";
    expect(applyUnified(before, "@@ -2,1 +2,2 @@\n-b\n+B\n+B2\n@@ -4 +5 @@\n-d\n+D\n\\ No newline at end of file\n")).toBe("a\nB\nB2\nc\nD");
    expect(applyUnified(before, "@@ -2,0 +3,1 @@\n+new\n")).toBe("a\nb\nnew\nc\nd\n");
    expect(applyUnified("", "@@ -0,0 +1 @@\n+x\n")).toBe("x\n");
    for (const wrong of ["@@ -3 +3 @@\n-b\n+B\n", "@@ -2,2 +2 @@\n-b\n", "garbage", "@@ -9 +9 @@\n-b\n+B\n", "@@ -2 +2 @@\n?b\n", "@@ -2,1 +2,0 @@\n b\n"]) expect(applyUnified(before, wrong)).toBeUndefined();
    expect(applyUnified(undefined, "")).toBeUndefined();
  });

  test("that moves a file deletes one and makes another", () => {
    const path = join(folder(), "a");
    writeFileSync(path, "x\n");
    const move = { path, kind: { type: "update" as const, move_path: "/b" } };
    expect(editsOf({ ...move, diff: "@@ -1 +1 @@\n-x\n+y\n\n\nMoved to: /b" })).toEqual([{ path, after: undefined }, { path: "/b", after: "y\n" }]);
    expect(editsOf({ ...move, diff: "\n\nMoved to: /b" })).toEqual([{ path, after: undefined }, { path: "/b", after: "x\n" }]);
    expect(editsOf({ ...move, diff: "\n\nMoved to: /c" })).toBeUndefined();
  });
});

describe("a turn", () => {
  test("that does not stop when asked ends with the program", async () => {
    const c = codex({ silent: ["turn/interrupt"], turn: async ({ sleep, text }) => void (text === "go" && (await sleep(60_000))) });
    await c.runtime.start("go");
    await until(() => c.sent("turn/start").length === 1);
    const began = Date.now();
    await c.runtime.stop();
    await c.runtime.whenIdle();
    expect(Date.now() - began).toBeLessThan(12_000);
    expect(c.of("turnEnded")[0]?.stopped).toBe(true);
    await c.say("again");
    expect(c.sent("thread/resume").length).toBe(1);
    expect(c.of("turnEnded").length).toBe(2);
  }, 30_000);

  test("a steer that comes too late for the turn is said in one of its own", async () => {
    const c = codex({ refuses: { "turn/steer": "no active turn" }, turn: async ({ command, say, text }) => void (text.includes("LATE") ? say("heard") : await command("c", "touch a")) }, {
      permission: () => "allowOnce", afterPermission: () => c.runtime.send("LATE", "steer"),
    });
    const engine = c.engine as any;
    const call = engine.call.bind(engine);
    const refusals: string[] = [];
    engine.call = (...asked: unknown[]) => call(...asked).catch((error: Error) => {
      refusals.push(error.message);
      throw error;
    });
    await said(c);
    expect(refusals).toEqual(["no active turn"]);
    expect(c.sent("turn/start").length).toBe(2);
    expect(c.of("turnEnded").length).toBe(1);
    expect(c.of("turnEnded")[0]?.summary).toBe("heard");
  }, 30_000);

  test("a steer that Codex never answers for is said again, as something it may have seen", async () => {
    const c = codex({ silent: ["turn/steer"], turn: async ({ command, say, text }) => void (text.includes("LATE") ? say("heard") : await command("c", "touch a")) }, {
      permission: () => "allowOnce", afterPermission: () => c.runtime.send("LATE", "steer"),
    });
    await said(c);
    expect(c.sent("turn/start")).toHaveLength(2);
    expect(c.sent("turn/start")[1].input.map(({ text }: any) => text).join("\n")).toContain("[graphcode] You may have seen this already:\n");
    expect(JSON.stringify(c.sent("turn/start")[1].input).split("LATE")).toHaveLength(2);
    expect(c.of("turnEnded").length).toBe(1);
  }, 30_000);

  test.each([
    ["refused before a stop", "goes on", true],
    ["refused before a stop", "is resumed", true],
    ["never answered before a stop", "is resumed", true],
    ["refused before the process ended", "is resumed", false],
  ])("what Codex %s is said once when the chat %s", async (what, how, isStopped) => {
    const c = codex({
      ...(what.startsWith("never") ? { silent: ["turn/steer", "turn/interrupt"] } : { refuses: { "turn/steer": "no active turn" } }),
      turn: async ({ command, sleep, text }) => {
        if (!/\bgo\b/.test(text)) return;
        await command("c", "touch a");
        await sleep(20_000);
      },
    }, { permission: () => "allowOnce", afterPermission: () => c.runtime.send("[graphcode] letter", "steer") });
    await c.runtime.start("go");
    await until(() => c.sent("turn/steer").length === 1, 10_000);
    if (isStopped) {
      await c.runtime.stop();
      await c.runtime.whenIdle();
    }
    let next = c;
    if (how === "is resumed") {
      await c.runtime.close();
      next = codex({}, undefined, { cwd: c.cwd, stateDir: c.stateDir, resume: c.of("sessionStarted")[0]!.conversationID });
      await next.runtime.start();
      await next.runtime.whenIdle();
      expect(next.sent("turn/start")).toHaveLength(isStopped ? 0 : 1);
    }
    const before = next === c ? 1 : 0;
    await next.say("next");
    await next.say("and on");
    const letters = next.sent("turn/start").slice(before).map((sent) => JSON.stringify(sent.input).split("letter").length - 1);
    expect(letters).toEqual(isStopped ? [1, 0] : [1, 0, 0]);
  }, 40_000);

  test("counts only what this chat used, and never less than before", async () => {
    const c = codex({
      turn: ({ notify }, index) => {
        const report = (total: number, last: number) => notify("thread/tokenUsage/updated", { tokenUsage: { total: { inputTokens: total, outputTokens: 0, totalTokens: total }, last: { inputTokens: last, outputTokens: 0, totalTokens: last }, modelContextWindow: 1000 } });
        if (index === 0) { report(5000, 100); report(5000, 100); report(5200, 200); }
        else report(300, 300);
      },
    });
    await said(c);
    await c.say("more");
    expect(c.of("usage").map((u) => u.inputTokens)).toEqual([100, 100, 300, 300]);
  });

  test("does not count what the conversation had used before", async () => {
    const c = codex({
      turn: async ({ notify, sleep }, index) => {
        const report = (total: number, last: number) => notify("thread/tokenUsage/updated", { tokenUsage: { total: { inputTokens: total, outputTokens: 0, totalTokens: total }, last: { inputTokens: last, outputTokens: 0, totalTokens: last }, modelContextWindow: 1000 } });
        if (index === 1) return report(9050, 50);
        notify("turn/completed", { turn: { id: "turn-0", status: "completed" } });
        await sleep(50);
        report(9000, 100);
      },
    });
    await said(c);
    await Bun.sleep(300);
    await c.say("more");
    expect(c.of("usage").map((u) => u.inputTokens)).toEqual([50]);
  });

  test("sent while the chat still opens waits for that one start", async () => {
    const c = codex();
    const started = c.runtime.start();
    c.runtime.send("early", "queue");
    await started;
    await c.runtime.whenIdle();
    expect(c.of("failure")).toEqual([]);
    expect(c.sent("initialize").length).toBe(1);
    expect(c.of("sessionStarted").length).toBe(1);
    expect(c.of("turnEnded").length).toBe(1);
  });

  test("edited after the program ended starts it again first", async () => {
    const c = await said(codex());
    process.kill((c.engine as any).rpc.child.pid, "SIGKILL");
    await until(() => !c.engine.isReady);
    await c.runtime.handle({ type: "editMessage", turn: 1, text: "again", attachments: [] });
    await c.runtime.whenIdle();
    expect(c.of("failure")).toEqual([]);
    expect(c.of("turnEnded").length).toBe(2);
  });

  test("that is stopped takes its running command with it", async () => {
    const c = codex({
      turn: async ({ ask, cwd, sleep }) => {
        await ask("item/commandExecution/requestApproval", { itemId: "c", command: "sleep 30", cwd });
        const { spawn } = await import("node:child_process");
        const { writeFileSync } = await import("node:fs");
        writeFileSync(`${cwd}/pid`, String(spawn("sleep", ["30"], { stdio: "ignore" }).pid));
        await sleep(1500);
      },
    }, allow);
    await c.runtime.start("go");
    await until(() => c.has("pid") && c.read("pid") !== "");
    await c.runtime.stop();
    await until(() => Bun.spawnSync(["ps", "-o", "stat=", "-p", c.read("pid")]).stdout.toString().replace(/^Z.*/, "").trim() === "", 1000);
  });

  test("ends when the program does, and the next message starts it again", async () => {
    const c = await said(codex({ turn: ({ text }) => void (text === "go" && process.kill(process.pid, "SIGKILL")) }));
    expect(c.of("failure")[0]).toMatchObject({ kind: "engineError", message: expect.stringContaining("ended by itself") });
    await c.say("again");
    expect(c.of("failure").length).toBe(1);
    expect(c.sent("thread/resume")[0]).toMatchObject({ threadId: "thread-1", approvalPolicy: "untrusted" });
  });

  test("refused for its sign-in makes the next message start Codex anew", async () => {
    const c = await said(codex({ turn: ({ notify, text }) => void (text === "go" && notify("turn/completed", { turn: { id: "turn-0", status: "failed", error: { message: "x", codexErrorInfo: "unauthorized" } } })) }));
    expect(c.of("failure")[0]?.kind).toBe("signInExpired");
    await c.say("again");
    expect(c.sent("initialize").length).toBe(2);
    expect(c.of("failure").length).toBe(1);
  });

  test("goes back to a message by copying what came before it", async () => {
    const c = await said(codex());
    await c.say("two");
    await c.runtime.handle({ type: "editMessage", turn: 2, text: "two again", attachments: [] });
    await c.runtime.whenIdle();
    expect(c.sent("thread/fork")[0]).toMatchObject({ threadId: "thread-1", lastTurnId: "turn-0", approvalPolicy: "untrusted" });
    expect(c.sent("turn/start").at(-1)).toMatchObject({ threadId: "fork-2" });
  });

  test("a conversation Codex lost goes on in a new one, and the chat says so", async () => {
    const before = await said(codex(), "the word is heron");
    await before.runtime.close();
    const c = codex({ refuses: { "thread/resume": "no rollout found for thread id thread-1" } }, {}, { cwd: before.cwd, stateDir: before.stateDir, resume: "thread-1" });
    await said(c, "and now?");
    expect(c.of("failure").map((r) => r.message)).toEqual([expect.stringContaining("no longer has the conversation")]);
    expect(c.sent("thread/start").length).toBe(1);
    expect(c.of("sessionStarted").at(-1)).toMatchObject({ resumed: false });
    expect(JSON.stringify(c.sent("turn/start").at(-1))).toContain("the word is heron");
    expect(c.of("turnEnded").length).toBeGreaterThan(0);
  });

  test("any other refusal leaves the conversation as it is", async () => {
    const before = await said(codex(), "the word is heron");
    await before.runtime.close();
    const c = codex({ refuses: { "thread/resume": "the disk is full" } }, {}, { cwd: before.cwd, stateDir: before.stateDir, resume: "thread-1" });
    await said(c, "and now?");
    expect(c.of("failure").at(-1)?.message).toContain("the disk is full");
    expect(c.sent("thread/start")).toEqual([]);
  });

  test("one nobody wrote in begins anew", async () => {
    const c = await said(codex({ refuses: { "thread/resume": "no rollout found for thread id x" } }, {}, { resume: "x" }));
    expect(c.of("failure")).toEqual([]);
    expect(c.sent("thread/start").length).toBe(1);
  });
});

describe("a question without a chat", () => {
  test("may use no tool", async () => {
    const c = codex({ turn: async ({ command, say }) => say(await command("c", "touch a")) }, allow);
    (c.engine as any).start_ = undefined;
    expect(await c.engine.ask("a question", "default")).toBe("cancel");
    expect(c.sent("thread/start")[0]).toMatchObject({ ephemeral: true, approvalPolicy: "untrusted", sandbox: "read-only" });
  });

  test("lists the models a person may choose, and the efforts Nod knows", async () => {
    const c = codex();
    expect(await c.engine.listModels()).toEqual([{ id: "model-a", name: "A", levels: ["low"] }, { id: "model-b", name: "B", levels: [] }]);
    await said(c);
    expect(await c.engine.efforts()).toEqual(["low"]);
    await c.engine.setModel("default");
    await c.say("two");
    expect(c.sent("turn/start").at(-1).model).toBe("model-b");
  });

  test("tells the agent its real model with the first message, and again after a change or when it may be lost", async () => {
    const told = (c: ReturnType<typeof codex>) => c.sent("turn/start").map(({ model, input }) => {
      const notes = input.filter(({ text }: any) => text.startsWith("[graphcode]"));
      expect(input.at(-1).text).not.toContain("[graphcode]");
      for (const { text } of notes) expect(text).toContain(`${model}.`);
      return notes.length === 0 ? "" : /was changed/.test(notes[0].text) ? "changed" : "is";
    });
    const c = await said(codex({ turn: ({ notify, say }, index) => (index === 3 ? notify("item/completed", { item: { type: "contextCompaction", id: "c" } }) : say("ok")) }));
    await c.say("two");
    await c.engine.setModel("model-b");
    await c.say("three");
    await c.say("four, which is compacted");
    await c.say("five");
    await c.engine.rewind(c.engine.mark!);
    await c.say("six");
    expect(told(c)).toEqual(["is", "", "changed", "", "is", "is"]);
    expect(c.of("userMessage").every(({ text }) => !text.includes("graphcode"))).toBe(true);
    const refused = await said(codex({ refuses: { "turn/start": "not now" } }));
    await refused.say("again");
    expect(told(refused)).toEqual(["is", "is"]);
  });

  test("a sign-in that ended has the same words however Codex says it", () => {
    for (const codexErrorInfo of ["unauthorized", { responseStreamConnectionFailed: { httpStatusCode: 401 } }]) expect(turnFailure({ message: "x", codexErrorInfo }).kind).toBe("signInExpired");
    expect(turnFailure({ message: "x", codexErrorInfo: "contextWindowExceeded" }).kind).toBe("contextFull");
    expect(turnFailure({ message: "You have hit your limit.", codexErrorInfo: "usageLimitExceeded" })).toEqual({ kind: "engineError", message: "You have hit your limit." });
  });
});

test("the engine is never used by a loop nobody watches", async () => {
  const engine = new CodexEngine({ unattended: true, at: { isSwitchedOn: () => true, find: () => "/nowhere", version: async () => "0.180.0" } });
  await engine.start({ cwd: "/" });
  expect((await engine.runTurn("x", [], {} as never)).failure?.kind).toBe("engineUnavailable");
});

test("a copy that Codex cannot make is for the caller to know", async () => {
  const c = codex({ refuses: { "thread/fork": "no rollout found" } });
  await expect(c.engine.start({ cwd: c.cwd, forkFrom: "gone" })).rejects.toThrow("no rollout found");
  await c.engine.close();
});

test("Nod's tools answer only the program that was told the key", async () => {
  const { url, authorization, stop } = serveGraphcodeTools([]);
  const body = JSON.stringify({ jsonrpc: "2.0", id: 1, method: "tools/list" });
  const ask = (headers: Record<string, string>) => fetch(url, { method: "POST", body, headers }).then(({ status }) => status);
  expect([await ask({}), await ask({ authorization: authorization.replace(/.$/, "!") }), await ask({ authorization })]).toEqual([401, 401, 200]);
  stop();
});
