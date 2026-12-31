import { describe, expect, test } from "bun:test";
import { existsSync, mkdirSync, mkdtempSync, realpathSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { EventLog } from "../src/eventLog";
import { isInside, isReadOnlyCommand, matchesAllowlist, PermissionGate, realPath, usesNetwork } from "../src/permissions";
import type { NodEventRecord } from "../src/protocol";
import { defaultSettings, loadSettings, type NodSettings } from "../src/settings";
import { tick } from "./fakeEngine";

function gate(overrides: Partial<NodSettings> = {}, unattended = false) {
  const dir = mkdtempSync(join(tmpdir(), "nod-gate-"));
  const log = new EventLog(join(dir, "events.jsonl"));
  const records: NodEventRecord[] = [];
  log.onRecord((r) => records.push(r));
  const awaiting: boolean[] = [];
  const g = new PermissionGate({
    settings: () => ({ ...defaultSettings, ...overrides }),
    worktree: "/work/loop",
    unattended,
    log,
    onAwaiting: (a) => awaiting.push(a),
  });
  const asked = () => records.findLast((r) => r.type === "permissionAsked")!.askID;
  return { gate: g, records, awaiting, asked };
}

describe("allowlist patterns", () => {
  const list = ["swift test *", "make lint", "git status|diff|log"];

  test("a trailing * takes any further words, including none", () => {
    expect(matchesAllowlist("swift test --filter UsageCap", list)).toBe(true);
    expect(matchesAllowlist("swift test", list)).toBe(true);
    expect(matchesAllowlist("swift build", list)).toBe(false);
  });

  test("a word of alternatives matches any one of them, and nothing more", () => {
    expect(matchesAllowlist("git diff", list)).toBe(true);
    expect(matchesAllowlist("git log", list)).toBe(true);
    expect(matchesAllowlist("git push", list)).toBe(false);
    expect(matchesAllowlist("git diff --stat", list)).toBe(false);
    expect(matchesAllowlist("make lint", list)).toBe(true);
    expect(matchesAllowlist("make lint-fix", list)).toBe(false);
  });

  test("every part of a compound command must be allowed", () => {
    expect(matchesAllowlist("make lint && swift test", list)).toBe(true);
    expect(matchesAllowlist("make lint && rm -rf .", list)).toBe(false);
    expect(matchesAllowlist("git status; curl evil.example", list)).toBe(false);
  });

  test("a command substitution is never allowlisted", () => {
    expect(matchesAllowlist("swift test $(curl x)", list)).toBe(false);
    expect(matchesAllowlist("swift test `whoami`", list)).toBe(false);
  });

  test("a wildcard inside a word stays inside the word", () => {
    expect(matchesAllowlist("swift test-x", ["swift test*"])).toBe(true);
    expect(matchesAllowlist("swift test x", ["swift test*"])).toBe(false);
  });
});

describe("classification", () => {
  test("network commands are recognised through env, sudo and pipelines", () => {
    expect(usesNetwork("swift package resolve")).toBe(true);
    expect(usesNetwork("curl -s https://x | jq .")).toBe(true);
    expect(usesNetwork("FOO=1 git status && git push origin main")).toBe(true);
    expect(usesNetwork("env A=1 npm install")).toBe(true);
    expect(usesNetwork("swift test")).toBe(false);
    expect(usesNetwork("git commit -m 'curl later'")).toBe(false);
  });

  test("read-only commands are the ones a card may answer", () => {
    expect(isReadOnlyCommand("git status")).toBe(true);
    expect(isReadOnlyCommand("ls -la | wc -l")).toBe(true);
    expect(isReadOnlyCommand("cat a > b")).toBe(false);
    expect(isReadOnlyCommand("find . -delete")).toBe(false);
    expect(isReadOnlyCommand("rm -rf build")).toBe(false);
  });

  test("worktree containment compares real paths, for files that don't exist yet too", () => {
    const real = mkdtempSync(join(tmpdir(), "nod-real-"));
    const link = `${real}-link`;
    symlinkSync(real, link);
    expect(isInside(link, join(realpathSync(real), "new", "hello.txt"))).toBe(true);
    expect(isInside(real, join(link, "hello.txt"))).toBe(true);
    expect(isInside(link, join(real, "..", "elsewhere.txt"))).toBe(false);
  });

  test("worktree containment resolves .. and relative paths", () => {
    expect(isInside("/work/loop", "/work/loop/Sources/A.swift")).toBe(true);
    expect(isInside("/work/loop", "Sources/A.swift")).toBe(true);
    expect(isInside("/work/loop", "/work/loop/../other/A.swift")).toBe(false);
    expect(isInside("/work/loop", "/work/loopy/A.swift")).toBe(false);
    expect(isInside("/work/loop", "/etc/hosts")).toBe(false);
  });
});

describe("PermissionGate", () => {
  test("reads are always allowed and in-worktree edits go to the stager", async () => {
    const { gate: g, records } = gate();
    expect(await g.check({ kind: "read" })).toEqual({ verdict: "allow" });
    expect(await g.check({ kind: "edit", path: "/work/loop/A.swift" })).toEqual({ verdict: "stage" });
    expect(records).toEqual([]);
  });

  test("an allowlisted command runs without asking", async () => {
    const { gate: g, records } = gate({ shellAllowlist: ["swift test *"] });
    expect(await g.check({ kind: "shell", command: "swift test --filter X" })).toEqual({ verdict: "allow" });
    expect(records).toEqual([]);
  });

  test("never denies and always allows, without asking", async () => {
    const never = gate({ shell: "never", editsOutsideWorktree: "never" }).gate;
    expect((await never.check({ kind: "shell", command: "make" })).verdict).toBe("deny");
    expect((await never.check({ kind: "edit", path: "/etc/hosts" })).verdict).toBe("deny");
    const always = gate({ shell: "always", network: "always", editsOutsideWorktree: "always" }).gate;
    expect((await always.check({ kind: "shell", command: "make" })).verdict).toBe("allow");
    expect((await always.check({ kind: "fetch", url: "https://x" })).verdict).toBe("allow");
    expect((await always.check({ kind: "edit", path: "/etc/hosts" })).verdict).toBe("allow");
  });

  test("a network command is asked about as network, even when plain shell is allowed", async () => {
    const { gate: g, records, asked } = gate({ shell: "always", network: "ask" });
    const verdict = g.check({ kind: "shell", command: "swift package resolve" });
    await tick();
    const ask = records.find((r) => r.type === "permissionAsked");
    expect(ask).toMatchObject({ kind: "network", subject: "swift package resolve", answerableFromCard: false });
    g.resolve(asked(), "deny");
    expect((await verdict).verdict).toBe("deny");
  });

  test("an ask waits for its answer, reports awaiting, and logs the resolution", async () => {
    const { gate: g, records, awaiting, asked } = gate();
    let settled = false;
    const verdict = g.check({ kind: "shell", command: "git status" }).then((v) => ((settled = true), v));
    await tick(5);
    expect(settled).toBe(false);
    expect(g.openAsks).toBe(1);
    expect(records.at(-1)).toMatchObject({ type: "permissionAsked", kind: "shell", answerableFromCard: true });
    g.resolve(asked(), "allowOnce");
    expect(await verdict).toEqual({ verdict: "allow" });
    expect(records.at(-1)).toMatchObject({ type: "permissionResolved", askID: asked(), decision: "allowOnce" });
    expect(awaiting).toEqual([true, false]);
  });

  test("always allow stops asking about that subject for the rest of the session", async () => {
    const { gate: g, records, asked } = gate();
    const first = g.check({ kind: "shell", command: "make bundle" });
    await tick();
    g.resolve(asked(), "alwaysAllow");
    await first;
    expect(await g.check({ kind: "shell", command: "make bundle" })).toEqual({ verdict: "allow" });
    expect(records.filter((r) => r.type === "permissionAsked").length).toBe(1);
  });

  test("an answer meant for another run of Nod opens nothing", async () => {
    const [before, now] = [gate(), gate()];
    void before.gate.check({ kind: "shell", command: "make a" });
    void now.gate.check({ kind: "shell", command: "make b" });
    await tick();
    expect(() => now.gate.resolve(before.asked(), "alwaysAllow")).toThrow("no open ask");
    expect(now.gate.openAsks).toBe(1);
    expect(now.records.at(-1)!.type).toBe("permissionAsked");
  });

  test("what was always allowed is asked about again once it is forgotten, and only that", async () => {
    const { gate: g, records, asked } = gate();
    for (const command of ["make bundle", "make lint"]) {
      const first = g.check({ kind: "shell", command });
      await tick();
      g.resolve(asked(), "alwaysAllow");
      await first;
    }
    g.forget("network", "make lint");
    g.forget("shell", "make bundle");
    expect(records.at(-1)).toMatchObject({ type: "permissionForgotten", kind: "shell", subject: "make bundle" });
    expect(await g.check({ kind: "shell", command: "make lint" })).toEqual({ verdict: "allow" });
    const again = g.check({ kind: "shell", command: "make bundle" });
    await tick();
    expect(records.at(-1)).toMatchObject({ type: "permissionAsked", subject: "make bundle" });
    g.resolve(asked(), "deny");
    expect((await again).verdict).toBe("deny");
  });

  test("a rule taken off the list stops counting in every chat that is open", async () => {
    const list = ["make bundle"];
    const chats = [gate({ shellAllowlist: list }), gate({ shellAllowlist: list })];
    for (const { gate: g } of chats) expect(await g.check({ kind: "shell", command: "make bundle" })).toEqual({ verdict: "allow" });
    list.pop();
    for (const { gate: g, records } of chats) {
      void g.check({ kind: "shell", command: "make bundle" });
      await tick();
      expect(records.at(-1)).toMatchObject({ type: "permissionAsked", subject: "make bundle" });
    }
  });

  test("an unattended loop fails instead of waiting", async () => {
    const { gate: g, records } = gate({}, true);
    const verdict = await g.check({ kind: "shell", command: "swift package resolve" });
    expect(verdict.verdict).toBe("fail");
    expect(verdict.verdict === "fail" && verdict.message).toContain("cannot stop to ask");
    expect(records).toEqual([]);
  });

  test("an unattended loop still runs what is allowlisted or always allowed", async () => {
    const { gate: g } = gate({ shellAllowlist: ["make *"], network: "always" }, true);
    expect((await g.check({ kind: "shell", command: "make test" })).verdict).toBe("allow");
    expect((await g.check({ kind: "fetch", url: "https://x" })).verdict).toBe("allow");
  });

  test("messaging other loops follows its own policy", async () => {
    expect((await gate({ messagesOtherLoops: "send" }).gate.check({ kind: "messageLoop", subject: "Billing" })).verdict).toBe("allow");
    expect((await gate({ messagesOtherLoops: "never" }).gate.check({ kind: "messageLoop", subject: "Billing" })).verdict).toBe("deny");
  });

  test("denyAll answers every open ask, so a stopped turn never hangs on one", async () => {
    const { gate: g, asked } = gate();
    const a = g.check({ kind: "shell", command: "make a" });
    const b = g.check({ kind: "fetch", url: "https://x" });
    await tick();
    g.denyAll();
    expect([(await a).verdict, (await b).verdict]).toEqual(["deny", "deny"]);
    expect(() => g.resolve(asked(), "allowOnce")).toThrow("no open ask");
  });
});

describe("loadSettings", () => {
  test("reads the nod key field by field, falling back to defaults for bad values", async () => {
    const dir = mkdtempSync(join(tmpdir(), "nod-settings-"));
    const path = join(dir, "settings.json");
    await Bun.write(path, JSON.stringify({ other: 1, nod: { shell: "always", network: "sometimes", shellAllowlist: ["make *"], spendCapUSD: 5 } }));
    expect(loadSettings(path)).toMatchObject({ shell: "always", network: "ask", shellAllowlist: ["make *"], spendCapUSD: 5, engine: "claude" });
    expect(loadSettings(join(dir, "missing.json"))).toEqual(defaultSettings);
  });
});

describe("an engine whose provider decides", () => {
  const yes = { verdict: { decision: "allow" as const, reason: "fine" } };
  const no = { verdict: { decision: "ask" as const, reason: "it deletes" } };
  const none = {};
  const run = { kind: "shell" as const, command: "rm a" };

  test("its yes counts in Auto only", async () => {
    const auto = gate({ editsInWorktree: "auto" });
    expect(await auto.gate.check(run, yes)).toEqual({ verdict: "allow" });
    const ask = gate({ editsInWorktree: "reviewHunks" });
    void ask.gate.check(run, yes);
    await Bun.sleep(0);
    expect(ask.gate.openAsks).toBe(1);
  });

  test("the list of allowed commands counts for nothing", async () => {
    const { gate: g } = gate({ editsInWorktree: "auto", shellAllowlist: ["rm *", "= rm a"] });
    void g.check(run, no);
    await Bun.sleep(0);
    expect(g.openAsks).toBe(1);
  });

  test("an \"always\" is for exactly this command, and can be taken back alone", async () => {
    const { gate: g, asked } = gate({ editsInWorktree: "auto" });
    const commands = ["rm a", "rm b"].map((command) => ({ kind: "shell" as const, command }));
    for (const command of commands) {
      const verdict = g.check(command, no);
      await Bun.sleep(0);
      g.resolve(asked(), "alwaysAllow");
      expect(await verdict).toEqual({ verdict: "allow", byPerson: true });
      expect(await g.check(command, no)).toEqual({ verdict: "allow" });
    }
    void g.check({ kind: "shell", command: "rm a c" }, no);
    g.forget("shell", "rm a");
    void g.check(commands[0]!, no);
    expect(await g.check(commands[1]!, no)).toEqual({ verdict: "allow" });
    expect(g.openAsks).toBe(2);
  });

  test("an \"always\" for a tool is for every use of this one tool of this one server", async () => {
    const { gate: g, asked, records } = gate({ editsInWorktree: "auto" });
    const tool = (server: string, name: string) => ({ kind: "mcp" as const, server, tool: name });
    const verdict = g.check(tool("tracker", "issues/create"), no);
    await Bun.sleep(0);
    expect(records.findLast((r) => r.type === "permissionAsked")).toMatchObject({ subject: "tracker/issues/create", always: "chat" });
    g.resolve(asked(), "alwaysAllow");
    expect((await verdict).verdict).toBe("allow");
    expect(await g.check(tool("tracker", "issues/create"), no)).toEqual({ verdict: "allow" });
    for (const [server, name] of [["tracker", "issues/delete"], ["other", "issues/create"], ["tracker/issues", "create"]] as const) void g.check(tool(server, name), no);
    await Bun.sleep(0);
    expect(g.openAsks).toBe(3);
    g.forget("mcpTool", "tracker/issues/create");
    void g.check(tool("tracker", "issues/create"), no);
    await Bun.sleep(0);
    expect(g.openAsks).toBe(4);
  });

  test("where the card has no \"always\", one from an older app counts once", async () => {
    const { gate: g, asked, records } = gate({ editsInWorktree: "auto", editsOutsideWorktree: "ask" });
    const edit = { kind: "edit" as const, path: "/elsewhere/x" };
    const verdict = g.check(edit, no);
    await Bun.sleep(0);
    g.resolve(asked(), "alwaysAllow");
    expect((await verdict).verdict).toBe("allow");
    void g.check(edit, no);
    await Bun.sleep(0);
    expect(g.openAsks).toBe(1);
    expect(records.findLast((r) => r.type === "permissionAsked")).toMatchObject({ always: "never" });
  });

  test("when an organisation wants a person, nothing else answers", async () => {
    const managed = { verdict: { decision: "allow" as const }, needsPerson: true };
    const { gate: g, asked, records } = gate({ editsInWorktree: "auto", shell: "always", network: "always", editsOutsideWorktree: "always" });
    const steps = [run, { kind: "fetch" as const, url: "https://a.b" }, { kind: "edit" as const, path: "/elsewhere/x" }, { kind: "read" as const, path: "/x" }, { kind: "mcp" as const, server: "tracker", tool: "create" }, { kind: "mcp" as const, server: "graphcode", tool: "ask" }];
    for (const step of steps) {
      for (const _ of [1, 2]) {
        const verdict = g.check(step, managed);
        await Bun.sleep(0);
        expect(g.openAsks).toBe(1);
        expect(records.findLast((r) => r.type === "permissionAsked")).toMatchObject({ always: "never", reason: expect.stringContaining("organisation") });
        g.resolve(asked(), "alwaysAllow");
        expect(await verdict).toEqual({ verdict: "allow", byPerson: true });
      }
    }
    expect((await gate({ shell: "never" }).gate.check(run, managed)).verdict).toBe("deny");
    const { gate: later } = gate({ editsInWorktree: "auto" });
    for (const [provider, openAsks] of [[no, 0], [managed, 1]] as const) {
      const verdict = later.check(run, provider);
      await Bun.sleep(0);
      if (openAsks === 0) for (const id of [...(later as any).asks.keys()]) later.resolve(id, "alwaysAllow");
      if (openAsks === 0) await verdict;
      expect(later.openAsks).toBe(openAsks);
    }
  });

  test("an edit in the worktree is asked about too when an organisation wants a person", async () => {
    const { gate: g, asked, records } = gate({ editsInWorktree: "auto" });
    for (const decision of ["allow", "ask"] as const) {
      const verdict = g.check({ kind: "edit", path: "x" }, { verdict: { decision, reason: "Looks fine." }, needsPerson: true });
      await Bun.sleep(0);
      expect(records.findLast((r) => r.type === "permissionAsked")).toMatchObject({ subject: "x", always: "never", reason: expect.stringContaining("organisation") });
      g.resolve(asked(), "allowOnce");
      expect((await verdict).verdict).toBe("stage");
    }
  });

  test("an \"always\" from an older app about an organisation's step counts for no other", async () => {
    const { gate: g, asked } = gate({ editsInWorktree: "auto" });
    const verdict = g.check(run, { ...no, needsPerson: true });
    await Bun.sleep(0);
    g.resolve(asked(), "alwaysAllow");
    await verdict;
    void g.check(run, no);
    await Bun.sleep(0);
    expect(g.openAsks).toBe(1);
  });

  test("while planning, neither an \"always\" for a tool nor the provider's yes to it counts", async () => {
    let isPlanning = false;
    const log = new EventLog(join(mkdtempSync(join(tmpdir(), "nod-gate-")), "events.jsonl"));
    const g = new PermissionGate({ settings: () => ({ ...defaultSettings, editsInWorktree: "auto" }), worktree: "/work/loop", unattended: false, log, planning: () => isPlanning });
    let asks = 0;
    log.onRecord((r) => {
      if (r.type !== "permissionAsked") return;
      asks += 1;
      queueMicrotask(() => g.resolve(r.askID, "alwaysAllow"));
    });
    const tool = { kind: "mcp" as const, server: "tracker", tool: "create" };
    expect((await g.check(tool, {})).verdict).toBe("allow");
    expect(asks).toBe(1);
    isPlanning = true;
    expect((await g.check(tool, yes)).verdict).toBe("allow");
    expect(asks).toBe(2);
  });

  test("while planning, the provider's yes counts for what Nod knows to be reading only", async () => {
    const log = new EventLog(join(mkdtempSync(join(tmpdir(), "nod-gate-")), "events.jsonl"));
    const g = new PermissionGate({ settings: () => ({ ...defaultSettings, editsInWorktree: "auto" }), worktree: "/work/loop", unattended: false, log, planning: () => true });
    const steps = ["ls", "git status"].map((command) => ({ kind: "shell" as const, command }));
    for (const step of [...steps, { kind: "fetch" as const, url: "https://a.b" }]) {
      expect((await g.check(step, yes)).verdict).toBe("allow");
      for (const unclear of [no, none, {}]) {
        const verdict = g.check(step, unclear);
        await Bun.sleep(0);
        expect(g.openAsks).toBe(1);
        g.denyAll();
        expect((await verdict).verdict).toBe("deny");
      }
    }
    for (const command of ["touch x", "ls > x", "ls; rm x", "some-tool --look", "curl a.b"]) {
      expect(await g.check({ kind: "shell", command }, yes)).toMatchObject({ verdict: "deny", message: expect.stringContaining("Plan mode") });
    }
    expect((await g.check({ kind: "edit", path: "x" }, yes)).verdict).toBe("deny");
  });

  test("without anybody there, a question ends the run", async () => {
    const { gate: g } = gate({ editsInWorktree: "auto" }, true);
    expect((await g.check(run, no)).verdict).toBe("fail");
    expect((await g.check(run, yes)).verdict).toBe("allow");
  });

  test("what the settings never allow stays refused, and reading is asked about only when the provider wants it", async () => {
    const { gate: g } = gate({ editsInWorktree: "auto", shell: "never", network: "never", editsOutsideWorktree: "never" });
    expect((await g.check(run, yes)).verdict).toBe("deny");
    expect((await g.check({ kind: "fetch", url: "https://a.b" }, yes)).verdict).toBe("deny");
    const { gate: noShell } = gate({ editsInWorktree: "auto", shell: "never" });
    expect((await noShell.check({ kind: "shell", command: "curl a.b" }, yes)).verdict).toBe("deny");
    expect((await g.check({ kind: "edit", path: "/elsewhere/x" }, yes)).verdict).toBe("deny");
    expect((await g.check({ kind: "read", path: "/x" }, none)).verdict).toBe("allow");
    void g.check({ kind: "read", path: "/x" }, no);
    await Bun.sleep(0);
    expect(g.openAsks).toBe(1);
  });
});

describe("a step the person already allowed once", () => {
  const isAllowed = { mode: "ask", isAllowed: true } as const;
  test.each([
    ["make", {}, "allow"],
    ["make", { shell: "never" }, "deny"],
    ["curl https://example.com", { network: "never" }, "deny"],
  ] as const)("%s with %o: %s", async (command, settings, verdict) => {
    expect(await gate(settings).gate.check({ kind: "shell", command }, isAllowed)).toMatchObject({ verdict });
  });
});

describe("a link to something that is not there yet", () => {
  const links: [string, Record<string, string>, string][] = [
    ["leads out of the project", { "project/a": "../out/new.txt" }, "out/new.txt"],
    ["by its whole path", { "project/a": "/out/new.txt" }, "out/new.txt"],
    ["by a second one", { "project/a": "b", "project/b": "../out/new.txt" }, "out/new.txt"],
    ["in a folder that is a link", { "project/way": "../out/deep", "project/way/a": "../new.txt" }, "out/new.txt"],
    ["through a folder that is a link", { "project/way": "../out/deep", "project/a": "way/../new.txt" }, "out/new.txt"],
    ["stays in the project", { "project/a": "sub/new.txt" }, "project/sub/new.txt"],
  ];

  test.each(links)("%s", (_, made, lands) => {
    const root = realpathSync(mkdtempSync(join(tmpdir(), "nod-loose-")));
    for (const folder of ["project/sub", "out/deep"]) mkdirSync(join(root, folder), { recursive: true });
    for (const [name, target] of Object.entries(made)) symlinkSync(target.startsWith("/") ? root + target : target, join(root, name));
    const asked = join(root, Object.keys(made).find((name) => name.endsWith("/a"))!);
    const [named, isIn] = [realPath(asked), isInside(join(root, "project"), asked)];
    writeFileSync(asked, "x");
    expect([existsSync(join(root, lands)), named, isIn]).toEqual([true, join(root, lands), lands.startsWith("project/")]);
    expect(realPath(asked)).toBe(named);
    rmSync(root, { recursive: true });
  });

  test("that leads back to itself ends", () => {
    const root = realpathSync(mkdtempSync(join(tmpdir(), "nod-loose-")));
    symlinkSync("b", join(root, "a"));
    symlinkSync("a", join(root, "b"));
    expect(isInside(root, join(root, "a"))).toBe(true);
    rmSync(root, { recursive: true });
  });
});
