import { afterEach, describe, expect, setDefaultTimeout, test } from "bun:test";
import { chmodSync, existsSync, readFileSync, statSync, symlinkSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { apply, keep, keptFile, readKept, readLoginVariables, takeVariables, withoutSecrets, type Variables } from "../src/loginVariables";
import { isPrivatePath } from "../src/privatePlaces";
import { chat, folder } from "./engineChat";
import { FakeEngine, until } from "./fakeEngine";

setDefaultTimeout(30_000);

const closing: (() => unknown)[] = [];
afterEach(async () => {
  for (const close of closing.splice(0).reverse()) await close();
});

/** A stand-in for the login shell: this script, then what the real one is asked for. */
const shell = (script: string) => [["/bin/sh", "-c", script]];
const TELL = "/usr/bin/env -0 >&3; printf '\\0nod-end\\0' >&3";
const isAlive = (pid: number) => {
  try {
    process.kill(pid, 0);
    return true;
  } catch {
    return false;
  }
};
const given = (variables: Variables) => Buffer.from(JSON.stringify(variables)).toString("base64");

describe("reading the login shell", () => {
  test("gives what it sets, whatever else it prints", async () => {
    const found = await readLoginVariables(10_000, { PATH: "/usr/bin:/bin" }, shell(`echo hello; echo oops >&2; export PATH="/mine:$PATH" WORDS="two
lines"; ${TELL}`));
    expect(found).toMatchObject({ PATH: "/mine:/usr/bin:/bin", WORDS: "two\nlines" });
  });

  test("hears nothing of this chat and brings nothing that belongs to a process", async () => {
    const found = await readLoginVariables(10_000, { PATH: "/usr/bin:/bin", NOD_STATE: "/x", ZMX_SESSION: "s" }, shell(`export SAW="$NOD_STATE$ZMX_SESSION" GRAPHCODE_SUPPORT_DIR=/other TERM=dumb; ${TELL}`));
    expect(found).toMatchObject({ SAW: "" });
    expect(Object.keys(found!).filter((name) => /^(NOD_|ZMX|GRAPHCODE|TERM|PWD|SHLVL|_$)/.test(name))).toEqual([]);
  });

  test("one that hangs is ended with all it started", async () => {
    const file = join(folder(), "pids");
    const began = Date.now();
    expect(await readLoginVariables(700, { PATH: "/usr/bin:/bin" }, shell(`sleep 60 & echo $$ $! > ${file}; wait`))).toBeUndefined();
    expect(Date.now() - began).toBeLessThan(3000);
    const pids = readFileSync(file, "utf8").trim().split(" ").map(Number);
    await until(() => !pids.some(isAlive));
  });

  test.each([["fails", "exit 3"], ["says nothing", "true"], ["is cut off", "printf 'PATH=/half' >&3"], ["has no PATH", "printf 'A=1\\0nod-end\\0' >&3"]])("one that %s gives nothing", async (_, script) => {
    expect(await readLoginVariables(5000, { PATH: "/usr/bin:/bin" }, shell(script))).toBeUndefined();
  });

  test("when the first way leads nowhere the second is tried", async () => {
    const found = await readLoginVariables(10_000, { PATH: "/usr/bin:/bin" }, [...shell("exit 1"), ...shell(`export WAY=second; ${TELL}`)]);
    expect(found).toMatchObject({ WAY: "second" });
  });

  test("the shells of this machine answer", async () => {
    expect((await readLoginVariables(25_000, { HOME: folder(), PATH: "/usr/bin:/bin" }))?.PATH).toContain("/usr/bin");
  });
});

describe("the kept copy", () => {
  const secrets: Variables = {
    OPENAI_API_KEY: "x", GH_TOKEN: "x", DB_PASSWORD: "x", MYSQL_PWD: "x", MY_SECRET: "x", BASIC_AUTH: "x", AWS_CREDENTIALS: "x", SESSION_COOKIE: "x", SLACK_WEBHOOK: "x", GITLAB_PAT: "x",
    PLAIN_A: "sk-abc", PLAIN_B: "ghp_abc", PLAIN_C: "postgres://me:word@host/db", PLAIN_D: "A1b2C3d4E5f6G7h8I9j0K", PLAIN_E: "-----BEGIN RSA", PLAIN_F: "Bearer abc", PLAIN_G: "a,AKIA123",
  };
  const plain: Variables = { PATH: "/nix/store/0c1gv8m4x5q7z9abcdefgh2j3k4-tool/bin:/usr/bin", EDITOR: "vim", LANG: "en_US.UTF-8", JAVA_HOME: "/Library/Java/Home", MANPAGER: "less -R" };

  test("holds no secret, by name or by value", () => {
    expect(withoutSecrets({ ...secrets, ...plain })).toEqual(plain);
    expect(withoutSecrets({ PATH: "/usr/bin:https://me:word@host" })).toEqual({});
  });

  test("is for this person's eyes only, also over an older one that was not", () => {
    const file = keptFile(folder());
    keep({ PATH: "/a", SECRET_X: "hidden" }, file);
    chmodSync(file, 0o644);
    keep({ PATH: "/b", SECRET_X: "hidden" }, file);
    expect(statSync(file).mode & 0o777).toBe(0o600);
    expect(readFileSync(file, "utf8")).toBe('{"PATH":"/b"}');
    expect(readKept(file)).toEqual({ PATH: "/b" });
  });

  test("a copy that others can read or write, a link and a broken one do not count", () => {
    const file = keptFile(folder());
    keep({ PATH: "/a" }, file);
    for (const mode of [0o644, 0o620, 0o602]) {
      chmodSync(file, mode);
      expect(readKept(file)).toBeUndefined();
    }
    chmodSync(file, 0o600);
    const link = join(folder(), "link");
    symlinkSync(file, link);
    expect(readKept(link)).toBeUndefined();
    for (const text of ["", "{", "[]", "null", '{"A":"no path"}', '{"PATH":5}']) {
      writeFileSync(file, text);
      expect(readKept(file)).toBeUndefined();
    }
  });

  test("no agent may read it", () => {
    const home = folder();
    for (const support of [".graphcode", ".graphcode-own"]) expect(isPrivatePath(keptFile(join(home, support)), { worktree: "/work", home })).toBe(true);
  });
});

describe("the start", () => {
  const never = () => new Promise<undefined>(() => {});
  const direct = (more: Record<string, string> = {}): Record<string, string | undefined> => ({ PATH: "/usr/bin", TMPDIR: "/own/tmp", NOD_DIRECT: "1", ...more });

  test("takes what it was given, asks no shell, and hands the bundle to no program", async () => {
    const env = direct({ NOD_VARIABLES_AT: `${Date.now() / 1000 - 5}`, NOD_VARIABLES: given({ PATH: "/mine", MY_KEY: "k", TMPDIR: "/other", ZMX_DIR: "/other", NOD_STATE: "/other" }) });
    const start = await takeVariables({ env, file: keptFile(folder()), read: () => { throw new Error("asked"); } });
    expect(start).toEqual({ from: "given" });
    expect(env).toEqual({ PATH: "/mine", MY_KEY: "k", TMPDIR: "/own/tmp" });
  });

  test.each([["old", `${Date.now() / 1000 - 3600}`], ["of no known age", undefined], ["from the future", `${Date.now() / 1000 + 3600}`]])("what it was given that is %s is taken at once, and the shell is asked beside it", async (_, at) => {
    const env = direct({ NOD_VARIABLES: given({ PATH: "/mine" }), ...(at ? { NOD_VARIABLES_AT: at } : {}) });
    const start = await takeVariables({ env, file: keptFile(folder()), read: async () => ({ PATH: "/newer" }) });
    expect([start.from, env.PATH, await start.later]).toEqual(["given", "/mine", { PATH: "/newer" }]);
    expect(Object.keys(env).filter((name) => name.startsWith("NOD_"))).toEqual([]);
  });

  test("what belongs to this process stays, whoever says otherwise", () => {
    const env = { NOD_STATE: "/mine", ZMX_SESSION: "mine", PATH: "/a" };
    expect(apply({ NOD_STATE: "/other", ZMX_SESSION: "other", GRAPHCODE_NODE_ID: "other", PWD: "/other", PATH: "/a" }, env)).toBe(false);
    expect(env).toEqual({ NOD_STATE: "/mine", ZMX_SESSION: "mine", PATH: "/a" });
  });

  test("after a login shell nothing is changed or asked", async () => {
    const file = keptFile(folder());
    keep({ PATH: "/kept" }, file);
    const env: Record<string, string | undefined> = { PATH: "/shell" };
    expect(await takeVariables({ env, file, read: () => { throw new Error("asked"); } })).toEqual({ from: "shell" });
    expect(env).toEqual({ PATH: "/shell" });
  });

  test("with a copy it does not wait for a shell that hangs", async () => {
    const file = keptFile(folder());
    keep({ PATH: "/kept", EDITOR: "vim" }, file);
    const env = direct();
    const began = Date.now();
    let waited = false;
    expect((await takeVariables({ env, file, read: never, onWait: () => (waited = true) })).from).toBe("kept");
    expect(Date.now() - began).toBeLessThan(500);
    expect(waited).toBe(false);
    expect(env).toMatchObject({ PATH: "/kept", EDITOR: "vim" });
  });

  test("a bundle that cannot be read counts as none", async () => {
    const file = keptFile(folder());
    keep({ PATH: "/kept" }, file);
    const env = direct({ NOD_VARIABLES: "%%%" });
    expect((await takeVariables({ env, file, read: never })).from).toBe("kept");
    expect(env.NOD_VARIABLES).toBeUndefined();
  });

  test("with nothing kept it waits a moment, says so, and goes on with the usual places", async () => {
    const env = direct({ HOME: "/home/me" });
    let waited = false;
    const start = await takeVariables({ env, file: keptFile(folder()), read: never, firstMs: 200, onWait: () => (waited = true) });
    expect(start.from).toBe("none");
    expect(waited).toBe(true);
    expect(env.PATH).toBe("/usr/bin:/home/me/.local/bin:/opt/homebrew/bin:/usr/local/bin:/bin:/usr/sbin:/sbin");
  });

  test("a shell that answers in that moment is taken, and kept without its secrets", async () => {
    const file = keptFile(folder());
    const env = direct();
    const start = await takeVariables({ env, file, read: async () => ({ PATH: "/mine", MY_KEY: "k" }) });
    expect(start).toEqual({ from: "shell" });
    expect(env).toMatchObject({ PATH: "/mine", MY_KEY: "k" });
    expect(readKept(file)).toEqual({ PATH: "/mine" });
  });

  test.each([["gives nothing", async () => undefined], ["breaks", async () => { throw new Error("no"); }]])("a shell that %s never replaces a good copy", async (_, read) => {
    const file = keptFile(folder());
    keep({ PATH: "/kept" }, file);
    const start = await takeVariables({ env: direct(), file, read });
    expect(await start.later).toBeUndefined();
    expect(readKept(file)).toEqual({ PATH: "/kept" });
  });
});

describe("what the shell says later", () => {
  class Renewable extends FakeEngine {
    renewed: unknown[] = [];
    fails = false;
    async renew(servers: unknown) {
      if (this.fails) throw new Error("could not");
      this.renewed.push(servers);
      return undefined;
    }
  }
  const servers = { one: { command: "x" } };

  test("reaches the program at once while nothing runs", async () => {
    const engine = new Renewable();
    const c = chat(engine);
    closing.push(() => c.runtime.close());
    await c.runtime.start();
    await c.runtime.renewEngine(() => ({ mcpServers: servers }));
    expect(engine.renewed).toEqual([servers]);
    await c.say("one");
    expect(engine.renewed).toHaveLength(1);
  });

  test("is not taken in the middle of a turn, but right after it", async () => {
    const go = Promise.withResolvers<void>();
    const engine = new Renewable([async () => (await go.promise, { lastMessage: "ok" })]);
    const c = chat(engine);
    closing.push(() => c.runtime.close());
    await c.runtime.start("go");
    await until(() => engine.turns.length === 1);
    let taken = 0;
    await c.runtime.renewEngine(() => (taken++, { mcpServers: servers }));
    await Bun.sleep(50);
    expect([taken, engine.renewed.length]).toEqual([0, 0]);
    go.resolve();
    await until(() => engine.renewed.length === 1);
    expect(taken).toBe(1);
  });

  test("waits as long as a command of the chat still runs in the background", async () => {
    let left: ReturnType<typeof Bun.spawn> | undefined;
    const engine = new Renewable([
      async ({ text, toolCall, toolResult }) => {
        text("m", "I start it", true);
        await Bun.sleep(300);
        toolCall("c", "Bash", { command: "sleep 60 &" });
        left = Bun.spawn(["/bin/sleep", "60"]);
        toolResult("c", "ok", "", "");
        return { lastMessage: "ok" };
      },
    ]);
    closing.push(() => left?.kill());
    const c = chat(engine, undefined, { mayRenew: true });
    closing.push(() => c.runtime.close());
    await c.runtime.start("go");
    await until(() => engine.turns.length === 1);
    await c.runtime.renewEngine(() => ({ mcpServers: servers }));
    await c.runtime.whenIdle();
    await c.say("two");
    expect(engine.renewed).toEqual([]);
    left!.kill();
    await left!.exited;
    await c.say("three");
    expect(engine.renewed).toEqual([servers]);
  });

  test("does not wait for what ran before, nor for a shell that only waits", async () => {
    const old = Bun.spawn(["/bin/sleep", "60"]);
    closing.push(() => old.kill());
    let shell: ReturnType<typeof Bun.spawn> | undefined;
    const engine = new Renewable([
      async ({ text }) => {
        text("m", "hi", true);
        await Bun.sleep(300);
        shell = Bun.spawn(["/bin/bash", "--norc"], { stdin: "pipe" });
        await Bun.sleep(100);
        return { lastMessage: "ok" };
      },
    ]);
    closing.push(() => shell?.kill());
    const c = chat(engine, undefined, { mayRenew: true });
    closing.push(() => c.runtime.close());
    await c.runtime.start("go");
    await until(() => engine.turns.length === 1);
    await c.runtime.renewEngine(() => ({ mcpServers: servers }));
    await c.runtime.whenIdle();
    await until(() => engine.renewed.length === 1, 5000);
  });

  test("starts nothing again when it says nothing new", async () => {
    const engine = new Renewable();
    const c = chat(engine);
    closing.push(() => c.runtime.close());
    await c.runtime.start();
    await c.runtime.renewEngine(() => undefined);
    await c.say("one");
    expect(engine.renewed).toEqual([]);
  });

  test("a program that does not start again is tried once more with the next message, and the chat says so", async () => {
    const engine = new Renewable();
    const c = chat(engine);
    closing.push(() => c.runtime.close());
    await c.runtime.start();
    engine.fails = true;
    await c.runtime.renewEngine(() => ({ mcpServers: servers }));
    expect(c.of("failure").map(({ message }) => message)).toEqual(["could not"]);
    engine.fails = false;
    await c.say("one");
    expect(engine.renewed).toEqual([servers]);
    expect(engine.turns).toEqual(["one"]);
  });
});

test("a chat says what it waits for only when that takes long", async () => {
  const slow = new FakeEngine([async ({ text }) => (await Bun.sleep(150), text("m", "hi", true), { lastMessage: "hi" })], [], "codex");
  const start = slow.start.bind(slow);
  slow.start = async (options) => (await Bun.sleep(150), start(options));
  const c = chat(slow, undefined, { longMs: 40 });
  closing.push(() => c.runtime.close());
  await c.runtime.start("go");
  await c.runtime.whenIdle();
  await c.say("again");
  expect(c.of("activity").map(({ line }) => line)).toEqual(["Starting Codex", "Waiting for the first answer · turn 1", "Answering · turn 1"]);
  const quick = chat(new FakeEngine(), undefined, { longMs: 40 });
  closing.push(() => quick.runtime.close());
  await quick.runtime.start("go");
  await quick.runtime.whenIdle();
  await Bun.sleep(80);
  expect(quick.of("activity")).toEqual([]);
});

/** The whole program, started as `zmx --exec` starts it, with a login shell that hangs. */
describe("the program itself", () => {
  function run(env: Record<string, string>, support = folder("nod-home-")) {
    const state = join(support, "nod", "node");
    const child = Bun.spawn([process.execPath, join(import.meta.dir, "../src/main.ts"), "--node", "node", "--cwd", folder(), "--engine", "codex"], {
      env: { PATH: "/usr/bin:/bin", HOME: support, GRAPHCODE_SUPPORT_DIR: support, NOD_STATE: state, NOD_DIRECT: "1", ...env },
      stdin: "pipe", stdout: "ignore", stderr: "inherit",
    });
    closing.push(async () => (child.kill("SIGKILL"), await child.exited));
    const log = () => (existsSync(join(state, "events.jsonl")) ? readFileSync(join(state, "events.jsonl"), "utf8").trim().split("\n").filter(Boolean).map((line) => JSON.parse(line)) : []);
    return { child, state, support, log };
  }
  const hanging = (home: string) => {
    for (const name of [".bash_profile", ".zshenv"]) writeFileSync(join(home, name), `echo $$ >> ${home}/pids\nsleep 60\n`);
  };
  const upWithin = async (log: () => { type: string }[], ms: number) => {
    const began = Date.now();
    while (!log().some(({ type }) => type === "sessionStarted") && Date.now() - began < 2 * ms) await Bun.sleep(20);
    expect(Date.now() - began).toBeLessThan(ms);
  };

  test("is up at once with a copy although the login shell hangs, and ends that shell with itself", async () => {
    const support = folder("nod-home-");
    hanging(support);
    keep({ PATH: "/usr/bin:/bin" }, keptFile(support));
    const c = run({}, support);
    await upWithin(c.log, 2000);
    await until(() => existsSync(join(support, "pids")));
    c.child.kill("SIGTERM");
    await c.child.exited;
    const pids = readFileSync(join(support, "pids"), "utf8").trim().split("\n").map(Number);
    await until(() => !pids.some(isAlive));
    expect(JSON.parse(readFileSync(join(c.state, "starts.jsonl"), "utf8"))).toMatchObject({ variables: "kept", nodUp: expect.any(Number), programUp: expect.any(Number) });
  });

  test("with nothing kept it waits three seconds, and the chat says for what", async () => {
    const support = folder("nod-home-");
    hanging(support);
    const c = run({}, support);
    await upWithin(c.log, 6000);
    expect(c.log().filter(({ type }) => type === "activity").map(({ line }) => line)).toEqual(["Waiting for your login shell", "Your login shell has not answered yet, so Nod starts without your own settings from it"]);
  });
});
