import { afterEach, describe, expect, setDefaultTimeout, test } from "bun:test";
import { mkdirSync, readFileSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { ClaudeEngine } from "../src/claudeEngine";
import { CodexEngine } from "../src/codexEngine";
import type { Engine } from "../src/engine";
import { homeWords, instructionRows } from "../src/homeWords";
import { isLoaded, type InstructionChoice, type InstructionSource } from "../src/instructionChoice";
import { findProgram, programs, readVersion, versionFit } from "../src/installedEngine";
import { projectWords } from "../src/projectWords";
import { defaultSettings, loadSettings } from "../src/settings";
import { chat, folder } from "./engineChat";
import { FakeEngine } from "./fakeEngine";
import { LinkedCodexSignIn } from "./linkedSignIn";
import { scriptedClaude } from "./scriptedClaude";
import { scriptedCopilot } from "./scriptedCopilot";
import { scriptedModel } from "./scriptedModel";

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

const words: Record<InstructionSource, string> = { graphcode: "W-GRAPHCODE", claude: "W-CLAUDE", copilot: "W-COPILOT", codex: "W-CODEX", gemini: "W-GEMINI", project: "W-PROJECT" };
const all = Object.keys(words) as InstructionSource[];

/** A person who has every file. `home` is also where the scripted Copilot looks. */
function person(home = folder("nod-home-")) {
  put(join(home, ".graphcode", "AGENTS.md"), words.graphcode);
  put(join(home, ".claude", "CLAUDE.md"), `${words.claude}\n@more.md`);
  put(join(home, ".claude", "more.md"), "W-IMPORT");
  put(join(home, ".copilot", "copilot-instructions.md"), words.copilot);
  put(join(home, ".codex", "AGENTS.md"), words.codex);
  put(join(home, ".gemini", "GEMINI.md"), words.gemini);
  const cwd = join(home, "work");
  for (const name of ["CLAUDE.md", "AGENTS.md", ".claude/rules/r.md", "GEMINI.md", ".github/copilot-instructions.md"]) put(join(cwd, name), words.project);
  mkdirSync(join(cwd, ".git"));
  put(join(cwd, "sub", "CLAUDE.md"), "W-BELOW");
  put(join(cwd, "sub", "AGENTS.md"), "W-BELOW");
  put(join(cwd, "sub", "a.txt"), "hello");
  return { cwd, homePlace: { home, support: join(home, ".graphcode") } };
}

const found = (request: unknown): InstructionSource[] => all.filter((source) => JSON.stringify(request).includes(words[source]));

describe("which files are loaded", () => {
  test("all while nobody chose, those of Codex and Gemini with their own provider only", () => {
    const { homePlace } = person();
    expect(all.filter((source) => isLoaded({}, source))).toEqual(all);
    const loaded = (["claude", "copilot", "codex", "antigravity", "opencode"] as const).map((engine) => found(homeWords(homePlace, [], {}, engine).text).slice(3));
    expect(loaded).toEqual([[], [], ["codex"], ["gemini"], []]);
  });

  test("a provider's own file that no longer fits is told in Settings, and takes no room of the others", () => {
    const { homePlace } = person();
    const { home } = homePlace;
    put(join(home, ".claude", "CLAUDE.md"), "a line\n".repeat(5000));
    const rows = () => instructionRows(homePlace, {}) as { source: string; problems: { problem: string }[] }[];
    put(join(home, ".codex", "AGENTS.md"), "codex\n".repeat(2000));
    put(join(home, ".gemini", "GEMINI.md"), "gemini\n".repeat(100));
    expect(rows().map(({ source, problems }) => [source, problems.length])).toEqual([["graphcode", 0], ["claude", 0], ["copilot", 0], ["codex", 1], ["gemini", 0]]);
    put(join(home, ".claude", "CLAUDE.md"), "a line\n".repeat(9000));
    expect(rows().slice(3).map(({ problems }) => problems[0]?.problem)).toEqual(Array(2).fill("Not used: the files before it are too long."));
  });

  test("each can be switched by itself, Claude's together with its imports", () => {
    const { homePlace } = person();
    const codex: InstructionSource[] = ["graphcode", "claude", "copilot", "codex"];
    for (const source of codex) expect(found(homeWords(homePlace, [], { [source]: false }, "codex").text)).toEqual(codex.filter((it) => it !== source));
    expect(found(homeWords(homePlace, [], { gemini: false }, "antigravity").text)).toEqual(["graphcode", "claude", "copilot"]);
    expect(homeWords(homePlace).text).toContain("W-IMPORT");
    expect(homeWords(homePlace, [], { claude: false }).text).not.toContain("W-IMPORT");
  });

  test("one that is off does not come back with the project, by an import or through a link", () => {
    const { homePlace, cwd } = person();
    const { home } = homePlace;
    const off = homeWords(homePlace, [], { claude: false });
    expect(projectWords(join(home, "elsewhere"))).toContain(words.claude);
    expect(projectWords(join(home, "elsewhere"), undefined, off.read)).not.toContain(words.claude);
    put(join(home, ".claude", "CLAUDE.md"), `@${join(home, ".graphcode", "AGENTS.md")}`);
    expect(homeWords(homePlace, [], { graphcode: false }).text).not.toContain(words.graphcode);
    put(join(cwd, "CLAUDE.md"), "x");
  });

  test("one file under two names is there while one of them is on", () => {
    const home = folder("nod-home-");
    const agents = put(join(home, ".graphcode", "AGENTS.md"), words.graphcode);
    mkdirSync(join(home, ".claude"));
    symlinkSync(agents, join(home, ".claude", "CLAUDE.md"));
    const place = { home, support: join(home, ".graphcode") };
    expect(homeWords(place, [], { graphcode: false }).text).toContain(words.graphcode);
    expect(homeWords(place, [], { graphcode: false, claude: false }).text).toBeUndefined();
  });

  test("the new ones follow the same rules as the others", () => {
    const { homePlace } = person();
    const secret = put(join(homePlace.home, ".codex", "auth.json"), "SECRET");
    const link = join(homePlace.home, ".gemini", "GEMINI.md");
    Bun.spawnSync(["rm", link]);
    symlinkSync(secret, link);
    expect(homeWords(homePlace, [], {}, "codex").text).toContain(words.codex);
    const { text, files } = homeWords(homePlace, [], {}, "antigravity");
    expect(text).not.toContain("SECRET");
    expect(files.at(-1)).toMatchObject({ path: link, isUnused: true });
  });

  test("Settings is told what is there and what is wrong, in the order of loading", () => {
    const { homePlace } = person();
    const { home } = homePlace;
    put(join(home, ".graphcode", "AGENTS.md"), "a line\n".repeat(9000));
    Bun.spawnSync(["rm", join(home, ".gemini", "GEMINI.md")]);
    put(join(home, ".copilot", "instructions", "a.instructions.md"), "x");
    expect(instructionRows(homePlace, {})).toMatchObject([
      { source: "graphcode", isThere: true, problems: [{ problem: expect.stringContaining("Too long") }] },
      { source: "claude", isThere: true, problems: [{ problem: expect.stringContaining("too long") }] },
      { source: "copilot", isThere: true, others: join(home, ".copilot", "instructions") },
      { source: "codex", isThere: true, problems: [{ problem: "Not used: the files before it are too long." }] },
      { source: "gemini", isThere: false, problems: [] },
    ]);
    expect(instructionRows(homePlace, { graphcode: false })).toMatchObject([{ problems: [] }, { problems: [] }, {}, {}, {}]);
  });
});

describe("the setting", () => {
  const stored = (nod: unknown) => loadSettings(put(join(folder(), "settings.json"), typeof nod === "string" ? nod : JSON.stringify({ nod }))).instructions;

  test("is read, and anything else means today's files", () => {
    expect(stored({ modelsByLoopType: { "instructions/claude": "off", "instructions/codex": "on", "instructions/later": "off", "instructions/project": "perhaps", main: "m" } })).toEqual({ claude: false, codex: true });
    for (const nod of [{}, { modelsByLoopType: 3 }, { modelsByLoopType: null }, "{ broken", { modelsByLoopType: { "instructions/claude": 1 } }]) expect(stored(nod)).toEqual({});
    expect(loadSettings(join(folder(), "missing.json")).instructions).toEqual({});
  });

  test("does not become a model of a provider", () => {
    const path = put(join(folder(), "settings.json"), JSON.stringify({ nod: { modelsByLoopType: { "instructions/claude": "off", main: "m" } } }));
    expect(loadSettings(path)).toMatchObject({ modelsByLoopType: { main: "m" } });
  });

  test("comes to a host from its Mac", () => {
    const directory = folder();
    put(join(directory, "host-daemon.on"), "");
    put(join(directory, "settings.json"), JSON.stringify({ nod: { modelsByLoopType: { "instructions/project": "off" } } }));
    expect(loadSettings(join(directory, "settings.json")).instructions).toEqual({});
    put(join(directory, "settings-from-mac.json"), JSON.stringify({ nod: { instructions: { copilot: "off" } } }));
    expect(loadSettings(join(directory, "settings.json")).instructions).toEqual({ copilot: false });
  });
});

const codexProgram = process.env.NOD_CODEX ?? findProgram("codex");
const codexFits = process.env.NOD_CODEX ? true : codexProgram ? versionFit(await readVersion(codexProgram), programs.codex) === "tested" : false;

type Kind = "claude" | "codex" | "copilot";

/** The real program against a scripted model. What it sends is what counts. */
function provider(kind: Kind) {
  if (kind === "copilot") {
    const model = scriptedCopilot([]);
    closing.push(model.stop);
    // The runtime looks in its own home for what a person has in ~/.copilot.
    const at = person(model.home);
    put(join(model.home, "copilot-instructions.md"), words.copilot);
    return { at, model: "fake", requests: model.requests, asides: model.judged as unknown[], make: (): Engine => model.make() };
  }
  const at = person();
  if (kind === "claude") {
    const model = scriptedClaude(() => ({ say: "ok" }));
    closing.push(() => model.stop());
    const configDir = folder("nod-claude-");
    return { at, model: "haiku", requests: model.requests, asides: model.requests, make: (): Engine => new ClaudeEngine({ apiKey: "k", baseURL: model.url, configDir }) };
  }
  const model = scriptedModel(() => ({ say: "ok" }));
  closing.push(model.stop);
  const home = folder("nod-codex-");
  const signIn = new LinkedCodexSignIn(folder("nod-person-"));
  const args = ["-c", 'model_provider="scripted"', "-c", `model_providers.scripted={name="scripted",base_url="${model.url}",wire_api="responses",requires_openai_auth=false,request_max_retries=0,stream_max_retries=0}`];
  const surroundings = { isSwitchedOn: () => true, find: () => codexProgram, version: async () => programs.codex.tested };
  return { at, model: "gpt-5.6-luna", requests: model.requests, asides: model.requests, make: (): Engine => new CodexEngine({ at: surroundings, home, signIn, args }) };
}

function talk(p: ReturnType<typeof provider>, instructions: InstructionChoice, options: Parameters<typeof chat>[2] = {}) {
  const engine = p.make();
  const c = chat(engine, undefined, { ...p.at, model: p.model, ...options, settings: { instructions } });
  closing.push(() => c.runtime.close());
  return {
    ...c,
    engine,
    /** All requests of one message. */
    async sends(text: string): Promise<unknown[]> {
      p.requests.length = 0;
      await c.say(text);
      expect(c.of("failure")).toEqual([]);
      expect(p.requests.length).toBeGreaterThan(0);
      return [...p.requests];
    },
    id: () => c.of("sessionStarted").at(-1)!.conversationID,
  };
}

const usualWith = (kind: Kind): InstructionSource[] => ["graphcode", "claude", "copilot", ...(kind === "codex" ? ["codex" as const] : []), "project"];
const withoutTwo = (kind: Kind) => usualWith(kind).filter((source) => source !== "claude" && source !== "project");

describe.each<Kind>(["claude", "copilot", "codex"])("what the real %s sends", (kind) => {
  const it = test.skipIf(kind === "codex" && !codexFits);

  it("is without each file that is off, in a new chat", async () => {
    const p = provider(kind);
    const usual = usualWith(kind);
    const cases: [InstructionChoice, InstructionSource[]][] = [
      [{}, usual],
      ...usual.map((source): [InstructionChoice, InstructionSource[]] => [{ [source]: false }, usual.filter((it) => it !== source)]),
      [Object.fromEntries(all.map((source) => [source, false])), []],
    ];
    for (const [choice, expected] of cases) {
      const c = talk(p, choice);
      await c.runtime.start();
      for (const request of await c.sends("hello")) {
        expect([choice, found(request)]).toEqual([choice, expected]);
        // Copilot finds the project's words in four files, and each is sent.
        for (const source of expected.filter((it) => it !== "project")) expect([source, JSON.stringify(request).split(words[source]).length - 1]).toEqual([source, 1]);
      }
      await c.runtime.close();
    }
  }, 120_000);

  it("follows the switches when a chat starts again, off and on", async () => {
    const p = provider(kind);
    const first = talk(p, {});
    await first.runtime.start();
    await first.sends("the first thing");
    await first.runtime.close();
    let resume = first.id();
    const again = async (choice: InstructionChoice, text: string) => {
      const c = talk(p, choice, { stateDir: first.stateDir, resume });
      await c.runtime.start();
      const requests = await c.sends(text);
      await c.runtime.close();
      resume = c.id();
      return requests;
    };
    const without = await again({ claude: false, project: false }, "second");
    for (const request of without) {
      expect(found(request)).toEqual(withoutTwo(kind));
      expect(JSON.stringify(request)).not.toContain("W-IMPORT");
    }
    expect(JSON.stringify(without.at(-1))).toContain("the first thing");
    expect(found((await again({ claude: false, project: false }, "third")).at(-1))).toEqual(withoutTwo(kind));
    const back = (await again({}, "fourth")).at(-1);
    expect(found(back)).toEqual(usualWith(kind));
    expect(JSON.stringify(back)).toContain("the first thing");
  });

  it("is without them in a side chat and a fork", async () => {
    const p = provider(kind);
    const first = talk(p, {});
    await first.runtime.start();
    await first.sends("the first thing");
    const fork = { conversationID: first.id(), messageID: "m", history: "human: the first thing" };
    const state = (name: string) => join(dirname(first.stateDir), name);
    const side = talk(p, { claude: false, project: false }, { stateDir: state("side"), sideChat: { kind: "sideChat", text: "human: the first thing", attachments: [], fork } });
    await side.runtime.start();
    for (const request of await side.sends("aside")) {
      expect(found(request)).toEqual(withoutTwo(kind));
      expect(JSON.stringify(request)).toContain("the first thing");
    }
    p.requests.length = 0;
    const copy = talk(p, { claude: false, project: false }, { stateDir: state("fork"), inherit: { kind: "fork", text: "go on", attachments: [], fork } });
    await copy.runtime.start();
    await copy.runtime.whenIdle();
    expect(p.requests.length).toBeGreaterThan(0);
    for (const request of p.requests) {
      expect(found(request)).toEqual(withoutTwo(kind));
      expect(JSON.stringify(request)).toContain("the first thing");
    }
  });

  it("is without them after a fresh start and after it was shortened", async () => {
    const p = provider(kind);
    const c = talk(p, { claude: false, project: false });
    await c.runtime.start();
    await c.sends("one");
    p.requests.length = 0;
    await c.runtime.handle({ type: "compact" });
    await c.runtime.whenIdle();
    await c.say("two");
    await c.runtime.handle({ type: "startFresh" });
    await c.runtime.whenIdle();
    await c.say("three");
    expect(p.requests.length).toBeGreaterThan(3);
    for (const request of p.requests) expect(found(request)).toEqual(withoutTwo(kind));
  });

  it("has none of them in a question Nod asks beside the chat", async () => {
    const p = provider(kind);
    const c = talk(p, {});
    await c.runtime.start();
    await c.sends("hello");
    p.asides.length = 0;
    await c.engine.ask("Is the goal met?");
    expect(p.asides.length).toBeGreaterThan(0);
    for (const request of p.asides) expect(found(request)).toEqual([]);
  });
});

test.skipIf(!codexFits)("the real Codex gets the project's other files when one leads to a file that is off", async () => {
  const p = provider("codex");
  const { cwd, homePlace } = p.at;
  const below = join(cwd, "sub", "deep");
  put(join(below, "AGENTS.md"), "W-DEEP");
  put(join(below, "AGENTS.override.md"), "W-OVERRIDE");
  rmSync(join(cwd, "sub", "AGENTS.md"));
  symlinkSync(join(homePlace.home, ".claude", "CLAUDE.md"), join(cwd, "sub", "AGENTS.md"));
  const sent = async (choice: InstructionChoice, options: Parameters<typeof talk>[2] = {}) => {
    const c = talk(p, choice, { cwd: below, ...options });
    await c.runtime.start();
    const request = JSON.stringify((await c.sends("hello")).at(-1));
    await c.runtime.close();
    return { c, words: ["W-PROJECT", "W-CLAUDE", "W-DEEP", "W-OVERRIDE"].map((word) => request.split(word).length - 1) };
  };
  expect((await sent({})).words).toEqual([1, 2, 0, 1]);
  const off = await sent({ claude: false });
  expect(off.words).toEqual([1, 0, 0, 1]);
  expect((await sent({ claude: false }, { stateDir: off.c.stateDir, resume: off.c.id() })).words).toEqual([1, 0, 0, 1]);
  expect((await sent({ claude: false, project: false })).words).toEqual([0, 0, 0, 0]);
});

test.skipIf(!codexFits)("the real Codex gets the project's files when they are switched on later", async () => {
  const p = provider("codex");
  const first = talk(p, { project: false });
  await first.runtime.start();
  await first.sends("the first thing");
  await first.runtime.close();
  const c = talk(p, {}, { stateDir: first.stateDir, resume: first.id() });
  await c.runtime.start();
  expect(found((await c.sends("second")).at(-1))).toContain("project");
});

test("the real Copilot leaves out the files beside its own with the same switch", async () => {
  const p = provider("copilot");
  put(join(p.at.homePlace.home, "instructions", "a.instructions.md"), "W-MORE");
  for (const [choice, isThere] of [[{}, true], [{ copilot: false }, false]] as const) {
    const c = talk(p, choice);
    await c.runtime.start();
    for (const request of await c.sends("hello")) expect(JSON.stringify(request).includes("W-MORE")).toBe(isThere);
    await c.runtime.close();
  }
});

test.each(["in no repository", "in a repository"])("the real Copilot leaves out ~/.claude/CLAUDE.md where it finds it by itself, %s", async (kind) => {
  const p = provider("copilot");
  const cwd = join(p.at.homePlace.home, "other", "project");
  mkdirSync(cwd, { recursive: true });
  if (kind === "in a repository") mkdirSync(join(p.at.homePlace.home, ".git"));
  const c = talk(p, { claude: false }, { cwd });
  await c.runtime.start();
  for (const request of await c.sends("hello")) expect(JSON.stringify(request)).not.toContain(words.claude);
});

test.each(["in no repository", "in a repository"])("a helper of the real Copilot has none of them, with the home folder %s", async (kind) => {
  const model = scriptedCopilot([["task", { description: "look", prompt: "HELP ME", agent_type: "general-purpose", name: "look", mode: "sync" }], "helped", "done"]);
  closing.push(model.stop);
  const at = person(model.home);
  put(join(model.home, "copilot-instructions.md"), words.copilot);
  put(join(at.cwd, ".claude", "CLAUDE.md"), words.project);
  if (kind === "in a repository") mkdirSync(join(model.home, ".git"));
  const off = Object.fromEntries(all.map((source) => [source, false]));
  const c = chat(model.make(), { permission: () => "allowOnce" }, { ...at, model: "fake", settings: { instructions: off, asksNothing: { copilot: "YOLO" }, editsInWorktree: "auto" } });
  closing.push(() => c.runtime.close());
  await c.runtime.start();
  await c.say("go");
  expect(model.requests.length).toBeGreaterThan(2);
  expect(JSON.stringify(model.requests[1])).toContain("HELP ME");
  for (const request of [...model.requests, ...model.judged]) expect(found(request)).toEqual([]);
});

describe("a chat that goes from one provider to another", () => {
  const move = async (from: Kind, to: Kind) => {
    const [a, b] = [provider(from), provider(to)];
    // The scripted Copilot looks in a home of its own, so its place counts.
    const at = from === "copilot" ? a.at : b.at;
    const first = talk(a, {}, at);
    await first.runtime.start();
    await first.sends("the first thing");
    await first.runtime.close();
    const c = talk(b, {}, { ...at, stateDir: first.stateDir, resume: first.id() });
    await c.runtime.start();
    for (const request of await c.sends("second")) {
      expect(found(request)).toEqual(usualWith(to));
      expect(JSON.stringify(request)).toContain("the first thing");
    }
  };
  test.skipIf(!codexFits).each<[Kind, Kind]>([["codex", "claude"], ["claude", "codex"], ["codex", "copilot"]])("has the Codex file only with Codex: %s to %s", move);
});

describe("an engine that goes on with its old conversation", () => {
  class Keeping extends FakeEngine {
    readonly keepsInstructions = true;
    isReady = true;
    failsAnew = false;
    throwsAnew = false;
    readonly starts: (string | undefined)[] = [];
    override async start(...[start]: Parameters<FakeEngine["start"]>) {
      this.starts.push(start.resume);
      if (this.throwsAnew && !start.resume) throw new Error("no room for a new one");
      this.isReady = !(this.failsAnew && !start.resume);
      const session = await super.start(start);
      return start.resume ? { ...session, conversationID: start.resume } : { ...session, conversationID: `new-${crypto.randomUUID()}` };
    }
  }
  const saved = (stateDir: string) => JSON.parse(readFileSync(join(stateDir, "conversation.json"), "utf8"));

  async function begun(instructions: InstructionChoice = {}, kind: "claude" | "codex" = "claude") {
    const { homePlace, cwd } = person();
    const first = chat(new Keeping([], [], kind), undefined, { homePlace, cwd, settings: { instructions } });
    await first.runtime.start("begin");
    await first.runtime.whenIdle();
    await first.runtime.close();
    const id = first.of("sessionStarted")[0]!.conversationID;
    const again = async (choice: InstructionChoice, set: (engine: Keeping) => void = () => {}, options: Parameters<typeof chat>[2] = {}) => {
      const engine = new Keeping([], [], kind);
      set(engine);
      const c = chat(engine, undefined, { homePlace, cwd, stateDir: first.stateDir, resume: saved(first.stateDir).conversationID, ...options, settings: { instructions: choice } });
      await c.runtime.start();
      closing.push(() => c.runtime.close());
      return { ...c, engine };
    };
    return { id, homePlace, cwd, stateDir: first.stateDir, again };
  }

  test("begins a new one only when a file it carries was switched off", async () => {
    const { id, homePlace, again } = await begun();
    put(join(homePlace.home, ".claude", "CLAUDE.md"), "OTHER WORDS");
    for (const choice of [{}, { gemini: false }, { copilot: true }]) expect((await again(choice)).engine.starts).toEqual([id]);
    expect((await again({ claude: false })).engine.starts).toEqual([undefined]);
  });

  test("does not go back to the old one, and does not begin again and again", async () => {
    const { id, stateDir, again } = await begun();
    await again({ claude: false });
    const second = saved(stateDir).conversationID;
    expect(second).not.toBe(id);
    expect((await again({ claude: false })).engine.starts).toEqual([second]);
    expect((await again({})).engine.starts).toEqual([second]);
    expect((await again({ claude: false })).engine.starts).toEqual([undefined]);
  });

  test.each(["failsAnew", "throwsAnew"] as const)("stays in the old one when the new one cannot be opened, and tries at the next start: %s", async (how) => {
    const { id, stateDir, again } = await begun();
    const c = await again({ claude: false }, (engine) => void (engine[how] = true));
    expect(c.engine.starts).toEqual([undefined, id]);
    expect(saved(stateDir).conversationID).toBe(id);
    expect((await again({ claude: false })).engine.starts).toEqual([undefined]);
  });

  test("takes up a cut turn in the old one first", async () => {
    const { id, stateDir, again } = await begun();
    const file = join(stateDir, "conversation.json");
    const current = { turn: 1, message: { text: "half sent", attachments: [], origin: "user" }, costBaseline: 0 };
    writeFileSync(file, JSON.stringify({ ...saved(stateDir), waiting: { current } }));
    expect((await again({ claude: false })).engine.starts).toEqual([id]);
  });

  test("keeps what waits, the plan mode, the model and the level", async () => {
    const { stateDir, again } = await begun();
    const file = join(stateDir, "conversation.json");
    const queue = [{ id: "q", text: "waits", attachments: [], origin: "user" }];
    writeFileSync(file, JSON.stringify({ ...saved(stateDir), chosenModel: "picked", pickedLevel: "high", level: "high", mode: "plan", waiting: { queue, paused: true } }));
    const c = await again({ claude: false });
    expect(c.engine.starts).toEqual([undefined]);
    expect(c.engine.started).toMatchObject({ model: "picked", effort: "high" });
    expect(saved(stateDir)).toMatchObject({ chosenModel: "picked", pickedLevel: "high", mode: "plan", waiting: { queue: [{ text: "waits" }] } });
    expect(c.of("activity").map(({ line }) => line).join()).not.toMatch(/instruction/i);
  });

  test("keeps the size that was picked, and leaves what the old conversation waited for", async () => {
    const { stateDir, again } = await begun();
    const file = join(stateDir, "conversation.json");
    const before = saved(stateDir);
    const sized = (engine: FakeEngine) => void Object.assign(engine, { setContext: async () => {} });
    const open = async (more: object, choice: InstructionChoice) => {
      writeFileSync(file, JSON.stringify({ ...before, ...more }));
      return (await again(choice, sized, { context: "short", level: "low" })).engine;
    };
    const waiting = { chosenModel: "picked", pickedContext: "short", context: "long", modelBefore: { model: "old", isOpen: false } };
    const anew = await open(waiting, { claude: false });
    expect([anew.starts, anew.started]).toMatchObject([[undefined], { model: "picked", context: "short" }]);
    const old = await open(waiting, {});
    expect([old.starts, old.started]).toMatchObject([[before.conversationID], { model: "old", context: "long" }]);
    await open({}, { claude: false });
    expect([saved(stateDir).pickedLevel, saved(stateDir).pickedContext]).toEqual([undefined, undefined]);
  });

  test("a Codex chat of an earlier release is told of the Codex file once, in its old conversation", async () => {
    const { id, stateDir, again } = await begun({}, "codex");
    const file = join(stateDir, "conversation.json");
    const { began: _, instructions, ...older } = saved(stateDir);
    writeFileSync(file, JSON.stringify({ ...older, instructions: instructions.filter(({ path }: { path: string }) => !path.includes(".codex")) }));
    const c = await again({});
    expect(c.engine.starts).toEqual([id]);
    await c.say("go on");
    expect(c.engine.turns.at(-1)!.split(words.codex)).toHaveLength(2);
    expect(found(c.engine.turns.at(-1))).toEqual(["codex"]);
    await c.runtime.close();
    const later = await again({});
    expect(later.engine.starts).toEqual([id]);
    await later.say("and on");
    expect(found(later.engine.turns.at(-1))).toEqual([]);
    await later.runtime.close();
    expect((await again({ codex: false })).engine.starts).toEqual([undefined]);
  });

  test("a file switched on in an old Codex conversation keeps to the limit of all files", async () => {
    const { again, homePlace } = await begun({ codex: false }, "codex");
    put(join(homePlace.home, ".claude", "CLAUDE.md"), "a line\n".repeat(5000));
    put(join(homePlace.home, ".codex", "AGENTS.md"), "codex\n".repeat(3000));
    const c = await again({});
    await c.say("go on");
    const told = c.engine.turns.at(-1)!;
    expect(told).toContain("codex\ncodex");
    expect(told.length).toBeLessThan(6000);
  });

  test("two files switched off with no message between tell what was said once", async () => {
    const { again } = await begun({}, "codex");
    await (await again({ claude: false })).runtime.close();
    const c = await again({ claude: false, copilot: false });
    expect(c.engine.starts).toEqual([undefined]);
    await c.say("go on");
    expect(c.engine.turns.at(-1)!.split("<earlier>")).toHaveLength(2);
    expect(c.engine.turns.at(-1)).toContain("begin");
  });

  test("a file switched on and off again with no message between is not sent", async () => {
    const { id, again } = await begun({ codex: false, copilot: false }, "codex");
    const on = await again({});
    expect(on.engine.starts).toEqual([id]);
    await on.runtime.close();
    const c = await again({ codex: false });
    await c.say("go on");
    expect(found(c.engine.turns.at(-1))).toEqual([]);
    expect(found(c.engine.started)).toEqual(["graphcode", "claude", "copilot"]);
  });

  test("a chat of an earlier release says by its files what it carries", async () => {
    const { stateDir, again } = await begun();
    const { began: _, ...older } = saved(stateDir);
    writeFileSync(join(stateDir, "conversation.json"), JSON.stringify(older));
    expect((await again({ claude: false })).engine.starts).toEqual([undefined]);
  });
});

test("the choice of nobody is empty", () => expect(defaultSettings.instructions).toEqual({}));
