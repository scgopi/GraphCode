import { afterEach, beforeEach, expect, test } from "bun:test";
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { main } from "../src/main";

let dir: string;
const kept = { ...process.env };

beforeEach(() => {
  dir = mkdtempSync(join(tmpdir(), "nod-agy-loops-"));
  process.env.GRAPHCODE_SUPPORT_DIR = dir;
  process.env.NOD_STATE = join(dir, "state");
});

afterEach(() => {
  for (const name of ["GRAPHCODE_SUPPORT_DIR", "NOD_STATE"]) {
    if (kept[name] === undefined) delete process.env[name];
    else process.env[name] = kept[name];
  }
  rmSync(dir, { recursive: true, force: true });
});

/** What `main` asks an engine for, which is then not made. */
async function asked(...argv: string[]) {
  const seen: { kind: string; unattended?: boolean }[] = [];
  const stop = new Error("not made");
  await expect(
    main(argv, (kind, options) => {
      seen.push({ kind, unattended: options?.unattended });
      throw stop;
    }),
  ).rejects.toBe(stop);
  return seen[0]!;
}

test.each(["goal", "turn", "composite"])("a %s loop gets Antigravity with the person there, as Claude would be", async (type) => {
  expect(await asked("--node", "n", "--cwd", dir, "--engine", "antigravity", "--loop-type", type)).toEqual({ kind: "antigravity", unattended: false });
});

test("a timed loop, or one in a group, gets Antigravity as one nobody watches", async () => {
  expect(await asked("--node", "n", "--cwd", dir, "--engine", "antigravity", "--loop-type", "timed")).toEqual({ kind: "antigravity", unattended: true });
  expect(await asked("--node", "n", "--cwd", dir, "--engine", "antigravity", "--loop-type", "goal", "--unattended")).toEqual({ kind: "antigravity", unattended: true });
});

test("a chat gets Antigravity with the person there", async () => {
  expect(await asked("--node", "n", "--cwd", dir, "--engine", "antigravity")).toEqual({ kind: "antigravity", unattended: false });
  expect((await asked("--node", "n", "--cwd", dir, "--engine", "codex", "--loop-type", "goal")).unattended).toBeFalsy();
});

test("a title is asked of the engine chosen before one that answers only in chats", async () => {
  writeFileSync(join(dir, "settings.json"), JSON.stringify({ nod: { engine: "copilot", engineID: "antigravity" } }));
  expect((await asked("-p", "name this")).kind).toBe("copilot");
  expect((await asked("--node", "n", "--cwd", dir)).kind).toBe("antigravity");
  writeFileSync(join(dir, "settings.json"), JSON.stringify({ nod: { engine: "copilot", engineID: "antigravity", loopEngineID: "codex" } }));
  expect((await asked("-p", "name this")).kind).toBe("codex");
  writeFileSync(join(dir, "settings.json"), JSON.stringify({ nod: { engine: "copilot", engineID: "codex" } }));
  expect((await asked("-p", "name this")).kind).toBe("codex");
});
