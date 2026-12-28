import { readFileSync } from "node:fs";
import { realPath } from "./permissions";
import { isPlainRead } from "./autoDecider";
import { touchesPrivate } from "./privatePlaces";
import type { ToolIntent } from "./permissions";

/** The words of a command line as a shell reads them; undefined when it is more than plain words. */
export function shellWords(line: string): string[] | undefined {
  const words: string[] = [];
  let word: string | undefined;
  for (let i = 0; i < line.length; i++) {
    const c = line[i]!;
    if (c === "'") {
      const end = line.indexOf("'", i + 1);
      if (end < 0) return undefined;
      word = (word ?? "") + line.slice(i + 1, end);
      i = end;
    } else if (c === '"') {
      word ??= "";
      for (i += 1; line[i] !== '"'; i++) {
        if (i >= line.length) return undefined;
        if (line[i] === "\\" && /["\\$`]/.test(line[i + 1] ?? "")) i += 1;
        word += line[i];
      }
    } else if (c === "\\") {
      if (i + 1 >= line.length) return undefined;
      word = (word ?? "") + line[++i];
    } else if (/\s/.test(c)) {
      if (word !== undefined) words.push(word);
      word = undefined;
    } else word = (word ?? "") + c;
  }
  if (word !== undefined) words.push(word);
  return words;
}

/** Codex reports the shell it wraps a command in. Any other shell than the system's stays visible. */
export function unwrap(command: string): string {
  const words = shellWords(command);
  if (words?.length === 3 && /^\/bin\/(zsh|bash|sh)$/.test(words[0]!) && /^-l?c$/.test(words[1]!)) return words[2]!;
  return command;
}

/** The command as the person reads it, with the folder when it is not the chat's own. */
export function shownCommand(command: string, cwd: string | undefined, home: string): string {
  return inFolder(unwrap(command), cwd, home);
}

export function inFolder(command: string, cwd: string | undefined, home: string): string {
  return !cwd || realPath(cwd) === realPath(home) ? command : `cd '${cwd.replaceAll("'", `'\\''`)}' && ${command}`;
}

const plainPath = String.raw`(\s+[\w./~@+][\w./~@+-]*)+`;
const linesOfFile = new RegExp(String.raw`^sed\s+-n\s+(['"]?)\d+(,\d+)?p(;\d+(,\d+)?p)*\1${plainPath}$`);

/**
 * Codex has no tool that reads a file, only commands. One that can do nothing else counts as
 * the reading other engines never ask about. Git stays a command: a project's own
 * configuration can make it start a program.
 */
export function isReading(command: string, worktree: string): boolean {
  if (touchesPrivate(command, { worktree })) return false;
  const [head = "", ...filters] = command.split("|").map((part) => part.trim());
  if (/\bgit\b/.test(command)) return false;
  if (linesOfFile.test(head)) return filters.every(isPlainRead);
  return isPlainRead(command);
}

export function commandIntent(command: string, worktree: string): ToolIntent {
  return isReading(command, worktree) ? { kind: "read" } : { kind: "shell", command, cwd: worktree };
}

export function readOr(path: string): string | undefined {
  try {
    return readFileSync(path, "utf8");
  } catch {
    return undefined;
  }
}
