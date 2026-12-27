import Foundation
import MailroomKit

/// The files of one project on the machine this runs on: taking them, keeping a copy that
/// arrived apart, and putting it in place. The same code runs on the Mac and on the host.
///
/// Everything is under `<support directory>/handover/<id>/`. `staged` is what arrived.
/// `replaced` is what `install` found in its place, and it is kept.
struct HandoverFiles: Sendable {
  enum FilesError: Error, Equatable, CustomStringConvertible {
    case noGraph
    case notStaged
    case unsafe(String)
    case unreadable(String)

    var description: String {
      switch self {
      case .noGraph: return "the project has no saved graph"
      case .notStaged: return "nothing has arrived for this handover"
      case .unsafe(let name): return "the copy holds a file that does not belong in it: \(name)"
      case .unreadable(let name): return "\(name) cannot be read"
      }
    }
  }

  static let graphName = "graph.json"
  static let mailroomName = "mailroom.json"
  static let relayedName = "relayed.json"
  static let memoryPrefix = "memory/"

  let supportDirectory: URL
  /// What this machine calls the project.
  let project: String
  private let work: URL
  private let platformPaths: any PlatformPaths

  init(
    supportDirectory: URL, project: String, id: UUID,
    platformPaths: any PlatformPaths = CurrentPlatformPaths.value
  ) {
    self.supportDirectory = supportDirectory
    self.project = project
    self.platformPaths = platformPaths
    work = supportDirectory.appendingPathComponent("handover", isDirectory: true)
      .appendingPathComponent(id.uuidString, isDirectory: true)
  }

  // MARK: - Where things are

  private var staged: URL { work.appendingPathComponent("staged", isDirectory: true) }
  private var replaced: URL { work.appendingPathComponent("replaced", isDirectory: true) }

  private var graphURL: URL {
    supportDirectory.appendingPathComponent("projects", isDirectory: true)
      .appendingPathComponent("\(platformPaths.persistenceKey(forProjectPath: project)).json")
  }

  private var mailroomURL: URL {
    supportDirectory.appendingPathComponent("projects", isDirectory: true)
      .appendingPathComponent(
        platformPaths.persistenceKey(forProjectPath: project) + ProjectPersistence.roomFileSuffix)
  }

  private var relayed: HandoverRelayed {
    HandoverRelayed(supportDirectory: supportDirectory, project: project)
  }

  private func memory(of node: UUID) -> URL {
    NodeMemory.directory(forProjectPath: project, nodeID: node, baseURL: supportDirectory)
  }

  // MARK: - Taking

  /// The project as it is on the disk, under this machine's name. Freeze it first: this reads
  /// several files.
  func bundle() throws -> HandoverBundle {
    var files: [String: Data] = [:]
    guard let graph = try contents(of: graphURL) else { throw FilesError.noGraph }
    files[Self.graphName] = graph
    files[Self.mailroomName] = try contents(of: mailroomURL)
    files[Self.relayedName] = try relayed.appliedFile()
    for node in try nodes(in: graph) {
      for (name, data) in try tree(memory(of: node)) {
        files[Self.memoryPrefix + "\(node.uuidString)/\(name)"] = data
      }
    }
    return HandoverBundle(files: files)
  }

  /// How many loops the graph here has, and nil without one.
  func loops() throws -> Int? {
    try contents(of: graphURL).map { try nodes(in: $0).count }
  }

  // MARK: - Arriving

  func stage(_ bundle: HandoverBundle) throws {
    try bundle.validate()
    let partial = work.appendingPathComponent("staged.partial", isDirectory: true)
    try remove(partial)
    try write(bundle.files, under: partial)
    try remove(staged)
    try FileManager.default.moveItem(at: partial, to: staged)
    try DurableFile.syncDirectory(work)
  }

  /// Read from the disk, not remembered.
  func stagedBundle() throws -> HandoverBundle? {
    guard FileManager.default.fileExists(atPath: staged.path) else { return nil }
    return HandoverBundle(files: try tree(staged, skipsAttachments: false))
  }

  /// Attachments the staged graph names that are not on this machine. They are not copied:
  /// a remote project's are already where its loops run.
  func missingAttachments() throws -> [String] {
    guard let data = try stagedBundle()?.files[Self.graphName] else { throw FilesError.notStaged }
    guard let graph = try? JSONDecoder().decode(LoopGraph.self, from: data) else {
      throw FilesError.unreadable(Self.graphName)
    }
    return graph.nodesAtAnyDepth.flatMap(\.attachments).map(\.path)
      .filter { !FileManager.default.fileExists(atPath: $0) }
  }

  /// `translate` turns the bundle's graph into this machine's names.
  func install(translate: (Data) throws -> Data = { $0 }) throws {
    guard var files = try stagedBundle()?.files, let arrived = files[Self.graphName] else {
      throw FilesError.notStaged
    }
    try HandoverBundle(files: files).validate()
    let graph = try translate(arrived)
    files[Self.graphName] = graph
    try keepReplaced(alsoFor: try nodes(in: graph))
    try relayed.saveLearned(files[Self.relayedName])
    try put(files, for: try nodes(in: graph))
  }

  /// Everything as it was before `install`. Nothing happens when it never ran.
  func putBack() throws {
    guard FileManager.default.fileExists(atPath: replaced.path) else { return }
    let before = try tree(replaced, skipsAttachments: false)
    guard let list = before[Self.touchedName],
      let touched = try? JSONDecoder().decode([UUID].self, from: list)
    else { throw FilesError.unreadable(Self.touchedName) }
    try relayed.saveLearned(nil)
    try put(before.filter { $0.key != Self.touchedName }, for: touched)
    try remove(replaced)
    try DurableFile.syncDirectory(work)
  }

  func discard() throws {
    try remove(work.appendingPathComponent("staged.partial", isDirectory: true))
    try remove(staged)
    if (try? FileManager.default.contentsOfDirectory(atPath: work.path))?.isEmpty == true {
      try remove(work)
    }
  }

  // MARK: - Putting

  /// Beside the kept files: every loop whose memory `install` was about to write.
  private static let touchedName = "touched.json"

  /// Once only: a second `install` would find its own files.
  private func keepReplaced(alsoFor nodes: [UUID]) throws {
    guard !FileManager.default.fileExists(atPath: replaced.path) else { return }
    var files: [String: Data] = [:]
    files[Self.graphName] = try contents(of: graphURL)
    files[Self.mailroomName] = try contents(of: mailroomURL)
    for node in nodes {
      for (name, data) in try tree(memory(of: node)) {
        files[Self.memoryPrefix + "\(node.uuidString)/\(name)"] = data
      }
    }
    files[Self.touchedName] = try JSONEncoder().encode(nodes)
    let partial = work.appendingPathComponent("replaced.partial", isDirectory: true)
    try remove(partial)
    try write(files, under: partial)
    try FileManager.default.moveItem(at: partial, to: replaced)
    try DurableFile.syncDirectory(work)
  }

  /// Makes the project's files exactly `files`, for the graph, the room and the memory of
  /// `nodes`. Attachments stay where they are, and so does anything of another loop.
  private func put(_ files: [String: Data], for nodes: [UUID]) throws {
    for node in nodes {
      let folder = memory(of: node)
      let prefix = Self.memoryPrefix + "\(node.uuidString)/"
      let wanted = Dictionary(
        uniqueKeysWithValues: files.filter { $0.key.hasPrefix(prefix) }
          .map { (String($0.key.dropFirst(prefix.count)), $0.value) })
      try write(wanted, under: folder)
      for name in try tree(folder).keys where wanted[name] == nil {
        try remove(folder.appendingPathComponent(name))
      }
    }
    try replace(mailroomURL, with: files[Self.mailroomName])
    // Last: a graph never names a loop whose memory is not there yet.
    try replace(graphURL, with: files[Self.graphName])
  }

  private func replace(_ url: URL, with data: Data?) throws {
    guard let data else { return try remove(url) }
    try createDirectory(url.deletingLastPathComponent())
    try DurableFile.replace(url, with: data)
  }

  private func write(_ files: [String: Data], under folder: URL) throws {
    for name in files.keys.sorted() {
      try replace(folder.appendingPathComponent(name), with: files[name])
    }
  }

  private func createDirectory(_ url: URL) throws {
    guard !FileManager.default.fileExists(atPath: url.path) else { return }
    try createDirectory(url.deletingLastPathComponent())
    try DurableFile.createDirectory(url)
  }

  private func remove(_ url: URL) throws {
    guard FileManager.default.fileExists(atPath: url.path) else { return }
    try FileManager.default.removeItem(at: url)
  }

  // MARK: - Reading

  private func nodes(in graph: Data) throws -> [UUID] {
    guard let graph = try? JSONDecoder().decode(LoopGraph.self, from: graph) else {
      throw FilesError.unreadable(Self.graphName)
    }
    return graph.nodesAtAnyDepth.map(\.id)
  }

  /// Nil when it is not there. Anything else that keeps it from being read is an error.
  private func contents(of url: URL) throws -> Data? {
    do {
      return try Data(contentsOf: url)
    } catch CocoaError.fileReadNoSuchFile {
      return nil
    } catch {
      throw FilesError.unreadable(url.lastPathComponent)
    }
  }

  /// Regular files only, by relative path. A link is left out: it can lead anywhere.
  private func tree(_ folder: URL, skipsAttachments: Bool = true) throws -> [String: Data] {
    var files: [String: Data] = [:]
    func walk(_ url: URL, _ prefix: String) throws {
      for name in try FileManager.default.contentsOfDirectory(atPath: url.path) {
        if skipsAttachments, prefix.isEmpty, name == NodeMemory.attachmentsDirectoryName {
          continue
        }
        // What a write that was cut short leaves behind.
        if name.hasPrefix(".") { continue }
        let item = url.appendingPathComponent(name)
        let type =
          try FileManager.default.attributesOfItem(atPath: item.path)[.type] as? FileAttributeType
        if type == .typeDirectory {
          try walk(item, prefix + name + "/")
        } else if type == .typeRegular {
          files[prefix + name] = try contents(of: item)
        }
      }
    }
    if FileManager.default.fileExists(atPath: folder.path) { try walk(folder, "") }
    return files
  }
}
