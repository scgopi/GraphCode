import ComposableArchitecture
import Foundation
import IdentifiedCollections
import Testing

@testable import GraphcodeKit
@testable import graphcode

/// ⌘K finds loops and Quick Chats by what was said in them, and keeps the index to the list of
/// loops.
@MainActor
@Suite(.serialized)
struct ChatSearchTests {
  private let garden = LoopNode(title: "Garden", state: .running)
  private let chat = QuickChat(title: "Evening")
  private let path = "/tmp/chat-search"

  private var state: AppFeature.State {
    var state = AppFeature.State()
    state.projects.append(
      ProjectFeature.State(
        graph: LoopGraph(
          project: ProjectRef(path: path, name: "plants"),
          nodes: IdentifiedArrayOf<LoopNode>(uniqueElements: [garden]))))
    state.quickChats = [chat]
    state.isJumpPresented = true
    return state
  }

  private func found(_ id: UUID, _ text: String) -> ChatFound {
    ChatFound(id: id, said: .init(place: .person, text: text))
  }

  private func titles(_ state: AppFeature.State) -> [String] {
    state.jumpRows.compactMap { row in
      switch row {
      case .loop(let loop): loop.title
      case .chat(let chat): chat.title
      default: nil
      }
    }
  }

  @Test
  func aLoopAndAChatAreFoundByWhatWasSaid() {
    var state = state
    state.jumpQuery = "roses"
    #expect(titles(state).isEmpty)
    state.jumpChats = ChatAnswer(
      typed: "roses",
      found: [found(chat.id, "cut the roses"), found(garden.id, "water the roses")])
    #expect(titles(state) == ["Garden", "Evening"])
    #expect(state.jumpRows.map(\.group) == [.loops, .chats])
  }

  @Test
  func aChatIsFoundByItsNameAndOpens() async {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    var state = state
    state.jumpChats = ChatAnswer(typed: "even")
    state.jumpQuery = "even"
    #expect(titles(state) == ["Evening"])
    let store = TestStore(initialState: state) {
      AppFeature()
    } withDependencies: {
      $0.terminalLayoutStore = TerminalLayoutStore(baseDirectory: folder)
      $0.orchestratorClient.send = { _ in }
      $0.quickChatStore = QuickChatStore(baseDirectory: folder)
      $0.date = .constant(Date(timeIntervalSince1970: 0))
    }
    store.exhaustivity = .off
    await store.send(.jumpChatSelected(chat.id)) { $0.isJumpPresented = false }
    await store.receive(\.quickChatTapped)
    #expect(store.state.openLoop?.node.id == chat.id)
  }

  @Test
  func anAnswerToEarlierLettersShowsOnlyWhatStillFits() {
    var state = state
    state.jumpChats = ChatAnswer(
      typed: "ro", found: [found(garden.id, "water the roses"), found(chat.id, "the road")])
    state.jumpQuery = "ros"
    #expect(titles(state) == ["Garden"])
  }

  @Test
  func aLateAnswerIsDropped() async {
    var state = state
    state.jumpQuery = "tulips"
    let store = TestStore(initialState: state) { AppFeature() }
    await store.send(
      .jumpChatsFound(ChatAnswer(typed: "roses", found: [found(garden.id, "roses")])))
  }

  @Test
  func aDeletedLoopIsNotFoundEvenIfTheIndexStillHasIt() {
    var state = state
    state.jumpQuery = "roses"
    state.jumpChats = ChatAnswer(typed: "roses", found: [found(UUID(), "roses")])
    #expect(state.jumpRows.isEmpty)
  }

  @Test
  func theIndexHearsWhichProjectsAreHere() {
    var state = state
    #expect(state.searchedLoops.all.map(\.id) == [garden.id, chat.id])
    #expect(state.searchedLoops.loaded == [path, AppFeature.quickChatsProject])
    #expect(state.searchedLoops.known == nil)
    state.welcome.recentProjects = [ProjectRef(path: "/tmp/closed", name: "closed")]
    #expect(
      state.searchedLoops.known == [path, AppFeature.quickChatsProject, "/tmp/closed"])
  }

  @Test
  func theSwitchDeletesTheIndexAndNothingIsReadOrSearchedAfterwards() async {
    let before = SettingsModel.shared.settings.searchesChats
    SettingsModel.shared.settings.searchesChats = false
    defer { SettingsModel.shared.settings.searchesChats = before }
    let calls = LockIsolated<[String]>([])
    var state = state
    state.jumpChats = ChatAnswer(typed: "roses", found: [found(garden.id, "water the roses")])
    let store = TestStore(initialState: state) {
      AppFeature()
    } withDependencies: {
      $0.chatSearch = ChatSearch(
        update: { _ in calls.withValue { $0.append("read") } },
        find: { _ in
          calls.withValue { $0.append("searched") }
          return []
        },
        deleteAll: { calls.withValue { $0.append("deleted") } })
    }
    store.exhaustivity = .off
    await store.send(.chatSearchDue)
    await store.finish()
    #expect(store.state.jumpChats == ChatAnswer())
    await store.send(.jumpQueryChanged("roses"))
    await store.finish()
    #expect(calls.value == ["deleted"])
  }

  private func withSwitch<Value>(_ isOn: Bool, _ run: () async throws -> Value) async rethrows
    -> Value
  {
    let before = SettingsModel.shared.settings.searchesChats
    SettingsModel.shared.settings.searchesChats = isOn
    defer {
      SettingsModel.shared.chatSearchTurnedOff = {}
      SettingsModel.shared.settings.searchesChats = before
    }
    return try await run()
  }

  private func store(_ search: ChatSearch) -> StoreOf<AppFeature> {
    Store(initialState: state) {
      AppFeature()
    } withDependencies: {
      $0.chatSearch = search
    }
  }

  private func wait(_ isDone: () -> Bool) async throws {
    for _ in 0..<1000 where !isDone() { try await Task.sleep(for: .milliseconds(10)) }
    try #require(isDone())
  }

  private func makeFolder() throws -> URL {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    return folder
  }

  private func isThere(_ folder: URL) -> Bool {
    ["", "-wal", "-shm"].contains {
      FileManager.default.fileExists(atPath: SearchIndex.url(in: folder).path + $0)
    }
  }

  @Test
  func theSwitchWorksWithoutAWindow() async throws {
    try await withSwitch(true) {
      let deleted = LockIsolated(0)
      AppFeature.followChatSearchSwitch(
        store(
          ChatSearch(
            update: { _ in }, find: { _ in [] }, deleteAll: { deleted.withValue { $0 += 1 } })))
      try await Task.sleep(for: .milliseconds(50))
      #expect(deleted.value == 0)
      SettingsModel.shared.settings.searchesChats = false
      try await wait { deleted.value == 1 }
    }
  }

  @Test
  func whoQuitsRightAfterSwitchingOffHasNoIndexAfterTheNextStart() async throws {
    let folder = try makeFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    _ = try SearchIndex(in: folder)
    #expect(isThere(folder))
    try await withSwitch(false) {
      AppFeature.followChatSearchSwitch(store(.live(folder: folder)))
      try await wait { !isThere(folder) }
    }
  }

  @Test
  func switchedOffDuringTheFirstReadingNothingStays() async throws {
    let folder = try makeFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let words = String(repeating: "water the roses beside the old shed\n", count: 6000)
    let files = try (0..<200).map { index in
      let url = folder.appending(path: "\(index).log")
      try Data(words.utf8).write(to: url)
      return ChatFile(kind: .memory, url: url)
    }
    let live = ChatSearch.live(folder: folder) { [id = garden.id, path] _ in
      [ChatList.Loop(id: id, project: path, files: files)]
    }
    let hasEnded = LockIsolated(false)
    let search = ChatSearch(
      update: {
        await live.update($0)
        hasEnded.setValue(true)
      }, find: live.find, deleteAll: live.deleteAll)
    try await withSwitch(true) {
      let store = store(search)
      AppFeature.followChatSearchSwitch(store)
      store.send(.chatSearchDue)
      try await wait { isThere(folder) }
      #expect(!hasEnded.value)
      SettingsModel.shared.settings.searchesChats = false
      try await wait { hasEnded.value && !isThere(folder) }
      try await Task.sleep(for: .milliseconds(200))
      #expect(!isThere(folder))
    }
  }

  @Test
  func switchingOffInOneWorkspaceLeavesTheOther() async throws {
    let folder = try makeFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let other = folder.appending(path: "garden")
    _ = try SearchIndex(in: folder)
    _ = try SearchIndex(in: other)
    await ChatSearch.live(folder: folder).deleteAll()
    #expect(!isThere(folder))
    #expect(isThere(other))
  }

  /// Neither has a folder, so both stop there, and nothing of this Mac is moved.
  @Test(arguments: ["delete", "rename"])
  func aWorkspaceThatGoesTakesItsIndexWithIt(_ change: String) throws {
    let slug = "test-\(UUID().uuidString.lowercased())"
    let workspace = Workspace(
      slug: slug, url: FileManager.default.temporaryDirectory.appending(path: slug))
    let folder = ChatSearch.folder(of: workspace)
    defer { try? FileManager.default.removeItem(at: folder) }
    _ = try SearchIndex(in: folder)
    #expect(isThere(folder))
    #expect(throws: (any Error).self) {
      if change == "delete" {
        try WorkspaceClient.liveValue.delete(workspace)
      } else {
        _ = try WorkspaceClient.liveValue.rename(workspace, slug + "-new")
      }
    }
    #expect(!FileManager.default.fileExists(atPath: folder.path))
  }

  @Test
  func theSwitchNamesNodOnlyWhileItIsOn() {
    let off = SearchInChatsSection.words(isNodOn: false)
    #expect(!off.contains("Nod"))
    #expect(off.contains("in them, with Claude Code. The words"))
    #expect(SearchInChatsSection.words(isNodOn: true).contains("with Nod and Claude Code. The"))
  }

  @Test
  func nodStaysTheDefaultAgentThroughAStartAndTheNextChange() throws {
    let folder = try makeFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let file = folder.appending(path: "settings.json")
    try Data(#"{"defaultBackend": "nod", "searchesChats": true}"#.utf8).write(to: file)
    NodAvailabilityTests.letTasksDecide
    let isKnown = LockIsolated(false)
    let isNodOn: @Sendable () -> Bool = { isKnown.value }
    NodRuntimeLocator.$switchHere.withValue(isNodOn) {
      var model: SettingsModel?
      func read() -> SettingsModel {
        let read = SettingsModel(file: file)
        model = read
        return read
      }
      AppFeature.start(
        store(.testValue), settings: read(), makingNodKnown: { isKnown.setValue(true) })
      #expect(model?.settings.defaultBackend == .nod)
      model?.settings.searchesChats = false
      #expect(GraphcodeSettingsStore.loadOwn(from: file).defaultBackend == .nod)
      #expect(!GraphcodeSettingsStore.loadOwn(from: file).searchesChats)
    }
  }

  @Test
  func loopsOnOtherMachinesHaveNoFilesHere() {
    let loops = ChatSearch.files(of: [
      .init(id: UUID(), project: "ssh://me@garden.test/plants", backend: .nod)
    ])
    #expect(loops.map(\.files) == [[]])
  }
}
