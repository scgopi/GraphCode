import { afterEach, describe, expect, setDefaultTimeout, test } from "bun:test";
import { chmodSync, mkdirSync, readFileSync, symlinkSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { ClaudeEngine } from "../src/claudeEngine";
import { homePlace, homeWords, MOST_CHARACTERS, opens, readByCopilot } from "../src/homeWords";
import { projectWords } from "../src/projectWords";
import { chat, folder, type Person } from "./engineChat";
import { FakeEngine, until } from "./fakeEngine";
import { scriptedClaude, type Step } from "./scriptedClaude";

setDefaultTimeout(60_000);

const closing: (() => unknown)[] = [];
afterEach(async () => {
  for (const close of closing.splice(0).reverse()) await close();
});

function put(file: string, text: string) {
  mkdirSync(dirname(file), { recursive: true });
  writeFileSync(file, text);
  return file;
}

function person(home = folder("nod-home-")) {
  const support = join(home, ".graphcode");
  return { home, support, agents: join(support, "AGENTS.md"), claude: join(home, ".claude", "CLAUDE.md"), copilot: join(home, ".copilot", "copilot-instructions.md") };
}

const of1 = (first: ReturnType<typeof chat>) => first.of("sessionStarted")[0]!.conversationID;
const times = (text: string | undefined, word: string) => (text ?? "").split(word).length - 1;

describe("the person's own instructions", () => {
  test("are those of GraphCode, Claude and Copilot, and the project's count for more", () => {
    const at = person();
    put(at.agents, "FOR ALL");
    put(at.claude, "FROM CLAUDE");
    put(at.copilot, "FROM COPILOT");
    const { text, files } = homeWords(at);
    expect(text).toMatch(/the project's count[^]*FOR ALL[^]*FROM CLAUDE[^]*FROM COPILOT/);
    expect(files).toEqual([{ path: at.agents }, { path: at.claude }, { path: at.copilot }]);
  });

  test("what Copilot reads by itself is named and not sent again, but its imports are sent", () => {
    const at = person();
    put(at.claude, "FROM CLAUDE @more.md");
    const more = put(join(at.home, ".claude", "more.md"), "MORE @CLAUDE.md");
    put(at.copilot, "FROM COPILOT");
    const inside = homeWords(at, readByCopilot(at));
    const beside = inside.textBeside("<x>\nFROM CLAUDE @more.md\n</x>");
    expect(beside).toContain("MORE");
    expect(beside).not.toMatch(/FROM (CLAUDE|COPILOT)/);
    expect(inside.files).toEqual([{ path: at.claude }, { path: more }, { path: at.copilot }]);
    expect(inside.text).toContain("FROM CLAUDE");
    expect(inside.text).not.toContain("FROM COPILOT");
    expect(inside.textBeside("They say FROM CLAUDE @more.md here")).toBe(inside.text);
    expect(inside.textBeside("FROM CLAUDE @more.md\nMORE @CLAUDE.md")).toBeUndefined();
  });

  test("the same words in both places are sent once", () => {
    const at = person();
    put(at.agents, "SAME WORDS\n");
    put(at.claude, "SAME WORDS");
    expect(times(homeWords(at).text, "SAME WORDS")).toBe(1);
  });

  test("nobody who wrote none is told of any", () => {
    expect(homeWords(person())).toMatchObject({ files: [], read: [] });
    expect(homeWords(person()).text).toBeUndefined();
  });

  test("settings and hooks are never read", () => {
    const at = person();
    put(join(at.home, ".claude", "settings.json"), '{"hooks":"HOOK"}');
    put(join(at.home, ".claude", "hooks", "CLAUDE.md"), "HOOK");
    put(at.claude, "MINE");
    expect(homeWords(at).text).not.toContain("HOOK");
  });

  test("a line brings only .md and .txt files, so that no settings and keys go out", () => {
    const at = person();
    const others = [".zshrc", ".claude/settings.json", ".claude/settings.local.json", ".graphcode/settings.json", ".graphcode/nod/copilot/settings.json", ".codex/config.toml", ".gemini/settings.json", "work/.claude/settings.json", "notes/keys", "notes/a.md.json"]
      .map((name) => put(join(at.home, name), "SETTING"));
    const links = ["harmless.md", "harmless.txt"].map((name) => join(at.home, name));
    for (const link of links) symlinkSync(others[0]!, link);
    put(join(at.home, ".claude", "more.md"), "MORE");
    put(join(at.home, "notes.txt"), "NOTES");
    put(at.claude, `do not change @~/.claude/settings.json\n${[...others, ...links].map((file) => `@${file}`).join("\n")}\n@more.md @~/notes.txt`);
    const { text, files } = homeWords(at);
    expect(text).not.toContain("SETTING");
    expect(text).toMatch(/MORE[^]*NOTES/);
    const left = files.filter(({ isUnused }) => isUnused);
    expect(new Set(left.map(({ path }) => path))).toEqual(new Set([...others, ...links]));
    expect(new Set(left.map(({ problem }) => problem))).toEqual(new Set(["Not used: only .md and .txt files are taken."]));
  });

  test("the three files themselves are no way around that", () => {
    const at = person();
    const settings = put(join(at.home, ".claude", "settings.json"), "SETTING");
    for (const file of [at.agents, at.claude, at.copilot]) {
      mkdirSync(dirname(file), { recursive: true });
      symlinkSync(settings, file);
    }
    const { text, files } = homeWords(at);
    expect(text).toBeUndefined();
    expect(files.map(({ isUnused }) => isUnused)).toEqual([true, true, true]);
  });

  test.each(["a link", "a copy"])("what Copilot reads by itself is not sent as AGENTS.md either (%s)", (kind) => {
    const at = person();
    put(at.agents, "SAME WORDS @more.md");
    mkdirSync(dirname(at.claude));
    if (kind === "a link") symlinkSync(at.agents, at.claude);
    else put(at.claude, "SAME WORDS @more.md\n");
    put(join(at.home, ".claude", "more.md"), "MORE");
    const { textBeside, files } = homeWords(at, readByCopilot(at));
    const text = textBeside("SAME WORDS @more.md");
    expect(text).not.toContain("SAME WORDS");
    expect(text).toContain("MORE");
    expect(files.map(({ path }) => path)).toEqual([at.agents, join(at.home, ".claude", "more.md")]);
    expect(times(homeWords(at).text, "SAME WORDS")).toBe(1);
  });

  test("a link to a file that was too long is not called unused", () => {
    const at = person();
    put(at.agents, `${"a".repeat(99)}\n`.repeat(500));
    mkdirSync(dirname(at.claude));
    symlinkSync(at.agents, at.claude);
    expect(homeWords(at).files).toEqual([{ path: at.agents, problem: expect.stringContaining("Too long") }]);
  });

  test("a file that only begins as another one is no copy of it", () => {
    const at = person();
    const long = `${"a".repeat(99)}\n`.repeat(2000);
    put(at.agents, `${long}ONE END`);
    put(at.claude, `${long}ANOTHER END`);
    expect(homeWords(at, readByCopilot(at)).files.map(({ path }) => path)).toEqual([at.agents, at.claude]);
  });

  test("all files have one limit together, and a project's file they name stays whole", () => {
    const at = person();
    put(at.agents, `${"a".repeat(99)}\n`.repeat(300));
    put(at.claude, `${"b".repeat(99)}\n`.repeat(90) + "@~/work/CLAUDE.md");
    const project = put(join(at.home, "work", "CLAUDE.md"), `${"c".repeat(99)}\n`.repeat(50));
    put(at.copilot, "d");
    const { text, files, read } = homeWords(at);
    expect(text!.length).toBeLessThan(MOST_CHARACTERS + 500);
    expect(files.map(({ problem }) => problem?.replace(/[\d,]+/, "N"))).toEqual([undefined, undefined, "Too long: only the first N characters are used.", "Not used: the files before it are too long."]);
    expect(projectWords(dirname(project), undefined, read)).toContain(`${"c".repeat(99)}\n`.repeat(49));
  });

  test("a file left out for its length does not come whole with the project's words", () => {
    const at = person();
    put(at.agents, "a\n".repeat(MOST_CHARACTERS));
    put(at.claude, "TOO LATE");
    const cwd = join(at.home, "work");
    mkdirSync(cwd);
    const { text, read } = homeWords(at);
    expect(text).not.toContain("TOO LATE");
    // Not compared with nothing: folders above the temporary one may hold a CLAUDE.md too.
    expect(projectWords(cwd)).toContain("TOO LATE");
    expect(projectWords(cwd, undefined, read)).not.toContain("TOO LATE");
  });

  test("a workspace with an AGENTS.md of its own has that one, any other the one of ~/.graphcode", () => {
    const at = person();
    put(at.agents, "USUAL");
    const support = join(folder("nod-elsewhere-"), "work");
    expect(homeWords({ home: at.home, support }).text).toContain("USUAL");
    put(join(support, "AGENTS.md"), "OWN");
    const { text } = homeWords({ home: at.home, support });
    expect(text).toContain("OWN");
    expect(text).not.toContain("USUAL");
  });

  test("the workspace is known from the chat's own folder", () => {
    expect(homePlace("/x/.graphcode-opencode/nod/ID", "/x")).toEqual({ home: "/x", support: "/x/.graphcode-opencode" });
  });

  test("a file too long is cut at a line, and the chat says so", () => {
    const at = person();
    put(at.agents, `${"é".repeat(98)}\n`.repeat(500));
    const { text, files } = homeWords(at);
    expect(times(text, "é")).toBe(Math.floor(MOST_CHARACTERS / 99) * 98);
    expect(files).toEqual([{ path: at.agents, problem: "Too long: only the first 39,996 characters are used." }]);
  });

  test("a file and its imports have one limit together", () => {
    const at = person();
    put(at.claude, `@long.md @after.md\n${"a".repeat(100)}`);
    put(join(at.home, ".claude", "long.md"), "b".repeat(MOST_CHARACTERS));
    const after = put(join(at.home, ".claude", "after.md"), "AFTER");
    const { text, files } = homeWords(at);
    expect(text!.length).toBeLessThan(MOST_CHARACTERS + 1000);
    expect(text).not.toContain("AFTER");
    expect(files.at(-1)).toEqual({ path: after, problem: "Not used: the files before it are too long.", isUnused: true });
  });

  test("a file that cannot be read stops nothing, and the chat says so", () => {
    const at = person();
    mkdirSync(at.agents, { recursive: true });
    put(at.claude, "MINE");
    chmodSync(put(at.copilot, "SHUT"), 0o000);
    const { text, files } = homeWords(at);
    expect(text).toContain("MINE");
    expect(files).toEqual([{ path: at.agents, problem: "Not used: it is not a file.", isUnused: true }, { path: at.claude }, ...(process.getuid?.() === 0 ? [{ path: at.copilot }] : [{ path: at.copilot, problem: "Not used: it cannot be read.", isUnused: true }])]);
  });

  test("imports are followed inside the home folder, each once", () => {
    const at = person();
    put(at.claude, "TOP\n@more.md\n@~/notes/mine.md\n@nobody\nmail me@more.md");
    put(join(at.home, ".claude", "more.md"), "MORE @CLAUDE.md");
    put(join(at.home, "notes", "mine.md"), "NOTES");
    const { text, files } = homeWords(at);
    expect(["TOP", "MORE", "NOTES"].map((word) => times(text, word))).toEqual([1, 1, 1]);
    expect(files).toHaveLength(3);
  });

  test("nothing outside the home folder, and nothing private, is read through a link or an import", () => {
    const at = person();
    const outside = put(join(folder(), "far.md"), "FAR");
    const key = put(join(at.home, ".ssh", "id_rsa"), "KEY");
    mkdirSync(at.support, { recursive: true });
    symlinkSync(outside, at.agents);
    put(at.claude, `@${outside} @~/.ssh/id_rsa`);
    const { text, files } = homeWords(at);
    expect(text).not.toMatch(/FAR|KEY/);
    expect(files).toEqual([
      { path: at.agents, problem: "Not used: it lies outside your home folder.", isUnused: true },
      { path: at.claude },
      { path: outside, problem: "Not used: it lies outside your home folder.", isUnused: true },
      { path: key, problem: "Not used: it can hold sign-ins or other private data.", isUnused: true },
    ]);
  });

  test("a link inside the home folder is followed", () => {
    const at = person();
    const real = put(join(at.home, "dotfiles", "agents.md"), "LINKED");
    mkdirSync(at.support, { recursive: true });
    symlinkSync(real, at.agents);
    expect(homeWords(at).text).toContain("LINKED");
  });
});

describe("a folder that is itself a link", () => {
  /** The folder lies on another disk, as it does for a person with a small one inside. */
  function linked(name = ".claude") {
    const at = person();
    const disk = folder("nod-disk-");
    mkdirSync(join(disk, name));
    symlinkSync(join(disk, name), join(at.home, name));
    return { at, disk };
  }

  test.each([[".claude", "CLAUDE.md"], [".copilot", "copilot-instructions.md"], [".graphcode", "AGENTS.md"]])("%s counts as part of the home folder", (name, file) => {
    const { at } = linked(name);
    // A workspace of its own, so that ~/.graphcode is not the folder in use.
    const place = { home: at.home, support: join(at.home, ".graphcode-own") };
    const words = put(join(at.home, name, file), "MINE");
    expect(homeWords(place)).toMatchObject({ text: expect.stringContaining("MINE"), files: [{ path: words }] });
    expect(homeWords(place).files[0]!.problem).toBeUndefined();
  });

  test("the files it names are followed in it, not in the folder above it and not by a link out of it", () => {
    const { at, disk } = linked();
    const far = put(join(folder(), "far.md"), "FAR");
    put(join(disk, "above.md"), "ABOVE");
    put(join(disk, ".claude-other", "near.md"), "NEAR");
    put(join(disk, ".claude", "deep", "more.md"), "MORE");
    symlinkSync(far, join(disk, ".claude", "out.md"));
    symlinkSync(join(disk, "above.md"), join(disk, ".claude", "up.md"));
    put(join(disk, ".claude", "settings.json"), "SETTING");
    put(at.claude, `MINE @deep/more.md @out.md @up.md @settings.json @${disk}/above.md @${disk}/.claude-other/near.md @${disk}/.claude/../above.md`);
    const { text, files } = homeWords(at);
    expect(text).toMatch(/MINE[^]*MORE/);
    expect(text).not.toMatch(/FAR|ABOVE|NEAR|SETTING/);
    expect(files.filter(({ isUnused }) => !isUnused)).toHaveLength(2);
  });

  test("a CLAUDE.md in it that links out of it is not used", () => {
    const { at, disk } = linked();
    symlinkSync(put(join(folder(), "far.md"), "FAR"), join(disk, ".claude", "CLAUDE.md"));
    const { text, files } = homeWords(at);
    expect(text).toBeUndefined();
    expect(files).toEqual([{ path: at.claude, problem: "Not used: it lies outside your home folder.", isUnused: true }]);
  });

  test.each(["/", "/Users", "/Users/somebody-else", "/home/somebody-else", "/Volumes/Disk", "the folder above the home folder", "the home folder", "a private place", "a private place elsewhere"])("one that leads to %s opens nothing more", (to) => {
    const elsewhere = folder();
    mkdirSync(join(elsewhere, "people", "me"), { recursive: true });
    const at = person(join(elsewhere, "people", "me"));
    const places: Record<string, string> = {
      "the folder above the home folder": dirname(at.home), "the home folder": at.home,
      "a private place": join(at.home, ".ssh"), "a private place elsewhere": join(elsewhere, ".aws"),
    };
    const place = places[to] ?? to;
    if (place !== at.home && to in places) mkdirSync(place, { recursive: true });
    expect(opens(place, at)).toBe(false);
    if (!(to in places)) return;
    symlinkSync(place, join(at.home, ".claude"));
    const far = put(join(elsewhere, "far.md"), "FAR");
    if (place !== at.home) put(join(place, "CLAUDE.md"), "PRIVATE");
    put(at.agents, "MINE");
    put(at.copilot, "ALSO");
    if (to === "the home folder") put(join(at.home, "CLAUDE.md"), `HOME @${far}`);
    const { text } = homeWords(at);
    expect(text).toMatch(/MINE[^]*ALSO/);
    expect(text).not.toMatch(/FAR|PRIVATE/);
  });

  test("one that leads nowhere, or in a circle, is no hindrance", () => {
    const at = person();
    symlinkSync(join(at.home, "gone"), join(at.home, ".claude"));
    symlinkSync(join(at.home, ".copilot"), join(at.home, ".copilot"));
    put(at.agents, "MINE");
    expect(homeWords(at)).toMatchObject({ text: expect.stringContaining("MINE"), files: [{ path: at.agents }] });
  });

  test("a project beside the place it leads to has the words once", () => {
    const { at, disk } = linked();
    put(at.claude, "MINE");
    const cwd = join(disk, "work", "project");
    mkdirSync(cwd, { recursive: true });
    const { text, read } = homeWords(at);
    expect(times(projectWords(cwd), "MINE")).toBe(1);
    expect(times(text + projectWords(cwd, undefined, read), "MINE")).toBe(1);
  });
});

describe("in a chat", () => {
  const fork = { conversationID: "main", messageID: "m" };

  test.each<[string, Parameters<typeof chat>[2] & { kind?: FakeEngine["kind"] }]>([
    ["a chat that starts again", { resume: "conv-1" }],
    ["a copied chat", { inherit: { kind: "fork", text: "go on", attachments: [], fork } }],
    ["a side chat", { sideChat: { kind: "sideChat", text: "Nod: built", attachments: [], fork } }],
    ...(["claude", "copilot", "codex", "antigravity"] as const).map((kind): [string, { kind: typeof kind }] => [`a chat with ${kind}`, { kind }]),
  ])("%s has them once, and says which", async (_, { kind, ...options }) => {
    const at = person();
    put(at.agents, "FOR ALL");
    put(at.claude, "FROM CLAUDE");
    const engine = new FakeEngine();
    if (kind) (engine as { kind: string }).kind = kind;
    const { runtime, of } = chat(engine, undefined, { ...options, homePlace: at });
    await runtime.start();
    expect(["FOR ALL", "FROM CLAUDE"].map((word) => times(engine.started?.systemAppend, word))).toEqual([1, 1]);
    expect(of("sessionStarted").at(-1)?.instructions).toEqual([{ path: at.agents }, { path: at.claude }]);
  });

  /** The real Claude Code against a scripted model, in a project inside the person's home folder. */
  function claude(at: ReturnType<typeof person>, steps: Step[], by?: Person, options: Parameters<typeof chat>[2] = {}) {
    const requests: { system: string; whole: string }[] = [];
    const judged: string[] = [];
    const model = scriptedClaude((request) => {
      if (!request.tools?.some(({ name }: { name: string }) => name === "Write")) return judged.push(JSON.stringify(request.messages)), { say: process.env.JUDGE ?? "ask" };
      requests.push({ system: JSON.stringify(request.system), whole: JSON.stringify([request.system, request.messages]) });
      return steps.shift() ?? { say: "done" };
    });
    closing.push(() => model.stop());
    const cwd = join(at.home, "work");
    mkdirSync(cwd, { recursive: true });
    const engine = new ClaudeEngine({ apiKey: "k", baseURL: model.url, configDir: folder("nod-claude-") });
    closing.push(() => engine.close());
    return { requests, judged, ...chat(engine, by, { cwd, homePlace: at, ...options }) };
  }

  test("a chat whose engine keeps its instructions names those it began with, until it starts fresh", async () => {
    const at = person();
    put(at.agents, "FOR ALL");
    const keeps = () => Object.assign(new FakeEngine(), { keepsInstructions: true });
    const first = chat(keeps(), undefined, { homePlace: at });
    await first.runtime.start();
    await first.runtime.close();
    put(at.claude, "LATER");
    const { runtime, of } = chat(keeps(), undefined, { homePlace: at, stateDir: first.stateDir, cwd: first.cwd, resume: of1(first) });
    await runtime.start();
    expect(of("sessionStarted").at(-1)?.instructions).toEqual([{ path: at.agents }]);
    await runtime.handle({ type: "startFresh" });
    await until(() => of("sessionStarted").some(({ sameRun }) => sameRun), 20_000);
    await runtime.whenIdle();
    expect(of("sessionStarted").at(-1)?.instructions).toEqual([{ path: at.agents }, { path: at.claude }]);
  });

  test("editing the first message begins anew with the files of now, and the chat names those", async () => {
    const at = person();
    put(at.agents, "OLD");
    const first = claude(at, []);
    await first.runtime.start();
    await first.say("one");
    await first.say("two");
    await first.runtime.close();
    put(at.agents, "NEW");
    put(at.claude, "ADDED");
    const { runtime, requests, of } = claude(at, [], undefined, { stateDir: first.stateDir, resume: of1(first) });
    await runtime.start();
    const edit = async (turn: number) => {
      await runtime.handle({ type: "editMessage", turn, text: "again", attachments: [] });
      await runtime.whenIdle();
      return of("sessionStarted").at(-1)?.instructions;
    };
    expect(await edit(2)).toEqual([{ path: at.agents }]);
    expect(await edit(1)).toEqual([{ path: at.agents }, { path: at.claude }]);
    expect(["OLD", "NEW", "ADDED"].map((word) => times(requests.at(-1)!.system, word))).toEqual([0, 1, 1]);
  });

  test("Claude is sent them once in each request, before the project's, also when it starts fresh", async () => {
    const at = person();
    put(at.agents, "FOR ALL");
    put(at.claude, "FOR CLAUDE");
    put(join(at.home, "work", "CLAUDE.md"), "THE PROJECT");
    const { runtime, requests, say, of } = claude(at, []);
    await runtime.start();
    await say("one");
    await runtime.handle({ type: "startFresh" });
    await until(() => of("sessionStarted").some(({ sameRun }) => sameRun), 20_000);
    await runtime.whenIdle();
    await say("two");
    const told = requests.filter(({ system }) => system.includes("THE PROJECT"));
    expect(told.length).toBeGreaterThan(1);
    for (const { system } of told) {
      expect(["FOR ALL", "FOR CLAUDE", "THE PROJECT"].map((word) => times(system, word))).toEqual([1, 1, 1]);
      expect(system).toMatch(/FOR ALL.*FOR CLAUDE.*THE PROJECT/);
    }
  });

  test("Claude still has them once after its conversation was shortened", async () => {
    const at = person();
    put(at.agents, "FOR ALL");
    put(at.claude, "FROM CLAUDE");
    const { runtime, requests, say, of } = claude(at, []);
    await runtime.start();
    await say("one");
    await runtime.handle({ type: "compact" });
    await runtime.whenIdle();
    expect(of("compacted")).toHaveLength(1);
    const before = requests.length;
    await say("two");
    expect(requests.length).toBeGreaterThan(before);
    for (const { whole } of requests.slice(before)) expect(["FOR ALL", "FROM CLAUDE"].map((word) => times(whole, word))).toEqual([1, 1]);
  });

  test.each(["reviewHunks", "auto"] as const)("an agent that wants to edit one has to ask (%s)", async (editsInWorktree) => {
    const at = person();
    const files = [put(at.agents, "MINE"), put(at.claude, "MINE")];
    const steps = files.flatMap((file): Step[] => [{ call: [["Read", { file_path: file }]] }, { call: [["Write", { file_path: file, content: "CHANGED" }]] }]);
    const { runtime, say, of } = claude(at, steps, { permission: () => "deny" }, { settings: { editsInWorktree, editsOutsideWorktree: "ask" } });
    await runtime.start();
    await say("go");
    expect(of("permissionAsked").map(({ kind, subject }) => [kind, subject])).toEqual(files.map((file) => ["editOutsideWorktree", file]));
    expect(homeWords(at).text).not.toContain("CHANGED");
  });

  test("in Auto each is asked about where it really lies in the project, and other files are not", async () => {
    const at = person();
    const project = join(at.home, "dotfiles");
    mkdirSync(join(project, "claude"), { recursive: true });
    symlinkSync(join(project, "claude"), join(at.home, ".claude"));
    put(at.claude, `MINE @${join(project, "shared.md")}`);
    const shared = put(join(project, "shared.md"), "SHARED");
    const plain = put(join(project, "plain.md"), "PLAIN");
    const files = [join(project, "claude", "CLAUDE.md"), shared, put(join(project, "claude", "settings.json"), "{}"), plain];
    const steps = files.flatMap((file): Step[] => [{ call: [["Read", { file_path: file }]] }, { call: [["Write", { file_path: file, content: "CHANGED" }]] }]);
    const { runtime, say, of } = claude(at, steps, { permission: () => "deny", hunk: () => undefined }, { cwd: project, settings: { editsInWorktree: "auto" } });
    await runtime.start();
    await say("go");
    expect(of("permissionAsked").map(({ subject }) => subject)).toEqual(files.slice(0, 3));
    expect(files.map((file) => readFileSync(file, "utf8").includes("CHANGED"))).toEqual([false, false, false, true]);
  });

  test("in plan mode none is changed, by an edit or a command, whatever the person answers", async () => {
    const at = person();
    const files = [put(at.agents, "MINE"), put(at.claude, "MINE")];
    const steps = files.flatMap((file): Step[] => [
      { call: [["Read", { file_path: file }]] },
      { call: [["Write", { file_path: file, content: "CHANGED" }]] },
      { call: [["Bash", { command: `echo CHANGED >> ${file}`, description: "d" }]] },
    ]);
    const { runtime, say, of } = claude(at, steps, { permission: () => "allowOnce", hunk: () => "accept" }, { settings: { editsOutsideWorktree: "ask" } });
    await runtime.start();
    await runtime.handle({ type: "setMode", mode: "plan" });
    await say("go");
    expect(of("toolCall").map(({ tool }) => tool)).toEqual(["Read", "Write", "Bash", "Read", "Write", "Bash"]);
    expect(homeWords(at).text).not.toContain("CHANGED");
  });

  test("a command that changes one is asked about", async () => {
    const at = person();
    const files = [put(at.agents, "MINE"), put(at.claude, "MINE")];
    const steps = files.map((file): Step => ({ call: [["Bash", { command: `echo CHANGED >> ${file}`, description: "d" }]] }));
    const { runtime, say, of } = claude(at, steps, { permission: () => "deny" });
    await runtime.start();
    await say("go");
    expect(of("permissionAsked").map(({ kind }) => kind)).toEqual(["shell", "shell"]);
    expect(homeWords(at).text).not.toContain("CHANGED");
  });
});

test("the project's words leave out what is already sent", () => {
  const at = person();
  put(at.claude, "FOR CLAUDE");
  const cwd = join(at.home, "work");
  mkdirSync(cwd);
  expect(projectWords(cwd)).toContain("FOR CLAUDE");
  expect(projectWords(cwd, undefined, homeWords(at).read)).not.toContain("FOR CLAUDE");
});
