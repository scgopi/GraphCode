import Foundation
import GraphcodeKit

/// The starred models in their order, in a file of their own: an older GraphCode that saves the
/// settings would drop them there.
enum NodFavorites {
  private struct Stored: Codable, Equatable {
    var engine: String
    var model: String
  }

  static var file: URL { SupportDirectory.url.appendingPathComponent("nod/favorites.json") }

  static func load(from file: URL = file) -> [NodModelChoice] {
    stored(in: file).compactMap(choice)
  }

  /// A favorite of a provider only a newer GraphCode knows stays in the file.
  static func save(_ favorites: [NodModelChoice], to file: URL = file) {
    let unknown = stored(in: file).filter { choice($0) == nil }
    let all = favorites.map { Stored(engine: $0.engine.rawValue, model: $0.model) } + unknown
    try? FileManager.default.createDirectory(
      at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try? JSONEncoder().encode(all).write(to: file, options: .atomic)
  }

  private static func stored(in file: URL) -> [Stored] {
    (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode([Stored].self, from: $0) }
      ?? []
  }

  private static func choice(_ stored: Stored) -> NodModelChoice? {
    NodEngine(rawValue: stored.engine).map { NodModelChoice(engine: $0, model: stored.model) }
  }
}
