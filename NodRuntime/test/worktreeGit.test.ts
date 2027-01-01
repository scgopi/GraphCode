import { afterAll, afterEach, describe, expect, test } from "bun:test";
import { spawnSync } from "node:child_process";
import { appendFileSync, existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, readlinkSync, realpathSync, rmSync, symlinkSync, utimesSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { AntigravityHome } from "../src/antigravityHome";
import { gitPartsOf, writableInSandbox } from "../src/worktreeGit";
import { folder } from "./engineChat";
import { until } from "./fakeEngine";
import { standInAgy } from "./standInAgy";

const open: { runtime: { close(): Promise<unknown> } }[] = [];
afterEach(async () => {
  for (const { runtime } of open.splice(0)) await runtime.close();
});

function git(cwd: string, ...args: string[]): string {
  const done = spawnSync("git", ["-c", "user.name=n", "-c", "user.email=n@example.com", ...args], { cwd, encoding: "utf8", env: { ...process.env, GIT_CONFIG_GLOBAL: "/dev/null" } });
  if (done.status !== 0) throw new Error(done.stderr);
  return done.stdout.trim();
}

/** Not among the temporary files, where commands in the sandbox may write. */
const outside = realpathSync(mkdtempSync(join(import.meta.dir, ".worktrees-")));
afterAll(() => rmSync(outside, { recursive: true, force: true }));
const place = () => mkdtempSync(join(outside, "x"));

function worktree(name = "main", at = place()): { main: string; tree: string; shared: string; own: string } {
  const [main, tree] = [join(at, name), join(at, "tree")];
  mkdirSync(main);
  git(main, "init", "-q");
  git(main, "commit", "-q", "--allow-empty", "-m", "first");
  git(main, "worktree", "add", "-q", "-b", "side", tree);
  const shared = join(main, ".git");
  return { main, tree, shared, own: join(shared, "worktrees", "tree") };
}

const partsOf = ({ shared, own }: { shared: string; own: string }) => [
  ...["HEAD", "packed-refs", "config", "refs", "objects"].map((part) => join(shared, part)),
  ...["HEAD", "index", "commondir", "gitdir", "config.worktree"].map((part) => join(own, part)),
];

function put(file: string, text: string): void {
  mkdirSync(dirname(file), { recursive: true });
  appendFileSync(file, text);
}

const mixed = "a1b2c3d4e5f6a7b8c9d0e1f2";

describe("what git needs of a worktree outside of it", () => {
  test("is named part by part, and for nothing else than a worktree", async () => {
    const at = worktree();
    expect(await gitPartsOf(at.tree, 0)).toEqual(partsOf(at));
    expect([await gitPartsOf(at.main), await gitPartsOf(folder())]).toEqual([[], []]);
  });

  test("is named for a repository as people have it", async () => {
    const at = worktree();
    git(at.main, "remote", "add", "origin", "https://github.com/some/repo.git");
    git(at.main, "remote", "add", "other", "git@example.com:some/repo.git");
    git(at.main, "config", "branch.side.remote", "origin");
    git(at.main, "config", "branch.side.merge", "refs/heads/side");
    git(at.main, "config", "user.name", "Änn O'Neil");
    git(at.main, "config", "user.email", "ann@example.com");
    git(at.main, "config", "remote.origin.gh-resolved", "base");
    git(at.main, "config", "branch.side.github-pr-owner-number", "some#repo#12");
    git(at.main, "config", "pull.rebase", "true");
    git(at.main, "config", "commit.gpgsign", "false");
    git(at.main, "config", "maintenance.auto", "false");
    git(at.main, "tag", "v1");
    git(at.main, "tag", "-a", "v2", "-m", "two");
    git(at.main, "stash", "list");
    git(at.main, "gc", "-q");
    git(at.main, "commit-graph", "write", "--reachable");
    git(at.main, "multi-pack-index", "write");
    git(at.tree, "commit", "-q", "--allow-empty", "-m", "second");
    expect(await gitPartsOf(at.tree, 0)).toEqual(partsOf(at));
  });

  test("is named while git works there", async () => {
    const at = worktree();
    const pack = `pack-${"a".repeat(40)}`;
    put(join(at.shared, "objects/maintenance.lock"), "");
    put(join(at.shared, "objects/pack", `${pack}.keep`), "fetch-pack 123 on a-mac.local\n");
    put(join(at.shared, "objects/tmp_objdir-incoming-aB3dE6/pack", `${pack}.keep`), "receive-pack 123 on a-mac.local\n");
    put(join(at.shared, "objects/tmp_objdir-incoming-aB3dE6/aa/tmp_obj_aB3dE6"), "");
    expect(await gitPartsOf(at.tree, 0)).toEqual(partsOf(at));
  });

  test("waits a moment for what does not stay between the objects, and not for a setting", async () => {
    const at = worktree();
    const odd = join(at.shared, "objects", "odd");
    put(odd, "");
    setTimeout(() => rmSync(odd), 150);
    expect(await gitPartsOf(at.tree)).toEqual(partsOf(at));
    put(join(at.shared, "config"), "# abc\n");
    const began = Date.now();
    expect(await gitPartsOf(at.tree)).toEqual([]);
    expect(Date.now() - began).toBeLessThan(90);
  });

  test("leaves all else shut, and says nothing about it", async () => {
    const at = worktree();
    for (const name of ["x.auth.json", ".env", "client.pem", "hooks/pre-push", "git-crypt/keys/default", "annex/creds/one", "modules/lfs/config", "modules/objects/a/config", "logs/x", "info/x", "more.config"]) put(join(at.shared, name), mixed);
    put(join(at.own, "x.auth.json"), mixed);
    expect(await gitPartsOf(at.tree, 0)).toEqual(partsOf(at));
  });

  test("is not named when it does not know the folder that points to it", async () => {
    const { own } = worktree();
    const stranger = folder();
    writeFileSync(join(stranger, ".git"), `gitdir: ${own}\n`);
    expect(await gitPartsOf(stranger, 0)).toEqual([]);
  });

  test.each(["ma*in", "ma)in", "ma,in", "ma in"])("is not named when its path could say more than one place: %s", async (name) => {
    expect(await gitPartsOf(worktree(name).tree, 0)).toEqual([]);
  });

  test.each<[string, string]>([
    ["a password in an address", '[remote "o"]\n\turl = https://me:abc@example.com/r.git\n'],
    ["a token in an address", '[remote "o"]\n\turl = https://abc@example.com/r.git\n'],
    ["a token in a path", `[remote "o"]\n\turl = https://github.com/${mixed}/r.git\n`],
    ["a short one with a host nobody knows", '[remote "o"]\n\turl = https://example.com/abc/r.git\n'],
    ["a token in a query", '[remote "o"]\n\turl = https://github.com/r.git?key=abc\n'],
    ["another name in ssh", '[remote "o"]\n\turl = ssh://abc@example.com/r.git\n'],
    ["quotes in an address", '[remote "o"]\n\turl = "https:/"/abc@example.com/r.git\n'],
    ["an address over two lines", '[remote "o"]\n\turl = https://ab\\\nc@example.com/r.git\n'],
    ["an address as a remote", '[branch "side"]\n\tremote = https://abc@example.com/r.git\n'],
    ["an address as a name", '[url "https://abc@example.com/"]\n\tinsteadOf = x:\n'],
    ["a header", "[http]\n\textraHeader = Authorization: Basic abc\n"],
    ["a proxy", "[http]\n\tproxy = me:abc@example.com\n"],
    ["a helper", "[credential]\n\thelper = !echo password=abc\n"],
    ["another file", "[include]\n\tpath = more.config\n"],
    ["a setting of another program", "[sendemail]\n\tsmtpPass = abc\n"],
    ["a word nobody knows", "[user]\n\tpat = abc\n"],
    ["a token as a name", `[user]\n\tname = ${mixed}\n`],
    ["a token as a section", `[branch "${mixed}"]\n\tremote = origin\n`],
    ["a remark", "# abc\n"],
    ["a remark behind a value", "[core]\n\tbare = false # abc\n"],
    ["a Windows line end", "[core]\n\tbare = false\r\n"],
  ])("is not named when the settings hold %s", async (_, text) => {
    const at = worktree();
    put(join(at.shared, "config"), text);
    expect(await gitPartsOf(at.tree, 0)).toEqual([]);
    const other = worktree();
    put(join(other.own, "config.worktree"), text);
    expect(await gitPartsOf(other.tree, 0)).toEqual([]);
  });

  test.each<[string, "shared" | "own", string, string]>([
    ["a word in HEAD", "shared", "HEAD", "abc\n"],
    ["a word in the worktree's HEAD", "own", "HEAD", "abc\n"],
    ["an index that is none", "own", "index-none", ""],
    ["more than a path in commondir", "own", "commondir", "abc\n"],
    ["a word in packed-refs", "shared", "packed-refs", "# abc: x\n"],
    ["a word in a branch", "shared", "refs/heads/x", "abc\n"],
    ["a file that says it is locked", "shared", "objects/x.lock", "abc"],
    ["a folder that says it passes", "shared", "objects/tmp_obj_abcdef/x", "abc"],
    ["a file between the objects", "shared", "objects/x", "abc"],
    ["a file between the objects of one folder", "shared", "objects/aa/x", "abc"],
    ["a file between the packs", "shared", "objects/pack/x.auth.json", "abc"],
    ["a file in what is being pushed", "shared", "objects/tmp_objdir-incoming-aB3dE6/x", "abc"],
    ["words that keep a pack", "shared", `objects/pack/pack-${"a".repeat(40)}.keep`, "abc"],
    ["addresses of more objects", "shared", "objects/info/http-alternates", "https://abc@example.com\n"],
    ["a folder between the objects", "shared", "objects/more/x", "abc"],
    ["a file in the graphs", "shared", "objects/info/commit-graphs/x", "abc"],
  ])("is not named with %s", async (_, where, name, text) => {
    const at = worktree();
    if (name === "index-none") writeFileSync(join(at.own, "index"), "abc");
    else put(join(at[where], name), text);
    expect(await gitPartsOf(at.tree, 0)).toEqual([]);
  });

  test.each(["config", "packed-refs", "refs", "objects", "refs/heads/x", "objects/aa"])("is not named when a link stands for %s", async (name) => {
    const at = worktree();
    const elsewhere = join(folder(), "x");
    if (["refs", "objects", "objects/aa"].includes(name)) mkdirSync(elsewhere);
    else writeFileSync(elsewhere, "");
    rmSync(join(at.shared, name), { recursive: true, force: true });
    symlinkSync(elsewhere, join(at.shared, name));
    expect(await gitPartsOf(at.tree, 0)).toEqual([]);
  });
});

describe("where a command in the sandbox may write", () => {
  const home = "/x/home";
  const agy = "/x/nod/antigravity";
  const writable = (project: string, temporary = "/x/temp") => writableInSandbox(project, agy, home, temporary);

  test("are the places Antigravity's own rules name, and the project", () => {
    expect(writable("/x/work").slice(0, 6)).toEqual(["/x/work", agy, "/x/nod/memory", "/x/home/memory", "/x/home/Library/Caches", "/x/temp"]);
  });

  test("git's folder is named for no command", async () => {
    const at = worktree();
    expect(await gitPartsOf(at.tree, 0, writable(at.tree))).toEqual(partsOf(at));
    expect(await gitPartsOf(at.tree, 0, writable(at.tree, dirname(at.main)))).toEqual([]);
    expect(await gitPartsOf(at.tree, 0, writable(at.tree, at.main))).toEqual([]);
    expect(await gitPartsOf(at.tree, 0, writable(at.tree, at.shared.toUpperCase()))).toEqual([]);
    const link = join(place(), "link");
    symlinkSync(at.main, link);
    expect(await gitPartsOf(at.tree, 0, writable(at.tree, link))).toEqual([]);
  });

  test("nor when the main folder lies in the project", async () => {
    const tree = join(place(), "tree");
    const main = join(tree, "main");
    mkdirSync(main, { recursive: true });
    git(main, "init", "-q");
    git(main, "commit", "-q", "--allow-empty", "-m", "first");
    git(main, "worktree", "add", "-q", "--no-checkout", "-b", "side", join(tree, "side"));
    writeFileSync(join(tree, ".git"), readFileSync(join(tree, "side", ".git"), "utf8"));
    writeFileSync(join(main, ".git", "worktrees", "side", "gitdir"), `${join(tree, ".git")}\n`);
    expect(await gitPartsOf(tree, 0)).toHaveLength(10);
    expect(await gitPartsOf(tree, 0, writable(tree))).toEqual([]);
  });
});

describe("a command in Antigravity's sandbox", () => {
  /** Runs one command after another in one turn, with `between` before the last, and says after each what it could read. */
  function auto(cwd: string, between = "", { approvals = "auto", place = folder() }: { approvals?: "auto" | "reviewHunks"; place?: string } = {}) {
    const turn = new Function(`return async ({ tool, say, home, sleep }) => {
      const { readdirSync, readlinkSync, appendFileSync, rmSync } = await import("node:fs");
      const { join } = await import("node:path");
      const own = process.argv.find((arg) => arg.startsWith("--cli_dir_name="))?.split("=")[1] ?? "";
      const { permissions } = JSON.parse((await import("node:fs")).readFileSync(join(home, "antigravity-cli", own, "settings.json"), "utf8"));
      const seen = () => permissions.allow.flatMap((rule) => { try { return [readlinkSync(/^read_file\\((.*)\\)$/.exec(rule)[1])]; } catch { return []; } });
      const run = async (id) => { const heard = await tool(id, "run_command", { CommandLine: "git status", WaitMsBeforeAsync: 100 }, { isUnasked: true }); say(JSON.stringify({ seen: seen(), heard }) + "\\n"); };
      say(JSON.stringify({ seen: seen() }) + "\\n");
      await run("a" + Math.random());
      ${between}
      await run("b" + Math.random());
    }`)();
    const c = standInAgy({ offersAuto: true, turn }, { permission: () => "allowOnce" }, { cwd, place, settings: { editsInWorktree: approvals, asksNothing: {} } });
    open.push(c);
    const seen = () => c.of("assistantText").map(({ delta }) => delta).join("").trim().split("\n").map((line) => JSON.parse(line).seen as string[]);
    return { ...c, seen, go: async () => (await c.runtime.start("go"), await c.runtime.whenIdle(), c) };
  }
  const setting = (at: { shared: string }, text: string) => `appendFileSync(${JSON.stringify(join(at.shared, "config"))}, ${JSON.stringify(text)});`;

  test("may read what git needs, from the first one on", async () => {
    const at = worktree();
    const c = auto(at.tree);
    await c.go();
    expect(c.seen()).toEqual([[], partsOf(at), partsOf(at)]);
  });

  test("may read nothing more of it once something else is there, and still runs", async () => {
    const at = worktree();
    const c = auto(at.tree, setting(at, "[http]\n\textraHeader = abc\n"));
    await c.go();
    expect(c.seen()).toEqual([[], partsOf(at), []]);
    expect([c.of("failure"), c.received().filter(({ started }) => started).length]).toEqual([[], 1]);
  });

  test("may read nothing of it among the temporary files, and still runs", async () => {
    const c = auto(worktree("main", folder()).tree);
    await c.go();
    expect([c.seen(), c.of("failure")]).toEqual([[[], [], []], []]);
  });

  test("may read it again once that is gone", async () => {
    const at = worktree();
    const odd = join(at.shared, "objects", "odd");
    put(odd, "");
    const c = auto(at.tree, `rmSync(${JSON.stringify(odd)});`);
    await c.go();
    expect(c.seen()).toEqual([[], [], partsOf(at)]);
  });

  test("sees what was there when the person had answered, not when they were asked", async () => {
    const at = worktree();
    const c = standInAgy(
      { offersAuto: true, turn: ({ tool, say }) => tool("a", "run_command", { CommandLine: "git status", WaitMsBeforeAsync: 100 }, { asksFor: { CommandLine: "git status", WaitMsBeforeAsync: 100 } }).then(() => say("done")) },
      { permission: () => (put(join(at.shared, "config"), "[http]\n\textraHeader = abc\n"), "allowOnce") },
      { cwd: at.tree, settings: { editsInWorktree: "auto", shell: "ask", asksNothing: {} } },
    );
    open.push(c);
    await c.runtime.start("go");
    await c.runtime.whenIdle();
    expect(c.of("permissionAsked")).toHaveLength(1);
    expect(linksIn(c.home)).toEqual([]);
  });

  test("is not allowed any more when the turn was stopped while git's files were looked at", async () => {
    const at = worktree();
    const c = standInAgy(
      { offersAuto: true, turn: async ({ tool }) => void (await tool("a", "run_command", { CommandLine: "git status", WaitMsBeforeAsync: 100 })) },
      { permission: () => (put(join(at.shared, "objects", "odd"), ""), "allowOnce") },
      { cwd: at.tree, settings: { editsInWorktree: "auto", shell: "ask", asksNothing: {} } },
    );
    open.push(c);
    await c.runtime.start("go");
    await until(() => c.of("permissionAsked").length === 1 && existsSync(join(at.shared, "objects", "odd")), 5000);
    await Bun.sleep(200);
    await c.runtime.stop();
    await c.runtime.whenIdle();
    const answers = () => c.received().flatMap(({ result }) => result?.outcome?.optionId ?? []);
    await until(() => answers().length === 1, 5000);
    expect([answers(), c.of("failure"), c.received().filter(({ started }) => started).length]).toEqual([["deny"], [], 1]);
  });

  test("gets nothing of it in another project, or without the sandbox", async () => {
    const at = worktree();
    const place = folder();
    await auto(at.tree, "", { place }).go();
    const other = auto(folder(), "", { place });
    await other.go();
    expect(other.seen()).toEqual([[], [], []]);
    const strict = auto(at.tree, "", { approvals: "reviewHunks" });
    await strict.go();
    expect(strict.seen()).toEqual([[], [], []]);
  });

  test("leaves no link and no settings of its own when the chat is closed", async () => {
    const at = worktree();
    const c = auto(at.tree);
    await c.go();
    expect(linksIn(c.home)).toHaveLength(10);
    await c.runtime.close();
    expect(linksIn(c.home)).toEqual([]);
    expect(readdirSync(join(c.home, "antigravity-cli")).filter((name) => name.startsWith("auto"))).toEqual([]);
  });
});

function linksIn(home: string): string[] {
  const links = join(home, "nod", "links");
  return existsSync(links) ? readdirSync(links).flatMap((chat) => readdirSync(join(links, chat))) : [];
}

describe("the links", () => {
  test("of two chats are apart, and one that leads elsewhere is put right", () => {
    const at = join(folder(), "agy");
    const [one, two] = [new AntigravityHome(at), new AntigravityHome(at)] as const;
    for (const home of [one, two]) home.prepare();
    one.show(["/a", "/b"]);
    two.show(["/c"]);
    two.show([]);
    const link = join(at, "nod", "links", one.agent, "1");
    rmSync(link);
    symlinkSync("/", link);
    one.show(["/a", "/b"]);
    expect([readlinkSync(link), linksIn(at).length, one.problem(), two.problem()]).toEqual(["/b", 2, undefined, undefined]);
  });

  test("and settings of a chat that ended badly go after a week", () => {
    const at = join(folder(), "agy");
    const [old, young] = [new AntigravityHome(at), new AntigravityHome(at)] as const;
    for (const home of [old, young]) (home.prepare(), home.show(["/a"]));
    const lastWeek = new Date(Date.now() - 8 * 86_400_000);
    for (const path of [join(at, "nod", "links", old.agent), join(at, "antigravity-cli", old.ownRules)]) utimesSync(path, lastWeek, lastWeek);
    new AntigravityHome(at).prepare();
    expect(readdirSync(join(at, "nod", "links"))).toEqual([young.agent]);
    expect(readdirSync(join(at, "antigravity-cli"))).not.toContain(old.ownRules);
    expect(young.problem()).toBeUndefined();
  });
});
