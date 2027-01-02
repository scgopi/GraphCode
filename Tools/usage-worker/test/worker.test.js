import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { DatabaseSync } from "node:sqlite";
import { test } from "node:test";
import worker from "../src/index.js";
import { BACKENDS } from "../src/report.js";

const read = (name) => readFileSync(new URL(name, import.meta.url), "utf8");
const fixture = JSON.parse(read("report.json"));
const today = new Date().toISOString().slice(0, 10);

/** The few calls of D1 that the Worker makes, over a real SQLite. */
function database() {
  const db = new DatabaseSync(":memory:");
  db.exec(read("../migrations/0001_daily_totals.sql"));
  const statement = (sql, values = []) => ({
    bind: (...bound) => statement(sql, bound),
    run: () => db.prepare(sql).run(...values),
  });
  return {
    db,
    prepare: (sql) => statement(sql),
    batch: async (statements) => {
      db.exec("BEGIN");
      try {
        for (const each of statements) each.run();
        db.exec("COMMIT");
      } catch (error) {
        db.exec("ROLLBACK");
        throw error;
      }
    },
    rows: (sql) => db.prepare(sql).all().map((row) => ({ ...row })),
  };
}

function post(body, { path = "/v1/report", method = "POST", headers = {} } = {}) {
  return new Request(`https://usage.example${path}`, {
    method,
    headers: { "content-type": "application/json", ...headers },
    body: method === "GET" ? undefined : typeof body === "string" ? body : JSON.stringify(body),
  });
}

const send = async (DB, body, options, env = {}) =>
  (await worker.fetch(post(body, options), { DB, ...env })).status;

const nothingStored = (DB) => {
  assert.deepEqual(DB.rows("SELECT * FROM daily_installs"), []);
  assert.deepEqual(DB.rows("SELECT * FROM daily_loops"), []);
};

test("reports add up to a day's totals", async () => {
  const DB = database();
  assert.equal(await send(DB, fixture), 204);
  assert.equal(await send(DB, { ...fixture, firstThisWeek: false, created: { codex: 2 } }), 204);
  assert.equal(await send(DB, { ...fixture, created: {} }), 204);
  assert.deepEqual(DB.rows("SELECT * FROM daily_installs"), [
    {
      day: today, version: "0.1.94-beta1", os: "macos-26", channel: "beta",
      active: 3, first_this_week: 2, first_this_month: 0, creating: 2,
    },
  ]);
  assert.deepEqual(DB.rows("SELECT * FROM daily_loops ORDER BY backend"), [
    { day: today, backend: "claudeCode", loops: 3, installs: 1 },
    { day: today, backend: "codex", loops: 3, installs: 2 },
  ]);
});

test("every backend is counted, and a zero is not", async () => {
  const DB = database();
  const created = Object.fromEntries(BACKENDS.map((backend) => [backend, 1]));
  assert.equal(await send(DB, { ...fixture, created: { ...created, pi: 0 } }), 204);
  assert.equal(DB.rows("SELECT * FROM daily_loops").length, BACKENDS.length - 1);
});

const without = (key) => {
  const { [key]: _, ...rest } = fixture;
  return rest;
};
const refused = {
  "an unknown field": { ...fixture, installID: "x" },
  "a path": { ...fixture, path: "/Users/someone/project" },
  "a missing field": without("os"),
  "an unknown backend": { ...fixture, created: { gemini: 1 } },
  "an inherited name as a backend": { ...fixture, created: { constructor: 1 } },
  "text in place of a count": { ...fixture, created: { codex: "1" } },
  "a negative count": { ...fixture, created: { codex: -1 } },
  "a fraction": { ...fixture, created: { codex: 1.5 } },
  "a count over the cap": { ...fixture, created: { codex: 1001 } },
  "a list of counts": { ...fixture, created: [1] },
  "a number in place of a flag": { ...fixture, firstThisWeek: 1 },
  "another channel": { ...fixture, channel: "nightly" },
  "free text as a version": { ...fixture, v: "0.1.94 hello" },
  "a version with a second line": { ...fixture, v: "0.1.94\n" },
  "free text as a system": { ...fixture, os: "macos-26-my-mac" },
  "a list": [fixture],
  "null": "null",
  "no JSON": "v=1",
  "nothing": "",
};
for (const [name, body] of Object.entries(refused)) {
  test(`refuses ${name}`, async () => {
    const DB = database();
    assert.equal(await send(DB, body), 400);
    nothingStored(DB);
  });
}

test("refuses a body that is too long, whatever length it claims", async () => {
  const DB = database();
  const padded = JSON.stringify(fixture) + " ".repeat(1024);
  assert.equal(await send(DB, padded), 413);
  assert.equal(await send(DB, padded, { headers: { "content-length": "10" } }), 413);
  nothingStored(DB);
});

test("answers one path and method, and reads nothing out", async () => {
  const DB = database();
  assert.equal(await send(DB, fixture, { method: "GET" }), 405);
  assert.equal(await send(DB, fixture, { path: "/" }), 404);
  assert.equal(await send(DB, fixture, { path: "/v1/report/all" }), 404);
  assert.equal(await send(DB, fixture, { headers: { "content-type": "text/plain" } }), 415);
  const response = await worker.fetch(post(fixture), { DB });
  assert.equal(await response.text(), "");
});

test("the limit is shared, so no address is used as its key", async () => {
  const DB = database();
  const keys = [];
  const limiter = (success) => ({
    LIMITER: { limit: async ({ key }) => (keys.push(key), { success }) },
  });
  const from = { headers: { "cf-connecting-ip": "203.0.113.7" } };
  assert.equal(await send(DB, fixture, from, limiter(false)), 429);
  nothingStored(DB);
  assert.equal(await send(DB, fixture, from, limiter(true)), 204);
  assert.deepEqual(keys, ["all", "all"]);
});

test("reads two headers, and writes no log", async (t) => {
  const seen = new Set();
  const request = post(fixture, { headers: { "cf-connecting-ip": "203.0.113.7" } });
  const watched = new Proxy(request, {
    get(target, name) {
      if (name === "headers") {
        return { get: (header) => (seen.add(header.toLowerCase()), target.headers.get(header)) };
      }
      assert.notEqual(name, "cf");
      return target[name];
    },
  });
  const logs = ["log", "info", "warn", "error", "debug"].map((level) =>
    t.mock.method(console, level, () => {}));
  assert.equal((await worker.fetch(watched, { DB: database() })).status, 204);
  assert.deepEqual([...seen].sort(), ["content-length", "content-type"]);
  assert.equal(logs.reduce((sum, log) => sum + log.mock.callCount(), 0), 0);
});

test("a database error counts nothing and says so", async () => {
  const DB = database();
  DB.db.exec("DROP TABLE daily_loops");
  assert.equal(await send(DB, fixture), 503);
  assert.deepEqual(DB.rows("SELECT * FROM daily_installs"), []);
});

test("made-up versions cannot add rows without end", async () => {
  const DB = database();
  assert.equal(await send(DB, fixture), 204);
  for (let i = 0; i < 520; i++) {
    const v = `1.${i % 100}.${Math.floor(i / 100)}`;
    assert.equal(await send(DB, { ...fixture, v, created: {} }), 204);
  }
  assert.equal(await send(DB, fixture), 204);
  const [{ rows, active }] = DB.rows(
    "SELECT COUNT(*) AS rows, SUM(active) AS active FROM daily_installs");
  assert.deepEqual({ rows, active }, { rows: 501, active: 522 });
  assert.equal(
    DB.rows("SELECT active FROM daily_installs WHERE version = '0.1.94-beta1'")[0].active, 2);
});

test("every example query runs, and gives the numbers it names", async () => {
  const DB = database();
  const add = (day, version, active, week, month, creating) =>
    DB.db.prepare("INSERT INTO daily_installs VALUES (?,?,'macos-26','stable',?,?,?,?)")
      .run(day, version, active, week, month, creating);
  // Sunday, then the Monday that starts the next ISO week.
  add("2026-11-29", "0.1.92", 5, 1, 1, 2);
  add("2026-11-30", "0.1.92", 4, 4, 0, 1);
  add("2026-12-01", "0.1.93", 6, 2, 6, 3);
  DB.db.exec("INSERT INTO daily_loops VALUES ('2026-12-01', 'codex', 9, 2)");
  const queries = Object.fromEntries(
    read("../queries.sql").split(/^-- name: /m).slice(1)
      .map((part) => [part.slice(0, part.indexOf("\n")), part.slice(part.indexOf("\n"))]));
  const run = (name) => DB.rows(queries[name]);
  assert.deepEqual(run("daily"), [
    { day: "2026-12-01", active: 6, creating: 3 },
    { day: "2026-11-30", active: 4, creating: 1 },
    { day: "2026-11-29", active: 5, creating: 2 },
  ]);
  assert.deepEqual(run("weekly"), [
    { week_starting: "2026-11-30", active: 6 },
    { week_starting: "2026-11-23", active: 1 },
  ]);
  assert.deepEqual(run("monthly"), [
    { month: "2026-12", active: 6 },
    { month: "2026-11", active: 1 },
  ]);
  assert.deepEqual(run("loops"), [
    { day: "2026-12-01", backend: "codex", loops: 9, installs: 2 },
  ]);
  assert.equal(run("versions").length, 3);
});
