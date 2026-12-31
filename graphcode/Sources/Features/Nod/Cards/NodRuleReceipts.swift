import Foundation
import GraphcodeKit

/// Proof that one click put this entry on the list. Only its holder may take the entry off again.
struct NodRuleReceipt: Equatable, Sendable {
  var id = UUID()
  var pattern: String
  var project: String?
}

/// Who put what on the lists of allowed commands since the app started.
struct NodRuleReceipts {
  private struct Entry: Hashable {
    var pattern: String
    var project: String?
  }

  private var holders: [Entry: UUID] = [:]

  /// `nil` when the entry was there already. Then somebody else relies on it too, so whoever
  /// added it can no longer take it away.
  mutating func add(_ pattern: String, project: String?, to settings: inout NodSettings)
    -> NodRuleReceipt?
  {
    let pattern = pattern.trimmingCharacters(in: .whitespacesAndNewlines)
    let entry = Entry(pattern: pattern, project: project)
    guard settings.addAllowlistPattern(pattern, project: project) else {
      holders[entry] = nil
      return nil
    }
    let receipt = NodRuleReceipt(pattern: pattern, project: project)
    holders[entry] = receipt.id
    return receipt
  }

  /// Whether the entry no longer allows anything.
  mutating func takeBack(_ receipt: NodRuleReceipt, from settings: inout NodSettings) -> Bool {
    let entry = Entry(pattern: receipt.pattern, project: receipt.project)
    if holders[entry] == receipt.id {
      holders[entry] = nil
      settings.removeAllowlistPattern(receipt.pattern, project: receipt.project)
    }
    return !Self.lists(entry, in: settings) && !settings.shellAllowlist.contains(receipt.pattern)
  }

  /// An entry that was removed in Settings and added again there is the person's own.
  mutating func follow(_ settings: NodSettings) {
    holders = holders.filter { Self.lists($0.key, in: settings) }
  }

  private static func lists(_ entry: Entry, in settings: NodSettings) -> Bool {
    let list = entry.project.map { settings.projectAllowlists[$0] ?? [] }
    return (list ?? settings.shellAllowlist).contains(entry.pattern)
  }
}
