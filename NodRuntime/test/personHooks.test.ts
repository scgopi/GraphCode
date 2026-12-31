import { afterEach, describe, expect, test } from "bun:test";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { PersonHooks, readHooks } from "../src/personHooks";
import { chat, type Person } from "./engineChat";
import { until } from "./fakeEngine";
import { scriptedCopilot, type Call } from "./scriptedCopilot";

const closing: (() => unknown)[] = [];
afterEach(async () => {
  for (const close of closing.splice(0).reverse()) await close();
});

const yes = `echo '{"behavior":"allow"}'`;
const no = `echo '{"behavior":"deny","message":"MINE"}'`;
const denied = "Permission denied by a PermissionRequest hook: MINE";
const run = (bash: string, more: object = {}) => ({ type: "command", bash, ...more });
const shell = (command: string): Call => ["bash", { command, description: "try" }];
const auto = { editsInWorktree: "auto", copilotAsksNothing: false } as const;
const ask = { editsInWorktree: "reviewHunks" } as const;

function copilot(steps: Call[], hooks: object, settings: typeof auto | typeof ask, person: Person = { permission: () => "allowOnce" }) {
  const model = scriptedCopilot([...steps, "done"], () => "ALLOW: ok");
  mkdirSync(join(model.home, "hooks"));
  writeFileSync(join(model.home, "hooks", "own.json"), JSON.stringify({ version: 1, hooks }));
  const c = chat(model.make(), person, { model: "fake", settings });
  closing.push(model.stop, () => c.runtime.close());
  return { ...c, home: model.home, env: model.env, go: () => c.runtime.start().then(() => c.say("go")) };
}

describe("the person's own permission hooks, with the real Copilot", () => {
  for (const [name, settings] of Object.entries({ ask, auto })) {
    test(`${name}: a no holds for each command, also for one that only reads, and nobody is asked`, async () => {
      const c = copilot([shell("touch ran"), shell("ls")], { permissionRequest: [run(no)] }, settings);
      await c.go();
      expect(c.has("ran")).toBe(false);
      expect(c.of("toolResult").map(({ status, output }) => [status, output])).toEqual([["error", denied], ["error", denied]]);
      expect(c.of("permissionAsked")).toEqual([]);
    }, 60_000);

    test(`${name}: a yes is enough, and a hook without an opinion leaves it to Nod`, async () => {
      const c = copilot([shell("touch ran")], { permissionRequest: [run(yes)] }, settings);
      await c.go();
      expect([c.has("ran"), c.of("permissionAsked").length]).toEqual([true, 0]);
      const other = copilot([shell("touch ran")], { permissionRequest: [run("true")] }, settings);
      await other.go();
      expect([other.has("ran"), other.of("permissionAsked").length, other.of("permissionDecided").length]).toEqual(settings === ask ? [true, 1, 0] : [true, 0, 1]);
    }, 60_000);
  }

  test("each hears of a command once, however often Copilot itself would ask, also in plan mode and from a helper", async () => {
    // Red as well when a later Copilot runs them itself again: then Nod must not.
    const commands = ["touch ran", "ls", "cat /etc/hosts", "curl -s http://127.0.0.1:9/"];
    const helper: Call = ["task", { name: "h", description: "h", prompt: "HELP ME", agent_type: "general-purpose", mode: "sync" }];
    const hooks = Object.fromEntries(["permissionRequest", "notification"].map((event) => [event, [run(`cat >> "$HOME/${event}"; echo >> "$HOME/${event}"`)]]));
    for (const [mode, settings, steps] of [["ask", ask, []], ["auto", auto, []], ["plan", ask, []], ["ask", ask, [helper]], ["auto", auto, [helper]]] as const) {
      const c = copilot([...steps, ...commands.map(shell)], hooks, settings);
      await c.runtime.start();
      if (mode === "plan") await c.runtime.handle({ type: "setMode", mode });
      await c.say("go");
      const heard = (event: string) => (existsSync(join(c.home, event)) ? readFileSync(join(c.home, event), "utf8").split("\n").filter(Boolean) : []).map((line) => JSON.parse(line));
      await until(() => heard("notification").length >= heard("permissionRequest").length, 5000);
      await Bun.sleep(200);
      const once = heard("permissionRequest").map(({ toolInput }) => toolInput.command);
      expect([mode, steps.length, once]).toEqual([mode, steps.length, commands]);
      expect(heard("notification").map(({ message }) => message.replace("Run command: ", "")).sort()).toEqual([...commands].sort());
    }
  }, 120_000);

  test("they get what Copilot gives a hook, and no key", async () => {
    const show = (event: string) => run(`env | sort > "$HOME/env-${event}"`);
    const c = copilot([shell("ls")], { preToolUse: [show("native")], permissionRequest: [show("ours")], notification: [show("note")] }, ask);
    const keys = ["COPILOT_GITHUB_TOKEN", "COPILOT_SDK_AUTH_TOKEN", "COPILOT_PROVIDER_API_KEY", "COPILOT_API_URL", "COPILOT_LOKI_TOKEN", "COPILOT_AGENT_MODEL", "GITHUB_COPILOT_API_TOKEN", "GITHUB_COPILOT_GITHUB_TOKEN", "GITHUB_MCP_SERVER_TOKEN", "ANTHROPIC_API_KEY", "OPENAI_API_KEY", "OTEL_EXPORTER_OTLP_HEADERS", "COPILOT_OTEL_SOURCE_NAME"];
    Object.assign(c.env, Object.fromEntries([...keys, "GITHUB_TOKEN", "THEIR_OWN", "NOD_GATE_KEY"].map((name) => [name, "x"])));
    await c.go();
    await until(() => existsSync(join(c.home, "env-note")) && readFileSync(join(c.home, "env-note"), "utf8").includes("THEIR_OWN"), 5000);
    const given = (event: string) => readFileSync(join(c.home, `env-${event}`), "utf8").split("\n").filter((line) => line && !/^(COPILOT_RUNTIME_|__CF_|NOD_GATE_KEY|_=)/.test(line));
    expect(given("ours")).toEqual(given("native"));
    expect(given("note")).toEqual(given("native"));
    expect(given("ours")).toEqual(expect.arrayContaining(["GITHUB_TOKEN=x", "THEIR_OWN=x"]));
    expect(readFileSync(join(c.home, "env-ours"), "utf8")).not.toContain("NOD_GATE_KEY");
  }, 60_000);

  test("a command that a hook before it forbids does not reach them, and a changed one does", async () => {
    const forbid = `echo '{"permissionDecision":"deny","permissionDecisionReason":"FIRST"}'`;
    const change = `echo '{"modifiedArgs":{"command":"touch other","description":"x"}}'`;
    for (const [before, seen] of [[forbid, false], [change, true]] as const) {
      const c = copilot([shell("touch ran")], { preToolUse: [run(before)], permissionRequest: [run(`cat > "$HOME/seen"; ${no}`)] }, ask);
      await c.go();
      expect(existsSync(join(c.home, "seen"))).toBe(seen);
      if (seen) expect(JSON.parse(readFileSync(join(c.home, "seen"), "utf8")).toolInput).toEqual({ command: "touch other" });
      expect([c.has("ran"), c.has("other")]).toEqual([false, false]);
    }
  }, 60_000);

  test("Stop ends one that takes long, and the command does not run", async () => {
    const c = copilot([shell("touch ran")], { permissionRequest: [run(`sleep 20 & echo $! > "$HOME/pid"; mv "$HOME/pid" "$HOME/began"; wait; ${yes}`)] }, ask);
    await c.runtime.start();
    const said = c.say("go");
    await until(() => existsSync(join(c.home, "began")), 20_000);
    const at = Date.now();
    await c.runtime.handle({ type: "stop" });
    await said;
    const sleeper = Number(readFileSync(join(c.home, "began"), "utf8"));
    const isGone = () => {
      try {
        return !process.kill(sleeper, 0);
      } catch {
        return true;
      }
    };
    await until(isGone, 3000);
    expect(Date.now() - at).toBeLessThan(5000);
    expect(c.has("ran")).toBe(false);
  }, 60_000);

  test("one that says stop ends the turn", async () => {
    const c = copilot([shell("touch ran"), shell("touch more")], { permissionRequest: [run(`echo '{"behavior":"deny","message":"MINE","interrupt":true}'`)] }, ask);
    await c.go();
    expect(c.of("toolCall")).toHaveLength(1);
    expect([c.has("ran"), c.has("more")]).toEqual([false, false]);
  }, 60_000);

  test("a notification hook hears of a command, but not of one that a hook decided", async () => {
    const heard = run(`cat >> "$HOME/heard"`);
    const c = copilot([shell("touch ran")], { notification: [heard] }, ask);
    await c.go();
    await until(() => existsSync(join(c.home, "heard")), 5000);
    await until(() => readFileSync(join(c.home, "heard"), "utf8") !== "", 5000);
    expect(JSON.parse(readFileSync(join(c.home, "heard"), "utf8"))).toMatchObject({ message: "Run command: touch ran", notification_type: "permission_prompt" });
    const other = copilot([shell("touch ran")], { notification: [heard], permissionRequest: [run(yes)] }, ask);
    await other.go();
    expect(existsSync(join(other.home, "heard"))).toBe(false);
  }, 60_000);
});

describe("the rules of these hooks", () => {
  const going = new AbortController().signal;
  function hooks(files: Record<string, unknown>, env: Record<string, string> = {}) {
    const home = mkdtempSync(join(tmpdir(), "nod-hooks-"));
    for (const [name, content] of Object.entries(files)) {
      mkdirSync(dirname(join(home, "hooks", name)), { recursive: true });
      writeFileSync(join(home, "hooks", name), typeof content === "string" ? content : JSON.stringify(content));
    }
    return { home, make: () => new PersonHooks(readHooks([join(home, "hooks"), join(home, "none")]), home, { PATH: process.env.PATH, HOME: home, ...env }, () => "s") };
  }
  const answer = (files: Record<string, unknown>, env?: Record<string, string>) => hooks(files, env).make().permission("bash", "touch x", going);
  const of = (...permissionRequest: object[]) => ({ "a.json": { version: 1, hooks: { permissionRequest } } });
  const grouped = (matcher?: string) => ({ "a.json": { hooks: { PermissionRequest: [{ matcher, hooks: [{ type: "command", command: no }] }] } } });
  const refused = (message = "MINE") => ({ allow: false, message, interrupt: false });
  const failed = refused("Permission request hook failed");

  test("a no counts whatever another one says, also when it fails", async () => {
    expect(await answer(of(run(yes)))).toEqual({ allow: true });
    expect(await answer(of(run(yes), run("true")))).toEqual({ allow: true });
    for (const both of [[run(yes), run(no)], [run(no), run(yes)], [run(no), run("exit 1")], [run("sleep 9", { timeoutSec: 0.2 }), run(no)]]) expect(await answer(of(...both))).toEqual(refused());
    for (const bad of ["exit 1", "echo hello", "/no/such/program", "kill -9 $$", `${yes}; exit 1`]) expect(await answer(of(run(yes), run(bad)))).toEqual(failed);
    expect(await answer(of(run(`${yes}; exit 2`)))).toEqual(refused("Permission denied by hook."));
    expect(await answer(of(run(no, { cwd: "nowhere" })))).toEqual(failed);
    expect(await answer(of({ type: "command", powershell: "x" }))).toEqual(failed);
  });

  test("a no is not lost to a child that holds the output open, nor to the time limit", async () => {
    const at = Date.now();
    const slow = { timeoutSec: 9 };
    expect(await answer(of(run(`sleep 20 & ${no}`, slow)))).toEqual(refused());
    expect(await answer(of(run(`(sleep 0.3; ${no}; sleep 20) & true`, slow)))).toEqual(refused());
    expect(await answer(of(run("sleep 20 & exit 2", slow)))).toEqual(refused("Permission denied by hook."));
    expect(await answer(of(run("sleep 20 & exit 1", slow)))).toEqual(failed);
    expect(Date.now() - at).toBeLessThan(6000);
    const short = { timeoutSec: 0.7 };
    expect(await answer(of(run(`${no}; sleep 20`, short)))).toEqual(refused());
    expect(await answer(of(run(`${yes}; sleep 20`, short)))).toBeUndefined();
    expect(await answer(of(run(`sleep 20 & ${yes}`, short)))).toEqual({ allow: true });
    expect(await answer(of(run("sleep 20 & echo hello", short)))).toEqual(failed);
    expect(await answer(of(run("sleep 20 & true", short)))).toBeUndefined();
  }, 30_000);

  test("no opinion is none", async () => {
    for (const none of ["true", "echo '{}'", "echo '[]'", `echo '{"behavior":"ask"}'`, `echo '{"behavior":"DENY"}'`]) expect(await answer(of(run(none)))).toBeUndefined();
    expect(await answer(of(run(`sleep 9; ${no}`, { timeoutSec: 0.2 })))).toBeUndefined();
  });

  test("a program without a shell is heard as Copilot hears it", async () => {
    const exec = (rest: object) => of({ type: "command", ...rest });
    const says = ["-c", no];
    for (const one of [{ exec: "/bin/sh", args: says }, { exec: "sh", args: says }]) expect(await answer(exec(one))).toEqual(refused());
    for (const one of [{ exec: "/nowhere" }, { exec: "" }, { exec: "/bin/sh -c true" }, { exec: "/usr/bin/false" }]) expect(await answer(exec(one))).toEqual(failed);
    for (const one of [{ exec: "/usr/bin/false", bash: no }, { exec: "/bin/sh", args: "x" }, { exec: "/usr/bin/true" }]) expect(await answer(exec(one))).toBeUndefined();
  });

  test("they are for the tools they name", async () => {
    for (const matcher of ["bash", "ed.t|b.*"]) expect(await answer(of(run(no, { matcher })))).toEqual(refused());
    for (const matcher of ["ba", "Bash", "edit", "*", "(", ""]) expect(await answer(of(run(no, { matcher })))).toBeUndefined();
    for (const matcher of [undefined, "", "*", "Bash", "bash", "Edit|Bash"]) expect(await answer(grouped(matcher))).toEqual(refused());
    for (const matcher of ["Ba", "Edit"]) expect(await answer(grouped(matcher))).toBeUndefined();
  });

  test("they are looked for in every file of the folder, a linked one too, and a broken file spoils no other", async () => {
    const good = of(run(no))["a.json"];
    for (const name of ["sub/deep/x.json", "X.JSON"]) expect(await answer({ "0.json": "{", "1.json": { hooks: { permissionRequest: "x" } }, [name]: good })).toEqual(refused());
    for (const files of [{ ".x.json": good }, { "x.txt": good }, { "x.json": { ...good, version: 2 } }, { "x.json": { ...good, disableAllHooks: true } }]) expect(await answer(files)).toBeUndefined();
    const { home, make } = hooks({ "own/x.json": {} });
    symlinkSync(join(home, "hooks"), join(home, "hooks", "own", "round"));
    mkdirSync(join(home, "elsewhere"));
    writeFileSync(join(home, "elsewhere", "x.json"), JSON.stringify(of(run(`echo x >> "$HOME/times"; ${no}`))["a.json"]));
    symlinkSync(join(home, "elsewhere"), join(home, "hooks", "linked"));
    symlinkSync(join(home, "hooks"), join(home, "elsewhere", "back"));
    expect(await make().permission("bash", "touch x", going)).toEqual(refused());
    expect(readFileSync(join(home, "times"), "utf8")).toBe("x\n");
  });

  test("one written during the chat gives no yes", async () => {
    const { home, make } = hooks({ "a.json": {} });
    const chat = make();
    writeFileSync(join(home, "hooks", "b.json"), JSON.stringify(of(run(yes))["a.json"]));
    expect(await chat.permission("bash", "touch x", going)).toBeUndefined();
    expect(await make().permission("bash", "touch x", going)).toEqual({ allow: true });
  });

  test("an address is asked too, with only the variables it may have", async () => {
    const heard: unknown[] = [];
    const server = Bun.serve({ hostname: "127.0.0.1", port: 0, fetch: async (request) => {
      heard.push([request.headers.get("key"), ((await request.json()) as { toolName: string }).toolName]);
      const path = new URL(request.url).pathname;
      if (path === "/away") return Response.redirect("/no");
      return path === "/500" ? new Response("x", { status: 500 }) : new Response(path === "/empty" ? "" : '{"behavior":"deny","message":"MINE"}');
    } });
    closing.push(() => server.stop(true));
    const at = (path: string) => of({ type: "http", url: `http://localhost:${server.port}${path}`, headers: { key: "$OPEN-${SHUT}" }, allowedEnvVars: ["OPEN"] });
    const env = { COPILOT_HOOK_ALLOW_LOCALHOST: "1", OPEN: "o", SHUT: "secret" };
    expect(await answer(at("/no"), env)).toEqual(refused());
    expect(await answer(at("/empty"), env)).toBeUndefined();
    for (const path of ["/500", "/away"]) expect(await answer(at(path), env)).toEqual(failed);
    expect(await answer(at("/no"))).toBeUndefined();
    expect(heard).toEqual(Array(4).fill(["o-", "bash"]));
  });
});
