// Fails when a packaged graphcode-nod cannot search with GitHub Copilot: its real runtime runs
// `grep` and `glob` in a throwaway project, asked by a stand-in for GitHub on this machine. No
// account, and nothing of the person's is read. The program runs this file itself, so a machine
// needs nothing else:
//
//   BUN_BE_BUN=1 path/to/graphcode-nod scripts/check-search.ts path/to/graphcode-nod
import { existsSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";

const program = resolve(process.argv[2] ?? "");
const root = realpathSync(mkdtempSync(join(tmpdir(), "nod-search-")));
const [home, work, support] = ["home", "work", "support"].map((name) => join(root, name)) as [string, string, string];
for (const folder of [home, work, support]) mkdirSync(folder);
writeFileSync(join(work, "needle.txt"), "a line with nod-needle in it\n");
writeFileSync(join(work, "other.md"), "nothing here\n");
writeFileSync(join(support, "settings.json"), JSON.stringify({ nod: { engine: "copilot" } }));

const searches = [
  { name: "grep", arguments: { pattern: "nod-needle", path: work, output_mode: "content" } },
  { name: "glob", arguments: { pattern: "**/*.txt", path: work } },
];
// The runtime leaves out a model it does not know, or no longer offers, and asks GPT-5 models another way.
const model = {
  id: "claude-haiku-4.5", name: "Claude Haiku 4.5", object: "model", vendor: "anthropic", version: "claude-haiku-4.5", preview: false, model_picker_enabled: true,
  supported_endpoints: ["/chat/completions"], policy: { state: "enabled", terms: "" }, billing: { is_premium: false, multiplier: 0 },
  capabilities: { type: "chat", family: "claude-haiku-4.5", object: "model_capabilities", tokenizer: "o200k_base", limits: { max_context_window_tokens: 128000, max_prompt_tokens: 128000, max_output_tokens: 16384 }, supports: { streaming: true, tool_calls: true, parallel_tool_calls: true } },
};
const asked: string[] = [];
const server = Bun.serve({
  hostname: "127.0.0.1",
  port: 0,
  async fetch(request) {
    const { pathname } = new URL(request.url);
    asked.push(`${request.method} ${pathname}`);
    if (pathname.endsWith("/models")) return Response.json({ object: "list", data: [model] });
    if (pathname.endsWith("/chat/completions")) return completion((await request.json()) as Parameters<typeof completion>[0]);
    if (pathname.endsWith("/user")) return Response.json({ login: "nobody", id: 1, copilot_plan: "individual", chat_enabled: true, endpoints: { api: address } });
    return Response.json({}, { status: 404 });
  },
});
const address = `http://127.0.0.1:${server.port}`;

function completion(body: { messages: { role: string }[]; tools?: unknown[]; stream?: boolean }): Response {
  // Copilot's own judge asks with no tools whether a step may run.
  const isJudge = !body.tools?.length;
  const search = isJudge ? undefined : searches[body.messages.filter(({ role }) => role === "tool").length];
  const message = search
    ? { role: "assistant", content: "", tool_calls: [{ index: 0, id: `call-${search.name}`, type: "function", function: { name: search.name, arguments: JSON.stringify(search.arguments) } }] }
    : { role: "assistant", content: isJudge ? "ALLOW: it only reads" : "searched" };
  const reply = { id: "r", created: 1, model: model.id, usage: { prompt_tokens: 1, completion_tokens: 1, total_tokens: 2 } };
  const finish_reason = search ? "tool_calls" : "stop";
  if (!body.stream) return Response.json({ ...reply, object: "chat.completion", choices: [{ index: 0, message, finish_reason }] });
  const chunk = (delta: object, reason: string | null) =>
    `data: ${JSON.stringify({ ...reply, object: "chat.completion.chunk", choices: [{ index: 0, delta, finish_reason: reason }] })}\n\n`;
  return new Response(`${chunk(message, null)}${chunk({}, finish_reason)}data: [DONE]\n\n`, { headers: { "content-type": "text/event-stream" } });
}

const state = join(support, "nod", "check");
const child = Bun.spawn(
  [program, "--node", "11111111-2222-3333-4444-555555555555", "--cwd", work, "--engine", "copilot", "--loop-type", "main", "--model", model.id, "--prompt", "Search.", "--exit-when-idle"],
  {
    cwd: work,
    // No other place to find ripgrep: the runtime takes one from PATH when its own is missing.
    env: {
      PATH: "/usr/bin:/bin", HOME: home, TMPDIR: root, GRAPHCODE_SUPPORT_DIR: support, NOD_STATE: state, COPILOT_HOME: join(root, "copilot"),
      COPILOT_GITHUB_TOKEN: "gho_stand_in", COPILOT_API_URL: address, COPILOT_DEBUG_GITHUB_API_URL: address, COPILOT_AUTO_UPDATE: "false",
    },
    stdout: "pipe", stderr: "pipe",
  },
);
const limit = setTimeout(() => child.kill(), 90_000);
const said = (await Promise.all([new Response(child.stdout).text(), new Response(child.stderr).text()])).join("");
clearTimeout(limit);
void server.stop(true);

const log = join(state, "events.jsonl");
const results = (existsSync(log) ? readFileSync(log, "utf8").trim().split("\n") : [])
  .map((line) => JSON.parse(line) as { type: string; [key: string]: unknown })
  .filter(({ type }) => type === "toolResult");
const failed = searches.filter(({ name }) => !results.some((result) => {
  const text = JSON.stringify(result);
  return text.includes(`call-${name}`) && result.status === "ok" && text.includes("needle.txt");
}));
if (failed.length > 0) {
  console.error(`check-search: ${failed.map(({ name }) => name).join(" and ")} did not find needle.txt\n${results.map((result) => JSON.stringify(result)).join("\n")}\n${said.slice(-1500)}\n${[...new Set(asked)].join("\n")}`);
}
rmSync(root, { recursive: true, force: true });
if (failed.length === 0) console.log("check-search: Copilot's grep and glob work");
process.exit(failed.length === 0 ? 0 : 1);
