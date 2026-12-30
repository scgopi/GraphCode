import { closeSync, existsSync, openSync, readSync, realpathSync, statSync } from "node:fs";
import { homedir } from "node:os";
import { basename, dirname, join, resolve } from "node:path";
import type { NodInstructions } from "./protocol";
import { isInside } from "./permissions";
import { isPrivatePath } from "./privatePlaces";
import { supportDirectory } from "./settings";

export interface HomePlace {
  home: string;
  /** GraphCode's folder of this workspace. */
  support: string;
}

export interface HomeWords {
  text?: string;
  /** What the chat says it uses, and what it could not. */
  files: NodInstructions[];
  /** The real places of all that is in `text`, so that the project's words do not bring one again. */
  read: string[];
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
 * `~/.copilot/copilot-instructions.md`. What the provider's program reads by itself is only named.
 * Their settings and hooks are never read: those can run commands and allow them. Only .md and .txt
 * files are, by the name a link leads to: settings of any program may hold keys.
 */
export function homeWords({ home, support }: HomePlace, readByProgram: string[] = []): HomeWords {
  const files: NodInstructions[] = [];
  const parts: string[] = [];
  const read = new Set<string>();
  const taken = new Set<string>();
  const byProgram = readByProgram.map(whatIsAt).filter((it) => it !== undefined);
  const said = new Set(byProgram.map(({ words }) => words));
  let left = MOST_CHARACTERS;

  const take = (first: string, imports: boolean, roots: string[]) => {
    const add = (file: string, isImport: boolean) => {
      if (!existsSync(file)) return;
      const say = (problem?: string) => void files.push({ path: file, ...(problem ? { problem } : {}) });
      const leave = (why: string) => void files.push({ path: file, problem: why, isUnused: true });
      const isSent = readByProgram.includes(file);
      try {
        const real = realpathSync(file);
        if (taken.has(real)) return;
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
        if (left <= 0 && !isSent) return leave("Not used: the files before it are too long.");
        const { text, words } = beginning(real);
        taken.add(real);
        // Some keep a copy in each place.
        if (!isSent && said.has(words)) return void read.add(real);
        said.add(words);
        const used = isSent ? text : cutAtALine(text, left);
        const isCut = !isSent && words.length > used.trim().length;
        if (!isCut) read.add(real);
        say(isCut ? `Too long: only the first ${used.length.toLocaleString("en-US")} characters are used.` : undefined);
        if (used.trim() && !isSent) {
          const part = `Contents of ${file}:\n\n${used.trim()}`;
          parts.push(part);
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

  const own = join(support, "AGENTS.md");
  take(existsSync(own) ? own : join(home, ".graphcode", "AGENTS.md"), false, [home, support]);
  take(join(home, ".claude", "CLAUDE.md"), true, [home]);
  take(join(home, ".copilot", "copilot-instructions.md"), false, [home]);
  if (parts.length === 0) return { files, read: [...read] };
  const text = ["The instructions the person wrote for all their chats follow. Where the project's own instructions say something else, the project's count.", ...parts].join("\n\n");
  return { text, files, read: [...read] };
}

/** Copilot's runtime loads its own file always, and CLAUDE.md from every folder above the project, but no imports. */
export function readByCopilot({ home }: HomePlace, cwd: string): string[] {
  return [join(home, ".copilot", "copilot-instructions.md"), ...(isInside(home, cwd) ? [join(home, ".claude", "CLAUDE.md")] : [])];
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
