import type { ModelListing } from "./engine";
import { efforts, type NodEffort } from "./protocol";

/** What a chat thinks on when nobody picked or saved a level, if its model offers it. This is the only place that says so. */
export const DEFAULT_LEVEL: NodEffort | undefined = "medium";

/** The picked level, or the nearest lower one the model offers. */
export function levelFor(picked: NodEffort | undefined, offered: readonly NodEffort[]): NodEffort | undefined {
  if (!picked) return DEFAULT_LEVEL && offered.includes(DEFAULT_LEVEL) ? DEFAULT_LEVEL : undefined;
  return efforts.slice(0, efforts.indexOf(picked) + 1).findLast((level) => offered.includes(level));
}

/** 0.1.94-beta2 to beta4 drop a whole record over a level they do not know, so the old fields say no more than this. */
const known = efforts.slice(0, 3);

export function olderLevel(level: NodEffort): NodEffort {
  return known.includes(level) ? level : "high";
}

export function olderLevels(levels: readonly NodEffort[]): NodEffort[] {
  return known.filter((level) => levels.includes(level));
}

/** Told to the app, so that it needs no rule of its own. */
export function withDefaultLevel(model: ModelListing): ModelListing {
  const defaultLevel = levelFor(undefined, model.levels ?? []);
  return { ...model, ...(defaultLevel ? { defaultLevel } : {}) };
}

/** What `--list-models` says. Apps before 0.1.94-beta8 offer all of `models`, so those the person cannot use stand apart. */
export function listed(models: ModelListing[] | undefined) {
  const unavailable = (models ?? []).filter((model) => model.leftOut).map(({ id, name, category }) => ({ id, name, category }));
  return { models: models?.filter((model) => !model.leftOut).map(withDefaultLevel) ?? null, ...(unavailable.length > 0 ? { unavailable } : {}) };
}
