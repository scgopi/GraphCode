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
