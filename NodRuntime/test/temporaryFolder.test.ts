import { afterAll, expect, test } from "bun:test";
import { chmodSync, existsSync, mkdirSync, mkdtempSync, realpathSync, rmSync, statSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { openTemporaryFolder, temporaryEnvironment } from "../src/temporaryFolder";

const root = realpathSync(mkdtempSync(join(tmpdir(), "nod-temporary-")));
afterAll(() => rmSync(root, { recursive: true, force: true }));
const own = (path: string) => (chmodSync(path, 0o700), path);
const folder = (name: string) => {
  mkdirSync(join(root, name), { recursive: true });
  return join(root, name);
};

test("a chat keeps its folder, and another chat has another", () => {
  const parent = folder("parent");
  const mine = openTemporaryFolder(folder("a"), parent)!;
  expect(dirname(mine)).toBe(parent);
  expect(statSync(mine).mode & 0o777).toBe(0o700);
  expect(openTemporaryFolder(folder("a"), parent)).toBe(mine);
  expect(openTemporaryFolder(folder("b"), parent)).not.toBe(mine);
});

test("one that the system cleared is made again", () => {
  const mine = openTemporaryFolder(folder("c"), folder("parent"))!;
  rmSync(mine, { recursive: true });
  expect(openTemporaryFolder(folder("c"), folder("parent"))).toBe(mine);
  expect(existsSync(mine)).toBe(true);
});

test.each([
  ["another place", () => own(folder("elsewhere/nod-abcdef"))],
  ["a file", () => (writeFileSync(join(folder("parent"), "nod-a_file"), ""), own(join(root, "parent/nod-a_file")))],
  ["a link", () => (symlinkSync(folder("target"), join(folder("parent"), "nod-linked")), join(root, "parent/nod-linked"))],
  ["one that others can open", () => (chmodSync(folder("parent/nod-opened"), 0o755), join(root, "parent/nod-opened"))],
  ["nothing it knows", () => "/"],
])("does not take %s for its own", (_, named) => {
  const wrong = named();
  const state = folder(`state-${wrong.length}`);
  writeFileSync(join(state, "temporary-folder"), wrong);
  const mine = openTemporaryFolder(state, folder("parent"))!;
  expect(mine).not.toBe(wrong);
  expect(dirname(mine)).toBe(join(root, "parent"));
});

test("without a place for it the agent keeps what it had", () => {
  expect(openTemporaryFolder(folder("d"), join(root, "missing"))).toBeUndefined();
  expect(temporaryEnvironment(undefined)).toEqual({});
});

test("zmx still finds its sessions", () => {
  const uid = process.getuid?.();
  expect(temporaryEnvironment("/t", { TMPDIR: "/before" })).toEqual({ TMPDIR: "/t", ZMX_DIR: `/before/zmx-${uid}` });
  expect(temporaryEnvironment("/t", { TMPDIR: "/before", ZMX_DIR: "/z" }).ZMX_DIR).toBe("/z");
  expect(temporaryEnvironment("/t", { XDG_RUNTIME_DIR: "/run" }).ZMX_DIR).toBe("/run/zmx");
});
