const value = String.raw`(?:"[^"]*"|'[^']*'|\\.|[^\s;&|"'\\$\x60]|\$(?!\())*`;
const before = new RegExp(String.raw`^(?:[A-Za-z_]\w*=${value}\s+|cd\s+${value}\s*(?:&&|;)\s*)`);

/** The program of a command and its first plain word, as in "bun run". Nothing else of it, since a secret can stand anywhere. */
export function namedCommand(command: string): string {
  let rest = command.replace(/\\\r?\n/g, " ").replace(/^(?:\s*#[^\n]*(?:\n|$)|\s+)+/, "");
  for (let found = before.exec(rest); found; found = before.exec(rest)) rest = rest.slice(found[0].length);
  const [first = "", ...more] = rest.split(/[\n\r;|]+|(?<!>)&+/);
  const [path = "", word = ""] = first.trim().split(/\s+/);
  const program = path.split("/").at(-1)!;
  if (!/^[\w.+-]{1,40}$/.test(program)) return "A command";
  const isPlain = /^[a-z][a-z:-]{0,19}$/.test(word) && !/^(echo|printf|export|set)$/.test(program);
  return (isPlain ? `${program} ${word}` : program) + (more.some((one) => one.trim()) ? " …" : "");
}
