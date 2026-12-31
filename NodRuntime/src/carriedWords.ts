import { existsSync, readdirSync, readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { homeFiles, type HomePlace, type HomeWords } from "./homeWords";
import { instructionSources, isLoaded, readChoice, writeChoice, type InstructionChoice, type InstructionSource } from "./instructionChoice";
import { forAntigravity, forCodex, projectWords } from "./projectWords";
import type { NodInstructions } from "./protocol";

/** Which instructions a conversation began with, for an engine that goes on with those. */
export interface Began {
  choice: InstructionChoice;
  /** Whose words are in it. */
  carries: InstructionSource[];
}

const hasProjectWords = (cwd: string): boolean => [undefined, forAntigravity, forCodex].some((names) => projectWords(cwd, names) !== "");

export function beganNow(choice: InstructionChoice, own: HomeWords | undefined, cwd: string): Began {
  const carries = (own?.rows ?? []).filter(({ files }) => files.some(({ isUnused }) => !isUnused)).map(({ source }) => source);
  return { choice, carries: isLoaded(choice, "project") && hasProjectWords(cwd) ? [...carries, "project"] : carries };
}

export const writeBegan = ({ choice, carries }: Began): object => ({ choice: writeChoice(choice), carries });

/** From `conversation.json`. Up to 0.1.94-beta10 there was no choice, and the file names what was used. */
export function readBegan(saved: Record<string, unknown>, place: HomePlace | undefined, cwd: string): Began {
  const began = saved.began as { choice?: unknown; carries?: unknown } | undefined;
  if (began && Array.isArray(began.carries)) return { choice: readChoice(began.choice), carries: instructionSources.filter((source) => (began.carries as unknown[]).includes(source)) };
  const used = (Array.isArray(saved.instructions) ? (saved.instructions as NodInstructions[]) : []).filter((it) => !it?.isUnused).map((it) => it?.path);
  const carries = place ? homeFiles(place).filter(({ path }) => used.includes(path)).map(({ source }) => source) : [];
  // Those two were not loaded then, so they count as switched on since.
  return { choice: { codex: false, gemini: false }, carries: hasProjectWords(cwd) ? [...carries, "project"] : carries };
}

/** The chat of this workspace that has this conversation: a copy goes on with what that one began with. */
export function chatWith(conversationID: string, stateDir: string): { saved: Record<string, unknown>; folder: string } | undefined {
  const all = dirname(stateDir);
  try {
    for (const name of readdirSync(all)) {
      const file = join(all, name, "conversation.json");
      if (!existsSync(file)) continue;
      const text = readFileSync(file, "utf8");
      if (!text.includes(conversationID)) continue;
      const saved = JSON.parse(text) as Record<string, unknown>;
      if (saved.conversationID === conversationID) return { saved, folder: join(all, name) };
    }
  } catch {
    return undefined;
  }
  return undefined;
}

export interface Changed {
  off: InstructionSource[];
  on: InstructionSource[];
}

/** Only what the person switched counts. A file that is new or has other words does not. */
export function changedSince(began: Began, now: Began): Changed {
  return {
    off: began.carries.filter((source) => !isLoaded(now.choice, source)),
    on: now.carries.filter((source) => !began.carries.includes(source) && !isLoaded(began.choice, source)),
  };
}
