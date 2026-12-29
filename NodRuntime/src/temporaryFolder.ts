import { chmodSync, existsSync, lstatSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { basename, dirname, join } from "node:path";

/** A real folder of this user that nobody else can open. */
function isOwn(path: string): boolean {
  const found = lstatSync(path);
  return found.isDirectory() && (found.mode & 0o777) === 0o700 && found.uid === process.getuid?.();
}

/**
 * The temporary folder of one chat, the same one after a restart. Nod never deletes it: the system
 * clears it like everything else in its temporary folder.
 */
export function openTemporaryFolder(stateDir: string, parent = tmpdir()): string | undefined {
  if (process.platform === "win32") return undefined;
  const saved = join(stateDir, "temporary-folder");
  try {
    const root = realpathSync(parent);
    const before = existsSync(saved) ? readFileSync(saved, "utf8").trim() : "";
    if (/^nod-\w{6}$/.test(basename(before)) && dirname(before) === root) {
      if (!existsSync(before)) mkdirSync(before, { mode: 0o700 });
      if (isOwn(before)) return before;
    }
    const made = mkdtempSync(join(root, "nod-"));
    chmodSync(made, 0o700);
    writeFileSync(saved, `${made}\n`);
    return made;
  } catch {
    return undefined;
  }
}

/** `zmx` looks for its sessions in the temporary folder, so it is told where that was. */
export function temporaryEnvironment(folder: string | undefined, before: Record<string, string | undefined> = process.env): Record<string, string> {
  if (!folder) return {};
  const sessions = before.ZMX_DIR ?? (before.XDG_RUNTIME_DIR ? join(before.XDG_RUNTIME_DIR, "zmx") : join(before.TMPDIR ?? "/tmp", `zmx-${process.getuid?.()}`));
  return { TMPDIR: folder, ZMX_DIR: sessions };
}
