import ComposableArchitecture
import Foundation
import Testing

@testable import GraphcodeKit
@testable import graphcode

/// Where the search in chats, the left sidebar and the New loop page meet.
@MainActor
@Suite(.serialized)
struct JoinedSearchTests {
  typealias Bench = LeftSidebarBench
  private let path = "/tmp/left/graphcode"

  private let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)

  private func makeStore(_ state: AppFeature.State) -> TestStoreOf<AppFeature> {
    let store = TestStore(initialState: state) {
      AppFeature()
    } withDependencies: { [folder] in
      $0.terminalLayoutStore = TerminalLayoutStore(baseDirectory: folder)
      $0.loopHistoryStore = LoopHistoryStore(baseDirectory: folder)
      $0.quickChatStore = QuickChatStore(baseDirectory: folder)
      $0.nodClient = NodClient(events: { _ in AsyncStream { $0.finish() } }, send: { _, _ in })
      $0.gitClient.listWorktrees = { _ in [] }
      $0.templateLibrary.load = { _ in [] }
      $0.templateLibrary.watch = { _ in AsyncStream { $0.finish() } }
      $0.orchestratorClient.send = { _ in }
      $0.continuousClock = ImmediateClock()
      $0.date = .constant(Bench.now)
    }
    store.exhaustivity = .off
    return store
  }

  private func withChats(_ tab: SidebarTab) -> (state: AppFeature.State, old: QuickChat) {
    var state = Bench.state()
    let old = QuickChat(
      title: "Sidebar plans of autumn", createdAt: Bench.now.addingTimeInterval(-40 * 86_400))
    var used = QuickChat(
      title: "Sidebar, started long ago", createdAt: Bench.now.addingTimeInterval(-90 * 86_400))
    used.lastUsedAt = Bench.now.addingTimeInterval(-60)
    state.quickChats = [old, used]
    state.sidebar.tab = tab
    return (state, old)
  }

  @Test func aChatOlderThanSevenDaysIsFoundAndOpens() async throws {
    defer { try? FileManager.default.removeItem(at: folder) }
    let (state, old) = withChats(.code)
    let store = makeStore(state)
    await store.send(.jumpPaletteRequested)
    await store.send(.jumpQueryChanged("plans autumn"))
    await store.skipReceivedActions(strict: false)
    let found = store.state.jumpRows.compactMap { row -> UUID? in
      if case .chat(let chat) = row { chat.id } else { nil }
    }
    #expect(found == [old.id])
    #expect(store.state.openLoop == nil, "typing opens nothing")
    await store.send(.jumpChatSelected(old.id))
    await store.skipReceivedActions(strict: false)
    #expect(store.state.openLoop?.node.id == old.id)
    #expect(store.state.sidebarTab == .chats)
    await store.skipInFlightEffects(strict: false)
  }

  @Test(arguments: [SidebarTab.chats, .code])
  func theGroupOfTheOpenTabIsFirst(_ tab: SidebarTab) {
    var (state, old) = withChats(tab)
    state.jumpQuery = "sidebar"
    let groups = state.jumpRows.map(\.group)
    #expect(groups.contains(.loops) && groups.contains(.chats))
    #expect(groups.first == (tab == .chats ? .chats : .loops))
    state.jumpQuery = ""
    let chats = state.jumpRows.compactMap { row -> UUID? in
      if case .chat(let chat) = row { chat.id } else { nil }
    }
    #expect(chats.last == old.id, "the last used chat is first, not the newest")
  }

  @Test func aLoopBehindThePageIsOutOfReach() async throws {
    defer { try? FileManager.default.removeItem(at: folder) }
    var state = Bench.state()
    let node = try #require(state.projects[id: path]?.graph.nodes.first)
    state.openLoop = LoopWorkspaceFeature.State(
      node: node, layout: .defaultLayout(forNode: node.id), projectPath: path,
      projectName: "graphcode")
    let store = makeStore(state)
    #expect(store.state.loopInFront?.node.id == node.id)
    await store.send(.projects(.element(id: path, action: .newChildLoopTapped(node.id))))
    await store.skipReceivedActions(strict: false)
    #expect(store.state.newLoopPath == path && store.state.openLoop != nil)
    #expect(store.state.loopInFront == nil, "the menus would act on a loop nobody sees")

    await store.send(.jumpMailShown(projectPath: path, id: 1))
    #expect(store.state.loopInFront?.node.id == node.id, "the message is shown beside its loop")
    await store.skipInFlightEffects(strict: false)
  }

  /// Reading the settings too early replaces an agent that is not known yet, and the next
  /// change writes that down.
  @Test(arguments: [true, false], [CLISessionBackendKind.nod, .codex, .claudeCode])
  func theDefaultAgentIsTheSameAfterAStart(
    _ isNodOn: Bool, _ agent: CLISessionBackendKind
  ) throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let file = folder.appending(path: "settings.json")
    let before = Data(#"{"defaultBackend": "\#(agent.rawValue)", "searchesChats": true}"#.utf8)
    try before.write(to: file)
    NodAvailabilityTests.letTasksDecide
    let isKnown = LockIsolated(false)
    let isNod: @Sendable () -> Bool = { isKnown.value }
    NodRuntimeLocator.$switchHere.withValue(isNod) {
      var model: SettingsModel?
      func read() -> SettingsModel {
        let read = SettingsModel(file: file)
        model = read
        return read
      }
      AppFeature.start(
        Store(initialState: AppFeature.State()) {
          EmptyReducer<AppFeature.State, AppFeature.Action>()
        }, settings: read(), makingNodKnown: { isKnown.setValue(isNodOn) })
      #expect(
        model?.settings.defaultBackend == (agent == .nod && !isNodOn ? .claudeCode : agent))
    }
    #expect(try Data(contentsOf: file) == before, "a start alone writes nothing")
  }
}
