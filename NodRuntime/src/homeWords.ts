import { closeSync, existsSync, lstatSync, openSync, readdirSync, readSync, realpathSync, statSync } from "node:fs";
import { homedir } from "node:os";
import { basename, dirname, join, resolve } from "node:path";
import { isLoaded, onlyWith, type InstructionChoice, type InstructionSource, type LeftOut } from "./instructionChoice";
import type { NodEngineKind, NodInstructions } from "./protocol";
import { isInside } from "./permissions";
import { holdsPrivatePlaces, isPrivatePath } from "./privatePlaces";
import { supportDirectory } from "./settings";

export interface HomePlace {
  home: string;
  /** GraphCode's folder of this workspace. */
  support: string;
}

export interface HomeWords {
  text?: string;
  /** The same without the files whose words stand in `found` already, for a program that loads some by itself. */
  textBeside: (found: string) => string | undefined;
  /** What of these is sent, within the limit of all. */
  textOf: (sources: InstructionSource[]) => string;
  /** What the chat says it uses, and what it could not. */
  files: NodInstructions[];
  /** The real places of all that is in `text` or switched off, so that the project's words do not bring one again. */
  read: string[];
  /** Each file of the person's, switched on or not, with what was said about it and its imports. */
  rows: { source: InstructionSource; path: string; files: NodInstructions[] }[];
  leftOut: LeftOut;
}

/** Of all files together. These words go along with every request. */
export const MOST_CHARACTERS = 40_000;

/** A launch may not carry GRAPHCODE_SUPPORT_DIR, but the chat's own folder lies in it. */
export function homePlace(stateDir: string, home = homedir()): HomePlace {
  const nod = dirname(resolve(stateDir));
  return { home, support: basename(nod) === "nod" ? dirname(nod) : supportDirectory() };
}

/**
 * What the person wrote for all their chats, whichever provider answers: `AGENTS.md` of the
 * workspace, or of `~/.graphcode` when it has none, `~/.claude/CLAUDE.md` with its `@` imports, and
 * `~/.copilot/copilot-instructions.md`, and in the chats of their own provider those of Codex and
 * Gemini. What the provider's program reads by itself is only named.
 * Their settings and hooks are never read: those can run commands and allow them. Only .md and .txt
 * files are, by the name a link leads to: settings of any program may hold keys.
 */
export function homeWords({ home, support }: HomePlace, readByProgram: string[] = [], choice: InstructionChoice = {}, engine?: NodEngineKind): HomeWords {
  const files: NodInstructions[] = [];
  const parts: { source: InstructionSource; part: string; words: string }[] = [];
  const read = new Set<string>();
  const taken = new Set<string>();
  const rows: HomeWords["rows"] = [];
  const places = homeFiles({ home, support });
  const isOn = ({ source }: { source: InstructionSource }) => isLoaded(choice, source) && (onlyWith[source] ?? engine) === engine;
  const inUse = new Set(places.filter(isOn).map(({ path }) => whatIsAt(path)?.real));
  const off = places.filter(({ source }) => choice[source] === false).flatMap(({ path }) => whatIsAt(path)?.real ?? []).filter((real) => !inUse.has(real));
  for (const real of off) {
    read.add(real);
    taken.add(real);
  }
  const byProgram = readByProgram.map(whatIsAt).filter((it) => it !== undefined);
  const said = new Set(byProgram.map(({ words }) => words));
  let left = MOST_CHARACTERS;

  const take = (source: InstructionSource, first: string, imports: boolean, roots: string[]) => {
    const add = (file: string, isImport: boolean) => {
      if (!existsSync(file)) return;
      const say = (problem?: string) => void files.push({ path: file, ...(problem ? { problem } : {}) });
      const leave = (why: string) => void files.push({ path: file, problem: why, isUnused: true });
      const isSent = readByProgram.includes(file);
      try {
        const real = realpathSync(file);
        // A copy of an earlier file is not sent again, but only here are its imports followed.
        const isFollowed = imports && !isImport;
        if (taken.has(real) && !isFollowed) return;
        // Also one that is not used: the project's words would bring it whole. An import may be the project's own.
        if (!isImport) read.add(real);
        // Named when its own turn comes, as its imports are followed only then.
        if (!isSent && byProgram.some((it) => it.real === real)) return;
        if (!statSync(real).isFile()) return isImport ? undefined : leave("Not used: it is not a file.");
        const refusal = !roots.some((root) => isInside(root, real))
          ? "Not used: it lies outside your home folder."
          : isPrivatePath(file, { worktree: support, home })
            ? "Not used: it can hold sign-ins or other private data."
            : !/\.(md|txt)$/i.test(real)
              ? "Not used: only .md and .txt files are taken."
              : undefined;
        if (refusal) return isSent ? say() : leave(refusal);
        if (left <= 0 && !isSent && !taken.has(real)) return leave("Not used: the files before it are too long.");
        const { text, words } = beginning(real);
        const isCopy = taken.has(real) || (!isSent && said.has(words));
        taken.add(real);
        if (isCopy) read.add(real);
        if (isCopy && !isFollowed) return;
        said.add(words);
        const used = isSent || isCopy ? text : cutAtALine(text, left);
        const isCut = !isSent && words.length > used.trim().length;
        if (!isCut) read.add(real);
        if (!isCopy) say(isCut ? `Too long: only the first ${used.length.toLocaleString("en-US")} characters are used.` : undefined);
        if (used.trim() && !isSent && !isCopy) {
          const part = `Contents of ${file}:\n\n${used.trim()}`;
          parts.push({ source, part, words: used.trim() });
          left = isCut ? 0 : left - part.length;
        }
        if (!imports) return;
        for (const [, name] of used.matchAll(/(?:^|\s)@([^\s`]+)/g)) add(name!.startsWith("~/") ? join(home, name!.slice(2)) : resolve(dirname(file), name!), true);
      } catch {
        leave("Not used: it cannot be read.");
      }
    };
    add(first, false);
  };

  const homes = [home, ...linkedFolders(home)];
  for (const place of places) {
    const before = files.length;
    if (isOn(place)) take(place.source, place.path, place.source === "claude", place.source === "graphcode" ? [...homes, support] : homes);
    rows.push({ source: place.source, path: place.path, files: files.slice(before) });
  }
  const textOf = (sources: InstructionSource[]) => parts.filter(({ source }) => sources.includes(source)).map(({ part }) => part).join("\n\n");
  const textBeside = (found: string) => {
    // As whole lines: one word of theirs may well stand in a sentence of the project.
    const left = parts.filter(({ words }) => !`\n${found}\n`.includes(`\n${words}\n`)).map(({ part }) => part);
    if (left.length === 0) return undefined;
    return ["The instructions the person wrote for all their chats follow. Where the project's own instructions say something else, the project's count.", ...left].join("\n\n");
  };
  const text = textBeside("");
  return { ...(text ? { text } : {}), textBeside, textOf, files, read: [...read], rows, leftOut: { files: off, project: !isLoaded(choice, "project"), copilot: !isLoaded(choice, "copilot") } };
}

export function homeFiles({ home, support }: HomePlace): { source: InstructionSource; path: string }[] {
  const own = join(support, "AGENTS.md");
  return [
    { source: "graphcode", path: existsSync(own) ? own : join(home, ".graphcode", "AGENTS.md") },
    { source: "claude", path: join(home, ".claude", "CLAUDE.md") },
    { source: "copilot", path: join(home, ".copilot", "copilot-instructions.md") },
    { source: "codex", path: join(home, ".codex", "AGENTS.md") },
    { source: "gemini", path: join(home, ".gemini", "GEMINI.md") },
  ];
}

/** Copilot's runtime also takes these, along with its own file. */
function otherCopilotFiles(home: string): boolean {
  try {
    return readdirSync(join(home, ".copilot", "instructions"), { recursive: true, encoding: "utf8" }).some((name) => name.endsWith(".instructions.md"));
  } catch {
    return false;
  }
}

/** For Settings, which names what is there and what is wrong with it. */
export function instructionRows(place: HomePlace, choice: InstructionChoice): object[] {
  // The files of all share one limit, so what is left for a provider's own is known only in its chats.
  const rowsWith = (engine?: NodEngineKind) => homeWords(place, [], choice, engine).rows;
  const rows = rowsWith().map((row, index) => (onlyWith[row.source] ? rowsWith(onlyWith[row.source])[index]! : row));
  return rows.map(({ source, path, files }) => ({
    source,
    path,
    isThere: existsSync(path),
    problems: files.filter(({ problem }) => problem),
    // Its general helper has a prompt of its own, out of Nod's reach until SDK 2, which does not look for this file.
    ...(source === "claude" && choice.claude === false ? { note: "Helpers that Copilot starts still get this file." } : {}),
    ...(source === "copilot" && otherCopilotFiles(place.home) ? { others: join(place.home, ".copilot", "instructions") } : {}),
  }));
}

/** Where the folders with the person's files lead to, when they are links. Some keep them on another disk or in a repository. */
function linkedFolders(home: string): string[] {
  return [".claude", ".copilot", ".graphcode", ".codex", ".gemini"].flatMap((name) => {
    try {
      const folder = join(home, name);
      if (!lstatSync(folder).isSymbolicLink()) return [];
      const real = realpathSync(folder);
      return opens(real, { home }) ? [real] : [];
    } catch {
      return [];
    }
  });
}

/** Whether a link to this folder makes it part of the home folder. One that holds more than such files does not. */
export function opens(folder: string, { home }: { home: string }): boolean {
  const isWhole = /^\/(Users|home|Volumes)(\/[^/]+)?$/.test(folder);
  return !isWhole && !holdsPrivatePlaces(folder, { worktree: home, home });
}

/** Copilot's runtime loads this one always. What else it finds depends on the project, so its engine looks. */
export function readByCopilot({ home }: HomePlace): string[] {
  return [join(home, ".copilot", "copilot-instructions.md")];
}

function whatIsAt(file: string): { real: string; words: string } | undefined {
  try {
    const real = realpathSync(file);
    return { real, words: statSync(real).isFile() ? beginning(real).words : "" };
  } catch {
    return undefined;
  }
}

/** `words` is what two copies have in common. It goes on where `text` stops, so that a longer file is not taken for a copy. */
function beginning(file: string): { text: string; words: string } {
  const { size } = statSync(file);
  const most = (MOST_CHARACTERS + 1) * 4;
  const bytes = Buffer.alloc(Math.min(size, most));
  const at = openSync(file, "r");
  let length = 0;
  try {
    for (let got = -1; got !== 0 && length < bytes.length; length += got) got = readSync(at, bytes, length, bytes.length - length, null);
  } finally {
    closeSync(at);
  }
  const text = bytes.toString("utf8", 0, length);
  return { text, words: text.trim() + (size > most ? ` and more, ${size}` : "") };
}

function cutAtALine(text: string, most: number): string {
  if (text.length <= most) return text;
  const cut = text.slice(0, most);
  return cut.slice(0, cut.lastIndexOf("\n") + 1 || most);
}
