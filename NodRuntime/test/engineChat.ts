import { expect } from "bun:test";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, realpathSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import type { Engine } from "../src/engine";
import { EventLog } from "../src/eventLog";
import { PresenceReporter } from "../src/presence";
import type { Json } from "../src/mcp/daemon";
import type { NodEventRecord, NodHunkDecision, NodPermissionDecision } from "../src/protocol";
import { NodRuntime, type RuntimeOptions } from "../src/runtime";
import { defaultSettings, type NodSettings } from "../src/settings";

type Of<T extends NodEventRecord["type"]> = Extract<NodEventRecord, { type: T }>;

export interface Person {
  permission?: (ask: Of<"permissionAsked">) => NodPermissionDecision | undefined;
  /** Right after that answer. A message sent before it closes the card. */
  afterPermission?: () => unknown;
  hunk?: (hunk: Of<"hunkStaged">) => NodHunkDecision | undefined;
}

export function folder(name = "nod-chat-"): string {
  return realpathSync(mkdtempSync(join(tmpdir(), name)));
}

/** A whole chat around an engine: the real runtime, and a person who answers as the test says. */
export function chat(engine: Engine, person: Person = {}, options: Partial<Omit<RuntimeOptions, "settings">> & { settings?: Partial<NodSettings> } = {}) {
  const cwd = options.cwd ?? folder();
  const stateDir = options.stateDir ?? join(folder("nod-state-"), "main");
  mkdirSync(stateDir, { recursive: true });
  const log = new EventLog(join(stateDir, "events.jsonl"));
  const records: NodEventRecord[] = [];
  log.onRecord((record) => {
    records.push(record);
    queueMicrotask(() => {
      if (record.type === "permissionAsked") {
        const decision = (person.permission ?? (() => "deny"))(record);
        if (decision) void runtime.handle({ type: "resolvePermission", askID: record.askID, decision });
        if (decision) person.afterPermission?.();
      }
      if (record.type === "hunkStaged") {
        const decision = (person.hunk ?? (() => "reject"))(record);
        if (decision) void runtime.handle({ type: "resolveHunk", hunkID: record.hunkID, decision });
      }
    });
  });
  const runtime = new NodRuntime({
    nodeID: "node-1",
    loopType: "main",
    engine,
    log,
    presence: new PresenceReporter("none", async () => {}, join(stateDir, "support")),
    ...options,
    cwd,
    stateDir,
    settings: { ...defaultSettings, editsInWorktree: "reviewHunks", shellAllowlist: [], ...options.settings },
  });
  const path = (name: string) => join(cwd, name);
  return {
    runtime,
    records,
    cwd,
    stateDir,
    path,
    of: <T extends NodEventRecord["type"]>(type: T) => records.filter((record) => record.type === type) as Of<T>[],
    has: (name: string) => existsSync(path(name)),
    read: (name: string) => readFileSync(path(name), "utf8"),
    async say(text: string) {
      runtime.send(text, "steer");
      await runtime.whenIdle();
    },
  };
}

/** Mail of another loop while a card is open. */
export async function mailAnswersNothing({ runtime, of }: Pick<ReturnType<typeof chat>, "runtime" | "of">) {
  runtime.send("[graphcode] letter: yes", "steer");
  await Bun.sleep(100);
  expect([...of("questionResolved"), ...of("permissionResolved")]).toEqual([]);
}

/** Settings the test changes while the chat goes on. */
export function switching(first: "auto" | "reviewHunks") {
  const settings = { ...defaultSettings, asksNothing: { ...defaultSettings.asksNothing }, shellAllowlist: [], editsInWorktree: first as "auto" | "reviewHunks" };
  return { settings, options: { currentSettings: () => settings } };
}

/** Options for a chat whose project has a second loop, Pricing, and what the daemon was told. */
export function besidePricing() {
  const [me, pricing] = ["11111111-1111-1111-1111-111111111111", "22222222-2222-2222-2222-222222222222"];
  const loop = (id: string, title: string) => ({ id, title, loopType: "goalBased", state: { running: {} } });
  const commands: Json[] = [];
  const daemon = {
    snapshot: async () => ({ nodes: [loop(me, "Monetization"), loop(pricing, "Pricing")], edges: [] }),
    mailbox: async () => ({ posts: [] }),
    graphCommand: async (_: string, command: Json) => void commands.push(command),
  };
  const wentOut = (text: string) => [{ messageNode: { _0: pricing, text, from: me, followUp: true } }];
  return { commands, wentOut, options: { nodeID: me, projectPath: "/work/repo", daemon } };
}
