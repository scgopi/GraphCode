import { randomUUID } from "node:crypto";
import { chmodSync, existsSync, lstatSync, mkdirSync, readdirSync, readFileSync, renameSync, rmSync, statSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { isInOneOf } from "./ownFolders";
import { realPath } from "./permissions";
import { supportDirectory } from "./settings";

export const nodAntigravityHome = (): string => join(supportDirectory(), "nod", "antigravity");

/** The tools Nod's agent has. Leaving one out does not keep it from being called: the gate does that. */
const tools = ["read_file", "write_file", "edit_file", "run_command", "manage_task", "ask_question"];

const common = { agentMode: "", enableTerminalSandbox: false, useG1Credits: false };

const settings = {
  toolPermission: "strict",
  ...common,
  permissions: { allow: [], deny: [], ask: ["command(*)", "write_file(*)", "mcp(*)", "read_url(*)", "execute_url(*)"] },
};

/** Holds Antigravity's own rules, for a start in Auto alone. Any other start finds the strict ones. */
export const OWN_RULES = "auto";

/** Antigravity goes on without a hook that fails, so what stands in for Nod's answer is a refusal. */
const GATE = `#!/bin/sh
/usr/bin/curl -q -s -f --noproxy '*' --max-time 86000 -H "authorization: $NOD_GATE_KEY" --data-binary @- "$NOD_GATE_URL" ||
  echo '{"decision":"deny","reason":"Nod did not answer, so this was not done."}'
`;

/** Places in Nod's folder where Antigravity would find more tool servers, hooks, rules or agents. */
const neverHere = [
  "mcp_config.json",
  "GEMINI.md",
  "AGENTS.md",
  "antigravity-cli/mcp_config.json",
  "antigravity-cli/plugins",
  "antigravity-cli/skills",
  ...["mcp_config.json", "plugins", "skills"].map((name) => `antigravity-cli/${OWN_RULES}/${name}`),
  "config/mcp_config.json",
  "config/hooks.json",
  "config/agents.json",
  "config/plugins",
  "config/skills",
  "config/rules",
  "config/AGENTS.md",
  "config/GEMINI.md",
];

/** A folder of Nod's own for Antigravity: its settings, its agent, the hook every tool waits at, and the conversations. */
export class AntigravityHome {
  /**
   * New at each start: an agent of the same name in the project would take the place of this
   * one, and with it the hook.
   */
  readonly agent = `nod-${randomUUID().replaceAll("-", "")}`;
  /** Where the program is started. It counts as part of the workspace, so it is not the folder above. */
  readonly empty: string;
  private readonly files: Record<string, string>;

  constructor(readonly path = nodAntigravityHome()) {
    this.empty = join(path, "empty");
    const gate = join(path, "nod", "gate.sh");
    const hook = [{ type: "command", command: `'${gate.replaceAll("'", `'\\''`)}'`, timeout: 86_400 }];
    this.files = {
      "antigravity-cli/settings.json": JSON.stringify(settings, null, 2),
      [`antigravity-cli/${OWN_RULES}/settings.json`]: JSON.stringify(common, null, 2),
      "config/config.json": JSON.stringify({ plugins: { swarm: { enabled: false } } }, null, 2),
      "nod/gate.sh": GATE,
      "nod/hooks.json": JSON.stringify({ nod: { PreInvocation: hook, PreToolUse: [{ matcher: "", hooks: hook }] } }, null, 2),
      [`config/agents/${this.agent}.md`]: `---
name: ${this.agent}
description: The agent of a chat in GraphCode.
mainAgent: true
subagent: false
inheritCustomizations: false
hooks:
  - ${JSON.stringify(join(path, "nod", "hooks.json"))}
commandExecutionPolicy: "off"
tools:
${tools.map((tool) => `  - ${tool}`).join("\n")}
---
You are the coding agent of a chat in GraphCode.
`,
    };
  }

  prepare(): void {
    mkdirSync(this.path, { recursive: true });
    chmodSync(this.path, 0o700);
    for (const name of neverHere) if (!isBlank(join(this.path, name))) rmSync(join(this.path, name), { recursive: true, force: true });
    if (!isBlank(this.empty)) rmSync(this.empty, { recursive: true, force: true });
    mkdirSync(this.empty, { recursive: true });
    this.sweep();
    for (const [name, content] of Object.entries(this.files)) {
      if (holds(join(this.path, name), content)) continue;
      const file = join(this.path, name);
      const fresh = `${file}.${randomUUID()}`;
      mkdirSync(dirname(file), { recursive: true });
      writeFileSync(fresh, content, { mode: name.endsWith(".sh") ? 0o700 : 0o600 });
      renameSync(fresh, file);
    }
  }

  /** What stands in the way of a message, in words for the person. Antigravity reads all of this again at each one. */
  problem(): string | undefined {
    const changed = Object.entries(this.files).find(([name, content]) => !holds(join(this.path, name), content))?.[0];
    const added = [...neverHere, "empty"].find((name) => !isBlank(join(this.path, name)));
    const file = changed ?? added;
    return file && `Nod’s own settings for Antigravity were changed (${join(this.path, file)}), so it might act without asking you. Nod did not send your message. Send it again to go on with Nod’s settings.`;
  }

  /** Conversations of Nod's own that nobody will open again. */
  forget(conversation: string): void {
    if (!/^[\w-]+$/.test(conversation)) return;
    const folder = join(this.path, "antigravity-cli", "conversations");
    for (const name of namesIn(folder)) if (name.startsWith(conversation)) rmSync(join(folder, name), { force: true });
  }

  leave(): void {
    rmSync(join(this.path, "config", "agents", `${this.agent}.md`), { force: true });
  }

  private sweep(): void {
    const folder = join(this.path, "config", "agents");
    for (const name of namesIn(folder)) {
      const file = join(folder, name);
      const isOfAnotherChat = /^nod-[0-9a-f]{32}\.md$/.test(name) && Date.now() - lstatSync(file).mtimeMs < 7 * 86_400_000;
      if (!isOfAnotherChat) rmSync(file, { recursive: true, force: true });
    }
  }
}

function namesIn(folder: string): string[] {
  try {
    return readdirSync(folder);
  } catch {
    return [];
  }
}

function holds(file: string, content: string): boolean {
  try {
    return lstatSync(file).isFile() && readFileSync(file, "utf8") === content;
  } catch {
    return false;
  }
}

/** Not there, or without anything in it: Antigravity makes some of these itself, and leaves them empty. */
function isBlank(path: string): boolean {
  try {
    const entry = lstatSync(path);
    if (entry.isDirectory()) return readdirSync(path).length === 0;
    return entry.isFile() && entry.size === 0;
  } catch {
    return true;
  }
}

const serverFolders = [".agents", ".agent", "_agents", "_agent"];
const SERVERS = "mcp_config.json";

/** The file with which this project would start tool servers of its own, before anybody was asked. */
export function projectServers(cwd: string): string | undefined {
  const start = realPath(cwd);
  const folders = [start];
  while (!existsSync(join(folders.at(-1)!, ".git")) && dirname(folders.at(-1)!) !== folders.at(-1)) folders.push(dirname(folders.at(-1)!));
  const searched = existsSync(join(folders.at(-1)!, ".git")) ? folders : [start];
  return searched.flatMap((folder) => serverFolders.map((name) => join(folder, name, SERVERS))).find((file) => !hasNoServers(file));
}

function hasNoServers(file: string): boolean {
  try {
    if (!statSync(file, { throwIfNoEntry: false })) return true;
    const text = readFileSync(file, "utf8").trim();
    return text === "" || ["{}", '{"mcpServers":{}}'].includes(JSON.stringify(JSON.parse(text)));
  } catch {
    return false;
  }
}

/** The folder Antigravity gives the agent of this conversation for its notes. */
export const notesFolder = (home: string, conversation: string): string => join(realPath(home), "antigravity-cli", "brain", conversation, "scratch");

export function isNote(path: string, home: string, conversation: string): boolean {
  // Where the folder or something in it is a link, only the place it leads to counts.
  return /^[\w-]+$/.test(conversation) && realPath(path).startsWith(`${notesFolder(home, conversation)}/`);
}

/** Whether a change to this file would change what Antigravity may do. */
export function isGuarded(path: string, home: string, conversation: string): boolean {
  const real = realPath(path).toLowerCase();
  return (isInOneOf([home], path) && !isNote(path, home, conversation)) || serverFolders.some((name) => real.endsWith(`/${name}/${SERVERS}`));
}
