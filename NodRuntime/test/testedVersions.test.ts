import { describe, expect, test } from "bun:test";
import { mkdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { AntigravityEngine } from "../src/antigravityEngine";
import { compareVersions, engineState, fitOf, programs, readiness, surroundings, versionFit, type Surroundings } from "../src/installedEngine";
import { listedVersions, parseTestedVersions } from "../src/testedVersions";
import { chat, folder } from "./engineChat";
import { standInAgy } from "./standInAgy";

const range = { oldest: "1.2.0", tested: "1.4.0" };
const next = "0.999.0";
const machine = (version: string, listed: string[]): Surroundings => ({ isSwitchedOn: () => true, find: () => "/bin/codex", version: async () => version, listed: () => listed });

function put(text: string): string {
  const directory = folder("nod-versions-");
  mkdirSync(join(directory, "nod"));
  writeFileSync(join(directory, "nod", "tested-versions.json"), text);
  return directory;
}

describe("the list of tested versions", () => {
  test("adds exactly the versions it names", () => {
    const fit = (version: string) => versionFit(version, range, ["1.5.0", "2.0.0"]);
    expect(["1.5.0", "2.0.0"].map(fit)).toEqual(["tested", "tested"]);
    expect(["1.4.1", "1.5.1", "1.6.0", "2.0.0-beta.1", "2.0.1"].map(fit)).toEqual(["newer", "newer", "newer", "newer", "newer"]);
  });

  test("takes no built-in version away, and does not bring back one that is too old", () => {
    expect(versionFit("1.4.0", range, ["1.5.0"])).toBe("tested");
    expect(versionFit("1.4.0", range, [])).toBe("tested");
    expect(versionFit("1.1.0", range, ["1.1.0"])).toBe("tooOld");
  });

  test("is asked at each start, and the words name the newest version that works", async () => {
    expect((await readiness("codex", false, machine(next, [next]))).failure).toBeUndefined();
    const refused = await readiness("codex", false, machine("0.999.1", [next]));
    expect(refused.failure?.message).toContain(`works with ${next}`);
    expect(await engineState("codex", async () => [], machine(next, [next]))).toMatchObject({ fit: "tested", tested: next });
    expect((await readiness("codex", false, machine(next, []))).failure?.kind).toBe("engineUnavailable");
  });

  test("turns no engine on, and does not let one run unattended", async () => {
    expect((await readiness("codex", false, { ...machine(next, [next]), isSwitchedOn: () => false })).failure?.message).toContain("turned off");
    expect((await readiness("codex", true, machine(next, [next]))).failure?.message).toContain("you are present");
  });

  test("is read from the file the app keeps", () => {
    const directory = put('{"codex":["0.181.0"],"opencode":["9.9.9"]}');
    expect(listedVersions("codex", directory)).toEqual(["0.181.0"]);
    expect(listedVersions("antigravity", directory)).toEqual([]);
    expect(listedVersions("opencode", directory)).toEqual([]);
    expect(surroundings.listed).toBe(listedVersions);
  });

  test("a missing or odd file changes nothing", () => {
    for (const text of ["", "{", "null", "[]", '"0.181.0"', '{"codex":"0.181.0"}', '{"codex":["0.181"]}', '{"codex":["*"]}', '{"codex":[">=0.181.0"]}', '{"codex":["0.181.0",null]}', '{"codex":["0.181.0-alpha.1"]}', '{"codex":["0.181.0\\n"]}', '{"codex":["0.181.0"],"antigravity":["1.x.0"]}', `{"codex":[${Array(101).fill('"0.181.0"')}]}`, `{"codex":["0.181.0"]}${" ".repeat(70_000)}`])
      expect([text.slice(0, 60), listedVersions("codex", put(text))]).toEqual([text.slice(0, 60), []]);
    expect(listedVersions("codex", folder("nod-versions-"))).toEqual([]);
  });

  test("a pipe in its place does not hold up a start", () => {
    const directory = put("");
    const file = join(directory, "nod", "tested-versions.json");
    rmSync(file);
    Bun.spawnSync(["mkfifo", file]);
    expect(listedVersions("codex", directory)).toEqual([]);
  });

  test("Antigravity still has to say the version itself", async () => {
    const said = async (version: string, listed: string[]) => {
      const agy = standInAgy({ hello: { agentInfo: { version } } });
      const at: Surroundings = { isSwitchedOn: () => true, find: () => agy.program, version: async () => "1.6.5", listed: () => listed };
      const c = chat(new AntigravityEngine({ at, home: folder("nod-agy-") }));
      await c.runtime.start("hi");
      await c.runtime.whenIdle();
      const failures = c.of("failure").map(({ message }) => message);
      await c.runtime.close();
      return failures;
    };
    expect(await said("1.6.5", ["1.6.5"])).toEqual([]);
    expect((await said("1.6.6", ["1.6.5"]))[0]).toContain("the version");
  });

  test("the one on the website can be read, and names nothing that is too old", () => {
    const list = parseTestedVersions(readFileSync(join(import.meta.dir, "..", "..", "docs", "nod-versions.json"), "utf8"))!;
    for (const kind of ["codex", "antigravity"] as const) {
      expect(list[kind]).toContain(programs[kind].tested);
      for (const version of list[kind]!) expect(compareVersions(version, programs[kind].oldest)).toBeGreaterThanOrEqual(0);
    }
    expect(fitOf("codex", programs.codex.tested, machine("", []))).toBe("tested");
  });
});
