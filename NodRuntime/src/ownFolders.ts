import { type Dirent, readdirSync, statSync } from "node:fs";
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
  return wanted !== undefined && folders.some((folder) => [resolve(folder), realPath(resolve(folder))].some((path) => above(path).some((each) => identity(each) === wanted)));
}

/** Where GraphCode and providers keep their settings unless told otherwise, besides those Nod knows by name in any place. */
export const settingsHomes = (home = homedir()): string[] => [".graphcode", ".gemini", ".copilot"].map((name) => join(home, name));

/** Whether a file lies in one of these folders. The disk knows none that is not there yet, so its name counts too. */
export function isInOneOf(folders: string[], path: string): boolean {
  const named = realPath(resolve(path)).toLowerCase();
  return folders.some((folder) => holdsOneOf([path], folder) || isInside(realPath(resolve(folder)).toLowerCase(), named));
}

const personsFolders = [".claude", ".codex", ".copilot", ".gemini", ".graphcode", ".agents", ".opencode", ".config/opencode"];
const personsFiles = [".zshrc", ".zshenv", ".zprofile", ".bashrc", ".bash_profile", ".profile", ".gitconfig", ".mcp.json"];
/** What counts in one of those folders when the project lies in it, or is it: asking about every edit there would be no help. */
const thatControl = ["CLAUDE.md", "AGENTS.md", "copilot-instructions.md", "settings.json", "settings.local.json", "config.toml", "config.json", "mcp-config.json", "hooks", "rules", "commands", "agents", "skills", "SKILL.md"];
const thatAct = ["hooks", "rules", "commands", "agents", "skills", "prompts", "instructions", "extensions", "plugins", "command", "agent", "plugin"];
/** Every file in these acts, also when the project is that very folder. */
const actsWhole = /\/(hooks|rules|commands?|agents?)(\/|$)/;
const MOST_ENTRIES = 20_000;

/**
 * Where the person's own settings and instructions really lie. Many keep them in a repository, with
 * links in the home folder, and there they may have any name. With more below those folders than
 * can be looked at, it is the whole project.
 */
export function personsPlaces(project: string, home = homedir(), most = MOST_ENTRIES): string[] {
  const folders = personsFolders.map((name) => join(home, name));
  const below = linksBelow(folders.flatMap((folder) => thatAct.map((name) => join(folder, name))), most);
  if (!below) return [realPath(project)];
  return [...folders.flatMap((folder) => [folder, ...linksIn(folder)]), ...below, ...personsFiles.map((name) => join(home, name))].flatMap((path) => {
    const place = realPath(path);
    return !actsWhole.test(path.slice(home.length)) && holdsOneOf([project], place) ? thatControl.map((name) => realPath(join(place, name))) : [place];
  });
}

function linksIn(folder: string): string[] {
  return entriesIn(folder).filter((entry) => entry.isSymbolicLink()).map(({ name }) => join(folder, name));
}

/** Nothing when there are more than `most` entries. */
function linksBelow(tops: string[], most: number): string[] | undefined {
  const links: string[] = [];
  const seen = new Set<string>();
  const folders = [...tops];
  let count = 0;
  for (let folder = folders.pop(); folder !== undefined; folder = folders.pop()) {
    const known = identity(folder);
    if (!known || seen.has(known)) continue;
    seen.add(known);
    const entries = entriesIn(folder);
    count += entries.length;
    if (count > most) return undefined;
    for (const entry of entries) {
      const path = join(folder, entry.name);
      if (entry.isSymbolicLink()) links.push(path);
      if (entry.isSymbolicLink() || entry.isDirectory()) folders.push(path);
    }
  }
  return links;
}

function entriesIn(folder: string): Dirent[] {
  try {
    return readdirSync(folder, { withFileTypes: true });
  } catch {
    return [];
  }
}

function identity(path: string): string | undefined {
  try {
    const found = statSync(path, { bigint: true });
    return `${found.dev}:${found.ino}`;
  } catch {
    return undefined;
  }
}

function above(path: string): string[] {
  return dirname(path) === path ? [path] : [path, ...above(dirname(path))];
}
