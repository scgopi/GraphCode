import { spawnSync } from "node:child_process";
import { existsSync, lstatSync, readdirSync, readFileSync, realpathSync } from "node:fs";
import { dirname, isAbsolute, join, resolve, sep } from "node:path";

/**
 * Settings of a repository that start no program and fetch nothing, by section and name, with
 * the values they may have. Git has many that do, and gets new ones: whatever is not here counts
 * as one of them.
 */
const harmless: [section: string, names: string, value?: RegExp][] = [
  ["core", "repositoryformatversion filemode bare logallrefupdates ignorecase precomposeunicode symlinks autocrlf eol safecrlf abbrev quotepath compression loosecompression bigfilethreshold untrackedcache commitgraph multipackindex preloadindex longpaths trustctime checkstat protecthfs protectntfs sparsecheckout sparsecheckoutcone"],
  ["core", "fsmonitor", /^(false|no|off|0)$/i],
  ["extensions", "worktreeconfig objectformat refstorage relativeworktrees noop"],
  ["user", "name email signingkey"],
  ["author", "name email"],
  ["committer", "name email"],
  ["remote", "url pushurl fetch push tagopt prune prunetags skipdefaultupdate gh-resolved mirror"],
  ["branch", "remote merge rebase pushremote description autosetupmerge autosetuprebase sort vscode-merge-base gh-merge-base github-pr-owner-number github-pr-base-branch"],
  ["submodule", "url active branch ignore recurse update", /^(?!\s*!)/],
  ["init", "defaultbranch"],
  ["pull", "rebase ff"],
  ["push", "default autosetupremote followtags"],
  ["fetch", "prune prunetags"],
  ["merge", "ff conflictstyle renames", undefined],
  ["rebase", "autostash autosquash updaterefs"],
  ["rerere", "enabled autoupdate"],
  ["commit", "gpgsign verbose"],
  ["tag", "gpgsign sort"],
  ["log", "date decorate follow abbrevcommit"],
  ["diff", "algorithm renames renamelimit colormoved mnemonicprefix noprefix"],
  ["status", "short branch showuntrackedfiles showstash"],
  ["color", "ui diff status branch"],
  ["gc", "auto"],
  ["maintenance", "auto strategy"],
  ["index", "version threads"],
  ["feature", "manyfiles"],
  ["lfs", "repositoryformatversion access locksverify"],
];

const largeFiles: Record<string, RegExp> = {
  clean: /^git-lfs clean -- %f$/,
  smudge: /^git-lfs smudge (--skip )?-- %f$/,
  process: /^git-lfs filter-process( --skip)?$/,
  required: /^(true|false)$/,
};

/** The settings of a file that are not known to be harmless. A line that cannot be read is one. */
function doubtful(text: string, isInside: boolean): string[] {
  const found: string[] = [];
  let section = "";
  let name = "";
  for (const line of text.split("\n")) {
    if (/^\s*([#;].*)?$/.test(line)) continue;
    const header = /^\s*\[\s*([\w.-]+)(?:\s+"((?:[^"\\]|\\.)*)")?\s*\]\s*$/.exec(line);
    if (header) {
      section = header[1]!.toLowerCase();
      name = header[2] ?? "";
      continue;
    }
    // A value that goes on in the next line has that line read as a setting, which is only stricter.
    const setting = /^\s*([A-Za-z][\w-]*)\s*(?:=\s*(.*?)\s*)?$/.exec(line);
    const key = setting?.[1]?.toLowerCase();
    const value = setting?.[2] ?? "true";
    const isFine =
      key !== undefined &&
      ((section === "filter" && name === "lfs" && Object.hasOwn(largeFiles, key) && largeFiles[key]!.test(value)) ||
        // Of a repository inside another one git only says whether it changed.
        (section === "core" && key === "worktree" && isInside) ||
        harmless.some(([where, names, values]) => where === section && names.split(" ").includes(key) && (values?.test(value) ?? true)));
    if (!isFine) found.push(key === undefined ? "a line Nod cannot read" : [section, name, key].filter(Boolean).join("."));
  }
  return found;
}

const textOf = (path: string) => (existsSync(path) ? readFileSync(path, "utf8") : undefined);
const real = (path: string) => {
  try {
    return realpathSync(path);
  } catch {
    return resolve(path);
  }
};
const isIn = (folder: string, path: string) => real(path).startsWith(real(folder) + sep);

/** The folders that an index names as repositories of their own. Undefined when it cannot be read. */
export function repositoriesInIndex(index: Buffer, nameLength: 20 | 32): string[] | undefined {
  if (index.length < 12 + nameLength || index.toString("latin1", 0, 4) !== "DIRC") return undefined;
  const version = index.readUInt32BE(4);
  if (version < 2 || version > 4) return undefined;
  const found: string[] = [];
  let at = 12;
  let path = Buffer.alloc(0);
  for (let left = index.readUInt32BE(8); left > 0; left--) {
    if (at + 42 + nameLength > index.length) return undefined;
    const type = index.readUInt32BE(at + 24) >>> 12;
    const isExtended = (index.readUInt16BE(at + 40 + nameLength) & 0x4000) !== 0;
    let name = at + 42 + nameLength + (isExtended ? 2 : 0);
    let kept = 0;
    if (version === 4) {
      let byte = index[name++]!;
      let strip = byte & 127;
      while (byte & 128) {
        byte = index[name++]!;
        strip = ((strip + 1) << 7) | (byte & 127);
      }
      kept = path.length - strip;
      if (!(kept >= 0)) return undefined;
    }
    const end = index.indexOf(0, name);
    if (end < 0) return undefined;
    path = Buffer.concat([path.subarray(0, kept), index.subarray(name, end)]);
    if (type === 0b1110) found.push(path.toString("utf8"));
    at = version === 4 ? end + 1 : at + ((end - at + 8) & ~7);
  }
  while (at + 8 <= index.length - nameLength) {
    // The rest of a split index lies in another file.
    if (index.toString("latin1", at, at + 4) === "link") return undefined;
    at += 8 + index.readUInt32BE(at + 4);
  }
  return found;
}

/** Where git keeps this repository, when `.git` leads nowhere but to its own folder. */
export function foldersOf(root: string, parent: string | undefined): { own: string; common: string } | undefined {
  const dot = join(root, ".git");
  const kind = lstatSync(dot);
  if (kind.isDirectory()) return existsSync(join(dot, "commondir")) ? undefined : { own: dot, common: dot };
  if (!kind.isFile()) return undefined;
  const target = /^gitdir: (.+?)\n?$/.exec(readFileSync(dot, "utf8"))?.[1];
  if (!target) return undefined;
  const own = resolve(root, target);
  if (parent !== undefined && isIn(parent, own) && !existsSync(join(own, "commondir"))) return { own, common: own };
  const common = textOf(join(own, "commondir"))?.trim();
  const back = textOf(join(own, "gitdir"))?.trim();
  if (!common || !back || real(isAbsolute(back) ? back : resolve(own, back)) !== real(dot)) return undefined;
  const folders = { own, common: resolve(own, common) };
  // A folder that only says it belongs to a repository could move that one's branches.
  return dirname(real(own)) === join(real(folders.common), "worktrees") ? folders : undefined;
}

/** Whether both are worktrees of one repository, which has to name each of them itself. */
export function isSameRepository(one: string, other: string): boolean {
  try {
    const [first, second] = [one, other].map((root) => foldersOf(root, undefined)?.common);
    return first !== undefined && second !== undefined && real(first) === real(second);
  } catch {
    return false;
  }
}

/** Why a commit here might start a program: git looks for hooks in the repository, or where a setting says. */
export function hooksBehindCommit(root: string, git: string, env: Record<string, string | undefined> = process.env): string | undefined {
  try {
    const folders = foldersOf(root, undefined);
    if (!folders) return "its .git leads somewhere else";
    const hook = [folders.own, folders.common]
      .map((folder) => join(folder, "hooks"))
      .flatMap((folder) => (existsSync(folder) ? readdirSync(folder) : []))
      .find((name) => !name.endsWith(".sample"));
    if (hook) return `it has the hook ${hook}`;
    const elsewhere = spawnSync(git, ["config", "--get-regexp", "^(core\\.hookspath$|hook\\.)"], { cwd: root, env, timeout: 5000 });
    // 1 says that nobody set any.
    return elsewhere.status === 1 ? undefined : "its settings may name hooks";
  } catch {
    return "its hooks cannot be read";
  }
}

/** The branch a worktree is on, by its short name. */
export function branchOf(root: string): string | undefined {
  try {
    return /^ref: refs\/heads\/(.+?)\n?$/.exec(readFileSync(join(foldersOf(root, undefined)!.own, "HEAD"), "utf8"))?.[1];
  } catch {
    return undefined;
  }
}

/** The person's own choices, and none that would lead git to other settings or another repository. */
const harmlessInEnvironment = /^GIT_(AUTHOR|COMMITTER)_|^GIT_(PAGER|EDITOR|SEQUENCE_EDITOR|ASKPASS|SSH|SSH_COMMAND|TERMINAL_PROMPT|OPTIONAL_LOCKS|MERGE_AUTOEDIT|LFS_SKIP_SMUDGE)$/;

/**
 * Why git might start a program or reach the network by only looking at this repository, because
 * of what lies in it. Undefined when nothing in it can. It reads files and starts nothing.
 */
export function programsBehindGit(root: string, env: Record<string, string | undefined> = process.env): string | undefined {
  const named = Object.keys(env).find((name) => name.startsWith("GIT_") && env[name] !== undefined && !harmlessInEnvironment.test(name));
  if (named) return `${named} is set`;
  try {
    return look(root, undefined, 0);
  } catch {
    return "its settings cannot be read";
  }
}

function look(root: string, parent: string | undefined, depth: number): string | undefined {
  if (depth > 5) return "it holds too many repositories in each other";
  const folders = foldersOf(root, parent);
  if (!folders) return "its .git leads somewhere else";
  const { own, common } = folders;
  const settings = textOf(join(common, "config"));
  if (settings === undefined) return "it has no settings of its own";
  for (const text of [settings, textOf(join(common, "config.worktree")), textOf(join(own, "config.worktree"))]) {
    const [first] = doubtful(text ?? "", parent !== undefined);
    if (first) return `its own settings have ${first}`;
  }
  // The one hook that a look at the state of the files can run.
  if ([own, common].some((folder) => existsSync(join(folder, "hooks", "post-index-change")))) return "it has a hook for every look";
  const index = join(own, "index");
  if (!existsSync(index)) return undefined;
  const inside = repositoriesInIndex(readFileSync(index), /^\s*objectformat\s*=\s*sha256\s*$/im.test(settings) ? 32 : 20);
  if (!inside) return "its index cannot be read";
  for (const path of inside) {
    const each = join(root, path);
    if (!existsSync(join(each, ".git"))) continue;
    const reason = look(each, common, depth + 1);
    if (reason) return `in ${path}, ${reason}`;
  }
  return undefined;
}

/** The nearest folder above that git would take for a repository. */
export function repositoryAt(folder: string): string | undefined {
  for (let each = real(folder); ; each = dirname(each)) {
    if (existsSync(join(each, ".git"))) return each;
    if (existsSync(join(each, "HEAD")) && existsSync(join(each, "objects"))) return undefined;
    if (dirname(each) === each) return undefined;
  }
}
