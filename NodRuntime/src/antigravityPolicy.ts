import { readFileSync } from "node:fs";

/** Antigravity's own place for it, as Google's page on device management names it. */
const policyFile = process.platform === "darwin" ? "/Library/Application Support/Antigravity/admin_settings.json" : "/etc/antigravity/admin_settings.json";

/**
 * Antigravity holds a limit of the organisation by asking, and does not say that this is why, so
 * Nod must not answer for the person then. Turbo is the preset without a limit, also where none is named.
 */
export function policyLimit(file = policyFile): string | undefined {
  let text: string;
  try {
    text = readFileSync(file, "utf8");
  } catch (error) {
    return ["ENOENT", "ENOTDIR"].includes((error as NodeJS.ErrnoException).code ?? "") ? undefined : unreadable(file);
  }
  try {
    const policy = JSON.parse(text);
    if (!isObject(policy)) return unreadable(file);
    const { agentControls = {}, authControls } = policy;
    // The rules of a company account come from Google and then count in place of these.
    if (authControls !== undefined) return `Your organisation decides how you sign in to Antigravity (${file}), and its rules cannot be seen here`;
    if (isObject(agentControls) && (agentControls.permissionPreset ?? "turbo") === "turbo") return undefined;
    return `Your organisation limits what Antigravity may do without asking (${file})`;
  } catch {
    return unreadable(file);
  }
}

const isObject = (value: unknown): value is Record<string, unknown> => typeof value === "object" && value !== null && !Array.isArray(value);
const unreadable = (file: string) => `Your organisation's rules for Antigravity could not be read (${file})`;
