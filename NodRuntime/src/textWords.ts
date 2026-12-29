import type { Word } from "./shellLine";

/** How a program reads its words, as far as Nod is sure of it. Any other option, and nothing in the line counts as text. */
interface Shape {
  /** Letters that stand alone. */
  flags?: string;
  /** Letters that take a value, attached or as the next word. */
  valued?: string;
  /** Long names that stand alone. */
  long?: string;
  /** Long names that take a value, after `=` or as the next word. */
  longValued?: string;
  /** Long names whose value some versions only take after `=`. */
  longAttached?: string;
  /** `-20`. */
  number?: boolean;
  /** Letters and long names whose value is only text: a pattern, a message, a filter. */
  text?: string;
  /** Which of the other words are text: the first, unless an option already gave what it stands for. */
  operands?: { are: "first" | "all"; unless?: string };
  /** What this kind of text must be, to do nothing by itself. */
  isFine?: (text: string, option?: string) => boolean;
}

/** A filter that reads the environment or another file is more than text. */
export const isPlainFilter = (filter: string) =>
  !/\benv\b|\$ENV|\$__|\binput_filename\b|\b(import|include|debug|stderr|input_line_number|getpath|halt_error|modulemeta|get_search_list)\b/.test(filter);

const lineOf = String.raw`(?:\d+|\$|\/[^\/\\\n[]*\/)`;
/** Prints, leaves out or replaces lines. GNU's `e` runs a line, `w` and `r` name files. */
const plainScript = new RegExp(String.raw`^(${lineOf}(,${lineOf})?[pd]|s(?<by>[\/|#,])(?:(?!\k<by>)[^\\\n[])*\k<by>(?:(?!\k<by>)[^\\\n[])*\k<by>[gp]*)$`);
export const isPlainScript = (script: string) => plainScript.test(script);

const grep: Shape = {
  flags: "abcEFGHhIiLlnopqrsUvwxyR",
  valued: "ABCmef",
  number: true,
  long: "recursive line-number ignore-case files-with-matches files-without-match count invert-match word-regexp line-regexp only-matching no-filename with-filename extended-regexp fixed-strings perl-regexp basic-regexp quiet silent no-messages text line-buffered color colour",
  longValued: "regexp file",
  longAttached: "color colour include exclude exclude-dir max-count after-context before-context context binary-files",
  text: "e regexp",
  operands: { are: "first", unless: "e f regexp file" },
};

const log: Shape = {
  flags: "pusRabwzmcgiEFP",
  valued: "nSGL",
  number: true,
  long: "oneline graph decorate no-decorate all branches tags remotes stat shortstat numstat name-only name-status summary patch no-patch raw cached staged merges no-merges first-parent follow reverse topo-order date-order abbrev-commit color no-color ignore-all-space ignore-space-change minimal no-renames full-index regexp-ignore-case extended-regexp fixed-strings perl-regexp all-match invert-grep pickaxe-all pickaxe-regex no-notes",
  longValued: "grep author committer since until before after",
  longAttached: "format pretty date abbrev max-count skip diff-filter unified word-diff",
  text: "S G grep author committer",
};

const git: Record<string, Shape> = {
  commit: {
    flags: "asvqneop",
    valued: "mFCc",
    long: "all amend no-edit no-verify signoff verbose quiet allow-empty allow-empty-message no-gpg-sign dry-run only include reset-author",
    longValued: "message file author date cleanup fixup squash reuse-message trailer",
    text: "m message",
  },
  tag: { flags: "asfd", valued: "mF", long: "annotate sign force delete", longValued: "message file", text: "m message" },
  grep: {
    flags: "niIwvhHEFGPlLcpWqr",
    valued: "eABC",
    long: "line-number ignore-case word-regexp files-with-matches name-only count cached untracked show-function heading break fixed-strings extended-regexp",
    longAttached: "max-count context threads",
    text: "e",
    operands: { are: "first", unless: "e f" },
  },
  log,
  show: log,
  diff: log,
  shortlog: log,
  "rev-list": log,
};

/** On GitHub a bot takes these for an order, and it may merge or delete. */
const ordersBot = /@\w|^[\s>*_`-]*(\/|!|(bors|homu|mergify|dependabot|renovate|jenkins|prow|r[+-])(?![\w-]))/im;

const gh: Shape = {
  flags: "dvi",
  valued: "asbtTlmrpLBHASRqjXF",
  long: "web log log-failed verbose exit-status comments draft fill fill-first fill-verbose paginate slurp include silent name-only patch required edit-last",
  longValued: "repo jq json title body template body-file limit state search author assignee label milestone base head reviewer project job attempt branch user event status commit method field raw-field header input hostname cache sort order language owner notes notes-file",
  text: "q b t S jq title body notes search",
  isFine: (text, option) => (/^(q|jq)$/.test(option ?? "") ? isPlainFilter(text) : !ordersBot.test(text)),
};
const ghCommands: Record<string, string> = {
  run: "view list",
  pr: "view list diff checks status create comment edit",
  issue: "view list status create comment edit",
  release: "view list create",
  repo: "view list",
  workflow: "view list",
  search: "code commits issues prs repos",
};

const shapes: Record<string, Shape> = {
  grep,
  egrep: grep,
  fgrep: grep,
  rg: {
    flags: "aciFHhIlnNoPqsSUvwx.0up",
    valued: "ABCefgmMtTErj",
    long: "hidden no-ignore no-ignore-vcs files-with-matches files-without-match count count-matches ignore-case smart-case case-sensitive fixed-strings word-regexp line-regexp line-number no-line-number no-heading heading invert-match only-matching multiline multiline-dotall pcre2 json stats trim vimgrep column text no-messages no-filename with-filename pretty no-config",
    longValued: "glob iglob type type-not max-count max-depth max-columns after-context before-context context color sort sortr replace regexp file",
    text: "e regexp",
    operands: { are: "first", unless: "e f regexp file" },
  },
  jq: {
    flags: "cCMnrRsSaje",
    long: "raw-output compact-output slurp null-input sort-keys tab exit-status raw-input join-output color-output monochrome-output",
    longValued: "indent",
    operands: { are: "first" },
    isFine: isPlainFilter,
  },
  sed: { flags: "nE", operands: { are: "first" }, isFine: isPlainScript },
};

/** Tests of `find` that only compare a name. */
const findNames = /^-(i?name|i?path|i?regex|wholename)$/;

/**
 * The words of a part that are surely nothing but text: not a program, not an option and no file
 * that is read. `words` begins with the program. Undefined when Nod is not sure.
 */
export function textWords(words: Word[]): Set<Word> | undefined {
  const name = words[0]!.text.slice(words[0]!.text.lastIndexOf("/") + 1);
  const closed = (some: Word[]) => new Set(some.filter((word) => !word.isOpen));
  let args = words.slice(1);
  // A wildcard may stand for a file that is named like an option.
  if (args.some((word) => word.isOpen && /^[*?[]/.test(word.text))) return undefined;
  switch (name) {
    case "echo":
      return closed(args);
    case "printf":
      return args[0]?.text.startsWith("-") ? undefined : closed(args);
    case "find":
      if (args.some((word) => /^-(exec|ok|delete|f(print|ls))/.test(word.text))) return undefined;
      return new Set(args.filter((_, i) => i > 0 && findNames.test(args[i - 1]!.text)));
    case "git": {
      while (args[0]?.text === "--no-pager" || (args[0]?.text === "-C" && args.length > 1)) args = args.slice(args[0].text === "-C" ? 2 : 1);
      const verb = args[0]?.text ?? "";
      if (Object.hasOwn(git, verb)) return shaped(args.slice(1), git[verb]!);
      if (verb === "stash" && args[1]?.text === "push") return shaped(args.slice(2), { flags: "uakpS", valued: "m", longValued: "message", long: "include-untracked keep-index", text: "m message" });
      return undefined;
    }
    case "gh": {
      const [noun = "", verb = ""] = args.map((word) => word.text);
      if (noun === "api") return shaped(args.slice(1), { ...gh, text: "q jq" });
      if (!Object.hasOwn(ghCommands, noun) || !ghCommands[noun]!.split(" ").includes(verb)) return undefined;
      return shaped(args.slice(2), noun === "search" ? { ...gh, operands: { are: "all" } } : gh);
    }
    default:
      return Object.hasOwn(shapes, name) ? shaped(args, shapes[name]!) : undefined;
  }
}

function shaped(args: Word[], shape: Shape): Set<Word> | undefined {
  const list = (names = "") => new Set(names.split(" ").filter(Boolean));
  const [long, longValued, longAttached, texts] = [list(shape.long), list(shape.longValued), list(shape.longAttached), list(shape.text)];
  const given = list(shape.operands?.unless);
  const found: Word[] = [];
  const operands: Word[] = [];
  let isGiven = false;
  for (let i = 0; i < args.length; i++) {
    const arg = args[i]!.text;
    if (arg === "--") {
      operands.push(...args.slice(i + 1));
      break;
    }
    if (arg === "-" || !arg.startsWith("-")) {
      operands.push(args[i]!);
      continue;
    }
    if (args[i]!.isOpen) return undefined;
    if (shape.number && /^-\d+$/.test(arg)) continue;
    let option: string | undefined;
    let value: string | undefined;
    if (arg.startsWith("--")) {
      [option, value] = arg.slice(2).split(/=(.*)/s) as [string, string | undefined];
      const takesValue = longValued.has(option);
      if (!takesValue && !(value === undefined ? long : longAttached).has(option)) return undefined;
      if (!takesValue) continue;
    } else {
      for (let j = 1; j < arg.length && option === undefined; j++) {
        if (shape.valued?.includes(arg[j]!)) {
          option = arg[j]!;
          value = arg.slice(j + 1) || undefined;
        } else if (!shape.flags?.includes(arg[j]!)) return undefined;
      }
      if (option === undefined) continue;
    }
    const holder = value === undefined ? args[++i] : args[i];
    if (!holder || holder.isOpen) return undefined;
    if (given.has(option)) {
      // Not every version reads options behind the first other word.
      if (operands.length > 0) return undefined;
      isGiven = true;
    }
    if (texts.has(option)) {
      if (shape.isFine?.(value ?? holder.text, option) === false) return undefined;
      found.push(holder);
    }
  }
  if (shape.operands && !isGiven) {
    const said = shape.operands.are === "all" ? operands : operands.slice(0, 1);
    if (said.some((word) => word.isOpen || shape.isFine?.(word.text) === false)) return undefined;
    found.push(...said);
  }
  return new Set(found);
}
