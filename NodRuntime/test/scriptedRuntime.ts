// The real `graphcode-nod` process with an engine that is a script, so a test can end it anywhere.
// NOD_TEST_ENGINE: the provider it stands for. NOD_TEST_SHORTEN=held: shortening the chat takes until the process ends.
// NOD_TEST_DIE is "<signal> before|after <n>|<type>": what the process does to itself at that log record.
import { appendFileSync, existsSync, utimesSync } from "node:fs";
import { join } from "node:path";
import type { EngineSession, TurnResult } from "../src/engine";
import { EventLog } from "../src/eventLog";
import { main } from "../src/main";
import type { NodEngineKind } from "../src/protocol";
import { FakeEngine } from "./fakeEngine";

/** Set where this is compiled, to stand for one version. "broken" cannot take over, and the file of "changing" is another one after its check. */
declare const BUILD: string;
const build = typeof BUILD === "string" ? BUILD : undefined;
if (build && process.argv.includes("--check")) {
  if (build === "broken") process.exit(1);
  if (build === "changing") utimesSync(process.execPath, 1, 1);
  process.stdout.write((build === "changing" ? "c".repeat(16) : build) + "\n");
  process.exit(0);
}

const state = process.env.NOD_STATE!;
if (build) appendFileSync(join(state, "builds"), `${build} ${process.pid} ${process.env.NOD_HANDED ? "handed" : "new"}\n`);
const kind = (process.env.NOD_TEST_ENGINE ?? "claude") as NodEngineKind;
const stuck = process.env.NOD_TEST_STUCK === "1";
const received = join(state, "received.jsonl");
const never = new Promise<never>(() => {});

// A test run that is killed cleans up nothing.
const parent = process.ppid;
setInterval(() => {
  try {
    process.kill(parent, 0);
  } catch {
    process.exit(1);
  }
}, 1000).unref();

if (process.env.NOD_TEST_THROW)
  setInterval(() => {
    if (existsSync(join(state, "throw"))) throw new Error("nobody catches this");
  }, 20);

const [signal, when, nth] = (process.env.NOD_TEST_DIE ?? "").split(" ");
if (signal) {
  let count = 0;
  const append = EventLog.prototype.append;
  EventLog.prototype.append = function (event) {
    count += 1;
    const isTime = count === Number(nth) || event.type === nth;
    if (isTime && when === "before") process.kill(process.pid, signal);
    const record = append.call(this, event);
    if (isTime && when === "after") process.kill(process.pid, signal);
    return record;
  };
}

class ScriptedEngine extends FakeEngine {
  isReady?: boolean;
  readonly waitsForPerson = kind === "antigravity";
  readonly keepsMail = kind === "antigravity";
  private shortening?: ReturnType<typeof Promise.withResolvers<TurnResult>>;
  wake?: () => Promise<EngineSession | undefined>;

  /** NOD_TEST_WAKE: an engine that opens with a message. It "opens", "fails" to, or is "held" until the file "open" is there. */
  constructor(private how = process.env.NOD_TEST_WAKE) {
    super([], [], kind);
    if (!how) return;
    this.isReady = false;
    this.wake = async () => {
      if (this.isReady || how === "fails") return undefined;
      appendFileSync(join(state, "waking"), "1\n");
      while (how === "held" && !existsSync(join(state, "open"))) await Bun.sleep(10);
      this.isReady = true;
      return { conversationID: "conv-1", model: "m" };
    };
  }

  override async interrupt() {
    // Its program was ended together with this process.
    if (this.how) this.isReady = false;
    this.shortening?.resolve({ lastMessage: "", interrupted: true });
    return super.interrupt();
  }

  override async compact(...args: Parameters<FakeEngine["compact"]>) {
    if (process.env.NOD_TEST_SHORTEN !== "held") return super.compact(...args);
    appendFileSync(join(state, "shortening"), "1\n");
    this.shortening = Promise.withResolvers();
    return this.shortening.promise;
  }

  override async start(...args: Parameters<FakeEngine["start"]>) {
    await Bun.sleep(Number(process.env.NOD_TEST_SLOW ?? 0));
    return super.start(...args);
  }

  override async runTurn(...[text, attachments, callbacks]: Parameters<FakeEngine["runTurn"]>) {
    if (this.isReady === false) return { lastMessage: "", failure: { kind: "engineUnavailable" as const, message: "not installed" } };
    appendFileSync(received, JSON.stringify({ text, attachments }) + "\n");
    this.queueTurn(async (cb) => {
      cb.usage({ inputTokens: 1, outputTokens: 1, costUSD: 0.6, contextUsed: text.includes("FULL") ? 0.96 : 0.1 });
      while (stuck && text.includes("STEER") && !cb.takeSteer()) await Bun.sleep(10);
      if (text.includes("LEAVE")) {
        cb.toolCall("c1", "Bash", { command: "sleep 60" });
        // The shell stands for the engine's program.
        Bun.spawn(["/bin/sh", "-c", `sleep 60 & echo $! >> '${join(state, "left")}'; wait`], { stdio: ["ignore", "ignore", "ignore"] });
        await Bun.sleep(200);
        cb.toolResult("c1", "ok", "");
      }
      while (text.includes("HOLD") && !existsSync(join(state, "go"))) await Bun.sleep(10);
      if (text.includes("ASK")) await cb.askQuestions([{ id: "1", text: "Which?", multiple: false, options: [{ label: "A" }] }]);
      if (text.includes("PERMIT")) await cb.authorize({ intent: { kind: "shell", command: "git push" } });
      if (stuck && text.includes("COMMAND")) {
        cb.toolCall("c1", "Bash", { command: "sleep 60" });
        await never;
      }
      if (stuck && text.includes("WORK")) await never;
      // After the failure, and by this process's own clock.
      if (text.includes("END")) setTimeout(() => process.kill(process.pid, "SIGTERM"), 50);
      if (text.includes("FAIL")) return { lastMessage: "", failure: { kind: "engineError", message: "broken" } };
      return { lastMessage: "ok" };
    });
    return super.runTurn(text, attachments, callbacks);
  }

  override async ask(prompt: string): Promise<string> {
    appendFileSync(join(state, "judged"), "1\n");
    if (process.env.NOD_TEST_JUDGE === "stuck") return never;
    const isMet = process.env.NOD_TEST_JUDGE !== "no";
    return prompt.includes("The agent's last message") ? `{"clauses":[{"index":0,"met":${isMet}}]}` : "";
  }
}

// Not awaited, as in main.ts: under a top-level await Bun lives on after an error nobody caught.
void main(process.argv.slice(2), () => new ScriptedEngine());
