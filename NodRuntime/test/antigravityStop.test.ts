import { afterEach, describe, expect, test } from "bun:test";
import { execFileSync, spawn } from "node:child_process";
import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { Commands } from "../src/processes";
import { folder, type Person } from "./engineChat";
import { until } from "./fakeEngine";
import { standInAgy, type AgyStandIn } from "./standInAgy";

const lastPath = process.env.PATH;
const open: { runtime: { close(): Promise<unknown> } }[] = [];
const pids: number[] = [];
afterEach(async () => {
  process.env.PATH = lastPath;
  for (const { runtime } of open.splice(0)) await runtime.close();
  for (const pid of pids.splice(0)) if (isRunning(pid)) process.kill(pid, "SIGKILL");
});

const isRunning = (pid: number) => { try { return process.kill(pid, 0); } catch { return false; } };
const allow: Person = { permission: () => "allowOnce" };

function agy(standIn: AgyStandIn, person?: Person, options?: Parameters<typeof standInAgy>[2]) {
  const c = standInAgy(standIn, person, options);
  open.push(c);
  return c;
}
type Chat = ReturnType<typeof agy>;
const starts = (c: Chat) => c.received().filter(({ started }) => started).length;
const cancels = (c: Chat) => c.sent("session/cancel").length;
const pidIn = async (c: Chat, name: string) => {
  await until(() => existsSync(c.path(name)) && readFileSync(c.path(name), "utf8").endsWith("\n"), 5000);
  const pid = Number(readFileSync(c.path(name), "utf8"));
  pids.push(pid);
  return pid;
};
/** Seconds until the turn that is stopped now is over. */
async function stop(c: Chat): Promise<number> {
  const from = performance.now();
  await c.runtime.stop();
  await c.runtime.whenIdle();
  return (performance.now() - from) / 1000;
}

const waits: AgyStandIn["turn"] = async ({ say, sleep }, index) => {
  if (index === 0) await sleep(20_000);
  say("ok");
};

describe("a stop that Antigravity answers", () => {
  test.each([0, 1500])("leaves it running, whatever the plan takes: %d ms", async (usageMs) => {
    const c = agy({ turn: waits, usageMs });
    await c.runtime.start("one");
    await until(() => c.messages().length === 1, 5000);
    expect(await stop(c)).toBeLessThan(0.4);
    expect([starts(c), cancels(c), c.engine.isReady]).toEqual([1, 1, true]);
    c.runtime.send("two", "queue");
    await until(() => c.of("turnEnded").length === 2, 5000);
    expect(c.messages()).toEqual(["one", "two"]);
    expect([starts(c), c.sent("session/resume").length, c.of("failure")]).toEqual([1, 0, []]);
    expect(c.of("turnEnded").map(({ stopped }) => stopped)).toEqual([true, undefined]);
    // The two messages, and what is left of the plan after the second alone.
    expect(c.sent("session/prompt").length).toBe(3);
  });

  test("and comes once it has answered is over at once, and tells it nothing", async () => {
    const c = agy({ turn: ({ say }) => say("ok"), usageMs: 2500 });
    await c.runtime.start("one");
    await until(() => c.sent("session/prompt").length === 2, 5000);
    expect(await stop(c)).toBeLessThan(0.4);
    expect(c.engine.isReady).toBe(true);
    c.runtime.send("two", "queue");
    await until(() => c.messages().length === 2, 5000);
    expect([starts(c), cancels(c)]).toEqual([1, 0]);
  });

  test("brings what was sent meanwhile to the same process, once", async () => {
    const c = agy({ turn: waits });
    await c.runtime.start("one");
    await until(() => c.messages().length === 1, 5000);
    c.runtime.send("[graphcode] mail", "queue");
    c.runtime.send("mine", "steer");
    await stop(c);
    await c.runtime.whenIdle();
    const [, second, ...more] = c.messages();
    expect(more).toEqual([]);
    expect(second).toMatch(/mail[^]*mine/);
    expect([second!.split("mail").length, second!.split("mine").length, starts(c)]).toEqual([2, 2, 1]);
  });

  test("ends a command that runs on without its parent, and none of an earlier turn", async () => {
    const c = agy({ turn: async ({ tool, sleep, say, cwd }, index) => {
      const { spawn } = await import("node:child_process");
      if (index === 2) return say("ok");
      const name = index === 0 ? "server" : "orphan";
      await tool(name, "run_command", { CommandLine: `run ${name}`, WaitMsBeforeAsync: 100 });
      spawn("/bin/sh", ["-c", index === 0 ? `sleep 60 & echo $! > server; wait` : `sleep 60 & echo $! > orphan; sleep 2`], { cwd, stdio: "ignore" });
      if (index === 0) await new Promise((resolve) => setTimeout(resolve, 4000));
      else await sleep(20_000);
    } }, allow);
    await c.runtime.start("one");
    await c.runtime.whenIdle();
    const server = await pidIn(c, "server");
    c.runtime.send("two", "queue");
    const orphan = await pidIn(c, "orphan");
    await new Promise((resolve) => setTimeout(resolve, 3500));
    expect(isRunning(orphan)).toBe(true);
    await stop(c);
    expect([isRunning(orphan), isRunning(server), starts(c)]).toEqual([false, true, 1]);
  }, 25_000);

  test("ends a command that began a moment ago", async () => {
    const c = agy({ turn: async ({ tool, sleep, cwd }) => {
      const { spawn } = await import("node:child_process");
      await tool("c", "run_command", { CommandLine: "run", WaitMsBeforeAsync: 100 });
      await new Promise((resolve) => setTimeout(resolve, 200));
      spawn("/bin/sh", ["-c", "sleep 60 & echo $! > new; wait"], { cwd, stdio: "ignore" });
      await sleep(20_000);
    } }, allow);
    await c.runtime.start("one");
    const pid = await pidIn(c, "new");
    await stop(c);
    expect([isRunning(pid), starts(c)]).toEqual([false, 1]);
  });

  test("only once its command is gone finds the command ended", async () => {
    const c = agy({ ignoresCancel: true, turn: async ({ tool, cwd }) => {
      const { spawn } = await import("node:child_process");
      await tool("c", "run_command", { CommandLine: "run", WaitMsBeforeAsync: 100 });
      const command = spawn("/bin/sh", ["-c", "echo $$ > own; exec sleep 60"], { cwd, stdio: "ignore" });
      await new Promise((resolve) => command.on("exit", resolve));
    } }, allow);
    await c.runtime.start("one");
    const pid = await pidIn(c, "own");
    expect(await stop(c)).toBeLessThan(4);
    expect([isRunning(pid), starts(c), c.engine.isReady]).toEqual([false, 1, true]);
  });

  test("ends it all the same where nobody can tell what its commands left behind", async () => {
    const c = agy({ turn: async ({ tool, sleep, text }) => {
      if (!text.includes("one")) return;
      await tool("c", "run_command", { CommandLine: "make", WaitMsBeforeAsync: 100 });
      await sleep(20_000);
    } }, allow, { patienceMs: 500 });
    const at = folder();
    writeFileSync(join(at, "ps"), "#!/bin/sh\nexit 1\n", { mode: 0o755 });
    process.env.PATH = `${at}:${lastPath}`;
    await c.runtime.start("one");
    await until(() => c.of("toolResult").length === 1, 5000);
    await stop(c);
    expect(c.engine.isReady).toBe(false);
    process.env.PATH = lastPath;
    await c.say("two");
    expect([starts(c), c.messages()]).toEqual([2, ["one", "two"]]);
  }, 20_000);

  test("a call it left behind is refused in the next turn", async () => {
    const c = agy({ isSilent: true, turn: async ({ hook, session, sleep, say }, index) => {
      if (index === 0) {
        await hook("PreInvocation");
        return sleep(20_000);
      }
      const { decision } = await hook("PreToolUse", { conversationId: session, toolCall: { id: "late", name: "run_command", args: { CommandLine: "touch late", WaitMsBeforeAsync: 100 } } });
      await hook("PreInvocation");
      say(`late: ${decision}`);
    } }, allow);
    await c.runtime.start("one");
    await until(() => c.messages().length === 1, 5000);
    await stop(c);
    await c.say("two");
    expect([c.of("turnEnded").at(-1)?.summary, c.of("permissionAsked"), c.of("toolCall"), c.of("failure")]).toEqual(["late: deny", [], [], []]);
  });
});

describe("what comes late of a stopped turn", () => {
  /** The first turn says and does something and is stopped. The second sends `late`, before or after its hook. */
  async function late(update: object | string, isAnnounced = false, more = "") {
    const turn = new Function(`return async ({ hook, request, sleep, update, say, session, text }) => {
      if (text === "one") {
        await hook("PreInvocation");
        update({ sessionUpdate: "agent_message_chunk", messageId: "first-1", content: { type: "text", text: "first" } });
        const args = { CommandLine: "ls", WaitMsBeforeAsync: 100 };
        update({ sessionUpdate: "tool_call", toolCallId: "call-1", name: "run_command", title: "ls", rawInput: args, status: "in_progress" });
        await hook("PreToolUse", { conversationId: session, toolCall: { id: "call-1", name: "run_command", args } });
        return sleep(20000);
      }
      if (text === "two" && ${isAnnounced}) await hook("PreInvocation");
      if (text === "two") { ${typeof update === "string" ? update : `update(${JSON.stringify(update)})`}; }
      await new Promise((resolve) => setTimeout(resolve, 200));
      ${more}
      if (!${isAnnounced}) await hook("PreInvocation");
      say("fine");
    }`)();
    const c = agy({ isSilent: true, turn }, allow);
    await c.runtime.start("one");
    await until(() => c.of("permissionResolved").length === 1, 5000);
    await stop(c);
    await c.say("two");
    return c;
  }
  const words = (messageId: string) => ({ sessionUpdate: "agent_message_chunk", messageId, content: { type: "text", text: "LATE" } });
  const thought = (messageId: string) => ({ ...words(messageId), sessionUpdate: "agent_thought_chunk" });
  const done = (toolCallId: string) => ({ sessionUpdate: "tool_call_update", toolCallId, name: "run_command", title: "ls", status: "completed", rawInput: {} });
  const failures = (c: Chat) => c.of("failure").map(({ message }) => message);

  test.each<[string, object, boolean]>([
    ["its words", words("first-1"), false],
    ["its words, after the hook", words("first-1"), true],
    ["the end of its step", done("call-1"), false],
    ["the end of its step, after the hook", done("call-1"), true],
    ["words nobody knows", words("other"), false],
    ["a thought nobody knows", thought("other"), false],
  ])("%s: passed over", async (_, update, isAnnounced) => {
    const c = await late(update, isAnnounced);
    expect([failures(c), c.of("turnEnded").at(-1)?.summary, starts(c)]).toEqual([[], "fine", 1]);
    expect(c.of("assistantText").some(({ delta }) => delta.includes("LATE"))).toBe(false);
  });

  test.each<[string, object]>([
    ["the end of a step nobody knows", done("other")],
    ["a new step", { ...done("other"), sessionUpdate: "tool_call", status: "in_progress" }],
  ])("%s ends the program, and the chat goes on", async (_, update) => {
    const c = await late(update);
    expect(failures(c)).toEqual([expect.stringContaining("Send your message again")]);
    await c.say("three");
    expect([failures(c).length, c.of("turnEnded").at(-1)?.summary, starts(c), c.sent("session/resume").length, c.messages()]).toEqual([1, "fine", 2, 1, ["one", "two", "three"]]);
  });

  const hook = 'await hook("PreInvocation");';
  const args = '{ CommandLine: "touch z", WaitMsBeforeAsync: 100 }';
  const call = `const no = await hook("PreToolUse", { conversationId: session, toolCall: { id: "late", name: "run_command", args: ${args} } });`;
  const ends = (status: string) => `update({ sessionUpdate: "tool_call_update", toolCallId: "late", name: "run_command", title: "touch z", status: "${status}", rawInput: ${args} });`;
  const asks = (id: string) => `const { outcome } = await request("session/request_permission", { sessionId: session, toolCall: { toolCallId: "${id}", title: "ls", rawInput: {} } }); update({ sessionUpdate: "agent_message_chunk", messageId: "answer", content: { type: "text", text: outcome.optionId } });`;
  const texts = (c: Chat) => c.of("assistantText").map(({ delta }) => delta).join("");

  test.each<[string, string]>([
    ["and its end before the hook", `${call} ${ends("failed")} ${hook}`],
    ["and its end after the hook", `${call} ${hook} ${ends("failed")}`],
    ["with its start told as well", `${call} update({ sessionUpdate: "tool_call", toolCallId: "late", name: "run_command", title: "touch z", status: "in_progress", rawInput: ${args} }); ${hook} ${ends("failed")}`],
  ])("a call that was refused, %s: passed over", async (_, script) => {
    const c = await late(script, false, "return say('fine');");
    expect([failures(c), c.of("turnEnded").at(-1)?.summary, starts(c), c.of("permissionAsked").length]).toEqual([[], "fine", 1, 1]);
  });

  test("a call that was refused and is done all the same ends the chat as ever", async () => {
    expect(failures(await late(`${call} ${hook} ${ends("completed")}`, false, "return;"))).toEqual([expect.stringContaining("without asking")]);
  });

  test.each<[string, string]>([
    ["of its step", asks("call-1")],
    ["of a call that was refused", `${call} ${asks("late")}`],
  ])("a question %s is answered with no, and nobody is asked", async (_, script) => {
    const c = await late(script.replace("const { outcome }", `${script.includes("PreToolUse") ? hook : ""} const { outcome }`), !script.includes("PreToolUse"));
    expect([failures(c), c.of("turnEnded").at(-1)?.summary, starts(c), c.of("permissionAsked").length]).toEqual([[], expect.stringContaining("fine"), 1, 1]);
    expect(texts(c)).toContain("deny");
  });

  test("a question nobody knows ends the chat as ever", async () => {
    expect(failures(await late(asks("other"), true))).toEqual([expect.stringContaining("not what Nod was asked about")]);
  });

  test("a step nobody knows, once the turn is announced, ends the chat as ever", async () => {
    expect(failures(await late(done("other"), true))).toEqual([expect.stringContaining("does not go on with Antigravity")]);
  });

  test("words in a turn that is never announced end the chat as ever", async () => {
    expect(failures(await late(words("other"), false, "return;"))).toEqual([expect.stringContaining("without Nod’s check in place")]);
  });
});

test("Antigravity that answers a stop and then hangs is started again, and the next message goes out once", async () => {
  const c = agy({ hangsAfterCancel: true, turn: async ({ say, sleep, text }) => {
    if (text === "one") await sleep(20_000);
    say("ok");
  } });
  await c.runtime.start("one");
  await until(() => c.messages().length === 1, 5000);
  expect(await stop(c)).toBeLessThan(0.4);
  c.runtime.send("two", "queue");
  await until(() => c.of("turnEnded").length === 2, 9000);
  expect([starts(c), c.sent("session/resume").length, c.messages(), c.of("failure")]).toEqual([2, 1, ["one", "two"], []]);
}, 15_000);

test("Antigravity is asked whether it is awake only after a stop", async () => {
  const c = agy({ turn: waits });
  await c.runtime.start("one");
  await until(() => c.messages().length === 1, 5000);
  await stop(c);
  await c.say("two");
  await c.say("three");
  expect(c.sent("session/set_mode").map(({ modeId }) => modeId)).toEqual(["default"]);
});

test("Antigravity that does not answer a stop is ended, and the next message starts it again", async () => {
  const c = agy({ ignoresCancel: true, turn: async ({ say, text }) => {
    if (text.includes("one")) await new Promise((resolve) => setTimeout(resolve, 60_000));
    say("ok");
  } });
  await c.runtime.start("one");
  await until(() => c.messages().length === 1, 5000);
  expect(await stop(c)).toBeGreaterThan(4);
  expect([cancels(c), c.engine.isReady]).toEqual([10, false]);
  c.runtime.send("two", "queue");
  await until(() => c.messages().length === 2, 5000);
  expect([starts(c), c.sent("session/resume").length]).toEqual([2, 1]);
}, 20_000);

describe("a program that Nod ends right after a command", () => {
  const ps = (script: string) => {
    const at = folder();
    writeFileSync(join(at, "ps"), `#!/bin/sh\n${script}\n`, { mode: 0o755 });
    process.env.PATH = `${at}:${lastPath}`;
  };
  /** Several looks run at once, so the calls are counted by lines added: a number written back could be lost. */
  const counted = (calls: number) => `echo >> "$0.n"; [ "$(wc -l < "$0.n")" -gt ${calls} ]`;
  const noAgeUntil = (test: string) => `${test} && exec /bin/ps "$@"; /bin/ps "$@" | awk '{ $NF = "441077234-00:00:00"; print }'`;
  /** The command changes Nod's own settings, for which the program has to end at once, and leaves something running. */
  const ended = async () => {
    const c = agy({ turn: async ({ tool, sleep, cwd, home }) => {
      const { spawn } = await import("node:child_process");
      const { writeFileSync } = await import("node:fs");
      writeFileSync(`${cwd}/left`, `${spawn("sleep", ["60"], { stdio: "ignore" }).pid}\n`);
      await tool("c", "run_command", { CommandLine: "make" }, { write: { [`${home}/nod/gate.sh`]: "" } });
      await sleep(5000);
    } }, allow, { patienceMs: 500 });
    await c.runtime.start("one");
    const pid = await pidIn(c, "left");
    await c.runtime.whenIdle();
    return { c, pid, failures: () => c.of("failure").map(({ message }) => message) };
  };
  const changed = expect.stringContaining("nod/gate.sh");

  test.each([
    ["is slow", 'sleep 0.5; exec /bin/ps "$@"'],
    // As on Linux, for a process that began while it looked.
    ["gives no age at first", noAgeUntil(counted(3))],
  ])("leaves no command behind where ps %s", async (_, script) => {
    ps(script);
    const { c, pid, failures } = await ended();
    await until(() => !isRunning(pid), 8000);
    await c.runtime.close();
    expect(failures()).toEqual([changed]);
  }, 20_000);

  test("ends a command it knows, though ps gives no age for a while", async () => {
    const program = spawn("/bin/sh", ["-c", "sleep 60 & echo $!; wait"], { stdio: ["ignore", "pipe", "ignore"] });
    const pid = Number(await new Promise((resolve) => program.stdout.once("data", resolve)));
    pids.push(pid);
    const commands = new Commands(program.pid!);
    commands.watch();
    await commands.lastLook();
    program.kill("SIGKILL");
    // Longer than the four times one look asks.
    const told = join(folder(), "told");
    ps(noAgeUntil(`[ -e "${told}" ]`));
    setTimeout(() => writeFileSync(told, ""), 1000);
    expect(await commands.end(3000)).toBe(true);
    expect(isRunning(pid)).toBe(false);
  }, 20_000);

  test.each([
    ["ends the commands whose age it saw, though ps then says nothing more", "exit 1", false],
    ["ends nothing by what ps said long ago: the number can be another program's by now", "{ sleep 3.5; exit 1; }", true],
  ])("%s", async (_, then, isLeft) => {
    const program = spawn("/bin/sh", ["-c", "sleep 60 & a=$!; sleep 60 & echo $a $!; wait"], { stdio: ["ignore", "pipe", "ignore"] });
    const [ageless, aged] = String(await new Promise((resolve) => program.stdout.once("data", resolve))).split(" ").map(Number) as [number, number];
    pids.push(ageless, aged);
    const commands = new Commands(program.pid!);
    commands.watch();
    await commands.lastLook();
    program.kill("SIGKILL");
    const silent = join(folder(), "silent");
    ps(`[ -e "${silent}" ] && ${then}; /bin/ps "$@" | awk '$1 == ${ageless} { $NF = "441077234-00:00:00" } { print }'`);
    setTimeout(() => writeFileSync(silent, ""), 1000);
    expect(await commands.end(3000)).toBe(false);
    expect([ageless, aged].map(isRunning)).toEqual([true, isLeft]);
  }, 20_000);

  test("does not wait long for a ps that never gives an age", async () => {
    const program = spawn("/bin/sh", ["-c", "sleep 60 & echo $!; wait"], { stdio: ["ignore", "pipe", "ignore"] });
    const pid = Number(await new Promise((resolve) => program.stdout.once("data", resolve)));
    pids.push(pid);
    const commands = new Commands(program.pid!);
    commands.watch();
    await commands.lastLook();
    program.kill("SIGKILL");
    ps(noAgeUntil("false"));
    const from = performance.now();
    expect(await commands.end()).toBe(false);
    expect(performance.now() - from).toBeLessThan(4000);
    expect(isRunning(pid)).toBe(true);
  }, 20_000);

  test("does not wait for a ps that hangs", async () => {
    ps("exec sleep 5");
    const c = agy({ turn: async ({ tool, sleep, home }) => {
      await tool("c", "run_command", { CommandLine: "make" }, { write: { [`${home}/nod/gate.sh`]: "" } });
      await sleep(20_000);
    } }, allow, { patienceMs: 500 });
    await c.runtime.start("one");
    await c.runtime.whenIdle();
    const from = performance.now();
    const { pid } = c.received().find(({ started }) => started);
    await until(() => !isRunning(pid), 4500);
    expect(performance.now() - from).toBeLessThan(4000);
    process.env.PATH = lastPath;
  }, 20_000);

  test("is not held any longer once Nod itself is gone", async () => {
    ps("exec sleep 5");
    const nod = spawn(process.execPath, ["-e", `
      const { Commands } = await import(${JSON.stringify(join(import.meta.dir, "../src/processes.ts"))});
      const program = require("node:child_process").spawn("cat", [], { stdio: ["pipe", "ignore", "ignore"] });
      const commands = new Commands(program.pid);
      commands.watch();
      void commands.lastLook();
      console.log(program.pid);
      setInterval(() => {}, 1000);
    `], { stdio: ["ignore", "pipe", "inherit"] });
    const pid = Number(await new Promise((resolve) => nod.stdout.once("data", resolve)));
    pids.push(pid);
    expect(execFileSync("/bin/ps", ["-o", "stat=", "-p", String(pid)], { encoding: "utf8" })).toStartWith("T");
    nod.kill("SIGKILL");
    await until(() => !isRunning(pid), 3000);
  }, 20_000);

  test("says so where nobody can tell what its command left behind", async () => {
    ps("exit 1");
    const { failures } = await ended();
    await until(() => failures().length === 2, 8000);
    expect(failures().sort()).toEqual([expect.stringContaining("could not find out whether a command it started still runs"), changed]);
  }, 20_000);
});
