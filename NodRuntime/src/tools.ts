import { basename } from "node:path";
import { planToolName, serverName } from "./mcp";
import { copilotToolPrefix } from "./mcpServers";
import { waitToolName } from "./serverStart";

export interface ToolDescription {
  /** The work card's one line, e.g. `Search "UsageGate"`. */
  title: string;
  /** The canvas card's live line, in PresenceHooks' activity-script phrasing. */
  activity: string;
  /** What the agent says the command is for. Its claim, so nothing is decided by it. */
  purpose?: string;
  /** The whole command, where the title is not all of it. */
  command?: string;
}

const PURPOSE_LIMIT = 120;
const COMMAND_LIMIT = 20_000;

function field(input: unknown, ...keys: string[]): string {
  if (typeof input !== "object" || input === null) return "";
  const record = input as Record<string, unknown>;
  for (const key of keys) {
    const value = record[key];
    if (typeof value === "string" && value) return value;
  }
  return "";
}

function oneLine(text: string, max = 80): string {
  const line = text.replace(/\s+/g, " ").trim();
  return line.length > max ? line.slice(0, max - 1) + "…" : line;
}

/** One line without hidden or direction marks, which could make it read as something else. */
function purposeOf(input: unknown, command: string): string | undefined {
  const words = Array.from(field(input, "description").replace(/\s+/g, " ").replace(/[\p{Cc}\p{Cf}\p{Co}\p{Cs}]/gu, "").trim());
  const line = words.length > PURPOSE_LIMIT ? words.slice(0, PURPOSE_LIMIT - 1).join("") + "…" : words.join("");
  return line && line !== command ? line : undefined;
}

/** Antigravity writes down how each tool is called, and what a step gave, and its agent reads that as files. */
const ANTIGRAVITY_TOOL = /\/antigravity-cli\/mcp\/[^/]+\/[^/]+\.json$/;
const ANTIGRAVITY_OUTPUT = /\/antigravity-cli\/brain\/[^/]+\/\.system_generated\/.*output\.txt$/;

/** A loop as the agent named it. An id says nothing to a person. */
function loopIn(input: unknown, other: string): string {
  const name = oneLine(field(input, "to").replace(/[\p{Cc}\p{Cf}\p{Co}\p{Cs}]/gu, " "), 40);
  return !name || /^[0-9a-f]{8}(-[0-9a-f-]*)?$/i.test(name) ? other : name;
}

/** Title and activity of one of GraphCode's own tools. */
function ownTool(tool: string, input: unknown): [string, string] | undefined {
  switch (tool) {
    case "siblings":
      return ["Look at the other loops", "looking at the other loops"];
    case "edges":
      return ["Look at how the loops are connected", "looking at how the loops are connected"];
    case "handoff_briefs":
      return ["Read what was handed over", "reading what was handed over"];
    case "mailroom": {
      const search = oneLine(field(input, "search"), 60);
      return search ? [`Search the Mailroom for "${search}"`, "searching the Mailroom"] : ["Read the Mailroom", "reading the Mailroom"];
    }
    case "mailroom_read":
      return ["Read a post in the Mailroom", "reading a post in the Mailroom"];
    case "ask":
      return [`Write to ${loopIn(input, "another loop")}`, `writing to ${loopIn(input, "another loop")}`];
    case "handoff":
      return [`Hand over to ${loopIn(input, "the next loops")}`, `handing over to ${loopIn(input, "the next loops")}`];
    case waitToolName: {
      const server = oneLine(field(input, "server"), 40) || "a tool server";
      return [`Wait for ${server}`, `waiting for ${server}`];
    }
    case planToolName:
      return ["Propose a plan", "proposing a plan"];
  }
  return undefined;
}

/** Covers both engines' tool names: Claude Code's (`Read`, `Bash`) and Copilot's (`view`, `bash`). */
export function describeTool(tool: string, input: unknown): ToolDescription {
  const path = field(input, "file_path", "path", "notebook_path", "fileName");
  const name = path ? basename(path) : "";
  switch (tool.toLowerCase()) {
    case "edit":
    case "multiedit":
    case "write":
    case "create":
    case "str_replace_editor":
    case "notebookedit":
      return { title: `Edit ${name}`, activity: `editing ${name}` };
    case "read":
    case "view":
      if (ANTIGRAVITY_TOOL.test(path)) return { title: "Look up how a tool works", activity: "looking up how a tool works" };
      if (ANTIGRAVITY_OUTPUT.test(path)) return { title: "Read the output of an earlier step", activity: "reading the output of an earlier step" };
      return { title: `Read ${name}`, activity: `reading ${name}` };
    case "bash":
    case "shell":
    case "bashoutput": {
      const whole = field(input, "command", "fullCommandText");
      const command = oneLine(whole);
      return {
        title: command || "Shell",
        activity: `running ${command}`,
        purpose: purposeOf(input, command),
        command: whole.trim() === command ? undefined : whole.length > COMMAND_LIMIT ? whole.slice(0, COMMAND_LIMIT) + "…" : whole,
      };
    }
    case "grep":
    case "rg": {
      const pattern = field(input, "pattern", "query");
      return { title: `Search "${oneLine(pattern, 60)}"`, activity: `searching for ${pattern}` };
    }
    case "glob": {
      const pattern = field(input, "pattern");
      return { title: `Find "${oneLine(pattern, 60)}"`, activity: `looking for ${pattern}` };
    }
    case "websearch":
    case "web_search": {
      const query = field(input, "query");
      return { title: `Search the web for "${oneLine(query, 60)}"`, activity: `searching the web for ${query}` };
    }
    case "webfetch":
    case "web_fetch": {
      const host = field(input, "url").replace(/^\w+:\/\//, "").split("/")[0] ?? "";
      return { title: `Fetch ${host}`, activity: `reading ${host}` };
    }
    case "task":
    case "agent": {
      const description = field(input, "description");
      return { title: `Delegate ${oneLine(description, 60)}`, activity: `delegating ${description}` };
    }
    case "manage_task":
      return field(input, "Action") === "kill"
        ? { title: "Stop a background command", activity: "stopping a background command" }
        : { title: "Look at background commands", activity: "looking at background commands" };
    case "todowrite":
    case "update_todo":
      return { title: "Plan", activity: "planning" };
  }
  const own = [`mcp__${serverName}__`, copilotToolPrefix].find((prefix) => tool.startsWith(prefix));
  const words = own && ownTool(tool.slice(own.length), input);
  if (words) return { title: words[0], activity: words[1] };
  if (tool.startsWith("mcp__") || tool.startsWith(copilotToolPrefix)) {
    const short = tool.startsWith("mcp__") ? (tool.split("__").pop() ?? tool) : tool.slice(copilotToolPrefix.length);
    return { title: `Use ${short}`, activity: `using ${short}` };
  }
  return { title: tool, activity: `using ${tool}` };
}

/** A tool result's one-line summary: `exit 0`, `84 lines`, or the first line of the output. */
export function summarizeResult(tool: string, output: string, isError: boolean): string {
  const lines = output.split("\n").filter((l) => l.trim().length > 0);
  if (isError) return oneLine(lines[0] ?? "failed", 100);
  switch (tool.toLowerCase()) {
    case "read":
    case "view":
      return `${lines.length} lines`;
    case "grep":
    case "glob":
      return lines.length === 0 ? "no matches" : `${lines.length} ${lines.length === 1 ? "match" : "matches"}`;
  }
  return oneLine(lines[lines.length - 1] ?? "done", 100);
}
