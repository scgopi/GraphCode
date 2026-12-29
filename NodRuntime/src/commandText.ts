import { homedir } from "node:os";
import { relative, resolve, sep } from "node:path";
import { realOf } from "./privatePlaces";
import { builtins, installed, readsOf, type ReadContext } from "./routineReads";
import { plainParts, type Part, type Word } from "./shellLine";
import { textWords } from "./textWords";

/** A command line without what it only says. Both have the length of the line, so a place in one is the same place in it. */
export interface Quiet {
  /** Without patterns, messages and filters. What is left may name a file. */
  places: string;
  /** Also without the words given to a program that starts none of them. What is left may run. */
  programs: string;
  /** The same, by pipeline, as the programs get their words: with quotes and backslashes gone. */
  pipelines: { text: string; start: number; end: number }[];
}

/** What a shell does itself, and that can make a name mean something else in the rest of the line. */
const ownWords = new Set(
  "alias autoload bind bindkey builtin command compdef coproc declare disable emulate enable eval exec export fc float function functions getopts hash history integer let local mapfile noglob popd print pushd r read readarray readonly rehash return sched set setopt shift shopt source . trap typeset unalias unfunction unhash unset unsetopt vared zcompile zle zmodload zstyle nocorrect time chdir".split(" "),
);
/** Programs that start nothing they are given, though they write, and their options that name no other place. */
const writers: Record<string, RegExp> = { mkdir: /^-[pv]+$/, touch: /^-[acm]+$/, cp: /^-[aRrpfnv]+$/, mv: /^-[fnv]+$/, ln: /^-[sfnv]+$/, chmod: /^-[Rv]+$/ };
/** What may run words that it reads from a file, a list or a history. */
const startsWords = /(^|[\s/=!'"])((ba|z|da|k|fi|c|tc|a|mk|pw)?sh|[gmn]?awk|xargs|parallel|env|eval|exec|python[\d.]*|perl|ruby|node|deno|bun|php|lua|tclsh|osascript|swift|busybox|vim?|ed|ex|expect|gdb|lldb|m4|Rscript|uvx?|go|p?npx|bunx|screen|tmux|script|at|batch|crontab)(?=$|[\s'";])/;

/**
 * `git commit -m "$(cat <<'EOF' …)"`: a quoted heredoc is text. Old versions of bash read quotes
 * and brackets in it, so one with any of them is left as it is.
 */
const heredocWord = /"\$\(cat <<-?'(\w+)'\n([^'"()`$\\]*?)\n\1\n\)"/g;
const standIn = "'nod-heredoc";

/** A sign of the same length that no rule and no path means. */
const blank = (length: number) => (length < 2 ? "_" : `''${" ".repeat(length - 2)}`);

/**
 * Takes out of a line what is surely only text. A line that Nod cannot take apart for sure comes
 * back whole, and so does every part whose output goes to a program Nod does not know: it may
 * run what it reads.
 */
export function withoutText(line: string, context: ReadContext): Quiet {
  const whole: Quiet = { places: line, programs: line, pipelines: [] };
  const home = context.home ?? homedir();
  const at = { ...context, home };
  if (context.isChanged) return whole;
  const simple = line.replace(heredocWord, (found, tag: string, text: string) =>
    // Behind the first line that is the tag, the shell reads commands again.
    text.split("\n").some((each) => each.trim() === tag) ? found : standIn.padEnd(found.length - 1) + "'",
  );
  const parts = plainParts(simple, home, true);
  if (!parts || parts.some((part) => changesNames(part))) return whole;

  const reads = readsOf(parts, at);
  const hasMoved = context.isAstray || parts.some(({ words }) => words[0]!.text === "cd");
  const known = parts.map(({ words }, i): { text: Set<Word>; still: Set<Word>; startsNothing: boolean } | undefined => {
    const [program, ...args] = words;
    const name = program!.text.slice(program!.text.lastIndexOf("/") + 1);
    if (reads[i] === undefined && !builtins.has(program!.text) && !installed(program!.text, at)) return undefined;
    const text = textWords(words) ?? new Set<Word>();
    if (reads[i] !== undefined) return { text, still: new Set(args), startsNothing: true };
    if (name === "awk") return isPlainAwk(args) ? { text, still: new Set(args), startsNothing: true } : undefined;
    if (name === "curl") return { text, still: new Set(args.filter((word) => /^https?:\/\//.test(word.text))), startsNothing: false };
    if (Object.hasOwn(writers, name)) {
      const files = args.filter((word) => !word.text.startsWith("-"));
      return hasMoved || !args.every((word) => files.includes(word) || writers[name]!.test(word.text)) || !files.every((word) => isOrdinary(word, at)) ? undefined : { text, still: new Set(files), startsNothing: false };
    }
    return textWords(words) ? { text, still: text, startsNothing: true } : undefined;
  });

  const isFedOn = (i: number): boolean => parts[i + 1]?.after === "|" && (!known[i + 1]?.startsNothing || isFedOn(i + 1));
  // A commit, a file's name or a comment stays, and another part of the line can read it back.
  const keeps = parts.some((_, i) => known[i] && reads[i] === undefined);
  if (keeps && parts.some(({ words }, i) => (parts[i + 1]?.after === "|" && isFedOn(i)) || (!known[i] && (words.some(({ text }) => startsWords.test(text)) || isGitRunner(words))))) return whole;
  const texts = new Set<Word>();
  const stills = new Set<Word>();
  known.forEach((part, i) => {
    if (!part || isFedOn(i)) return;
    for (const word of part.text) texts.add(word);
    for (const word of part.still) stills.add(word);
  });
  const heredocs = parts.flatMap(({ words }) => words).filter((word) => word.text.includes(standIn.slice(1)));
  if (heredocs.some((word) => !texts.has(word))) return whole;

  const without = (words: Set<Word>) => [...words].reduce((text, { start, end }) => text.slice(0, start) + blank(end - start) + text.slice(end), simple);
  const pipelines: Quiet["pipelines"] = [];
  for (const { words, after } of parts) {
    const text = words.map((word) => (stills.has(word) ? "''" : word.text)).join(" ");
    const last = pipelines.at(-1);
    if (after === "|" && last) {
      last.text += ` | ${text}`;
      last.end = words.at(-1)!.end;
    } else pipelines.push({ text, start: words[0]!.start, end: words.at(-1)!.end });
  }
  return { places: without(texts), programs: without(new Set([...texts, ...stills])), pipelines };
}

/** `git rebase --exec` and `git bisect run`. */
const isGitRunner = (words: Word[]) => words.some(({ text }) => /^(rebase|bisect)$/.test(text)) && words.some(({ text }) => /^(run|-\w*x.*|--exec.*)$/.test(text));

/** In the project (outside it the way there begins with `..`), and not where its settings and hooks are: what is written elsewhere may be a program others start. */
function isOrdinary({ text, isOpen }: Word, at: ReadContext): boolean {
  const root = realOf(at.worktree);
  const path = realOf(resolve(at.cwd ?? at.worktree, text));
  return !isOpen && !relative(root, path).split(sep).some((part) => part.startsWith("."));
}

const changesNames = ({ words: [program, first] }: Part) =>
  (ownWords.has(program!.text) && !(program!.text === "command" && /^-[vV]$/.test(first?.text ?? ""))) || (program!.text === "printf" && Boolean(first?.text.startsWith("-")));

/** Only the program itself, perhaps with `-F`: one that starts nothing, writes nothing and reads no environment. */
function isPlainAwk(args: Word[]): boolean {
  const rest = args[0]?.text === "-F" ? args.slice(2) : /^-F./.test(args[0]?.text ?? "") ? args.slice(1) : args;
  const [script, ...files] = rest;
  return script !== undefined && !script.isOpen && !script.text.startsWith("-") && !/system|getline|ENVIRON|PROCINFO|[|>@\\`]/.test(script.text) && !files.some((file) => /^(-|[*?[])/.test(file.text));
}

/** The part of a line around a place in it, short enough for one line of a card. */
export function shown(line: string, start: number, end: number): string {
  let from = start;
  let to = end;
  while (from > 0 && !/[;|&\n]/.test(line[from - 1]!)) from -= 1;
  while (to < line.length && !/[;|&\n]/.test(line[to]!)) to += 1;
  const part = line.slice(from, to).trim();
  if (part.length <= 80) return part.replace(/\s+/g, " ");
  const found = line.slice(start, end).replace(/\s+/g, " ").trim();
  return found.length > 80 ? `${found.slice(0, 79)}…` : found;
}
