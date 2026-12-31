import AppKit
import GraphcodeKit
import SwiftUI

/// A goal check, where it happened. The goal line over the chat has its parts.
struct NodGoalCheckLine: View {
  let check: NodEvent.GoalCheck
  let onDetails: () -> Void

  var body: some View {
    HStack(spacing: 8) {
      Image(systemName: check.met ? "checkmark" : "circle")
        .font(.nod(size: 10, weight: .semibold))
        .frame(width: 10)
      Text(words)
      Button("Details", action: onDetails).buttonStyle(NodLinkButtonStyle())
      Spacer(minLength: 0)
    }
    .font(NodTokens.Typography.activity.scaledFont)
    .foregroundStyle(NodStyle.secondary)
    .frame(minHeight: 22)
  }

  private var words: String {
    if check.met { return "Goal met" }
    guard !check.clauses.isEmpty else { return "Checked the goal: not met yet" }
    return "Checked the goal: \(check.clauses.count(where: \.met)) of \(check.clauses.count) met"
  }
}

/// The pane's own draft card, until the graph layer's inline mail replaces it through
/// `NodGraphSlots.mailDraft`.
struct NodMailDraftCardView: View {
  let draft: NodEvent.MailDraft
  var isSent = false
  let onSend: () -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      Text(isSent ? "Sent" : "Nod's draft").font(.nod(size: 12)).foregroundStyle(NodStyle.muted)
      Text(draft.text).font(.nod(size: 14)).foregroundStyle(NodStyle.body)
        .textSelection(.enabled)
      if !isSent {
        HStack {
          Spacer()
          Button("Send", action: onSend).buttonStyle(NodButtonStyle(weight: .primary))
        }
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(12)
    .background(RoundedRectangle(cornerRadius: 10).fill(NodTokens.Palette.surfaceBox))
    .overlay(RoundedRectangle(cornerRadius: 10).stroke(NodTokens.Palette.lineStrong, lineWidth: 1))
  }
}
