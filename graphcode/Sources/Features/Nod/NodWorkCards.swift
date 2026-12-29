import AppKit
import GraphcodeKit
import SwiftUI

/// What auto mode decided in the human's place, quiet because nothing is asked of them.
struct NodAutoDecisionRow: View {
  let decided: NodEvent.PermissionDecided

  private var isAllowed: Bool { decided.decision == .allow }

  var body: some View {
    HStack(alignment: .firstTextBaseline, spacing: 8) {
      Text(isAllowed ? "Auto allowed" : "Auto declined")
        .font(.nod(size: 11, weight: .semibold))
        .foregroundStyle(isAllowed ? NodStyle.muted : NodStyle.attentionInk)
        .fixedSize()
      Text(decided.subject)
        .font(NodStyle.mono)
        .foregroundStyle(NodStyle.secondary)
        .lineLimit(1)
        .truncationMode(.middle)
        .layoutPriority(1)
      Text(decided.reason)
        .font(.nod(size: 11))
        .foregroundStyle(NodStyle.muted)
        .lineLimit(1)
      Spacer(minLength: 0)
    }
    .help("\(decided.subject)\n\(decided.reason)")
    .accessibilityElement(children: .combine)
  }
}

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

/// A message Nod sent to another loop. It opens to what was written.
struct NodSentLine: View {
  let sent: NodTranscript.SentMail
  let title: String
  let isOpen: Bool
  let onToggle: () -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      NodFoldLine(
        text: "Sent to \(title), \(NodMoment.time(sent.at))"
          + (sent.mail.isUnconfirmed == true ? ". Not confirmed, it may not have arrived" : ""),
        isOpen: isOpen, onToggle: onToggle)
      if isOpen {
        Text(sent.mail.text)
          .font(.nod(size: 14))
          .lineSpacing(4)
          .foregroundStyle(NodStyle.secondary)
          .textSelection(.enabled)
          .fixedSize(horizontal: false, vertical: true)
          .frame(maxWidth: NodTokens.Width.paragraph, alignment: .leading)
          .padding(.leading, 20)
          .padding(.vertical, 4)
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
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
      Text(isSent ? "Sent" : "Nod's draft").font(.nod(size: 11.5)).foregroundStyle(NodStyle.muted)
      Text(draft.text).font(.nod(size: 12.5)).foregroundStyle(NodStyle.body)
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
    .background(RoundedRectangle(cornerRadius: 10).fill(Color.white.opacity(0.03)))
    .overlay(RoundedRectangle(cornerRadius: 10).stroke(NodStyle.hairline, lineWidth: 1))
  }
}
