import { type Dirent, lstatSync, readdirSync, readFileSync, realpathSync } from "node:fs";
import { homedir, tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { isPlainPath } from "./antigravityHome";
import { foldersOf } from "./gitSettings";
import { isInOneOf } from "./ownFolders";

const hash = "[0-9a-f]{40}(?:[0-9a-f]{24})?";
const name = "[\\w./+-]+";
const headOf = new RegExp(`^(ref: refs/${name}|${hash})\\n?$`);
const refIn = new RegExp(`^(ref: refs/${name}|${hash})?\\n?$`);
const packedIn = new RegExp(`^(# pack-refs with:[ a-z-]*\\n)?(${hash} refs/${name}\\n(\\^${hash}\\n)?)*$`);
/** What git writes for a moment while it works. */
const passing = new RegExp(`^(tmp_(obj|pack|idx|rev|graph|midx)_\\w{6}|\\.tmp-\\d+-pack-${hash}\\.\\w+|(multi-pack-index|commit-graph|commit-graph-chain|maintenance)\\.lock)$`);
/** Where a push puts its objects until all are there. */
const incoming = /^tmp_objdir-[a-z-]+-\w{6}$/;
const keptBy = /^(fetch-pack|receive-pack) \d+ on [\w.-]+\n?$/;

const yesOrNo = /^(true|false)$/;
/** Where the way itself never signs in: with ssh a key does, and these hosts take no token in a path. */
const place = /^(https:\/\/(github\.com|gitlab\.com|bitbucket\.org|codeberg\.org)\/[\w./-]+|ssh:\/\/git@[\w.-]+(:\d+)?\/[\w./~-]+|git@[\w.-]+:[\w./~-]+)$/;
/** Every setting a file may have to be opened, with the values it may have. Git writes these by itself. */
const settings: Record<string, RegExp> = {
  "core.repositoryformatversion": /^[01]$/,
  ...Object.fromEntries(["filemode", "bare", "logallrefupdates", "ignorecase", "precomposeunicode", "symlinks", "longpaths"].map((key) => [`core.${key}`, yesOrNo])),
  "extensions.worktreeconfig": yesOrNo,
  "extensions.objectformat": /^sha(1|256)$/,
  "lfs.repositoryformatversion": /^0$/,
  "merge.renames": yesOrNo,
  "pull.rebase": /^(true|false|merges)$/,
  "commit.gpgsign": yesOrNo,
  "maintenance.auto": yesOrNo,
  "maintenance.strategy": /^[a-z]+$/,
  "user.name": /^[\p{L} .'’-]{1,60}$/u,
  "user.email": /^[\w.+-]+@[\w.-]+$/,
  "remote.*.url": place,
  "remote.*.pushurl": place,
  "remote.*.fetch": /^\+?refs\/[\w./+*-]+:refs\/[\w./+*-]+$/,
  "remote.*.gh-resolved": /^(base|[\w.-]+\/[\w.-]+)$/,
  "branch.*.remote": /^(\.|[\w-]+)$/,
  "branch.*.merge": new RegExp(`^refs/${name}$`),
  "branch.*.rebase": yesOrNo,
  "branch.*.vscode-merge-base": new RegExp(`^${name}$`),
  "branch.*.gh-merge-base": new RegExp(`^${name}$`),
  "branch.*.github-pr-owner-number": /^"[\w.-]+#[\w.-]+#\d+"$/,
  "submodule.*.active": yesOrNo,
  "submodule.*.url": place,
};
/** Long, and letters and digits mixed: a token rather than a name, wherever it stands. */
const likeToken = /(?=\w*\d)(?=\w*[a-z])\w{20,}/i;
function isPlain(text: string): boolean {
  let section = "";
  return (
    !likeToken.test(text) &&
    text.split("\n").every((line) => {
      if (line === "") return true;
      const header = new RegExp(`^\\[([a-z]+)( "${name}")?\\]$`, "i").exec(line);
      if (header) {
        section = `${header[1]!.toLowerCase()}.${header[2] ? "*." : ""}`;
        return true;
      }
      const [, key, value] = /^\t([A-Za-z][\w-]*) = (.+)$/.exec(line) ?? [];
      const id = `${section}${key?.toLowerCase()}`;
      return key !== undefined && Object.hasOwn(settings, id) && settings[id]!.test(value!);
    })
  );
}

/** Whether the file is one, and none that leads elsewhere, and holds what git writes there. One that is not there holds nothing. */
function holds(file: string, isRight: (text: string) => boolean): boolean {
  const kind = lstatSync(file, { throwIfNoEntry: false });
  return kind === undefined || (kind.isFile() && isRight(readFileSync(file, "utf8")));
}

const every = (folder: string, isRight: (entry: Dirent, path: string) => boolean) =>
  readdirSync(folder, { withFileTypes: true }).every((entry) => isRight(entry, join(folder, entry.name)));

const isRefs = (folder: string): boolean =>
  every(folder, (entry, path) => (entry.isDirectory() ? isRefs(path) : entry.isFile() && holds(path, (text) => refIn.test(text))));

const isObjects = (folder: string): boolean =>
  every(folder, (entry, path) => {
    if (!entry.isDirectory()) return entry.isFile() && passing.test(entry.name);
    if (/^[0-9a-f]{2}$/.test(entry.name)) return every(path, (each) => each.isFile() && (/^([0-9a-f]{38}|[0-9a-f]{62})$/.test(each.name) || passing.test(each.name)));
    if (incoming.test(entry.name)) return isObjects(path);
    if (entry.name === "pack") return every(path, (each, file) => each.isFile() && ((new RegExp(`^pack-${hash}\\.keep$`).test(each.name) && holds(file, (text) => keptBy.test(text))) || new RegExp(`^(pack-${hash}\\.(pack|idx|rev|mtimes|bitmap)|multi-pack-index(-${hash}\\.(rev|bitmap))?)$`).test(each.name) || passing.test(each.name)));
    if (entry.name !== "info") return false;
    return every(path, (each, inside) =>
      each.isDirectory()
        ? each.name === "commit-graphs" && every(inside, (one) => one.isFile() && (new RegExp(`^(graph-${hash}\\.graph|commit-graph-chain)$`).test(one.name) || passing.test(one.name)))
        : each.isFile() && (["packs", "commit-graph"].includes(each.name) || passing.test(each.name)),
    );
  });

/** While git works, a file can be gone before it was looked at. */
function isGits(refs: string, objects: string): boolean {
  try {
    return isRefs(refs) && isObjects(objects);
  } catch {
    return false;
  }
}

/** Where commands in Antigravity's sandbox may write, or could once it allows them the project. */
export const writableInSandbox = (project: string, antigravity: string, home = homedir(), temporary = tmpdir()): string[] => [
  project,
  antigravity,
  join(dirname(antigravity), "memory"),
  join(home, "memory"),
  join(home, "Library", "Caches"),
  temporary,
  "/private/tmp",
  "/private/var/folders",
  "/private/var/tmp",
];

const isFolder = (path: string) => lstatSync(path).isDirectory();

/**
 * The parts of a repository outside the project that git needs to show a worktree's state and
 * history, which includes the names of all branches. All of them, or none: none for any other
 * folder, and as soon as one holds anything but what git itself writes there. None as well where a
 * command could change them: it could put a link in the place of one that was looked at already.
 */
export async function gitPartsOf(root: string, patienceMs = 1000, writable: string[] = []): Promise<string[]> {
  try {
    const folders = foldersOf(realpathSync(root), undefined);
    if (!folders) return [];
    const [own, common] = [realpathSync(folders.own), realpathSync(folders.common)];
    const at = (part: string) => join(common, part);
    const isPlace =
      // Not so in the main folder itself, where nothing lies outside.
      dirname(dirname(own)) === common &&
      isPlainPath(own) &&
      !isInOneOf(writable, common) &&
      [at("HEAD"), join(own, "HEAD")].every((file) => holds(file, (text) => headOf.test(text))) &&
      holds(at("packed-refs"), (text) => packedIn.test(text)) &&
      [at("config"), join(own, "config.worktree")].every((file) => holds(file, isPlain)) &&
      holds(join(own, "index"), (text) => text.startsWith("DIRC")) &&
      [at("refs"), at("objects")].every(isFolder);
    if (!isPlace) return [];
    const until = Date.now() + patienceMs;
    while (!isGits(at("refs"), at("objects"))) {
      if (Date.now() >= until) return [];
      await Bun.sleep(100);
    }
    return [...["HEAD", "packed-refs", "config", "refs", "objects"].map(at), ...["HEAD", "index", "commondir", "gitdir", "config.worktree"].map((part) => join(own, part))];
  } catch {
    return [];
  }
}
