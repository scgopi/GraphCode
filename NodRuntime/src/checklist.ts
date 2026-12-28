import type { NodChecklistItem } from "./protocol";

type Status = NodChecklistItem["status"];

/** The tools an agent keeps its own to-do list with. They show as one checklist, never as steps. */
const listTools = new Set(["taskcreate", "taskupdate", "tasklist", "taskget", "todowrite", "update_todo"]);

export function isChecklistTool(tool: string): boolean {
  return listTools.has(tool.toLowerCase());
}

/** Follows an agent's to-do tools and says what the list looks like after each call. */
export class Checklist {
  private items: NodChecklistItem[] = [];
  private calls = new Map<string, { tool: string; input: Record<string, unknown> }>();
  private number = 0;
  private turn = 0;

  get listID(): string {
    return `l${this.number}`;
  }

  call(callID: string, tool: string, input: unknown): void {
    this.calls.set(callID, { tool: tool.toLowerCase(), input: (input ?? {}) as Record<string, unknown> });
  }

  /** The whole list when this result changed it. */
  result(callID: string, ok: boolean, output: string, turn: number): NodChecklistItem[] | undefined {
    const call = this.calls.get(callID);
    this.calls.delete(callID);
    if (!call || !ok) return undefined;
    const before = JSON.stringify(this.items);
    switch (call.tool) {
      case "taskcreate": {
        const id = /#(\S+?)\b/.exec(output)?.[1];
        const text = call.input.subject;
        if (!id || typeof text !== "string") return undefined;
        this.beginIfFinished(turn);
        this.items.push({ id, text, status: "open" });
        break;
      }
      case "taskupdate": {
        const { taskId, subject, status } = call.input;
        const item = this.items.find((i) => i.id === String(taskId));
        if (!item) return undefined;
        if (typeof subject === "string") item.text = subject;
        if (status === "deleted") this.items = this.items.filter((i) => i !== item);
        else if (typeof status === "string") item.status = readStatus(status);
        break;
      }
      case "todowrite":
      case "update_todo": {
        const next = readTodos(call.input.todos);
        if (!next) return undefined;
        if (next.every((i) => i.status !== "done")) this.beginIfFinished(turn);
        this.items = next;
        break;
      }
      default:
        return undefined;
    }
    if (this.number === 0) this.number = 1;
    this.turn = turn;
    return JSON.stringify(this.items) === before ? undefined : this.items.map((item) => ({ ...item }));
  }

  /** A new task after a finished list, or in a later turn, starts a list of its own. */
  private beginIfFinished(turn: number): void {
    if (this.number > 0 && (this.items.every((i) => i.status === "done") && turn !== this.turn)) {
      this.items = [];
      this.number += 1;
    }
  }
}

function readStatus(status: string): Status {
  return status === "completed" ? "done" : status === "in_progress" ? "current" : "open";
}

/** Claude's list of objects, or Copilot's Markdown check boxes. */
function readTodos(todos: unknown): NodChecklistItem[] | undefined {
  if (Array.isArray(todos)) {
    return todos.flatMap((todo, index) => {
      const { content, status } = (todo ?? {}) as Record<string, unknown>;
      return typeof content === "string" ? [{ id: String(index + 1), text: content, status: readStatus(String(status)) }] : [];
    });
  }
  if (typeof todos !== "string") return undefined;
  const items: NodChecklistItem[] = [];
  for (const line of todos.split("\n")) {
    const match = /^\s*(?:[-*]|\d+\.)\s*\[(.)\]\s*(.+)$/.exec(line);
    if (match) items.push({ id: String(items.length + 1), text: match[2]!.trim(), status: match[1]!.toLowerCase() === "x" ? "done" : "open" });
  }
  const first = items.find((i) => i.status === "open");
  if (first) first.status = "current";
  return items.length > 0 ? items : undefined;
}
