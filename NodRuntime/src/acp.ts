import { existsSync, readFileSync } from "node:fs";
import { extname, isAbsolute, resolve } from "node:path";
import type { EngineFailure, TurnCallbacks, TurnResult } from "./engine";
import { InstalledEngine, programs } from "./installedEngine";
import type { ProjectMcpServer } from "./mcpServers";
import { stopProcessesSince } from "./processes";
import type { NodAttachment } from "./protocol";
import { RpcChild } from "./rpc";
import { summarizeResult } from "./tools";

export type Params = Record<string, any>;

export interface AcpTurn {
  callbacks: TurnCallbacks;
  lastMessage: string;
  isInterrupted: boolean;
  isCompacting: boolean;
  failure?: EngineFailure;
  /** One for the message, and one for everything said to the agent while it worked. */
  prompts: Promise<Params>[];
  message?: { id: string; text: string };
  thought?: string;
  /** Steps shown and not ended, by the call's id. */
  steps: Map<string, string>;
  /** When the first command was approved, which is when the agent may have started one. */
  commandsSince?: number;
  /** The agent has answered every prompt, and only what Nod does afterwards is left. */
  isAnswered: boolean;
  stopped: ReturnType<typeof Promise.withResolvers<void>>;
  over: ReturnType<typeof Promise.withResolvers<void>>;
}

/** An engine that speaks the Agent Client Protocol: turns, steps and stopping. What asks for approval is up to each. */
export abstract class AcpEngine extends InstalledEngine {
  protected session = "";
  protected active?: AcpTurn;
  private finishing?: (result: TurnResult) => void;

  /** Answers `session/request_permission` with an option's id. */
  protected abstract permit(params: Params): Promise<string>;
  /** A step the agent says is over, before it is shown. */
  protected abstract checkDone(call: Params): void;
  /** Everything the turn left behind: counts, and where the conversation now stands. */
  protected abstract settle(): Promise<void>;
  protected abstract explain(error: Error): Promise<EngineFailure>;

  protected listen(rpc: RpcChild): void {
    rpc.onNotification = (method, params) => {
      if (method === "session/update" && params.sessionId === this.session) this.hear(params.update);
    };
    rpc.onRequest = async (method, params) => {
      if (method === "session/request_permission") return { outcome: { outcome: "selected", optionId: await this.permit(params) } };
      // The agent writes its files itself; this only tells an editor about them.
      if (method === "fs/write_text_file") return {};
      throw new Error(`Nod does not answer ${method}`);
    };
    rpc.onLost = (reason) => {
      if (rpc !== this.rpc) return;
      this.lost();
      this.finish({ kind: "engineError", message: `${reason} Send your message again to go on.` });
      void this.shut();
    };
  }

  protected call(method: string, params: Params, timeoutMs?: number): Promise<any> {
    if (!this.rpc) return Promise.reject(new Error(`${programs[this.kind].name} is not running.`));
    return this.rpc.request(method, params, timeoutMs);
  }

  // MARK: Turns

  protected turn(text: string, attachments: NodAttachment[], callbacks: TurnCallbacks): Promise<TurnResult> {
    return this.run(callbacks, promptBlocks(text, attachments, this.start_.cwd), false, text);
  }

  protected run(callbacks: TurnCallbacks, prompt: Params[], isCompacting = false, text?: string): Promise<TurnResult> {
    return new Promise((resolve) => {
      const turn: AcpTurn = { callbacks, lastMessage: "", isInterrupted: false, isCompacting, prompts: [], steps: new Map(), isAnswered: false, stopped: Promise.withResolvers(), over: Promise.withResolvers() };
      this.active = turn;
      this.finishing = resolve;
      this.say(turn, prompt, text);
      void this.follow(turn);
    });
  }

  /** One prompt to the agent, and its reply. */
  protected send(prompt: Params[]): Promise<Params> {
    return this.call("session/prompt", { sessionId: this.session, prompt });
  }

  /** Before the turn may end: what is said here is still part of it. */
  protected answered(_turn: AcpTurn, _reply: Params, _isLast: boolean): void {}

  /** Whether this error says that the agent never got the message. */
  protected isRefused(_error: unknown): boolean {
    return false;
  }

  protected say(turn: AcpTurn, prompt: Params[], text?: string): void {
    const reply = this.send(prompt);
    reply.catch((error) => text !== undefined && turn.callbacks.notTaken?.(text, this.isRefused(error)));
    turn.prompts.push(reply);
  }

  private async follow(turn: AcpTurn): Promise<void> {
    let failure: EngineFailure | undefined;
    try {
      // What is said meanwhile is answered in the same turn, which is over with the last of them.
      for (let i = 0; i < turn.prompts.length; i++) {
        const reply = await turn.prompts[i]!;
        if (reply.stopReason === "cancelled") turn.isInterrupted = true;
        if (this.active === turn) this.answered(turn, reply, i === turn.prompts.length - 1);
      }
    } catch (error) {
      if (!turn.isInterrupted) failure = await this.explain(error as Error);
    }
    turn.isAnswered = true;
    if (this.active !== turn) return;
    await this.settle().catch(() => {});
    if (this.active === turn) this.finish(failure);
  }

  protected finish(failure?: EngineFailure): void {
    const turn = this.active;
    if (!turn) return;
    this.closeMessage(turn);
    this.active = undefined;
    turn.over.resolve();
    for (const id of turn.steps.keys()) turn.callbacks.toolResult(id, "error", turn.isInterrupted ? "stopped" : "not finished");
    const why = turn.failure ?? failure;
    this.finishing?.({ lastMessage: turn.lastMessage, ...(why ? { failure: why } : {}), interrupted: turn.isInterrupted });
    if (why?.kind === "signInExpired") {
      // It read the sign-in when it started, so only a new start sees the next one.
      this.lost();
      void this.shut();
    }
  }

  async interrupt(isClosing = false): Promise<void> {
    if (isClosing) this.limitClosing();
    const turn = this.active;
    const { rpc } = this;
    if (!turn || !rpc || turn.isInterrupted) return;
    turn.isInterrupted = true;
    turn.stopped.resolve();
    // A stop that comes before the agent has begun is lost on it.
    for (let tries = 0; tries < 10 && this.active === turn; tries++) {
      if (!turn.isAnswered) rpc.notify("session/cancel", { sessionId: this.session });
      await Promise.race([turn.over.promise, new Promise((resolve) => setTimeout(resolve, 500))]);
      if (tries === 0 && this.active === turn && turn.commandsSince && rpc.child.pid) await stopProcessesSince(turn.commandsSince, rpc.child.pid);
    }
    if (this.active !== turn || this.rpc !== rpc) return;
    this.lost();
    await this.shut();
  }

  protected async shut(): Promise<void> {
    const { rpc } = this;
    this.rpc = undefined;
    await rpc?.close();
    if (!this.active) return;
    this.active.isInterrupted = true;
    this.finish();
  }

  /** Passes on what the person said while the agent works. True when there was something. */
  protected steer(turn: AcpTurn): boolean {
    const text = turn.isInterrupted ? undefined : turn.callbacks.takeSteer();
    if (text) this.say(turn, promptBlocks(text), text);
    return Boolean(text);
  }

  /** Something was done that nobody approved. */
  protected distrust(what: string): void {
    if (this.active) this.active.failure ??= { kind: "engineError", message: `${what} Nod stopped it. Look at your files before you go on.` };
    void this.interrupt();
  }

  // MARK: What the agent says

  protected hear(update: Params): void {
    const turn = this.active;
    if (!turn) return;
    const text: string = update.content?.text ?? "";
    switch (update.sessionUpdate) {
      case "agent_message_chunk":
        if (turn.isCompacting || !text) return;
        if (turn.message?.id !== update.messageId) this.closeMessage(turn);
        turn.message ??= { id: update.messageId, text: "" };
        turn.message.text += text;
        turn.callbacks.text(update.messageId, text, false);
        return;
      case "agent_thought_chunk":
        if (turn.isCompacting || !text) return;
        if (turn.thought !== update.messageId) this.closeMessage(turn);
        turn.thought = update.messageId;
        turn.callbacks.thinking(update.messageId, text, false);
        return;
      case "tool_call_update":
        if (update.status === "completed" || update.status === "failed") this.ended(turn, update);
        return;
      case "usage_update":
        if (update.size) this.countContext(Math.min(1, update.used / update.size), update.size);
        return;
    }
  }

  protected countContext(_used: number, _size: number): void {}

  private closeMessage(turn: AcpTurn): void {
    if (turn.message) {
      turn.callbacks.text(turn.message.id, "", true);
      if (turn.message.text.trim()) turn.lastMessage = turn.message.text;
    }
    if (turn.thought) turn.callbacks.thinking(turn.thought, "", true);
    turn.message = undefined;
    turn.thought = undefined;
  }

  protected stepBegan(turn: AcpTurn, id: string, tool: string, input: unknown): void {
    this.closeMessage(turn);
    turn.steps.set(id, tool);
    turn.callbacks.toolCall(id, tool, input);
  }

  private ended(turn: AcpTurn, call: Params): void {
    this.checkDone(call);
    const tool = turn.steps.get(call.toolCallId);
    if (tool) {
      const isError = call.status === "failed";
      const output = (call.content ?? []).map(({ content }: Params) => content?.text ?? "").join("");
      turn.steps.delete(call.toolCallId);
      turn.callbacks.toolResult(call.toolCallId, isError ? "error" : "ok", summarizeResult(tool, output, isError), output);
    }
    this.steer(turn);
  }
}

const images: Record<string, string> = { ".png": "image/png", ".jpg": "image/jpeg", ".jpeg": "image/jpeg", ".gif": "image/gif", ".webp": "image/webp" };

export function promptBlocks(text: string, attachments: NodAttachment[] = [], cwd = "/"): Params[] {
  const notes: string[] = [];
  const pictures: Params[] = [];
  for (const { kind, reference, label } of attachments) {
    const path = isAbsolute(reference) ? reference : resolve(cwd, reference);
    const mimeType = images[extname(path).toLowerCase()];
    if (kind === "image" && mimeType && existsSync(path)) pictures.push({ type: "image", mimeType, data: readFileSync(path).toString("base64") });
    else if (kind === "loopTranscript") notes.push(`Attached: the transcript of loop ${label ?? reference} (${reference}).`);
    else notes.push(`Attached file: ${path}`);
  }
  return [{ type: "text", text: [notes.join("\n"), text].filter(Boolean).join("\n\n") }, ...pictures];
}

const named = (values: Record<string, string> = {}) => Object.entries(values).map(([name, value]) => ({ name, value }));

export function acpServer(name: string, server: ProjectMcpServer): Params {
  if ("command" in server) return { name, command: server.command, args: server.args ?? [], env: named(server.env) };
  return { type: server.type, name, url: server.url, headers: named(server.headers) };
}
