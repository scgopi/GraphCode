import { resolve } from "node:path";
import { readOr, shownCommand } from "./codexApprovals";
import type { Approvals, EditedFile, ProviderReview } from "./engine";
import { applyUnified, type CodexChange } from "./patch";
import type { ToolIntent } from "./permissions";

type Params = Record<string, any>;

/**
 * What a turn may do, and who is asked for more. In Auto a command may read anywhere and write or
 * delete in the project; Codex's reviewer decides on all else. Only turns are told of Auto: a
 * conversation opened with leave to write makes Codex trust the project's own settings and rules.
 */
export function approvalsOf(approvals: Approvals, temporaryFolder?: string): Params {
  if (approvals === "ask") return { approvalPolicy: "untrusted", approvalsReviewer: "user", sandboxPolicy: { type: "readOnly", networkAccess: false } };
  return {
    approvalPolicy: "on-request",
    approvalsReviewer: "auto_review",
    sandboxPolicy: { type: "workspaceWrite", networkAccess: false, writableRoots: temporaryFolder ? [temporaryFolder] : [], excludeTmpdirEnvVar: true, excludeSlashTmp: true },
  };
}

export function isAsking({ approvalPolicy, approvalsReviewer, sandbox }: Params): boolean {
  return approvalPolicy === "untrusted" && approvalsReviewer === "user" && sandbox?.type === "readOnly" && !sandbox.networkAccess;
}

/** The files as they were before a change that is already on disk. Undefined where that is not certain. */
export function madeBy(changes: CodexChange[], cwd: string): EditedFile[] {
  return changes.flatMap(({ path: name, kind, diff }): EditedFile[] => {
    const path = resolve(cwd, name);
    if (kind.type === "add") return [{ path, before: undefined, after: diff }];
    if (kind.type === "delete") return [{ path, before: diff, after: undefined }];
    const to = kind.move_path ? resolve(cwd, kind.move_path) : path;
    const after = readOr(to);
    const before = applyUnified(after, reversed(diff.replace(/\n\nMoved to: [^\n]*$/, "")));
    if (after === undefined || before === undefined) return [];
    return to === path ? [{ path, before, after }] : [{ path, before, after: undefined }, { path: to, before: undefined, after }];
  });
}

function reversed(diff: string): string {
  return diff.replace(/^@@ -(\S+) \+(\S+) @@|^([+-])/gm, (whole, old, fresh, sign) => (sign ? (sign === "+" ? "-" : "+") : `@@ -${fresh} +${old} @@`));
}

/** What Codex's reviewer decided, in Nod's words. Undefined for a review that only ended with its turn. */
export function reviewOf({ review, action }: Params, cwd: string): (ProviderReview & { isCommand: boolean }) | undefined {
  if (review.status === "aborted") return undefined;
  return {
    by: "Codex",
    intent: intentOf(action, cwd),
    allow: review.status === "approved",
    reason: review.rationale || (review.status === "timedOut" ? "Codex's check did not answer in time." : "Codex gave no reason."),
    ifAllowed: action.type === "command" ? "It then runs once, outside Codex's sandbox." : "Codex then decides again itself.",
    isCommand: action.type === "command",
  };
}

function intentOf(action: Params, cwd: string): ToolIntent {
  switch (action.type) {
    case "command":
      return { kind: "shell", command: shownCommand(action.command, action.cwd, cwd), cwd };
    case "execve":
      return { kind: "shell", command: action.argv.join(" "), cwd };
    case "applyPatch":
      return { kind: "edit", path: action.files.length === 1 ? action.files[0] : action.files.join(", ") };
    case "networkAccess":
      return { kind: "fetch", url: `${action.protocol}://${action.host}` };
    case "mcpToolCall":
      return { kind: "mcp", server: action.server, tool: action.toolName };
    default:
      return { kind: "shell", command: action.stdin ?? action.reason ?? String(action.type), cwd };
  }
}

/** The refused review as Codex wants it back when the person allows the step after all. */
export function deniedEvent({ reviewId, targetItemId, turnId, startedAtMs, completedAtMs, review, action }: Params): Params {
  return {
    id: reviewId,
    target_item_id: targetItemId,
    turn_id: turnId,
    started_at_ms: startedAtMs,
    completed_at_ms: completedAtMs,
    status: "denied",
    risk_level: review.riskLevel,
    user_authorization: review.userAuthorization,
    rationale: review.rationale,
    decision_source: "agent",
    action: Object.fromEntries(Object.entries(action).map(([key, value]) => [snake(key), key === "type" || key === "source" ? snake(String(value)) : value])),
  };
}

const snake = (word: string) => word.replace(/[A-Z]/g, (letter) => `_${letter.toLowerCase()}`);
