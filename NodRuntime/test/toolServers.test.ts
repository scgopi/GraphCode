import { afterEach, describe, expect, test } from "bun:test";
import type { NodToolServer } from "../src/protocol";
import { idOf, pageOf, ToolServers, type ToolServersOptions } from "../src/toolServers";

const page = "https://login.example.com/authorize?state=secret-state";
const open: ToolServers[] = [];
afterEach(() => open.splice(0).forEach((one) => one.close()));

function begin(options: Partial<ToolServersOptions> = {}) {
  const said: NodToolServer[][] = [];
  const opened: string[] = [];
  const started: string[] = [];
  let logins = 0;
  const putAway = options.putAway ?? new Set<string>();
  const servers = new ToolServers({
    source: async () => ({ from: "settings", url: "https://mcp.example.com/a?key=secret-key" }),
    open: (address) => opened.push(address),
    report: (list) => said.push(list),
    start: (name) => void started.push(name),
    isClosed: false,
    putAway,
    waits: { settle: 20, login: 150, finish: 400 },
    ...options,
    login: (name) => (logins++, options.login ? options.login(name) : Promise.resolve(page)),
  });
  open.push(servers);
  const now = () => said.at(-1) ?? [];
  const needed = async (name = "workiq") => {
    servers.heard(name, "needs-auth");
    await Bun.sleep(40);
    return idOf(name);
  };
  return { servers, said, opened, started, now, needed, putAway, states: () => said.map((list) => list.map(({ state }) => state).join()), logins: () => logins };
}
const project = { source: async () => ({ from: "project" as const, url: "https://tickets.example.org/mcp" }) };

describe("a server that needs a sign-in", () => {
  test("is told once it is sure, not when a kept sign-in is just being used", async () => {
    const s = begin();
    s.servers.heard("workiq", "pending");
    s.servers.heard("workiq", "needs-auth");
    await Bun.sleep(8);
    s.servers.heard("workiq", "pending");
    s.servers.heard("workiq", "connected");
    await Bun.sleep(60);
    expect(s.said).toEqual([]);
    await s.needed();
    await s.needed();
    expect(s.said).toEqual([[{ id: idOf("workiq"), name: "workiq", host: "mcp.example.com", from: "settings", state: "needsSignIn" }]]);
    expect(s.logins()).toBe(0);
  });

  test("of the person's own settings: one click opens the page", async () => {
    const s = begin();
    const id = await s.needed();
    s.servers.signIn(id, "begin");
    await Bun.sleep(10);
    expect(s.opened).toEqual([page]);
    expect(s.now()).toMatchObject([{ state: "pageOpen", pageHost: "login.example.com" }]);
    s.servers.heard("workiq", "connected");
    expect(s.now()).toMatchObject([{ state: "signedIn", name: "workiq" }]);
    expect(JSON.stringify(s.said)).not.toContain("secret");
  });

  test.each(["project", "plugin", "unknown"] as const)("of a source that is %s: the first click names the page, the second opens it", async (from) => {
    const s = begin({ source: async () => ({ from, url: "https://tickets.example.org/mcp" }) });
    const id = await s.needed();
    expect(() => s.servers.signIn(id, "open")).toThrow();
    s.servers.signIn(id, "begin");
    await Bun.sleep(10);
    expect(s.opened).toEqual([]);
    expect(s.now()).toMatchObject([{ state: "pageReady", pageHost: "login.example.com" }]);
    s.servers.signIn(id, "open");
    await Bun.sleep(10);
    expect(s.opened).toEqual([page]);
  });

  test("whose source cannot be found out counts as unknown", async () => {
    const s = begin({ source: () => Promise.reject(new Error("no")) });
    const id = await s.needed();
    expect(s.now()).toMatchObject([{ from: "unknown" }]);
    s.servers.signIn(id, "begin");
    await Bun.sleep(10);
    expect(s.opened).toEqual([]);
  });

  test("a page that moved to another host since it was named is named again, not opened", async () => {
    let n = 0;
    const s = begin({ ...project, login: async () => (n++ ? "https://other.example.net/" : page) });
    const id = await s.needed();
    s.servers.signIn(id, "begin");
    await Bun.sleep(10);
    s.servers.signIn(id, "open");
    await Bun.sleep(10);
    expect(s.opened).toEqual([]);
    expect(s.now()).toMatchObject([{ state: "pageReady", pageHost: "other.example.net" }]);
  });

  test.each(["http://login.example.com/", "file:///etc/passwd", "vscode://x", "https://user:pass@login.example.com/", "-a Calculator", ""])("the page %j is not opened", async (address) => {
    expect(() => pageOf(address)).toThrow("this page is not opened");
    const s = begin({ login: async () => address });
    s.servers.signIn(await s.needed(), "begin");
    await Bun.sleep(10);
    expect(s.opened).toEqual([]);
    expect(s.now()).toMatchObject([{ state: "didNotFinish" }]);
  });

  test.each(["http://127.0.0.1:80/", "http://localhost:4/", "http://[::1]:4/"])("a page here may be plain http: %s", (address) => {
    expect(pageOf(address).href).toBe(new URL(address).href);
  });

  test.each([["is refused", { login: () => Promise.reject(new Error(`no ${page}`)) }], ["gives no answer", { login: () => new Promise<never>(() => {}) }]])("a sign-in that %s did not finish, and can be tried again", async (_, options) => {
    const s = begin(options);
    const id = await s.needed();
    s.servers.signIn(id, "begin");
    s.servers.signIn(id, "begin");
    await Bun.sleep(200);
    expect(s.states()).toEqual(["needsSignIn", "pageComing", "didNotFinish"]);
    expect(s.logins()).toBe(1);
    s.servers.signIn(id, "begin");
    expect(s.logins()).toBe(2);
    expect(JSON.stringify(s.said)).not.toContain("secret");
  });

  test("refused on the page, or left alone there, it did not finish either", async () => {
    const refused = begin();
    const id = await refused.needed();
    refused.servers.signIn(id, "begin");
    await Bun.sleep(10);
    expect(() => refused.servers.signIn(id, "begin")).toThrow();
    await refused.needed();
    expect(refused.states()).toEqual(["needsSignIn", "pageComing", "pageOpen", "didNotFinish"]);
    const left = begin();
    left.servers.signIn(await left.needed(), "begin");
    await Bun.sleep(300);
    expect(left.now()).toMatchObject([{ state: "pageOpen" }]);
    await Bun.sleep(200);
    expect(left.now()).toMatchObject([{ state: "didNotFinish" }]);
  });

  test("connected already, it needs no page", async () => {
    const s = begin({ login: async () => undefined });
    s.servers.signIn(await s.needed(), "begin");
    await Bun.sleep(5);
    s.servers.heard("workiq", "connected");
    await Bun.sleep(60);
    expect(s.opened).toEqual([]);
    expect(s.states()).toEqual(["needsSignIn", "pageComing", "signedIn"]);
  });

  test("put away, it is quiet in this chat, and an answer that comes later opens nothing", async () => {
    const answer = Promise.withResolvers<string>();
    const s = begin({ login: () => answer.promise });
    const id = await s.needed();
    s.servers.signIn(id, "begin");
    s.servers.signIn(id, "putAway");
    answer.resolve(page);
    await Bun.sleep(20);
    await s.needed();
    expect(s.opened).toEqual([]);
    const line = [{ id, name: "workiq", state: "needsSignIn", isPutAway: true }];
    expect(s.now()).toEqual(line as NodToolServer[]);
    const later = begin({ putAway: s.putAway });
    await later.needed();
    expect(later.said).toEqual([line as NodToolServer[]]);
    later.servers.heard("workiq", "connected");
    expect(later.now()).toMatchObject([{ state: "signedIn" }]);
    expect([...s.putAway]).toEqual([]);
  });

  test("a sign-in that was put away goes on with one click, and is back in full", async () => {
    const s = begin();
    const id = await s.needed();
    s.servers.signIn(id, "putAway");
    s.servers.signIn(id, "begin");
    await Bun.sleep(20);
    expect(s.opened).toEqual([page]);
    expect(s.now()).toMatchObject([{ state: "pageOpen", host: "mcp.example.com" }]);
    expect(s.now()[0]!.isPutAway).toBeUndefined();
    expect([...s.putAway]).toEqual([]);
  });

  test("for a project's server that click only finds the page", async () => {
    const s = begin(project);
    const id = await s.needed();
    s.servers.signIn(id, "putAway");
    s.servers.signIn(id, "begin");
    await Bun.sleep(20);
    expect(s.opened).toEqual([]);
    expect(s.now()).toMatchObject([{ state: "pageReady", from: "project", pageHost: "login.example.com" }]);
  });

  test("where nobody can sign in, one that was put away offers nothing", async () => {
    const s = begin({ isClosed: true, putAway: new Set([idOf("workiq")]) });
    const id = await s.needed();
    expect(s.now()).toEqual([{ id, name: "workiq", state: "needsSignIn", isLineOnly: true }]);
    expect(() => s.servers.signIn(id, "begin")).toThrow();
    expect([...s.putAway]).toEqual([id]);
  });

  test("nothing opens and nothing is said once the session is over", async () => {
    const answer = Promise.withResolvers<string>();
    const s = begin({ login: () => answer.promise });
    s.servers.signIn(await s.needed(), "begin");
    s.servers.close();
    answer.resolve(page);
    await Bun.sleep(20);
    s.servers.heard("other", "needs-auth");
    await Bun.sleep(40);
    expect([s.opened.length, s.said.length]).toEqual([0, 2]);
  });

  test.each([["nobody is here", { isClosed: true }], ["nobody is here, and it comes with a plugin", { isClosed: true, source: async () => ({ from: "plugin" as const }) }]])("where %s it is only a line", async (_, options) => {
    const s = begin(options);
    const id = await s.needed();
    expect(s.now()).toMatchObject([{ state: "needsSignIn", isLineOnly: true }]);
    for (const step of ["begin", "open"] as const) expect(() => s.servers.signIn(id, step)).toThrow();
    expect(s.logins()).toBe(0);
  });

  test.each(["", "Click Allow. workiq", "a".repeat(41), "wörk", "a/b", "a\nb"])("the name %j is left out", async (name) => {
    const s = begin();
    await s.needed(name);
    expect(s.now()).toHaveLength(1);
    expect(s.now()[0]).not.toHaveProperty("name");
    if (name) expect(JSON.stringify(s.said)).not.toContain(JSON.stringify(name).slice(1, -1));
  });

  test("another one that is not there is an error", () => {
    expect(() => begin().servers.signIn("nothing", "begin")).toThrow("this server needs no sign-in");
  });
});

describe("a server that did not start", () => {
  test("one that did not start keeps its way back when Copilot gives it up as well", () => {
    const s = begin();
    s.servers.didNotStart("workiq");
    s.servers.heard("workiq", "failed");
    expect(s.states()).toEqual(["didNotStart"]);
    s.servers.signIn(idOf("workiq"), "start");
    expect(s.states()).toEqual(["didNotStart", "starting"]);
  });

  test("is told, and tried again on a click", async () => {
    const s = begin();
    s.servers.heard("workiq", "pending");
    s.servers.didNotStart("workiq");
    expect(s.now()).toEqual([{ id: idOf("workiq"), name: "workiq", state: "didNotStart" }]);
    for (const step of ["begin", "open", "putAway"] as const) expect(() => s.servers.signIn(idOf("workiq"), step)).toThrow();
    s.servers.signIn(idOf("workiq"), "start");
    expect(() => s.servers.signIn(idOf("workiq"), "start")).toThrow();
    s.servers.heard("workiq", "pending");
    s.servers.heard("workiq", "connected");
    s.servers.heard("other", "needs-auth");
    await Bun.sleep(40);
    expect(s.started).toEqual(["workiq"]);
    expect(s.states()).toEqual(["didNotStart", "starting", "started", "needsSignIn"]);
  });

  test("and told again when that did not help either, whichever way it ended", () => {
    const s = begin();
    s.servers.didNotStart("workiq");
    s.servers.signIn(idOf("workiq"), "start");
    s.servers.heard("workiq", "failed");
    s.servers.signIn(idOf("workiq"), "start");
    s.servers.didNotStart("workiq");
    expect(s.states()).toEqual(["didNotStart", "starting", "didNotStart", "starting", "didNotStart"]);
  });

  test("it can turn out to need a sign-in", async () => {
    const s = begin();
    s.servers.didNotStart("workiq");
    s.servers.signIn(idOf("workiq"), "start");
    await s.needed();
    expect(s.now()).toMatchObject([{ state: "needsSignIn", from: "settings" }]);
  });

  test("where nobody is there it is only a line", () => {
    const s = begin({ isUnattended: true });
    s.servers.didNotStart("workiq");
    expect(s.now()).toMatchObject([{ state: "didNotStart", isLineOnly: true }]);
    expect(() => s.servers.signIn(idOf("workiq"), "start")).toThrow();
  });
});
