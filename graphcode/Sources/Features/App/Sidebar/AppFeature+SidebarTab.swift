import ComposableArchitecture
import Foundation
import GraphcodeKit

enum SidebarTab: String, Codable, CaseIterable {
  /// `code` is the tab Graphs. Its name is saved, so it stays.
  case chats, code

  var title: String { self == .chats ? "Chats" : "Graphs" }
  var symbol: String {
    self == .chats
      ? "bubble.left.and.bubble.right" : "point.3.connected.trianglepath.dotted"
  }
}

/// What is folded in the tab Graphs.
struct SidebarFolds: Equatable {
  var folders: Set<String> = []
  var groups: Set<CodeList.Group> = []
  /// Loops start folded, so this has the ones that are open.
  var openLoops: Set<UUID> = []
}

/// The sidebar on the left: which tab, what each had open last, and what is folded.
struct AppSidebar: Equatable {
  /// What fills the window beside the sidebar.
  enum Place: Equatable {
    case folder(String)
    case loop(UUID, in: String)
    case chats
    case chat(UUID)

    var tab: SidebarTab {
      switch self {
      case .folder, .loop: .code
      case .chats, .chat: .chats
      }
    }

    init?(_ state: AppFeature.State) {
      if let open = state.openLoop {
        let id = open.node.id
        self = state.isQuickChat(id) ? .chat(id) : .loop(id, in: open.projectPath)
      } else {
        switch state.detailSelection {
        case .project(let path): self = .folder(path)
        case .quickChats: self = .chats
        case nil: return nil
        }
      }
    }
  }

  enum Action {
    case tabTapped(SidebarTab)
    /// "New loop" or "New chat", as the tab says.
    case newTapped
    case newLoopTapped(in: String)
    /// What was typed for a new loop goes to another folder.
    case newLoopMoved(from: String, to: String)
    case folderToggled(String)
    case groupToggled(CodeList.Group)
    case loopToggled(UUID)
    case pinToggled(UUID)
    case pinsOrdered([UUID])
  }

  var tab: SidebarTab = .code
  var last: [SidebarTab: Place] = [:]
  var folds = SidebarFolds()
  /// Counts up when the menu that adds a folder shall open by itself.
  var addMenuRequests = 0
}

extension AppFeature.State {
  /// The tab of the sidebar on the left.
  var sidebarTab: SidebarTab { sidebar.tab }

  /// The folder whose New loop page fills the window.
  var newLoopPath: String? { projects.first(where: \.isFormOnScreen)?.id }
  /// What the menus act on. Behind the New loop page a loop is open and cannot be seen.
  var loopInFront: LoopWorkspaceFeature.State? { newLoopPath == nil ? openLoop : nil }
  fileprivate var newLoopPaths: [String] { projects.filter(\.isFormOnScreen).map(\.id) }

  var waitingTabs: Set<SidebarTab> {
    Set(attentionItems.map { $0.projectPath == QuickChat.place ? .chats : .code })
  }
}

/// The tab follows whatever is opened, from wherever: a search, Back, "need you".
struct AppSidebarReducer<Base: Reducer>: Reducer
where Base.State == AppFeature.State, Base.Action == AppFeature.Action {
  let base: Base

  @Dependency(\.sidebarMemory) var memory
  @Dependency(\.quickChatStore) var quickChatStore

  func reduce(into state: inout AppFeature.State, action: AppFeature.Action)
    -> Effect<AppFeature.Action>
  {
    if case .task = action { restore(&state) }
    let before = AppSidebar.Place(state)
    let (tab, folds) = (state.sidebar.tab, state.sidebar.folds)
    let edges = edgesBefore(action, state)
    let pages = state.newLoopPaths

    let own = ownShare(&state, action)
    let effect = base.reduce(into: &state, action: action)

    if let place = AppSidebar.Place(state), place != before {
      state.sidebar.tab = place.tab
      state.sidebar.last[place.tab] = place
    }
    let opened = state.newLoopPaths.first { !pages.contains($0) }
    if opened != nil || leavesPage(action) || AppSidebar.Place(state) != before {
      for path in state.newLoopPaths where path != opened {
        state.projects[id: path]?.isFormAside = true
      }
    }
    if let edges, let graph = state.projects[id: edges.path]?.graph {
      // Opens the parents of a loop that was just put under one. A loop and its edge arrive one
      // after the other, so the edge is what counts.
      let opened = AppSidebarView.parentsToExpand(forEdgesNotIn: edges.known, in: [graph])
      if !opened.isEmpty { state.sidebar.folds.openLoops.formUnion(opened) }
    }
    if state.sidebar.tab != tab || state.sidebar.folds != folds {
      memory.save(state.sidebar.tab, state.sidebar.folds)
    }
    return .merge(effect, own)
  }

  /// Opening what is already behind the page changes no place, and still leaves the page.
  private func leavesPage(_ action: AppFeature.Action) -> Bool {
    switch action {
    case .projectHeaderTapped, .quickChatsTapped, .quickChatTapped, .newQuickChatTapped,
      .jumpMailShown, .projects(.element(_, .nodeTapped)):
      true
    default: false
    }
  }

  private func restore(_ state: inout AppFeature.State) {
    let (tab, folds) = memory.load()
    state.sidebar.tab = tab
    state.sidebar.folds = folds
    if tab == .chats, AppSidebar.Place(state) == nil { state.detailSelection = .quickChats }
  }

  /// Nothing for a folder that only now arrives: what it has was there before.
  private func edgesBefore(_ action: AppFeature.Action, _ state: AppFeature.State)
    -> (path: String, known: Set<UUID>)?
  {
    guard case .projects(.element(let path, .daemonEvent(.graphChanged(let graph)))) = action,
      let held = state.projects[id: path]?.graph,
      held.edges.map(\.id) != graph.edges.map(\.id)
    else { return nil }
    return (path, Set(held.edges.map(\.id)))
  }

  private func ownShare(_ state: inout AppFeature.State, _ action: AppFeature.Action)
    -> Effect<AppFeature.Action>
  {
    guard case .sidebar(let action) = action else { return .none }
    switch action {
    case .tabTapped(let tab):
      guard tab != state.sidebar.tab else { return .none }
      state.sidebar.tab = tab
      return open(tab, &state)

    case .newTapped:
      guard state.sidebar.tab == .code else { return .send(.newQuickChatTapped) }
      guard let path = state.openLoop?.projectPath ?? state.selectedProjectPath,
        path != LoopGraphScope.globalPath, let project = state.projects[id: path],
        !project.isHostAway
      else {
        state.sidebar.addMenuRequests += 1
        return .none
      }
      return .send(.sidebar(.newLoopTapped(in: path)))

    case .newLoopTapped(let path):
      // The folder first: it is what Escape goes back to.
      return .concatenate(
        .send(.projectHeaderTapped(path)),
        .send(.projects(.element(id: path, action: .addNodeButtonTapped(parentBackend: nil)))))

    case .newLoopMoved(let from, let to):
      guard let draft = state.projects[id: from], draft.draftStaysReason == nil,
        state.projects[id: to]?.isHostAway == false
      else { return .none }
      return .concatenate(
        .send(.projects(.element(id: from, action: .cancelNewNodeForm))),
        .send(.projectHeaderTapped(to)),
        .send(.projects(.element(id: to, action: .draftArrived(draft)))))

    case .folderToggled(let path): state.sidebar.folds.folders.formSymmetricDifference([path])
    case .groupToggled(let group): state.sidebar.folds.groups.formSymmetricDifference([group])
    case .loopToggled(let id): state.sidebar.folds.openLoops.formSymmetricDifference([id])

    case .pinToggled(let id):
      let pinned = SidebarChats.pinned(state.quickChats).map(\.id)
      pin(pinned.contains(id) ? pinned.filter { $0 != id } : pinned + [id], &state)
    case .pinsOrdered(let order): pin(order, &state)
    }
    return .none
  }

  private func pin(_ order: [UUID], _ state: inout AppFeature.State) {
    do {
      try quickChatStore.pin(order)
    } catch {
      state.welcome.errorMessage = "The pinned chats could not be saved."
      return
    }
    var chats = state.quickChats
    for id in chats.ids { chats[id: id]?.pinnedPlace = order.firstIndex(of: id) }
    state.quickChats = chats
  }

  /// What was last open in this tab, if it is still there.
  private func open(_ tab: SidebarTab, _ state: inout AppFeature.State)
    -> Effect<AppFeature.Action>
  {
    switch state.sidebar.last[tab] {
    case .loop(let id, let path):
      guard let project = state.projects[id: path] else { break }
      guard project.graph.nodes[id: id]?.opensOnHumanTap == true else {
        return .send(.projectHeaderTapped(path))
      }
      return .send(.projects(.element(id: path, action: .nodeTapped(id))))
    case .folder(let path) where state.projects[id: path] != nil:
      return .send(.projectHeaderTapped(path))
    case .chat(let id) where state.quickChats[id: id] != nil:
      return .send(.quickChatTapped(id))
    default: break
    }
    guard tab == .code else { return .send(.quickChatsTapped) }
    if let first = state.projects.first { return .send(.projectHeaderTapped(first.id)) }
    state.openLoop = nil
    state.detailSelection = nil
    return .none
  }
}

/// What the sidebar knows again after a restart, for each workspace.
struct SidebarMemory: Sendable {
  var load: @Sendable () -> (tab: SidebarTab, folds: SidebarFolds)
  var save: @Sendable (SidebarTab, SidebarFolds) -> Void

  static let openLoopsKey = "sidebarExpandedNodeIDs"

  static func stored(
    in defaults: @escaping @Sendable () -> UserDefaults, workspace: String
  ) -> SidebarMemory {
    let tabKey = "sidebarTab.\(workspace)"
    let foldersKey = "sidebarFoldedFolders.\(workspace)"
    let groupsKey = "sidebarFoldedGroups.\(workspace)"
    return SidebarMemory(
      load: {
        let defaults = defaults()
        func words(_ key: String) -> [String] { defaults.stringArray(forKey: key) ?? [] }
        return (
          defaults.string(forKey: tabKey).flatMap(SidebarTab.init) ?? .code,
          SidebarFolds(
            folders: Set(words(foldersKey)),
            groups: Set(words(groupsKey).compactMap(CodeList.Group.init)),
            openLoops: Set(words(openLoopsKey).compactMap(UUID.init)))
        )
      },
      save: { tab, folds in
        let defaults = defaults()
        defaults.set(tab.rawValue, forKey: tabKey)
        defaults.set(folds.folders.sorted(), forKey: foldersKey)
        defaults.set(folds.groups.map(\.rawValue).sorted(), forKey: groupsKey)
        defaults.set(folds.openLoops.map(\.uuidString).sorted(), forKey: openLoopsKey)
      })
  }
}

extension SidebarMemory: DependencyKey {
  static var liveValue: SidebarMemory {
    stored(in: { .standard }, workspace: SupportDirectory.url.lastPathComponent)
  }
  static let testValue = SidebarMemory(load: { (.code, SidebarFolds()) }, save: { _, _ in })
}

extension DependencyValues {
  var sidebarMemory: SidebarMemory {
    get { self[SidebarMemory.self] }
    set { self[SidebarMemory.self] = newValue }
  }
}
