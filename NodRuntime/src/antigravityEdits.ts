import { existsSync } from "node:fs";
import { resolve } from "node:path";
import { readOr } from "./codexApprovals";
import type { FileEdit } from "./engine";

type Args = Record<string, any>;

/** Why an edit cannot be made as asked, in words for the agent. */
export class NoSuchEdit extends Error {}

function text(value: unknown): string {
  if (typeof value !== "string") throw new NoSuchEdit("This edit is not complete, so it was not made.");
  return value;
}

/** What an edit leaves on disk. Only one whose text is there exactly once is taken, so that the person reviews what will be written. */
export function planned(tool: string, args: Args, cwd: string): FileEdit {
  const name = text(args.Path);
  if (name.startsWith("~")) throw new NoSuchEdit("Write the whole path, without ~.");
  const path = resolve(cwd, name.replace(/^file:\/\//, ""));
  const before = readOr(path);
  if (tool === "write_file") {
    const content = text(args.Content);
    if (args.Append) return { path, after: (before ?? "") + content };
    if (!args.Overwrite && existsSync(path)) throw new NoSuchEdit(`${path} is there already, so it was not written. Change it with edit_file, or set Overwrite.`);
    return { path, after: content };
  }
  if (before === undefined) throw new NoSuchEdit(`${path} cannot be read, so it was not changed.`);
  const edits: Args[] = Array.isArray(args.Edits) ? args.Edits : [args];
  let after = before;
  for (const { Target, Replacement } of edits) {
    const [target, replacement] = [text(Target), text(Replacement)];
    const at = target ? after.indexOf(target) : -1;
    if (at < 0) throw new NoSuchEdit("Target is not in the file exactly as written, so nothing was changed. Read the file again and copy the text exactly, with its indentation.");
    if (after.indexOf(target, at + 1) >= 0) throw new NoSuchEdit("Target is in the file more than once, so nothing was changed. Add lines around it.");
    after = after.slice(0, at) + replacement + after.slice(at + target.length);
  }
  return { path, after };
}
