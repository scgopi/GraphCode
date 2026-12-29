import Foundation
import GraphcodeKit

/// When each of Copilot's models was first in the account's list. Copilot does not say when a
/// model came out.
struct NodNewModels: Codable, Equatable {
  static let stretch: TimeInterval = 30 * 24 * 60 * 60
  /// More at once come with another account or plan, and not from a release.
  static let mostAtOnce = 5

  static var file: URL {
    NodRuntimeLocator.copilotModelsFile.deletingLastPathComponent()
      .appendingPathComponent("copilot-models-seen.json")
  }

  private(set) var known: Set<String>
  private(set) var since: [String: Date] = [:]

  /// The first list says nothing about how long its models have been there.
  init(first ids: Set<String>) { known = ids }

  mutating func add(_ ids: Set<String>, at now: Date) {
    let added = ids.subtracting(known)
    if added.count <= Self.mostAtOnce { for id in added { since[id] = now } }
    known.formUnion(ids)
  }

  func new(at now: Date) -> Set<String> {
    Set(since.filter { (0..<Self.stretch).contains(now.timeIntervalSince($0.value)) }.keys)
  }

  static func load(from file: URL = file) -> NodNewModels? {
    (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(Self.self, from: $0) }
  }

  static func remember(_ models: [NodModel], in file: URL = file, at now: Date = Date()) {
    guard let ids = NodModelCatalog.account(models) else { return }
    let before = load(from: file)
    var seen = before ?? NodNewModels(first: ids)
    seen.add(ids, at: now)
    guard seen != before, let data = try? JSONEncoder().encode(seen) else { return }
    try? FileManager.default.createDirectory(
      at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try? data.write(to: file, options: .atomic)
  }
}
