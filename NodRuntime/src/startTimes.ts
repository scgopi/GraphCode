import { appendFileSync, existsSync, statSync } from "node:fs";
import { join } from "node:path";

type Step = "nodUp" | "shellDone" | "programUp" | "firstMessageOut" | "firstText";

const MOST_BYTES = 256 * 1024;

/** How long each part of one start took, in milliseconds since this process began. One line per start in `starts.jsonl`. */
export class StartTimes {
  private readonly began = Date.now() - Math.round(process.uptime() * 1000);
  private readonly steps: Partial<Record<Step, number>> = {};
  private isWritten = false;
  variables = "";

  constructor(private readonly stateDir: string) {}

  mark(step: Step): void {
    if (this.isWritten || this.steps[step] !== undefined) return;
    this.steps[step] = Date.now() - this.began;
    if (step === "firstText") this.write();
  }

  /** Also called at the end, for a chat nobody wrote in. */
  write(): void {
    if (this.isWritten) return;
    this.isWritten = true;
    const file = join(this.stateDir, "starts.jsonl");
    try {
      if (existsSync(file) && statSync(file).size > MOST_BYTES) return;
      appendFileSync(file, JSON.stringify({ at: new Date(this.began).toISOString(), variables: this.variables, ...this.steps }) + "\n", { mode: 0o600 });
    } catch {
      // A chat never fails for want of its times.
    }
  }
}
