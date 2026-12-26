import Foundation

extension FollowedTemplates {
  /// The templates from `storage`'s own folder that `graph`'s loops follow. A project's own
  /// templates are on the machine the project is on. Throws when the set is too large to send,
  /// or when a followed template may be in a file that cannot be read.
  public init(followedIn graph: LoopGraph, storage: TemplateStorage = .shared) throws {
    let followed = Set(graph.nodesAtAnyDepth.compactMap { $0.templateFollow?.id })
    var files: [UUID: FollowedTemplate] = [:]
    var unreadable: [String] = []
    for url in followed.isEmpty ? [] : try storage.homeFiles() {
      guard let text = try? String(contentsOf: url, encoding: .utf8),
        let template = TemplateFileCodec.decode(text, origin: .home)
      else {
        unreadable.append(url.lastPathComponent)
        continue
      }
      guard followed.contains(template.id), files[template.id] == nil else { continue }
      files[template.id] = FollowedTemplate(
        id: template.id, fileName: url.lastPathComponent, text: text,
        sha256: GraphcodeSHA256.hex(Data(text.utf8)))
    }
    // It may be the one that is missing, and leaving it out would delete the host's copy.
    if files.count < followed.count, let name = unreadable.first {
      throw UnreadableTemplate(name: name)
    }
    self.init(
      projectPath: graph.project.path,
      files: files.values.sorted { $0.id.uuidString < $1.id.uuidString })
    try validated()
    // Escaping can make the message much larger than the text.
    guard try JSONEncoder().encode(self).count <= Self.maxBytes else {
      throw ValidationError.tooLarge
    }
  }
}

struct UnreadableTemplate: Error, Equatable, LocalizedError {
  let name: String

  var errorDescription: String? { "the template file \(name) cannot be read" }
}

/// The templates a Mac sent for the projects this host runs:
/// `<support directory>/templates-from-mac/<project>/<template id>.md`.
public struct HostTemplateStore: Sendable {
  public enum SaveError: Error, Equatable, LocalizedError {
    case damaged(String)
    case notATemplate(String)

    public var errorDescription: String? {
      switch self {
      case .damaged(let name): return "The template \(name) arrived damaged."
      case .notATemplate(let name): return "\(name) is not the template it was sent as."
      }
    }
  }

  static let directoryName = "templates-from-mac"

  private let directory: URL

  public init(directory: URL = SupportDirectory.url) {
    self.directory = directory
  }

  /// Hashed, since two project paths can share a slug.
  func folder(forProjectPath projectPath: String) -> URL {
    directory.appendingPathComponent(Self.directoryName, isDirectory: true)
      .appendingPathComponent(GraphcodeSHA256.hex(Data(projectPath.utf8)), isDirectory: true)
  }

  private func file(_ id: UUID, in folder: URL) -> URL {
    folder.appendingPathComponent(id.uuidString + ".md")
  }

  /// Makes `templates` the project's whole set. Checks all of it before it writes any.
  public func save(_ templates: FollowedTemplates) throws {
    try templates.validated()
    for file in templates.files {
      guard GraphcodeSHA256.hex(Data(file.text.utf8)) == file.sha256 else {
        throw SaveError.damaged(file.fileName)
      }
      guard TemplateFileCodec.decode(file.text, origin: .home)?.id == file.id else {
        throw SaveError.notATemplate(file.fileName)
      }
    }
    let folder = folder(forProjectPath: templates.projectPath)
    let manager = FileManager.default
    if !templates.files.isEmpty {
      try DurableFile.createDirectory(folder.deletingLastPathComponent())
      try DurableFile.createDirectory(folder)
    }
    for template in templates.files {
      let url = file(template.id, in: folder)
      let data = Data(template.text.utf8)
      if (try? Data(contentsOf: url)) != data { try DurableFile.replace(url, with: data) }
    }
    guard manager.fileExists(atPath: folder.path) else { return }
    let kept = Set(templates.files.map { file($0.id, in: folder).lastPathComponent })
    for name in try manager.contentsOfDirectory(atPath: folder.path) where !kept.contains(name) {
      try manager.removeItem(at: folder.appendingPathComponent(name))
    }
  }

  /// `nil` on a machine that is no host.
  func template(withID id: UUID, projectPath: String) -> PromptTemplate? {
    guard FileManager.default.fileExists(atPath: RemoteDaemons.hostMark(in: directory).path),
      let data = try? Data(contentsOf: file(id, in: folder(forProjectPath: projectPath))),
      data.count <= FollowedTemplates.maxFileBytes,
      var template = TemplateFileCodec.decode(String(decoding: data, as: UTF8.self), origin: .home),
      template.id == id
    else { return nil }
    template.fileName = id.uuidString + ".md"
    return template
  }
}
