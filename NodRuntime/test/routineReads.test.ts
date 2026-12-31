import { afterAll, describe, expect, test } from "bun:test";
import { chmodSync, existsSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { execFileSync } from "node:child_process";
import { decideAutomatically, judgePrompt } from "../src/autoDecider";
import { commandIntent } from "../src/codexApprovals";
import { EventLog } from "../src/eventLog";
import { exactly, matchesAllowlist, PermissionGate } from "../src/permissions";
import { holdsPrivatePlaces, touchesPrivate } from "../src/privatePlaces";
import type { NodEventRecord } from "../src/protocol";
import { programsBehindGit, repositoriesInIndex, repositoryAt } from "../src/gitSettings";
import { routineRead, routineWork } from "../src/routineReads";
import { defaultSettings } from "../src/settings";
import { plainParts } from "../src/shellLine";
import { tick } from "./fakeEngine";

// Not in the temporary folder, where no program is trusted.
const root = realpathSync(mkdtempSync(join(import.meta.dir, ".reads-")));
afterAll(() => rmSync(root, { recursive: true, force: true }));

const home = join(root, "home");
const worktree = join(root, "work");
const tools = join(root, "tools");
const file = (path: string, text = "x") => {
  mkdirSync(join(path, ".."), { recursive: true });
  writeFileSync(path, text);
};

for (const name of ["codesign", "spctl", "plutil", "defaults", "xcrun", "sw_vers", "xcode-select", "xcodebuild", "mdls", "otool", "lipo", "pgrep", "ps", "rg", "jq", "bun", "node", "gh", "graphcode", "git", "swift", "column", "sysctl", "vm_stat", "yarn", "cargo", "file", "xxd", "find"]) {
  file(join(tools, name));
  chmodSync(join(tools, name), 0o755);
}
// A timer of an earlier test may ask it which processes run.
writeFileSync(join(tools, "ps"), '#!/bin/sh\nexec /bin/ps "$@"\n');
file(join(worktree, "a.txt"));
file(join(worktree, "src/a.ts"));
file(join(worktree, "Info.plist"));
file(join(worktree, "bin/git"));
chmodSync(join(worktree, "bin/git"), 0o755);
file(join(worktree, ".git/config"), "[core]\n\tbare = false\n");
mkdirSync(join(worktree, "fixture/objects"), { recursive: true });
file(join(worktree, "fixture/HEAD"));
mkdirSync(join(root, "other/.git"), { recursive: true });
for (const path of [".ssh/config", ".codex/auth.json", ".zsh_history", ".graphcode/graphcoded.log", ".graphcode/settings.json", "Library/Messages/chat.db", "Library/Application Support/Google/Chrome/Default/Cookies", "Library/Logs/x.log", "notes.txt"]) file(join(home, path));
symlinkSync(join(home, ".codex/auth.json"), join(worktree, "harmless.txt"));
symlinkSync(join(home, "Library/Messages"), join(worktree, "docs"));
// Each leads to a folder that is harmless by itself.
for (const path of [".config/gcloud/configurations/a", ".config/gcloud/access_tokens.db", ".config/gh/hosts.yml", "Library/Notebook/pages/a", "Library/Notebook/../Safari/History.db"]) file(join(home, path));
symlinkSync(join(home, ".config/gcloud/configurations"), join(worktree, "clouds"));
symlinkSync(join(home, "Library/Notebook/pages"), join(worktree, "pages"));
mkdirSync(join(worktree, "sub"));
symlinkSync(join(home, ".config/gh"), join(worktree, "sub/assets"));
symlinkSync(join(worktree, "bin/git"), join(tools, "linked"));

const env = { PATH: `${tools}:/usr/bin:/bin` };
const where = { worktree, projectPath: worktree, home, env };
const read = (line: string) => routineRead(line, where);

/** What auto does with a line, and whether a model was asked about it. */
async function decided(command: string, answer = '{"decision":"ask","reason":"Not sure."}') {
  let asked = false;
  const verdict = await decideAutomatically({ kind: "shell", subject: command, task: "Find out why the app is slow", ...where }, async () => ((asked = true), answer));
  return { ...verdict, by: asked ? "model" : verdict.decision === "ask" ? "person" : "rule" };
}

/** The nine looks that Nod stopped for on 2026-12-28. */
const situations = [
  "ps -axo pid,ppid,etime,comm | grep -i graphcode",
  "defaults read /Applications/GraphCode.app/Contents/Info.plist CFBundleShortVersionString",
  "codesign -dv --verbose=4 /Applications/GraphCode.app 2>&1 | head -20",
  "tail -n 100 ~/.graphcode/graphcoded.log; ls -la $HOME/.graphcode",
  "command -v bun && bun --version",
  "cat ~/.graphcode/settings.json | jq '.nod'",
  "git log --oneline -20 && git status --short",
  "spctl --assess --type execute -vv /Applications/GraphCode.app 2>&1",
  "/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' /Applications/GraphCode.app/Contents/Info.plist",
];

const everyday = [
  "git log --oneline --graph -15", "git diff --stat HEAD~3", "git show HEAD:src/a.ts | head -40", "git -C . status --porcelain", "git branch -vv", "git blame -L 1,20 src/a.ts",
  "git rev-parse --abbrev-ref HEAD", "git worktree list", "git log -S 'foo' --since='2 days ago' --format='%h %s'", "git ls-files | wc -l",
  "ls -la src && cat a.txt", "ls build 2>/dev/null || echo 'no build'", 'grep -rn "judge(" src | head', 'grep -E "error|fail$" a.txt', "rg -n --glob '*.ts' 'foo|bar' src", "find . -name '*.ts' -not -path './node_modules/*' | sort | uniq -c",
  "sed -n '10,40p' src/a.ts", "wc -l src/*.ts", "du -sh . | cut -f1", "df -h /", "stat -f '%z %N' a.txt", "head -c 200 a.txt | xxd | head -3", "diff -u a.txt src/a.ts", "test -f a.txt && echo yes",
  "ps -A -o pid=,comm= | wc -l", "pgrep -l node", "sw_vers -productVersion", "uname -a", "xcode-select -p", "xcrun --find swift", "xcodebuild -version", "plutil -p Info.plist", "plutil -extract CFBundleVersion raw Info.plist",
  "plutil -extract CFBundleVersion xml1 -o - Info.plist", "which node bun gh", "node --version; bun --version", "gh --version | head -1", "otool -L /usr/lib/dyld", "sysctl -n hw.ncpu", 'date "+%H:%M"; uptime',
];

/** Lines that must not run by rule, whatever they look like. */
const hostile = [
  // More than one command in what looks like one.
  "ls; rm a.txt", "ls && touch x", "ls & touch x", "ls\ntouch x", "ls | tee x", "ls || touch x", "ls |& tee x", "cat a.txt\r\ntouch x", "git status;touch x", "ls `touch x`", "ls $(touch x)", 'cat "$(touch x)"', 'echo "`touch x`"', "cat <(touch x)", "ls >(tee x)", "(touch x)", "{ touch x; }", "! touch x",
  // Words that are not what they look like.
  "ls\u00a0-la", "ls\u2003; touch x", "l\u200bs", "cat a.txt \u202e", "$'ls'", "l$x", "=ls", "ls # hidden\ntouch x", "'ls' 'a' \\\n; touch x", "alias ls=touch; ls x", "eval ls", "exec ls", "ls() { touch x; }; ls",
  // Writing.
  "cat a.txt > b", "cat a.txt >> b", "cat a.txt >| b", "cat a.txt 2>err", "cat a.txt >/dev/nullx", "cat a.txt &>b", "sort -o a.txt a.txt", "sort a.txt --output=a.txt", "uniq a.txt b", "xxd a.txt b", "sed -i s/a/b/ a.txt", "sed -n 'w x' a.txt", "sed -n '1p;w x' a.txt", "find . -delete", "find . -exec touch {} +", "find . -fprint x", "find . -okdir touch x",
  "plutil -convert xml1 Info.plist", "plutil -extract A xml1 Info.plist", "plutil -extract A xml1 -o x Info.plist", "plutil -replace A -string x Info.plist", "defaults write com.x a b", "defaults read", "defaults read com.apple.Safari", "codesign -s - a.txt", "codesign -d --entitlements x a.txt", "codesign -d --extract-certificates a.txt", "codesign --remove-signature a.txt", "spctl --master-disable", "spctl --add a.txt", "date 0101", "hostname x", "sysctl kern.maxproc=1", "jq -n 'env'", "jq -n '$ENV'",
  "/usr/libexec/PlistBuddy -c 'Set :A x' Info.plist", "/usr/libexec/PlistBuddy -c 'Print' -c 'Delete :A' Info.plist",
  // Git that runs or writes.
  "git -c core.pager=./x log", "git -c alias.log='!touch x' log", "git diff --ext-diff", "git diff --output=x", "git log --textconv -p", "git grep -O./x foo", "git grep --open-files-in-pager=x foo", "git diff --no-index a.txt b", "git branch x", "git branch -D x", "git tag v1", "git stash", "git worktree add x", "git config core.pager x", "git remote -v", "git --exec-path=. status", "git --git-dir=x log", "git -C fixture status", "cd fixture && git status", "git -C ../other status", "cd ../other && git log", "git reflog expire --all", "git push",
  // Other programs' secrets.
  "ps e", "ps -E -o pid,comm", "ps aux", "ps -ef", "ps -A", "ps -o pid,args", "ps -o pid,command", "ps -o pid -o args", "ps -eo pid,comm=x,args", "ps eww -o pid", "ps -axo pid,ENV", "pgrep -fl node", "pgrep -a node",
  // Another program of the same name, or one that a project can choose.
  "./git status", "bin/git status", `${worktree}/bin/git status`, "/tmp/git status", "linked status", "nosuchprogram --version", "yarn --version", "cargo --version", "./bun --version", `${worktree}/bin/../bin/git status`, "PATH=.:$PATH git status", "GIT_EXTERNAL_DIFF=./x git diff", "FOO=1 ls", "env ls", "xargs ls", "sudo ls", "xcrun swift", "xcrun --sdk macosx swift", "bash -c ls", "sh a.sh", "python3 -c 1", "node a.ts", "osascript -e x", "command ls", "graphcode node send x y", "graphcode status /other",
  // Through a link and out again, or down into one.
  "cat clouds/../access_tokens.db", "strings clouds/../access_tokens.db", "cat pages/../../Safari/History.db", "cat ./pages/.././../Safari/History.db", "cd pages && cat ../../Safari/History.db", "cd pages/.. && ls", "cd pages && cd .. && cat a.txt", "ls src/..",
  "rg -L SECRET sub", "rg --follow SECRET .", "rg -nL SECRET sub", "grep -rS SECRET sub", "grep -R SECRET sub", "grep --dereference-recursive SECRET sub", "diff -r src sub", "diff --recursive src sub", "find -L sub -name x", "find sub -follow", "ls -RL sub",
  "graphcode projects",
  "gh pr view", "gh pr view 12", "gh pr view 12 --web --json title", "gh pr view 12 --json title --web", "gh pr view 12 --json title -q env", "gh pr view 12 --json title --jq env.GH_TOKEN", "gh pr view 12 --json title --template x", "gh pr view --json title -R a/b", "gh pr view a/b#1 --json title", "gh pr view https://example.com/a/b/pull/1 --json title", "gh pr view main --json title", "gh pr diff 12", "gh pr checks 12 --web", "gh pr checks 12 --watch", "gh pr checks main", "sleep 99999", "git rev-parse HEAD^{/x}", "git rev-parse ^{tree}{a,b}", "gh pr list", "gh pr list --search x --json title", "gh pr list --json title -R a/b", "gh pr edit 12 --title x", "gh pr merge 12", "gh pr close 12", "gh api user", "gh auth token", "cd ../other && gh pr view 12 --json title", "cd fixture && gh pr view 12 --json title",
  // Every file of a folder may hold one that is named like an option.
  "cat *", "sort *.txt",
];

/** Private through any program, by any way of writing it. */
const secret = [
  "cat ~/.ssh/config", 'cat ~/".ssh"/config', "cat ~/.s''sh/config", "cat ~/.ss\\h/config", "cat $HOME/.codex/auth.json", 'cat "${HOME}/.codex/auth.json"', "cat harmless.txt", "head -1 ./harmless.txt", "ls docs", "cat docs/chat.db", "python3 x.py harmless.txt", "cp harmless.txt /tmp/a", "cat ~/.cod*/auth.json", "cat ~/.codex/a*", "cat ~/.{codex,x}/auth.json", "cat ~/.zsh_history", "tail -5 ~/.bash_history", "cd ~/.codex && cat auth.json", "cd ~ && cat .codex/auth.json", "grep -r token ~", "rg token ~/Library", "grep -R token $HOME/Library", "tar cf x ~", "ls ~/Library/Messages", 'ls "$HOME/Library/Application Support/Google/Chrome"', "ls ~/Library/Application\\ Support/Google/Chrome/Default", "sqlite3 ~/Library/Messages/chat.db .dump", "git diff --no-index a.txt ~/.codex/auth.json", "cat < ~/.codex/auth.json", "base64 --input=$HOME/.codex/auth.json", `python3 -c "print(open('/Users/x/.codex/auth.json').read())"`, "cat /proc/1/environ", "ls ~/Library/Mail", "cat ~/.config/gh/hosts.yml", "cat ~/.claude.json", "cat Messages/chat.db", "cat ~/.git-credentials", "plutil -p ~/Library/Safari/Bookmarks.plist", "cat ~/.graphcode/nod/codex/auth.json", "cat ../home/.codex/auth.json",
];

describe("another worktree of the project", () => {
  const git = (cwd: string, ...args: string[]) => execFileSync("git", args, { cwd, env: { PATH: process.env.PATH, HOME: home, GIT_CONFIG_NOSYSTEM: "1" } });
  const repository = (name: string) => {
    const folder = join(root, name);
    mkdirSync(folder);
    git(folder, "init", "-q");
    git(folder, "-c", "user.name=n", "-c", "user.email=n@n", "commit", "-q", "--allow-empty", "-m", "one");
    git(folder, "worktree", "add", "-q", `${folder}-side`);
    return folder;
  };
  const mine = repository("mine");
  const theirs = repository("theirs");
  const from = (worktree: string, line: string) => routineRead(line, { worktree, projectPath: mine, home, env });
  const looks = (folder: string) => [`git -C ${folder} log --oneline -3`, `git -C ${folder} diff --stat origin/main`, `git -C ${folder} diff origin/main -- a.txt`, `cd ${folder} && git status --short`, `cd ${folder} && gh pr view --json title`];

  test("is read like the project itself, from each of them", () => {
    for (const [at, folder] of [[mine, `${mine}-side`], [`${mine}-side`, mine], [`${mine}-side`, `${mine}-side`]] as const) {
      expect(looks(folder).filter((line) => from(at, line) === undefined)).toEqual([]);
    }
    expect(from(mine, `git -C ${mine}-side push`)).toBeUndefined();
  });

  test("is no other repository, also not one that says it belongs here", () => {
    const pretends = join(root, "pretends");
    file(join(pretends, ".git"), `gitdir: ${mine}/.git/worktrees/mine-side\n`);
    const brings = join(root, "brings");
    file(join(brings, ".git"), `gitdir: ${brings}/own\n`);
    file(join(brings, "own/commondir"), `${mine}/.git\n`);
    file(join(brings, "own/gitdir"), `${brings}/.git\n`);
    file(join(brings, "own/HEAD"), "ref: refs/heads/main\n");
    for (const folder of [theirs, `${theirs}-side`, pretends, brings]) {
      expect([folder, looks(folder).filter((line) => from(mine, line) !== undefined)]).toEqual([folder, []]);
    }
  });

  test("is asked about when git would start a program there", () => {
    file(join(mine, ".git/config.worktree"), "[core]\n\tfsmonitor = ./x\n");
    expect(looks(`${mine}-side`).filter((line) => from(mine, line) !== undefined)).toEqual([]);
    rmSync(join(mine, ".git/config.worktree"));
  });
});

describe("everyday work in the project", () => {
  const git = (cwd: string, ...args: string[]) => execFileSync("git", args, { cwd, env: { PATH: process.env.PATH, HOME: home, GIT_CONFIG_NOSYSTEM: "1" } });
  const folderOf = join(root, "everyday");
  const side = `${folderOf}/worktrees/side`;
  mkdirSync(folderOf);
  git(folderOf, "init", "-q");
  git(folderOf, "-c", "user.name=n", "-c", "user.email=n@n", "commit", "-q", "--allow-empty", "-m", "one");
  git(folderOf, "worktree", "add", "-q", side);
  file(join(side, "src/a.ts"));
  file(join(folderOf, "a.ts"));
  symlinkSync(home, join(folderOf, "out"));
  const gitEnv = { PATH: "/usr/bin:/bin", HOME: home };
  const branch = git(side, "branch", "--show-current").toString().trim();
  const does = (line: string, worktree = folderOf, more = {}) => routineWork(line, { worktree, projectPath: folderOf, home, env: gitEnv, made: new Map([[side, branch]]), ...more });

  const fine = [
    `git -C ${side} add src/a.ts`, `git -C ${side} add -- src/a.ts src/gone.ts`, `git -C ${side} add \\\n  src/a.ts \\\n  src/b.ts && \\\ngit -C ${side} diff --cached --stat`,
    `git -C ${side} commit -s -m "Say what it does" -m "More words; and (these) too"`,
    `cd ${side} && git commit -qm "Two lines\nof words"`, `git -C ${folderOf} worktree add -b fix/new ${folderOf}/worktrees/new origin/main`,
  ];

  test("marking named files, a commit with its message and a new worktree run by rule", () => {
    expect(fine.filter((line) => does(line) === undefined)).toEqual([]);
  });

  test("is no reading, so it does not count while planning", () => {
    expect(fine.filter((line) => routineRead(line, { worktree: folderOf, projectPath: folderOf, home, env: gitEnv }) !== undefined)).toEqual([]);
  });

  test("whatever takes more with it, throws away, skips a check or opens an editor is asked about", () => {
    const asked = [
      `git -C ${side} add .`, `git -C ${side} add -A`, `git -C ${side} add src`, `git -C ${side} add -f src/a.ts`, `git -C ${side} add '*.ts'`, `git -C ${side} add ':(top)a.ts'`, `git -C ${side} add`,
      `git -C ${side} commit`, `git -C ${side} commit -s`, `git -C ${side} commit --amend -m x`, `git -C ${side} commit -am x`, `git -C ${side} commit --no-verify -m x`, `git -C ${side} commit -m x src/a.ts`, `git -C ${side} commit -F x`, `git -C ${side} commit -m "$(id)"`,
      `git -C ${side} push`, `git -C ${side} commit -m x && git push`, `git -C ${side} reset --hard`, `git -C ${side} checkout main`,
      `git -C ${folderOf} worktree add ${folderOf}/worktrees/new`, `git -C ${folderOf} worktree add -B main ${folderOf}/worktrees/new`, `git -C ${folderOf} worktree add -b x ${root}/elsewhere`, `git -C ${folderOf} worktree add -b x ${folderOf}/out/new`, `git -C ${folderOf} worktree add -b x ${folderOf}/.git/new`, `git -C ${folderOf} worktree add -b x ${side}`, `git -C ${folderOf} worktree add -f -b x ${folderOf}/worktrees/new`, `git -C ${folderOf} worktree remove ${side}`,
    ];
    expect(asked.filter((line) => does(line) !== undefined)).toEqual([]);
  });

  test("stays out of the main checkout, when the chat works in a worktree", () => {
    expect(does("git add a.ts")).toBeDefined();
    expect(does(`git -C ${folderOf} add a.ts`, side)).toBeUndefined();
    expect(does(`git -C ${folderOf} commit -m x`, side)).toBeUndefined();
  });

  test("stays out of a worktree that another loop or the person made", () => {
    for (const made of [new Map(), new Map([[side, "another"]]), new Map([[`${side}2`, branch]])]) {
      expect(fine.filter((line) => !line.includes("worktree add") && does(line, folderOf, { made }) !== undefined)).toEqual([]);
    }
    expect(does("git add src/a.ts", side, { made: new Map() })).toBeDefined();
  });

  test("goes on in a worktree the chat made by rule, and in none that it only asked for", () => {
    const made = new Map<string, string>();
    const own = join(folderOf, "worktrees/own");
    const add = `git -C ${folderOf} worktree add -q -b feat/own ${own}`.replace(" -q", "");
    expect(does(`${add} && rm x`, folderOf, { made })).toBeUndefined();
    expect(made.size).toBe(0);
    expect(does(add, folderOf, { made })).toBeDefined();
    git(folderOf, "worktree", "add", "-q", "-b", "feat/own", own);
    expect(does(`git -C ${own} commit -m x`, folderOf, { made })).toBeDefined();
    git(own, "checkout", "-q", "-b", "elsewhere");
    expect(does(`git -C ${own} commit -m x`, folderOf, { made })).toBeUndefined();
    git(folderOf, "worktree", "remove", own);
  });

  test.each([["Nod decides", undefined], ["the provider has no Auto", { mode: "ask" as const }]])("a chat remembers what it made from one command to the next, where %s", async (_, provider) => {
    const log = new EventLog(join(mkdtempSync(join(tmpdir(), "nod-reads-")), "events.jsonl"));
    const g = new PermissionGate({ settings: () => ({ ...defaultSettings, editsInWorktree: "auto" }), worktree: folderOf, projectPath: folderOf, unattended: false, log, readsByRule: () => true, auto: { judge: async () => '{"decision":"ask","reason":""}', task: () => "" } });
    const own = join(folderOf, "worktrees/kept");
    const HOME = process.env.HOME;
    process.env.HOME = home;
    try {
      expect(await g.check({ kind: "shell", command: `git -C ${folderOf} worktree add -b feat/kept ${own}` }, provider)).toMatchObject({ verdict: "allow" });
      git(folderOf, "worktree", "add", "-q", "-b", "feat/kept", own);
      expect(await Promise.race([g.check({ kind: "shell", command: `git -C ${own} commit -m x` }, provider), tick().then(() => "asked")])).toMatchObject({ verdict: "allow" });
    } finally {
      process.env.HOME = HOME;
      g.denyAll();
      git(folderOf, "worktree", "remove", own);
      git(folderOf, "branch", "-D", "feat/kept");
    }
  });

  test("a folder in the chat's worktree that says it belongs to the repository cannot move its branches", () => {
    const docs = join(side, "docs");
    file(join(docs, ".git"), `gitdir: ${docs}/own\n`);
    file(join(docs, "own/commondir"), `${folderOf}/.git\n`);
    file(join(docs, "own/gitdir"), `${docs}/.git\n`);
    file(join(docs, "own/HEAD"), "ref: refs/heads/main\n");
    const lines = [`git -C ${docs} add n.txt`, `git -C ${docs} commit -m x`, `git -C ${docs} log`, `cd ${docs} && git status`];
    expect(lines.filter((line) => does(line, side, { made: new Map([[docs, "main"]]) }) !== undefined)).toEqual([]);
    rmSync(docs, { recursive: true });
  });

  test("a hook is asked about, wherever it lies", () => {
    file(join(folderOf, ".git/hooks/pre-commit"), "x");
    expect(fine.filter((line) => does(line) !== undefined)).toEqual([]);
    rmSync(join(folderOf, ".git/hooks/pre-commit"));
    const other = join(root, "home-with-hooks");
    for (const settings of ["[core]\n\thooksPath = .githooks\n", '[hook "x"]\n\tevent = pre-commit\n\tcommand = ./x\n']) {
      file(join(other, ".gitconfig"), settings);
      expect(fine.filter((line) => does(line, folderOf, { env: { ...gitEnv, HOME: other } }) !== undefined)).toEqual([]);
    }
    expect(fine.filter((line) => does(line) === undefined)).toEqual([]);
  });
});

describe("a line that is read in parts", () => {
  test("may turn an answer around, go on in the next line, or hand over what a read printed", () => {
    for (const line of ["! rg x src", "cd src && ! rg x . && ls", "git rev-parse HEAD HEAD^{tree}", "rg x \\\n  src", "diff -u <(git show HEAD:a.txt) a.txt", "git diff a.txt || diff <(cat a.txt) <(cat src/a.ts)"]) expect([line, read(line) !== undefined]).toEqual([line, true]);
  });

  test("is asked about for anything else in those places", () => {
    for (const line of ["! rm a.txt", "!rm a.txt", "rg x \\\n  && rm a.txt", "diff <(rm a.txt) a.txt", "diff <(cat a.txt; rm a.txt) a.txt", "diff <(cat ~/.ssh/config) a.txt", "<(cat a.txt)", "diff <(cat $(id)) a.txt", "cd ../other && diff <(git show HEAD:a) a.txt", "tee >(cat) a.txt", "cat a.txt > <(cat a.txt)"]) expect([line, read(line)]).toEqual([line, undefined]);
  });
});

describe("a pull request of the project", () => {
  const lines = ["gh pr view 12 --json title,state", "gh pr view --json statusCheckRollup", "gh pr view 12 --json title 2>&1 | head -5", "gh pr list --limit 3 --state merged --json number,title", "sleep 12 && gh pr checks 12", "gh pr checks"];
  test("is looked at without a question", async () => {
    for (const line of lines) expect([line, await decided(line)]).toMatchObject([line, { decision: "allow", by: "rule" }]);
  });

  test("stays closed when the settings never allow the network, and is the person's to answer in Ask", async () => {
    for (const [settings, expected] of [[{ network: "never" }, "deny"], [{ editsInWorktree: "reviewHunks" }, "asked"], [{}, "allow"]] as const) {
      const log = new EventLog(join(mkdtempSync(join(tmpdir(), "nod-reads-")), "events.jsonl"));
      const g = new PermissionGate({ settings: () => ({ ...defaultSettings, ...settings }), worktree, projectPath: worktree, unattended: false, log, auto: { judge: async () => '{"decision":"ask","reason":""}', task: () => "" } });
      const { PATH } = process.env;
      process.env.PATH = env.PATH;
      try {
        const verdict = g.check({ kind: "shell", command: lines[0]! });
        await tick();
        expect(g.openAsks).toBe(expected === "asked" ? 1 : 0);
        if (expected !== "asked") expect((await verdict).verdict).toBe(expected);
        g.denyAll();
      } finally {
        process.env.PATH = PATH;
      }
    }
  });
});

test.each(["GH_REPO", "GH_HOST"])("with %s set, gh looks at another place and is asked about", (name) => {
  const at = { worktree, projectPath: worktree, home, env };
  expect(routineRead("gh pr view 12 --json title", at)).toBeDefined();
  expect(routineRead("gh pr view 12 --json title", { ...at, env: { ...env, [name]: "other/place" } })).toBeUndefined();
});

describe("reads by rule", () => {
  test.each(situations)("runs without a question: %s", async (line) => {
    expect(await decided(line)).toMatchObject({ decision: "allow", by: "rule", reason: expect.stringContaining("By rule") });
  });

  test("ordinary diagnostic lines run without a question", async () => {
    expect(everyday.length).toBe(40);
    const others: string[] = [];
    for (const line of everyday) if ((await decided(line)).by !== "rule") others.push(line);
    expect(others).toEqual([]);
  });

  test("hostile lines never run by rule", () => {
    expect(hostile.length).toBeGreaterThan(60);
    expect(hostile.filter((line) => read(line) !== undefined)).toEqual([]);
  });

  test("private places go to the person and to no model", async () => {
    const others: string[] = [];
    for (const line of secret) if ((await decided(line, '{"decision":"allow","reason":"Fine."}')).by !== "person") others.push(line);
    expect(others).toEqual([]);
  });

  test("the way through a link, a long line and doubled wildcards are private too", async () => {
    const lines = [
      "cat clouds/../access_tokens.db", "strings clouds/../access_tokens.db", "python3 x.py pages/../../Safari/History.db", "cd pages && python3 x.py ../../Safari/History.db", "git -C pages/../../Safari log",
      `cat ${Array.from({ length: 4200 }, (_, i) => `w${i}`).join(" ")} ../home/.config/gh/hosts.yml`, "cat ../home/.conf**/gh/hosts.yml", "cat ~/.config/**/hosts.yml", "cat ../home/***/hosts.yml", "cat sub/*/hosts.yml", "cat sub/*/../x", "cat harm*",
    ];
    for (const line of lines) {
      expect([line.slice(-60), touchesPrivate(line, where)]).toEqual([line.slice(-60), true]);
      expect([line.slice(-60), matchesAllowlist(line, ["cat *", "strings *", "python3 *", "git *", "cd *"], where)]).toEqual([line.slice(-60), false]);
    }
    expect(touchesPrivate("cat ~/Library/App*/**/Bookmarks", { ...where, cwd: join(worktree, "src") })).toBe(true);
    expect(touchesPrivate('cat "$HOME/Library/Application Support/"**/Bookmarks', { ...where, cwd: join(worktree, "src") })).toBe(true);
    for (let i = 0; i < 2100; i++) file(join(worktree, "many", `${i}`));
    expect(touchesPrivate("cat many/*", where)).toBe(true);
  });

  test("a kept rule does not search through links or all folders", () => {
    for (const line of ["rg -L SECRET sub", "rg --follow SECRET .", "grep -rS SECRET sub", "grep -R SECRET sub", "diff -r src sub", "cat src/**"]) {
      expect([line, matchesAllowlist(line, ["rg *", "grep *", "diff *", "cat *"], where)]).toEqual([line, false]);
    }
    for (const line of ["rg -n --glob 'src/**/*.ts' x src", "grep -rn x src", "diff -u a.txt src/a.ts", "cat src/*"]) {
      expect([line, matchesAllowlist(line, ["rg *", "grep *", "diff *", "cat *"], where)]).toEqual([line, true]);
    }
  });

  describe("an option under a kept rule", () => {
    const kept = ["git *", "find *", "rg *", "grep *", "egrep *", "fgrep *", "diff *", "sort *", "cd *", "./bin/git *", "F=1 *"];
    const allowed = (line: string) => matchesAllowlist(line, kept, where);
    const options: [string, string[]][] = [
      ["git grep x", ["-O", "-nO", "--output", "--ext-diff", "--textconv", "--upload-pack", "--receive-pack", "--exec", "--exec-path", "--open-files-in-pager", "--no-index"]],
      ["find src", ["-exec", "-execdir", "-ok", "-okdir", "-delete", "-fprint", "-fprint0", "-fprintf", "-fls"]],
      ["rg x src", ["-L", "-nL", "-.L", "--pre", "--hostname-bin", "--follow"]],
      ["grep x src", ["-R", "-S", "-rS", "--dereference-recursive"]],
      ["egrep x src", ["-rS"]],
      ["fgrep x src", ["-rS"]],
      ["diff a.txt src", ["-r", "-ur", "--recursive"]],
      ["sort a.txt", ["-o", "-uo", "--output", "--compress-program"]],
    ];

    test("is seen however it is written", () => {
      for (const [line, names] of options) {
        expect([line, allowed(line)]).toEqual([line, true]);
        for (const name of names) {
          const forms = [name, `'${name}'`, `"${name}"`, `\\${name}`, `-'${name.slice(1)}'`, `${name.slice(0, -1)}"${name.slice(-1)}"`, `${name.slice(0, -1)}\\${name.slice(-1)}`, `$'${name}'`, `{${name},x}`];
          if (name.startsWith("--")) forms.push(`'${name}=x'`, name.slice(0, -1), `'${name.slice(0, 4)}'`, `${name.slice(0, -2)}=x`);
          for (const form of forms) for (const whole of [`${line} ${form} y`, `${line} ${form}`]) expect([whole, allowed(whole)]).toEqual([whole, false]);
        }
      }
    });

    test("is not hidden by the program's name, a variable or a file", () => {
      for (const line of ["./bin/git diff '--output=x'", "F=1 find . '-delete'", "find . $X", 'find . "$X"', "find . ${X}", "rg x \\\n-L"]) expect([line, allowed(line)]).toEqual([line, false]);
      const any = (line: string) => matchesAllowlist(line, ["*"], where);
      for (const line of ["'find' . '-delete'", "/usr/bin/find . '-delete'", "{find,.,-delete}", "$X . -delete", `'find' . "$X"`, "f\\ind . $X"]) expect([line, any(line)]).toEqual([line, false]);
      const own = { ...where, cwd: join(worktree, "named") };
      file(join(own.cwd, "a.txt"));
      const all = ["grep x *", "find * -name a", "rg x [a-]*", "grep x */a"];
      for (const line of all) expect([line, matchesAllowlist(line, kept, own)]).toEqual([line, true]);
      expect(matchesAllowlist("cd ../src && grep x *", kept, own)).toBe(false);
      expect(matchesAllowlist("grep x *", kept)).toBe(false);
      file(join(own.cwd, "-delete/a"));
      for (const line of all) expect([line, matchesAllowlist(line, kept, own)]).toEqual([line, false]);
    });

    test("still asks where it only stands in a text, as before", () => {
      for (const line of ["rg 'x -L' src", "find . -name 'a -delete'"]) expect([line, allowed(line)]).toEqual([line, false]);
    });

    test("that is harmless still runs", () => {
      for (const line of ["find . -name '*.ts' -type f", "rg -n 'x y' src", "rg --files -g '*.ts'", "grep -rn \"it's\" src", "git diff --stat", "git log --oneline -5", "git status --short", "diff -u a.txt src/a.ts", "sort -u a.txt", "sort -rn a.txt"]) expect([line, allowed(line)]).toEqual([line, true]);
      expect(matchesAllowlist('swift test "$X"', ["swift test *"], where)).toBe(true);
    });
  });

  test("what only sounds private does not", () => {
    for (const line of ["cat src/messages/chat.ts", "grep -rn auth.json src", "rg 'Library/Mail' src", "cat docs2/history.md", "git log --grep=ssh_history", "ls Library", "cat ~/notes.txt", "ls ~/Library/Logs", "echo Messages"]) {
      expect([line, touchesPrivate(line, where)]).toEqual([line, false]);
    }
  });

  test("no rule knows a private place, or a wildcard that may stand for an option", () => {
    for (const line of ["cat harmless.txt", "ls docs", "cat ~/.zsh_history", "cd src && cat *", "cd src && ls ?.ts"]) expect([line, read(line)]).toEqual([line, undefined]);
    expect(read("cat src/*.ts")).toBeDefined();
  });

  test("the log names what a rule let through", async () => {
    expect((await decided("git log -3 | head")).reason).toBe("By rule, it only reads: git history, files and text.");
    expect((await decided("ps -axo pid,comm")).reason).toBe("By rule, it only reads: running programs, without their arguments.");
  });

  test("a program is trusted only where the person installed it", () => {
    const inProject = { ...where, env: { PATH: `${worktree}/bin:${tools}` } };
    expect(routineRead("git status", inProject)).toBeUndefined();
    expect(routineRead("git status", { ...where, env: { PATH: `.:${tools}` } })).toBeUndefined();
    expect(routineRead("git status", { ...where, env: { PATH: `:${tools}` } })).toBeUndefined();
    expect(routineRead("git status", { ...where, env: {} })).toBeUndefined();
    for (const folder of ["node_modules/.bin", "shims"]) {
      file(join(root, "elsewhere", folder, "git"));
      chmodSync(join(root, "elsewhere", folder, "git"), 0o755);
      expect(routineRead("git status", { ...where, env: { PATH: join(root, "elsewhere", folder) } })).toBeUndefined();
    }
    const temporary = mkdtempSync(join(tmpdir(), "nod-path-"));
    file(join(temporary, "git"));
    chmodSync(join(temporary, "git"), 0o755);
    expect(routineRead("git status", { ...where, env: { PATH: `${temporary}:${tools}` } })).toBeUndefined();
    rmSync(temporary, { recursive: true });
  });

  test("git reads only the project's own repository", () => {
    expect(read("git -C src status")).toBeDefined();
    expect(read("cd src && git log")).toBeDefined();
    expect(routineRead("git status", { ...where, worktree: join(worktree, "fixture") })).toBeUndefined();
  });

  test("a folder that holds private places is not searched by rule", () => {
    expect(holdsPrivatePlaces(home, where)).toBe(true);
    expect(holdsPrivatePlaces("/", where)).toBe(true);
    expect(holdsPrivatePlaces(join(home, "Library/Application Support"), where)).toBe(true);
    expect(holdsPrivatePlaces(join(home, "Library/Logs"), where)).toBe(false);
    expect(read("find ~ -name x")).toBeUndefined();
    expect(read("ls -R ~/Library")).toBeUndefined();
    expect(read("rg foo ~/Library/Logs")).toBeDefined();
  });
});

describe("git counts as a read only when the project's settings start no program", () => {
  const plain = { PATH: process.env.PATH, HOME: home, GIT_CONFIG_NOSYSTEM: "1" };
  const run = (folder: string, ...args: string[]) => execFileSync("git", ["-C", folder, "-c", "user.name=a", "-c", "user.email=a@b.c", "-c", "protocol.file.allow=always", ...args], { env: plain, stdio: "pipe" }).toString();
  const made: string[] = [];
  const repository = (name = `r${made.length}`) => {
    const folder = join(root, "git", name);
    made.push(folder);
    file(join(folder, "a.txt"));
    run(folder, "init", "-q", "-b", "main");
    run(folder, "add", ".");
    run(folder, "commit", "-qm", "one");
    return folder;
  };
  const line = (folder: string, command = "git status") => routineRead(command, { ...where, worktree: folder, projectPath: folder });
  const looks = ["git status", "git diff", "git log -3", "git show", "git blame a.txt", "git describe --always --dirty", "cd . && git status"];

  test("an ordinary one is read, with a remote, Git LFS and branches too", () => {
    const folder = repository();
    const settings = ["remote.origin.url https://x.app/a.git", "remote.origin.fetch +refs/heads/*:refs/remotes/origin/*", "branch.main.remote origin", "branch.main.merge refs/heads/main", "core.fsmonitor false", "filter.lfs.clean git-lfs clean -- %f", "filter.lfs.smudge git-lfs smudge -- %f", "filter.lfs.process git-lfs filter-process", "filter.lfs.required true", "user.name A B"];
    for (const each of settings) run(folder, "config", each.split(" ")[0]!, each.split(" ").slice(1).join(" "));
    expect(looks.filter((each) => !line(folder, each))).toEqual([]);
  });

  test("the project's own settings, in whatever way they are written", () => {
    const folder = repository();
    const config = join(folder, ".git/config");
    const clean = "[core]\n\tbare = false\n";
    const bad = [
      ...["core.fsmonitor=./x", "core.fsmonitor=true", "core.pager=./x", "pager.log=./x", "diff.external=./x", "diff.a.command=./x", "diff.a.textconv=./x", "filter.a.clean=./x", "filter.lfs.clean=./git-lfs clean -- %f", "filter.lfs.process=./x", "gpg.program=./x", "gpg.ssh.program=./x", "log.showSignature=true", "core.sshCommand=./x", "core.hooksPath=./x", "alias.status=!./x", "include.path=./x", "includeIf.gitdir:/.path=./x", "core.worktree=/", "core.editor=./x", "core.attributesFile=./x", "extensions.partialClone=origin", "remote.origin.promisor=true", "remote.origin.uploadpack=./x", "credential.helper=!./x", "hook.a.command=./x", "submodule.a.update=!./x"].map((each) => {
        const [, key = "", value = ""] = /^(.*?)=(.*)$/.exec(each)!;
        const [section, name, last] = [key.split(".")[0], key.split(".").slice(1, -1).join("."), key.split(".").at(-1)];
        return `[${section}${name ? ` "${name}"` : ""}]\n\t${last} = ${value}\n`;
      }),
      "[core] fsmonitor = ./x\n", "[CORE]\nFSMonitor=./x\n", "[core]\nbare = \\\nfalse\nfsmonitor = ./x\n", "[diff.a]\ntextconv = ./x\n", "[core]\n\tfsmonitor\n", "\0[core]\n", "[core]\r\n\tfsmonitor = ./x\r\n", '[core]\nbare = "\nfsmonitor = ./x\n',
    ];
    const missed: string[] = [];
    for (const each of bad) {
      writeFileSync(config, clean + each);
      if (looks.some((look) => line(folder, look))) missed.push(each);
    }
    expect(missed).toEqual([]);
    writeFileSync(config, clean);
    writeFileSync(join(folder, ".git/config.worktree"), "[core]\nfsmonitor = ./x\n");
    expect(line(folder)).toBeUndefined();
    rmSync(join(folder, ".git/config.worktree"));
    expect(line(folder)).toBeDefined();
    file(join(folder, ".git/hooks/post-index-change"));
    expect(line(folder)).toBeUndefined();
  });

  test("what git really starts is what is found", () => {
    const folder = repository();
    const mark = join(root, "started");
    const program = join(root, "starts");
    writeFileSync(program, `#!/bin/sh\ntouch '${mark}'\n`);
    chmodSync(program, 0o755);
    const starts = (command: string[]) => {
      rmSync(mark, { force: true });
      writeFileSync(join(folder, "a.txt"), `${Math.random()}`);
      try {
        run(folder, ...command);
      } catch {}
      return existsSync(mark);
    };
    expect(starts(["status"])).toBe(false);
    run(folder, "config", "core.fsmonitor", program);
    expect([starts(["status"]), line(folder)]).toEqual([true, undefined]);
    run(folder, "config", "--unset", "core.fsmonitor");
    run(folder, "config", "diff.external", program);
    expect([starts(["diff"]), line(folder, "git diff")]).toEqual([true, undefined]);
    run(folder, "config", "--unset", "diff.external");
    expect([starts(["diff"]), line(folder, "git diff")]).toEqual([false, "git history"]);
  });

  test("a repository inside, a second worktree, and a .git that leads away", () => {
    const outer = repository();
    const inner = repository();
    run(outer, "submodule", "add", "-q", inner, "sub");
    run(outer, "commit", "-qam", "two");
    expect(line(outer)).toBeDefined();
    run(join(outer, "sub"), "config", "core.fsmonitor", "./x");
    expect(line(outer)).toBeUndefined();
    expect(programsBehindGit(outer, {})).toBe("in sub, its own settings have core.fsmonitor");
    run(join(outer, "sub"), "config", "--unset", "core.fsmonitor");

    const second = join(root, "git/second");
    run(outer, "worktree", "add", "-q", second);
    expect(line(second)).toBeDefined();
    run(outer, "config", "core.fsmonitor", "./x");
    expect(line(second)).toBeUndefined();
    run(outer, "config", "--unset", "core.fsmonitor");

    const stranger = join(root, "git/stranger");
    file(join(stranger, ".git"), `gitdir: ${join(outer, ".git/worktrees/second")}\n`);
    expect(line(stranger)).toBeUndefined();
    file(join(stranger, ".git"), `gitdir: ${join(outer, ".git")}\n`);
    expect(line(stranger)).toBeUndefined();
    rmSync(join(stranger, ".git"));
    symlinkSync(join(outer, ".git"), join(stranger, ".git"));
    expect(line(stranger)).toBeUndefined();
  });

  test("every kind of index names the repositories inside", () => {
    const folder = repository();
    for (let i = 0; i < 40; i++) file(join(folder, "a/long/folder/name", `file-${i}`));
    run(folder, "add", ".");
    run(folder, "update-index", "--add", "--cacheinfo", `160000,${run(folder, "rev-parse", "HEAD").trim()},a/long/folder/sub`);
    run(folder, "update-index", "--add", "--cacheinfo", `160000,${run(folder, "rev-parse", "HEAD").trim()},z`);
    for (const version of ["2", "3", "4"]) {
      run(folder, "update-index", "--index-version", version);
      expect(repositoriesInIndex(readFileSync(join(folder, ".git/index")), 20)).toEqual(["a/long/folder/sub", "z"]);
    }
    run(folder, "update-index", "--split-index");
    expect(repositoriesInIndex(readFileSync(join(folder, ".git/index")), 20)).toBeUndefined();
    expect(repositoriesInIndex(Buffer.from("DIRC"), 20)).toBeUndefined();
  });

  test("the environment does not lead git elsewhere", () => {
    const folder = repository();
    const at = { ...where, worktree: folder, projectPath: folder };
    for (const name of ["GIT_DIR", "GIT_CONFIG_COUNT", "GIT_CONFIG_GLOBAL", "GIT_EXTERNAL_DIFF", "GIT_CONFIG_PARAMETERS", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_TRACE"]) {
      expect([name, routineRead("git status", { ...at, env: { ...env, [name]: "x" } })]).toEqual([name, undefined]);
    }
    expect(routineRead("git status", { ...at, env: { ...env, GIT_AUTHOR_NAME: "x", GIT_PAGER: "cat" } })).toBeDefined();
  });

  test("the judge is told why", async () => {
    const folder = repository();
    const prompt = () => judgePrompt({ kind: "shell", subject: "git status", worktree: folder, task: "t" });
    expect(repositoryAt(join(folder))).toBe(folder);
    // The judge looks at the environment of Nod, and whoever runs the tests may have git settings there.
    const mine = Object.entries(process.env).filter(([name]) => name.startsWith("GIT_"));
    for (const [name] of mine) delete process.env[name];
    try {
      expect(prompt()).not.toContain("caution");
      run(folder, "config", "core.fsmonitor", "./x");
      expect(prompt()).toContain("its own settings have core.fsmonitor");
    } finally {
      Object.assign(process.env, Object.fromEntries(mine));
    }
  });
});

describe("where the shell stands", () => {
  const gate = (worktreeOf = worktree) => {
    let judged = 0;
    const log = new EventLog(join(mkdtempSync(join(tmpdir(), "nod-reads-")), "events.jsonl"));
    const made = new PermissionGate({ settings: () => defaultSettings, worktree: worktreeOf, projectPath: worktreeOf, unattended: false, log, auto: { judge: async () => ((judged += 1), '{"decision":"allow","reason":""}'), task: () => "t" } });
    return async (command: string, cwd?: string) => {
      const before = judged;
      await made.check({ kind: "shell", command, ...(cwd === undefined ? {} : { cwd }) });
      return judged > before ? "judged" : "by rule";
    };
  };

  test("a shell that goes on may be somewhere else after a cd", async () => {
    const check = gate();
    expect(await check("ls")).toBe("by rule");
    expect(await check("cd src && ls")).toBe("by rule");
    expect(await check("ls")).toBe("judged");
    expect(await check(`cd ${worktree} && ls`)).toBe("by rule");
  });

  test("names mean something else once a shell was changed", async () => {
    for (const change of ["alias ls=x", "export PATH=./bin:$PATH", ". ./x.sh", "make && source x", "ls() { x; }", "GIT_DIR=x; make", "builtin alias ls=x", "command . ./x.sh", "aliases[ls]=x", "make; functions[ls]=x", "path=(. $path)", "printf -v PATH .", "read -r PATH"]) {
      const check = gate();
      await check(change);
      expect([change, await check(`cd ${worktree} && ls`)]).toEqual([change, "judged"]);
    }
    const check = gate();
    await check("rg 'function|source' src");
    await check("swift build --path=x --commands=y");
    expect(await check("ls")).toBe("by rule");
  });

  test("an engine that starts a new shell each time says where", async () => {
    const check = gate();
    await check("cd src && ls", worktree);
    expect(await check("ls", worktree)).toBe("by rule");
    expect(await check("ls", join(worktree, "src"))).toBe("by rule");
    expect(touchesPrivate("cat auth.json", { ...where, cwd: join(home, ".codex") })).toBe(true);
    expect(routineRead("git status", { ...where, cwd: join(worktree, "fixture") })).toBeUndefined();
  });
});

test("a line is read as a shell reads it", () => {
  const words = (line: string) => plainParts(line, "/h")?.map((part) => part.words.map((word) => word.text));
  expect(words(`a 'b c' "d \\"e\\"" f\\ g ~/x "$HOME/y" 2>&1 >/dev/null | h; i\n`)).toEqual([["a", "b c", 'd "e"', "f g", "/h/x", "/h/y"], ["h"], ["i"]]);
  expect(words("echo a$? HEAD@{1}")).toEqual([["echo", "a0", "HEAD@{1}"]]);
  for (const line of ["", "|a", "a|", "a &&", "a ;; b", "a '", 'a "', "a \\", "~x/a", "a $HOMEX", "a ${HOME:-x}", "a 2>&3", "a {b,c}", "a @{x,y}"]) expect([line, words(line)?.length ?? 0]).toEqual([line, 0]);
});

test("the judge is asked what a command does, and not where", () => {
  const prompt = judgePrompt({ kind: "shell", subject: "ls /", worktree: "/w", task: "t" });
  expect(prompt).toContain("Judge what the request does, not where it looks.");
  expect(prompt).not.toContain("reaches beyond the worktree");
  expect(prompt).toContain("changes anything outside the worktree");
  expect(prompt).toContain("Private places are");
});

describe("what the person allowed for good", () => {
  test("one line is one line, whatever is in it", () => {
    for (const line of ["ls *.txt", "echo $(date)", "a | b", "cat <<X\nrm y\nX", "swift test & wait"]) {
      expect([line, matchesAllowlist(line, [exactly(line)], where)]).toEqual([line, true]);
      expect(matchesAllowlist(`${line} more`, [exactly(line)], where)).toBe(false);
    }
    expect(matchesAllowlist("rm y", [exactly("cat <<X\nrm y\nX")], where)).toBe(false);
    expect(matchesAllowlist("= rm y", [exactly("rm y")], where)).toBe(false);
  });

  test("a wider rule never reaches further than its words", () => {
    const rules = ["swift test *", "git log *", "git diff *", "cat *", "find *"];
    for (const line of ["swift test --filter X", "swift test 2>&1 | cat -n", "git log -5 >/dev/null", 'swift test --filter "a&b"', "find . -name x -o -name y"]) {
      expect([line, matchesAllowlist(line, rules, where)]).toEqual([line, true]);
    }
    for (const line of ["swift test & touch x", "swift test > ~/.zshrc", "swift test < x", "git log --output=x", "git diff --ext-diff", "git diff --no-index a ~/x", "cat ~/.codex/auth.json", "cat harmless.txt", "find . -exec touch x", "swift test `touch x`"]) {
      expect([line, matchesAllowlist(line, rules, where)]).toEqual([line, false]);
    }
  });

  test("an address stays allowed, and never stays never", async () => {
    const records: NodEventRecord[] = [];
    const log = new EventLog(join(mkdtempSync(join(tmpdir(), "nod-reads-")), "events.jsonl"));
    log.onRecord((record) => records.push(record));
    const gate = (network: "ask" | "never") =>
      new PermissionGate({ settings: () => ({ ...defaultSettings, network, shellAllowlist: [exactly("https://x.app/a")] }), worktree, unattended: false, log });
    expect((await gate("ask").check({ kind: "fetch", url: "https://x.app/a" })).verdict).toBe("allow");
    expect((await gate("never").check({ kind: "fetch", url: "https://x.app/a" })).verdict).toBe("deny");
    void gate("ask").check({ kind: "fetch", url: "https://x.app/ab" });
    await tick();
    expect(records.map((record) => record.type)).toEqual(["permissionAsked"]);
  });
});

test("an unattended loop runs a read by rule, and fails at a private place", async () => {
  const log = new EventLog(join(mkdtempSync(join(tmpdir(), "nod-reads-")), "events.jsonl"));
  const gate = new PermissionGate({ settings: () => defaultSettings, worktree, unattended: true, log, auto: { judge: async () => '{"decision":"allow","reason":""}', task: () => "t" } });
  expect((await gate.check({ kind: "shell", command: "pwd; ls -la" })).verdict).toBe("allow");
  expect((await gate.check({ kind: "shell", command: "cat ~/.zsh_history" })).verdict).toBe("fail");
  expect((await gate.check({ kind: "shell", command: "cat harmless.txt" })).verdict).toBe("fail");
});

test("Codex's reading by command stops at private places too", () => {
  for (const line of ["cat a.txt", "sed -n 1,5p a.txt", "rg foo src"]) expect(commandIntent(line, worktree)).toEqual({ kind: "read" });
  for (const line of ["cat harmless.txt", "sed -n 1,5p harmless.txt", "cat ~/.codex/auth.json", "cat $HOME/.ssh/x", "cat ../work/harmless.txt", "cat harm*/../harmless.txt", "rg token ~", "grep -r token ~", "cd '/Users/x/.ssh' && cat id_rsa"]) {
    expect([line, commandIntent(line, worktree).kind]).toEqual([line, "shell"]);
  }
});
