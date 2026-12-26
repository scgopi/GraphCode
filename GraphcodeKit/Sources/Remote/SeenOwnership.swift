import Foundation

/// The last ownership number this Mac was given for each project it handed over or took
/// back: `<support directory>/remote-ownership-seen.json`. A Mac whose number is not the
/// host's current one has an old copy of the project, and must not act as its owner.
///
/// Like `DelegatedProjects`, a file that cannot be read exactly is left as it is and refuses
/// every change.
public struct SeenOwnership: Sendable {
  public enum SeenError: Error, Equatable {
    case damaged
  }

  private struct File: Codable {
    var version: Int
    var numbers: [String: Int]
  }

  static let fileName = "remote-ownership-seen.json"
  private static let version = 1
  private static let writeLock = NSLock()

  public let fileURL: URL

  public init(directory: URL = SupportDirectory.url) {
    fileURL = directory.appendingPathComponent(Self.fileName)
  }

  /// 0 for a project this Mac never handed over or took back.
  public func number(ofMacName macName: String) throws -> Int {
    try load()[ProjectRegistry.canonicalize(macName)] ?? 0
  }

  /// 0 forgets the project, for a handover that was undone together with its record.
  public func record(_ number: Int, forMacName macName: String) throws {
    try Self.writeLock.withLock {
      var numbers = try load()
      numbers[ProjectRegistry.canonicalize(macName)] = number == 0 ? nil : number
      let encoder = JSONEncoder()
      encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
      try DurableFile.createDirectory(fileURL.deletingLastPathComponent())
      try DurableFile.replace(
        fileURL, with: try encoder.encode(File(version: Self.version, numbers: numbers)))
    }
  }

  private func load() throws -> [String: Int] {
    let data: Data
    do {
      data = try Data(contentsOf: fileURL)
    } catch CocoaError.fileReadNoSuchFile {
      return [:]
    } catch {
      throw SeenError.damaged
    }
    guard let file = try? JSONDecoder().decode(File.self, from: data),
      file.version == Self.version, file.numbers.values.allSatisfy({ $0 > 0 })
    else { throw SeenError.damaged }
    return file.numbers
  }
}
