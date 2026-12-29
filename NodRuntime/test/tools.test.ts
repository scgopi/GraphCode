import { describe, expect, test } from "bun:test";
import { createGraphcodeTools } from "../src/mcp";
import { describeTool } from "../src/tools";

const bash = (command: string, description?: unknown) => describeTool("Bash", { command, description });

describe("what the agent says a command is for", () => {
  test("is one line without hidden or direction marks", () => {
    expect(bash("make", "Final check,\n\tand  push").purpose).toBe("Final check, and push");
    expect(bash("make", "a\u202Eb\u200Bc\u0007d\u2066e\u2028f").purpose).toBe("abcde f");
  });

  test("is cut at 120 characters, and never through one", () => {
    const { purpose } = bash("make", "🙂".repeat(130));
    expect(Array.from(purpose!)).toHaveLength(120);
    expect(purpose).toBe("🙂".repeat(119) + "…");
  });

  test("is left out where it says nothing", () => {
    for (const words of [undefined, "", " \n", "\u200B", "make", 7]) expect(bash("make", words).purpose).toBeUndefined();
    expect(describeTool("Read", { file_path: "a", description: "Look" }).purpose).toBeUndefined();
  });
});

describe("a tool of GraphCode's own", () => {
  test.each([
    ["siblings", {}, "Look at the other loops"],
    ["edges", { all: true }, "Look at how the loops are connected"],
    ["handoff_briefs", {}, "Read what was handed over"],
    ["mailroom", { unread: true }, "Read the Mailroom"],
    ["mailroom", { search: "ramp" }, 'Search the Mailroom for "ramp"'],
    ["mailroom_read", { id: 7 }, "Read a post in the Mailroom"],
    ["ask", { to: "Release" }, "Write to Release"],
    ["ask", { to: "624D07D4-81C9-47B9-B9D8-2502BB1375F7" }, "Write to another loop"],
    ["ask", { to: "a\u202Eb\n" + "x".repeat(99) }, `Write to a b ${"x".repeat(35)}…`],
    ["handoff", {}, "Hand over to the next loops"],
    ["handoff", { to: "Release" }, "Hand over to Release"],
    ["propose_plan", {}, "Propose a plan"],
  ])("%s with %j has words a person understands", (tool, input, title) => {
    for (const name of [`mcp__graphcode__${tool}`, `graphcode_${tool}`]) {
      const shown = describeTool(name, input);
      expect(shown.title).toBe(title);
      expect(shown.activity).not.toContain(tool.includes("_") ? tool : "using");
    }
  });

  test("every one has them", () => {
    const names = createGraphcodeTools({} as any).map(({ name }) => name);
    expect(names.length).toBeGreaterThan(6);
    for (const name of names) expect(describeTool(`mcp__graphcode__${name}`, {}).title).not.toMatch(/^Use /);
  });

  test("one of another server keeps its name", () => {
    expect(describeTool("mcp__linear__ask", { to: "x" }).title).toBe("Use ask");
    expect(describeTool("mcp__linear__siblings", {}).title).toBe("Use siblings");
  });
});

test("what Antigravity writes down for its agent is named for what it is", () => {
  const read = (path: string) => describeTool("read", { path }).title;
  expect(read("/h/antigravity-cli/mcp/graphcode/edges.json")).toBe("Look up how a tool works");
  expect(read("/h/antigravity-cli/brain/5e43/.system_generated/steps/12/output.txt")).toBe("Read the output of an earlier step");
  expect(read("/work/mcp/graphcode/edges.json")).toBe("Read edges.json");
  expect(read("/work/output.txt")).toBe("Read output.txt");
});

describe("the whole command", () => {
  test("is there only where the title is not all of it", () => {
    expect(bash("make test").command).toBeUndefined();
    expect(bash("cd app\nmake")).toMatchObject({ title: "cd app make", command: "cd app\nmake" });
    const long = "echo " + "x".repeat(100);
    expect(bash(long)).toMatchObject({ title: long.slice(0, 79) + "…", command: long });
  });

  test("says when it had to be cut", () => {
    expect(bash("x".repeat(30_000)).command).toBe("x".repeat(20_000) + "…");
  });
});
