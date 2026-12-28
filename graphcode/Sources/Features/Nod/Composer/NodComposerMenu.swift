import ComposableArchitecture
import Foundation
import GraphcodeKit

/// The list above the message box: what `/` or `@` offers for the letters typed so far, best
/// match first, and which row the keyboard is on.
struct NodComposerMenu: Equatable {
  enum Item: Equatable, Identifiable {
    case command(NodSlashCommand)
    case mention(NodMention)
    case chooseFile

    var id: String {
      switch self {
      case .command(let command): return "/" + command.name
      case .mention(let mention): return mention.id
      case .chooseFile: return "choose"
      }
    }
  }

  struct Section: Equatable, Identifiable {
    var title: String
    var items: [Item]
    var id: String { title }
  }

  var query: String
  var sections: [Section]
  var index = 0

  var items: [Item] { sections.flatMap(\.items) }
  var selected: Item? { items.indices.contains(index) ? items[index] : nil }
  /// Nothing fits what was typed, so the only offer left is the open panel.
  var hasNoMatch: Bool { items == [.chooseFile] }

  mutating func move(_ step: Int) {
    let count = items.count
    guard count > 0 else { return }
    index = ((index + step) % count + count) % count
  }

  static func make(
    _ trigger: NodComposerTrigger?, candidates: [NodMention], files: NodFileIndex?,
    recentFiles: [String]
  ) -> NodComposerMenu? {
    switch trigger {
    case nil:
      return nil
    case .slash(let query):
      let commands = NodSlashCommand.matching(query)
      let sections = [NodSlashCommand.Group.thisLoop, .graph].compactMap { group -> Section? in
        let items = commands.filter { $0.group == group }.map(Item.command)
        return items.isEmpty ? nil : Section(title: group.rawValue, items: items)
      }
      return sections.isEmpty ? nil : NodComposerMenu(query: query, sections: sections)
    case .mention(let query):
      let paths = query.isEmpty ? recentFiles : files?.matching(query, limit: 6) ?? []
      let loops = NodMention.matching(query, in: candidates).prefix(6)
      var sections: [Section] = []
      if !paths.isEmpty {
        sections.append(
          Section(title: "Files", items: paths.map { .mention(NodMention(path: $0)) }))
      }
      if !loops.isEmpty {
        sections.append(Section(title: "Loops", items: loops.map(Item.mention)))
      }
      sections.append(Section(title: "", items: [.chooseFile]))
      return NodComposerMenu(query: query, sections: sections)
    }
  }
}

extension NodMention {
  init(path: String) {
    self.init(title: (path as NSString).lastPathComponent, kind: .file(path: path))
  }
}

/// The folder's files, ready to be searched at every key.
struct NodFileIndex: Equatable, Sendable {
  private struct Entry: Sendable {
    var path: String
    var name: [UInt8]
    var whole: [UInt8]
  }

  private let id = UUID()
  private let entries: [Entry]
  let directory: String
  /// Every path that ends in a name.
  let names: [String: [String]]
  let folders: Set<String>
  /// What each folder holds. The project's own folder is `""`.
  let children: [String: (folders: [String], files: [String])]

  var paths: [String] { entries.map(\.path) }

  init(directory: String, paths: [String]) {
    self.directory = directory
    names = Dictionary(grouping: paths) { ($0 as NSString).lastPathComponent }
    var folders: Set<String> = []
    for path in paths {
      var folder = (path as NSString).deletingLastPathComponent
      while !folder.isEmpty, folders.insert(folder).inserted {
        folder = (folder as NSString).deletingLastPathComponent
      }
    }
    self.folders = folders
    var children: [String: (folders: [String], files: [String])] = [:]
    for path in paths {
      children[(path as NSString).deletingLastPathComponent, default: ([], [])].files.append(path)
    }
    for folder in folders {
      children[(folder as NSString).deletingLastPathComponent, default: ([], [])]
        .folders.append(folder)
    }
    self.children = children
    entries = paths.map { path in
      let whole = Array(path.lowercased().utf8)
      let name = whole.lastIndex(of: UInt8(ascii: "/")).map { Array(whole[($0 + 1)...]) } ?? whole
      return Entry(path: path, name: name, whole: whole)
    }
  }

  static func == (left: NodFileIndex, right: NodFileIndex) -> Bool { left.id == right.id }

  /// A name that starts with the letters comes before one that contains them, then a folder
  /// that does, then a name with the letters in order.
  func matching(_ query: String, limit: Int) -> [String] {
    let letters = Array(query.lowercased().utf8)
    guard !letters.isEmpty else { return [] }
    let found = entries.compactMap { entry -> (rank: Int, entry: Entry)? in
      Self.rank(letters, entry).map { ($0, entry) }
    }
    return
      found
      .sorted {
        ($0.rank, $0.entry.name.count, $0.entry.path) < (
          $1.rank, $1.entry.name.count, $1.entry.path
        )
      }
      .prefix(limit).map(\.entry.path)
  }

  private static func rank(_ letters: [UInt8], _ entry: Entry) -> Int? {
    if entry.name.starts(with: letters) { return 0 }
    if contains(entry.name, letters) { return 1 }
    if contains(entry.whole, letters) { return 2 }
    var next = letters.startIndex
    for byte in entry.name where next < letters.endIndex && byte == letters[next] { next += 1 }
    return next == letters.endIndex && letters.count > 2 ? 3 : nil
  }

  private static func contains(_ text: [UInt8], _ letters: [UInt8]) -> Bool {
    guard letters.count <= text.count else { return false }
    return text.withUnsafeBufferPointer { text in
      letters.withUnsafeBufferPointer { letters in
        for start in 0...(text.count - letters.count) where text[start] == letters[0] {
          var length = 1
          while length < letters.count, text[start + length] == letters[length] { length += 1 }
          if length == letters.count { return true }
        }
        return false
      }
    }
  }
}

struct NodFilesClient: Sendable {
  var list: @Sendable (_ directory: String) async -> [String]
}

extension NodFilesClient: DependencyKey {
  static let limit = 60_000

  static let liveValue = NodFilesClient { directory in
    let arguments = ["ls-files", "--cached", "--others", "--exclude-standard", "-z"]
    if let names = try? await LocalGit.run(arguments, in: directory) {
      return names.split(separator: "\0").prefix(limit).map(String.init)
    }
    return await Task.detached { walk(directory) }.value
  }

  static let testValue = NodFilesClient { _ in [] }

  /// A folder without git: hidden files and what packages keep inside are left out.
  private static func walk(_ directory: String) -> [String] {
    let root = URL(fileURLWithPath: directory).standardizedFileURL
    guard
      let found = FileManager.default.enumerator(
        at: root, includingPropertiesForKeys: [.isRegularFileKey],
        options: [.skipsHiddenFiles, .skipsPackageDescendants])
    else { return [] }
    var paths: [String] = []
    var seen = 0
    while let url = found.nextObject() as? URL, seen < limit {
      seen += 1
      guard (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else {
        continue
      }
      paths.append(String(url.standardizedFileURL.path.dropFirst(root.path.count + 1)))
    }
    return paths
  }
}

extension DependencyValues {
  var nodFiles: NodFilesClient {
    get { self[NodFilesClient.self] }
    set { self[NodFilesClient.self] = newValue }
  }
}
