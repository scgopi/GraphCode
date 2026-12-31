import { afterAll, describe, expect, test } from "bun:test";
import { chmodSync, mkdirSync, mkdtempSync, realpathSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { holdsOneOf, isInOneOf, ownFolders, personsPlaces } from "../src/ownFolders";

const root = realpathSync(mkdtempSync(join(tmpdir(), "nod-own-")));
afterAll(() => rmSync(root, { recursive: true, force: true }));
const make = (...names: string[]) => {
  const path = join(root, ...names);
  mkdirSync(path, { recursive: true });
  return path;
};

const home = make("Home");
make("Home", ".graphcode", "nod", "codex");
make("Home", ".graphcode-other", "nod");
make("Home", "work", "project");
const support = make("disk", "support");
const own = ownFolders(home, support);

describe("a project that holds GraphCode's own folder", () => {
  test.each([
    ["the home folder", home],
    ["the folder itself", join(home, ".graphcode")],
    ["that of another workspace", join(home, ".graphcode-other")],
    ["the folder of the providers' homes", join(home, ".graphcode", "nod")],
    ["one provider's home", join(home, ".graphcode", "nod", "codex")],
    ["a folder above a configured one", join(root, "disk")],
    ["the disk", "/"],
  ])("is %s", (_, project) => expect(holdsOneOf(own, project)).toBe(true));

  test.each([
    ["an ordinary project", join(home, "work", "project")],
    ["a folder beside it", join(home, "work")],
    ["a worktree kept in it", make("Home", ".graphcode", "worktrees", "a")],
    ["a folder that is not there", join(root, "nothing")],
  ])("is not %s", (_, project) => expect(holdsOneOf(own, project)).toBe(false));

  test("is known through links and in other letters", () => {
    symlinkSync(home, join(root, "way"));
    expect(holdsOneOf(own, join(root, "way"))).toBe(true);
    const led = make("led");
    symlinkSync(make("far", "away"), join(led, "support"));
    expect(holdsOneOf([join(led, "support")], led)).toBe(true);
    expect(holdsOneOf([join(led, "support")], join(root, "far"))).toBe(true);
    if (process.platform === "darwin") expect(holdsOneOf(own, join(root, "hOME"))).toBe(true);
  });
});

describe("a file in a folder of settings", () => {
  const settings = join(home, ".gemini");
  const files: [string, string, boolean][] = [
    ["in it", join(settings, "settings.json"), true],
    ["deeper in it", join(settings, "config", "mcp_config.json"), true],
    ["the folder itself", settings, true],
    ["in other letters", join(home, ".Gemini", "settings.json"), true],
    ["by a way round", `${home}/work/../.gemini/settings.json`, true],
    ["through a link", join(root, "round", ".gemini", "settings.json"), true],
    ["beside it", join(home, ".gemini-notes", "settings.json"), false],
    ["above it", join(home, "settings.json"), false],
  ];
  symlinkSync(home, join(root, "round"));

  test.each(files)("that is not there yet: %s", (_, path, isIn) => expect(isInOneOf([settings], path)).toBe(isIn));

  test("that is there", () => {
    make("Home", ".gemini");
    const inOtherLetters = files.filter(([name]) => name !== "in other letters" || process.platform === "darwin");
    for (const [, path, isIn] of inOtherLetters) expect(isInOneOf([settings], path)).toBe(isIn);
  });

  test("is known behind a link to a new file in it", () => {
    symlinkSync(join(make("Home", ".gemini"), "new.json"), join(home, "work", "loose"));
    expect(isInOneOf([settings], join(home, "work", "loose"))).toBe(true);
    symlinkSync("far/later", join(root, "support-link"));
    expect(holdsOneOf([join(root, "support-link")], make("far"))).toBe(true);
  });

  test("that is a link counts by both of its names", () => {
    symlinkSync(make("elsewhere"), join(home, ".copilot"));
    for (const path of [join(home, ".copilot", "x.json"), join(root, "elsewhere", "x.json")]) expect(isInOneOf([join(home, ".copilot")], path)).toBe(true);
  });
});

describe("the person's own files in a project, reached through links in the home folder", () => {
  let nth = 0;
  function kept() {
    const name = `person${++nth}`;
    const [home, project] = [make(name, "home"), make(name, "dotfiles")];
    const link = (from: string, to: string) => {
      mkdirSync(join(home, from, ".."), { recursive: true });
      symlinkSync(join(project, to), join(home, from));
    };
    return { home, project, link, controls: (file: string, at = project) => isInOneOf(personsPlaces(at, home), join(project, file)) };
  }

  test.each([".claude", ".codex", ".copilot", ".gemini", ".graphcode", ".agents", ".opencode", ".config/opencode"])("%s counts under any name", (name) => {
    const { project, link, controls } = kept();
    mkdirSync(join(project, "mine", "deep"), { recursive: true });
    link(name, "mine");
    expect(["mine/settings.json", "mine/deep/new.md", "mine", "readme.md", "mine2/settings.json"].map((file) => controls(file))).toEqual([true, true, true, false, false]);
  });

  test("single files count, also before they are there", () => {
    const { project, link, controls } = kept();
    writeFileSync(join(project, "zshrc"), "");
    link(".zshrc", "zshrc");
    link(".claude/settings.json", "claude-settings.json");
    link(".claude/skills", "skills");
    expect(["zshrc", "claude-settings.json", "skills/a/SKILL.md", "bashrc"].map((file) => controls(file))).toEqual([true, true, true, false]);
  });

  test.each(["hooks/guard.sh", "rules/style.md", "commands/ship.md", "agents/one.md", "skills/one/SKILL.md", "skills/one/a/b/c/d/e/f/run.sh", "prompts/a.md", "instructions/a.md", "extensions/a/index.ts", "plugins/a/hooks/x.sh", "command/a.md", "agent/a.md", "plugin/a.ts"])("a link at .claude/%s counts", (from) => {
    const { project, link, controls } = kept();
    writeFileSync(join(project, "kept"), "");
    link(`.claude/${from}`, "kept");
    expect(["kept", "other"].map((file) => controls(file))).toEqual([true, false]);
  });

  test("a link in a linked folder counts, and a circle of links comes to an end", () => {
    const { project, link, controls } = kept();
    mkdirSync(join(project, "hooks"));
    link(".claude/hooks", "hooks");
    symlinkSync(join(project, "guard.sh"), join(project, "hooks", "guard.sh"));
    for (const name of ["again", "and-again"]) symlinkSync(join(project, "hooks"), join(project, "hooks", name));
    expect(["guard.sh", "other.sh"].map((file) => controls(file))).toEqual([true, false]);
  });

  test("a link in a folder outside the project that is linked in turn counts", () => {
    const { home, project, controls } = kept();
    const outside = join(home, "..", "outside", "one");
    mkdirSync(outside, { recursive: true });
    symlinkSync(join(project, "skill.md"), join(outside, "SKILL.md"));
    mkdirSync(join(home, ".claude", "skills"), { recursive: true });
    symlinkSync(outside, join(home, ".claude", "skills", "one"));
    expect(["skill.md", "other.md"].map((file) => controls(file))).toEqual([true, false]);
  });

  test("with more in them than can be looked at, every step in the project is asked about", () => {
    const { home, project, link } = kept();
    link(".claude/skills/one/SKILL.md", "skill.md");
    for (let n = 0; n < 10; n++) writeFileSync(join(home, ".claude", "skills", "one", `${n}`), "");
    const asked = (most: number) => isInOneOf(personsPlaces(project, home, most), join(project, "src", "a.ts"));
    expect([asked(12), asked(11)]).toEqual([false, true]);
  });

  test("a link to itself and a folder that cannot be read stop nothing", () => {
    const { home, link, controls } = kept();
    mkdirSync(join(home, ".claude", "hooks", "closed"), { recursive: true });
    for (const self of [join(home, ".claude", "self"), join(home, ".claude", "hooks", "self")]) symlinkSync(self, self);
    chmodSync(join(home, ".claude", "hooks", "closed"), 0);
    link(".claude/hooks/guard.sh", "guard.sh");
    const found = ["guard.sh", "other.sh"].map((file) => controls(file));
    chmodSync(join(home, ".claude", "hooks", "closed"), 0o700);
    expect(found).toEqual([true, false]);
  });

  test.each([["hooks", ["guard.sh", "lib/a.sh"], []], ["rules", ["a.md"], []], ["commands", ["a.md"], []], ["agents", ["a.md"], []], ["skills/one", ["SKILL.md"], ["src/a.ts"]]] as const)("in a project that is the linked .claude/%s, what acts counts", (from, asked, free) => {
    const { home, project, controls } = kept();
    mkdirSync(join(home, ".claude", from, ".."), { recursive: true });
    symlinkSync(project, join(home, ".claude", from));
    expect([...asked, ...free].map((file) => controls(file))).toEqual([...asked.map(() => true), ...free.map(() => false)]);
  });

  test("in a project that is such a folder, or lies in it, only what controls something counts", () => {
    const { home, project, controls } = kept();
    symlinkSync(project, join(home, ".claude"));
    const files = ["CLAUDE.md", "settings.json", "settings.local.json", "hooks/check.sh", "rules/a.md", "commands/a.md", "agents/a.md", "skills/a/run.sh", "notes.md", "src/a.ts", "src/settings.json"];
    const expected = [true, true, true, true, true, true, true, true, false, false, false];
    expect(files.map((file) => controls(file))).toEqual(expected);
    const below = make(`person${nth}`, "dotfiles", "src");
    expect(files.map((file) => controls(file, below))).toEqual(expected);
  });

  test("a home folder without links makes nothing in a project count", () => {
    const { home, controls } = kept();
    mkdirSync(join(home, ".claude"));
    expect(["CLAUDE.md", "settings.json", "zshrc"].map((file) => controls(file))).toEqual([false, false, false]);
  });
});
