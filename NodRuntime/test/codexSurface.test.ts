import { afterAll, describe, expect, test } from "bun:test";
import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { CodexEngine } from "../src/codexEngine";
import { prepareCodexHome } from "../src/codexHome";
import { findProgram, programEnvironment, programs, readVersion, versionFit, type Surroundings } from "../src/installedEngine";
import { chat, folder } from "./engineChat";
import { LinkedCodexSignIn } from "./linkedSignIn";
import { scriptedModel } from "./scriptedModel";

/** What the tested Codex can do in a chat of Nod's. A new entry can be a way to act that asks nobody: look at it before a version is listed. */
const record = join(import.meta.dir, "codexSurface.json");
const program = process.env.NOD_CODEX ?? findProgram("codex");
const fits = process.env.NOD_CODEX ? true : program ? versionFit(await readVersion(program), programs.codex) === "tested" : false;
const known: Record<string, string[]> = existsSync(record) ? JSON.parse(readFileSync(record, "utf8")) : {};
const seen: Record<string, string[]> = {};

function compare(what: string, found: string[]): void {
  seen[what] = [...new Set(found)].sort();
  expect(seen[what]!.length).toBeGreaterThan(0);
  if (!process.env.NOD_CODEX_RECORD) expect(seen[what]!.filter((name) => !known[what]?.includes(name))).toEqual([]);
}

function ask(args: string[], home = folder("nod-codex-")): string {
  prepareCodexHome(home);
  const { stdout, success } = Bun.spawnSync([program!, ...args], { cwd: home, env: { ...programEnvironment(), CODEX_HOME: home } });
  expect(success).toBe(true);
  return stdout.toString();
}

afterAll(() => {
  if (process.env.NOD_CODEX_RECORD) writeFileSync(record, `${JSON.stringify(seen, null, 2)}\n`);
});

describe.skipIf(!fits)("the real Codex brings nothing new", () => {
  // Only the newer models have tools for questions and for waiting.
  test.each([["tools", "gpt-5.6-luna"], ["newer tools", "gpt-6.1-sol"], ["newest tools", "gpt-6.3-astra"]])("to its model: %s", async (what, name) => {
    const model = scriptedModel((_, index) => (index === 0 ? { run: "text(JSON.stringify(ALL_TOOLS.map((tool) => tool.name)))" } : { say: "done" }));
    const at: Surroundings = { isSwitchedOn: () => true, find: () => program, version: async () => programs.codex.tested };
    const engine = new CodexEngine({
      at,
      home: folder("nod-codex-"),
      signIn: new LinkedCodexSignIn(folder("nod-person-")),
      args: ["-c", 'model_provider="scripted"', "-c", `model_providers.scripted={name="scripted",base_url="${model.url}",wire_api="responses",requires_openai_auth=false,request_max_retries=0,stream_max_retries=0}`],
    });
    const c = chat(engine, undefined, { model: name });
    await c.runtime.start("go");
    await c.runtime.whenIdle();
    await c.runtime.close();
    model.stop();
    const nested = /\[(?:\\*"\w+\\*",?)+\]/.exec(JSON.stringify(model.requests.at(-1).input.at(-1)))?.[0].match(/\w+/g) ?? [];
    const direct = model.requests[0].input.flatMap(({ tools = [] }: any) => tools).concat(model.requests[0].tools ?? []);
    const names = direct.flatMap(({ name, tools }: any) => (tools ? tools.map((tool: any) => `${name}.${tool.name}`) : [name]));
    compare(what, [...names, ...nested].filter((name) => !name.startsWith("mcp__graphcode__")));
  }, 30_000);

  test("switched on in Nod's settings", () => {
    const rows = ask(["features", "list"]).split("\n").map((line) => line.trim().split(/\s{2,}/));
    compare("features", rows.filter(([, stage, state]) => state === "true" && stage !== "removed").map(([name]) => name!));
  });

  test("to its protocol", () => {
    const out = folder("nod-schema-");
    ask(["app-server", "generate-json-schema", "--out", out]);
    const of = (file: string) => JSON.parse(readFileSync(join(out, file), "utf8"));
    compare("requests", of("ServerRequest.json").oneOf.map((one: any) => one.properties.method.enum[0]));
    compare("items", of("codex_app_server_protocol.v2.schemas.json").definitions.ThreadItem.oneOf.map((one: any) => one.properties.type.enum[0]));
  });
});
