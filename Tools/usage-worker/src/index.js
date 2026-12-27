import { MAX_BODY_BYTES, parseReport } from "./report.js";

// Made-up versions must not fill the database: past this many rows a day, a new combination is
// counted under the version "other".
const MAX_ROWS_PER_DAY = 500;

const ADD_INSTALL = `
INSERT INTO daily_installs
  (day, version, os, channel, active, first_this_week, first_this_month, creating)
SELECT ?1,
  CASE
    WHEN EXISTS (SELECT 1 FROM daily_installs
      WHERE day = ?1 AND version = ?2 AND os = ?3 AND channel = ?4)
      OR (SELECT COUNT(*) FROM daily_installs WHERE day = ?1) < ${MAX_ROWS_PER_DAY}
    THEN ?2 ELSE 'other' END,
  ?3, ?4, 1, ?5, ?6, ?7
WHERE true
ON CONFLICT (day, version, os, channel) DO UPDATE SET
  active = active + 1,
  first_this_week = first_this_week + excluded.first_this_week,
  first_this_month = first_this_month + excluded.first_this_month,
  creating = creating + excluded.creating`;

const ADD_LOOPS = `
INSERT INTO daily_loops (day, backend, loops, installs) VALUES (?1, ?2, ?3, 1)
ON CONFLICT (day, backend) DO UPDATE SET
  loops = loops + excluded.loops,
  installs = installs + 1`;

const answer = (status) => new Response(null, { status });

/** The body as text, or null as soon as it is longer than a report can be. */
async function readBody(request) {
  if (Number(request.headers.get("content-length") ?? 0) > MAX_BODY_BYTES) return null;
  if (!request.body) return "";
  const reader = request.body.getReader();
  const decoder = new TextDecoder();
  let text = "";
  let size = 0;
  for (;;) {
    const { done, value } = await reader.read();
    if (done) return text + decoder.decode();
    size += value.byteLength;
    if (size > MAX_BODY_BYTES) {
      await reader.cancel();
      return null;
    }
    text += decoder.decode(value, { stream: true });
  }
}

function store(db, day, report) {
  const loops = Object.entries(report.created).filter(([, count]) => count > 0);
  // One transaction, so an answer other than 204 means that nothing was counted.
  return db.batch([
    db
      .prepare(ADD_INSTALL)
      .bind(
        day,
        report.v,
        report.os,
        report.channel,
        Number(report.firstThisWeek),
        Number(report.firstThisMonth),
        Number(loops.length > 0),
      ),
    ...loops.map(([backend, count]) => db.prepare(ADD_LOOPS).bind(day, backend, count)),
  ]);
}

// Never log here, and never read the sender's address: README.md and the public page promise it.
export default {
  async fetch(request, env) {
    if (new URL(request.url).pathname !== "/v1/report") return answer(404);
    if (request.method !== "POST") return answer(405);
    // A web page cannot send this type to another site without asking first, and is not answered.
    if (request.headers.get("content-type") !== "application/json") return answer(415);
    if (env.LIMITER && !(await env.LIMITER.limit({ key: "all" })).success) return answer(429);

    const text = await readBody(request);
    if (text === null) return answer(413);
    const report = parseReport(text);
    if (!report) return answer(400);
    try {
      await store(env.DB, new Date().toISOString().slice(0, 10), report);
    } catch {
      return answer(503);
    }
    return answer(204);
  },
};
