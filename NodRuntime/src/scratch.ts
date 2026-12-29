import { chmodSync, existsSync, lstatSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, statSync, writeFileSync } from "node:fs";
import { homedir, tmpdir } from "node:os";
import { basename, dirname, extname, isAbsolute, join, relative, resolve, sep } from "node:path";
import { expandWildcards, isPrivatePath, looseWords, placedWords, realOf } from "./privatePlaces";
import { installed, readsOf, type ReadContext } from "./routineReads";
import { plainParts, type Part, type Word } from "./shellLine";

/** A real folder of this user that nobody else can open. */
function isOwn(path: string): boolean {
  try {
    const found = lstatSync(path);
    const { mode, uid } = found;
    return found.isDirectory() && (mode & 0o777) === 0o700 && uid === process.getuid?.();
  } catch {
    return false;
  }
}

/**
 * The temporary folder of one chat, the same one after a restart. Nod never deletes it: the system
 * clears it like everything else in its temporary folder.
 */
export function openScratch(stateDir: string, parent = tmpdir()): string | undefined {
  if (process.platform === "win32") return undefined;
  const saved = join(stateDir, "scratch");
  try {
    const before = existsSync(saved) ? readFileSync(saved, "utf8").trim() : "";
    const root = realpathSync(parent);
    if (/^nod-\w{6}$/.test(basename(before)) && resolve(before, "..") === root) {
      if (!existsSync(before)) mkdirSync(before, { mode: 0o700 });
      if (isOwn(before)) return before;
    }
    const made = mkdtempSync(join(root, "nod-"));
    chmodSync(made, 0o700);
    writeFileSync(saved, `${made}\n`);
    return made;
  } catch {
    return undefined;
  }
}

/** `zmx` looks for its sessions in the temporary folder, so it is told where that was. */
export function scratchEnvironment(scratch: string | undefined, parent: Record<string, string | undefined> = process.env): Record<string, string> {
  if (!scratch) return {};
  const sessions = parent.ZMX_DIR ?? (parent.XDG_RUNTIME_DIR ? join(parent.XDG_RUNTIME_DIR, "zmx") : join(parent.TMPDIR ?? "/tmp", `zmx-${process.getuid?.()}`));
  return { TMPDIR: scratch, ZMX_DIR: sessions };
}

export const scratchNote = (scratch: string) =>
  `Your temporary folder is ${scratch}. Only this chat uses it, and TMPDIR names it. Put logs, downloads and trial files there and not in /tmp. Write its path in full in commands: in Auto mode Nod can then see that you write or delete only there, and need not ask. Nod does not empty it, but the system removes what nobody used for some days or before a restart, so keep nothing there that is needed later.`;

/** Below the folder, with no link on the way and none at its end. A file with a second name may be one from elsewhere. */
export function isInScratch(scratch: string, path: string, mayBeLink = false): boolean {
  if (!isAbsolute(path) || path.split("/").includes("..") || !isOwn(scratch)) return false;
  if (!mayBeLink && isPrivatePath(path, { worktree: scratch })) return false;
  const inside = relative(scratch, resolve(path));
  if (inside === "" || inside.startsWith("..") || isAbsolute(inside)) return false;
  let at = scratch;
  const parts = inside.split(sep);
  for (const [i, part] of parts.entries()) {
    at = join(at, part);
    try {
      const found = lstatSync(at);
      const isLast = i === parts.length - 1;
      if (found.isSymbolicLink()) return isLast && mayBeLink && !path.endsWith("/");
      if (isLast && !mayBeLink && !found.isDirectory() && (!found.isFile() || found.nlink > 1)) return false;
    } catch (error) {
      return (error as NodeJS.ErrnoException).code === "ENOENT";
    }
  }
  return true;
}

export interface ScratchLine {
  /** The line, as long as before, without what it surely writes or deletes in the folder. */
  rest: string;
  /** The same with its outputs: what it writes to a file may run later, so none of its words is only text. */
  told: string;
  /** It may copy something from outside the project into the folder, which is for the judge. */
  bringsIn: boolean;
  /** Where its output goes, all of it in the folder. */
  outputs: string[];
}

const target = /[ \t]*(?:"([^"$`\\\n]+)"|'([^'\n]+)'|([\w./+,:@%-]+))(?=$|[\s;|&])/y;
const nowhere = "/dev/null";

/** `cat > file <<'EOF' … EOF` and nothing behind it. What stands in a quoted one is only written. */
const heredoc = /^([^\n]*?)<<-?[ \t]*'(\w+)'([^\n]*)\n([\s\S]*\n)?[ \t]*\2\s*$/;

interface Place {
  path: string;
  at: number;
}

/** Undefined when an output goes anywhere else, or the line holds what Nod does not read. */
function withoutOutputs(line: string, scratch: string): { rest: string; outputs: Place[] } | undefined {
  const [, before, tag, behind, text = ""] = heredoc.exec(line) ?? [];
  if (tag !== undefined) {
    if (text.split("\n").some((each) => each.trim() === tag)) return undefined;
    const found = withoutOutputs(`${before} ${behind}`, scratch);
    return found && plainParts(found.rest, "/x")?.length === 1 ? { ...found, rest: line } : undefined;
  }
  const outputs: Place[] = [];
  let rest = line;
  let quote = "";
  for (let i = 0; i < line.length; i++) {
    const c = line[i]!;
    if (c === "\\" && quote !== "'") i += 1;
    else if (quote) quote = c === quote ? "" : quote;
    else if (c === "'" || c === '"') quote = c;
    else if (c === ">") {
      let from = i + 1;
      if (line[from] === ">") from += 1;
      const other = /[12](?=$|[\s;|&])/y;
      other.lastIndex = from + 1;
      if (line[from] === "&" && other.test(line)) {
        i = from + 1;
        continue;
      }
      target.lastIndex = from;
      const found = target.exec(line);
      const path = found?.[1] ?? found?.[2] ?? found?.[3];
      if (path === undefined) return undefined;
      const end = target.lastIndex;
      if (path !== nowhere) {
        if (!isInScratch(scratch, path) || path.endsWith("/")) return undefined;
        outputs.push({ path, at: i });
        rest = rest.slice(0, from) + ` ${nowhere}`.padEnd(end - from) + rest.slice(end);
      }
      i = end - 1;
    }
  }
  return quote ? undefined : { rest, outputs };
}

/** Whether all that these parts name, and what it is a link to, lies in the worktree or in the folder. */
function namesOnlyOurs(parts: Part[], scratch: string, context: ReadContext): boolean {
  const at = context.cwd ?? context.worktree;
  const roots = [context.worktree, scratch].map(realOf);
  const isOurs = (text: string) => {
    if (text === nowhere) return true;
    const path = realOf(resolve(at, text));
    return roots.some((root) => path === root || path.startsWith(root + sep));
  };
  return parts.every(({ words }) =>
    words.slice(1).every(({ text, isOpen }) => {
      if (text.startsWith("-")) return !text.includes("/") || isOurs(text.slice(text.indexOf("/")));
      return isOpen ? (expandWildcards(resolve(at, text))?.every(isOurs) ?? false) : isOurs(text);
    }),
  );
}

/** What a program that writes changes, when all of it lies in the folder. */
function changesOnlyScratch(words: Word[], scratch: string, context: ReadContext): boolean {
  const [program, ...args] = words;
  const flags = args.filter(({ text }) => text.startsWith("-"));
  const files = args.filter(({ text }) => !text.startsWith("-"));
  if (!installed(program!.text, { ...context, home: context.home ?? homedir() }) || files.length === 0) return false;
  const only = (allowed: RegExp) => flags.every(({ text }) => allowed.test(text));
  const isIn = ({ text, isOpen }: Word) => !isOpen && isInScratch(scratch, text);
  switch (program!.text.replace(/^(\/usr)?\/bin\//, "")) {
    case "rm":
      return only(/^-[rRfdv]+$/) && files.every(({ text, isOpen }) => {
        if (text.endsWith("/") && isOpen) return false;
        const found = isOpen ? expandWildcards(text) : [text];
        return isAbsolute(text) && found !== undefined && found.every((path) => isInScratch(scratch, path, true));
      });
    case "rmdir":
      return only(/^-v$/) && files.every(isIn);
    case "mkdir":
      return only(/^-[pv]+$/) && files.every(isIn);
    case "touch":
      return flags.length === 0 && files.every(isIn);
    case "tee":
      return only(/^-a$/) && files.every(isIn);
    case "cp":
    case "mv": {
      const isMove = program!.text.endsWith("mv");
      const to = files.at(-1)!;
      const from = files.slice(0, -1);
      return (
        only(/^-[fnpv]+$/) && from.length > 0 && isIn(to) &&
        from.every((word) => {
          const path = resolve(context.cwd ?? context.worktree, word.text);
          return !word.isOpen && isInScratch(scratch, join(to.text, basename(path))) && (isMove ? isIn(word) : !context.isAstray && !word.text.includes("..") && !isPrivatePath(path, context));
        })
      );
    }
    default:
      return false;
  }
}

/** Takes out of a line what it does in the chat's own folder and nowhere else. Undefined when it does nothing there, or Nod is not sure. */
export function withoutScratch(line: string, context: ReadContext): ScratchLine | undefined {
  const { scratch } = context;
  if (!scratch || context.isChanged || !line.includes(scratch)) return undefined;
  const written = withoutOutputs(line, scratch);
  if (!written) return undefined;
  let { rest } = written;
  let told = line;
  const home = context.home ?? homedir();
  const parts = plainParts(rest, home);
  if (!parts && rest !== line) return undefined;
  const changed: Part[] = [];
  // After a `cd` a name without its folder is another file.
  const stays = !parts?.some(({ words }) => words[0]!.text === "cd");
  for (const part of parts ?? []) if (changesOnlyScratch(part.words, scratch, { ...context, isAstray: context.isAstray || !stays })) changed.push(part);
  const isTee = ({ words }: Part) => /(^|\/)tee$/.test(words[0]!.text);
  const tees = changed.filter(isTee).flatMap(({ words }) => words.slice(1).filter(({ text }) => !text.startsWith("-")).map(({ text, start }) => ({ path: text, at: start })));
  const reads = readsOf(parts ?? [], { ...context, home });
  const unknown = (parts ?? []).findIndex((part, i) => !changed.includes(part) && reads[i] === undefined);
  if (parts && unknown >= 0) {
    // It may make a link in the folder, and what the line does there after it or beside it was looked at before.
    if (!changed.every(isTee)) return undefined;
    const behind = parts.slice(unknown + 1).find(({ after }) => after !== "|")?.words[0]!.start ?? Infinity;
    const unknownBefore = (at: number) => parts.filter((part, i) => part.words[0]!.start < at && !changed.includes(part) && reads[i] === undefined).flatMap(({ words }) => words.map(({ text }) => text));
    const wayTo = (path: string): string[] => (path.length <= scratch.length ? [path] : [path, ...wayTo(dirname(path))]);
    const mayMove = ({ path, at }: Place) => at >= behind || !existsSync(dirname(path)) || unknownBefore(at).some((text) => wayTo(path).some((each) => names(text, each, scratch)));
    if ([...written.outputs, ...tees].some(mayMove)) return undefined;
  }
  // What is moved may hold a link, and what the line then writes there was looked at before.
  const isMoved = changed.some(({ words }) => /(^|\/)mv$/.test(words[0]!.text));
  if (isMoved && (changed.length > 1 || written.outputs.length > 0)) return undefined;
  for (const { words } of changed) {
    const { start } = words[0]!;
    const { end } = words.at(-1)!;
    const without = (text: string) => text.slice(0, start) + "true".padEnd(end - start) + text.slice(end);
    rest = without(rest);
    if (!isTee({ words })) told = without(told);
  }
  const outputs = [...written.outputs, ...tees].map(({ path }) => path);
  const isCopy = ({ words }: Part) => /(^|\/)cp$/.test(words[0]!.text);
  const copying = (parts ?? []).filter((part) => isCopy(part) || (outputs.length > 0 && !changed.includes(part)));
  return changed.length === 0 && outputs.length === 0 ? undefined : { rest, told, outputs, bringsIn: !namesOnlyOurs(copying, scratch, context) };
}

const passesOn = new Set("true cat head tail grep egrep fgrep ls wc du df ps pgrep uniq sort diff cmp git find".split(" "));

/** Whether all that a line prints comes from files and lists. What it could make up may be a program, and that is for the judge to read. */
export function onlyPassesOn(rest: string, home = homedir()): boolean {
  const parts = plainParts(rest, home);
  return parts !== undefined && parts.every(({ words }) => passesOn.has(basename(words[0]!.text)) && !words.some(({ text }) => /^--?(pretty|format|printf|label|line-format|old|new|unchanged|separator|group-separator)/.test(text)));
}

const starts = /^(?:.*\/)?(sh|bash|zsh|dash|ksh|fish|python[\d.]*|node|bun|deno|ruby|perl|php|swift|osascript|source|\.|make|env|xargs|nohup|time|exec|awk|sed)$/;
const isData = /^\.(log|txt|json|jsonl|csv|tsv|md|out|diff|patch|xml|html|ya?ml|png|jpe?g)$/i;
export const mostScript = 20_000;

/**
 * What the line itself may do to a program before it runs: nothing, perhaps something, it writes
 * the text that stands in the line, or it writes one that Nod cannot see.
 */
export type Change = "none" | "mayChange" | "written" | "unseen";
const changes: Change[] = ["none", "mayChange", "written", "unseen"];

export interface ScratchProgram {
  path: string;
  /** What stands in it before the line runs. Undefined when that is too long, or there is no such file. */
  text: string | undefined;
  change: Change;
}

const inFull = (text: string, scratch: string) => text.replace(/\$TMPDIR\b|\$\{TMPDIR\}/g, scratch);

/** The Mac's disk takes names in other capitals, or with accents written another way, for the same. */
const fold = (text: string) => text.normalize("NFC").toLowerCase();
const isAbout = (text: string, scratch: string) => fold(text).includes(fold(basename(scratch)));

/** Whether a word may mean this file, by its name or a wildcard in the folder. Quoted code is looked through too. */
function names(text: string, path: string, scratch: string): boolean {
  const full = inFull(text, scratch);
  const wanted = fold(basename(path));
  return [...looseWords(full), ...full.split(/[\s'"`(){}[\],;|&<>]+/)].some((word) => fold(basename(word.replace(/^[\w-]+=/, ""))) === wanted || (/[*?[{$]/.test(word) && isAbout(word, scratch)));
}

const loops = /\b(for|while|until|function)\b|\(\s*\)/;
const variable = /\$(?!(?:TMPDIR|HOME)\b|\{(?:TMPDIR|HOME)\})\{?([\w@*]+)/g;
const onlyLooks = new Set("echo printf test [ [[ cat head tail grep ls wc diff cmp stat file chmod mkdir cd".split(" "));

/** Whether a line runs something named by a variable, and which one it may have written through a variable before. */
function runByVariable(line: string): { isRun: boolean; written?: string } {
  const words = placedWords(line);
  const uses = words.flatMap(({ text, start }, i) => {
    const ahead = line.slice(0, start).replace(/[ \t]+$/, "");
    const from = Math.max(0, ...[...ahead.matchAll(/&&|[;|\n({`]|\b(?:do|then|else)\b/g)].map((each) => each.index + each[0].length));
    const mine = words.slice(0, i).filter((each) => each.start >= from && !/^\w+=/.test(each.text));
    const before = mine.findLast((each) => !each.text.startsWith("-"));
    const isAssigned = /^\w+=/.test(text);
    const isOutput = />[|&]?$/.test(ahead);
    const kind = isOutput ? "written" : isAssigned || (before && onlyLooks.has(basename(mine[0]!.text))) ? "read" : !before || starts.test(before.text) ? "run" : "written";
    return [...text.matchAll(variable)].map(([, name]) => ({ name: name!, kind, start, from, isAssigned }));
  });
  const isPassedOn = uses.some(({ isAssigned }) => isAssigned);
  const runs = uses.filter(({ kind }) => kind === "run");
  const found = runs.find((run) => uses.some(({ name, kind, from, start }) => kind === "written" && from !== run.from && (name === run.name || isPassedOn) && (start < run.start || loops.test(line))));
  return { isRun: runs.length > 0, written: found?.name };
}

const blank = (text: string) => text.replace(/[^\n]/g, " ");
/** Quoted heredocs, with a space for every sign: what stands in them is only passed on. */
const withoutHeredocs = (text: string) =>
  text.replace(/<<-?[ \t]*'(\w+)'([^\n]*)\n(?:[\s\S]*?\n)??[ \t]*\1[ \t]*(?=\n)/g, (all, tag: string, behind: string) => {
    const from = all.indexOf(`'${tag}'`) + tag.length + 2;
    return " ".repeat(from) + behind + " ".repeat(all.length - from - behind.length);
  });

const interpreters = /^(?:.*\/)?(sh|bash|zsh|dash|ksh|python[\d.]*|node|bun|deno|ruby|perl)$/;
const leavesText = new Set(["mkdir", "chmod", "tee"]);
const makesUp = new Set(["echo", "printf"]);

function changeBefore(path: string, line: string, start: number, end: number, context: ReadContext & { scratch: string }): Change {
  const { scratch } = context;
  const home = context.home ?? homedir();
  const isNamedIn = (text: string) => names(text, path, scratch);
  const comesBack = /(^|[^&>])&(?![&>\d])/.test(line) || loops.test(line) || runByVariable(line).isRun;
  const behind = line.slice(end);
  if (isNamedIn(comesBack ? behind : behind.split(/&&|\|\||[;\n]/)[0]!)) return "unseen";
  const before = line.slice(0, start);
  if (!/[;&|\n(){}`>]/.test(before)) return "none";

  const writes: Place[] = [];
  const appends = new Set<Place>();
  const quiet = withoutHeredocs(inFull(before, scratch));
  const plain = quiet.replace(/(?:\b[12]|&)?(>>?)[ \t]*(?:"([^"$`\\\n]+)"|'([^'\n]+)'|([\w./+,:@%-]+))(?=$|[\s;|&])/g, (all, sign: string, a?: string, b?: string, c?: string, at?: number) => {
    const place = { path: (a ?? b ?? c)!, at: at! };
    if (place.path !== nowhere) writes.push(place);
    if (sign === ">>") appends.add(place);
    return blank(all);
  });
  const parts = context.isChanged ? undefined : plainParts(`${plain}x`, home);
  if (!parts) return isNamedIn(before) || isAbout(plain, scratch) ? "unseen" : "mayChange";

  const earlier = parts.slice(0, -1);
  const reads = readsOf(parts, { ...context, home });
  const nameOf = ({ words }: Part) => basename(words[0]!.text);
  const isTee = (part: Part) => nameOf(part) === "tee";
  const isKnown = (part: Part, i: number) => reads[i] !== undefined || part.words[0]!.text === "cd" || (leavesText.has(nameOf(part)) && installed(part.words[0]!.text, { ...context, home }));
  const runsIt = ({ words }: Part) => {
    const at = interpreters.test(words[0]!.text) ? words.findIndex(({ text }, i) => i > 0 && !text.startsWith("-")) : 0;
    return words[at]?.text === path;
  };
  const unknown = earlier.filter((part, i) => !isKnown(part, i));
  const others = unknown.filter((part) => !runsIt(part));
  if (others.some(({ words }) => words.some(({ text }) => isAbout(text, scratch)))) return "unseen";
  if (unknown.length > 0 && isNamedIn(others.length > 0 ? before : writes.map((each) => each.path).join(" "))) return "unseen";

  for (const part of earlier.filter(isTee)) for (const { text, start } of part.words.slice(1)) if (!text.startsWith("-")) writes.push({ path: text, at: start });
  const isAdding = (each: Place) => appends.has(each) || earlier.some((part) => isTee(part) && part.words.some(({ start }) => start === each.at) && part.words.some(({ text }) => text.startsWith("-")));
  const hits = writes.filter((each) => isNamedIn(each.path));
  const standsInLine = ({ at }: Place) => {
    const last = earlier.findLastIndex(({ words }) => words[0]!.start <= at);
    let first = last;
    while (first > 0 && parts[first]!.after === "|") first -= 1;
    return earlier.slice(Math.max(first, 0), last + 1).every((part) => makesUp.has(nameOf(part)) || isTee(part) || (nameOf(part) === "cat" && part.words.length === 1));
  };
  if (!hits.every(standsInLine)) return "unseen";
  if (hits.length > 0) return hits.some(isAdding) && existsSync(path) ? "mayChange" : "written";
  return unknown.length > 0 || !writes.every((each) => each.path.startsWith("/") && isInScratch(scratch, each.path)) ? "mayChange" : "none";
}

/** The files of the folder that a line may run. */
export function scratchPrograms(line: string, context: ReadContext): ScratchProgram[] {
  const { scratch } = context;
  if (!scratch) return [];
  const words = placedWords(line).map((word) => ({ ...word, text: inFull(word.text, scratch) }));
  const folders = [context.cwd ?? context.worktree, ...(context.isAstray || context.isChanged ? [scratch] : [])];
  for (const [i, { text }] of words.entries()) if (["cd", "pushd"].includes(words[i - 1]?.text ?? "")) folders.push(resolve(folders.at(-1)!, text));
  const starter = words.some(({ text }) => starts.test(text));
  const found = new Map<string, ScratchProgram>();
  const byVariable = runByVariable(line);
  if (byVariable.written !== undefined && isAbout(inFull(line, scratch), scratch)) found.set("$", { path: `$${byVariable.written}`, text: undefined, change: "unseen" });
  for (const [i, { text: word, start, end }] of words.entries()) {
    const ahead = line.slice(0, start).replace(/[ \t]+$/, "");
    if (ahead.endsWith(">")) continue;
    const before = words.slice(0, i).findLast(({ text }) => !text.startsWith("-"))?.text;
    const isFirst = before === undefined || /(^|[;&|(`{\n]|\b(do|then|else)|!)$/.test(ahead);
    const isStarted = isFirst || starts.test(before);
    const isAssigned = /^\w+=/.test(word);
    for (const folder of folders) {
      const said = resolve(folder, word.replace(/^[\w-]+=/, ""));
      const inside = said.toLowerCase().indexOf(`/${basename(scratch).toLowerCase()}/`);
      if (inside < 0) continue;
      const path = scratch + said.slice(inside + basename(scratch).length + 1);
      let text: string | undefined;
      let isThere = false;
      try {
        const about = statSync(path);
        if (!about.isFile()) continue;
        if (!isStarted && (isData.test(extname(path)) || (!starter && !(about.mode & 0o111)))) continue;
        isThere = true;
        text = about.size > mostScript ? undefined : readFileSync(path, "utf8");
      } catch {}
      let change = changeBefore(path, line, start, end, { ...context, scratch });
      // The shell looks for a first word without a folder in the PATH.
      if (!isThere && (!isStarted || isAssigned || change === "none" || (isFirst && !word.includes("/")))) continue;
      if (!isThere && change === "mayChange") change = "unseen";
      if (!byVariable.isRun && (!isStarted || isAssigned) && change === "unseen") change = "mayChange";
      if (byVariable.isRun && change === "none") change = "mayChange";
      const known = found.get(path);
      if (!known || changes.indexOf(change) > changes.indexOf(known.change)) found.set(path, { path, text, change });
    }
  }
  return [...found.values()];
}
