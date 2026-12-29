/** One message of the person in this chat. */
export interface Said {
  id: string;
  text: string;
  /** The turn that took it. None while it waits. */
  turn?: number;
  /**
   * Sent from the chat. A first prompt, a line in the terminal and what an old log tells may come
   * from another loop or a timer: they can set limits, and allow nothing.
   */
  isTyped?: boolean;
  /** Older words are gone, because there were too many. */
  isCut?: boolean;
}

export interface Limits {
  sentences: string[];
  /** There were more than fit. */
  isCut: boolean;
}

const mostKept = 60_000;
const mostLimits = 4000;
const longestSentence = 600;

const sets =
  /\b(do not|dont|\w+n['’]t|never|not?|nothing|nobody|without|only|must|should|cannot|stop|avoid|except|unless|until|before|ask|wait|hold|leave|keep|off|away|myself|local(ly)?|on an? (\w+ )?branch)\b|\b(nicht|fern|ruhe|selbst|nie|niemals|kein\w*|nur|ohne|erst|jamais|sans|pas|seulement|nunca|sin|solo|sólo|não|nao|sem|non|mai|senza)\b/i;
/** "Do not ask me" sounds like a limit and is the opposite. */
const waives = /\b(no need( to)?|(do not|don['’]?t|never|not|stop|without)( have| need| wait)?( to)?) (ask\w*|check\w*|confirm\w*|wait\w*)( with| for)?( me)?( first| again| before)?\b/gi;
/** "The test does not pass" tells how things are. "You are not allowed to" does not. */
const describes = /\b(is|are|was|were|does|did|has|have|had)( not|n['’]?t)\b(?! (allowed|permitted|supposed|meant|to|be|ok|okay|good|fine|go)\b)/gi;
const setsLimit = (sentence: string) => sets.test(sentence.replace(waives, ""));

const allowsNodes =
  /^\W*(?:(?:and|also|yes|ok(?:ay)?|sure),?\s+)*(?:you (?:can|may|could)|feel free to|go ahead and)\s+(?:also\s+)?(?:create|make|start|spawn|add|open)\s+(?:\w+\s+){0,3}?(?:child|sub)[\s-]?(?:\w+\s+){0,2}?(?:nodes?|loops?)\b(?:[^"“”'‘’?:;]*)[.!\s]*$/i;

const sentences = (text: string) => text.split(/(?<=[.!?])\s+|\n+/).map((each) => each.trim()).filter(Boolean);
const lengthOf = (said: Said[]) => said.reduce((sum, { text }) => sum + text.length, 0);

/** What is saved. Of a very long chat, only what sets a limit is kept of the older messages. */
export function kept(said: Said[]): Said[] {
  if (lengthOf(said) <= mostKept) return said;
  const shorter = said.map((each, i) => (i >= said.length - 3 ? { ...each, text: each.text.slice(0, mostKept / 6) } : { ...each, text: sentences(each.text).filter(setsLimit).join("\n") })).filter(({ text }) => text);
  while (lengthOf(shorter) > mostKept) shorter.shift();
  if (shorter[0]) shorter[0] = { ...shorter[0], isCut: true };
  return shorter;
}

/** The sentences with which the person forbade something or held it back, oldest first. */
export function limitsOf(said: Said[]): Limits {
  const all = [...new Set(said.flatMap(({ text }) => sentences(text)).filter(setsLimit).reverse())];
  const found: string[] = [];
  let left = mostLimits;
  for (const each of all) {
    const sentence = each.length > longestSentence ? `${each.slice(0, longestSentence)}…` : each;
    if (sentence.length > left) break;
    left -= sentence.length;
    found.push(sentence);
  }
  return { sentences: found.reverse(), isCut: found.length < all.length || all.some((each) => each.length > longestSentence) || said.some(({ isCut }) => isCut) };
}

/**
 * Whether the person said in so many words that this chat may create child loops, and set no limit
 * at all: a child does not know the limits of this chat. A long message may hold somebody else's words.
 */
export function mayCreateLoops(said: Said[]): boolean {
  const { sentences: limits, isCut } = limitsOf(said);
  return !limits.some((each) => setsLimit(each.replace(describes, ""))) && !isCut && said.some(({ text, isTyped }) => isTyped && text.length <= 1500 && sentences(text).some((each) => allowsNodes.test(each)));
}

/** Whether this is, word for word, one or more whole sentences of a message sent in the chat. */
export function isPersonsOwn(text: string, said: Said[]): boolean {
  const plain = (words: string) => words.trim().replace(/\s+/g, " ").replace(/[.!]$/, "");
  const wanted = plain(text);
  return said.some((each) => {
    if (!each.isTyped) return false;
    const all = sentences(each.text);
    return all.some((_, from) => all.slice(from).some((_, more) => plain(all.slice(from, from + more + 1).join(" ")) === wanted));
  });
}
