import { readOr } from "./codexApprovals";
import type { FileEdit } from "./engine";

/** One file of a Codex `apply_patch`, as `fileChange` items report it. */
export interface CodexChange {
  path: string;
  kind: { type: "add" } | { type: "delete" } | { type: "update"; move_path?: string | null };
  diff: string;
}

/**
 * What the change leaves on disk, worked out from the files as they are now. Undefined when
 * that is not certain: what Nod shows must be what Codex writes.
 */
export function editsOf(change: CodexChange): FileEdit[] | undefined {
  const { path, kind } = change;
  switch (kind.type) {
    case "add":
      return [{ path, after: change.diff }];
    case "delete":
      return [{ path, after: undefined }];
    case "update": {
      const to = kind.move_path || undefined;
      const suffix = `\n\nMoved to: ${to}`;
      if (to && !change.diff.endsWith(suffix)) return undefined;
      const after = applyUnified(readOr(path), to ? change.diff.slice(0, -suffix.length) : change.diff);
      if (after === undefined) return undefined;
      return to && to !== path ? [{ path, after: undefined }, { path: to, after }] : [{ path, after }];
    }
    default:
      return undefined;
  }
}

/** Applies a unified diff exactly where it says, or not at all. */
export function applyUnified(before: string | undefined, diff: string): string | undefined {
  if (before === undefined) return undefined;
  if (diff === "") return before;
  const old = before.match(/[^\n]*\n|[^\n]+$/g) ?? [];
  const out: string[] = [];
  const lines = diff.match(/[^\n]*\n|[^\n]+$/g) ?? [];
  let at = 0;
  let i = 0;
  while (i < lines.length) {
    const header = /^@@ -(\d+)(?:,(\d+))? \+\d+(?:,(\d+))? @@/.exec(lines[i]!);
    if (!header) return undefined;
    i += 1;
    let oldLeft = Number(header[2] ?? 1);
    let newLeft = Number(header[3] ?? 1);
    // A hunk that removes nothing names the line it comes after.
    const start = oldLeft === 0 ? Number(header[1]) : Number(header[1]) - 1;
    if (start < at || start > old.length) return undefined;
    out.push(...old.slice(at, start));
    at = start;
    while (oldLeft > 0 || newLeft > 0) {
      const line = lines[i];
      if (line === undefined) return undefined;
      const isUnended = lines[i + 1]?.startsWith("\\ No newline") ?? false;
      const text = isUnended ? line.slice(1).replace(/\n$/, "") : line.slice(1);
      switch (line[0]) {
        case " ":
        case "-":
          if (old[at] !== text) return undefined;
          at += 1;
          oldLeft -= 1;
          if (line[0] === " ") {
            out.push(text);
            newLeft -= 1;
          }
          break;
        case "+":
          out.push(text);
          newLeft -= 1;
          break;
        default:
          return undefined;
      }
      i += isUnended ? 2 : 1;
    }
    if (oldLeft < 0 || newLeft < 0) return undefined;
  }
  return out.concat(old.slice(at)).join("");
}
