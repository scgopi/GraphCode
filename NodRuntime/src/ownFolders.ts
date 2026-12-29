import { readdirSync, realpathSync, statSync } from "node:fs";
import { homedir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { isInside, realPath } from "./permissions";
import { supportDirectory } from "./settings";

/** GraphCode's folder of every workspace here, and in each the homes Nod keeps for the providers. */
export function ownFolders(home = homedir(), support = supportDirectory()): string[] {
  let names: string[] = [];
  try {
    names = readdirSync(home).filter((name) => /^\.graphcode(-|$)/i.test(name));
  } catch {
    // A home nobody can look into holds none that is known.
  }
  return [support, ...names.map((name) => join(home, name))].flatMap((folder) => [folder, ...["", "codex", "antigravity", "claude"].map((name) => join(folder, "nod", name))]);
}

/**
 * Whether one of these lies in the project, or is it. Compared as the disk knows folders, so that a
 * link, another letter case or a second way to the same place makes no difference. A link that lies
 * in the project counts as well: who can change it decides where it leads.
 */
export function holdsOneOf(folders: string[], project: string): boolean {
  const wanted = identity(project);
  return wanted !== undefined && folders.some((folder) => [resolve(folder), realOr(folder)].some((path) => above(path).some((each) => identity(each) === wanted)));
}

/** Where GraphCode and providers keep their settings unless told otherwise, besides those Nod knows by name in any place. */
export const settingsHomes = (home = homedir()): string[] => [".graphcode", ".gemini", ".copilot"].map((name) => join(home, name));

/** Whether a file lies in one of these folders. The disk knows none that is not there yet, so its name counts too. */
export function isInOneOf(folders: string[], path: string): boolean {
  const named = realPath(resolve(path)).toLowerCase();
  return folders.some((folder) => holdsOneOf([path], folder) || isInside(realPath(resolve(folder)).toLowerCase(), named));
}

function identity(path: string): string | undefined {
  const found = statSync(path, { bigint: true, throwIfNoEntry: false });
  return found && `${found.dev}:${found.ino}`;
}

function above(path: string): string[] {
  return dirname(path) === path ? [path] : [path, ...above(dirname(path))];
}

function realOr(path: string): string {
  try {
    return realpathSync(path);
  } catch {
    return resolve(path);
  }
}
