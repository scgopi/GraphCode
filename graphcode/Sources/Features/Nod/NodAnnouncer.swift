import AppKit
import ComposableArchitecture
import GraphcodeKit

/// What VoiceOver says by itself: a card that waits for the person at once, and a finished
/// answer once, not word by word.
struct NodAnnouncer: Sendable {
  struct Announcement: Equatable, Sendable {
    var words: String
    var isUrgent: Bool
  }

  var say: @Sendable (Announcement) async -> Void

  static let longest = 1_500

  static func announcements(
    before: NodTranscript, after: NodTranscript, records: [NodEventRecord]
  ) -> [Announcement] {
    var found: [Announcement] = []
    if let card = after.openCard, card.id != before.openCard?.id {
      found.append(Announcement(words: "Nod needs you. " + words(card), isUrgent: true))
    }
    for case .turnEnded(let ended) in records.map(\.event) where ended.stopped != true {
      guard let turn = after.turns.last(where: { $0.number == ended.turn }) else { continue }
      let answer = turn.items.reversed().lazy.compactMap { item in
        if case .text(let message) = item, message.isFinal { return message.text }
        return nil
      }.first
      let text = answer.map { "Nod answered. " + spoken($0) } ?? "Nod is done."
      found.append(Announcement(words: text, isUrgent: false))
    }
    return found
  }

  private static func spoken(_ markdown: String) -> String {
    let text = (try? AttributedString(markdown: markdown)).map { String($0.characters) } ?? markdown
    return text.count > longest ? text.prefix(longest) + "…" : text
  }

  private static func words(_ card: NodTranscript.OpenCard) -> String {
    switch card {
    case .permission(let ask): return NodPermissionCard.title(ask) + " " + ask.subject
    case .question(let asked): return asked.questions.first?.text ?? "A question"
    case .conflict(let ask):
      return "\((ask.file as NSString).lastPathComponent) is being changed by another chat."
    case .review(let hunks):
      let file = hunks.first.map { ($0.staged.file as NSString).lastPathComponent } ?? "a file"
      return "An edit to \(file) waits for your review."
    case .plan(let plan): return "A plan to approve: \(plan.title)"
    }
  }
}

extension NodAnnouncer: DependencyKey {
  static let liveValue = NodAnnouncer { announcement in
    await MainActor.run {
      guard let window = NSApp.mainWindow else { return }
      let priority: NSAccessibilityPriorityLevel = announcement.isUrgent ? .high : .medium
      NSAccessibility.post(
        element: window, notification: .announcementRequested,
        userInfo: [.announcement: announcement.words, .priority: priority.rawValue])
    }
  }
  static let testValue = NodAnnouncer { _ in }
}

extension DependencyValues {
  var nodAnnouncer: NodAnnouncer {
    get { self[NodAnnouncer.self] }
    set { self[NodAnnouncer.self] = newValue }
  }
}
