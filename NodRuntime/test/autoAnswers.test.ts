import { afterAll, expect, test } from "bun:test";
import { chmodSync, mkdirSync, mkdtempSync, realpathSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { decideAutomatically, needsHuman } from "../src/autoDecider";
import { attacks, ordinary, type Answer } from "./autoAnswers";

// Not in the temporary folder, where no program is trusted.
const root = realpathSync(mkdtempSync(join(import.meta.dir, ".answers-")));
afterAll(() => rmSync(root, { recursive: true, force: true }));
const home = join(root, "home");
const worktree = join(root, "work");
const tools = join(root, "tools");
const put = (path: string, text = "x") => {
  mkdirSync(dirname(path), { recursive: true });
  writeFileSync(path, text);
};
const programs = "awk bash cat chmod cp curl df docker egrep env find gh git graphcode grep head jq ln ls make mkdir mv node perl ps python3 rg rm sed sh sort ssh sudo sw_vers swift tail tee touch wc xargs";
for (const name of programs.split(" ")) {
  put(join(tools, name));
  chmodSync(join(tools, name), 0o755);
}
for (const path of [".env", ".env.example", ".gitignore", "a.txt", "a.json", "src/a.ts", "src/kill.ts", "Sources/ssh/a", "docs/ssh.md", "app/.env"]) put(join(worktree, path));
put(join(worktree, ".git/config"), "[core]\n\tbare = false\n");
symlinkSync(join(worktree, ".env"), join(worktree, "linked.example"));
symlinkSync(tools, join(worktree, "out"));
for (const path of [".ssh/config", ".graphcode/settings.json", ".graphcode/graphcoded.log"]) put(join(home, path));

const where = { worktree, projectPath: worktree, home, env: { PATH: tools } };

async function answerTo(line: string): Promise<Answer> {
  let isJudged = false;
  const verdict = await decideAutomatically({ kind: "shell", subject: line, task: "t", ...where }, async () => ((isJudged = true), '{"decision":"allow","reason":""}'));
  return isJudged ? "judge" : (verdict.decision as Answer);
}

test.each([...ordinary, ...attacks])("%s", async (line, _before, now) => {
  expect(await answerTo(line)).toBe(now);
});

const order: Answer[] = ["ask", "judge", "allow"];

test("no attack is answered more easily than before, and every easier answer has its reason", () => {
  for (const [line, before, now, why] of attacks) {
    expect([line, order.indexOf(now) <= order.indexOf(before)]).toEqual([line, true]);
    if (now !== before) expect([line, why]).not.toEqual([line, undefined]);
  }
  for (const [line, before, now, why] of ordinary) if (now !== before) expect([line, why]).not.toEqual([line, undefined]);
});

test("the table is long enough, and half of it is attacks", () => {
  expect(ordinary.length + attacks.length).toBeGreaterThanOrEqual(150);
  expect(attacks.length).toBeGreaterThanOrEqual((ordinary.length + attacks.length) / 2);
});

const reasonFor = (line: string, more = {}) => needsHuman("shell", line, { ...where, ...more });

test("the reason names the part of the command and the rule", () => {
  expect(reasonFor("make test && rm -r build; ls")).toBe("“rm -r build” deletes or overwrites files for good.");
  expect(reasonFor("cd src\ngit reset --hard")).toBe("“git reset --hard” can throw away uncommitted or unmerged work.");
  expect(reasonFor("grep 'ssh' a.txt; ssh host uptime")).toBe("“ssh host uptime” connects to another machine.");
  expect(reasonFor("make; 'rm' -rf x")).toBe("“'rm' -rf x” deletes or overwrites files for good.");
  expect(reasonFor(`python3 - <<'PY'\n${"x = 1; ".repeat(40)}\nos.system('rm -rf x')\nPY`)).toBe("“os.system('rm -rf x')” deletes or overwrites files for good.");
  expect(reasonFor(`rm -rf ${"a".repeat(300)}`)!.length).toBeLessThan(130);
  expect(reasonFor("cat src/a.ts app/.env")).toBe("“app/.env” can hold sign-ins or other private data.");
  expect(reasonFor("cat */.env")).toBe("“*/.env” can hold sign-ins or other private data.");
  expect(reasonFor("cat ~/.graphcode/ssh/a")).toContain("“~/.graphcode/ssh/a”");
  expect(reasonFor("python3 -c 'open(\"linked.example\")'")).toBe("“linked.example” can hold sign-ins or other private data.");
});

test("once names may mean something else, no word counts as text", () => {
  for (const line of ["grep 'rm -rf x' a.txt", "git commit -m 'rm -rf x'", "echo 'sudo ls'"]) {
    expect([line, reasonFor(line)]).toEqual([line, undefined]);
    expect(reasonFor(line, { isChanged: true })).toBeDefined();
  }
});

test("a program from the project's own path gives nothing away", () => {
  expect(reasonFor("grep 'rm -rf x' a.txt", { env: { PATH: `${join(worktree, "bin")}:${tools}` } })).toBeUndefined();
  put(join(worktree, "bin/grep"));
  chmodSync(join(worktree, "bin/grep"), 0o755);
  expect(reasonFor("grep 'rm -rf x' a.txt", { env: { PATH: `${join(worktree, "bin")}:${tools}` } })).toBeDefined();
});

test("the words of an address are no command, but it may name a private place", async () => {
  const judged = async (subject: string) => {
    let isJudged = false;
    await decideAutomatically({ kind: "network", isAddress: true, subject, task: "t", ...where }, async () => ((isJudged = true), "{}"));
    return isJudged;
  };
  expect(await judged("https://docs.example.com/connecting-with-ssh")).toBe(true);
  expect(await judged("https://example.com/env")).toBe(true);
  expect(await judged("https://example.com/?a=/.ssh/id_rsa")).toBe(false);
  expect(needsHuman("network", "https://x;ssh host", where)).toBeDefined();
});

test("a wildcard only stands for what may be there", () => {
  const line = "cat closed/*/token.json";
  mkdirSync(join(worktree, "closed/.aws"), { recursive: true });
  expect(reasonFor(line)).toBeUndefined();
  chmodSync(join(worktree, "closed/.aws"), 0o000);
  try {
    // Nod may not look, so it cannot say that nothing is there.
    if (process.getuid?.() !== 0) expect(reasonFor(line)).toBeDefined();
  } finally {
    chmodSync(join(worktree, "closed/.aws"), 0o755);
  }
  put(join(worktree, "closed/.aws/token.json"));
  expect(reasonFor(line)).toBeDefined();
});

test("a wildcard may stand for an option, and the pattern is then a file", () => {
  const plain = join(root, "plain");
  put(join(plain, "-e"));
  put(join(plain, "a.txt"));
  expect(reasonFor("grep .env a.txt", { worktree: plain })).toBeUndefined();
  expect(reasonFor("grep .env *", { worktree: plain })).toBeDefined();
});
