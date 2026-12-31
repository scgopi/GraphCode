import { contexts, type NodContext, type NodEngineKind } from "./protocol";

/** What a new chat gets when nobody picked a size. A provider that is not here offers no choice. The app says the same in `NodEngine.usualContext`. */
export const usualContext: Partial<Record<NodEngineKind, NodContext>> = { claude: "long", copilot: "short" };

/** Long requests to these have a higher price for each token, so nobody gets Long there without picking it. `haiku` is Claude Code's name for the newest one. */
const LONG_COSTS_MORE = ["haiku", "claude-haiku-5-5"];

export const longCostsMore = (model: string | undefined) => LONG_COSTS_MORE.includes(model?.replace(/-\d{8}$/, "").replaceAll(".", "-") ?? "");

/** What is left of a size picked elsewhere (another model, a parent chat) on `model`: Long never comes along to a higher price. */
export const comesAlong = (context: NodContext | undefined, model: string | undefined) => (context === "long" && longCostsMore(model) ? undefined : context);

/** How this runtime is started with a size. No flag: an older Nod refuses one it does not know. */
export const CONTEXT_VARIABLE = "NOD_CONTEXT";

export const contextNamed = (name: unknown) => contexts.find((context) => context === name);

/** The size is for this chat only, so what the chat starts does not get to see it. */
export function takeContext(env: NodeJS.ProcessEnv = process.env): string | undefined {
  const name = env[CONTEXT_VARIABLE];
  delete env[CONTEXT_VARIABLE];
  return name;
}

/** A chat is shortened at this much of its context, or once less than `ROOM_TOKENS` are left of a large one. */
const SHORTEN_AT = 0.9;
/** A long turn needs about this much; a small context cannot spare it. */
const ROOM_TOKENS = 30_000;
const SHORTEN_AT_LEAST = 0.6;

export function isNearlyFull(used: number, window: number | undefined): boolean {
  const room = window ? 1 - ROOM_TOKENS / window : SHORTEN_AT;
  return used >= Math.min(SHORTEN_AT, Math.max(SHORTEN_AT_LEAST, room));
}

/** The smallest context that holds this many tokens without `isNearlyFull`. */
export function contextNeededFor(tokens: number): number {
  return Math.floor(Math.max(tokens / SHORTEN_AT, Math.min(tokens / SHORTEN_AT_LEAST, tokens + ROOM_TOKENS))) + 1;
}

/** Of a model's sizes, from the smallest: one that has a single size has it whatever was picked. */
export function sizeFor(context: NodContext | undefined, sizes: readonly number[] | undefined): number | undefined {
  return context === "long" ? sizes?.at(-1) : sizes?.[0];
}
