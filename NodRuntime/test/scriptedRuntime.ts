// The real `graphcode-nod` process with an engine that is a script, so a test can end it anywhere.
// NOD_TEST_DIE is "<signal> before|after <n>|<type>": what the process does to itself at that log record.
import { appendFileSync } from "node:fs";
import { join } from "node:path";
import { EventLog } from "../src/eventLog";
import { main } from "../src/main";
import { FakeEngine } from "./fakeEngine";

const state = process.env.NOD_STATE!;
const stuck = process.env.NOD_TEST_STUCK === "1";
const received = join(state, "received.jsonl");
const never = new Promise<never>(() => {});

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
  override async start(...args: Parameters<FakeEngine["start"]>) {
    await Bun.sleep(Number(process.env.NOD_TEST_SLOW ?? 0));
    return super.start(...args);
  }

  override async runTurn(...[text, attachments, callbacks]: Parameters<FakeEngine["runTurn"]>) {
    appendFileSync(received, JSON.stringify({ text, attachments }) + "\n");
    this.queueTurn(async (cb) => {
      cb.usage({ inputTokens: 1, outputTokens: 1, costUSD: 0.6, contextUsed: text.includes("FULL") ? 0.96 : 0.1 });
      while (stuck && text.includes("STEER") && !cb.takeSteer()) await Bun.sleep(10);
      if (text.includes("ASK")) await cb.askQuestions([{ id: "1", text: "Which?", multiple: false, options: [{ label: "A" }] }]);
      if (text.includes("PERMIT")) await cb.authorize({ intent: { kind: "shell", command: "git push" } });
      if (stuck && text.includes("COMMAND")) {
        cb.toolCall("c1", "Bash", { command: "sleep 60" });
        await never;
      }
      if (stuck && text.includes("WORK")) await never;
      if (text.includes("FAIL")) return { lastMessage: "", failure: { kind: "engineError", message: "broken" } };
      return { lastMessage: "ok" };
    });
    return super.runTurn(text, attachments, callbacks);
  }

  override async ask(prompt: string): Promise<string> {
    appendFileSync(join(state, "judged"), "1\n");
    if (process.env.NOD_TEST_JUDGE === "stuck") return never;
    return prompt.includes("The agent's last message") ? '{"clauses":[{"index":0,"met":true}]}' : "";
  }
}

await main(process.argv.slice(2), () => new ScriptedEngine());
