import type { EngineFailure } from "./engine";
import type { NodMailWait } from "./protocol";

const AGAIN_AFTER_MS = 60_000;
const LONGEST_TIMER_MS = 2 ** 31 - 1;

export interface MailState {
  hold?: "stopped" | "failed" | "usedUp";
  /** When a used-up plan is there again. */
  until?: string;
}

/** Whether a message from another loop may start a turn. What the person says or does last counts. */
export class MailStarts {
  private timer?: ReturnType<typeof setTimeout>;

  constructor(private readonly again: () => void, private state: MailState = {}) {
    this.arm();
  }

  get saved(): MailState | undefined {
    return this.state.hold ? this.state : undefined;
  }

  get hindrance(): NodMailWait | undefined {
    const { hold, until } = this.state;
    return until && Date.now() >= Date.parse(until) ? undefined : hold;
  }

  personSpoke(): void {
    this.set({});
  }

  /** The mail that was to begin a turn when it was stopped begins none itself. */
  stopped(): void {
    this.set({ hold: "stopped" });
  }

  messageCame(): void {
    if (this.state.hold === "stopped") this.set({});
  }

  succeeded(): void {
    this.set({});
  }

  /** Nothing is tried again by itself, except once a used-up plan is there again. */
  failed({ usedUp, until }: EngineFailure): void {
    const at = until ? Date.parse(until) : NaN;
    const isLater = usedUp && at > Date.now();
    this.set({ hold: usedUp ? "usedUp" : "failed", ...(isLater ? { until: new Date(at + AGAIN_AFTER_MS).toISOString() } : {}) });
  }

  end(): void {
    clearTimeout(this.timer);
  }

  private set(state: MailState): void {
    this.state = state;
    this.arm();
  }

  private arm(): void {
    clearTimeout(this.timer);
    if (!this.state.until) return;
    const left = Date.parse(this.state.until) - Date.now();
    this.timer = setTimeout(() => (left > LONGEST_TIMER_MS ? this.arm() : this.again()), Math.min(Math.max(left, 0), LONGEST_TIMER_MS));
    this.timer.unref?.();
  }
}
