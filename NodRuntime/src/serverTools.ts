import { readMarks, writeMarks } from "./hungServers";

const MOST_SERVERS = 100;
const MOST_TOOLS = 8;

/** What each tool server offered when it was last up, so that an agent can tell whether it needs one that is still starting. */
export class ServerTools {
  constructor(private readonly path: string) {}

  learn(mark: string, tools: { name: string; description?: string }[]): void {
    const text = offerOf(tools);
    const known = new Map(readMarks(this.path));
    if (known.get(mark) === text) return;
    known.delete(mark);
    writeMarks(this.path, [...known, ...(text ? [[mark, text] as const] : [])].slice(-MOST_SERVERS));
  }

  of(mark: string): string | undefined {
    const text = readMarks(this.path).find(([one]) => one === mark)?.[1];
    return typeof text === "string" ? plain(text, 400) : undefined;
  }
}

function offerOf(tools: { name: string; description?: string }[]): string {
  return tools
    .filter(({ name }) => /^[A-Za-z0-9_-]{1,40}$/.test(name))
    .slice(0, MOST_TOOLS)
    .map(({ name, description }) => [name, plain(description ?? "", 80)].filter(Boolean).join(" - "))
    .join("; ");
}

/** The words are the server's. Without signs, and letters that look like signs, they can neither end the quote they stand in nor look like a line of ours. */
function plain(text: string, most: number): string {
  const words = text.slice(0, 2000).replace(/[^\p{L}\p{N} ,.;_-]|(?![\u3005\u30FC])\p{Lm}|[\u115F\u1160\u3164\uFFA0]/gu, " ").replace(/ +/g, " ").trim();
  return Array.from(words).slice(0, most).join("").trim();
}
