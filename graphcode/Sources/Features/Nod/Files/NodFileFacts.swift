import Foundation
import GraphcodeKit

/// One file a turn changed.
struct NodFileChange: Equatable, Sendable, Identifiable {
  var path: String
  var added: Int
  var removed: Int
  var isNew: Bool

  var id: String { path }
  var name: String { (path as NSString).lastPathComponent }
}

/// A file a reply names, as it was found on disk.
struct NodFoundFile: Equatable, Sendable {
  enum Kind: Equatable, Sendable { case code, document, image, folder }
  enum Place: Equatable, Sendable { case project, outside, missing }

  var path: String
  /// Its name, with the folder in front when two files share that name.
  var shown: String
  var kind: Kind
  var place: Place
  var lines: ClosedRange<Int>?
  var section: String?
  var change: NodFileChange?

  var url: URL { URL(fileURLWithPath: path, isDirectory: kind == .folder) }
  var name: String { (path as NSString).lastPathComponent }

  /// What a chip carries, and what a click gives back.
  var address: String {
    var address = url.absoluteString
    if let lines {
      address += "#L\(lines.lowerBound)"
      if lines.count > 1 { address += "-L\(lines.upperBound)" }
    } else if let section = section?.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed) {
      address += "#" + section
    }
    return address
  }

  /// The words beside the name. Never only a colour.
  func note(project: String) -> String? {
    switch place {
    case .missing: return "not found"
    case .outside: return "outside \(project)"
    case .project:
      if let section { return section }
      guard let change, lines == nil else { return nil }
      return change.isNew ? "new" : "edited"
    }
  }
}

/// What is known about the folder a chat works in, for the files its answers name.
struct NodFileFacts: Equatable, Sendable {
  /// The machine the files are on, when it is not this Mac. None of them is looked for here.
  var host: String?
  var directory: String?
  var index: NodFileIndex?
  var changes: [NodFileChange] = []
  /// The number of each page in the answer's list of sources, by address.
  var sources: [String: Int] = [:]
  /// `Merged` or `Open`, by the pull request's address.
  var pullRequests: [String: String] = [:]

  var project: String { directory.map { ($0 as NSString).lastPathComponent } ?? "the project" }

  /// The file or folder that inline code names, or `nil` when it is only code.
  func find(code text: String) -> NodFoundFile? {
    if let reference = NodFileReference(text) { return find(reference) }
    guard text.contains("/"), text.count < 300,
      !text.contains(where: { " \n\t*?<>|\"'`=(){}[];,$:\\".contains($0) })
    else { return nil }
    let bare = text.hasSuffix("/") ? String(text.dropLast()) : text
    guard let path = inProject(bare), !path.isEmpty, index?.folders.contains(path) == true,
      let directory, leadsOutside(path) == nil
    else { return nil }
    return NodFoundFile(
      path: directory + "/" + path, shown: path, kind: .folder, place: .project)
  }

  func find(_ reference: NodFileReference) -> NodFoundFile? {
    guard host == nil, let directory else { return nil }
    guard let path = inProject(reference.path) else {
      // Nothing outside the folder is touched before the person says so, not even to see
      // whether it is there.
      let full = (reference.path as NSString).expandingTildeInPath
      return found(reference, path: full, shown: reference.path, place: .outside)
    }
    if let real = leadsOutside(path) {
      return found(reference, path: real, shown: reference.path, place: .outside)
    }
    var isFolder: ObjCBool = false
    let full = directory + "/" + path
    if FileManager.default.fileExists(atPath: full, isDirectory: &isFolder) {
      var file = found(reference, path: full, shown: shown(path), place: .project)
      if isFolder.boolValue {
        file.kind = .folder
        file.shown = path
      }
      return file
    }
    let name = (path as NSString).lastPathComponent
    let matches = (index?.names[name] ?? []).filter { $0 == path || $0.hasSuffix("/" + path) }
    if let match = matches.min(by: { ($0.count, $0) < ($1.count, $1) }) {
      if let real = leadsOutside(match) {
        return found(reference, path: real, shown: reference.path, place: .outside)
      }
      return found(
        reference, path: directory + "/" + match, shown: shown(match), place: .project)
    }
    // A name alone may be a file that is still to be made. One with a line was read.
    guard reference.lines != nil else { return nil }
    return found(reference, path: full, shown: name, place: .missing)
  }

  /// Where a path in the project really is, when a symbolic link on the way takes it out of
  /// the project.
  private func leadsOutside(_ path: String) -> String? {
    guard let directory, let root = Self.real(directory) else { return nil }
    var place = directory + "/" + path
    var rest: [String] = []
    // A file that is not there has no real place: the nearest folder that is there decides,
    // and a link to nothing counts as where it points. Links can also point at each other.
    for _ in 0..<64 {
      if let base = Self.real(place) {
        let real = ([base] + rest).joined(separator: "/")
        return real == root || real.hasPrefix(root + "/") ? nil : real
      }
      let folder = (place as NSString).deletingLastPathComponent
      if let target = try? FileManager.default.destinationOfSymbolicLink(atPath: place) {
        place = target.hasPrefix("/") ? target : folder + "/" + target
      } else {
        rest.insert((place as NSString).lastPathComponent, at: 0)
        place = folder
      }
    }
    return place
  }

  private static func real(_ path: String) -> String? {
    guard let resolved = realpath(path, nil) else { return nil }
    defer { free(resolved) }
    return String(cString: resolved)
  }

  /// `path` from the project's folder, or `nil` when it lies outside.
  func inProject(_ path: String) -> String? {
    guard let directory else { return nil }
    var path = (path as NSString).expandingTildeInPath
    if path.hasPrefix("/") {
      path = (path as NSString).standardizingPath
      let root = (directory as NSString).standardizingPath
      if path == root { return "" }
      guard path.hasPrefix(root + "/") else { return nil }
      return String(path.dropFirst(root.count + 1))
    }
    while path.hasPrefix("./") { path = String(path.dropFirst(2)) }
    let parts = path.split(separator: "/")
    var depth = 0
    for part in parts {
      depth += part == ".." ? -1 : 1
      if depth < 0 { return nil }
    }
    return path
  }

  /// The folder is added only when two files share a name.
  func shown(_ path: String) -> String {
    let name = (path as NSString).lastPathComponent
    guard (index?.names[name]?.count ?? 0) > 1 else { return name }
    let folder = ((path as NSString).deletingLastPathComponent as NSString).lastPathComponent
    return folder.isEmpty ? name : folder + "/" + name
  }

  private func found(
    _ reference: NodFileReference, path: String, shown: String, place: NodFoundFile.Place
  ) -> NodFoundFile {
    NodFoundFile(
      path: path, shown: shown,
      kind: reference.isImage ? .image : reference.isMarkdown ? .document : .code, place: place,
      lines: reference.lines, section: reference.section,
      change: place == .project
        ? inProject(path).flatMap { path in changes.first { $0.path == path } } : nil)
  }

  /// What the turn's edits came to, one entry for each file, in the order they were made.
  /// An edit that was turned down changed nothing.
  func changes(in turn: NodTranscript.Turn) -> [NodFileChange] {
    var found: [NodFileChange] = []
    for case .hunk(let card) in turn.items where card.decision != .reject {
      let staged = card.staged
      let path = inProject(staged.file) ?? staged.file
      let isNew = staged.header.hasPrefix("@@ -0,0 ")
      if let index = found.firstIndex(where: { $0.path == path }) {
        found[index].added += staged.added
        found[index].removed += staged.removed
        found[index].isNew = found[index].isNew || isNew
      } else {
        found.append(
          NodFileChange(path: path, added: staged.added, removed: staged.removed, isNew: isNew))
      }
    }
    return found
  }
}

/// A Markdown file worth a card of its own: its title and what it covers.
struct NodDocument: Equatable, Sendable {
  var path: String
  var title: String
  var headings: [String]

  init(path: String, title: String, headings: [String]) {
    self.path = path
    self.title = title
    self.headings = headings
  }

  init?(path: String, limit: Int = 400_000) {
    guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
    defer { try? handle.close() }
    guard let data = try? handle.read(upToCount: limit), !data.isEmpty else { return nil }
    let headings = Self.headings(in: String(decoding: data, as: UTF8.self))
    self.init(
      path: path, title: headings.first?.text ?? (path as NSString).lastPathComponent,
      headings: headings.dropFirst().filter { $0.level <= 2 }.map(\.text))
  }

  static func headings(in text: String) -> [(level: Int, text: String)] {
    var fence: Substring?
    return text.split(separator: "\n", omittingEmptySubsequences: true).compactMap { line in
      let bare = line.drop { $0 == " " }
      if bare.hasPrefix("```") || bare.hasPrefix("~~~") {
        let mark = bare.prefix(3)
        if fence == nil { fence = mark } else if fence == mark { fence = nil }
        return nil
      }
      let level = line.prefix { $0 == "#" }.count
      guard fence == nil, (1...6).contains(level), line.dropFirst(level).first == " " else {
        return nil
      }
      let words = line.dropFirst(level).trimmingCharacters(in: CharacterSet(charactersIn: " #\r"))
      return words.isEmpty ? nil : (level, words.replacingOccurrences(of: "`", with: ""))
    }
  }

  /// The name a link uses for a heading: `#what-ships-inside`.
  static func anchor(_ heading: String) -> String {
    String(
      heading.lowercased().compactMap { character -> Character? in
        if character.isLetter || character.isNumber || character == "_" || character == "-" {
          return character
        }
        return character == " " ? "-" : nil
      })
  }
}
