import Foundation

/// The ids of the relayed commands this machine has applied, on its disk.
///
/// A sender repeats a command until it hears an answer, so an id must be known here for as
/// long as its sender might still hold it. A sender holds `RelayOutbox.maxItems` commands per
/// host and sends its oldest first, so an id with `retainedPerOrigin` newer ones from the
/// same origin was answered long ago.
public actor RelayLedger {
  static let retainedPerOrigin = 10 * RelayOutbox.maxItems

  /// Set when the file was damaged. See `RelayJournal`. A lost id can be applied again.
  public nonisolated let damage: String?

  private struct Entry: Codable {
    let id: UUID
    let origin: String
  }

  private let retained: Int
  private var compactAt: Int
  private var journal: RelayJournal<Entry>
  private var applied: Set<UUID>
  private var entries: [Entry]

  public init(directory: URL) throws {
    try self.init(directory: directory, retainedPerOrigin: Self.retainedPerOrigin)
  }

  init(directory: URL, retainedPerOrigin: Int) throws {
    let opened = try RelayJournal<Entry>.open(directory.appendingPathComponent("applied.log"))
    retained = retainedPerOrigin
    compactAt = 2 * retainedPerOrigin
    journal = opened.journal
    damage = opened.journal.damage
    entries = opened.records
    applied = Set(opened.records.map(\.id))
  }

  public func contains(_ id: UUID) -> Bool { applied.contains(id) }

  func known(among ids: Set<UUID>) -> Set<UUID> { ids.intersection(applied) }

  /// Returns once the id is on the disk. Acknowledge only after that.
  public func record(_ command: RelayedCommand) throws {
    guard !applied.contains(command.id) else { return }
    let entry = Entry(id: command.id, origin: command.origin)
    if journal.isTorn { try journal.rewrite(entries) }
    try journal.append(entry)
    entries.append(entry)
    applied.insert(entry.id)
    forgetOldest()
  }

  /// Every id by its origin, oldest first.
  var idsByOrigin: [String: [UUID]] {
    Dictionary(grouping: entries, by: \.origin).mapValues { $0.map(\.id) }
  }

  /// Adds what another machine has applied. The two lists are laid into each other from their
  /// newest ends, so that forgetting the oldest later takes from both alike.
  func learn(_ heard: [String: [UUID]]) throws {
    var known = applied
    let new = heard.mapValues { $0.filter { known.insert($0).inserted } }
    guard new.values.contains(where: { !$0.isEmpty }) else { return }
    var mine = Dictionary(grouping: entries, by: \.origin)
    for (origin, ids) in new {
      let theirs = Array(ids.map { Entry(id: $0, origin: origin) }.reversed())
      let ours = Array((mine[origin] ?? []).reversed())
      mine[origin] = (0..<max(theirs.count, ours.count)).flatMap { index in
        [ours, theirs].compactMap { index < $0.count ? $0[index] : nil }
      }.reversed()
    }
    let merged = mine.keys.sorted().flatMap { mine[$0] ?? [] }
    try journal.rewrite(merged)
    entries = merged
    applied = known
    compactAt = merged.count + retained
  }

  private func forgetOldest() {
    guard entries.count >= compactAt else { return }
    var kept: [String: Int] = [:]
    let recent = Array(
      entries.reversed().filter {
        kept[$0.origin, default: 0] += 1
        return kept[$0.origin, default: 0] <= retained
      }.reversed())
    compactAt = recent.count + retained
    guard recent.count < entries.count, (try? journal.rewrite(recent)) != nil else { return }
    entries = recent
    applied = Set(recent.map(\.id))
  }
}
