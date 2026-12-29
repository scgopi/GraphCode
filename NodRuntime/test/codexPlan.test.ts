import { afterEach, describe, expect, test } from "bun:test";
import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { createServer, type Server, type Socket } from "node:net";
import { join } from "node:path";
import { CodexEngine } from "../src/codexEngine";
import { failureFor, planModels, PlanSignIn } from "../src/codexPlan";
import { engineState, findProgram, programs, readVersion, versionFit } from "../src/installedEngine";
import { chat, folder } from "./engineChat";
import { until } from "./fakeEngine";
import { scriptedModel, type Step } from "./scriptedModel";

const closing: (() => unknown)[] = [];
afterEach(async () => {
  for (const close of closing.splice(0).reverse()) await close();
});

const KEY = "chat-key-1";

/** graphcoded's side: it answers with `reply` and keeps what it hears. */
async function daemon(reply: (asked: any) => object | undefined) {
  const path = join(folder("pd-"), "p.sock");
  const heard: any[] = [];
  const sockets: Socket[] = [];
  let server: Server;
  const start = () =>
    new Promise<void>((resolve) => {
      server = createServer((socket) => {
        sockets.push(socket);
        socket.on("error", () => {});
        socket.on("data", (data) => {
          for (const line of String(data).trim().split("\n")) {
            const asked = JSON.parse(line);
            heard.push(asked);
            const answer = reply(asked);
            if (answer) socket.write(JSON.stringify(answer) + "\n");
          }
        });
      }).listen(path, resolve);
    });
  const stop = () => {
    server.close();
    for (const socket of sockets.splice(0)) socket.destroy();
  };
  await start();
  closing.push(stop);
  return { path, heard, start, stop, tell: (message: object) => sockets.at(-1)!.write(JSON.stringify(message) + "\n") };
}

const passFor = (address: string) => (asked: any) => (asked.chat ? { pass: { address, key: KEY } } : undefined);

describe("the plan's sign-in", () => {
  test("Codex gets the chat's key and address, and nothing of its own sign-in", async () => {
    const d = await daemon(passFor("http://127.0.0.1:5/v1"));
    const home = folder("ch-");
    for (const name of ["auth.json", "auth.lock"]) writeFileSync(join(home, name), "earlier");
    const signIn = new PlanSignIn("chat-1", d.path);
    await signIn.prepare(home);
    closing.push(() => signIn.close());
    expect(d.heard).toEqual([{ chat: "chat-1" }]);
    expect(signIn.environment).toEqual({ NOD_PLAN_KEY: KEY });
    expect(signIn.args.join(" ")).toContain('base_url="http://127.0.0.1:5/v1"');
    expect(signIn.args.join(" ")).not.toContain(KEY);
    expect(existsSync(join(home, "auth.json")) || existsSync(join(home, "auth.lock"))).toBe(false);
  });

  test("an older or absent graphcoded is said", async () => {
    const signIn = new PlanSignIn("chat-1", join(folder("pd-"), "none.sock"));
    await expect(signIn.prepare(folder("ch-"))).rejects.toThrow("does not offer ChatGPT plans yet");
  });

  test("one that does not answer, or hangs up, is given up", async () => {
    const d = await daemon(() => undefined);
    await expect(new PlanSignIn("c", d.path, 100).prepare(folder("ch-"))).rejects.toThrow("Send your message again");
    const waiting = new PlanSignIn("c", d.path).prepare(folder("ch-"));
    await until(() => d.heard.length === 2);
    d.stop();
    await expect(waiting).rejects.toThrow("Send your message again");
  });

  test("the reason for no plan is said, also when only the models are asked for", async () => {
    const asked = await daemon(() => ({ notice: { problem: "signedOut" } }));
    await expect(new PlanSignIn("c", asked.path).prepare(folder("ch-"))).rejects.toThrow("not signed in to ChatGPT");
    let account = { isSignedIn: true, canUsePlan: false };
    const listing = await daemon(() => ({ account }));
    await expect(new PlanSignIn(undefined, listing.path).prepare(folder("ch-"))).rejects.toThrow("did not allow GraphCode to use your plan");
    account = { isSignedIn: true, canUsePlan: true };
    const signIn = new PlanSignIn(undefined, listing.path);
    await signIn.prepare(folder("ch-"));
    signIn.close();
    expect(listing.heard).toEqual([{ account: true }, { account: true }]);
  });

  test("each reason has words of its own", () => {
    const now = new Date(2027, 0, 4, 9, 0);
    const said = (problem: string, more = {}) => failureFor({ problem, ...more }, now).message;
    expect(said("usedUp", { until: new Date(2027, 0, 4, 14, 30).toISOString() })).toContain("available again at 2:30 PM.");
    expect(said("usedUp", { until: new Date(2027, 0, 6, 14, 30).toISOString() })).toMatch(/available again on January 6.*2:30 PM\./);
    for (const until of [undefined, "nonsense", new Date(2020, 1, 1).toISOString()]) expect(said("usedUp", { until })).not.toContain("again");
    expect(said("notEligible")).toContain("does not let this ChatGPT account");
    expect(said("refused", { code: "x_y" })).toContain("OpenAI's reason: x_y.");
    expect(failureFor({ problem: "noPlan" }).kind).toBe("signInExpired");
    expect(failureFor({ problem: "usedUp", until: "2027-01-01T09:00:00Z" })).toMatchObject({ usedUp: true, until: "2027-01-01T09:00:00Z" });
  });
});

const program = findProgram("codex");
const version = program ? await readVersion(program) : undefined;
const fits = program !== undefined && versionFit(version, programs.codex) === "tested";

describe.skipIf(!fits)("the real Codex on the plan", () => {
  async function codex(steps: (Step | (() => Step | Promise<Step>))[], isSwitchedOn = () => true) {
    const model = scriptedModel((_, index) => {
      const step = steps[index] ?? { say: "done" };
      return typeof step === "function" ? step() : step;
    });
    closing.push(model.stop);
    const d = await daemon(passFor(model.url));
    const home = folder("ch-");
    const at = { isSwitchedOn, find: () => program, version: async () => version };
    const c = chat(new CodexEngine({ at, home, signIn: new PlanSignIn("chat-1", d.path) }), {}, { model: "gpt-5.6-luna" });
    closing.push(() => c.runtime.close());
    return { ...c, d, home, model };
  }

  test("answers through the relay, and each message is a new run", async () => {
    const c = await codex([{ say: "one" }, { say: "two" }]);
    await c.runtime.start("hi");
    await c.runtime.whenIdle();
    await c.say("again");
    expect(c.of("failure")).toEqual([]);
    expect(c.of("turnEnded").map((t) => t.summary)).toEqual(["one", "two"]);
    expect(c.d.heard).toEqual([{ chat: "chat-1" }, { run: true }, { run: true }]);
    expect(readFileSync(join(c.stateDir, "events.jsonl"), "utf8")).not.toContain(KEY);
  }, 60_000);

  test("a lost graphcoded ends the turn at once, and the next message goes on in the same conversation", async () => {
    const c = await codex([{ say: "one" }, () => new Promise<Step>(() => {}), { say: "back" }]);
    await c.runtime.start("hi");
    await c.runtime.whenIdle();
    c.runtime.send("second", "queue");
    await until(() => c.model.requests.length === 2, 20_000);
    const began = Date.now();
    c.d.stop();
    await c.runtime.whenIdle();
    expect(Date.now() - began).toBeLessThan(10_000);
    expect(c.of("failure").at(-1)?.message).toContain("background service ended or was updated");
    await c.say("while it is away");
    expect(c.of("failure").at(-1)?.message).toContain("does not offer ChatGPT plans yet");
    expect(c.model.requests).toHaveLength(2);
    await c.d.start();
    await c.say("third");
    expect(c.of("turnEnded").at(-1)?.summary).toBe("back");
    expect(JSON.stringify(c.model.requests.at(-1))).toContain("one");
  }, 90_000);

  test.each(["between two messages", "in the middle of a turn"])("a chat that is open ends with the switch, turned off %s", async (when) => {
    let isOn = true;
    const isWorking = when === "in the middle of a turn";
    const c = await codex([{ say: "one" }, () => (isWorking ? new Promise<Step>(() => {}) : { say: "two" })], () => isOn);
    await c.runtime.start("hi");
    await c.runtime.whenIdle();
    if (isWorking) {
      c.runtime.send("second", "queue");
      await until(() => c.model.requests.length === 2, 20_000);
    }
    const sent = c.model.requests.length;
    // The app takes the flag away, and graphcoded then closes its door.
    isOn = false;
    c.d.stop();
    await c.runtime.whenIdle();
    await c.d.start();
    await Bun.sleep(300);
    expect((c.runtime as any).options.engine.isReady).toBe(false);
    await c.say("go on");
    expect(c.of("failure").at(-1)).toMatchObject({ kind: "engineUnavailable", message: expect.stringContaining("Codex is turned off") });
    expect(c.model.requests).toHaveLength(sent);
    expect(c.d.heard.filter(({ chat }) => chat)).toHaveLength(1);
  }, 60_000);

  test("graphcoded's reason is said in place of Codex's", async () => {
    const c = await codex([
      () => {
        c.d.tell({ notice: { problem: "usedUp" } });
        return { fail: 429 };
      },
      { say: "fine" },
    ]);
    await c.runtime.start("hi");
    await c.runtime.whenIdle();
    expect(c.of("failure").map((f) => [f.message, f.usedUp])).toEqual([[failureFor({ problem: "usedUp" }).message, true]]);
    expect(c.model.requests).toHaveLength(1);
    await c.say("again");
    expect(c.of("turnEnded").at(-1)?.summary).toBe("fine");
  }, 60_000);
});

test("a model the plan cannot use is named with its reason and not offered", async () => {
  const listed = ["gpt-6-sol", "gpt-5.5", "gpt-9"].map((id) => ({ id, name: id }));
  const at = { isSwitchedOn: () => true, find: () => "/x/codex", version: async () => programs.codex.tested };
  const state = await engineState("codex", async () => new PlanSignIn("c", "/none").models(listed), at);
  expect(state.models.map(({ id }) => id)).toEqual(["gpt-6-sol"]);
  expect(state.leftOut?.map(({ id }) => id)).toEqual(["gpt-9", "gpt-5.5"]);
  expect(state.leftOut?.every(({ leftOut }) => leftOut)).toBe(true);
});

test("graphcoded lets through the same models", () => {
  const swift = readFileSync(join(import.meta.dir, "../../GraphcodeKit/Sources/ChatGPT/PlanService.swift"), "utf8");
  const list = /static let models: Set<String> = \[([^\]]*)\]/.exec(swift)![1]!;
  expect([...list.matchAll(/"([^"]+)"/g)].map(([, id]) => id!).sort()).toEqual([...planModels].sort());
});
