import { describe, expect, test } from "bun:test";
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
