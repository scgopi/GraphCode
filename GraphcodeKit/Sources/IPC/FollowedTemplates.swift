import Foundation

/// A template that a loop follows, as the file the person wrote.
public struct FollowedTemplate: Codable, Equatable, Sendable {
  public let id: UUID
  /// What the person calls it. For messages only: the receiver files it under `id`.
  public let fileName: String
  public let text: String
  public let sha256: String

  public init(id: UUID, fileName: String, text: String, sha256: String) {
    self.id = id
    self.fileName = fileName
    self.text = text
    self.sha256 = sha256
  }
}

/// All templates from one machine's own folder that loops of a project follow, for the daemon
/// on another machine that runs the project. Always the whole set: one that is not in it is
/// gone.
///
/// Everything arrives from another machine: call `validated()` before using any of it.
public struct FollowedTemplates: Codable, Equatable, Sendable {
  public static let maxFiles = 50
  public static let maxFileBytes = 256 * 1024
  public static let maxBytes = 768 * 1024

  public enum ValidationError: Error, Equatable, LocalizedError {
    case tooMany(Int)
    case fileTooLarge(String)
    case tooLarge
    case invalidFileName
    case repeated(UUID)

    public var errorDescription: String? {
      switch self {
      case .tooMany(let count):
        return "This project's loops follow \(count) templates; at most \(maxFiles) can be sent."
      case .fileTooLarge(let name):
        return "The template \(name) is over \(maxFileBytes / 1024) KB."
      case .tooLarge:
        return "The templates this project's loops follow are over \(maxBytes / 1024) KB together."
      case .invalidFileName: return "A template has a file name that cannot be used."
      case .repeated(let id): return "The template \(id) was sent twice."
      }
    }
  }

  public let projectPath: String
  public let files: [FollowedTemplate]

  public init(projectPath: String, files: [FollowedTemplate]) {
    self.projectPath = projectPath
    self.files = files
  }

  @discardableResult
  public func validated() throws -> Self {
    guard files.count <= Self.maxFiles else { throw ValidationError.tooMany(files.count) }
    var ids: Set<UUID> = []
    var total = 0
    for file in files {
      guard !file.fileName.isEmpty, file.fileName.utf8.count <= 255,
        !file.fileName.contains("/"), !file.fileName.contains("\\"),
        !file.fileName.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
      else { throw ValidationError.invalidFileName }
      guard ids.insert(file.id).inserted else { throw ValidationError.repeated(file.id) }
      let size = file.text.utf8.count
      guard size <= Self.maxFileBytes else { throw ValidationError.fileTooLarge(file.fileName) }
      total += size
    }
    guard total <= Self.maxBytes else { throw ValidationError.tooLarge }
    return self
  }
}
