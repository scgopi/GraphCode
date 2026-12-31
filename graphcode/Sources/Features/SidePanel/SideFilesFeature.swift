import ComposableArchitecture
import Foundation

/// The side panel's Files tab: what this chat touched, the whole project, and one file at a
/// time beside the chat.
@Reducer
struct SideFilesFeature {
  /// The file being read.
  struct Page: Equatable {
    var path: String
    var lines: ClosedRange<Int>?
    var section: String?
    var showsSource = false
    /// `nil` while it is read.
    var content: SideFileContent?

    /// The live page a person opened from this file, in place of its text.
    var livePage: UUID?

    var isDocument: Bool { NodFileReference(path: path).isMarkdown }
  }

  @ObservableState
  struct State: Equatable {
    /// The project's files, with every change this chat made.
    var facts = NodFileFacts()
    /// What Nod read, newest first, from the project's folder.
    var read: [String] = []
    var query = ""
    var openFolders: Set<String> = []
    var selected: SideFileRow.ID?
    var page: Page?
    /// Goes up when the search field should have the keyboard.
    var focusRequests = 0

    var rows: [SideFileRow] {
      SideFileRow.rows(facts: facts, read: read, query: query, open: openFolders)
    }
  }

  enum Action: Equatable {
    case queryChanged(String)
    case moved(Int)
    case selected(SideFileRow.ID)
    case folderToggled(String)
    /// Opens the folders above it as well.
    case folderShown(String)
    case searched(String)
    case opened(path: String, lines: ClosedRange<Int>?, section: String?)
    /// The project's files or this chat's changes are newer than what is shown.
    case factsChanged(NodFileFacts, read: [String])
    case loaded(path: String, SideFileContent)
    case sourceShown(Bool)
    case pageOpened
    case pageClosed
    case backTapped
  }

  private enum CancelID { case load }

  @Dependency(\.sideFileClient) var client
  @Dependency(\.uuid) var uuid

  var body: some ReducerOf<Self> {
    Reduce { state, action in
      switch action {
      case .queryChanged(let query):
        guard query != state.query else { return .none }
        state.query = query
        state.selected = state.rows.first?.id
        return .none

      case .moved(let step):
        let rows = state.rows
        guard !rows.isEmpty else { return .none }
        let place = rows.firstIndex { $0.id == state.selected } ?? (step > 0 ? -1 : rows.count)
        state.selected = rows[min(max(place + step, 0), rows.count - 1)].id
        return .none

      case .selected(let id):
        state.selected = id
        return .none

      case .folderToggled(let path):
        state.openFolders.formSymmetricDifference([path])
        return .none

      case .folderShown(let path):
        state.page = nil
        state.query = ""
        state.open(through: path)
        state.selected = SideFileRow.ID(section: .all, path: path)
        return .none

      case .searched(let name):
        state.page = nil
        state.query = name
        state.selected = state.rows.first?.id
        state.focusRequests += 1
        return .none

      case .opened(let path, let lines, let section):
        state.page = Page(path: path, lines: lines, section: section)
        return load(path)

      case .factsChanged(let facts, let read):
        if state.openFolders.isEmpty, state.selected == nil,
          let latest = facts.changes.last?.path
        {
          state.open(through: (latest as NSString).deletingLastPathComponent)
        }
        state.facts = facts
        state.read = read
        if state.selected == nil { state.selected = state.rows.first?.id }
        return state.page.map { load($0.path) } ?? .none

      case .loaded(let path, let content):
        guard state.page?.path == path, state.page?.content != content else { return .none }
        state.page?.content = content
        return .none

      case .sourceShown(let shows):
        state.page?.showsSource = shows
        return .none

      case .pageOpened:
        guard let page = state.page, page.livePage == nil, SideFilePage.isPage(page.path) else {
          return .none
        }
        state.page?.livePage = uuid()
        return .none

      case .pageClosed:
        state.page?.livePage = nil
        return .none

      case .backTapped:
        state.page = nil
        state.focusRequests += 1
        return .none
      }
    }
  }

  private func load(_ path: String) -> Effect<Action> {
    .run { send in await send(.loaded(path: path, await client.read(path))) }
      .cancellable(id: CancelID.load, cancelInFlight: true)
  }
}

extension SideFilesFeature.State {
  mutating func open(through folder: String) {
    var folder = folder
    while !folder.isEmpty, folder != "/" {
      openFolders.insert(folder)
      folder = (folder as NSString).deletingLastPathComponent
    }
  }
}

enum SideFileContent: Equatable, Sendable {
  case text(String)
  case picture
  /// Not text, or too long to read here.
  case other(String)
}

struct SideFileClient: Sendable {
  var read: @Sendable (String) async -> SideFileContent

  static let mostBytes = 2_000_000

  static func content(of path: String) -> SideFileContent {
    if NodFileReference(path: path).isImage { return .picture }
    guard let handle = FileHandle(forReadingAtPath: path) else {
      return .other("This file is not there any more.")
    }
    defer { try? handle.close() }
    guard let data = try? handle.read(upToCount: mostBytes + 1) else {
      return .other("This file could not be read.")
    }
    guard data.count <= mostBytes else {
      return .other("This file is too long to read here.")
    }
    guard !data.prefix(8_000).contains(0), let text = String(data: data, encoding: .utf8) else {
      return .other("This file is not text.")
    }
    return .text(text)
  }
}

extension SideFileClient: DependencyKey {
  static let liveValue = SideFileClient { path in
    await Task.detached { SideFileClient.content(of: path) }.value
  }
  static let testValue = SideFileClient { _ in .other("") }
}

extension DependencyValues {
  var sideFileClient: SideFileClient {
    get { self[SideFileClient.self] }
    set { self[SideFileClient.self] = newValue }
  }
}

/// One line of the Files tab.
struct SideFileRow: Equatable, Identifiable {
  enum Section: Hashable, Sendable { case chat, all, found }

  struct ID: Hashable, Sendable {
    var section: Section
    var path: String
  }

  var id: ID
  var depth = 0
  var isFolder = false
  var isOpen = false
  var change: NodFileChange?
  /// Beside the name: its folder, and "read" or "edited".
  var note: String?

  var path: String { id.path }
  var name: String { (path as NSString).lastPathComponent }

  static let mostFound = 200
  static let mostRead = 6

  static func rows(facts: NodFileFacts, read: [String], query: String, open: Set<String>)
    -> [SideFileRow]
  {
    let query = query.trimmingCharacters(in: .whitespaces)
    guard query.isEmpty else {
      return (facts.index?.matching(query, limit: mostFound) ?? []).map { path in
        SideFileRow(
          id: ID(section: .found, path: path),
          change: facts.changes.first { $0.path == path }, note: folder(path))
      }
    }
    let changed = Set(facts.changes.map(\.path))
    let edited = facts.changes.reversed().map {
      SideFileRow(id: ID(section: .chat, path: $0.path), change: $0, note: folder($0.path))
    }
    let seen = read.filter { !changed.contains($0) }.prefix(mostRead).map {
      SideFileRow(
        id: ID(section: .chat, path: $0),
        note: [folder($0), "read"].compactMap(\.self).joined(separator: ", "))
    }
    return edited + seen + tree("", 0, facts.index, open, changed)
  }

  private static func tree(
    _ folder: String, _ depth: Int, _ index: NodFileIndex?, _ open: Set<String>,
    _ changed: Set<String>
  ) -> [SideFileRow] {
    guard let held = index?.children[folder] else { return [] }
    let order = { (left: String, right: String) in
      left.localizedStandardCompare(right) == .orderedAscending
    }
    let folders = held.folders.sorted(by: order).flatMap { path in
      let isOpen = open.contains(path)
      return [
        SideFileRow(
          id: ID(section: .all, path: path), depth: depth, isFolder: true, isOpen: isOpen)
      ] + (isOpen ? tree(path, depth + 1, index, open, changed) : [])
    }
    return folders
      + held.files.sorted(by: order).map { path in
        SideFileRow(
          id: ID(section: .all, path: path), depth: depth,
          note: changed.contains(path) ? "edited" : nil)
      }
  }

  private static func folder(_ path: String) -> String? {
    let parts = ((path as NSString).deletingLastPathComponent as NSString).pathComponents
    return parts.isEmpty ? nil : parts.suffix(2).joined(separator: "/")
  }
}

extension NodFileFacts {
  /// The project's files Nod read in these turns, newest first.
  func read(in turns: [NodTranscript.Turn]) -> [String] {
    var found: [String] = []
    var seen: Set<String> = []
    for turn in turns.reversed() {
      for case .tool(let card) in turn.items.reversed()
      where NodToolVerb(card.call) == .read {
        let named = NodStepText(card.call).subject
        guard seen.insert(named).inserted, let reference = NodFileReference(named),
          let file = find(reference), file.place == .project, file.kind != .folder,
          let path = inProject(file.path), !found.contains(path)
        else { continue }
        found.append(path)
        if found.count > SideFileRow.mostRead * 3 { return found }
      }
    }
    return found
  }
}
