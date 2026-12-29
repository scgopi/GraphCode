import { afterEach, describe, expect, setDefaultTimeout, test } from "bun:test";
import { readFileSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { ClaudeEngine } from "../src/claudeEngine";
import { chat, folder } from "./engineChat";
import { humanWords, scriptedClaude } from "./scriptedClaude";

setDefaultTimeout(60_000);

const closing: (() => unknown)[] = [];
afterEach(async () => {
  for (const close of closing.splice(0).reverse()) await close();
});

/** Chats with the real Claude Code, against a scripted model, that all keep their conversations in one place. */
function claude() {
  const model = scriptedClaude(() => ({ say: "ok" }));
  const configDir = folder("nod-claude-");
  closing.push(model.stop);
  const begin = async (options: Parameters<typeof chat>[2] = {}) => {
    const c = chat(new ClaudeEngine({ apiKey: "sk-ant-stand-in", configDir, baseURL: model.url }), undefined, { model: "haiku", ...options });
    closing.push(() => c.runtime.close());
    await c.runtime.start();
    return c;
  };
  type Chat = Awaited<ReturnType<typeof begin>>;
  const id = (c: Chat) => c.of("sessionStarted").at(-1)!.conversationID;
  const restart = async (c: Chat) => {
    await c.runtime.close();
    return begin({ cwd: c.cwd, stateDir: c.stateDir, resume: id(c) });
  };
  /** What the human's side of the newest request with these words says. */
  const heard = (text: string) => humanWords(model.requests.findLast((request) => humanWords(request).some((words) => words.includes(text))));
  return { model, configDir, begin, restart, id, heard };
}

describe("a Claude chat that is restarted before its first message", () => {
  test("takes the message once, and is the same chat after the next restart", async () => {
    const { begin, restart, id, heard } = claude();
    const first = await begin();
    const second = await restart(await restart(first));
    await second.say("one");
    expect(heard("one")).toEqual(["one"]);
    const third = await restart(second);
    await third.say("two");
    expect(heard("two")).toEqual(["one", "two"]);
    expect([...second.of("failure"), ...third.of("failure")]).toEqual([]);
    expect(id(third)).toBe(id(first));
  });

  test("is freed by the next message when it was already stuck", async () => {
    const { begin, restart, heard } = claude();
    const first = await begin();
    await first.runtime.close();
    // What the version before this one left behind.
    const conversation = join(first.stateDir, "conversation.json");
    const { beginning: _, ...saved } = JSON.parse(readFileSync(conversation, "utf8"));
    writeFileSync(conversation, JSON.stringify(saved));
    const log = join(first.stateDir, "events.jsonl");
    const at = { v: 1, at: "2026-12-28T10:00:00Z" };
    const failed = [
      { ...at, seq: 90, type: "turnStarted", turn: 1, origin: "user" },
      { ...at, seq: 91, type: "failure", kind: "engineError", message: "No conversation found with session ID: x" },
      { ...at, seq: 92, type: "turnEnded", turn: 1, filesChanged: 0, added: 0, removed: 0 },
    ];
    writeFileSync(log, readFileSync(log, "utf8") + failed.map((record) => JSON.stringify(record) + "\n").join(""));
    const second = await restart(first);
    await second.say("one");
    expect(second.of("failure")).toEqual([]);
    expect(heard("one")).toEqual(["one"]);
  });

  test("is still the copy it began as", async () => {
    const { begin, restart, id, heard } = claude();
    const main = await begin();
    await main.say("MAIN");
    const fork = { conversationID: id(main), messageID: "" };
    const copy = await restart(await begin({ cwd: main.cwd, sideChat: { kind: "sideChat", text: "", attachments: [], fork } }));
    await copy.say("one");
    expect(copy.of("failure")).toEqual([]);
    expect(heard("one")).toEqual(["MAIN", expect.stringMatching(/one$/)]);
  });

  test("keeps its summary when it was started fresh", async () => {
    const { begin, restart, heard } = claude();
    const first = await begin();
    await first.say("OLD");
    await first.runtime.handle({ type: "startFresh" });
    await first.runtime.whenIdle();
    while (first.of("sessionStarted").length < 2) await Bun.sleep(10);
    const second = await restart(first);
    await second.say("one");
    expect(second.of("failure")).toEqual([]);
    expect(heard("one")).toHaveLength(1);
    expect(heard("one")[0]).toMatch(/started fresh[^]*one$/);
  });
});

test("a conversation that had an answer and is gone is not started over: Nod says so", async () => {
  const { model, configDir, begin, restart } = claude();
  const first = await begin();
  await first.say("one");
  await first.runtime.close();
  rmSync(join(configDir, "projects"), { recursive: true });
  const asked = model.requests.length;
  const second = await restart(first);
  await second.say("two");
  expect(second.of("failure").map(({ message }) => message)).toEqual([expect.stringContaining("no longer has this conversation")]);
  expect(model.requests.length).toBe(asked);
});
