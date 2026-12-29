/** Counts who decided in one chat: `bun scripts/count-decisions.ts <events.jsonl>`. It reads that file and sends nothing. */
import { eachRecord } from "../src/logLines";
import type { NodDecisionSource, NodEventRecord } from "../src/protocol";

export function countDecisions(path: string) {
  const allowed: Partial<Record<NodDecisionSource | "unknown", number>> = {};
  const asked: typeof allowed = {};
  const reasons: Record<string, number> = {};
  let declined = 0;
  const add = (to: Record<string, number | undefined>, name: string) => (to[name] = (to[name] ?? 0) + 1);
  eachRecord<NodEventRecord>(path, new Set(["permissionDecided", "permissionAsked"]), (record) => {
    if (record.type === "permissionDecided") record.decision === "deny" ? (declined += 1) : add(allowed, record.by ?? "unknown");
    if (record.type !== "permissionAsked") return;
    add(asked, record.by ?? "unknown");
    add(reasons, record.reason.replace(/“[^”]*”/g, "“…”"));
  });
  const sum = (of: Record<string, number | undefined>) => Object.values(of).reduce<number>((all, each) => all + (each ?? 0), 0);
  const all = sum(allowed) + sum(asked) + declined;
  return { all, allowed, declined, asked, askedShare: all === 0 ? 0 : Math.round((sum(asked) / all) * 1000) / 10, reasons };
}

if (import.meta.main) {
  const path = process.argv[2];
  if (!path) throw new Error("bun scripts/count-decisions.ts <events.jsonl>");
  console.log(JSON.stringify(countDecisions(path), null, 2));
}
