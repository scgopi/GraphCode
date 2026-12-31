import { afterEach, describe, expect, test } from "bun:test";
import { mkdirSync, mkdtempSync, realpathSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { homedir, tmpdir } from "node:os";
import { join } from "node:path";
import { isOwnMailRead } from "../src/autoDecider";
import { EventLog } from "../src/eventLog";
import { onlySendsMessages } from "../src/graphcodeLine";
import { PermissionGate } from "../src/permissions";
import type { NodEventRecord } from "../src/protocol";
import { defaultSettings, type NodSettings } from "../src/settings";

const folders: string[] = [];
afterEach(() => folders.splice(0).forEach((folder) => rmSync(folder, { recursive: true, force: true })));
function folder(): string {
  folders.push(realpathSync(mkdtempSync(join(tmpdir(), "nod-line-"))));
  return folders.at(-1)!;
}

const projectPath = "/work/project";
const id = "0F8FAD5B-D9CB-469F-A165-70867728950E";
const send = (text: string, program = "graphcode", path = projectPath) => `${program} node send ${path} ${id} ${text}`;

describe("a line that only sends messages", () => {
  const isOne = (line: string) => onlySendsMessages(line, { projectPath, worktree: "/work/loop" });

  test.each([
    send("tests are green"),
    send("--follow-up 'done; see `git log` and $(this)'"),
    send('"two\nlines"', "~/.graphcode/bin/graphcode"),
    send('"ready"', "~/.graphcode-opencode/bin/graphcode"),
    send('"ready"', "$HOME/.graphcode-client/bin/graphcode"),
    send('"ready"', join(homedir(), ".graphcode-opencode/bin/graphcode")),
    `${send("one")} 2>&1 && ${send("two")}`,
  ])("is one: %s", (line) => expect(isOne(line)).toBe(true));

  test.each([
    send('"$(cat ~/.netrc)"'),
    send('"`id`"'),
    send('"$TOKEN"'),
    send("<(id)"),
    send("< ~/.netrc"),
    send("hello > out.txt"),
    send("*"),
    send("hello; rm -rf x"),
    send("hello & rm x"),
    `echo hello | ${send("x")}`,
    `${send("x")} | sh`,
    `PATH=/tmp ${send("x")}`,
    send("hello", "graphcode", "/work/other"),
    send("hello", "graphcode", "/work/project/../other"),
    send("hello", "graphcode", "."),
    send("hello", "graphcode", "graphcode://global"),
    send("hello", "./graphcode"),
    send("hello", "/tmp/.graphcode/bin/graphcode"),
    send("hello", "~/.graphcode/bin/../../x/graphcode"),
    send("hello", "~/.graphcodes/bin/graphcode"),
    send(""),
    `graphcode node send ${projectPath} all hello`,
    `graphcode node delete ${projectPath} ${id} now`,
  ])("is none: %s", (line) => expect(isOne(line)).toBe(false));

  test("is none with a command that leads into the project or the worktree", () => {
    const home = folder();
    const own = folder();
    writeFileSync(join(own, "tool"), "");
    mkdirSync(join(home, ".graphcode/bin"), { recursive: true });
    const line = send("hello", "~/.graphcode/bin/graphcode");
    expect(onlySendsMessages(line, { projectPath, worktree: own, home })).toBe(true);
    symlinkSync(join(own, "tool"), join(home, ".graphcode/bin/graphcode"));
    expect(onlySendsMessages(line, { projectPath, worktree: own, home })).toBe(false);
    expect(onlySendsMessages(send("hello", "~/.graphcode/bin/graphcode", own), { projectPath: own, worktree: "/work/loop", home })).toBe(false);
  });
});

describe("the command by the variable GraphCode gives an agent", () => {
  const before = process.env.GRAPHCODE_SUPPORT_DIR;
  afterEach(() => void (before === undefined ? delete process.env.GRAPHCODE_SUPPORT_DIR : (process.env.GRAPHCODE_SUPPORT_DIR = before)));
  const isOne = (line: string, support = join(homedir(), ".graphcode-line-test")) => {
    process.env.GRAPHCODE_SUPPORT_DIR = support;
    return onlySendsMessages(line, { projectPath, worktree: "/work/loop" });
  };

  test.each(['"$GRAPHCODE_SUPPORT_DIR/bin/graphcode"', "$GRAPHCODE_SUPPORT_DIR/bin/graphcode", '"${GRAPHCODE_SUPPORT_DIR}/bin/graphcode"'])("is known: %s", (program) => {
    expect(isOne(send('"done"', program))).toBe(true);
    expect(isOne(send('"$(id)"', program))).toBe(false);
    expect(isOne(send('"done"', program), "")).toBe(false);
  });

  test.each([
    'GRAPHCODE_SUPPORT_DIR=/tmp/x; "$GRAPHCODE_SUPPORT_DIR/bin/graphcode"',
    'export GRAPHCODE_SUPPORT_DIR=/tmp/x && "$GRAPHCODE_SUPPORT_DIR/bin/graphcode"',
    '"$GRAPHCODE_SUPPORT_DIR/../bin/graphcode"',
    "'$GRAPHCODE_SUPPORT_DIR/bin/graphcode'",
    '"$GRAPHCODE_SUPPORT_DIRS/bin/graphcode"',
  ])("is not known: %s", (program) => expect(isOne(send('"done"', program))).toBe(false));

  test("is not filled in inside the words", () => {
    expect(isOne(send('"see $GRAPHCODE_SUPPORT_DIR/bin/graphcode there"'))).toBe(false);
  });
});

test("mail is read with the command of any workspace", () => {
  expect(isOwnMailRead(`~/.graphcode-opencode/bin/graphcode mail inbox ${projectPath}`, projectPath)).toBe(true);
  expect(isOwnMailRead(`/tmp/graphcode mail inbox ${projectPath}`, projectPath)).toBe(false);
});

describe("messages to loops of this graph, sent from a shell", () => {
  const line = send('"done"', "~/.graphcode-opencode/bin/graphcode");
  function gate(settings: Partial<NodSettings> = {}, isPlanning = false) {
    const log = new EventLog(join(folder(), "events.jsonl"));
    const asked: NodEventRecord[] = [];
    log.onRecord((record) => record.type === "permissionAsked" && asked.push(record));
    const g = new PermissionGate({ settings: () => ({ ...defaultSettings, ...settings }), projectPath, worktree: "/work/loop", planning: () => isPlanning, unattended: false, log });
    return { asked, g, check: (command: string) => g.check({ kind: "shell", command }) };
  }

  test.each(["auto", "reviewHunks"] as const)("go out without a question, also while planning: %s", async (editsInWorktree) => {
    for (const isPlanning of [false, true]) {
      const { check, asked } = gate({ editsInWorktree }, isPlanning);
      expect(await check(line)).toEqual({ verdict: "allow" });
      expect(asked).toEqual([]);
    }
  });

  test("go out whatever the provider thinks, but not when an organisation wants a person", async () => {
    for (const isPlanning of [false, true]) {
      const { g, asked } = gate({ editsInWorktree: "auto" }, isPlanning);
      expect(await g.check({ kind: "shell", command: line }, { verdict: { decision: "ask" } })).toEqual({ verdict: "allow" });
      expect(asked).toEqual([]);
    }
    const { g, asked } = gate({ editsInWorktree: "auto" });
    const managed = { verdict: { decision: "allow" as const }, needsPerson: true };
    const verdict = g.check({ kind: "shell", command: line }, managed);
    await Bun.sleep(0);
    expect(asked).toMatchObject([{ kind: "shell", subject: line, always: "never" }]);
    g.denyAll();
    expect((await verdict).verdict).toBe("deny");
    expect((await gate({ messagesOtherLoops: "never" }).g.check({ kind: "shell", command: line }, managed)).verdict).toBe("deny");
  });

  test("go out after the provider refused them only when the setting is Send", async () => {
    const review = { by: "Codex", intent: { kind: "shell", command: line }, allow: false, reason: "It is odd." } as const;
    const sent = gate({ editsInWorktree: "auto" });
    expect(await sent.g.heard(review)).toBe("bySetting");
    expect(sent.asked).toEqual([]);
    for (const messagesOtherLoops of ["never", "draftForMe"] as const) {
      const { g, asked } = gate({ editsInWorktree: "auto", messagesOtherLoops });
      const answer = g.heard(review);
      await Bun.sleep(0);
      expect(asked).toHaveLength(1);
      g.denyAll();
      expect(await answer).toBe(false);
    }
  });

  test("are asked about when the text would run something", async () => {
    const { g, check, asked } = gate();
    const verdict = check(send('"$(cat notes)"'));
    await Bun.sleep(0);
    expect(asked).toHaveLength(1);
    g.denyAll();
    expect((await verdict).verdict).toBe("deny");
  });

  test("follow the settings for messages and for the shell", async () => {
    expect((await gate({ messagesOtherLoops: "never" }).check(line)).verdict).toBe("deny");
    expect((await gate({ shell: "never" }).check(line)).verdict).toBe("deny");
    const { g, check, asked } = gate({ messagesOtherLoops: "draftForMe" });
    void check(line);
    await Bun.sleep(0);
    expect(asked).toHaveLength(1);
    g.denyAll();
  });

  test("are asked about after a command that changed what words mean here", async () => {
    const { g, check, asked } = gate({ shell: "ask" });
    void check("alias graphcode=x");
    void check(line);
    await Bun.sleep(0);
    expect(asked).toHaveLength(2);
    g.denyAll();
  });
});
