// The strict reading of one report. Anything that is not exactly what the app sends is refused
// whole, so a field added to the app by mistake is never stored.

// CLISessionBackendKind's raw values. UsageReportTests.swift compares the two lists.
export const BACKENDS = [
  "claudeCode",
  "copilotCLI",
  "codex",
  "openCode",
  "pi",
  "antigravity",
  "nod",
];

const FIELDS = ["v", "os", "channel", "firstThisWeek", "firstThisMonth", "created"];
const VERSION = /^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}(-beta[0-9]{1,3})?$/;
const OS = /^macos-[1-9][0-9]$/;
const CHANNELS = ["stable", "beta"];

export const MAX_BODY_BYTES = 1024;
export const MAX_LOOPS_PER_BACKEND = 1000;

const isPlainObject = (value) =>
  typeof value === "object" && value !== null && !Array.isArray(value);

/** Returns the report, or null when it is not one. */
export function parseReport(text) {
  let body;
  try {
    body = JSON.parse(text);
  } catch {
    return null;
  }
  if (!isPlainObject(body)) return null;
  const keys = Object.keys(body);
  if (keys.length !== FIELDS.length || !keys.every((key) => FIELDS.includes(key))) return null;

  const { v, os, channel, firstThisWeek, firstThisMonth, created } = body;
  if (typeof v !== "string" || !VERSION.test(v)) return null;
  if (typeof os !== "string" || !OS.test(os)) return null;
  if (!CHANNELS.includes(channel)) return null;
  if (typeof firstThisWeek !== "boolean" || typeof firstThisMonth !== "boolean") return null;
  if (!isPlainObject(created)) return null;
  for (const [backend, count] of Object.entries(created)) {
    if (!BACKENDS.includes(backend)) return null;
    if (!Number.isInteger(count) || count < 0 || count > MAX_LOOPS_PER_BACKEND) return null;
  }
  return { v, os, channel, firstThisWeek, firstThisMonth, created };
}
