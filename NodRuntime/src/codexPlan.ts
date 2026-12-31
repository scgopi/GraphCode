import { rmSync } from "node:fs";
import { connect, type Socket } from "node:net";
import { join } from "node:path";
import { signInFiles, type CodexSignIn } from "./codexHome";
import type { EngineFailure, ModelListing } from "./engine";
import { EngineStop } from "./installedEngine";
import { supportDirectory } from "./settings";

/** The name Codex finds the chat's key under. It is good for this chat's plan only, never for the sign-in. */
const KEY = "NOD_PLAN_KEY";

interface Notice {
  problem: string;
  code?: string;
  until?: string;
}

interface Reply {
  account?: { isSignedIn: boolean; canUsePlan: boolean };
  pass?: { address: string; key: string };
  notice?: Notice;
}

/** The models Nod was tested with through the plan. graphcoded lets no others through. */
export const planModels = [
  "gpt-6.3-astra", "gpt-6.2-astra", "gpt-6.2-sol", "gpt-6.1-terra", "gpt-6.1-sol",
  "gpt-6-astra", "gpt-6-sol", "gpt-6-luna", "gpt-5.6-luna",
];

/** Codex asks for its tool search with this model and has no setting against it. */
const refusedByOpenAI: ModelListing = {
  id: "gpt-5.5",
  name: "GPT-5.5",
  leftOut: "Codex uses a tool search with it that OpenAI does not allow for ChatGPT plans in other apps.",
};

const GONE = "GraphCode's background service ended or was updated, and Codex stopped with it. Send your message again to go on.";

/**
 * The person's ChatGPT plan, which graphcoded holds. A chat gets an address on this Mac and
 * a key. Both are over when the connection to graphcoded is.
 */
export class PlanSignIn implements CodexSignIn {
  args: string[] = [];
  environment: Record<string, string> = {};
  onLost: (failure: EngineFailure) => void = () => {};
  private line?: Line;
  private notice?: Notice;

  constructor(
    private readonly chat = process.env.NOD_NODE_ID,
    private readonly path = join(supportDirectory(), "nod-plan.sock"),
    private readonly patienceMs = 100_000,
  ) {}

  async prepare(home: string): Promise<void> {
    this.close();
    // A link that an earlier version left would be the sign-in of the person's own Codex.
    for (const name of signInFiles) rmSync(join(home, name), { force: true });
    const line = await Line.open(this.path);
    const reply = await line.ask(this.chat ? { chat: this.chat } : { account: true }, this.patienceMs);
    const problem = reply.notice ?? (reply.account && accountProblem(reply.account));
    if (problem) {
      line.close();
      throw new EngineStop(failureFor(problem));
    }
    this.line = line;
    this.args = providerArgs(reply.pass?.address ?? "http://127.0.0.1:9/v1");
    this.environment = { [KEY]: reply.pass?.key ?? "none" };
    line.onReply = ({ notice }) => (this.notice = notice ?? this.notice);
    line.onEnd = () => {
      if (this.line !== line) return;
      this.line = undefined;
      this.onLost({ kind: "engineError", message: GONE });
    };
  }

  /** Tokens are counted for each run, and what was refused before is asked again. */
  beginRun(): void {
    this.notice = undefined;
    this.line?.send({ run: true });
  }

  /** graphcoded's own reason, which Codex does not pass on. */
  problem(): EngineFailure | undefined {
    return this.notice && failureFor(this.notice);
  }

  close(): void {
    const { line } = this;
    this.line = undefined;
    this.notice = undefined;
    line?.close();
  }

  models(listed: ModelListing[]): ModelListing[] {
    const known = listed.filter(({ id }) => id !== refusedByOpenAI.id);
    return [
      ...known.map((model) => (planModels.includes(model.id) ? model : { ...model, leftOut: "Nod was not tested with it yet." })),
      refusedByOpenAI,
    ];
  }

  async missing(): Promise<EngineStop> {
    return new EngineStop(failureFor({ problem: "signedOut" }));
  }
}

function accountProblem({ isSignedIn, canUsePlan }: { isSignedIn: boolean; canUsePlan: boolean }): Notice | undefined {
  if (!isSignedIn) return { problem: "signedOut" };
  return canUsePlan ? undefined : { problem: "noPlan" };
}

function providerArgs(address: string): string[] {
  const settings = {
    model_provider: '"graphcode"',
    "model_providers.graphcode": `{name="OpenAI through GraphCode",base_url="${address}",wire_api="responses",env_key="${KEY}",requires_openai_auth=false,request_max_retries=1,stream_max_retries=1}`,
    "shell_environment_policy.exclude": `["${KEY}"]`,
  };
  return Object.entries(settings).flatMap(([name, value]) => ["-c", `${name}=${value}`]);
}

export function failureFor({ problem, code, until }: Notice, now = new Date()): EngineFailure {
  const other = "You can also choose another model for this chat.";
  const reason = code ? ` OpenAI's reason: ${code}.` : "";
  switch (problem) {
    case "signedOut":
      return { kind: "signInExpired", message: "You are not signed in to ChatGPT in GraphCode. Sign in under Settings › Agents, then send your message again." };
    case "noPlan":
      return { kind: "signInExpired", message: "You signed in to ChatGPT, but did not allow GraphCode to use your plan. Sign in again under Settings › Agents and allow it, then send your message again." };
    case "notEligible":
      return { kind: "engineUnavailable", message: `OpenAI does not let this ChatGPT account use its plan in GraphCode. Choose another model for this chat.` };
    case "usedUp":
      return { kind: "engineError", message: `Your ChatGPT plan is used up for now.${again(until, now)} ${other}`, usedUp: true, ...(until ? { until } : {}) };
    case "tokenLimit":
      return { kind: "spendCap", message: "This run reached your limit of tokens, so Nod stopped it." };
    case "unavailable":
      return { kind: "engineError", message: `Your ChatGPT plan cannot be used at the moment.${again(until, now) || " Try again later."} ${other}` };
    case "unreachable":
      return { kind: "engineError", message: "Nod could not reach OpenAI. Check your connection, then send your message again." };
    default:
      if (code === "not_a_chat") return { kind: "engineUnavailable", message: "Your ChatGPT plan works only in chats where you are present, in a project that is open in GraphCode." };
      return { kind: "engineError", message: `OpenAI refused this request.${reason} ${other}` };
  }
}

function again(until: string | undefined, now: Date): string {
  const at = until ? new Date(until) : undefined;
  if (!at || !(at.getTime() > now.getTime())) return "";
  const isToday = at.toDateString() === now.toDateString();
  return ` It is available again ${isToday ? "at" : "on"} ${at.toLocaleString("en-US", { ...(isToday ? {} : { month: "long", day: "numeric" }), hour: "numeric", minute: "2-digit" })}.`;
}

/** One line of JSON at a time, both ways. */
class Line {
  onReply: (reply: Reply) => void = () => {};
  onEnd: () => void = () => {};
  private rest = "";
  private isOver = false;

  private constructor(private readonly socket: Socket) {
    socket.setEncoding("utf8");
    socket.on("data", (data) => {
      const lines = (this.rest + data).split("\n");
      this.rest = lines.pop()!;
      for (const line of lines) this.onReply(JSON.parse(line) as Reply);
    });
    socket.on("error", () => {});
    socket.on("close", () => {
      this.isOver = true;
      this.onEnd();
    });
  }

  static open(path: string): Promise<Line> {
    return new Promise((resolve, reject) => {
      const socket = connect(path);
      const refuse = () => {
        socket.destroy();
        reject(new EngineStop({ kind: "engineUnavailable", message: "GraphCode's background service does not offer ChatGPT plans yet. Restart or update GraphCode, then send your message again." }));
      };
      const timer = setTimeout(refuse, 5000);
      socket.once("error", refuse);
      socket.once("connect", () => {
        clearTimeout(timer);
        socket.off("error", refuse);
        resolve(new Line(socket));
      });
      socket.once("error", () => clearTimeout(timer));
    });
  }

  ask(message: object, patienceMs: number): Promise<Reply> {
    return new Promise((resolve, reject) => {
      const fail = () => {
        clearTimeout(timer);
        this.close();
        reject(new EngineStop({ kind: "engineError", message: "GraphCode's background service did not give this chat your ChatGPT plan. Send your message again." }));
      };
      const timer = setTimeout(fail, patienceMs);
      this.onEnd = fail;
      this.onReply = (reply) => {
        clearTimeout(timer);
        this.onEnd = this.onReply = () => {};
        resolve(reply);
      };
      this.send(message);
    });
  }

  send(message: object): void {
    if (!this.isOver) this.socket.write(JSON.stringify(message) + "\n");
  }

  close(): void {
    this.onEnd = () => {};
    this.socket.destroy();
  }
}
