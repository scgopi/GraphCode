import { readFileSync } from "node:fs";
import { contextNamed } from "./contextSize";
import { efforts, type NodAttachment, type NodContext, type NodEffort } from "./protocol";

/** `--inherit <path>`: the brief a composite child, fork or side chat starts from (PROTOCOL.md, Inherited briefs). */
export interface NodBrief {
  kind: string;
  fromNodeID?: string;
  text: string;
  attachments: NodAttachment[];
  /** The size of the chat this one comes from. It counts for the same provider only. */
  context?: { engine: string; size: NodContext };
  fork?: { conversationID?: string; messageID: string; mark?: string; effort?: NodEffort; history?: string };
}

export function readBrief(path: string): NodBrief {
  const raw = JSON.parse(readFileSync(path, "utf8")) as Record<string, unknown>;
  if (typeof raw.text !== "string") throw new Error(`brief ${path} has no text`);
  const fork = raw.fork as Record<string, unknown> | undefined;
  const context = raw.context as Record<string, unknown> | undefined;
  const size = contextNamed(context?.size);
  return {
    kind: typeof raw.kind === "string" ? raw.kind : "handoff",
    fromNodeID: typeof raw.fromNodeID === "string" ? raw.fromNodeID : undefined,
    text: raw.text,
    attachments: Array.isArray(raw.attachments)
      ? (raw.attachments as NodAttachment[]).filter((a) => typeof a?.kind === "string" && typeof a?.reference === "string")
      : [],
    ...(size && typeof context?.engine === "string" ? { context: { engine: context.engine, size } } : {}),
    fork:
      fork && typeof fork.messageID === "string"
        ? {
            messageID: fork.messageID,
            conversationID: typeof fork.conversationID === "string" ? fork.conversationID : undefined,
            mark: typeof fork.mark === "string" ? fork.mark : undefined,
            effort: efforts.find((effort) => effort === fork.level) ?? efforts.find((effort) => effort === fork.effort),
            history: typeof fork.history === "string" ? fork.history : undefined,
          }
        : undefined,
  };
}

const SIDE_CHAT_NOTE = `This is a side chat. The person opened it beside the main chat to ask questions while the main chat keeps working in the same folder.
- Answer what is asked here. Do not carry on with the main chat's task.
- Do not change files, commit or message other loops unless the person asks for it in this side chat: the main chat may be editing the same files.`;

/** What a side chat adds to the system prompt: its role, and the main chat's words when the engine could not copy them. */
export function sideChatNote(brief: NodBrief, copiesConversation: boolean): string {
  const copied = copiesConversation && brief.fork?.conversationID !== undefined;
  if (copied || !brief.text.trim()) return SIDE_CHAT_NOTE;
  return `${SIDE_CHAT_NOTE}\n\nWhat was said in the main chat before this side chat began, oldest first. None of it was said here:\n\n<main_chat>\n${brief.text}\n</main_chat>`;
}
