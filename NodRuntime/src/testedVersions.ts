import { readFileSync, statSync } from "node:fs";
import { join } from "node:path";
import type { InstalledKind } from "./installedEngine";
import { supportDirectory } from "./settings";

const VERSION = /^(0|[1-9]\d{0,4})(\.(0|[1-9]\d{0,4})){2}$/;
const listedKinds: readonly InstalledKind[] = ["codex", "antigravity"];

export type TestedVersions = Partial<Record<InstalledKind, string[]>>;

/** All of it or nothing: a file with one odd entry is not one we wrote. */
export function parseTestedVersions(text: string): TestedVersions | undefined {
  let read: unknown;
  try {
    read = JSON.parse(text);
  } catch {
    return undefined;
  }
  if (typeof read !== "object" || read === null || Array.isArray(read)) return undefined;
  const found: TestedVersions = {};
  for (const kind of listedKinds) {
    if (!Object.hasOwn(read, kind)) continue;
    const versions: unknown = (read as Record<string, unknown>)[kind];
    if (!Array.isArray(versions) || versions.length > 100 || !versions.every((v) => typeof v === "string" && VERSION.test(v))) return undefined;
    found[kind] = versions;
  }
  return found;
}

/** The app's copy of graphcode.app/nod-versions.json: versions a trial was run with after this build. */
export function listedVersions(kind: InstalledKind, directory = supportDirectory()): string[] {
  try {
    const file = join(directory, "nod", "tested-versions.json");
    const about = statSync(file);
    if (!about.isFile() || about.size > 65_536) return [];
    return parseTestedVersions(readFileSync(file, "utf8"))?.[kind] ?? [];
  } catch {
    return [];
  }
}
