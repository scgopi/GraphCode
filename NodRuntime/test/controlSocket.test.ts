import { afterEach, describe, expect, test } from "bun:test";
import { existsSync, mkdtempSync, readFileSync, writeFileSync } from "node:fs";
import { connect, type Socket } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { ControlSocket } from "../src/controlSocket";
import type { NodCommand } from "../src/protocol";

const open: ControlSocket[] = [];
afterEach(async () => {
  for (const socket of open.splice(0)) await socket.close();
});

async function serve(handle: (command: NodCommand) => Promise<void> | void): Promise<ControlSocket> {
  // Short path: a unix socket path is capped at 104 bytes on macOS.
  const path = join(mkdtempSync(join("/tmp", "nod-")), "control.sock");
  const socket = new ControlSocket(path, handle);
  await socket.listen();
  open.push(socket);
  return socket;
}

function client(path: string): Promise<{ socket: Socket; replies: () => Promise<string[]>; next: (n: number) => Promise<string[]> }> {
  return new Promise((resolve, reject) => {
    const socket = connect(path);
    let buffer = "";
    const received: string[] = [];
    socket.setEncoding("utf8");
    socket.on("data", (chunk: string) => {
      buffer += chunk;
      let i: number;
      while ((i = buffer.indexOf("\n")) >= 0) {
        received.push(buffer.slice(0, i));
        buffer = buffer.slice(i + 1);
      }
    });
    socket.on("error", reject);
    socket.on("connect", () =>
      resolve({
        socket,
        replies: async () => received,
        next: async (n: number) => {
          const deadline = Date.now() + 2000;
          while (received.length < n) {
            if (Date.now() > deadline) throw new Error(`only ${received.length} replies`);
            await new Promise((r) => setTimeout(r, 5));
          }
          return received.slice(0, n);
        },
      }),
    );
  });
}

describe("ControlSocket", () => {
  test("answers each command line with ok, in order, even when handlers finish out of order", async () => {
    const handled: string[] = [];
    const server = await serve(async (command) => {
      if (command.type === "send") await new Promise((r) => setTimeout(r, 30));
      handled.push(command.type);
    });
    const { socket, next } = await client(server.path);
    socket.write('{"type":"send","text":"slow"}\n{"type":"stop"}\n');
    expect(await next(2)).toEqual(['{"ok":true}', '{"ok":true}']);
    expect(handled).toEqual(["send", "stop"]);
    socket.end();
  });

  test("reports a malformed line or a handler error as ok:false and keeps the connection", async () => {
    const server = await serve((command) => {
      if (command.type === "fork") throw new Error("fork is not supported by this runtime yet");
    });
    const { socket, next } = await client(server.path);
    socket.write('nonsense\n{"type":"fork","messageID":"m1"}\n{"type":"compact"}\n');
    const replies = (await next(3)).map((line) => JSON.parse(line));
    expect(replies[0]).toEqual({ ok: false, error: "not JSON" });
    expect(replies[1]).toEqual({ ok: false, error: "fork is not supported by this runtime yet" });
    expect(replies[2]).toEqual({ ok: true });
    socket.end();
  });

  test("reassembles a command split across writes and ignores blank lines", async () => {
    const seen: NodCommand[] = [];
    const server = await serve((command) => void seen.push(command));
    const { socket, next } = await client(server.path);
    socket.write('{"type":"setMo');
    await new Promise((r) => setTimeout(r, 20));
    socket.write('del","model":"opus"}\n\n');
    expect(await next(1)).toEqual(['{"ok":true}']);
    expect(seen).toEqual([{ type: "setModel", model: "opus" }]);
    socket.end();
  });

  test("serves several clients at once", async () => {
    let count = 0;
    const server = await serve(() => void (count += 1));
    const a = await client(server.path);
    const b = await client(server.path);
    a.socket.write('{"type":"stop"}\n');
    b.socket.write('{"type":"stop"}\n');
    await a.next(1);
    await b.next(1);
    expect(count).toBe(2);
    a.socket.end();
    b.socket.end();
  });

  test("replaces a stale socket file left by a killed runtime, and removes its own on close", async () => {
    const path = join(mkdtempSync(join("/tmp", "nod-")), "control.sock");
    writeFileSync(path, "");
    const server = new ControlSocket(path, () => {});
    await server.listen();
    const { socket, next } = await client(path);
    socket.write('{"type":"stop"}\n');
    expect(await next(1)).toEqual(['{"ok":true}']);
    socket.end();
    await server.close();
    expect(await Bun.file(path).exists()).toBe(false);
  });

  test("answers what has come before another process takes its place", async () => {
    const server = await serve(() => new Promise((resolve) => setTimeout(resolve, 150)));
    const { socket, next } = await client(server.path);
    socket.write('{"type":"stop"}\n');
    await server.quiet();
    expect(await next(1)).toEqual(['{"ok":true}']);
    await expect(client(server.path)).rejects.toThrow();
  });
});

describe("before another process listens here", () => {
  const sender = `
    const { connect } = require("node:net");
    const { writeFileSync } = require("node:fs");
    const [path, note] = process.argv.slice(1);
    let said = "";
    const socket = connect({ path, allowHalfOpen: true });
    socket.write('{"type":"send","text":"one"}\\n', () => writeFileSync(note + ".sent", ""));
    socket.on("data", (data) => (said += data));
    socket.on("error", () => {});
    socket.on("end", () => (writeFileSync(note, said), process.exit()));`;

  test("who connected while this one was at work still gets an answer", async () => {
    const handled: string[] = [];
    const server = await serve((command) => void handled.push(command.type));
    const note = join(mkdtempSync(join("/tmp", "nod-")), "said");
    const child = Bun.spawn([process.execPath, "-e", sender, server.path, note], { stdio: ["ignore", "ignore", "inherit"] });
    // The connection and its line wait in the system, and this process has seen neither.
    while (!existsSync(note + ".sent")) Bun.sleepSync(5);
    const isQuiet = await server.quiet();
    await child.exited;
    expect([handled, readFileSync(note, "utf8"), isQuiet]).toEqual([["send"], '{"ok":true}\n', true]);
  });

  test("a line that comes too late for an answer is not carried out", async () => {
    const handled: string[] = [];
    const server = await serve((command) => void handled.push(command.type));
    const said: string[] = [];
    const socket = connect({ path: server.path, allowHalfOpen: true });
    socket.on("error", () => {});
    socket.on("data", (data) => said.push(String(data)));
    await new Promise((resolve) => socket.once("connect", resolve));
    await new Promise((resolve) => setTimeout(resolve, 20));
    const quiet = server.quiet(200);
    socket.once("end", () => socket.write('{"type":"send","text":"late"}\n'));
    await quiet;
    await new Promise((resolve) => setTimeout(resolve, 100));
    expect([handled.length, said.length]).toEqual([0, 0]);
    socket.destroy();
  });

  test("who is slow to write is waited for", async () => {
    const handled: string[] = [];
    const server = await serve((command) => void handled.push(command.type));
    const { socket, next } = await client(server.path);
    const quiet = server.quiet();
    await new Promise((resolve) => setTimeout(resolve, 100));
    socket.write('{"type":"send","text":"slow"}\n');
    expect(await next(1)).toEqual(['{"ok":true}']);
    expect(await quiet).toBe(true);
    expect(handled).toEqual(["send"]);
  });

  test("half a line is waited for, and is not carried out when the rest does not come", async () => {
    const handled: string[] = [];
    const server = await serve((command) => void handled.push(command.type === "send" ? command.text : ""));
    const [one, two] = [await client(server.path), await client(server.path)];
    one.socket.write('{"type":"send","te');
    two.socket.write('{"type":"send","text":"never whole"');
    const quiet = server.quiet(300);
    await new Promise((resolve) => setTimeout(resolve, 100));
    one.socket.write('xt":"whole"}\n');
    expect(await one.next(1)).toEqual(['{"ok":true}']);
    expect(await quiet).toBe(true);
    expect(await two.replies()).toEqual([]);
    expect(handled).toEqual(["whole"]);
  });

  test("two messages in one packet both get an answer", async () => {
    const handled: string[] = [];
    const server = await serve(async (command) => {
      await new Promise((resolve) => setTimeout(resolve, 60));
      handled.push(command.type);
    });
    const { socket, next } = await client(server.path);
    const quiet = server.quiet();
    socket.write('{"type":"send","text":"one"}\n{"type":"stop"}\n');
    expect(await next(2)).toEqual(['{"ok":true}', '{"ok":true}']);
    expect(await quiet).toBe(true);
    expect(handled).toEqual(["send", "stop"]);
  });

  test("a place that nobody took is listened at again at once, as often as it happens", async () => {
    const server = await serve(() => {});
    for (let round = 0; round < 20; round += 1) {
      expect(await server.quiet()).toBe(true);
      await expect(client(server.path)).rejects.toThrow();
      await server.listen();
      const { socket, next } = await client(server.path);
      socket.write('{"type":"stop"}\n');
      expect(await next(1)).toEqual(['{"ok":true}']);
      socket.end();
    }
    await new Promise((resolve) => setTimeout(resolve, 50));
    expect(existsSync(server.path)).toBe(true);
  });

  test("it says so when a command has no answer yet", async () => {
    let finish = () => {};
    const server = await serve(() => new Promise<void>((resolve) => (finish = resolve)));
    const { socket, next } = await client(server.path);
    socket.write('{"type":"compact"}\n');
    await new Promise((resolve) => setTimeout(resolve, 20));
    expect(await server.quiet(100)).toBe(false);
    finish();
    expect(await next(1)).toEqual(['{"ok":true}']);
    socket.end();
  });
});
