import { afterAll, describe, expect, test } from "bun:test";
import { mkdirSync, mkdtempSync, realpathSync, rmSync, symlinkSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { holdsOneOf, isInOneOf, ownFolders } from "../src/ownFolders";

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
