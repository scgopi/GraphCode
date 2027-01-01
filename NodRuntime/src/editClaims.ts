import { createHash } from "node:crypto";
import { linkSync, mkdirSync, readFileSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { basename, dirname, join } from "node:path";
import { splitLines } from "./diff";
import { realPath } from "./permissions";
import type { NodLines } from "./protocol";

export interface Claim {
  /** The chat's own state directory, which no other chat has. */
  chat: string;
  nodeID: string;
  isSide: boolean;
  pid: number;
  lines?: NodLines;
}

/**
 * Which chat has open edits in which file. Every chat of a workspace is a process of its own,
 * so the claims are files in the directory they share: made when an edit is about to land,
 * and gone when the turn that made them ends or its process does.
 */
export class EditClaims {
  private readonly directory: string;
  private readonly chat: string;
  private own = new Map<string, NodLines | undefined>();

  constructor(
    stateDir: string,
    worktree: string,
    private readonly nodeID: string,
    private readonly isSide: boolean,
  ) {
    this.chat = basename(stateDir);
    this.directory = join(dirname(stateDir), "edits", digest(realPath(worktree)));
  }

  /** Takes the file for this chat, or says who has it. */
  take(file: string, lines?: NodLines): Claim | undefined {
    const path = this.path(file);
    const merged = this.own.has(path) ? union(this.own.get(path), lines) : lines;
    const claim: Claim = { chat: this.chat, nodeID: this.nodeID, isSide: this.isSide, pid: process.pid, lines: merged };
    mkdirSync(this.directory, { recursive: true });
    const draft = `${path}.${process.pid}.new`;
    writeFileSync(draft, JSON.stringify(claim));
    try {
      for (let attempt = 0; attempt < 3; attempt++) {
        const holder = read(path);
        if (holder && holder.chat !== this.chat && isAlive(holder.pid)) return holder;
        if (holder?.chat === this.chat) {
          renameSync(draft, path);
        } else {
          rmSync(path, { force: true });
          // A link fails when the name is taken, so of two chats at once only one gets it.
          try {
            linkSync(draft, path);
          } catch (error) {
            if ((error as NodeJS.ErrnoException).code === "EEXIST") continue;
            throw error;
          }
        }
        this.own.set(path, merged);
        return undefined;
      }
      return read(path);
    } finally {
      rmSync(draft, { force: true });
    }
  }

  holder(file: string): Claim | undefined {
    const holder = read(this.path(file));
    return holder && holder.chat !== this.chat && isAlive(holder.pid) ? holder : undefined;
  }

  release(): void {
    for (const path of this.own.keys()) {
      if (read(path)?.chat === this.chat) rmSync(path, { force: true });
    }
    this.own.clear();
  }

  private path(file: string): string {
    return join(this.directory, `${digest(realPath(file))}.json`);
  }
}

function digest(text: string): string {
  return createHash("sha256").update(text).digest("hex").slice(0, 24);
}

function read(path: string): Claim | undefined {
  try {
    const claim = JSON.parse(readFileSync(path, "utf8")) as Claim;
    return typeof claim.chat === "string" && typeof claim.pid === "number" ? claim : undefined;
  } catch {
    return undefined;
  }
}

export function isAlive(pid: number): boolean {
  try {
    process.kill(pid, 0);
    return true;
  } catch (error) {
    return (error as NodeJS.ErrnoException).code === "EPERM";
  }
}

function union(a: NodLines | undefined, b: NodLines | undefined): NodLines | undefined {
  if (!a || !b) return a ?? b;
  return { first: Math.min(a.first, b.first), last: Math.max(a.last, b.last) };
}

/** The lines of `before` an edit touches, counted from 1. */
export function changedLines(before: string, after: string): NodLines | undefined {
  const a = splitLines(before);
  const b = splitLines(after);
  let start = 0;
  while (start < a.length && start < b.length && a[start] === b[start]) start++;
  let end = 0;
  while (end < a.length - start && end < b.length - start && a[a.length - 1 - end] === b[b.length - 1 - end]) end++;
  if (start === a.length && start === b.length) return undefined;
  return { first: start + 1, last: Math.max(start + 1, a.length - end) };
}
