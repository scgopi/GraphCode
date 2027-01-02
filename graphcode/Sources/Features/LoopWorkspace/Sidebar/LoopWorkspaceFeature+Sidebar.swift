import ComposableArchitecture
import Foundation
import GraphcodeKit
import MailroomKit

/// What the sidebar remembers. `seenMailroomPostID` beside it is the newest message of the last
/// visit; these are the ones opened since, one by one.
struct SidebarState: Equatable {
  var filter = SidebarStore.loadFilter()
  var areLoopsFolded = SidebarStore.loadLoopsFolded()
  var opened: Set<Int> = []
  /// The message that is unfolded in the list.
  var openMessage: Int?
  /// Goes up when the list should show `openMessage`, wherever it is.
  var jumps = 0
  var note = SidebarNote()
  var search = SidebarSearchState()

  init() {}

  /// What belongs to the project rather than to this Mac.
  mutating func load(projectPath: String) {
    opened = SidebarStore.loadOpened(projectPath)
    note = SidebarStore.loadNote(projectPath)
  }

  func isNew(_ message: SidebarMessage, seen: Int?) -> Bool {
    !message.isReceipt && !message.isOwn && message.id > (seen ?? 0)
      && !opened.contains(message.id)
  }
}

@CasePathable
enum SidebarAction: Equatable {
  case filterChosen(SidebarMailFilter)
  case loopsFoldToggled
  case messageTapped(Int)
  /// From quick search: the sidebar comes on screen with this message open.
  case messageShown(Int)
  case allMarkedRead
  case search(SidebarSearchAction)
  case loopShownInGraph(UUID)
  case noteOpened
  case noteClosed
  case noteChanged(String)
  case noteTopicChanged(String)
  case notePosted
  /// Esc in a field of the sidebar: the keyboard goes back to the terminal or the chat.
  case keyboardLeft
}

/// By project, in the same place as `mailroomSeenPostID`.
enum SidebarStore {
  private static var defaults: UserDefaults { .standard }

  static let filterKey = "sidebarMailFilter"
  static let loopsFoldedKey = "sidebarLoopsFolded"
  static func openedKey(_ path: String) -> String { "mailroomOpenedPostIDs." + path }
  static func noteKey(_ path: String) -> String { "sidebarNoteDraft." + path }

  static func loadFilter() -> SidebarMailFilter {
    defaults.string(forKey: filterKey).flatMap(SidebarMailFilter.init) ?? .all
  }

  static func save(_ filter: SidebarMailFilter) {
    defaults.set(filter.rawValue, forKey: filterKey)
  }

  static func loadLoopsFolded() -> Bool { defaults.bool(forKey: loopsFoldedKey) }

  static func saveLoopsFolded(_ folded: Bool) { defaults.set(folded, forKey: loopsFoldedKey) }

  static func loadOpened(_ path: String) -> Set<Int> {
    Set(defaults.array(forKey: openedKey(path)) as? [Int] ?? [])
  }

  static func save(opened: Set<Int>, _ path: String) {
    guard !opened.isEmpty else { return defaults.removeObject(forKey: openedKey(path)) }
    defaults.set(opened.sorted(), forKey: openedKey(path))
  }

  /// The newest message counts as seen, and with it every one before it.
  static func markRead(_ posts: [MailroomPost], seen: Int?, projectPath: String) -> Int? {
    save(opened: [], projectPath)
    guard let newest = posts.filter(\.wasWritten).map(\.id).max(), newest > (seen ?? 0)
    else { return seen }
    LoopWorkspaceRail.saveSeenMailroomPost(newest, forProjectPath: projectPath)
    return newest
  }

  static func loadNote(_ path: String) -> SidebarNote {
    defaults.data(forKey: noteKey(path))
      .flatMap { try? JSONDecoder().decode(SidebarNote.self, from: $0) } ?? SidebarNote()
  }

  static func save(_ note: SidebarNote, _ path: String) {
    guard !note.text.isEmpty || !note.topic.isEmpty else {
      return defaults.removeObject(forKey: noteKey(path))
    }
    defaults.set(try? JSONEncoder().encode(note), forKey: noteKey(path))
  }
}

extension LoopWorkspaceFeature.State {
  /// Every message on the board counts as seen, as long as the sidebar showed them.
  mutating func leaveMail() {
    guard showsLoopPanel else { return }
    markMailRead()
  }

  mutating func markMailRead() {
    seenMailroomPostID = SidebarStore.markRead(
      graph.mailroom, seen: seenMailroomPostID, projectPath: projectPath)
    sidebar.opened = []
  }

  mutating func noteAnswered(_ text: String, arrived: Bool) {
    sidebar.note.isPosting = false
    sidebar.note.hasFailed = !arrived
    guard arrived, sidebar.note.trimmed == text else { return }
    let wasOpen = sidebar.note.isOpen
    sidebar.note = SidebarNote()
    if wasOpen { leaveSidebarKeyboard() }
  }

  /// To the terminal, or to the message box of the chat.
  mutating func leaveSidebarKeyboard() {
    isSideFocused = false
    chatFocusRequests += 1
  }

  mutating func openMessage(_ id: Int) {
    sidebar.openMessage = id
    guard id > (seenMailroomPostID ?? 0) else { return }
    let kept = Set(graph.mailroom.map(\.id))
    sidebar.opened = sidebar.opened.filter { kept.contains($0) }.union([id])
    SidebarStore.save(opened: sidebar.opened, projectPath)
  }
}

extension LoopWorkspaceFeature {
  func sidebar(_ state: inout State, _ action: SidebarAction) -> Effect<Action> {
    switch action {
    case .filterChosen(let filter):
      state.sidebar.filter = filter
      SidebarStore.save(filter)
      if let choice = state.sidebar.search.choice, !state.sidebarFound.hits.contains(choice) {
        state.sidebar.search.choice = state.sidebarFound.hits.first
      }

    case .loopsFoldToggled:
      state.sidebar.areLoopsFolded.toggle()
      SidebarStore.saveLoopsFolded(state.sidebar.areLoopsFolded)

    case .messageTapped(let id):
      if state.sidebar.openMessage == id {
        state.sidebar.openMessage = nil
      } else {
        state.openMessage(id)
      }

    case .messageShown(let id):
      return show(id, &state)

    case .allMarkedRead:
      state.markMailRead()

    case .search(let action):
      return sidebarSearch(&state, action)

    case .noteOpened, .noteClosed, .noteChanged, .noteTopicChanged, .notePosted:
      return note(&state, action)

    case .keyboardLeft:
      state.leaveSidebarKeyboard()

    case .loopShownInGraph:
      // `AppFeature` changes what the window shows.
      break
    }
    return .none
  }

  private func show(_ id: Int, _ state: inout State) -> Effect<Action> {
    state.openMessage(id)
    state.sidebar.search = SidebarSearchState()
    state.sidebar.jumps += 1
    let messages = SidebarMessage.all(in: state.graph)
    if let message = messages.first(where: { $0.id == id }),
      !message.passes(state.sidebar.filter, loop: state.node.id)
    {
      state.sidebar.filter = .all
    }
    return showPanel(&state)
  }

  /// Unlike ⌥G it never hides the sidebar.
  func showPanel(_ state: inout State) -> Effect<Action> {
    guard !state.showsLoopPanel else { return .none }
    if state.hasSidePanel { return .send(.side(.opened(.loop))) }
    return .send(.railToggled)
  }

  private func note(_ state: inout State, _ action: SidebarAction) -> Effect<Action> {
    switch action {
    case .noteOpened:
      state.sidebar.note.isOpen = true

    case .noteClosed:
      state.sidebar.note.isOpen = false
      state.sidebar.note.hasFailed = false
      state.leaveSidebarKeyboard()

    case .noteChanged(let text):
      state.sidebar.note.text = text
      state.sidebar.note.hasFailed = false
      SidebarStore.save(state.sidebar.note, state.projectPath)

    case .noteTopicChanged(let topic):
      state.sidebar.note.topic = SidebarNote.fitting(topic: topic)
      SidebarStore.save(state.sidebar.note, state.projectPath)

    case .notePosted:
      let note = state.sidebar.note
      guard note.canPost else { return .none }
      state.sidebar.note.isPosting = true
      state.sidebar.note.hasFailed = false
      return .send(.mailroomPostSubmitted(text: note.trimmed, topic: note.postedTopic))

    default:
      break
    }
    return .none
  }
}
