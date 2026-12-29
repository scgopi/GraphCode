import { randomUUID } from "node:crypto";

/** Numbers for what a chat asks the person. No other run of Nod gives the same one, so an answer that comes late finds nothing open. */
export function askIDs(): (kind: "p" | "q" | "c" | "h") => string {
  const run = randomUUID().slice(0, 8);
  let asked = 0;
  return (kind) => `${kind}${run}-${++asked}`;
}
