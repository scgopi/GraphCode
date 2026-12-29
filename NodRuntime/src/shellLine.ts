export interface Word {
  text: string;
  /** Holds a wildcard the shell would fill in. */
  isOpen: boolean;
  /** Where it stands in the line, with its quotes. */
  start: number;
  end: number;
}

export interface Part {
  words: Word[];
  /** What stands before this part. */
  after?: "|" | "&&" | "||" | ";";
}

const silenced = /(?:[12]?>>?|&>>?)[ \t]*\/dev\/null(?=$|[ \t;|&\n])|[12]?>&[12](?=$|[ \t;|&\n])/y;
const place = /@\{[\w./+-]+\}|\^\{(tree|commit|tag|object)?\}/y;

/**
 * The parts of a command line, when every one of them is plain words. Undefined for all that a
 * shell would work out first, or that writes: substitutions, variables but `$HOME`, assignments
 * in front, background jobs, redirections other than to nowhere, comments, and signs that look
 * like a space and are none. A quoted word that goes on over a line's end is one of these too,
 * unless `hasLongWords`.
 */
export function plainParts(line: string, home: string, hasLongWords = false): Part[] | undefined {
  if (line.length > 8000 || /[^\P{Cc}\t\n]|[^\P{Z} ]|\p{Cf}|\p{Co}|\p{Cs}/u.test(line)) return undefined;
  if (!/^\/[\w./-]+$/.test(home)) return undefined;
  const parts: Part[] = [];
  let part: Part = { words: [] };
  let word: Word | undefined;
  let i = 0;
  let start = 0;
  const add = (text: string) => {
    word ??= { text: "", isOpen: false, start, end: 0 };
    word.text += text;
  };
  const endWord = () => {
    if (word) part.words.push({ ...word, end: i });
    word = undefined;
  };
  const next = (after: Part["after"]): boolean => {
    endWord();
    if (part.words.length === 0) return after === ";" && parts.length === 0;
    parts.push(part);
    part = { words: [], after };
    return true;
  };
  const expansion = (at: number): string | undefined => /^\$(HOME\b|\{HOME\})(?=$|[/\s"';|&])/.exec(line.slice(at, at + 9))?.[0];

  for (; i < line.length; i++) {
    const c = line[i]!;
    if (!word) start = i;
    if (c === "'") {
      const end = line.indexOf("'", i + 1);
      if (end < 0 || (!hasLongWords && line.slice(i, end).includes("\n"))) return undefined;
      add(line.slice(i + 1, end));
      i = end;
    } else if (c === '"') {
      add("");
      for (i += 1; line[i] !== '"'; i++) {
        const inner = line[i];
        if (inner === undefined || (inner === "\n" && !hasLongWords) || inner === "`") return undefined;
        if (inner === "\\") {
          const escaped = line[i + 1];
          if (escaped === undefined || escaped === "\n") return undefined;
          if (/["\\$`]/.test(escaped)) i += 1;
          add(/["\\$`]/.test(escaped) ? escaped : inner);
        } else if (inner === "$") {
          const known = expansion(i);
          if (known) {
            add(home);
            i += known.length - 1;
          } else if (/["| ]/.test(line[i + 1] ?? "")) add("$");
          else return undefined;
        } else add(inner);
      }
    } else if (c === "\\") {
      const escaped = line[++i];
      if (escaped === undefined) return undefined;
      // The shell takes both signs out, and the line goes on.
      if (escaped !== "\n") add(escaped);
    } else if (c === " " || c === "\t") endWord();
    else if (c === "\n" || c === ";") {
      if (part.words.length === 0 && !word) {
        if (c === "\n" && (part.after === ";" || part.after === undefined)) continue;
        return undefined;
      }
      if (line[i + 1] === ";") return undefined;
      next(";");
    } else {
      if (!word) {
        silenced.lastIndex = i;
        const quiet = silenced.exec(line);
        if (quiet) {
          i += quiet[0].length - 1;
          continue;
        }
      }
      if (c === "|" || c === "&") {
        const isDouble = line[i + 1] === c;
        if (c === "&" && !isDouble) return undefined;
        if (!isDouble && line[i + 1] === "&") return undefined;
        if (!next(isDouble ? (c === "|" ? "||" : "&&") : "|")) return undefined;
        if (isDouble) i += 1;
      } else if (c === "$") {
        const known = word ? undefined : expansion(i);
        if (known) {
          add(home);
          i += known.length - 1;
        } else if (line.startsWith("$?", i)) {
          add("0");
          i += 1;
        } else return undefined;
      } else if (c === "~" && !word) {
        if (!/^~(?=$|[/\s;|&])/.test(line.slice(i, i + 2))) return undefined;
        add(home);
      } else if ((c === "@" || (c === "^" && word)) && ((place.lastIndex = i), place.test(line))) {
        add(line.slice(i, place.lastIndex));
        i = place.lastIndex - 1;
      } else if (/[<>(){}`]/.test(c) || (!word && /[=#]/.test(c))) return undefined;
      else {
        add(c);
        if (/[*?[]/.test(c)) word!.isOpen = true;
      }
    }
  }
  endWord();
  if (part.words.length > 0) parts.push(part);
  else if (part.after !== ";") return undefined;
  if (parts.some(({ words }) => words[0]!.isOpen && words[0]!.text !== "[")) return undefined;
  if (parts.some(({ words }) => /^\w+\+?=/.test(words[0]!.text) || words[0]!.text === "!")) return undefined;
  return parts;
}
