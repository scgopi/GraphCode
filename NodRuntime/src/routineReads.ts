import { accessSync, constants, existsSync, realpathSync, statSync } from "node:fs";
import { homedir, tmpdir } from "node:os";
import { dirname, isAbsolute, join, resolve, sep } from "node:path";
import { branchOf, hooksBehindCommit, isSameRepository, programsBehindGit, repositoryAt } from "./gitSettings";
import { expandWildcards, goesBack, holdsPrivatePlaces, isPrivatePath } from "./privatePlaces";
import { plainParts, type Part, type Word } from "./shellLine";
import { isPlainFilter, textWords } from "./textWords";

export interface ReadContext {
  worktree: string;
  projectPath?: string;
  /** Where the shell stands: the worktree, unless an engine says otherwise. */
  cwd?: string;
  /** A shell that goes on from the last command, which went somewhere Nod does not know. */
  isAstray?: boolean;
  /** A shell in which a name may stand for something else by now. */
  isChanged?: boolean;
  /** The worktrees this chat made by rule, each with its branch. Everyday work goes on in them, and new ones are added. */
  made?: Map<string, string>;
  env?: Record<string, string | undefined>;
  home?: string;
}

interface Place extends ReadContext {
  home: string;
  /** Where this part of the line runs. */
  cwd: string;
  /** Whether the everyday work counts as well, and not only reading. */
  mayWork?: boolean;
  /** The worktrees this line would make. */
  making?: [path: string, branch: string][];
}

/** What a part of a line does, in the words the log shows; undefined when no rule knows it. */
type Rule = (args: string[], at: Place) => string | undefined;

const files = "files and text";
const history = "git history";
const processes = "running programs, without their arguments";
const versions = "versions and signatures";
const machine = "facts about this computer";
const own = "GraphCode's own state";

// MARK: Options

interface Options {
  /** Letters that stand alone. */
  flags?: string;
  /** Letters that take a value. */
  valued?: string;
  long?: string;
  longValued?: string;
  /** `-20`. */
  number?: boolean;
}

/** What is left of `args` without its options, or undefined when one of them is not in the list. */
function rest(args: string[], options: Options): string[] | undefined {
  const { flags = "", valued = "", number = false } = options;
  const long = new Set(options.long?.split(" "));
  const longValued = new Set(options.longValued?.split(" "));
  const left: string[] = [];
  for (let i = 0; i < args.length; i++) {
    const arg = args[i]!;
    if (arg === "--") return [...left, ...args.slice(i + 1)];
    if (arg === "-" || !arg.startsWith("-")) {
      left.push(arg);
    } else if (arg.startsWith("--")) {
      const [name = "", value] = arg.slice(2).split(/=(.*)/s);
      if (longValued.has(name)) {
        if (value === undefined && ++i >= args.length) return undefined;
      } else if (!long.has(name)) return undefined;
    } else if (number && /^-\d+$/.test(arg)) continue;
    else {
      for (let j = 1; j < arg.length; j++) {
        if (valued.includes(arg[j]!)) {
          if (j === arg.length - 1 && ++i >= args.length) return undefined;
          break;
        }
        if (!flags.includes(arg[j]!)) return undefined;
      }
    }
  }
  return left;
}

const reads = (kind: string, options: Options, isFine: (left: string[], at: Place, args: string[]) => boolean = () => true): Rule =>
  (args, at) => {
    const left = rest(args, options);
    return left && isFine(left, at, args) ? kind : undefined;
  };

/** Exactly one of these lines of arguments. */
const only = (kind: string, ...lines: RegExp[]): Rule => (args) => (lines.some((line) => line.test(args.join(" "))) ? kind : undefined);

/** Reading a folder with all below it stops where that would read a private place. */
const searches = (folders: string[], at: Place) =>
  (folders.length > 0 ? folders : ["."]).every((folder) => !holdsPrivatePlaces(resolve(at.cwd, folder), at));

// MARK: Git

const logOptions: Options = {
  flags: "pusRabwzMCDtmcgiEFP",
  valued: "nSGLUlX",
  number: true,
  long:
    "oneline graph decorate no-decorate all branches tags remotes stat shortstat numstat name-only name-status summary patch no-patch raw cached staged merges no-merges first-parent follow reverse topo-order date-order author-date-order abbrev-commit no-abbrev-commit no-color color word-diff color-words ignore-all-space ignore-space-change ignore-blank-lines ignore-space-at-eol minimal patience histogram no-ext-diff no-textconv no-renames find-renames find-copies full-index binary check exit-code quiet left-right cherry-pick cherry-mark cherry boundary merge-base full-history simplify-merges ancestry-path regexp-ignore-case extended-regexp fixed-strings perl-regexp all-match invert-grep pickaxe-all pickaxe-regex dirstat compact-summary text no-prefix relative function-context walk-reflogs no-notes source count no-walk children parents cc",
  longValued:
    "max-count skip since after until before author committer grep format pretty date abbrev diff-filter unified stat-width word-diff-regex decorate-refs decorate-refs-exclude glob exclude inter-hunk-context diff-algorithm max-parents min-parents",
};

const gitReads: Record<string, Rule> = {
  log: reads(history, logOptions),
  show: reads(history, logOptions),
  diff: reads(history, logOptions),
  shortlog: reads(history, { ...logOptions, flags: logOptions.flags + "nse" }),
  "rev-list": reads(history, logOptions),
  "diff-tree": reads(history, { ...logOptions, flags: logOptions.flags + "r", long: logOptions.long + " no-commit-id root" }),
  status: reads(history, { flags: "sbuvz", long: "short branch porcelain long verbose untracked-files ignored show-stash ahead-behind no-ahead-behind renames no-renames", longValued: "" }, (_, __, args) => args.every((arg) => !/^-u./.test(arg) || /^-u(no|all|normal)$/.test(arg))),
  blame: reads(history, { flags: "wMCelspftbc", valued: "L", long: "porcelain line-porcelain show-email root", longValued: "since date abbrev ignore-rev" }),
  "rev-parse": reads(history, { flags: "q", long: "short verify abbrev-ref show-toplevel git-dir git-common-dir absolute-git-dir show-prefix is-inside-work-tree is-bare-repository symbolic-full-name all branches tags remotes quiet symbolic" }),
  "ls-files": reads(history, { flags: "cdmoiskuvtz", valued: "x", long: "cached deleted modified others ignored stage unmerged exclude-standard full-name error-unmatch directory", longValued: "exclude" }),
  "ls-tree": reads(history, { flags: "rdtlz", long: "name-only name-status full-name full-tree long" }),
  "cat-file": reads(history, { flags: "ptse" }),
  "merge-base": reads(history, { flags: "a", long: "is-ancestor all octopus fork-point" }),
  "name-rev": reads(history, { long: "name-only tags always" }),
  describe: reads(history, { long: "tags always dirty long all exact-match first-parent contains", longValued: "match exclude abbrev candidates" }),
  "show-ref": reads(history, { flags: "sdq", long: "heads tags head verify branches" }),
  "for-each-ref": reads(history, { long: "omit-empty", longValued: "sort format count contains merged no-merged points-at" }),
  "count-objects": reads(history, { flags: "vH" }),
  cherry: reads(history, { flags: "v" }),
  // `-O` opens what it finds in a program.
  grep: reads(history, { flags: "niIwvhHEFGPlLcpWqr", valued: "eABCm", long: "line-number ignore-case word-regexp files-with-matches name-only count cached untracked show-function heading break fixed-strings extended-regexp", longValued: "max-count context threads" }),
  branch: reads(history, { flags: "arv", long: "list show-current all remotes verbose no-color", longValued: "contains no-contains merged no-merged sort format points-at" }, (left, _, args) => left.length === 0 || args.includes("--list")),
  tag: reads(history, { flags: "ln", long: "list", longValued: "contains merged no-merged sort format points-at" }, (left, _, args) => left.length === 0 || args.some((arg) => arg === "-l" || arg === "--list")),
  worktree: only(history, /^list( --porcelain| -v)*$/),
  stash: only(history, /^list$/),
  reflog: only(history, /^(show )?(-n ?\d+ ?|-\d+ ?|--date=\w+ ?)*([\w./-]*[\w/])?$/),
};

/** Only the project's own repository, in any of its worktrees, and only while nothing in that one starts a program. */
function isHarmless(folder: string, at: Place): boolean {
  const root = repositoryAt(folder);
  if (root === undefined) return false;
  const own = [at.worktree, at.projectPath].map((each) => (each === undefined ? undefined : repositoryAt(each)));
  if (!own.some((each) => each !== undefined && (each === root || isSameRepository(each, root)))) return false;
  return programsBehindGit(root, at.env) === undefined;
}

/** In the chat's own worktree, or in one it made: in any other the person or another loop may be at work. A new worktree touches none. */
function isWorkplace(folder: string, verb: string, at: Place): boolean {
  const root = repositoryAt(folder);
  if (root === undefined) return false;
  const branch = at.made?.get(root);
  if (!(verb === "worktree" || root === repositoryAt(at.worktree) || (branch !== undefined && branch === branchOf(root)))) return false;
  const program = installed("git", at);
  return program !== undefined && hooksBehindCommit(root, program, at.env) === undefined;
}

/** Where a new folder would really lie, when that is in the project. */
function newInProject(path: string, at: Place): string | undefined {
  if (existsSync(path)) return undefined;
  let above = dirname(path);
  while (!existsSync(above)) above = dirname(above);
  const project = realOr(at.projectPath ?? at.worktree);
  const place = realOr(above) + path.slice(above.length);
  return isIn(project, place) && !place.slice(project.length + 1).split(sep).some((name) => name.startsWith(".")) ? place : undefined;
}

/** Saved in this repository only, and git can take it back. */
const gitWork: Record<string, Rule> = {
  // Files by their names: a folder or a pattern may hold what nobody meant to save.
  add: reads("files marked for a commit", { flags: "v", long: "verbose" }, (left, at) =>
    left.length > 0 && left.every((path) => !/^:|[*?[\\]/.test(path) && !statSync(resolve(at.cwd, path), { throwIfNoEntry: false })?.isDirectory()),
  ),
  // Without a message it opens an editor.
  commit: reads("a commit in this repository", { flags: "sqv", valued: "m", long: "signoff quiet verbose", longValued: "message" }, (left, _, args) =>
    left.length === 0 && args.some((arg) => /^(-[sqv]*m|--message(=|$))/.test(arg)),
  ),
  // A new folder in the project, on a new branch. Git refuses both when they are there already.
  worktree: ([verb, option, branch, path, from, ...more], at) => {
    const isPlain = verb === "add" && option === "-b" && branch && path && more.length === 0 && [branch, path, from ?? "HEAD"].every((word) => /^[\w/][\w./@-]*$/.test(word));
    const place = isPlain ? newInProject(resolve(at.cwd, path), at) : undefined;
    if (!place) return undefined;
    at.making?.push([place, branch!]);
    return "a new worktree in the project";
  },
};

const git: Rule = (args, at) => {
  let i = 0;
  let folder = at.cwd;
  for (; args[i]?.startsWith("-"); i++) {
    if (args[i] === "-C" && args[i + 1]) folder = resolve(folder, args[++i]!);
    else if (args[i] === "--version" && args.length === 1) return versions;
    else if (args[i] !== "--no-pager" && args[i] !== "--no-optional-locks") return undefined;
  }
  const verb = args[i] ?? "";
  const isWork = at.mayWork === true && Object.hasOwn(gitWork, verb) && !(verb === "worktree" && args[i + 1] === "list");
  if (!isWork && !Object.hasOwn(gitReads, verb)) return undefined;
  if (!isHarmless(folder, at) || (isWork && !isWorkplace(folder, verb, at))) return undefined;
  return (isWork ? gitWork : gitReads)[verb]!(args.slice(i + 1), { ...at, cwd: folder });
};

// MARK: The other programs

const findTests = new Set(
  "-name -iname -path -ipath -wholename -regex -iregex -type -size -mtime -mmin -ctime -cmin -atime -amin -newer -newermt -maxdepth -mindepth -user -group -perm -inum -links".split(" "),
);
const findWords = new Set("-print -print0 -ls -not ! -o -or -a -and ( ) -empty -prune -xdev -mount -depth -d -quit -true -false -E -P -s -x".split(" "));

const find: Rule = (args, at) => {
  const folders: string[] = [];
  for (let i = 0; i < args.length; i++) {
    const arg = args[i]!;
    if (findTests.has(arg)) i += 1;
    else if (!arg.startsWith("-") && arg !== "!" && arg !== "(" && arg !== ")") folders.push(arg);
    else if (!findWords.has(arg)) return undefined;
  }
  return searches(folders, at) ? files : undefined;
};

const grepOptions: Options = {
  // Without `-R` and `-S`: those go through links, to wherever they lead.
  flags: "abcEFGHhIiLlnopqrsUVvwxyZ",
  valued: "ABCmefd",
  number: true,
  long: "color colour recursive line-number ignore-case files-with-matches files-without-match count invert-match word-regexp line-regexp only-matching no-filename with-filename extended-regexp fixed-strings perl-regexp basic-regexp quiet silent no-messages null text line-buffered",
  longValued: "include exclude exclude-dir regexp file max-count after-context before-context context binary-files",
};

/** The first word is what to look for, unless an option already said it. */
const targets = (left: string[], args: string[]) =>
  args.some((arg) => /^(-[a-zA-Z]*[ef]|--(regexp|file)(=|$))/.test(arg)) ? left : left.slice(1);

const grep: Rule = reads(files, grepOptions, (left, at, args) =>
  !args.some((arg) => /^(-[a-zA-Z]*[rR]|--recursive$)/.test(arg)) || searches(targets(left, args), at),
);

const rg: Rule = reads(
  files,
  {
    flags: "aciFHhIlnNoPqsSUvVwx.0up",
    valued: "ABCefgjmMrtTdE",
    long: "hidden no-ignore no-ignore-vcs files files-with-matches files-without-match count count-matches ignore-case smart-case case-sensitive fixed-strings word-regexp line-regexp line-number no-line-number no-heading heading invert-match only-matching multiline multiline-dotall pcre2 json stats trim vimgrep column text null no-messages no-filename with-filename version type-list pretty sort-files no-config",
    longValued: "glob iglob type type-not max-count max-depth max-columns after-context before-context context color colors sort sortr replace regexp file threads encoding max-filesize ignore-file",
  },
  (left, at, args) => searches(args.includes("--files") ? left : targets(left, args), at),
);

const psColumns = new Set(
  "pid ppid pgid pgrp sess uid ruid gid user ruser group tty tt stat state start lstart stime etime etimes time cputime utime %cpu pcpu %mem pmem rss rssize vsz vsize pri nice ni nlwp wchan comm ucomm flags lim majflt minflt nswap inblk oublk wq cpu thcount".split(" "),
);

/** Only with the columns named: what `ps` shows by itself has the arguments in it, and those can hold a secret. */
const ps: Rule = (args) => {
  let hasColumns = false;
  for (let i = 0; i < args.length; i++) {
    const cluster = /^-([AaxrmdeX]*)([opU]?)(.*)$/.exec(args[i]!);
    if (!cluster) return undefined;
    const [, , option, attached] = cluster;
    if (!option) {
      if (attached || args[i] === "-") return undefined;
      continue;
    }
    const value = attached || args[++i];
    if (!value) return undefined;
    if (option === "o") {
      if (!value.split(",").every((column) => psColumns.has(column.replace(/=$/, "").toLowerCase()))) return undefined;
      hasColumns = true;
    } else if (!/^[\w,]+$/.test(value)) return undefined;
  }
  return hasColumns ? processes : undefined;
};

const pgrep: Rule = (args) => {
  const letters = args.filter((arg) => /^-/.test(arg)).join("").replaceAll("-", "");
  // `-f` with `-l` prints whole command lines.
  if (!/^[filnoqvx]*$/.test(letters) || (letters.includes("f") && letters.includes("l"))) return undefined;
  return args.filter((arg) => !arg.startsWith("-")).length === 1 ? processes : undefined;
};

const codesign: Rule = (args) => {
  let looks = false;
  const left: string[] = [];
  for (let i = 0; i < args.length; i++) {
    const arg = args[i]!;
    if (/^-(d+|dv+|v+)\d?$/.test(arg) || /^--(display|verify)$/.test(arg)) looks = true;
    else if (/^--(verbose|strict)(=[\w,]+)?$/.test(arg) || ["--deep", "--xml", "--no-strict", "--check-notarization", "-r-", "--ignore-resources"].includes(arg)) continue;
    // With a file name in place of the dash these two write that file.
    else if (["--entitlements", "--requirements", "-r"].includes(arg)) {
      if (!/^:?-$/.test(args[++i] ?? "")) return undefined;
    } else if (/^--(entitlements|requirements)=:?-$/.test(arg)) continue;
    else if (arg.startsWith("-")) return undefined;
    else left.push(arg);
  }
  return looks && left.length > 0 ? versions : undefined;
};

const spctl: Rule = (args) => {
  const left = rest(args, { flags: "av", valued: "t", long: "assess verbose raw status", longValued: "type context" });
  return left && args.some((arg) => arg === "--status" || arg === "--assess" || /^-v*a/.test(arg)) ? versions : undefined;
};

const plutil: Rule = (args) => {
  const [verb, ...others] = args;
  if (verb === "-p" || verb === "-lint") return others.length > 0 && others.every((arg) => !arg.startsWith("-") || arg === "-s") ? versions : undefined;
  if (verb !== "-extract" || others.length < 3) return undefined;
  const [, format, ...end] = others;
  // Without `-o -`, any format but `raw` is written over the file itself.
  const output = end.indexOf("-o");
  if (output >= 0) {
    if (end[output + 1] !== "-") return undefined;
    end.splice(output, 2);
  } else if (format !== "raw") return undefined;
  if (!/^(raw|xml1|json)$/.test(format!)) return undefined;
  return end.filter((arg) => arg !== "-n").length === 1 && !end.some((arg) => /^-(?!n$)/.test(arg)) ? versions : undefined;
};

const defaults: Rule = ([verb, file, ...keys]) =>
  verb === "read" && file && isAbsolute(file) && /\/Info(\.plist)?$/.test(file) && keys.length <= 1 && !keys[0]?.startsWith("-") ? versions : undefined;

const plistBuddy: Rule = (args) => {
  const left: string[] = [];
  for (let i = 0; i < args.length; i++) {
    if (args[i] === "-x") continue;
    if (args[i] === "-c") {
      if (!/^Print( :?[\w:.-]+)?$/.test(args[++i] ?? "")) return undefined;
    } else left.push(args[i]!);
  }
  return args.includes("-c") && left.length === 1 && left[0]!.endsWith(".plist") ? versions : undefined;
};

const mdls: Rule = (args) => {
  for (let i = 0; i < args.length; i++) {
    if (args[i] === "-name") i += 1;
    else if (args[i]!.startsWith("-") && args[i] !== "-raw") return undefined;
  }
  return versions;
};

const isName = (name: string) => /^[\w.+-]+$/.test(name) && !name.startsWith("-");
const names: Rule = (args) => (args.length > 0 && args.every(isName) ? versions : undefined);

const test: Rule = (args) => {
  const words = args.at(-1) === "]" ? args.slice(0, -1) : args;
  const isPlain = (word: string) => !/[[\]$`]/.test(word);
  if (!words.every(isPlain)) return undefined;
  if (words.length === 2) return /^-[edfhLrswxzn]$/.test(words[0]!) ? files : undefined;
  return words.length === 3 && /^(=|==|!=)$/.test(words[1]!) ? files : undefined;
};

const jq: Rule = reads(files, { flags: "cCMnrRsSaje", long: "raw-output compact-output slurp null-input sort-keys tab exit-status raw-input join-output color-output monochrome-output", longValued: "indent" }, ([filter]) =>
  filter !== undefined && isPlainFilter(filter),
);

const lines = String.raw`(\d+|\$)(,(\+?\d+|\$))?p`;
const sed: Rule = (args) =>
  args[0] === "-n" && new RegExp(`^${lines}(;${lines})*$`).test(args[1] ?? "") && args.slice(2).every((arg) => !arg.startsWith("-")) ? files : undefined;

/** Pull requests of this repository. Only named fields: other ways to print it start programs or see the sign-in. */
const gh: Rule = (args, at) =>
  !["GH_REPO", "GH_HOST"].some((name) => (at.env ?? process.env)[name]) &&
  /^pr (checks( \d+)?$|(view( \d+)?|list( --(limit \d+|state [a-z]+|head [\w./-]+|base [\w./-]+))*) --json [A-Za-z]+(,[A-Za-z]+)*$)/.test(args.join(" ")) && isHarmless(at.cwd, at) ? "pull requests" : undefined;

const graphcode: Rule = (args, at) => {
  const [noun = "", ...others] = args;
  if (args.length === 1 && ["--version", "version"].includes(noun)) return own;
  const isOwn = (path: string | undefined) => path !== undefined && isAbsolute(path) && at.projectPath !== undefined && resolve(at.projectPath) === resolve(path);
  if (noun === "status" || noun === "usage") return others.length === 1 && isOwn(others[0]) ? own : undefined;
  const [verb = "", path, ...options] = others;
  if (noun !== "mail" || !["inbox", "read", "list"].includes(verb) || !isOwn(path)) return undefined;
  return options.every((word) => !word.startsWith("-") || ["--headlines", "--full", "--mark", "--json", "--search"].includes(word)) ? own : undefined;
};

/** Without yarn, pnpm, cargo and the like: those run the version a project names, from its own files. */
const knownTools = new Set(
  "node npm bun deno python python3 pip pip3 ruby gem swift swiftc clang gcc make cmake git gh jq rg java javac brew claude codex copilot opencode agy zig swiftlint uv ffmpeg docker curl zsh bash sqlite3 openssl perl kubectl graphcode graphcode-nod xcodebuild".split(" "),
);

const programs: Record<string, Rule> = {
  ls: reads(files, { flags: "@ABCFGHILOPRSTUWabcdefghiklmnopqrstuvwxy1%", long: "all almost-all human-readable color recursive size full-time group-directories-first directory reverse inode", longValued: "time-style sort time" }, (left, at, args) => !args.some((arg) => /^(-\w*R|--recursive)/.test(arg)) || (!args.some((arg) => /^-\w*[LH]/.test(arg)) && searches(left, at))),
  cat: reads(files, { flags: "AbeEnstTuv" }),
  head: reads(files, { flags: "qvz", valued: "nc", number: true, long: "quiet verbose", longValued: "lines bytes" }),
  tail: reads(files, { flags: "fFqrvz", valued: "ncb", number: true, long: "quiet verbose follow", longValued: "lines bytes" }),
  wc: reads(files, { flags: "clmwL", long: "lines words bytes chars" }),
  stat: reads(files, { flags: "FLnqrsx", valued: "ftc", longValued: "format printf" }),
  file: reads(files, { flags: "bhiIkLNnprs", long: "brief mime mime-type mime-encoding dereference" }),
  du: reads(files, { flags: "acghHkLPmnrsx", valued: "dIB", long: "human-readable summarize total all apparent-size", longValued: "max-depth exclude" }),
  df: reads(files, { flags: "abcghHiIklmnPY", valued: "tT", long: "human-readable inodes" }),
  find,
  grep,
  egrep: grep,
  fgrep: grep,
  rg,
  sort: reads(files, { flags: "bcCdfghiMnRrsuVz", valued: "kt", long: "numeric-sort reverse unique human-numeric-sort version-sort ignore-case stable", longValued: "key field-separator" }),
  // The second file that `uniq` and `xxd` are given is one they write.
  uniq: reads(files, { flags: "cdiuD", valued: "fsw", long: "count repeated unique ignore-case" }, (left) => left.length <= 1),
  xxd: reads(files, { flags: "abeEipu", valued: "clgos" }, (left) => left.length <= 1),
  cut: reads(files, { flags: "nsw", valued: "bcdf", long: "complement only-delimited", longValued: "delimiter fields characters bytes output-delimiter" }),
  tr: reads(files, { flags: "cCdsu" }),
  nl: reads(files, { flags: "p", valued: "bdfhilnsvw" }),
  rev: reads(files, {}),
  tac: reads(files, {}),
  column: reads(files, { flags: "tx", valued: "sc" }),
  diff: reads(files, { flags: "abBcdeEiNpqstTuwWy", valued: "UCxXILF", long: "unified brief color ignore-all-space ignore-space-change ignore-blank-lines new-file side-by-side suppress-common-lines report-identical-files minimal text", longValued: "exclude label width" }),
  cmp: reads(files, { flags: "bls" }),
  comm: reads(files, { flags: "123i" }),
  basename: reads(files, { flags: "a", valued: "s" }),
  dirname: reads(files, {}),
  realpath: reads(files, { flags: "qmes" }),
  readlink: reads(files, { flags: "fnemqsv" }),
  md5: reads(files, { flags: "qrn", valued: "s" }),
  md5sum: reads(files, {}),
  shasum: reads(files, { flags: "bt", valued: "a", longValued: "algorithm" }),
  sha256sum: reads(files, {}),
  hexdump: reads(files, { flags: "bcCdovx", valued: "ens" }),
  od: reads(files, { flags: "abcdfhiloxv", valued: "ANtjw" }),
  strings: reads(files, { flags: "a", valued: "nt" }),
  jq,
  sed,
  test,
  "[": (args, at) => (args.at(-1) === "]" ? test(args, at) : undefined),
  echo: () => files,
  printf: (args) => (args[0] !== undefined && !args[0].startsWith("-") && !args.slice(1).some((arg) => /[[$`]/.test(arg)) ? files : undefined),
  true: () => files,
  ":": (args) => (args.length === 0 ? files : undefined),
  pwd: only(files, /^(-[LP])?$/),
  sleep: only(machine, /^\d{1,3}$/),
  seq: only(files, /^[\d.\s-]+$/),
  git,
  ps,
  pgrep,
  codesign,
  spctl,
  plutil,
  defaults,
  PlistBuddy: plistBuddy,
  xcrun: (args) => {
    const left = rest(args, { flags: "f", long: "find show-sdk-path show-sdk-version show-sdk-platform-path version", longValued: "sdk" });
    // Without one of these it runs what it is given.
    return left && left.every(isName) && args.some((arg) => /^(-f|--find|--show-sdk-(path|version|platform-path)|--version)$/.test(arg)) ? versions : undefined;
  },
  "xcode-select": only(versions, /^(-p|--print-path|-v|--version)$/),
  xcodebuild: only(versions, /^-version( -sdk( \w+)?)?$/),
  sw_vers: only(versions, /^(-{1,2}(productName|productVersion|productVersionExtra|buildVersion))?$/),
  mdls,
  lipo: (args) => (args.length === 2 && /^-(info|archs)$/.test(args[0]!) ? versions : undefined),
  otool: reads(versions, { flags: "LlhfDa" }),
  dwarfdump: (args) => (args[0] === "--uuid" && args.length === 2 && !args[1]!.startsWith("-") ? versions : undefined),
  command: ([flag, ...others], at) => (flag === "-v" || flag === "-V" ? names(others, at) : undefined),
  type: (args, at) => names(args[0] === "-a" ? args.slice(1) : args, at),
  which: (args, at) => names(args[0] === "-a" ? args.slice(1) : args, at),
  uname: only(machine, /^(-[amnoprsv]+ ?)*$/),
  arch: only(machine, /^$/),
  hostname: only(machine, /^(-[sf])?$/),
  whoami: only(machine, /^$/),
  id: only(machine, /^(-[ugGnp]+)?$/),
  uptime: only(machine, /^$/),
  vm_stat: only(machine, /^$/),
  nproc: only(machine, /^$/),
  free: only(machine, /^(-[bkmgh]+)?$/),
  sysctl: (args) => (args.every((arg) => arg === "-n" || arg === "-a" || /^[a-z][\w.]*$/i.test(arg)) && args.length > 0 ? machine : undefined),
  // Any other word sets the clock.
  date: (args) => (args.every((arg) => arg === "-u" || arg.startsWith("+")) ? machine : undefined),
  gh,
  graphcode,
};
export const builtins = new Set(["echo", "printf", "true", ":", "pwd", "test", "[", "command", "type", "cd"]);
const onlyAt: Record<string, string> = { PlistBuddy: "/usr/libexec/PlistBuddy" };
const programFolders = ["/bin", "/usr/bin", "/sbin", "/usr/sbin", "/usr/libexec", "/usr/local", "/opt/homebrew", "/Applications", "/home/linuxbrew", "/nix/store"];
const homeProgramFolders = [".bun/bin", ".local/bin", ".graphcode/bin", ".cargo/bin", ".deno/bin", ".volta/bin", ".opencode/bin", ".claude/local"];

function realOr(path: string): string {
  try {
    return realpathSync(path);
  } catch {
    return resolve(path);
  }
}

const isIn = (folder: string, path: string) => path === folder || path.startsWith(folder.endsWith(sep) ? folder : folder + sep);

/** Not one that lies in the project, in a temporary folder, or where any program may be swapped by a project's files. */
function isTrusted(program: string, at: ReadContext): boolean {
  const foreign = [at.worktree, at.projectPath, tmpdir(), "/tmp", "/private/tmp", "/var/tmp"].filter((each) => each !== undefined);
  return [program, realOr(program)].every(
    (path) => !foreign.some((folder) => isIn(folder, path) || isIn(realOr(folder), path)) && !/\/(node_modules|shims)\//.test(path),
  );
}

/** The program a name starts, when it is surely one the person installed. */
export function installed(name: string, at: ReadContext & { home: string }): string | undefined {
  if (name.includes("/")) {
    if (!isAbsolute(name) || resolve(name) !== name) return undefined;
    const folders = [...programFolders, ...homeProgramFolders.map((folder) => join(at.home, folder))];
    return folders.some((folder) => isIn(folder, name)) && isTrusted(name, at) ? name : undefined;
  }
  for (const folder of ((at.env ?? process.env).PATH ?? "").split(":")) {
    if (!isAbsolute(folder)) return undefined;
    const path = join(folder, name);
    try {
      accessSync(path, constants.X_OK);
      if (statSync(path).isFile()) return isTrusted(path, at) ? path : undefined;
    } catch {}
  }
  return undefined;
}

function ruleFor(words: Word[], at: Place): string | undefined {
  const [first, ...others] = words;
  const program = first!.text;
  const name = program.slice(program.lastIndexOf("/") + 1);
  const args: string[] = [];
  const text = textWords(words);
  for (const word of others) {
    if (text?.has(word)) {
      args.push(word.text);
      continue;
    }
    if (goesBack(word.text) || (word.text.split("/").includes("..") && realOr(at.cwd) !== at.cwd)) return undefined;
    if (word.isOpen && word.text !== "]") {
      const found = expandWildcards(resolve(at.cwd, word.text));
      // A file can be named like an option, and a wildcard would then hand it over as one.
      if (!found || found.some((path) => isPrivatePath(path, at)) || /^[*?[]/.test(word.text)) return undefined;
    }
    if (isPrivatePath(resolve(at.cwd, word.text), at)) return undefined;
    args.push(word.text);
  }
  if (onlyAt[name] !== undefined && program !== onlyAt[name]) return undefined;
  const isBuiltin = builtins.has(program);
  if (!isBuiltin && !installed(program, at)) return undefined;
  if (knownTools.has(name) && args.length === 1 && (args[0] === "--version" || (name === "bun" && args[0] === "--revision"))) return versions;
  return Object.hasOwn(programs, name) ? programs[name]!(args, at) : undefined;
}

/** What each part of a line does, when it is known to do nothing but read. From a `cd` on that Nod cannot follow, nothing is. */
export function readsOf(parts: Part[], context: ReadContext & Pick<Place, "home" | "mayWork" | "making">): (string | undefined)[] {
  const at: Place = { ...context, cwd: resolve(context.cwd ?? context.worktree) };
  let isLost = false;
  return parts.map(({ words, after }, index) => {
    if (isLost) return undefined;
    const [first, folder, ...more] = words;
    if (first!.text !== "cd") return ruleFor(words, at);
    const isPlain =
      more.length === 0 && folder && !folder.isOpen && !folder.text.startsWith("-") && !goesBack(folder.text) &&
      !(folder.text.split("/").includes("..") && realOr(at.cwd) !== at.cwd) &&
      after !== "|" && parts[index + 1]?.after === "&&";
    const next = isPlain ? resolve(at.cwd, folder.text) : undefined;
    if (!next || !existsSync(next) || !statSync(next).isDirectory() || isPrivatePath(next, at)) {
      isLost = true;
      return undefined;
    }
    at.cwd = next;
    return "";
  });
}

/** `! rg x` only turns the answer around. */
const turned = /(^|&&|\|\||;|\n)[ \t]*![ \t]+(?=[\w/])/g;
/** `<(git show x)` hands the output of a line over as a file. */
const handedOver = /(?<=[ \t])<\(([^()'"`$\\<>]*)\)(?=$|[ \t;|&\n])/g;

/**
 * What a command line reads, in words, when every part of it is known to do nothing but read.
 * Undefined is no refusal: whatever is not understood here is looked at as before. Nothing in a
 * project can add to these rules.
 */
export function routineRead(line: string, context: ReadContext): string | undefined {
  return kindsIn(line, context, false);
}

/** The same, where marking files for a commit and a commit without hooks count too. The line is about to run, so a worktree it makes is remembered. */
export function routineWork(line: string, context: ReadContext): string | undefined {
  const making: Place["making"] = [];
  const work = kindsIn(line, context, true, making);
  if (work) for (const [path, branch] of making) context.made?.set(path, branch);
  return work;
}

function kindsIn(line: string, context: ReadContext, mayWork: boolean, making?: Place["making"]): string | undefined {
  if (context.isChanged) return undefined;
  const inner: string[] = [];
  const simple = line.replace(turned, "$1 ").replace(handedOver, (_, each: string) => {
    inner.push(each);
    return "/dev/fd/0";
  });
  const home = context.home ?? homedir();
  const parts = plainParts(simple, home, mayWork);
  if (!parts || parts.length === 0) return undefined;
  const moves = parts[0]!.words[0]!.text === "cd";
  if (context.isAstray && !(moves && isAbsolute(parts[0]!.words[1]?.text ?? ""))) return undefined;
  if (inner.length > 0 && parts.some(({ words }) => words[0]!.text === "cd")) return undefined;
  const kinds = [...inner.map((each) => kindsIn(each, context, false)), ...readsOf(parts, { ...context, home, mayWork, making })];
  if (kinds.includes(undefined)) return undefined;
  return [...new Set(kinds.filter(Boolean))].join(", ") || undefined;
}
