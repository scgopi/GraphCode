import { existsSync, readdirSync, readFileSync, realpathSync, statSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { isInside } from "./permissions";

interface Names {
  main: string;
  files: string[];
  rules: string;
}

const forClaude: Names = { main: "CLAUDE.md", files: ["CLAUDE.md", ".claude/CLAUDE.md"], rules: ".claude/rules" };
export const forAntigravity: Names = { main: "AGENTS.md", files: ["AGENTS.md"], rules: ".agents/rules" };

/** Codex reads these itself. */
export const forCodex: Names = { main: "AGENTS.md", files: ["AGENTS.override.md", "AGENTS.md"], rules: ".agents/rules" };

/**
 * The CLAUDE.md files Claude Code would load for `cwd`, topmost folder first, with their rules
 * and `@` imports. Nod reads them, because Claude Code only does together with the settings.
 */
export function projectWords(cwd: string, names = forClaude, alreadyRead: string[] = []): string {
  const folders = [resolve(cwd)];
  while (dirname(folders[0]!) !== folders[0]) folders.unshift(dirname(folders[0]!));
  const repository = folders.findLast((folder) => existsSync(join(folder, ".git"))) ?? resolve(cwd);
  const seen = new Set<string>(alreadyRead);
  const parts: string[] = [];

  /** A link may lead anywhere, and these words are sent to the model without a question. */
  const add = (file: string, within: string) => {
    let text: string;
    let real: string;
    try {
      real = realpathSync(file);
      if (seen.has(real) || !isInside(within, real) || !statSync(real).isFile()) return;
      text = readFileSync(real, "utf8");
    } catch {
      return;
    }
    seen.add(real);
    parts.push(`Contents of ${file}:\n\n${text.trim()}`);
    for (const [, name] of text.matchAll(/(?:^|\s)@([^\s`]+)/g)) add(resolve(dirname(file), name!), repository);
  };

  for (const folder of folders) {
    const within = isInside(repository, folder) ? repository : folder;
    for (const name of [...names.files, ...rules(folder, names.rules), names.main.replace(".md", ".local.md")]) add(join(folder, name), within);
  }
  if (parts.length === 0) return "";
  return [
    `The instructions people wrote for you in this project follow. A rule that begins with \`paths\` is only for those files. A folder below this one may have ${names.main === "CLAUDE.md" ? "a" : "an"} ${names.main} of its own: read it before you work there.`,
    ...parts,
  ].join("\n\n");
}

/** What Codex takes of a project at most. */
const MOST_OF_CODEX = 32 * 1024;

/**
 * Codex can only leave out all files of a project. When one of them leads to a file that is
 * switched off, these are the words of the others, as Codex would find them. Otherwise undefined.
 */
export function codexWordsWithout(files: string[], cwd: string): string | undefined {
  const folders = [resolve(cwd)];
  while (!existsSync(join(folders[0]!, ".git")) && dirname(folders[0]!) !== folders[0]) folders.unshift(dirname(folders[0]!));
  const all = existsSync(join(folders[0]!, ".git")) ? folders : [resolve(cwd)];
  const found = all.flatMap((folder) => {
    const file = forCodex.files.map((name) => join(folder, name)).find((path) => statSync(path, { throwIfNoEntry: false })?.isFile());
    return file ? [{ file, real: realpathSync(file) }] : [];
  });
  if (!found.some(({ real }) => files.includes(real))) return undefined;
  let left = MOST_OF_CODEX;
  const parts = found.filter(({ real }) => !files.includes(real)).flatMap(({ file, real }) => {
    const bytes = readFileSync(real).subarray(0, left);
    left -= bytes.length;
    const words = bytes.toString("utf8").trim();
    return words ? [`Contents of ${file}:\n\n${words}`] : [];
  });
  return parts.length > 0 ? ["The instructions people wrote for you in this project follow.", ...parts].join("\n\n") : "";
}

function rules(folder: string, place: string): string[] {
  try {
    const names = readdirSync(join(folder, place), { recursive: true, encoding: "utf8" });
    return names.filter((name) => name.endsWith(".md")).sort().map((name) => join(place, name));
  } catch {
    return [];
  }
}
