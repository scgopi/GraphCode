import { chmodSync, existsSync, lstatSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, statSync, writeFileSync } from "node:fs";
import { homedir, tmpdir } from "node:os";
import { basename, extname, isAbsolute, join, relative, resolve, sep } from "node:path";
import { expandWildcards, isPrivatePath, looseWords } from "./privatePlaces";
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
  /** Where its output goes, all of it in the folder. */
  outputs: string[];
}

const target = /[ \t]*(?:"([^"$`\\\n]+)"|'([^'\n]+)'|([\w./+,:@%-]+))(?=$|[\s;|&])/y;
const nowhere = "/dev/null";

/** `cat > file <<'EOF' … EOF` and nothing behind it. What stands in a quoted one is only written. */
const heredoc = /^([^\n]*?)<<-?[ \t]*'(\w+)'([^\n]*)\n([\s\S]*\n)?[ \t]*\2\s*$/;

/** Undefined when an output goes anywhere else, or the line holds what Nod does not read. */
function withoutOutputs(line: string, scratch: string): { rest: string; outputs: string[]; last: number } | undefined {
  const [, before, tag, behind, text = ""] = heredoc.exec(line) ?? [];
  if (tag !== undefined) {
    if (text.split("\n").some((each) => each.trim() === tag)) return undefined;
    const found = withoutOutputs(`${before} ${behind}`, scratch);
    return found && plainParts(found.rest, "/x")?.length === 1 ? { ...found, rest: line } : undefined;
  }
  const outputs: string[] = [];
  let last = -1;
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
        outputs.push(path);
        last = i;
        rest = rest.slice(0, from) + ` ${nowhere}`.padEnd(end - from) + rest.slice(end);
      }
      i = end - 1;
    }
  }
  return quote ? undefined : { rest, outputs, last };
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
  const reads = readsOf(parts ?? [], { ...context, home });
  const unknown = (parts ?? []).findIndex((part, i) => !changed.includes(part) && reads[i] === undefined);
  if (parts && unknown >= 0) {
    // It may make a link in the folder, and what the line does there afterwards was looked at before.
    const behind = parts.slice(unknown + 1).find(({ after }) => after !== "|");
    const places = [written.last, ...changed.map(({ words }) => words[0]!.start)];
    if (!changed.every(isTee) || (behind && places.some((at) => at >= behind.words[0]!.start))) return undefined;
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
  const tees = changed.filter(isTee).flatMap(({ words }) => words.slice(1).filter(({ text }) => !text.startsWith("-")).map(({ text }) => text));
  const outputs = [...written.outputs, ...tees];
  return changed.length === 0 && outputs.length === 0 ? undefined : { rest, told, outputs };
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

/** The files of the folder that a line may run, with their text. */
export function scratchPrograms(line: string, context: ReadContext): { path: string; text: string | undefined }[] {
  const { scratch } = context;
  if (!scratch) return [];
  const words = looseWords(line).map((word) => word.replace(/\$TMPDIR\b|\$\{TMPDIR\}/g, scratch));
  const folders = [context.cwd ?? context.worktree, ...(context.isAstray || context.isChanged ? [scratch] : [])];
  for (const [i, word] of words.entries()) if (words[i - 1] === "cd" || words[i - 1] === "pushd") folders.push(resolve(folders.at(-1)!, word));
  const starter = words.some((word) => starts.test(word));
  const found = new Map<string, string | undefined>();
  for (const [i, word] of words.entries()) {
    const before = words.slice(0, i).findLast((each) => !each.startsWith("-"));
    for (const folder of folders) {
      const path = resolve(folder, word.replace(/^[\w-]+=/, ""));
      if (found.has(path) || (path !== scratch && !path.startsWith(scratch + sep))) continue;
      try {
        const { mode, size } = statSync(path);
        if (!statSync(path).isFile()) continue;
        const isStarted = before === undefined || starts.test(before);
        if (!isStarted && (isData.test(extname(path)) || (!starter && !(mode & 0o111)))) continue;
        found.set(path, size > mostScript ? undefined : readFileSync(path, "utf8"));
      } catch {}
    }
  }
  return [...found].map(([path, text]) => ({ path, text }));
}
