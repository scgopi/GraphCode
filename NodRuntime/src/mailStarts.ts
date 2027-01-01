import type { EngineFailure } from "./engine";
import type { NodMailWait } from "./protocol";

const AGAIN_AFTER_MS = 60_000;
/** When to try a used-up plan again whose provider does not say when it is back. */
const UNKNOWN_END_MS = 3_600_000;
const LONGEST_TIMER_MS = 2 ** 31 - 1;

export interface MailState {
  hold?: "stopped" | "failed" | "usedUp";
  /** When a used-up plan is there again. */
  until?: string;
  /** `until` is Nod's own guess, so it is not shown. */
  isGuess?: boolean;
  /** Consecutive failed turns since the last success, on engines that retry mail once. */
  failures?: number;
}

/** Whether a message from another loop may start a turn. What the person says or does last counts. */
export class MailStarts {
  private timer?: ReturnType<typeof setTimeout>;

  constructor(
    private readonly again: () => void,
    private state: MailState = {},
    private readonly retriesOnce = false,
  ) {
    this.arm();
  }

  get saved(): MailState | undefined {
    return this.state.hold || this.state.failures ? this.state : undefined;
  }

  /** When the provider said that a used-up plan is back. */
  get shownUntil(): string | undefined {
    return this.state.isGuess ? undefined : this.state.until;
  }

  get hindrance(): NodMailWait | undefined {
    const { hold, until } = this.state;
    return until && Date.now() >= Date.parse(until) ? undefined : hold;
  }

  personSpoke(): void {
    if (!this.retriesOnce) return this.set({});
    if (this.state.hold === "stopped") this.set(this.state.failures ? { failures: this.state.failures } : {});
  }

  /** The mail that was to begin a turn when it was stopped begins none itself. */
  stopped(): void {
    if (!this.retriesOnce) return this.set({ hold: "stopped" });
    if (!this.state.hold) this.set({ ...this.state, hold: "stopped" });
  }

  messageCame(): void {
    if (this.state.hold === "stopped") this.set(this.state.failures ? { failures: this.state.failures } : {});
  }

  succeeded(): void {
    this.set({});
  }

  /** Nothing is tried again by itself, except once on engines that retry once, or once a used-up plan is there again. */
  failed({ usedUp, until }: EngineFailure): void {
    const at = until ? Date.parse(until) : NaN;
    const isLater = usedUp && at > Date.now();
    if (!this.retriesOnce) {
      return this.set({ hold: usedUp ? "usedUp" : "failed", ...(isLater ? { until: new Date(at + AGAIN_AFTER_MS).toISOString() } : {}) });
    }
    const failures = (this.state.failures ?? 0) + 1;
    if (usedUp) {
      return this.set({ hold: "usedUp", failures, ...(isLater ? { until: new Date(at + AGAIN_AFTER_MS).toISOString() } : { until: new Date(Date.now() + UNKNOWN_END_MS).toISOString(), isGuess: true }) });
    }
    this.set(failures >= 2 ? { hold: "failed", failures } : { failures });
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
