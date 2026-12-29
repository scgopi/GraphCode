import { expect, test } from "bun:test";
import type { CopilotClient } from "@github/copilot-sdk";
import { CopilotEngine } from "../src/copilotEngine";
import { defaultSettings } from "../src/settings";

test("the Copilot engine lists the account's models, without ones its policy switched off", async () => {
  let stopped = false;
  const client = {
    start: async () => {},
    stop: async () => {
      stopped = true;
      return [];
    },
    listModels: async () => [
      { id: "claude-sonnet-5", name: "Claude Sonnet 5", capabilities: {}, billing: { multiplier: 1 } },
      { id: "gpt-6-sol", name: "GPT-6 Sol", capabilities: {}, policy: { state: "disabled", terms: "" } },
      { id: "auto", name: "Auto", capabilities: {} },
    ],
  } as unknown as CopilotClient;
  const engine = new CopilotEngine({ client: () => client });

  const models = await engine.listModels();

  expect(models).toEqual([
    { id: "claude-sonnet-5", name: "Claude Sonnet 5", multiplier: 1, levels: [] },
    { id: "auto", name: "Auto", levels: [] },
  ]);
  expect(stopped).toBe(true);
});

test("Copilot's own category goes along, and anything else in its place does not", async () => {
  const client = {
    start: async () => {},
    stop: async () => [],
    listModels: async () => [
      { id: "a", name: "A", capabilities: {}, modelPickerCategory: "powerful" },
      { id: "b", name: "B", capabilities: {}, modelPickerCategory: { is: "new" } },
      { id: "c", name: "C", capabilities: {} },
    ],
  } as unknown as CopilotClient;

  expect(await new CopilotEngine({ client: () => client }).listModels()).toEqual([
    { id: "a", name: "A", category: "powerful", levels: [] },
    { id: "b", name: "B", levels: [] },
    { id: "c", name: "C", levels: [] },
  ]);
});

test("edits in the loop's worktree are auto-accepted unless a person chose review", () => {
  expect(defaultSettings.editsInWorktree).toBe("auto");
});
