import GraphcodeKit

extension NodTranscript {
  mutating func resolvePermission(_ resolved: NodEvent.PermissionResolved) {
    let decidedAt = lastAt
    updateItems { item in
      guard case .permission(var card) = item, card.ask.askID == resolved.askID else {
        return false
      }
      card.decision = resolved.decision
      card.isInChat = resolved.inChat == true
      card.decidedAt = decidedAt
      item = .permission(card)
      return true
    }
  }

  mutating func forgetPermission(_ forgotten: NodEvent.PermissionForgotten) {
    updatePermissions { card in
      guard card.decision == .alwaysAllow, card.ask.kind == forgotten.kind,
        card.ask.subject == forgotten.subject
      else { return false }
      card.isForgotten = true
      return true
    }
  }

  mutating func endAnswers() {
    updatePermissions { card in
      guard card.decision == .alwaysAllow, !card.isOver else { return false }
      card.isOver = true
      return true
    }
  }

  private mutating func updatePermissions(_ update: (inout PermissionCard) -> Bool) {
    for turn in turns.indices {
      for item in turns[turn].items.indices {
        guard case .permission(var card) = turns[turn].items[item], update(&card) else { continue }
        turns[turn].items[item] = .permission(card)
      }
    }
  }
}
