import { existsSync, lstatSync, readdirSync, realpathSync } from "node:fs";
import { homedir } from "node:os";
import { basename, dirname, isAbsolute, join, resolve, sep } from "node:path";

/** Names that are private wherever they stand in a line. `.env.example` is there to be read: it says what `.env` needs. */
export const sensitivePath =
  /(^|[\s/'"=:@])(\.ssh|\.aws|\.gnupg|\.netrc|\.npmrc|\.pypirc|\.kube|\.docker\/config|\.env(?!\.(?:example|sample|template)(?![\w.-]))(\.[\w-]+)*|id_(rsa|ed25519|ecdsa)[\w.]*|credentials(\.json)?|Keychains)(?=$|[\s/'":;|&*])/i;

/** Under a home folder: sign-ins, keys, browsers, mail, messages and what the person typed. `*` stands for part of a name. */
const homePlaces = [
  ".ssh", ".aws", ".azure", ".gnupg", ".kube", ".docker/config.json", ".netrc", ".npmrc", ".yarnrc.yml", ".pypirc",
  ".config/gcloud", ".config/gh", ".config/hub", ".config/op", ".config/git/credentials", ".config/doctl", ".config/rclone",
  ".config/stripe", ".config/configstore", ".config/sops", ".config/age", ".config/containers/auth.json",
  ".git-credentials", ".terraform.d", ".terraformrc", ".cargo/credentials", ".cargo/credentials.toml", ".gem/credentials",
  ".m2/settings.xml", ".m2/settings-security.xml", ".gradle/gradle.properties", ".composer/auth.json", ".bundle/config",
  ".pgpass", ".my.cnf", ".mylogin.cnf", ".vault-token", ".rclone.conf", ".s3cfg", ".boto", ".oci", ".fly", ".netlify", ".vercel",
  ".password-store", ".local/share/keyrings", ".config/1Password", ".config/Bitwarden",
  ".claude.json", ".claude/.credentials.json", ".codex/auth.json", ".copilot/config.json", ".config/github-copilot",
  ".local/share/opencode/auth.json", ".gemini/oauth_creds.json", ".pi/agent/auth.json", ".config/anthropic",
  ".graphcode*/ssh", ".graphcode*/nod/codex/auth.json", ".graphcode*/nod/claude/.claude.json",
  ".mozilla", ".thunderbird", ".config/google-chrome", ".config/chromium", ".config/BraveSoftware", ".config/microsoft-edge", ".config/vivaldi",
  ".zsh_sessions", ".history", ".local/share/fish/fish_history",
  "Library/Keychains", "Library/Mail", "Library/Messages", "Library/Cookies", "Library/Safari", "Library/Calendars", "Library/Reminders",
  "Library/Accounts", "Library/IdentityServices", "Library/HTTPStorages", "Library/Metadata/CoreSpotlight",
  "Library/Application Support/AddressBook", "Library/Application Support/CallHistoryDB", "Library/Application Support/com.apple.TCC",
  "Library/Application Support/Google/Chrome*", "Library/Application Support/Chromium", "Library/Application Support/Firefox",
  "Library/Application Support/BraveSoftware", "Library/Application Support/Microsoft Edge*", "Library/Application Support/Arc",
  "Library/Application Support/Vivaldi", "Library/Application Support/com.operasoftware.*", "Library/Application Support/Orion",
  "Library/Application Support/1Password*", "Library/Application Support/Bitwarden", "Library/Application Support/KeePassXC",
  "Library/Application Support/Dashlane", "Library/Application Support/LastPass", "Library/Application Support/Enpass",
  "Library/Application Support/Claude", "Library/Application Support/Code/User/globalStorage",
  "Library/Containers/com.apple.mail", "Library/Containers/com.apple.Safari", "Library/Containers/com.apple.MobileSMS", "Library/Containers/com.apple.Notes",
  "Library/Containers/*1password*", "Library/Containers/*bitwarden*", "Library/Containers/*dashlane*",
  "Library/Group Containers/*1password*", "Library/Group Containers/*bitwarden*", "Library/Group Containers/group.com.apple.notes",
];

/** Private wherever they are. */
const privateNames =
  /^(auth\.json|oauth_creds\.json|\.credentials\.json|\.git-credentials|\.claude\.json|\.\w*_?history|\w+\.(p12|pfx|p8|kdbx|jks|keystore|keychain|keychain-db)|[\w.-]*\.secret|login\.keychain.*)$/i;
/** Private outside the project, where a test may well have one of its own. */
const keyFiles = /\.(pem|key)$/i;
const systemPlaces = /^(\/private)?(\/etc\/(shadow|gshadow|sudoers|master\.passwd|krb5\.keytab|ssh\/ssh_host_\w+)|\/var\/db\/(dslocal|sudo)|\/var\/root)(\/|$|\.)|^\/proc\/[^/]+\/(environ|cmdline|mem|fd)(\/|$)|^\/Library\/Keychains(\/|$)/i;

const pattern = (place: string, space = "\\s") =>
  place.replace(/[.+^${}()|[\]\\]/g, "\\$&").replaceAll("*", "[^/]*").replaceAll(" ", space);
const anyHome = String.raw`(?:~|\$HOME|\$\{HOME\}|/Users/[^/\s]+|/home/[^/\s]+|/root)`;
const places = homePlaces.map((place) => pattern(place)).join("|");
const inAnyHome = new RegExp(`^(?:/Users/[^/]+|/home/[^/]+|/root)/(?:${places})(?:/|$)`, "i");
const written = new RegExp(`${anyHome}/+(?:${homePlaces.map((place) => pattern(place, "(?:\\\\?\\s)")).join("|")})(?![\\w-])`, "i");
const underHome = new RegExp(`^/(?:${places})(?:/|$)`, "i");
/** The ends of those paths, for a line that runs in some folder nobody told us of. */
const endings = homePlaces
  .flatMap((place) => place.split("/").map((_, index, parts) => parts.slice(index)))
  .filter((parts) => parts.length > 1 || !parts[0]!.startsWith("."))
  .map((parts) => pattern(parts.join("/")))
  .join("|");
const endOfOne = new RegExp(`^(?:\\./)*(?:${endings})/`, "i");

export interface Where {
  worktree: string;
  /** Where the shell stands, when that is not the worktree. */
  cwd?: string;
  home?: string;
}

export function realOf(path: string): string {
  let rest = "";
  for (let at = path; ; at = dirname(at)) {
    try {
      return join(realpathSync(at), rest);
    } catch {
      if (dirname(at) === at) return path;
      rest = join(basename(at), rest);
    }
  }
}

const within = (root: string, path: string) => path === root || path.startsWith(root.endsWith(sep) ? root : root + sep);

/** Whether this path, or what it is a link to, is a private place. */
export function isPrivatePath(path: string, where: Where): boolean {
  const home = where.home ?? homedir();
  const homes = [home, realOf(home)];
  const worktrees = [where.worktree, realOf(where.worktree)];
  return [resolve(path), realOf(resolve(path))].some(
    (each) =>
      inAnyHome.test(each) ||
      homes.some((root) => within(root, each) && underHome.test(each.slice(root.length))) ||
      systemPlaces.test(each) ||
      each.split(sep).some((part) => privateNames.test(part) || /^(\.ssh|\.aws|\.gnupg|\.kube|Keychains|\.env(?!\.(example|sample|template)$)(\..+)?|id_(rsa|ed25519|ecdsa).*)$/i.test(part)) ||
      (keyFiles.test(each) && !worktrees.some((root) => within(root, each))),
  );
}

/** Whether a private place lies somewhere below this folder, so that reading all of it reads that too. */
export function holdsPrivatePlaces(folder: string, where: Where): boolean {
  const home = realOf(where.home ?? homedir());
  const at = realOf(resolve(folder));
  if (within(at, home) || /^\/(Users|home|root)?$/.test(at) || isPrivatePath(at, where)) return true;
  if (!within(home, at)) return false;
  const inside = at.slice(home.length + 1).split(sep);
  return homePlaces.some((place) => {
    const parts = place.split("/");
    return parts.length > inside.length && inside.every((part, i) => new RegExp(`^${pattern(parts[i]!)}$`, "i").test(part));
  });
}

/** Whether a path goes out of a folder it went into, which leads elsewhere when that one is a link. */
export function goesBack(path: string): boolean {
  const parts = path.split("/").filter((part) => part !== "" && part !== ".");
  return parts.some((part, i) => part === ".." && i > 0 && parts[i - 1] !== "..");
}

/** Where a program finds a path: each link is followed before the `..` behind it. */
function followed(folder: string, path: string): string {
  let at = isAbsolute(path) ? "/" : realOf(folder);
  for (const part of path.split("/")) {
    if (part === "..") at = dirname(at);
    else if (part !== "" && part !== ".") at = realOf(join(at, part));
  }
  return at;
}

/** A path as the shell's `cd` takes it, by its words, and as a program does. */
const bothWays = (folder: string, path: string) =>
  path.split("/").includes("..") ? [resolve(folder, path), followed(folder, path)] : [resolve(folder, path)];

/** Surely not there. One that macOS will not let Nod look at may be. */
function isMissing(path: string): boolean {
  try {
    lstatSync(path);
    return false;
  } catch (error) {
    return ["ENOENT", "ENOTDIR"].includes((error as NodeJS.ErrnoException).code ?? "");
  }
}

/** Whether a name with wildcards may stand for a private place. In doubt it does. */
function mayMatchPrivate(folder: string, word: string, where: Where): boolean {
  const parts = word.split("/");
  const first = parts.findIndex((part) => /[*?[]/.test(part));
  const rest = parts.slice(first);
  if (rest.includes("..") || word.includes("***")) return true;
  const start = parts.slice(0, first).join("/") || (word.startsWith("/") ? "/" : ".");
  return bothWays(folder, start).some((base) => {
    // `**` as a whole name goes through all folders below; anywhere else it is one `*`.
    if (rest.includes("**") && holdsPrivatePlaces(base, where)) return true;
    const found = expandWildcards(join(base, rest.join("/").replaceAll("**", "*")));
    // Not every one of them is there: the wildcard may have found a file where the rest needs a folder.
    // Only a name written with its dot finds files that begin with one, unless a shell was told otherwise.
    const isBare = parts.length === 1 && !word.startsWith(".");
    return !found || found.some((each) => !isMissing(each) && !(isBare && basename(each).startsWith(".")) && isPrivatePath(each, where));
  });
}

/** The files a name with wildcards may stand for. Undefined when that cannot be told. */
export function expandWildcards(path: string): string[] | undefined {
  if (path.includes("**")) return undefined;
  let found = ["/"];
  for (const part of path.split("/").filter(Boolean)) {
    if (!/[*?[]/.test(part)) {
      found = found.map((folder) => join(folder, part));
      continue;
    }
    // Names that start with a dot count too: a shell can be told to match them.
    const like = new Bun.Glob(part.replace(/^\*/, "{,.}*"));
    const next: string[] = [];
    for (const folder of found) {
      let names: string[] = [];
      try {
        names = readdirSync(folder);
      } catch {}
      for (const name of names) if (like.match(name)) next.push(join(folder, name));
      if (next.length > 2000) return undefined;
    }
    found = next;
  }
  return found;
}

const readsBelow = /^(?:.*\/)?(rg|ag|ack|tar|zip|cp|ditto|rsync)$/;

/** The folder with private places in it that a line searches or takes with all that lies below. */
function searchedPrivate(words: string[], folders: string[], homely: (word: string) => string, where: Where): string | undefined {
  const isSearch = words.some((word) => readsBelow.test(word)) || (words.some((word) => /^(?:.*\/)?[ef]?grep$/.test(word)) && words.some((word) => /^(-\w*[rR]\w*|--(dereference-)?recursive|--directories=recurse)$/.test(word)));
  if (!isSearch) return undefined;
  const named = words.filter((word) => /^[~/.$]/.test(word)).flatMap((word) => folders.flatMap((folder) => bothWays(folder, homely(word))));
  return [...folders.slice(1), ...named].find((folder) => existsSync(folder) && holdsPrivatePlaces(folder, where));
}

/** Every word of a line with its quotes gone, however the line is built. */
export const looseWords = (line: string): string[] => placedWords(line).map(({ text }) => text);

/** The same, with where each stands. */
export function placedWords(line: string): { text: string; start: number; end: number }[] {
  const words: { text: string; start: number; end: number }[] = [];
  let word = "";
  let quote = "";
  let start = -1;
  let i = 0;
  const end = () => {
    if (word) words.push({ text: word, start, end: i });
    word = "";
    start = -1;
  };
  for (; i < line.length; i++) {
    const c = line[i]!;
    if (start < 0 && !/[\s;|&<>()`]/.test(c)) start = i;
    if (quote) {
      if (c === quote) quote = "";
      else if (c === "\\" && quote === '"' && i + 1 < line.length) word += line[++i];
      else word += c;
    } else if (c === "'" || c === '"') quote = c;
    else if (c === "\\" && i + 1 < line.length) {
      const next = line[++i]!;
      if (next !== "\n") word += next;
    } else if (/[\s;|&<>()`]/.test(c)) end();
    else word += c;
  }
  end();
  return words;
}

function withoutBraces(word: string): string[] {
  const found = /^(.*?)\{([^{}]*,[^{}]*)\}(.*)$/s.exec(word);
  if (!found) return [word];
  return found[2]!.split(",").slice(0, 20).flatMap((choice) => withoutBraces(found[1] + choice + found[3])).slice(0, 200);
}

export const touchesPrivate = (line: string, where: Where): boolean => privateWord(line, where) !== undefined;

/** The word of a line that a pattern found, without the signs around it. */
export function foundWord(line: string, pattern: RegExp): string | undefined {
  const found = pattern.exec(line);
  if (!found) return undefined;
  const before = /[^\s'"=:@(,]*$/.exec(line.slice(0, found.index))![0];
  const after = /^[^\s'":;|&),]*/.exec(line.slice(found.index + found[0].length))![0];
  return (before + found[0] + after).replace(/^[\s'"=:@(,]+/, "");
}

/**
 * The word with which a command line names a private place, if one does: plainly, through quotes,
 * wildcards, braces or a link. It cannot know what a program does by itself, which the other
 * checks are for.
 */
export function privateWord(line: string, where: Where): string | undefined {
  const plain = foundWord(line, sensitivePath) ?? foundWord(line, written);
  if (plain !== undefined) return plain;
  const home = where.home ?? homedir();
  const words = looseWords(line);
  const pieces = new Set([...words, ...words.filter((word) => /\s/.test(word)).flatMap(looseWords), ...line.split(/[\s'"`(){}[\],;|&<>]+/)]);
  const homely = (word: string) => word.replace(/^(~|\$HOME|\$\{HOME\})(?=\/|$)/, home);
  let here = [where.cwd ?? where.worktree];
  const folders = [...here];
  words.forEach((word, i) => {
    if (words[i - 1] !== "cd" && words[i - 1] !== "-C") return;
    here = [...new Set(here.flatMap((folder) => bothWays(folder, homely(word))))].slice(0, 16);
    folders.push(...here);
  });
  const searched = searchedPrivate(words, folders, homely, where);
  if (searched !== undefined) return searched;
  let left = 4000;
  for (const piece of pieces) {
    for (const part of [piece, ...(/[=:@]/.test(piece) ? piece.split(/[=:@]/).slice(1) : [])]) {
      for (const word of withoutBraces(part).map(homely)) {
        if (!word || word.length > 4096 || word.startsWith("-")) continue;
        if (left-- <= 0) return piece;
        for (const folder of folders) {
          if (/[*?[]/.test(word)) {
            if (mayMatchPrivate(folder, word, where)) return part;
            continue;
          }
          for (const path of bothWays(folder, word)) {
            if ((word.includes("/") || existsSync(path)) && isPrivatePath(path, where)) return part;
            if (endOfOne.test(word) && !existsSync(path)) return part;
          }
        }
      }
    }
  }
  return undefined;
}
