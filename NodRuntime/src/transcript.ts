import type { NodEngineKind, NodEventRecord } from "./protocol";

export const engineNames: Record<NodEngineKind, string> = {
  claude: "Claude Agent SDK",
  copilot: "GitHub Copilot SDK",
  codex: "Codex",
  opencode: "OpenCode",
  antigravity: "Antigravity",
};

/**
 * The plain-text transcript on the PTY, for `zmx attach` and remote loops. The app never
 * parses it; it renders from the event log.
 */
export class Transcript {
  private midLine = false;

  constructor(private readonly write: (text: string) => void) {}

  render(record: NodEventRecord): void {
    switch (record.type) {
      case "sessionStarted":
        this.line(`● Nod · ${record.model} via ${engineNames[record.engine]}${record.resumed ? " · resumed" : ""}`);
        return;
      case "userMessage":
        this.line(`${record.delivery === "steer" ? "↳ steer" : "›"} ${record.text}`);
        return;
      case "assistantText":
        if (record.delta) {
          this.write(record.delta);
          this.midLine = !record.delta.endsWith("\n");
        }
        if (record.final) this.endLine();
        return;
      case "toolCall":
        this.line(`  ▸ ${record.title}`);
        return;
      case "toolResult":
        if (record.status !== "running") this.line(`    ${record.status === "ok" ? "✓" : "✗"} ${record.summary}${record.durationMs ? ` · ${seconds(record.durationMs)}` : ""}`);
        return;
      case "hunkStaged":
        this.line(`  ± ${record.file} +${record.added} −${record.removed}${record.autoAccepted ? " · accepted" : " · awaiting review"}`);
        return;
      case "hunkResolved":
        this.line(`    hunk ${record.hunkID} ${record.decision}${record.note ? `: ${record.note}` : ""}`);
        return;
      case "permissionAsked":
        this.line(`  ? Nod asks to ${record.kind === "shell" ? "run" : "use"} ${record.subject} — ${record.reason} Answer in the chat pane.`);
        return;
      case "permissionResolved":
        this.line(`    ${record.inChat ? "not done, you wrote a message instead" : record.decision === "deny" ? "denied" : "allowed"}`);
        return;
      case "permissionForgotten":
        this.line(`    asks again: ${record.subject}`);
        return;
      case "permissionDecided":
        this.line(`  ${record.decision === "allow" ? "✓ Auto allowed" : "✗ Auto declined"} ${record.subject} — ${record.reason}`);
        return;
      case "planProposed":
        this.line(`  ≡ Plan${record.version ? `, version ${record.version}` : ""}: ${record.title}`);
        record.steps.forEach((step, index) => this.line(`    ${index + 1}. ${step.text}`));
        return;
      case "planResolved":
        this.line(record.mode === "here" ? `  ✓ Plan approved, ${record.steps} steps` : `  ✓ Running as ${record.loops ?? "several"} loops`);
        return;
      case "checklist": {
        const current = record.items.find((item) => item.status === "current");
        this.line(`  ☰ ${record.items.filter((item) => item.status === "done").length} of ${record.items.length} done${current ? ` · ${current.text}` : ""}`);
        return;
      }
      case "helper":
        if (record.status !== "running") this.line(`  ▸ Helper ${record.title} · ${record.status}`);
        return;
      case "questionAsked":
        for (const { text, options } of record.questions) this.line(`  ? ${text} ${options.map((o) => o.label).join(" / ")} — Answer in the chat pane.`);
        return;
      case "questionResolved":
        if ("unasked" in record) {
          for (const { text } of record.unasked) this.line(`  ? ${text} — Nobody was asked, Nod decides.`);
          return;
        }
        if (record.inChat) this.line("    answered in the chat");
        else if (!record.stopped) this.line(`    ${record.answers.map((a) => a.choices.join(", ")).join(" · ") || "left to Nod"}`);
        return;
      case "conflictAsked":
        this.line(`  ? Another chat is editing ${record.file}. Change it here too? Answer in the chat pane.`);
        return;
      case "conflictResolved":
        this.line(`    ${{ wait: "waiting for the other chat", change: "changing it now", cancel: "cancelled" }[record.decision]}`);
        return;
      case "goalCheck":
        this.line(`  ◎ Goal check · ${record.met ? "holds" : "not yet"} · ${record.clauses.filter((c) => c.met).length}/${record.clauses.length}`);
        return;
      case "turnEnded":
        if (record.filesChanged > 0) this.line(`  ${record.filesChanged} file${record.filesChanged === 1 ? "" : "s"} · +${record.added} −${record.removed}`);
        return;
      case "compacted":
        if (record.isAsked) this.line("  Older messages are summarised for the model.");
        return;
      case "failure":
        this.line(`  ! ${record.message}`);
        return;
    }
  }

  private line(text: string): void {
    this.endLine();
    this.write(text + "\n");
  }

  private endLine(): void {
    if (this.midLine) this.write("\n");
    this.midLine = false;
  }
}

function seconds(ms: number): string {
  return ms < 1000 ? `${(ms / 1000).toFixed(1)}s` : `${Math.round(ms / 1000)}s`;
}
