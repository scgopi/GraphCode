export interface StopWaits {
  stop?: number;
  close?: number;
}

/** Nod's own process is gone 3 s after it began to close. What is still there then would stay, with the command it runs. */
export const CLOSE_MS = 1500;

export const endedLine = (name: string, tookMore = false): string =>
  `${name} did not stop, so Nod ended it${tookMore ? ", and with it what earlier commands had left running" : ""}. Your next message goes on in this chat.`;

/** A program that is silent would keep the turn, its command and the chat for good, so its stopping has a limit. */
export class StopLimit {
  /** When it is over, while something is being stopped. */
  at?: number;
  private timer?: ReturnType<typeof setTimeout>;

  constructor(private readonly end: (isClosing: boolean) => unknown, private readonly waits: StopWaits = {}) {}

  begin(isClosing = false): void {
    const { stop = 10_000, close = CLOSE_MS } = this.waits;
    const at = Date.now() + (isClosing ? close : stop);
    if (this.at !== undefined && this.at <= at) return;
    clearTimeout(this.timer);
    this.at = at;
    this.timer = setTimeout(() => void this.end(isClosing), at - Date.now());
  }

  over(): void {
    clearTimeout(this.timer);
    this.at = undefined;
  }
}
