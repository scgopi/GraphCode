import GraphcodeKit
import SwiftUI

/// One plain sentence naming what Create will actually do.
///
/// The dialog's fields say what the loop *is*; none of them say what pressing the button
/// does next, and for two of the four types the answer is surprising — a goal loop starts
/// working immediately, a composite doesn't run at all.
struct NodeDraftRecap: View {
  let draft: NodeDraft
  let worktree: ProjectFeature.WorktreeSelection

  var body: some View {
    HStack(alignment: .top, spacing: 9) {
      RoundedRectangle(cornerRadius: 1.5)
        .fill(draft.loopType.accent)
        .frame(width: 3)
      Text(sentence)
        .font(.system(size: 11.5))
        .foregroundStyle(.white.opacity(0.72))
        .fixedSize(horizontal: false, vertical: true)
      Spacer(minLength: 0)
    }
    .padding(9)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(draft.loopType.accent.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
    .overlay {
      RoundedRectangle(cornerRadius: 8)
        .stroke(draft.loopType.accent.opacity(0.24), lineWidth: 1)
    }
  }

  var sentence: String {
    switch draft.loopType {
    case .sketch:
      return
        "Opens a session\(location) and waits for you. Nothing is scheduled and nothing "
        + "resolves on its own — it works with you until you promote it or close it."
    case .goalBased:
      let check =
        draft.goal?.effectivePredicate == nil
        ? "resolves when its session finishes"
        : "resolves itself when the done check passes"
      let cap = draft.goal?.tokenBudget.map { " Stops if it spends more than \($0) tokens." } ?? ""
      return "Starts now\(location), works toward the goal, and \(check).\(cap)"
    case .timeBased:
      if draft.heartbeatIntervalSeconds != nil {
        return "Starts now\(location); the daemon wakes it each interval until you "
          + "stop it — stopping also stops the timer."
      }
      return "Starts now\(location) and runs again on its own until you stop it."
    case .turnBased:
      return
        "Waits until you open it, then works in turns — pausing "
        + (draft.pausesBeforeWritesOnly ? "before it writes anything" : "after each one")
        + " for your review."
    case .composite:
      return
        "Creates an empty group called “\(draft.resolvedTitle)” and opens it so you can "
        + "add loops. It won't run — and can't be armed — until you pilot it once."
    }
  }

  /// Where the work will happen, when that isn't just "here".
  private var location: String {
    switch worktree {
    case .none: return ""
    case .newBranch: return " in a new worktree"
    case .existing(let ref): return " in the \(ref.branch) worktree"
    }
  }
}
