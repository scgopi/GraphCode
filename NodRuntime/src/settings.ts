import { existsSync, readFileSync } from "node:fs";
import { homedir } from "node:os";
import { dirname, isAbsolute, join } from "node:path";
import { readChoice, type InstructionChoice } from "./instructionChoice";
import type { NodEngineKind } from "./protocol";

export const engineKinds: readonly NodEngineKind[] = ["claude", "copilot", "codex", "opencode", "antigravity"];
export const isEngineKind = (value: unknown): value is NodEngineKind => engineKinds.includes(value as NodEngineKind);

export type Ask = "always" | "ask" | "never";

/** The models one engine starts new loops on, by `LoopType.rawValue`. */
export interface ModelChoices {
  modelsByLoopType: Record<string, string>;
  compositeChildModel?: string;
  goalEvaluatorModel?: string;
}

/** `NodSettings` in GraphcodeKit, read from the same `settings.json` the app writes. */
export interface NodSettings {
  engine: NodEngineKind;
  /** The one chosen before `engine`, for what an engine that needs the person cannot do. */
  loopEngine: NodEngineKind;
  modelsByLoopType: Record<string, string>;
  compositeChildModel?: string;
  goalEvaluatorModel?: string;
  /** What the other engines keep; the fields above are those of `engine`. */
  choicesByEngine?: Partial<Record<NodEngineKind, ModelChoices>>;
  shell: Ask;
  network: Ask;
  editsInWorktree: "reviewHunks" | "auto";
  editsOutsideWorktree: Ask;
  messagesOtherLoops: "draftForMe" | "send" | "never";
  shellAllowlist: string[];
  /** Commands that may run in one project only, by its path. */
  projectAllowlists: Record<string, string[]>;
  spendCapUSD: number;
  /** Tokens per run for engines that report no dollars; 0 is no limit. */
  tokenCap: number;
  /** `.mcp.json` servers switched off for Nod; the built-in graphcode server never is. */
  disabledMCPServers: string[];
  /** Which instruction files go along with a chat. */
  instructions: InstructionChoice;
  /** Per provider, the title of GraphCode's permission setting when it asks nothing in Auto. */
  asksNothing: Partial<Record<NodEngineKind, string>>;
}

export interface ProviderAskRule {
  readonly key: string;
  readonly provider: string;
  readonly shortName: string;
  readonly values: Readonly<Record<string, string>>;
  readonly defaultValue?: string;
}

/** Provider settings in `settings.json` that ask nothing in Auto. An unknown word may be stricter. */
export const providerAskRules: Partial<Record<NodEngineKind, ProviderAskRule>> = {
  copilot: {
    key: "copilotPermissions",
    provider: "GitHub Copilot",
    shortName: "Copilot",
    values: { allowEverything: "YOLO", yoloAutopilot: "YOLO" },
    defaultValue: "allowEverything",
  },
  antigravity: {
    key: "antigravityPermissions",
    provider: "Antigravity",
    shortName: "Antigravity",
    values: { skipPermissions: "Skip permissions" },
    defaultValue: "skipPermissions",
  },
};

function readAsksNothing(source: Record<string, unknown>, useDefaults: boolean): Partial<Record<NodEngineKind, string>> {
  const result: Partial<Record<NodEngineKind, string>> = {};
  for (const [engine, rule] of Object.entries(providerAskRules) as [NodEngineKind, ProviderAskRule][]) {
    const stored = source[rule.key];
    const title = stored == null
      ? (useDefaults && rule.defaultValue ? rule.values[rule.defaultValue] : undefined)
      : (typeof stored === "string" && Object.hasOwn(rule.values, stored) ? rule.values[stored] : undefined);
    if (title) result[engine] = title;
  }
  return result;
}

export const defaultSettings: NodSettings = {
  engine: "claude",
  loopEngine: "claude",
  modelsByLoopType: {},
  shell: "ask",
  network: "ask",
  editsInWorktree: "auto",
  editsOutsideWorktree: "never",
  messagesOtherLoops: "send",
  shellAllowlist: [],
  projectAllowlists: {},
  spendCapUSD: 0,
  tokenCap: 0,
  disabledMCPServers: [],
  instructions: {},
  asksNothing: readAsksNothing({}, true),
};

/** `~/.graphcode`, or `GRAPHCODE_SUPPORT_DIR` resolved against home, as `SupportDirectory` does. */
export function supportDirectory(env: Record<string, string | undefined> = process.env): string {
  const configured = env.GRAPHCODE_SUPPORT_DIR?.trim();
  if (!configured) return join(homedir(), ".graphcode");
  return isAbsolute(configured) ? configured : join(homedir(), configured);
}

/** Whether this machine runs projects for somebody's Mac: `RemoteDaemons.hostMark`. */
export function isHost(directory = supportDirectory()): boolean {
  return existsSync(join(directory, "host-daemon.on"));
}

/**
 * On a host: what its Mac allows, over the host's own lists of commands and servers. Something
 * missing or unknown counts as the strictest that can still be answered, but a missing rule for
 * messages as the default. `HostNodSettings.applied` in GraphcodeKit does the same.
 */
function hostNodSettings(own: NodSettings, sent: Record<string, unknown> = { messagesOtherLoops: "draftForMe" }, sentFile: Record<string, unknown> = {}): NodSettings {
  const oneOf = <T extends string>(key: string, values: T[], strictest: T): T =>
    values.includes(sent[key] as T) ? (sent[key] as T) : strictest;
  const text = (key: string) => (typeof sent[key] === "string" ? (sent[key] as string) : undefined);
  const models = sent.modelsByLoopType;
  return {
    ...own,
    engine: "copilot",
    loopEngine: "copilot",
    asksNothing: readAsksNothing(sentFile, false),
    choicesByEngine: undefined,
    modelsByLoopType: models && typeof models === "object" && !Array.isArray(models) ? (models as Record<string, string>) : {},
    compositeChildModel: text("compositeChildModel"),
    goalEvaluatorModel: text("goalEvaluatorModel"),
    shell: oneOf<Ask>("shell", ["always", "ask", "never"], "ask"),
    network: oneOf<Ask>("network", ["always", "ask", "never"], "ask"),
    editsInWorktree: oneOf("editsInWorktree", ["auto", "reviewHunks"], "reviewHunks"),
    editsOutsideWorktree: oneOf<Ask>("editsOutsideWorktree", ["always", "ask", "never"], "never"),
    messagesOtherLoops: sent.messagesOtherLoops === undefined ? defaultSettings.messagesOtherLoops : oneOf("messagesOtherLoops", ["draftForMe", "send", "never"], "draftForMe"),
    instructions: readChoice(sent.instructions),
    spendCapUSD: typeof sent.spendCapUSD === "number" && sent.spendCapUSD >= 0 ? sent.spendCapUSD : own.spendCapUSD,
  };
}

/** The settings as they are for a chat on `engine`, which need not be the default one. */
export function settingsFor(settings: NodSettings, engine: NodEngineKind): NodSettings {
  if (engine === settings.engine) return settings;
  const { modelsByLoopType, compositeChildModel, goalEvaluatorModel } = settings.choicesByEngine?.[engine] ?? { modelsByLoopType: {} };
  return { ...settings, engine, modelsByLoopType, compositeChildModel, goalEvaluatorModel };
}

/** `NodSettings.readChoices` in GraphcodeKit: other engines' choices are stored as `copilot/goalBased`. */
function readChoices(nod: Record<string, unknown>, plainEngine: NodEngineKind): Partial<Record<NodEngineKind, ModelChoices>> {
  const choices: Partial<Record<NodEngineKind, ModelChoices>> = {};
  const of = (engine: NodEngineKind) => (choices[engine] ??= { modelsByLoopType: {} });
  const set = (engine: NodEngineKind, key: string, model: string) => {
    if (key === "compositeChild") of(engine).compositeChildModel = model;
    else if (key === "goalEvaluator") of(engine).goalEvaluatorModel = model;
    else of(engine).modelsByLoopType[key] = model;
  };
  const stored = nod.modelsByLoopType && typeof nod.modelsByLoopType === "object" && !Array.isArray(nod.modelsByLoopType) ? Object.entries(nod.modelsByLoopType) : [];
  const models = stored.filter((entry): entry is [string, string] => typeof entry[1] === "string");
  for (const [key, model] of models) {
    const [engine, ...rest] = key.split("/");
    if (rest.length > 0 && isEngineKind(engine)) set(engine, rest.join("/"), model);
  }
  for (const [key, model] of models) if (!key.includes("/")) of(plainEngine).modelsByLoopType[key] = model;
  if (typeof nod.compositeChildModel === "string") of(plainEngine).compositeChildModel = nod.compositeChildModel;
  if (typeof nod.goalEvaluatorModel === "string") of(plainEngine).goalEvaluatorModel = nod.goalEvaluatorModel;
  return choices;
}

/** Kept among the models, as `instructions/claude`: releases up to 0.1.94-beta10 write such keys back, and would drop a field of its own. */
function storedChoice(models: unknown): InstructionChoice {
  if (!models || typeof models !== "object") return {};
  const prefix = "instructions/";
  return readChoice(Object.fromEntries(Object.entries(models).filter(([key]) => key.startsWith(prefix)).map(([key, word]) => [key.slice(prefix.length), word])));
}

/** `NodSettings.messagePolicy` in GraphcodeKit: a draft rule without the mark is the old default, which nobody chose. */
function messagePolicy({ messagesOtherLoops: stored, messagesSendByDefault }: Record<string, unknown>): NodSettings["messagesOtherLoops"] {
  if (typeof stored !== "string" || (stored === "draftForMe" && messagesSendByDefault !== true)) return defaultSettings.messagesOtherLoops;
  return stored === "send" || stored === "never" ? stored : "draftForMe";
}

/** Falls back field by field, like the Swift decoder, so a partial or missing file still works. */
export function loadSettings(
  path = join(supportDirectory(), "settings.json"),
  /** What an unreadable file means: a running session keeps the policy it had. */
  unreadable: NodSettings = defaultSettings,
  projectPath = process.env.NOD_PROJECT_PATH,
): NodSettings {
  const directory = dirname(path);
  if (isHost(directory)) {
    try {
      const sent = JSON.parse(readFileSync(join(directory, "settings-from-mac.json"), "utf8")) as Record<string, unknown>;
      if (!sent || typeof sent !== "object" || Array.isArray(sent)) throw new Error();
      const nod = sent.nod && typeof sent.nod === "object" && !Array.isArray(sent.nod) ? (sent.nod as Record<string, unknown>) : undefined;
      return hostNodSettings(ownSettings(path, defaultSettings, projectPath), nod, sent);
    } catch {
      return unreadable === defaultSettings ? hostNodSettings(defaultSettings) : { ...unreadable };
    }
  }
  return ownSettings(path, unreadable, projectPath);
}

function ownSettings(path: string, unreadable: NodSettings, projectPath: string | undefined): NodSettings {
  if (!existsSync(path)) return { ...unreadable };
  let parsed: Record<string, unknown> = {};
  let nod: Record<string, unknown> = {};
  try {
    const raw = JSON.parse(readFileSync(path, "utf8")) as Record<string, unknown>;
    if (!raw || typeof raw !== "object" || Array.isArray(raw)) throw new Error();
    parsed = raw;
    if (parsed.nod && typeof parsed.nod === "object") nod = parsed.nod as Record<string, unknown>;
  } catch {
    return unreadable === defaultSettings ? { ...unreadable, asksNothing: {} } : { ...unreadable };
  }
  const pick = <T>(key: keyof NodSettings, valid: (value: unknown) => boolean): T =>
    (valid(nod[key]) ? nod[key] : defaultSettings[key]) as T;
  const oneOf = (...values: string[]) => (value: unknown) => typeof value === "string" && values.includes(value);
  const isString = (value: unknown) => typeof value === "string";
  const isList = (value: unknown) => Array.isArray(value) && value.every(isString);
  const projectAllowlists = pick<Record<string, string[]>>("projectAllowlists", (v) => typeof v === "object" && v !== null && Object.values(v).every(isList));
  const forProject = (projectPath && Object.hasOwn(projectAllowlists, projectPath) && projectAllowlists[projectPath]) || [];
  const plainEngine = pick<NodEngineKind>("engine", isEngineKind);
  // Releases up to 0.1.93 reset every setting on an `engine` they do not know, so a newer one has a key of its own.
  const engine = isEngineKind(nod.engineID) ? nod.engineID : plainEngine;
  const choicesByEngine = readChoices(nod, plainEngine);
  return {
    engine,
    loopEngine: isEngineKind(nod.loopEngineID) ? nod.loopEngineID : plainEngine,
    ...(choicesByEngine[engine] ?? { modelsByLoopType: {} }),
    choicesByEngine,
    shell: pick("shell", oneOf("always", "ask", "never")),
    network: pick("network", oneOf("always", "ask", "never")),
    // A policy from a newer build may be stricter than any here, so it reads as the strict one.
    editsInWorktree: nod.editsInWorktree == null || nod.editsInWorktree === "auto" ? "auto" : "reviewHunks",
    editsOutsideWorktree: pick("editsOutsideWorktree", oneOf("always", "ask", "never")),
    messagesOtherLoops: messagePolicy(nod),
    shellAllowlist: [...pick<string[]>("shellAllowlist", isList), ...forProject],
    projectAllowlists,
    spendCapUSD: pick("spendCapUSD", (v) => typeof v === "number" && Number.isFinite(v) && v >= 0),
    tokenCap: pick("tokenCap", (v) => typeof v === "number" && Number.isFinite(v) && v >= 0),
    disabledMCPServers: pick("disabledMCPServers", isList),
    instructions: storedChoice(nod.modelsByLoopType),
    asksNothing: readAsksNothing(parsed, true),
  };
}
