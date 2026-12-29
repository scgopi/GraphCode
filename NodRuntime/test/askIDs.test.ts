import { expect, test } from "bun:test";
import { askIDs } from "../src/askIDs";

test("no two runs of Nod give the same number, whatever they ask", () => {
  const runs = [askIDs(), askIDs()];
  const given = runs.flatMap((next) => (["p", "q", "c", "h", "p", "q", "c", "h"] as const).map((kind) => next(kind)));
  expect(new Set(given).size).toBe(16);
  expect(given.map((id) => id[0]).join("")).toBe("pqchpqchpqchpqch");
});
