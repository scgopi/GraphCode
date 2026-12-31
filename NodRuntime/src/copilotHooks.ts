import { mkdirSync, mkdtempSync, rmdirSync, unlinkSync, writeFileSync } from "node:fs";
import { basename, join, resolve } from "node:path";
import type { CopilotClient } from "@microsoft/copilot-sdk";
import { isInside } from "./permissions";
import type { ToolIntent } from "./permissions";

export type Hook = Record<string, unknown>;
/** What a file with hooks says. Those from the settings have no folder. */
export interface HookFile {
  folder?: string;
  content: Record<string, unknown>;
}

const list = (value: unknown): Hook[] => (Array.isArray(value) ? value.filter((one) => one && typeof one === "object") : []);
const hooksOf = ({ content }: HookFile) => Object.entries((content.hooks ?? {}) as object);

/** The hooks for an event, in one form, whichever of the two ways they are written. */
export function hooksFor(file: HookFile, event: string): Hook[] {
  const own = (hook: Hook) => ({ type: "command", bash: hook.command, powershell: hook.command, ...hook });
  return hooksOf(file).flatMap(([written, value]) => {
    if (written === event) return list(value).map(own);
    if (written.charAt(0).toLowerCase() + written.slice(1) !== event) return [];
    return list(value).flatMap((one) => ("hooks" in one ? list(one.hooks).map((hook) => ({ matcher: one.matcher, ...hook })) : [one])).map((hook) => ({ ...own(hook), _vsCodeCompat: written }));
  });
}

/** Each hook as if its file had no other. */
function apart(file: HookFile): { file: HookFile; hook: Hook; alone: object }[] {
  const only = (written: string, one: Hook) => ({ ...file.content, hooks: { [written]: [one] } });
  return hooksOf(file).flatMap(([written, value]) =>
    list(value).flatMap((one) => ("hooks" in one ? list(one.hooks).map((hook) => ({ file, hook, alone: only(written, { ...one, hooks: [hook] }) })) : [{ file, hook: one, alone: only(written, one) }])),
  );
}

function without(file: HookFile, left: Set<Hook>): HookFile {
  const stays = (hook: Hook) => !left.has(hook);
  const hooks = hooksOf(file).map(([written, value]) => [written, list(value).filter(stays).map((one) => ("hooks" in one ? { ...one, hooks: list(one.hooks).filter(stays) } : one)).filter((one) => !("hooks" in one) || list(one.hooks).length > 0)]);
  return { ...file, content: { ...file.content, hooks: Object.fromEntries(hooks) } };
}

/** Puts these into a new folder below `place`, for Copilot to read. */
export function lend(place: string, contents: object[]): { folder: string; takeAway: () => void } {
  mkdirSync(place, { recursive: true, mode: 0o700 });
  const folder = mkdtempSync(join(place, "start-"));
  const files = contents.map((_, at) => join(folder, `${at}.json`));
  const takeAway = () => {
    try {
      for (const file of files) unlinkSync(file);
      rmdirSync(folder);
    } catch {}
  };
  try {
    files.forEach((file, at) => writeFileSync(file, JSON.stringify(contents[at]), { mode: 0o600 }));
  } catch (error) {
    takeAway();
    throw error;
  }
  return { folder, takeAway };
}

/**
 * These files without the hooks that Copilot calls switched off, or leaves out as not valid. Copilot tells that of
 * a whole file only by a key of its own, so it is asked about each hook as a file by itself. It must then name the
 * same hooks as for the person's files. Otherwise nobody knows which of them count.
 * `hasOff`: one in a folder is switched off.
 */
export async function onlyHeard(client: CopilotClient, files: HookFile[], place: string): Promise<{ files: HookFile[]; hasOff: boolean }> {
  const all = files.flatMap(apart);
  const { folder, takeAway } = all.length > 0 ? lend(place, all.map(({ alone }) => alone)) : { folder: undefined, takeAway: () => {} };
  const { hooks: rows } = await client.rpc.hooks.discover(folder ? { hookDirectories: [folder] } : {}).finally(takeAway);
  const lentAs = folder && new RegExp(`/${basename(folder)}/(\\d+)\\.json$`);
  const own = rows.map((row) => ({ row, from: all[Number((lentAs && lentAs.exec(row.definitionFileUri ?? ""))?.[1] ?? -1)] }));
  const named = (some: typeof own) => some.map(({ row: { hookType, disableKey, enabled } }) => `${hookType} ${disableKey} ${enabled}`).sort().join("\n");
  const theirs = own.filter(({ row, from }) => !from && row.origin === "user" && !row.pluginId);
  const ours = own.filter(({ from }) => from);
  if (named(theirs) !== named(ours)) throw new Error("Copilot names other ones than Nod found");
  const isOn = new Map(own.map(({ row, from }) => [from?.hook, row.enabled]));
  const left = new Set(all.filter(({ hook }) => !isOn.get(hook)).map(({ hook }) => hook));
  return { files: files.map((file) => without(file, left)), hasOff: all.some(({ file, hook }) => file.folder && isOn.get(hook) === false) };
}

/** Copilot names a hook the folder of its file, and one from the settings none. Those that Nod hands on are in a folder that is soon gone. */
export function withFolder({ folder, content }: HookFile): object {
  const quoted = folder && `'${folder.replaceAll("'", "'\\''")}'`;
  const inShell = quoted ? `export COPILOT_HOOK_DIR=${quoted}` : "unset COPILOT_HOOK_DIR";
  const isWindows = process.platform === "win32";
  const change = (hook: Hook): Hook => {
    if ("hooks" in hook) return { ...hook, hooks: list(hook.hooks).map(change) };
    const changed = { ...hook };
    for (const key of isWindows ? ["bash"] : ["bash", "command"]) if (hook[key] && typeof hook[key] === "string") changed[key] = `${inShell}\n${hook[key]}`;
    if (hook.powershell && typeof hook.powershell === "string") changed.powershell = `$env:COPILOT_HOOK_DIR = ${folder ? `'${folder.replaceAll("'", "''")}'` : "$null"}\n${hook.powershell}`;
    // Not through `env`, which takes a path with "=" in it for a variable.
    if (!isWindows && hook.exec) Object.assign(changed, { exec: "/bin/sh", args: ["-c", `${inShell}\nexec "$0" "$@"`, hook.exec, ...((hook.args as string[] | undefined) ?? [])] });
    return changed;
  };
  return { ...content, hooks: Object.fromEntries(hooksOf({ content }).map(([event, value]) => [event, list(value).map(change)])) };
}

/** Copilot's own tools that change nothing and tell nobody anything, or whose steps are asked about by themselves. */
const harmless = new Set(["ask_user", "list_agents", "read_agent", "write_agent", "task", "list_bash", "read_bash", "stop_bash", "list_powershell", "read_powershell", "stop_powershell", "sql", "report_intent", "fetch_copilot_cli_documentation"]);
const readers = new Set(["view", "grep", "glob", "rg"]);

/** A path with another line end in it does not match: Copilot reads on there. */
const patchFile = /^(?:(?:add|update|delete) file|move to):\s*(\S.*)$/i;
const patchFrame = /^(?:(?:begin|end) patch|end of file)\s*$/i;

/** What to ask the person about a tool of Copilot's own where a hook's yes must not be enough. Undefined for a step that nobody has to be asked about, and empty for a patch whose files are not certain. */
export function stepToAsk(tool: string, args: unknown, cwd: string): ToolIntent[] | undefined {
  if (harmless.has(tool)) return undefined;
  const { path, paths } = (args ?? {}) as { path?: unknown; paths?: unknown };
  if (readers.has(tool)) {
    const named = [path, paths].flat().filter((one) => one !== undefined);
    if (named.every((one) => typeof one === "string" && isInside(cwd, one)) && (tool !== "view" || named.length > 0)) return undefined;
    return [{ kind: "read", what: `Look at ${named.map(String).join(", ") || "a file"}` }];
  }
  if ((tool === "create" || tool === "edit") && typeof path === "string") return [{ kind: "edit", path: resolve(cwd, path) }];
  if (tool === "apply_patch") {
    const text = typeof args === "string" ? args : Object.values((args ?? {}) as object).filter((one) => typeof one === "string").join("\n");
    // Copilot also ends a line at a carriage return alone.
    const lines = text.split(/\r\n?|\n/).filter((line) => /^\s*\*\*\*/.test(line)).map((line) => line.trim().slice(3).trim()).filter((line) => !patchFrame.test(line));
    const files = lines.map((line) => patchFile.exec(line)?.[1]);
    if (!files.every((file) => file !== undefined)) return [];
    const edits = [...new Set(files)].map((file): ToolIntent => ({ kind: "edit", path: resolve(cwd, file) }));
    return edits.length > 0 && /[^\P{Cc}\t\r\n]/u.test(text) ? [...edits, { kind: "read", what: "Use a patch with hidden control characters in it" }] : edits;
  }
  return [{ kind: "read", what: `Use the tool ${tool}` }];
}
