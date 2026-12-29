import { expect, test } from "bun:test";
import { AcpEngine, acpServer, promptBlocks, type AcpTurn, type Params } from "../src/acp";
import type { EngineFailure, EngineSession, ModelListing, TurnCallbacks, TurnResult } from "../src/engine";
import type { NodEffort } from "../src/protocol";
import { until } from "./fakeEngine";

type Answer = { resolve: (reply: Params) => void; reject: (error: Error) => void; text: string };

/** The connector with an agent that says only what the test makes it say. */
class Agent extends AcpEngine {
  readonly kind = "opencode";
  readonly canFork = false;
  readonly prompts: Answer[] = [];
  readonly cancels: string[] = [];
  readonly replies: [Params, boolean][] = [];
  isClosed = false;
  isSettled = false;
  onReply: (turn: AcpTurn, isLast: boolean) => void = () => {};
  readonly peer: any = {
    child: {},
    request: (_: string, { prompt }: Params) => new Promise((resolve, reject) => this.prompts.push({ resolve, reject, text: prompt[0].text })),
    notify: (method: string) => this.cancels.push(method),
    close: async () => void (this.isClosed = true),
  };

  constructor() {
    super();
    this.start_ = { cwd: "/" };
    this.session = "s1";
    this.rpc = this.peer;
    this.listen(this.peer);
  }

  update(update: Params, sessionId = "s1"): void {
    this.peer.onNotification("session/update", { sessionId, update });
  }
  text = (messageId: string, text: string, kind = "message") => this.update({ sessionUpdate: `agent_${kind}_chunk`, messageId, content: { text } });
  begin = (id: string) => this.stepBegan(this.active!, id, "bash", {});
  blame = (what: string) => this.distrust(what);
  talk = (turn: AcpTurn, text: string) => this.say(turn, promptBlocks(text));
  go = (callbacks: TurnCallbacks, isCompacting = false): Promise<TurnResult> => this.run(callbacks, promptBlocks("go"), isCompacting);

  protected override answered(turn: AcpTurn, reply: Params, isLast: boolean): void {
    this.replies.push([reply, isLast]);
    this.onReply(turn, isLast);
  }
  protected permit = async ({ toolCall }: Params) => (toolCall.toolCallId === "good" ? "once" : "reject");
  protected checkDone(): void {}
  protected settle = async () => void (this.isSettled = true);
  protected explain = async (error: Error): Promise<EngineFailure> => ({ kind: error.message === "401" ? "signInExpired" : "engineError", message: error.message });
  protected open = async (): Promise<EngineSession> => ({ conversationID: "s1", model: "m" });
  rewind = async () => undefined;
  restart = () => this.open();
  setModel = async () => {};
  efforts = async (): Promise<NodEffort[]> => [];
  setEffort = async () => {};
  compact = (callbacks: TurnCallbacks) => this.go(callbacks, true);
  ask = async () => "";
  listModels = async (): Promise<ModelListing[]> => [];
}

function agent(steers: string[] = []) {
  const heard: unknown[][] = [];
  const own: any = { takeSteer: () => steers.shift() };
  const callbacks = new Proxy(own, { get: (_, name) => own[name] ?? ((...said: unknown[]) => void heard.push([name, ...said])) }) as TurnCallbacks;
  return { a: new Agent(), callbacks, heard };
}

test("a turn is over only with the last of its prompts, also one that a reply brought on", async () => {
  const { a, callbacks, heard } = agent(["use tabs"]);
  let isOver = false;
  const turn = a.go(callbacks).finally(() => (isOver = true));
  a.begin("c1");
  a.update({ sessionUpdate: "tool_call_update", toolCallId: "c1", status: "completed", content: [{ content: { text: "out" } }] });
  expect(a.prompts.map((p) => p.text)).toEqual(["go", "use tabs"]);
  expect(heard).toContainEqual(["toolResult", "c1", "ok", expect.anything(), "out"]);
  a.onReply = (turn, isLast) => {
    a.onReply = () => {};
    expect(isLast).toBe(false);
    a.talk(turn, "go on");
  };
  a.prompts[0]!.resolve({ stopReason: "end_turn", usage: 1 });
  a.prompts[1]!.resolve({ stopReason: "end_turn" });
  await until(() => a.replies.length === 2);
  expect(isOver).toBe(false);
  a.text("m1", "all done");
  a.prompts[2]!.resolve({ stopReason: "end_turn" });
  expect(await turn).toEqual({ lastMessage: "all done", interrupted: false });
  expect(a.replies.map(([, isLast]) => isLast)).toEqual([false, false, true]);
  expect(a.replies[0]![0].usage).toBe(1);
  expect(a.isSettled).toBe(true);
});

test("text and thoughts end where the next begins, and only for this conversation", async () => {
  const { a, callbacks, heard } = agent();
  const turn = a.go(callbacks);
  a.text("t1", "hm", "thought");
  a.text("m1", "one");
  a.text("m2", "two");
  a.update({ sessionUpdate: "agent_message_chunk", messageId: "x", content: { text: "not ours" } }, "s2");
  a.prompts[0]!.resolve({});
  expect((await turn).lastMessage).toBe("two");
  expect(heard).toEqual([
    ["thinking", "t1", "hm", false],
    ["thinking", "t1", "", true],
    ["text", "m1", "one", false],
    ["text", "m1", "", true],
    ["text", "m2", "two", false],
    ["text", "m2", "", true],
  ]);
});

test("what it says while it compacts is not shown", async () => {
  const { a, callbacks, heard } = agent();
  const turn = a.compact(callbacks);
  a.text("m1", "summary");
  a.text("t1", "summary", "thought");
  a.prompts[0]!.resolve({});
  await turn;
  expect(heard).toEqual([]);
});

test("a stop is told again until it is heard, and the open step ends", async () => {
  const { a, callbacks, heard } = agent(["late"]);
  const turn = a.go(callbacks);
  a.begin("c1");
  const stopping = a.interrupt();
  await until(() => a.cancels.length === 2, 3000);
  a.update({ sessionUpdate: "tool_call_update", toolCallId: "other", status: "failed" });
  expect(a.prompts).toHaveLength(1);
  a.prompts[0]!.resolve({ stopReason: "cancelled" });
  expect((await turn).interrupted).toBe(true);
  await stopping;
  expect(a.isClosed).toBe(false);
  expect(heard).toContainEqual(["toolResult", "c1", "error", "stopped"]);
});

test("an agent that does not hear a stop is ended", async () => {
  const { a, callbacks } = agent();
  const turn = a.go(callbacks);
  await a.interrupt();
  expect((await turn).interrupted).toBe(true);
  expect(a.isClosed).toBe(true);
}, 10_000);

test("something nobody approved ends the turn with the reason", async () => {
  const { a, callbacks } = agent();
  const turn = a.go(callbacks);
  a.blame("It did “x” without asking.");
  expect(a.cancels).toHaveLength(1);
  a.prompts[0]!.resolve({ stopReason: "cancelled" });
  expect((await turn).failure?.message).toContain("without asking");
});

test("an error is explained, and after a refused sign-in the agent starts anew", async () => {
  for (const [message, isClosed] of [["broken", false], ["401", true]] as const) {
    const { a, callbacks } = agent();
    const turn = a.go(callbacks);
    a.prompts[0]!.reject(new Error(message));
    expect((await turn).failure?.message).toBe(message);
    expect(a.isClosed).toBe(isClosed);
  }
});

test("an agent that ends by itself ends the turn", async () => {
  const { a, callbacks } = agent();
  const turn = a.go(callbacks);
  a.peer.onLost("It ended.");
  expect((await turn).failure?.message).toBe("It ended. Send your message again to go on.");
});

test("only what Nod knows is answered", async () => {
  const { a } = agent();
  const permission = (toolCallId: string) => a.peer.onRequest("session/request_permission", { toolCall: { toolCallId } });
  expect(await permission("good")).toEqual({ outcome: { outcome: "selected", optionId: "once" } });
  expect(await permission("bad")).toEqual({ outcome: { outcome: "selected", optionId: "reject" } });
  await expect(a.peer.onRequest("terminal/create", {})).rejects.toThrow("does not answer");
});

test("servers are named as ACP wants them", () => {
  expect(acpServer("s", { command: "x", env: { A: "1" } })).toEqual({ name: "s", command: "x", args: [], env: [{ name: "A", value: "1" }] });
  expect(acpServer("s", { type: "http", url: "http://x" })).toEqual({ type: "http", name: "s", url: "http://x", headers: [] });
});
