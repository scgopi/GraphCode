import { homedir } from "node:os";
import { isAbsolute, join, resolve } from "node:path";
import { isInside } from "./permissions";
import { supportDirectory } from "./settings";
import { plainParts } from "./shellLine";

/** graphcode's own command, as installed for any workspace, and not one that this project brings along. */
export function isInstalledGraphcode(program: string, { projectPath, worktree, home = homedir() }: Where): boolean {
  if (program === "graphcode") return true;
  const path = program.startsWith("~/") ? join(home, program.slice(2)) : program;
  if (!isAbsolute(path) || [projectPath, worktree].some((folder) => isInside(folder, path))) return false;
  const inHome = resolve(path).startsWith(`${home}/`) ? resolve(path).slice(home.length + 1) : "";
  return /^\.graphcode(-[\w-]+)?\/bin\/graphcode$/.test(inHome) || path === join(supportDirectory(), "bin", "graphcode");
}

interface Where {
  projectPath: string;
  worktree: string;
  home?: string;
}

/** How GraphCode names its own command to an agent. Only at the start of a line, where nothing before it can have changed the variable. */
const byVariable = /^\s*(?:"\$(?:GRAPHCODE_SUPPORT_DIR|\{GRAPHCODE_SUPPORT_DIR\})\/bin\/graphcode"|\$(?:GRAPHCODE_SUPPORT_DIR|\{GRAPHCODE_SUPPORT_DIR\})\/bin\/graphcode)(?=\s)/;

function withItsPath(command: string): string {
  const path = join(supportDirectory(), "bin", "graphcode");
  return process.env.GRAPHCODE_SUPPORT_DIR === supportDirectory() && !path.includes("'") ? command.replace(byVariable, () => `'${path}'`) : command;
}

const nodeID = /^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$/i;

/**
 * Whether this line does nothing but send words to loops of this project's graph. A line the shell
 * would work out first, so that it runs or reads something, is none.
 */
export function onlySendsMessages(command: string, where: Where): boolean {
  const { projectPath, home = homedir() } = where;
  const parts = plainParts(withItsPath(command), home, true);
  if (!parts || parts.length === 0) return false;
  return parts.every(({ words }) => {
    const [program = "", noun, verb, path = "", id = "", ...text] = words.map((word) => word.text);
    return (
      !words.some((word) => word.isOpen) &&
      isInstalledGraphcode(program, where) &&
      noun === "node" &&
      verb === "send" &&
      isAbsolute(path) &&
      resolve(path) === resolve(projectPath) &&
      nodeID.test(id) &&
      text.length > 0
    );
  });
}
