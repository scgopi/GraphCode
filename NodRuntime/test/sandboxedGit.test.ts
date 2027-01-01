import { afterEach, describe, expect, test } from "bun:test";
import { mkdirSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { pathForGit } from "../src/sandboxedGit";
import { folder } from "./engineChat";
import { standInAgy } from "./standInAgy";

const open: { runtime: { close(): Promise<unknown> } }[] = [];
afterEach(async () => {
  for (const { runtime } of open.splice(0)) await runtime.close();
});

describe("git for Antigravity's sandbox", () => {
  const at = folder();
  const [stub, git, own, none] = ["stub", "git", "own", "none"].map((name) => join(at, name)) as [string, string, string, string];
  for (const each of [stub, git, own, none]) mkdirSync(each);
  for (const each of [stub, git, own]) writeFileSync(join(each, "git"), "");

  test("comes just before the one that only leads to it", () => {
    expect(pathForGit([none, stub, own].join(":"), { git, stub })).toBe([none, git, stub, own].join(":"));
  });

  test.each<[string, string, string]>([
    ["another git comes first", [own, stub].join(":"), git],
    ["the command line tools are not installed", [none, stub].join(":"), none],
    ["there is no git", none, git],
    ["there is no PATH", "", git],
  ])("stays as it is where %s", (_, path, from) => expect(pathForGit(path, { git: from, stub })).toBeUndefined());
});

test("only a start with the sandbox gets another PATH, and only where that is needed", async () => {
  const c = standInAgy({ offersAuto: true, turn: ({ say }) => say("ok") }, {}, { settings: { editsInWorktree: "auto", asksNothing: {} } });
  open.push(c);
  await c.runtime.start("go");
  await c.runtime.whenIdle();
  await c.engine.setApprovals("ask");
  const paths = c.received().filter(({ started }) => started).map(({ started, env }) => [started.includes("--sandbox"), env.PATH]);
  expect(paths).toEqual([[true, pathForGit(process.env.PATH) ?? process.env.PATH], [false, process.env.PATH]]);
});
