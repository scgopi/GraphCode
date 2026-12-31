import type { NodEngineKind } from "./protocol";

/** Settings, Nod, Instructions: whose files go along with a chat, in the order they are loaded. */
export const instructionSources = ["graphcode", "claude", "copilot", "codex", "gemini", "project"] as const;
export type InstructionSource = (typeof instructionSources)[number];
/** Only what the person changed. */
export type InstructionChoice = Partial<Record<InstructionSource, boolean>>;

/** These go along with the chats of one provider only. */
export const onlyWith: Partial<Record<InstructionSource, NodEngineKind>> = { codex: "codex", gemini: "antigravity" };

export const isLoaded = (choice: InstructionChoice | undefined, source: InstructionSource): boolean => choice?.[source] !== false;

/** `NodSettings.isLoaded` in GraphcodeKit reads the same words. Any other word counts as no choice. */
export function readChoice(stored: unknown): InstructionChoice {
  if (!stored || typeof stored !== "object") return {};
  const words = stored as Record<string, unknown>;
  return Object.fromEntries(instructionSources.filter((source) => words[source] === "on" || words[source] === "off").map((source) => [source, words[source] === "on"]));
}

export const writeChoice = (choice: InstructionChoice): Record<string, string> => Object.fromEntries(Object.entries(choice).map(([source, isOn]) => [source, isOn ? "on" : "off"]));

/** What a program must not send, though it may find it by itself. */
export interface LeftOut {
  /** Real paths. */
  files: string[];
  /** The project's own. */
  project: boolean;
  /** Copilot's folder in the home folder. */
  copilot: boolean;
}
