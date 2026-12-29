import { createHash } from "node:crypto";
import { readdirSync, readFileSync } from "node:fs";
import { join } from "node:path";

/**
 * Names the program by what it is built from, so the same sources have the same name on every
 * machine. Runs while Bun builds (a macro, see `program.ts`), when the sources are there.
 */
export function programID(root = join(import.meta.dir, "..")): string {
  const sources = readdirSync(join(root, "src"), { recursive: true, encoding: "utf8" })
    .filter((file) => file.endsWith(".ts"))
    .map((file) => join("src", file));
  const hash = createHash("sha256");
  for (const file of [...sources, "bun.lock", "package.json"].sort()) hash.update(`${file}\0`).update(readFileSync(join(root, file))).update("\0");
  return hash.digest("hex").slice(0, 16);
}
