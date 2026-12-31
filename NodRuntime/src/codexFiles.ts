import { readdirSync, readFileSync, statSync } from "node:fs";
import { join } from "node:path";

/**
 * The conversation that ended with this turn, from the files Codex keeps. The id of a turn is Codex's own, and
 * a copy of a conversation only names it. Undefined unless exactly one file has it.
 */
export function conversationOf(turnID: string, home: string): string | undefined {
  const begun = startOf(turnID);
  if (begun === undefined) return undefined;
  const found = files(join(home, "sessions"))
    .filter((path) => (statSync(path, { throwIfNoEntry: false })?.mtimeMs ?? 0) >= begun - 60_000)
    .flatMap((path) => read(path, turnID) ?? []);
  return found.length === 1 ? found[0] : undefined;
}

/** Codex's ids begin with the time they were made. */
function startOf(id: string): number | undefined {
  return /^[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(id) ? parseInt(id.replaceAll("-", "").slice(0, 12), 16) : undefined;
}

function files(folder: string): string[] {
  try {
    return readdirSync(folder, { recursive: true, encoding: "utf8" }).filter((name) => /rollout-[^/\\]*\.jsonl$/.test(name)).map((name) => join(folder, name));
  } catch {
    return [];
  }
}

function read(path: string, turnID: string): string | undefined {
  try {
    const bytes = readFileSync(path);
    if (!bytes.includes(turnID)) return undefined;
    const lines = bytes.toString("utf8").split("\n");
    const { type, payload } = JSON.parse(lines[0]!);
    const last = lines.findLast((line) => line.includes('"turn_context"') && JSON.parse(line).type === "turn_context");
    const isLast = last !== undefined && JSON.parse(last).payload?.turn_id === turnID;
    return type === "session_meta" && typeof payload?.id === "string" && isLast ? payload.id : undefined;
  } catch {
    return undefined;
  }
}
