import { existsSync } from "node:fs";
import { join } from "node:path";

/** Holds git and its helpers alone, so nothing else is found in another place than before. */
const appleGit = "/Library/Developer/CommandLineTools/usr/libexec/git-core";

/**
 * The PATH with which git works inside Antigravity's sandbox, or undefined when it can stay as it is.
 * `/usr/bin/git` only leads to the real one, and first reads which Xcode is chosen, which the
 * sandbox forbids.
 */
export function pathForGit(path = "", { git = appleGit, stub = "/usr/bin" } = {}): string | undefined {
  const folders = path.split(":");
  const first = folders.findIndex((folder) => existsSync(join(folder, "git")));
  if (folders[first] !== stub || !existsSync(join(git, "git"))) return undefined;
  return folders.toSpliced(first, 0, git).join(":");
}
