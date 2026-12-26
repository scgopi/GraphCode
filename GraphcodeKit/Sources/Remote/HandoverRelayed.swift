import Foundation

/// The ids of relayed commands the old owner has applied, by the machine that sent them, oldest
/// first. One whose answer was lost comes again, and then the new owner has to know it.
///
/// Written down when the project is frozen: the ledger goes on growing with other projects, and
/// the copy has to stay the same.
struct HandoverRelayed: Sendable {
  typealias IDs = [String: [UUID]]

  static let mostIDs = 500_000

  private let directory: URL
  private let name: String

  init(supportDirectory: URL, project: String) {
    directory = supportDirectory.appendingPathComponent("handover", isDirectory: true)
    name = GraphcodeSHA256.hex(Data(project.utf8))
  }

  /// What this machine had applied when it froze the project.
  private var applied: URL { directory.appendingPathComponent(name + ".applied") }
  /// What the old owner had applied, until this machine's ledger has it.
  private var learned: URL { directory.appendingPathComponent(name + ".learned") }

  func saveApplied(_ ids: IDs) throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    try DurableFile.createDirectory(directory)
    try DurableFile.replace(applied, with: encoder.encode(ids))
  }

  func appliedFile() throws -> Data? { try contents(of: applied) }
  func forgetApplied() throws { try remove(applied) }

  func saveLearned(_ data: Data?) throws {
    guard let data else { return try remove(learned) }
    try DurableFile.createDirectory(directory)
    try DurableFile.replace(learned, with: data)
  }

  func learnedIDs() throws -> IDs? { try contents(of: learned).map(Self.read) }
  func forgetLearned() throws { try remove(learned) }

  static func read(_ data: Data) throws -> IDs {
    guard let ids = try? JSONDecoder().decode(IDs.self, from: data),
      ids.values.reduce(0, { $0 + $1.count }) <= mostIDs,
      ids.keys.allSatisfy({ origin in
        !origin.isEmpty && origin.utf8.count <= RelayedCommand.maxOriginBytes
          && !origin.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
      })
    else { throw HandoverBundle.BundleError.damaged(HandoverFiles.relayedName) }
    return ids
  }

  private func contents(of url: URL) throws -> Data? {
    guard FileManager.default.fileExists(atPath: url.path) else { return nil }
    return try Data(contentsOf: url)
  }

  private func remove(_ url: URL) throws {
    guard FileManager.default.fileExists(atPath: url.path) else { return }
    try FileManager.default.removeItem(at: url)
    try DurableFile.syncDirectory(directory)
  }
}
