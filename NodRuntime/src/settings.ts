import { existsSync, readFileSync } from "node:fs";
import { homedir } from "node:os";
import { dirname, isAbsolute, join } from "node:path";
import type { NodEngineKind } from "./protocol";

export const engineKinds: readonly NodEngineKind[] = ["claude", "copilot", "codex", "opencode"];
export const isEngineKind = (value: unknown): value is NodEngineKind => engineKinds.includes(value as NodEngineKind);

export type Ask = "always" | "ask" | "never";

/** `NodSettings` in GraphcodeKit, read from the same `settings.json` the app writes. */
export interface NodSettings {
  engine: NodEngineKind;
  modelsByLoopType: Record<string, string>;
  compositeChildModel?: string;
  goalEvaluatorModel?: string;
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
}

export const defaultSettings: NodSettings = {
  engine: "claude",
  modelsByLoopType: {},
  shell: "ask",
  network: "ask",
  editsInWorktree: "auto",
  editsOutsideWorktree: "never",
  messagesOtherLoops: "draftForMe",
  shellAllowlist: [],
  projectAllowlists: {},
  spendCapUSD: 0,
  tokenCap: 0,
  disabledMCPServers: [],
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
 * missing or unknown counts as the strictest that can still be answered. `HostNodSettings.applied`
 * in GraphcodeKit does the same.
 */
function hostNodSettings(own: NodSettings, sent: Record<string, unknown>): NodSettings {
  const oneOf = <T extends string>(key: string, values: T[], strictest: T): T =>
    values.includes(sent[key] as T) ? (sent[key] as T) : strictest;
  const text = (key: string) => (typeof sent[key] === "string" ? (sent[key] as string) : undefined);
  const models = sent.modelsByLoopType;
  return {
    ...own,
    engine: "copilot",
    modelsByLoopType: models && typeof models === "object" && !Array.isArray(models) ? (models as Record<string, string>) : {},
    compositeChildModel: text("compositeChildModel"),
    goalEvaluatorModel: text("goalEvaluatorModel"),
    shell: oneOf<Ask>("shell", ["always", "ask", "never"], "ask"),
    network: oneOf<Ask>("network", ["always", "ask", "never"], "ask"),
    editsInWorktree: oneOf("editsInWorktree", ["auto", "reviewHunks"], "reviewHunks"),
    editsOutsideWorktree: oneOf<Ask>("editsOutsideWorktree", ["always", "ask", "never"], "never"),
    messagesOtherLoops: oneOf("messagesOtherLoops", ["draftForMe", "send", "never"], "draftForMe"),
    spendCapUSD: typeof sent.spendCapUSD === "number" && sent.spendCapUSD >= 0 ? sent.spendCapUSD : own.spendCapUSD,
  };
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
      const sent = JSON.parse(readFileSync(join(directory, "settings-from-mac.json"), "utf8")) as { nod?: Record<string, unknown> };
      return hostNodSettings(ownSettings(path, defaultSettings, projectPath), sent.nod ?? {});
    } catch {
      return unreadable === defaultSettings ? hostNodSettings(defaultSettings, {}) : { ...unreadable };
    }
  }
  return ownSettings(path, unreadable, projectPath);
}

function ownSettings(path: string, unreadable: NodSettings, projectPath: string | undefined): NodSettings {
  if (!existsSync(path)) return { ...unreadable };
  let nod: Record<string, unknown> = {};
  try {
    const parsed = JSON.parse(readFileSync(path, "utf8")) as { nod?: unknown };
    if (parsed.nod && typeof parsed.nod === "object") nod = parsed.nod as Record<string, unknown>;
  } catch {
    return { ...unreadable };
  }
  const pick = <T>(key: keyof NodSettings, valid: (value: unknown) => boolean): T =>
    (valid(nod[key]) ? nod[key] : defaultSettings[key]) as T;
  const oneOf = (...values: string[]) => (value: unknown) => typeof value === "string" && values.includes(value);
  const isString = (value: unknown) => typeof value === "string";
  const isList = (value: unknown) => Array.isArray(value) && value.every(isString);
  const projectAllowlists = pick<Record<string, string[]>>("projectAllowlists", (v) => typeof v === "object" && v !== null && Object.values(v).every(isList));
  const forProject = (projectPath && Object.hasOwn(projectAllowlists, projectPath) && projectAllowlists[projectPath]) || [];
  return {
    // Releases up to 0.1.93 reset every setting on an `engine` they do not know, so a newer one has a key of its own.
    engine: isEngineKind(nod.engineID) ? nod.engineID : pick("engine", isEngineKind),
    modelsByLoopType: pick("modelsByLoopType", (v) => typeof v === "object" && v !== null && !Array.isArray(v)),
    compositeChildModel: isString(nod.compositeChildModel) ? (nod.compositeChildModel as string) : undefined,
    goalEvaluatorModel: isString(nod.goalEvaluatorModel) ? (nod.goalEvaluatorModel as string) : undefined,
    shell: pick("shell", oneOf("always", "ask", "never")),
    network: pick("network", oneOf("always", "ask", "never")),
    // A policy from a newer build may be stricter than any here, so it reads as the strict one.
    editsInWorktree: nod.editsInWorktree == null || nod.editsInWorktree === "auto" ? "auto" : "reviewHunks",
    editsOutsideWorktree: pick("editsOutsideWorktree", oneOf("always", "ask", "never")),
    messagesOtherLoops: pick("messagesOtherLoops", oneOf("draftForMe", "send", "never")),
    shellAllowlist: [...pick<string[]>("shellAllowlist", isList), ...forProject],
    projectAllowlists,
    spendCapUSD: pick("spendCapUSD", (v) => typeof v === "number" && Number.isFinite(v) && v >= 0),
    tokenCap: pick("tokenCap", (v) => typeof v === "number" && Number.isFinite(v) && v >= 0),
    disabledMCPServers: pick("disabledMCPServers", isList),
  };
}
