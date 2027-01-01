import { afterEach, describe, expect, setDefaultTimeout, test } from "bun:test";
import { chmodSync, existsSync, readdirSync, readFileSync, statSync, symlinkSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { ALONE_MS, apply, applyWhole, FIRST_MS, firstTurnWait, GIVEN_MS, keep, keptFile, readKept, readLoginVariables, takeVariables, withoutSecrets, type Variables } from "../src/loginVariables";
import { isPrivatePath } from "../src/privatePlaces";
import { chat, folder } from "./engineChat";
import { FakeEngine, until } from "./fakeEngine";

setDefaultTimeout(30_000);

const closing: (() => unknown)[] = [];
afterEach(async () => {
  for (const close of closing.splice(0).reverse()) await close();
});

/** A stand-in for the login shell: this script, then what the real one is asked for. */
const shell = (script: string) => [["/bin/bash", "-c", script]];
const TELL = "/usr/bin/env -0 >&21; printf '\\0nod-end\\0' >&21";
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

  test.each(["", "trap '' HUP; "])("one that hangs is ended with all it started (%s)", async (deaf) => {
    const file = join(folder(), "pids");
    const began = Date.now();
    expect(await readLoginVariables(700, { PATH: "/usr/bin:/bin" }, shell(`${deaf}sleep 60 & echo $$ $! > ${file}; wait`))).toBeUndefined();
    expect(Date.now() - began).toBeLessThan(3000);
    const pids = readFileSync(file, "utf8").trim().split(" ").map(Number);
    await until(() => !pids.some(isAlive));
  });

  test.each([["fails", "exit 3"], ["says nothing", "true"], ["is cut off", "printf 'PATH=/half' >&21"], ["has no PATH", "printf 'A=1\\0nod-end\\0' >&21"]])("one that %s gives nothing", async (_, script) => {
    expect(await readLoginVariables(5000, { PATH: "/usr/bin:/bin" }, shell(script))).toBeUndefined();
  });

  test.each([["", ""], ["trap '' HUP; kill -HUP 0; ", ""], ["", "trap '' HUP; "]])("one that hangs ends with a Nod that is killed, also while other programs of it go on (%s|%s)", async (deaf, deafChild) => {
    const home = folder();
    const file = join(home, "pids");
    const script = join(home, "nod.ts");
    writeFileSync(script, `import { readLoginVariables } from ${JSON.stringify(join(import.meta.dir, "../src/loginVariables"))};
      void readLoginVariables(60_000, { PATH: "/usr/bin:/bin" }, [["/bin/bash", "-c", ${JSON.stringify(`${deaf}(${deafChild}exec sleep 60) & echo $$ $! > ${file}; wait`)}]]);
      while (!(await Bun.file(${JSON.stringify(file)}).exists())) await Bun.sleep(10);
      const other = Bun.spawn(["/bin/sleep", "60"], { stdio: ["ignore", "ignore", "ignore"] });
      await Bun.write(${JSON.stringify(join(home, "other"))}, String(other.pid));
      await Bun.sleep(60_000);`);
    const nod = Bun.spawn([process.execPath, script], { stdio: ["ignore", "ignore", "inherit"] });
    closing.push(() => nod.kill("SIGKILL"));
    await until(() => existsSync(join(home, "other")) && readFileSync(join(home, "other"), "utf8") !== "");
    const other = Number(readFileSync(join(home, "other"), "utf8"));
    closing.push(() => isAlive(other) && process.kill(other, "SIGKILL"));
    const pids = readFileSync(file, "utf8").trim().split(" ").map(Number);
    closing.push(() => pids.filter(isAlive).forEach((pid) => process.kill(pid, "SIGKILL")));
    expect(pids.every(isAlive)).toBe(true);
    nod.kill("SIGKILL");
    await nod.exited;
    await until(() => !pids.some(isAlive));
    expect(isAlive(other)).toBe(true);
  });

  test("it finds nothing of how it is watched: no child, no open file, no signal it does not hear", async () => {
    const file = join(folder(), "programs");
    const found = await readLoginVariables(10_000, { PATH: "/usr/bin:/bin" }, shell(`ps -Ao ppid= > ${file}; [ -e /dev/fd/4 ] && export FOUR=open; export ME=$$ DEAF="$(/bin/sh -c 'kill -HUP $$; echo deaf')"; ${TELL}`));
    expect(found).toMatchObject({ DEAF: "" });
    expect(found).not.toHaveProperty("FOUR");
    // The `ps` itself.
    expect(readFileSync(file, "utf8").split("\n").filter((parent) => parent.trim() === found!.ME)).toHaveLength(1);
  });

  test("asking leaves no program behind, and no open file but the one it was answered on", async () => {
    const files = () => readdirSync("/dev/fd").length;
    const file = join(folder(), "groups");
    const ask = () => readLoginVariables(10_000, { PATH: "/usr/bin:/bin" }, shell(`echo $$ >> ${file}; export A=1; ${TELL}`));
    await ask();
    const before = files();
    for (let i = 0; i < 8; i++) expect(await ask()).toMatchObject({ A: "1" });
    await until(() => files() <= before + 8 + 2);
    const groups = readFileSync(file, "utf8").trim().split("\n").map(Number);
    expect(groups).toHaveLength(9);
    await until(() => !groups.some((group) => isAlive(-group)));
  });

  test("when the first way leads nowhere the second is tried", async () => {
    const found = await readLoginVariables(10_000, { PATH: "/usr/bin:/bin" }, [...shell("exit 1"), ...shell(`export WAY=second; ${TELL}`)]);
    expect(found).toMatchObject({ WAY: "second" });
  });

  const hasZsh = ["/bin/zsh", "/usr/bin/zsh", "/usr/local/bin/zsh"].some((path) => existsSync(path));
  test.skipIf(!hasZsh)("the shells of this machine read the files of both, in a terminal, and nothing is left running", async () => {
    const home = folder();
    writeFileSync(join(home, ".bash_profile"), "export A=bash; [ -t 1 ] && export BASH_SAW=terminal\n");
    writeFileSync(join(home, ".zshrc"), `export B=zsh GPG_TTY=$(tty); [ -t 0 ] && export ZSH_SAW=terminal; sleep 60 & echo $! >> ${home}/pids\n`);
    const found = await readLoginVariables(25_000, { HOME: home, PATH: "/usr/bin:/bin" });
    expect(found).toMatchObject({ A: "bash", B: "zsh", BASH_SAW: "terminal", ZSH_SAW: "terminal", PATH: expect.stringContaining("/usr/bin") });
    expect(found).not.toHaveProperty("GPG_TTY");
    const pids = readFileSync(join(home, "pids"), "utf8").trim().split("\n").map(Number);
    expect(pids).toHaveLength(1);
    await until(() => !pids.some(isAlive));
  });
});

describe("the kept copy", () => {
  const secrets: Variables = {
    OPENAI_API_KEY: "x", GH_TOKEN: "x", DB_PASSWORD: "x", MYSQL_PWD: "x", MY_SECRET: "x", BASIC_AUTH: "x", AWS_CREDENTIALS: "x", SESSION_COOKIE: "x", SLACK_WEBHOOK: "x", GITLAB_PAT: "x",
    PLAIN_A: "sk-abc", PLAIN_B: "ghp_abc", PLAIN_C: "postgres://me:word@host/db", PLAIN_D: "A1b2C3d4E5f6G7h8I9j0K", PLAIN_E: "-----BEGIN RSA", PLAIN_F: "Bearer abc", PLAIN_G: "a,AKIA123",
    // Nothing about these says that they are secret, so what is not known to be harmless counts as one.
    MINE: "plain", STRIPE: "whsec_abcDEF", CLOUDFLARE: "v1.0-abc", WORDS: "abcdefghijklmnopqrstuvwxyzabcdefgh", FEED: "https://h/x?key=abc1", NPM_CONFIG_REGISTRY: "https://r.example.com",
    HTTPS_PROXY: "http://me:word@proxy:1", ALL_PROXY: "https://abcdefgh@host", DATA_DIR: "https://h/x?key=abc1", OTHER_HOME: "abc123", KEYS_DIR: "/keys", EDITOR: "vim --token=abc",
  };
  const plain: Variables = { PATH: "/nix/store/0c1gv8m4x5q7z9abcdefgh2j3k4-tool/bin:/opt/sk-tools/bin:/me/Basic Tools/bin:/usr/bin", VISUAL: "code --wait", http_proxy: "http://proxy.local:8080", NO_PROXY: "localhost,127.0.0.1,.local", NVM_DIR: "/me/.nvm", LANG: "en_US.UTF-8", JAVA_HOME: "/Library/Java/Home", MANPAGER: "less -R" };

  test("holds no secret, by name or by value", () => {
    expect(withoutSecrets({ ...secrets, ...plain })).toEqual(plain);
    expect(withoutSecrets({ PATH: "/usr/bin:https://me:word@host:." })).toEqual({ PATH: "/usr/bin" });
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

  test("takes what it was given at once, asks the shell beside it, and hands the bundle to no program", async () => {
    const env = direct({ NOD_VARIABLES: given({ PATH: "/mine", MY_KEY: "k", TMPDIR: "/other", ZMX_DIR: "/other", NOD_STATE: "/other" }) });
    const start = await takeVariables({ env, file: keptFile(folder()), read: async () => ({ PATH: "/newer" }) });
    expect(start.from).toBe("given");
    expect(env).toEqual({ PATH: "/mine", MY_KEY: "k", TMPDIR: "/own/tmp" });
    expect(await start.later).toEqual({ PATH: "/newer" });
  });

  test.each(["given", "kept"])("the shell is asked with what was there before, not with what was %s", async (how) => {
    const file = keptFile(folder());
    const old = { PATH: "/old:/usr/bin", HTTPS_PROXY: "http://old.proxy:1" };
    if (how === "kept") keep(old, file);
    const env = direct(how === "given" ? { NOD_VARIABLES: given(old) } : {});
    const start = await takeVariables({ env, file, read: async (asked) => (await Bun.sleep(20), { ...asked, PATH: `/old:${asked.PATH}` }) as Variables });
    expect(env).toMatchObject(old);
    const found = (await start.later)!;
    expect(found).toEqual({ PATH: "/old:/usr/bin", TMPDIR: "/own/tmp" });
    expect(applyWhole(found, start.names!, env)).toBe(true);
    expect(env).toEqual({ PATH: "/old:/usr/bin", TMPDIR: "/own/tmp" });
    expect(readKept(file)).toEqual({ PATH: "/old:/usr/bin" });
  });

  test("what a library set for itself since then stays, and starts no program again", async () => {
    const env = direct({ NOD_VARIABLES: given({ PATH: "/mine" }) });
    const start = await takeVariables({ env, file: keptFile(folder()), read: async () => ({ PATH: "/mine" }) });
    env.CLAUDE_AGENT_SDK_VERSION = "1";
    expect(applyWhole((await start.later)!, start.names!, env)).toBe(false);
    expect(env).toEqual({ PATH: "/mine", TMPDIR: "/own/tmp", CLAUDE_AGENT_SDK_VERSION: "1" });
  });

  test("a shell that says the same again changes nothing, also where a name is new in every shell", () => {
    const env: Record<string, string | undefined> = { PATH: "/run/fnm_multishells/1_2/bin:/usr/bin", FNM_MULTISHELL_PATH: "/run/fnm_multishells/1_2", STARSHIP_SESSION_KEY: "1", NOD_STATE: "/mine", TMPDIR: "/own/tmp", GONE: undefined };
    expect(applyWhole({ PATH: "/run/fnm_multishells/3_4/bin:/usr/bin", FNM_MULTISHELL_PATH: "/run/fnm_multishells/3_4", STARSHIP_SESSION_KEY: "2" }, Object.keys(env), env)).toBe(false);
    expect(env).toMatchObject({ PATH: "/run/fnm_multishells/3_4/bin:/usr/bin", NOD_STATE: "/mine", TMPDIR: "/own/tmp" });
    expect(applyWhole({ PATH: "/run/fnm_multishells/3_4/bin:/bin" }, Object.keys(env), env)).toBe(true);
  });

  test("what belongs to this process stays, whoever says otherwise", () => {
    const env = { NOD_STATE: "/mine", ZMX_SESSION: "mine", PATH: "/a" };
    expect(apply({ NOD_STATE: "/other", ZMX_SESSION: "other", GRAPHCODE_NODE_ID: "other", PWD: "/other", PATH: "/a" }, env)).toBe(false);
    expect(env).toEqual({ NOD_STATE: "/mine", ZMX_SESSION: "mine", PATH: "/a" });
  });

  const ago = (seconds: number) => String(Math.floor(Date.now() / 1000) - seconds);

  test.each([
    ["just read", ago(0), 0],
    ["nine minutes old", ago(540), 0],
    ["eleven minutes old", ago(660), GIVEN_MS],
    ["from a clock that was ahead", ago(-60), GIVEN_MS],
    ["of an unknown age", undefined, GIVEN_MS],
    ["with an empty time", "", GIVEN_MS],
    ["with no time in it", "soon", GIVEN_MS],
  ])("the first message waits for the shell only as long as what was given may be old: %s", async (_, at, wait) => {
    const env = direct({ NOD_VARIABLES: given({ PATH: "/mine" }), ...(at === undefined ? {} : { NOD_VARIABLES_AT: at }) });
    const start = await takeVariables({ env, file: keptFile(folder()), read: never });
    expect([firstTurnWait(start, false), firstTurnWait(start, true)]).toEqual([wait, ALONE_MS]);
    expect("NOD_VARIABLES_AT" in env).toBe(false);
  });

  test("a time without variables shortens no wait", async () => {
    const file = keptFile(folder());
    const start = (more = {}) => takeVariables({ env: direct({ NOD_VARIABLES_AT: ago(0), ...more }), file, read: never, firstMs: 20 });
    expect(firstTurnWait(await start(), false)).toBe(0);
    keep({ PATH: "/kept" }, file);
    for (const more of [{}, { NOD_VARIABLES: "%%%" }]) {
      const kept = await start(more);
      expect([kept.from, firstTurnWait(kept, false), firstTurnWait(kept, true)]).toEqual(["kept", FIRST_MS, ALONE_MS]);
    }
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

  function held(mostMs: number, longMs?: number, hasKeys?: boolean, sayAfterMs?: number, engine = new Renewable()) {
    const answer = Promise.withResolvers<void>();
    const c = chat(engine, undefined, longMs ? { longMs } : {});
    closing.push(() => c.runtime.close());
    c.runtime.holdFirstTurn(answer.promise.then(() => void c.runtime.renewEngine(() => ({ mcpServers: servers }))), mostMs, hasKeys, sayAfterMs);
    return { ...c, engine, answer };
  }

  test("is there before the first message goes out, and the chat is up meanwhile", async () => {
    const { engine, answer, runtime, of } = held(10_000);
    await runtime.start("go");
    await Bun.sleep(80);
    expect([of("sessionStarted").length, engine.turns.length]).toEqual([1, 0]);
    answer.resolve();
    await runtime.whenIdle();
    expect([engine.renewed, engine.turns]).toEqual([[servers], ["go"]]);
    expect(of("activity")).toEqual([]);
  });

  test.each([[false, "without the keys it sets"], [true, "with the settings and keys it gave before"]])("is not waited for without end, and the chat says so (%s)", async (hasKeys, how) => {
    const { engine, answer, runtime, of, say } = held(200, 50, hasKeys);
    await runtime.start("go");
    await runtime.whenIdle();
    expect(engine.turns).toEqual(["go"]);
    expect(of("activity").map(({ line }) => line)).toEqual(["Waiting for your login shell", `Your login shell has not answered yet. Until it does, this chat runs ${how}`]);
    answer.resolve();
    await until(() => engine.renewed.length === 1);
    await say("two");
    expect(engine.turns).toEqual(["go", "two"]);
  });

  const slow = () => new Renewable([async () => (await Bun.sleep(500), { lastMessage: "ok" })]);

  test.each([0, 50])("a message that did not wait for it to the end says nothing when it answers soon after (%i ms)", async (mostMs) => {
    const { engine, answer, runtime, of } = held(mostMs, undefined, true, 300, slow());
    await runtime.start("go");
    await until(() => engine.turns.length === 1);
    answer.resolve();
    await runtime.whenIdle();
    expect(of("activity")).toEqual([]);
    expect(engine.renewed).toEqual([servers]);
  });

  test.each([0, 50])("one that is still silent later is spoken of once, in the turn that runs (%i ms)", async (mostMs) => {
    const { engine, runtime, of } = held(mostMs, undefined, true, 300, slow());
    await runtime.start("go");
    await until(() => engine.turns.length === 1);
    expect(of("activity")).toEqual([]);
    await runtime.whenIdle();
    expect(of("activity").map(({ line }) => line)).toEqual(["Your login shell has not answered yet. Until it does, this chat runs with the settings and keys it gave before"]);
  });

  test("a chat nobody wrote in says nothing about it", async () => {
    for (const [mostMs, sayAfterMs] of [[60, 60], [0, 60]]) {
      const { runtime, of } = held(mostMs!, undefined, true, sayAfterMs);
      await runtime.start();
      await Bun.sleep(120);
      expect(of("activity")).toEqual([]);
    }
  });

  test("a first message that waits for it can be stopped", async () => {
    const { engine, runtime } = held(10_000);
    await runtime.start("go");
    await runtime.stop();
    await until(() => !runtime.isBusy);
    expect(engine.turns).toEqual([]);
  });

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
  function run(env: Record<string, string>, support = folder("nod-home-"), more: string[] = []) {
    const state = join(support, "nod", "node");
    const child = Bun.spawn([process.execPath, join(import.meta.dir, "../src/main.ts"), "--node", "node", "--cwd", folder(), "--engine", "codex", ...more], {
      env: { PATH: "/usr/bin:/bin", HOME: support, GRAPHCODE_SUPPORT_DIR: support, NOD_STATE: state, NOD_DIRECT: "1", ...env },
      stdin: "pipe", stdout: "ignore", stderr: "inherit",
    });
    closing.push(async () => {
      child.kill("SIGKILL");
      await child.exited;
      await until(() => !shellsOf(support).some(isAlive));
    });
    const log = () => (existsSync(join(state, "events.jsonl")) ? readFileSync(join(state, "events.jsonl"), "utf8").trim().split("\n").filter(Boolean).map((line) => JSON.parse(line)) : []);
    return { child, state, support, log };
  }
  const shellsOf = (home: string) => (existsSync(join(home, "pids")) ? readFileSync(join(home, "pids"), "utf8").trim().split("\n").map(Number) : []);
  const hanging = (home: string) => {
    for (const name of [".bash_profile", ".zshenv"]) writeFileSync(join(home, name), `trap '' HUP\necho $$ >> ${home}/pids\nsleep 60\n`);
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

  test("says in its folder that it runs, and leaves that behind only when it is killed", async () => {
    await Promise.all((["SIGTERM", "SIGINT", "SIGHUP", "SIGKILL"] as const).map(async (signal) => {
      const support = folder("nod-home-");
      keep({ PATH: "/usr/bin:/bin" }, keptFile(support));
      const c = run({}, support);
      const running = join(c.state, "running");
      await until(() => existsSync(running) && readFileSync(running, "utf8") !== "");
      expect(readFileSync(running, "utf8")).toBe(String(c.child.pid));
      c.child.kill(signal);
      await c.child.exited;
      expect(existsSync(running)).toBe(signal === "SIGKILL");
    }));
  });

  test("the first message waits three seconds where a person waits, and longer in a loop nobody watches", async () => {
    const lines = await Promise.all(["false", "true"].map(async (unattended) => {
      const support = folder("nod-home-");
      hanging(support);
      keep({ PATH: "/usr/bin:/bin" }, keptFile(support));
      const c = run({}, support, ["--prompt", "go", ...(unattended === "true" ? ["--unattended"] : [])]);
      await upWithin(c.log, 4000);
      await Bun.sleep(4500);
      return c.log().filter(({ line }) => line?.includes("login shell")).map(({ line }) => line);
    }));
    expect(lines).toEqual([["Your login shell has not answered yet. Until it does, this chat runs without the keys it sets"], ["Waiting for your login shell"]]);
  }, 20_000);

  test("the first message goes out at once with variables read minutes ago, after a second with older ones", async () => {
    const waits = await Promise.all([60, 3600].map(async (age) => {
      const support = folder("nod-home-");
      hanging(support);
      const c = run({ NOD_VARIABLES: given({ PATH: "/usr/bin:/bin" }), NOD_VARIABLES_AT: String(Math.floor(Date.now() / 1000) - age) }, support, ["--prompt", "go"]);
      const seen = async (kind: string) => {
        while (!c.log().some(({ type }) => type === kind)) await Bun.sleep(10);
        return Date.now();
      };
      const up = await seen("sessionStarted");
      return { ms: (await seen("turnStarted")) - up, said: c.log().some(({ line }) => line?.includes("login shell")) };
    }));
    expect(waits.map(({ said }) => said)).toEqual([false, false]);
    expect(waits[0]!.ms).toBeLessThan(500);
    expect(waits[1]!.ms).toBeGreaterThan(500);
    expect(waits[1]!.ms).toBeLessThan(2000);
  }, 20_000);

  test("with nothing kept it waits three seconds, and the chat says for what", async () => {
    const support = folder("nod-home-");
    hanging(support);
    const c = run({}, support);
    await upWithin(c.log, 6000);
    expect(c.log().filter(({ type }) => type === "activity").map(({ line }) => line)).toEqual(["Waiting for your login shell", "Your login shell has not answered yet, so Nod starts without your own settings from it"]);
  });
});
