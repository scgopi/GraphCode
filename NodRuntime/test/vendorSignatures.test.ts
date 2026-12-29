import { afterEach, beforeEach, describe, expect, setDefaultTimeout, test } from "bun:test";
import { spawnSync } from "node:child_process";
import { appendFileSync, constants, copyFileSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";

setDefaultTimeout(60_000);

const root = join(import.meta.dir, "..");
const platform = `${process.platform}-${process.arch}`;
const shipped = {
  "copilot-runtime": `node_modules/@github/copilot-sdk-${platform}/prebuilds/${platform}/copilot-runtime`,
  "runtime.node": `node_modules/@github/copilot-sdk-${platform}/prebuilds/${platform}/runtime.node`,
  claude: `node_modules/@anthropic-ai/claude-agent-sdk-${platform}/claude`,
};

describe.skipIf(process.platform !== "darwin")("the vendors' signatures in a packaged folder", () => {
  let folder: string;
  const at = (name: string) => join(folder, name);
  const codesign = (...args: string[]) => expect(spawnSync("codesign", args).status).toBe(0);
  const check = () => {
    const { status, stderr } = spawnSync("sh", [join(root, "scripts/check-vendors.sh"), folder], { encoding: "utf8" });
    return { passed: status === 0, said: stderr };
  };

  beforeEach(() => {
    // On the disk of the programs, where a copy of 300 MB takes no room.
    folder = mkdtempSync(join(root, "node_modules", ".vendors-"));
    writeFileSync(at("graphcode-nod"), "ours");
    for (const [name, from] of Object.entries(shipped)) copyFileSync(join(root, from), at(name), constants.COPYFILE_FICLONE);
  });
  afterEach(() => rmSync(folder, { recursive: true, force: true }));

  test("pass as the vendors ship them", () => {
    expect(check()).toEqual({ passed: true, said: "" });
  });

  for (const name of Object.keys(shipped)) {
    test(`${name} signed again is refused`, () => {
      codesign("--force", "--sign", "-", at(name));
      expect(check()).toMatchObject({ passed: false, said: expect.stringContaining(`${name} does not carry the signature of`) });
    });

    test(`${name} without a signature is refused`, () => {
      codesign("--remove-signature", at(name));
      expect(check()).toMatchObject({ passed: false, said: expect.stringContaining("not signed") });
    });

    test(`${name} missing is refused`, () => {
      rmSync(at(name));
      expect(check()).toMatchObject({ passed: false, said: expect.stringContaining(`${name} is missing`) });
    });
  }

  test("a changed file is refused", () => {
    appendFileSync(at("copilot-runtime"), "x");
    expect(check().passed).toBe(false);
  });

  test("one vendor's signature does not stand for another's", () => {
    copyFileSync(at("claude"), at("copilot-runtime"), constants.COPYFILE_FICLONE);
    expect(check().said).toContain("GitHub (team VEKTX9H2N7)");
  });

  test("a program nobody listed is refused", () => {
    writeFileSync(at("another-runtime"), "");
    expect(check()).toMatchObject({ passed: false, said: expect.stringContaining("another-runtime is not known here") });
  });
});
